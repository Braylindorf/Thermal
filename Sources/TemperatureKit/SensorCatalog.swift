import FanControlCore
import Foundation

/// Metadata resolved for an SMC temperature key on a given `HardwarePlatform`.
internal struct SensorDescriptor: Sendable, Equatable {
    let name: String
    let group: SensorGroup
    let isWellKnown: Bool
}

/// Platform-aware lookup table mapping Apple SMC temperature keys to human-readable
/// names and `SensorGroup` categories.
///
/// Sources consulted:
/// - exelban/stats (`Modules/Sensors/values.swift`, commit on master):
///   Apple Silicon M1/M2/M3/M4/M5 CPU/GPU/Memory/Airflow/NAND/Battery keys and Intel fallback keys.
/// - dkorunic/iSMC (`smc/sensors.go`, master):
///   Apple Silicon chassis/power/SSD/airflow/regulator keys (`TPMP`, `TPSP`, `TPDX`, `TMVR`, `TCHP`,
///   `TaLT`, `TaRT`, `TaLW`, `TaRW`, `TAOL`, `TH0a`, `TH0b`, `M1 Ultra` die-2 cores).
/// - acidanthera/VirtualSMC (`Docs/SMCSensorKeys.txt`, master):
///   Intel Mac SMC temperature keys (`TC*`, `TG*`, `TM*`, `TH*`, `TB*`, `TA*`, `Tp*`, `Ts*`, `TW0P`, `TL0P`).
/// - Empirical verification on MacBookPro18,3 (Apple M1 Pro, 10-core CPU, 16-core GPU):
///   Confirmed canonical calibrated core triplet keys (`Tp01`, `Tp05`, `Tp09`, `Tp0D`, `Tp0H`, `Tp0L`,
///   `Tp0P`, `Tp0T`, `Tp0X`, `Tp0b`), GPU dies (`Tg05`, `Tg0D`), memory (`Tm02`, `Tm06`), NAND (`TH0x`,
///   `TH0a`, `TH0b`), battery (`TB0T`, `TB1T`, `TB2T`), palm rest (`Ts0P`, `Ts1P` at ~31-34 C vs
///   internal `TS0P` at ~60 C), airflow (`TaLP`, `TaRF`, `TaLW`, `TaRW`), and ambient (`TAOL`).
internal enum SensorCatalog {
    private struct Entry: Sendable {
        let name: String
        let group: SensorGroup

        init(_ name: String, _ group: SensorGroup) {
            self.name = name
            self.group = group
        }
    }

    static func describe(key: String, platform: HardwarePlatform) -> SensorDescriptor {
        if let entry = lookupKnown(key: key, platform: platform) {
            return SensorDescriptor(name: entry.name, group: entry.group, isWellKnown: true)
        }
        return SensorDescriptor(name: "Sensor (\(key))", group: .other, isWellKnown: false)
    }

    private static func lookupKnown(key: String, platform: HardwarePlatform) -> Entry? {
        if !platform.isAppleSilicon {
            if let entry = intelExact[key] {
                return entry
            }
            if let entry = matchIntelPattern(key) {
                return entry
            }
            return nil
        }

        // 1. Exact chip variant overrides (e.g., M4 base vs M4 Pro/Max GPU keys, M1 Ultra die 2).
        if let variantMap = appleVariantOverrides[platform], let entry = variantMap[key] {
            return entry
        }

        // 2. Generation-specific Apple Silicon core/GPU/memory keys.
        if let familyMap = appleFamilyKeys[platform.family], let entry = familyMap[key] {
            return entry
        }

        // 3. Shared Apple Silicon board, storage, battery, power, airflow, and chassis sensors.
        return appleSharedKeys[key]
    }

    // MARK: - Apple Silicon: Variant-Specific Overrides

