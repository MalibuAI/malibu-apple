import XCTest
@testable import Malibu

/// #2801 KPI: setup milestones are written once each, locally.
final class OnboardingTimelineTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testMilestonesNeedAStartAndAreWrittenOnce() {
        var timeline = OnboardingTimeline()
        XCTAssertFalse(timeline.recordModelLoaded(at: start))
        XCTAssertFalse(timeline.recordSelfTestPassed(at: start))
        XCTAssertFalse(timeline.recordEarnings(lifetimeUSDC: 1, lastPaidJobAt: start, at: start))

        XCTAssertTrue(timeline.recordAppOpened(at: start.addingTimeInterval(-40)))
        XCTAssertFalse(timeline.recordAppOpened(at: start))
        XCTAssertTrue(timeline.recordInstallStart(at: start))
        XCTAssertTrue(timeline.recordInstallStart(at: start.addingTimeInterval(600)))
        XCTAssertEqual(timeline.installStartedAt, start)
        XCTAssertEqual(timeline.installAttempts, 2)
        XCTAssertTrue(timeline.recordModelLoaded(at: start.addingTimeInterval(90)))
        XCTAssertFalse(timeline.recordModelLoaded(at: start.addingTimeInterval(900)))
        XCTAssertTrue(timeline.recordSelfTestPassed(at: start.addingTimeInterval(100)))

