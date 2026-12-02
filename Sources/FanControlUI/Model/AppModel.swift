import Foundation
import Observation
import FanControlCore

/// The three one-tap presets.
public enum FanPreset: String, CaseIterable, Identifiable, Sendable {
    case silent, auto, fullBlast

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .silent: return "Silent"
        case .auto: return "Auto"
        case .fullBlast: return "Full Blast"
        }
    }

    public var symbol: String {
        switch self {
        case .silent: return "moon.zzz.fill"
        case .auto: return "wind"
        case .fullBlast: return "tornado"
        }
    }

    public var explanation: String {
        switch self {
        case .silent: return "Every fan held at its rated minimum"
        case .auto: return "macOS manages every fan"
        case .fullBlast: return "Every fan at its rated maximum"
        }
    }
}

/// A calm, persistent notice about the helper taking control back.
public enum ControlNotice: Equatable, Sendable {
    /// The helper's thermal failsafe is active right now.
    case failsafe(hottestCelsius: Double?)
    /// The failsafe has cleared; the user's earlier settings can be restored.
    case cooled
    /// The helper returned fans to macOS on its own (watchdog, failsafe that already cleared...).
    case reverted(reason: String)
    /// Control kept getting lost, so the app stopped re-applying the user's settings.
    case stoppedReapplying
}

/// One step shown instead of the controls while fan control isn't available.
public enum SetupStep: Equatable, Sendable {
    case checking
    case notInstalled
    case needsUpdate(installedVersion: String)
    case unreachable(reason: String)
}

public struct InlineMessage: Equatable, Sendable, Identifiable {
    public enum Kind: Sendable { case info, error }
    public let id = UUID()
    public let text: String
    public let kind: Kind
}

/// What the menu bar item shows.
public struct MenuBarStatus: Equatable, Sendable {
    public var manual: Bool
    public var text: String?
    public var spoken: String
}

public struct HeadlineTemperature: Equatable, Identifiable, Sendable {
    public let group: SensorGroup
    public let celsius: Double
    /// The sensor that supplied the value (the hottest in its group).
    public let sensorName: String
    public let sensorCount: Int
    public var id: SensorGroup { group }
}

/// Simulation hooks exposed by the demo services. Nil in the real app.
public enum DemoInstallOutcome: String, CaseIterable, Sendable {
    case succeed, cancel, fail

    public var title: String {
        switch self {
        case .succeed: return "Succeeds"
        case .cancel: return "Is cancelled"
        case .fail: return "Fails"
        }
    }
}

public protocol DemoControlling: AnyObject, Sendable {
    func simulateOverheat()
    func simulateHelperRestart()
    var nextInstallOutcome: DemoInstallOutcome { get set }
}

/// Timing knobs. Production values by default; tests shorten them.
public struct ModelConfiguration: Sendable {
    /// Poll interval while the panel is open.
    public var foregroundInterval: TimeInterval = 1
    /// Poll interval while the panel is closed.
    public var backgroundInterval: TimeInterval = 2
    /// Poll interval while nothing is on show and nothing needs the helper's attention: the
    /// panel is closed, the menu bar shows the icon only, every fan is on Auto and no write is
    /// pending. Never faster than `backgroundInterval`.
    public var idleInterval: TimeInterval = 10
    /// Minimum gap between live speed updates sent while a slider is dragged.
    public var sliderThrottle: TimeInterval = 0.25
    /// How long inline messages stay.
    public var messageDuration: TimeInterval = 6
    /// Benign losses of control tolerated inside `reapplyWindow` before the app stops re-applying.
    public var maxReapplies: Int = 3
    public var reapplyWindow: TimeInterval = 120
    public var sleeper: @Sendable (TimeInterval) async -> Void = { seconds in
        let seconds = max(0, seconds)
        try? await Task.sleep(
            for: .seconds(seconds),
            tolerance: .seconds(ModelConfiguration.sleepTolerance(for: seconds)),
            clock: .continuous
        )
    }
    public var now: @Sendable () -> Date = { Date() }
    /// Tells macOS not to throttle the app (App Nap would starve the helper's heartbeat) and
    /// returns what ends that again.
    public var beginActivity: @MainActor @Sendable () -> @MainActor () -> Void = {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Keeping fans at the chosen speeds"
        )
        return { ProcessInfo.processInfo.endActivity(activity) }
    }

    public init() {}

    /// Leeway the default sleeper gives macOS to coalesce its wakeup with others: 10%, at
    /// most a second. On the heartbeat path (2.5 s) that is 0.25 s, well inside the helper's
    /// `FanSafetyLimits.heartbeatInterval`.
    static func sleepTolerance(for seconds: TimeInterval) -> TimeInterval {
        min(max(0, seconds) * 0.1, 1)
    }
}

/// The heart of the app: polls the hardware, keeps the user's intent per fan, talks to the
/// helper, and reconciles the two without ever fighting the helper's safety decisions.
@MainActor
@Observable
public final class AppModel {
    // MARK: Dependencies

    @ObservationIgnored let services: AppServices
    @ObservationIgnored let config: ModelConfiguration
    @ObservationIgnored private let coder: PreferencesCoder
    @ObservationIgnored let store: PreferenceStore
    @ObservationIgnored let loginItem: LoginItemControlling
    @ObservationIgnored public let demo: DemoControlling?
    public let isDemo: Bool

    // MARK: What the hardware and the helper report

    /// Fans as the panel shows them. Refreshed on every poll while the panel is open; while it's
    /// closed only structural changes (fans appearing, manual/automatic flips) are published, so
    /// a hidden panel never re-renders or animates. `latestFans` always has the newest reading.
    public private(set) var fans: [FanReading] = [] {
        didSet { if fans.map(\.isForced) != oldValue.map(\.isForced) { pollCadenceMayHaveChanged() } }
    }
    /// True once at least one fan read has succeeded, distinguishing initial load from a fanless Mac.
    public private(set) var hasLoadedFans = false
    public private(set) var fanReadError: String?
    /// Temperatures as the panel shows them (same publishing rule as `fans`). Always from a
    /// full read: the closed panel's well-known-only reads never land here.
    public private(set) var temperatures: [TemperatureReading] = []
    @ObservationIgnored public private(set) var latestFans: [FanReading] = []
    /// The newest temperatures. While the panel is closed these are only the well-known
    /// sensors (see `latestTemperaturesAreComplete`), which is all the menu bar and the
    /// spoken status need: `hottest(in:)` gives the same answer for either.
    @ObservationIgnored public private(set) var latestTemperatures: [TemperatureReading] = []
    /// False when `latestTemperatures` came from a well-known-only read.
    @ObservationIgnored private var latestTemperaturesAreComplete = false
    /// False until a temperature read has finished, when having no readings means nothing yet.
    @ObservationIgnored private var hasReadTemperatures = false
    /// nil until the first check completes.
    public private(set) var helperStatus: HelperStatus? {
        didSet {
            updateMenuBarStatus()
            pollCadenceMayHaveChanged()
            updateActivity()
        }
    }
    public private(set) var helperState: HelperState?
    /// What the helper is holding (fan index → applied RPM). The source of truth for "applied".
    public private(set) var forcedTargets: [Int: Int] = [:] {
        didSet {
            if forcedTargets != oldValue {
                updateMenuBarStatus()
                pollCadenceMayHaveChanged()
                updateActivity()
            }
        }
    }
    /// Everything the menu bar item shows. Assigned only when it actually changes.
    public private(set) var menuBarStatus = MenuBarStatus(manual: false, text: nil, spoken: "Fans on automatic")

    // MARK: What the user wants

    public private(set) var intent: [Int: FanMode] = [:] {
        didSet {
            guard intent != oldValue else { return }
            let stillFailed = failedFans.filter { intent[$0]?.isCustom == true }
            if stillFailed != failedFans { failedFans = stillFailed }
            pollCadenceMayHaveChanged()
            updateActivity()
        }
    }
    /// The preset the user just picked, from the click until the helper has answered for every
    /// fan. The picker shows it as "applying"; only `activePreset` ever means "applied".
    public private(set) var pendingPreset: FanPreset?
    /// Fans with a write queued or on its way to the helper.
    public private(set) var applyingFans: Set<Int> = []
    /// Fans whose last speed write failed. The app sends them nothing more on its own (the next
    /// reading would only send the same request again) until the user changes or re-applies
    /// something for that fan, or there is reason to think the answer is different now: the
    /// helper has come back, or the Mac has slept.
    public private(set) var failedFans: Set<Int> = [] {
        didSet { if failedFans != oldValue { updateActivity() } }
    }
    /// Intent set aside when the helper took control back; offered for restore.
    public private(set) var suspendedIntent: [Int: FanMode]?
    public private(set) var notice: ControlNotice?
    public private(set) var message: InlineMessage?

