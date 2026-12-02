import FanControlCore
import Foundation
import XCTest
@testable import TemperatureKit

// MARK: - Fake SMC Reader

private final class FakeSMCReader: SMCReading, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String]
    private var values: [String: SMCValue]
    private var _allKeysCallCount = 0
    private var _readCounts: [String: Int] = [:]

    init(keys: [String] = [], values: [String: SMCValue] = [:]) {
        self.keys = keys
        self.values = values
    }

    var allKeysCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _allKeysCallCount
    }

    func readCount(for key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return _readCounts[key, default: 0]
    }

    func setValue(_ value: SMCValue?, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        values[key] = value
    }

    func setKeys(_ newKeys: [String]) {
        lock.lock()
        defer { lock.unlock() }
        keys = newKeys
    }

    func allKeys() -> [String] { scanKeys() ?? [] }

    func scanKeys() -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        _allKeysCallCount += 1
        if keys.isEmpty && values["#KEY"] == nil { return nil }
        return keys
    }

    func readValue(_ key: String) -> SMCValue? {
        lock.lock()
        defer { lock.unlock() }
        _readCounts[key, default: 0] += 1
        return values[key]
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 1_000

    @Sendable func read() -> TimeInterval { lock.withLock { seconds } }
    func advance(_ interval: TimeInterval) { lock.withLock { seconds += interval } }
}

private func fltValue(_ key: String, _ celsius: Float) -> SMCValue {
    let bits = celsius.bitPattern
    let bytes: [UInt8] = [
        UInt8(bits & 0xFF),
        UInt8((bits >> 8) & 0xFF),
        UInt8((bits >> 16) & 0xFF),
        UInt8((bits >> 24) & 0xFF),
    ]
    return SMCValue(key: key, dataType: "flt ", bytes: bytes)
}

private func sp78Value(_ key: String, _ celsius: Double) -> SMCValue {
    let scaled = Int16((celsius * 256.0).rounded())
    let raw = UInt16(bitPattern: scaled)
    return SMCValue(key: key, dataType: "sp78", bytes: [UInt8(raw >> 8), UInt8(raw & 0xFF)])
}

// MARK: - Tests

final class TemperatureKitTests: XCTestCase {

    // MARK: Platform Detection

    func testPlatformDetectionFromBrandStrings() {
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M1", isARM64: true), .m1)
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M1 Pro", isARM64: true), .m1Pro)
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M1 Max", isARM64: true), .m1Max)
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M1 Ultra", isARM64: true), .m1Ultra)
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M2 Pro", isARM64: true), .m2Pro)
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M3 Max", isARM64: true), .m3Max)
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M4", isARM64: true), .m4)
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M4 Pro", isARM64: true), .m4Pro)
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M5 Max", isARM64: true), .m5Max)
        XCTAssertEqual(
            HardwarePlatform.detect(brandString: "Intel(R) Core(TM) i9-9980HK CPU @ 2.40GHz", isARM64: false),
            .intel
        )
        XCTAssertEqual(HardwarePlatform.detect(brandString: "Apple M9 Future", isARM64: true), .unknownAppleSilicon)
    }

    // MARK: Discovery Filter

