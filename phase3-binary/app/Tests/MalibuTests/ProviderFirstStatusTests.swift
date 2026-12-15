import XCTest
@testable import Malibu

/// #2801 steps 1-3: one live status everywhere, Earn first for provider
/// installs, live numbers without expanding, and polling only what is seen.
@MainActor
final class ProviderFirstStatusTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-15T10:00:30Z")!

    private func servingSnapshot() -> AgentSnapshot {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.coordinatorConnected = true
        snapshot.networkState = "buyer_serving"
        snapshot.currentModelID = "inkling-2-mini"
        return snapshot
    }

    // MARK: Step 1: one status, "Checking…" before the first read

    func testBeforeTheFirstStatusReadEverySurfaceSaysChecking() {
        let empty = AgentSnapshot.empty
        XCTAssertTrue(AgentSnapshotPresenter.isAwaitingFirstStatus(empty))
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(empty).label, "Checking…")
        XCTAssertEqual(AgentSnapshotPresenter.liveStatus(empty, localOnly: false).label, "Checking…")
        XCTAssertEqual(AgentSnapshotPresenter.liveStatus(empty, localOnly: true).label, "Checking…")
        XCTAssertEqual(MenuBarPresentation.statusLine(empty, localOnly: false), "Checking…")
        XCTAssertEqual(MenuBarPresentation.statusLine(empty, localOnly: true), "Checking…")
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(empty).title, "Checking…")
        XCTAssertEqual(AgentSnapshotPresenter.stateLine(empty), "Checking…")
        XCTAssertEqual(AgentSnapshotPresenter.short(empty), "Checking")
        for label in [
            AgentSnapshotPresenter.statusPill(empty).label,
            MenuBarPresentation.statusLine(empty, localOnly: false),
            AgentSnapshotPresenter.publicStatus(empty).title,
        ] {
            XCTAssertFalse(label.contains("Idle"), label)
            XCTAssertFalse(label.contains("Not running"), label)
            XCTAssertFalse(label.contains("stopped"), label)
        }
    }

    func testAStoppedProviderReportedByAReadNeverShowsChecking() {
        var stopped = AgentSnapshot.empty
        stopped.state = .idle
        XCTAssertFalse(stopped.awaitingFirstStatus)
        XCTAssertFalse(AgentSnapshotPresenter.isAwaitingFirstStatus(stopped))
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(stopped).label, "Not running")
        XCTAssertEqual(AgentSnapshotPresenter.short(stopped), "Stopped")
        XCTAssertEqual(AgentSnapshotPresenter.stateLine(stopped), "Provider stopped")
        XCTAssertNotEqual(MenuBarPresentation.statusLine(stopped, localOnly: false), "Checking…")
    }

    func testAnyStateChangeEndsTheWait() {
        var snapshot = AgentSnapshot.empty
        snapshot.thermalState = .nominal
        XCTAssertTrue(AgentSnapshotPresenter.isAwaitingFirstStatus(snapshot), "non-state fields keep waiting")
        snapshot.state = .starting
        XCTAssertFalse(snapshot.awaitingFirstStatus)
        snapshot.state = .idle
        XCTAssertFalse(AgentSnapshotPresenter.isAwaitingFirstStatus(snapshot))
    }

    func testStartupThatDoesNotStartTheProviderEndsChecking() {
        let agent = MalibuAgent()
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(agent.snapshot).label, "Checking…")
        agent.noteProviderNotStarted()
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(agent.snapshot).label, "Not running")
    }

    func testAReportedLifecycleEndsTheWaitWithoutAStateWrite() {
        var snapshot = AgentSnapshot.empty
        snapshot.lifecycleState = "uninstalled"
        XCTAssertTrue(snapshot.awaitingFirstStatus)
        XCTAssertFalse(AgentSnapshotPresenter.isAwaitingFirstStatus(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot), "Uninstalled")
        XCTAssertNotEqual(AgentSnapshotPresenter.statusPill(snapshot).label, "Checking…")
    }

    func testAnUninstalledProviderStillReadsAsUninstalled() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .idle
        snapshot.lifecycleState = "uninstalled"
        XCTAssertFalse(AgentSnapshotPresenter.isAwaitingFirstStatus(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot), "Uninstalled")
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(snapshot).label, "Not running")
    }

    func testProviderMenuBarPopoverAndWindowShareOneLabel() {
        let serving = servingSnapshot()
        let pill = AgentSnapshotPresenter.statusPill(serving)
        XCTAssertEqual(pill.label, "Serving")
        XCTAssertEqual(AgentSnapshotPresenter.liveStatus(serving, localOnly: false), pill)
        XCTAssertEqual(MenuBarPresentation.statusLine(serving, localOnly: false), "Serving")

        var paused = serving
        paused.state = .paused
        XCTAssertEqual(AgentSnapshotPresenter.liveStatus(paused, localOnly: false).label, "Paused")
        XCTAssertEqual(MenuBarPresentation.statusLine(paused, localOnly: false), "Paused")
    }

    func testLocalOnlyIsReadyOnlyOnceTheModelHasLoaded() {
        var snapshot = servingSnapshot()
        snapshot.networkState = nil
        snapshot.currentModelLoaded = false
        XCTAssertEqual(AgentSnapshotPresenter.liveStatus(snapshot, localOnly: true).label, "Loading model…")
        XCTAssertEqual(MenuBarPresentation.statusLine(snapshot, localOnly: true), "Loading model…")

        snapshot.currentModelLoaded = true
        let ready = AgentSnapshotPresenter.liveStatus(snapshot, localOnly: true)
        XCTAssertEqual(ready.label, "Local AI ready")
        XCTAssertEqual(ready.tone, .positive)

        snapshot.state = .starting
        XCTAssertEqual(AgentSnapshotPresenter.liveStatus(snapshot, localOnly: true).label, "Starting…")
    }

    // MARK: Step 2: Earn first, live numbers on screen

    func testProviderInstallsOpenOnEarnWhenNothingWasSaved() {
        XCTAssertEqual(MalibuNavigation.launchSection(isProviderInstall: true, isLocalOnly: false), .earn)
        XCTAssertEqual(MalibuNavigation.launchSection(isProviderInstall: true, isLocalOnly: true), .chat)
        XCTAssertEqual(MalibuNavigation.launchSection(isProviderInstall: false, isLocalOnly: false), .chat)

        XCTAssertEqual(MalibuNavigation(persistedValue: nil, defaultSection: .earn).selection, .earn)
        XCTAssertEqual(MalibuNavigation(persistedValue: nil).selection, .chat)
    }

    func testASavedSectionStillWinsOverTheProviderDefault() {
        // #2593: the last section is restored.
        XCTAssertEqual(MalibuNavigation(persistedValue: "chat", defaultSection: .earn).selection, .chat)
        XCTAssertEqual(MalibuNavigation(persistedValue: "models", defaultSection: .earn).selection, .models)
        XCTAssertEqual(MalibuNavigation(persistedValue: "future-section", defaultSection: .earn).selection, .earn)
    }

    func testEarnShowsGPUSpeedAndRequestsOnlyWhenReported() {
        var activity = EarnLiveActivity()
        var snapshot = servingSnapshot()
        XCTAssertEqual(EarnLivePresentation.liveMetrics(snapshot, activity: activity, now: now), [])

        snapshot.gpuUtilizationPct = 42.4
        snapshot.requestsServedToday = 3
        // Output speed comes from receipts finished in the last minute.
        let finished = Int(now.timeIntervalSince1970)
        activity.ingest(logLines: [
            #"{"event":"receipt_issued","model_id":"inkling-2-mini","provider_id":"p","request_id":"r1","tokens_out":600,"ttft_ms":400,"unix_ts":\#(finished)}"#,
        ])
        XCTAssertEqual(
            EarnLivePresentation.liveMetrics(snapshot, activity: activity, now: now.addingTimeInterval(5)),
            ["GPU 42%", "10.0 tok/s last minute", "3 requests today"]
        )

        snapshot.requestsServedToday = 1
        XCTAssertTrue(EarnLivePresentation.liveMetrics(snapshot, activity: activity, now: now.addingTimeInterval(5))
            .contains("1 request today"))

        XCTAssertEqual(EarnLivePresentation.liveMetrics(.empty, activity: activity, now: now), [])
    }

    func testPopoverShowsTodayOnlyWhenEarningsAreReported() throws {
        XCTAssertNil(MenuBarPresentation.earnedToday(.empty))
        for today in [0.0, 0.42] {
            let earnings = try JSONDecoder().decode(ProviderEarnings.self, from: Data("""
            {"earnings_projection_fresh":true,"usdc_today":\(today),"usdc_week":0.5,"usdc_lifetime":1.25}
            """.utf8))
            var reported = servingSnapshot()
            reported.applyProviderEarnings(earnings, providerProjectionEligible: true)
            XCTAssertTrue(AgentSnapshotPresenter.canShowLastKnownUSDC(reported))
            XCTAssertEqual(MenuBarPresentation.earnedToday(reported), AgentSnapshotPresenter.formatUSDC(today))
        }
    }

    func testLiveActivityPollingExitsWhenCancelled() async {
        let agent = MalibuAgent()
        let loop = Task { await agent.runLiveActivityPolling(intervalNanoseconds: 5_000_000, fetchHealth: { _ in nil }) }
        loop.cancel()
        await loop.value
        XCTAssertTrue(loop.isCancelled)
    }

    // MARK: Step 3: poll only what is visible

    func testLiveActivityPollsOnlyWhileTheWindowIsVisible() {
        XCTAssertNil(ShellPolling.liveActivityInterval(windowVisible: false, section: .earn))
        XCTAssertNil(ShellPolling.liveActivityInterval(windowVisible: false, section: .chat))
        XCTAssertEqual(ShellPolling.liveActivityInterval(windowVisible: true, section: .earn), 1)
        XCTAssertEqual(ShellPolling.liveActivityInterval(windowVisible: true, section: .usage), 1)
        XCTAssertEqual(ShellPolling.liveActivityInterval(windowVisible: true, section: .chat), 10)
        XCTAssertEqual(ShellPolling.liveActivityInterval(windowVisible: true, section: nil), 10)
    }
}
