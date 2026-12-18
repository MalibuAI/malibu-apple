import Foundation

/// Wire payload for metrics_response (SPEC-025 §5.2 / Session C3).
public struct ControlMetricsSnapshot: Equatable, Sendable {
    public var earningsUsdc: Double?
    public var malibuAccrued: Double?
    public var providerEarnings: ProviderEarningsSummary?
    public var gpuC: Double?
    public var gpuUtilizationPct: Double?
    public var latencyP50Ms: Int?
    public var uptimeSec: Int = 0
    public var requestsServedToday: Int?
    public var requestsServedAllTime: Int?
    public var requestsPerMinute: Double?
    public var inputTokensToday: Int64?
    public var outputTokensToday: Int64?
    public var inputTokensAllTime: Int64?
    public var outputTokensAllTime: Int64?
    public var queueDepth: Int?

    public init(
        earningsUsdc: Double? = nil,
        malibuAccrued: Double? = nil,
        providerEarnings: ProviderEarningsSummary? = nil,
        gpuC: Double? = nil,
        gpuUtilizationPct: Double? = nil,
        latencyP50Ms: Int? = nil,
        uptimeSec: Int = 0,
        requestsServedToday: Int? = nil,
        requestsServedAllTime: Int? = nil,
        requestsPerMinute: Double? = nil,
        inputTokensToday: Int64? = nil,
        outputTokensToday: Int64? = nil,
        inputTokensAllTime: Int64? = nil,
        outputTokensAllTime: Int64? = nil,
        queueDepth: Int? = nil
    ) {
        self.earningsUsdc = earningsUsdc
        self.malibuAccrued = malibuAccrued
        self.providerEarnings = providerEarnings
        self.gpuC = gpuC
        self.gpuUtilizationPct = gpuUtilizationPct
        self.latencyP50Ms = latencyP50Ms
        self.uptimeSec = uptimeSec
        self.requestsServedToday = requestsServedToday
        self.requestsServedAllTime = requestsServedAllTime
        self.requestsPerMinute = requestsPerMinute
        self.inputTokensToday = inputTokensToday
        self.outputTokensToday = outputTokensToday
        self.inputTokensAllTime = inputTokensAllTime
        self.outputTokensAllTime = outputTokensAllTime
        self.queueDepth = queueDepth
    }

    static func from(
        provider snapshot: ProviderSnapshot,
        providerEarnings: ProviderEarningsSummary?
    ) -> ControlMetricsSnapshot {
        // Requests per minute over the since-last window (the heartbeat
        // resets it). A 15 s floor keeps one request just after a reset from
        // reading as a burst.
        let rpm: Double?
        if let started = snapshot.windowStartedAt {
            let minutes = max(Date().timeIntervalSince(started), 15) / 60
            rpm = Double(snapshot.requestsServedSinceLast) / minutes
        } else {
            rpm = nil
        }
        return ControlMetricsSnapshot(
            earningsUsdc: providerEarnings?.usdcToday,
            malibuAccrued: providerEarnings?.malibuToday,
            providerEarnings: providerEarnings,
            gpuC: nil,
            gpuUtilizationPct: snapshot.gpuUtilizationPercent,
            latencyP50Ms: snapshot.avgLatencyMSSinceLast.map { Int($0.rounded()) },
            uptimeSec: snapshot.uptimeSeconds,
            requestsServedToday: snapshot.requestsToday,
            requestsServedAllTime: snapshot.requestsTotal,
            requestsPerMinute: rpm,
            inputTokensToday: snapshot.inputTokensToday,
            outputTokensToday: snapshot.outputTokensToday,
            inputTokensAllTime: snapshot.inputTokensAllTime,
            outputTokensAllTime: snapshot.outputTokensAllTime,
            queueDepth: snapshot.requestsQueued
        )
    }
}

