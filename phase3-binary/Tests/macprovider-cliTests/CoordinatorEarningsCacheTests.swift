import Foundation
import XCTest
@testable import MacProviderCLILib

// MARK: - Test doubles (shared with ControlMetricsBuilderTests)

final class EarningsCacheTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

/// Scripted coordinator: each fetch pops the next outcome (the last one
/// repeats) and can be held open to test coalescing.
actor ScriptedCoordinator {
    private var outcomes: [CoordinatorEarningsFetchOutcome]
    private(set) var calls = 0
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ outcomes: [CoordinatorEarningsFetchOutcome]) { self.outcomes = outcomes }

    func setOutcomes(_ next: [CoordinatorEarningsFetchOutcome]) { outcomes = next }
    func hold() { held = true }
    func release() {
        held = false
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }

    func fetch() async -> CoordinatorEarningsFetchOutcome {
        calls += 1
        if held { await withCheckedContinuation { waiters.append($0) } }
        return outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
    }
}

final class CoordinatorEarningsCacheTests: XCTestCase {
    private static func earnings(usdcToday: Double) throws -> ProviderEarningsSummary {
        let json = #"{"provider_id":"mp-test","usdc_today":\#(usdcToday)}"#
        return try JSONDecoder().decode(ProviderEarningsSummary.self, from: Data(json.utf8))
    }

    private static func ok(_ usdcToday: Double) throws -> CoordinatorEarningsFetchOutcome {
        CoordinatorEarningsFetchOutcome(earnings: .value(try earnings(usdcToday: usdcToday)))
    }

    private static let down = CoordinatorEarningsFetchOutcome(earnings: .failed)

    private func makeCache(
        _ coordinator: ScriptedCoordinator,
        clock: EarningsCacheTestClock,
        policy: CoordinatorEarningsCache.Policy = .standard
    ) -> CoordinatorEarningsCache {
        CoordinatorEarningsCache(
            accrualConfigured: false,
            walletConfigured: false,
            policy: policy,
            clock: { clock.now() },
            fetcher: { await coordinator.fetch() }
        )
    }

    // MARK: - TTL

    func testServesCachedEarningsWithinTTL() async throws {
        let clock = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([try Self.ok(1), try Self.ok(2)])
        let cache = makeCache(coordinator, clock: clock)

        let first = await cache.current(servedRequestsTotal: 0)
        XCTAssertEqual(first.earnings?.usdcToday, 1)

        // The app polls every few seconds; none of these reach the coordinator.
        for _ in 0..<10 {
            clock.advance(5)
            let served = await cache.current(servedRequestsTotal: 0)
            XCTAssertEqual(served.earnings?.usdcToday, 1)
        }
        await cache.waitForPendingRefresh()
        let callsWithinTTL = await coordinator.calls
        XCTAssertEqual(callsWithinTTL, 1)
    }

    func testRefreshesInBackgroundAfterTTLAndServesStaleUntilDone() async throws {
        let clock = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([try Self.ok(1), try Self.ok(2)])
        let cache = makeCache(coordinator, clock: clock)
        _ = await cache.current(servedRequestsTotal: 0)

        clock.advance(60)
        await coordinator.hold()
        // Due: answered from the cache at once while the refresh runs.
        let during = await cache.current(servedRequestsTotal: 0)
        XCTAssertEqual(during.earnings?.usdcToday, 1)
        XCTAssertEqual(during.ageSeconds, 60)
        await coordinator.release()
        await cache.waitForPendingRefresh()

        let after = await cache.current(servedRequestsTotal: 0)
        XCTAssertEqual(after.earnings?.usdcToday, 2)
        XCTAssertEqual(after.ageSeconds, 0)
        let calls = await coordinator.calls
        XCTAssertEqual(calls, 2)
    }

    // MARK: - Served-request event

