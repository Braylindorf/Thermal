<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Support/Logo/lockup-on-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="Support/Logo/lockup-on-light.svg">
    <img alt="Thermal" src="Support/Logo/lockup-on-light.svg" height="56">
  </picture>
</p>

<p align="center">
  <strong>A lightweight, native macOS menu bar fan controller and thermal monitor for Apple Silicon.</strong><br>
  Zero third-party dependencies · Zero network calls · Native Control Center Liquid Glass UI · ~4 MB
</p>

---

## Features

- **One-tap presets:** **Silent** (every fan at its rated minimum), **Auto** (macOS in control), and **Full Blast** (every fan at its rated maximum), plus up to **4 custom saved presets**.
- **Per-fan control:** Switch each fan between **Auto**, **Fixed** (constant RPM slider bounded to that fan's rated range), or **Curve** (linear temperature-to-RPM ramp with hysteresis tied to CPU, GPU, Storage, Battery, Hottest, or any named sensor).
- **Linked fans:** On multi-fan Macs, toggle **Link all fans** to scale asymmetric fans proportionally or sync curves with one control.
- **Temperatures at a glance:** Headline CPU, GPU, Storage, and Battery readings plus the full grouped sensor list on demand, with automatic **passively cooled Mac** support (MacBook Airs run cleanly as a temperature monitor with zero helper prompts).
- **Zero-overhead idle:** No Dock icon, optional Launch at login, customizable menu bar readout (icon, chosen temperature sensor, fan speed, or both), and the root helper exits (`0 MB RAM`, `0% CPU`) shortly after you close the panel with every fan on Auto and nothing left to watch.

---

## Install

Requires macOS 14+ (native Liquid Glass UI on macOS 26+) on Apple Silicon.

### Option 1: Download a Release (No developer tools needed)

1. Open the **Releases** page on GitHub and download `Thermal-<version>-arm64.zip`.
2. Double-click the `.zip` file to unpack it, then drag **Thermal** into your **Applications** folder.
3. **Allow macOS to open it (one-time step):** Because Thermal is free open-source software and is not notarized with a paid Apple Developer account yet, macOS will block opening it the first time (*"Apple could not verify Thermal"* or *"Thermal is damaged"*). To clear the browser download flag:
   - Press **`⌘ Space`**, type **`Terminal`**, and press **Return**.
   - Paste this command and press **Return**:
     ```sh
     xattr -cr /Applications/Thermal.app
     ```
4. Open **Thermal** from your **Applications** folder and look for the fan icon in your menu bar at the top of the screen.
5. Click the fan icon and click **Enable Fan Control…** — macOS will ask for your Mac password once to install the small fan-control helper. *(On passively cooled MacBook Airs, no helper is needed and temperatures show immediately.)*
6. *(Optional)* Click the gear icon → turn on **Launch at login** so Thermal starts automatically with your Mac.

### Option 2: Build from Source (No Gatekeeper warning)

Building from source requires Xcode 16 or later. Native Liquid Glass requires
building with Xcode 26 or later and running on macOS 26 or later.

```sh
scripts/build-app.sh      # builds build/Thermal.app (ad-hoc signed)
open "build/Thermal.app"
scripts/install-app.sh    # optional: copies Thermal.app to /Applications
```

### Developer & Diagnostic Commands

```sh
swift test                      # run all 6 unit test suites
scripts/build-demo.sh --run     # run Thermal against simulated hardware (SDK-stamped Liquid Glass, no SMC/helper)
swift run smcprobe --report     # print an anonymized SMC hardware report for your Mac
scripts/release.sh              # build and package build/Thermal-<version>-<arch>.zip + SHA-256
```

---

## Hardware Compatibility (Apple Silicon)

Thermal supports the Apple Silicon SMC protocol across M1–M5 (including `Ftst` unlock handling for M3/M4/M5 `thermalmonitord` Mode 3 firmware, `F<n>ID` fan labels, and fanless MacBook Air detection).

| Mac / Chip Family | Fan Topology | Status |
| :--- | :--- | :--- |
| MacBook Pro 14"/16" (M1 Pro) | 2 fans | **Verified on hardware** |
| MacBook Air (M1–M5) | 0 fans (passively cooled) | Supported (temperature-only mode) — seeking confirmation |
| MacBook Pro 13"/14" (M1–M5 base) | 1 fan | Supported — seeking confirmation |
| MacBook Pro 14"/16" (M2/M3/M4/M5 Pro/Max) | 2 fans | Supported (`Ftst` unlock on M3–M5) — seeking confirmation |
| Mac mini / 24" iMac (M1–M4) | 1–2 fans | Supported — seeking confirmation |
| Mac Studio / Mac Pro (M1–M4) | 2+ fans | Supported (`F<n>ID` naming + scroll clamping) — seeking confirmation |

Have another M-series Mac? Run `swift run smcprobe --report` and share the anonymized output via a **Hardware Compatibility Report** issue to help expand verified coverage.

---

## What It Touches on Your Mac

Reading fan speeds and temperatures needs no special privileges. Changing fan speeds requires root, so the first time you choose **Enable Fan Control…** macOS asks for your administrator password once to install one minimal helper:

| File | Purpose |
| --- | --- |
| `/Library/PrivilegedHelperTools/dev.braylin.Thermal.helper` | The helper (`root:wheel`, `0755`, not user-writable) |
| `/Library/LaunchDaemons/dev.braylin.Thermal.helper.plist` | Lets `launchd` start the helper on demand when the app needs it |

Beyond those two files, Thermal writes only its own preferences (`dev.braylin.Thermal`) and, if enabled, its Launch at login entry. It makes no network connections.

**To remove everything:** Settings → **Remove Helper…** (hands fans back to macOS and deletes both files), turn off Launch at login, then delete `Thermal.app`. To clear preferences: `defaults delete dev.braylin.Thermal`.

---

## Safety Rules

The privileged helper enforces all safety invariants itself, regardless of what the app or any other local process requests:

- **Minimal surface:** Exposes only 4 XPC methods (`getState`, `setFanAuto`, `setFanTarget`, `setAllFansAuto`). It cannot write arbitrary SMC keys, touch files, or run commands.
- **Hardware bounds:** Every target RPM is clamped to the fan's rated `F<n>Mn...F<n>Mx` range read fresh from the SMC. Without a valid range, Thermal can return a fan to Auto but cannot set a manual speed.
- **Automatic fail-safe handback:** Fans return to macOS when the app quits or crashes, if heartbeats stop for 30 seconds, and when the helper shuts down. Before sleep, Thermal asks for every fan to return to macOS and holds sleep back for up to one second while that is confirmed. When every fan is on Auto, the panel is closed and nothing is left to watch, the app drops its XPC session and the helper exits completely.
- **Thermal failsafe:** If any plausible SMC temperature sensor (`1–125 °C`) reaches **102 °C** while any fan is held below full speed (or if temperature readings become unavailable), every fan returns to macOS and lower speeds are refused until the Mac cools below **85 °C**. Full Blast is never overridden.

See [SECURITY.md](SECURITY.md) for the full trust-boundary breakdown and vulnerability reporting process.

---

## Project Layout

| Path | Role |
| --- | --- |
| `Sources/FanControlCore` | Shared models, protocols, XPC interface, and safety constants |
| `Sources/SMCKit` | Direct IOKit access to AppleSMC (reads; fan writes used only by the helper) |
| `Sources/FanHelperCore`, `Sources/FanControlHelper` | Helper safety rules and the minimal root daemon |
| `Sources/HelperClient` | App-side XPC client and helper install / uninstall |
| `Sources/TemperatureKit` | Platform-aware Apple Silicon & Intel temperature discovery and naming |
| `Sources/FanControlUI` | Menu bar status item, Liquid Glass panel, curves, presets, and app model |
| `Sources/Thermal` | Real app executable wiring live services into `FanControlUI` |
| `Sources/FanControlDemo`, `Sources/smcprobe` | Simulated-hardware demo; read-only SMC diagnostic CLI |
| `scripts/`, `Support/` | App/demo/release build scripts, icon/logo generator, `Info.plist`, assets |

---

## Attribution, Forks & License

Created by **Braylin**.

Thermal is maintained as a solo project and is **not accepting pull requests**, but you are welcome to **fork** it for your own use or modifications under the [Apache License 2.0](LICENSE). Bug reports and `smcprobe --report` hardware compatibility reports are welcome via GitHub Issues.

Per the Apache License 2.0, forks and redistributions must retain the original copyright notice and the [NOTICE](NOTICE) attribution file, note modifications made to files, and avoid using the **Thermal** name or logo to imply official endorsement.