enum ControlMetricsBuilder {
	/// Live path: fetches the coordinator earnings on every call. The control
	/// socket uses `build(providerStatus:earningsCache:)` instead.
	static func build(
		providerStatus: ProviderStatus?,
		providerEarningsClient: ProviderEarningsClient?,
		malibuAccrualClient: MalibuAccrualClient?,
		providerWalletStatusClient: ProviderWalletStatusClient? = nil,
		providerToken: String?,
		now: Date = Date()
	) async -> ControlMetricsSnapshot {
        guard let providerStatus else {
            return ControlMetricsSnapshot()
        }
        // CS-3: the control-socket metrics poll (Malibu.app UI cadence) must NOT
        // reset the since-last window. That window is owned by the coordinator
        // heartbeat (CoordinatorClient.sendHeartbeat), whose since-last deltas feed
        // autotune demand ranking and SPEC-023 payout-first scoring. Draining it
        // here — the two share one ProviderStatus instance — truncated the next
        // heartbeat's window to the post-poll sliver. Read without resetting.
        let snapshot = await providerStatus.snapshot(resetWindow: false)
        var earnings: ProviderEarningsSummary?
        if let token = providerToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            let outcome = await fetchCoordinatorEarnings(
                providerEarningsClient: providerEarningsClient,
                malibuAccrualClient: malibuAccrualClient,
                providerWalletStatusClient: providerWalletStatusClient,
                bearerToken: token,
                now: now
            )
            earnings = composeEarnings(CoordinatorEarningsInputs(
                earnings: outcome.earnings.value,
                accrual: outcome.accrual.value,
                walletStatus: outcome.walletStatus.value,
                accrualConfigured: malibuAccrualClient != nil,
                walletConfigured: providerWalletStatusClient != nil,
                ageSeconds: 0
            ), now: now)
        }
        return .from(
            provider: snapshot,
            providerEarnings: earnings
        )
    }

	/// Cached path: serves the coordinator earnings from `earningsCache`,
	/// which refreshes them in the background (see `CoordinatorEarningsCache`).
	static func build(
		providerStatus: ProviderStatus?,
		earningsCache: CoordinatorEarningsCache?,
		now: @Sendable () -> Date = { Date() }
	) async -> ControlMetricsSnapshot {
        guard let providerStatus else {
            return ControlMetricsSnapshot()
        }
        // CS-3: read without resetting the heartbeat's since-last window.
        let snapshot = await providerStatus.snapshot(resetWindow: false)
        var earnings: ProviderEarningsSummary?
        if let earningsCache {
            let inputs = await earningsCache.current(servedRequestsTotal: snapshot.requestsTotal)
            earnings = composeEarnings(inputs, now: now())
        }
        return .from(
            provider: snapshot,
            providerEarnings: earnings
        )
    }

	/// Fetches the coordinator responses behind the earnings view. The wallet
	/// endpoint is only asked when the accrual bundle is missing or stale.
	static func fetchCoordinatorEarnings(
		providerEarningsClient: ProviderEarningsClient?,
		malibuAccrualClient: MalibuAccrualClient?,
		providerWalletStatusClient: ProviderWalletStatusClient?,
		bearerToken token: String,
		now: Date
	) async -> CoordinatorEarningsFetchOutcome {
        var outcome = CoordinatorEarningsFetchOutcome()
        if let providerEarningsClient {
            if let value = try? await providerEarningsClient.fetch(bearerToken: token) {
                outcome.earnings = .value(value)
            } else {
                outcome.earnings = .failed
            }
        }
        var accrualFresh = false
        if let malibuAccrualClient {
            if let value = try? await malibuAccrualClient.fetch(bearerToken: token) {
                outcome.accrual = .value(value)
                accrualFresh = value.isFresh(at: now)
            } else {
                outcome.accrual = .failed
            }
        }
        if !accrualFresh, let providerWalletStatusClient {
            if let value = try? await providerWalletStatusClient.fetch(bearerToken: token) {
                outcome.walletStatus = .value(value)
            } else {
                outcome.walletStatus = .failed
            }
        }
        return outcome
    }

	/// Merges coordinator responses into the earnings summary, judging the
	/// accrual and wallet freshness windows at `now`.
	static func composeEarnings(
		_ inputs: CoordinatorEarningsInputs,
		now: Date
	) -> ProviderEarningsSummary? {
        var earnings = inputs.earnings
        if inputs.earningsStale {
            // Keep the last good figures, but never label them fresh.
            earnings = earnings?.markingEarningsProjectionStale()
        }
        var rewardProjectionAttempted = false
        var selectedRewardProjection = false
        if inputs.accrualConfigured {
            rewardProjectionAttempted = true
            if let accrual = inputs.accrual, accrual.isFresh(at: now) {
                earnings = earnings?.merging(accrual: accrual) ?? .from(accrual: accrual)
                selectedRewardProjection = true
            }
        }
        // The wallet endpoint is a whole-bundle fallback. Never overwrite
        // any field from a coherent accrual response with a separately
        // constructed wallet response.
        if !selectedRewardProjection, inputs.walletConfigured {
            rewardProjectionAttempted = true
            if let walletStatus = inputs.walletStatus, walletStatus.isFresh(at: now) {
                earnings = earnings?.merging(walletStatus: walletStatus)
                    ?? ProviderEarningsSummary.unavailableWalletStatus().merging(walletStatus: walletStatus)
                selectedRewardProjection = true
            }
        }
        if rewardProjectionAttempted && !selectedRewardProjection {
            earnings = earnings?.markingWalletStatusUnavailable() ?? .unavailableWalletStatus()
        }
        return earnings
    }
}

extension ControlSocketCodec {
    static func encodeMetrics(_ metrics: ControlMetricsSnapshot) throws -> Data {
        try encode(.metricsResponse(metrics))
    }
}
