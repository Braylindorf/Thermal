import FanControlCore
@testable import FanHelperCore
@testable import SMCKit
import XCTest

final class ChangingFanRangeTests: XCTestCase {
    func testRisingMaximumDuringManualEntryStopsAHotHoldBeforeWritingTheTarget() {
        let (controller, smc) = fixture(celsius: 104)
        smc.changeMaximumOn = "F0Md"

        XCTAssertThrowsError(try controller.setTarget(0, rpm: 5779, lastSeenRevertID: nil)) {
            guard case FanControlError.rejected = $0 else {
                return XCTFail("The app would send full speed again at once after \($0)")
            }
        }
        XCTAssertEqual(controller.lastRevert?.cause, .thermal)
        XCTAssertEqual(controller.lastRevert?.duringTargetWrite, true)
        XCTAssertEqual(smc.writes, ["F0Md", "F0Md"])
        XCTAssertEqual(smc.mode, 0)
    }

    func testRisingMaximumDuringManualEntryAllowsACoolHold() throws {
        let (controller, smc) = fixture(celsius: 65)
        smc.changeMaximumOn = "F0Md"

        XCTAssertEqual(try controller.setTarget(0, rpm: 5779, lastSeenRevertID: nil), 5779)
        XCTAssertEqual(smc.target, 5779)
        XCTAssertEqual(smc.mode, 1)
    }

    func testRisingMaximumInvalidatesTheExemptionFromAcknowledgingAThermalRevert() throws {
        let (controller, smc) = fixture(celsius: 65)
        _ = try controller.setTarget(0, rpm: 3000, lastSeenRevertID: nil)
        smc.celsius = 104
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3000, lastSeenRevertID: nil))
        let revert = try XCTUnwrap(controller.lastRevert)
        XCTAssertEqual(revert.cause, .thermal)

        smc.celsius = 65
        smc.writes.removeAll()
        smc.changeMaximumOn = "F0Md"
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 5779, lastSeenRevertID: nil)) {
            XCTAssertEqual($0 as? FanControlError, .revertNotSeen(revert))
        }
        XCTAssertEqual(smc.writes, ["F0Md", "F0Md"])
        XCTAssertEqual(smc.mode, 0)
    }

    func testRisingMaximumDuringTargetWriteStopsAHotHold() {
        let (controller, smc) = fixture(celsius: 104)
        smc.changeMaximumOn = "F0Tg"
        smc.missMaximumAfterWritingTarget = true

        XCTAssertThrowsError(try controller.setTarget(0, rpm: 5779, lastSeenRevertID: nil)) {
            guard case FanControlError.rejected = $0 else {
                return XCTFail("The app would send full speed again at once after \($0)")
            }
        }
        XCTAssertEqual(controller.lastRevert?.cause, .thermal)
        XCTAssertEqual(smc.mode, 0)
    }

    func testAMaximumThatFallsDuringTheTargetWriteEndsTheHold() {
        let (controller, smc) = fixture(celsius: 65)
        smc.changeMaximumOn = "F0Tg"
        smc.changedMaximum = 5500

        XCTAssertThrowsError(try controller.setTarget(0, rpm: 5779, lastSeenRevertID: nil))
        XCTAssertEqual(smc.mode, 0)
        XCTAssertEqual(controller.state().forcedTargets, [:])
        XCTAssertEqual(controller.lastRevert?.cause, .hardware)
    }

    func testOneUnreadableRangeAfterWritingDoesNotOverrideFullSpeed() throws {
        let (controller, smc) = fixture(celsius: 104)
        smc.missMaximumAfterWritingTarget = true

        XCTAssertEqual(try controller.setTarget(0, rpm: 5779, lastSeenRevertID: nil), 5779)
        XCTAssertEqual(smc.target, 5779)
        XCTAssertEqual(smc.mode, 1)
        XCTAssertEqual(smc.remainingMaximumMisses, 0)
    }

    private func fixture(celsius: Float) -> (FanController, Registers) {
        let smc = Registers(celsius: celsius)
        let hardware = SMCFanHardware(enumerateKeys: { _ in (["Tp01"], []) },
                                      keyDataType: { _ in "flt " },
                                      readRegister: smc.read, writeRegister: smc.write, pause: { _ in })
        let controller = FanController(hardware: hardware, clock: { 0 })
        controller.start()
        return (controller, smc)
    }

    private final class Registers {
        var celsius: Float
        var mode: UInt8 = 0
        var target: Double = 1200
        var maximum: Float = 5779
        var changeMaximumOn: String?
        var changedMaximum: Float = 6200
        var missMaximumAfterWritingTarget = false
        var remainingMaximumMisses = 0
        var writes: [String] = []

        init(celsius: Float) { self.celsius = celsius }

        func read(_ key: String) -> SMCValue? {
            switch key {
            case "FNum": return SMCValue(key: key, dataType: "ui8 ", bytes: [1])
            case "F0Md": return SMCValue(key: key, dataType: "ui8 ", bytes: [mode])
            case "F0Mn": return float(key, 1200)
            case "F0Mx":
                if remainingMaximumMisses > 0 {
                    remainingMaximumMisses -= 1
                    return nil
                }
                return float(key, maximum)
            case "F0Tg": return float(key, Float(target))
            case "Tp01": return float(key, celsius)
            default: return nil
            }
        }

        func write(_ register: SMCValue, _ bytes: [UInt8]) {
            writes.append(register.key)
            if register.key == changeMaximumOn { maximum = changedMaximum }
            if register.key == "F0Md" { mode = bytes[0] }
            if register.key == "F0Tg" {
                target = SMCValue(key: register.key, dataType: register.dataType, bytes: bytes).doubleValue!
                if missMaximumAfterWritingTarget { remainingMaximumMisses = 1 }
            }
        }

        private func float(_ key: String, _ value: Float) -> SMCValue {
            let bytes = withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) }
            return SMCValue(key: key, dataType: "flt ", bytes: bytes)
        }
    }
}
