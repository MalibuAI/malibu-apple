import Foundation
import NIOCore

/// Binary wire framing for `engine.sock` between `macprovider-cli` and `malibu-engine`.
///
/// Header layout (14 bytes, big-endian):
///   - [0..<4]  `UInt32` payloadLength (max 32 MiB)
///   - [4..<12] `UInt64` streamID (`0` = control / lifecycle / events, `>0` = inference stream)
///   - [12]     `UInt8`  opcode (`EngineFrameOpcode`)
///   - [13]     `UInt8`  flags (`EngineFrameFlags`)
///   - [14...]  payload bytes (`JSON` or raw UTF-8)
public enum EngineFrameOpcode: UInt8, Sendable, Equatable, CaseIterable {
    case hello = 0x01
    case helloAck = 0x02
    case detach = 0x03
    case detachAck = 0x04
    case helloChallenge = 0x05
    case helloResponse = 0x06

    case controlRequest = 0x10
    case controlResponse = 0x11
    case eventPush = 0x12
    case controlCancel = 0x13

    case inferStart = 0x20
    case inferAdmitted = 0x21
    case inferChunk = 0x22
    case inferComplete = 0x23
    case inferError = 0x24
    case inferCredit = 0x25
    case inferCancel = 0x26

    case ping = 0x30
    case pong = 0x31
}

public struct EngineFrameFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let endOfStream = EngineFrameFlags(rawValue: 1 << 0)
    public static let known: EngineFrameFlags = [.endOfStream]
}

public enum EngineFramingError: Error, Equatable, Sendable {
    case payloadTooLarge(UInt32)
    case unknownOpcode(UInt8)
    case unknownFlags(UInt8)
}

public struct EngineWireFrame: Sendable, Equatable {
    public static let headerBytes = 14
    public static let maxPayloadBytes = 32 * 1024 * 1024

    public let streamID: UInt64
    public let opcode: EngineFrameOpcode
    public let flags: EngineFrameFlags
    public let payload: Data

    public init(
        streamID: UInt64,
        opcode: EngineFrameOpcode,
        flags: EngineFrameFlags = [],
        payload: Data = Data()
    ) {
        self.streamID = streamID
        self.opcode = opcode
        self.flags = flags
        self.payload = payload
    }
}

/// Reassembles frames directly in locked memory. It overwrites every inbound
/// buffer once it is read, and partial payloads when the channel goes away.
public final class EngineFrameDecoder: ChannelInboundHandler, @unchecked Sendable {
    public typealias InboundIn = ByteBuffer
    public typealias InboundOut = EngineWireFrame

    private struct Header {
        let streamID: UInt64
        let opcode: EngineFrameOpcode
        let flags: EngineFrameFlags
        let payloadLength: Int
    }

    // Mutated strictly on the channel's EventLoop.
    private var maxPayloadLimit: UInt32
    private var headerBytes: [UInt8] = []
    private var header: Header?
    private var payload: PartialPayload?
    private var failed = false

    private struct PartialPayload {
        private let region: EngineLockedRegion?
        private(set) var missing: Int

        init(count: Int) {
            region = count > 0 ? EngineLockedRegion(count: count) : nil
            missing = count
        }

        mutating func append(_ source: UnsafeRawBufferPointer) {
            guard let region else { return }
            let destination = region.bytes
            UnsafeMutableRawBufferPointer(rebasing: destination[(destination.count - missing)...]).copyMemory(from: source)
            missing -= source.count
        }

        /// Call only when complete. `Data` copies very short contents instead of keeping the region.
        func makeData() -> Data {
            region?.makeData() ?? Data()
        }
    }

    public init(initialMaxPayloadBytes: Int = EngineWireFrame.maxPayloadBytes) {
        self.maxPayloadLimit = UInt32(max(1024, min(initialMaxPayloadBytes, EngineWireFrame.maxPayloadBytes)))
    }

    public func raiseMaxPayloadBytes(_ limit: Int) {
        let clamped = UInt32(max(1024, min(limit, EngineWireFrame.maxPayloadBytes)))
        if clamped > maxPayloadLimit {
            maxPayloadLimit = clamped
        }
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let received = unwrapInboundIn(data)
        defer { EngineLockedMemory.wipeReadableBytes(of: received) }
        var unread = received
        do {
            while !failed, let frame = try nextFrame(from: &unread) {
                context.fireChannelRead(wrapInboundOut(frame))
            }
        } catch {
            failed = true
            discardPartialFrame()
            context.fireErrorCaught(error)
        }
    }

