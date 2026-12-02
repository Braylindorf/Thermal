import FanControlCore
import IOKit
import XCTest
@testable import FanHelperCore
@testable import SMCKit

/// The controller on the real SMC client and fan transactions, over a simulated AppleSMC, with
/// the glitches that decide whether a fan is really back under macOS when the helper exits.
final class RecoveryTests: XCTestCase {
    func testFanAskedForManualModeGetsAutoEvenWhileItStillReadsAuto() throws {
        // M1/M2: F0Md=1 is accepted but reads back 0 until later.
        for endsBeforeTarget in [true, false] {
            let smc = SimulatedSMC(hasUnlock: false)
            var acceptedMode: UInt8 = 0
            smc.stores = { key, bytes in
                if key == "F0Md" { acceptedMode = bytes[0] }
                return key != "F0Md"
            }
            let controller = smc.controller()
            controller.start()
            XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200, cancelled: { endsBeforeTarget && acceptedMode == 1 }))
            XCTAssertTrue(controller.canExit)
            XCTAssertEqual(acceptedMode, 0, "Writes: \(smc.writes)")
        }
    }

    func testBlockedAutoWriteToAFanMacOSAlreadyHoldsStillCompletesRecovery() throws {
        // M3/M4/M5: the firmware refuses mode writes throughout, and macOS keeps mode 3.
        let smc = SimulatedSMC(hasUnlock: true)
        smc.values["F0Md"]?.bytes = [3]
        smc.failure = { command, key in command == .write && key == "F0Md" ? (KERN_SUCCESS, 0x82) : nil }
        let controller = smc.controller()
        controller.start()
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3000))
        XCTAssertTrue(controller.canExit)
        XCTAssertEqual(smc.values["Ftst"]?.bytes, [0])
    }

    func testUnreadableRecoveryRegistersKeepCleanupPending() throws {
        // Reading Ftst while clearing it.
        let unlocked = SimulatedSMC(hasUnlock: true)
        unlocked.values["F0Md"]?.bytes = [3]
        unlocked.stores = { [unowned unlocked] key, bytes in
            !(key == "F0Md" && bytes == [1] && unlocked.values["Ftst"]?.bytes == [0])
        }
        var controller = unlocked.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        XCTAssertEqual(unlocked.values["Ftst"]?.bytes, [1])
        unlocked.failNext(.read, "Ftst", (KERN_SUCCESS, 0x84), times: 2)
        controller.disconnected()
        XCTAssertFalse(controller.canExit)
        controller.tick()
        XCTAssertTrue(controller.canExit)
        XCTAssertEqual(unlocked.values["Ftst"]?.bytes, [0])

        // Metadata confirmed FNum exists, so a value read failure is inconclusive.
        for answer in SimulatedSMC.notFoundAnswers {
            let leftover = SimulatedSMC(hasUnlock: false)
            leftover.values["F0Md"]?.bytes = [1]
            leftover.failNext(.read, "FNum", answer, times: 2)
            controller = leftover.controller()
            controller.start()
            XCTAssertFalse(controller.canExit)
            controller.tick()
            XCTAssertTrue(controller.canExit)
            XCTAssertEqual(leftover.values["F0Md"]?.bytes, [0])
        }
    }

    func testStartupFindsSecondManualFanAfterTransientMissingFanCount() {
        for answer in SimulatedSMC.notFoundAnswers {
            let smc = SimulatedSMC(hasUnlock: false, fans: 2)
            smc.values["F1Md"]?.bytes = [1]
            smc.failNext(.keyInfo, "FNum", answer)
            let controller = smc.controller()
            controller.start()
            controller.tick()
            XCTAssertTrue(controller.canExit)
            XCTAssertEqual(smc.values["F1Md"]?.bytes, [0])
        }
    }

    func testStartupRecoversManualFanAfterModeMetadataMiss() {
        for answer in SimulatedSMC.notFoundAnswers {
            for key in ["F9Md", "F9md", "f9md"] {
                for misses in 1...2 {
                    let smc = SimulatedSMC(hasUnlock: false, fans: 10)
                    smc.values["F9Md"] = nil
                    smc.values[key] = ("ui8 ", [1])
                    smc.failNext(.keyInfo, key, answer, times: misses)
                    let controller = smc.controller()
                    controller.start()
                    XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 2, key)
                    XCTAssertEqual(smc.values[key]?.bytes, [misses == 1 ? 0 : 1], key)
                    controller.tick()
                    XCTAssertEqual(smc.values[key]?.bytes, [0], key)
                    controller.tick()
                    XCTAssertTrue(controller.canExitWhenIdle, key)
                }
            }
        }
    }

    func testStartupClearsUnlockAfterTransientMissingMetadata() {
        for answer in SimulatedSMC.notFoundAnswers {
            let smc = SimulatedSMC(hasUnlock: true)
            smc.values["Ftst"]?.bytes = [1]
            smc.failNext(.keyInfo, "Ftst", answer)
            let controller = smc.controller()
            controller.start()
            controller.tick()
            XCTAssertTrue(controller.canExit)
            XCTAssertEqual(smc.values["Ftst"]?.bytes, [0])
        }
    }

    func testSecondPassWaitsForATickAfterPendingStartupCleanup() {
        for key in ["Ftst", "F1Md"] {
            let smc = SimulatedSMC(hasUnlock: true, fans: 2)
            smc.values[key]?.bytes = [1]
            smc.failure = { _, _ in (kIOReturnNotReady, 0) }
            let controller = smc.controller()
            controller.start()
            XCTAssertFalse(controller.canExit, key)

            // Both passes would miss if they ran on the same tick.
            smc.failNext(.keyInfo, key, (KERN_SUCCESS, 0x84), times: 4)
            smc.now = 2
            controller.tick()
            XCTAssertEqual(smc.values[key]?.bytes, [1], key)
            XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 2, key)

            smc.failure = { _, _ in nil }
            smc.now = 4
            controller.tick()
            XCTAssertEqual(smc.values[key]?.bytes, [0], key)
            smc.now = 6
            controller.tick()
            XCTAssertTrue(controller.canExitWhenIdle, key)
            XCTAssertNil(controller.state().lastAutomaticRevert?.id, key)
        }
    }

    func testSecondPassRecoversUnheldFansWithoutTouchingAHeldFanOrUnlock() throws {
        let smc = SimulatedSMC(hasUnlock: true, fans: 2)
        smc.values["F1Md"]?.bytes = [1]
        smc.failNext(.keyInfo, "FNum", (KERN_SUCCESS, 0x84), times: 2)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        smc.values["Ftst"]?.bytes = [1]
        smc.writes.removeAll()

        // A failed check of an unheld fan also retries without disturbing the held one.
        var unlockChecks = 0
        smc.failure = { [unowned smc] command, key in
            if key == "Ftst" { unlockChecks += 1 }
            return command == .write && key == "F1Md" && smc.now == 2 ? (kIOReturnBusy, 0) : nil
        }
        smc.now = 2
        controller.tick()
        XCTAssertEqual(smc.values["F1Md"]?.bytes, [1])
        XCTAssertEqual(controller.state().forcedTargets, [0: 1200])
        smc.now = 4
        controller.tick()
        XCTAssertEqual(smc.values["F1Md"]?.bytes, [0])
        XCTAssertEqual(smc.writes, ["F1Md=[0]"])
        XCTAssertEqual(smc.values["Ftst"]?.bytes, [1])
        XCTAssertEqual(unlockChecks, 0)
        XCTAssertEqual(controller.state().forcedTargets, [0: 1200])
        XCTAssertNil(controller.state().lastAutomaticRevert?.id)
    }

    /// Its miss count moves it off the regular scans, so three requests of one drag must not do that.
    func testRapidRequestsDoNotGiveUpOnASensorThatIsBusyForAMoment() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        smc.failNext(.read, "Tp02", (kIOReturnBusy, 0), times: 3)
        for step in 1...3 {
            smc.now += 0.1
            _ = try controller.setTarget(0, rpm: 1200 + 25 * step)
        }
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
        smc.now += 2
        controller.tick()
        XCTAssertTrue(controller.state().thermalFailsafeActive, "the next check reads it again")
        XCTAssertEqual(smc.values["F0Md"]?.bytes, [0])
    }

    func testTransientMissingHotSensorCannotAllowBelowMaximumSpeed() {
        for answer in SimulatedSMC.notFoundAnswers {
            for command in [SimulatedSMC.Command.keyInfo, .read, .index] {
                let smc = SimulatedSMC(hasUnlock: false)
                smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
                smc.failNext(command, "Tp02", answer)
                let controller = smc.controller()
                controller.start()
                XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200), "\(command)")
                XCTAssertTrue(controller.state().thermalFailsafeActive, "\(command)")
                XCTAssertTrue(smc.writes.isEmpty, "\(command)")
            }
        }
    }

    func testReconnectDuringCooldownCannotHoldBelowFullSpeed() throws {
        let smc = SimulatedSMC(hasUnlock: true)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        smc.values["Tp01"]?.bytes = SimulatedSMC.float(104)
        smc.now += 2
        controller.tick()
        XCTAssertTrue(controller.state().thermalFailsafeActive)
        controller.disconnected()
        XCTAssertEqual(smc.values["F0Md"]?.bytes, [0])
        XCTAssertFalse(controller.canExitWhenIdle)

        smc.values["Tp01"]?.bytes = SimulatedSMC.float(94)
        smc.now += 60
        controller.tick()
        XCTAssertFalse(controller.canExitWhenIdle)
        XCTAssertTrue(controller.state().thermalFailsafeActive)
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200))
        XCTAssertEqual(try controller.setTarget(0, rpm: 6000), 6000)
    }

    func testBusyHotSensorDoesNotClearTheCooldownLatch() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
        smc.now = 2
        controller.tick()
        controller.disconnected()

        smc.values["Tp02"]?.bytes = SimulatedSMC.float(96)
        smc.failNext(.read, "Tp02", (kIOReturnBusy, 0))
        smc.now = 4
        controller.tick()
        XCTAssertTrue(controller.state().thermalFailsafeActive)
        XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 60)
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200))
        XCTAssertEqual(try controller.setTarget(0, rpm: 6000), 6000)
    }

    func testFlakyCoolSensorsCannotHoldTheCooldown() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
        let controller = smc.controller()
        controller.start()
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200))

        // Tp01 has only ever read 60 °C, so its failed read says nothing about the heat.
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(84)
        smc.failNext(.read, "Tp01", (kIOReturnBusy, 0))
        XCTAssertEqual(try controller.setTarget(0, rpm: 1200), 1200)
        XCTAssertFalse(controller.state().thermalFailsafeActive)
    }

    func testRapidRequestsCannotOutlastABusyHotSensor() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
        let controller = smc.controller()
        controller.start()
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200))
        smc.failure = { command, key in command == .read && key == "Tp02" ? (kIOReturnBusy, 0) : nil }
        for _ in 0..<40 {
            smc.now += 0.1
            XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200), "\(smc.now) s") {
                XCTAssertEqual($0.localizedDescription, "Still cooling down (Tp02 last read 104 °C and isn't answering). Speeds below full are available again once it reads under 85 °C or stays silent for 30 seconds.")
            }
        }
        let state = controller.state()
        XCTAssertTrue(state.thermalFailsafeActive)
        XCTAssertEqual(state.hottestCelsius, 104)
        XCTAssertEqual(try controller.setTarget(0, rpm: 6000), 6000)

        // It is read again as soon as it answers, however many reads it missed.
        smc.failure = { _, _ in nil }
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(90)
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200)) {
            XCTAssertEqual($0.localizedDescription, "Still cooling down (90 °C at Tp02). Speeds below full are available again under 85 °C.")
        }
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(84)
        XCTAssertEqual(try controller.setTarget(0, rpm: 1200), 1200)
    }

    func testEveryHotSensorMustReadCoolBeforeTheCooldownEnds() throws {
        // Tp01 was warm before Tp02 tripped the failsafe, and only Tp02 is seen cooling.
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["Tp01"]?.bytes = SimulatedSMC.float(96)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
        smc.now = 2
        controller.tick()
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(70)
        smc.failNext(.read, "Tp01", (kIOReturnBusy, 0))
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200))
        XCTAssertEqual(controller.state().hottestCelsius, 96)
        smc.values["Tp01"]?.bytes = SimulatedSMC.float(84)
        XCTAssertEqual(try controller.setTarget(0, rpm: 1200), 1200)
    }

    func testOutageDoesNotHideAHotSensorThatAnswersLast() throws {
        for knownHot in [true, false] {
            let smc = SimulatedSMC(hasUnlock: false)
            let controller = smc.controller()
            controller.start()
            _ = try controller.setTarget(0, rpm: 1200)
            if knownHot {
                smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
                smc.now += 2
                controller.tick()
            }
            var silent: Set = ["Tp01", "Tp02"]
            smc.failure = { command, key in command == .read && silent.contains(key) ? (kIOReturnBusy, 0) : nil }
            for _ in 0..<30 {
                smc.now += 2
                controller.tick()
                _ = controller.state()
            }
            XCTAssertTrue(controller.state().thermalFailsafeActive)
            XCTAssertNil(controller.state().hottestCelsius)

            // With nothing known to be hot, cool readings after an outage are enough.
            silent = ["Tp02"]
            smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
            smc.now += 2
            if knownHot {
                XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200))
            } else {
                XCTAssertEqual(try controller.setTarget(0, rpm: 1200), 1200)
            }
            for _ in 0..<10 {
                smc.now += 2
                controller.tick()
                XCTAssertEqual(controller.state().thermalFailsafeActive, knownHot)
            }
            silent = []
            smc.now += 2
            controller.tick()
            XCTAssertTrue(controller.state().thermalFailsafeActive, "Known hot: \(knownHot)")
            XCTAssertEqual(smc.values["F0Md"]?.bytes, [0])
        }
    }

    func testHotSensorThatStopsAnsweringHoldsTheCooldownForThirtySeconds() {
        let smc = SimulatedSMC(hasUnlock: false)
        let controller = smc.controller()
        controller.start()
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200)) // Scan 1
        var failedReads = 0
        smc.failure = { command, key in
            guard command == .read && key == "Tp02" else { return nil }
            failedReads += 1
            return (kIOReturnBusy, 0)
        }

        while smc.now < 28 {
            smc.now += 2
            controller.tick()
            XCTAssertTrue(controller.state().thermalFailsafeActive, "\(smc.now) s")
        }
        smc.now = 30
        controller.tick() // Scan 16
        XCTAssertEqual(failedReads, 15)
        XCTAssertFalse(controller.state().thermalFailsafeActive)

        // From here it costs a read only on every 15th scan, even during another cooldown.
        smc.values["Tp01"]?.bytes = SimulatedSMC.float(104)
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200)) // Scan 17
        for _ in 18..<30 {
            smc.now += 2
            controller.tick()
        }
        XCTAssertEqual(failedReads, 15)
        smc.values["Tp01"]?.bytes = SimulatedSMC.float(60)
        smc.now += 2
        controller.tick() // Scan 30 rechecks dormant keys.
        XCTAssertEqual(failedReads, 16)
        XCTAssertFalse(controller.state().thermalFailsafeActive)
    }

    func testMinuteApartChecksNeedSeveralMissesToGiveUpOnAHotSensor() {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
        let controller = smc.controller()
        controller.start()
        controller.tick()
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200))
        controller.disconnected()
        controller.tick()
        smc.failure = { command, key in command == .read && key == "Tp02" ? (kIOReturnBusy, 0) : nil }
        for _ in 0..<2 {
            smc.now += 60
            controller.tick()
            XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 60)
        }
        smc.now += 60
        controller.tick()
        XCTAssertTrue(controller.canExitWhenIdle)
    }

    func testImplausibleValueFromAHotSensorIsNotACoolReading() {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(104)
        let controller = smc.controller()
        controller.start()
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200))
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(128)
        while smc.now < 28 {
            smc.now += 2
            controller.tick()
            XCTAssertTrue(controller.state().thermalFailsafeActive)
        }
        smc.now = 30
        controller.tick()
        XCTAssertFalse(controller.state().thermalFailsafeActive)
    }

    func testIdleFailsafeSurvivesUnreadableTemperaturesUntilBelowResume() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        smc.failure = { command, key in
            command == .read && key.hasPrefix("Tp") ? (kIOReturnNotReady, 0) : nil
        }
        smc.now += 2
        controller.tick()
        controller.disconnected()
        XCTAssertEqual(smc.values["F0Md"]?.bytes, [0])
        XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 2)
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 2)
        smc.now += 2
        controller.tick()
        XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 60)
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 2)

        smc.now += 3 * 60 * 60
        controller.tick()
        XCTAssertFalse(controller.canExitWhenIdle)
        XCTAssertTrue(controller.state().thermalFailsafeActive)
        smc.failure = { _, _ in nil }
        smc.values["Tp01"]?.bytes = SimulatedSMC.float(85)
        smc.now += 60
        controller.tick()
        XCTAssertFalse(controller.canExitWhenIdle)
        smc.values["Tp01"]?.bytes = SimulatedSMC.float(84)
        smc.now += 60
        controller.tick()
        XCTAssertTrue(controller.canExitWhenIdle)
        XCTAssertFalse(controller.state().thermalFailsafeActive)
    }

    func testHotShutdownExitsAsSoonAsAutoIsConfirmed() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["Tp01"]?.bytes = SimulatedSMC.float(104)
        let controller = smc.controller()
        controller.start()
        XCTAssertEqual(try controller.setTarget(0, rpm: 6000), 6000)
        smc.failNext(.write, "F0Md", (kIOReturnNotReady, 0))
        controller.shutdown()
        XCTAssertFalse(controller.canExit)
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true, stopping: true), 2)
        smc.now += 2
        var temperatureReads = 0
        smc.failure = { command, key in
            if command == .read && key.hasPrefix("Tp") { temperatureReads += 1 }
            return nil
        }
        controller.tick(stopping: true)
        XCTAssertTrue(controller.canExit)
        XCTAssertFalse(controller.canExitWhenIdle)
        XCTAssertNil(controller.nextTickDelay(clientConnected: true, stopping: true))
        XCTAssertEqual(smc.values["F0Md"]?.bytes, [0])
        XCTAssertEqual(temperatureReads, 0)
    }

    func testAGlitchOutlastingTheRetryIsCaughtBeforeTheHelperExits() throws {
        func glitch(_ smc: SimulatedSMC, _ key: String, lookups: Int) {
            var left = lookups
            smc.failure = { command, name in
                guard left > 0, command == .keyInfo || command == .read, name == key else { return nil }
                left -= 1
                return (KERN_SUCCESS, 0x84)
            }
        }
        // At startup, with the second fan left manual by a crash.
        let leftover = SimulatedSMC(hasUnlock: false, fans: 2)
        leftover.values["F1Md"]?.bytes = [1]
        glitch(leftover, "FNum", lookups: 2)
        var controller = leftover.controller()
        controller.start()
        leftover.now = 2
        controller.tick()
        XCTAssertEqual(leftover.values["F1Md"]?.bytes, [0])
        XCTAssertTrue(controller.canExit)

        // After a disconnect, with fan test mode still on.
        let unlocked = SimulatedSMC(hasUnlock: true)
        controller = unlocked.controller()
        controller.start()
        controller.tick()
        unlocked.values["Ftst"]?.bytes = [1]
        unlocked.readback = { key in key == "Ftst" ? [0] : nil }
        controller.disconnected()
        XCTAssertEqual(unlocked.values["Ftst"]?.bytes, [1])
        XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 2)
        unlocked.readback = { _ in nil }
        unlocked.now = 2
        controller.tick()
        XCTAssertEqual(unlocked.values["Ftst"]?.bytes, [0])
        XCTAssertTrue(controller.canExitWhenIdle)
        XCTAssertNil(controller.state().lastAutomaticRevert?.id)
    }

    func testIdleHelperStaysUntilLaunchdWouldStartTheNextOneAtOnce() {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.now = 100
        let controller = smc.controller()
        controller.start()
        smc.now = 102
        controller.tick()
        controller.disconnected()
        smc.now = 104
        controller.tick()
        XCTAssertTrue(controller.canExitWhenIdle)
        smc.now = 109.9
        XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 2)
        // Being told to stop is another matter.
        XCTAssertNil(controller.nextTickDelay(clientConnected: false, stopping: true))
        smc.now = 110
        XCTAssertNil(controller.nextTickDelay(clientConnected: false))
    }

    func testFanlessMacStillLetsTheHelperExit() {
        let smc = SimulatedSMC(hasUnlock: false)
        for key in ["FNum", "F0Md", "F0Mn", "F0Mx", "F0Tg"] { smc.values[key] = nil }
        let controller = smc.controller()
        controller.start()
        XCTAssertTrue(controller.canExit)
        XCTAssertTrue(smc.writes.isEmpty)
    }

    func testLegacyForceMaskAllowsRecoveryWithoutEnablingManualControl() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["F0Md"] = nil
        smc.values["F0Ac"] = ("flt ", SimulatedSMC.float(2300))
        smc.values["FS! "] = ("ui16", [0, 1])
        let monitor = SMCFanMonitor(reader: smc.connection())
        XCTAssertEqual(try monitor.readFans().first?.isForced, true)

        let controller = smc.controller()
        controller.start()
        XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 2)
        smc.now = 2
        controller.tick()
        XCTAssertTrue(controller.canExitWhenIdle)
        controller.disconnected()
        smc.now = 4
        controller.tick()
        XCTAssertTrue(controller.canExitWhenIdle)
        XCTAssertNil(controller.state().lastAutomaticRevert?.id)
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 1200)) {
            XCTAssertEqual($0.localizedDescription,
                           "Fan hardware isn't available. Missing or unsupported SMC mode register F0Md.")
        }
        XCTAssertEqual(smc.values["FS! "]?.bytes, [0, 1])
        XCTAssertTrue(smc.writes.isEmpty)
    }

    func testModeLookupsThatMissAcrossBothStartupChecksDoNotStrandAManualFan() {
        for answer in SimulatedSMC.notFoundAnswers {
            let smc = SimulatedSMC(hasUnlock: false)
            smc.values["F0Md"]?.bytes = [1]
            smc.failure = { [unowned smc] command, key in
                smc.now < 2.2 && command == .keyInfo && key == "F0Md" ? answer : nil
            }
            let controller = smc.controller()
            controller.start()
            smc.now = 2
            controller.tick()
            XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 2)
            for now in [4.0, 6] {
                smc.now = now
                controller.tick()
            }
            XCTAssertEqual(smc.values["F0Md"]?.bytes, [0])
            XCTAssertTrue(controller.canExitWhenIdle)
            XCTAssertNil(controller.state().lastAutomaticRevert?.id)
        }
    }

    func testUnreadableModeSpellingIsNotTreatedAsAbsent() {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["F0Md"] = nil
        smc.values["FS! "] = ("ui16", [0, 0])
        smc.failNext(.keyInfo, "F0md", (kIOReturnBusy, 0))
        let controller = smc.controller()
        controller.start()
        XCTAssertFalse(controller.canExit)
        smc.now = 2
        controller.tick()
        XCTAssertTrue(controller.canExit)
        XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 2)
        smc.now = 4
        controller.tick()
        XCTAssertTrue(controller.canExitWhenIdle)
    }

    func testMissingModeReadbackKeepsPreviouslyHeldFanPending() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        smc.failNext(.read, "F0Md", (KERN_SUCCESS, 0x84), times: 2)
        controller.disconnected()
        XCTAssertFalse(controller.canExit)
        XCTAssertEqual(smc.values["F0Md"]?.bytes, [1])
        smc.now = 2
        controller.tick()
        XCTAssertEqual(smc.values["F0Md"]?.bytes, [0])
        XCTAssertEqual(controller.nextTickDelay(clientConnected: false), 2)
        smc.now = 4
        controller.tick()
        XCTAssertTrue(controller.canExitWhenIdle)
    }

    func testListedSensorWhoseLookupKeepsMissingIsCheckedOnTheNextScan() {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(110)
        smc.failNext(.keyInfo, "Tp02", (KERN_SUCCESS, 0x84), times: 2)
        let hardware = smc.connection().fanHardware()
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 60)
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 110)
    }

    func testManualControlReturnsAsSoonAsSensorsCanBeListed() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        var listable = false
        smc.failure = { command, key in
            !listable && command == .read && key == "#KEY" ? (kIOReturnNotReady, 0) : nil
        }
        let controller = smc.controller()
        controller.start()
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3000))
        for _ in 0..<5 {
            smc.now += 2
            controller.tick()
        }
        XCTAssertTrue(controller.state().thermalFailsafeActive)
        listable = true
        XCTAssertEqual(try controller.setTarget(0, rpm: 3000), 3000)
    }

    func testHeldFanGoesBackToAutoWhileTheFanCountIsUnreadable() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        smc.failure = { command, key in command == .read && key == "FNum" ? (kIOReturnNotReady, 0) : nil }
        XCTAssertNoThrow(try controller.setAuto(0))
        XCTAssertEqual(smc.values["F0Md"]?.bytes, [0])
    }

    func testSlowCleanupAfterADisconnectIsNotReportedAsATimeout() throws {
        let smc = SimulatedSMC(hasUnlock: false)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 3000)
        smc.failure = { command, _ in command == .write ? (kIOReturnNotReady, 0) : nil }
        controller.disconnected()
        while smc.now < FanSafetyLimits.watchdogTimeout + 4 {
            smc.now += 2
            controller.tick()
        }
        XCTAssertFalse(controller.canExit)
        _ = controller.state()
        smc.failure = { _, _ in nil }
        controller.tick()
        XCTAssertTrue(controller.canExit)
        XCTAssertNil(controller.state().lastAutomaticRevert?.reason)
        XCTAssertNil(controller.state().lastAutomaticRevert?.id)
    }

    func testFullBlastWorksWhenItsOwnRequestTripsTheFailsafe() throws {
        let smc = SimulatedSMC(hasUnlock: false, fans: 2)
        let controller = smc.controller()
        controller.start()
        _ = try controller.setTarget(0, rpm: 1200)
        _ = try controller.setTarget(1, rpm: 1200)
        smc.values["Tp01"]?.bytes = SimulatedSMC.float(104)
        XCTAssertEqual(try controller.setTarget(0, rpm: 6000), 6000)
        XCTAssertEqual(try controller.setTarget(1, rpm: 6000), 6000)
        XCTAssertEqual(controller.state().forcedTargets, [0: 6000, 1: 6000])
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 5999))
    }
}

