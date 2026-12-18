import Foundation

/// Outcome of one coordinator fetch for a single earnings component.
enum CoordinatorFetched<Value: Sendable>: Sendable {
    /// The client is not configured, or this round did not need it.
    case notAttempted
    case value(Value)
    case failed

    var value: Value? {
        if case let .value(value) = self { return value }
        return nil
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    var wasAttempted: Bool {
        if case .notAttempted = self { return false }
        return true
    }
}

/// The raw coordinator responses behind the metrics earnings view. They are
/// kept raw so the accrual and wallet freshness windows are judged when the
/// metrics response is built, not when the data was fetched.
struct CoordinatorEarningsFetchOutcome: Sendable {
    var earnings: CoordinatorFetched<ProviderEarningsSummary> = .notAttempted
    var accrual: CoordinatorFetched<MalibuAccrualSummary> = .notAttempted
    var walletStatus: CoordinatorFetched<ProviderWalletStatusSummary> = .notAttempted

    /// True when every component this round tried failed, which means the
    /// coordinator could not be reached or refused the provider token. A
    /// partial failure keeps the last good value of the failed component but
    /// does not back off the components that still answer.
    var allAttemptedFailed: Bool {
        let attempted = [earnings.wasAttempted, accrual.wasAttempted, walletStatus.wasAttempted]
        let failed = [earnings.isFailed, accrual.isFailed, walletStatus.isFailed]
        return attempted.contains(true) && attempted == failed
    }
}

/// The values the metrics path composes into `ProviderEarningsSummary`.
struct CoordinatorEarningsInputs: Sendable, Equatable {
    var earnings: ProviderEarningsSummary?
    var accrual: MalibuAccrualSummary?
    var walletStatus: ProviderWalletStatusSummary?
    var accrualConfigured: Bool
    var walletConfigured: Bool
    /// Seconds since the last refresh that returned any data; nil before the
    /// first one.
    var ageSeconds: TimeInterval?
    /// True when the cached `earnings` must not be reported as fresh: the
    /// earnings request failed in the latest refresh, or the cached value is
    /// older than `2 * ttl`. `composeEarnings` then clears
    /// `earnings_projection_fresh` so the app never shows an old value as
    /// current.
    var earningsStale: Bool = false
}

/// Caches the provider's coordinator earnings, accrual and wallet responses
/// for the control-socket metrics path.
///
/// Malibu.app sends `metrics_request` every few seconds. Without this cache
/// each request fetched `GET /providers/{id}/earnings` and
/// `GET /v1/provider/malibu-accrual` live, so coordinator load scaled with the
/// app's poll rate. The cache serves the last good responses and refreshes in
/// the background:
/// - at most once per `ttl` on its own;
/// - sooner (but not more often than `minRefreshInterval`) once the provider
///   has served a request since the last refresh, which is the event that
///   changes earnings and the one Malibu.app re-polls after;
/// - `projectionRefreshLead` before the cached reward projection's
///   `stale_after` (the coordinator bounds that window to 60 s), so the app
///   keeps seeing a fresh projection. A request that arrives after the cached
///   projection went stale waits for the refresh rather than being told the
///   projection is unavailable;
/// - after a refresh in which every request failed, it keeps the last good
///   values and waits `ttl * 2^(n-1)` (capped at `maxBackoff`) before trying
///   again.
/// Concurrent requests share one in-flight refresh. Only the very first
/// request waits for the coordinator, so the first metrics response is not
/// empty; every later request is answered from the cache at once.
actor CoordinatorEarningsCache {
    struct Policy: Sendable, Equatable {
        var ttl: TimeInterval = 60
        var minRefreshInterval: TimeInterval = 20
        var projectionRefreshLead: TimeInterval = 10
        var maxBackoff: TimeInterval = 600

        static let standard = Policy()

        func backoff(consecutiveFailures: Int) -> TimeInterval {
            guard consecutiveFailures > 0 else { return ttl }
            let exponent = min(consecutiveFailures - 1, 16)
            return min(ttl * pow(2, Double(exponent)), maxBackoff)
        }
    }

    typealias Fetcher = @Sendable () async -> CoordinatorEarningsFetchOutcome

    private let fetcher: Fetcher
    private let policy: Policy
    /// Wall clock, used only to judge the coordinator's projection windows
    /// (`stale_after` is a wall-clock time).
    private let clock: @Sendable () -> Date
    /// Monotonic seconds, used for all refresh scheduling so a wall-clock
    /// step (NTP, the user changing the time) cannot stall refreshes.
    private let uptime: @Sendable () -> TimeInterval
    private let accrualConfigured: Bool
    private let walletConfigured: Bool

    private var earnings: ProviderEarningsSummary?
    private var accrual: MalibuAccrualSummary?
    private var walletStatus: ProviderWalletStatusSummary?
    private var lastGoodAt: TimeInterval?
    private var lastAttemptAt: TimeInterval?
    private var nextRefreshAt: TimeInterval?
    private var earningsAt: TimeInterval?
    private var earningsFailedLastRound = false
    private var consecutiveFailures = 0
    private var servedRequestsAtLastAttempt: Int?
    private var inFlight: Task<Void, Never>?
    private var firstRefreshFinished = false
    private(set) var fetchCount = 0

    init(
        accrualConfigured: Bool,
        walletConfigured: Bool,
        policy: Policy = .standard,
        clock: (@Sendable () -> Date)? = nil,
        uptime: (@Sendable () -> TimeInterval)? = nil,
        fetcher: @escaping Fetcher
    ) {
        self.accrualConfigured = accrualConfigured
        self.walletConfigured = walletConfigured
        self.policy = policy
        let wallClock = clock ?? { Date() }
        self.clock = wallClock
        if let uptime {
            self.uptime = uptime
        } else if clock != nil {
            // A test that injects only a wall clock drives both from it.
            self.uptime = { wallClock().timeIntervalSince1970 }
        } else {
            self.uptime = { ProcessInfo.processInfo.systemUptime }
        }
        self.fetcher = fetcher
    }

    /// Builds the cache over the live coordinator clients, or nil when there
    /// is nothing to fetch.
    static func live(
        providerEarningsClient: ProviderEarningsClient?,
        malibuAccrualClient: MalibuAccrualClient?,
        providerWalletStatusClient: ProviderWalletStatusClient?,
        providerToken: String?,
        policy: Policy = .standard
    ) -> CoordinatorEarningsCache? {
        guard let token = providerToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty,
              providerEarningsClient != nil || malibuAccrualClient != nil || providerWalletStatusClient != nil
        else { return nil }
        return CoordinatorEarningsCache(
            accrualConfigured: malibuAccrualClient != nil,
            walletConfigured: providerWalletStatusClient != nil,
            policy: policy
        ) {
            await ControlMetricsBuilder.fetchCoordinatorEarnings(
                providerEarningsClient: providerEarningsClient,
                malibuAccrualClient: malibuAccrualClient,
                providerWalletStatusClient: providerWalletStatusClient,
                bearerToken: token,
                now: Date()
            )
        }
    }

    /// Returns the cached coordinator inputs, starting a background refresh
    /// when one is due. `servedRequestsTotal` is the provider's served-request
    /// counter; a change since the last refresh makes the next refresh due
    /// after `minRefreshInterval` instead of `ttl`.
    func current(servedRequestsTotal: Int?) async -> CoordinatorEarningsInputs {
        let now = clock()
        let mono = uptime()
        if !firstRefreshFinished {
            // First request: wait (sharing one fetch with any concurrent
            // first requests) so the app does not see an empty earnings view.
            await startRefreshIfIdle(servedRequestsTotal: servedRequestsTotal, mono: mono).value
        } else if let inFlight, projectionWentStale(now: now, mono: mono) {
            await inFlight.value
        } else if refreshIsDue(servedRequestsTotal: servedRequestsTotal, now: now, mono: mono) {
            let task = startRefreshIfIdle(servedRequestsTotal: servedRequestsTotal, mono: mono)
            if projectionWentStale(now: now, mono: mono) { await task.value }
        }
        return inputs(mono: uptime())
    }

    /// Waits for an in-flight refresh. Test hook.
    func waitForPendingRefresh() async {
        await inFlight?.value
    }

    private func refreshIsDue(servedRequestsTotal: Int?, now: Date, mono: TimeInterval) -> Bool {
        guard inFlight == nil else { return false }
        if let nextRefreshAt, mono >= nextRefreshAt { return true }
        // Early refreshes never cut a failure backoff short.
        guard consecutiveFailures == 0,
              let lastAttemptAt,
              mono - lastAttemptAt >= policy.minRefreshInterval
        else { return false }
        if let servedRequestsTotal,
           let servedRequestsAtLastAttempt,
           servedRequestsTotal != servedRequestsAtLastAttempt {
            return true
        }
        if projectionWentStale(now: now, mono: mono) { return true }
        if let staleAfter = selectedProjectionStaleAfter(now: now),
           now >= staleAfter.addingTimeInterval(-policy.projectionRefreshLead) {
            return true
        }
        return false
    }

    /// The `stale_after` of the reward projection the metrics path would show
    /// now: the accrual bundle when fresh, else the wallet fallback. Nil when
    /// neither is fresh or the coordinator sent no freshness bounds.
    private func selectedProjectionStaleAfter(now: Date) -> Date? {
        if accrualConfigured, let accrual, accrual.isFresh(at: now) {
            return accrual.projectionFreshness.staleAfter
        }
        if walletConfigured, let walletStatus, walletStatus.isFresh(at: now) {
            return walletStatus.projectionFreshness.staleAfter
        }
        return nil
    }

    /// True when a reward projection was cached but none is fresh any more,
    /// so serving the cache would report the projection as unavailable.
    /// While backing off after failures the cache is served as is.
    private func projectionWentStale(now: Date, mono: TimeInterval) -> Bool {
        guard consecutiveFailures == 0,
              let lastAttemptAt,
              mono - lastAttemptAt >= policy.minRefreshInterval || inFlight != nil
        else { return false }
        let cachedAccrual = accrualConfigured ? accrual : nil
        let cachedWallet = walletConfigured ? walletStatus : nil
        guard cachedAccrual != nil || cachedWallet != nil else { return false }
        let accrualFresh = cachedAccrual?.isFresh(at: now) ?? false
        let walletFresh = cachedWallet?.isFresh(at: now) ?? false
        return !accrualFresh && !walletFresh
    }

    private func startRefreshIfIdle(servedRequestsTotal: Int?, mono: TimeInterval) -> Task<Void, Never> {
        if let inFlight { return inFlight }
        lastAttemptAt = mono
        if let servedRequestsTotal { servedRequestsAtLastAttempt = servedRequestsTotal }
        fetchCount += 1
        let fetcher = self.fetcher
        let task = Task {
            let outcome = await fetcher()
            self.apply(outcome)
        }
        inFlight = task
        return task
    }

    private func apply(_ outcome: CoordinatorEarningsFetchOutcome) {
        let now = uptime()
        inFlight = nil
        firstRefreshFinished = true
        if let value = outcome.earnings.value {
            earnings = value
            earningsAt = now
        }
        if outcome.earnings.wasAttempted {
            earningsFailedLastRound = outcome.earnings.isFailed
        }
        if let value = outcome.accrual.value { accrual = value }
        if let value = outcome.walletStatus.value { walletStatus = value }
        if outcome.allAttemptedFailed {
            consecutiveFailures += 1
            let wait = policy.backoff(consecutiveFailures: consecutiveFailures)
            nextRefreshAt = now + wait
            let age = lastGoodAt.map { String(Int(now - $0)) } ?? "none"
            let line = "event=coordinator_earnings_refresh_failed consecutive=\(consecutiveFailures) "
                + "last_good_age_s=\(age) retry_in_s=\(Int(wait))\n"
            FileHandle.standardError.write(Data(line.utf8))
        } else {
            consecutiveFailures = 0
            lastGoodAt = now
            nextRefreshAt = now + policy.ttl
        }
    }

    private func inputs(mono: TimeInterval) -> CoordinatorEarningsInputs {
        let earningsAge = earningsAt.map { max(0, mono - $0) }
        return CoordinatorEarningsInputs(
            earnings: earnings,
            accrual: accrual,
            walletStatus: walletStatus,
            accrualConfigured: accrualConfigured,
            walletConfigured: walletConfigured,
            ageSeconds: lastGoodAt.map { max(0, mono - $0) },
            earningsStale: earnings != nil
                && (earningsFailedLastRound || (earningsAge ?? .infinity) > 2 * policy.ttl)
        )
    }
}
