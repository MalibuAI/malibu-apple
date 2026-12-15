import Foundation

/// #2801 step 4: serve buyers only while the Mac is on external power.
///
/// Reads the power source on a fixed tick. After `batteryReadsToHold`
/// consecutive battery reads it asks the coordinator client to hold serving
/// (drain, fence, allow sleep); the first external read releases the hold.
/// An unknown read (a desktop Mac, or a failed read) changes nothing, but
/// `unknownReadsToRelease` of them in a row end a hold, so a power source
/// that stops reporting cannot hold serving forever. A refused hold (an
/// operator pause still draining, an update in flight or pending commit)
/// waits `retryBackoffTicks` ticks before the next try. The hold lives only
/// in memory: a restart starts unheld and reads again.
actor BatteryServingHold {
    struct Target: Sendable {
        let hold: @Sendable () async -> ProviderControlCommandResult
        /// True once the client no longer holds; false while it is stopping.
        let release: @Sendable () async -> Bool
    }

    static let defaultTickSeconds: Double = 10
    static let defaultBatteryReadsToHold = 2
    static let unknownReadsToRelease = 3
    static let retryBackoffTicks = 5

    private let powerSource: any PowerSourceReporting
    private let target: Target
    private let tickNanoseconds: UInt64
    private let batteryReadsToHold: Int
    private let log: @Sendable ([String: Any]) -> Void
    private var consecutiveBatteryReads = 0
    private var consecutiveUnknownReads = 0
    private var backoffTicksRemaining = 0
    /// One read at a time: a tick that finds another in flight (suspended in
    /// hold or release) is skipped, so `held` always matches the client.
    private var ticking = false
    private var held = false
    private var task: Task<Void, Never>?

    init(
        powerSource: any PowerSourceReporting,
        target: Target,
        tickSeconds: Double = BatteryServingHold.defaultTickSeconds,
        batteryReadsToHold: Int = BatteryServingHold.defaultBatteryReadsToHold,
        log: @escaping @Sendable ([String: Any]) -> Void
    ) {
        self.powerSource = powerSource
        self.target = target
        self.tickNanoseconds = UInt64(max(0.001, tickSeconds) * 1_000_000_000)
        self.batteryReadsToHold = max(1, batteryReadsToHold)
        self.log = log
    }

    /// Runs the first read before returning: a provider that boots on battery
    /// is held before its coordinator session opens, with nothing to drain.
    func start() async {
        guard task == nil else { return }
        await tick(bootRead: true)
        task = Task { [weak self, tickNanoseconds] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: tickNanoseconds)
                guard !Task.isCancelled, let self else { return }
                await self.tick(bootRead: false)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    func isHeldForTest() -> Bool { held }

    func tickForTest() async { await tick(bootRead: false) }

    private func tick(bootRead: Bool) async {
        guard !ticking else { return }
        ticking = true
        defer { ticking = false }
        let state = powerSource.currentPowerSourceState()
        if state != .unknown { consecutiveUnknownReads = 0 }
        switch state {
        case .battery:
            consecutiveBatteryReads += 1
            // At boot there is no session to protect from a short unplug.
            guard !held, bootRead || consecutiveBatteryReads >= batteryReadsToHold else { return }
            if backoffTicksRemaining > 0 {
                backoffTicksRemaining -= 1
                return
            }
            let result = await target.hold()
            if result.accepted {
                held = true
                log(["event": "battery_hold", "state": "held"])
            } else {
                backoffTicksRemaining = Self.retryBackoffTicks
                log(["event": "battery_hold", "state": "hold_deferred", "reason": result.reason ?? "unknown"])
            }
        case .external:
            consecutiveBatteryReads = 0
            backoffTicksRemaining = 0
            await releaseIfHeld(reason: "external_power")
        case .unknown:
            consecutiveUnknownReads += 1
            if consecutiveUnknownReads >= Self.unknownReadsToRelease {
                consecutiveBatteryReads = 0
                await releaseIfHeld(reason: "power_source_unknown")
            }
        }
    }

    private func releaseIfHeld(reason: String) async {
        guard held else { return }
        // Only a confirmed release clears `held`, so the monitor never
        // believes the client released while it still holds.
        guard await target.release() else {
            log(["event": "battery_hold", "state": "release_refused", "reason": reason])
            return
        }
        held = false
        log(["event": "battery_hold", "state": "released", "reason": reason])
    }
}