    private static let appleVariantOverrides: [HardwarePlatform: [String: Entry]] = [
        .m1Ultra: [
            "Tp29": Entry("Efficiency Core 3", .cpu),
            "Tp2T": Entry("Efficiency Core 4", .cpu),
            "Tp21": Entry("Performance Core 9", .cpu),
            "Tp25": Entry("Performance Core 10", .cpu),
            "Tp2D": Entry("Performance Core 11", .cpu),
            "Tp2H": Entry("Performance Core 12", .cpu),
            "Tp2L": Entry("Performance Core 13", .cpu),
            "Tp2P": Entry("Performance Core 14", .cpu),
            "Tp2X": Entry("Performance Core 15", .cpu),
            "Tp2b": Entry("Performance Core 16", .cpu),
        ],
        .m4: [
            "Tg0G": Entry("GPU 1", .gpu),
            "Tg0H": Entry("GPU 2", .gpu),
        ],
        .m4Pro: [
            "Tg1U": Entry("GPU 1", .gpu),
            "Tg1k": Entry("GPU 2", .gpu),
        ],
        .m4Max: [
            "Tg1U": Entry("GPU 1", .gpu),
            "Tg1k": Entry("GPU 2", .gpu),
        ],
        .m4Ultra: [
            "Tg1U": Entry("GPU 1", .gpu),
            "Tg1k": Entry("GPU 2", .gpu),
        ],
    ]

    // MARK: - Apple Silicon: Per-Generation Maps

