import Foundation
import FanControlCore

/// Where the app keeps its intent and settings. The real app uses its own UserDefaults
/// domain; the demo and the tests use memory only, so they never touch the real preferences.
public protocol PreferenceStore: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
}

/// The app's own UserDefaults domain (`dev.braylin.MacFanControl`), nothing else.
public final class UserDefaultsPreferenceStore: PreferenceStore {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The real app's domain. Inside the bundled app this is `.standard`; when the executable
    /// runs unbundled (e.g. `swift run MacFanControl`) it still writes to the app's domain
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

/// The user's wish for one fan. Kept separately from what the hardware reports.
public enum FanMode: Codable, Equatable, Sendable {
    case auto
    case custom(rpm: Int)

    public var isCustom: Bool {
        if case .custom = self { return true }
        return false
    }

    public var customRPM: Int? {
        if case .custom(let rpm) = self { return rpm }
        return nil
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
        case .temperature: return "Hottest temperature"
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
    public var unit: TemperatureUnit
    public var showAllSensors: Bool

    public init(
        restoreOnLaunch: Bool = true, readout: MenuBarReadout = .iconOnly,
        unit: TemperatureUnit = .localeDefault, showAllSensors: Bool = false
    ) {
        self.restoreOnLaunch = restoreOnLaunch
        self.readout = readout
        self.unit = unit
        self.showAllSensors = showAllSensors
    }

    // Tolerant decoding: a missing key falls back to its default instead of losing everything.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        restoreOnLaunch = (try? c.decodeIfPresent(Bool.self, forKey: .restoreOnLaunch)) ?? d.restoreOnLaunch
        readout = (try? c.decodeIfPresent(MenuBarReadout.self, forKey: .readout)) ?? d.readout
        unit = (try? c.decodeIfPresent(TemperatureUnit.self, forKey: .unit)) ?? d.unit
        showAllSensors = (try? c.decodeIfPresent(Bool.self, forKey: .showAllSensors)) ?? d.showAllSensors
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
              let raw = try? JSONDecoder().decode([String: FanMode].self, from: data) else { return [:] }
        var result: [Int: FanMode] = [:]
        for (key, mode) in raw {
            if let index = Int(key) { result[index] = mode }
        }
        return result
    }

    func save(_ intent: [Int: FanMode]) {
        let raw = Dictionary(uniqueKeysWithValues: intent.map { (String($0.key), $0.value) })
        store.set(try? JSONEncoder().encode(raw), forKey: Self.intentKey)
    }
}
