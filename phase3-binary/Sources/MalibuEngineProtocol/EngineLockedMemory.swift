import Darwin
import Foundation
import NIOCore

/// Page-aligned memory for request and response bytes on the engine connection.
/// It is locked with `mlock` on a best-effort basis, and always overwritten with
/// `memset_s` before it is unlocked and freed.
final class EngineLockedRegion: @unchecked Sendable {
    let base: UnsafeMutableRawPointer
    let count: Int
    private let allocatedCount: Int
    private let locked: Bool

    init(count: Int) {
        precondition(count > 0)
        let page = Int(getpagesize())
        let rounded = ((count + page - 1) / page) * page
        self.base = UnsafeMutableRawPointer.allocate(byteCount: rounded, alignment: page)
        self.count = count
        self.allocatedCount = rounded
        self.locked = mlock(base, rounded) == 0
    }

    #if DEBUG
    /// Tests only. Receives the contents just before the final overwrite, and whether that overwrite cleared them.
    private static let observerLock = NSLock()
    nonisolated(unsafe) private static var observer: (@Sendable (Data, Bool) -> Void)?

    static func observeReleases(_ newObserver: (@Sendable (Data, Bool) -> Void)?) {
        observerLock.withLock { observer = newObserver }
    }
    #endif

    deinit {
        #if DEBUG
        let observer = Self.observerLock.withLock { Self.observer }
        let contents = observer.map { _ in Data(bytes: base, count: count) }
        #endif
        _ = memset_s(base, allocatedCount, 0, allocatedCount)
        #if DEBUG
        if let observer, let contents {
            observer(contents, bytes.allSatisfy { $0 == 0 })
        }
        #endif
        if locked {
            _ = munlock(base, allocatedCount)
        }
        base.deallocate()
    }

    var bytes: UnsafeMutableRawBufferPointer {
        UnsafeMutableRawBufferPointer(start: base, count: count)
    }

    /// A no-copy view. The region is overwritten and freed with the last copy of the view.
    func makeData() -> Data {
        Data(bytesNoCopy: base, count: count, deallocator: .custom { _, _ in
            withExtendedLifetime(self) {}
        })
    }
}

public enum EngineLockedMemory {
    /// Returns locked bytes written by `fill`, which must initialize the whole buffer.
    /// They are overwritten when the last copy of the returned value is released.
    static func makeData(count: Int, fill: (UnsafeMutableRawBufferPointer) throws -> Void) rethrows -> Data {
        guard count > 0 else { return Data() }
        let region = EngineLockedRegion(count: count)
        try fill(region.bytes)
        return region.makeData()
    }

    /// Moves `source` into locked memory and overwrites the original.
    public static func take(_ source: inout Data) -> Data {
        let moved = makeData(count: source.count) { destination in
            source.withUnsafeBytes { destination.copyMemory(from: $0) }
        }
        if !source.isEmpty {
            source.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = memset_s(base, raw.count, 0, raw.count)
            }
            source = Data()
        }
        return moved
    }

    /// Overwrites the bytes behind `data` in place, so every copy of the value reads zeros.
    /// Use it only on values that this type or `EngineJSONCodec` made. It has no effect
    /// on 14 bytes or fewer, which `Data` stores inside each copy of the value.
    public static func wipe(_ data: Data?) {
        data?.withUnsafeBytes { overwrite($0) }
    }

    /// Overwrites the unread bytes of a buffer whose storage may be shared.
    /// The caller must know that no one will read them again.
    static func wipeReadableBytes(of buffer: ByteBuffer) {
        buffer.withUnsafeReadableBytes { overwrite($0) }
    }

    static func lockStorage(of buffer: ByteBuffer) -> Bool {
        buffer.withVeryUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return false }
            return mlock(base, raw.count) == 0
        }
    }

    static func unlockStorage(of buffer: ByteBuffer) {
        buffer.withVeryUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            _ = munlock(base, raw.count)
        }
    }

    private static func overwrite(_ raw: UnsafeRawBufferPointer) {
        guard let base = raw.baseAddress, raw.count > 0 else { return }
        _ = memset_s(UnsafeMutableRawPointer(mutating: base), raw.count, 0, raw.count)
    }
}

/// A wire message with one base64 field that holds a request or reply body.
/// `EngineJSONCodec` keeps that body out of `JSONEncoder` and `JSONDecoder`,
/// whose internal copies cannot be overwritten. Peers that use those types read the same JSON values.
protocol EngineBodyCarrying: Codable {
    static var bodyField: String { get }
    var body: Data? { get }
    func replacingBody(_ body: Data) -> Self
}