/// Answers AppleSMC's 80-byte requests from a table of registers.
private final class SimulatedSMC: @unchecked Sendable {
    enum Command: UInt8 { case read = 5, write = 6, index = 8, keyInfo = 9 }
    typealias Answer = (status: kern_return_t, firmware: UInt8)
    static let notFoundAnswers: [Answer] = [(KERN_SUCCESS, 0x84), (kIOReturnNotFound, 0)]

    var values: [String: (type: String, bytes: [UInt8])] = [:]
    var writes: [String] = []
    var now: TimeInterval = 0
    var failure: (Command, String) -> Answer? = { _, _ in nil }
    var readback: (String) -> [UInt8]? = { _ in nil }
    /// False for a write the firmware accepts without its readback changing.
    var stores: (String, [UInt8]) -> Bool = { _, _ in true }
    private var table: [String] = []

    init(hasUnlock: Bool, fans: Int = 1) {
        func add(_ key: String, _ type: String, _ bytes: [UInt8]) {
            values[key] = (type, bytes)
            table.append(key)
        }
        add("FNum", "ui8 ", [UInt8(fans)])
        for fan in 0..<fans {
            add("F\(fan)Md", "ui8 ", [0])
            add("F\(fan)Mn", "flt ", Self.float(1200))
            add("F\(fan)Mx", "flt ", Self.float(6000))
            add("F\(fan)Tg", "flt ", Self.float(2300))
        }
        add("Tp01", "flt ", Self.float(60))
        add("Tp02", "flt ", Self.float(59))
        if hasUnlock { add("Ftst", "ui8 ", [0]) }
        values["#KEY"] = ("ui32", [0, 0, 0, UInt8(table.count)])
    }

