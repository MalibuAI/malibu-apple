import XCTest
@testable import Malibu

/// #2801 step 4: a provider that holds serving on battery says so, everywhere.
@MainActor
final class BatteryHoldStatusTests: XCTestCase {
    private func batteryHeldSnapshot(state: AgentSnapshot.State = .reconnecting) -> AgentSnapshot {
        var snapshot = AgentSnapshot.empty
        snapshot.state = state
        snapshot.coordinatorConnected = true
        snapshot.networkState = "not_buyer_serving"
        snapshot.currentModelID = "inkling-2-mini"
        snapshot.batteryHold = true
        return snapshot
    }

    func testBatteryHoldIsTheStatusOnEverySurface() {
        for state: AgentSnapshot.State in [.reconnecting, .serving] {
            let snapshot = batteryHeldSnapshot(state: state)
            XCTAssertEqual(AgentSnapshotPresenter.statusPill(snapshot).label, "Paused on battery", "\(state)")
            XCTAssertEqual(AgentSnapshotPresenter.liveStatus(snapshot, localOnly: false).label, "Paused on battery")
            XCTAssertEqual(MenuBarPresentation.statusLine(snapshot, localOnly: false), "Paused on battery")
            XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Paused on battery")
            XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).safeNextAction, "Plug this Mac into power.")
        }
    }

    func testOperatorPauseStillWinsOverBatteryHold() {
        let snapshot = batteryHeldSnapshot(state: .paused)
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(snapshot).label, "Paused")
        XCTAssertNotEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Paused on battery")
    }

    func testAnErrorOutranksBatteryHold() {
        let snapshot = batteryHeldSnapshot(state: .error)
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(snapshot).label, "Needs attention")
        XCTAssertNotEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Paused on battery")
    }

    func testAnAttentionFindingOutranksBatteryHoldOnEverySurface() {
        var snapshot = batteryHeldSnapshot()
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .credentialStoreUnavailable,
                source: .status,
                userMessage: "Saved provider access is locked.",
                evidence: "credential_state=unavailable",
                observedAt: Date()
            )
        ]
        XCTAssertEqual(AgentSnapshotPresenter.consolidatedStatus(snapshot).tone, .attention)
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(snapshot).label, "Needs attention")
        XCTAssertNotEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Paused on battery")
        XCTAssertNotEqual(MenuBarPresentation.statusLine(snapshot, localOnly: false), "Paused on battery")
    }

    func testBatteryHoldCopyHasNoDashes() {
        for text in [AgentSnapshotPresenter.batteryHoldTitle, AgentSnapshotPresenter.batteryHoldDetail] {
            XCTAssertFalse(text.contains("\u{2014}"), text)
            XCTAssertFalse(text.contains("\u{2013}"), text)
        }
    }
}
