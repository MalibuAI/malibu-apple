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
        XCTAssertEqual(progress.progressLine, "Downloading model: 3.2 of 4.6 GB")
    }

    func testDownloadWithOnlyAPercentShowsThePercent() {
        let progress = Progress(stage: .downloadingModel, detail: "", downloadFraction: 0.42)
        XCTAssertEqual(progress.progressLine, "Downloading model: 42%")
        XCTAssertEqual(Progress(stage: .downloadingModel, detail: "", downloadFraction: nil).progressLine, "Downloading model…")
    }

    func testAfterTheDownloadTheLineNamesTheActiveStage() {
        let progress = Progress(stage: .registering, detail: "Registering this Mac.", downloadFraction: nil)
        XCTAssertEqual(progress.progressLine, "Registering: Registering this Mac.")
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
}