    public func channelInactive(context: ChannelHandlerContext) {
        discardPartialFrame()
        context.fireChannelInactive()
    }

    public func handlerRemoved(context: ChannelHandlerContext) {
        discardPartialFrame()
    }

    private func discardPartialFrame() {
        headerBytes.removeAll()
        header = nil
        payload = nil
    }

    private func nextFrame(from buffer: inout ByteBuffer) throws -> EngineWireFrame? {
        if header == nil {
            let wanted = min(EngineWireFrame.headerBytes - headerBytes.count, buffer.readableBytes)
            headerBytes += buffer.readBytes(length: wanted) ?? []
            guard headerBytes.count == EngineWireFrame.headerBytes else { return nil }
            let parsed = try parseHeader(headerBytes)
            headerBytes.removeAll(keepingCapacity: true)
            header = parsed
            payload = PartialPayload(count: parsed.payloadLength)
        }
        guard let header, var partial = payload else { return nil }
        let wanted = min(partial.missing, buffer.readableBytes)
        if wanted > 0 {
            buffer.withUnsafeReadableBytes { partial.append(UnsafeRawBufferPointer(rebasing: $0[..<wanted])) }
            buffer.moveReaderIndex(forwardBy: wanted)
        }
        payload = partial
        guard partial.missing == 0 else { return nil }
        self.header = nil
        self.payload = nil
        return EngineWireFrame(
            streamID: header.streamID,
            opcode: header.opcode,
            flags: header.flags,
            payload: partial.makeData()
        )
    }

    private func parseHeader(_ bytes: [UInt8]) throws -> Header {
        let payloadLength = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let streamID = bytes[4..<12].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard payloadLength <= maxPayloadLimit else {
            throw EngineFramingError.payloadTooLarge(payloadLength)
        }
        guard let opcode = EngineFrameOpcode(rawValue: bytes[12]) else {
            throw EngineFramingError.unknownOpcode(bytes[12])
        }
        guard bytes[13] & ~EngineFrameFlags.known.rawValue == 0 else {
            throw EngineFramingError.unknownFlags(bytes[13])
        }
        return Header(
            streamID: streamID,
            opcode: opcode,
            flags: EngineFrameFlags(rawValue: bytes[13]),
            payloadLength: Int(payloadLength)
        )
    }
}

/// Writes each frame from its own locked buffer and overwrites that buffer once
/// the write has finished or failed.
public final class EngineFrameEncoder: ChannelOutboundHandler, @unchecked Sendable {
    public typealias OutboundIn = EngineWireFrame
    public typealias OutboundOut = ByteBuffer

    private var failed = false

    public init() {}

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let frame = unwrapOutboundIn(data)
        guard !failed, frame.payload.count <= EngineWireFrame.maxPayloadBytes else {
            failed = true
            let error = EngineFramingError.payloadTooLarge(UInt32(clamping: frame.payload.count))
            promise?.fail(error)
            context.fireErrorCaught(error)
            return
        }
        // Exact capacity, so the buffer never grows and leaves an old copy behind.
        var buffer = context.channel.allocator.buffer(capacity: EngineWireFrame.headerBytes + frame.payload.count)
        let locked = EngineLockedMemory.lockStorage(of: buffer)
        buffer.writeInteger(UInt32(frame.payload.count))
        buffer.writeInteger(frame.streamID)
        buffer.writeInteger(frame.opcode.rawValue)
        buffer.writeInteger(frame.flags.rawValue)
        _ = frame.payload.withUnsafeBytes { buffer.writeBytes($0) }

        let written = promise ?? context.eventLoop.makePromise(of: Void.self)
        written.futureResult.whenComplete { [buffer] _ in
            EngineLockedMemory.wipeReadableBytes(of: buffer)
            if locked {
                EngineLockedMemory.unlockStorage(of: buffer)
            }
        }
        context.write(wrapOutboundOut(buffer), promise: written)
    }
}
