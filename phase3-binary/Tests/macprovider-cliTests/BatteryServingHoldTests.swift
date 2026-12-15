import XCTest
@testable import MacProviderCLILib
import MacProviderCore

final class BatteryServingHoldTests: XCTestCase {
    func testBootOnBatteryHoldsAtOnceAndPowerReleases() async {
        let fixture = Fixture(reads: [.battery, .battery, .external, .external])
        await fixture.monitor.start()
        await fixture.monitor.stop()
        var held = await fixture.monitor.isHeldForTest()
        XCTAssertTrue(held, "a boot on battery holds before the session opens")
        await fixture.monitor.tickForTest() // battery: already held
        await fixture.monitor.tickForTest() // external: release
        held = await fixture.monitor.isHeldForTest()
        XCTAssertFalse(held)
        await fixture.monitor.tickForTest() // external: nothing to release
        XCTAssertEqual(fixture.calls.values, ["hold", "release"])
    }

    func testUnplugWhileServingNeedsConsecutiveBatteryReads() async {
        let fixture = Fixture(reads: [.external, .battery, .external, .battery, .battery])
        await fixture.monitor.start()
        await fixture.monitor.stop()
        await fixture.monitor.tickForTest() // one battery read: a short unplug
        await fixture.monitor.tickForTest() // power back: the count restarts
        await fixture.monitor.tickForTest() // battery 1
        XCTAssertEqual(fixture.calls.values, [])
        await fixture.monitor.tickForTest() // battery 2: hold
        let held = await fixture.monitor.isHeldForTest()
        XCTAssertTrue(held)
        XCTAssertEqual(fixture.calls.values, ["hold"])
    }

    func testUnknownPowerChangesNothing() async {
        let fixture = Fixture(reads: [.unknown, .unknown, .unknown])
        await fixture.monitor.start()
        await fixture.monitor.stop()
        await fixture.monitor.tickForTest()
        await fixture.monitor.tickForTest()
        XCTAssertEqual(fixture.calls.values, [])
    }

    func testRejectedHoldBacksOffBeforeRetrying() async {
        let fixture = Fixture(
            reads: Array(repeating: .battery, count: 2 + BatteryServingHold.retryBackoffTicks),
            holdResults: [.rejected("drain_timeout"), .accepted]
        )
        await fixture.monitor.start()
        await fixture.monitor.stop()
        var held = await fixture.monitor.isHeldForTest()
        XCTAssertFalse(held)
        for _ in 0..<BatteryServingHold.retryBackoffTicks {
            await fixture.monitor.tickForTest()
        }
        XCTAssertEqual(fixture.calls.values, ["hold"], "no retry during the backoff")
        await fixture.monitor.tickForTest()
        held = await fixture.monitor.isHeldForTest()
        XCTAssertTrue(held)
        XCTAssertEqual(fixture.calls.values, ["hold", "hold"])
    }

    func testAPowerSourceThatStopsReportingEndsTheHold() async {
        let fixture = Fixture(reads: [.battery, .unknown, .unknown, .battery, .unknown, .unknown, .unknown])
        await fixture.monitor.start()
        await fixture.monitor.stop()
        await fixture.monitor.tickForTest() // unknown 1
        await fixture.monitor.tickForTest() // unknown 2
        await fixture.monitor.tickForTest() // battery resets the count
        var held = await fixture.monitor.isHeldForTest()
        XCTAssertTrue(held)
        for _ in 0..<BatteryServingHold.unknownReadsToRelease {
            await fixture.monitor.tickForTest()
        }
        held = await fixture.monitor.isHeldForTest()
        XCTAssertFalse(held)
        XCTAssertEqual(fixture.calls.values, ["hold", "release"])
    }

    func testARefusedReleaseKeepsTheMonitorHeldAndRetries() async {
        // The client refuses a release only while it is stopping.
        let fixture = Fixture(reads: [.battery, .external, .external], releaseResults: [false, true])
        await fixture.monitor.start()
        await fixture.monitor.stop()
        await fixture.monitor.tickForTest()
        let stillHeld = await fixture.monitor.isHeldForTest()
        XCTAssertTrue(stillHeld, "a refused release must not mark the monitor released")
        await fixture.monitor.tickForTest()
        let released = await fixture.monitor.isHeldForTest()
        XCTAssertFalse(released)
        XCTAssertEqual(fixture.calls.values, ["hold", "release", "release"])
    }

