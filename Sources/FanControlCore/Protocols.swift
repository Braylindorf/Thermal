import Foundation

// MARK: - Unprivileged reads (run inside the app, never need root)

/// Read-only access to SMC keys. Implemented by SMCKit; faked in tests.
public protocol SMCReading: AnyObject, Sendable {
    /// The value for a four-character key, or nil if the key is absent or unreadable.
    func readValue(_ key: String) -> SMCValue?
    /// A read that distinguishes a confirmed absent key (nil) from a failed read (throws).
    func readRegister(_ key: String) throws -> SMCValue?
    /// Every key the SMC exposes. May be slow (hundreds of calls); callers cache it.
    func allKeys() -> [String]
    /// Keys returned by an index scan. Returns nil if no scan was possible, or an empty
    /// array if a scan was attempted and returned no keys.
    func scanKeys() -> [String]?
}

public extension SMCReading {
    /// Readers without transport error reporting use their usual optional read.
    func readRegister(_ key: String) throws -> SMCValue? {
        readValue(key)
    }

    /// Readers with only `allKeys()` treat an empty list as no scan.
    func scanKeys() -> [String]? {
        let keys = allKeys()
        return keys.isEmpty ? nil : keys
    }
}

/// Reads fan state. Implemented by SMCKit (`SMCFanMonitor`).
public protocol FanMonitoring: Sendable {
    /// Every fan, ordered by index. Throws `FanControlError.hardwareUnavailable` if the SMC can't be opened.
    func readFans() throws -> [FanReading]
}

/// Reads temperatures. Implemented by TemperatureKit (`SMCTemperatureMonitor`).
public protocol TemperatureMonitoring: Sendable {
    /// Current readings, in a stable order (grouped, then by name). Never throws; returns [] if nothing is readable.
    func readTemperatures() -> [TemperatureReading]
    /// With `wellKnownOnly`, reads just the sensors that have a known friendly name (the ones
    /// the menu bar's "hottest" prefers), falling back to every sensor when none of them is
    /// known or readable. The hottest reading of the result is always the same as the hottest
    /// well-known reading of a full read. Without it, the same as `readTemperatures()`.
    func readTemperatures(wellKnownOnly: Bool) -> [TemperatureReading]
}

extension TemperatureMonitoring {
    /// Monitors that can't read a subset cheaply return the full read; that is always correct.
    public func readTemperatures(wellKnownOnly: Bool) -> [TemperatureReading] {
        readTemperatures()
    }
}

// MARK: - Privileged control (goes through the root helper)

/// The app's only way to change fan behaviour. Implemented by HelperClient (`HelperFanControlService`).
///
/// Rules every implementation honours:
/// - Speeds are clamped by the helper to the fan's rated range; the applied value is returned.
/// - The helper decides when fans go back to macOS, and takes no speed from an app that hasn't
///   acted on its latest such decision.
/// - While any fan is forced, call `state()` at least every `FanSafetyLimits.heartbeatInterval`
///   seconds; if the helper stops hearing from the app it returns all fans to automatic.
/// - When the app's connection goes away (quit, crash), the helper returns all fans to automatic.
public protocol FanControlService: Sendable {
    /// Whether the helper is installed, current and reachable. Never prompts.
    func status() async -> HelperStatus
    /// Installs or updates the helper. Shows the one macOS administrator prompt.
    func install() async throws
    /// Returns fans to automatic, then removes the helper and its launchd plist. Prompts for administrator rights.
    func uninstall() async throws
    /// Current helper state; doubles as the heartbeat.
    func state() async throws -> HelperState
    /// Hands one fan back to macOS.
    func setAuto(fanIndex: Int) async throws
    /// Forces one fan to a speed. Returns the RPM actually applied after clamping.
    /// `lastSeenRevertID` is the last `AutomaticRevert` the caller has acted on, nil before any.
    /// Throws `FanControlError.revertNotSeen` if the helper has taken the fans back since.
    func setTarget(fanIndex: Int, rpm: Int, lastSeenRevertID: String?) async throws -> Int
    /// Hands every fan back to macOS.
    func setAllAuto() async throws
    /// Releases any open helper connection when nothing needs it, so the root daemon can exit.
    func disconnectIfIdle() async
}

public extension FanControlService {
    func disconnectIfIdle() async {}
}

/// Everything the UI needs from the outside world.
public struct AppServices: Sendable {
    public let fans: any FanMonitoring
    public let temperatures: any TemperatureMonitoring
    public let control: any FanControlService

    public init(fans: any FanMonitoring, temperatures: any TemperatureMonitoring, control: any FanControlService) {
        self.fans = fans
        self.temperatures = temperatures
        self.control = control
    }
}
