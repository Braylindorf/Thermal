import AppKit
import FanControlCore
import FanControlUI
import HelperClient
import SMCKit
import TemperatureKit

// The real app: live SMC readings, the privileged helper for control.

/// Used only when the SMC can't be opened at all (not expected on a real Mac).
private struct UnavailableFans: FanMonitoring {
    let reason: String
    func readFans() throws -> [FanReading] { throw FanControlError.hardwareUnavailable(reason) }
}

private struct NoTemperatures: TemperatureMonitoring {
    func readTemperatures() -> [TemperatureReading] { [] }
}

private func liveServices() -> AppServices {
    let control = HelperFanControlService()
    do {
        // One unprivileged, read-only SMC connection shared by fans and temperatures.
        let smc = try SMCConnection()
        return AppServices(
            fans: SMCFanMonitor(reader: smc, readsTarget: false),
            temperatures: SMCTemperatureMonitor(reader: smc),
            control: control
        )
    } catch {
        let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return AppServices(fans: UnavailableFans(reason: reason), temperatures: NoTemperatures(), control: control)
    }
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
