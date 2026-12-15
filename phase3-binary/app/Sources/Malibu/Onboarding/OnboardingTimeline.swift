import Darwin
import Foundation

/// #2801 KPI: how long a new provider takes to earn its first $0.01 (target:
/// under 5 minutes). Milestones are written once each, to one local file, and
/// never sent anywhere. The file holds dates and one count only: no model
/// names, paths, hostnames, identifiers, keys or amounts.
///
/// Only a fresh setup is measured: a provider install started from this app
/// on a Mac with no configured provider, so the new provider starts from $0.
/// Restarting, repairing or replacing an existing provider does not start
/// the clock, and the new provider's milestones are recorded only within the
/// setup the user started (a relaunch or a new setup window mid-setup ends
/// the measurement).
struct OnboardingTimeline: Codable, Equatable {
    static let schema = "malibu.onboarding-timeline.v1"
    static let targetSeconds: TimeInterval = 300
    /// The first earning that counts, in USDC.
    static let firstEarningUSDC = 0.01

    var schema: String = OnboardingTimeline.schema
    /// The setup window first appeared: the closest local point to the
    /// app's download that the app can see. On a Mac that used Malibu before
    /// setting up a provider this is much earlier than the setup.
    var appFirstOpenedAt: Date?
    /// The first fresh provider install started.
    var installStartedAt: Date?
    /// Fresh installs started until the first $0.01, retries included.
    var installAttempts: Int = 0
    /// The app first saw the new provider attached with its model loaded.
    var modelLoadedAt: Date?
    /// The local model test passed (step 6). Local and unbilled: a ready
    /// signal, not a network request.
    var selfTestPassedAt: Date?
    /// The newest paid job at the first earnings read that shows one after
    /// setup started, as the earnings service timestamps it (server
    /// clock): the first paid job happened at or before this time.
    var firstPaidRequestAt: Date?
    /// The app first saw lifetime earnings of at least $0.01, after a paid
    /// job since the load. A new provider has no earnings record until its
    /// first paid job, so this is the first earnings read after that job (it
    /// lags by the read interval). A provider that reports no paid-job time
    /// never records it.
    var firstCentEarnedAt: Date?

    enum Milestone: String, CaseIterable {
        case modelLoaded = "model_loaded"
        case selfTestPassed = "self_test_passed"
        case firstPaidRequest = "first_paid_request"
        case firstCentEarned = "first_cent_earned"
    }

    func date(of milestone: Milestone) -> Date? {
        switch milestone {
        case .modelLoaded: return modelLoadedAt
        case .selfTestPassed: return selfTestPassedAt
        case .firstPaidRequest: return firstPaidRequestAt
        case .firstCentEarned: return firstCentEarnedAt
        }
    }

    /// Seconds from setup start (or from the app first opening) to a
    /// milestone; nil until both exist. Wall-clock dates, so a clock change
    /// during setup skews it.
    func seconds(to milestone: Milestone, fromAppOpen: Bool = false) -> TimeInterval? {
        guard let from = fromAppOpen ? appFirstOpenedAt : installStartedAt,
              let at = date(of: milestone) else { return nil }
        return max(0, at.timeIntervalSince(from))
    }

    var isComplete: Bool { firstCentEarnedAt != nil }

    // MARK: - Transitions

    mutating func recordAppOpened(at now: Date) -> Bool {
        guard appFirstOpenedAt == nil else { return false }
        appFirstOpenedAt = now
        return true
    }

    /// A new fresh setup replaces an earlier timeline that got as far as a
    /// loaded model: that was another setup on this Mac. An earlier timeline
    /// that never loaded is this setup's earlier attempt and continues (an
    /// install that fails before the invite step leaves no identity behind).
    /// The first time setup appeared is kept.
    mutating func startNewSetup() -> Bool {
        guard modelLoadedAt != nil else { return false }
        self = OnboardingTimeline(appFirstOpenedAt: appFirstOpenedAt)
        return true
    }

    /// Every fresh install counts as an attempt until the first cent; the
    /// first one starts the clock.
    mutating func recordInstallStart(at now: Date) -> Bool {
        guard !isComplete else { return false }
        if installStartedAt == nil { installStartedAt = now }
        installAttempts += 1
        return true
    }

    mutating func recordModelLoaded(at now: Date) -> Bool {
        guard installStartedAt != nil, modelLoadedAt == nil else { return false }
        modelLoadedAt = now
        return true
    }