enum EngineBodyFieldError: Error {
    case invalidBase64
    case fieldMissing
}

enum EngineBodyField {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    private static let invalid: UInt8 = 0xff
    private static let reverse: [UInt8] = {
        var table = [UInt8](repeating: invalid, count: 256)
        for (value, character) in alphabet.enumerated() {
            table[Int(character)] = UInt8(value)
        }
        return table
    }()
    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private static let slash = UInt8(ascii: "/")
    private static let padding = UInt8(ascii: "=")

    /// Quotes inside a JSON string are always escaped, so this byte sequence can only be the field itself.
    private static func opening(_ field: String) -> Data {
        Data("\"\(field)\":\"".utf8)
    }

    /// Writes `body` as base64 into the empty `field` of `shell`.
    static func insert(_ body: Data, field: String, into shell: Data) throws -> Data {
        guard let marker = shell.range(of: opening(field)),
              marker.upperBound < shell.endIndex, shell[marker.upperBound] == quote else {
            throw EngineBodyFieldError.fieldMissing
        }
        let head = shell[shell.startIndex..<marker.upperBound]
        let tail = shell[marker.upperBound...]
        let encodedCount = (body.count + 2) / 3 * 4
        return EngineLockedMemory.makeData(count: head.count + encodedCount + tail.count) { out in
            head.withUnsafeBytes { UnsafeMutableRawBufferPointer(rebasing: out[..<head.count]).copyMemory(from: $0) }
            body.withUnsafeBytes { input in
                var write = head.count
                var read = 0
                while read < input.count {
                    let first = input[read]
                    let second = read + 1 < input.count ? input[read + 1] : 0
                    let third = read + 2 < input.count ? input[read + 2] : 0
                    out[write] = alphabet[Int(first >> 2)]
                    out[write + 1] = alphabet[Int((first & 0x03) << 4 | second >> 4)]
                    out[write + 2] = read + 1 < input.count ? alphabet[Int((second & 0x0f) << 2 | third >> 6)] : padding
                    out[write + 3] = read + 2 < input.count ? alphabet[Int(third & 0x3f)] : padding
                    write += 4
                    read += 3
                }
            }
            tail.withUnsafeBytes {
                UnsafeMutableRawBufferPointer(rebasing: out[(head.count + encodedCount)...]).copyMemory(from: $0)
            }
        }
    }

    /// Splits `payload` into the JSON with an empty `field` and the decoded body.
    /// Returns nil when the field is absent or null.
    static func extract(field: String, from payload: Data) throws -> (shell: Data, body: Data)? {
        guard let marker = payload.range(of: opening(field)) else { return nil }
        guard let end = payload[marker.upperBound...].firstIndex(of: quote) else {
            throw EngineBodyFieldError.invalidBase64
        }
        let body = try payload[marker.upperBound..<end].withUnsafeBytes { try decodeBase64($0) }
        var shell = Data(payload[payload.startIndex..<marker.upperBound])
        shell.append(payload[end...])
        return (shell, body)
    }

    /// Strict padded base64. `JSONEncoder` writes `/` as `\/`, so that escape is accepted.
    private static func decodeBase64(_ input: UnsafeRawBufferPointer) throws -> Data {
        var characters = 0
        var pads = 0
        var index = 0
        while index < input.count {
            var character = input[index]
            if character == backslash {
                index += 1
                guard index < input.count, input[index] == slash else { throw EngineBodyFieldError.invalidBase64 }
                character = slash
            }
            if character == padding {
                pads += 1
            } else {
                guard pads == 0, reverse[Int(character)] != invalid else { throw EngineBodyFieldError.invalidBase64 }
            }
            characters += 1
            index += 1
        }
        guard characters % 4 == 0, pads <= 2 else { throw EngineBodyFieldError.invalidBase64 }
        return EngineLockedMemory.makeData(count: characters / 4 * 3 - pads) { out in
            var accumulator: UInt32 = 0
            var bits = 0
            var write = 0
            for character in input where character != backslash && character != padding {
                accumulator = accumulator << 6 | UInt32(reverse[Int(character)])
                bits += 6
                if bits >= 8 {
                    bits -= 8
                    out[write] = UInt8(truncatingIfNeeded: accumulator >> UInt32(bits))
                    write += 1
                }
            }
        }
    }
}