    func testDiscoveryFiltersNonTemperatureKeysTypesAndImplausibleValues() {
        let reader = FakeSMCReader(
            keys: [
                "F0Ac", // fan key (non-T)
                "V000", // voltage key (non-T)
                "T1",   // wrong length
                "Tp01", // valid flt
                "TC0P", // valid sp78
                "TG0B", // unsupported type (ioft)
                "TC0L", // non-temperature numeric type (ui16 filter coeff)
                "TFLG", // flag type
                "TH1a", // 0.0 C (dead)
                "TNEG", // negative
                "THOT", // absurdly high (> 125 C)
                "TNAN", // NaN
                "TINF", // +Infinity
                "TMIS", // unreadable (nil)
                "Tp01", // duplicate key
            ],
            values: [
                "F0Ac": fltValue("F0Ac", 45.0),
                "V000": fltValue("V000", 12.0),
                "T1": fltValue("T1", 40.0),
                "Tp01": fltValue("Tp01", 55.5),
                "TC0P": sp78Value("TC0P", 48.25),
                "TG0B": SMCValue(key: "TG0B", dataType: "ioft", bytes: [0, 0, 0x23, 0, 0, 0, 0, 0]),
                "TC0L": SMCValue(key: "TC0L", dataType: "ui16", bytes: [0x00, 0x28]),
                "TFLG": SMCValue(key: "TFLG", dataType: "flag", bytes: [1]),
                "TH1a": fltValue("TH1a", 0.0),
                "TNEG": fltValue("TNEG", -12.5),
                "THOT": fltValue("THOT", 129.0),
                "TNAN": fltValue("TNAN", .nan),
                "TINF": fltValue("TINF", .infinity),
            ]
        )

        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro)
        let readings = monitor.readTemperatures()

        XCTAssertEqual(readings.map(\.id), ["Tp01", "TC0P"])
        XCTAssertEqual(readings[0].name, "Performance Core 1")
        XCTAssertEqual(readings[0].group, .cpu)
        XCTAssertTrue(readings[0].isWellKnown)
        XCTAssertEqual(readings[0].celsius, 55.5, accuracy: 0.01)

        // TC0P is unknown on M1 Pro -> neutral name containing key, group .other, isWellKnown = false
        XCTAssertEqual(readings[1].name, "Sensor (TC0P)")
        XCTAssertEqual(readings[1].group, .other)
        XCTAssertFalse(readings[1].isWellKnown)
        XCTAssertEqual(readings[1].celsius, 48.25, accuracy: 0.01)

