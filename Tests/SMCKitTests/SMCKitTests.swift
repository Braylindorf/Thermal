import FanControlCore
import IOKit
@testable import SMCKit
import XCTest

final class SMCKitTests: XCTestCase {
    func testFloatAndFixedPointWireBytesRoundTrip() throws {
        let a = SMCValue(key: "F0Tg", dataType: "flt ", bytes: [0, 0, 0, 0])
        let b = SMCValue(key: "F1Tg", dataType: "fpe2", bytes: [0, 0])
        let float = try XCTUnwrap(SMCFanHardware.encode(1200, for: a))
        let fixed = try XCTUnwrap(SMCFanHardware.encode(1200, for: b))
        XCTAssertEqual(float, [0x00, 0x00, 0x96, 0x44])
        XCTAssertEqual(fixed, [0x12, 0xC0])
        XCTAssertEqual(SMCValue(key: a.key, dataType: a.dataType, bytes: float).doubleValue, 1200)
        XCTAssertEqual(SMCValue(key: b.key, dataType: b.dataType, bytes: fixed).doubleValue, 1200)
        XCTAssertNil(SMCFanHardware.encode(Int.max, for: b))
        XCTAssertNil(SMCFanHardware.encode(-1, for: a))
        XCTAssertNil(SMCFanHardware.encode(1200, for: byte("F0Tg", 0)))
    }

    func testEnumeratesFanFieldsAndNaming() throws {
        let smc = FakeSMC()
        let monitor = SMCFanMonitor(reader: smc)
        smc.values["FNum"] = byte("FNum", 0)
        XCTAssertEqual(try monitor.readFans(), [])
        smc.addFan(0, modeKey: "F0Md", mode: 3)
        XCTAssertEqual(try monitor.readFans(), [
            FanReading(index: 0, name: "Fan", currentRPM: 1800, minRPM: 1200,
                       maxRPM: 6000, targetRPM: 2000, isForced: false)
        ])
        smc.addFan(1, modeKey: "F1md", mode: 1)
        let pair = try monitor.readFans()
        XCTAssertEqual(pair.map(\.name), ["Left Fan", "Right Fan"])
        XCTAssertEqual(pair.map(\.isForced), [false, true])
        smc.addFan(2, modeKey: "F2Md", mode: 0)
        smc.values.removeValue(forKey: "F2Tg")
        let trio = try monitor.readFans()
        XCTAssertEqual(trio.map(\.name), ["Fan 1", "Fan 2", "Fan 3"])
        XCTAssertNil(trio[2].targetRPM)
        smc.values.removeValue(forKey: "F1Ac")
        XCTAssertThrowsError(try monitor.readFans())
    }

