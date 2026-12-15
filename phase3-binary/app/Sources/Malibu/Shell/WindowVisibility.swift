import AppKit
import SwiftUI

// #2801: screens poll only while someone can see them. A closed main window
// stays alive (`isReleasedWhenClosed = false`), so its SwiftUI tasks keep
// running unless they check whether the window is on screen.

private struct MalibuWindowVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// False while the main window is closed, minimised or fully covered.
    /// Hosts that never set it (the popover, previews) count as visible.
    var malibuWindowVisible: Bool {
        get { self[MalibuWindowVisibleKey.self] }
        set { self[MalibuWindowVisibleKey.self] = newValue }
    }
}

/// How often each screen loop reads, given what is on screen (#2801).
enum ShellPolling {
    /// Seconds between live activity reads, or nil to stop. Earn and Usage
    /// show live activity, so they read every second; other sections only
    /// show the sidebar's "Serving a request" line, which a slower read
    /// keeps current.
    static func liveActivityInterval(windowVisible: Bool, section: MalibuSection?) -> UInt64? {
        guard windowVisible else { return nil }
        switch section ?? .chat {
        case .earn, .usage: return 1
        default: return 10
        }
    }
}

/// Reports whether the window hosting it is visible: on screen, not
/// minimised and not fully covered.
struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var reported: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            guard let window else {
                report(false)
                return
            }
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.willCloseNotification,
                // A backstop in case an occlusion change is missed.
                NSWindow.didBecomeKeyNotification,
            ]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] note in
                    let closing = note.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated {
                        guard let self, let window = self.window else { return }
                        if closing {
                            self.report(false)
                        } else {
                            self.report(ReaderView.isVisible(window))
                        }
                    }
                })
            }
            report(ReaderView.isVisible(window))
        }

        static func isVisible(_ window: NSWindow) -> Bool {
            window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }

        private func report(_ visible: Bool) {
            guard reported != visible else { return }
            reported = visible
            // Never change SwiftUI state while it is updating a view.
            DispatchQueue.main.async { [onChange] in onChange?(visible) }
        }
    }
}
