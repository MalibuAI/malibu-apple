import Foundation
internal import MalibuEHBP
import os

/// Sends chat completions that only Malibu's enclave can read.
///
/// Before the first request, and again every five minutes or when the enclave's
/// key changes, the client fetches the enclave's key and hardware attestation,
/// verifies them on this device, checks that the running release is on the
/// app's allowed list and not revoked, and encrypts to exactly that key. If any check
/// fails, `send` throws and nothing is encrypted or sent to that key. There is no
/// option to skip a check and no plaintext fallback.
///
/// Malibu's gateway still sees the account, the model, whether the reply
/// streams, the token limit, and message sizes and timing.
public actor PrivateChatClient {
    public nonisolated let model: String

    private struct VerifiedKey {
        let identity: EHBPIdentity
        let enclave: VerifiedEnclave
        let expiresAt: ContinuousClock.Instant
    }

    static let productionOrigin = URL(string: "https://api.malibu.tech")!
    static let keyLifetime: Duration = .seconds(300)
    static let maxReplyBytes = 32 * 1024 * 1024
    static let maxErrorBytes = 64 * 1024
    private static let chatPath = "/v1/chat/completions"

    private let apiKey: String
    private let origin: URL
    private let root: PCKCertificate
    private let reference: EnclaveReference
    /// The releases this client accepts, as given at creation.
    public nonisolated let allowedReleases: AllowedReleases
    /// The revocation list this client enforces, as given at creation.
    public nonisolated let revocations: RevocationList
    private let keyLifetime: Duration
    /// Key and attestation requests: small, so bounded in total time.
    private let discoverySession: URLSession
    private let chatSession: URLSession

    private var verifiedKey: VerifiedKey?
    private var verification: Task<VerifiedKey, Error>?
    private var isInvalidated = false

    /// - Parameters:
    ///   - model: The model every request of this client uses. Each model can
    ///     have its own enclave, so use one client per model.
    ///   - apiKey: The buyer's Malibu API key.
    ///   - allowedReleases: The enclave releases this app trusts. Every check,
    ///     including the client's own re-checks, refuses any other release.
    ///   - revocations: Releases refused even if `allowedReleases` names them.
    ///     To apply a newer list, make a new client.
    public init(model: String, apiKey: String, allowedReleases: AllowedReleases, revocations: RevocationList) throws {
        try self.init(
            model: model, apiKey: apiKey, allowedReleases: allowedReleases, revocations: revocations,
            origin: Self.productionOrigin
        )
    }

    /// Tests replace the origin, network stack, root and reference values here.
    init(
        model: String,
        apiKey: String,
        allowedReleases: AllowedReleases,
        revocations: RevocationList,
        origin: URL,
        root: PCKCertificate = .intelRoot,
        reference: EnclaveReference = .malibuProduction,
        keyLifetime: Duration = PrivateChatClient.keyLifetime,
        protocolClasses: [AnyClass]? = nil
    ) throws {
        guard (1...256).contains(model.utf8.count), model.utf8.allSatisfy(Self.isModelCharacter) else {
            throw PrivateChatError.invalidRequest("model name is not valid")
        }
        guard !apiKey.isEmpty, apiKey.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw PrivateChatError.invalidRequest("API key is not valid")
        }
        guard origin.scheme == "https" else {
            throw PrivateChatError.invalidRequest("Malibu must be reached over HTTPS")
        }
        self.model = model
        self.apiKey = apiKey
        self.origin = origin
        self.root = root
        self.reference = reference
        self.allowedReleases = allowedReleases
        self.revocations = revocations
        self.keyLifetime = keyLifetime

        let configuration = Self.sessionConfiguration(protocolClasses: protocolClasses)
        // The enclave can take minutes to send the first token.
        configuration.timeoutIntervalForRequest = 300
        chatSession = URLSession(configuration: configuration)
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        discoverySession = URLSession(configuration: configuration)
    }

    /// No cache, cookies or stored credentials. The system's default headers
    /// name the app, its version, the OS and the user's languages; these name
    /// only Malibu. The system adds its own `Accept-Language` when none is set,
    /// so an empty one is sent instead.
    static func sessionConfiguration(protocolClasses: [AnyClass]?) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Keep the empty Accept-Language: without it the system sends the user's languages.
        configuration.httpAdditionalHeaders = ["User-Agent": "Malibu", "Accept-Language": ""]
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        return configuration
    }

    deinit {
        chatSession.finishTasksAndInvalidate()
        discoverySession.finishTasksAndInvalidate()
    }

    /// Forgets the verified key and refuses every later `verify` and `send`.
    /// Call it on a client being replaced, for example by one made with a
    /// newer revocation list, so nothing still holding it can use the old
    /// lists. A reply already being read is not stopped.
    public func invalidate() {
        isInvalidated = true
        verifiedKey = nil
        verification?.cancel()
    }

    /// Checks the enclave now, sending no prompt and no API key. Use it to show
    /// the result before the user types.
    public func verify() async -> EnclaveVerification {
        guard !isInvalidated else { return .failed(Self.invalidatedFailure) }
        do {
            return .verified(try await refreshKey().enclave)
        } catch {
            return .failed(Self.checkFailure(error))
        }
    }

    /// Verifies the enclave if needed, encrypts `body` to its verified key and
    /// sends it.
    ///
    /// - Parameter body: An OpenAI chat completions request as JSON. Its `model`
    ///   must be this client's model.
    /// - Returns: The decrypted reply. `modelHost` can be `.attested` only for a
    ///   streaming request, and is known before the first event is delivered.
    /// - Throws: `PrivateChatError`, or `CancellationError`.
    public func send(_ body: Data) async throws -> PrivateReply {
        guard !isInvalidated else { throw PrivateChatError.invalidRequest("this client was invalidated") }
        let request = try ChatRequest(body, model: model)
        var key = try await currentKey()
        do {
            return try await send(request, to: key)
        } catch let error as EHBPError where error.code == .keyConfigMismatch {
            // The enclave restarted with a new key and could not read the
            // request. Verify the new key, then encrypt again, once.
            do {
                key = try await replacement(for: key)
            } catch PrivateChatError.enclaveNotVerified(let failure) {
                throw PrivateChatError.enclaveChangedAfterSend(failure)
            }
        } catch {
            throw PrivateChatError.wrapping(error)
        }
        do {
            return try await send(request, to: key)
        } catch {
            throw PrivateChatError.wrapping(error)
        }
    }

    /// Like `send(_:)`, but encrypts `body` only to the enclave `approved`
    /// names, and never encrypts it again to another one.
    ///
    /// Use it when the app runs its own policy on a `VerifiedEnclave` (from
    /// `verify()`) before sending: the prompt can then reach only the enclave
    /// that policy accepted. The enclave this client verifies at send time must
    /// match `approved` in every field but `verifiedAt`: key, confinement hash,
    /// app, key provider, release (`composeHash`), measurements and the quote
    /// bytes (`tdxQuote`), so a policy that appraised `approved.tdxQuote`
    /// covers the enclave the prompt goes to. If it does not, check the
    /// enclave `requiredKeyNotCurrent` carries and send to it; when only its
    /// quote differs (`differsOnlyByQuote(from:)`), re-running the policy that
    /// needs the quote is enough.
    ///
    /// - Parameters:
    ///   - body: As for `send(_:)`.
    ///   - approved: The enclave the caller's policy accepted.
    /// - Throws: `PrivateChatError.requiredKeyNotCurrent` when the enclave this
    ///   client verifies now is not `approved`; nothing was sent.
    ///   `PrivateChatError.requiredKeyRefused` when Malibu answers that the
    ///   enclave no longer holds the key; one copy left, encrypted to the
    ///   approved key only. Otherwise as for `send(_:)`.
    public func send(_ body: Data, to approved: VerifiedEnclave) async throws -> PrivateReply {
        guard !isInvalidated else { throw PrivateChatError.invalidRequest("this client was invalidated") }
        let request = try ChatRequest(body, model: model)
        // A local copy: no other task can swap the key this request goes to.
        let key = try await currentKey()
        guard key.enclave.isSameEnclave(as: approved) else {
            throw PrivateChatError.requiredKeyNotCurrent(key.enclave)
        }
        do {
            return try await send(request, to: key)
        } catch let error as EHBPError where error.code == .keyConfigMismatch {
            // Forget the key so the next call verifies again; never re-encrypt.
            if verifiedKey?.enclave.keyConfigSHA256 == key.enclave.keyConfigSHA256 { verifiedKey = nil }
            throw PrivateChatError.requiredKeyRefused
        } catch {
            throw PrivateChatError.wrapping(error)
        }
    }

    // MARK: - Verified key

    private func currentKey() async throws -> VerifiedKey {
        if let verifiedKey, ContinuousClock.now < verifiedKey.expiresAt { return verifiedKey }
        return try await keyOrRefusal()
    }

    private func replacement(for stale: VerifiedKey) async throws -> VerifiedKey {
        if let verifiedKey, verifiedKey.enclave.keyConfigSHA256 != stale.enclave.keyConfigSHA256,
           ContinuousClock.now < verifiedKey.expiresAt {
            return verifiedKey
        }
        return try await keyOrRefusal()
    }

    private func keyOrRefusal() async throws -> VerifiedKey {
        guard !isInvalidated else { throw PrivateChatError.enclaveNotVerified(Self.invalidatedFailure) }
        let key: VerifiedKey
        do {
            key = try await refreshKey()
        } catch {
            try Task.checkCancellation()
            throw PrivateChatError.enclaveNotVerified(Self.checkFailure(error))
        }
        try Task.checkCancellation()
        return key
    }

    /// Verifies the enclave from scratch. Concurrent callers share one check.
    /// The previous key is forgotten first, so a failure leaves no usable key.
    private func refreshKey() async throws -> VerifiedKey {
        if let verification { return try await verification.value }
        verifiedKey = nil
        let task = Task { try await fetchAndVerifyKey() }
        verification = task
        defer { verification = nil }
        let key = try await task.value
        guard !isInvalidated else { throw Self.invalidatedFailure }
        verifiedKey = key
        return key
    }

    private func fetchAndVerifyKey() async throws -> VerifiedKey {
        let startedAt = ContinuousClock.now
        let config = try await fetch(
            EHBPProtocol.keysPath, for: .keyDiscovery,
            contentType: EHBPProtocol.keysMediaType, limit: EHBPProtocol.maxDiscoveryBytes
        )
        // The hardware vouches for the hash of the whole response, so it must be
        // exactly the one key that requests are encrypted to.
        guard let identity = try? EHBPIdentity(config: config), identity.marshalConfig() == config else {
            throw EnclaveCheckFailure(.keyDiscovery, "key response is not exactly one supported key")
        }
        let attestation = try await fetch(
            "/v1/ehbp/attestation", for: .attestationFetch,
            contentType: "application/json", limit: EnclaveVerifier.maxAttestationBytes
        )
        let enclave = try EnclaveVerifier.verify(
            keyConfig: config, attestation: attestation, now: Date(), root: root, reference: reference
        )
        try EnclaveVerifier.checkRelease(enclave.composeHash, allowed: allowedReleases, revoked: revocations)
        return VerifiedKey(identity: identity, enclave: enclave, expiresAt: startedAt + keyLifetime)
    }

    private func fetch(_ path: String, for check: EnclaveCheck, contentType: String, limit: Int) async throws -> Data {
        var components = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        components.path = path
        // Malibu picks both the key and the attestation by model.
        components.queryItems = [URLQueryItem(name: "model", value: model)]
        do {
            let (bytes, response) = try await discoverySession.bytes(from: components.url!, delegate: NoRedirects())
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                throw EnclaveCheckFailure(check, "\(path) returned HTTP \(status)", isUnreachable: true)
            }
            guard http.mimeType?.lowercased() == contentType else {
                throw EnclaveCheckFailure(check, "\(path) returned an unexpected content type")
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw EnclaveCheckFailure(check, "\(path) returned too much data") }
                data.append(byte)
            }
            return data
        } catch let error as URLError {
            throw EnclaveCheckFailure(check, "\(path) could not be reached (\(error.code.rawValue))", isUnreachable: true)
        }
    }

    private static let invalidatedFailure = EnclaveCheckFailure(.keyDiscovery, "this client was invalidated")

    private static func checkFailure(_ error: Error) -> EnclaveCheckFailure {
        error as? EnclaveCheckFailure
            ?? EnclaveCheckFailure(.keyDiscovery, "verification did not finish", isUnreachable: true)
    }

    // MARK: - Request

    private func send(_ request: ChatRequest, to key: VerifiedKey) async throws -> PrivateReply {
        // A key obtained before `invalidate()` must not be used after it.
        guard !isInvalidated else { throw PrivateChatError.invalidRequest("this client was invalidated") }
        let client = EHBPClient(baseURL: origin.absoluteString, identity: key.identity, session: chatSession)
        var headers = [
            "Authorization": "Bearer " + apiKey,
            "Accept": request.streams ? "text/event-stream" : "application/json",
            "Content-Type": "application/json",
            "X-Malibu-EHBP-Family": "chat_completions",
            "X-Malibu-EHBP-Key-ID": key.identity.keyFingerprint,
            "X-Malibu-Model": model,
            "X-Malibu-Stream": request.streams ? "true" : "false",
        ]
        if let maxTokens = request.maxTokens { headers["X-Malibu-Max-Tokens"] = String(maxTokens) }
        let (stream, response) = try await client.requestStream(
            method: "POST", path: Self.chatPath, headers: headers, body: request.body
        )
        guard response.statusCode == 200 else {
            let body = try await Self.errorBody(stream)
            let isEncrypted = response.value(forHTTPHeaderField: EHBPProtocol.responseNonceHeader) != nil
            throw PrivateChatError.server(ServerError(
                status: response.statusCode,
                body: body,
                // Anyone can add the header; only the enclave can fill the body.
                isBodyFromEnclave: isEncrypted && !body.isEmpty,
                retryAfterSeconds: response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil }
            ))
        }

        let body: PrivateReply.Body
        let modelHost: ModelHostAttestation
        if request.streams {
            var head = Data()
            while !SealedEvidence.isDecidable(Bytes(head)), let chunk = try await Self.next(stream) {
                head.append(chunk)
            }
            body = PrivateReply.Body(head: head, rest: stream)
            modelHost = ModelHostAttestation(
                teeHeader: response.value(forHTTPHeaderField: TEEHeader.name),
                evidenceHeader: response.value(forHTTPHeaderField: ModelHostAttestation.evidenceHeader),
                sealedEvidence: SealedEvidence.inStream(Bytes(head))
            )
        } else {
            // Read to the authenticated end first, so a cut reply is an error.
            var whole = Data()
            while let chunk = try await Self.next(stream) {
                guard whole.count + chunk.count <= Self.maxReplyBytes else {
                    throw PrivateChatError.invalidReply("reply is too large")
                }
                whole.append(chunk)
            }
            body = PrivateReply.Body(head: whole, rest: nil)
            modelHost = .notAttested(.replyNotStreamed)
        }
        return PrivateReply(enclave: key.enclave, modelHost: modelHost, body: body)
    }

    /// The next chunk, or nil at the authenticated end. A cancelled
    /// `AsyncThrowingStream` also returns nil, which must not pass for the end.
    /// Iterators of one stream share its position.
    fileprivate static func next(_ stream: AsyncThrowingStream<Data, Error>) async throws -> Data? {
        var iterator = stream.makeAsyncIterator()
        let chunk = try await iterator.next()
        try Task.checkCancellation()
        return chunk
    }

    /// As much of an error body as arrives, up to a limit: the status matters
    /// more than a complete body.
    private static func errorBody(_ stream: AsyncThrowingStream<Data, Error>) async throws -> Data {
        var data = Data()
        do {
            while data.count < maxErrorBytes, let chunk = try await next(stream) { data.append(chunk) }
        } catch {
            try Task.checkCancellation()
        }
        return data.prefix(maxErrorBytes)
    }

    private static func isModelCharacter(_ c: UInt8) -> Bool {
        switch c {
        case 0x30...0x39, 0x41...0x5a, 0x61...0x7a, 0x2d, 0x2e, 0x2f, 0x3a, 0x5f: return true
        default: return false
        }
    }
}

