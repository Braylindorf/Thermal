import FanControlCore
import Foundation

/// Discovers and polls temperature sensors from an `SMCReading` source.
///
/// Key enumeration (`allKeys()`) is performed once and cached as a pre-sorted
/// list of valid temperature sensors so steady-state polling (`readTemperatures()`)
/// only reads known-valid sensor keys with minimal allocations.
public final class SMCTemperatureMonitor: TemperatureMonitoring, @unchecked Sendable {
    /// Minimum plausible reading in Celsius (filters 0.0 and negative sentinel values).
    public static let minPlausibleCelsius: Double = FanSafetyLimits.minPlausibleCelsius
    /// Maximum plausible reading in Celsius (filters 127-129 C disconnected sentinels
    /// while preserving hot Silicon/Intel core peaks under heavy load).
    public static let maxPlausibleCelsius: Double = FanSafetyLimits.maxPlausibleCelsius

    private struct DiscoveredSensor: Sendable {
        let key: String
        let name: String
        let group: SensorGroup
        let isWellKnown: Bool
    }

    /// The discovered sensors, plus the well-known ones on their own so a subset poll
    /// doesn't have to filter the full list every time.
    private struct SensorSet: Sendable {
        let all: [DiscoveredSensor]
        let wellKnown: [DiscoveredSensor]

        init(_ all: [DiscoveredSensor]) {
            self.all = all
            self.wellKnown = all.filter(\.isWellKnown)
        }
    }

    private let reader: any SMCReading
    private let platform: HardwarePlatform
    private let lock = NSLock()
    /// `nil` until initial discovery runs; non-nil (possibly empty) thereafter.
    private var cachedSensors: SensorSet?

    public convenience init(reader: any SMCReading) {
        self.init(reader: reader, platform: .current)
    }

    public init(reader: any SMCReading, platform: HardwarePlatform) {
        self.reader = reader
        self.platform = platform
    }

    /// Reads current temperatures in a stable order: `SensorGroup.allCases` order,
    /// then natural-sorted by sensor name (with SMC key as a deterministic tie-breaker).
    ///
    /// Never throws; returns `[]` if no readable sensors exist. Implausible readings
    /// at read time are omitted.
    public func readTemperatures() -> [TemperatureReading] {
        readTemperatures(wellKnownOnly: false)
    }

    /// With `wellKnownOnly`, polls only sensors with a known friendly name (a handful, against
    /// a couple of hundred on recent Macs). Falls back to polling every sensor when none is
    /// well known or none of them is readable right now, so the hottest well-known reading
    /// (or, failing that, the hottest reading) is the same as a full read's. Discovery, the
    /// first time, still reads every key once.
    public func readTemperatures(wellKnownOnly: Bool) -> [TemperatureReading] {
        guard let existing = loadCachedSensors() else {
            let initial = discoverAndReadInitial()
            guard wellKnownOnly else { return initial }
            let known = initial.filter(\.isWellKnown)
            return known.isEmpty ? initial : known
        }
        if wellKnownOnly && !existing.wellKnown.isEmpty {
            let known = poll(sensors: existing.wellKnown)
            if !known.isEmpty { return known }
        }
        return poll(sensors: existing.all)
    }

    /// Re-enumerates SMC keys and rebuilds the cached sensor list on demand.
    public func rediscover() {
        lock.lock()
        defer { lock.unlock() }
        let (sensors, _) = performDiscoveryUnlocked()
        cachedSensors = SensorSet(sensors)
    }

    // MARK: - Discovery & Filtering

    private func loadCachedSensors() -> SensorSet? {
        lock.lock()
        defer { lock.unlock() }
        return cachedSensors
    }

    private func discoverAndReadInitial() -> [TemperatureReading] {
        lock.lock()
        if let existing = cachedSensors {
            lock.unlock()
            return poll(sensors: existing.all)
        }
        let (sensors, initialReadings) = performDiscoveryUnlocked()
        cachedSensors = SensorSet(sensors)
        lock.unlock()
        return initialReadings
    }

    private func poll(sensors: [DiscoveredSensor]) -> [TemperatureReading] {
        guard !sensors.isEmpty else { return [] }
        var readings: [TemperatureReading] = []
        readings.reserveCapacity(sensors.count)
        for sensor in sensors {
            guard let celsius = readPlausibleCelsius(for: sensor.key) else {
                continue
            }
            readings.append(
                TemperatureReading(
                    id: sensor.key,
                    name: sensor.name,
                    group: sensor.group,
                    celsius: celsius,
                    isWellKnown: sensor.isWellKnown
                )
            )
        }
        return readings
    }

    private func performDiscoveryUnlocked() -> ([DiscoveredSensor], [TemperatureReading]) {
        let allKeys = reader.allKeys()
        guard !allKeys.isEmpty else {
            return ([], [])
        }

        var seen = Set<String>()
        var discovered: [(sensor: DiscoveredSensor, initialCelsius: Double)] = []

        for key in allKeys {
            guard Self.isTemperatureKeyName(key), seen.insert(key).inserted else {
                continue
            }
            guard let celsius = readPlausibleCelsius(for: key) else {
                continue
            }
            let descriptor = SensorCatalog.describe(key: key, platform: platform)
            let sensor = DiscoveredSensor(
                key: key,
                name: descriptor.name,
                group: descriptor.group,
                isWellKnown: descriptor.isWellKnown
            )
            discovered.append((sensor, celsius))
        }

        discovered.sort { lhs, rhs in
            Self.compareSensors(lhs.sensor, rhs.sensor)
        }

        let sensors = discovered.map(\.sensor)
        let readings = discovered.map { item in
            TemperatureReading(
                id: item.sensor.key,
                name: item.sensor.name,
                group: item.sensor.group,
                celsius: item.initialCelsius,
                isWellKnown: item.sensor.isWellKnown
            )
        }
        return (sensors, readings)
    }

    private func readPlausibleCelsius(for key: String) -> Double? {
        guard let value = reader.readValue(key),
              Self.isTemperatureDataType(value.dataType),
              let celsius = value.doubleValue,
              Self.isPlausibleTemperature(celsius) else {
            return nil
        }
        return celsius
    }

    internal static func isTemperatureKeyName(_ key: String) -> Bool {
        let utf8 = key.utf8
        guard utf8.count == 4, utf8.first == UInt8(ascii: "T") else {
            return false
        }
        return utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
    }

    internal static func isTemperatureDataType(_ dataType: String) -> Bool {
        // Apple Silicon uses 32-bit IEEE float ("flt "); Intel Macs use signed 7.8 fixed-point ("sp78").
        // Rejecting integer/flag/fpe2 types prevents false positives on SMC config/filter-coeff keys.
        dataType == "flt " || dataType == "sp78"
    }

    internal static func isPlausibleTemperature(_ celsius: Double) -> Bool {
        celsius.isFinite && celsius >= minPlausibleCelsius && celsius <= maxPlausibleCelsius
    }

    private static let groupRank: [SensorGroup: Int] = {
        Dictionary(uniqueKeysWithValues: SensorGroup.allCases.enumerated().map { ($1, $0) })
    }()

    private static func compareSensors(_ lhs: DiscoveredSensor, _ rhs: DiscoveredSensor) -> Bool {
        let lhsRank = groupRank[lhs.group] ?? Int.max
        let rhsRank = groupRank[rhs.group] ?? Int.max
        if lhsRank != rhsRank {
            return lhsRank < rhsRank
        }
        let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
        if nameOrder != .orderedSame {
            return nameOrder == .orderedAscending
        }
        return lhs.key < rhs.key
    }
}
