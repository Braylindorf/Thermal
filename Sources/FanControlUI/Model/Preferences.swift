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
        groups = Self.availableGroups(CurveSensor.defaultGroupChoices, present: readings.isEmpty ? nil : Set(readings.lazy.map(\.group)),
                                      selected: selected) { choice in
            if case .group(let group) = choice { return group }
            return nil
        }
        let named = readings.filter(\.isWellKnown)
        sensors = named.map { .sensor(id: $0.id, name: $0.name) }

        // A menu without its own selection in it shows blank.
        if case .sensor(let id, _) = selected {
            if let index = named.firstIndex(where: { $0.id == id }) {
                sensors[index] = selected // possibly saved under an earlier name
            } else {
                sensors.append(selected)
            }
        }
    }

    static func availableGroups<Choice: Equatable>(
        _ choices: [Choice], present: Set<SensorGroup>?, selected: Choice,
        groupFor: (Choice) -> SensorGroup?
    ) -> [Choice] {
        var available = choices.filter { choice in
            guard let present, let group = groupFor(choice) else { return true }
            return present.contains(group) || choice == selected
        }
        if groupFor(selected) != nil && !available.contains(selected) { available.append(selected) }
        return available
    }
}

/// One control point on a fan speed curve: temperature in °C and speed across the fan's rated
/// range (`0` = rated minimum RPM, `1` = rated maximum RPM).
public struct CurvePoint: Codable, Equatable, Hashable, Sendable {
    public var tempC: Double
    /// Fraction of the fan's rated speed range (`0` = rated min, `1` = rated max).
    public var speedFraction: Double

    public init(tempC: Double, speedFraction: Double) {
        let clampedT = min(max(tempC.isFinite ? tempC : SensorCurve.minAllowedTempC,
                               SensorCurve.minAllowedTempC),
                           SensorCurve.maxAllowedTempC)
        let clampedF = min(max(speedFraction.isFinite ? speedFraction : 0, 0), 1)
        self.tempC = clampedT.rounded()
        self.speedFraction = (clampedF * 100).rounded() / 100
    }
}

/// Piecewise-linear temperature-to-RPM fan curve bounded to a fan's rated range.
public struct SensorCurve: Codable, Equatable, Sendable {
    public static let minAllowedTempC: Double = 30
    public static let maxAllowedTempC: Double = 100
    public static let minimumSpanC: Double = 5
    public static let minPoints: Int = 2
    public static let maxPoints: Int = 5
    /// Minimum RPM delta before sending an intermediate update, preventing audible hunting.
    public static let hysteresisRPM: Int = 75

    public var sensor: CurveSensor
    /// Control points ordered from lowest to highest temperature (`2...5` points).
    /// Temperatures are separated by at least `minimumSpanC` and speeds are non-decreasing.
    public var points: [CurvePoint]

    /// Temperature (°C) of the first control point.
    public var minTempC: Double { points.first?.tempC ?? 55 }
    /// Temperature (°C) of the last control point.
    public var maxTempC: Double { points.last?.tempC ?? 90 }

    /// A balanced 3-point starter curve: quiet idle floor, gentle mid-load ramp, full cooling under peak load.
    public static func recommended(sensor: CurveSensor = .group(.cpu)) -> SensorCurve {
        SensorCurve(sensor: sensor, points: [
            CurvePoint(tempC: 45, speedFraction: 0.0),
            CurvePoint(tempC: 70, speedFraction: 0.35),
            CurvePoint(tempC: 88, speedFraction: 1.0),
        ])
    }

    public init(sensor: CurveSensor = .group(.cpu), minTempC: Double = 55, maxTempC: Double = 90) {
        self.sensor = sensor
        let clampedMin = min(max(minTempC.isFinite ? minTempC : 55, Self.minAllowedTempC),
                             Self.maxAllowedTempC - Self.minimumSpanC).rounded()
        let clampedMax = min(max(maxTempC.isFinite ? maxTempC : 90, clampedMin + Self.minimumSpanC),
                             Self.maxAllowedTempC).rounded()
        self.points = [
            CurvePoint(tempC: clampedMin, speedFraction: 0),
            CurvePoint(tempC: clampedMax, speedFraction: 1),
        ]
    }

