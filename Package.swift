// swift-tools-version: 6.0
import PackageDescription

// Thermal — no third-party dependencies, by design.
//
// Target map (who talks to what):
//   FanControlCore   Frozen contract: models, protocols, XPC interface, identifiers. No IOKit.
//   SMCKit           IOKit access to the Apple SMC (read for everyone, write used only by the helper).
//   FanHelperCore    The privileged helper's logic (validation, clamping, watchdog, thermal failsafe).
//   FanControlHelper Thin root daemon executable around FanHelperCore.
//   HelperClient     App-side XPC client + helper install/uninstall.
//   TemperatureKit   Temperature sensor discovery and naming on top of SMCReading.
//   FanControlUI     Menu bar status item, glass panel with SwiftUI content, app model. Depends only on the contract.
//   FanControlDemo   Runs the UI against simulated hardware (no SMC, no helper).
//   Thermal          The real app executable: wires live services into FanControlUI.
//   smcprobe         Read-only SMC diagnostic CLI.
let package = Package(
    name: "Thermal",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "FanControlCore"),
        .target(name: "SMCKit", dependencies: ["FanControlCore"]),
        .target(name: "FanHelperCore", dependencies: ["FanControlCore", "SMCKit"]),
        .executableTarget(name: "FanControlHelper", dependencies: ["FanControlCore", "SMCKit", "FanHelperCore"]),
        .target(name: "HelperClient", dependencies: ["FanControlCore"]),
        .target(name: "TemperatureKit", dependencies: ["FanControlCore"]),
        .target(name: "FanControlUI", dependencies: ["FanControlCore"]),
        .executableTarget(name: "FanControlDemo", dependencies: ["FanControlCore", "FanControlUI"]),
        .executableTarget(
            name: "Thermal",
            dependencies: ["FanControlCore", "SMCKit", "HelperClient", "TemperatureKit", "FanControlUI"]
        ),
        .executableTarget(name: "smcprobe", dependencies: ["FanControlCore", "SMCKit", "TemperatureKit"]),

        .testTarget(name: "FanControlCoreTests", dependencies: ["FanControlCore"]),
        .testTarget(name: "SMCKitTests", dependencies: ["FanControlCore", "SMCKit"]),
        .testTarget(name: "FanHelperCoreTests", dependencies: ["FanControlCore", "SMCKit", "FanHelperCore"]),
        .testTarget(name: "HelperClientTests", dependencies: ["FanControlCore", "FanControlHelper", "HelperClient"]),
        .testTarget(name: "TemperatureKitTests", dependencies: ["FanControlCore", "TemperatureKit"]),
        .testTarget(name: "FanControlUITests", dependencies: ["FanControlCore", "FanControlUI", "FanHelperCore"]),
    ],
    swiftLanguageModes: [.v5]
)