    mutating func recordSelfTestPassed(at now: Date) -> Bool {
        guard modelLoadedAt != nil, selfTestPassedAt == nil else { return false }
        selfTestPassedAt = now
        return true
    }

    /// Fed every fresh earnings read. Reads before the new provider's model
    /// loaded are ignored: during an install Malibu may still read another
    /// provider.
    mutating func recordEarnings(lifetimeUSDC: Double, lastPaidJobAt: Date?, at now: Date) -> Bool {
        guard modelLoadedAt != nil, let installStartedAt, !isComplete,
              lifetimeUSDC.isFinite, lifetimeUSDC >= 0 else { return false }
        var changed = false
        // Compared with the setup start, not the load: a fresh provider has
        // no earlier jobs, the server time has whole seconds only, and with
        // serve-first it can be paid before Malibu sees the model loaded.
        if firstPaidRequestAt == nil, let lastPaidJobAt, lastPaidJobAt >= installStartedAt {
            firstPaidRequestAt = lastPaidJobAt
            changed = true
        }
        // The cent counts only once a paid job since setup start was seen.
        // Together with excluding a configured provider identity from fresh
        // setups, an identity that earned before cannot complete it at once.
        // The paid-job time is the server's clock; a Mac clock running ahead
        // can delay the cent to a later job, not record it early.
        // Whole micro-USDC, so 0.01 is not missed by float error.
        if firstPaidRequestAt != nil,
           (lifetimeUSDC * 1_000_000).rounded() >= (Self.firstEarningUSDC * 1_000_000).rounded() {
            firstCentEarnedAt = now
            changed = true
        }
        return changed
    }
}

/// Reads and writes the timeline file. Failures are ignored: the KPI must
/// never affect setup or serving.
@MainActor
final class OnboardingTimelineStore {
    /// Under XCTest the shared store uses a temporary file, so tests that
    /// drive the agent never touch a developer's real timeline.
    static let shared = OnboardingTimelineStore(
        url: NSClassFromString("XCTestCase") == nil
            ? OnboardingTimelineStore.defaultURL
            : FileManager.default.temporaryDirectory
                .appendingPathComponent("malibu-onboarding-timeline-\(UUID().uuidString).json")
    )

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Malibu/onboarding-timeline.json")
    }

    private let url: URL
    var fileURL: URL { url }
    private let now: () -> Date
    private(set) var timeline: OnboardingTimeline

    init(url: URL = OnboardingTimelineStore.defaultURL, now: @escaping () -> Date = Date.init) {
        self.url = url
        self.now = now
        timeline = Self.read(url) ?? OnboardingTimeline()
    }

    func recordAppOpened() { update { $0.recordAppOpened(at: $1) } }
    func startNewSetup() { update { timeline, _ in timeline.startNewSetup() } }
    func recordInstallStart() { update { $0.recordInstallStart(at: $1) } }
    func recordModelLoaded() { update { $0.recordModelLoaded(at: $1) } }
    func recordSelfTestPassed() { update { $0.recordSelfTestPassed(at: $1) } }

    func recordEarnings(lifetimeUSDC: Double, lastPaidJobAt: Date?) {
        // Skip all work unless the new provider is attached and the first
        // cent is still open.
        guard timeline.modelLoadedAt != nil, !timeline.isComplete else { return }
        update { $0.recordEarnings(lifetimeUSDC: lifetimeUSDC, lastPaidJobAt: lastPaidJobAt, at: $1) }
    }

    private func update(_ change: (inout OnboardingTimeline, Date) -> Bool) {
        var next = timeline
        guard change(&next, now()) else { return }
        timeline = next
        write(next)
    }

    /// The file is a few hundred bytes; anything larger or not a regular
    /// file (for example a symlink) is ignored.
    static let maximumFileBytes = 4_096

    private static func read(_ url: URL) -> OnboardingTimeline? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, size <= maximumFileBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let timeline = try? decoder.decode(OnboardingTimeline.self, from: data),
              timeline.schema == OnboardingTimeline.schema else { return nil }
        return timeline
    }

    private func write(_ timeline: OnboardingTimeline) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(timeline) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Create the temporary file 0600 before the rename, so the timeline
        // is never readable by others even briefly.
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return }
        let written = data.withUnsafeBytes { buffer in
            buffer.baseAddress.map { Darwin.write(descriptor, $0, buffer.count) } ?? 0
        }
        close(descriptor)
        guard written == data.count, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            return
        }
    }
}
