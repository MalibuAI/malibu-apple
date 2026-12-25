import MalibuEHBP
import os
import XCTest
@testable import MalibuEnclave

/// Serves one fake Malibu origin to the client under test and records what the
/// client sent.
final class FakeMalibu: @unchecked Sendable {
    struct Response {
        var status = 200
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        var error: URLError?
    }

    let origin = URL(string: "https://\(UUID().uuidString.lowercased()).test")!
    private let lock = NSLock()
    private var _server = EHBPServerIdentity()
    private var _enclave: FakeEnclave
    /// Like Malibu, one attestation (so one quote) per enclave state: it is
    /// signed again only after the enclave changes or `requote()`.
    private var _attestation: Data?
    private var _chatHeaders = ["X-Malibu-TEE": "v=1; ehbp=rfc9458; attestation=client-verify; upstream=gpu-tee-attested"]
    private var _reply: [Data] = []
    private var _requests: [(request: URLRequest, body: Data)] = []
    /// Replaces the normal answer to a path when it returns a response.
    private var _override: (@Sendable (URLRequest) -> Response?)?

    init() {
        _enclave = FakeEnclave(keyConfig: _server.configBytes)
        lock.withLock { StubProtocol.servers[origin.host!] = self }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T { try lock.withLock(body) }

    var enclave: FakeEnclave { get { locked { _enclave } } set { locked { _enclave = newValue; _attestation = nil } } }
    var chatHeaders: [String: String] { get { locked { _chatHeaders } } set { locked { _chatHeaders = newValue } } }
    var reply: [Data] { get { locked { _reply } } set { locked { _reply = newValue } } }
    var override: (@Sendable (URLRequest) -> Response?)? { get { locked { _override } } set { locked { _override = newValue } } }
    var requests: [(request: URLRequest, body: Data)] { locked { _requests } }
    var chats: [(request: URLRequest, body: Data)] { requests.filter { $0.request.url!.path == "/v1/chat/completions" } }
    var server: EHBPServerIdentity { locked { _server } }

    /// The enclave restarts with a new key and, unless told otherwise, a
    /// matching attestation.
    func rotateKey(attested: Bool = true) {
        locked {
            _server = EHBPServerIdentity()
            if attested { _enclave.keyConfig = _server.configBytes }
            _attestation = nil
        }
    }

    /// The same enclave and key signed by the hardware again: every field is
    /// unchanged, but the quote's signatures (and the fake's certificates) differ.
    func requote() { locked { _attestation = nil } }

    /// The attestation Malibu serves now.
    func attestation() -> Data {
        locked {
            if let _attestation { return _attestation }
            let fresh = try! JSONSerialization.data(withJSONObject: _enclave.bundle)
            _attestation = fresh
            return fresh
        }
    }

    /// The release `FakeEnclave` runs unless a test changes it.
    static let release = String(repeating: "11", count: 32)

    func client(
        model: String = "test-model",
        keyLifetime: Duration = .seconds(300),
        allowed: [String] = [FakeMalibu.release],
        revoked: [String] = []
    ) throws -> PrivateChatClient {
        try PrivateChatClient(
            model: model, apiKey: "test-key",
            allowedReleases: AllowedReleases(allowed), revocations: RevocationList(version: 1, revoked: revoked),
            origin: origin, root: FakeEnclave.root,
            reference: FakeEnclave(keyConfig: Data()).reference, keyLifetime: keyLifetime, protocolClasses: [StubProtocol.self]
        )
    }

    func respond(to request: URLRequest, body: Data) -> Response {
        locked { _requests.append((request, body)) }
        if let response = override?(request) { return response }
        switch request.url!.path {
        case "/.well-known/hpke-keys":
            return Response(headers: ["Content-Type": "application/ohttp-keys"], chunks: [server.configBytes])
        case "/v1/ehbp/attestation":
            return Response(headers: ["Content-Type": "application/json"], chunks: [attestation()])
        default:
            return seal(request, body)
        }
    }

    func seal(_ request: URLRequest, _ body: Data, status: Int = 200, finish: Bool = true) -> Response {
        let key = request.value(forHTTPHeaderField: "Ehbp-Encapsulated-Key")
        guard let opened = try? server.decryptFullRequest(encapsulatedKeyHeaderValues: key.map { [$0] } ?? [], encryptedBody: body) else {
            return Response(status: 422, headers: ["Content-Type": "application/problem+json"],
                            chunks: [Data(#"{"type":"urn:ietf:params:ehbp:error:key-config","title":"stale"}"#.utf8)])
        }
        var (nonce, encryptor) = try! opened.responseContext.makeResponseEncryptor()
        var chunks = reply.map { try! encryptor.sealFrame($0) }
        if finish, let end = try! encryptor.finish() { chunks.append(end) }
        return Response(status: status, headers: chatHeaders.merging(["Ehbp-Response-Nonce": nonce]) { $1 }, chunks: chunks)
    }
}

final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var servers: [String: FakeMalibu] = [:]
    /// Requests to any host but a fake Malibu, such as a followed redirect.
    nonisolated(unsafe) static var strayRequests = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = Bytes(repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        guard let server = Self.servers[request.url!.host!] else {
            Self.strayRequests += 1
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let answer = server.respond(to: request, body: body)
        if let error = answer.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
        if (300..<400).contains(answer.status), let target = answer.headers["Location"].flatMap(URL.init(string:)) {
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in answer.chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class PrivateChatClientTests: XCTestCase {
    private let prompt = "my secret prompt"
    private var malibu: FakeMalibu!
    private static let digest = String(repeating: "ab", count: 32)
    private static let evidence = Data((": malibu-upstream-evidence sha256:" + digest + "\n\n").utf8)

    override func setUp() {
        malibu = FakeMalibu()
        StubProtocol.strayRequests = 0
    }

    private func body(stream: Bool? = true, model: String = "test-model") -> Data {
        var json: [String: Any] = ["model": model, "messages": [["role": "user", "content": prompt]], "max_tokens": 64]
        json["stream"] = stream
        return try! JSONSerialization.data(withJSONObject: json)
    }

    private func read(_ reply: PrivateReply) async throws -> String {
        var data = Data()
        for try await chunk in reply.body { data.append(chunk) }
        return String(decoding: data, as: UTF8.self)
    }

    private func sendError(_ client: PrivateChatClient, _ body: Data? = nil, line: UInt = #line) async -> PrivateChatError? {
        do {
            _ = try await client.send(body ?? self.body())
            XCTFail("send succeeded", line: line)
        } catch {
            if let error = error as? PrivateChatError { return error }
            XCTFail("unexpected error \(error)", line: line)
        }
        return nil
    }

    private func assertNothingSent(line: UInt = #line) {
        XCTAssertTrue(malibu.chats.isEmpty, "a chat request left the device", line: line)
        for (request, body) in malibu.requests {
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), line: line)
            XCTAssertTrue(body.isEmpty, line: line)
        }
    }

    func testEncryptsToTheVerifiedEnclave() async throws {
        malibu.reply = [Self.evidence, Data("data: hello\n\n".utf8), Data("data: [DONE]\n\n".utf8)]
        let client = try malibu.client()
        let reply = try await client.send(body())
        XCTAssertEqual(reply.modelHost, .attested(evidenceSHA256: Self.digest))
        XCTAssertEqual(reply.enclave.keyConfigSHA256, hexString(sha256(malibu.server.configBytes)))
        let text = try await read(reply)
        XCTAssertTrue(text.hasSuffix("data: hello\n\ndata: [DONE]\n\n"))

        let chat = try XCTUnwrap(malibu.chats.first)
        XCTAssertNil(chat.body.range(of: Data(prompt.utf8)))
        let opened = try malibu.server.decryptFullRequest(
            encapsulatedKeyHeaderValues: [chat.request.value(forHTTPHeaderField: "Ehbp-Encapsulated-Key")!], encryptedBody: chat.body)
        XCTAssertNotNil(opened.plaintext.range(of: Data(prompt.utf8)))
        XCTAssertEqual(chat.request.value(forHTTPHeaderField: "X-Malibu-Model"), "test-model")
        XCTAssertEqual(chat.request.value(forHTTPHeaderField: "X-Malibu-Stream"), "true")
        XCTAssertEqual(chat.request.value(forHTTPHeaderField: "X-Malibu-Max-Tokens"), "64")
        XCTAssertEqual(malibu.requests.prefix(2).map { $0.request.url!.query }, ["model=test-model", "model=test-model"])
    }

    func testVerifiesOnceWithinTheKeyLifetimeAndAgainAfterIt() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let client = try malibu.client()
        for _ in 0..<3 { _ = try await read(client.send(body())) }
        XCTAssertEqual(malibu.requests.count, 5)
        let shortLived = try malibu.client(keyLifetime: .zero)
        for _ in 0..<2 { _ = try await read(shortLived.send(body())) }
        XCTAssertEqual(malibu.requests.count, 5 + 6)
    }

    func testConcurrentSendsShareOneVerification() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let client = try malibu.client(), body = body()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { for try await _ in try await client.send(body).body {} } }
            try await group.waitForAll()
        }
        XCTAssertEqual(malibu.requests.count - malibu.chats.count, 2)
    }

    func testVerifySendsNoPromptAndNoKey() async throws {
        let result = await (try malibu.client()).verify()
        guard case .verified = result else { return XCTFail("\(result)") }
        XCTAssertEqual(malibu.requests.count, 2)
        assertNothingSent()
    }

    func testSendsNothingWhenTheEnclaveFailsACheck() async throws {
        let changes: [(EnclaveCheck, (inout FakeEnclave) -> Void)] = [
            (.enclavePolicy, { $0.tdAttributes[0] = 1 }),
            (.imageMeasurements, { $0.mrtd[0] ^= 1 }),
            (.appIdentity, { $0.events[3].payload[0] ^= 1 }),
            (.keyBinding, { $0.keyConfig = Data("other".utf8) }),
            (.quoteSignature, { $0.forgedSigner.quote = true }),
        ]
        for (check, change) in changes {
            malibu = FakeMalibu()
            change(&malibu.enclave)
            let client = try malibu.client()
            guard case .enclaveNotVerified(let failure)? = await sendError(client) else { return XCTFail("\(check)") }
            XCTAssertEqual(failure.check, check)
            XCTAssertFalse(failure.isUnreachable)
            let verification = await client.verify()
            XCTAssertEqual(verification, .failed(failure))
            assertNothingSent()
        }
    }

    func testSendsNothingWhenEvidenceCannotBeFetched() async throws {
        typealias Response = FakeMalibu.Response
        let config = malibu.server.configBytes
        let keys = "/.well-known/hpke-keys", attestation = "/v1/ehbp/attestation"
        let cases: [(String, Response, EnclaveCheck, Bool)] = [
            (keys, Response(error: URLError(.notConnectedToInternet)), .keyDiscovery, true),
            (keys, Response(status: 503), .keyDiscovery, true),
            (keys, Response(status: 302, headers: ["Location": "https://elsewhere.test/"]), .keyDiscovery, true),
            (keys, Response(headers: ["Content-Type": "text/html"], chunks: [config]), .keyDiscovery, false),
            (keys, Response(headers: ["Content-Type": "application/ohttp-keys"], chunks: [config + config]), .keyDiscovery, false),
            (keys, Response(headers: ["Content-Type": "application/ohttp-keys"], chunks: [config + [0]]), .keyDiscovery, false),
            (keys, Response(headers: ["Content-Type": "application/ohttp-keys"], chunks: [Data(count: 70_000)]), .keyDiscovery, false),
            (attestation, Response(status: 404), .attestationFetch, true),
            (attestation, Response(headers: ["Content-Type": "application/json"], chunks: [Data(count: 600_000)]), .attestationFetch, false),
            (attestation, Response(headers: ["Content-Type": "application/json"], chunks: [Data("{}".utf8)]), .keyBinding, false),
        ]
        for (path, response, check, unreachable) in cases {
            malibu.override = { $0.url!.path == path ? response : nil }
            guard case .enclaveNotVerified(let failure)? = await sendError(try malibu.client()) else { return XCTFail("\(check)") }
            XCTAssertEqual(failure.check, check, failure.detail)
            XCTAssertEqual(failure.isUnreachable, unreachable, failure.detail)
            if response.chunks.first?.count ?? 0 > 60_000 { XCTAssertTrue(failure.detail.hasSuffix("too much data")) }
        }
        XCTAssertEqual(StubProtocol.strayRequests, 0, "a redirect was followed")
        assertNothingSent()
    }

    func testReverifiesWhenTheKeyChanges() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let client = try malibu.client()
        let first = try await client.send(body())
        malibu.rotateKey()
        let second = try await client.send(body())
        XCTAssertNotEqual(first.enclave.keyConfigSHA256, second.enclave.keyConfigSHA256)
        XCTAssertEqual(second.enclave.keyConfigSHA256, hexString(sha256(malibu.server.configBytes)))
        XCTAssertEqual(malibu.requests.map { $0.request.url!.lastPathComponent }, [
            "hpke-keys", "attestation", "completions", "completions", "hpke-keys", "attestation", "completions",
        ])
    }

