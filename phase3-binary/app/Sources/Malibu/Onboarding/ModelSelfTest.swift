import Foundation

/// #2801 step 6: onboarding marks the Mac live only after one real request to
/// the loaded model completes on this Mac. The request goes to the local
/// provider on loopback with the local-app origin, like local Chat, so it is
/// never billed or routed off the Mac.
enum ModelSelfTest {
    enum Outcome: Equatable {
        case passed
        /// The running provider predates the local, non-billable request
        /// contract, so no test request can be sent safely.
        case providerOutdated
        case failed(String)
    }

    /// The whole test, waits included. The model is attached and usually
    /// loaded by now; this covers a load that finishes late and the
    /// provider's own startup checks.
    static let timeout: TimeInterval = 180
    /// Pause between attempts while the provider refuses for a reason that
    /// passes on its own.
    static let retryInterval: TimeInterval = 2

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

    /// Refusals that pass on their own: the model still loading or swapping,
    /// the provider's startup self-check or battery drain (503), a full local
    /// queue or a paying customer first (`preempted`), the listener not up
    /// yet. Anything else is a real failure.
    static func isTransient(_ error: Error) -> Bool {
        switch error {
        case ChatFailure.unavailable, ChatFailure.modelChanged, ChatFailure.preempted, ChatFailure.timeout:
            return true
        case ChatFailure.http(let status):
            return status == 429 || status == 502 || status == 503
        case is URLError:
            return true
        default:
            return false
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case ChatFailure.http(let status):
            return "The provider refused the test request (HTTP \(status))."
        case ChatFailure.malformed:
            return "The provider returned an incomplete reply."
        default:
            return "The model did not answer."
        }
    }

    static func timedOutMessage(_ timeout: TimeInterval) -> String {
        "The model did not answer within \(Int(timeout.rounded())) seconds."
    }

    @MainActor
    static func run(
        port: Int?,
        transport: ChatTransport,
        timeout: TimeInterval = timeout,
        retryInterval: TimeInterval = retryInterval
    ) async -> Outcome {
        guard let port, let endpoint = try? ChatEndpoint(port: port) else {
            return .failed("Malibu could not find the provider's local port.")
        }
        let budget = max(0.05, timeout)
        return await withTaskGroup(of: Outcome?.self) { group in
            group.addTask { @MainActor in
                await attempts(endpoint: endpoint, transport: transport, retryInterval: retryInterval)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
                return Task.isCancelled ? nil : .failed(timedOutMessage(budget))
            }
            var outcome: Outcome = .failed(timedOutMessage(budget))
            for await result in group {
                if let result {
                    outcome = result
                    break
                }
            }
            group.cancelAll()
            return outcome
        }
    }

    /// Retries transient refusals until it passes, fails hard, or the caller
    /// cancels it at the deadline (then it returns nil).
    @MainActor
    private static func attempts(
        endpoint: ChatEndpoint,
        transport: ChatTransport,
        retryInterval: TimeInterval
    ) async -> Outcome? {
        while !Task.isCancelled {
            do {
                let capability = try await transport.capability(at: endpoint)
                let body = try requestBody(model: capability.model)
                let completion = try await transport.complete(at: endpoint, body: body, onText: { _ in })
                if passes(completion) { return .passed }
                return .failed(message(for: ChatFailure.malformed))
            } catch ChatFailure.upgradeRequired {
                return .providerOutdated
            } catch {
                if Task.isCancelled || error is CancellationError { return nil }
                guard isTransient(error) else { return .failed(message(for: error)) }
            }
            try? await Task.sleep(nanoseconds: UInt64(max(0.01, retryInterval) * 1_000_000_000))
        }
        return nil
    }
}
