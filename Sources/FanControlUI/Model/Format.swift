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

    /// "2,145"
    static func rpm(_ value: Double) -> String {
        grouped.string(from: NSNumber(value: max(0, value).rounded())) ?? "\(Int(value))"
    }

    static func rpm(_ value: Int) -> String { rpm(Double(value)) }

    /// "2.1k" / "850" — for the narrow menu bar readout.
    static func rpmCompact(_ value: Double) -> String {
        let v = max(0, value)
        if v < 1000 { return "\(Int(v.rounded()))" }
        return String(format: "%.1fk", v / 1000)
    }

    static func convert(_ celsius: Double, to unit: TemperatureUnit) -> Double {
        unit == .celsius ? celsius : celsius * 9 / 5 + 32
    }

    /// "72°C"
    static func temperature(_ celsius: Double, unit: TemperatureUnit) -> String {
        "\(Int(convert(celsius, to: unit).rounded()))\(unit.symbol)"
    }

    /// "72°"
    static func temperatureShort(_ celsius: Double, unit: TemperatureUnit) -> String {
        "\(Int(convert(celsius, to: unit).rounded()))°"
    }

    /// Spoken form for VoiceOver: "72 degrees Celsius".
    static func temperatureSpoken(_ celsius: Double, unit: TemperatureUnit) -> String {
        "\(Int(convert(celsius, to: unit).rounded())) degrees \(unit == .celsius ? "Celsius" : "Fahrenheit")"
    }
}
