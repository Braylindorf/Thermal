import Foundation

/// One fan as the hardware reports it right now.
public struct FanReading: Sendable, Equatable, Identifiable, Codable {
    /// Zero-based SMC fan index. Also the identity.
    public let index: Int
    /// Human name, e.g. "Left Fan", "Right Fan", "Fan".
    public let name: String
    /// Measured speed.
    public let currentRPM: Double
    /// Hardware-rated minimum (SMC `F<n>Mn`).
    public let minRPM: Double
    /// Hardware-rated maximum (SMC `F<n>Mx`). Nothing in this product may request more.
    public let maxRPM: Double
    /// Current target if the hardware exposes one.
    public let targetRPM: Double?
    /// True when the fan is under manual (forced) control, false when macOS controls it.
    public let isForced: Bool

    public var id: Int { index }

    public init(
        index: Int, name: String, currentRPM: Double, minRPM: Double, maxRPM: Double,
        targetRPM: Double?, isForced: Bool
    ) {
        self.index = index
        self.name = name
        self.currentRPM = currentRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
        self.targetRPM = targetRPM
        self.isForced = isForced
    }

    /// The lowest and highest whole RPM inside the rated range, or nil when the range is
    /// unusable. The helper clamps to these same bounds, so a speed the app asks for at either
    /// end is the speed the helper reports back.
    public var ratedLowerRPM: Int? { FanSafetyLimits.wholeRPMRange(min: minRPM, max: maxRPM)?.lowerBound }
    public var ratedUpperRPM: Int? { FanSafetyLimits.wholeRPMRange(min: minRPM, max: maxRPM)?.upperBound }

    /// True when the rated range is usable for manual control.
    public var hasValidRange: Bool { FanSafetyLimits.wholeRPMRange(min: minRPM, max: maxRPM) != nil }

    /// The requested speed limited to the rated range, or nil when the range is unusable.
    /// The helper performs its own clamp against values it reads itself; this one is for the UI.
    public func clampedRPM(_ requested: Double) -> Int? {
        guard let range = FanSafetyLimits.wholeRPMRange(min: minRPM, max: maxRPM), requested.isFinite else { return nil }
        // Clamp before converting: a huge finite request would trap in Int(_:).
        return Int(min(max(requested, Double(range.lowerBound)), Double(range.upperBound)).rounded())
    }
}

public enum SensorGroup: String, Sendable, Codable, CaseIterable {
    case cpu, gpu, memory, storage, battery, power, airflow, other

    public var displayName: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .memory: return "Memory"
        case .storage: return "Storage"
        case .battery: return "Battery"
        case .power: return "Power"
        case .airflow: return "Airflow"
        case .other: return "Other"
        }
    }
}

/// One temperature sensor reading.
public struct TemperatureReading: Sendable, Equatable, Identifiable, Codable {
    /// Stable identifier (the SMC key).
    public let id: String
    /// Human name, e.g. "Performance Core 1".
    public let name: String
    public let group: SensorGroup
    public let celsius: Double
    /// False for sensors with no known friendly name; the UI hides these by default.
    public let isWellKnown: Bool

    public init(id: String, name: String, group: SensorGroup, celsius: Double, isWellKnown: Bool) {
        self.id = id
        self.name = name
        self.group = group
        self.celsius = celsius
        self.isWellKnown = isWellKnown
    }
}

/// What the privileged helper reports about itself. Sent over XPC as JSON.
public struct HelperState: Sendable, Equatable, Codable {
    public var helperVersion: String
    public var protocolVersion: Int
    /// Fans the helper is currently holding in manual mode: fan index -> applied target RPM.
    public var forcedTargets: [Int: Int]
    /// True while the helper refuses manual control because the machine is too hot.
    public var thermalFailsafeActive: Bool
    /// Hottest temperature the helper last saw, if it has one. During a cooldown this can be the last
    /// reading of a hot sensor that has stopped answering.
    public var hottestCelsius: Double?
    /// Why the helper last returned fans to automatic on its own (failsafe, watchdog), if it did.
    public var lastAutomaticRevertReason: String?
    /// Unique to each revert behind `lastAutomaticRevertReason`, so two reverts with the same
    /// wording can be told apart. Nil before the first one, and from helpers older than 1.0.4.
    public var lastAutomaticRevertID: String?

    public init(
        helperVersion: String, protocolVersion: Int, forcedTargets: [Int: Int],
        thermalFailsafeActive: Bool, hottestCelsius: Double?, lastAutomaticRevertReason: String?,
        lastAutomaticRevertID: String? = nil
    ) {
        self.helperVersion = helperVersion
        self.protocolVersion = protocolVersion
        self.forcedTargets = forcedTargets
        self.thermalFailsafeActive = thermalFailsafeActive
        self.hottestCelsius = hottestCelsius
        self.lastAutomaticRevertReason = lastAutomaticRevertReason
        self.lastAutomaticRevertID = lastAutomaticRevertID
    }
}

/// Whether fan control is available to the app.
public enum HelperStatus: Sendable, Equatable {
    /// The helper has never been installed (or was removed).
    case notInstalled
    /// A helper is installed but is a different version than this app ships.
    case needsUpdate(installedVersion: String)
    /// Installed, reachable and current.
    case ready(HelperState)
    /// Installed but not answering.
    case unreachable(reason: String)
}

public enum FanControlError: Error, Equatable, LocalizedError {
    case helperNotInstalled
    case helperUnreachable(String)
    /// The helper refused the request (bad index, unusable range, thermal failsafe, ...).
    case rejected(String)
    case installCancelled
    case installFailed(String)
    case hardwareUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .helperNotInstalled: return "Fan control isn't enabled yet."
        case .helperUnreachable(let why): return "The fan control helper isn't responding. \(why)"
        case .rejected(let why): return why
        case .installCancelled: return "Setup was cancelled."
        case .installFailed(let why): return "Setup failed. \(why)"
        case .hardwareUnavailable(let why): return "Fan hardware isn't available. \(why)"
        }
    }
}
