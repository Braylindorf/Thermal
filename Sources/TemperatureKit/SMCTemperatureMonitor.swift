import FanControlCore
import Foundation

/// Discovers and polls temperature sensors from an `SMCReading` source.
///
/// The SMC's keys are listed once and the sensors found among them cached as a pre-sorted
/// list, so steady-state polling (`readTemperatures()`) only reads known-valid sensor keys
/// with minimal allocations. At growing intervals a poll also asks for the temperature keys
/// that have given no plausible reading yet, and lists the keys again if some were left out.
/// A sensor joins the list for good, in its sorted place, once it has answered.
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
    /// Monotonic seconds, replaceable in tests.
    private let now: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var sensors = SensorSet([])
    /// Every temperature key listed so far, and those of them that aren't a sensor yet. Some
    /// never will be: Macs list keys for sensors they don't have.
    private var listedKeys = Set<String>()
    private var awaitedKeys: [String] = []
    /// How many keys of any kind the longest list had.
    private var listLength = 0

    /// An SMC or sensor that isn't answering yet (at login, say) usually does within seconds,
    /// but one that never will shouldn't cost hundreds of calls on every poll.
    private var lookDelay = firstDelay
    private var nextLook = -TimeInterval.infinity
    /// Listing takes a couple of thousand calls, so a list that stays incomplete is read
    /// less often still.
    private var listingDelay = firstDelay
    private var nextListing = -TimeInterval.infinity

    private static let firstDelay: TimeInterval = 2
    private static let longestLookDelay: TimeInterval = 30
    private static let longestListingDelay: TimeInterval = 600

    public convenience init(reader: any SMCReading) {
        self.init(reader: reader, platform: .current)
    }

    public convenience init(reader: any SMCReading, platform: HardwarePlatform) {
        self.init(reader: reader, platform: platform, now: { ProcessInfo.processInfo.systemUptime })
    }

    init(reader: any SMCReading, platform: HardwarePlatform, now: @escaping @Sendable () -> TimeInterval) {
        self.reader = reader
        self.platform = platform
        self.now = now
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
    /// (or, failing that, the hottest reading) is the same as a full read's. Looking for
    /// sensors covers every key either way.
    public func readTemperatures(wellKnownOnly: Bool) -> [TemperatureReading] {
        let (sensors, fresh) = lock.withLock { () -> (SensorSet, [String: Double]) in
            let fresh = now() >= nextLook ? lookForSensors() : [:]
            return (self.sensors, fresh)
        }
        if wellKnownOnly {
            let known = poll(sensors.wellKnown, fresh: fresh)
            if !known.isEmpty { return known }
        }
        return poll(sensors.all, fresh: fresh)
    }

    /// Forgets every sensor and looks for them anew.
    public func rediscover() {
        lock.withLock {
            sensors = SensorSet([])
            listedKeys = []
            awaitedKeys = []
            listLength = 0
            lookDelay = Self.firstDelay
            listingDelay = Self.firstDelay
            nextListing = -.infinity
            _ = lookForSensors()
        }
    }

    // MARK: - Discovery & Filtering

    /// Asks every awaited key, adds those that turn out to be sensors and returns what they
    /// read. Call with the lock held.
    private func lookForSensors() -> [String: Double] {
        listKeysIfIncomplete()
        var found: [String: Double] = [:]
        awaitedKeys.removeAll { key in
            guard let value = reader.readValue(key) else { return false }
            guard Self.isTemperatureDataType(value.dataType) else { return true }
            guard let celsius = Self.plausibleCelsius(value) else { return false }
            found[key] = celsius
            return true
        }
        if !found.isEmpty {
            let new = found.keys.map { key in
                let descriptor = SensorCatalog.describe(key: key, platform: platform)
                return DiscoveredSensor(key: key, name: descriptor.name, group: descriptor.group,
                                        isWellKnown: descriptor.isWellKnown)
            }
            sensors = SensorSet((sensors.all + new).sorted(by: Self.compareSensors))
            // Others may be about to wake up too.
            lookDelay = Self.firstDelay
        }
        nextLook = now() + lookDelay
        lookDelay = min(lookDelay * 2, Self.longestLookDelay)
        return found
    }

    /// `allKeys()` leaves out the keys it couldn't get, which only the SMC's own count reveals.
    private func listKeysIfIncomplete() {
        guard now() >= nextListing,
              listLength == 0 || Double(listLength) < reader.readValue("#KEY")?.doubleValue ?? 0 else { return }
        let keys = reader.allKeys()
        // Finding none at all is quick, so that is simply repeated with the next look.
        guard !keys.isEmpty else { return }
        for key in keys where Self.isTemperatureKeyName(key) && listedKeys.insert(key).inserted {
            awaitedKeys.append(key)
        }
        listLength = max(listLength, keys.count)
        nextListing = now() + listingDelay
        listingDelay = min(listingDelay * 2, Self.longestListingDelay)
    }

    private func poll(_ sensors: [DiscoveredSensor], fresh: [String: Double]) -> [TemperatureReading] {
        sensors.compactMap { sensor in
            guard let celsius = fresh[sensor.key] ?? reader.readValue(sensor.key).flatMap(Self.plausibleCelsius) else {
                return nil
            }
            return TemperatureReading(id: sensor.key, name: sensor.name, group: sensor.group,
                                      celsius: celsius, isWellKnown: sensor.isWellKnown)
        }
    }

    private static func plausibleCelsius(_ value: SMCValue) -> Double? {
        guard isTemperatureDataType(value.dataType), let celsius = value.doubleValue,
              isPlausibleTemperature(celsius) else { return nil }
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
