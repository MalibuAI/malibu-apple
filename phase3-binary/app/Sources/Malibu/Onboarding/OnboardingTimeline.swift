import Foundation

/// #2801 KPI: how long a new provider takes from starting setup to the first
/// $0.01 earned (target: under 5 minutes). Four timestamps are written once
/// each, to one local file, and never sent anywhere. The file holds dates,
/// seconds and one earnings baseline only: no model names, paths, hostnames,
/// identifiers or keys.
struct OnboardingTimeline: Codable, Equatable {
    static let schema = "malibu.onboarding-timeline.v1"
    static let targetSeconds: TimeInterval = 300
    /// The first earning that counts, in USDC.
    static let firstEarningUSDC = 0.01

    var schema: String = OnboardingTimeline.schema
    var installStartedAt: Date?
    var modelLoadedAt: Date?
    var firstRequestPassedAt: Date?
    var firstCentEarnedAt: Date?
    /// Lifetime earnings at the first earnings read after setup started, so
    /// a Mac that earned before (a reinstall) counts only new earnings.
    var lifetimeEarningsBaselineUSDC: Double?

    enum Milestone: String, CaseIterable {
        case modelLoaded = "model_loaded"
        case firstRequestPassed = "first_request_passed"
        case firstCentEarned = "first_cent_earned"
    }

    func date(of milestone: Milestone) -> Date? {
        switch milestone {
        case .modelLoaded: return modelLoadedAt
        case .firstRequestPassed: return firstRequestPassedAt
        case .firstCentEarned: return firstCentEarnedAt
        }
    }

    /// Seconds from setup start to a milestone; nil until both exist.
    func seconds(to milestone: Milestone) -> TimeInterval? {
        guard let installStartedAt, let at = date(of: milestone) else { return nil }
        return max(0, at.timeIntervalSince(installStartedAt))
    }

    var isComplete: Bool { firstCentEarnedAt != nil }

    // MARK: - Transitions (each date is set once)

    /// The first user-started setup starts the clock. A retry or a later
    /// repair keeps the first start, so the KPI counts every attempt.
    mutating func recordInstallStart(at now: Date) -> Bool {
        guard installStartedAt == nil else { return false }
        installStartedAt = now
        return true
    }

    mutating func recordModelLoaded(at now: Date) -> Bool {
        guard installStartedAt != nil, modelLoadedAt == nil else { return false }
        modelLoadedAt = now
        return true
    }

    mutating func recordFirstRequestPassed(at now: Date) -> Bool {
        guard installStartedAt != nil, firstRequestPassedAt == nil else { return false }
        firstRequestPassedAt = now
        return true
    }

    /// Fed every fresh lifetime earnings read. The first read after setup
    /// started is the baseline; the first read at least $0.01 above it is
    /// the first cent.
    mutating func recordLifetimeEarnings(_ lifetimeUSDC: Double, at now: Date) -> Bool {
        guard installStartedAt != nil, firstCentEarnedAt == nil, lifetimeUSDC.isFinite, lifetimeUSDC >= 0 else {
            return false
        }
        guard let baseline = lifetimeEarningsBaselineUSDC else {
            lifetimeEarningsBaselineUSDC = lifetimeUSDC
            return true
        }
        // Round to whole micro-USDC so 0.01 is not missed by float error.
        let earnedMicro = ((lifetimeUSDC - baseline) * 1_000_000).rounded()
        guard earnedMicro >= (Self.firstEarningUSDC * 1_000_000).rounded() else { return false }
        firstCentEarnedAt = now
        return true
    }
}

/// Reads and writes the timeline file. Failures are ignored: the KPI must
/// never affect setup or serving.
@MainActor
final class OnboardingTimelineStore {
    static let shared = OnboardingTimelineStore()

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Malibu/onboarding-timeline.json")
    }

    private let url: URL
    private let now: () -> Date
    private(set) var timeline: OnboardingTimeline

    init(url: URL = OnboardingTimelineStore.defaultURL, now: @escaping () -> Date = Date.init) {
        self.url = url
        self.now = now
        timeline = Self.read(url) ?? OnboardingTimeline()
    }

    func recordInstallStart() { update { $0.recordInstallStart(at: $1) } }
    func recordModelLoaded() { update { $0.recordModelLoaded(at: $1) } }
    func recordFirstRequestPassed() { update { $0.recordFirstRequestPassed(at: $1) } }
    func recordLifetimeEarnings(_ lifetimeUSDC: Double) {
        // Skip the read and write once the timeline is complete or unstarted.
        guard timeline.installStartedAt != nil, !timeline.isComplete else { return }
        update { $0.recordLifetimeEarnings(lifetimeUSDC, at: $1) }
    }

    private func update(_ change: (inout OnboardingTimeline, Date) -> Bool) {
        var next = timeline
        guard change(&next, now()) else { return }
        timeline = next
        write(next)
    }

    private static func read(_ url: URL) -> OnboardingTimeline? {
        guard let data = try? Data(contentsOf: url) else { return nil }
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
        try? data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