    public var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            coder.save(settings)
            if settings.menuBarSensor != oldValue.menuBarSensor {
                shownTemperature = nil
            }
            updateMenuBarStatus()
            if settings.readout != oldValue.readout { pollCadenceMayHaveChanged() }
            if (settings.readout.showsTemperature && !oldValue.readout.showsTemperature)
                || (settings.menuBarSensor != oldValue.menuBarSensor && settings.readout.showsTemperature) {
                requestRefresh()
            }
        }
    }

    public private(set) var loginItemState: LoginItemState = .disabled

    // MARK: Setup

    public private(set) var isInstalling = false
    public private(set) var isRemovingHelper = false
    public private(set) var setupMessage: InlineMessage?

    // MARK: Panel

    public private(set) var isPanelOpen = false

    // MARK: Internal bookkeeping

    @ObservationIgnored private var started = false
    @ObservationIgnored private var pendingLaunchRestore = true
    /// A poll is reading fans and temperatures. The helper call has its own single flight.
    @ObservationIgnored private var isRefreshing = false
    /// The helper call (state or status) now running, shared by every poll that overlaps it,
    /// so a slow helper neither holds back readings nor gets a second call queued behind it.
    @ObservationIgnored private var helperRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var helperRefreshGeneration = 0
    /// A reading is owed as soon as the write or refresh now running is out of the way.
    @ObservationIgnored private var refreshOwed = false
    /// A write needs a new helper snapshot if the outstanding call might predate it.
    @ObservationIgnored private var helperRefreshOwed = false
    @ObservationIgnored private var followUpRefresh: Task<Void, Never>?
    @ObservationIgnored private var isQuitting = false { didSet { updateActivity() } }
    @ObservationIgnored private(set) var isAsleep = false { didSet { updateActivity() } }
    /// In-flight reads from a previous power state must not drive writes after the next sleep.
    @ObservationIgnored private var powerGeneration = 0
    @ObservationIgnored private var sleepHandBack: Task<Bool, Never>?
    /// Restoring after our own hand-back does not spend the retry budget for unexpected losses.
    @ObservationIgnored private var needsHandBackRecovery = false
    /// The first trustworthy reply may report a watchdog tick that beat us to Auto during sleep.
    @ObservationIgnored private var sleepHandBackSpannedLease = false
    /// Ends the activity that keeps macOS from throttling the app. Nil while none is held.
    @ObservationIgnored private var endActivity: (@MainActor () -> Void)?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    /// The interval the poll loop is sleeping through right now (nil while it isn't sleeping).
    @ObservationIgnored private var loopInterval: TimeInterval?
    @ObservationIgnored private var lastSeenRevertReason: String?
    @ObservationIgnored private var lastSeenRevertID: String?
    /// The app-side start time of a confirmed heartbeat, or of the first write in a new lease.
    @ObservationIgnored private var lastKnownLeaseAt = Date.distantPast
    /// `choiceRevision` and `controlGeneration` when the last snapshot was acted on. The second
    /// is nil from the start of a poll until the helper has answered.
    @ObservationIgnored private var reconciledChoice = 0
    @ObservationIgnored private var reconciledGeneration: Int?
    /// The curves haven't been followed with the newest temperatures yet.
    @ObservationIgnored private var curvesAreDue = false
    /// The failed fans whose write may fare better now: nobody answered it, or the helper has
    /// been away since.
    @ObservationIgnored private var fansToRetry: Set<Int> = []
    /// Fans whose hand-back to macOS just failed: the reading that follows leaves them to the
    /// next poll, so a hand-back that keeps failing is retried at that pace and not in a loop.
    @ObservationIgnored private var failedHandBacks: Set<Int> = []
    @ObservationIgnored private var reapplyTimes: [Date] = []
    @ObservationIgnored private var messageTask: Task<Void, Never>?

    // Control queue: every helper write goes through one serial queue so writes never race.
    enum ControlOp: Equatable {
        case target(fan: Int, rpm: Int, throttled: Bool)
        case auto(fan: Int)
        case allAuto

        var fan: Int? {
            switch self {
            case .target(let fan, _, _), .auto(let fan): return fan
            case .allAuto: return nil
            }
        }
    }

    @ObservationIgnored private var queue: [ControlOp] = []
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    /// The write taken off the queue: waiting out the slider throttle, or with the helper.
    @ObservationIgnored private var currentOp: ControlOp?
    /// The write the helper is working on right now.
    @ObservationIgnored private var inFlight: ControlOp?
    @ObservationIgnored private var drainFailed = false
    @ObservationIgnored private var lastTargetSentAt: [Int: Date] = [:]
    /// An explicit choice made while an older write was outstanding can survive its refusal.
    @ObservationIgnored private var choiceRevision = 0
    @ObservationIgnored private var latestChoiceByFan: [Int: Int] = [:]
    /// Bumped around every write, so a state snapshot taken during a write isn't trusted.
    @ObservationIgnored private var controlGeneration = 0
    /// True while a write is queued or in flight.
    public private(set) var isSending = false {
        didSet { if isSending != oldValue { pollCadenceMayHaveChanged() } }
    }

    public init(
        services: AppServices,
        store: PreferenceStore,
        loginItem: LoginItemControlling,
        isDemo: Bool = false,
        demo: DemoControlling? = nil,
        configuration: ModelConfiguration = ModelConfiguration()
    ) {
        self.services = services
        self.config = configuration
        let coder = PreferencesCoder(store: store)
        self.coder = coder
        self.store = store
        self.loginItem = loginItem
        self.isDemo = isDemo
        self.demo = demo
        self.settings = coder.loadSettings()
        self.intent = coder.loadIntent()
    }

    // MARK: - Derived state

    public var controlAvailable: Bool {
        if case .ready = helperStatus { return true }
        return false
    }

    /// True on passively cooled Macs (e.g. Apple Silicon MacBook Air) that report zero fans.
    public var isFanless: Bool {
        hasLoadedFans && fanReadError == nil && fans.isEmpty
    }

    /// True while the helper refuses to hold any fan below its rated maximum because the Mac
    /// is too hot. Auto and full speed stay available: nothing cools harder than full speed.
    public var failsafeActive: Bool { helperState?.thermalFailsafeActive ?? false }

    /// True when the failsafe has actually taken the user's speeds away (the notice is showing).
    public var failsafeTookControl: Bool {
        if case .failsafe = notice { return true }
        return false
    }

    /// True when every speed the user chose is that fan's rated maximum: the one manual
    /// setting the helper keeps (and still accepts) while its thermal failsafe is active.
    var intentIsFullSpeedOnly: Bool {
        hasCustomIntent && intent.allSatisfy { index, mode in
            switch mode {
            case .auto: return true
            case .sensorBased: return false
            case .custom(let rpm):
                let fan = latestFans.first { $0.index == index } ?? fans.first { $0.index == index }
                guard let fan, let top = fan.clampedRPM(fan.maxRPM) else { return false }
                return rpm >= top
            }
        }
    }

    public var setupStep: SetupStep? {
        switch helperStatus {
        case nil: return .checking
        case .notInstalled: return .notInstalled
        case .needsUpdate(let version): return .needsUpdate(installedVersion: version)
        case .unreachable(let reason): return .unreachable(reason: reason)
        case .ready: return nil
        }
    }

    /// True when any fan is under manual control right now.
    public var anyFanForced: Bool {
        if controlAvailable { return !forcedTargets.isEmpty }
        return fans.contains { $0.isForced }
    }

    var hasCustomIntent: Bool { intent.values.contains { $0.isCustom } }
    public var hasSensorBasedIntent: Bool { intent.values.contains { $0.isSensorBased } }

    public static let maxSavedPresets = 4

    public var activeSavedPresetID: UUID? {
        guard controlAvailable, !fans.isEmpty else { return nil }
        return settings.savedPresets.first { preset in
            fans.allSatisfy { fan in
                mode(for: fan.index) == (preset.modes[fan.index] ?? .auto)
            }
        }?.id
    }

    public var canSaveCurrentAsPreset: Bool {
        controlAvailable
            && hasCustomIntent
            && activePreset == nil
            && activeSavedPresetID == nil
            && settings.savedPresets.count < Self.maxSavedPresets
    }

    public func mode(for fanIndex: Int) -> FanMode { intent[fanIndex] ?? .auto }

    /// The speed the helper reports it is holding for this fan, if any.
    public func appliedRPM(for fanIndex: Int) -> Int? { forcedTargets[fanIndex] }

    /// True while a change for this fan is queued or with the helper, so the speed shown as
    /// held may be about to change.
    public func isApplying(_ fanIndex: Int) -> Bool { applyingFans.contains(fanIndex) }

    /// What this fan's card says about who is driving it.
    func status(for fan: FanReading) -> FanStatus {
        let mode = mode(for: fan.index)
        if isApplying(fan.index) { return .applying(custom: mode.isCustom) }
        let applied = appliedRPM(for: fan.index)
        switch mode {
        case .auto:
            // A hand-back that failed: the fan stays held until one succeeds.
            if controlAvailable, let applied { return .holding(rpm: applied) }
            return fan.currentRPM < 100 ? .resting : .automatic
        case .custom:
            return applied.map { .holding(rpm: $0) } ?? .notApplied
        case .sensorBased(let curve):
            let sensor = curve.sensor.displayName
            if let applied { return .curve(sensor: sensor, rpm: applied) }
            if failedFans.contains(fan.index) || !controlAvailable { return .notApplied }
            return isWaitingForReading(fan.index) ? .curveWithoutReading : .curveStarting(sensor: sensor)
        }
    }

    /// True for a curve whose sensor isn't among the temperatures that were read: there is no
    /// speed to send, and nothing for the helper to do, until it is.
    private func isWaitingForReading(_ fanIndex: Int) -> Bool {
        guard hasReadTemperatures, !failedFans.contains(fanIndex),
              case .sensorBased(let curve) = mode(for: fanIndex) else { return false }
        return temperature(for: curve.sensor, in: latestTemperatures) == nil
    }

    public var canRestoreSuspended: Bool {
        suspendedIntent != nil && controlAvailable && !failsafeActive
    }

    /// The preset that matches what the fans are really doing, or nil (custom).
    public var activePreset: FanPreset? {
        guard !fans.isEmpty else { return nil }
        if hasSensorBasedIntent { return nil }
        if controlAvailable {
            if forcedTargets.isEmpty { return .auto }
        } else {
            return fans.contains(where: \.isForced) ? nil : .auto
        }
        guard fans.allSatisfy(\.hasValidRange), forcedTargets.count == fans.count else { return nil }
        // How far the fans are from a preset in all, or nil if any is more than a readback's 1 rpm off.
        func distance(_ bound: (FanReading) -> Double) -> Int? {
            var total = 0
            for fan in fans {
                guard let applied = forcedTargets[fan.index], let expected = fan.clampedRPM(bound(fan)),
                      abs(applied - expected) <= 1 else { return nil }
                total += abs(applied - expected)
            }
            return total
        }
        // In a range a rpm or two wide both can match, and the nearer one is meant.
        switch (distance { $0.minRPM }, distance { $0.maxRPM }) {
        case (nil, nil): return nil
        case (let low, let high): return low ?? .max <= high ?? .max ? .silent : .fullBlast
        }
    }

    /// The reason a preset can't be used right now, or nil if it can.
    public func unavailableReason(for preset: FanPreset) -> String? {
        if !controlAvailable { return "Enable fan control first." }
        if preset == .silent && failsafeActive { return "Silent returns once your Mac cools below \(resumeTemperatureText)." }
        if preset != .auto && !fans.contains(where: \.hasValidRange) { return "No fan reports a usable rated range." }
        return nil
    }

    /// The failsafe's resume temperature in the user's unit, e.g. "85°C".
    public var resumeTemperatureText: String {
        Format.temperature(FanSafetyLimits.thermalResumeCelsius, unit: settings.unit)
    }

    public var pollInterval: TimeInterval {
        let needsHeartbeat = anyFanForced || latestFans.contains { mode(for: $0.index).isCustom } || isSending
        let showsReadout = isFanless ? settings.readout.showsTemperature : (settings.readout != .iconOnly)
        var interval: TimeInterval
        if isPanelOpen {
            interval = config.foregroundInterval
        } else if !needsHeartbeat && !showsReadout {
            // Nothing on show and nothing for the helper to hear about: poll rarely.
            interval = max(config.idleInterval, config.backgroundInterval)
        } else {
            interval = config.backgroundInterval
        }
        if needsHeartbeat {
            // Heartbeat: comfortably inside the helper's requirement.
            interval = min(interval, FanSafetyLimits.heartbeatInterval / 2)
        }
        return interval
    }

    /// Restarts the poll loop when it is sleeping longer than it now should (the readout was
    /// switched on, a fan became forced, a write started...), so the faster interval, and
    /// with it the heartbeat, applies at once rather than after the current sleep.
    private func pollCadenceMayHaveChanged() {
        guard isPolling, let current = loopInterval, pollInterval < current else { return }
        startPolling()
    }

    /// True while there are speeds to keep up: ones the helper holds, or ones the user chose
    /// that it hasn't turned down and that can be worked out.
    private var keepsSpeeds: Bool {
        guard !isAsleep, !isQuitting else { return false }
        return !forcedTargets.isEmpty
            || (controlAvailable && latestFans.contains {
                mode(for: $0.index).isCustom && !failedFans.contains($0.index) && !isWaitingForReading($0.index)
            })
    }

    private func updateActivity() {
        if keepsSpeeds {
            if endActivity == nil { endActivity = config.beginActivity() }
        } else if let end = endActivity {
            endActivity = nil
            end()
        }
    }

    // Temperatures

    public var visibleTemperatures: [TemperatureReading] {
        settings.showAllSensors ? temperatures : temperatures.filter(\.isWellKnown)
    }

    private var headlineSource: [TemperatureReading] {
        let known = temperatures.filter(\.isWellKnown)
        return known.isEmpty ? temperatures : known
    }

    public var hottest: TemperatureReading? { Self.hottest(in: temperatures) }

    /// Hottest well-known sensor (any sensor if none is well known).
    static func hottest(in readings: [TemperatureReading]) -> TemperatureReading? {
        let known = readings.filter(\.isWellKnown)
        return (known.isEmpty ? readings : known).max { $0.celsius < $1.celsius }
    }

    /// Resolves a sensor-curve source against a set of temperature readings.
    public func temperature(for source: CurveSensor, in readings: [TemperatureReading]? = nil) -> TemperatureReading? {
        let pool = readings ?? (latestTemperatures.isEmpty ? temperatures : latestTemperatures)
        switch source {
        case .hottest:
            return Self.hottest(in: pool)
        case .group(let group):
            let members = pool.filter { $0.group == group }
            let known = members.filter(\.isWellKnown)
            return (known.isEmpty ? members : known).max { $0.celsius < $1.celsius }
        case .sensor(let id, _):
            return pool.first { $0.id == id }
        }
    }

    /// Temperature reading chosen for the menu bar readout, respecting `settings.menuBarSensor`.
    public func menuBarTemperatureReading(in readings: [TemperatureReading]? = nil) -> TemperatureReading? {
        let pool = readings ?? latestTemperatures
        switch settings.menuBarSensor {
        case .hottest:
            return Self.hottest(in: pool)
        case .group(let group):
            return temperature(for: .group(group), in: pool) ?? Self.hottest(in: pool)
        }
    }

    public var headlineTemperatures: [HeadlineTemperature] {
        let source = headlineSource
        let priority: [SensorGroup] = [.cpu, .gpu, .storage, .battery, .memory, .power, .airflow, .other]
        var result: [HeadlineTemperature] = []
        for group in priority {
            let members = source.filter { $0.group == group }
            guard let top = members.max(by: { $0.celsius < $1.celsius }) else { continue }
            result.append(HeadlineTemperature(group: group, celsius: top.celsius, sensorName: top.name, sensorCount: members.count))
            if result.count == 4 { break }
        }
        return result
    }

    public var groupedTemperatures: [(group: SensorGroup, readings: [TemperatureReading])] {
        let visible = visibleTemperatures
        return SensorGroup.allCases.compactMap { group in
            let members = visible.filter { $0.group == group }
            return members.isEmpty ? nil : (group, members)
        }
    }

    public var hiddenSensorCount: Int { temperatures.filter { !$0.isWellKnown }.count }

    /// Short text shown next to the menu bar icon, or nil for icon only.
    public var menuBarText: String? {
        var parts: [String] = []
        if settings.readout.showsTemperature, let shown = shownTemperature, shown.unit == settings.unit {
            parts.append("\(shown.degrees)°")
        }
        if settings.readout.showsFanSpeed, !latestFans.isEmpty {
            parts.append(Format.peakRPM(in: latestFans).map(Format.rpmCompact) ?? "—")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The hottest temperature as the menu bar shows it, in whole degrees of the user's unit.
    /// It moves only once the reading is a full degree away from what's shown, so a sensor
    /// jittering around a rounding boundary (67.4, 68.6, 67.9...) doesn't change the text on
    /// every poll. Each change makes AppKit redraw and re-snapshot the status item, which was
    /// most of the app's remaining CPU while idle.
    @ObservationIgnored private var shownTemperature: (unit: TemperatureUnit, degrees: Int)?

    /// Whole degrees to show for `value`, keeping `previous` while `value` stays within a degree of it.
    static func steadyDegrees(_ value: Double, previous: Int?) -> Int? {
        if let previous, abs(value - Double(previous)) < 1 { return previous }
        return Int(exactly: value.rounded())
    }

    private func updateShownTemperature() {
        guard hasReadTemperatures else { return }
        guard let hot = menuBarTemperatureReading(in: latestTemperatures) else {
            shownTemperature = nil
            return
        }
        let unit = settings.unit
        let previous = shownTemperature?.unit == unit ? shownTemperature?.degrees : nil
        shownTemperature = Self.steadyDegrees(Format.convert(hot.celsius, to: unit), previous: previous)
            .map { (unit, $0) }
    }

    private func updateMenuBarStatus() {
        updateShownTemperature()
        let manual = isFanless ? false : (controlAvailable ? !forcedTargets.isEmpty : latestFans.contains { $0.isForced })
        var spoken = [isFanless ? "Passively cooled Mac" : (manual ? "Fans under manual control" : "Fans on automatic")]
        if let shown = shownTemperature {
            spoken.append("hottest \(shown.degrees) degrees \(shown.unit == .celsius ? "Celsius" : "Fahrenheit")")
        }
        let status = MenuBarStatus(manual: manual, text: menuBarText, spoken: spoken.joined(separator: ", "))
        if status != menuBarStatus { menuBarStatus = status }
    }

    // MARK: - Lifecycle

    /// Loads state, applies the launch rules, and starts polling.
    public func start() async {
        guard !started else { return }
        started = true
        if !settings.restoreOnLaunch && !intent.isEmpty {
            intent = [:]
            persistIntent()
        }
        loginItemState = loginItem.currentState()
        await refresh()
        startPolling()
    }

    public func startPolling() {
        guard !isAsleep, !isQuitting else { return }
        loopTask?.cancel()
        loopInterval = nil
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = self.pollInterval
                self.loopInterval = interval
                await self.config.sleeper(interval)
                if Task.isCancelled { return }
                self.loopInterval = nil
                // Don't wait for the helper: a slow reply must not delay the next reading.
                await self.refresh(waitingForHelper: false)
            }
        }
    }

    var isPolling: Bool { loopTask != nil }

    public func stopPolling() {
        loopTask?.cancel()
        loopTask = nil
        loopInterval = nil
    }

    /// True when the helper has no work to do and nothing in the UI is watching it, so
    /// the app can drop its XPC session and let the root daemon exit to zero overhead.
    var helperCanSleep: Bool {
        let steadyStatus: Bool
        switch helperStatus {
        case .ready, .notInstalled: steadyStatus = true
        default: steadyStatus = false
        }
        return !isPanelOpen
            && !isRemovingHelper
            && (!pendingLaunchRestore || isFanless)
            && steadyStatus
            && !anyFanForced
            && forcedTargets.isEmpty
            && !latestFans.contains {
                mode(for: $0.index).isCustom && (needsHandBackRecovery || !isWaitingForReading($0.index))
            }
            && !isSending
            && helperRefreshTask == nil
            && !failsafeActive
            && !failsafeTookControl
    }

    private func disconnectHelperIfIdle() {
        guard helperCanSleep else { return }
        Task {
            // Something may have needed the helper between asking and getting here.
            guard helperCanSleep else { return }
            await services.control.disconnectIfIdle()
        }
    }

    public func setPanelOpen(_ open: Bool) {
        guard open != isPanelOpen else { return }
        isPanelOpen = open
        if open {
            // Shows what is already known at once; the full read follows straight away.
            publishReadings(force: true)
            loginItemState = loginItem.currentState()
            guard started, !isAsleep, !isQuitting else { return }
            // Owed rather than started here, so a poll already running (a well-known-only one
            // from while the panel was closed) is followed by a full read instead of skipped.
            requestRefresh()
            startPolling() // pick up the faster interval now
        } else {
            disconnectHelperIfIdle()
        }
    }

    /// One poll: fans and temperatures off the main thread, plus the helper (the heartbeat).
    /// Returns once the helper has answered too.
    public func refresh() async {
        await refresh(waitingForHelper: true)
    }

    /// Readings are published as soon as they are in, whatever the helper is doing. The helper
    /// call runs alongside them, at most one at a time: a poll that overlaps one already
    /// running shares it rather than queueing a second.
    private func refresh(waitingForHelper: Bool) async {
        guard !isAsleep else { return }
        // A write is with the helper. Reading now would queue behind it on the helper and
        // compete with it for the SMC, and the write itself is a heartbeat. Read once it's done.
        if inFlight != nil {
            refreshOwed = true
            return
        }
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshOwed = false
        reconciledGeneration = nil
        curvesAreDue = false
        let power = powerGeneration

        let fanService = services.fans
        let temperatureService = services.temperatures
        // Temperatures only when something shows them or a sensor-based curve needs them.
        // The closed panel's menu bar and group-based curves need only the well-known sensors.
        let wantTemperatures = isPanelOpen || settings.readout.showsTemperature || hasSensorBasedIntent
        let needsSpecificSensor = intent.values.contains { mode in
            if case .sensorBased(let curve) = mode, case .sensor = curve.sensor { return true }
            return false
        }
        let wellKnownOnly = !isPanelOpen && !needsSpecificSensor

        let fanTask = Task.detached(priority: .utility) { () -> Result<[FanReading], Error> in
            Result { try fanService.readFans() }
        }
        let temperatureTask: Task<[TemperatureReading], Never>? = wantTemperatures
            ? Task.detached(priority: .utility) { temperatureService.readTemperatures(wellKnownOnly: wellKnownOnly) }
            : nil

        let fanResult = await fanTask.value
        guard power == powerGeneration else {
            finishHardwareRefresh()
            return
        }
        switch fanResult {
        case .success(let readings):
            latestFans = readings
            if !hasLoadedFans { hasLoadedFans = true }
            if fanReadError != nil { fanReadError = nil }
        case .failure(let error):
            latestFans = []
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if fanReadError != text { fanReadError = text }
        }
        updateActivity()
        publishReadings(force: false)

        // The helper call (also the heartbeat) goes out once the fans are known (the launch
        // restore and re-applying work from them) and runs alongside the temperature read.
        // During background polls when every fan is on Auto and the panel is closed, skip
        // waking the helper so the root daemon stays exited at zero RAM/CPU. A curve whose
        // sensor has just come back asks at the next poll.
        let helperTask: Task<Void, Never>?
        if isRemovingHelper || inFlight != nil
            || (!waitingForHelper && !helperRefreshOwed && helperCanSleep) {
            helperTask = helperRefreshTask
        } else {
            helperTask = helperRefreshTask ?? startHelperRefresh()
        }

        if let temperatureTask {
            let readings = await temperatureTask.value
            guard power == powerGeneration else {
                finishHardwareRefresh()
                return
            }
            latestTemperatures = readings
            latestTemperaturesAreComplete = !wellKnownOnly
            hasReadTemperatures = true
            updateActivity()
            publishReadings(force: false)
            curvesAreDue = true
            followSensorCurves()
        }
        updateMenuBarStatus()
        finishHardwareRefresh()

        if waitingForHelper, let helperTask { await helperTask.value }
        disconnectHelperIfIdle()
        startOwedRefresh()
    }

    private func finishHardwareRefresh() {
        isRefreshing = false
        // A reading owed meanwhile (the panel opened during a well-known-only read) needn't
        // wait for the helper either.
        startOwedRefresh()
    }

    private func startHelperRefresh(reconcilingRefusalAfter revision: Int? = nil) -> Task<Void, Never> {
        helperRefreshOwed = false
        // A refusal reserves the next snapshot before waiting for the old call to finish.
        // Polls share the reservation, and the old call cannot clear it when it returns.
        let previous = helperRefreshTask
        let power = powerGeneration
        helperRefreshGeneration += 1
        let generation = helperRefreshGeneration
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if power == powerGeneration, !isRemovingHelper {
                await refreshHelper(reconcilingRefusalAfter: revision)
            }
            guard generation == helperRefreshGeneration else { return }
            helperRefreshTask = nil
            followSensorCurves()
            startOwedRefresh()
            disconnectHelperIfIdle()
        }
        helperRefreshTask = task
        return task
    }

    /// Asks for a reading now, or as soon as the write or refresh in progress is done.
    private func requestRefresh() {
        refreshOwed = true
        startOwedRefresh()
    }

    private func startOwedRefresh() {
        guard followUpRefresh == nil, !isRefreshing, inFlight == nil,
              !isAsleep, !isQuitting, !isRemovingHelper else { return }
        guard refreshOwed else {
            // The fresh hardware read is already in. Only the post-write helper snapshot
            // still needs to run if an older helper call was in progress at the time.
            if helperRefreshOwed, helperRefreshTask == nil, !isSending { _ = startHelperRefresh() }
            return
        }
        followUpRefresh = Task { [weak self] in
            await self?.refresh(waitingForHelper: false)
            self?.followUpRefresh = nil
            self?.startOwedRefresh()
        }
    }

    /// Copies the newest readings into the observed properties the panel draws from.
    private func publishReadings(force: Bool) {
        let structural = latestFans.count != fans.count
            || latestFans.map(\.index) != fans.map(\.index)
            || latestFans.map(\.isForced) != fans.map(\.isForced)
            || latestFans.map(\.minRPM) != fans.map(\.minRPM)
            || latestFans.map(\.maxRPM) != fans.map(\.maxRPM)
        if force || isPanelOpen || structural { fans = latestFans }
        if latestTemperaturesAreComplete {
            if force || isPanelOpen || (temperatures.isEmpty && !latestTemperatures.isEmpty)
                || latestTemperatures.count != temperatures.count {
                temperatures = latestTemperatures
            }
        } else if (force || isPanelOpen) && !temperatures.isEmpty && !latestTemperatures.isEmpty {
            // A well-known-only read is never shown as the whole list. Until the full read
            // lands, the panel gets the last full list with these fresher values in it.
            let fresh = Dictionary(latestTemperatures.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let merged = temperatures.map { fresh[$0.id] ?? $0 }
            if merged != temperatures { temperatures = merged }
        }
    }

    private func refreshHelper(reconcilingRefusalAfter revision: Int?) async {
        guard !isAsleep else { return }
        let power = powerGeneration
        let generation = controlGeneration
        let startedAt = config.now()
        if controlAvailable, let state = try? await services.control.state() {
            handle(state: state, generationAtStart: generation, reconcilingRefusalAfter: revision,
                   heartbeatStartedAt: startedAt)
            return
        }
        guard power == powerGeneration else { return }
        let status = await services.control.status()
        guard power == powerGeneration else { return }
        apply(status: status, generationAtStart: generation, reconcilingRefusalAfter: revision,
              heartbeatStartedAt: startedAt)
    }

    private func apply(status: HelperStatus, generationAtStart: Int, reconcilingRefusalAfter revision: Int? = nil,
                       heartbeatStartedAt: Date? = nil) {
        guard !isRemovingHelper else { return }
        if case .ready = status, !controlAvailable { fansToRetry = failedFans }
        helperStatus = status
        switch status {
        case .ready(let state):
            handle(state: state, generationAtStart: generationAtStart, reconcilingRefusalAfter: revision,
                   heartbeatStartedAt: heartbeatStartedAt)
            return
        case .notInstalled, .needsUpdate:
            helperState = nil
            forcedTargets = [:]
            pendingPreset = nil
            if case .failsafe = notice { notice = nil }
        case .unreachable:
            // Keep what we believe was applied: if the helper comes back without our fans
            // (it restarted), that counts as a benign loss and the intent is re-applied.
            helperState = nil
            pendingPreset = nil
        }
        if revision != nil {
            // Until the helper can explain the failure, treat unsent targets like failed
            // targets. Recovery then consults the revert ID and uses the usual retry limit.
            failedFans.formUnion(queue.compactMap { op in
                if case .target(let fan, _, _) = op { return fan }
                return nil
            })
            queue.removeAll { if case .target = $0 { return true } else { return false } }
            syncApplyingFans()
        }
    }

    /// Reconciles a helper state snapshot with the user's intent.
    private func handle(state: HelperState, generationAtStart: Int, reconcilingRefusalAfter revision: Int?,
                        heartbeatStartedAt: Date?) {
        guard !isAsleep, !isQuitting, !isRemovingHelper else { return }
        helperState = state

        // A snapshot taken while a write was in flight may predate that write.
        let trustworthy = (revision != nil || !isSending) && generationAtStart == controlGeneration
        // Only a snapshot that is acted on counts as having seen the helper's revert.
        // Otherwise a poll that overlaps a write would use the revert up, and the next poll
        // would mistake the helper's own decision for a benign loss and re-apply over it.
        defer {
            if trustworthy {
                lastSeenRevertReason = state.lastAutomaticRevertReason
                lastSeenRevertID = state.lastAutomaticRevertID
                if let heartbeatStartedAt { lastKnownLeaseAt = max(lastKnownLeaseAt, heartbeatStartedAt) }
                if revision == nil {
                    reconciledChoice = choiceRevision
                    reconciledGeneration = controlGeneration
                }
                sleepHandBackSpannedLease = false
            }
        }
        if trustworthy { forcedTargets = state.forcedTargets }

        let restoringAtLaunch = pendingLaunchRestore
        if restoringAtLaunch {
            guard trustworthy else { return }
            // A fanless Mac can let the helper go. If fans appear later, the saved speeds
            // are still waiting for a usable inventory.
            if hasCustomIntent && latestFans.isEmpty {
                if !state.forcedTargets.isEmpty { enqueue(.allAuto) }
                return
            }
            pendingLaunchRestore = false
        }

        if state.thermalFailsafeActive {
            if intentIsFullSpeedOnly {
                // Full speed is untouched by the failsafe, so nothing was taken away.
                if case .failsafe = notice { notice = nil }
            } else {
                suspend(with: .failsafe(hottestCelsius: state.hottestCelsius))
                return
            }
        } else if case .failsafe = notice {
            notice = suspendedIntent != nil ? .cooled : nil
        }

        guard trustworthy else { return }
        let revertReason = unseenRevertReason(in: state)
        if let revision, let revertReason {
            suspend(with: .reverted(reason: revertReason), keepingChoicesAfter: revision)
            return
        }
        if restoringAtLaunch {
            needsHandBackRecovery = false
            applyIntent()
            return
        }
        if revision != nil { return }

        // Custom fans we had applied that the helper no longer holds: control was lost.
        let lost = intent.contains { index, mode in
            mode.isCustom && appliedTracking.contains(index) && state.forcedTargets[index] == nil
        }
        // The failsafe only ever takes speeds below a fan's maximum. If the user has gone to full
        // speed since the last snapshot, what it took is the speeds they had before.
        let tookOlderSpeeds = state.thermalFailsafeActive && intentIsFullSpeedOnly
            && choiceRevision > reconciledChoice && revertReason != Self.watchdogRevertReason
        if hasCustomIntent, !tookOlderSpeeds, let revertReason {
            // The helper decided this itself. Respect it, whatever it still holds: it may not be
            // done handing fans back, or a speed sent meanwhile may have undone it. Below, those
            // fans are handed back too.
            suspend(with: .reverted(reason: revertReason))
        } else if needsHandBackRecovery && hasCustomIntent {
            // An empty or failed read can't tell us which speeds may be sent.
            guard !latestFans.isEmpty else { return }
            needsHandBackRecovery = false
            applyIntent()
            return
        } else if lost || !fansToRetry.isDisjoint(with: failedFans) {
            guard !latestFans.isEmpty else { return }
            reapplyAfterBenignLoss(retrying: lost ? failedFans : fansToRetry)
            return
        }
        needsHandBackRecovery = false
        fansToRetry = []

        appliedTracking = Set(state.forcedTargets.keys).filter { intent[$0]?.isCustom == true }

        // The helper holds a fan the user wants on Auto, or one at an old speed its curve can no
        // longer change: hand it back (the safe direction).
        for index in state.forcedTargets.keys.sorted()
        where mode(for: index) == .auto || (mode(for: index).isSensorBased && failedFans.contains(index)) {
            handBack(index)
        }
    }

    private static let watchdogRevertReason = "Client heartbeat timed out."

    /// Why the helper returned fans to macOS on its own, if that happened since the last
    /// snapshot acted on. The ID tells two reverts with the same wording apart; helpers too old
    /// to send one only have the wording to go by.
    private func unseenRevertReason(in state: HelperState) -> String? {
        guard let reason = state.lastAutomaticRevertReason else { return nil }
        if sleepHandBackSpannedLease && reason == Self.watchdogRevertReason { return nil }
        let seen = state.lastAutomaticRevertID.map { $0 == lastSeenRevertID } ?? (reason == lastSeenRevertReason)
        return seen ? nil : reason
    }

    /// Returns a fan to macOS on the app's own initiative.
    private func handBack(_ index: Int) {
        guard failedHandBacks.remove(index) == nil else { return }
        enqueue(.auto(fan: index))
    }

    /// Fans whose custom speed the helper has confirmed at least once (used to detect loss).
    @ObservationIgnored private var appliedTracking: Set<Int> = []

    private func reapplyAfterBenignLoss(retrying retried: Set<Int>) {
        let now = config.now()
        reapplyTimes = reapplyTimes.filter { now.timeIntervalSince($0) < config.reapplyWindow } + [now]
        if reapplyTimes.count > config.maxReapplies {
            reapplyTimes = []
            suspend(with: .stoppedReapplying)
            return
        }
        appliedTracking = []
        failedFans.subtract(retried)
        fansToRetry = []
        applyIntent()
    }

    /// Sets aside the speeds that must stop and removes their queued writes.
    private func suspend(with newNotice: ControlNotice, keepingChoicesAfter revision: Int? = nil) {
        let newer = intent.filter { fan, _ in
            guard let revision else { return false }
            return (latestChoiceByFan[fan] ?? 0) > revision
        }
        let stopped = intent.filter { newer[$0.key] == nil }
        if !stopped.isEmpty {
            suspendedIntent = (suspendedIntent ?? [:]).merging(stopped) { _, newest in newest }
            intent = newer
            if newNotice != .stoppedReapplying { persistIntent() }
        }
        needsHandBackRecovery = false
        queue.removeAll {
            if case .target(let fan, _, _) = $0 { return newer[fan] == nil }
            return false
        }
        syncApplyingFans()
        appliedTracking = []
        fansToRetry = []
        // Auto is the safe direction and is never cancelled.
        if newer.isEmpty && pendingPreset != .auto { pendingPreset = nil }
        // With nothing set aside, the choices made since are in force and there is nothing to say.
        if revision == nil || !stopped.isEmpty { notice = newNotice }
    }

    private func clearSuspension() {
        suspendedIntent = nil
        if let notice, case .failsafe = notice { return }
        notice = nil
    }

    /// Sends the user's intent to the helper.
    private func applyIntent() {
        guard controlAvailable, !failsafeActive || intentIsFullSpeedOnly else { return }
        if !hasCustomIntent {
            if !forcedTargets.isEmpty { enqueue(.allAuto) }
            return
        }
        var needsTempForCurve = false
        for fan in latestFans where !failedFans.contains(fan.index) {
            switch mode(for: fan.index) {
            case .auto:
                if forcedTargets[fan.index] != nil { enqueue(.auto(fan: fan.index)) }
            case .custom(let rpm):
                if let clamped = fan.clampedRPM(Double(rpm)) {
                    enqueue(.target(fan: fan.index, rpm: clamped, throttled: false))
                }
            case .sensorBased(let curve):
                guard fan.hasValidRange else { continue }
                if let reading = temperature(for: curve.sensor, in: latestTemperatures),
                   let desired = curve.targetRPM(forCelsius: reading.celsius, fan: fan) {
                    enqueue(.target(fan: fan.index, rpm: desired, throttled: false))
                } else {
                    needsTempForCurve = true
                }
            }
        }
        if needsTempForCurve { requestRefresh() }
    }

    /// Follows the newest temperatures, once for each read, as soon as the helper has answered the
    /// same poll: if it has handed the fans back, that is what counts and nothing is sent.
    private func followSensorCurves() {
        guard curvesAreDue, !isSending, reconciledGeneration == controlGeneration else { return }
        curvesAreDue = false
        evaluateSensorCurves()
    }

    /// Evaluates the active sensor-based fan curves against the newest temperatures. Every fan
    /// gets an update when hysteresis allows; with `edited`, just those fans, whatever the change.
    private func evaluateSensorCurves(edited: Set<Int>? = nil, throttled: Bool = false) {
        guard hasSensorBasedIntent, controlAvailable, !failsafeActive, !isAsleep, !isQuitting,
              !pendingLaunchRestore, !needsHandBackRecovery, !isRemovingHelper else { return }
        for fan in latestFans where edited?.contains(fan.index) ?? !failedFans.contains(fan.index) {
            guard case .sensorBased(let curve) = mode(for: fan.index), fan.hasValidRange else { continue }
            guard let reading = temperature(for: curve.sensor, in: latestTemperatures) else {
                // The read is in and the sensor isn't (or nothing was readable): hand the fan
                // back to macOS rather than holding a stale speed blind. The curve stays the
                // user's choice, so it takes over again with the next reading.
                if hasReadTemperatures, forcedTargets[fan.index] != nil { handBack(fan.index) }
                continue
            }
            guard let desired = curve.targetRPM(forCelsius: reading.celsius, fan: fan) else { continue }
            if edited != nil || curve.shouldUpdate(currentTarget: forcedTargets[fan.index], newTarget: desired, fan: fan) {
                enqueue(.target(fan: fan.index, rpm: desired, throttled: throttled))
            }
        }
    }

    // MARK: - User actions

    /// Notes a new choice for these fans. It replaces any speed still waiting to be sent for
    /// them, even when its own can't be worked out yet (a curve without a reading).
    private func recordChoice(for fans: some Sequence<Int>) {
        choiceRevision += 1
        for fan in fans {
            latestChoiceByFan[fan] = choiceRevision
            queue.removeAll { if case .target(fan, _, _) = $0 { return true } else { return false } }
        }
        syncApplyingFans()
    }

    public func applyPreset(_ preset: FanPreset) {
        guard unavailableReason(for: preset) == nil else { return }
        clearSuspension()
        failedFans = []
        pendingPreset = isAsleep || isRemovingHelper ? nil : preset
        switch preset {
        case .auto:
            intent = [:]
            persistIntent()
            enqueue(.allAuto)
        case .silent, .fullBlast:
            var newIntent: [Int: FanMode] = [:]
            for fan in fans {
                guard let rpm = fan.clampedRPM(preset == .silent ? fan.minRPM : fan.maxRPM) else { continue }
                newIntent[fan.index] = .custom(rpm: rpm)
            }
            intent = newIntent
            recordChoice(for: newIntent.keys)
            persistIntent()
            for fan in fans {
                if let rpm = newIntent[fan.index]?.customRPM {
                    enqueue(.target(fan: fan.index, rpm: rpm, throttled: false))
                } else if forcedTargets[fan.index] != nil {
                    enqueue(.auto(fan: fan.index))
                }
            }
        }
    }

    public func canUseCustom(_ fan: FanReading) -> Bool {
        controlAvailable && !failsafeActive && fan.hasValidRange
    }

    public func setMode(_ newMode: FanMode, for fanIndex: Int) {
        guard controlAvailable, let fan = fans.first(where: { $0.index == fanIndex }) else { return }
        switch newMode {
        case .auto:
            clearSuspension()
            pendingPreset = nil
            if settings.linkFans && fans.count > 1 {
                intent = [:]
                persistIntent()
                enqueue(.allAuto)
            } else {
                intent[fanIndex] = nil
                persistIntent()
                enqueue(.auto(fan: fanIndex))
            }
        case .custom(let rpm):
            guard canUseCustom(fan) else { return }
            setCustomSpeed(Double(rpm), for: fanIndex, isFinal: true)
        case .sensorBased(let curve):
            guard canUseCustom(fan) else { return }
            setSensorCurve(curve, for: fanIndex, isFinal: true)
        }
    }

    /// Switches a fan to Fixed custom speed, starting from where it is now so nothing jumps.
    public func beginCustom(for fanIndex: Int) {
        guard let fan = fans.first(where: { $0.index == fanIndex }), canUseCustom(fan) else { return }
        let measured = latestFans.first(where: { $0.index == fanIndex })?.currentRPM ?? fan.currentRPM
        let start = forcedTargets[fanIndex].map(Double.init)
            ?? (Format.isPlausibleRPM(measured) ? measured : fan.minRPM)
        setCustomSpeed(start, for: fanIndex, isFinal: true)
    }

    /// Switches a fan to a Sensor-based curve (reusing an existing curve or defaulting to CPU 55–90 °C).
    public func beginSensorCurve(for fanIndex: Int) {
        guard let fan = fans.first(where: { $0.index == fanIndex }), canUseCustom(fan) else { return }
        let existingCurve = mode(for: fanIndex).sensorCurve
            ?? intent.values.compactMap(\.sensorCurve).first
            ?? SensorCurve()
        setSensorCurve(existingCurve, for: fanIndex, isFinal: true)
    }

    /// Updates a fan's sensor-based curve (synced across all fans when `settings.linkFans` is on).
    public func setSensorCurve(_ rawCurve: SensorCurve, for fanIndex: Int, isFinal: Bool) {
        guard controlAvailable, !failsafeActive,
              let fan = fans.first(where: { $0.index == fanIndex }),
              fan.hasValidRange else { return }
        let curve = SensorCurve(sensor: rawCurve.sensor, minTempC: rawCurve.minTempC, maxTempC: rawCurve.maxTempC)
        clearSuspension()
        pendingPreset = nil

        let targetFans = (settings.linkFans && fans.count > 1)
            ? fans.filter(\.hasValidRange)
            : [fan]
        var changed = false
        for f in targetFans {
            if intent[f.index] != .sensorBased(curve) {
                intent[f.index] = .sensorBased(curve)
                changed = true
            }
        }
        if isFinal {
            persistIntent()
        } else if !changed {
            return
        }

        let edited = Set(targetFans.map(\.index))
        recordChoice(for: edited)
        failedFans.subtract(edited)
        if temperature(for: curve.sensor, in: latestTemperatures) != nil {
            evaluateSensorCurves(edited: edited, throttled: !isFinal)
        } else {
            requestRefresh()
        }
    }

    /// Changes a fan's curve starting from the one in force now; with no change, commits it.
    /// A slider's callbacks can follow each other before its card is redrawn, so the curve the
    /// card was drawn with may already be out of date. Does nothing once the fan has left its
    /// curve, as it can in the middle of a drag.
    func editSensorCurve(for fanIndex: Int, isFinal: Bool, _ change: (inout SensorCurve) -> Void = { _ in }) {
        guard var curve = mode(for: fanIndex).sensorCurve else { return }
        change(&curve)
        setSensorCurve(curve, for: fanIndex, isFinal: isFinal)
    }

    /// The UI boundary for speeds: snaps to a 25 rpm grid, then clamps to exactly the rated range.
    /// While dragging, pass `isFinal: false` (throttled); on release, `isFinal: true` (always sent).
    public func setCustomSpeed(_ requested: Double, for fanIndex: Int, isFinal: Bool) {
        guard controlAvailable, !failsafeActive,
              let fan = fans.first(where: { $0.index == fanIndex }),
              let rpm = fan.clampedRPM(Self.snap(requested, for: fan)),
              let lower = fan.ratedLowerRPM, let upper = fan.ratedUpperRPM else { return }
        clearSuspension()
        pendingPreset = nil

        let fraction = Double(rpm - lower) / Double(max(1, upper - lower))
        let targetFans: [(FanReading, Int)]
        if settings.linkFans && fans.count > 1 {
            targetFans = fans.compactMap { other in
                if other.index == fan.index { return (other, rpm) }
                let scaled = other.minRPM + fraction * (other.maxRPM - other.minRPM)
                guard let clamped = other.clampedRPM(Self.snap(scaled, for: other)) else { return nil }
                return (other, clamped)
            }
        } else {
            targetFans = [(fan, rpm)]
        }

        var anyChanged = false
        for (targetFan, targetRPM) in targetFans {
            if intent[targetFan.index] != .custom(rpm: targetRPM) {
                intent[targetFan.index] = .custom(rpm: targetRPM)
                anyChanged = true
            }
        }
        if isFinal {
            persistIntent()
        } else if !anyChanged {
            return // nothing new to send mid-drag
        }
        let edited = targetFans.map(\.0.index)
        recordChoice(for: edited)
        failedFans.subtract(edited)
        for (targetFan, targetRPM) in targetFans {
            enqueue(.target(fan: targetFan.index, rpm: targetRPM, throttled: !isFinal))
        }
    }

    /// Changes a fan's fixed speed starting from the one in force now; with no change, commits
    /// it. Like `editSensorCurve`, it does nothing once the fan has left its fixed speed.
    func editCustomSpeed(for fanIndex: Int, isFinal: Bool, _ change: (Double) -> Double = { $0 }) {
        guard let rpm = mode(for: fanIndex).customRPM else { return }
        setCustomSpeed(change(Double(rpm)), for: fanIndex, isFinal: isFinal)
    }

    // MARK: - Saved Presets

    public func saveCurrentAsPreset(named rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, canSaveCurrentAsPreset else { return }
        var snapshot: [Int: FanMode] = [:]
        for fan in fans {
            snapshot[fan.index] = mode(for: fan.index)
        }
        settings.savedPresets.append(SavedPreset(name: name, modes: snapshot))
    }

    public func applySavedPreset(_ preset: SavedPreset) {
        guard controlAvailable else { return }
        if failsafeActive {
            show("Saved presets return once your Mac cools below \(resumeTemperatureText).", kind: .info)
            return
        }
        clearSuspension()
        failedFans = []
        pendingPreset = nil
        var newIntent: [Int: FanMode] = [:]
        for fan in fans {
            let desired = preset.modes[fan.index] ?? .auto
            if desired.isCustom && !fan.hasValidRange { continue }
            if desired.isCustom { newIntent[fan.index] = desired }
        }
        intent = newIntent
        recordChoice(for: newIntent.keys)
        persistIntent()
        applyIntent()
    }

    public func deleteSavedPreset(id: UUID) {
        settings.savedPresets.removeAll { $0.id == id }
    }

    static func snap(_ value: Double, for fan: FanReading) -> Double {
        guard value.isFinite else { return value }
        // Never past the middle, or one end of a very narrow range would swallow the other.
        let reach = min(12.5, (fan.maxRPM - fan.minRPM) / 2)
        if value >= fan.maxRPM - reach { return fan.maxRPM }
        if value <= fan.minRPM + reach { return fan.minRPM }
        return (value / 25).rounded() * 25
    }

    public func restoreSuspendedSettings() {
        guard canRestoreSuspended, let saved = suspendedIntent else { return }
        suspendedIntent = nil
        notice = nil
        pendingPreset = nil
        intent = intent.merging(saved) { chosenSince, _ in chosenSince }
        recordChoice(for: saved.keys)
        persistIntent()
        reapplyTimes = []
        applyIntent()
    }

    public func dismissNotice() {
        if case .failsafe = notice { return }
        notice = nil
        suspendedIntent = nil
    }

    public func dismissMessage() { message = nil }

    // MARK: - Setup

    public func enableFanControl() async {
        guard !isInstalling else { return }
        isInstalling = true
        setupMessage = nil
        defer { isInstalling = false }
        do {
            try await services.control.install()
            let status = await services.control.status()
            apply(status: status, generationAtStart: controlGeneration)
            if !controlAvailable {
                setupMessage = InlineMessage(text: "Setup finished, but the helper isn't answering yet. Try again in a moment.", kind: .error)
            }
        } catch FanControlError.installCancelled {
            setupMessage = InlineMessage(text: "Setup was cancelled. Nothing was changed.", kind: .info)
        } catch {
            setupMessage = InlineMessage(text: Self.describe(error), kind: .error)
        }
    }

    public func removeHelper() async {
        guard !isRemovingHelper else { return }
        isRemovingHelper = true
        queue.removeAll()
        syncApplyingFans()
        await drainTask?.value
        await helperRefreshTask?.value
        do {
            try await services.control.uninstall()
        } catch {
            isRemovingHelper = false
            appliedTracking = []
            needsHandBackRecovery = true
            requestRefresh()
            if case FanControlError.installCancelled = error {
                show("Nothing was removed.", kind: .info)
            } else {
                show(Self.describe(error), kind: .error)
            }
            return
        }
        intent = [:]
        persistIntent()
        suspendedIntent = nil
        notice = nil
        appliedTracking = []
        let status = await services.control.status()
        isRemovingHelper = false
        needsHandBackRecovery = false
        apply(status: status, generationAtStart: controlGeneration)
        show("Helper removed. Fans are managed by macOS.", kind: .info)
    }

    // MARK: - Settings

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try loginItem.setEnabled(enabled)
        } catch {
            show("Couldn't change Launch at Login. \(error.localizedDescription)", kind: .error)
        }
        loginItemState = loginItem.currentState()
    }

    public func openLoginItemsSettings() { loginItem.openSystemSettings() }

    // MARK: - System events

    /// Marks the committed transition immediately, before any asynchronous hand-back work.
    func beginSystemSleep() -> Task<Bool, Never> {
        powerGeneration += 1
        isAsleep = true
        stopPolling()
        queue.removeAll()
        syncApplyingFans()
        if let sleepHandBack { return sleepHandBack }

        let activeWrite = inFlight == nil ? nil : drainTask
        let mustHandBack = activeWrite != nil || !forcedTargets.isEmpty || (controlAvailable && hasCustomIntent)
        let handBackStarted = config.now()
        let work = Task {
            await activeWrite?.value
            let confirmed: Bool
            if mustHandBack {
                do {
                    try await services.control.setAllAuto()
                    confirmed = true
                } catch {
                    confirmed = false
                }
            } else {
                confirmed = true
            }
            // If the helper could not confirm Auto, closing our session asks it to recover.
            await services.control.disconnectIfIdle()
            let timeout = FanSafetyLimits.watchdogTimeout
            let leaseAgeAtSleep = handBackStarted.timeIntervalSince(lastKnownLeaseAt)
            // A lease already old enough to expire before sleep may have a real awake revert.
            if mustHandBack, (0..<timeout).contains(leaseAgeAtSleep),
               config.now().timeIntervalSince(handBackStarted) >= timeout {
                sleepHandBackSpannedLease = true
            }
            forcedTargets = [:]
            appliedTracking = []
            failedFans = []
            failedHandBacks = []
            sleepHandBack = nil
            return confirmed
        }
        sleepHandBack = work
        return work
    }

    public func systemWillSleep() async {
        _ = await beginSystemSleep().value
    }

    /// After wake, wait for Auto and for a fresh helper snapshot before either mode resumes.
    public func systemDidWake() async {
        guard isAsleep, !Task.isCancelled, !isQuitting else { return }
        let power = powerGeneration
        _ = await sleepHandBack?.value
        await helperRefreshTask?.value
        guard power == powerGeneration, isAsleep, !Task.isCancelled, !isQuitting else { return }
        needsHandBackRecovery = true
        latestTemperatures = []
        latestTemperaturesAreComplete = false
        hasReadTemperatures = false
        isAsleep = false
        refreshOwed = true
        await refresh()
        if power == powerGeneration, started { startPolling() }
    }

    /// Before quitting: hand every fan back (best effort). The saved intent is kept for next launch.
    public func prepareForQuit() async {
        isQuitting = true
        stopPolling()
        queue.removeAll()
        syncApplyingFans()
        await drainTask?.value
        if controlAvailable {
            try? await services.control.setAllAuto()
        }
        forcedTargets = [:]
    }

    // MARK: - Control queue

    func enqueue(_ op: ControlOp) {
        guard !isAsleep, !isRemovingHelper else { return }
        switch op {
        case .allAuto:
            queue.removeAll()
        case .auto(let fan), .target(let fan, _, _):
            queue.removeAll { $0.fan == fan } // the newest request for a fan wins
        }
        queue.append(op)
        syncApplyingFans()
        if drainTask == nil {
            isSending = true
            drainFailed = false
            drainTask = Task { [weak self] in await self?.drain() }
        }
    }

    private func drain() async {
        while !queue.isEmpty {
            let op = queue.removeFirst()
            let power = powerGeneration
            currentOp = op
            if case .target(let fan, _, true) = op, let last = lastTargetSentAt[fan] {
                let wait = config.sliderThrottle - config.now().timeIntervalSince(last)
                if wait > 0 {
                    let choice = latestChoiceByFan[fan]
                    startOwedRefresh() // nothing is with the helper while this waits
                    await config.sleeper(wait)
                    // A newer choice or request for this fan arrived while waiting: it supersedes this one.
                    if latestChoiceByFan[fan] != choice || queue.contains(where: { $0.fan == fan || $0 == .allAuto }) { continue }
                }
            }
            // The user's wish for this fan was withdrawn while the write waited its turn (the
            // helper took control back, or the fan went to Auto): never send a stale speed.
            guard power == powerGeneration, !isAsleep, !isQuitting else { continue }
            if case .target(let fan, _, _) = op, intent[fan]?.isCustom != true { continue }
            let revision = choiceRevision
            inFlight = op
            let applied = await execute(op, choiceRevision: revision)
            inFlight = nil
            if case .target(let fan, let rpm, _) = op {
                if applied {
                    // An identical newer request still matters if this one was refused.
                    if !queue.contains(.allAuto) {
                        queue.removeAll {
                            if case .target(fan, rpm, _) = $0 { return true }
                            return false
                        }
                    }
                } else if !isAsleep && !isQuitting && !isRemovingHelper {
                    // A fresh snapshot must explain the refusal before another target goes out.
                    await startHelperRefresh(reconcilingRefusalAfter: revision).value
                }
            }
            currentOp = nil
            syncApplyingFans()
        }
        currentOp = nil
        syncApplyingFans()
        drainTask = nil
        isSending = false
        pendingPreset = nil
        // Confirm what the helper holds and pick up the new speeds right away instead of at
        // the next poll. After a failed write only a reading that was already owed runs, and it
        // doesn't repeat the write (see `failedFans` and `failedHandBacks`), so a write that
        // keeps failing can't turn into a tight retry loop.
        if helperRefreshTask != nil { helperRefreshOwed = true }
        if drainFailed { startOwedRefresh() } else { requestRefresh() }
    }

    /// Publishes which fans have a write queued or with the helper.
    private func syncApplyingFans() {
        var pending = Set<Int>()
        for op in queue + (currentOp.map { [$0] } ?? []) {
            if let fan = op.fan {
                pending.insert(fan)
            } else {
                pending.formUnion(fans.map(\.index))
            }
        }
        if pending != applyingFans { applyingFans = pending }
    }

    private func execute(_ op: ControlOp, choiceRevision revision: Int) async -> Bool {
        controlGeneration += 1
        defer { controlGeneration += 1 }
        do {
            switch op {
            case .target(let fan, let rpm, _):
                let sentAt = config.now()
                lastTargetSentAt[fan] = sentAt
                let startsLease = forcedTargets.isEmpty && appliedTracking.isEmpty
                let applied = try await services.control.setTarget(fanIndex: fan, rpm: rpm)
                if startsLease { lastKnownLeaseAt = max(lastKnownLeaseAt, sentAt) }
                forcedTargets[fan] = applied
                failedFans.remove(fan)
                fansToRetry.remove(fan)
                if intent[fan]?.isCustom == true { appliedTracking.insert(fan) }
            case .auto(let fan):
                try await services.control.setAuto(fanIndex: fan)
                forcedTargets[fan] = nil
                appliedTracking.remove(fan)
            case .allAuto:
                try await services.control.setAllAuto()
                forcedTargets = [:]
                appliedTracking = []
            }
        } catch {
            drainFailed = true
            if choiceRevision == revision { pendingPreset = nil }
            switch op {
            case .target(let fan, _, _):
                // A newer choice made meanwhile hasn't been tried yet, so it hasn't failed.
                if intent[fan]?.isCustom == true, (latestChoiceByFan[fan] ?? 0) <= revision {
                    failedFans.insert(fan)
                    // Lost on the way is not refused. The helper may already be back.
                    switch error {
                    case FanControlError.helperUnreachable, FanControlError.rejected("The control request ended."):
                        fansToRetry.insert(fan)
                    default:
                        fansToRetry.remove(fan)
                    }
                }
            case .auto(let fan): failedHandBacks.insert(fan)
            case .allAuto: failedHandBacks.formUnion(forcedTargets.keys)
            }
            show(Self.describe(error), kind: .error)
            if let error = error as? FanControlError {
                switch error {
                case .rejected, .helperUnreachable, .helperNotInstalled:
                    refreshOwed = true
                    helperRefreshOwed = true
                default: break
                }
            }
            return false
        }
        return true
    }

    /// True once every queued write has been sent and the reading that follows it is in. With
    /// polling stopped, nothing more happens until something calls the model. Used by tests.
    var isIdle: Bool { drainTask == nil && followUpRefresh == nil && helperRefreshTask == nil }

    /// Waits until the model is idle. Used by tests.
    public func waitUntilIdle() async {
        while let task = drainTask ?? followUpRefresh ?? helperRefreshTask { await task.value }
    }

    // MARK: - Helpers

    private func persistIntent() { coder.save(intent) }

    func show(_ text: String, kind: InlineMessage.Kind) {
        let newMessage = InlineMessage(text: text, kind: kind)
        message = newMessage
        messageTask?.cancel()
        let duration = config.messageDuration
        let sleeper = config.sleeper
        messageTask = Task { [weak self] in
            await sleeper(duration)
            guard !Task.isCancelled, let self, self.message?.id == newMessage.id else { return }
            self.message = nil
        }
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? LocalizedError, let text = error.errorDescription { return text }
        return error.localizedDescription
    }
}
