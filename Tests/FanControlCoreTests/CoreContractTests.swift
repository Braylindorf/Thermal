import XCTest
@testable import FanControlCore

final class CoreContractTests: XCTestCase {
    func testMonitorsWithoutASubsetReadAnswerWellKnownOnlyWithTheFullRead() {
        struct Plain: TemperatureMonitoring {
            func readTemperatures() -> [TemperatureReading] {
                [
                    TemperatureReading(id: "Tp01", name: "Core", group: .cpu, celsius: 50, isWellKnown: true),
                    TemperatureReading(id: "TZZZ", name: "TZZZ", group: .other, celsius: 60, isWellKnown: false),
                ]
            }
        }
        let monitor: any TemperatureMonitoring = Plain()
        XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: true), monitor.readTemperatures())
        XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: false), monitor.readTemperatures())
    }

    func testFloatIsLittleEndian() {
        // 1200.0 as IEEE float = 0x44960000, stored little-endian.
        let v = SMCValue(key: "F0Ac", dataType: "flt ", bytes: [0x00, 0x00, 0x96, 0x44])
        XCTAssertEqual(v.doubleValue, 1200)
    }

    func testFpe2AndSp78AreBigEndianFixedPoint() {
        XCTAssertEqual(SMCValue(key: "F0Mx", dataType: "fpe2", bytes: [0x5D, 0xC0]).doubleValue, 6000)
        XCTAssertEqual(SMCValue(key: "TC0P", dataType: "sp78", bytes: [0x2A, 0x80]).doubleValue, 42.5)
        XCTAssertEqual(SMCValue(key: "TC0P", dataType: "sp78", bytes: [0xFF, 0x00]).doubleValue, -1)
    }

    func testIntegers() {
        XCTAssertEqual(SMCValue(key: "FNum", dataType: "ui8 ", bytes: [2]).doubleValue, 2)
        XCTAssertEqual(SMCValue(key: "x", dataType: "ui16", bytes: [0x01, 0x02]).doubleValue, 258)
        XCTAssertEqual(SMCValue(key: "x", dataType: "ui32", bytes: [0, 0, 1, 0]).doubleValue, 256)
    }

    func testBadSizesUnknownTypesAndNonFiniteAreNil() {
        XCTAssertNil(SMCValue(key: "x", dataType: "flt ", bytes: [0, 0]).doubleValue)
        XCTAssertNil(SMCValue(key: "x", dataType: "ch8*", bytes: [1, 2, 3]).doubleValue)
        // NaN
        XCTAssertNil(SMCValue(key: "x", dataType: "flt ", bytes: [0x00, 0x00, 0xC0, 0x7F]).doubleValue)
        // +inf
        XCTAssertNil(SMCValue(key: "x", dataType: "flt ", bytes: [0x00, 0x00, 0x80, 0x7F]).doubleValue)
    }

    func testClampStaysInsideRatedRange() {
        let fan = FanReading(index: 0, name: "Fan", currentRPM: 2000, minRPM: 1200, maxRPM: 5779, targetRPM: nil, isForced: false)
        XCTAssertEqual(fan.clampedRPM(99_999), 5779)
        XCTAssertEqual(fan.clampedRPM(-5), 1200)
        XCTAssertEqual(fan.clampedRPM(3000.4), 3000)
        XCTAssertNil(fan.clampedRPM(.nan))
    }

    func testFanPhaseReadsOnlyTheMotorStatesSeenOnAppleSilicon() {
        func phase(_ value: UInt8, type: String = "ui8 ", size: Int = 1) -> FanPhase? {
            FanPhase(smcState: SMCValue(key: "F0St", dataType: type, bytes: Array(repeating: value, count: size)))
        }
        XCTAssertEqual(phase(1), .starting)
        XCTAssertEqual(phase(2), .stopping)
        XCTAssertEqual(phase(3), .stopped)
        XCTAssertEqual(phase(5), .running)
        for unknown: UInt8 in [0, 4, 6, 255] { XCTAssertNil(phase(unknown)) }
        XCTAssertNil(phase(2, type: "ui16", size: 2))
        XCTAssertNil(phase(2, type: "flt ", size: 4))
    }

    func testAFanReadingWithoutAPhaseStillDecodes() throws {
        let old = #"{"index":0,"name":"Fan","currentRPM":0,"minRPM":1200,"maxRPM":5779,"isForced":false}"#
        XCTAssertNil(try JSONDecoder().decode(FanReading.self, from: Data(old.utf8)).phase)
        let fan = FanReading(index: 0, name: "Fan", currentRPM: 0, minRPM: 1200, maxRPM: 5779,
                             targetRPM: nil, isForced: true, phase: .stopping)
        XCTAssertEqual(try JSONDecoder().decode(FanReading.self, from: JSONEncoder().encode(fan)), fan)
    }

    func testClampRefusesUnusableRanges() {
        func fan(_ lo: Double, _ hi: Double) -> FanReading {
            FanReading(index: 0, name: "Fan", currentRPM: 0, minRPM: lo, maxRPM: hi, targetRPM: nil, isForced: false)
        }
        XCTAssertNil(fan(0, 0).clampedRPM(1000))
        XCTAssertNil(fan(3000, 1200).clampedRPM(1000))
        XCTAssertNil(fan(1200, 50_000).clampedRPM(1000))
        XCTAssertNil(fan(.nan, 5000).clampedRPM(1000))
    }

    func testFractionalRatedBoundsClampToTheWholeRPMsInsideThem() {
        func fan(_ lo: Double, _ hi: Double) -> FanReading {
            FanReading(index: 0, name: "Fan", currentRPM: 0, minRPM: lo, maxRPM: hi, targetRPM: nil, isForced: false)
        }
        let fractional = fan(1199.4, 5999.75)
        XCTAssertEqual(fractional.ratedLowerRPM, 1200)
        XCTAssertEqual(fractional.ratedUpperRPM, 5999)
        XCTAssertEqual(fractional.clampedRPM(fractional.minRPM), 1200)
        XCTAssertEqual(fractional.clampedRPM(fractional.maxRPM), 5999)
        XCTAssertEqual(fractional.clampedRPM(1e300), 5999)

        let noWholeRPM = fan(1000.4, 1000.6)
        XCTAssertFalse(noWholeRPM.hasValidRange)
        XCTAssertNil(noWholeRPM.ratedLowerRPM)
        XCTAssertNil(noWholeRPM.clampedRPM(1000.5))
        XCTAssertNil(fan(1e30, 2e30).ratedUpperRPM)
    }

    /// The app and the helper read each other's state whatever their versions, so that an update
    /// can be offered instead of an error.
    func testHelperStateIsReadableAcrossVersions() throws {
        let released = #"{"helperVersion":"1.0.3","protocolVersion":1,"forcedTargets":{},"thermalFailsafeActive":false,"lastAutomaticRevertReason":"x","lastAutomaticRevertID":"A"}"#
        let decoded = try JSONDecoder().decode(HelperState.self, from: Data(released.utf8))
        XCTAssertEqual(decoded.helperVersion, "1.0.3")
        XCTAssertEqual(decoded.protocolVersion, 1)
        XCTAssertNil(decoded.lastAutomaticRevert)
        XCTAssertNil(decoded.automaticRecoveryPending)

        /// What version 1.0.3 of the app decodes.
        struct ReleasedState: Decodable {
            var helperVersion: String
            var protocolVersion: Int
            var forcedTargets: [Int: Int]
            var thermalFailsafeActive: Bool
            var hottestCelsius: Double?
            var lastAutomaticRevertReason: String?
        }
        var current = decoded
        current.protocolVersion = FanControlIdentifiers.helperProtocolVersion
        current.lastAutomaticRevert = AutomaticRevert(cause: .hardware, reason: "x")
        current.automaticRecoveryPending = true
        let data = try JSONEncoder().encode(current)
        XCTAssertEqual(try JSONDecoder().decode(HelperState.self, from: data), current)
        XCTAssertNotEqual(try JSONDecoder().decode(ReleasedState.self, from: data).protocolVersion, 1)
    }

    func testOnlyFullSpeedGetsPastARevertTheAppHasNotSeen() {
        for cause in [AutomaticRevert.Cause.thermal, .clientWentQuiet, .hardware] {
            let revert = AutomaticRevert(id: "new", cause: cause, reason: "x")
            XCTAssertFalse(revert.refuses(seenID: "new", atRatedMaximum: false))
            XCTAssertTrue(revert.refuses(seenID: "old", atRatedMaximum: false))
            XCTAssertTrue(revert.refuses(seenID: nil, atRatedMaximum: false))
            XCTAssertEqual(revert.refuses(seenID: "old", atRatedMaximum: true), cause != .thermal)
        }
    }

    func testHelperStateRoundTripsThroughJSON() throws {
        let state = HelperState(
            helperVersion: "1.0.0", protocolVersion: 1, forcedTargets: [0: 2400, 1: 5779],
            thermalFailsafeActive: true, hottestCelsius: 96.5,
            lastAutomaticRevert: AutomaticRevert(cause: .thermal, reason: "too hot"))
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(HelperState.self, from: data), state)
    }

    /// Settings shows `appVersion` when the app runs without its bundle; it must match the
    /// version the bundle itself carries.
    func testAppVersionMatchesInfoPlist() throws {
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Support/Info.plist")
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist))
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, FanControlIdentifiers.appVersion)
    }
}
