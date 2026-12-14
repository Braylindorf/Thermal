import AppKit
import FanControlCore

/// Entry point used by the real executable (`Thermal`) and by `FanControlDemo`.
public enum FanControlApp {
    /// Starts the menu bar app: a status item with a glass panel, no Dock icon, no main window.
    @MainActor
    public static func run(services: AppServices, isDemo: Bool) -> Never {
        AppRuntime.model = makeModel(services: services, isDemo: isDemo)
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate // weak, so keep the delegate alive for the whole run
        withExtendedLifetime(delegate) { app.run() }
        exit(0)
    }

    /// Builds the model with the right storage and login item for the mode.
    /// The demo uses memory-only storage and never touches login items.
    @MainActor
    static func makeModel(services: AppServices, isDemo: Bool) -> AppModel {
        let store: PreferenceStore = isDemo ? InMemoryPreferenceStore() : UserDefaultsPreferenceStore.appDomain()
        if isDemo {
            let env = ProcessInfo.processInfo.environment
            let coder = PreferencesCoder(store: store)
            if env["FANCONTROL_DEMO_CUSTOM"] == "1" {
                coder.save([0: .custom(rpm: 3600)])
            }
            if env["FANCONTROL_DEMO_CURVE"] == "1" {
                let curve = SensorCurve.recommended(sensor: .group(.cpu))
                coder.save([0: .sensorBased(curve), 1: .sensorBased(curve)])
                var settings = coder.loadSettings()
                settings.linkFans = true
                settings.savedPresets = [
                    SavedPreset(name: "Quiet Curve", modes: [0: .sensorBased(curve), 1: .sensorBased(curve)]),
                    SavedPreset(name: "Render", modes: [0: .custom(rpm: 4200), 1: .custom(rpm: 4500)]),
                ]
                coder.save(settings)
            }
            if env["FANCONTROL_DEMO_READOUT"] == "both" {
                var settings = coder.loadSettings()
                settings.readout = .both
                coder.save(settings)
            }
        }
        let loginItem: LoginItemControlling = isDemo
            ? UnavailableLoginItem(reason: "Not available in the demo.")
            : SystemLoginItem()
        return AppModel(
            services: services, store: store, loginItem: loginItem,
            isDemo: isDemo, demo: isDemo ? services.control as? DemoControlling : nil
        )
    }
}

@MainActor
enum AppRuntime {
    static var model: AppModel!
}

/// Owns the app-level lifecycle: accessory activation, sleep/wake, and handing fans back on quit.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var observers: [NSObjectProtocol] = []
    private var isTerminating = false
    private var statusItem: StatusItemController?
    private var powerMonitor: SystemPowerMonitor?

    @MainActor private var model: AppModel { AppRuntime.model }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // No Dock icon or app menu even when run without an Info.plist (e.g. `swift run`).
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            statusItem = StatusItemController(model: model)
            let monitor = SystemPowerMonitor(model: model)
            if monitor.start() { powerMonitor = monitor } else { observeWorkspacePowerEvents() }
            // FANCONTROL_DEMO_OPEN_PANEL=1 opens the demo's panel at launch, for screenshots.
            if model.isDemo, ProcessInfo.processInfo.environment["FANCONTROL_DEMO_OPEN_PANEL"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    MainActor.assumeIsolated {
                        self?.statusItem?.open()
                        // FANCONTROL_DEMO_RESTART=1 presses Full Blast just after macOS stops the right fan.
                        if ProcessInfo.processInfo.environment["FANCONTROL_DEMO_RESTART"] == "1" {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                                MainActor.assumeIsolated { self?.model.applyPreset(.fullBlast) }
                            }
                        }
                        if ProcessInfo.processInfo.environment["FANCONTROL_DEMO_PRINT_FRAME"] == "1" {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                                MainActor.assumeIsolated {
                                    if let info = self?.statusItem?.panelCaptureInfo() {
                                        print(info)
                                        fflush(stdout)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        Task { @MainActor in await self.model.start() }
    }

    private func observeWorkspacePowerEvents() {
        // If registration fails, AppKit still gives us a chance to request a hand-back.
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await AppRuntime.model.systemWillSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await AppRuntime.model.systemDidWake() }
        })
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateNow }
        isTerminating = true
        MainActor.assumeIsolated {
            let model = self.model
            // Hand fans back, but never hang the quit for more than two seconds. Should the
            // helper not answer in time, it still returns the fans to macOS once we're gone.
            HandBackSequence.run(
                work: {
                    await model.prepareForQuit()
                    return true
                },
                reply: { NSApp.reply(toApplicationShouldTerminate: true) }
            )
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { powerMonitor?.stop() }
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }
}

/// Replies once a hand-back is confirmed or the deadline is reached.
///
/// Neither side is awaited past the other: the work and the deadline run as separate tasks,
/// and the reply goes out once, at whichever finishes first. (A task group would still wait
/// for the work after the deadline, and XPC calls don't stop when cancelled.)
@MainActor
enum HandBackSequence {
    nonisolated static let deadline: TimeInterval = 2

    static func run(
        deadline: TimeInterval = HandBackSequence.deadline,
        work: @escaping @MainActor () async -> Bool,
        reply: @escaping @MainActor () -> Void
    ) {
        let once = Once(reply)
        let timer = Task { @MainActor in
            try? await Task.sleep(for: .seconds(deadline))
            once.fire()
        }
        Task { @MainActor in
            guard await work() else { return }
            timer.cancel()
            once.fire()
        }
    }

    @MainActor private final class Once {
        private var action: (@MainActor () -> Void)?
        init(_ action: @escaping @MainActor () -> Void) { self.action = action }

        func fire() {
            guard let action else { return }
            self.action = nil
            action()
        }
    }
}
