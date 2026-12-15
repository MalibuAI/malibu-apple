import XCTest
@testable import Malibu

/// #2801 KPI: setup milestones are written once each, locally.
final class OnboardingTimelineTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testMilestonesNeedAStartAndAreWrittenOnce() {
        var timeline = OnboardingTimeline()
        XCTAssertFalse(timeline.recordModelLoaded(at: start))
        XCTAssertFalse(timeline.recordFirstRequestPassed(at: start))
        XCTAssertFalse(timeline.recordLifetimeEarnings(1, at: start))

        XCTAssertTrue(timeline.recordInstallStart(at: start))
        XCTAssertFalse(timeline.recordInstallStart(at: start.addingTimeInterval(600)))
        XCTAssertTrue(timeline.recordModelLoaded(at: start.addingTimeInterval(90)))
        XCTAssertFalse(timeline.recordModelLoaded(at: start.addingTimeInterval(900)))
        XCTAssertTrue(timeline.recordFirstRequestPassed(at: start.addingTimeInterval(100)))

        XCTAssertEqual(timeline.seconds(to: .modelLoaded), 90)
        XCTAssertEqual(timeline.seconds(to: .firstRequestPassed), 100)
        XCTAssertNil(timeline.seconds(to: .firstCentEarned))
        XCTAssertFalse(timeline.isComplete)
    }

    func testTheFirstCentCountsOnlyEarningsAfterSetupStarted() {
        var timeline = OnboardingTimeline()
        _ = timeline.recordInstallStart(at: start)
        // A reinstall on a Mac that earned before: the first read is the baseline.
        XCTAssertTrue(timeline.recordLifetimeEarnings(3.5, at: start.addingTimeInterval(60)))
        XCTAssertEqual(timeline.lifetimeEarningsBaselineUSDC, 3.5)
        XCTAssertFalse(timeline.recordLifetimeEarnings(3.509, at: start.addingTimeInterval(120)))
        XCTAssertNil(timeline.firstCentEarnedAt)
        XCTAssertTrue(timeline.recordLifetimeEarnings(3.51, at: start.addingTimeInterval(240)))
        XCTAssertEqual(timeline.seconds(to: .firstCentEarned), 240)
        XCTAssertTrue(timeline.isComplete)
        XCTAssertFalse(timeline.recordLifetimeEarnings(9, at: start.addingTimeInterval(500)))
        XCTAssertEqual(timeline.seconds(to: .firstCentEarned), 240)
    }

    func testInvalidEarningsAreIgnored() {
        var timeline = OnboardingTimeline()
        _ = timeline.recordInstallStart(at: start)
        XCTAssertFalse(timeline.recordLifetimeEarnings(.nan, at: start))
        XCTAssertFalse(timeline.recordLifetimeEarnings(-1, at: start))
        XCTAssertNil(timeline.lifetimeEarningsBaselineUSDC)
    }

    @MainActor
    func testTheStoreKeepsTheTimelineAcrossLaunchesAndHoldsOnlyDates() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("onboarding-timeline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("onboarding-timeline.json")
        var clock = start
        let store = OnboardingTimelineStore(url: url, now: { clock })
        store.recordLifetimeEarnings(1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        store.recordInstallStart()
        clock = start.addingTimeInterval(80)
        store.recordModelLoaded()
        clock = start.addingTimeInterval(95)
        store.recordFirstRequestPassed()
        store.recordLifetimeEarnings(0)
        clock = start.addingTimeInterval(280)
        store.recordLifetimeEarnings(0.01)

        let reopened = OnboardingTimelineStore(url: url, now: { clock })
        XCTAssertEqual(reopened.timeline, store.timeline)
        XCTAssertEqual(reopened.timeline.seconds(to: .firstCentEarned), 280)

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        XCTAssertEqual(
            Set(object.keys),
            ["schema", "installStartedAt", "modelLoadedAt", "firstRequestPassedAt", "firstCentEarnedAt", "lifetimeEarningsBaselineUSDC"]
        )
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
}