/// A decrypted reply from a verified enclave.
public struct PrivateReply: Sendable {
    /// The enclave that read the request and wrote this reply.
    public let enclave: VerifiedEnclave
    /// Whether the machine running the model was verified too. Call a chat
    /// private end to end only when this is `.attested`, which needs a streaming
    /// request.
    public let modelHost: ModelHostAttestation
    /// Server-sent events for a streaming request, else one JSON document.
    public let body: Body

    /// The reply's decrypted bytes. Iteration ends normally only
    /// at the enclave's authenticated end of the reply. It throws
    /// `PrivateChatError` if the reply is altered or cut short and
    /// `CancellationError` if the task is cancelled, so mark or discard a partial
    /// reply when it throws. It can be iterated once; a second iteration throws.
    public struct Body: AsyncSequence, Sendable {
        public typealias Element = Data

        let head: Data
        let rest: AsyncThrowingStream<Data, Error>?
        private let isTaken = OSAllocatedUnfairLock(initialState: false)

        init(head: Data, rest: AsyncThrowingStream<Data, Error>?) {
            self.head = head
            self.rest = rest
        }

        public func makeAsyncIterator() -> Iterator {
            let isFirst = isTaken.withLock { taken in
                defer { taken = true }
                return !taken
            }
            return Iterator(isFirst: isFirst, head: head, rest: rest)
        }

