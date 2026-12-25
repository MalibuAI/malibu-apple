import CryptoKit
import Foundation
import Network
import os
import XCTest
@testable import MalibuEnclave

enum Vectors {
    static func data(_ name: String) throws -> Data {
        let folder = try XCTUnwrap(Bundle.module.url(forResource: "Vectors", withExtension: nil))
        return try Data(contentsOf: folder.appendingPathComponent(name))
    }

    static func json(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data(name)) as? [String: Any])
    }

    static func hexFile(_ data: Data) throws -> Bytes {
        try XCTUnwrap(hexBytes(String(decoding: data.filter { $0 != 0x0a }, as: UTF8.self)))
    }

    static func malibuReference() throws -> EnclaveReference {
        let json = try json("malibu-tee-reference.json")
        let app = try XCTUnwrap(json["app"] as? [String: String])
        let images = try XCTUnwrap(json["images"] as? [[String: String]])
        return EnclaveReference(
            images: images.map { image in .init(mrtd: image["mrtd"]!, rtmr: ["rtmr0", "rtmr1", "rtmr2"].map { image[$0]! }) },
            appID: app["app_id"]!,
            keyProviderID: app["key_provider_id"]!
        )
    }
}

func assertFails<T>(
    _ check: EnclaveCheck,
    _ label: String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () throws -> T
) {
    XCTAssertThrowsError(try body(), label, file: file, line: line) { error in
        XCTAssertEqual((error as? EnclaveCheckFailure)?.check, check, "\(label): \(error)", file: file, line: line)
    }
}

/// Builds fully signed TDX v4 quotes and event logs under a throwaway root that
/// only tests trust, so each field can be changed and signed again.
struct FakeEnclave {
    struct Event {
        var imr = 3
        var type = EventLog.runtimeEventType
        var name: String
        var payload: Bytes
        var digest: Bytes { sha384(EventLog.digestInput(type: type, name: name, payload: payload)) }
    }

    static let appID = String(repeating: "22", count: 20)
    static let keyProviderID = "abcd"
    static let rootKey = P256.Signing.PrivateKey()
    static let root = try! PCKCertificate(der: certificate(
        subject: "Test Root", issuer: "Test Root", key: rootKey, signer: rootKey, isCA: true
    ))

