import AppKit

/// Shared presentation helpers for the menu-bar status item (#664).
enum MenuBarPresentation {
    /// Icon-only: never put Serving / earnings / badges beside the glyph.
    static func buttonTitle(for snapshot: AgentSnapshot, dismissedThreshold: Double?) -> String {
        _ = snapshot
        _ = dismissedThreshold
        return ""
    }

    /// The status row and tooltip line: the shared live status label (#2801),
    /// plus the specific problem when one needs attention.
    static func statusLine(_ snapshot: AgentSnapshot, localOnly: Bool) -> String {
        let pill = AgentSnapshotPresenter.liveStatus(snapshot, localOnly: localOnly)
        guard !localOnly else { return pill.label }
        let status = AgentSnapshotPresenter.consolidatedStatus(snapshot)
        guard status.phase == .needsAttention,
              snapshot.state != .paused,
              pill.label != AgentSnapshotPresenter.batteryHoldTitle,
              !AgentSnapshotPresenter.isAwaitingFirstStatus(snapshot),
              status.label != pill.label else { return pill.label }
        return "\(pill.label) · \(status.label)"
    }

    /// Today's credited USDC for the popover, or nil while it is unreported,
    /// so the popover never shows an invented zero.
    static func earnedToday(_ snapshot: AgentSnapshot) -> String? {
        guard AgentSnapshotPresenter.canShowLastKnownUSDC(snapshot),
              let today = snapshot.earningsUsdcToday else { return nil }
        return AgentSnapshotPresenter.formatUSDC(today)
    }

    /// Variable length sized to the re-cut glyph, so AppKit never shrinks it.
    static var statusItemLength: CGFloat { NSStatusItem.variableLength }

    /// State badge for the glyph. Colour is never the only signal: each state
    /// also has its own VoiceOver label.
    static func badge(for snapshot: AgentSnapshot) -> MalibuMenuBarIcon.Badge {
        if snapshot.state == .paused { return .paused }
        if snapshot.thermalState?.isMenuBarAttention == true { return .attention }
        return AgentSnapshotPresenter.statusPill(snapshot).tone == .attention ? .attention : .none
    }

    static var brandIdentity: String { MalibuBrand.constructionMarkIdentity }
}
