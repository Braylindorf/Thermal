import Foundation

/// Names and paths shared by the app, the helper and the packaging scripts.
/// These are the ONLY locations outside the app bundle this product installs to.
public enum FanControlIdentifiers {
    /// Bundle identifier of the menu bar app.
    public static let appBundleID = "dev.braylin.Thermal"

    /// launchd label and Mach service name of the privileged helper.
    public static let helperLabel = "dev.braylin.Thermal.helper"
    public static let helperMachServiceName = helperLabel

    /// Where the helper binary is installed (root:wheel, not user-writable).
    public static let helperInstallPath = "/Library/PrivilegedHelperTools/\(helperLabel)"
    /// Where the helper's launchd plist is installed (root:wheel 0644).
    public static let helperPlistPath = "/Library/LaunchDaemons/\(helperLabel).plist"

    /// File name of the helper executable as built and as bundled in `Contents/MacOS/`.
    public static let helperExecutableName = "FanControlHelper"
    /// File name of the app executable as built and as bundled in `Contents/MacOS/`.
    public static let appExecutableName = "Thermal"
    /// Display name of the bundle: `Thermal.app`.
    public static let appDisplayName = "Thermal"

    /// The app's own version, shown in Settings. Keep it equal to `CFBundleShortVersionString`
    /// in `Support/Info.plist`; it is only read when the app runs without its bundle.
    public static let appVersion = "1.0.4"

    /// Version compiled into both the app and the helper. If the installed helper
    /// reports a different value, the app offers to update it.
    public static let helperVersion = "1.0.4"
    /// Bumped only when the XPC interface changes incompatibly.
    public static let helperProtocolVersion = 2
}

/// Safety constants. The helper enforces these; the UI only mirrors them.
public enum FanSafetyLimits {
    /// While any fan is under manual control, the app must talk to the helper at least
    /// this often (any call counts). `FanControlService.state()` is the usual heartbeat.
    public static let heartbeatInterval: TimeInterval = 5
    /// If the helper hears nothing for this long while the Mac is awake and a fan is forced, it
    /// returns every fan to macOS automatic control.
    public static let watchdogTimeout: TimeInterval = 30
    /// Hottest-sensor temperature at which the helper stops holding any fan below its
    /// rated maximum and hands every fan back to macOS. Set just above the ~98 °C that
    /// macOS itself settles at under sustained load on Apple Silicon, so it only trips
    /// when a manual setting is cooling worse than macOS would. A fan held at its rated
    /// maximum is never overridden: nothing cools harder than full speed.
    public static let thermalFailsafeCelsius: Double = 102
    /// Temperature the hottest sensor must fall below before speeds under the rated
    /// maximum are accepted again.
    public static let thermalResumeCelsius: Double = 85
    /// Minimum plausible sensor reading in Celsius (filters 0.0 and negative sentinel values).
    public static let minPlausibleCelsius: Double = 1.0
    /// Maximum plausible sensor reading in Celsius (filters 127–129 °C disconnected sentinels
    /// and non-thermal SMC config floats while keeping real Silicon/Intel thermal peaks).
    public static let maxPlausibleCelsius: Double = 125.0
    /// A rated maximum above this is treated as a bad reading and manual control is refused.
    public static let implausibleMaxRPM: Double = 12_000

    /// The whole-RPM speeds inside a fan's rated range, or nil when the range is unusable
    /// (non-finite, negative, empty, implausibly high, or too narrow to hold a whole RPM).
    public static func wholeRPMRange(min: Double, max: Double) -> ClosedRange<Int>? {
        guard min.isFinite, max.isFinite, min >= 0, max > min, max <= implausibleMaxRPM else { return nil }
        let lower = Int(min.rounded(.up))
        let upper = Int(max.rounded(.down))
        return lower <= upper ? lower...upper : nil
    }

    /// True when `celsius` looks like a real temperature sensor reading rather than a
    /// disconnected sentinel or non-thermal SMC register.
    public static func isPlausibleCelsius(_ celsius: Double) -> Bool {
        celsius.isFinite && celsius >= minPlausibleCelsius && celsius <= maxPlausibleCelsius
    }
}