    func testRefusesASwappedKeyWithoutItsOwnAttestation() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let client = try malibu.client()
        _ = try await client.send(body())
        malibu.rotateKey(attested: false)
        // One copy left, to the key verified before, and the error says so.
        guard case .enclaveChangedAfterSend(let failure)? = await sendError(client) else { return XCTFail() }
        XCTAssertEqual(failure.check, .keyBinding)
        // Nothing the swapped key can read was ever sent, now or on retry.
        guard case .enclaveNotVerified(let again)? = await sendError(client) else { return XCTFail() }
        XCTAssertEqual(again.check, .keyBinding)
        XCTAssertEqual(malibu.chats.count, 2)
        for chat in malibu.chats {
            XCTAssertThrowsError(try malibu.server.decryptFullRequest(
                encapsulatedKeyHeaderValues: [chat.request.value(forHTTPHeaderField: "Ehbp-Encapsulated-Key")!], encryptedBody: chat.body))
        }
    }

    func testGivesUpAfterOneRetry() async throws {
        malibu.override = { [malibu] in
            $0.url!.path.hasSuffix("completions") ? malibu!.seal(URLRequest(url: $0.url!), Data()) : nil
        }
        guard case .keyRejected? = await sendError(try malibu.client()) else { return XCTFail() }
        XCTAssertEqual(malibu.chats.count, 2)
    }

    // MARK: - Sending only to an approved enclave

    private func verifiedEnclave(_ client: PrivateChatClient, line: UInt = #line) async throws -> VerifiedEnclave {
        guard case .verified(let enclave) = await client.verify() else {
            XCTFail("enclave not verified", line: line)
            throw CancellationError()
        }
        return enclave
    }

    private func approvedSendError(_ client: PrivateChatClient, _ approved: VerifiedEnclave, line: UInt = #line) async -> PrivateChatError? {
        do {
            _ = try await client.send(body(), to: approved)
            XCTFail("send succeeded", line: line)
        } catch {
            if let error = error as? PrivateChatError { return error }
            XCTFail("unexpected error \(error)", line: line)
        }
        return nil
    }

    private var paths: [String] { malibu.requests.map { $0.request.url!.lastPathComponent } }

    func testApprovedSendsOnceToTheApprovedEnclave() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let confinement = Bytes(repeating: 0x5c, count: 32)
        malibu.enclave.confinement = confinement
        let client = try malibu.client()
        let enclave = try await verifiedEnclave(client)
        XCTAssertEqual(enclave.confinementHash, hexString(confinement))
        let reply = try await client.send(body(), to: enclave)
        XCTAssertEqual(reply.enclave, enclave)
        _ = try await read(reply)
        XCTAssertEqual(paths, ["hpke-keys", "attestation", "completions"])
        let chat = try XCTUnwrap(malibu.chats.first)
        XCTAssertNoThrow(try malibu.server.decryptFullRequest(
            encapsulatedKeyHeaderValues: [chat.request.value(forHTTPHeaderField: "Ehbp-Encapsulated-Key")!], encryptedBody: chat.body))
    }

    /// After the key lifetime the re-check may accept another attestation for
    /// the same key: a different confinement hash or release is refused.
    func testApprovedRefusesTheSameKeyWithAnotherIdentity() async throws {
        let next = String(repeating: "33", count: 32)
        let changes: [(String, (inout FakeEnclave) -> Void)] = [
            ("confinement", { $0.confinement = Bytes(repeating: 0x7e, count: 32) }),
            ("release", { $0.events[4].payload = hexBytes(next)! }),
        ]
        for (label, change) in changes {
            malibu = FakeMalibu()
            let client = try malibu.client(keyLifetime: .zero, allowed: [FakeMalibu.release, next])
            let approved = try await verifiedEnclave(client)
            change(&malibu.enclave)
            guard case .requiredKeyNotCurrent(let current)? = await approvedSendError(client, approved) else {
                return XCTFail(label)
            }
            XCTAssertEqual(current.keyConfigSHA256, approved.keyConfigSHA256, label)
            XCTAssertFalse(current.isSameEnclave(as: approved), label)
            assertNothingSent()
        }
    }

    func testApprovedSendsNothingWhenTheKeyChanged() async throws {
        let stale = try malibu.client(keyLifetime: .zero)
        let checked = try await verifiedEnclave(stale)
        malibu.rotateKey()
        guard case .requiredKeyNotCurrent(let rotated)? = await approvedSendError(stale, checked) else { return XCTFail() }
        XCTAssertEqual(rotated.keyConfigSHA256, hexString(sha256(malibu.server.configBytes)))
        assertNothingSent()
    }

    /// Another task re-verifies between the caller's policy check and `send`.
    func testApprovedChecksTheEnclaveVerifiedAtSendTime() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let client = try malibu.client()
        let approved = try await verifiedEnclave(client)
        // The same enclave verified again (only `verifiedAt` differs) still passes.
        let again = try await verifiedEnclave(client)
        XCTAssertTrue(again.isSameEnclave(as: approved))
        _ = try await read(client.send(body(), to: approved))
        XCTAssertEqual(malibu.chats.count, 1)
        // A concurrent re-check that now sees another confinement hash replaces
        // the cached key; the approved send refuses it.
        malibu.enclave.confinement = Bytes(repeating: 0x42, count: 32)
        async let concurrent = client.verify()
        let changed = try await verifiedEnclave(client)
        _ = await concurrent
        XCTAssertNotEqual(changed.confinementHash, approved.confinementHash)
        guard case .requiredKeyNotCurrent(let current)? = await approvedSendError(client, approved) else { return XCTFail() }
        XCTAssertEqual(current.confinementHash, changed.confinementHash)
        XCTAssertEqual(malibu.chats.count, 1)
    }

    /// The quote the caller appraised is the one `send(_:to:)` pins: the same
    /// key re-quoted is refused until the new quote is approved.
    func testApprovedRefusesTheSameEnclaveWithAnotherQuote() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let client = try malibu.client(keyLifetime: .zero)
        let approved = try await verifiedEnclave(client)
        let served = try JSONSerialization.jsonObject(with: malibu.attestation()) as! [String: Any]
        XCTAssertEqual(approved.tdxQuote, Data(hexBytes(served["quote"] as! String)!))
        // Re-verified with the same quote: still the approved enclave.
        let again = try await verifiedEnclave(client)
        XCTAssertEqual(again.tdxQuote, approved.tdxQuote)
        XCTAssertTrue(again.isSameEnclave(as: approved))

        malibu.requote()
        guard case .requiredKeyNotCurrent(let current)? = await approvedSendError(client, approved) else { return XCTFail() }
        XCTAssertEqual(current.keyConfigSHA256, approved.keyConfigSHA256)
        XCTAssertEqual(current.composeHash, approved.composeHash)
        XCTAssertNotEqual(current.tdxQuote, approved.tdxQuote)
        XCTAssertFalse(current.isSameEnclave(as: approved))
        assertNothingSent()
        // Recovery: only the quote differs, so the caller re-appraises the new
        // quote and sends to the enclave it now carries.
        XCTAssertTrue(current.differsOnlyByQuote(from: approved))
        _ = try await read(client.send(body(), to: current))
        XCTAssertEqual(malibu.chats.count, 1)
    }

    func testApprovedNeverReencryptsAfterTheEnclaveRefusesTheKey() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let client = try malibu.client()
        let approved = try await verifiedEnclave(client)
        malibu.rotateKey()
        guard case .requiredKeyRefused? = await approvedSendError(client, approved) else { return XCTFail() }
        XCTAssertEqual(paths, ["hpke-keys", "attestation", "completions"])
        // The one copy is sealed to the approved key, which the new key cannot open.
        let chat = try XCTUnwrap(malibu.chats.first)
        XCTAssertThrowsError(try malibu.server.decryptFullRequest(
            encapsulatedKeyHeaderValues: [chat.request.value(forHTTPHeaderField: "Ehbp-Encapsulated-Key")!], encryptedBody: chat.body))
        // The refused key is forgotten: the next send fetches the key and the
        // attestation again, and refuses the new enclave until it is approved.
        guard case .requiredKeyNotCurrent(let current)? = await approvedSendError(client, approved) else { return XCTFail() }
        XCTAssertEqual(paths, ["hpke-keys", "attestation", "completions", "hpke-keys", "attestation"])
        XCTAssertEqual(malibu.chats.count, 1)
        _ = try await read(client.send(body(), to: current))
        XCTAssertEqual(malibu.chats.count, 2)
    }

    func testRejectsInvalidRequestsBeforeAnyTraffic() async throws {
        let client = try malibu.client()
        for bad in [Data(), Data("[]".utf8), Data("{}".utf8), body(model: "other"), Data(#"{"model":"test-model","stream":1}"#.utf8)] {
            guard case .invalidRequest? = await sendError(client, bad) else { return XCTFail(String(decoding: bad, as: UTF8.self)) }
        }
        XCTAssertTrue(malibu.requests.isEmpty)
        let allowed = try AllowedReleases([FakeMalibu.release]), revoked = try RevocationList(version: 1, revoked: [])
        for model in ["", "a b", "a&model=b", "a\r\nX: y", String(repeating: "a", count: 257)] {
            XCTAssertThrowsError(try PrivateChatClient(model: model, apiKey: "k", allowedReleases: allowed, revocations: revoked), model)
        }
        for key in ["", "a b", "a\nb", "é"] {
            XCTAssertThrowsError(try PrivateChatClient(model: "m", apiKey: key, allowedReleases: allowed, revocations: revoked), key)
        }
        XCTAssertThrowsError(try PrivateChatClient(
            model: "m", apiKey: "k", allowedReleases: allowed, revocations: revoked, origin: URL(string: "http://api.malibu.tech")!
        ))
    }

    func testRefusesRepliesTheEnclaveDidNotEncrypt() async throws {
        malibu.override = {
            $0.url!.path.hasSuffix("completions") ? .init(headers: ["Content-Type": "text/event-stream"], chunks: [Self.evidence]) : nil
        }
        guard case .invalidReply? = await sendError(try malibu.client()) else { return XCTFail() }
        malibu.override = {
            $0.url!.path.hasSuffix("completions") ? .init(status: 307, headers: ["Location": "https://elsewhere.test/"]) : nil
        }
        guard case .invalidReply? = await sendError(try malibu.client()) else { return XCTFail() }
        XCTAssertEqual(StubProtocol.strayRequests, 0, "a redirect was followed")
    }

    func testReportsServerErrorsAndWhoWroteThem() async throws {
        malibu.override = { $0.url!.path.hasSuffix("completions") ? .init(status: 429, headers: ["Retry-After": "7"], chunks: [Data(repeating: 0x61, count: 70_000)]) : nil }
        guard case .server(let error)? = await sendError(try malibu.client()) else { return XCTFail() }
        XCTAssertEqual(error, ServerError(status: 429, body: Data(repeating: 0x61, count: 65_536), isBodyFromEnclave: false, retryAfterSeconds: 7))
        malibu.reply = [Data("busy".utf8)]
        malibu.override = { [malibu] in
            guard $0.url!.path.hasSuffix("completions") else { return nil }
            return malibu!.seal($0, malibu!.chats.last!.body, status: 503)
        }
        guard case .server(let sealed)? = await sendError(try malibu.client()) else { return XCTFail() }
        XCTAssertEqual(sealed, ServerError(status: 503, body: Data("busy".utf8), isBodyFromEnclave: true, retryAfterSeconds: nil))
        XCTAssertFalse("\(PrivateChatError.server(sealed))".contains("busy"))

        // A made-up nonce does not turn a stranger's text into the enclave's.
        malibu.override = {
            guard $0.url!.path.hasSuffix("completions") else { return nil }
            return .init(status: 402, headers: ["Ehbp-Response-Nonce": String(repeating: "ab", count: 32), "Retry-After": "-1"],
                         chunks: [Data("forged text that is long enough".utf8)])
        }
        guard case .server(let forged)? = await sendError(try malibu.client()) else { return XCTFail() }
        XCTAssertEqual(forged, ServerError(status: 402, body: Data(), isBodyFromEnclave: false, retryAfterSeconds: nil))
    }

    func testReportsATruncatedReply() async throws {
        malibu.reply = [Self.evidence, Data("data: half".utf8)]
        malibu.override = { [malibu] in
            guard $0.url!.path.hasSuffix("completions") else { return nil }
            return malibu!.seal($0, malibu!.chats.last!.body, finish: false)
        }
        let reply = try await (try malibu.client()).send(body())
        do {
            _ = try await read(reply)
            XCTFail("a cut reply looked complete")
        } catch PrivateChatError.invalidReply {}

        malibu.reply = [Data("{}".utf8)]
        guard case .invalidReply? = await sendError(try malibu.client(), body(stream: false)) else { return XCTFail() }
    }

    func testModelHostLabelForStreams() async throws {
        let tls = "v=1; ehbp=rfc9458; attestation=client-verify; upstream=tls-unmeasured"
        let gpu = malibu.chatHeaders["X-Malibu-TEE"]!
        let evidence = Self.evidence, event = Data("data: x\n\n".utf8)
        let attested = ModelHostAttestation.attested(evidenceSHA256: Self.digest)
        func text(_ string: String) -> Data { Data(string.utf8) }
        let cases: [(String, String?, String?, [Data], ModelHostAttestation)] = [
            ("evidence", gpu, nil, [evidence, event], attested),
            ("matching header", gpu, "sha256:" + Self.digest, [evidence, event], attested),
            ("evidence in small frames", gpu, nil, evidence.map { Data([$0]) } + [event], attested),
            ("no evidence", gpu, "sha256:" + Self.digest, [event], .notAttested(.evidenceMissing)),
            ("evidence not first", gpu, nil, [event, evidence], .notAttested(.evidenceMissing)),
            ("evidence after a blank line", gpu, nil, [text("\n"), evidence], .notAttested(.evidenceMissing)),
            ("uppercase digest", gpu, nil, [text(": malibu-upstream-evidence sha256:" + Self.digest.uppercased() + "\n\n")], .notAttested(.evidenceMissing)),
            ("cut event", gpu, nil, [evidence.dropLast()], .notAttested(.evidenceMissing)),
            ("other evidence", gpu, "sha256:" + String(repeating: "cd", count: 32), [evidence, event], .notAttested(.evidenceMismatch)),
            ("tls", tls, nil, [evidence, event], .notAttested(.upstreamUnmeasured)),
            ("no header", nil, nil, [evidence, event], .notAttested(.headerMissingOrUnknown)),
            ("new value", "v=1; upstream=moon", nil, [evidence, event], .notAttested(.headerMissingOrUnknown)),
        ]
        for (name, tee, header, chunks, expected) in cases {
            malibu.chatHeaders = [:]
            malibu.chatHeaders["X-Malibu-TEE"] = tee
            malibu.chatHeaders["X-Malibu-Upstream-Evidence"] = header
            malibu.reply = chunks
            let reply = try await (try malibu.client()).send(body())
            XCTAssertEqual(reply.modelHost, expected, name)
            let received = try await read(reply)
            XCTAssertEqual(received, String(decoding: chunks.reduce(Data(), +), as: UTF8.self), name)
        }
    }

    /// The answer is defined for streaming replies only.
    func testJSONRepliesNeverCountAsAttested() async throws {
        let json = #"{"malibu_upstream_evidence":"sha256:\#(Self.digest)"}"#
        for text in [json, String(decoding: Self.evidence, as: UTF8.self)] {
            malibu.reply = [Data(text.utf8)]
            let reply = try await (try malibu.client()).send(body(stream: nil))
            XCTAssertEqual(reply.modelHost, .notAttested(.replyNotStreamed))
            let received = try await read(reply)
            XCTAssertEqual(received, text)
        }
    }

    func testRefusesAnAlteredReply() async throws {
        malibu.reply = [Self.evidence, Data("data: x\n\n".utf8)]
        malibu.override = { [malibu] in
            guard $0.url!.path.hasSuffix("completions") else { return nil }
            var response = malibu!.seal($0, malibu!.chats.last!.body)
            response.chunks[1][response.chunks[1].count - 1] ^= 1
            return response
        }
        let reply = try await (try malibu.client()).send(body())
        do {
            _ = try await read(reply)
            XCTFail("an altered reply was accepted")
        } catch PrivateChatError.invalidReply {}
    }

    /// A cancelled reader must not mistake a partial reply for a whole one.
    func testCancellationIsNotTheEndOfAReply() async throws {
        malibu.reply = [Self.evidence, Data("data: x\n\n".utf8), Data("data: y\n\n".utf8)]
        let client = try malibu.client(), body = body()
        let reading = Task {
            for try await _ in try await client.send(body).body { withUnsafeCurrentTask { $0?.cancel() } }
        }
        do {
            try await reading.value
            XCTFail("a cancelled stream looked complete")
        } catch is CancellationError {}

        // The unread rest is lost, so another task must not see a normal end.
        let reply = try await client.send(body)
        let first = Task {
            for try await _ in reply.body { withUnsafeCurrentTask { $0?.cancel() } }
        }
        _ = await first.result
        do {
            for try await _ in reply.body {}
            XCTFail("a second read looked complete")
        } catch PrivateChatError.invalidReply {}

        let sending = OSAllocatedUnfairLock<Task<PrivateReply, Error>?>(initialState: nil)
        malibu.override = { [malibu] in
            guard $0.url!.path.hasSuffix("completions") else { return nil }
            sending.withLock { $0 }?.cancel()
            return malibu!.seal($0, malibu!.chats.last!.body)
        }
        let whole = self.body(stream: false)
        _ = await client.verify()
        let task = sending.withLock { slot in
            let task = Task { try await client.send(whole) }
            slot = task
            return task
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled request returned a reply")
        } catch is CancellationError {}
    }

    func testRequestsDoNotDescribeTheDevice() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        _ = try await read(try malibu.client().send(body()))
        XCTAssertEqual(malibu.requests.count, 3)
        for (request, _) in malibu.requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Malibu")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "")
        }
    }

    /// What the system itself adds on the wire, which a URLProtocol stub
    /// cannot see. Plain HTTP/1.1 only: an HTTPS (HTTP/2) capture belongs in
    /// the app's release checks.
    func testWireHeadersNameOnlyMalibu() async throws {
        let server = try await HeaderCapture.start()
        defer { server.stop() }
        let session = URLSession(configuration: PrivateChatClient.sessionConfiguration(protocolClasses: nil))
        defer { session.invalidateAndCancel() }
        _ = try await session.data(from: URL(string: "http://127.0.0.1:\(server.port)/")!)
        let head = try XCTUnwrap(server.requests.first).lowercased()
        let lines = head.split(separator: "\r\n").map(String.init)
        XCTAssertTrue(lines.contains("user-agent: malibu"), head)
        XCTAssertFalse(head.contains("cfnetwork") || head.contains("darwin"), head)
        let language = lines.filter { $0.hasPrefix("accept-language:") }
        XCTAssertTrue(language.allSatisfy { $0.dropFirst("accept-language:".count).trimmingCharacters(in: .whitespaces).isEmpty }, head)
    }

    // MARK: - Allowed and revoked releases

    func testRefusesAReleaseNotOnTheList() async throws {
        for allowed in [[], [String(repeating: "22", count: 32)]] {
            malibu = FakeMalibu()
            let client = try malibu.client(allowed: allowed)
            let verification = await client.verify()
            guard case .failed(let failure) = verification else { return XCTFail("\(allowed)") }
            XCTAssertEqual(failure.check, .notOnList)
            XCTAssertEqual(failure.composeHash, FakeMalibu.release)
            XCTAssertFalse(failure.isUnreachable)
            guard case .enclaveNotVerified(let sent)? = await sendError(client) else { return XCTFail() }
            XCTAssertEqual(sent, failure)
            assertNothingSent()
        }
    }

    func testRefusesARevokedReleaseEvenIfListed() async throws {
        for allowed in [[FakeMalibu.release], []] {
            malibu = FakeMalibu()
            let client = try malibu.client(allowed: allowed, revoked: [FakeMalibu.release.uppercased()])
            guard case .enclaveNotVerified(let failure)? = await sendError(client) else { return XCTFail() }
            XCTAssertEqual(failure.check, .revokedRelease)
            XCTAssertEqual(failure.composeHash, FakeMalibu.release)
            let verification = await client.verify()
            XCTAssertEqual(verification, .failed(failure))
            assertNothingSent()
        }
    }

    /// The five-minute re-check applies both lists to whatever runs then.
    func testRefreshRefusesANewReleaseNotOnTheList() async throws {
        let next = String(repeating: "33", count: 32)
        for (revoked, check) in [([String](), EnclaveCheck.notOnList), ([next], .revokedRelease)] {
            malibu = FakeMalibu()
            malibu.reply = [Data("data: x\n\n".utf8)]
            // In the revoked case the new release is also allowed: revoked still wins.
            let client = try malibu.client(keyLifetime: .zero, allowed: [FakeMalibu.release] + revoked, revoked: revoked)
            _ = try await read(client.send(body()))
            malibu.enclave.events[4].payload = hexBytes(next)!
            guard case .enclaveNotVerified(let failure)? = await sendError(client) else { return XCTFail("\(check)") }
            XCTAssertEqual(failure.check, check)
            XCTAssertEqual(failure.composeHash, next)
            XCTAssertEqual(malibu.chats.count, 1, "a request left after the release changed")
        }
    }

    /// A key change during `send` re-checks the new release before encrypting again.
    func testKeyChangeRefusesANewReleaseNotOnTheList() async throws {
        let next = String(repeating: "44", count: 32)
        for (revoked, check) in [([String](), EnclaveCheck.notOnList), ([next], .revokedRelease)] {
            malibu = FakeMalibu()
            malibu.reply = [Data("data: x\n\n".utf8)]
            let client = try malibu.client(allowed: [FakeMalibu.release] + revoked, revoked: revoked)
            _ = try await read(client.send(body()))
            malibu.rotateKey()
            malibu.enclave.events[4].payload = hexBytes(next)!
            guard case .enclaveChangedAfterSend(let failure)? = await sendError(client) else { return XCTFail("\(check)") }
            XCTAssertEqual(failure.check, check)
            XCTAssertEqual(failure.composeHash, next)
            // The second request went to the old key, which the new enclave cannot read; none followed.
            XCTAssertEqual(malibu.chats.count, 2)
            let last = try XCTUnwrap(malibu.chats.last)
            XCTAssertThrowsError(try malibu.server.decryptFullRequest(
                encapsulatedKeyHeaderValues: [last.request.value(forHTTPHeaderField: "Ehbp-Encapsulated-Key")!], encryptedBody: last.body))
        }
    }

    func testAnInvalidatedClientRefusesEverything() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let client = try malibu.client(revoked: [String(repeating: "55", count: 32)])
        XCTAssertEqual(client.revocations, try RevocationList(version: 1, revoked: [String(repeating: "55", count: 32)]))
        XCTAssertEqual(client.allowedReleases, try AllowedReleases([FakeMalibu.release]))
        _ = try await read(client.send(body()))
        let before = malibu.requests.count
        await client.invalidate()
        guard case .invalidRequest? = await sendError(client) else { return XCTFail() }
        guard case .failed = await client.verify() else { return XCTFail() }
        XCTAssertEqual(malibu.requests.count, before)
    }

    /// `invalidate()` during a check in flight leaves no usable key.
    func testInvalidateDuringAVerificationInFlight() async throws {
        malibu.reply = [Data("data: x\n\n".utf8)]
        let client = try malibu.client()
        malibu.override = { request in
            guard request.url!.path == "/v1/ehbp/attestation" else { return nil }
            let done = DispatchSemaphore(value: 0)
            Task { await client.invalidate(); done.signal() }
            XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
            return nil
        }
        _ = await sendError(client)
        malibu.override = nil
        guard case .invalidRequest? = await sendError(client) else { return XCTFail() }
        XCTAssertTrue(malibu.chats.isEmpty)
    }

    func testReleaseListsRejectWhatIsNotAHash() throws {
        for bad in ["", "11", String(repeating: "1", count: 63), String(repeating: "g", count: 64), String(repeating: "1", count: 65), " " + String(repeating: "1", count: 63)] {
            XCTAssertThrowsError(try AllowedReleases([bad]), bad)
            XCTAssertThrowsError(try RevocationList(version: 1, revoked: [bad]), bad)
        }
        XCTAssertThrowsError(try RevocationList(version: 0, revoked: []))
        let mixed = String(repeating: "aB", count: 32)
        XCTAssertTrue(try AllowedReleases([mixed]).contains(mixed.lowercased()))
        XCTAssertEqual(try AllowedReleases([mixed]).composeHashes, [mixed.lowercased()])
        XCTAssertFalse(try AllowedReleases([]).contains(FakeMalibu.release))
    }

    func testTEEHeader() {
        XCTAssertEqual(TEEHeader("upstream=gpu-tee-attested;v=1; later=yes")?.upstream, .gpuTEEAttested)
        XCTAssertEqual(TEEHeader("v=1; ehbp=none; attestation=none; upstream=tls-unmeasured")?.fields["ehbp"], "none")
        XCTAssertEqual(TEEHeader("v=1")?.upstream, .unknown)
        // Two merged headers must not add up to a stronger claim.
        XCTAssertNil(TEEHeader("v=1; upstream=tls-unmeasured, v=1; upstream=gpu-tee-attested"))
        for bad in ["", "v=2; upstream=gpu-tee-attested", "upstream=gpu-tee-attested", "v=1; upstream", "v=1;"] {
            XCTAssertNil(TEEHeader(bad), bad)
        }
    }
}

