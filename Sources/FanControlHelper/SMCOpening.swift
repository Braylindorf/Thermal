import Foundation
import OSLog
import FanControlCore

private let logger = Logger(subsystem: FanControlIdentifiers.helperLabel, category: "daemon")

/// The daemon's connection to the SMC, tried every two seconds until it opens. It never gives
/// up: launchd starts a helper that crashed again, but not one that then exits with an error, and
/// nobody else would return the fans the crashed one held.
func openSMC<Connection>(_ open: () throws -> Connection,
                         pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) -> Connection {
    while true {
        do {
            return try open()
        } catch {
            logger.error("Trying again: \(error.localizedDescription, privacy: .public)")
            pause(2)
        }
    }
}
