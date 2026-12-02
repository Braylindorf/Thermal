import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class HandBackRecoveryTests: XCTestCase {
    private let speed: [Int: FanMode] = [0: .custom(rpm: 3250)]
    private let watchdog = "Client heartbeat timed out."

    func testWakeEventRestoresTheChosenSpeedWithoutAcknowledging() async {
        let h = await holdingFixedSpeed()
        let monitor = SystemPowerMonitor(model: h.model)
        var sleepAcknowledged = false
        monitor.receive(.willSleep) { sleepAcknowledged = true }
        await waitUntil { sleepAcknowledged }
        XCTAssertTrue(h.control.forced.isEmpty)

        monitor.receive(.hasPoweredOn) { XCTFail("Wake has no acknowledgement") }
        await waitUntil { h.control.forced[0] == 3250 }
        h.model.stopPolling()
        await h.settle()
        XCTAssertFalse(h.model.isAsleep)
        XCTAssertEqual(h.control.forced, [0: 3250])
    }

    func testAwakeWatchdogWinsEvenIfFullBlastWasJustChosenDuringFailsafe() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        h.control.dropControl(reason: watchdog, id: "awake", cause: .clientWentQuiet, failsafe: true)
        h.model.applyPreset(.fullBlast)
        await h.settle()
        await h.poll()

        XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 5779), 1: .custom(rpm: 6241)])
        XCTAssertTrue(h.control.forced.isEmpty)
        XCTAssertTrue(PreferencesCoder(store: h.store).loadIntent().isEmpty)
    }

    func testLongSleepWithCompletedHandBackDoesNotMaskAnUnseenWatchdogRevert() async {
        let clock = TestClock()
        let h = Harness { $0.now = { clock.now } }
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await h.settle()
        h.control.dropControl(reason: watchdog, id: "before-sleep")
        await h.model.systemWillSleep()
        clock.advance(by: 3600)
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()
        XCTAssertEqual(h.model.notice, .reverted(reason: watchdog))
        XCTAssertEqual(h.model.suspendedIntent, speed)
        XCTAssertTrue(h.control.forced.isEmpty)
    }

    func testAnAwakeWatchdogSurvivesALongSleepThatAlsoDelaysTheHandBack() async {
        let clock = TestClock()
        let h = Harness { $0.now = { clock.now } }
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await h.settle()
        clock.advance(by: FanSafetyLimits.watchdogTimeout)
        h.control.dropControl(reason: watchdog, id: "before-sleep")

        let handBackGate = Gate()
        h.control.writeGate = handBackGate
        let sleep = h.model.beginSystemSleep()
        await waitUntil { handBackGate.waiting == 1 }
        clock.advance(by: 3600)
        handBackGate.open()
        _ = await sleep.value
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()

        XCTAssertEqual(h.model.notice, .reverted(reason: watchdog))
        XCTAssertEqual(h.model.suspendedIntent, speed)
        XCTAssertTrue(h.control.forced.isEmpty)
    }

    func testARefusalDuringSleepKeepsTheChoiceMadeAfterTheRequest() async {
        let h = await holdingFixedSpeed()
        h.control.dropControl(reason: watchdog, id: "before-sleep", cause: .clientWentQuiet)
        let write = Gate()
        h.control.writeGate = write
        h.model.setCustomSpeed(3400, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        h.model.setCustomSpeed(3700, for: 0, isFinal: true)
        let sleep = h.model.beginSystemSleep()
        write.open()
        _ = await sleep.value
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()

        XCTAssertNil(h.model.suspendedIntent)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 3700)])
        XCTAssertEqual(h.control.forced, [0: 3700])
    }

    func testRepeatedSleepAndWakeDoNotUseTheRetryBudget() async {
        let h = await holdingFixedSpeed()
        for _ in 0...h.model.config.maxReapplies {
            await h.model.systemWillSleep()
            await h.model.systemDidWake()
            h.model.stopPolling()
            await h.settle()
            XCTAssertEqual(h.control.forced, [0: 3250])
        }
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), speed)
        XCTAssertNil(h.model.notice)
    }

    func testWakeRestoresFixedSpeedAfterAnEmptyOrFailedFanRead() async {
        for fanReadError in [nil, FanControlError.hardwareUnavailable("Fan read failed.")] {
            let h = await holdingFixedSpeed()
            await h.model.systemWillSleep()
            h.fans.fans = []
            h.fans.error = fanReadError
            h.control.clearCalls()

            await h.model.systemDidWake()
            h.model.stopPolling()
            await h.settle()
            XCTAssertTrue(h.control.targetCalls.isEmpty)

            h.fans.fans = FakeFans.standard
            h.fans.error = nil
            await h.poll()
            XCTAssertEqual(h.control.forced, [0: 3250])
            XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3250])
        }
    }

    func testAutoChosenWhileAsleepDoesNotStayPending() async {
        let h = await holdingFixedSpeed()
        let handBackGate = Gate()
        h.control.writeGate = handBackGate
        let sleep = h.model.beginSystemSleep()
        await waitUntil { handBackGate.waiting == 1 }
        h.model.applyPreset(.auto)
        handBackGate.open()
        _ = await sleep.value
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()

        XCTAssertNil(h.model.applyingPreset)
        XCTAssertEqual(h.model.activePreset, .auto)
        XCTAssertTrue(PreferencesCoder(store: h.store).loadIntent().isEmpty)
    }

    private func holdingFixedSpeed() async -> Harness {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await h.settle()
        return h
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }

    func advance(by interval: TimeInterval) {
        lock.withLock { instant += .seconds(interval) }
    }
}