        // Non-T keys should never even be read from SMC.
        XCTAssertEqual(reader.readCount(for: "F0Ac"), 0)
        XCTAssertEqual(reader.readCount(for: "V000"), 0)
    }

    // MARK: Platform-Specific Naming & Disambiguation

    func testPlatformDisambiguatesSharedKeys() {
        let sharedKeys = ["Tp09", "Tp0P", "Te05", "Te0S", "Tg0L", "Tg0j", "Tg0G", "Tg1U", "TB0T", "TH0x", "Ts0P"]
        var values: [String: SMCValue] = [:]
        for key in sharedKeys {
            values[key] = fltValue(key, 42.0)
        }

        // M1 Pro
        let m1Map = Dictionary(
            uniqueKeysWithValues: SMCTemperatureMonitor(
                reader: FakeSMCReader(keys: sharedKeys, values: values),
                platform: .m1Pro
            ).readTemperatures().map { ($0.id, $0) }
        )
        XCTAssertEqual(m1Map["Tp09"]?.name, "Efficiency Core 1")
        XCTAssertEqual(m1Map["Tp09"]?.group, .cpu)
        XCTAssertEqual(m1Map["Tp0P"]?.name, "Performance Core 6")
        XCTAssertEqual(m1Map["Tp0P"]?.group, .cpu)
        XCTAssertEqual(m1Map["Tg0L"]?.name, "GPU 3")
        XCTAssertEqual(m1Map["TB0T"]?.name, "Battery")
        XCTAssertEqual(m1Map["TB0T"]?.group, .battery)
        XCTAssertEqual(m1Map["TH0x"]?.name, "SSD")
        XCTAssertEqual(m1Map["TH0x"]?.group, .storage)
        XCTAssertEqual(m1Map["Ts0P"]?.name, "Palm Rest Left")
        XCTAssertEqual(m1Map["Ts0P"]?.isWellKnown, true)

        // M2: Tp09 is Performance Core 3, Tg0j is GPU 2
        let m2Map = Dictionary(
            uniqueKeysWithValues: SMCTemperatureMonitor(
                reader: FakeSMCReader(keys: sharedKeys, values: values),
                platform: .m2Pro
            ).readTemperatures().map { ($0.id, $0) }
        )
        XCTAssertEqual(m2Map["Tp09"]?.name, "Performance Core 3")
        XCTAssertEqual(m2Map["Tg0j"]?.name, "GPU 2")
        XCTAssertEqual(m2Map["Tp0P"]?.isWellKnown, false)

        // M3: Te05 = E-Core 1, Te0S = E-Core 4
        let m3Map = Dictionary(
            uniqueKeysWithValues: SMCTemperatureMonitor(
                reader: FakeSMCReader(keys: sharedKeys, values: values),
                platform: .m3Max
            ).readTemperatures().map { ($0.id, $0) }
        )
        XCTAssertEqual(m3Map["Te05"]?.name, "Efficiency Core 1")
        XCTAssertEqual(m3Map["Te0S"]?.name, "Efficiency Core 4")

        // M4 base vs M4 Pro: Te0S = E-Core 2, Tg0L = GPU 4, Tg0j = GPU 7, Tg0G vs Tg1U = GPU 1
        let m4BaseMap = Dictionary(
            uniqueKeysWithValues: SMCTemperatureMonitor(
                reader: FakeSMCReader(keys: sharedKeys, values: values),
                platform: .m4
            ).readTemperatures().map { ($0.id, $0) }
        )
        XCTAssertEqual(m4BaseMap["Te0S"]?.name, "Efficiency Core 2")
        XCTAssertEqual(m4BaseMap["Tg0L"]?.name, "GPU 4")
        XCTAssertEqual(m4BaseMap["Tg0j"]?.name, "GPU 7")
        XCTAssertEqual(m4BaseMap["Tg0G"]?.name, "GPU 1")
        XCTAssertEqual(m4BaseMap["Tg1U"]?.isWellKnown, false)

        let m4ProMap = Dictionary(
            uniqueKeysWithValues: SMCTemperatureMonitor(
                reader: FakeSMCReader(keys: sharedKeys, values: values),
                platform: .m4Pro
            ).readTemperatures().map { ($0.id, $0) }
        )
        XCTAssertEqual(m4ProMap["Tg1U"]?.name, "GPU 1")
        XCTAssertEqual(m4ProMap["Tg0G"]?.isWellKnown, false)

        // Intel: Tp0P is Powerboard (.power), NOT a CPU core!
        let intelKeys = ["Tp0P", "TC0D", "TC0C", "TC1C", "TG0D", "TM0P", "TH0A", "TB0T", "TA0P", "Ts0P"]
        var intelValues: [String: SMCValue] = [:]
        for key in intelKeys {
            intelValues[key] = sp78Value(key, 44.5)
        }
        let intelMap = Dictionary(
            uniqueKeysWithValues: SMCTemperatureMonitor(
                reader: FakeSMCReader(keys: intelKeys, values: intelValues),
                platform: .intel
            ).readTemperatures().map { ($0.id, $0) }
        )
        XCTAssertEqual(intelMap["Tp0P"]?.name, "Powerboard")
        XCTAssertEqual(intelMap["Tp0P"]?.group, .power)
        XCTAssertEqual(intelMap["TC0D"]?.name, "CPU Diode")
        XCTAssertEqual(intelMap["TC0C"]?.name, "CPU Core 1")
        XCTAssertEqual(intelMap["TC1C"]?.name, "CPU Core 2")
        XCTAssertEqual(intelMap["TG0D"]?.group, .gpu)
        XCTAssertEqual(intelMap["TM0P"]?.group, .memory)
        XCTAssertEqual(intelMap["TH0A"]?.group, .storage)
        XCTAssertEqual(intelMap["TB0T"]?.group, .battery)
        XCTAssertEqual(intelMap["TA0P"]?.group, .airflow)
        XCTAssertEqual(intelMap["Ts0P"]?.name, "Palm Rest Left")
    }

    // MARK: Stable Ordering (Group Order + Natural Name Sort)

    func testOrderingMatchesSensorGroupAllCasesAndNaturalNameSort() {
        // Deliberately scrambled key order including multi-digit natural sort (Core 10 vs Core 2).
        let keys = [
            "TZZZ", // .other (unknown)
            "Ts0P", // .other (Palm Rest Left)
            "TaRF", // .airflow (Airflow Right)
            "TaLP", // .airflow (Airflow Left)
            "TPSP", // .power (Power Supply)
            "TB0T", // .battery (Battery)
            "TH0x", // .storage (SSD)
            "Tm06", // .memory (Memory 2)
            "Tm02", // .memory (Memory 1)
            "Tg0D", // .gpu (GPU 2)
            "Tg05", // .gpu (GPU 1)
            "Tp25", // .cpu (Performance Core 10 on M1 Ultra)
            "Tp05", // .cpu (Performance Core 2)
            "Tp01", // .cpu (Performance Core 1)
            "Tp09", // .cpu (Efficiency Core 1)
        ]
        var values: [String: SMCValue] = [:]
        for key in keys {
            values[key] = fltValue(key, 50.0)
        }

        let monitor = SMCTemperatureMonitor(
            reader: FakeSMCReader(keys: keys, values: values),
            platform: .m1Ultra
        )

        let first = monitor.readTemperatures()
        let second = monitor.readTemperatures()

        let expectedIDs = [
            // .cpu (natural sorted: Efficiency Core 1, Performance Core 1, 2, 10)
            "Tp09", "Tp01", "Tp05", "Tp25",
            // .gpu
            "Tg05", "Tg0D",
            // .memory
            "Tm02", "Tm06",
            // .storage
            "TH0x",
            // .battery
            "TB0T",
            // .power
            "TPSP",
            // .airflow
            "TaLP", "TaRF",
            // .other
            "Ts0P", "TZZZ",
        ]

        XCTAssertEqual(first.map(\.id), expectedIDs)
        XCTAssertEqual(second.map(\.id), expectedIDs)

        // Verify groups are monotonically non-decreasing according to SensorGroup.allCases.
        let groupIndex = Dictionary(uniqueKeysWithValues: SensorGroup.allCases.enumerated().map { ($1, $0) })
        let ranks = first.map { groupIndex[$0.group]! }
        XCTAssertEqual(ranks, ranks.sorted())
    }

    // MARK: Caching & On-Demand Rediscovery

    func testAllKeysCalledOnceAndCachedUntilRediscover() {
        let reader = FakeSMCReader(
            keys: ["Tp01", "TH1a", "F0Ac"],
            values: [
                "Tp01": fltValue("Tp01", 60.0),
                "TH1a": fltValue("TH1a", 0.0), // filtered out at discovery
                "F0Ac": fltValue("F0Ac", 2000.0),
            ]
        )

        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro)
        XCTAssertEqual(reader.allKeysCallCount, 0)

        let r1 = monitor.readTemperatures()
        XCTAssertEqual(r1.map(\.id), ["Tp01"])
        XCTAssertEqual(reader.allKeysCallCount, 1)
        // First call should NOT double-read Tp01.
        XCTAssertEqual(reader.readCount(for: "Tp01"), 1)
        XCTAssertEqual(reader.readCount(for: "TH1a"), 1)

        // Subsequent polls must not re-enumerate allKeys or re-read dead TH1a.
        reader.setValue(fltValue("Tp01", 65.0), for: "Tp01")
        let r2 = monitor.readTemperatures()
        let r3 = monitor.readTemperatures()
        XCTAssertEqual(r2.first?.celsius ?? 0, 65.0, accuracy: 0.01)
        XCTAssertEqual(r3.first?.celsius ?? 0, 65.0, accuracy: 0.01)
        XCTAssertEqual(reader.allKeysCallCount, 1)
        XCTAssertEqual(reader.readCount(for: "TH1a"), 1)
        XCTAssertEqual(reader.readCount(for: "Tp01"), 3)

        // Add a new sensor and call rediscover().
        reader.setKeys(["Tp01", "Tg05"])
        reader.setValue(fltValue("Tg05", 52.0), for: "Tg05")
        monitor.rediscover()
        XCTAssertEqual(reader.allKeysCallCount, 2)

        let r4 = monitor.readTemperatures()
        XCTAssertEqual(r4.map(\.id), ["Tp01", "Tg05"])
        XCTAssertEqual(reader.allKeysCallCount, 2)
    }

    // MARK: Runtime Disappearance & Implausible Readings Dropped

    func testImplausibleReadingsAndDisappearedSensorsDroppedAtReadTime() {
        let reader = FakeSMCReader(
            keys: ["Tp01", "Tg05", "TB0T"],
            values: [
                "Tp01": fltValue("Tp01", 70.0),
                "Tg05": fltValue("Tg05", 60.0),
                "TB0T": fltValue("TB0T", 33.0),
            ]
        )

        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro)
        XCTAssertEqual(monitor.readTemperatures().map(\.id), ["Tp01", "Tg05", "TB0T"])

        // Sensor disappears (nil), goes to 0, or spikes absurdly high.
        reader.setValue(nil, for: "Tg05")
        reader.setValue(fltValue("Tp01", 0.0), for: "Tp01")
        XCTAssertEqual(monitor.readTemperatures().map(\.id), ["TB0T"])

        reader.setValue(fltValue("Tp01", -5.0), for: "Tp01")
        reader.setValue(fltValue("TB0T", 250.0), for: "TB0T")
        XCTAssertEqual(monitor.readTemperatures(), [])

        // Sensors recover on a later poll without needing rediscover().
        reader.setValue(fltValue("Tp01", 72.5), for: "Tp01")
        reader.setValue(fltValue("Tg05", 61.0), for: "Tg05")
        reader.setValue(fltValue("TB0T", 34.0), for: "TB0T")
        let recovered = monitor.readTemperatures()
        XCTAssertEqual(recovered.map(\.id), ["Tp01", "Tg05", "TB0T"])
        XCTAssertEqual(recovered[0].celsius, 72.5, accuracy: 0.01)
        XCTAssertEqual(reader.allKeysCallCount, 1)
    }

    // MARK: Well-Known-Only Reads

    func testWellKnownOnlyReadsJustTheNamedSensorsAndKeepsTheSameHottest() {
        let keys = ["Tp01", "TB0T", "TC0P", "TZZZ"]
        let values: [String: SMCValue] = [
            "Tp01": fltValue("Tp01", 60.0), // Performance Core 1 (well known on M1 Pro)
            "TB0T": fltValue("TB0T", 33.0), // Battery (well known)
            "TC0P": fltValue("TC0P", 90.0), // unknown on M1 Pro, and the hottest overall
            "TZZZ": fltValue("TZZZ", 40.0), // unknown
        ]
        let reader = FakeSMCReader(keys: keys, values: values)
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro)

        // The first call may be well-known-only too: discovery reads every key once.
        XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: true).map(\.id), ["Tp01", "TB0T"])
        XCTAssertEqual(reader.allKeysCallCount, 1)
        XCTAssertEqual(reader.readCount(for: "TC0P"), 1)

        let full = monitor.readTemperatures()
        let known = monitor.readTemperatures(wellKnownOnly: true)
        XCTAssertEqual(full.map(\.id), ["Tp01", "TB0T", "TC0P", "TZZZ"])
        XCTAssertEqual(known.map(\.id), ["Tp01", "TB0T"])
        XCTAssertEqual(reader.readCount(for: "TC0P"), 2, "the subset read skips unnamed sensors")
        XCTAssertEqual(reader.readCount(for: "TZZZ"), 2)
        XCTAssertEqual(reader.readCount(for: "Tp01"), 3)
        XCTAssertEqual(reader.allKeysCallCount, 1)

        // Hottest well-known (falling back to hottest of all), the rule the menu bar uses.
        func hottest(_ readings: [TemperatureReading]) -> TemperatureReading? {
            let named = readings.filter(\.isWellKnown)
            return (named.isEmpty ? readings : named).max { $0.celsius < $1.celsius }
        }
        XCTAssertEqual(hottest(known), hottest(full))

        // No named sensor readable right now: every sensor is read instead.
        reader.setValue(nil, for: "Tp01")
        reader.setValue(nil, for: "TB0T")
        let fallback = monitor.readTemperatures(wellKnownOnly: true)
        XCTAssertEqual(fallback.map(\.id), ["TC0P", "TZZZ"])
        XCTAssertEqual(hottest(fallback), hottest(monitor.readTemperatures()))
    }

    func testWellKnownOnlyFallsBackToEverySensorWhenNoneIsNamed() {
        let keys = ["TC0P", "TZZZ"]
        let reader = FakeSMCReader(keys: keys, values: [
            "TC0P": fltValue("TC0P", 50.0),
            "TZZZ": fltValue("TZZZ", 40.0),
        ])
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro)
        XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: true).map(\.id), ["TC0P", "TZZZ"])
        XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: true).map(\.id), ["TC0P", "TZZZ"])
        XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: true), monitor.readTemperatures())
    }

    // MARK: Empty SMC

    func testDiscoveryRecoversWithinSecondsAfterAnEmptyStart() {
        for wellKnownOnly in [false, true] {
            let clock = TestClock()
            let reader = FakeSMCReader()
            let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)
            XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: wellKnownOnly), [])

            reader.setKeys(["Tp01", "TZZZ"])
            reader.setValue(fltValue("Tp01", 60.0), for: "Tp01")
            reader.setValue(fltValue("TZZZ", 40.0), for: "TZZZ")
            clock.advance(2)
            let expected = wellKnownOnly ? ["Tp01"] : ["Tp01", "TZZZ"]
            XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: wellKnownOnly).map(\.id), expected)

            // Once something is found, it is cached as usual.
            clock.advance(600)
            XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: wellKnownOnly).map(\.id), expected)
            XCTAssertEqual(reader.allKeysCallCount, 2)
        }
    }

    func testDiscoveryRetriesWhenKeysWereListedButNoneWasReadable() {
        let clock = TestClock()
        let reader = FakeSMCReader(keys: ["Tp01", "Tg05"], values: ["Tp01": fltValue("Tp01", 0.0)])
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)
        XCTAssertEqual(monitor.readTemperatures(), [])

        reader.setValue(fltValue("Tp01", 60.0), for: "Tp01")
        reader.setValue(fltValue("Tg05", 50.0), for: "Tg05")
        clock.advance(2)
        XCTAssertEqual(monitor.readTemperatures().map(\.id), ["Tp01", "Tg05"])
    }

    func testAnSMCThatNeverAnswersIsEnumeratedLessAndLessOften() {
        let clock = TestClock()
        let reader = FakeSMCReader()
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)

        // One poll a second, full and well-known-only in turn, as the panel opens and closes.
        var enumeratedAt: [Int] = []
        for second in 0...120 {
            let before = reader.allKeysCallCount
            XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: second.isMultiple(of: 2)), [])
            if reader.allKeysCallCount > before { enumeratedAt.append(second) }
            clock.advance(1)
        }
        XCTAssertEqual(enumeratedAt, [0, 2, 6, 14, 30, 60, 90, 120])
    }

    func testAnIndexScanWithNoResultsUsesListingBackoff() {
        let clock = TestClock()
        let reader = FakeSMCReader(values: [
            "#KEY": SMCValue(key: "#KEY", dataType: "ui32", bytes: [0, 0, 0x07, 0xD0]),
        ])
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)
        var listedAt: [Int] = []
        for second in 0...120 {
            let before = reader.allKeysCallCount
            XCTAssertEqual(monitor.readTemperatures(), [])
            if reader.allKeysCallCount > before { listedAt.append(second) }
            clock.advance(1)
        }
        XCTAssertEqual(listedAt, [0, 2, 6, 14, 30, 90])
    }

    func testAnEmptyRediscoveryIsRetriedToo() {
        let clock = TestClock()
        let reader = FakeSMCReader(keys: ["Tp01"], values: ["Tp01": fltValue("Tp01", 60.0)])
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)
        XCTAssertEqual(monitor.readTemperatures().map(\.id), ["Tp01"])

        reader.setKeys([])
        monitor.rediscover()
        reader.setKeys(["Tp01"])
        clock.advance(2)
        XCTAssertEqual(monitor.readTemperatures().map(\.id), ["Tp01"])
    }

    // MARK: Incomplete First Scan

    func testASensorMissedByTheFirstScanAppearsInItsUsualPlace() {
        // Unreadable or implausible then, whichever kind of poll comes next.
        for missed in [nil, fltValue("Tg05", 0.0), fltValue("Tg05", 129.0)] {
            for wellKnownOnly in [false, true] {
                let clock = TestClock()
                let reader = FakeSMCReader(keys: ["TB0T", "Tg05", "Tp01"], values: [
                    "TB0T": fltValue("TB0T", 33.0),
                    "Tp01": fltValue("Tp01", 60.0),
                ])
                reader.setValue(missed, for: "Tg05")
                let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)
                XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: wellKnownOnly).map(\.id), ["Tp01", "TB0T"])

                reader.setValue(fltValue("Tg05", 50.0), for: "Tg05")
                clock.advance(2)
                let found = monitor.readTemperatures(wellKnownOnly: wellKnownOnly)
                XCTAssertEqual(found.map(\.id), ["Tp01", "Tg05", "TB0T"])
                XCTAssertEqual(found[1].group, .gpu)
                XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: !wellKnownOnly), found)
                XCTAssertEqual(reader.allKeysCallCount, 1, "the list was complete")
            }
        }
    }

    func testDisconnectedSensorsAreAskedLessAndLessOften() {
        let clock = TestClock()
        let dead = (0..<200).map { String(format: "TX%02X", $0) }
        let reader = FakeSMCReader(keys: ["Tp01"] + dead, values: ["Tp01": fltValue("Tp01", 60.0)])
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)

        var askedAt: [Int] = []
        for second in 0...120 {
            let before = reader.readCount(for: dead[199])
            XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: second.isMultiple(of: 2)).map(\.id), ["Tp01"])
            if reader.readCount(for: dead[199]) > before { askedAt.append(second) }
            clock.advance(1)
        }
        XCTAssertEqual(askedAt, [0, 2, 6, 14, 30, 60, 90, 120])
        XCTAssertEqual(reader.allKeysCallCount, 1)
    }

    func testKeysThatAreNotTemperaturesAreNotAskedAgain() {
        let clock = TestClock()
        let reader = FakeSMCReader(keys: ["Tp01", "TG0B"], values: [
            "Tp01": fltValue("Tp01", 60.0),
            "TG0B": SMCValue(key: "TG0B", dataType: "ioft", bytes: [0, 0, 0x23, 0, 0, 0, 0, 0]),
        ])
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)
        for _ in 0..<10 {
            _ = monitor.readTemperatures()
            clock.advance(60)
        }
        XCTAssertEqual(reader.readCount(for: "TG0B"), 1)
    }

    func testAnIncompleteKeyListIsCompletedLater() {
        for wellKnownOnly in [false, true] {
            let clock = TestClock()
            let reader = FakeSMCReader(keys: ["Tp01", "F0Ac"], values: [
                "#KEY": SMCValue(key: "#KEY", dataType: "ui32", bytes: [0, 0, 0, 3]),
                "Tp01": fltValue("Tp01", 60.0),
                "Tg05": fltValue("Tg05", 50.0),
            ])
            let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)
            XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: wellKnownOnly).map(\.id), ["Tp01"])

            // The next list has the GPU but lacks the CPU, which must not be lost again.
            reader.setKeys(["Tg05", "F0Ac"])
            clock.advance(2)
            XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: wellKnownOnly).map(\.id), ["Tp01", "Tg05"])

            reader.setKeys(["Tp01", "Tg05", "F0Ac"])
            for _ in 0..<60 {
                clock.advance(60)
                XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: wellKnownOnly).map(\.id), ["Tp01", "Tg05"])
            }
            XCTAssertEqual(reader.allKeysCallCount, 3, "a complete list is kept")
        }
    }

    func testAListThatNeverCompletesIsSoonReadOnlyRarely() {
        let clock = TestClock()
        let reader = FakeSMCReader(keys: ["Tp01"], values: [
            "#KEY": SMCValue(key: "#KEY", dataType: "ui32", bytes: [0, 0, 0, 2]),
            "Tp01": fltValue("Tp01", 60.0),
        ])
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)
        var listedAt: [Int] = []
        for second in 0...2400 {
            let before = reader.allKeysCallCount
            _ = monitor.readTemperatures()
            if reader.allKeysCallCount > before { listedAt.append(second) }
            clock.advance(1)
        }
        XCTAssertEqual(listedAt, [0, 2, 6, 14, 30, 90, 180, 330, 600, 1140, 1740, 2340])
    }

    // MARK: Thread Safety

    func testConcurrentReadsAreThreadSafeAndDiscoverOnce() {
        let reader = FakeSMCReader(
            keys: ["Tp01", "Tg05", "TB0T"],
            values: [
                "Tp01": fltValue("Tp01", 68.0),
                "Tg05": fltValue("Tg05", 54.0),
                "TB0T": fltValue("TB0T", 32.0),
            ]
        )

        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "TemperatureKitTests.concurrent", attributes: .concurrent)

        for _ in 0..<32 {
            group.enter()
            queue.async {
                let readings = monitor.readTemperatures()
                XCTAssertEqual(readings.count, 3)
                group.leave()
            }
        }
        group.wait()

        XCTAssertEqual(reader.allKeysCallCount, 1)
    }

    func testConcurrentReadsAgreeWhileAMissedSensorIsAdded() {
        let clock = TestClock()
        let reader = FakeSMCReader(keys: ["Tp01", "Tg05"], values: ["Tp01": fltValue("Tp01", 60.0)])
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)
        XCTAssertEqual(monitor.readTemperatures().map(\.id), ["Tp01"])

        reader.setValue(fltValue("Tg05", 50.0), for: "Tg05")
        clock.advance(2)
        DispatchQueue.concurrentPerform(iterations: 32) { index in
            let readings = monitor.readTemperatures(wellKnownOnly: index.isMultiple(of: 2))
            XCTAssertEqual(readings.map(\.id), ["Tp01", "Tg05"])
        }
        XCTAssertEqual(reader.readCount(for: "Tg05"), 1 + 32, "once for the first scan, once for each read")
    }

    func testConcurrentReadsOfASilentSMCEnumerateOncePerRetry() {
        let clock = TestClock()
        let reader = FakeSMCReader()
        let monitor = SMCTemperatureMonitor(reader: reader, platform: .m1Pro, now: clock.read)

        for attempt in 1...2 {
            DispatchQueue.concurrentPerform(iterations: 32) { index in
                XCTAssertEqual(monitor.readTemperatures(wellKnownOnly: index.isMultiple(of: 2)), [])
            }
            XCTAssertEqual(reader.allKeysCallCount, attempt)
            clock.advance(2)
        }
    }
}
