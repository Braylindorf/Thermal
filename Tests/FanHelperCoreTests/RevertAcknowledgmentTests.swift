import XCTest
import FanControlCore
@testable import FanHelperCore

/// After taking the fans back, the helper holds nothing for an app that doesn't know about it.
final class RevertAcknowledgmentTests: XCTestCase {
    private let smc = FakeHardware()
    private let time = FakeClock()
    private lazy var controller = FanController(hardware: smc, clock: { self.time.now })

    override func setUp() { controller.start() }

    /// Makes the helper take its fans back, and returns the ID a client has seen from before that.
    private func revert(_ cause: AutomaticRevert.Cause) throws -> String? {
        let seen = controller.lastRevert?.id
        _ = try controller.setTarget(0, rpm: 3000)
        switch cause {
        case .thermal: smc.hottest = FanSafetyLimits.thermalFailsafeCelsius
        case .clientWentQuiet: time.now += FanSafetyLimits.watchdogTimeout
        case .hardware: smc.targets[0] = nil
        }
        time.now += 2
        controller.tick()
        XCTAssertEqual(controller.state().lastAutomaticRevert?.cause, cause)
        XCTAssertTrue(smc.targets.isEmpty)
        smc.events = []
        return seen
    }

    func testASpeedFromBeforeARevertIsTurnedDownBeforeAnyWrite() throws {
        for cause in [AutomaticRevert.Cause.thermal, .clientWentQuiet, .hardware] {
            let seen = try revert(cause)
            smc.hottest = 60
            time.now += 2
            let reason = try XCTUnwrap(controller.lastRevert?.reason)
            for stale in [seen, nil, "unknown"] {
                XCTAssertThrowsError(try controller.setTarget(0, rpm: 3000, lastSeenRevertID: stale)) {
                    XCTAssertEqual($0 as? FanControlError, .revertNotSeen(reason))
                }
            }
            XCTAssertTrue(smc.events.isEmpty)
            let id = try XCTUnwrap(controller.state().lastAutomaticRevert?.id)
            XCTAssertEqual(try controller.setTarget(0, rpm: 3000, lastSeenRevertID: id), 3000)
            try controller.setAllAuto()
        }
    }

    func testFullSpeedNeedsNoAcknowledgmentOfAThermalRevertButOfEveryOther() throws {
        for cause in [AutomaticRevert.Cause.thermal, .clientWentQuiet, .hardware] {
            let seen = try revert(cause)
            if cause == .thermal {
                XCTAssertEqual(try controller.setTarget(0, rpm: 5779, lastSeenRevertID: seen), 5779)
                XCTAssertEqual(smc.targets, [0: 5779])
                try controller.setAllAuto()
                smc.hottest = 60
                time.now += 2
                _ = controller.state()
            } else {
                XCTAssertThrowsError(try controller.setTarget(0, rpm: 5779, lastSeenRevertID: seen))
                XCTAssertTrue(smc.events.isEmpty)
            }
        }
    }

    func testARefusalLeavesTheOtherFansAlone() throws {
        let seen = try revert(.thermal)
        _ = try controller.setTarget(0, rpm: 5779, lastSeenRevertID: seen)
        smc.hottest = 60
        time.now += 2
        smc.events = []
        XCTAssertThrowsError(try controller.setTarget(1, rpm: 3000, lastSeenRevertID: seen)) {
            guard case FanControlError.revertNotSeen = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(smc.targets, [0: 5779])
        XCTAssertTrue(smc.events.isEmpty)
    }

    func testNothingNeedsAcknowledgingAfterHousekeeping() throws {
        _ = try controller.setTarget(0, rpm: 3000, lastSeenRevertID: nil)
        controller.disconnected()
        XCTAssertNil(controller.state().lastAutomaticRevert)
        XCTAssertEqual(try controller.setTarget(0, rpm: 3000, lastSeenRevertID: nil), 3000)
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3500, lastSeenRevertID: nil, cancelled: { true })) {
            XCTAssertEqual($0 as? FanControlError, .requestEnded)
        }
        XCTAssertNil(controller.state().lastAutomaticRevert)
    }

    /// The other fans are in the hands of the next check, not of the next scan.
    func testATripDuringAFullSpeedHoldTakesTheSlowerFanBackAtTheNextTick() throws {
        _ = try controller.setTarget(0, rpm: 3000)
        smc.afterHold = { [smc, time] _, checkSafety in
            smc.hottest = FanSafetyLimits.thermalFailsafeCelsius
            time.now += 2
            try checkSafety()
        }
        XCTAssertEqual(try controller.setTarget(1, rpm: 6241), 6241)
        smc.afterHold = nil
        controller.tick()
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertEqual(controller.lastRevert?.cause, .thermal)
    }
}

/// The lease stands still while the Mac sleeps, and everything that was read before is old.
final class HelperSleepTests: XCTestCase {
    private let smc = FakeHardware()
    private let time = FakeClock()
    private let awake = FakeClock()
    private lazy var controller = FanController(hardware: smc, clock: { self.time.now }, awakeClock: { self.awake.now })

    override func setUp() { controller.start() }

    private func pass(_ seconds: TimeInterval, asleep: Bool = false) {
        time.now += seconds
        if !asleep { awake.now += seconds }
    }

    func testASleepIsNotAClientThatWentQuiet() throws {
        _ = try controller.setTarget(0, rpm: 3000)
        pass(FanSafetyLimits.watchdogTimeout - 10)
        pass(36_000, asleep: true)
        controller.tick()
        XCTAssertEqual(controller.state().forcedTargets, [0: 3000])
        XCTAssertNil(controller.lastRevert)
    }

    func testAnAppThatDiedIsNoticedAcrossASleep() throws {
        _ = try controller.setTarget(0, rpm: 3000)
        pass(FanSafetyLimits.watchdogTimeout - 10)
        pass(36_000, asleep: true)
        pass(9)
        controller.tick()
        XCTAssertEqual(smc.targets, [0: 3000])
        pass(1)
        controller.tick()
        XCTAssertTrue(smc.targets.isEmpty)
        XCTAssertEqual(controller.lastRevert?.cause, .clientWentQuiet)
    }

    func testTheFirstThingAfterASleepIsAFreshLookAtTemperaturesAndFans() throws {
        for wake in [{ $0.tick() }, { _ = $0.state() }] as [(FanController) -> Void] {
            smc.hottest = 60
            pass(2)
            _ = controller.state()
            _ = try controller.setTarget(0, rpm: 3000)
            smc.hottest = FanSafetyLimits.thermalFailsafeCelsius
            pass(36_000, asleep: true)
            wake(controller)
            XCTAssertTrue(smc.targets.isEmpty)
            XCTAssertEqual(controller.lastRevert?.cause, .thermal)
        }
        smc.hottest = 60
        pass(2)
        _ = controller.state()
        _ = try controller.setTarget(0, rpm: 3000)
        smc.targets = [:]
        pass(36_000, asleep: true)
        controller.tick()
        XCTAssertEqual(controller.lastRevert?.cause, .hardware)
    }
}
