import Foundation
import OSLog
import FanControlCore

private let logger = Logger(subsystem: FanControlIdentifiers.helperLabel, category: "daemon")

/// The daemon's connection to the SMC, tried at growing intervals until it opens. It never gives
/// up: launchd starts a helper that crashed again, but not one that then exits with an error, and
/// nobody else would return the fans the crashed one held.
func openSMC<Connection>(_ open: () throws -> Connection,
                         pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) -> Connection {
    var retryDelay: TimeInterval = 2
    while true {
        do {
            return try open()
        } catch {
            logger.error("Trying again in \(retryDelay, privacy: .public) s: \(error.localizedDescription, privacy: .public)")
            pause(retryDelay)
            retryDelay = min(retryDelay * 2, 30)
        }
    }
}
