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
    /// The helper reported a thermal hand-back before confirming the current temperature state.
    case thermalReverted
    /// The helper's thermal failsafe is active right now.
    case failsafe(hottestCelsius: Double?)
    /// The failsafe has cleared; the user's earlier settings can be restored.
    case cooled
    /// The helper returned fans to macOS on its own (watchdog, hardware error).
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
    /// Losses of control that no revert explains (the helper restarted, an answer never came)
    /// tolerated inside `reapplyWindow` before the app stops re-applying.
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
    /// Not `Date`: setting the Mac's clock back would hold up everything that waits its turn.
    public var now: @Sendable () -> ContinuousClock.Instant = { .now }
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
        didSet {
            if !fans.elementsEqual(oldValue, by: { $0.isForced == $1.isForced }) { pollCadenceMayHaveChanged() }
        }
    }
    /// True once at least one fan read has succeeded, distinguishing initial load from a fanless Mac.
    public private(set) var hasLoadedFans = false
    public private(set) var fanReadError: String?
    /// The last full list, with fresher values merged in on opening. A subset never replaces it.
    public private(set) var temperatures: [TemperatureReading] = []
    /// Shared by the summary pill and the temperature tiles. The collapsed pill can update
    /// independently of the full list, including when a previously readable sensor disappears.
    public private(set) var headlineTemperatures: [HeadlineTemperature] = []
    @ObservationIgnored public private(set) var latestFans: [FanReading] = []
    /// The write generation when the newest successful fan read began.
    @ObservationIgnored private var latestFanReadGeneration: Int?
    /// When the last successful fan read came in, and the phase it gave each fan.
    @ObservationIgnored private var lastFanPhases: (at: ContinuousClock.Instant, phases: [Int: FanPhase])?
    /// When macOS's stop ends for each fan in one whose start the readings caught.
    @ObservationIgnored private var stopEnds: [Int: ContinuousClock.Instant] = [:]
    /// Whole seconds until each fan in a stop with a known end may start (see `FanPhase.stopping`).
    /// Published with `fans`, so it counts down with the panel's readings.
    private(set) var secondsUntilStart: [Int: Int] = [:]
    /// Readings at most this far apart pin down when a stop began closely enough for a countdown.
    private static let stopBeginPrecision: Duration = .milliseconds(2500)
    /// The newest temperatures. While the panel is closed or collapsed these may be only the well-known
    /// sensors (see `latestTemperaturesAreComplete`), which is all the menu bar and the
    /// spoken status need: `hottest(in:)` gives the same answer for either.
    @ObservationIgnored public private(set) var latestTemperatures: [TemperatureReading] = []
    /// False when `latestTemperatures` came from a well-known-only read.
    @ObservationIgnored private var latestTemperaturesAreComplete = false
    /// False until a temperature read has finished since launch or wake, when having no readings
    /// means nothing yet.
    @ObservationIgnored private var hasReadTemperatures = false
    /// The groups in the last completed temperature read, full or not. Nil until there is one, and
    /// kept across a sleep.
    private var sensorGroups: Set<SensorGroup>?
    /// Since launch only: across a sleep, the menu bar keeps what it shows.
    private var hasEverReadTemperatures: Bool { sensorGroups != nil }
    /// nil until the first check completes.
    public private(set) var helperStatus: HelperStatus? {
        didSet {
            updateMenuBarStatus()
            pollCadenceMayHaveChanged()
            updateActivity()
        }
    }
    public private(set) var helperState: HelperState? {
        didSet {
            if helperState != nil { awaitingIdleReconnect = false }
            // A new peak temperature alone doesn't invalidate every control in the panel.
            let hot = helperState?.thermalFailsafeActive ?? false
            if hot != failsafeActive { failsafeActive = hot }
            let recovering = helperState?.automaticRecoveryPending ?? false
            if recovering != isRecovering {
                isRecovering = recovering
                updateMenuBarStatus()
                pollCadenceMayHaveChanged()
            }
        }
    }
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
    public private(set) var menuBarStatus = MenuBarStatus(manual: false, text: nil, spoken: "Fan control unknown")

    // MARK: What the user wants

    public private(set) var intent: [Int: FanMode] = [:] {
        didSet {
            guard intent != oldValue else { return }
            targetsToResend = targetsToResend.filter { intent[$0] == oldValue[$0] }
            updateCurvesWithoutReading()
            let curves = newCurves.union(intent.keys.filter { intent[$0] != oldValue[$0] })
                .filter { intent[$0]?.isSensorBased == true }
            if curves != newCurves { newCurves = curves }
            let stillFailed = failedFans.filter { intent[$0]?.isCustom == true }
            if stillFailed != failedFans { failedFans = stillFailed }
            pollCadenceMayHaveChanged()
            updateActivity()
        }
    }
    /// Where a request leaves a fan.
    enum Destination: Hashable { case auto, speed(Int) }
    /// Where the requests that are queued or with the helper leave each fan, with those for every fan
    /// under nil. The views hear of the queue through this, so it changes only with what is in it.
    private(set) var requested: [Int?: Set<Destination>] = [:]
    /// Fans whose last speed the helper turned down. The app sends them nothing more on its own (the
    /// next reading would only send the same request again) until the user changes or re-applies
    /// something for that fan, or there is reason to think the answer is different now: the
    /// helper has come back, or the Mac has slept.
    public private(set) var failedFans: Set<Int> = [] {
        didSet {
            guard failedFans != oldValue else { return }
            updateActivity()
            pollCadenceMayHaveChanged()
        }
    }
    /// Fans whose curve is new or changed and hasn't been applied yet. The helper may still hold a
    /// speed from before it.
    private(set) var newCurves: Set<Int> = []
    /// Fans whose curve has no readings to work with (see `lacksReadings`). This is for the views,
    /// which aren't told of the newest readings themselves.
    private(set) var curvesWithoutReading: Set<Int> = []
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
    public private(set) var isRemovingHelper = false { didSet { publishRequests() } }
    public private(set) var setupMessage: InlineMessage?

    // MARK: Panel

    public private(set) var isPanelOpen = false
    @ObservationIgnored private var summaryOnly = false
    @ObservationIgnored private var needsFullPanelRead = false

    // MARK: Internal bookkeeping

    @ObservationIgnored private var started = false
    /// False until the helper's first answer in this session.
    @ObservationIgnored private var hasHeardFromHelper = false
    /// We let the helper exit on purpose. Its next start doesn't make a refused speed worth retrying.
    @ObservationIgnored private var awaitingIdleReconnect = false
    /// An idle helper of another version is asked again at most once a minute.
    @ObservationIgnored private var nextIdleHelperVersionCheck: ContinuousClock.Instant?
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
    private var isQuitting = false {
        didSet {
            updateActivity()
            publishRequests()
        }
    }
    @ObservationIgnored private(set) var isAsleep = false {
        didSet {
            updateActivity()
            publishRequests()
        }
    }
    /// In-flight reads from a previous power state must not drive writes after the next sleep.
    @ObservationIgnored private var powerGeneration = 0
    @ObservationIgnored private var sleepHandBack: Task<Bool, Never>?
    /// Ends the activity that keeps macOS from throttling the app. Nil while none is held.
    @ObservationIgnored private var endActivity: (@MainActor () -> Void)?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    /// The interval the poll loop is sleeping through right now (nil while it isn't sleeping).
    @ObservationIgnored private var loopInterval: TimeInterval?
    @ObservationIgnored private var lastSeenRevert: AutomaticRevert?
    /// After a thermal revert, the last revert of the helper that made it. Only an answer that names
    /// it can say that the Mac has cooled: a helper that has replaced that one knows of no trip. Nil
    /// for a failsafe that started with every fan on Auto, without a revert.
    @ObservationIgnored private var helperOfTripLastRevertID: String?
    /// Which revert the last usable target snapshot had already accounted for.
    @ObservationIgnored private var reconciledRevertID: String?
    /// Rated ranges belong to the hardware and outlast a failed read.
    @ObservationIgnored private var ratedMaximums: [Int: Int] = [:]
    /// Fans whose last speed got no answer. They wait for the helper to say what it holds.
    @ObservationIgnored private var unansweredFans: Set<Int> = []
    /// Fans whose hand-back to macOS failed since the last poll. The readings that follow leave
    /// them to the next one, so a hand-back that keeps failing is retried at that pace.
    @ObservationIgnored private var failedHandBacks: Set<Int> = []
    @ObservationIgnored private var reapplyTimes: [ContinuousClock.Instant] = []
    /// Fans whose speeds were set aside without being erased from the saved ones.
    @ObservationIgnored private var stillSaved: Set<Int> = []
    @ObservationIgnored private var messageTask: Task<Void, Never>?
    @ObservationIgnored private var revertMessageID: UUID?
    @ObservationIgnored private var rejectedTargetMessage: (id: UUID, fan: Int, revision: Int)?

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

        var destination: Destination {
            if case .target(_, let rpm, _) = self { return .speed(rpm) }
            return .auto
        }
    }

    @ObservationIgnored private(set) var queue: [ControlOp] = [] { didSet { publishRequests() } }
    /// Unsent targets dropped when the helper became unavailable. An older speed may still be held.
    @ObservationIgnored private var targetsToResend: Set<Int> = []
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    /// The write taken off the queue: waiting out the slider throttle, or with the helper.
    @ObservationIgnored private(set) var currentOp: ControlOp? { didSet { publishRequests() } }
    /// The write the helper is working on right now.
    @ObservationIgnored private var inFlight: ControlOp?
    @ObservationIgnored private var lastTargetSentAt: [Int: ContinuousClock.Instant] = [:]
    /// Numbers the user's choices, to tell those made before a request from those made since.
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

    /// True while no helper can take a speed until the user has installed or updated it.
    private var needsSetup: Bool {
        switch helperStatus {
        case .notInstalled, .needsUpdate: return true
        default: return false
        }
    }

    /// True on passively cooled Macs (e.g. Apple Silicon MacBook Air) that report zero fans. A
    /// failed read says nothing about that, so the last one that worked counts.
    public private(set) var isFanless = false

    /// True while the helper refuses to hold any fan below its rated maximum because the Mac
    /// is too hot. Auto and full speed stay available: nothing cools harder than full speed.
    public private(set) var failsafeActive = false

    /// True when the failsafe has actually taken the user's speeds away (the notice is showing).
    public var failsafeTookControl: Bool {
        if case .failsafe = notice { return true }
        return false
    }

    /// True for a fixed speed at the fan's rated maximum: the one manual setting the helper keeps
    /// (and still accepts) while its thermal failsafe is active.
    private func isFullSpeed(_ mode: FanMode, for fanIndex: Int) -> Bool {
        guard case .custom(let rpm) = mode,
              let top = ratedMaximums[fanIndex] else { return false }
        return rpm >= top
    }

    public var setupStep: SetupStep? {
        switch helperStatus {
        case nil: return .checking
        // Not before it is known that this Mac has fans.
        case .notInstalled where !hasLoadedFans: return fanReadError == nil ? .checking : nil
        case .notInstalled: return .notInstalled
        case .needsUpdate(let version): return .needsUpdate(installedVersion: version)
        case .unreachable(let reason): return .unreachable(reason: reason)
        case .ready: return nil
        }
    }

    /// True when any fan is under manual control right now.
    public var anyFanForced: Bool {
        if controlAvailable {
            return !forcedTargets.isEmpty || fans.contains(where: isRecoveringFan)
        }
        return fans.contains { $0.isForced }
    }

    /// True while the helper is still returning every fan to Auto. It takes no speed until then.
    private(set) var isRecovering = false

    private func isRecoveringFan(_ fan: FanReading) -> Bool {
        // A fan read may predate a successful hand-back. Use it with a live helper only
        // when the helper itself says it hasn't confirmed Auto.
        isRecovering && fan.isForced
    }

    var hasCustomIntent: Bool { intent.values.contains { $0.isCustom } }
    public var hasSensorBasedIntent: Bool { intent.values.contains { $0.isSensorBased } }

    private func wantsSpeed(for index: Int) -> Bool {
        mode(for: index).isCustom && !failedFans.contains(index)
    }

    public static let maxSavedPresets = 4

    /// The saved preset that is in effect.
    public var activeSavedPresetID: UUID? {
        guard controlAvailable, !controlsUnlistedFan, let chosen = chosenSavedPreset else { return nil }
        return fans.allSatisfy { isInEffect(mode(for: $0.index), for: $0) } ? chosen.id : nil
    }

    /// The saved preset with the same choices as the user's current ones, whatever became of them.
    private var chosenSavedPreset: SavedPreset? {
        guard !fans.isEmpty else { return nil }
        return settings.savedPresets.first { preset in
            fans.allSatisfy { fan in
                mode(for: fan.index) == (preset.modes[fan.index] ?? .auto)
            }
        }
    }

    /// The one rule for what the tiles and chips show as in effect: the helper holds this fan where
    /// `mode` puts it, isn't still returning fans to Auto, and has nothing else to do for it, queued or
    /// on its way. A request that changes nothing doesn't count, so picking the same again doesn't blink.
    private func isInEffect(_ mode: FanMode, for fan: FanReading) -> Bool {
        let held = forcedTargets[fan.index], requested = requests(for: fan.index)
        switch mode {
        case .auto:
            // With no helper to ask, only the hardware knows.
            let isHeld = controlAvailable ? held != nil || isRecovering : fan.isForced
            return !isHeld && requested.isSubset(of: [.auto])
        case .custom(let rpm):
            guard controlAvailable, !isRecovering, let held, held == fan.clampedRPM(Double(rpm)) else { return false }
            return requested.isSubset(of: [.speed(held)])
        case .sensorBased:
            guard !failedFans.contains(fan.index) else { return false }
            // Without a reading to work a speed out from, the curve leaves the fan to macOS.
            if curvesWithoutReading.contains(fan.index) { return isInEffect(.auto, for: fan) }
            // Once applied, a curve stays in effect from one speed to the next.
            return controlAvailable && !isRecovering && held != nil
                && !newCurves.contains(fan.index) && !requested.contains(.auto)
        }
    }

    /// True while the helper holds a fan that the last reading left out, or is asked to. A preset is
    /// for every fan.
    private var controlsUnlistedFan: Bool {
        let listed = Set(fans.map(\.index))
        return controlAvailable && !listed.isSuperset(of: forcedTargets.keys)
            || !listed.isSuperset(of: requested.keys.compactMap { $0 })
    }

    private func requests(for fanIndex: Int) -> Set<Destination> {
        requested[fanIndex, default: []].union(requested[nil, default: []])
    }

    public var canSaveCurrentAsPreset: Bool {
        controlAvailable
            && !fans.isEmpty
            && !controlsUnlistedFan
            && hasCustomIntent
            && activePreset == nil
            && chosenPreset == nil
            && chosenSavedPreset == nil
            && settings.savedPresets.count < Self.maxSavedPresets
    }

    public func mode(for fanIndex: Int) -> FanMode { intent[fanIndex] ?? .auto }

    /// The speed the helper reports it is holding for this fan, if any.
    public func appliedRPM(for fanIndex: Int) -> Int? { forcedTargets[fanIndex] }

    /// True while a change for this fan is queued or with the helper, so the speed shown as
    /// held may be about to change.
    public func isApplying(_ fanIndex: Int) -> Bool { !requests(for: fanIndex).isEmpty }

    /// What this fan's card says about who is driving it.
    func status(for fan: FanReading) -> FanStatus {
        let mode = mode(for: fan.index)
        if isApplying(fan.index) { return .applying(custom: mode.isCustom) }
        // With no helper to ask, only the hardware knows.
        guard controlAvailable else {
            if fan.isForced { return fan.targetRPM.flatMap { Int(exactly: $0.rounded()) }.map { targetStatus(for: fan, target: $0) } ?? .manual }
            return mode.isCustom ? .notApplied : idleStatus(for: fan)
        }
        let applied = appliedRPM(for: fan.index)
        if applied == nil && isRecoveringFan(fan) { return .manual }
        switch mode {
        case .auto:
            // A hand-back that failed: the fan stays held until one succeeds.
            return applied.map { targetStatus(for: fan, target: $0) } ?? idleStatus(for: fan)
        case .custom:
            return applied.map { targetStatus(for: fan, target: $0) } ?? .notApplied
        case .sensorBased(let curve):
            let sensor = curve.sensor.displayName
            if let applied {
                // It may not have set this speed yet, or no longer do so.
                return isInEffect(mode, for: fan) ? .curve(sensor: sensor, rpm: applied) : targetStatus(for: fan, target: applied)
            }
            if failedFans.contains(fan.index) { return .notApplied }
            return curvesWithoutReading.contains(fan.index) ? .curveWithoutReading : .curveStarting(sensor: sensor)
        }
    }

    private func targetStatus(for fan: FanReading, target: Int) -> FanStatus {
        guard Format.isPlausibleRPM(fan.currentRPM) else { return .holding(rpm: target) }
        let delta = Double(target) - fan.currentRPM
        if abs(delta) >= FanStatus.rampToleranceRPM {
            // The Mac's fan controller won't start a fan that macOS is stopping, whatever its target.
            if delta > 0, fan.phase == .stopping {
                return .waitingToStart(rpm: target, secondsLeft: secondsUntilStart[fan.index])
            }
            return .ramping(rpm: target, up: delta > 0)
        }
        return .holding(rpm: target)
    }

    /// Notes when each fan began a stop, if the reading before showed it doing anything else and
    /// came recently enough to say when. A stop seen only once under way has no known end.
    private func trackStops(in readings: [FanReading]) {
        let now = config.now()
        let previous = lastFanPhases.flatMap { now - $0.at <= Self.stopBeginPrecision ? $0.phases : nil }
        var ends: [Int: ContinuousClock.Instant] = [:]
        for fan in readings where fan.phase == .stopping {
            if let known = stopEnds[fan.index] {
                ends[fan.index] = known
            } else if let before = previous?[fan.index], before != .stopping {
                ends[fan.index] = now + .seconds(FanPhase.stopDuration)
            }
        }
        stopEnds = ends
        lastFanPhases = (now, readings.reduce(into: [:]) { phases, fan in phases[fan.index] = fan.phase })
    }

    private func publishStartCountdown() {
        let now = config.now()
        let seconds = stopEnds.compactMapValues { end -> Int? in
            let left = Int(((end - now) / .seconds(1)).rounded(.up))
            // A stop that runs over says "shortly" rather than counting past zero.
            return left > 0 ? left : nil
        }
        if seconds != secondsUntilStart { secondsUntilStart = seconds }
    }

    private func idleStatus(for fan: FanReading) -> FanStatus {
        fan.currentRPM < 100 ? .resting : .automatic
    }

    /// True while the user wants a speed that can be worked out and that the helper hasn't turned
    /// down. Without a fan's rated range, or a temperature for its curve, there is nothing for the
    /// helper to do until they are in.
    private var hasSpeedForHelper: Bool {
        latestFans.contains { $0.hasValidRange && wantsSpeed(for: $0.index) && !lacksReadings($0.index) }
    }

    /// True when the last completed reads leave this fan's curve nothing to work out a speed from:
    /// no temperature from its sensor, or no rated range for the fan.
    private func lacksReadings(_ fanIndex: Int) -> Bool {
        guard case .sensorBased(let curve) = mode(for: fanIndex) else { return false }
        guard latestFans.contains(where: { $0.index == fanIndex && $0.hasValidRange }) else { return true }
        return hasReadTemperatures && temperature(for: curve.sensor, in: latestTemperatures) == nil
    }

    private func updateCurvesWithoutReading() {
        let fans = Set(intent.keys.filter(lacksReadings))
        if fans != curvesWithoutReading { curvesWithoutReading = fans }
    }

    /// A new curve that is content with the speed already held has nothing to send, so no answer
    /// from the helper will ever say it was applied. While an older write can still change that
    /// speed, it waits for the reading that follows the write.
    private func settleNewCurves() {
        let settled = newCurves.subtracting(unansweredFans).subtracting(targetsToResend).filter { index in
            guard !isApplying(index), let held = forcedTargets[index],
                  let curve = mode(for: index).sensorCurve,
                  let fan = latestFans.first(where: { $0.index == index }),
                  let reading = temperature(for: curve.sensor, in: latestTemperatures),
                  let desired = curve.targetRPM(forCelsius: reading.celsius, fan: fan) else { return false }
            return !curve.shouldUpdate(currentTarget: held, newTarget: desired, fan: fan)
        }
        if !settled.isEmpty { newCurves.subtract(settled) }
    }

    public var canRestoreSuspended: Bool {
        guard controlAvailable, let suspendedIntent else { return false }
        return !failsafeActive || suspendedIntent.allSatisfy { isFullSpeed($0.value, for: $0.key) }
    }

    /// The preset that is in effect, whoever asked for those speeds, or nil (custom). A curve is never
    /// one: it only passes through them.
    public var activePreset: FanPreset? {
        guard !fans.isEmpty, !controlsUnlistedFan, !fans.contains(where: { mode(for: $0.index).isSensorBased }) else { return nil }
        return FanPreset.allCases.first { preset in
            fans.allSatisfy { fan in
                // Silent and Full Blast are for every fan, so they can't be in effect without one's range.
                (preset == .auto || fan.hasValidRange) && isInEffect(Self.mode(of: preset, for: fan), for: fan)
            }
        }
    }

    /// The preset the user chose that isn't in effect yet and still will be. `activePreset` can be a
    /// different one meanwhile, never the same.
    var applyingPreset: FanPreset? {
        guard controlAvailable, let chosenPreset else { return nil }
        let late = fans.filter { !isInEffect(mode(for: $0.index), for: $0) }
        return late.isEmpty || !late.allSatisfy(isUnderWay) ? nil : chosenPreset
    }

    /// The preset with the same choices as the user's current ones, whatever became of them.
    private var chosenPreset: FanPreset? {
        guard !fans.isEmpty else { return nil }
        // With no speed to set, only Auto can be chosen.
        let presets = fans.contains(where: \.hasValidRange) ? FanPreset.allCases : [.auto]
        return presets.first { preset in
            fans.allSatisfy { fan in
                let mode = mode(for: fan.index), rpm = mode.customRPM.flatMap { fan.clampedRPM(Double($0)) }
                return (rpm.map { .custom(rpm: $0) } ?? mode) == Self.mode(of: preset, for: fan)
            }
        }
    }

    /// True while something will still be done about a fan that isn't where the user wants it. That
    /// includes after the Mac has woken, or when the helper stays after all.
    private func isUnderWay(_ fan: FanReading) -> Bool {
        let isMoving = isApplying(fan.index) || isRecovering
        guard mode(for: fan.index).isCustom else { return isMoving || !coolsFullyWhileSetAside(fan.index) }
        // Between two requests, the next answer from the helper brings the one that is missing.
        return !failedFans.contains(fan.index) && !isQuitting && (isMoving || forcedTargets[fan.index] == nil)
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
        // Also for a speed that can't be worked out yet, so that it is sent soon after it can be.
        // While the fans can't be read, any of the user's choices may be one of those.
        let fansToSet = latestFans.isEmpty && !isFanless ? Array(intent.keys) : latestFans.map(\.index)
        let needsHeartbeat = anyFanForced || (!needsSetup && fansToSet.contains(where: wantsSpeed)) || isSending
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
        if controlAvailable { return !forcedTargets.isEmpty || hasSpeedForHelper }
        guard !forcedTargets.isEmpty else { return false }
        // Keep the targets for reconciliation. Release the activity only after a fresh Auto
        // reading that includes every fan the helper last held.
        if latestFanReadGeneration != controlGeneration || latestFans.contains(where: \.isForced) { return true }
        let readFanIndices = Set(latestFans.map(\.index))
        return !readFanIndices.isSuperset(of: forcedTargets.keys)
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

    public var hottest: TemperatureReading? { Self.hottest(in: temperatures) }

    /// Hottest well-known sensor (any sensor if none is well known).
    static func hottest(in readings: [TemperatureReading], group: SensorGroup? = nil) -> TemperatureReading? {
        readings.lazy.filter { group == nil || $0.group == group }.max { lhs, rhs in
            if lhs.isWellKnown != rhs.isWellKnown { return rhs.isWellKnown }
            return lhs.celsius < rhs.celsius
        }
    }

    /// Resolves a sensor-curve source against a set of temperature readings.
    public func temperature(for source: CurveSensor, in readings: [TemperatureReading]? = nil) -> TemperatureReading? {
        let pool = readings ?? (latestTemperatures.isEmpty ? temperatures : latestTemperatures)
        switch source {
        case .hottest:
            return Self.hottest(in: pool)
        case .group(let group):
            return Self.hottest(in: pool, group: group)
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
            return temperature(for: .group(group), in: pool) ?? (hasReadTemperatures ? nil : Self.hottest(in: pool))
        }
    }

    var menuBarSensorChoices: [MenuBarTemperatureSource] {
        CurveSensorChoices.availableGroups(MenuBarTemperatureSource.choices, present: sensorGroups,
                                           selected: settings.menuBarSensor) { choice in
            if case .group(let group) = choice { return group }
            return nil
        }
    }

    private static let headlineOrder: [SensorGroup] = [.cpu, .gpu, .storage, .battery, .memory, .power, .airflow, .other]

    private static func headlines(in readings: [TemperatureReading]) -> [HeadlineTemperature] {
        let namedOnly = readings.contains(where: \.isWellKnown)
        var peaks: [SensorGroup: (top: TemperatureReading, count: Int)] = [:]
        for reading in readings where !namedOnly || reading.isWellKnown {
            let previous = peaks[reading.group]
            let top = previous.map { $0.top.celsius >= reading.celsius ? $0.top : reading } ?? reading
            peaks[reading.group] = (top, (previous?.count ?? 0) + 1)
        }
        var result: [HeadlineTemperature] = []
        for group in headlineOrder {
            guard let (top, count) = peaks[group] else { continue }
            result.append(HeadlineTemperature(group: group, celsius: top.celsius, sensorName: top.name, sensorCount: count))
            if result.count == 4 { break }
        }
        return result
    }

    public var groupedTemperatures: [(group: SensorGroup, readings: [TemperatureReading])] {
        let groups = Dictionary(grouping: visibleTemperatures, by: \.group)
        return SensorGroup.allCases.compactMap { group in
            groups[group].map { (group, $0) }
        }
    }

    public var hiddenSensorCount: Int { temperatures.lazy.filter { !$0.isWellKnown }.count }

    var visibleSensorCount: Int { temperatures.count - (settings.showAllSensors ? 0 : hiddenSensorCount) }

    /// Short text shown next to the menu bar icon, or nil for icon only.
    public var menuBarText: String? { menuBarStatus.text }

    var menuBarPreviewText: String? {
        var parts: [String] = []
        // Use examples until the first reads, then show exactly what the item shows.
        if settings.readout.showsTemperature, !hasEverReadTemperatures {
            parts.append(Format.temperatureShort(58, unit: settings.unit))
        }
        if let text = menuBarText { parts.append(text) }
        if settings.readout.showsFanSpeed, !hasLoadedFans, fanReadError == nil {
            parts.append(Format.rpmCompact(1800))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The selected temperature as the menu bar shows it, in whole degrees of the user's unit.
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
        guard let reading = menuBarTemperatureReading() else {
            shownTemperature = nil
            return
        }
        let unit = settings.unit
        let previous = shownTemperature?.unit == unit ? shownTemperature?.degrees : nil
        shownTemperature = Self.steadyDegrees(Format.convert(reading.celsius, to: unit), previous: previous)
            .map { (unit, $0) }
    }

    private func updateMenuBarStatus() {
        updateShownTemperature()
        let manual = !isFanless && anyFanForced
        var parts: [String] = []
        let control: String
        if isFanless {
            control = "Passively cooled Mac"
        } else if manual {
            control = "Fans under manual control"
        } else if !controlAvailable && (!hasLoadedFans || fanReadError != nil) {
            control = "Fan control unknown"
        } else {
            control = "Fans on automatic"
        }
        var spoken = [control]
        if settings.readout.showsTemperature {
            let source = settings.menuBarSensor
            if let shown = shownTemperature, shown.unit == settings.unit {
                parts.append("\(shown.degrees)°")
                let name = source == .hottest ? "hottest" : "\(source.title) temperature"
                let unit = shown.unit == .celsius ? "Celsius" : "Fahrenheit"
                spoken.append("\(name) \(shown.degrees) degrees \(unit)")
            } else if hasEverReadTemperatures {
                parts.append("—")
                spoken.append("\(source.title) temperature unavailable")
            }
        }
        if settings.readout.showsFanSpeed, !isFanless, hasLoadedFans || fanReadError != nil {
            if let speed = Format.peakRPM(in: latestFans).map(Format.rpmCompact) {
                parts.append(speed)
                // Speak the displayed precision so hidden RPM changes don't update the item.
                let rpm = speed.hasSuffix("k") ? "\(speed.dropLast()) thousand" : speed
                spoken.append("fan speed \(rpm) RPM")
            } else {
                parts.append("—")
                spoken.append("fan speed unavailable")
            }
        }
        let text = parts.isEmpty ? nil : parts.joined(separator: " ")
        let status = MenuBarStatus(manual: manual, text: text, spoken: spoken.joined(separator: ", "))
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
                self.failedHandBacks = []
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
        guard !isPanelOpen else { return false }
        switch helperStatus {
        case .ready, .notInstalled:
            guard hasHeardFromHelper || isFanless, !hasSpeedForHelper else { return false }
        case .needsUpdate:
            // This helper can't take a chosen speed. Only let it go if hardware confirms Auto.
            guard fanReadError == nil else { return false }
        default:
            return false
        }
        return !isRemovingHelper
            && hasLoadedFans
            && forcedTargets.isEmpty
            // Also one that a helper which crashed has left behind: the next one returns it.
            && !latestFans.contains { $0.isForced }
            && !isRecovering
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
            if controlAvailable { awaitingIdleReconnect = true }
            await services.control.disconnectIfIdle()
        }
    }

    /// The compact page only displays the warmest headline. On expansion, queue the full
    /// read even if an earlier subset is still in flight.
    func setSummaryOnly(_ compact: Bool) {
        guard summaryOnly != compact else { return }
        summaryOnly = compact
        guard !compact, started, isPanelOpen else { return }
        if !latestTemperaturesAreComplete { publishTemperatures() }
        requestRefresh()
    }

    public func setPanelOpen(_ open: Bool) {
        guard open != isPanelOpen else { return }
        isPanelOpen = open
        if open {
            // Seed every opening with a complete read, even if the last page was compact.
            needsFullPanelRead = true
            publishFans()
            publishTemperatures()
            loginItemState = loginItem.currentState()
            guard started, !isAsleep, !isQuitting else { return }
            // A poll still running from while the panel was closed mustn't swallow this refresh.
            requestRefresh()
            startPolling() // pick up the faster interval now
        } else {
            disconnectHelperIfIdle()
        }
    }

    /// One poll: fans and temperatures off the main thread, plus the helper (the heartbeat).
    /// Returns once the helper has answered too.
    public func refresh() async {
        failedHandBacks = []
        await refresh(waitingForHelper: true)
    }

    /// Readings are published as soon as they are in, whatever the helper is doing. The helper
    /// call runs alongside them, at most one at a time: a poll that overlaps one already
    /// running shares it rather than queueing a second.
    private func refresh(waitingForHelper: Bool) async {
        guard !isAsleep, !isQuitting else { return }
        // A write is with the helper. Reading now would queue behind it on the helper and
        // compete with it for the SMC, and the write itself is a heartbeat. Read once it's done.
        if inFlight != nil {
            refreshOwed = true
            return
        }
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshOwed = false
        let power = powerGeneration
        let generation = controlGeneration

        let fanService = services.fans
        let temperatureService = services.temperatures
        // Temperatures only when something shows them or a sensor-based curve needs them.
        // The closed panel's menu bar and most curves need only the well-known sensors.
        let wantTemperatures = isPanelOpen || settings.readout.showsTemperature || hasSensorBasedIntent
        let wellKnownOnly: Bool
        if isPanelOpen {
            // A curve or a selected group may need an unnamed fallback even when some
            // other group has named readings. Fanless Macs always show the full list.
            wellKnownOnly = summaryOnly && !needsFullPanelRead && !isFanless && !hasSensorBasedIntent
                && (!settings.readout.showsTemperature || settings.menuBarSensor == .hottest)
            needsFullPanelRead = false
        } else {
            wellKnownOnly = !intent.values.contains { mode in
                guard case .sensorBased(let curve) = mode, case .sensor(let id, _) = curve.sensor else { return false }
                return latestTemperatures.first { $0.id == id }?.isWellKnown != true
            }
        }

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
            trackStops(in: readings)
            latestFanReadGeneration = generation
            for fan in readings {
                if let maximum = fan.ratedUpperRPM { ratedMaximums[fan.index] = maximum }
            }
            if !hasLoadedFans { hasLoadedFans = true }
            if isFanless != readings.isEmpty { isFanless = readings.isEmpty }
            if fanReadError != nil { fanReadError = nil }
        case .failure(let error):
            latestFans = []
            // Whatever a stop was doing, it may have ended unseen.
            lastFanPhases = nil
            stopEnds = [:]
            latestFanReadGeneration = nil
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if fanReadError != text { fanReadError = text }
        }
        updateActivity()
        publishFans()

        // The helper call (also the heartbeat) goes out once the fans are known (the launch
        // restore and re-applying work from them) and runs alongside the temperature read.
        // During background polls when every fan is on Auto and the panel is closed, skip
        // waking the helper, except for an occasional version check if it needs an update.
        let versionCheckDue = nextIdleHelperVersionCheck.map { config.now() >= $0 } ?? false
        let helperTask: Task<Void, Never>?
        if isRemovingHelper || inFlight != nil
            || (!waitingForHelper && !helperRefreshOwed && helperCanSleep && !versionCheckDue) {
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
            // The monitor returns sensors in a stable order. Rebuild the picker membership
            // only when that sequence of groups changes (including a full/subset switch).
            if !hasReadTemperatures || !readings.elementsEqual(latestTemperatures, by: { $0.group == $1.group }) {
                let groups = Set(readings.lazy.map(\.group))
                if groups != sensorGroups { sensorGroups = groups }
            }
            latestTemperatures = readings
            latestTemperaturesAreComplete = !wellKnownOnly
            hasReadTemperatures = true
            updateActivity()
            updateCurvesWithoutReading()
            publishTemperatures()
        }
        updateMenuBarStatus()
        finishHardwareRefresh()
        if temperatureTask != nil {
            followSensorCurves()
            settleNewCurves()
        }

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

    private func startHelperRefresh() -> Task<Void, Never> {
        helperRefreshOwed = false
        // A failed write reserves the next snapshot before waiting for the old call to finish.
        // Polls share the reservation, and the old call cannot clear it when it returns.
        let previous = helperRefreshTask
        let power = powerGeneration
        helperRefreshGeneration += 1
        let generation = helperRefreshGeneration
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if power == powerGeneration, !isQuitting, !isRemovingHelper {
                await refreshHelper()
            }
            guard generation == helperRefreshGeneration else { return }
            helperRefreshTask = nil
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

    /// Publish each half of a poll when it finishes, without re-publishing the other half.
    private func publishFans() {
        updateCurvesWithoutReading()
        if isPanelOpen || !latestFans.elementsEqual(fans, by: {
            $0.index == $1.index && $0.isForced == $1.isForced && $0.minRPM == $1.minRPM && $0.maxRPM == $1.maxRPM
        }) {
            if fans != latestFans { fans = latestFans }
            publishStartCountdown()
        }
    }

    private func publishTemperatures() {
        if latestTemperaturesAreComplete {
            guard isPanelOpen || latestTemperatures.count != temperatures.count else { return }
            if temperatures != latestTemperatures { temperatures = latestTemperatures }
        } else if isPanelOpen && !summaryOnly && !temperatures.isEmpty && !latestTemperatures.isEmpty {
            // A well-known-only read is never shown as the whole list. Until the full read
            // lands, the panel gets the last full list with these fresher values in it.
            let fresh = Dictionary(latestTemperatures.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let merged = temperatures.map { fresh[$0.id] ?? $0 }
            if merged != temperatures { temperatures = merged }
        } else if !isPanelOpen || !hasReadTemperatures {
            return
        }
        let headlines = Self.headlines(in: latestTemperatures)
        if headlineTemperatures != headlines { headlineTemperatures = headlines }
    }

    private func refreshHelper() async {
        guard !isAsleep else { return }
        let power = powerGeneration
        var generation = controlGeneration
        var revision = choiceRevision
        if controlAvailable {
            if let state = try? await services.control.state() {
                handle(state, generationAtStart: generation, choicesBefore: revision)
                return
            }
            // Nothing was learned from that, so this is a new request.
            generation = controlGeneration
            revision = choiceRevision
        }
        guard power == powerGeneration else { return }
        let status = await services.control.status()
        apply(status, generationAtStart: generation, choicesBefore: revision)
    }

    private func apply(_ status: HelperStatus, generationAtStart: Int, choicesBefore revision: Int) {
        let canReconcile = !isAsleep && !isQuitting && !isRemovingHelper
        if case .ready(let state) = status {
            if canReconcile {
                nextIdleHelperVersionCheck = nil
                if !controlAvailable && !awaitingIdleReconnect { failedFans = [] }
                helperStatus = status
            }
            handle(state, generationAtStart: generationAtStart, choicesBefore: revision)
            return
        }
        guard canReconcile else { return }
        if case .needsUpdate = status {
            nextIdleHelperVersionCheck = config.now() + .seconds(60)
        } else {
            nextIdleHelperVersionCheck = nil
        }
        helperStatus = status
        helperState = nil
        // Send the newest choice once the helper is back, even if it still holds an older speed.
        for case .target(let fan, _, _) in queue { targetsToResend.insert(fan) }
        queue.removeAll { if case .target = $0 { return true } else { return false } }
        // What an unreachable helper last held is still remembered: if it comes back without it,
        // that is a loss like any other.
        if case .unreachable = status { return }
        awaitingIdleReconnect = false
        forcedTargets = [:]
        if case .failsafe = notice { notice = nil }
    }

    /// Acts on what the helper reports: first on its having taken the fans back, then on whatever is
    /// left between the speeds it holds and the ones the user wants. `revision` is the last choice
    /// made before the request that `state` answers.
    private func handle(_ state: HelperState, generationAtStart: Int, choicesBefore revision: Int) {
        // A delayed answer about an older revert cannot undo the one already acted on.
        if let revert = state.lastAutomaticRevert, let seen = lastSeenRevert, revert.uptime < seen.uptime { return }
        actOnRevert(state.lastAutomaticRevert, choicesBefore: revision)
        guard !isAsleep, !isQuitting, !isRemovingHelper else { return }
        let targetsAreCurrent = inFlight == nil && generationAtStart == controlGeneration
        // In the heat the helper takes nothing but full speed, even when it had nothing to revert. An
        // overlapping write may already have found it cooled down.
        if targetsAreCurrent, state.thermalFailsafeActive {
            if helperOfTripLastRevertID != nil { helperOfTripLastRevertID = state.lastAutomaticRevert?.id }
            stopChoices(through: revision, keepingFullSpeed: true, notice: .failsafe(hottestCelsius: state.hottestCelsius))
        }
        // A snapshot that overlaps a write may predate it. Only its targets need checking again.
        helperState = state
        updateFailsafeNotice(state)
        guard targetsAreCurrent else { return }
        let revertID = state.lastAutomaticRevert?.id
        if revertID == nil || revertID == reconciledRevertID {
            let wasLost = intent.keys.contains { forcedTargets[$0] != nil && state.forcedTargets[$0] == nil }
            if wasLost { failedFans = [] }
            if wasLost || unansweredFans.contains(where: { wantsSpeed(for: $0) }) { countLoss() }
        }
        reconciledRevertID = revertID
        forcedTargets = state.forcedTargets
        unansweredFans = []
        applyIntent()
    }

    /// The first answer in a session establishes a baseline. After that, the first answer that
    /// tells of each revert ends the choices in force when that request went out.
    private func actOnRevert(_ revert: AutomaticRevert?, choicesBefore revision: Int) {
        defer { hasHeardFromHelper = true }
        guard let revert, lastSeenRevert.map({ revert.uptime > $0.uptime }) ?? true else { return }
        lastSeenRevert = revert
        let thermal = revert.cause == .thermal
        if thermal { helperOfTripLastRevertID = revert.id }
        guard hasHeardFromHelper else { return }
        let report: ControlNotice = thermal ? .thermalReverted : .reverted(reason: revert.reason)
        let stopped = stopChoices(through: revision, keepingFullSpeed: thermal, notice: report)
        if revert.duringTargetWrite == true, revert.cause == .hardware {
            // Still explain the failed write if the user has already picked another speed.
            if stopped {
                // The notice takes over from a message about an earlier failure.
                if message?.id == revertMessageID { dismissMessage() }
            } else if case .reverted = notice {
                notice = report
            } else {
                show(revert.reason, kind: .error)
                revertMessageID = message?.id
            }
        }
    }

    @discardableResult
    private func stopChoices(through revision: Int, keepingFullSpeed: Bool, notice: ControlNotice) -> Bool {
        let stopped = intent.filter { index, mode in
            latestChoiceByFan[index, default: 0] <= revision && !(keepingFullSpeed && isFullSpeed(mode, for: index))
        }
        guard !stopped.isEmpty else { return false }
        if case .failsafe = notice, let rejection = rejectedTargetMessage,
           message?.id == rejection.id, stopped[rejection.fan] != nil,
           latestChoiceByFan[rejection.fan, default: 0] <= rejection.revision {
            dismissMessage()
        }
        setAside(stopped)
        persistIntent()
        self.notice = notice
        return true
    }

    private func updateFailsafeNotice(_ state: HelperState) {
        if !state.thermalFailsafeActive {
            if state.lastAutomaticRevert?.id == helperOfTripLastRevertID { helperOfTripLastRevertID = nil }
            if failsafeTookControl || notice == .thermalReverted {
                // A restarted helper may have forgotten the trip even if the Mac is still warm.
                notice = suspendedIntent.map { _ in helperOfTripLastRevertID == nil ? .cooled : .thermalReverted }
            }
        } else if suspendedIntent == nil && hasCustomIntent {
            // Full speed is untouched by the failsafe, so nothing was taken away.
            if case .failsafe = notice { notice = nil }
        } else if !canRestoreSuspended {
            notice = .failsafe(hottestCelsius: state.hottestCelsius)
        }
    }

    /// Gives up on speeds that keep getting lost. They stay saved: this is no safety decision.
    private func countLoss() {
        let now = config.now()
        reapplyTimes = reapplyTimes.filter { now - $0 < .seconds(config.reapplyWindow) } + [now]
        guard reapplyTimes.count > config.maxReapplies else { return }
        reapplyTimes = []
        setAside(intent, keepingSaved: true)
        notice = .stoppedReapplying
    }

    /// Takes these speeds out of force and keeps them for `restoreSuspendedSettings`.
    private func setAside(_ stopped: [Int: FanMode], keepingSaved: Bool = false) {
        stillSaved = keepingSaved ? stillSaved.union(stopped.keys) : stillSaved.subtracting(stopped.keys)
        suspendedIntent = (suspendedIntent ?? [:]).merging(stopped) { _, newest in newest }
        intent = intent.filter { stopped[$0.key] == nil }
        queue.removeAll {
            if case .target(let fan, _, _) = $0 { return stopped[fan] != nil }
            return false
        }
        if inFlight == nil, case .target(let fan, _, _) = currentOp, stopped[fan] != nil { currentOp = nil }
    }

    /// Forgets what was set aside for these fans: the user has chosen something else for them.
    private func dropSuspended(for fans: some Sequence<Int>) {
        for fan in fans { suspendedIntent?[fan] = nil }
        guard suspendedIntent?.isEmpty ?? true else { return }
        suspendedIntent = nil
        if case .failsafe = notice { return }
        notice = nil
    }

    /// Returns a fan to macOS on the app's own initiative.
    private func handBack(_ index: Int) {
        guard !isApplying(index), !failedHandBacks.contains(index) else { return }
        enqueue(.auto(fan: index))
    }

    /// Sends the helper what it needs to hold the speeds the user wants: those it lacks, and with
    /// `chosen` the speeds it hasn't taken yet for these fans, whatever it holds.
    private func applyIntent(chosen: Set<Int> = []) {
        guard controlAvailable else { return }
        handBackUnwantedSpeeds()
        // The answer that says the recovery is over brings this back here. What the user has just
        // chosen is tried all the same, because it may be over by now.
        for fan in latestFans where !failedFans.contains(fan.index) {
            let needsTarget = forcedTargets[fan.index] == nil || targetsToResend.contains(fan.index)
            guard chosen.contains(fan.index)
                    || (!isRecovering && needsTarget && !isApplying(fan.index)),
                  let rpm = mode(for: fan.index).customRPM.flatMap({ fan.clampedRPM(Double($0)) }) else { continue }
            enqueue(.target(fan: fan.index, rpm: rpm, throttled: false))
        }
        // A reading on its way is newer than the last one, and curves follow it as soon as it is in.
        // During a recovery they don't, so what was just chosen is tried with the last one.
        if !isRefreshing || (isRecovering && !chosen.isEmpty) { followSensorCurves(chosen: chosen) }
    }

    /// Returns the fans on Auto that the helper still holds. Also one at an old speed that its curve
    /// can no longer change. Auto is the safe direction.
    private func handBackUnwantedSpeeds() {
        for index in forcedTargets.keys.sorted() {
            let mode = mode(for: index)
            guard mode == .auto || (mode.isSensorBased && failedFans.contains(index)) else { continue }
            if !coolsFullyWhileSetAside(index) { handBack(index) }
        }
    }

    /// A curve already at full speed can keep cooling while the failsafe has it set aside.
    private func coolsFullyWhileSetAside(_ index: Int) -> Bool {
        guard failsafeActive, (suspendedIntent?[index] ?? intent[index])?.isSensorBased == true,
              let held = forcedTargets[index] else { return false }
        return isFullSpeed(.custom(rpm: held), for: index)
    }

    /// Sets the fans on a curve by the newest temperatures. Every one gets an update when
    /// hysteresis allows, though during a recovery only those just `chosen`; with `edited`, just
    /// those fans, whatever the change.
    private func followSensorCurves(chosen: Set<Int> = [], edited: Set<Int>? = nil, throttled: Bool = false) {
        guard hasSensorBasedIntent, controlAvailable, !failsafeActive, !isAsleep, !isQuitting, !isRemovingHelper else { return }
        // Hand a fan back to macOS rather than hold a stale speed blind, whatever became of its last
        // update. The curve stays the user's choice, so one that wasn't refused takes over again with
        // the next readings.
        for index in forcedTargets.keys.sorted() where lacksReadings(index) { handBack(index) }
        for fan in latestFans where edited != nil || !isRecovering || chosen.contains(fan.index) {
            guard edited?.contains(fan.index) ?? !failedFans.union(unansweredFans).contains(fan.index),
                  case .sensorBased(let curve) = mode(for: fan.index),
                  let reading = temperature(for: curve.sensor, in: latestTemperatures),
                  let desired = curve.targetRPM(forCelsius: reading.celsius, fan: fan) else { continue }
            let resending = !isRecovering && targetsToResend.contains(fan.index) && !isApplying(fan.index)
            if edited != nil || resending || curve.shouldUpdate(currentTarget: forcedTargets[fan.index], newTarget: desired, fan: fan) {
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
            targetsToResend.remove(fan)
            queue.removeAll { if case .target(fan, _, _) = $0 { return true } else { return false } }
        }
    }

    public func applyPreset(_ preset: FanPreset) {
        guard unavailableReason(for: preset) == nil else { return }
        dropSuspended(for: suspendedIntent?.keys.map { $0 } ?? [])
        failedFans = []
        switch preset {
        case .auto:
            intent = [:]
            persistIntent()
            enqueue(.allAuto)
        case .silent, .fullBlast:
            var newIntent: [Int: FanMode] = [:]
            for fan in fans {
                guard let rpm = Self.speed(of: preset, for: fan) else { continue }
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
            // Unlike a saved preset, it is worth having for the other fans alone: full speed cools.
            let skipped = fans.filter { newIntent[$0.index] == nil }.map(\.name)
            if !skipped.isEmpty {
                let names = skipped.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
                show(skipped.count == 1
                    ? "\(names) was skipped because its speed range can't be read."
                    : "\(names) were skipped because their speed ranges can't be read.", kind: .info)
            }
        }
    }

    /// What a preset sets this fan to. Without a usable rated range, only Auto is possible.
    private static func mode(of preset: FanPreset, for fan: FanReading) -> FanMode {
        speed(of: preset, for: fan).map { .custom(rpm: $0) } ?? .auto
    }

    /// The speed a preset sets this fan to: nil for Auto, or without a usable rated range.
    private static func speed(of preset: FanPreset, for fan: FanReading) -> Int? {
        switch preset {
        case .silent: return fan.ratedLowerRPM
        case .auto: return nil
        case .fullBlast: return fan.ratedUpperRPM
        }
    }

    public func canUseCustom(_ fan: FanReading) -> Bool {
        controlAvailable && !failsafeActive && fan.hasValidRange
    }

    public func setMode(_ newMode: FanMode, for fanIndex: Int) {
        guard controlAvailable, let fan = fans.first(where: { $0.index == fanIndex }) else { return }
        switch newMode {
        case .auto:
            let linked = settings.linkFans && fans.count > 1
            dropSuspended(for: linked ? fans.map(\.index) : [fanIndex])
            if linked {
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

    /// Switches a fan to a Sensor-based curve (reusing an existing curve or defaulting to the recommended CPU curve).
    public func beginSensorCurve(for fanIndex: Int) {
        guard let fan = fans.first(where: { $0.index == fanIndex }), canUseCustom(fan) else { return }
        let existingCurve = mode(for: fanIndex).sensorCurve
            ?? intent.values.compactMap(\.sensorCurve).first
            ?? SensorCurve.recommended()
        setSensorCurve(existingCurve, for: fanIndex, isFinal: true)
    }

    /// Updates a fan's sensor-based curve (synced across all fans when `settings.linkFans` is on).
    public func setSensorCurve(_ rawCurve: SensorCurve, for fanIndex: Int, isFinal: Bool) {
        guard controlAvailable, !failsafeActive,
              let fan = fans.first(where: { $0.index == fanIndex }),
              fan.hasValidRange else { return endDrag(isFinal) }
        let curve = SensorCurve(sensor: rawCurve.sensor, points: rawCurve.points)

        let targetFans = (settings.linkFans && fans.count > 1)
            ? fans.filter(\.hasValidRange)
            : [fan]
        dropSuspended(for: targetFans.map(\.index))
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
            followSensorCurves(edited: edited, throttled: !isFinal)
        } else {
            requestRefresh()
        }
    }

    /// A drag that can't go on (the fans may have become unreadable) has still chosen what is in
    /// force by now.
    private func endDrag(_ isFinal: Bool) {
        if isFinal { persistIntent() }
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
              let lower = fan.ratedLowerRPM, let upper = fan.ratedUpperRPM else { return endDrag(isFinal) }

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
        dropSuspended(for: targetFans.map(\.0.index))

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
        // A saved speed can lie outside the range the fan reports now; change the one the card shows.
        let shown = fans.first { $0.index == fanIndex }?.clampedRPM(Double(rpm)) ?? rpm
        setCustomSpeed(change(Double(shown)), for: fanIndex, isFinal: isFinal)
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
        // Without the fans there is nothing to apply it to, and it would only erase the current choices.
        if fans.isEmpty {
            show("Saved presets return once your fans can be read again.", kind: .info)
            return
        }
        // Nor can a speed be worked out for a fan without its rated range.
        if fans.contains(where: { preset.modes[$0.index]?.isCustom == true && !$0.hasValidRange }) {
            show("This preset returns once your fans' speed ranges can be read again.", kind: .info)
            return
        }
        dropSuspended(for: suspendedIntent?.keys.map { $0 } ?? [])
        failedFans = []
        var newIntent: [Int: FanMode] = [:]
        for fan in fans {
            if let desired = preset.modes[fan.index], desired.isCustom { newIntent[fan.index] = desired }
        }
        intent = newIntent
        recordChoice(for: newIntent.keys)
        persistIntent()
        applyIntent(chosen: Set(newIntent.keys))
        requestRefresh()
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
        intent = intent.merging(saved) { chosenSince, _ in chosenSince }
        recordChoice(for: saved.keys)
        persistIntent()
        failedFans.subtract(saved.keys)
        reapplyTimes = []
        applyIntent(chosen: Set(saved.keys))
        requestRefresh()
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
            // The new helper may accept what the last one turned down.
            failedFans = []
            let (generation, revision) = (controlGeneration, choiceRevision)
            let status = await services.control.status()
            apply(status, generationAtStart: generation, choicesBefore: revision)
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
        targetsToResend = []
        await drainTask?.value
        await helperRefreshTask?.value
        do {
            try await services.control.uninstall()
        } catch {
            isRemovingHelper = false
            // It was asked to hand every fan back first, so finding none held is no loss.
            forcedTargets = [:]
            requestRefresh()
            if case FanControlError.installCancelled = error {
                show("Nothing was removed.", kind: .info)
            } else {
                show(Self.describe(error), kind: .error)
            }
            return
        }
        intent = [:]
        suspendedIntent = nil
        persistIntent()
        notice = nil
        let (generation, revision) = (controlGeneration, choiceRevision)
        let status = await services.control.status()
        isRemovingHelper = false
        apply(status, generationAtStart: generation, choicesBefore: revision)
        show("Helper removed.", kind: .info)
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
        targetsToResend = []
        if let sleepHandBack { return sleepHandBack }

        let activeWrite = inFlight == nil ? nil : drainTask
        let mustHandBack = activeWrite != nil || !forcedTargets.isEmpty || (controlAvailable && hasCustomIntent)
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
            forcedTargets = [:]
            failedFans = []
            unansweredFans = []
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

    /// After wake, waits for Auto and then starts over from fresh readings.
    public func systemDidWake() async {
        guard isAsleep, !Task.isCancelled, !isQuitting else { return }
        let power = powerGeneration
        _ = await sleepHandBack?.value
        await helperRefreshTask?.value
        guard power == powerGeneration, isAsleep, !Task.isCancelled, !isQuitting else { return }
        latestTemperatures = []
        latestTemperaturesAreComplete = false
        hasReadTemperatures = false
        // The helper may have left during the sleep because the Mac had cooled, so whichever answers
        // first is believed.
        if failsafeTookControl { helperOfTripLastRevertID = nil }
        isAsleep = false
        refreshOwed = true
        await refresh()
        if failsafeActive, failsafeTookControl { helperOfTripLastRevertID = helperState?.lastAutomaticRevert?.id }
        if power == powerGeneration, started { startPolling() }
    }

    /// Before quitting: hand every fan back (best effort). The saved intent is kept for next launch.
    public func prepareForQuit() async {
        isQuitting = true
        stopPolling()
        queue.removeAll()
        targetsToResend = []
        await drainTask?.value
        if controlAvailable {
            try? await services.control.setAllAuto()
        }
        forcedTargets = [:]
    }

    // MARK: - Control queue

    func enqueue(_ op: ControlOp) {
        guard !isAsleep, !isQuitting, !isRemovingHelper else { return }
        switch op {
        case .allAuto:
            queue.removeAll()
        case .auto(let fan), .target(let fan, _, _):
            queue.removeAll { $0.fan == fan } // the newest request for a fan wins
        }
        if case .target(let fan, _, _) = op { targetsToResend.remove(fan) }
        queue.append(op)
        if drainTask == nil {
            isSending = true
            drainTask = Task { [weak self] in await self?.drain() }
        }
    }

    private func drain() async {
        while !queue.isEmpty {
            let op = queue[0]
            let power = powerGeneration
            // Before it leaves the queue, so that it never seems to be gone.
            currentOp = op
            queue.removeFirst()
            if case .target(let fan, _, true) = op, let last = lastTargetSentAt[fan] {
                let wait = config.sliderThrottle - (config.now() - last) / .seconds(1)
                if wait > 0 {
                    let choice = latestChoiceByFan[fan]
                    startOwedRefresh() // nothing is with the helper while this waits
                    await config.sleeper(wait)
                    // A newer choice or request for this fan arrived while waiting: it supersedes this one.
                    if latestChoiceByFan[fan] != choice || targetsToResend.contains(fan)
                        || queue.contains(where: { $0.fan == fan || $0 == .allAuto }) { continue }
                }
            }
            // The user's wish for this fan was withdrawn while the write waited its turn (the
            // helper took control back, or the fan went to Auto): never send a stale speed.
            guard currentOp == op, power == powerGeneration, !isAsleep, !isQuitting, !isRemovingHelper else { continue }
            if case .target(let fan, _, _) = op {
                guard wantsSpeed(for: fan) else { continue }
                guard controlAvailable else {
                    targetsToResend.insert(fan)
                    continue
                }
                guard !lacksReadings(fan) else { continue }
            }
            let revision = choiceRevision
            inFlight = op
            let applied = await execute(op, choicesBefore: revision)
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
                    // A fresh snapshot must explain the failure before another target goes out.
                    await startHelperRefresh().value
                }
            }
            currentOp = nil
        }
        currentOp = nil
        drainTask = nil
        isSending = false
        // Confirm what the helper holds and pick up the new speeds right away instead of at
        // the next poll. That never repeats a failed write (see `failedFans`, `countLoss` and
        // `failedHandBacks`), so one that keeps failing can't turn into a tight retry loop.
        if helperRefreshTask != nil { helperRefreshOwed = true }
        requestRefresh()
    }

    /// Follows every change to the queue, the write taken off it and what hands every fan back.
    private func publishRequests() {
        var requests: [Int?: Set<Destination>] = [:]
        for op in queue + (currentOp.map { [$0] } ?? []) { requests[op.fan, default: []].insert(op.destination) }
        // Outside the queue, the helper is asked for every fan back before any of these.
        if isAsleep || isQuitting || isRemovingHelper { requests[nil, default: []].insert(.auto) }
        if requests != requested { requested = requests }
    }

    private func execute(_ op: ControlOp, choicesBefore revision: Int) async -> Bool {
        controlGeneration += 1
        defer { controlGeneration += 1 }
        let seenID = lastSeenRevert?.id
        do {
            switch op {
            case .target(let fan, let rpm, _):
                lastTargetSentAt[fan] = config.now()
                let applied = try await services.control.setTarget(fanIndex: fan, rpm: rpm, lastSeenRevertID: seenID)
                forcedTargets[fan] = applied
                if latestChoiceByFan[fan, default: 0] <= revision, newCurves.contains(fan) { newCurves.remove(fan) }
                failedFans.remove(fan)
                unansweredFans.remove(fan)
            case .auto(let fan):
                try await services.control.setAuto(fanIndex: fan)
                forcedTargets[fan] = nil
            case .allAuto:
                try await services.control.setAllAuto()
                forcedTargets = [:]
            }
            return true
        } catch {
            switch op {
            case .target(let fan, _, _):
                switch error {
                case FanControlError.revertNotSeen(let revert):
                    actOnRevert(revert, choicesBefore: revision)
                    // A poll may already have told us of this revert, before this choice.
                    // Send the surviving choice once with the new acknowledgement.
                    if seenID != lastSeenRevert?.id, wantsSpeed(for: fan),
                       latestChoiceByFan[fan, default: 0] <= revision,
                       !queue.contains(where: { $0.fan == fan || $0 == .allAuto }) {
                        enqueue(op)
                    }
                    return false
                // Only for now. The answer that says the fans are back on Auto sends it again.
                case FanControlError.recoveryPending:
                    return false
                // Lost on the way is not turned down. That snapshot says whether the fan is held,
                // or that the helper is gone.
                case FanControlError.helperUnreachable, FanControlError.requestEnded:
                    unansweredFans.insert(fan)
                    return false
                // A newer choice made meanwhile hasn't been tried yet, so it hasn't failed.
                default:
                    if intent[fan]?.isCustom == true, latestChoiceByFan[fan, default: 0] <= revision {
                        targetsToResend.remove(fan)
                        failedFans.insert(fan)
                    }
                }
            case .auto(let fan): failedHandBacks.insert(fan)
            case .allAuto: failedHandBacks.formUnion(forcedTargets.keys)
            }
            show(Self.describe(error), kind: .error)
            if case .target(let fan, _, _) = op, case FanControlError.rejected = error, let message {
                rejectedTargetMessage = (message.id, fan, revision)
            }
            return false
        }
    }

    /// True once every queued write has been sent and the reading that follows it is in. With
    /// polling stopped, nothing more happens until something calls the model. Used by tests.
    var isIdle: Bool { drainTask == nil && followUpRefresh == nil && helperRefreshTask == nil }

    /// Waits until the model is idle. Used by tests.
    public func waitUntilIdle() async {
        while let task = drainTask ?? followUpRefresh ?? helperRefreshTask { await task.value }
    }

    // MARK: - Helpers

    private func persistIntent() {
        let alsoSaved = suspendedIntent?.filter { stillSaved.contains($0.key) } ?? [:]
        stillSaved = Set(alsoSaved.keys)
        coder.save(intent.merging(alsoSaved) { chosen, _ in chosen })
    }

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