    static func float(_ value: Float) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value.bitPattern >> (8 * $0)) }
    }

    func failNext(_ command: Command, _ key: String, _ answer: Answer, times: Int = 1) {
        var remaining = times
        failure = { requested, name in
            guard remaining > 0, requested == command, name == key else { return nil }
            remaining -= 1
            return answer
        }
    }

    func controller() -> FanController {
        FanController(hardware: connection().fanHardware(pause: { _ in }), clock: { self.now })
    }

    func connection() -> SMCConnection {
        SMCConnection { input, output, _ in
            guard let command = Command(rawValue: input[42]) else { return kIOReturnUnsupported }
            let key: String
            if command == .index {
                let index = (0..<4).reduce(0) { $0 | (Int(input[44 + $1]) << (8 * $1)) }
                guard self.table.indices.contains(index) else { return kIOReturnBadArgument }
                key = self.table[index]
            } else {
                key = String(decoding: input.prefix(4).reversed(), as: UTF8.self)
            }
            if let answer = self.failure(command, key) {
                output[40] = answer.firmware
                return answer.status
            }
            if command == .index {
                for (offset, byte) in key.utf8.reversed().enumerated() { output[offset] = byte }
                return KERN_SUCCESS
            }
            guard let (type, bytes) = self.values[key] else {
                output[40] = 0x84
                return KERN_SUCCESS
            }
            switch command {
            case .keyInfo:
                output[28] = UInt8(bytes.count)
                for (offset, byte) in type.utf8.reversed().enumerated() { output[32 + offset] = byte }
            case .read:
                for (offset, byte) in (self.readback(key) ?? bytes).enumerated() { output[48 + offset] = byte }
            case .write:
                let new = (0..<bytes.count).map { input[48 + $0] }
                self.writes.append("\(key)=\(new)")
                if self.stores(key, new) { self.values[key] = (type, new) }
            case .index:
                break
            }
            return KERN_SUCCESS
        }
    }
}
