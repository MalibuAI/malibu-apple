import Foundation
import XCTest
@testable import MacProviderCLILib

final class ControlMetricsBuilderTests: XCTestCase {
    private func makeCapacity() -> ProviderCapacity {
        ProviderCapacity(maxContextOverride: 50_000, maxConcurrencyOverride: 4)
    }

    // CS-3 regression: the control-socket metrics poll shares one ProviderStatus
    // instance with the coordinator heartbeat. The poll must READ the since-last
    // window without RESETTING it, so the next heartbeat still reports the full
    // window. Before the fix, build() reset the window and the heartbeat saw 0.
    func testMetricsBuildDoesNotDrainHeartbeatWindow() async {
        let status = ProviderStatus(modelID: "m", modelLoaded: true, capacity: makeCapacity())
        await status.finishRequest(startedAt: Date(), completion: nil, failed: false)

        // A Malibu.app metrics poll lands between two heartbeats.
        _ = await ControlMetricsBuilder.build(
            providerStatus: status,
            providerEarningsClient: nil,
            malibuAccrualClient: nil,
            providerWalletStatusClient: nil,
            providerToken: nil
        )

        // The heartbeat (resetWindow: true) must still observe the request the
        // poll read — the poll did not steal it from the since-last window.
        let heartbeat = await status.snapshot(resetWindow: true)
        XCTAssertEqual(heartbeat.requestsServedSinceLast, 1)

        // And the heartbeat, which owns rollover, has now cleared the window.
        let afterHeartbeat = await status.snapshot(resetWindow: false)
        XCTAssertEqual(afterHeartbeat.requestsServedSinceLast, 0)
    }

    func testMalformedWalletStatusPreservesFreshAccrualInMetricsPath() async throws {
        let snapshot = await buildSnapshot(walletJSON: Self.walletMalformedAuditJSON)

        let earnings = try XCTUnwrap(snapshot.providerEarnings)
        XCTAssertTrue(earnings.walletBound)
        XCTAssertEqual(earnings.trustTier, "trusted")
        XCTAssertEqual(earnings.malibuAllTime, 10)
        XCTAssertEqual(earnings.malibuWithdrawable, 10)
        XCTAssertEqual(earnings.malibuHeld, 0)
        XCTAssertEqual(earnings.economicCriteria, ["E2"])
        XCTAssertEqual(earnings.additionalCriteria, ["A3"])
        XCTAssertEqual(earnings.malibuRewardEligibility?.primaryReason, "withdrawable_balance_available")
        XCTAssertTrue(earnings.malibuProjectionFresh)
    }

    func testMalformedWalletStatusWithoutFreshAccrualFailsClosedInMetricsPath() async throws {
        let snapshot = await buildSnapshot(
            walletJSON: Self.walletMalformedAuditJSON,
            includeAccrualClient: false
        )

        let earnings = try XCTUnwrap(snapshot.providerEarnings)
        XCTAssertFalse(earnings.walletBound)
        XCTAssertNil(earnings.malibuWithdrawable)
        XCTAssertNil(earnings.malibuRewardEligibility)
        XCTAssertFalse(earnings.malibuProjectionFresh)
    }

    func testMissingWalletRewardEligibilityPreservesFreshAccrualInMetricsPath() async throws {
        let snapshot = await buildSnapshot(walletJSON: Self.walletMissingRewardEligibilityJSON)

        let earnings = try XCTUnwrap(snapshot.providerEarnings)
        XCTAssertTrue(earnings.walletBound)
        XCTAssertEqual(earnings.trustTier, "trusted")
        XCTAssertEqual(earnings.malibuAllTime, 10)
        XCTAssertEqual(earnings.malibuWithdrawable, 10)
        XCTAssertEqual(earnings.malibuHeld, 0)
        XCTAssertEqual(earnings.economicCriteria, ["E2"])
        XCTAssertEqual(earnings.additionalCriteria, ["A3"])
        XCTAssertEqual(earnings.malibuRewardEligibility?.primaryReason, "withdrawable_balance_available")
        XCTAssertTrue(earnings.malibuProjectionFresh)
    }

    func testMissingWalletRewardEligibilityWithoutFreshAccrualFailsClosedInMetricsPath() async throws {
        let snapshot = await buildSnapshot(
            walletJSON: Self.walletMissingRewardEligibilityJSON,
            includeAccrualClient: false
        )

        let earnings = try XCTUnwrap(snapshot.providerEarnings)
        XCTAssertFalse(earnings.walletBound)
        XCTAssertNil(earnings.malibuWithdrawable)
        XCTAssertNil(earnings.malibuRewardEligibility)
        XCTAssertFalse(earnings.malibuProjectionFresh)
    }

