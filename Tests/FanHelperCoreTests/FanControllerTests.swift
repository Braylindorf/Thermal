import FanControlCore
@testable import FanHelperCore
import XCTest

final class FanControllerTests: XCTestCase {
    func testIndexAndIntegerExtremesClampAgainstFreshBounds() throws {
        let (controller, smc, _) = fixture()
        for index in [Int.min, -1, 2, Int.max] {
            XCTAssertThrowsError(try controller.setTarget(index, rpm: 3100))
            XCTAssertThrowsError(try controller.setAuto(index))
        }
        XCTAssertTrue(smc.events.isEmpty)
        smc.ranges[0] = (1200.25, 5778.75)
        XCTAssertEqual(try controller.setTarget(0, rpm: Int.min), 1201)
        smc.ranges[0].max = 4700.75
        XCTAssertEqual(try controller.setTarget(0, rpm: Int.max), 4700)
        XCTAssertEqual(smc.events, ["hold 0 1201", "hold 0 4700"])
        XCTAssertEqual(controller.state().forcedTargets, [0: 4700])
    }

    func testUnusableAndUnreadableRangesNeverWriteTarget() {
        let (controller, smc, _) = fixture()
        for range in [(Double.nan, 6000.0), (1200, .infinity), (-1, 6000), (2000, 2000),
                      (3000, 2000), (1200, 12001), (1200.25, 1200.75)] {
            smc.ranges[0] = range
            XCTAssertThrowsError(try controller.setTarget(0, rpm: 3100))
        }
        smc.failRange = true
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3100))
        XCTAssertTrue(smc.events.isEmpty)
    }

    func testWatchdogCountsStateAndRejectsLateHeartbeatAsLeaseExtension() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        clock.now = FanSafetyLimits.watchdogTimeout - 1
        controller.tick()
        XCTAssertEqual(controller.state().forcedTargets, [0: 3200])
        clock.now += FanSafetyLimits.watchdogTimeout
        XCTAssertEqual(controller.state().forcedTargets, [:])
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertEqual(controller.state().lastAutomaticRevert?.reason, "Client heartbeat timed out.")
    }

    func testWatchdogWithoutAnyClientCall() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(1, rpm: 3200)
        clock.now = FanSafetyLimits.watchdogTimeout
        controller.tick()
        XCTAssertTrue(smc.targets.isEmpty)
    }

    func testConnectedTickIntervalFollowsCleanupHeldFansAndFailsafe() throws {
        let smc = FakeHardware()
        let clock = FakeClock()
        let controller = FanController(hardware: smc, clock: { clock.now })
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 2)

        smc.failAuto = [0]
        controller.start()
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 2)
        smc.failAuto = []
        controller.tick()
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 2)
        controller.tick()
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 30)

        _ = try controller.setTarget(0, rpm: 3200)
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 2)
        try controller.setAllAuto()
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 30)

        smc.hottest = FanSafetyLimits.thermalFailsafeCelsius
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3200))
        XCTAssertTrue(controller.canExit)
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 2)
        smc.hottest = FanSafetyLimits.thermalResumeCelsius - 1
        clock.now = 2
        controller.tick()
        XCTAssertEqual(controller.nextTickDelay(clientConnected: true), 30)
    }

    func testTickAndStateShareRecentConfirmationUntilItExpires() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        controller.tick()
        clock.now = 0.75
        XCTAssertEqual(controller.state().forcedTargets, [0: 3200])
        XCTAssertEqual(smc.manualTargetReads, [0])

        clock.now = 1
        XCTAssertEqual(controller.state().forcedTargets, [0: 3200])
        XCTAssertEqual(smc.manualTargetReads, [0, 0])
        clock.now = 1.25
        controller.tick()
        XCTAssertEqual(smc.manualTargetReads, [0, 0])
    }

    func testTargetWriteConfirmsFreshAndInvalidatesReadback() throws {
        let (controller, smc, _) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        XCTAssertEqual(controller.state().forcedTargets, [0: 3200])
        smc.afterHold = { [weak smc] _, _ in
            XCTAssertEqual(smc?.manualTargetReads, [0, 0])
        }

        XCTAssertEqual(try controller.setTarget(0, rpm: 3400), 3400)
        XCTAssertEqual(controller.state().forcedTargets, [0: 3400])
        XCTAssertEqual(smc.manualTargetReads, [0, 0, 0])
    }

    func testFreshConfirmationBlocksTargetWriteWhenRecoveryFails() throws {
        let (controller, smc, _) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        XCTAssertEqual(controller.state().forcedTargets, [0: 3200])
        smc.targets.removeValue(forKey: 0)
        smc.failAuto = [0]

        XCTAssertThrowsError(try controller.setTarget(1, rpm: 3400))
        XCTAssertEqual(smc.events, ["hold 0 3200"])
        XCTAssertEqual(controller.state().forcedTargets, [:])
        XCTAssertFalse(controller.canExit)
    }

    func testRegressionTargetRequestCannotReenterManualAfterReclaimOrWatchdog() throws {
        for leaseExpired in [false, true] {
            let (controller, smc, clock) = fixture()
            _ = try controller.setTarget(0, rpm: 3200)
            if leaseExpired {
                clock.now = FanSafetyLimits.watchdogTimeout
            } else {
                smc.targets.removeValue(forKey: 0)
            }

            XCTAssertThrowsError(try controller.setTarget(1, rpm: 3400)) {
                guard case FanControlError.revertNotSeen = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
            XCTAssertTrue(smc.targets.isEmpty)
            XCTAssertFalse(smc.events.contains("hold 1 3400"))
            XCTAssertTrue(controller.canExit)
        }
    }

    func testOnlyFullSpeedContinuesAfterItsOwnRequestTripsTheFailsafe() throws {
        for elapsed in [1.0, 2.0] {
            let (controller, smc, clock) = fixture()
            _ = try controller.setTarget(0, rpm: 3200)
            smc.hottest = FanSafetyLimits.thermalFailsafeCelsius
            clock.now = elapsed
            XCTAssertEqual(try controller.setTarget(1, rpm: Int.max), 6241)
            XCTAssertEqual(smc.targets, [1: 6241], "The fan held below full speed stays with macOS.")
        }

        // Even if the next reading is cool again, the request that tripped it can't hold a lower speed.
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        smc.nextHottest = [FanSafetyLimits.thermalFailsafeCelsius]
        clock.now = 2
        XCTAssertThrowsError(try controller.setTarget(1, rpm: 3000))
        XCTAssertTrue(smc.targets.isEmpty)

        // Full speed has to wait too while the handback itself is unconfirmed.
        _ = try controller.setTarget(0, rpm: 3200)
        smc.hottest = FanSafetyLimits.thermalFailsafeCelsius
        smc.failAuto = [0]
        clock.now = 4
        XCTAssertThrowsError(try controller.setTarget(1, rpm: Int.max))
        XCTAssertNil(smc.targets[1])
    }

    func testTargetReplyNamesTheRevertWhenConfirmationAndRangeReadFail() throws {
        let (controller, smc, _) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        smc.failRange = true

        XCTAssertThrowsError(try controller.setTarget(1, rpm: Int.max)) { error in
            guard case .failure(.revertNotSeen(let revert)) = TargetReply(error).result else {
                return XCTFail("Expected the confirmation's revert, got \(error)")
            }
            XCTAssertEqual(revert, controller.lastRevert)
            XCTAssertEqual(revert.cause, .hardware)
        }
        XCTAssertNotNil(controller.lastRevert)
        XCTAssertEqual(smc.events, ["hold 0 3200", "auto 0"])
    }

    func testTargetReplyNamesTheThermalRevertWhenTheRangeReadFails() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        clock.now += 5
        smc.hottest = 103
        smc.failRange = true

        XCTAssertThrowsError(try controller.setTarget(0, rpm: Int.max)) { error in
            guard case .failure(.revertNotSeen(let revert)) = TargetReply(error).result else {
                return XCTFail("Expected the thermal revert, got \(error)")
            }
            XCTAssertEqual(revert.cause, .thermal)
        }
        smc.failRange = false
        XCTAssertNoThrow(try controller.setTarget(0, rpm: Int.max), "full speed is still taken in the heat")
    }

    func testRegressionRecoveryAttemptsOmittedFansUntilEachIsConfirmedAuto() throws {
        for countUnreadable in [false, true] {
            let (controller, smc, clock) = fixture()
            _ = try controller.setTarget(0, rpm: 3200)
            _ = try controller.setTarget(1, rpm: 3400)
            smc.autoAttempts.removeAll()
            smc.failCount = countUnreadable
            smc.reportedCount = 0
            smc.failAuto = [1]
            smc.unlocked = true

            if countUnreadable {
                clock.now = FanSafetyLimits.watchdogTimeout
                controller.tick()
            } else {
                controller.disconnected()
            }
            XCTAssertEqual(smc.autoAttempts, [0, 1])
            XCTAssertFalse(controller.canExit)
            XCTAssertFalse(smc.unlocked)
            XCTAssertEqual(controller.state().forcedTargets, [1: 3400])

            smc.autoAttempts.removeAll()
            smc.failAuto = []
            controller.tick()
            XCTAssertEqual(smc.autoAttempts, [1])
            XCTAssertTrue(smc.targets.isEmpty)
            XCTAssertFalse(controller.canExit, "The incomplete fan census still needs a retry.")

            smc.failCount = false
            smc.reportedCount = nil
            controller.tick()
            XCTAssertTrue(controller.canExit)
        }
    }

    func testFanlessStartupCanExit() {
        let smc = FakeHardware()
        smc.ranges = []
        let controller = FanController(hardware: smc, clock: { 0 })
        controller.start()
        XCTAssertTrue(controller.canExit)
        XCTAssertTrue(smc.autoAttempts.isEmpty)
    }

    func testCorruptRatedRangeRevertsInsteadOfTrapping() throws {
        for range in [(1200.0, 1e30), (-1e30, 6000.0)] {
            let (controller, smc, _) = fixture()
            _ = try controller.setTarget(0, rpm: 3200)
            smc.ranges[0] = range
            XCTAssertTrue(controller.state().forcedTargets.isEmpty)
            XCTAssertTrue(smc.targets.isEmpty)
            XCTAssertNotNil(controller.state().lastAutomaticRevert?.reason)
        }
    }

    func testRegressionConfirmationRejectsRatedRangeWithoutWholeRPM() throws {
        let (controller, smc, _) = fixture()
        _ = try controller.setTarget(0, rpm: 1201)
        smc.ranges[0] = (1200.25, 1200.75)
        XCTAssertTrue(controller.state().forcedTargets.isEmpty)
        XCTAssertTrue(controller.canExit)
    }

    func testRegressionIdenticalReportedRevertsGetUniqueIDsAndHousekeepingKeepsThem() throws {
        let (controller, smc, _) = fixture()
        XCTAssertNil(controller.state().lastAutomaticRevert?.id)
        var ids: [UUID] = []
        var reasons: [String] = []
        for _ in 0..<2 {
            _ = try controller.setTarget(0, rpm: 3200)
            smc.targets.removeValue(forKey: 0)
            let state = controller.state()
            XCTAssertTrue(state.forcedTargets.isEmpty)
            let id = try XCTUnwrap(state.lastAutomaticRevert?.id)
            ids.append(try XCTUnwrap(UUID(uuidString: id)))
            reasons.append(try XCTUnwrap(state.lastAutomaticRevert?.reason))

            _ = try controller.setTarget(1, rpm: 3400)
            controller.disconnected()
            _ = try controller.setTarget(1, rpm: 3400)
            controller.shutdown()
            smc.targets[1] = 3400
            controller.start()
            XCTAssertTrue(smc.targets.isEmpty)
            XCTAssertEqual(controller.state().lastAutomaticRevert?.id, id)
        }
        XCTAssertEqual(reasons[0], reasons[1])
        XCTAssertNotEqual(ids[0], ids[1])
    }

    func testRegressionThermalRefusalAndRevertNameHottestSensor() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        smc.hottest = 104
        clock.now = 2
        controller.tick()
        XCTAssertTrue(controller.state().lastAutomaticRevert?.reason.contains("104 °C (Tp01)") == true)
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3200)) {
            XCTAssertTrue($0.localizedDescription.contains("104 °C (Tp01)"))
        }
        smc.hottest = 90
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3200)) {
            XCTAssertTrue($0.localizedDescription.contains("90 °C at Tp01"))
        }
        smc.hottest = nil
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3200)) {
            XCTAssertEqual($0.localizedDescription, "Temperature readings are unavailable, so only Auto or full speed is allowed.")
        }
    }

    func testStartupDisconnectAndShutdownRestoreAllFansAndClearTestMode() throws {
        let smc = FakeHardware()
        smc.targets = [0: 3400, 1: 3900]
        smc.unlocked = true
        let controller = FanController(hardware: smc, clock: { 0 })
        XCTAssertFalse(controller.canExit)
        controller.start()
        XCTAssertTrue(controller.canExit)
        XCTAssertEqual(smc.events, ["auto 0", "auto 1", "lock"])
        XCTAssertNil(controller.state().lastAutomaticRevert?.reason, "housekeeping is not a safety decision")

        _ = try controller.setTarget(0, rpm: 3200)
        _ = try controller.setTarget(1, rpm: 5000)
        smc.unlocked = true
        XCTAssertFalse(controller.canExit)
        controller.disconnected()
        XCTAssertTrue(controller.canExit)
        XCTAssertEqual(Array(smc.events.suffix(3)), ["auto 0", "auto 1", "lock"])
        XCTAssertNil(controller.state().lastAutomaticRevert?.reason)

        _ = try controller.setTarget(1, rpm: 3200)
        smc.unlocked = true
        controller.shutdown()
        XCTAssertTrue(controller.canExit)
        XCTAssertEqual(Array(smc.events.suffix(2)), ["auto 1", "lock"])
        XCTAssertNil(controller.state().lastAutomaticRevert?.reason)
    }

    func testIndividualAutoKeepsOtherFanAndClearsUnlockAfterLastFan() throws {
        let (controller, smc, _) = fixture()
        _ = try controller.setTarget(0, rpm: 3400)
        _ = try controller.setTarget(1, rpm: 3500)
        smc.unlocked = true
        XCTAssertEqual(controller.state().forcedTargets, [0: 3400, 1: 3500])
        smc.manualTargetReads.removeAll()
        try controller.setAuto(0)
        XCTAssertTrue(smc.unlocked)
        XCTAssertEqual(controller.state().forcedTargets, [1: 3500])
        XCTAssertEqual(smc.manualTargetReads, [1])
        try controller.setAuto(1)
        XCTAssertFalse(smc.unlocked)
        XCTAssertTrue(controller.canExit)
    }

    func testExplicitAllAutoConfirmsEveryFanAndClearsUnlock() throws {
        let (controller, smc, _) = fixture()
        _ = try controller.setTarget(0, rpm: 3400)
        _ = try controller.setTarget(1, rpm: 3500)
        smc.unlocked = true
        try controller.setAllAuto()
        XCTAssertEqual(Array(smc.events.suffix(3)), ["auto 0", "auto 1", "lock"])
        XCTAssertEqual(controller.state().forcedTargets, [:])
        XCTAssertTrue(controller.canExit)
    }

    func testThermalTripAndResumeHysteresis() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 3000)
        _ = try controller.setTarget(1, rpm: 3400)
        smc.unlocked = true
        smc.hottest = FanSafetyLimits.thermalFailsafeCelsius
        clock.now = 2
        controller.tick()
        var state = controller.state()
        XCTAssertEqual(state.forcedTargets, [:])
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertFalse(smc.unlocked)
        XCTAssertTrue(state.thermalFailsafeActive)
        XCTAssertEqual(state.hottestCelsius, FanSafetyLimits.thermalFailsafeCelsius)
        XCTAssertTrue(state.lastAutomaticRevert?.reason.contains("Thermal failsafe") == true)

        smc.hottest = FanSafetyLimits.thermalResumeCelsius
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3400))
        smc.hottest = FanSafetyLimits.thermalResumeCelsius - 0.1
        XCTAssertEqual(try controller.setTarget(0, rpm: 3400), 3400)
        state = controller.state()
        XCTAssertFalse(state.thermalFailsafeActive)
        XCTAssertEqual(state.forcedTargets, [0: 3400])
    }

    func testWarmStartBelowTheFailsafeAllowsManualControl() throws {
        // macOS itself runs Apple Silicon in the 90s under load; a freshly started
        // helper must not refuse control just because the machine is busy.
        let (controller, smc, _) = fixture()
        smc.hottest = FanSafetyLimits.thermalFailsafeCelsius - 1
        XCTAssertEqual(try controller.setTarget(0, rpm: 3400), 3400)
        XCTAssertFalse(controller.state().thermalFailsafeActive)
    }

    func testFullSpeedIsNeverOverriddenByTheThermalFailsafe() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 5779)
        _ = try controller.setTarget(1, rpm: 6241)
        smc.hottest = FanSafetyLimits.thermalFailsafeCelsius + 5
        clock.now = 2
        controller.tick()
        var state = controller.state()
        XCTAssertEqual(state.forcedTargets, [0: 5779, 1: 6241])
        XCTAssertEqual(smc.targets, [0: 5779, 1: 6241])
        XCTAssertTrue(state.thermalFailsafeActive)
        XCTAssertNil(state.lastAutomaticRevert?.reason)

        // While hot: below full speed is refused and changes nothing; full speed is accepted.
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3000))
        XCTAssertEqual(smc.targets, [0: 5779, 1: 6241])
        XCTAssertEqual(try controller.setTarget(0, rpm: Int.max), 5779)
        state = controller.state()
        XCTAssertEqual(state.forcedTargets, [0: 5779, 1: 6241])
    }

    func testFullSpeedIsAllowedFromAutoWhileHotOrUnreadable() throws {
        let (controller, smc, _) = fixture()
        smc.hottest = FanSafetyLimits.thermalFailsafeCelsius + 3
        XCTAssertThrowsError(try controller.setTarget(1, rpm: 6240))
        XCTAssertEqual(try controller.setTarget(1, rpm: 6241), 6241)
        smc.hottest = nil
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 5778))
        XCTAssertEqual(try controller.setTarget(0, rpm: 9999), 5779)
        XCTAssertEqual(smc.targets, [0: 5779, 1: 6241])
    }

    func testOneFanBelowFullSpeedTripsTheFailsafeForAll() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 5779)
        _ = try controller.setTarget(1, rpm: 2000)
        smc.hottest = FanSafetyLimits.thermalFailsafeCelsius
        clock.now = 2
        controller.tick()
        XCTAssertTrue(smc.targets.isEmpty)
        let state = controller.state()
        XCTAssertEqual(state.forcedTargets, [:])
        XCTAssertTrue(state.thermalFailsafeActive)
        XCTAssertTrue(state.lastAutomaticRevert?.reason.contains("Thermal failsafe") == true)
    }

    func testTemperatureLossRevertsAndBlocksUntilCoolReadingsReturn() throws {
        let (controller, smc, clock) = fixture()
        smc.hottest = nil
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3400))
        XCTAssertTrue(smc.events.isEmpty)
        smc.hottest = 65
        _ = try controller.setTarget(0, rpm: 3400)
        smc.hottest = nil
        clock.now = 2
        controller.tick()
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertTrue(controller.state().thermalFailsafeActive)
        XCTAssertNil(controller.state().hottestCelsius)
        XCTAssertTrue(controller.state().lastAutomaticRevert?.reason.contains("unavailable") == true)
        smc.hottest = FanSafetyLimits.thermalResumeCelsius + 1
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3400))
        smc.hottest = FanSafetyLimits.thermalResumeCelsius - 1
        XCTAssertEqual(try controller.setTarget(0, rpm: 3400), 3400)
    }

    func testSpeedFailureReplyNamesTheHardwareRevertAndItsReason() throws {
        let (controller, smc, _) = fixture()
        smc.afterHold = { _, _ in throw FanControlError.rejected("Target write failed.") }
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3400)) { error in
            guard case .failure(.revertNotSeen(let revert)) = TargetReply(error).result else {
                return XCTFail("Expected the write's revert, got \(error)")
            }
            XCTAssertEqual(revert, controller.lastRevert)
            XCTAssertEqual(revert.cause, .hardware)
            XCTAssertEqual(revert.duringTargetWrite, true)
            XCTAssertTrue(revert.reason.contains("Target write failed."))
        }
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertFalse(smc.unlocked)
    }

    func testSpeedFailureReplyNamesTheThermalRevert() throws {
        let (controller, smc, clock) = fixture()
        smc.afterHold = { _, checkSafety in
            clock.now += 2
            smc.hottest = 104
            try checkSafety()
        }
        defer { smc.afterHold = nil }
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3400)) { error in
            guard case .failure(.revertNotSeen(let revert)) = TargetReply(error).result else {
                return XCTFail("Expected the write's revert, got \(error)")
            }
            XCTAssertEqual(revert, controller.lastRevert)
            XCTAssertEqual(revert.cause, .thermal)
        }
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertFalse(smc.unlocked)
    }

    func testSpeedFailureBeforeAWriteStaysAnOrdinaryRefusal() {
        let (controller, smc, _) = fixture()
        smc.beforeHold = { throw FanControlError.rejected("Target register is missing.") }
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3400)) { error in
            guard case .failure(.rejected("Target register is missing.")) = TargetReply(error).result else {
                return XCTFail("Expected an ordinary refusal, got \(error)")
            }
        }
        XCTAssertNil(controller.state().lastAutomaticRevert)
        XCTAssertTrue(smc.events.isEmpty)
    }

    func testFailedTransitionRecoversAllAndRetriesIncompleteCleanup() throws {
        let (controller, smc, _) = fixture()
        _ = try controller.setTarget(1, rpm: 3500)
        smc.afterHold = { _, _ in throw FakeError.failure }
        smc.failAuto = [0]
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3400))
        XCTAssertEqual(controller.state().forcedTargets, [0: 3400])
        XCTAssertFalse(smc.unlocked)
        XCTAssertFalse(controller.canExit)
        XCTAssertThrowsError(try controller.setTarget(1, rpm: 5000))
        smc.failAuto = []
        controller.tick()
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertTrue(controller.canExit)
    }

    func testOneRPMReadbackToleranceDoesNotTriggerUnexpectedRevert() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        smc.targets[0] = 3201
        clock.now = 2
        XCTAssertEqual(controller.state().forcedTargets, [0: 3200])
        XCTAssertNil(controller.state().lastAutomaticRevert?.reason)

        // Larger drift still triggers automatic revert.
        smc.targets[0] = 3210
        clock.now = 4
        XCTAssertEqual(controller.state().forcedTargets, [:])
        XCTAssertNotNil(controller.state().lastAutomaticRevert?.reason)
    }

    func testEveryTickChecksTemperaturesEvenWhenTheTimerRunsALittleEarly() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 3000)
        smc.scans = []
        for _ in 0..<5 {
            clock.now += 1.9
            controller.tick()
        }
        XCTAssertEqual(smc.scans, [true, true, true, true, true])
    }

    func testSlowTemperatureScanDoesNotTriggerBackToBackScans() throws {
        let (controller, smc, clock) = fixture()
        _ = try controller.setTarget(0, rpm: 3000)
        smc.scans = []
        smc.manualTargetReads = []

        // A scan that takes longer than the thermal check interval must stamp its completion time,
        // so a state() or tick() that queued behind it reuses the fresh reading instead of
        // immediately starting another full scan.
        smc.onTemperatureScan = { clock.now += 2.0 }
        smc.onManualTargetRead = { clock.now += 1.2 }
        clock.now += 2.0
        controller.tick()
        XCTAssertEqual(smc.scans.count, 1)
        XCTAssertEqual(smc.manualTargetReads, [0])

        smc.onTemperatureScan = nil
        smc.onManualTargetRead = nil
        XCTAssertEqual(controller.state().forcedTargets, [0: 3000])
        controller.tick()
        XCTAssertEqual(smc.scans.count, 1, "immediate state() and tick() must reuse the scan that just finished")
        XCTAssertEqual(smc.manualTargetReads, [0], "immediate state() and tick() must reuse the confirmation that just finished")

        clock.now += 1.6
        controller.tick()
        XCTAssertEqual(smc.scans.count, 2)
        XCTAssertEqual(smc.manualTargetReads, [0, 0])
    }

    /// Otherwise the far end of a range 1 rpm wide would be reported.
    func testTheSpeedReportedIsTheOneTheClientAskedFor() throws {
        let (controller, smc, clock) = fixture()
        smc.ranges = [(1200, 1201)]
        XCTAssertEqual(try controller.setTarget(0, rpm: 1201), 1201)
        smc.targets[0] = 1200
        clock.now = 2
        XCTAssertEqual(controller.state().forcedTargets, [0: 1201])
    }

    func testStateTracksHardwareReclaimAndDoesNotForceItAgain() throws {
        let (controller, smc, _) = fixture()
        _ = try controller.setTarget(0, rpm: 3200)
        smc.targets.removeValue(forKey: 0)
        smc.unlocked = true
        XCTAssertEqual(controller.state().forcedTargets, [:])
        XCTAssertFalse(smc.unlocked)
        XCTAssertEqual(smc.events, ["hold 0 3200", "lock"])
    }

    func testCancellationAndHeatDuringUnlockRecoverManualControl() {
        let (controller, smc, clock) = fixture()
        var cancelled = false
        smc.afterHold = { _, check in
            cancelled = true
            try check()
        }
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3000, cancelled: { cancelled }))
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertFalse(smc.unlocked)

        smc.afterHold = { [weak smc] _, check in
            smc?.hottest = FanSafetyLimits.thermalFailsafeCelsius
            clock.now = 2
            try check()
        }
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3000))
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertFalse(smc.unlocked)
        XCTAssertTrue(controller.state().thermalFailsafeActive)
    }

    private func fixture() -> (FanController, FakeHardware, FakeClock) {
        let smc = FakeHardware()
        let clock = FakeClock()
        let controller = FanController(hardware: smc, clock: { clock.now })
        controller.start()
        return (controller, smc, clock)
    }
}

