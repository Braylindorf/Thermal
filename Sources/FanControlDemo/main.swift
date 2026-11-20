import AppKit
import FanControlCore
import FanControlUI

// Runs the full interface against simulated hardware: no SMC access, no helper,
// no administrator prompt, and memory-only preferences.
//
// FANCONTROL_DEMO_APPEARANCE=dark|light forces the panel's appearance for screenshots
// without changing the system setting. FANCONTROL_DEMO_OPEN_PANEL=1 opens the panel at launch.
// Top-level code isn't main-actor isolated in Swift 5 mode, but it does run on the main thread.
MainActor.assumeIsolated {
    switch ProcessInfo.processInfo.environment["FANCONTROL_DEMO_APPEARANCE"] {
    case "dark": NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
    case "light": NSApplication.shared.appearance = NSAppearance(named: .aqua)
    default: break
    }
    FanControlApp.run(services: .demo(), isDemo: true)
}
