import Foundation

/// #2801 step 6: onboarding marks the Mac live only after one real request to
/// the loaded model completes on this Mac. The request goes to the local
/// provider on loopback with the local-app origin, like local Chat, so it is
/// never billed or routed off the Mac.
enum ModelSelfTest {
    enum Outcome: Equatable {
        case passed
        case failed(String)
    }

    /// Covers a cold model load on a slow disk; the request itself is tiny.
    static let timeout: TimeInterval = 300

    static let prompt = "Reply with the word OK."

    static func requestBody(model: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "model": model,
            "messages": [["role": "user", "content": prompt]],
            "max_tokens": 16,
            "stream": true,
        ] as [String: Any])
    }

    /// A reply counts when the model produced anything: text, reasoning, or
    /// reported completion tokens (a reasoning model can spend all 16 tokens
    /// thinking).
    static func passes(_ completion: ChatCompletion) -> Bool {
        !completion.text.isEmpty || !completion.reasoning.isEmpty || (completion.completionTokens ?? 0) > 0
    }

    @MainActor
    static func run(
        port: Int?,
        transport: ChatTransport,
        timeout: TimeInterval = timeout
    ) async -> Outcome {
        guard let port, let endpoint = try? ChatEndpoint(port: port) else {
            return .failed(ChatFailure.unavailable.localizedDescription)
        }
        do {
            return try await withThrowingTaskGroup(of: Outcome.self) { group in
                group.addTask { @MainActor in
                    let capability = try await transport.capability(at: endpoint)
                    let body = try requestBody(model: capability.model)
                    let completion = try await transport.complete(at: endpoint, body: body, onText: { _ in })
                    return passes(completion) ? .passed : .failed(ChatFailure.malformed.localizedDescription)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(max(1, timeout) * 1_000_000_000))
                    return .failed(ChatFailure.timeout.localizedDescription)
                }
                let first = try await group.next() ?? .failed(ChatFailure.timeout.localizedDescription)
                group.cancelAll()
                return first
            }
        } catch ChatFailure.preempted {
            // A paying customer took the model first: it answers requests.
            return .passed
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