        XCTAssertEqual(timeline.seconds(to: .modelLoaded), 90)
        XCTAssertEqual(timeline.seconds(to: .selfTestPassed), 100)
        XCTAssertEqual(timeline.seconds(to: .selfTestPassed, fromAppOpen: true), 140)
        XCTAssertNil(timeline.seconds(to: .firstCentEarned))
        XCTAssertFalse(timeline.isComplete)
    }

    /// A new provider has no earnings until its first paid job, so the first
    /// fresh read can already hold the first cent: it must count.
    func testTheFirstReadCanBeTheFirstCent() {
        var timeline = started()
        XCTAssertTrue(timeline.recordEarnings(
            lifetimeUSDC: 0.012,
            lastPaidJobAt: start.addingTimeInterval(200),
            at: start.addingTimeInterval(205)
        ))
        XCTAssertEqual(timeline.seconds(to: .firstPaidRequest), 200)
        XCTAssertEqual(timeline.seconds(to: .firstCentEarned), 205)
        XCTAssertTrue(timeline.isComplete)
        XCTAssertFalse(timeline.recordEarnings(lifetimeUSDC: 9, lastPaidJobAt: start, at: start.addingTimeInterval(500)))
        XCTAssertFalse(timeline.recordInstallStart(at: start.addingTimeInterval(600)))
    }

    func testAPaidJobBelowOneCentIsRecordedBeforeTheCent() {
        var timeline = started()
        XCTAssertTrue(timeline.recordEarnings(
            lifetimeUSDC: 0.004,
            lastPaidJobAt: start.addingTimeInterval(150),
            at: start.addingTimeInterval(160)
        ))
        XCTAssertEqual(timeline.seconds(to: .firstPaidRequest), 150)
        XCTAssertNil(timeline.firstCentEarnedAt)
        // Exactly one cent, despite float error.
        XCTAssertTrue(timeline.recordEarnings(
            lifetimeUSDC: 0.004 + 0.006,
            lastPaidJobAt: start.addingTimeInterval(230),
            at: start.addingTimeInterval(240)
        ))
        XCTAssertEqual(timeline.seconds(to: .firstPaidRequest), 150)
        XCTAssertEqual(timeline.seconds(to: .firstCentEarned), 240)
    }

    /// A reused provider identity reports its old earnings at once; the cent
    /// waits for a paid job after the load.
    func testOldEarningsWithoutANewPaidJobAreNotTheFirstCent() {
        var timeline = started()
        XCTAssertFalse(timeline.recordEarnings(lifetimeUSDC: 3.5, lastPaidJobAt: start.addingTimeInterval(-86_400), at: start.addingTimeInterval(95)))
        XCTAssertFalse(timeline.recordEarnings(lifetimeUSDC: 3.5, lastPaidJobAt: nil, at: start.addingTimeInterval(100)))
        XCTAssertNil(timeline.firstCentEarnedAt)
        XCTAssertTrue(timeline.recordEarnings(lifetimeUSDC: 3.51, lastPaidJobAt: start.addingTimeInterval(300), at: start.addingTimeInterval(310)))
        XCTAssertEqual(timeline.seconds(to: .firstCentEarned), 310)
    }

    func testEarningsBeforeTheModelLoadedOrInvalidAreIgnored() {
        var timeline = OnboardingTimeline()
        _ = timeline.recordInstallStart(at: start)
        // Still attached to another provider during the install.
        XCTAssertFalse(timeline.recordEarnings(lifetimeUSDC: 3.5, lastPaidJobAt: start, at: start))
        _ = timeline.recordModelLoaded(at: start.addingTimeInterval(90))
        // A paid job before setup started is not this provider's.
        XCTAssertFalse(timeline.recordEarnings(lifetimeUSDC: 0, lastPaidJobAt: start.addingTimeInterval(-10), at: start.addingTimeInterval(95)))
        XCTAssertFalse(timeline.recordEarnings(lifetimeUSDC: .nan, lastPaidJobAt: nil, at: start))
        XCTAssertFalse(timeline.recordEarnings(lifetimeUSDC: -1, lastPaidJobAt: nil, at: start))
        XCTAssertNil(timeline.firstPaidRequestAt)
        XCTAssertNil(timeline.firstCentEarnedAt)
    }

    /// A second fresh setup after one that loaded but never earned starts
    /// its own timeline; only the first time setup appeared is kept.
    func testANewFreshSetupReplacesAnEarlierTimeline() {
        var timeline = started()
        _ = timeline.recordAppOpened(at: start.addingTimeInterval(-40))
        _ = timeline.recordSelfTestPassed(at: start.addingTimeInterval(100))
        let later = start.addingTimeInterval(7 * 86_400)

        XCTAssertTrue(timeline.startNewSetup())
        XCTAssertEqual(timeline, OnboardingTimeline(appFirstOpenedAt: start.addingTimeInterval(-40)))
        XCTAssertTrue(timeline.recordInstallStart(at: later))
        XCTAssertTrue(timeline.recordModelLoaded(at: later.addingTimeInterval(60)))
        XCTAssertEqual(timeline.installAttempts, 1)
        XCTAssertEqual(timeline.seconds(to: .modelLoaded), 60)
        XCTAssertTrue(timeline.recordEarnings(lifetimeUSDC: 0.01, lastPaidJobAt: later.addingTimeInterval(120), at: later.addingTimeInterval(130)))
        XCTAssertEqual(timeline.seconds(to: .firstCentEarned), 130)

        var empty = OnboardingTimeline()
        XCTAssertFalse(empty.startNewSetup())
    }

    /// An attempt that failed before the model loaded (for example during
    /// the download) leaves no identity; the next attempt continues it.
    func testAnUnfinishedTimelineContinuesIntoTheNextSetup() {
        var timeline = OnboardingTimeline()
        _ = timeline.recordInstallStart(at: start)
        XCTAssertFalse(timeline.startNewSetup())
        XCTAssertTrue(timeline.recordInstallStart(at: start.addingTimeInterval(86_400)))
        XCTAssertEqual(timeline.installStartedAt, start)
        XCTAssertEqual(timeline.installAttempts, 2)
    }

    @MainActor
    func testTheStoreKeepsTheTimelineAcrossLaunchesAndHoldsOnlyDates() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("onboarding-timeline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("onboarding-timeline.json")
        var clock = start
        let store = OnboardingTimelineStore(url: url, now: { clock })
        store.recordEarnings(lifetimeUSDC: 1, lastPaidJobAt: start)
        store.recordModelLoaded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        store.recordAppOpened()
        store.recordInstallStart()
        clock = start.addingTimeInterval(80)
        store.recordModelLoaded()
        clock = start.addingTimeInterval(95)
        store.recordSelfTestPassed()
        clock = start.addingTimeInterval(280)
        store.recordEarnings(lifetimeUSDC: 0.01, lastPaidJobAt: start.addingTimeInterval(270))

        let reopened = OnboardingTimelineStore(url: url, now: { clock })
        XCTAssertEqual(reopened.timeline, store.timeline)
        XCTAssertEqual(reopened.timeline.seconds(to: .firstCentEarned), 280)

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        XCTAssertEqual(
            Set(object.keys),
            [
                "schema", "appFirstOpenedAt", "installStartedAt", "installAttempts", "modelLoadedAt",
                "selfTestPassedAt", "firstPaidRequestAt", "firstCentEarnedAt",
            ]
        )
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    @MainActor
    func testTheStoreIgnoresAnOversizedOrForeignFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("onboarding-timeline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("onboarding-timeline.json")
        try Data(repeating: 0x20, count: OnboardingTimelineStore.maximumFileBytes + 1).write(to: url)
        XCTAssertEqual(OnboardingTimelineStore(url: url).timeline, OnboardingTimeline())
        try Data("{\"schema\":\"other\"}".utf8).write(to: url)
        XCTAssertEqual(OnboardingTimelineStore(url: url).timeline, OnboardingTimeline())
    }

    @MainActor
    func testTheSharedStoreIsNotTheRealFileUnderTests() {
        XCTAssertNotEqual(OnboardingTimelineStore.shared.fileURL, OnboardingTimelineStore.defaultURL)
    }

    private func started() -> OnboardingTimeline {
        var timeline = OnboardingTimeline()
        _ = timeline.recordInstallStart(at: start)
        _ = timeline.recordModelLoaded(at: start.addingTimeInterval(90))
        return timeline
    }
}