    func testMonitorCanSkipTargetReads() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 1)
        smc.addFan(1, modeKey: "F1Md", mode: 0)

        let fans = try SMCFanMonitor(reader: smc, readsTarget: false).readFans()
        XCTAssertEqual(fans.map(\.targetRPM), [nil, nil])
        XCTAssertEqual(fans.map(\.isForced), [true, false])
        XCTAssertFalse(smc.reads.contains("F0Tg"))
        XCTAssertFalse(smc.reads.contains("F1Tg"))

        XCTAssertEqual(try SMCFanMonitor(reader: smc).readFans().map(\.targetRPM), [2000, 2000])
        XCTAssertTrue(smc.reads.contains("F0Tg"))
        XCTAssertTrue(smc.reads.contains("F1Tg"))
    }

    func testFanMonitorReadsWhatTheMotorIsDoing() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 1)
        smc.addFan(1, modeKey: "F1Md", mode: 0)
        XCTAssertEqual(try SMCFanMonitor(reader: smc).readFans().map(\.phase), [nil, nil], "a Mac without F<n>St")
        smc.values["F0St"] = byte("F0St", 2)
        smc.values["F1St"] = byte("F1St", 4)
        XCTAssertEqual(try SMCFanMonitor(reader: smc, readsTarget: false).readFans().map(\.phase), [.stopping, nil])
    }

    func testMissingNonFanKeyInfoIsQueriedOnlyOnce() {
        for response in [(KERN_SUCCESS, UInt8(0x84)), (kIOReturnNotFound, 0)] {
            let smc = FakeSMC()
            let register = byte("ZZZZ", 0)
            let connection = smc.connection(for: register)
            smc.keyInfoResponse = response

            XCTAssertNil(connection.readValue(register.key))
            XCTAssertNil(connection.readValue(register.key))
            XCTAssertEqual(smc.commands, [9])
        }
    }

    func testMissingReadResponseDoesNotCacheAbsence() {
        for response in [(KERN_SUCCESS, UInt8(0x84)), (kIOReturnNotFound, 0)] {
            let smc = FakeSMC()
            let register = byte("F0Md", 0)
            let connection = smc.connection(for: register)
            smc.readResponse = response

            XCTAssertNil(connection.readValue(register.key))
            smc.readResponse = (KERN_SUCCESS, 0)
            XCTAssertEqual(connection.readValue(register.key), register)
            XCTAssertEqual(smc.commands, [9, 5, 5])
        }
    }

    func testTransientKeyInfoErrorDoesNotCacheAbsence() {
        let smc = FakeSMC()
        let register = byte("F0Md", 0)
        let connection = smc.connection(for: register)
        smc.keyInfoResponse = (kIOReturnNotReady, 0)

        XCTAssertNil(connection.readValue(register.key))
        smc.keyInfoResponse = (KERN_SUCCESS, 0)
        XCTAssertEqual(connection.readValue(register.key), register)
        XCTAssertEqual(smc.commands, [9, 9, 5])
    }

    func testFanMonitorRetriesRequiredMetadataAfterOneMiss() throws {
        for suffix in ["Ac", "Mn", "Mx"] {
            let smc = FakeSMC()
            smc.addFan(0, modeKey: "F0Md", mode: 1)
            let monitor = SMCFanMonitor(reader: smc.connection())
            let key = "F0" + suffix
            smc.missNextKeyInfo = key

            if suffix == "Ac" {
                XCTAssertThrowsError(try monitor.readFans(), key)
            } else {
                XCTAssertEqual(try monitor.readFans().map(\.hasValidRange), [false], key)
            }
            let fan = try XCTUnwrap(try monitor.readFans().first)
            XCTAssertEqual(fan.currentRPM, 1800, key)
            XCTAssertTrue(fan.hasValidRange, key)
        }
    }

    func testAFanWithoutItsRatedRangeDoesNotHideTheOthers() throws {
        for suffix in ["Mn", "Mx"] {
            let smc = FakeSMC()
            smc.addFan(0, modeKey: "F0Md", mode: 0)
            smc.addFan(1, modeKey: "F1Md", mode: 0)
            smc.values["FNum"] = byte("FNum", 2)
            smc.values["F1" + suffix] = nil
            let fans = try SMCFanMonitor(reader: smc.connection()).readFans()
            XCTAssertEqual(fans.map(\.currentRPM), [1800, 1800], suffix)
            XCTAssertEqual(fans.map(\.hasValidRange), [true, false], suffix)
            XCTAssertEqual([fans[1].minRPM, fans[1].maxRPM], [0, 0], suffix)
        }
    }

    func testFanMonitorConfirmsAnOptionalMetadataMissBeforeCachingIt() throws {
        for key in ["F0Md", "F0md", "f0md", "FS! ", "F0Tg", "F0ID"] {
            let smc = FakeSMC()
            smc.addFan(0, modeKey: key.hasSuffix("md") ? key : "F0Md", mode: 1)
            if key == "FS! " {
                smc.values.removeValue(forKey: "F0Md")
                smc.values[key] = byte(key, 1)
            }
            smc.values["F0ID"] = SMCValue(key: "F0ID", dataType: "ch8*", bytes: Array("Exhaust".utf8))
            let monitor = SMCFanMonitor(reader: smc.connection())
            smc.missNextKeyInfo = key

            let fan = try XCTUnwrap(try monitor.readFans().first)
            XCTAssertTrue(fan.isForced, key)
            XCTAssertEqual(fan.targetRPM, 2000, key)
            XCTAssertEqual(fan.name, "Exhaust", key)
        }
    }

    func testFanMonitorRetriesAnUnreadableFanNameValue() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 1)
        smc.values["F0ID"] = SMCValue(key: "F0ID", dataType: "ch8*", bytes: Array("Exhaust".utf8))
        smc.unreadableValues = ["F0ID"]
        let monitor = SMCFanMonitor(reader: smc.connection())

        XCTAssertEqual(try monitor.readFans().map(\.name), ["Fan"])
        smc.unreadableValues = []
        XCTAssertEqual(try monitor.readFans().map(\.name), ["Exhaust"])
        smc.unreadableValues = ["F0ID"]
        XCTAssertEqual(try monitor.readFans().map(\.name), ["Exhaust"])
    }

    func testFanMonitorLimitsHowOftenItChecksAbsentOptionalRegisters() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 1)
        smc.values.removeValue(forKey: "F0Md")
        smc.values.removeValue(forKey: "F0Tg")
        var now: TimeInterval = 0
        let monitor = SMCFanMonitor(reader: smc.connection(now: { now }))

        let first = try XCTUnwrap(try monitor.readFans().first)
        XCTAssertEqual(first.name, "Fan")
        XCTAssertFalse(first.isForced)
        XCTAssertNil(first.targetRPM)
        XCTAssertEqual(smc.commands.filter { $0 == 9 }.count, 18, "Four present keys and seven confirmed misses.")

        smc.commands.removeAll()
        now = 59
        XCTAssertEqual(try monitor.readFans(), [first])
        XCTAssertEqual(smc.commands, [5, 5, 5, 5], "A warm poll only reads FNum and the three required values.")

        smc.commands.removeAll()
        now = 60
        XCTAssertEqual(try monitor.readFans(), [first])
        XCTAssertEqual(smc.commands.filter { $0 == 9 }.count, 14, "Recheck the seven absent keys once the cache expires.")

        smc.values["F0ID"] = SMCValue(key: "F0ID", dataType: "ch8*", bytes: Array("Exhaust".utf8))
        smc.values["F0Md"] = byte("F0Md", 1)
        smc.values["F0Tg"] = float("F0Tg", 2000)
        now = 120
        let recovered = try XCTUnwrap(try monitor.readFans().first)
        XCTAssertEqual(recovered.name, "Exhaust")
        XCTAssertTrue(recovered.isForced)
        XCTAssertEqual(recovered.targetRPM, 2000)
    }

    func testLowercaseDirectControlAndNoUnlockWrite() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0md", mode: 0)
        let hardware = smc.hardware()
        try hardware.hold(0, rpm: 3250, checkSafety: { _ in })
        XCTAssertEqual(try hardware.manualTarget(0), 3250)
        XCTAssertTrue(try hardware.setAuto(0))
        XCTAssertFalse(try hardware.clearUnlock())
        XCTAssertNil(try hardware.manualTarget(0))
        XCTAssertEqual(smc.events, ["F0md=1", "F0Tg=3250", "F0md=0"])
    }

    func testUppercaseUnlockAndRelockSequence() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 3)
        smc.values["Ftst"] = byte("Ftst", 0)
        smc.beforeWrite = { [weak smc] key, bytes in
            if key == "F0Md", bytes == [1], smc?.values["Ftst"]?.bytes == [0] {
                throw SMCIOError.firmware(0x82)
            }
        }
        let hardware = smc.hardware()
        try hardware.hold(0, rpm: 4000, checkSafety: { _ in })
        XCTAssertTrue(try hardware.setAuto(0))
        XCTAssertTrue(try hardware.clearUnlock())
        XCTAssertFalse(try hardware.clearUnlock())
        XCTAssertEqual(smc.events, ["F0Md=1", "Ftst=1", "F0Md=1", "F0Tg=4000", "F0Md=0", "Ftst=0"])
        XCTAssertNil(try hardware.manualTarget(0))
    }

    func testMissingOrMalformedRegistersRefuseManualControl() {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 0)
        let hardware = smc.hardware()
        let mode = smc.values.removeValue(forKey: "F0Md")
        XCTAssertThrowsError(try hardware.hold(0, rpm: 3000, checkSafety: { _ in }))
        smc.values["F0Md"] = mode
        smc.values["F0Tg"] = byte("F0Tg", 0)
        XCTAssertThrowsError(try hardware.hold(0, rpm: 3000, checkSafety: { _ in }))
        smc.values["F0Tg"] = float("F0Tg", 2000)
        smc.beforeWrite = { _, _ in throw SMCIOError.firmware(0x82) }
        XCTAssertThrowsError(try hardware.hold(0, rpm: 3000, checkSafety: { _ in })) {
            XCTAssertTrue($0.localizedDescription.contains("no Ftst"))
        }
        XCTAssertEqual(smc.events, ["F0Md=1"])
    }

    func testRangeIsReadAgainBeforeWritingTarget() {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 0)
        smc.beforeWrite = { [weak smc] key, _ in
            if key == "F0Md" { smc?.values["F0Mx"] = float("F0Mx", 2000) }
        }
        XCTAssertThrowsError(try smc.hardware().hold(0, rpm: 6000, checkSafety: { _ in }))
        XCTAssertEqual(smc.events, ["F0Md=1"])
    }

    func testTargetSizeMismatchRequiresReadback() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 0)
        smc.beforeWrite = { [weak smc] key, bytes in
            if key == "F0Tg" {
                smc?.values[key] = SMCValue(key: key, dataType: "flt ", bytes: bytes)
                throw SMCIOError.firmware(0x87)
            }
        }
        let hardware = smc.hardware()
        try hardware.hold(0, rpm: 3250, checkSafety: { _ in })
        smc.beforeWrite = { key, _ in
            if key == "F0Tg" { throw SMCIOError.firmware(0x87) }
        }
        XCTAssertThrowsError(try hardware.hold(0, rpm: 3500, checkSafety: { _ in }))
    }

    func testTemperatureScanPrefiltersByTypeAndIgnoresImplausibleSentinels() {
        let smc = FakeSMC()
        smc.values = [
            "TC0P": float("TC0P", 65),
            "TG0P": SMCValue(key: "TG0P", dataType: "sp78", bytes: [96, 0]),
            "Tbad": byte("Tbad", 200),
            "Tnan": float("Tnan", .nan),
            "Tzer": float("Tzer", 0),
            "Tsen": float("Tsen", 128), // disconnected sentinel (> 125 C)
            "Pbad": float("Pbad", 200)
        ]
        let hardware = smc.hardware()
        let hottest = hardware.temperatureScan().hottest
        XCTAssertEqual(hottest?.celsius, 96)
        XCTAssertEqual(hottest?.key, "TG0P")
        XCTAssertEqual(smc.metadataReads.sorted(), ["TC0P", "TG0P", "Tbad", "Tnan", "Tsen", "Tzer"])
        XCTAssertEqual(smc.reads.sorted(), ["TC0P", "TG0P", "Tnan", "Tsen", "Tzer"])

        // A genuine overheat (105 C) still trips failsafe, whereas a bogus 500 C float is ignored.
        smc.reads.removeAll()
        smc.values.removeValue(forKey: "TG0P")
        smc.values["Tzer"] = float("Tzer", 500)
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 65)
        smc.values["Tzer"] = float("Tzer", 105)
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 105)
        XCTAssertEqual(smc.metadataReads.count, 6)

        // When only implausible readings remain, there is no reading and the failsafe engages.
        smc.values.removeValue(forKey: "TC0P")
        smc.values["Tzer"] = float("Tzer", -1)
        XCTAssertNil(hardware.temperatureScan().hottest)
    }

    func testAbsentModeCannotCompleteRecoveryForAHeldFan() throws {
        for mode: UInt8 in [0, 1] {
            let smc = FakeSMC()
            smc.addFan(0, modeKey: "F0Md", mode: mode)
            let hardware = smc.hardware()
            try hardware.hold(0, rpm: 3200, checkSafety: { _ in })
            smc.values["F0Md"] = nil
            XCTAssertThrowsError(try hardware.setAuto(0))
            smc.values["F0Md"] = byte("F0Md", 1)
            XCTAssertTrue(try hardware.setAuto(0))
        }
    }

    func testAbsentModeIsAcceptedOnlyOnLegacyHardware() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 1)
        smc.values["F0Md"] = nil
        let hardware = smc.hardware()
        XCTAssertThrowsError(try hardware.setAuto(0))
        smc.values["FS! "] = SMCValue(key: "FS! ", dataType: "ui16", bytes: [0, 0])
        XCTAssertFalse(try hardware.setAuto(0))
        smc.unreadableValues = ["FS! "]
        XCTAssertThrowsError(try hardware.setAuto(0))
        XCTAssertTrue(smc.events.isEmpty)
    }

    func testMissingFNumWithLiveSMCReturnsZeroFans() throws {
        let smc = FakeSMC()
        let monitor = SMCFanMonitor(reader: smc)
        // Dead SMC (neither FNum nor #KEY): throws hardwareUnavailable.
        XCTAssertThrowsError(try monitor.readFans())

        // Live fanless SMC (MacBook Air: #KEY present, FNum absent): returns [].
        smc.values["#KEY"] = SMCValue(key: "#KEY", dataType: "ui32", bytes: [0, 0, 1, 0])
        XCTAssertEqual(try monitor.readFans(), [])
        XCTAssertEqual(try smc.connection().fanHardware().count(), 0)
    }

    func testRegressionPrivilegedFanCountRequiresConfirmedMissingKey() {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 1)
        smc.values["#KEY"] = byte("#KEY", 5)
        let hardware = smc.connection().fanHardware()

        smc.unreadableValues = ["FNum"]
        XCTAssertThrowsError(try hardware.count()) {
            XCTAssertEqual($0 as? SMCIOError, .transport(kIOReturnNotReady))
        }
        smc.unreadableValues = []
        smc.unreadableFanCountFirmwareResult = 0x82
        XCTAssertThrowsError(try hardware.count()) {
            XCTAssertEqual($0 as? SMCIOError, .firmware(0x82))
        }
        smc.unreadableFanCountFirmwareResult = 0x84
        XCTAssertThrowsError(try hardware.count()) {
            XCTAssertEqual($0 as? SMCIOError, .firmware(0x84), "FNum metadata already confirmed the key exists.")
        }
        smc.unreadableFanCountFirmwareResult = 0
        XCTAssertEqual(try hardware.count(), 1)
    }

    func testAppFanCountRequiresConfirmedMissingKey() throws {
        let smc = FakeSMC()
        smc.values["#KEY"] = byte("#KEY", 5)
        let monitor = SMCFanMonitor(reader: smc.connection())
        XCTAssertEqual(try monitor.readFans(), [])
        smc.addFan(0, modeKey: "F0Md", mode: 1)
        smc.missNextKeyInfo = "FNum"
        XCTAssertEqual(try monitor.readFans().count, 1)

        smc.unreadableValues = ["FNum"]
        XCTAssertThrowsError(try monitor.readFans())
        smc.unreadableValues = []
        for result: UInt8 in [0x82, 0x84] {
            smc.unreadableFanCountFirmwareResult = result
            XCTAssertThrowsError(try monitor.readFans())
        }
        smc.unreadableFanCountFirmwareResult = 0
        XCTAssertEqual(try monitor.readFans().count, 1)
    }

    func testRegressionAutoRecoveryUsesOnlySingleDigitIndicesWithoutFanCount() {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 1)
        smc.addFan(9, modeKey: "F9Md", mode: 1)
        let hardware = smc.hardware()
        smc.unreadableValues = ["FNum"]
        XCTAssertThrowsError(try hardware.hold(9, rpm: 3200, checkSafety: { _ in }))
        XCTAssertTrue(try hardware.setAuto(9))

        smc.unreadableValues = []
        smc.values["FNum"] = byte("FNum", 0)
        XCTAssertThrowsError(try hardware.hold(0, rpm: 3200, checkSafety: { _ in }))
        XCTAssertTrue(try hardware.setAuto(0))

        smc.reads.removeAll()
        for index in [Int.min, -1, 10, Int.max] {
            XCTAssertThrowsError(try hardware.setAuto(index))
        }
        XCTAssertTrue(smc.reads.isEmpty)
        XCTAssertEqual(smc.events, ["F9Md=0", "F0Md=0"])
    }

    func testCorruptManualTargetThrowsInsteadOfTrapping() {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 1)
        let hardware = smc.hardware()
        for target: Float in [0x1p63, 1e30, -1e30] {
            smc.values["F0Tg"] = float("F0Tg", target)
            XCTAssertThrowsError(try hardware.manualTarget(0)) {
                guard case FanControlError.hardwareUnavailable = $0 else {
                    return XCTFail("Unexpected error: \($0)")
                }
            }
        }
    }

    func testRegressionFailsafeRetriesOnlyMissingKeyIndicesAndBacksOff() {
        let smc = FakeSMC()
        smc.values = [
            "#KEY": byte("#KEY", 4),
            "TC0P": float("TC0P", 65),
            "Txyz": float("Txyz", 104)
        ]
        smc.keyTable = ["#KEY", "TC0P", nil, nil]
        let connection = smc.connection()
        XCTAssertEqual(connection.allKeys(), ["#KEY", "TC0P"])
        smc.indexReads.removeAll()
        let hardware = connection.fanHardware()

        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 65)
        XCTAssertEqual(smc.indexReads, [0, 1, 2, 3])
        smc.keyTable[2] = "Txyz"
        smc.indexReads.removeAll()
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 104)
        XCTAssertEqual(smc.indexReads, [2, 3])
        XCTAssertEqual(hardware.temperatureScan().hottest?.key, "Txyz")

        smc.indexReads.removeAll()
        for _ in 0..<5 {
            XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 104)
        }
        XCTAssertTrue(smc.indexReads.isEmpty)
        for _ in 0..<14 {
            XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 104)
        }
        XCTAssertEqual(smc.indexReads, [3])
    }

    func testKeysAreListedAfterOneFalseNotFound() {
        for answer in [(KERN_SUCCESS, UInt8(0x84)), (kIOReturnNotFound, 0)] {
            let smc = FakeSMC()
            smc.values = ["#KEY": byte("#KEY", 2), "TC0P": float("TC0P", 65)]
            smc.keyTable = ["#KEY", "TC0P"]
            let connection = smc.connection()
            smc.keyInfoResponse = answer
            XCTAssertEqual(connection.allKeys(), [])
            smc.keyInfoResponse = (KERN_SUCCESS, 0)
            XCTAssertEqual(connection.allKeys(), ["#KEY", "TC0P"])
        }
    }

    func testKeyScanDistinguishesAnUnavailableCountFromFailedIndexReads() {
        let smc = FakeSMC()
        let connection = smc.connection()
        XCTAssertNil(connection.scanKeys())
        XCTAssertTrue(smc.indexReads.isEmpty)

        smc.values["#KEY"] = SMCValue(key: "#KEY", dataType: "ui32", bytes: [0, 0, 0x07, 0xD0])
        XCTAssertEqual(connection.scanKeys(), [])
        XCTAssertEqual(smc.indexReads, Array(0..<2000))
    }

    func testASensorIsReadableAfterOneFalseNotFound() {
        let smc = FakeSMC()
        smc.values = ["TC0P": float("TC0P", 65)]
        let connection = smc.connection()
        smc.keyInfoResponse = (KERN_SUCCESS, 0x84)
        XCTAssertNil(connection.readValue("TC0P"))
        smc.keyInfoResponse = (KERN_SUCCESS, 0)
        XCTAssertEqual(connection.readValue("TC0P")?.doubleValue, 65)
    }

    func testHardwareFanIDNamingAndFallback() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 0)
        smc.addFan(1, modeKey: "F1Md", mode: 0)
        smc.addFan(2, modeKey: "F2Md", mode: 0)
        // Fan descriptors carry 4 metadata bytes followed by 12 ASCII label bytes.
        let leftSide: [UInt8] = [0, 0, 0, 0] + Array("Left side   ".utf8)
        let pcie: [UInt8] = [0, 0, 0, 0] + Array("PCIe\0\0\0\0\0\0\0\0".utf8)
        smc.values["F0ID"] = SMCValue(key: "F0ID", dataType: "fds ", bytes: leftSide)
        smc.values["F1ID"] = SMCValue(key: "F1ID", dataType: "{fds", bytes: pcie)
        smc.values["F2ID"] = SMCValue(key: "F2ID", dataType: "ch8*", bytes: Array("Exhaust\0".utf8))

        let fans = try SMCFanMonitor(reader: smc).readFans()
        XCTAssertEqual(fans.map(\.name), ["Left Side", "PCIe", "Exhaust"])
    }

    func testFanIDDecodesFourByteHardwareType() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 0)
        let description: [UInt8] = [0, 1, 10, 0] + Array("Exhaust  \0\0\0".utf8)
        smc.values["F0ID"] = SMCValue(key: "F0ID", dataType: "{fds", bytes: description)
        let monitor = SMCFanMonitor(reader: smc.connection())

        XCTAssertEqual(try monitor.readFans().map(\.name), ["Exhaust"])
    }

    func testMode3SilentOverrideFallsBackToFtstUnlock() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 3)
        smc.values["Ftst"] = byte("Ftst", 0)
        // Simulate M3/M4/M5 thermalmonitord silently keeping F0Md at Mode 3 until Ftst=1.
        var silentRevertActive = true
        smc.beforeWrite = { [weak smc] key, bytes in
            if key == "Ftst", bytes == [1] {
                silentRevertActive = false
            }
            if key == "F0Md", bytes == [1], silentRevertActive {
                // Succeeds without throwing, but firmware keeps Mode 3.
                smc?.overrideNextWrite = [3]
            }
        }
        let hardware = smc.hardware()
        try hardware.hold(0, rpm: 3600, checkSafety: { _ in })
        XCTAssertEqual(try hardware.manualTarget(0), 3600)
        XCTAssertEqual(smc.events, ["F0Md=1", "Ftst=1", "F0Md=1", "F0Tg=3600"])
    }

    func testDirectManualModeWithoutFtstProceedsToTargetBeforeConfirming() throws {
        // Reproduces real M1 Pro firmware: no Ftst key, and F0Md does not reflect 1 on
        // readback until F0Tg is written.
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 0)
        smc.beforeWrite = { [weak smc] key, _ in
            if key == "F0Md" {
                smc?.overrideNextWrite = [0]
            } else if key == "F0Tg" {
                smc?.values["F0Md"] = byte("F0Md", 1)
            }
        }
        let hardware = smc.hardware()
        try hardware.hold(0, rpm: 2400, checkSafety: { _ in })
        XCTAssertEqual(try hardware.manualTarget(0), 2400)
        XCTAssertEqual(smc.events, ["F0Md=1", "F0Tg=2400"])
    }

    func testFractionalTargetReadbackWithinOneRPMIsAccepted() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 0)
        smc.beforeWrite = { [weak smc] key, _ in
            if key == "F0Tg" {
                let quantized: Float = 3250.4
                smc?.overrideNextWrite = (0..<4).map { UInt8(truncatingIfNeeded: quantized.bitPattern >> (8 * $0)) }
            }
        }
        let hardware = smc.hardware()
        try hardware.hold(0, rpm: 3250, checkSafety: { _ in })
        XCTAssertEqual(try hardware.manualTarget(0), 3250)
    }

    func testMonitorSkipsLegacyMaskWhenModePresentAndCachesFanID() throws {
        let smc = FakeSMC()
        smc.addFan(0, modeKey: "F0Md", mode: 0)
        smc.values["F0ID"] = SMCValue(key: "F0ID", dataType: "ch8*", bytes: Array("Blower\0".utf8))
        let monitor = SMCFanMonitor(reader: smc, readsTarget: false)

        _ = try monitor.readFans()
        _ = try monitor.readFans()
        _ = try monitor.readFans()

        XCTAssertFalse(smc.reads.contains("FS! "), "FS! should not be read when F0Md exists")
        XCTAssertEqual(smc.reads.filter { $0 == "F0ID" }.count, 1, "F0ID should be cached after first read")
    }

    func testDormantSentinelTemperatureKeysMoveOffHotScanAndRecheck() {
        let smc = FakeSMC()
        smc.values = [
            "TC0P": float("TC0P", 65),
            "Tzer": float("Tzer", 0),
            "Tsen": float("Tsen", 128),
        ]
        let hardware = smc.hardware()

        // First 3 scans classify Tzer and Tsen as dormant.
        for _ in 0..<3 {
            XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 65)
        }
        smc.reads.removeAll()

        // Scan 4 only polls live sensor TC0P, skipping dormant Tzer and Tsen.
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 65)
        XCTAssertEqual(smc.reads, ["TC0P"])

        // If Tzer wakes up later, the periodic recheck (scan 15) picks it up and promotes it back.
        smc.values["Tzer"] = float("Tzer", 92)
        for _ in 5..<15 {
            XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 65)
        }
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 92)
        smc.reads.removeAll()
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 92)
        XCTAssertTrue(smc.reads.contains("Tzer"), "woken sensor returns to hot scan")
    }

    func testDormantSensorIsReadWhenAskedForAndWakesWhenItAnswers() {
        let smc = FakeSMC()
        smc.values = ["TC0P": float("TC0P", 65), "TG0P": float("TG0P", 104), "Tsen": float("Tsen", 128)]
        smc.unreadableValues = ["TG0P"]
        let hardware = smc.hardware()
        for _ in 0..<3 { _ = hardware.temperatureScan() }
        smc.reads.removeAll()

        XCTAssertEqual(hardware.temperatureScan(including: ["TG0P"]).readings, ["TC0P": 65])
        XCTAssertEqual(smc.reads.sorted(), ["TC0P", "TG0P"])
        XCTAssertEqual(hardware.temperatureScan().readings, ["TC0P": 65])
        XCTAssertEqual(smc.reads.sorted(), ["TC0P", "TC0P", "TG0P"])
        smc.unreadableValues = []
        XCTAssertEqual(hardware.temperatureScan(including: ["TG0P"]).hottest?.celsius, 104)
        XCTAssertEqual(hardware.temperatureScan().readings, ["TC0P": 65, "TG0P": 104])
    }

    func testOutageLeavesSensorsOnEveryScanAndDormantOnesDormant() {
        let smc = FakeSMC()
        smc.values = ["TC0P": float("TC0P", 65), "TG0P": float("TG0P", 104), "Tsen": float("Tsen", 128)]
        let hardware = smc.hardware()
        for _ in 0..<3 { _ = hardware.temperatureScan() }
        smc.unreadableValues = ["TC0P", "TG0P"]
        for _ in 0..<5 { XCTAssertNil(hardware.temperatureScan().hottest) }
        smc.unreadableValues = ["TG0P"]
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 65)
        smc.unreadableValues = []
        smc.reads.removeAll()
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 104)
        XCTAssertEqual(smc.reads.sorted(), ["TC0P", "TG0P"])
    }

    func testTemperatureScanRetriesUnreadableMetadataAndValues() {
        let smc = FakeSMC()
        smc.values = ["TC0P": float("TC0P", 65), "TG0P": float("TG0P", 95)]
        smc.unreadableMetadata = ["TG0P"]
        smc.unreadableValues = ["TC0P"]
        let hardware = smc.hardware()

        XCTAssertNil(hardware.temperatureScan().hottest)
        smc.unreadableValues.removeAll()
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 65)
        smc.unreadableMetadata.removeAll()
        XCTAssertEqual(hardware.temperatureScan().hottest?.celsius, 95)
        XCTAssertEqual(smc.metadataReads.sorted(), ["TC0P", "TG0P", "TG0P", "TG0P"])
    }
}

