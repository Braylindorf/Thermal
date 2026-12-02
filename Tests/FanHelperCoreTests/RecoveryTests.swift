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

    func testOneFalseNotFoundNeverPassesForACompletedRecovery() throws {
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
        unlocked.failOnce(.read, "Ftst", (KERN_SUCCESS, 0x84))
        controller.disconnected()
        XCTAssertFalse(controller.canExit)
        controller.tick()
        XCTAssertTrue(controller.canExit)
        XCTAssertEqual(unlocked.values["Ftst"]?.bytes, [0])

        // Looking up, or reading, FNum at startup with a fan left manual by a crash.
        for command in [SimulatedSMC.Command.keyInfo, .read] {
            for answer in [(KERN_SUCCESS, UInt8(0x84)), (kIOReturnNotFound, 0)] {
                let leftover = SimulatedSMC(hasUnlock: false)
                leftover.values["F0Md"]?.bytes = [1]
                leftover.failOnce(command, "FNum", answer)
                controller = leftover.controller()
                controller.start()
                XCTAssertFalse(controller.canExit)
                controller.tick()
                XCTAssertTrue(controller.canExit)
                XCTAssertEqual(leftover.values["F0Md"]?.bytes, [0])
            }
        }
    }

    func testFanlessMacStillLetsTheHelperExit() {
        let smc = SimulatedSMC(hasUnlock: false)
        for key in ["FNum", "F0Md", "F0Mn", "F0Mx", "F0Tg"] { smc.values[key] = nil }
        let controller = smc.controller()
        controller.start()
        XCTAssertTrue(controller.canExit)
        XCTAssertTrue(smc.writes.isEmpty)
    }

    func testListedSensorWhoseLookupMissesOnceIsStillWatched() {
        let smc = SimulatedSMC(hasUnlock: false)
        smc.values["Tp02"]?.bytes = SimulatedSMC.float(110)
        smc.failOnce(.keyInfo, "Tp02", (KERN_SUCCESS, 0x84))
        let hardware = smc.connection().fanHardware()
        XCTAssertEqual(hardware.hottestTemperature()?.celsius, 60)
        XCTAssertEqual(hardware.hottestTemperature()?.celsius, 110)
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
        XCTAssertNil(controller.state().lastAutomaticRevertReason)
        XCTAssertNil(controller.state().lastAutomaticRevertID)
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

    var values: [String: (type: String, bytes: [UInt8])] = [:]
    var writes: [String] = []
    var now: TimeInterval = 0
    var failure: (Command, String) -> Answer? = { _, _ in nil }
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

    func failOnce(_ command: Command, _ key: String, _ answer: Answer) {
        var pending = true
        failure = { requested, name in
            guard pending, requested == command, name == key else { return nil }
            pending = false
            return answer
        }
    }

    func controller() -> FanController {
        FanController(hardware: connection().fanHardware(pause: { _ in }), clock: { self.now })
    }

    func connection() -> SMCConnection {
        SMCConnection { input, output, _ in
            guard let command = Command(rawValue: input[42]) else { return kIOReturnUnsupported }
            if command == .index {
                for (offset, byte) in self.table[Int(input[44])].utf8.reversed().enumerated() { output[offset] = byte }
                return KERN_SUCCESS
            }
            let key = String(decoding: input.prefix(4).reversed(), as: UTF8.self)
            if let answer = self.failure(command, key) {
                output[40] = answer.firmware
                return answer.status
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
                for (offset, byte) in bytes.enumerated() { output[48 + offset] = byte }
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