    var keyConfig: Data
    var mrtd = Bytes(repeating: 0xaa, count: 48)
    var events = [
        Event(imr: 0, type: 1, name: "firmware", payload: [1]),
        Event(imr: 1, type: 1, name: "kernel", payload: [2]),
        Event(imr: 2, type: 1, name: "cmdline", payload: [3]),
        Event(name: "app-id", payload: hexBytes(appID)!),
        Event(name: "compose-hash", payload: Bytes(repeating: 0x11, count: 32)),
        Event(name: "key-provider", payload: Bytes(#"{"name":"kms","id":"abcd"}"#.utf8)),
        Event(name: "system-ready", payload: []),
    ]
    var tdAttributes: Bytes = [0, 0, 0, 0x10, 0, 0, 0, 0]
    var seamSigner = Bytes(repeating: 0, count: 48)
    var seamAttributes = Bytes(repeating: 0, count: 8)
    var qeVendor = hexBytes("939a7233f79c4ca9940a0db3957f0607")!
    var qeSigner = hexBytes("dc9e2a7c6f948f17474e34a7fc43ed030f7c1563f1babddf6340c82e0e54a8c5")!
    var qeProductID: UInt8 = 2
    var qeSVN: UInt8 = 4
    var qeAttributes: UInt8 = 0x11
    var qeMiscSelect: UInt8 = 0
    var vouchesForAttestationKey = true
    var leafName = "Intel SGX PCK Certificate"
    var caName = "Intel SGX PCK Platform CA"
    var leafHasSGXExtension = true
    var caIsCA = true
    var caCanSign = true
    var notAfter = "20491231235959Z"
    /// Signs with a key other than the one the certificates or QE name.
    var forgedSigner = (leaf: false, qe: false, quote: false)
    var signedReportData: Bytes?
    /// The confinement hash the enclave declares and signs; none when nil.
    var confinement: Bytes?
    var embeddedRoot = Self.root.der
    /// Appended to the PEM chain inside the quote, as Intel's NUL terminator.
    var pckChainTrailer = Bytes()

    init(keyConfig: Data) { self.keyConfig = keyConfig }

    var reportData: Bytes { signedReportData ?? sha256(keyConfig) + (confinement ?? Bytes(repeating: 0, count: 32)) }

    var registers: [Bytes] {
        var out = [Bytes](repeating: Bytes(repeating: 0, count: 48), count: 4)
        for event in events { out[event.imr] = sha384(out[event.imr] + event.digest) }
        return out
    }

    var reference: EnclaveReference {
        EnclaveReference(
            images: [.init(mrtd: hexString(mrtd), rtmr: registers.prefix(3).map { hexString($0) })],
            appID: Self.appID,
            keyProviderID: Self.keyProviderID
        )
    }

    var quote: Bytes {
        let stranger = P256.Signing.PrivateKey()
        let caKey = P256.Signing.PrivateKey(), leafKey = P256.Signing.PrivateKey(), attestationKey = P256.Signing.PrivateKey()
        let ca = Self.certificate(subject: caName, issuer: "Test Root", key: caKey, signer: Self.rootKey, isCA: caIsCA, canSign: caCanSign, notAfter: notAfter)
        let leaf = Self.certificate(
            subject: leafName, issuer: caName, key: leafKey, signer: forgedSigner.leaf ? stranger : caKey,
            isCA: false, hasSGX: leafHasSGXExtension, notAfter: notAfter
        )
        let pem = [leaf, ca, embeddedRoot].map {
            "-----BEGIN CERTIFICATE-----\n\(Data($0).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]))\n-----END CERTIFICATE-----\n"
        }.joined()

        var header = Bytes(repeating: 0, count: 48)
        header.replaceSubrange(0..<8, with: [4, 0, 2, 0, 0x81, 0, 0, 0])
        header.replaceSubrange(12..<28, with: qeVendor)
        var body = Bytes(repeating: 0, count: 584)
        body.replaceSubrange(64..<112, with: seamSigner)
        body.replaceSubrange(112..<120, with: seamAttributes)
        body.replaceSubrange(120..<128, with: tdAttributes)
        body.replaceSubrange(136..<184, with: mrtd)
        body.replaceSubrange(328..<520, with: registers.flatMap { $0 })
        body.replaceSubrange(520..<584, with: reportData)

        let publicKey = Bytes(attestationKey.publicKey.rawRepresentation), authData = Bytes(0..<32)
        var report = Bytes(repeating: 0, count: 384)
        report[16] = qeMiscSelect
        report[48] = qeAttributes
        report.replaceSubrange(128..<160, with: qeSigner)
        report[256] = qeProductID
        report[258] = qeSVN
        report.replaceSubrange(320..<352, with: sha256((vouchesForAttestationKey ? publicKey : Bytes(repeating: 1, count: 64)) + authData))

        let certification = report + Self.sign(report, forgedSigner.qe ? stranger : leafKey)
            + [32, 0] + authData + [5, 0] + Self.uint32(pem.utf8.count + pckChainTrailer.count) + Bytes(pem.utf8) + pckChainTrailer
        let signed = Self.sign(header + body, forgedSigner.quote ? stranger : attestationKey) + publicKey
            + [6, 0] + Self.uint32(certification.count) + certification
        return header + body + Self.uint32(signed.count) + signed
    }

    var bundle: [String: Any] {
        let log = events.map { event -> [String: Any] in
            ["imr": event.imr, "event_type": event.type, "digest": hexString(event.digest),
             "event": event.name, "event_payload": hexString(event.payload)]
        }
        let logJSON = try! JSONSerialization.data(withJSONObject: log)
        var bundle: [String: Any] = [
            "ohttp_keys_sha256": hexString(sha256(keyConfig)),
            "report_data_hex": hexString(reportData),
            "attested": true,
            "quote": hexString(quote),
            "event_log": String(decoding: logJSON, as: UTF8.self),
        ]
        if let confinement { bundle["confinement_hash"] = hexString(confinement) }
        return bundle
    }

    func verify(_ bundle: [String: Any]? = nil, reference: EnclaveReference? = nil, now: Date = Date()) throws -> VerifiedEnclave {
        try EnclaveVerifier.verify(
            keyConfig: keyConfig, attestation: JSONSerialization.data(withJSONObject: bundle ?? self.bundle),
            now: now, root: Self.root, reference: reference ?? self.reference
        )
    }

    // MARK: DER

    static func tlv(_ tag: UInt8, _ parts: Bytes...) -> Bytes {
        let value = parts.flatMap { $0 }
        let length: Bytes = value.count < 0x80 ? [UInt8(value.count)]
            : value.count < 0x100 ? [0x81, UInt8(value.count)]
            : [0x82, UInt8(value.count >> 8), UInt8(value.count & 0xff)]
        return [tag] + length + value
    }

    static func certificate(
        subject: String, issuer: String, key: P256.Signing.PrivateKey, signer: P256.Signing.PrivateKey,
        isCA: Bool, canSign: Bool? = nil, hasSGX: Bool = false, notAfter: String = "20491231235959Z"
    ) -> Bytes {
        func name(_ cn: String) -> Bytes {
            tlv(0x30, tlv(0x31, tlv(0x30, [0x06, 3, 0x55, 0x04, 0x03], tlv(0x0c, Bytes(cn.utf8)))))
        }
        func ext(_ oid: Bytes, critical: Bool, _ value: Bytes) -> Bytes {
            tlv(0x30, tlv(0x06, oid), critical ? [1, 1, 0xff] : [], tlv(0x04, value))
        }
        let algorithm = tlv(0x30, [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])
        var extensions = ext([0x55, 0x1d, 0x13], critical: true, tlv(0x30, isCA ? [1, 1, 0xff] : []))
            + ext([0x55, 0x1d, 0x0f], critical: true, canSign ?? isCA ? [3, 2, 1, 0x06] : [3, 2, 6, 0xc0])
        if hasSGX { extensions += ext([0x2a, 0x86, 0x48, 0x86, 0xf8, 0x4d, 0x01, 0x0d, 0x01], critical: false, [0x30, 0]) }
        let body = tlv(
            0x30, [0xa0, 3, 2, 1, 2], [2, 1, 1], algorithm, name(issuer),
            tlv(0x30, tlv(0x18, Bytes("20200101000000Z".utf8)), tlv(0x18, Bytes(notAfter.utf8))),
            name(subject), Bytes(key.publicKey.derRepresentation), tlv(0xa3, tlv(0x30, extensions))
        )
        let signature = Bytes(try! signer.signature(for: Data(body)).derRepresentation)
        return tlv(0x30, body, algorithm, tlv(0x03, [0], signature))
    }

    private static func sign(_ message: Bytes, _ key: P256.Signing.PrivateKey) -> Bytes {
        Bytes(try! key.signature(for: Data(message)).rawRepresentation)
    }

    private static func uint32(_ value: Int) -> Bytes { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
}


/// A plain HTTP server on the loopback interface that records each request's
/// head as it arrived on the wire.
final class HeaderCapture: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "HeaderCapture")
    private let lock = NSLock()
    private var _requests: [String] = []
    var requests: [String] { lock.withLock { _requests } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    private init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    static func start() async throws -> HeaderCapture {
        let server = try HeaderCapture()
        server.listener.newConnectionHandler = { [weak server] connection in server?.serve(connection) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(with: result)
            }
            server.listener.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let error), .waiting(let error): finish(.failure(error))
                case .cancelled: finish(.failure(URLError(.cancelled)))
                default: break
                }
            }
            server.listener.start(queue: server.queue)
            server.queue.asyncAfter(deadline: .now() + 10) { finish(.failure(URLError(.timedOut))) }
        }
        return server
    }

    func stop() {
        listener.newConnectionHandler = nil
        listener.stateUpdateHandler = nil
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                lock.withLock { _requests.append(String(decoding: buffer[..<end.lowerBound], as: UTF8.self)) }
                let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            } else if done || error != nil {
                connection.cancel()
            } else {
                receive(connection, buffer)
            }
        }
    }
}
