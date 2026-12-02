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
    /// nil until the first check completes.
    public private(set) var helperStatus: HelperStatus? {
        didSet {
            updateMenuBarStatus()
            pollCadenceMayHaveChanged()
        }
    }
    public private(set) var helperState: HelperState?
    /// What the helper is holding (fan index → applied RPM). The source of truth for "applied".
    public private(set) var forcedTargets: [Int: Int] = [:] {
        didSet {
            if forcedTargets != oldValue {
                updateMenuBarStatus()
                pollCadenceMayHaveChanged()
            }
        }
    }
    /// Everything the menu bar item shows. Assigned only when it actually changes.
    public private(set) var menuBarStatus = MenuBarStatus(manual: false, text: nil, spoken: "Fans on automatic")

    // MARK: What the user wants

    public private(set) var intent: [Int: FanMode] = [:] {
        didSet { if intent != oldValue { pollCadenceMayHaveChanged() } }
    }
    /// The preset the user just picked, from the click until the helper has answered for every
    /// fan. The picker shows it as "applying"; only `activePreset` ever means "applied".
    public private(set) var pendingPreset: FanPreset?
    /// Fans with a write queued or on its way to the helper.
    public private(set) var applyingFans: Set<Int> = []
    /// Intent set aside when the helper took control back; offered for restore.
    public private(set) var suspendedIntent: [Int: FanMode]?
    public private(set) var notice: ControlNotice?
    public private(set) var message: InlineMessage?

    public var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            coder.save(settings)
            updateMenuBarStatus()
            if settings.readout != oldValue.readout { pollCadenceMayHaveChanged() }
            if settings.readout.showsTemperature && !oldValue.readout.showsTemperature {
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
    /// A reading is owed as soon as the write or refresh now running is out of the way.
    @ObservationIgnored private var refreshOwed = false
    /// Set when a write failed so the owed follow-up also re-checks the helper even if idle.
    @ObservationIgnored private var helperRefreshOwed = false
    @ObservationIgnored private var followUpRefresh: Task<Void, Never>?
    @ObservationIgnored private var isQuitting = false
    @ObservationIgnored private(set) var isAsleep = false
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    /// The interval the poll loop is sleeping through right now (nil while it isn't sleeping).
    @ObservationIgnored private var loopInterval: TimeInterval?
    @ObservationIgnored private var lastSeenRevertReason: String?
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
            guard let rpm = mode.customRPM else { return true }
            let fan = latestFans.first { $0.index == index } ?? fans.first { $0.index == index }
            guard let fan, let top = fan.clampedRPM(fan.maxRPM) else { return false }
            return rpm >= top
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

    public func mode(for fanIndex: Int) -> FanMode { intent[fanIndex] ?? .auto }

    /// The speed the helper reports it is holding for this fan, if any.
    public func appliedRPM(for fanIndex: Int) -> Int? { forcedTargets[fanIndex] }

    /// True while a change for this fan is queued or with the helper, so the speed shown as
    /// held may be about to change.
    public func isApplying(_ fanIndex: Int) -> Bool { applyingFans.contains(fanIndex) }

    public var canRestoreSuspended: Bool {
        suspendedIntent != nil && controlAvailable && !failsafeActive
    }

    /// The preset that matches what the fans are really doing, or nil (custom).
    public var activePreset: FanPreset? {
        guard !fans.isEmpty else { return nil }
        if controlAvailable {
            if forcedTargets.isEmpty { return .auto }
        } else {
            return fans.contains(where: \.isForced) ? nil : .auto
        }
        guard fans.allSatisfy(\.hasValidRange), forcedTargets.count == fans.count else { return nil }
        func matches(_ bound: (FanReading) -> Double) -> Bool {
            fans.allSatisfy { fan in
                guard let applied = forcedTargets[fan.index], let expected = fan.clampedRPM(bound(fan)) else { return false }
                return abs(applied - expected) <= 1
            }
        }
        if matches({ $0.minRPM }) { return .silent }
        if matches({ $0.maxRPM }) { return .fullBlast }
        return nil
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
        let needsHeartbeat = anyFanForced || hasCustomIntent || isSending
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
        guard loopTask != nil, let current = loopInterval, pollInterval < current else { return }
        startPolling()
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
        if settings.readout.showsFanSpeed, let fastest = latestFans.map(\.currentRPM).max() {
            parts.append(Format.rpmCompact(fastest))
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
    static func steadyDegrees(_ value: Double, previous: Int?) -> Int {
        if let previous, abs(value - Double(previous)) < 1 { return previous }
        return Int(value.rounded())
    }

    private func updateShownTemperature() {
        guard let hot = Self.hottest(in: latestTemperatures) else {
            shownTemperature = nil
            return
        }
        let unit = settings.unit
        let previous = shownTemperature?.unit == unit ? shownTemperature?.degrees : nil
        shownTemperature = (unit, Self.steadyDegrees(Format.convert(hot.celsius, to: unit), previous: previous))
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
        loginItemState = loginItem.currentState()
        await refresh()
        startPolling()
    }

    public func startPolling() {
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
            && !pendingLaunchRestore
            && steadyStatus
            && !anyFanForced
            && forcedTargets.isEmpty
            && !hasCustomIntent
            && !isSending
            && !failsafeActive
            && !failsafeTookControl
    }

    private func disconnectHelperIfIdle() {
        guard helperCanSleep else { return }
        let control = services.control
        Task { await control.disconnectIfIdle() }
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
        // A helper call already running may have started before the write that owes a
        // reading, so that reading stays owed and runs once the call is through.
        if helperRefreshTask == nil { refreshOwed = false }

        let fanService = services.fans
        let temperatureService = services.temperatures
        // Temperatures only when something shows them; discovery waits until then too. The
        // closed panel's menu bar needs only the hottest well-known sensor.
        let wantTemperatures = isPanelOpen || settings.readout.showsTemperature
        let wellKnownOnly = !isPanelOpen

        let fanTask = Task.detached(priority: .utility) { () -> Result<[FanReading], Error> in
            Result { try fanService.readFans() }
        }
        let temperatureTask: Task<[TemperatureReading], Never>? = wantTemperatures
            ? Task.detached(priority: .utility) { temperatureService.readTemperatures(wellKnownOnly: wellKnownOnly) }
            : nil

        switch await fanTask.value {
        case .success(let readings):
            latestFans = readings
            if !hasLoadedFans { hasLoadedFans = true }
            if fanReadError != nil { fanReadError = nil }
        case .failure(let error):
            latestFans = []
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if fanReadError != text { fanReadError = text }
        }
        publishReadings(force: false)

        // The helper call (also the heartbeat) goes out once the fans are known (the launch
        // restore and re-applying work from them) and runs alongside the temperature read.
        // During background polls when every fan is on Auto and the panel is closed, skip
        // waking the helper so the root daemon stays exited at zero RAM/CPU.
        let helperTask: Task<Void, Never>?
        if !waitingForHelper && helperCanSleep && helperRefreshTask == nil {
            helperTask = nil
        } else {
            helperTask = helperRefreshTask ?? startHelperRefresh()
        }

        if let temperatureTask {
            latestTemperatures = await temperatureTask.value
            latestTemperaturesAreComplete = !wellKnownOnly
            publishReadings(force: false)
        }
        updateMenuBarStatus()
        isRefreshing = false
        // A reading owed meanwhile (the panel opened during a well-known-only read) needn't
        // wait for the helper either.
        startOwedRefresh()

        if waitingForHelper, let helperTask { await helperTask.value }
        disconnectHelperIfIdle()
        startOwedRefresh()
    }

    private func startHelperRefresh() -> Task<Void, Never> {
        let task = Task { [weak self] in
            await self?.refreshHelper()
            self?.helperRefreshTask = nil
            self?.startOwedRefresh()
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
        guard refreshOwed, followUpRefresh == nil, !isRefreshing, inFlight == nil,
              !isAsleep, !isQuitting, !isRemovingHelper else { return }
        let checkHelper = helperRefreshOwed
        helperRefreshOwed = false
        followUpRefresh = Task { [weak self] in
            await self?.refresh(waitingForHelper: checkHelper)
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

    private func refreshHelper() async {
        let generation = controlGeneration
        if controlAvailable {
            do {
                let state = try await services.control.state()
                handle(state: state, generationAtStart: generation)
                return
            } catch {
                // Fall through and ask for the status, which classifies the problem.
            }
        }
        let status = await services.control.status()
        apply(status: status, generationAtStart: generation)
    }

    private func apply(status: HelperStatus, generationAtStart: Int) {
        helperStatus = status
        switch status {
        case .ready(let state):
            handle(state: state, generationAtStart: generationAtStart)
            if pendingLaunchRestore {
                pendingLaunchRestore = false
                performLaunchRestore()
            }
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
    }

    /// Applied once, the first time the helper is reachable after launch.
    private func performLaunchRestore() {
        guard let state = helperState else { return }
        if settings.restoreOnLaunch && hasCustomIntent {
            if state.thermalFailsafeActive && !intentIsFullSpeedOnly {
                suspend(with: .failsafe(hottestCelsius: state.hottestCelsius))
            } else {
                applyIntent()
            }
        } else {
            if !settings.restoreOnLaunch && !intent.isEmpty {
                intent = [:]
                persistIntent()
            }
            if !state.forcedTargets.isEmpty { enqueue(.allAuto) }
        }
    }

    /// Reconciles a helper state snapshot with the user's intent.
    private func handle(state: HelperState, generationAtStart: Int) {
        helperState = state

        // A snapshot taken while a write was in flight may predate that write.
        let trustworthy = !isSending && generationAtStart == controlGeneration
        // Only a snapshot that is acted on counts as having seen the helper's revert reason.
        // Otherwise a poll that overlaps a write would use the reason up, and the next poll
        // would mistake the helper's own decision for a benign loss and re-apply over it.
        defer { if trustworthy { lastSeenRevertReason = state.lastAutomaticRevertReason } }
        if trustworthy { forcedTargets = state.forcedTargets }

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

        guard trustworthy, !pendingLaunchRestore else { return }

        // Custom fans we had applied that the helper no longer holds: control was lost.
        let lost = intent.contains { index, mode in
            mode.isCustom && appliedTracking.contains(index) && state.forcedTargets[index] == nil
        }
        if lost {
            if let reason = state.lastAutomaticRevertReason, reason != lastSeenRevertReason {
                // The helper decided this itself. Respect it; don't fight.
                suspend(with: .reverted(reason: reason))
                return
            }
            reapplyAfterBenignLoss()
            return
        }

        appliedTracking = Set(state.forcedTargets.keys).filter { intent[$0]?.isCustom == true }

        // The helper holds a fan the user wants on Auto: hand it back (the safe direction).
        for index in state.forcedTargets.keys.sorted() where mode(for: index) == .auto {
            enqueue(.auto(fan: index))
        }
    }

    /// Fans whose custom speed the helper has confirmed at least once (used to detect loss).
    @ObservationIgnored private var appliedTracking: Set<Int> = []

    private func reapplyAfterBenignLoss() {
        let now = config.now()
        reapplyTimes = reapplyTimes.filter { now.timeIntervalSince($0) < config.reapplyWindow } + [now]
        if reapplyTimes.count > config.maxReapplies {
            reapplyTimes = []
            suspend(with: .stoppedReapplying)
            return
        }
        appliedTracking = []
        applyIntent()
    }

    /// Shows every fan as Auto, sets the user's custom intent aside, and stops sending targets.
    private func suspend(with newNotice: ControlNotice) {
        if hasCustomIntent {
            if suspendedIntent == nil { suspendedIntent = intent }
            intent = [:]
            persistIntent()
        }
        queue.removeAll { if case .target = $0 { return true } else { return false } }
        syncApplyingFans()
        appliedTracking = []
        // Auto is the safe direction and is never cancelled; anything else no longer applies.
        if pendingPreset != .auto { pendingPreset = nil }
        notice = newNotice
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
        for fan in fans {
            switch mode(for: fan.index) {
            case .auto:
                if forcedTargets[fan.index] != nil { enqueue(.auto(fan: fan.index)) }
            case .custom(let rpm):
                if let clamped = fan.clampedRPM(Double(rpm)) {
                    enqueue(.target(fan: fan.index, rpm: clamped, throttled: false))
                } else {
                    intent[fan.index] = nil
                }
            }
        }
    }

    // MARK: - User actions

    public func applyPreset(_ preset: FanPreset) {
        guard unavailableReason(for: preset) == nil else { return }
        clearSuspension()
        pendingPreset = preset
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
            intent[fanIndex] = nil
            persistIntent()
            enqueue(.auto(fan: fanIndex))
        case .custom(let rpm):
            guard canUseCustom(fan) else { return }
            setCustomSpeed(Double(rpm), for: fanIndex, isFinal: true)
        }
    }

    /// Switches a fan to Custom, starting from where it is now so nothing jumps.
    public func beginCustom(for fanIndex: Int) {
        guard let fan = fans.first(where: { $0.index == fanIndex }), canUseCustom(fan) else { return }
        let measured = latestFans.first(where: { $0.index == fanIndex })?.currentRPM ?? fan.currentRPM
        let start = Double(forcedTargets[fanIndex] ?? Int(measured))
        setCustomSpeed(start, for: fanIndex, isFinal: true)
    }

    /// The UI boundary for speeds: snaps to a 25 rpm grid, then clamps to exactly the rated range.
    /// While dragging, pass `isFinal: false` (throttled); on release, `isFinal: true` (always sent).
    public func setCustomSpeed(_ requested: Double, for fanIndex: Int, isFinal: Bool) {
        guard controlAvailable, !failsafeActive,
              let fan = fans.first(where: { $0.index == fanIndex }),
              let rpm = fan.clampedRPM(Self.snap(requested, for: fan)) else { return }
        clearSuspension()
        pendingPreset = nil
        let previous = intent[fanIndex]
        intent[fanIndex] = .custom(rpm: rpm)
        if isFinal {
            persistIntent()
        } else if previous == .custom(rpm: rpm) {
            return // nothing new to send mid-drag
        }
        enqueue(.target(fan: fanIndex, rpm: rpm, throttled: !isFinal))
    }

    static func snap(_ value: Double, for fan: FanReading) -> Double {
        guard value.isFinite else { return value }
        if value >= fan.maxRPM - 12.5 { return fan.maxRPM }
        if value <= fan.minRPM + 12.5 { return fan.minRPM }
        return (value / 25).rounded() * 25
    }

    public func restoreSuspendedSettings() {
        guard canRestoreSuspended, let saved = suspendedIntent else { return }
        suspendedIntent = nil
        notice = nil
        pendingPreset = nil
        intent = saved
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
        defer { isRemovingHelper = false }
        queue.removeAll()
        syncApplyingFans()
        await drainTask?.value
        do {
            try await services.control.uninstall()
            intent = [:]
            persistIntent()
            suspendedIntent = nil
            notice = nil
            appliedTracking = []
            let status = await services.control.status()
            apply(status: status, generationAtStart: controlGeneration)
            show("Helper removed. Fans are managed by macOS.", kind: .info)
        } catch FanControlError.installCancelled {
            show("Nothing was removed.", kind: .info)
        } catch {
            show(Self.describe(error), kind: .error)
        }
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

    /// Before sleep: hand every fan back to macOS (the helper also does this if we vanish).
    public func systemWillSleep() async {
        isAsleep = true
        stopPolling()
        queue.removeAll()
        syncApplyingFans()
        await drainTask?.value
        if controlAvailable && (!forcedTargets.isEmpty || hasCustomIntent) {
            try? await services.control.setAllAuto()
        }
        await services.control.disconnectIfIdle()
        forcedTargets = [:]
        appliedTracking = []
    }

    /// After wake: re-apply the user's intent unless the helper's failsafe says otherwise.
    public func systemDidWake() async {
        isAsleep = false
        await refresh()
        if controlAvailable && suspendedIntent == nil && hasCustomIntent {
            applyIntent()
        }
        if started { startPolling() }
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
        guard !isAsleep else { return }
        switch op {
        case .allAuto:
            queue.removeAll()
        case .auto(let fan):
            queue.removeAll { $0.fan == fan } // the newest request for a fan wins
        case .target(let fan, let rpm, _):
            queue.removeAll { $0.fan == fan }
            // This exact speed is already on its way to this fan and nothing queued would
            // undo it, so sending it again would only cost another round trip.
            if case .target(let flyingFan, let flyingRPM, _)? = inFlight,
               flyingFan == fan, flyingRPM == rpm, !queue.contains(.allAuto) {
                syncApplyingFans()
                return
            }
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
            currentOp = op
            if case .target(let fan, _, true) = op, let last = lastTargetSentAt[fan] {
                let wait = config.sliderThrottle - config.now().timeIntervalSince(last)
                if wait > 0 {
                    startOwedRefresh() // nothing is with the helper while this waits
                    await config.sleeper(wait)
                    // A newer request for this fan arrived while waiting: it supersedes this one.
                    if queue.contains(where: { $0.fan == fan || $0 == .allAuto }) { continue }
                }
            }
            // The user's wish for this fan was withdrawn while the write waited its turn (the
            // helper took control back, or the fan went to Auto): never send a stale speed.
            if case .target(let fan, _, _) = op, intent[fan]?.isCustom != true { continue }
            inFlight = op
            await execute(op)
            inFlight = nil
            currentOp = nil
            syncApplyingFans()
        }
        currentOp = nil
        syncApplyingFans()
        drainTask = nil
        isSending = false
        pendingPreset = nil
        // Confirm what the helper holds and pick up the new speeds right away instead of at
        // the next poll. After a failed write only a reading that was already owed runs, so a
        // write that keeps failing can't turn into a tight retry loop.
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

    private func execute(_ op: ControlOp) async {
        controlGeneration += 1
        defer { controlGeneration += 1 }
        do {
            switch op {
            case .target(let fan, let rpm, _):
                lastTargetSentAt[fan] = config.now()
                let applied = try await services.control.setTarget(fanIndex: fan, rpm: rpm)
                forcedTargets[fan] = applied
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
            pendingPreset = nil
            show(Self.describe(error), kind: .error)
            if let error = error as? FanControlError {
                switch error {
                case .rejected, .helperUnreachable, .helperNotInstalled:
                    refreshOwed = true // find out where things stand once the queue is through
                    helperRefreshOwed = true
                default: break
                }
            }
        }
    }

    /// Waits until every queued write has been sent and the reading that follows it is in.
    /// Used by tests.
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
