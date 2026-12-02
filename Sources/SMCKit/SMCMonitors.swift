import FanControlCore
import Foundation

/// The app's fan and temperature readings, both from one SMC connection. It is opened by the
/// first reading and, if that fails (at login, say), tried again by later ones at growing
/// intervals. Until it opens, reading fans throws the reason and there are no temperatures.
public final class SMCMonitors: FanMonitoring, TemperatureMonitoring, @unchecked Sendable {
    public typealias Monitors = (fans: any FanMonitoring, temperatures: any TemperatureMonitoring)

    private let open: @Sendable () throws -> Monitors
    /// Monotonic seconds, replaceable in tests.
    private let now: @Sendable () -> TimeInterval
    /// Held while opening, so that readings that overlap share the attempt.
    private let lock = NSLock()
    private var opened: Monitors?
    private var failure: Error?
    private var retryDelay: TimeInterval = 2
    private var nextAttempt = -TimeInterval.infinity

    private static let longestRetryDelay: TimeInterval = 30

    /// `temperatures` is handed the connection once there is one.
    public convenience init(temperatures: @escaping @Sendable (any SMCReading) -> any TemperatureMonitoring) {
        self.init(open: {
            let smc = try SMCConnection()
            return (SMCFanMonitor(reader: smc, readsTarget: false), temperatures(smc))
        }, now: { ProcessInfo.processInfo.systemUptime })
    }

    init(open: @escaping @Sendable () throws -> Monitors, now: @escaping @Sendable () -> TimeInterval) {
        self.open = open
        self.now = now
    }

    public func readFans() throws -> [FanReading] {
        try monitors().fans.readFans()
    }

    public func readTemperatures() -> [TemperatureReading] {
        readTemperatures(wellKnownOnly: false)
    }

    public func readTemperatures(wellKnownOnly: Bool) -> [TemperatureReading] {
        (try? monitors())?.temperatures.readTemperatures(wellKnownOnly: wellKnownOnly) ?? []
    }

    private func monitors() throws -> Monitors {
        try lock.withLock {
            if let opened { return opened }
            if let failure, now() < nextAttempt { throw failure }
            do {
                let monitors = try open()
                opened = monitors
                return monitors
            } catch {
                failure = error
                nextAttempt = now() + retryDelay
                retryDelay = min(retryDelay * 2, Self.longestRetryDelay)
                throw error
            }
        }
    }
}