    func testServedRequestRefreshesAfterEventIntervalNotBefore() async throws {
        let clock = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([try Self.ok(1), try Self.ok(2)])
        let cache = makeCache(coordinator, clock: clock)
        _ = await cache.current(servedRequestsTotal: 0)

        clock.advance(10)
        _ = await cache.current(servedRequestsTotal: 1)
        await cache.waitForPendingRefresh()
        var calls = await coordinator.calls
        XCTAssertEqual(calls, 1, "a served request inside minRefreshInterval must not refetch")

        clock.advance(10)
        _ = await cache.current(servedRequestsTotal: 1)
        await cache.waitForPendingRefresh()
        calls = await coordinator.calls
        XCTAssertEqual(calls, 2, "a served request since the last refresh refetches after minRefreshInterval")
        let after = await cache.current(servedRequestsTotal: 1)
        XCTAssertEqual(after.earnings?.usdcToday, 2)

        // Nothing served since that refresh: wait for the TTL again.
        clock.advance(30)
        _ = await cache.current(servedRequestsTotal: 1)
        await cache.waitForPendingRefresh()
        calls = await coordinator.calls
        XCTAssertEqual(calls, 2)
    }

    // MARK: - Coalescing

    func testConcurrentFirstRequestsShareOneFetch() async throws {
        let clock = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([try Self.ok(1)])
        let cache = makeCache(coordinator, clock: clock)
        await coordinator.hold()

        let results = Task {
            await withTaskGroup(of: Double?.self) { group in
                for _ in 0..<8 {
                    group.addTask { await cache.current(servedRequestsTotal: 0).earnings?.usdcToday }
                }
                var values: [Double?] = []
                for await value in group { values.append(value) }
                return values
            }
        }
        // Let every request reach the cache before the coordinator answers.
        while await coordinator.calls == 0 { await Task.yield() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await coordinator.release()

        let values = await results.value
        XCTAssertEqual(values, Array(repeating: 1, count: 8), "every first request waits for the shared fetch")
        let calls = await coordinator.calls
        XCTAssertEqual(calls, 1)
    }

    func testConcurrentDueRequestsShareOneBackgroundRefresh() async throws {
        let clock = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([try Self.ok(1), try Self.ok(2)])
        let cache = makeCache(coordinator, clock: clock)
        _ = await cache.current(servedRequestsTotal: 0)

        clock.advance(61)
        await coordinator.hold()
        await withTaskGroup(of: Void.self) { group in
            for served in 0..<8 {
                group.addTask { _ = await cache.current(servedRequestsTotal: served) }
            }
        }
        await coordinator.release()
        await cache.waitForPendingRefresh()
        let calls = await coordinator.calls
        let fetchCount = await cache.fetchCount
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(fetchCount, 2)
    }

    // MARK: - Failure fallback and backoff

    func testFailureKeepsLastGoodValueWithAge() async throws {
        let clock = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([try Self.ok(1), Self.down])
        let cache = makeCache(coordinator, clock: clock)
        _ = await cache.current(servedRequestsTotal: 0)

        clock.advance(60)
        _ = await cache.current(servedRequestsTotal: 0)
        await cache.waitForPendingRefresh()

        clock.advance(30)
        let served = await cache.current(servedRequestsTotal: 0)
        XCTAssertEqual(served.earnings?.usdcToday, 1, "a failed refresh must not erase the last good earnings")
        XCTAssertEqual(served.ageSeconds, 90, "age counts from the last good refresh")
    }

    func testFailedFirstFetchDoesNotBlockLaterRequests() async throws {
        let clock = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([Self.down])
        let cache = makeCache(coordinator, clock: clock)

        let first = await cache.current(servedRequestsTotal: 0)
        XCTAssertNil(first.earnings)
        XCTAssertNil(first.ageSeconds)

        await coordinator.hold()
        clock.advance(5)
        // Backing off: answered at once, no coordinator call, no wait.
        let second = await cache.current(servedRequestsTotal: 0)
        XCTAssertNil(second.earnings)
        await coordinator.release()
        let calls = await coordinator.calls
        XCTAssertEqual(calls, 1)
    }

    func testBacksOffExponentiallyWhileCoordinatorIsDownThenRecovers() async throws {
        let clock = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([try Self.ok(1), Self.down])
        let cache = makeCache(coordinator, clock: clock)
        _ = await cache.current(servedRequestsTotal: 0)

        // Records which poll times (seconds after the first fetch) reach the coordinator.
        var fetchedAt: [Int] = []
        var elapsed = 0
        func poll(until end: Int, served: Int = 0) async {
            while elapsed < end {
                clock.advance(5)
                elapsed += 5
                let before = await coordinator.calls
                _ = await cache.current(servedRequestsTotal: served)
                await cache.waitForPendingRefresh()
                if await coordinator.calls > before { fetchedAt.append(elapsed) }
            }
        }

        // TTL refresh at 60 fails; then waits 60, 120, 240, 480, 600 (cap), 600.
        // Served requests during the outage do not shorten the backoff.
        await poll(until: 60)
        await poll(until: 2_800, served: 7)
        XCTAssertEqual(fetchedAt, [60, 120, 240, 480, 960, 1_560, 2_160, 2_760])

        let duringOutage = await cache.current(servedRequestsTotal: 7)
        XCTAssertEqual(duringOutage.earnings?.usdcToday, 1)

        // Coordinator back: the next due refresh succeeds and the TTL resets to 60 s.
        await coordinator.setOutcomes([try Self.ok(3)])
        fetchedAt = []
        await poll(until: 3_500, served: 7)
        XCTAssertEqual(fetchedAt, [3_360, 3_420, 3_480])
        let recovered = await cache.current(servedRequestsTotal: 7)
        XCTAssertEqual(recovered.earnings?.usdcToday, 3)
    }

    func testBackoffSchedule() {
        let policy = CoordinatorEarningsCache.Policy.standard
        XCTAssertEqual(policy.backoff(consecutiveFailures: 0), 60)
        XCTAssertEqual(policy.backoff(consecutiveFailures: 1), 60)
        XCTAssertEqual(policy.backoff(consecutiveFailures: 2), 120)
        XCTAssertEqual(policy.backoff(consecutiveFailures: 4), 480)
        XCTAssertEqual(policy.backoff(consecutiveFailures: 5), 600)
        XCTAssertEqual(policy.backoff(consecutiveFailures: 1_000), 600)
    }

    func testPartialFailureKeepsFailedComponentAndDoesNotBackOff() async throws {
        let clock = EarningsCacheTestClock()
        let first = CoordinatorEarningsFetchOutcome(
            earnings: .value(try Self.earnings(usdcToday: 1)),
            accrual: .failed
        )
        let second = CoordinatorEarningsFetchOutcome(
            earnings: .value(try Self.earnings(usdcToday: 4)),
            accrual: .failed
        )
        let coordinator = ScriptedCoordinator([first, second])
        let cache = makeCache(coordinator, clock: clock)
        _ = await cache.current(servedRequestsTotal: 0)

        // Earnings answered, accrual failed: still a good refresh, TTL stays 60 s.
        clock.advance(60)
        _ = await cache.current(servedRequestsTotal: 0)
        await cache.waitForPendingRefresh()
        let served = await cache.current(servedRequestsTotal: 0)
        XCTAssertEqual(served.earnings?.usdcToday, 4)
        XCTAssertEqual(served.ageSeconds, 0)
        let calls = await coordinator.calls
        XCTAssertEqual(calls, 2)
    }

    // MARK: - Freshness labelling and clock steps

    private static func freshEarnings(_ usdcToday: Double) throws -> CoordinatorEarningsFetchOutcome {
        let json = #"{"provider_id":"mp-test","usdc_today":\#(usdcToday),"earnings_projection_fresh":true}"#
        return CoordinatorEarningsFetchOutcome(
            earnings: .value(try JSONDecoder().decode(ProviderEarningsSummary.self, from: Data(json.utf8)))
        )
    }

    func testFailedEarningsRefreshIsNeverReportedFresh() async throws {
        let clock = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([try Self.freshEarnings(1), Self.down, try Self.freshEarnings(2)])
        let cache = makeCache(coordinator, clock: clock)

        let first = await cache.current(servedRequestsTotal: 0)
        XCTAssertFalse(first.earningsStale)
        XCTAssertEqual(ControlMetricsBuilder.composeEarnings(first, now: clock.now())?.earningsProjectionFresh, true)

        clock.advance(60)
        _ = await cache.current(servedRequestsTotal: 0)
        await cache.waitForPendingRefresh()
        let failed = await cache.current(servedRequestsTotal: 0)
        XCTAssertTrue(failed.earningsStale, "a failed earnings refresh must mark the cached value stale")
        let composed = ControlMetricsBuilder.composeEarnings(failed, now: clock.now())
        XCTAssertEqual(composed?.usdcToday, 1, "the last good figures are kept")
        XCTAssertEqual(composed?.earningsProjectionFresh, false, "but never labelled fresh")

        // Recovery after the 60 s backoff clears the flag.
        clock.advance(60)
        _ = await cache.current(servedRequestsTotal: 0)
        await cache.waitForPendingRefresh()
        let recovered = await cache.current(servedRequestsTotal: 0)
        XCTAssertFalse(recovered.earningsStale)
        XCTAssertEqual(ControlMetricsBuilder.composeEarnings(recovered, now: clock.now())?.earningsProjectionFresh, true)
        XCTAssertEqual(recovered.earnings?.usdcToday, 2)
    }

    func testEarningsOlderThanTwiceTTLAreStaleEvenWithoutAFailedRound() async throws {
        let clock = EarningsCacheTestClock()
        // Earnings answer once, then the earnings client is not attempted
        // (accrual-only rounds), so no failure is recorded for it.
        let accrualOnly = CoordinatorEarningsFetchOutcome()
        let coordinator = ScriptedCoordinator([try Self.freshEarnings(1), accrualOnly])
        let cache = makeCache(coordinator, clock: clock)
        _ = await cache.current(servedRequestsTotal: 0)

        clock.advance(119)
        let young = await cache.current(servedRequestsTotal: 0)
        XCTAssertFalse(young.earningsStale)
        await cache.waitForPendingRefresh()
        clock.advance(2)
        let old = await cache.current(servedRequestsTotal: 0)
        XCTAssertTrue(old.earningsStale, "earnings older than 2 x ttl are stale")
    }

    func testBackwardWallClockStepDoesNotStallRefreshes() async throws {
        let wall = EarningsCacheTestClock()
        let mono = EarningsCacheTestClock()
        let coordinator = ScriptedCoordinator([try Self.ok(1), try Self.ok(2)])
        let cache = CoordinatorEarningsCache(
            accrualConfigured: false,
            walletConfigured: false,
            clock: { wall.now() },
            uptime: { mono.now().timeIntervalSince1970 },
            fetcher: { await coordinator.fetch() }
        )
        _ = await cache.current(servedRequestsTotal: 0)

        // The wall clock steps back an hour; monotonic time moves on 61 s.
        wall.advance(-3600)
        mono.advance(61)
        _ = await cache.current(servedRequestsTotal: 0)
        await cache.waitForPendingRefresh()
        let served = await cache.current(servedRequestsTotal: 0)
        XCTAssertEqual(served.earnings?.usdcToday, 2, "refresh scheduling must follow monotonic time")
        let calls = await coordinator.calls
        XCTAssertEqual(calls, 2)
    }

    // MARK: - Live wiring

    func testLiveCacheIsNilWithoutTokenOrClients() throws {
        let client = ProviderEarningsClient(
            earningsURL: URL(string: "https://coordinator.test/providers/mp-test/earnings")!
        )
        XCTAssertNil(CoordinatorEarningsCache.live(
            providerEarningsClient: client,
            malibuAccrualClient: nil,
            providerWalletStatusClient: nil,
            providerToken: "  "
        ))
        XCTAssertNil(CoordinatorEarningsCache.live(
            providerEarningsClient: nil,
            malibuAccrualClient: nil,
            providerWalletStatusClient: nil,
            providerToken: "provider-token"
        ))
        XCTAssertNotNil(CoordinatorEarningsCache.live(
            providerEarningsClient: client,
            malibuAccrualClient: nil,
            providerWalletStatusClient: nil,
            providerToken: "provider-token"
        ))
    }
}