private func byte(_ key: String, _ value: UInt8) -> SMCValue {
    SMCValue(key: key, dataType: "ui8 ", bytes: [value])
}

private func float(_ key: String, _ value: Float) -> SMCValue {
    SMCValue(key: key, dataType: "flt ",
             bytes: (0..<4).map { UInt8(truncatingIfNeeded: value.bitPattern >> (8 * $0)) })
}

private final class FakeSMC: SMCReading, @unchecked Sendable {
    var values: [String: SMCValue] = [:]
    var events: [String] = []
    var reads: [String] = []
    var metadataReads: [String] = []
    var unreadableValues: Set<String> = []
    var unreadableMetadata: Set<String> = []
    var commands: [UInt8] = []
    var keyTable: [String?] = []
    var indexReads: [Int] = []
    var unreadableFanCountFirmwareResult: UInt8 = 0
    var missNextKeyInfo: String?
    var keyInfoResponse: (status: kern_return_t, firmware: UInt8) = (KERN_SUCCESS, 0)
    var readResponse: (status: kern_return_t, firmware: UInt8) = (KERN_SUCCESS, 0)
    var beforeWrite: ((String, [UInt8]) throws -> Void)?
    var overrideNextWrite: [UInt8]?

    func readValue(_ key: String) -> SMCValue? {
        reads.append(key)
        return unreadableValues.contains(key) ? nil : values[key]
    }