    func testATickDuringASlowReleaseIsSkippedSoStateCannotDiverge() async {
        let gate = Gate()
        let calls = Calls()
        let monitor = BatteryServingHold(
            powerSource: ScriptedPowerSource([.battery, .external, .battery, .battery]),
            target: BatteryServingHold.Target(
                hold: { calls.append("hold"); return .accepted },
                release: { calls.append("release"); await gate.wait(); return true }
            ),
            tickSeconds: 3600,
            log: { _ in }
        )
        await monitor.start()
        await monitor.stop()
        let releasing = Task { await monitor.tickForTest() } // external: release blocks
        while calls.values.count < 2 { await Task.yield() }
        await monitor.tickForTest() // overlaps the release: skipped, no read taken
        await monitor.tickForTest() // overlaps the release: skipped, no read taken
        XCTAssertEqual(calls.values, ["hold", "release"])
        await gate.open()
        await releasing.value
        let held = await monitor.isHeldForTest()
        XCTAssertFalse(held)
    }

    func testPauseOnBatteryDefaultsOnAndReadsYamlAndEnvironment() throws {
        let defaults = try ConfigLoader.load(
            cli: CLIOverrides(), environment: [:],
            fileExists: { _ in false }, readFile: { _ in "" }
        )
        XCTAssertTrue(defaults.pauseOnBattery)
        let yaml = try ConfigLoader.load(
            cli: CLIOverrides(), environment: [:],
            fileExists: { _ in true }, readFile: { _ in "pause_on_battery: false\n" }
        )
        XCTAssertFalse(yaml.pauseOnBattery)
        let env = try ConfigLoader.load(
            cli: CLIOverrides(), environment: ["MACPROVIDER_PAUSE_ON_BATTERY": "false"],
            fileExists: { _ in false }, readFile: { _ in "" }
        )
        XCTAssertFalse(env.pauseOnBattery)
        XCTAssertThrowsError(try ConfigLoader.load(
            cli: CLIOverrides(), environment: [:],
            fileExists: { _ in true }, readFile: { _ in "pause_on_battery: maybe\n" }
        )) { error in
            XCTAssertTrue(String(describing: error).contains("pause_on_battery"), String(describing: error))
        }
    }

    func testStatusReportsBatteryHold() async {
        let status = ProviderStatus(
            modelID: "model-a", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 20_000, maxConcurrencyOverride: 1)
        )
        let unheld = RouterHandler.statusResponse(await status.snapshot(), providerID: "p", coordinatorURL: nil)
        XCTAssertEqual(unheld["battery_hold"] as? Bool, false)
        let held = RouterHandler.statusResponse(await status.snapshot(), providerID: "p", coordinatorURL: nil, batteryHold: true)
        XCTAssertEqual(held["battery_hold"] as? Bool, true)
    }

    private struct Fixture {
        let calls = Calls()
        let monitor: BatteryServingHold

        init(
            reads: [PowerSourceState],
            holdResults: [ProviderControlCommandResult] = [],
            releaseResults: [Bool] = []
        ) {
            let calls = calls
            let results = Calls.Results(holdResults)
            let releases = Calls.Releases(releaseResults)
            monitor = BatteryServingHold(
                powerSource: ScriptedPowerSource(reads),
                target: BatteryServingHold.Target(
                    hold: { calls.append("hold"); return results.next() },
                    release: { calls.append("release"); return releases.next() }
                ),
                tickSeconds: 3600,
                log: { _ in }
            )
        }
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var values: [String] { lock.withLock { stored } }
        func append(_ value: String) { lock.withLock { stored.append(value) } }

        final class Results: @unchecked Sendable {
            private let lock = NSLock()
            private var remaining: [ProviderControlCommandResult]
            init(_ results: [ProviderControlCommandResult]) { remaining = results }
            func next() -> ProviderControlCommandResult {
                lock.withLock { remaining.isEmpty ? .accepted : remaining.removeFirst() }
            }
        }

        final class Releases: @unchecked Sendable {
            private let lock = NSLock()
            private var remaining: [Bool]
            init(_ results: [Bool]) { remaining = results }
            func next() -> Bool {
                lock.withLock { remaining.isEmpty ? true : remaining.removeFirst() }
            }
        }
    }

    private actor Gate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            opened = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private final class ScriptedPowerSource: PowerSourceReporting, @unchecked Sendable {
        private let lock = NSLock()
        private var reads: [PowerSourceState]
        init(_ reads: [PowerSourceState]) { self.reads = reads }
        func currentPowerSourceState() -> PowerSourceState {
            lock.withLock { reads.isEmpty ? .unknown : reads.removeFirst() }
        }
    }
}