private enum FakeError: Error { case failure }

final class FakeClock { var now: TimeInterval = 0 }

/// Fans and one sensor that do as they are told.
final class FakeHardware: FanHardware {
    var targets: [Int: Int] = [:]
    var ranges: [(min: Double, max: Double)] = [(1200, 5779), (1200, 6241)]
    var hottest: Double? = 65
    var nextHottest: [Double] = []
    var unlocked = false
    var failRange = false
    var failCount = false
    var reportedCount: Int?
    var failAuto: Set<Int> = []
    var events: [String] = []
    var autoAttempts: [Int] = []
    var manualTargetReads: [Int] = []
    /// One entry per temperature scan: whether it could count a miss.
    var scans: [Bool] = []
    var beforeHold: (() throws -> Void)?
    var afterHold: ((Int, () throws -> Void) throws -> Void)?
    var onTemperatureScan: (() -> Void)?
    var onManualTargetRead: (() -> Void)?

    func count() throws -> Int {
        if failCount { throw FakeError.failure }
        return reportedCount ?? ranges.count
    }

    func ratedRange(_ index: Int) throws -> (min: Double, max: Double) {
        if failRange { throw FakeError.failure }
        return ranges[index]
    }

    func manualTarget(_ index: Int) throws -> Int? {
        onManualTargetRead?()
        manualTargetReads.append(index)
        return targets[index]
    }

    func hold(_ index: Int, rpm: Int, checkSafety: (Int) throws -> Void) throws {
        try beforeHold?()
        try checkSafety(Int(ranges[index].max))
        targets[index] = rpm
        events.append("hold \(index) \(rpm)")
        if let afterHold {
            unlocked = true
            try afterHold(index) { try checkSafety(Int(ranges[index].max)) }
        }
    }

    func setAuto(_ index: Int) throws -> Bool {
        autoAttempts.append(index)
        if failAuto.contains(index) { throw FakeError.failure }
        if targets.removeValue(forKey: index) != nil {
            events.append("auto \(index)")
            return true
        }
        return false
    }

    func clearUnlock() throws -> Bool {
        guard unlocked else { return false }
        events.append("lock")
        unlocked = false
        return true
    }

    func temperatureScan(including needed: Set<String>, countingMisses: Bool)
        -> (hottest: (key: String, celsius: Double)?, readings: [String: Double]) {
        onTemperatureScan?()
        scans.append(countingMisses)
        guard let celsius = nextHottest.isEmpty ? hottest : nextHottest.removeFirst() else { return (nil, [:]) }
        return (("Tp01", celsius), ["Tp01": celsius])
    }
}