    func keyDataType(_ key: String) throws -> String? {
        metadataReads.append(key)
        if unreadableMetadata.contains(key) { throw SMCIOError.shortResponse }
        return values[key]?.dataType
    }

    func allKeys() -> [String] { Array(values.keys) }

    func connection(for fixedRegister: SMCValue? = nil, now: @escaping () -> TimeInterval = { 0 }) -> SMCConnection {
        SMCConnection(now: now) { input, output, _ in
            let command = input[42]
            self.commands.append(command)
            if command == 8 {
                let index = (0..<4).reduce(0) { $0 | (Int(input[44 + $1]) << (8 * $1)) }
                self.indexReads.append(index)
                guard self.keyTable.indices.contains(index), let key = self.keyTable[index] else {
                    return kIOReturnNotReady
                }
                for (offset, byte) in key.utf8.reversed().enumerated() { output[offset] = byte }
                return KERN_SUCCESS
            }
            let key = String(decoding: input.prefix(4).reversed(), as: UTF8.self)
            guard let register = fixedRegister ?? self.values[key] else {
                output[40] = 0x84
                return KERN_SUCCESS
            }
            switch command {
            case 9: // keyInfo
                if key == self.missNextKeyInfo {
                    self.missNextKeyInfo = nil
                    output[40] = 0x84
                    return KERN_SUCCESS
                }
                output[28] = UInt8(register.bytes.count)
                for (index, byte) in register.dataType.utf8.reversed().enumerated() {
                    output[32 + index] = byte
                }
                output[40] = self.keyInfoResponse.firmware
                return self.keyInfoResponse.status
            case 5: // read
                if self.unreadableValues.contains(key) { return kIOReturnNotReady }
                for (index, byte) in register.bytes.enumerated() {
                    output[48 + index] = byte
                }
                output[40] = key == "FNum" ? self.unreadableFanCountFirmwareResult : self.readResponse.firmware
                return self.readResponse.status
            default:
                XCTFail("Unexpected SMC command: \(command)")
                return kIOReturnUnsupported
            }
        }
    }

    func addFan(_ index: Int, modeKey: String, mode: UInt8) {
        let prefix = "F\(index)"
        values["FNum"] = byte("FNum", UInt8(index + 1))
        values[prefix + "Ac"] = float(prefix + "Ac", 1800)
        values[prefix + "Mn"] = float(prefix + "Mn", 1200)
        values[prefix + "Mx"] = float(prefix + "Mx", 6000)
        values[prefix + "Tg"] = float(prefix + "Tg", 2000)
        values[modeKey] = byte(modeKey, mode)
    }

    func hardware() -> SMCFanHardware {
        SMCFanHardware(enumerateKeys: { _ in (self.allKeys(), []) },
                       keyDataType: keyDataType, readRegister: readValue, writeRegister: { original, bytes in
            let value = SMCValue(key: original.key, dataType: original.dataType, bytes: bytes)
            self.events.append("\(original.key)=\(Int(value.doubleValue!))")
            try self.beforeWrite?(original.key, bytes)
            let storedBytes = self.overrideNextWrite ?? bytes
            self.overrideNextWrite = nil
            self.values[original.key] = SMCValue(key: original.key, dataType: original.dataType, bytes: storedBytes)
        }, pause: { _ in })
    }
}