    func testWalletSchemaDriftPreservesFreshAccrualInMetricsPath() async throws {
        let snapshot = await buildSnapshot(
            walletJSON: Self.walletSchemaDriftJSON,
            includeAccrualClient: true
        )

        let earnings = try XCTUnwrap(snapshot.providerEarnings)
        XCTAssertTrue(earnings.walletBound)
        XCTAssertEqual(earnings.trustTier, "trusted")
        XCTAssertEqual(earnings.malibuAllTime, 10)
        XCTAssertEqual(earnings.malibuWithdrawable, 10)
        XCTAssertEqual(earnings.malibuHeld, 0)
        XCTAssertEqual(earnings.malibuDailyCap, 25)
        XCTAssertEqual(earnings.malibuWalletDailyCap, 100)
        XCTAssertEqual(earnings.trustCriteriaMet, 4)
        XCTAssertEqual(earnings.trustCriteriaRequired, 4)
        XCTAssertEqual(earnings.economicCriteria, ["E2"])
        XCTAssertEqual(earnings.additionalCriteria, ["A3"])
        XCTAssertEqual(earnings.malibuRewardEligibility?.primaryReason, "withdrawable_balance_available")
        XCTAssertTrue(earnings.malibuProjectionFresh)
    }

    func testWalletSchemaDriftWithoutFreshAccrualFailsClosedInMetricsPath() async throws {
        let snapshot = await buildSnapshot(
            walletJSON: Self.walletSchemaDriftJSON,
            includeAccrualClient: false
        )

        let earnings = try XCTUnwrap(snapshot.providerEarnings)
        XCTAssertFalse(earnings.walletBound)
        XCTAssertNil(earnings.malibuAllTime)
        XCTAssertNil(earnings.malibuWithdrawable)
        XCTAssertNil(earnings.malibuHeld)
        XCTAssertNil(earnings.malibuDailyCap)
        XCTAssertNil(earnings.malibuWalletDailyCap)
        XCTAssertNil(earnings.malibuRewardEligibility)
        XCTAssertFalse(earnings.malibuProjectionFresh)
    }