        public struct Iterator: AsyncIteratorProtocol {
            let isFirst: Bool
            var head: Data
            let rest: AsyncThrowingStream<Data, Error>?

            public mutating func next() async throws -> Data? {
                guard isFirst else { throw PrivateChatError.invalidReply("a reply can be read only once") }
                if !head.isEmpty {
                    defer { head = Data() }
                    return head
                }
                guard let rest else { return nil }
                do {
                    return try await PrivateChatClient.next(rest)
                } catch {
                    throw PrivateChatError.wrapping(error)
                }
            }
        }
    }
}

public enum PrivateChatError: Error, Sendable {
    /// The enclave did not pass a check. Nothing of this request left the
    /// device.
    case enclaveNotVerified(EnclaveCheckFailure)
    /// The enclave's key changed during `send` and the new one failed a check.
    /// One copy of the request had already left, encrypted to the key verified
    /// before; nothing was sent to the new key.
    case enclaveChangedAfterSend(EnclaveCheckFailure)
    /// The request or client setup is not valid. Nothing was sent.
    case invalidRequest(String)
    /// Malibu answered with an error.
    case server(ServerError)
    /// The enclave refused the newly verified key too. Try again later.
    case keyRejected
    /// `send(_:to:)` only: the enclave this client verified now is not the
    /// approved one (another key, confinement hash, release, measurement or quote).
    /// Nothing was sent. The associated value is the enclave verified now;
    /// check it with the caller-side policy before sending to it.
    case requiredKeyNotCurrent(VerifiedEnclave)
    /// `send(_:to:)` only: Malibu answered that the enclave no longer holds
    /// the approved key, and no reply from the enclave arrived. One copy had
    /// left, encrypted to the approved key only, so only an enclave the
    /// caller accepted could read it; it was not encrypted again to any other
    /// key. The client forgets the key: call `verify()`, check the new enclave
    /// and send again.
    case requiredKeyRefused
    /// The reply was not encrypted by the enclave, was altered, or was cut short.
    case invalidReply(String)
    case connection(URLError)

