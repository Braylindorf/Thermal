import FanControlCore
@testable import FanControlHelper
import Foundation
import XCTest

/// The daemon's way to its SMC connection: launchd doesn't start a helper again that gave up.
final class SMCOpeningTests: XCTestCase {
    func testAnSMCThatOpensAtOnceIsNotWaitedFor() {
        XCTAssertEqual(openSMC({ "connection" }, pause: { XCTFail("waited \($0) s") }), "connection")
    }

    func testAnSMCThatDoesNotOpenIsTriedUntilItDoes() {
        var attempts = 0
        var pauses: [TimeInterval] = []
        let connection = openSMC({
            attempts += 1
            guard attempts > 100 else {
                throw FanControlError.hardwareUnavailable("AppleSMC could not be opened (e00002c5).")
            }
            return "connection \(attempts)"
        }, pause: { pauses.append($0) })
        XCTAssertEqual(connection, "connection 101")
        XCTAssertEqual(pauses, Array(repeating: 2, count: 100), "a fan may be held meanwhile, and a stop can come any time")
    }
}
