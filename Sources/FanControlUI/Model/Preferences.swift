import Foundation
import FanControlCore

/// Where the app keeps its intent and settings. The real app uses its own UserDefaults
/// domain; the demo and the tests use memory only, so they never touch the real preferences.
public protocol PreferenceStore: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
}

/// The app's own UserDefaults domain (`dev.braylin.Thermal`), nothing else.
public final class UserDefaultsPreferenceStore: PreferenceStore {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The real app's domain. Inside the bundled app this is `.standard`; when the executable
    /// runs unbundled (e.g. `swift run Thermal`) it still writes to the app's domain
    /// rather than one named after the bare executable.
    public static func appDomain() -> UserDefaultsPreferenceStore {
        if Bundle.main.bundleIdentifier == FanControlIdentifiers.appBundleID {
            return UserDefaultsPreferenceStore(defaults: .standard)
        }
        return UserDefaultsPreferenceStore(
            defaults: UserDefaults(suiteName: FanControlIdentifiers.appBundleID) ?? .standard
        )
    }

    public func data(forKey key: String) -> Data? { defaults.data(forKey: key) }

    public func set(_ data: Data?, forKey key: String) {
        if let data { defaults.set(data, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}

/// Memory-only store: used by the demo and by tests.
public final class InMemoryPreferenceStore: PreferenceStore {
    private var values: [String: Data] = [:]
    public init() {}
    public func data(forKey key: String) -> Data? { values[key] }
    public func set(_ data: Data?, forKey key: String) { values[key] = data }
    public var isEmpty: Bool { values.isEmpty }
}

// MARK: - What gets stored

/// Which temperature drives a sensor-based fan curve.
public enum CurveSensor: Codable, Equatable, Hashable, Sendable {
    /// Hottest well-known sensor across the whole Mac.
    case hottest
    /// Hottest sensor in a logical group (portable across M1–M5 and Intel).
    case group(SensorGroup)
    /// One specific SMC sensor key.
    case sensor(id: String, name: String)

    public var displayName: String {
        switch self {
        case .hottest: return "Hottest"
        case .group(let group): return group.displayName
        case .sensor(_, let name): return name
        }
    }

    public static let defaultGroupChoices: [CurveSensor] = [
        .group(.cpu), .group(.gpu), .group(.storage), .group(.battery), .hottest
    ]
}

/// What a curve's sensor menu offers: the groups and named sensors this Mac has, and always the
/// one the curve uses now, even while it gives no reading.
struct CurveSensorChoices: Equatable {
    var groups: [CurveSensor]
    var sensors: [CurveSensor]

    init(readings: [TemperatureReading], selected: CurveSensor) {
        // With nothing read yet there is no telling which groups this Mac has.
        groups = Self.availableGroups(CurveSensor.defaultGroupChoices, readings: readings.isEmpty ? nil : readings,
                                      selected: selected) { choice in
            if case .group(let group) = choice { return group }
            return nil
        }
        sensors = readings.filter(\.isWellKnown).map { .sensor(id: $0.id, name: $0.name) }

        // A menu without its own selection in it shows blank.
        if case .sensor(let id, _) = selected {
            if let index = readings.filter(\.isWellKnown).firstIndex(where: { $0.id == id }) {
                sensors[index] = selected // possibly saved under an earlier name
            } else {
                sensors.append(selected)
            }
        }
    }

    static func availableGroups<Choice: Equatable>(
        _ choices: [Choice], readings: [TemperatureReading]?, selected: Choice,
        groupFor: (Choice) -> SensorGroup?
    ) -> [Choice] {
        let present = readings.map { Set($0.map(\.group)) }
        var available = choices.filter { choice in
            guard let present, let group = groupFor(choice) else { return true }
            return present.contains(group) || choice == selected
        }
        if groupFor(selected) != nil && !available.contains(selected) { available.append(selected) }
        return available
    }
}

/// Linear temperature-to-RPM fan curve bounded to a fan's rated range.
public struct SensorCurve: Codable, Equatable, Sendable {
    public static let minAllowedTempC: Double = 30
    public static let maxAllowedTempC: Double = 100
    public static let minimumSpanC: Double = 5
    /// Minimum RPM delta before sending an intermediate update, preventing audible hunting.
    public static let hysteresisRPM: Int = 75

    public var sensor: CurveSensor
    /// Temperature (°C) at which the fan starts ramping up from its rated minimum.
    public var minTempC: Double
    /// Temperature (°C) at which the fan reaches its rated maximum.
    public var maxTempC: Double

    public init(sensor: CurveSensor = .group(.cpu), minTempC: Double = 55, maxTempC: Double = 90) {
        self.sensor = sensor
        let clampedMin = min(max(minTempC, Self.minAllowedTempC), Self.maxAllowedTempC - Self.minimumSpanC)
        let clampedMax = min(max(maxTempC, clampedMin + Self.minimumSpanC), Self.maxAllowedTempC)
        self.minTempC = clampedMin.rounded()
        self.maxTempC = clampedMax.rounded()
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(sensor: try c.decode(CurveSensor.self, forKey: .sensor),
                  minTempC: try c.decode(Double.self, forKey: .minTempC),
                  maxTempC: try c.decode(Double.self, forKey: .maxTempC))
    }

    /// Moves the start of the ramp, pushing full speed up when the two would get too close.
    public mutating func setStart(_ celsius: Double) {
        self = SensorCurve(sensor: sensor, minTempC: celsius, maxTempC: maxTempC)
    }

    /// Moves full speed, pushing the start of the ramp down when the two would get too close.
    public mutating func setFull(_ celsius: Double) {
        self = SensorCurve(sensor: sensor, minTempC: min(minTempC, celsius.rounded() - Self.minimumSpanC), maxTempC: celsius)
    }

    /// Computes the desired RPM for a measured temperature, snapped to a 25 RPM grid
    /// and clamped to the fan's hardware-rated bounds.
    public func targetRPM(forCelsius celsius: Double, fan: FanReading) -> Int? {
        guard fan.hasValidRange, celsius.isFinite else { return nil }
        let span = max(Self.minimumSpanC, maxTempC - minTempC)
        let fraction = min(1, max(0, (celsius - minTempC) / span))
        if fraction <= 0 { return fan.clampedRPM(fan.minRPM) }
        if fraction >= 1 { return fan.clampedRPM(fan.maxRPM) }
        let raw = fan.minRPM + fraction * (fan.maxRPM - fan.minRPM)
        let snapped = (raw / 25).rounded() * 25
        return fan.clampedRPM(snapped)
    }

    /// True when the curve should send `newTarget` given the fan's `currentTarget`.
    /// Endpoints (rated min/max) always apply immediately; intermediate steps require
    /// at least `hysteresisRPM` change to avoid fan hunting on 1 °C sensor jitter.
    public func shouldUpdate(currentTarget: Int?, newTarget: Int, fan: FanReading) -> Bool {
        guard let currentTarget else { return true }
        if newTarget == currentTarget { return false }
        if newTarget == fan.ratedLowerRPM || newTarget == fan.ratedUpperRPM { return true }
        return abs(newTarget - currentTarget) >= Self.hysteresisRPM
    }
}

/// The user's wish for one fan. Kept separately from what the hardware reports.
public enum FanMode: Codable, Equatable, Sendable {
    case auto
    case custom(rpm: Int)
    case sensorBased(SensorCurve)

    /// True when the user (not macOS) is managing this fan, via fixed RPM or a sensor curve.
    public var isCustom: Bool {
        switch self {
        case .auto: return false
        case .custom, .sensorBased: return true
        }
    }

    public var isFixed: Bool {
        if case .custom = self { return true }
        return false
    }

    public var isSensorBased: Bool {
        if case .sensorBased = self { return true }
        return false
    }

    public var customRPM: Int? {
        if case .custom(let rpm) = self { return rpm }
        return nil
    }

    public var sensorCurve: SensorCurve? {
        if case .sensorBased(let curve) = self { return curve }
        return nil
    }
}

/// Which temperature group the menu bar displays when temperature readout is enabled.
public enum MenuBarTemperatureSource: Codable, Equatable, Hashable, Sendable {
    case hottest
    case group(SensorGroup)

    public var title: String {
        switch self {
        case .hottest: return "Hottest"
        case .group(let group): return group.displayName
        }
    }

    public static let choices: [MenuBarTemperatureSource] = [
        .hottest, .group(.cpu), .group(.gpu), .group(.storage), .group(.battery), .group(.memory)
    ]
}

/// A user-saved fan configuration (fixed speeds, sensor curves, or mixed modes).
public struct SavedPreset: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var modes: [Int: FanMode]

    public init(id: UUID = UUID(), name: String, modes: [Int: FanMode]) {
        self.id = id
        self.name = name
        self.modes = modes
    }

    private enum CodingKeys: String, CodingKey { case id, name, modes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        let raw = try c.decode([String: FanMode].self, forKey: .modes)
        var parsed: [Int: FanMode] = [:]
        for (key, mode) in raw {
            if let index = Int(key) { parsed[index] = mode }
        }
        modes = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        let raw = Dictionary(uniqueKeysWithValues: modes.map { (String($0.key), $0.value) })
        try c.encode(raw, forKey: .modes)
    }
}

public enum TemperatureUnit: String, Codable, CaseIterable, Sendable {
    case celsius, fahrenheit

    public var symbol: String { self == .celsius ? "°C" : "°F" }

    public static var localeDefault: TemperatureUnit {
        Locale.current.measurementSystem == .us ? .fahrenheit : .celsius
    }
}

public enum MenuBarReadout: String, Codable, CaseIterable, Sendable {
    case iconOnly, temperature, fanSpeed, both

    public var title: String {
        switch self {
        case .iconOnly: return "Icon only"
        case .temperature: return "Temperature"
        case .fanSpeed: return "Fan speed"
        case .both: return "Temperature and fan speed"
        }
    }

    var showsTemperature: Bool { self == .temperature || self == .both }
    var showsFanSpeed: Bool { self == .fanSpeed || self == .both }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var restoreOnLaunch: Bool
    public var readout: MenuBarReadout
    public var menuBarSensor: MenuBarTemperatureSource
    public var unit: TemperatureUnit
    public var showAllSensors: Bool
    public var linkFans: Bool
    public var savedPresets: [SavedPreset]

    public init(
        restoreOnLaunch: Bool = true,
        readout: MenuBarReadout = .iconOnly,
        unit: TemperatureUnit = .localeDefault,
        showAllSensors: Bool = false,
        menuBarSensor: MenuBarTemperatureSource = .hottest,
        linkFans: Bool = false,
        savedPresets: [SavedPreset] = []
    ) {
        self.restoreOnLaunch = restoreOnLaunch
        self.readout = readout
        self.menuBarSensor = menuBarSensor
        self.unit = unit
        self.showAllSensors = showAllSensors
        self.linkFans = linkFans
        self.savedPresets = savedPresets
    }

    // Tolerant decoding: a missing key falls back to its default instead of losing everything.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        restoreOnLaunch = (try? c.decodeIfPresent(Bool.self, forKey: .restoreOnLaunch)) ?? d.restoreOnLaunch
        readout = (try? c.decodeIfPresent(MenuBarReadout.self, forKey: .readout)) ?? d.readout
        menuBarSensor = (try? c.decodeIfPresent(MenuBarTemperatureSource.self, forKey: .menuBarSensor)) ?? d.menuBarSensor
        unit = (try? c.decodeIfPresent(TemperatureUnit.self, forKey: .unit)) ?? d.unit
        showAllSensors = (try? c.decodeIfPresent(Bool.self, forKey: .showAllSensors)) ?? d.showAllSensors
        linkFans = (try? c.decodeIfPresent(Bool.self, forKey: .linkFans)) ?? d.linkFans
        let presets = try? c.decode([PreferenceEntry<SavedPreset>].self, forKey: .savedPresets)
        savedPresets = presets?.compactMap(\.value) ?? d.savedPresets
    }
}

/// A damaged entry should leave the rest of its collection readable.
private struct PreferenceEntry<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

/// Reads and writes the two things the app persists: settings and per-fan intent.
struct PreferencesCoder {
    static let settingsKey = "settings.v1"
    static let intentKey = "fanIntent.v1"

    let store: PreferenceStore

    func loadSettings() -> AppSettings {
        guard let data = store.data(forKey: Self.settingsKey),
              let value = try? JSONDecoder().decode(AppSettings.self, from: data) else { return AppSettings() }
        return value
    }

    func save(_ settings: AppSettings) {
        store.set(try? JSONEncoder().encode(settings), forKey: Self.settingsKey)
    }

    func loadIntent() -> [Int: FanMode] {
        guard let data = store.data(forKey: Self.intentKey),
              let raw = try? JSONDecoder().decode([String: PreferenceEntry<FanMode>].self, from: data) else { return [:] }
        var result: [Int: FanMode] = [:]
        for (key, entry) in raw {
            if let index = Int(key), let mode = entry.value { result[index] = mode }
        }
        return result
    }

    func save(_ intent: [Int: FanMode]) {
        let raw = Dictionary(uniqueKeysWithValues: intent.map { (String($0.key), $0.value) })
        store.set(try? JSONEncoder().encode(raw), forKey: Self.intentKey)
    }
}