    func testCompleteAccrualBundleWinsWithoutMixingConflictingWalletFields() async throws {
        let wallet = Self.walletMalformedAuditJSON
            .replacingOccurrences(of: #""accrued_malibu": "10""#, with: #""accrued_malibu": "99""#)
            .replacingOccurrences(of: #""withdrawable_malibu": "10""#, with: #""withdrawable_malibu": "0""#)
            .replacingOccurrences(of: #""held_malibu": "0""#, with: #""held_malibu": "99""#)
            .replacingOccurrences(of: #""trust_tier": "trusted""#, with: #""trust_tier": "provisional""#)
            .replacingOccurrences(of: #""earning_state": "eligible_idle""#, with: #""earning_state": "held""#)
            .replacingOccurrences(of: #""withdrawal_state": "withdrawable""#, with: #""withdrawal_state": "held""#)
            .replacingOccurrences(of: #""primary_reason": "withdrawable_balance_available""#, with: #""primary_reason": "held_provisional_trust_tier""#)
            .replacingOccurrences(of: #""reasons": ["withdrawable_balance_available"]"#, with: #""reasons": ["held_provisional_trust_tier"]"#)
            .replacingOccurrences(of: #""amount_malibu": "not-a-number""#, with: #""amount_malibu": "1""#)

        let snapshot = await buildSnapshot(walletJSON: wallet)
        let earnings = try XCTUnwrap(snapshot.providerEarnings)

        XCTAssertEqual(earnings.trustTier, "trusted")
        XCTAssertEqual(earnings.malibuAllTime, 10)
        XCTAssertEqual(earnings.malibuWithdrawable, 10)
        XCTAssertEqual(earnings.malibuHeld, 0)
        XCTAssertEqual(earnings.malibuRewardEligibility?.primaryReason, "withdrawable_balance_available")
    }

    func testExpiredAccrualUsesCompleteWalletFallback() async throws {
        let staleAccrual = try Self.addingFreshness(
            to: Self.accrualEligibleJSON,
            generatedAt: "2026-09-10T00:00:00Z",
            staleAfter: "2026-09-10T01:00:00Z"
        )
        let wallet = Self.walletMalformedAuditJSON
            .replacingOccurrences(of: #""amount_malibu": "not-a-number""#, with: #""amount_malibu": "1""#)
        let snapshot = await buildSnapshot(
            walletJSON: wallet,
            accrualJSON: staleAccrual,
            now: Date(timeIntervalSince1970: 1_789_005_600) // 2026-09-10T02:00:00Z
        )

        let earnings = try XCTUnwrap(snapshot.providerEarnings)
        XCTAssertTrue(earnings.malibuProjectionFresh)
        XCTAssertEqual(earnings.malibuAllTime, 10)
        XCTAssertEqual(earnings.malibuRewardEligibility?.primaryReason, "withdrawable_balance_available")
        XCTAssertEqual(earnings.malibuHoldReasons, [], "wallet fallback must not inherit holds from another endpoint")
    }

    func testExpiredRewardEndpointsDoNotEraseIndependentFreshUSDC() async throws {
        let staleAccrual = try Self.addingFreshness(
            to: Self.accrualEligibleJSON,
            generatedAt: "2026-09-10T00:00:00Z",
            staleAfter: "2026-09-10T01:00:00Z"
        )
        let validWallet = Self.walletMalformedAuditJSON
            .replacingOccurrences(of: #""amount_malibu": "not-a-number""#, with: #""amount_malibu": "1""#)
        let staleWallet = try Self.addingFreshness(
            to: validWallet,
            generatedAt: "2026-09-10T00:00:00Z",
            staleAfter: "2026-09-10T01:00:00Z"
        )
        let snapshot = await buildSnapshot(
            walletJSON: staleWallet,
            accrualJSON: staleAccrual,
            earningsJSON: #"{"usdc_today":7,"unpaid_ledger_backlog_usdc":2}"#,
            now: Date(timeIntervalSince1970: 1_789_005_600)
        )

        let earnings = try XCTUnwrap(snapshot.providerEarnings)
        XCTAssertTrue(earnings.earningsProjectionFresh)
        XCTAssertEqual(snapshot.earningsUsdc, 7)
        XCTAssertFalse(earnings.malibuProjectionFresh)
        XCTAssertNil(earnings.malibuAllTime)
        XCTAssertNil(earnings.malibuWithdrawable)
        XCTAssertNil(earnings.malibuRewardEligibility)
    }

    func testNegativeAccrualCannotPromoteEligibilityAndFallsBackCoherently() async throws {
        let negativeAccrual = Self.accrualEligibleJSON
            .replacingOccurrences(of: #""held_malibu": "0""#, with: #""held_malibu": "-1""#)
        let wallet = Self.walletMalformedAuditJSON
            .replacingOccurrences(of: #""amount_malibu": "not-a-number""#, with: #""amount_malibu": "1""#)
        let snapshot = await buildSnapshot(walletJSON: wallet, accrualJSON: negativeAccrual)

        let earnings = try XCTUnwrap(snapshot.providerEarnings)
        XCTAssertTrue(earnings.malibuProjectionFresh)
        XCTAssertEqual(earnings.malibuHeld, 0)
        XCTAssertEqual(earnings.malibuWithdrawable, 10)
        XCTAssertEqual(earnings.malibuRewardEligibility?.withdrawalState, "withdrawable")
    }

    // The control socket serves earnings from CoordinatorEarningsCache: repeated
    // metrics polls reach each coordinator endpoint once per refresh, and the
    // cached accrual's freshness window is judged when each response is built.
    func testCachedMetricsPathFetchesOnceAndJudgesFreshnessAtServeTime() async throws {
        let status = ProviderStatus(modelID: "m", modelLoaded: true, capacity: makeCapacity())
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ControlMetricsMockURLProtocol.self]
        let session = URLSession(configuration: config)
        let accrual = try Self.addingFreshness(
            to: Self.accrualEligibleJSON,
            generatedAt: "2026-09-10T00:00:00Z",
            staleAfter: "2026-09-10T00:01:00Z"
        )
        let counts = RequestCounter()
        ControlMetricsMockURLProtocol.requestHandler = { request in
            counts.record(request.url?.path ?? "")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            switch request.url?.path {
            case "/v1/provider/malibu-accrual": return (response, Data(accrual.utf8))
            case "/v1/provider/wallet": return (response, Data(Self.walletMalformedAuditJSON.utf8))
            default: return (response, Data(#"{"usdc_today":7}"#.utf8))
            }
        }
        defer { ControlMetricsMockURLProtocol.requestHandler = nil }

        let cache = try XCTUnwrap(CoordinatorEarningsCache.live(
            providerEarningsClient: ProviderEarningsClient(
                earningsURL: URL(string: "https://coordinator.test/providers/mp-test/earnings")!,
                session: session
            ),
            malibuAccrualClient: MalibuAccrualClient(
                accrualURL: URL(string: "https://coordinator.test/v1/provider/malibu-accrual")!,
                session: session
            ),
            providerWalletStatusClient: ProviderWalletStatusClient(
                walletURL: URL(string: "https://coordinator.test/v1/provider/wallet")!,
                session: session
            ),
            providerToken: "provider-token"
        ))

        let insideWindow = Date(timeIntervalSince1970: 1_788_998_430) // 2026-09-10T00:00:30Z
        for _ in 0..<5 {
            let snapshot = await ControlMetricsBuilder.build(
                providerStatus: status, earningsCache: cache, now: { insideWindow }
            )
            XCTAssertEqual(snapshot.earningsUsdc, 7)
            XCTAssertEqual(snapshot.providerEarnings?.malibuProjectionFresh, true)
            XCTAssertEqual(snapshot.providerEarnings?.malibuAllTime, 10)
        }
        XCTAssertEqual(counts.count("/providers/mp-test/earnings"), 1)
        XCTAssertEqual(counts.count("/v1/provider/malibu-accrual"), 1)

        // Same cached bundle, served after its stale_after: fails closed.
        let afterWindow = Date(timeIntervalSince1970: 1_789_005_600) // 2026-09-10T02:00:00Z
        let stale = await ControlMetricsBuilder.build(
            providerStatus: status, earningsCache: cache, now: { afterWindow }
        )
        XCTAssertEqual(stale.earningsUsdc, 7)
        XCTAssertEqual(stale.providerEarnings?.malibuProjectionFresh, false)
        XCTAssertNil(stale.providerEarnings?.malibuWithdrawable)
        XCTAssertEqual(counts.count("/v1/provider/malibu-accrual"), 1)
    }

    // The coordinator bounds a reward projection to 60 s, so the cache must
    // refresh ahead of stale_after or the app would flip to "projection
    // unavailable" between refreshes.
    func testEarningsCacheRefreshesAheadOfAccrualStaleAfter() async throws {
        let clock = EarningsCacheTestClock()
        let t0 = clock.now()
        let coordinator = ScriptedCoordinator([
            try Self.accrualOutcome(generatedAt: t0, staleAfter: t0.addingTimeInterval(60)),
            try Self.accrualOutcome(generatedAt: t0.addingTimeInterval(50), staleAfter: t0.addingTimeInterval(110)),
            try Self.accrualOutcome(generatedAt: t0.addingTimeInterval(100), staleAfter: t0.addingTimeInterval(160)),
        ])
        let cache = CoordinatorEarningsCache(
            accrualConfigured: true,
            walletConfigured: true,
            clock: { clock.now() },
            fetcher: { await coordinator.fetch() }
        )

        var fetchedAt: [Int] = []
        for elapsed in stride(from: 0, through: 140, by: 5) {
            if elapsed > 0 { clock.advance(5) }
            let before = await coordinator.calls
            let inputs = await cache.current(servedRequestsTotal: 0)
            let earnings = ControlMetricsBuilder.composeEarnings(inputs, now: clock.now())
            XCTAssertEqual(earnings?.malibuProjectionFresh, true, "projection stale at +\(elapsed)s")
            await cache.waitForPendingRefresh()
            if await coordinator.calls > before { fetchedAt.append(elapsed) }
        }
        XCTAssertEqual(fetchedAt, [0, 50, 100])
    }

    func testEarningsCacheWaitsForRefreshWhenCachedProjectionAlreadyStale() async throws {
        let clock = EarningsCacheTestClock()
        let t0 = clock.now()
        let coordinator = ScriptedCoordinator([
            try Self.accrualOutcome(generatedAt: t0, staleAfter: t0.addingTimeInterval(60)),
            try Self.accrualOutcome(generatedAt: t0.addingTimeInterval(65), staleAfter: t0.addingTimeInterval(125)),
        ])
        let cache = CoordinatorEarningsCache(
            accrualConfigured: true,
            walletConfigured: false,
            clock: { clock.now() },
            fetcher: { await coordinator.fetch() }
        )
        _ = await cache.current(servedRequestsTotal: 0)

        // No poll landed inside the refresh lead (app asleep, window hidden).
        clock.advance(70)
        let inputs = await cache.current(servedRequestsTotal: 0)
        let earnings = ControlMetricsBuilder.composeEarnings(inputs, now: clock.now())
        XCTAssertEqual(earnings?.malibuProjectionFresh, true)
        XCTAssertEqual(earnings?.malibuAllTime, 10)
        let calls = await coordinator.calls
        XCTAssertEqual(calls, 2)
    }

    func testEarningsCacheServesStaleProjectionWithoutWaitingWhileBackingOff() async throws {
        let clock = EarningsCacheTestClock()
        let t0 = clock.now()
        let coordinator = ScriptedCoordinator([
            try Self.accrualOutcome(generatedAt: t0, staleAfter: t0.addingTimeInterval(60)),
            CoordinatorEarningsFetchOutcome(accrual: .failed, walletStatus: .failed),
        ])
        let cache = CoordinatorEarningsCache(
            accrualConfigured: true,
            walletConfigured: true,
            clock: { clock.now() },
            fetcher: { await coordinator.fetch() }
        )
        _ = await cache.current(servedRequestsTotal: 0)
        clock.advance(55)
        _ = await cache.current(servedRequestsTotal: 0) // refresh ahead of stale_after; fails
        await cache.waitForPendingRefresh()

        await coordinator.hold()
        clock.advance(10)
        // Coordinator down: answered at once, projection reported unavailable.
        let inputs = await cache.current(servedRequestsTotal: 0)
        await coordinator.release()
        let earnings = ControlMetricsBuilder.composeEarnings(inputs, now: clock.now())
        XCTAssertEqual(earnings?.malibuProjectionFresh, false)
        let calls = await coordinator.calls
        XCTAssertEqual(calls, 2)
    }

    private static func accrualOutcome(generatedAt: Date, staleAfter: Date) throws -> CoordinatorEarningsFetchOutcome {
        let formatter = ISO8601DateFormatter()
        let json = try addingFreshness(
            to: accrualEligibleJSON,
            generatedAt: formatter.string(from: generatedAt),
            staleAfter: formatter.string(from: staleAfter)
        )
        let accrual = try JSONDecoder().decode(MalibuAccrualSummary.self, from: Data(json.utf8))
        return CoordinatorEarningsFetchOutcome(accrual: .value(accrual))
    }

    private func buildSnapshot(
        walletJSON: String,
        includeAccrualClient: Bool = true,
        accrualJSON: String? = nil,
        earningsJSON: String? = nil,
        now: Date = Date()
    ) async -> ControlMetricsSnapshot {
        let status = ProviderStatus(modelID: "m", modelLoaded: true, capacity: makeCapacity())
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ControlMetricsMockURLProtocol.self]
        let session = URLSession(configuration: config)
        ControlMetricsMockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer provider-token")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            switch request.url?.path {
            case "/v1/provider/malibu-accrual":
                return (response, Data((accrualJSON ?? Self.accrualEligibleJSON).utf8))
            case "/v1/provider/wallet":
                return (response, Data(walletJSON.utf8))
            case "/providers/mp-test/earnings":
                return (response, Data((earningsJSON ?? "{}").utf8))
            default:
                XCTFail("unexpected path \(request.url?.path ?? "nil")")
                return (response, Data("{}".utf8))
            }
        }
        defer { ControlMetricsMockURLProtocol.requestHandler = nil }

        return await ControlMetricsBuilder.build(
            providerStatus: status,
            providerEarningsClient: earningsJSON.map { _ in ProviderEarningsClient(
                earningsURL: URL(string: "https://coordinator.test/providers/mp-test/earnings")!,
                session: session
            ) },
            malibuAccrualClient: includeAccrualClient ? MalibuAccrualClient(
                accrualURL: URL(string: "https://coordinator.test/v1/provider/malibu-accrual")!,
                session: session
            ) : nil,
            providerWalletStatusClient: ProviderWalletStatusClient(
                walletURL: URL(string: "https://coordinator.test/v1/provider/wallet")!,
                session: session
            ),
            providerToken: "provider-token",
            now: now
        )
    }

    private static func addingFreshness(
        to json: String,
        generatedAt: String,
        staleAfter: String
    ) throws -> String {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        object["reward_projection_generated_at"] = generatedAt
        object["reward_projection_stale_after"] = staleAfter
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private static let walletSchemaDriftJSON = """
    {
      "schema_version": "provider_wallet_status.v2",
      "provider_id": "mp-test",
      "wallet_bound": true
    }
    """

    private static let accrualEligibleJSON = """
    {
      "provider_id": "mp-test",
      "accrued_malibu": "10",
      "withdrawable_malibu": "10",
      "held_malibu": "0",
      "trust_tier": "trusted",
      "wallet_bound": true,
      "trust_criteria_met": 4,
      "trust_criteria_required": 4,
      "economic_criteria": ["E2"],
      "additional_criteria": ["A3"],
      "daily_cap_malibu": 25,
      "wallet_daily_cap_malibu": 100,
      "withdrawal_hold_reasons": [],
      "reward_eligibility": {
        "schema_version": "malibu_reward_eligibility.v1",
        "earning_state": "eligible_idle",
        "withdrawal_state": "withdrawable",
        "primary_reason": "withdrawable_balance_available",
        "reasons": ["withdrawable_balance_available"]
      }
    }
    """

    private static let walletMalformedAuditJSON = """
    {
      "schema_version": "provider_wallet_status.v1",
      "provider_id": "mp-test",
      "wallet_bound": true,
      "wallet_mismatch": false,
      "reward_wallet": {
        "address": "0xReward",
        "verification_source": "provider_emission_state",
        "cap_replay_pending": false
      },
      "reward_amounts": {
        "accrued_malibu": "10",
        "withdrawable_malibu": "10",
        "held_malibu": "0",
        "provider_daily_cap_malibu": 25,
        "provider_day_malibu": "10",
        "provider_daily_capped": false,
        "wallet_daily_cap_malibu": 100,
        "wallet_day_malibu": "10",
        "wallet_daily_capped": false
      },
      "eligibility_inputs": {
        "trust_tier": "trusted",
        "quarantined": false,
        "receipt_quality": "sufficient_verified_receipts",
        "verified_receipt_count": 100,
        "required_receipt_count": 100,
        "compute_integrity_state": "unknown",
        "attestation_tier": "app_attested",
        "app_attested": true,
        "criteria_met": 4,
        "criteria_required": 4,
        "economic_criteria": ["E1", "E2"],
        "additional_criteria": ["A1", "A4"],
        "wallet_balance_ok": true,
        "uptime_ok": true
      },
      "reward_eligibility": {
        "schema_version": "malibu_reward_eligibility.v1",
        "earning_state": "eligible_idle",
        "withdrawal_state": "withdrawable",
        "primary_reason": "withdrawable_balance_available",
        "reasons": ["withdrawable_balance_available"]
      },
      "audit": {
        "events": [{
          "id": "evt-1",
          "occurred_at": "2026-08-18T01:02:00Z",
          "event_type": "wallet_daily_cap_applied",
          "amount_malibu": "not-a-number",
          "summary": "Reward hit the per-wallet daily cap."
        }]
      }
    }
    """

    private static let walletMissingRewardEligibilityJSON = """
    {
      "schema_version": "provider_wallet_status.v1",
      "provider_id": "mp-test",
      "wallet_bound": true,
      "wallet_mismatch": false,
      "reward_wallet": {
        "address": "0xReward",
        "verification_source": "provider_emission_state",
        "cap_replay_pending": false
      },
      "reward_amounts": {
        "accrued_malibu": "10",
        "withdrawable_malibu": "10",
        "held_malibu": "0",
        "provider_daily_cap_malibu": 25,
        "provider_day_malibu": "10",
        "provider_daily_capped": false,
        "wallet_daily_cap_malibu": 100,
        "wallet_day_malibu": "10",
        "wallet_daily_capped": false
      },
      "eligibility_inputs": {
        "trust_tier": "trusted",
        "quarantined": false,
        "receipt_quality": "sufficient_verified_receipts",
        "verified_receipt_count": 100,
        "required_receipt_count": 100,
        "compute_integrity_state": "unknown",
        "attestation_tier": "app_attested",
        "app_attested": true,
        "criteria_met": 4,
        "criteria_required": 4,
        "economic_criteria": ["E1", "E2"],
        "additional_criteria": ["A1", "A4"],
        "wallet_balance_ok": true,
        "uptime_ok": true
      },
      "audit": {
        "events": [{
          "id": "evt-1",
          "occurred_at": "2026-08-18T01:02:00Z",
          "event_type": "wallet_daily_cap_applied",
          "amount_malibu": "10",
          "summary": "Reward earned."
        }]
      }
    }
    """
}

private final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func record(_ path: String) { lock.withLock { counts[path, default: 0] += 1 } }
    func count(_ path: String) -> Int { lock.withLock { counts[path, default: 0] } }
}

private final class ControlMetricsMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