/// Checks the enclave Malibu runs right now. Sends no prompt and no API key.
/// Opt-in, so a network or service problem cannot fail other work.
final class LiveEnclaveTests: XCTestCase {
    func testProductionEnclave() async throws {
        guard let model = ProcessInfo.processInfo.environment["MALIBU_LIVE_MODEL"] else {
            throw XCTSkip("MALIBU_LIVE_MODEL is not set")
        }
        // MALIBU_LIVE_RELEASE: comma-separated allowed compose hashes. Without
        // it the test is skipped after every check but the list passed, and
        // names the release that is running.
        let releases = ProcessInfo.processInfo.environment["MALIBU_LIVE_RELEASE"]
        let client = try PrivateChatClient(
            model: model, apiKey: "unused",
            allowedReleases: AllowedReleases(releases.map { $0.split(separator: ",").map(String.init) } ?? []),
            revocations: RevocationList(version: 1, revoked: [])
        )
        switch await client.verify() {
        case .verified(let enclave): print("live enclave verified: key \(enclave.keyConfigSHA256), release \(enclave.composeHash)")
        case .failed(let failure) where releases == nil && failure.check == .notOnList:
            throw XCTSkip("every check but the list passed; MALIBU_LIVE_RELEASE is not set; running release \(failure.composeHash ?? "?")")
        case .failed(let failure): XCTFail("\(failure.check): \(failure.detail)")
        }
    }
}