    static func wrapping(_ error: Error) -> Error {
        switch error {
        case is PrivateChatError, is CancellationError:
            return error
        case let error as URLError:
            return error.code == .cancelled ? CancellationError() : PrivateChatError.connection(error)
        case let error as EHBPError where error.code == .keyConfigMismatch:
            return PrivateChatError.keyRejected
        default:
            return PrivateChatError.invalidReply(String(describing: error))
        }
    }
}

public struct ServerError: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The HTTP status. It is never authenticated: anyone on the way could have
    /// changed it.
    public let status: Int
    /// Up to 64 KiB of the body, possibly incomplete. Because the status could have been changed, a
    /// body from the enclave can hold chat content: do not log it.
    public let body: Data
    /// True when the enclave encrypted `body`, false when it is plain text that
    /// anyone could have written.
    public let isBodyFromEnclave: Bool
    /// The `Retry-After` header, when it is a number of seconds. Not
    /// authenticated, so cap it before waiting that long.
    public let retryAfterSeconds: Int?

    public var description: String { "HTTP \(status), \(body.count)-byte body" }
    public var debugDescription: String { description }
}

private struct ChatRequest {
    let body: Data
    let streams: Bool
    let maxTokens: Int?

    private struct Fields: Decodable {
        let model: String
        let stream: Bool?
        let max_tokens: Int?
        let max_completion_tokens: Int?
    }

    init(_ body: Data, model: String) throws {
        guard let fields = try? JSONDecoder().decode(Fields.self, from: body) else {
            throw PrivateChatError.invalidRequest("body is not a chat completions request")
        }
        guard sameBytes(fields.model, model) else {
            throw PrivateChatError.invalidRequest("body names a different model than this client")
        }
        self.body = body
        streams = fields.stream ?? false
        maxTokens = (fields.max_completion_tokens ?? fields.max_tokens).flatMap { $0 > 0 ? $0 : nil }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
