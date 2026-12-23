import CryptoKit
import Foundation

typealias Bytes = [UInt8]

/// Strict hex: ASCII digits and letters only, even and non-zero length, with
/// surrounding ASCII whitespace ignored. Nil for anything else.
func hexBytes(_ string: String) -> Bytes? {
    let digits = trimmedASCII(string)
    guard !digits.isEmpty, digits.count.isMultiple(of: 2) else { return nil }
    var out = Bytes()
    out.reserveCapacity(digits.count / 2)
    var high: UInt8?
    for c in digits {
        let nibble: UInt8
        switch c {
        case 0x30...0x39: nibble = c - 0x30
        case 0x61...0x66: nibble = c - 0x61 + 10
        case 0x41...0x46: nibble = c - 0x41 + 10
        default: return nil
        }
        if let h = high {
            out.append(h << 4 | nibble)
            high = nil
        } else {
            high = nibble
        }
    }
    return out
}

func hexString(_ bytes: some Sequence<UInt8>) -> String {
    let alphabet = Bytes("0123456789abcdef".utf8)
    var out = Bytes()
    for b in bytes {
        out.append(alphabet[Int(b >> 4)])
        out.append(alphabet[Int(b & 0x0f)])
    }
    return String(decoding: out, as: UTF8.self)
}

func trimmedASCII(_ string: String) -> Bytes {
    func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0d || c == 0x0a }
    var slice = Bytes(string.utf8)[...]
    while let c = slice.first, isSpace(c) { slice.removeFirst() }
    while let c = slice.last, isSpace(c) { slice.removeLast() }
    return Bytes(slice)
}

/// True for a non-empty, even-length string of lowercase hex digits.
func isLowerHex(_ bytes: some Collection<UInt8>, count: Int? = nil) -> Bool {
    if let count, bytes.count != count { return false }
    return !bytes.isEmpty && bytes.count.isMultiple(of: 2)
        && bytes.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
}

/// Byte-exact comparison. Swift's `String ==` also accepts canonically
/// equivalent Unicode, which must never decide a security check.
func sameBytes(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

func sha256(_ bytes: some Sequence<UInt8>) -> Bytes { Bytes(SHA256.hash(data: Data(bytes))) }
func sha384(_ bytes: some Sequence<UInt8>) -> Bytes { Bytes(SHA384.hash(data: Data(bytes))) }

extension Bytes {
    func uint16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func uint32LE(at offset: Int) -> UInt32 {
        UInt32(uint16LE(at: offset)) | UInt32(uint16LE(at: offset + 2)) << 16
    }
}
