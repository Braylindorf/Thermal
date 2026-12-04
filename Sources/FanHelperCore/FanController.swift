import Foundation
import OSLog
import FanControlCore
import SMCKit

package protocol FanHardware: AnyObject {
    func count() throws -> Int
    func ratedRange(_ index: Int) throws -> (min: Double, max: Double)
    func manualTarget(_ index: Int) throws -> Int?
    /// Gives `checkSafety` the latest rated maximum, the last time after the speed was confirmed.
    func hold(_ index: Int, rpm: Int, checkSafety: (_ ratedMaximum: Int) throws -> Void) throws
    func setAuto(_ index: Int) throws -> Bool
    func clearUnlock() throws -> Bool
    func temperatureScan(including needed: Set<String>, countingMisses: Bool)
        -> (hottest: (key: String, celsius: Double)?, readings: [String: Double])
}

extension SMCFanHardware: FanHardware {}

// The daemon (and the self-test) owns this controller on one serial queue.
package final class FanController {
    private let hardware: any FanHardware
    /// Runs on while the Mac sleeps, so whatever was read before is old after it.
    private let clock: () -> TimeInterval
    /// Stands still while the Mac sleeps. A client can't check in then, so only the time it could
    /// have done so counts against it.
    private let awakeClock: () -> TimeInterval
    private let logger = Logger(subsystem: FanControlIdentifiers.helperLabel, category: "control")
    private var targets: [Int: Int] = [:]
    private var targetConfirmation: (checkedAt: TimeInterval, targets: [Int: Int])?
    private(set) var cleanupPending = true
    /// Startup and disconnect recovery get a second check on a later tick.
    private var secondPassOwed = false
    private var startedAt: TimeInterval = 0
    /// launchd lets ten seconds pass between two starts of a program. A helper that left sooner would
    /// keep whoever opens the panel again waiting, longer than the app waits for an answer.
    private static let shortestRun: TimeInterval = 10
    private var lastCall: TimeInterval = 0
    private var lastThermalCheck = -Double.infinity
    private var lastCountedScan = -Double.infinity
    /// Short of the two seconds between ticks, so that a tick a little early still checks.
    private static let thermalCheckInterval: TimeInterval = 1.5
    private var hottest: (key: String, celsius: Double)?
    // Latched while the machine is too hot (or temperatures are unreadable) to hold
    // any fan below its rated maximum. Full speed is always allowed: it is the most
    // cooling the hardware can give, so overriding it could only make things worse.
    private var thermalFailsafe = false
    /// Sensors whose last reading was at or above the resume temperature. The latch stays until
    /// each one reads below it, or has gone unanswered for `hotSensorPatience` of the cooldown.
    private var hotSensors: [String: (celsius: Double, unanswered: TimeInterval)] = [:]
    private static let hotSensorPatience: TimeInterval = 30
    /// The most one missed reading can add, so that checks a minute apart or a Mac waking
    /// from sleep still need several misses to give up on a sensor.
    private static let longestUnansweredStep: TimeInterval = 10
    /// The last time this helper took the fans back on its own. Every speed is checked against it.
    private(set) var lastRevert: AutomaticRevert?

    /// With only `clock` given, the Mac never sleeps.
    package init(hardware: any FanHardware, clock: (() -> TimeInterval)? = nil, awakeClock: (() -> TimeInterval)? = nil) {
        self.hardware = hardware
        self.clock = clock ?? Self.seconds(on: ContinuousClock())
        self.awakeClock = awakeClock ?? clock ?? Self.seconds(on: SuspendingClock())
    }

    private static func seconds<C: Clock>(on clock: C) -> () -> TimeInterval where C.Duration == Duration {
        let start = clock.now
        return { start.duration(to: clock.now) / .seconds(1) }
    }

    package var canExit: Bool { targets.isEmpty && !cleanupPending }
    package var canExitWhenIdle: Bool { canExit && !thermalFailsafe && !secondPassOwed }

    /// A nil delay means the daemon can exit.
    package func nextTickDelay(clientConnected: Bool, stopping: Bool = false) -> Int? {
        if stopping { return canExit ? nil : 2 }
        if !clientConnected && canExitWhenIdle { return clock() - startedAt < Self.shortestRun ? 2 : nil }
        if !canExit || secondPassOwed || (clientConnected && thermalFailsafe) { return 2 }
        // With fans back in Auto and no client, only a cooldown latch can keep the
        // daemon alive. Check infrequently so lingering heat or missing sensors are cheap.
        return clientConnected ? 30 : 60
    }

    // Housekeeping reverts are logged but not reported to the app as the helper's own
    // decision: a leftover from a previous run, the app's own connection closing, or the
    // helper being stopped are not safety events, and the app may re-apply after them.
    package func start() {
        startedAt = clock()
        returnToMacOS("Startup returned leftover fan control to macOS.")
        secondPassOwed = true
    }

    package func disconnected() {
        returnToMacOS("Client disconnected.")
        secondPassOwed = true
    }

    package func shutdown() { returnToMacOS("Helper shutting down.") }

    package func tick(stopping: Bool = false) {
        if cleanupPending {
            completePendingCleanup()
        } else if !stopping && secondPassOwed {
            completeSecondPass()
        }
        guard !stopping else { return }
        expireLease()
        if !targets.isEmpty || thermalFailsafe {
            _ = checkTemperature(fresh: false)
            _ = confirmedTargets()
        }
    }

    package func state() -> HelperState {
        heartbeat()
        if thermalFailsafe { _ = checkTemperature(fresh: false) }
        let confirmed = confirmedTargets()
        return HelperState(helperVersion: FanControlIdentifiers.helperVersion,
                           protocolVersion: FanControlIdentifiers.helperProtocolVersion,
                           forcedTargets: confirmed, thermalFailsafeActive: thermalFailsafe,
                           hottestCelsius: (unansweredHotSensor ?? hottest)?.celsius,
                           lastAutomaticRevert: lastRevert, automaticRecoveryPending: cleanupPending)
    }

    /// `lastSeenRevertID` is the last revert the client has acted on. It is checked again after
    /// each step that can itself revert, because the client can't have seen that one either.
    package func setTarget(_ index: Int, rpm: Int, lastSeenRevertID: String?,
                           cancelled: () -> Bool = { false }) throws -> Int {
        func requireSeen(atRatedMaximum: Bool) throws {
            if let lastRevert, lastRevert.refuses(seenID: lastSeenRevertID, atRatedMaximum: atRatedMaximum) {
                throw FanControlError.revertNotSeen(lastRevert)
            }
            guard !cleanupPending else { throw FanControlError.recoveryPending }
        }
        heartbeat()
        guard !cancelled() else { throw FanControlError.requestEnded }
        // Whether this is the rated maximum isn't known yet, and can only help after a thermal revert.
        try requireSeen(atRatedMaximum: true)
        try validateIndex(index)
        // Confirm previous targets before any further write. Never reassert
        // manual mode automatically if macOS reclaimed it.
        _ = confirmedTargets(fresh: true)
        let rated: ClosedRange<Int>
        do {
            let range = try hardware.ratedRange(index)
            guard let whole = FanSafetyLimits.wholeRPMRange(min: range.min, max: range.max) else {
                throw FanControlError.rejected("Fan \(index + 1) has an unusable rated speed range.")
            }
            rated = whole
        } catch {
            // A revert just made explains more than what went wrong after it.
            try requireSeen(atRatedMaximum: false)
            throw error
        }
        let applied = min(max(rpm, rated.lowerBound), rated.upperBound)
        let belowMaximum = applied < rated.upperBound
        let thermalRefusal = checkTemperature(fresh: true)
        try requireSeen(atRatedMaximum: !belowMaximum)
        if let reason = thermalRefusal, belowMaximum {
            throw FanControlError.rejected(reason)
        }

        // Track the attempted fan even if the transport fails after applying
        // a write. An incomplete recovery can then report its actual readback.
        enum HoldStopped: Error { case clientEndedRequest, tooHot(String) }
        let unconfirmedFan = targets[index] == nil ? index : nil
        targetConfirmation = nil
        targets[index] = applied
        do {
            try hardware.hold(index, rpm: applied) { maximum in
                guard !cancelled() else { throw HoldStopped.clientEndedRequest }
                let reason = self.checkTemperature(fresh: false, revertOnTrip: false)
                guard reason != nil || self.lastRevert?.refuses(seenID: lastSeenRevertID, atRatedMaximum: false) == true
                else { return }
                let atRatedMaximum = applied == maximum
                if let reason, !atRatedMaximum {
                    throw HoldStopped.tooHot(reason)
                }
                try requireSeen(atRatedMaximum: atRatedMaximum)
            }
            return applied
        } catch HoldStopped.clientEndedRequest {
            disconnected()
            throw FanControlError.requestEnded
        } catch HoldStopped.tooHot(let reason) {
            let revert = automaticRevert(.thermal, reason, duringTargetWrite: true, unconfirmedFan: unconfirmedFan)
            // Full speed outlives a thermal revert in the app, which would send it again at once. If this
            // fan's maximum rises whenever it is manual, that would never end.
            guard belowMaximum else { throw FanControlError.rejected(reason) }
            if let revert { throw FanControlError.revertNotSeen(revert) }
            try requireSeen(atRatedMaximum: false)
            throw FanControlError.rejected(reason)
        } catch FanControlError.revertNotSeen(let revert) {
            // The range changed after the request passed the acknowledgment check.
            // Hand back any manual mode this attempt entered on this fan.
            do {
                try setAuto(index)
            } catch {
                try requireSeen(atRatedMaximum: false)
                throw error
            }
            throw FanControlError.revertNotSeen(revert)
        } catch {
            if let revert = automaticRevert(.hardware, "Manual control stopped: \(error.localizedDescription)",
                                            duringTargetWrite: true, unconfirmedFan: unconfirmedFan) {
                throw FanControlError.revertNotSeen(revert)
            }
            throw error
        }
    }

    package func setAuto(_ index: Int) throws {
        heartbeat()
        // A held fan was validated when it was taken; an unreadable FNum must not keep it.
        if targets[index] == nil { try validateIndex(index) }
        targetConfirmation = nil
        do {
            _ = try hardware.setAuto(index)
            targets.removeValue(forKey: index)
            if targets.isEmpty { _ = try hardware.clearUnlock() }
        } catch {
            automaticRevert(.hardware, "Could not confirm automatic control: \(error.localizedDescription)")
            throw error
        }
    }

    package func setAllAuto() throws {
        // The client already asked for Auto, so an expired lease is not a separate revert.
        try restoreAutomatic()
    }

    private func heartbeat() {
        // A late call cannot extend an already expired lease.
        expireLease()
        if !targets.isEmpty { _ = checkTemperature(fresh: false) }
        lastCall = awakeClock()
    }

    private func expireLease() {
        guard !targets.isEmpty, awakeClock() - lastCall >= FanSafetyLimits.watchdogTimeout else { return }
        automaticRevert(.clientWentQuiet, "Client heartbeat timed out.")
    }

    private func validateIndex(_ index: Int) throws {
        guard try (0..<hardware.count()).contains(index) else {
            throw FanControlError.rejected("Invalid fan index \(index).")
        }
    }

    @discardableResult
    private func checkTemperature(fresh: Bool, revertOnTrip: Bool = true) -> String? {
        let started = clock()
        if fresh || started - lastThermalCheck >= Self.thermalCheckInterval {
            // A drag brings many scans a second. A sensor that is busy for a moment must not be
            // given up on for what is still one miss.
            let countsMisses = started - lastCountedScan >= Self.thermalCheckInterval
            // A cooldown waits for its hot sensors, so it reads them even when they are dormant.
            let scan = hardware.temperatureScan(including: thermalFailsafe ? Set(hotSensors.keys) : [],
                                                countingMisses: countsMisses)
            // Stamp the completion time so a slow scan cannot immediately re-trigger another scan
            // for requests or ticks that queued while it was running.
            let finished = clock()
            if countsMisses { lastCountedScan = finished }
            hottest = scan.hottest.flatMap { $0.celsius.isFinite ? $0 : nil }
            updateHotSensors(scan.readings, elapsed: finished - lastThermalCheck)
            lastThermalCheck = finished
            if let hottest, hottest.celsius < FanSafetyLimits.thermalFailsafeCelsius {
                if hotSensors.isEmpty { thermalFailsafe = false }
            } else {
                thermalFailsafe = true
            }
        }
        guard thermalFailsafe else { return nil }
        // Also catches a trip during a hold, which leaves the other fans to the next check.
        if revertOnTrip, holdsFanBelowMaximum { automaticRevert(.thermal, temperatureRefusal) }
        return temperatureRefusal
    }

    private func updateHotSensors(_ readings: [String: Double], elapsed: TimeInterval) {
        for (key, celsius) in readings {
            hotSensors[key] = celsius >= FanSafetyLimits.thermalResumeCelsius ? (celsius, 0) : nil
        }
        // A scan that nothing answered doesn't count against any one sensor.
        guard thermalFailsafe, !readings.isEmpty else { return }
        for (key, sensor) in hotSensors where readings[key] == nil {
            let unanswered = sensor.unanswered + min(elapsed, Self.longestUnansweredStep)
            hotSensors[key] = unanswered < Self.hotSensorPatience ? (sensor.celsius, unanswered) : nil
        }
    }

    /// The hottest sensor the latch is waiting for while every sensor that answers is cool.
    private var unansweredHotSensor: (key: String, celsius: Double)? {
        guard thermalFailsafe, let hottest, hottest.celsius < FanSafetyLimits.thermalResumeCelsius else { return nil }
        return hotSensors.max { $0.value.celsius < $1.value.celsius }.map { ($0.key, $0.value.celsius) }
    }

    private var temperatureRefusal: String {
        let resume = String(format: "%.0f", FanSafetyLimits.thermalResumeCelsius)
        guard let hottest else {
            return "Temperature readings are unavailable, so only Auto or full speed is allowed."
        }
        if let sensor = unansweredHotSensor {
            let last = String(format: "%.0f", sensor.celsius)
            let patience = String(format: "%.0f", Self.hotSensorPatience)
            return "Still cooling down (\(sensor.key) last read \(last) °C and isn't answering). Speeds below full are available again once it reads under \(resume) °C or stays silent for \(patience) seconds."
        }
        let now = String(format: "%.0f", hottest.celsius)
        if hottest.celsius >= FanSafetyLimits.thermalFailsafeCelsius {
            return "Thermal failsafe: \(now) °C (\(hottest.key)) is too hot to hold a fan below full speed. Available again under \(resume) °C."
        }
        return "Still cooling down (\(now) °C at \(hottest.key)). Speeds below full are available again under \(resume) °C."
    }

    /// True when any fan this helper holds is set below that fan's rated maximum.
    /// Unreadable ranges count as below maximum, so the failsafe errs towards macOS.
    private var holdsFanBelowMaximum: Bool {
        targets.contains { index, rpm in ratedMaximum(index).map { rpm < $0 } ?? true }
    }

    private func ratedMaximum(_ index: Int) -> Int? {
        guard let range = try? hardware.ratedRange(index) else { return nil }
        return FanSafetyLimits.wholeRPMRange(min: range.min, max: range.max)?.upperBound
    }

    private func confirmedTargets(fresh: Bool = false) -> [Int: Int] {
        guard !targets.isEmpty else { return [:] }
        let checkedAt = clock()
        // Tick and state may share a recent successful check. Writes and cleanup
        // bypass this cache. Thermal and watchdog checks run independently.
        if !fresh, let targetConfirmation, checkedAt - targetConfirmation.checkedAt < 1 {
            return targetConfirmation.targets
        }
        var confirmed: [Int: Int] = [:]
        var unexpected = false
        for (index, expected) in targets {
            do {
                if let actual = try hardware.manualTarget(index) {
                    confirmed[index] = cleanupPending ? actual : expected
                    let range = try hardware.ratedRange(index)
                    guard FanSafetyLimits.wholeRPMRange(min: range.min, max: range.max) != nil else {
                        unexpected = true
                        continue
                    }
                    // Readback is rounded and can differ from the written integer by 1 RPM.
                    let minBound = Int(range.min.rounded(.down))
                    let maxBound = Int(range.max.rounded(.up))
                    unexpected = unexpected || actual < minBound || actual > maxBound || abs(actual - expected) > 1
                } else if !cleanupPending {
                    unexpected = true
                }
            } catch {
                unexpected = true
            }
        }
        if unexpected && !cleanupPending {
            automaticRevert(.hardware, "The SMC no longer confirmed the requested fan state.")
            return cleanupPending ? confirmedTargets(fresh: true) : [:]
        }
        if !cleanupPending { targetConfirmation = (clock(), confirmed) }
        return confirmed
    }

    /// The helper's own decision, which the client has to act on before it may set another speed.
    @discardableResult
    private func automaticRevert(_ cause: AutomaticRevert.Cause, _ reason: String,
                                 duringTargetWrite: Bool? = nil, unconfirmedFan: Int? = nil) -> AutomaticRevert? {
        // A pending cleanup is already handing these fans back. Another reason for it would make
        // an ordinary disconnect look like a safety event to the next client.
        guard !cleanupPending, returnToMacOS(reason, unconfirmedFan: unconfirmedFan) else { return nil }
        let revert = AutomaticRevert(cause: cause, reason: reason, duringTargetWrite: duringTargetWrite)
        lastRevert = revert
        return revert
    }

    /// True unless every fan was on Auto already.
    @discardableResult
    private func returnToMacOS(_ reason: String, unconfirmedFan: Int? = nil) -> Bool {
        do {
            guard try restoreAutomatic(unconfirmedFan: unconfirmedFan) else { return false }
        } catch {
            logger.error("Automatic fan recovery pending: \(error.localizedDescription, privacy: .public)")
        }
        logger.notice("\(reason, privacy: .public)")
        return true
    }

    private func completePendingCleanup() {
        do {
            try restoreAutomatic()
        } catch {
            logger.error("Automatic fan recovery still pending: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func completeSecondPass() {
        do {
            if try restoreAutomatic(excludingHeldFans: true) {
                logger.notice("Second check returned leftover fan control to macOS.")
            }
            secondPassOwed = false
        } catch {
            logger.error("Second fan recovery check still pending: \(error.localizedDescription, privacy: .public)")
        }
    }

    @discardableResult
    private func restoreAutomatic(excludingHeldFans: Bool = false, unconfirmedFan: Int? = nil) throws -> Bool {
        let held = excludingHeldFans ? Set(targets.keys) : []
        if held.isEmpty {
            targetConfirmation = nil
            cleanupPending = true
        }
        // A first attempt may have failed before touching the hardware. Still check that
        // fan for cleanup, but only report a revert if there was something to hand back.
        var changed = held.isEmpty && targets.keys.contains { $0 != unconfirmedFan }
        var firstError: Error?
        var indices = Set(targets.keys)
        do {
            let reported = 0..<(try hardware.count())
            if indices.contains(where: { !reported.contains($0) }) {
                firstError = FanControlError.hardwareUnavailable("The SMC fan count omitted a tracked fan.")
            }
            indices.formUnion(reported)
        } catch {
            firstError = error
        }
        for index in indices.subtracting(held).sorted() {
            do {
                if try hardware.setAuto(index) { changed = true }
                targets.removeValue(forKey: index)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if held.isEmpty {
            do {
                if try hardware.clearUnlock() { changed = true }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        cleanupPending = false
        return changed
    }
}