    private static let appleFamilyKeys: [HardwarePlatform.Family: [String: Entry]] = [
        .m1: [
            // Efficiency cores (canonical calibrated keys from exelban/stats & iSMC)
            "Tp09": Entry("Efficiency Core 1", .cpu),
            "Tp0T": Entry("Efficiency Core 2", .cpu),
            // Performance cores
            "Tp01": Entry("Performance Core 1", .cpu),
            "Tp05": Entry("Performance Core 2", .cpu),
            "Tp0D": Entry("Performance Core 3", .cpu),
            "Tp0H": Entry("Performance Core 4", .cpu),
            "Tp0L": Entry("Performance Core 5", .cpu),
            "Tp0P": Entry("Performance Core 6", .cpu),
            "Tp0X": Entry("Performance Core 7", .cpu),
            "Tp0b": Entry("Performance Core 8", .cpu),
            // GPU dies
            "Tg05": Entry("GPU 1", .gpu),
            "Tg0D": Entry("GPU 2", .gpu),
            "Tg0L": Entry("GPU 3", .gpu),
            "Tg0T": Entry("GPU 4", .gpu),
            // Unified memory
            "Tm02": Entry("Memory 1", .memory),
            "Tm06": Entry("Memory 2", .memory),
            "Tm08": Entry("Memory 3", .memory),
            "Tm09": Entry("Memory 4", .memory),
        ],

        .m2: [
            // Efficiency cores
            "Tp1h": Entry("Efficiency Core 1", .cpu),
            "Tp1t": Entry("Efficiency Core 2", .cpu),
            "Tp1p": Entry("Efficiency Core 3", .cpu),
            "Tp1l": Entry("Efficiency Core 4", .cpu),
            // Performance cores
            "Tp01": Entry("Performance Core 1", .cpu),
            "Tp05": Entry("Performance Core 2", .cpu),
            "Tp09": Entry("Performance Core 3", .cpu),
            "Tp0D": Entry("Performance Core 4", .cpu),
            "Tp0X": Entry("Performance Core 5", .cpu),
            "Tp0b": Entry("Performance Core 6", .cpu),
            "Tp0f": Entry("Performance Core 7", .cpu),
            "Tp0j": Entry("Performance Core 8", .cpu),
            // GPU dies
            "Tg0f": Entry("GPU 1", .gpu),
            "Tg0j": Entry("GPU 2", .gpu),
        ],

        .m3: [
            // Efficiency cores
            "Te05": Entry("Efficiency Core 1", .cpu),
            "Te0L": Entry("Efficiency Core 2", .cpu),
            "Te0P": Entry("Efficiency Core 3", .cpu),
            "Te0S": Entry("Efficiency Core 4", .cpu),
            // Performance cores
            "Tf04": Entry("Performance Core 1", .cpu),
            "Tf09": Entry("Performance Core 2", .cpu),
            "Tf0A": Entry("Performance Core 3", .cpu),
            "Tf0B": Entry("Performance Core 4", .cpu),
            "Tf0D": Entry("Performance Core 5", .cpu),
            "Tf0E": Entry("Performance Core 6", .cpu),
            "Tf44": Entry("Performance Core 7", .cpu),
            "Tf49": Entry("Performance Core 8", .cpu),
            "Tf4A": Entry("Performance Core 9", .cpu),
            "Tf4B": Entry("Performance Core 10", .cpu),
            "Tf4D": Entry("Performance Core 11", .cpu),
            "Tf4E": Entry("Performance Core 12", .cpu),
            // GPU dies
            "Tf14": Entry("GPU 1", .gpu),
            "Tf18": Entry("GPU 2", .gpu),
            "Tf19": Entry("GPU 3", .gpu),
            "Tf1A": Entry("GPU 4", .gpu),
            "Tf24": Entry("GPU 5", .gpu),
            "Tf28": Entry("GPU 6", .gpu),
            "Tf29": Entry("GPU 7", .gpu),
            "Tf2A": Entry("GPU 8", .gpu),
        ],

        .m4: [
            // Efficiency cores
            "Te05": Entry("Efficiency Core 1", .cpu),
            "Te0S": Entry("Efficiency Core 2", .cpu),
            "Te09": Entry("Efficiency Core 3", .cpu),
            "Te0H": Entry("Efficiency Core 4", .cpu),
            // Performance cores
            "Tp01": Entry("Performance Core 1", .cpu),
            "Tp05": Entry("Performance Core 2", .cpu),
            "Tp09": Entry("Performance Core 3", .cpu),
            "Tp0D": Entry("Performance Core 4", .cpu),
            "Tp0V": Entry("Performance Core 5", .cpu),
            "Tp0Y": Entry("Performance Core 6", .cpu),
            "Tp0b": Entry("Performance Core 7", .cpu),
            "Tp0e": Entry("Performance Core 8", .cpu),
            // Shared M4 GPU dies (GPU 1 & 2 are selected via appleVariantOverrides)
            "Tg0K": Entry("GPU 3", .gpu),
            "Tg0L": Entry("GPU 4", .gpu),
            "Tg0d": Entry("GPU 5", .gpu),
            "Tg0e": Entry("GPU 6", .gpu),
            "Tg0j": Entry("GPU 7", .gpu),
            "Tg0k": Entry("GPU 8", .gpu),
            // Memory proximity
            "Tm0p": Entry("Memory Proximity 1", .memory),
            "Tm1p": Entry("Memory Proximity 2", .memory),
            "Tm2p": Entry("Memory Proximity 3", .memory),
        ],

        .m5: [
            // Super cores
            "Tp00": Entry("Super Core 1", .cpu),
            "Tp04": Entry("Super Core 2", .cpu),
            "Tp08": Entry("Super Core 3", .cpu),
            "Tp0C": Entry("Super Core 4", .cpu),
            "Tp0G": Entry("Super Core 5", .cpu),
            "Tp0K": Entry("Super Core 6", .cpu),
            // Performance cores
            "Tp0O": Entry("Performance Core 1", .cpu),
            "Tp0R": Entry("Performance Core 2", .cpu),
            "Tp0U": Entry("Performance Core 3", .cpu),
            "Tp0X": Entry("Performance Core 4", .cpu),
            "Tp0a": Entry("Performance Core 5", .cpu),
            "Tp0d": Entry("Performance Core 6", .cpu),
            "Tp0g": Entry("Performance Core 7", .cpu),
            "Tp0j": Entry("Performance Core 8", .cpu),
            "Tp0m": Entry("Performance Core 9", .cpu),
            "Tp0p": Entry("Performance Core 10", .cpu),
            "Tp0u": Entry("Performance Core 11", .cpu),
            "Tp0y": Entry("Performance Core 12", .cpu),
            // GPU dies
            "Tg0U": Entry("GPU 1", .gpu),
            "Tg0X": Entry("GPU 2", .gpu),
            "Tg0d": Entry("GPU 3", .gpu),
            "Tg0g": Entry("GPU 4", .gpu),
            "Tg0j": Entry("GPU 5", .gpu),
            "Tg1Y": Entry("GPU 6", .gpu),
            "Tg1c": Entry("GPU 7", .gpu),
            "Tg1g": Entry("GPU 8", .gpu),
        ],
    ]

