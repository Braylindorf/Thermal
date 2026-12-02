import FanControlCore
@testable import SMCKit
import XCTest

final class SMCMonitorsTests: XCTestCase {
    func testAnSMCThatOpensLateBringsFansAndTemperaturesWithoutARelaunch() throws {
        let mac = LateMac()
        mac.failure = "AppleSMC could not be opened (e00002c5)."
        let monitors = mac.monitors()
        XCTAssertThrowsError(try monitors.readFans()) {
            XCTAssertEqual($0 as? FanControlError, .hardwareUnavailable("AppleSMC could not be opened (e00002c5)."))
        }
        XCTAssertEqual(monitors.readTemperatures(), [])

        mac.failure = nil
        mac.advance(2)
        XCTAssertEqual(try monitors.readFans(), [LateMac.fan])
        XCTAssertEqual(monitors.readTemperatures(), [LateMac.cpu, LateMac.other])
        XCTAssertEqual(monitors.readTemperatures(wellKnownOnly: true), [LateMac.cpu])
        XCTAssertEqual(mac.attempts, 2)
    }

    func testEitherReadingOpensTheOneConnection() throws {
        let mac = LateMac()
        let monitors = mac.monitors()
        XCTAssertEqual(mac.attempts, 0, "launching doesn't wait for it")
        XCTAssertEqual(monitors.readTemperatures(wellKnownOnly: true), [LateMac.cpu])
        XCTAssertEqual(try monitors.readFans(), [LateMac.fan])
        mac.advance(600)
        XCTAssertEqual(try monitors.readFans(), [LateMac.fan])
        XCTAssertEqual(mac.attempts, 1)
    }

    func testAnSMCThatNeverOpensIsTriedLessAndLessOftenAndKeepsShowingTheLatestReason() {
        let mac = LateMac()
        let monitors = mac.monitors()
        var triedAt: [Int] = []
        for second in 0...120 {
            mac.failure = "Attempt at \(second)"
            let before = mac.attempts
            XCTAssertEqual(monitors.readTemperatures(), [])
            if mac.attempts > before { triedAt.append(second) }
            XCTAssertThrowsError(try monitors.readFans()) {
                XCTAssertEqual($0 as? FanControlError, .hardwareUnavailable("Attempt at \(triedAt.last ?? -1)"))
            }
            mac.advance(1)
        }
        XCTAssertEqual(triedAt, [0, 2, 6, 14, 30, 60, 90, 120])
        XCTAssertEqual(mac.attempts, triedAt.count)
    }

    func testConcurrentReadsShareOneAttemptAndOneConnection() {
        let mac = LateMac()
        mac.failure = "Not yet."
        let monitors = mac.monitors()
        DispatchQueue.concurrentPerform(iterations: 32) { index in
            if index.isMultiple(of: 2) {
                XCTAssertNil(try? monitors.readFans())
            } else {
                XCTAssertEqual(monitors.readTemperatures(), [])
            }
        }
        XCTAssertEqual(mac.attempts, 1)

        mac.failure = nil
        mac.advance(2)
        DispatchQueue.concurrentPerform(iterations: 32) { index in
            if index.isMultiple(of: 2) {
                XCTAssertEqual(try? monitors.readFans(), [LateMac.fan])
            } else {
                XCTAssertEqual(monitors.readTemperatures(), [LateMac.cpu, LateMac.other])
            }
        }
        XCTAssertEqual(mac.attempts, 2)
    }
}

/// A Mac whose SMC can be opened once `failure` is cleared.
private final class LateMac: @unchecked Sendable {
    static let fan = FanReading(index: 0, name: "Fan", currentRPM: 1800, minRPM: 1200, maxRPM: 6000,
                                targetRPM: nil, isForced: false)
    static let cpu = TemperatureReading(id: "Tp01", name: "CPU", group: .cpu, celsius: 60, isWellKnown: true)
    static let other = TemperatureReading(id: "TZZZ", name: "Other", group: .other, celsius: 40, isWellKnown: false)

    private struct Fans: FanMonitoring {
        func readFans() throws -> [FanReading] { [LateMac.fan] }
    }

    private struct Temperatures: TemperatureMonitoring {
        func readTemperatures() -> [TemperatureReading] { [LateMac.cpu, LateMac.other] }
        func readTemperatures(wellKnownOnly: Bool) -> [TemperatureReading] {
            wellKnownOnly ? [LateMac.cpu] : readTemperatures()
        }
    }

    private let lock = NSLock()
    private var _failure: String?
    private var _attempts = 0
    private var seconds: TimeInterval = 1_000

    var failure: String? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }
    var attempts: Int { lock.withLock { _attempts } }
    func advance(_ interval: TimeInterval) { lock.withLock { seconds += interval } }

    func monitors() -> SMCMonitors {
        SMCMonitors(open: { [self] in
            try lock.withLock {
                _attempts += 1
                if let _failure { throw FanControlError.hardwareUnavailable(_failure) }
            }
            return (Fans(), Temperatures())
        }, now: { [self] in lock.withLock { seconds } })
    }
}
