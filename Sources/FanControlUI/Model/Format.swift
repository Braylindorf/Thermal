import Foundation
import FanControlCore

/// Number formatting shared by the panel and the menu bar.
enum Format {
    private static let grouped: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        return f
    }()

    static func isPlausibleRPM(_ value: Double) -> Bool {
        (0...FanSafetyLimits.implausibleMaxRPM).contains(value)
    }

    static func peakRPM(in fans: [FanReading]) -> Double? {
        fans.lazy.map(\.currentRPM).filter(isPlausibleRPM).max()
    }

    /// "2,145"
    static func rpm(_ value: Double) -> String {
        guard isPlausibleRPM(value) else { return "—" }
        let whole = Int(value.rounded())
        return grouped.string(from: NSNumber(value: whole)) ?? "\(whole)"
    }

    static func rpm(_ value: Int) -> String { rpm(Double(value)) }

    /// "2.1k" / "850" — for the narrow menu bar readout.
    static func rpmCompact(_ value: Double) -> String {
        guard isPlausibleRPM(value) else { return "—" }
        if value < 1000 { return "\(Int(value.rounded()))" }
        return String(format: "%.1fk", value / 1000)
    }

    static func convert(_ celsius: Double, to unit: TemperatureUnit) -> Double {
        unit == .celsius ? celsius : celsius * 9 / 5 + 32
    }

    /// "72°C"
    static func temperature(_ celsius: Double, unit: TemperatureUnit) -> String {
        guard let degrees = Int(exactly: convert(celsius, to: unit).rounded()) else { return "—" }
        return "\(degrees)\(unit.symbol)"
    }

    /// "72°"
    static func temperatureShort(_ celsius: Double, unit: TemperatureUnit) -> String {
        guard let degrees = Int(exactly: convert(celsius, to: unit).rounded()) else { return "—" }
        return "\(degrees)°"
    }

    /// Spoken form for VoiceOver: "72 degrees Celsius".
    static func temperatureSpoken(_ celsius: Double, unit: TemperatureUnit) -> String {
        guard let degrees = Int(exactly: convert(celsius, to: unit).rounded()) else { return "Temperature unavailable" }
        return "\(degrees) degrees \(unit == .celsius ? "Celsius" : "Fahrenheit")"
    }
}