    // MARK: - Apple Silicon: Shared Chassis, Storage, Battery, Power, Airflow

    private static let appleSharedKeys: [String: Entry] = [
        // CPU thermal assembly
        "TCHP": Entry("CPU Heatpipe", .cpu),

        // Storage (NAND)
        "TH0x": Entry("SSD", .storage),
        "TH0a": Entry("SSD Sensor A", .storage),
        "TH0b": Entry("SSD Sensor B", .storage),
        "TH1a": Entry("SSD 2 Sensor A", .storage),
        "TH1b": Entry("SSD 2 Sensor B", .storage),

        // Battery
        "TB0T": Entry("Battery", .battery),
        "TB1T": Entry("Battery Sensor 1", .battery),
        "TB2T": Entry("Battery Sensor 2", .battery),

        // Power / VRMs
        "TPMP": Entry("Power Management", .power),
        "TPSP": Entry("Power Supply", .power),
        "TPSD": Entry("Power Supply Diode", .power),
        "TPDX": Entry("Power Delivery", .power),
        "TMVR": Entry("Memory Regulator", .power),

        // Airflow & Ambient
        "TaLP": Entry("Airflow Left", .airflow),
        "TaRF": Entry("Airflow Right", .airflow),
        "TaLW": Entry("Airflow Left Wall", .airflow),
        "TaRW": Entry("Airflow Right Wall", .airflow),
        "TaFL": Entry("Airflow Front Left", .airflow),
        "TaFR": Entry("Airflow Front Right", .airflow),
        "TaRL": Entry("Airflow Rear Left", .airflow),
        "TaRR": Entry("Airflow Rear Right", .airflow),
        "TAOL": Entry("Ambient", .airflow),

        // Enclosure & Peripherals (well-known, grouped under .other)
        "Ts0P": Entry("Palm Rest Left", .other),
        "Ts1P": Entry("Palm Rest Right", .other),
        "TW0P": Entry("Wi-Fi", .other),
        "TaLT": Entry("Thunderbolt Left", .other),
        "TaRT": Entry("Thunderbolt Right", .other),
        "TTLD": Entry("Thunderbolt Left", .other),
        "TTRD": Entry("Thunderbolt Right", .other),
        "TL0P": Entry("Display", .other),
    ]

    // MARK: - Intel Fallback

