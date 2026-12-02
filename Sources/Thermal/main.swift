import AppKit
import FanControlCore
import FanControlUI
import HelperClient
import SMCKit
import TemperatureKit

// The real app: live SMC readings, the privileged helper for control.

private func liveServices() -> AppServices {
    // One unprivileged, read-only SMC connection shared by fans and temperatures.
    let smc = SMCMonitors(temperatures: { SMCTemperatureMonitor(reader: $0) })
    return AppServices(fans: smc, temperatures: smc, control: HelperFanControlService())
}

// Top-level code runs on the main thread but isn't main-actor isolated in Swift 5 mode.
MainActor.assumeIsolated {
    // One copy only: the helper serves a single app, and two copies would compete for it.
    if let bundleID = Bundle.main.bundleIdentifier {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty { exit(0) }
    }
    FanControlApp.run(services: liveServices(), isDemo: false)
}
