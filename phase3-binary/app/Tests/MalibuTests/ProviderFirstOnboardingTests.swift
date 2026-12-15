import XCTest
@testable import Malibu

/// #2801 step 5: one progress line, local models that fit, no time warnings.
final class ProviderFirstOnboardingTests: XCTestCase {
    typealias Progress = CLIInstallRunner.InstallProgress

    func testDownloadShowsGigabytesDoneAndTotal() {
        let progress = CLIInstallRunner.ActivityMonitor.progress(
            processLines: ["macprovider-cli models pull mlx-community/Qwen3-8B-4bit"],
            logLines: ["model.safetensors: 3.2GB/4.6GB"],
            cliInstalled: true
        )
        XCTAssertEqual(progress.stage, .downloadingModel)
        XCTAssertEqual(progress.progressLine, d("Downloading model: 3§2 of 4§6 GB"))
    }

    func testDownloadWithOnlyAPercentShowsThePercent() {
        let progress = Progress(stage: .downloadingModel, detail: "", downloadFraction: 0.42)
        XCTAssertEqual(progress.progressLine, "Downloading model: 42%")
        XCTAssertEqual(Progress(stage: .downloadingModel, detail: "", downloadFraction: nil).progressLine, "Downloading model…")
    }

    func testAfterTheDownloadTheLineNamesTheActiveStage() {
        let progress = Progress(stage: .registering, detail: "Registering this Mac.", downloadFraction: nil)
        XCTAssertEqual(progress.progressLine, "Registering this Mac.")
        XCTAssertEqual(Progress(stage: .registering, detail: "", downloadFraction: nil).progressLine, "Registering")
    }

    func testByteParserTakesTheNewestLineAndClampsToTotal() {
        let parsed = CLIInstallRunner.ActivityMonitor.parseDownloadBytes(from: ["1GB/4GB", "5GB/4GB"])
        XCTAssertEqual(parsed?.done, parsed?.total)
        XCTAssertNil(CLIInstallRunner.ActivityMonitor.parseDownloadBytes(from: ["no sizes here"]))
    }

    func testOnboardingCopyHasNoTimeWarningOrDashes() {
        let copy = [
            OnboardingCopy.installingFallback,
            OnboardingCopy.earnTitle,
            OnboardingCopy.earnDetail,
            OnboardingCopy.walletLater,
            OnboardingCopy.localTitle,
            OnboardingCopy.localDetail,
            OnboardingCopy.earnStartingModelLine(ramGB: 16),
            OnboardingCopy.testingModelTitle,
            OnboardingCopy.testingModelDetail("org/model"),
        ]
        for line in copy {
            XCTAssertFalse(line.contains("minutes"), line)
            XCTAssertFalse(line.contains("\u{2014}"), line)
        }
    }

    func testModelsThatDoNotFitCannotBeStarted() throws {
        let smallest = try XCTUnwrap(LocalStarterModel.catalog.min { $0.minRAMGB < $1.minRAMGB })
        let largest = try XCTUnwrap(LocalStarterModel.catalog.max { $0.minRAMGB < $1.minRAMGB })
        let ram = smallest.recommendedRAMGB
        XCTAssertTrue(OnboardingCopy.canStartLocal(modelID: smallest.id, ramGB: ram))
        XCTAssertFalse(OnboardingCopy.canStartLocal(modelID: largest.id, ramGB: ram))
        XCTAssertFalse(OnboardingCopy.canStartLocal(modelID: "unknown/model", ramGB: 512))
        XCTAssertEqual(
            OnboardingCopy.localModelFitLine(largest, ramGB: ram, rows: []),
            "Needs \(largest.minRAMGB) GB memory"
        )
        XCTAssertEqual(OnboardingCopy.localModelFitLine(smallest, ramGB: ram, rows: []), "Fits this Mac")
    }

    func testStartingModelLineWithoutACatalogRowNamesTheModel() {
        XCTAssertEqual(
            OnboardingCopy.startingModelLine(model: "org/model", rows: [], ramGB: 16, downloadBytes: nil),
            "Using org/model."
        )
        XCTAssertEqual(
            OnboardingCopy.startingModelLine(model: "org/model", rows: [], ramGB: 16, downloadBytes: 4.6 * 1_073_741_824),
            d("Using org/model · 4§6 GB download.")
        )
        XCTAssertEqual(
            OnboardingCopy.earnStartingModelLine(ramGB: 16),
            "This Mac has 16 GB of memory. Malibu starts serving a paid model that fits and checks larger ones later in the background."
        )
    }

    @MainActor
    func testModelSelfTestPassesOnAReplyAndFailsOtherwise() async {
        let reply = ChatCompletion(text: "OK", calls: [])
        XCTAssertTrue(ModelSelfTest.passes(reply))
        XCTAssertFalse(ModelSelfTest.passes(ChatCompletion(text: "", calls: [])))
        var tokensOnly = ChatCompletion(text: "", calls: [])
        tokensOnly.completionTokens = 16
        XCTAssertTrue(ModelSelfTest.passes(tokensOnly))

        let body = try? JSONSerialization.jsonObject(with: ModelSelfTest.requestBody(model: "org/model")) as? [String: Any]
        XCTAssertEqual(body?["model"] as? String, "org/model")
        XCTAssertEqual(body?["stream"] as? Bool, true)

        func run(_ results: [Result<ChatCompletion, ChatFailure>], timeout: TimeInterval = 5) async -> ModelSelfTest.Outcome {
            await ModelSelfTest.run(
                port: 18_080,
                transport: SelfTestTransport(results: results),
                timeout: timeout,
                retryInterval: 0.01
            )
        }
        let noPort = await ModelSelfTest.run(port: nil, transport: SelfTestTransport(results: [.success(reply)]))
        XCTAssertEqual(noPort, .failed("Malibu could not find the provider's local port."))
        let passed = await run([.success(reply)])
        XCTAssertEqual(passed, .passed)
        // Temporary refusals are retried within the budget.
        let afterRefusals = await run([.failure(.http(503)), .failure(.preempted), .failure(.unavailable), .success(reply)])
        XCTAssertEqual(afterRefusals, .passed)
        let refused = await run([.failure(.http(500))])
        XCTAssertEqual(refused, .failed("The provider refused the test request (HTTP 500)."))
        let outdated = await run([.failure(.upgradeRequired)])
        XCTAssertEqual(outdated, .providerOutdated)
        let neverReady = await run([.failure(.http(503))], timeout: 0.2)
        XCTAssertEqual(neverReady, .failed(ModelSelfTest.timedOutMessage(0.2)))
    }

    private func d(_ text: String) -> String {
        text.replacingOccurrences(of: "§", with: Locale.current.decimalSeparator ?? ".")
    }
}

@MainActor
private final class SelfTestTransport: ChatTransport {
    /// Played in order; the last one repeats.
    private var results: [Result<ChatCompletion, ChatFailure>]
    init(results: [Result<ChatCompletion, ChatFailure>]) {
        self.results = results
    }
    func capability(at endpoint: ChatEndpoint) async throws -> ChatCapability {
        if case let .failure(error) = results.first, error == .unavailable || error == .upgradeRequired {
            if results.count > 1 { results.removeFirst() }
            throw error
        }
        return ChatCapability(model: "org/model", generation: 1, guaranteedTools: false)
    }
    func complete(at endpoint: ChatEndpoint, body: Data,
                  onText: @escaping @MainActor (String) -> Void) async throws -> ChatCompletion {
        let next = results.first!
        if results.count > 1 { results.removeFirst() }
        return try next.get()
    }
}