    private static let intelExact: [String: Entry] = [
        // CPU
        "TC0D": Entry("CPU Diode", .cpu),
        "TC0E": Entry("CPU Diode Virtual", .cpu),
        "TC0F": Entry("CPU Diode Filtered", .cpu),
        "TC0H": Entry("CPU Heatsink", .cpu),
        "TC0P": Entry("CPU Proximity", .cpu),
        "TCAD": Entry("CPU Package", .cpu),
        "TCXC": Entry("CPU Core Max", .cpu),
        "TCXc": Entry("CPU Core Max", .cpu),
        "TCAC": Entry("CPU A Die", .cpu),
        "TCBC": Entry("CPU B Die", .cpu),
        "TCAH": Entry("CPU A Heatsink", .cpu),
        "TCBH": Entry("CPU B Heatsink", .cpu),
        "TCHP": Entry("CPU Heatpipe", .cpu),

        // GPU
        "TCGC": Entry("Intel GPU", .gpu),
        "TG0D": Entry("GPU Diode", .gpu),
        "TG1D": Entry("GPU 2 Diode", .gpu),
        "TGDD": Entry("AMD Radeon GPU", .gpu),
        "TG0H": Entry("GPU Heatsink", .gpu),
        "TG0P": Entry("GPU Proximity", .gpu),
        "TG0M": Entry("GPU Memory", .gpu),

        // Memory
        "TM0P": Entry("Memory Proximity", .memory),
        "TM0S": Entry("Memory Slot", .memory),
        "TMVR": Entry("Memory Regulator", .memory),
        "TMA1": Entry("Memory Riser A Slot 1", .memory),
        "TMA2": Entry("Memory Riser A Slot 2", .memory),
        "TMA3": Entry("Memory Riser A Slot 3", .memory),
        "TMA4": Entry("Memory Riser A Slot 4", .memory),
        "TMB1": Entry("Memory Riser B Slot 1", .memory),
        "TMB2": Entry("Memory Riser B Slot 2", .memory),
        "TMB3": Entry("Memory Riser B Slot 3", .memory),
        "TMB4": Entry("Memory Riser B Slot 4", .memory),

        // Storage
        "TH0x": Entry("SSD", .storage),
        "TH0a": Entry("SSD Sensor A", .storage),
        "TH0b": Entry("SSD Sensor B", .storage),
        "TH0P": Entry("Drive Bay Proximity", .storage),

        // Battery
        "TB0T": Entry("Battery", .battery),
        "TB1T": Entry("Battery Sensor 1", .battery),
        "TB2T": Entry("Battery Sensor 2", .battery),
        "TB3T": Entry("Battery Ambient", .battery),

        // Power
        "Tp0P": Entry("Powerboard", .power),
        "Tp0C": Entry("Power Supply", .power),
        "Tp0D": Entry("Power Supply Diode", .power),
        "Tp1P": Entry("Power Supply Proximity", .power),
        "TPMP": Entry("Power Management", .power),
        "TPSP": Entry("Power Supply", .power),

        // Airflow & Ambient
        "TA0P": Entry("Ambient", .airflow),
        "TA1P": Entry("Ambient 2", .airflow),
        "TA0V": Entry("Ambient Virtual", .airflow),
        "Ta0P": Entry("DC-In Airflow", .airflow),

        // Chassis & Peripherals
        "Ts0P": Entry("Palm Rest Left", .other),
        "Ts1P": Entry("Palm Rest Right", .other),
        "Tm0P": Entry("Mainboard", .other),
        "TW0P": Entry("Wi-Fi", .other),
        "TL0P": Entry("Display", .other),
        "TTLD": Entry("Thunderbolt Left", .other),
        "TTRD": Entry("Thunderbolt Right", .other),
        "TN0D": Entry("Northbridge Diode", .other),
        "TN0H": Entry("Northbridge Heatsink", .other),
        "TN0P": Entry("Northbridge Proximity", .other),
    ]

    private static func matchIntelPattern(_ key: String) -> Entry? {
        let bytes = Array(key.utf8)
        guard bytes.count == 4, bytes[0] == UInt8(ascii: "T") else { return nil }
        let c1 = bytes[1]
        let c2 = bytes[2]
        let c3 = bytes[3]

        guard c2 >= UInt8(ascii: "0"), c2 <= UInt8(ascii: "9") else { return nil }
        let oneBasedIndex = Int(c2 - UInt8(ascii: "0")) + 1

        switch (c1, c3) {
        case (UInt8(ascii: "C"), UInt8(ascii: "C")), (UInt8(ascii: "C"), UInt8(ascii: "c")):
            return Entry("CPU Core \(oneBasedIndex)", .cpu)
        case (UInt8(ascii: "H"), UInt8(ascii: "A")):
            return Entry("Drive \(oneBasedIndex) A", .storage)
        case (UInt8(ascii: "H"), UInt8(ascii: "B")):
            return Entry("Drive \(oneBasedIndex) B", .storage)
        case (UInt8(ascii: "H"), UInt8(ascii: "C")):
            return Entry("Drive \(oneBasedIndex) C", .storage)
        case (UInt8(ascii: "h"), UInt8(ascii: "H")):
            return Entry("Heatpipe \(oneBasedIndex)", .airflow)
        case (UInt8(ascii: "A"), UInt8(ascii: "P")):
            return Entry("Ambient \(oneBasedIndex)", .airflow)
        case (UInt8(ascii: "I"), UInt8(ascii: "P")):
            return Entry("Thunderbolt \(oneBasedIndex)", .other)
        case (UInt8(ascii: "Z"), UInt8(ascii: "C")):
            return Entry("Thermal Zone \(oneBasedIndex)", .other)
        default:
            return nil
        }
    }
}