    public init(sensor: CurveSensor = .group(.cpu), points: [CurvePoint]) {
        self.sensor = sensor
        self.points = Self.sanitize(points)
    }

    private enum CodingKeys: String, CodingKey {
        case sensor, points, minTempC, maxTempC
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let sensor = try c.decode(CurveSensor.self, forKey: .sensor)
        if let decodedPoints = try c.decodeIfPresent([CurvePoint].self, forKey: .points),
           decodedPoints.count >= Self.minPoints {
            self.init(sensor: sensor, points: decodedPoints)
        } else {
            self.init(sensor: sensor,
                      minTempC: try c.decode(Double.self, forKey: .minTempC),
                      maxTempC: try c.decode(Double.self, forKey: .maxTempC))
        }
    }

    private var isLegacyLinearTwoPoint: Bool {
        points.count == 2 && points[0].speedFraction == 0 && points[1].speedFraction == 1
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sensor, forKey: .sensor)
        try c.encode(minTempC, forKey: .minTempC)
        try c.encode(maxTempC, forKey: .maxTempC)
        if !isLegacyLinearTwoPoint {
            try c.encode(points, forKey: .points)
        }
    }

    /// Moves one control point, pushing neighboring points in temperature or speed as needed
    /// so the curve stays strictly ordered in temperature and non-decreasing in speed.
    public mutating func movePoint(at index: Int, tempC: Double, speedFraction: Double) {
        guard points.indices.contains(index) else { return }
        let lowerT = Self.minAllowedTempC + Double(index) * Self.minimumSpanC
        let upperT = Self.maxAllowedTempC - Double(points.count - 1 - index) * Self.minimumSpanC
        let targetT = min(max((tempC.isFinite ? tempC : points[index].tempC).rounded(), lowerT), upperT)
        let targetF = CurvePoint(tempC: targetT, speedFraction: speedFraction).speedFraction

        points[index] = CurvePoint(tempC: targetT, speedFraction: targetF)
        if index > 0 {
            for i in stride(from: index - 1, through: 0, by: -1) {
                let t = min(points[i].tempC, points[i + 1].tempC - Self.minimumSpanC)
                let f = min(points[i].speedFraction, points[i + 1].speedFraction)
                points[i] = CurvePoint(tempC: t, speedFraction: f)
            }
        }
        if index + 1 < points.count {
            for i in (index + 1)..<points.count {
                let t = max(points[i].tempC, points[i - 1].tempC + Self.minimumSpanC)
                let f = max(points[i].speedFraction, points[i - 1].speedFraction)
                points[i] = CurvePoint(tempC: t, speedFraction: f)
            }
        }
    }

    /// Inserts a new control point near `tempC` if fewer than `maxPoints` exist and there is room
    /// between adjacent points. Returns the inserted index, or nil if no point could be added.
    @discardableResult
    public mutating func addPoint(tempC: Double, speedFraction: Double? = nil) -> Int? {
        guard points.count < Self.maxPoints, tempC.isFinite else { return nil }
        let desiredT = min(max(tempC.rounded(), Self.minAllowedTempC), Self.maxAllowedTempC)
        let insertAt = points.firstIndex(where: { $0.tempC > desiredT }) ?? points.count

        let minT = insertAt > 0 ? points[insertAt - 1].tempC + Self.minimumSpanC : Self.minAllowedTempC
        let maxT = insertAt < points.count ? points[insertAt].tempC - Self.minimumSpanC : Self.maxAllowedTempC
        guard minT <= maxT else { return nil }
        let placedT = min(max(desiredT, minT), maxT)

        let minF = insertAt > 0 ? points[insertAt - 1].speedFraction : 0
        let maxF = insertAt < points.count ? points[insertAt].speedFraction : 1
        let rawF = speedFraction ?? self.speedFraction(forCelsius: placedT)
        let placedF = min(max(rawF.isFinite ? rawF : minF, minF), maxF)

        points.insert(CurvePoint(tempC: placedT, speedFraction: placedF), at: insertAt)
        return insertAt
    }

    /// Removes the control point at `index` when more than `minPoints` remain.
    @discardableResult
    public mutating func removePoint(at index: Int) -> Bool {
        guard points.count > Self.minPoints, points.indices.contains(index) else { return false }
        points.remove(at: index)
        return true
    }

    /// Moves the start of the ramp, pushing later points up when they would get too close.
    public mutating func setStart(_ celsius: Double) {
        movePoint(at: 0, tempC: celsius, speedFraction: points[0].speedFraction)
    }

    /// Moves full speed, pushing earlier points down when they would get too close.
    public mutating func setFull(_ celsius: Double) {
        let last = points.count - 1
        movePoint(at: last, tempC: celsius, speedFraction: points[last].speedFraction)
    }

    /// Speed fraction (`0...1`) prescribed by this curve at `celsius`.
    public func speedFraction(forCelsius celsius: Double) -> Double {
        guard celsius.isFinite, let first = points.first, let last = points.last else { return 0 }
        if celsius <= first.tempC { return first.speedFraction }
        if celsius >= last.tempC { return last.speedFraction }
        for i in 0..<(points.count - 1) {
            let p0 = points[i]
            let p1 = points[i + 1]
            if celsius <= p1.tempC {
                let span = max(1, p1.tempC - p0.tempC)
                let t = min(1, max(0, (celsius - p0.tempC) / span))
                return p0.speedFraction + t * (p1.speedFraction - p0.speedFraction)
            }
        }
        return last.speedFraction
    }

    /// Converts a `0...1` speed fraction into the exact snapped, hardware-clamped RPM for `fan`.
    public func rpm(forFraction fraction: Double, fan: FanReading) -> Int? {
        guard fan.hasValidRange, fraction.isFinite else { return nil }
        let clamped = min(1, max(0, fraction))
        if clamped <= 0 { return fan.clampedRPM(fan.minRPM) }
        if clamped >= 1 { return fan.clampedRPM(fan.maxRPM) }
        let raw = fan.minRPM + clamped * (fan.maxRPM - fan.minRPM)
        let snapped = (raw / 25).rounded() * 25
        return fan.clampedRPM(snapped)
    }

    /// Computes the desired RPM for a measured temperature, snapped to a 25 RPM grid
    /// and clamped to the fan's hardware-rated bounds.
    public func targetRPM(forCelsius celsius: Double, fan: FanReading) -> Int? {
        guard fan.hasValidRange, celsius.isFinite else { return nil }
        return rpm(forFraction: speedFraction(forCelsius: celsius), fan: fan)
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

    private static func sanitize(_ raw: [CurvePoint]) -> [CurvePoint] {
        guard raw.count >= minPoints else {
            return [CurvePoint(tempC: 55, speedFraction: 0), CurvePoint(tempC: 90, speedFraction: 1)]
        }
        var sorted = raw.prefix(maxPoints)
            .map { CurvePoint(tempC: $0.tempC, speedFraction: $0.speedFraction) }
            .sorted { $0.tempC < $1.tempC }

        // Forward pass: keep ascending temperature gaps and non-decreasing speed.
        for i in 1..<sorted.count {
            let t = max(sorted[i].tempC, sorted[i - 1].tempC + minimumSpanC)
            let f = max(sorted[i].speedFraction, sorted[i - 1].speedFraction)
            sorted[i] = CurvePoint(tempC: t, speedFraction: f)
        }
        // Backward pass: pull back inside maxAllowedTempC while keeping minimumSpanC.
        if let last = sorted.last, last.tempC > maxAllowedTempC {
            sorted[sorted.count - 1] = CurvePoint(tempC: maxAllowedTempC, speedFraction: last.speedFraction)
        }
        for i in stride(from: sorted.count - 2, through: 0, by: -1) {
            let maxT = sorted[i + 1].tempC - minimumSpanC
            if sorted[i].tempC > maxT {
                sorted[i] = CurvePoint(tempC: maxT, speedFraction: sorted[i].speedFraction)
            }
        }
        // Final forward clamp in case backward pass hit minAllowedTempC.
        for i in 0..<sorted.count {
            let minT = i == 0 ? minAllowedTempC : sorted[i - 1].tempC + minimumSpanC
            let t = min(max(sorted[i].tempC, minT), maxAllowedTempC - Double(sorted.count - 1 - i) * minimumSpanC)
            let f = i == 0 ? sorted[i].speedFraction : max(sorted[i].speedFraction, sorted[i - 1].speedFraction)
            sorted[i] = CurvePoint(tempC: t, speedFraction: f)
        }
        return sorted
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
