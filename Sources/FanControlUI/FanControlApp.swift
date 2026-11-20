import AppKit
import FanControlCore

/// Entry point used by the real executable (`MacFanControl`) and by `FanControlDemo`.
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

    @MainActor private var model: AppModel { AppRuntime.model }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // No Dock icon or app menu even when run without an Info.plist (e.g. `swift run`).
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            statusItem = StatusItemController(model: model)
            // FANCONTROL_DEMO_OPEN_PANEL=1 opens the demo's panel at launch, for screenshots.
            if model.isDemo, ProcessInfo.processInfo.environment["FANCONTROL_DEMO_OPEN_PANEL"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    MainActor.assumeIsolated { self?.statusItem?.open() }
                }
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await AppRuntime.model.systemWillSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await AppRuntime.model.systemDidWake() }
        })
        Task { @MainActor in await self.model.start() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateNow }
        isTerminating = true
        Task { @MainActor in
            let model = self.model
            // Hand fans back, but never hang the quit for more than two seconds.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await model.prepareForQuit() }
                group.addTask { try? await Task.sleep(nanoseconds: 2_000_000_000) }
                await group.next()
                group.cancelAll()
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }
}
