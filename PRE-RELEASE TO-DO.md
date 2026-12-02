# Pre-Release To-Do — Mac Fan Control

A concrete engineering and release checklist before publishing Mac Fan Control as an open-source GitHub project for other Apple Silicon Macs.

**Current baseline:** `v1.0.3` (helper `1.0.1`), zero third-party dependencies, `3.8 MB` bundle (`1.1 MB` app + `219 KB` helper), native macOS 26+/27 Control Center Liquid Glass UI, hardware-verified on MacBook Pro (M1 Pro, 2 fans).

---

## Phase 1 — M-Series Hardware Correctness & Ship-Blockers (P0)

These items can actively break fan control or the UI on other M-series Macs on day one.

### 1.1 Fix unfiltered thermal failsafe temperature scan in the helper
- [x] **Problem:** `SMCTemperatureMonitor` filters readings to `1.0...125.0 °C` to drop disconnected `127–129 °C` sentinels and non-thermal SMC floats, but `SMCFanHardware.hottestCelsius()` has **no upper plausibility bound** (`temperature > (hottest ?? 0)`). Any M2/M3/M4/M5 Mac exposing a single `T*` `flt`/`sp78` sentinel (`128 °C`) or config constant (`> 102`) will permanently latch `thermalFailsafe = true` and refuse all manual speeds below Full Blast.
- [x] **Where:** `Sources/SMCKit/SMCFanHardware.swift` (`hottestCelsius()`, `discoverTemperatureKeys()`), `Sources/TemperatureKit/SMCTemperatureMonitor.swift` (share plausibility constants in `FanControlCore`).
- [x] **Implementation:**
  - Move `minPlausibleCelsius` (`1.0`) and `maxPlausibleCelsius` (`125.0`) into `FanSafetyLimits` in `Sources/FanControlCore/Identifiers.swift` (or a shared constant).
  - Apply the same plausibility bounds inside `SMCFanHardware.hottestCelsius()` so sentinel readings (`>= 125 °C` or `<= 0 °C`) are ignored rather than tripping failsafe.
  - Double-check: ensure a genuine `102–124 °C` die overheat still trips failsafe immediately, and that *zero* plausible sensors still trips the "temperatures unavailable" failsafe.
- [x] **Tests:** Update `Tests/SMCKitTests/SMCKitTests.swift` (`testTemperatureScanPrefiltersByTypeAndIgnoresImplausibleSentinels`) to assert `128 °C` / `500 °C` sentinel floats are ignored while `105 °C` is reported.

### 1.2 First-class support for fanless M-series Macs (all M1/M2/M3/M4/M5 MacBook Airs)
- [x] **Problem:** On a fanless MacBook Air, `FNum` is either `0` or absent:
  - When `FNum == 0`, `FansSection` (`Sources/FanControlUI/Views/FanCard.swift`) shows an infinite `"Reading fans…"` spinner (animating every frame), and `MainPage` (`Sources/FanControlUI/Views/PanelView.swift`) still shows `SetupCard` asking for the user's administrator password to install a root fan-control helper on a Mac with no fans.
  - When `FNum` is missing, `SMCFanMonitor.readFans()` throws `hardwareUnavailable("Missing or unreadable SMC key FNum.")` instead of recognizing a fanless Mac.
- [x] **Where:** `Sources/SMCKit/SMCFanMonitor.swift`, `Sources/FanControlUI/Model/AppModel.swift`, `Sources/FanControlUI/Views/PanelView.swift`, `Sources/FanControlUI/Views/FanCard.swift`, `Sources/FanControlUI/Views/SettingsPage.swift`.
- [x] **Implementation:**
  - Distinguish `"loading"` (initial poll not finished yet) from `"loaded with 0 fans"` (`hasLoadedFans && fans.isEmpty`).
  - Treat missing `FNum` (when SMC opened cleanly and other keys like `#KEY` are readable) as `0` fans rather than a hardware error.
  - When fanless:
    - Do not show `SetupCard`, `PresetPicker`, or `Fan Control Helper` install prompts.
    - Default the panel to showing the `Temperatures` module cleanly (with a calm note like *"Passively cooled · No fans"*).
    - Default menu bar options appropriately (disable/hide Fan Speed readout modes when `fans.isEmpty`).
- [x] **Tests:** Add unit tests in `SMCKitTests` and `AppModelTests` for both `FNum == 0` and absent `FNum`.

### 1.3 Harden M3 / M4 / M5 `Ftst` unlock handshake & target readback
- [x] **Problem 1 (`Ftst` only tried on `0x82`):** `SMCFanHardware.enterManual()` (`Sources/SMCKit/SMCFanHardware.swift:160-183`) only asserts `Ftst = 1` when `writeRegister(mode, [1])` throws `SMCIOError.firmware(0x82)`. On M3/M4/M5 Macs where `thermalmonitord` actively holds `F<n>Md == 3`, if the direct write fails with another firmware code or is silently overwritten back to `3`, `Ftst` is never asserted and manual control fails.
- [x] **Problem 2 (Strict integer readback):** `SMCFanHardware.manualTarget(_:)` (`Sources/SMCKit/SMCFanHardware.swift:36`) uses `Int(exactly: target)` and `hold()` checks exact equality `== rpm`. If any M-series firmware stores or quantizes `F<n>Tg` to a slightly non-integer float (e.g. `2000.25` or `1999.9`), `Int(exactly:)` throws and aborts manual control.
- [x] **Problem 3 (Hardware fan names):** `SMCFanMonitor` hardcodes `"Fan"`, `"Left Fan"`, `"Right Fan"`, `"Fan N"` without checking `F<n>ID` (important for Mac Pro and multi-fan desktops).
- [x] **Implementation:**
  - In `enterManual`: if `mode.bytes[0] == 3` and `Ftst` exists, or if writing `F<n>Md = 1` does not stick on readback, write `Ftst = 1` and poll until `F<n>Md = 1` sticks (bounded timeout, checking safety & cancellation on every step).
  - Check lowercase `f0md` as a fallback alongside `F0Md`/`F0md` if encountered on any M-series stepping.
  - In `manualTarget(_:)`: decode with `Int(target.rounded())` (after checking `target.isFinite && target >= 0`), and accept `abs(actual - rpm) <= 1` during confirmation and `FanController.confirmedTargets()`.
  - In `SMCFanMonitor`: attempt to read and trim `F<n>ID` (bytes 4..15 of `{fds}` struct when readable ASCII) before falling back to `"Fan"` / `"Left Fan"` / `"Right Fan"` / `"Fan N"`.
  - [ ] Test `Ftst = 0` cleanup ordering on real M3/M4/M5 hardware (verify `F<n>Md = 0` + `Ftst = 0` reliably restores Mode `0`/`3` without leaving fans pinned).
- [x] **Tests:** Add `SMCKitTests` for Mode `3` silent-override recovery via `Ftst`, fractional `F0Tg` readback (`3250.4`), and `F<n>ID` parsing, plus `FanControllerTests` for `±1 RPM` readback tolerance.

### 1.4 Complete & verify M1–M5 temperature sensor catalog
- [ ] **Problem:** `Sources/TemperatureKit/SensorCatalog.swift` is empirically verified on M1 Pro only. Several newer chip variants have gaps:
  - **M2 Max / M2 Ultra:** Missing extra GPU cluster keys, Die 2 CPU cores (Ultra), and Memory keys.
  - **M3 / M3 Pro / M3 Max / M3 Ultra:** Confirm `Tf*` vs `Tp*` CPU core keys across base M3 vs M3 Pro/Max, plus Memory/Die 2 keys.
  - **M4 / M4 Pro / M4 Max:** Only 8 P-cores are mapped (M4 Max has 10–12 P-cores).
  - **M5 / M5 Pro / M5 Max:** Verify Super/Performance core and GPU keys (`Tg0U`, `Tg0X`, etc.) against real hardware dumps.
- [x] **Implementation (tooling):** Added `smcprobe --report` to `Sources/smcprobe/main.swift` printing anonymized hardware metadata (`hw.model`, `machdep.cpu.brand_string`, macOS version, `FNum`, fan registers including `F<n>ID` / `F<n>Md` / `Ftst`, well-known vs. unnamed plausible `T*` keys, and filtered out-of-range `T*` keys) formatted for pasting directly into a GitHub issue.
- [ ] **Remaining (hardware-dependent):**
  - Collect real `smcprobe --report` dumps on M2/M3/M4/M5 hardware and update `SensorCatalog.swift`.
  - Consider adding a read-only `IOHIDEventSystem` fallback if any future Apple Silicon chip stops exposing die temperatures via SMC.

---

## Phase 2 — True Zero-Overhead Idle Efficiency & Layout Polish (P0/P1)

Close the remaining gaps so the claim *"most efficient, lightweight, and nicest-looking Mac fan controller"* holds up under Instruments profiling and across all screen sizes.

### 2.1 Make the root helper actually exit when idle on Auto
- [ ] **Problem:** `README.md` states *"The helper exits when nothing needs it,"* and `FanControlHelper/main.swift:109` exits when `controller.canExit && session == nil`. However, `AppModel.refreshHelper()` calls `services.control.state()` every 10s even when every fan is on Auto and the panel is closed, keeping the `NSXPCConnection` alive forever — so the root helper stays resident in memory and ticks every 30s indefinitely.
- [ ] **Where:** `Sources/HelperClient/HelperFanControlService.swift`, `Sources/FanControlUI/Model/AppModel.swift`, `Sources/FanControlCore/Protocols.swift`.
- [ ] **Implementation:**
  - Add an optional `disconnectIfIdle()` (or automatic idle disconnect in `HelperSession`) when `forcedTargets.isEmpty && !hasCustomIntent && !failsafeActive && !isPanelOpen`.
  - When on Auto + panel closed, skip `refreshHelper()` during idle polls (the app only needs to reconnect when the user opens the panel, changes a fan mode, or on wake/error).
  - Verify via `ps` / Activity Monitor that `dev.braylin.MacFanControl.helper` terminates ~2 seconds after returning all fans to Auto and stays unloaded (`0 MB RAM`, `0% CPU`) until needed again.
- [ ] **Tests:** Add a test in `EfficiencyTests.swift` verifying zero helper `state()` calls during steady-state idle on Auto with the panel closed.

### 2.2 Reduce SMC IOKit syscall volume in helper & monitor
- [ ] **Helper temperature scan (`Sources/SMCKit/SMCFanHardware.swift`):** While any fan is forced, `FanController` calls `hottestCelsius()` every 2 seconds, scanning every `T*` float key (150–300+ IOKit calls every 2s).
  - Drop permanently-dead / implausible-sentinel keys (`0 °C`, `< 1 °C`, `>= 125 °C`) from the hot polling list after initial classification (or re-check them infrequently) to avoid wasted syscalls on dead probes every 2 seconds.
- [ ] **App fan polling (`Sources/SMCKit/SMCFanMonitor.swift`):**
  - Skip reading legacy `"FS! "` once `F<n>Md` is confirmed present (saves 1 IOKit call per poll on all Apple Silicon Macs).
  - Optionally cache static fan metadata (`FNum`, `F<n>ID`) and refresh `F<n>Mn`/`F<n>Mx` less frequently in the read-only monitor (the helper still always re-reads `F<n>Mn`/`F<n>Mx` fresh before every write).
- [ ] **Benchmark & document:** Record real Activity Monitor / `powermetrics` numbers (RAM RSS, idle CPU %, wakeups/sec on Auto vs. Manual vs. Panel Open) on Apple Silicon and include them in `README.md`.

### 2.3 Fix tall-panel overflow & verify macOS 14/15 fallback
- [ ] **Overflow on 3+ fan Macs / compact screens (`Sources/FanControlUI/System/StatusItemController.swift`):**
  - `GlassPanel` computes `maxGlassHeight` from `screen.visibleFrame`, but `GlassPanelCanvas` currently pins content with `.fixedSize(horizontal: false, vertical: true)` and no scroll container when content exceeds `maxGlassHeight`.
  - Pass `maxGlassHeight` into `GlassPanelCanvas` and wrap overflow cleanly (or cap `SensorList.maxScrollHeight` dynamically based on remaining vertical space) so multi-fan Macs (e.g., Mac Pro) and 13" screens at larger display scaling never clip the bottom of the panel.
- [ ] **Pre-Liquid Glass visual check (macOS 14 Sonoma / 15 Sequoia):**
  - Either verify `LegacyGlassSurface` + `.bordered` / `.borderedProminent` buttons on macOS 14/15, **or** raise `LSMinimumSystemVersion` if you only intend to support macOS 15+ / 26+.
- [ ] **Demo build parity:**
  - Keep `scripts/build-demo.sh` updated alongside `scripts/build-app.sh` and mention it in `README.md` so contributors testing UI changes see real SDK-linked Liquid Glass instead of macOS 14 compatibility mode.

---

## Phase 3 — Core Feature Parity (P1)

Features that users consistently expect from a top-tier Mac fan controller (Macs Fan Control, TG Pro, Stats).

### 3.1 Sensor-based fan curves (Highest-impact missing feature)
- [ ] **Why:** Fixed RPM forces users to manually adjust speeds whenever workload changes. Dynamic sensor-based control is the #1 reason people install a Mac fan controller.
- [ ] **Scope (keep it clean & Apple-native, not bloated):**
  - Extend `FanMode` (`Sources/FanControlUI/Model/Preferences.swift`) with `.sensorBased(sensorKey: String, minTempC: Double, maxTempC: Double)` (or targeting a group like `"CPU (Hottest)"` / `"GPU (Hottest)"` so curves stay portable across M1–M5 chip generations!).
  - Linear ramp from `fan.minRPM` at `minTempC` to `fan.maxRPM` at `maxTempC`, with hysteresis / smoothing (e.g. step only when target changes by `>= 50 RPM` or temp shifts by `>= 1.5 °C`) so fans never audibly hunt up and down.
  - **Architecture decision:** Evaluate whether the curve loop runs in the app (sending clamped `setTarget` calls to the existing minimal helper, preserving the helper's tiny attack surface and watchdog safety) vs. inside the helper. Running in the app keeps the privileged helper ultra-minimal and safe (if the app crashes, watchdog returns fans to macOS; 102 °C failsafe still overrides everything).
  - Add a clean, minimal curve editor inside `FanCard` (Mode segmented control: `Auto | Custom | Sensor`, or inside `Custom`: `Constant RPM` vs `Sensor-based`).
- [ ] **Tests:** Unit tests for curve interpolation, hysteresis/deadband, missing-sensor fallback to Auto, and failsafe interaction.

### 3.2 Linked / synchronized fan control
- [ ] **Why:** On dual-fan MacBook Pros and Mac Studio, almost nobody wants Left Fan at 3,200 RPM and Right Fan at 1,400 RPM — they want one slider to control both proportionally.
- [ ] **Implementation:**
  - Add a `"Link fans"` toggle (visible when `fans.count > 1`) that adjusts all fans together as a matched percentage of each fan's rated range (`minRPM...maxRPM`).
  - Keep individual per-fan override one click away when unlinked.

### 3.3 Custom saved presets & menu bar sensor selection
- [ ] **Custom presets:** Allow saving 1–3 user-defined presets (mixing Auto / Constant / Sensor-based rules) alongside Silent / Auto / Full Blast, plus optional global keyboard shortcuts.
- [ ] **Selectable menu bar sensor:** In Settings → Display → Menu bar, allow choosing *which* temperature is shown beside the icon: `Hottest (Auto)`, `CPU`, `GPU`, `Storage`, `Battery`, or a specific sensor.

---

## Phase 4 — Public Open-Source & GitHub Distribution Readiness (P1/P2)

### 4.1 Naming & branding check
- [ ] **Decide on final public name:** CrystalIDEA's established product is called **"Macs Fan Control"**. Shipping publicly as **"Mac Fan Control"** risks user confusion, broken search discoverability, and potential trademark friction.
  - If renaming (e.g., *Breeze*, *Vane*, *Mistral*, *Turbine*, *Fresco*, etc.): update bundle ID, helper label, `Info.plist`, `Support/Logo/*`, `README.md`, and migration/cleanup notes before v1.0 public launch (much harder to change after users have `/Library/LaunchDaemons/...` installed!).

### 4.2 Repository hygiene & open-source files
- [ ] Add a `LICENSE` file (e.g., MIT or GPL-3.0 — none exists in the repo yet).
- [ ] Add `SECURITY.md` explaining the privileged helper's trust boundary, why it has no arbitrary SMC write surface, and how to report vulnerabilities responsibly.
- [ ] Add `CONTRIBUTING.md` + GitHub Issue templates:
  - Bug report template
  - **"Submit Hardware Report (M1/M2/M3/M4/M5)"** template asking for `swift run smcprobe --report` output so you can build a verified compatibility matrix quickly.
- [ ] Add GitHub Actions CI (`.github/workflows/ci.yml`) running on `macos-15` / latest macOS runner: `swift test` + `scripts/build-app.sh` verification on every PR.
- [ ] Clean up `README.md`:
  - Add fresh, high-res Light + Dark Liquid Glass screenshots (captured cleanly against a neutral wallpaper, without personal windows behind clear glass!).
  - Add a **Hardware Compatibility Matrix** table clearly marking what is *Verified* (M1 Pro) vs. *Supported / Seeking Confirmation* (M1/M2/M3/M4/M5 variants, Mac mini, iMac, Mac Studio, Mac Pro, MacBook Air).
  - Document the ad-hoc signing / Gatekeeper caveat honestly (or notarization status once signed).

### 4.3 Code signing, notarization & installation UX
- [ ] **Gatekeeper reality check:** Ad-hoc signed `.app` bundles downloaded from GitHub Releases trigger macOS Gatekeeper quarantine errors for non-technical users.
  - **Best path (if you have an Apple Developer account):** Sign with a Developer ID Application certificate, notarize via `notarytool`, staple the ticket, and migrate helper installation to `SMAppService.daemon` (modern macOS 13+ native approval without `osascript` shell scripting, plus full code-signature client verification via `NSXPCConnection.setCodeSigningRequirement(...)`!).
  - **Fallback path (no Developer ID):** Document `scripts/build-app.sh` / Homebrew build-from-source formula clearly, and explain why the helper enforces strict hardware bounds & console-UID checks instead of publisher signature checks.
- [ ] **Distribution:** Create a repeatable release script (`scripts/release.sh` producing a `.dmg` or `.zip` + SHA-256 checksums) and optionally a Homebrew Cask tap.
- [ ] **Uninstall / Reset cleanliness:** Verify that quitting, removing the helper via Settings, and deleting the `.app` leaves zero orphaned processes or files.

---

## Hardware Verification Matrix (Target Before Calling "All M-Series Supported")

| Mac / Chip Family | Fan Topology | `smcprobe` Verified | `Ftst` Unlock / `--selftest` Verified | Sensor Catalog Verified |
| :--- | :--- | :---: | :---: | :---: |
| MacBook Pro (M1 Pro) | 2 fans | Yes | Yes | Yes |
| MacBook Air (M1–M5) | 0 fans (fanless) | [ ] | N/A (must hide control UI) | [ ] |
| MacBook Pro 13"/14" (M1/M2/M3/M4/M5 base) | 1 fan | [ ] | [ ] | [ ] |
| MacBook Pro 14"/16" (M2 Pro/Max) | 2 fans | [ ] | [ ] | [ ] |
| MacBook Pro 14"/16" (M3 Pro/Max) | 2 fans | [ ] | [ ] | [ ] |
| MacBook Pro 14"/16" (M4 Pro/Max) | 2 fans | [ ] | [ ] | [ ] |
| MacBook Pro 14"/16" (M5 / Pro / Max) | 1–2 fans | [ ] | [ ] | [ ] |
| Mac mini (M1/M2/M4/M4 Pro) | 1 fan | [ ] | [ ] | [ ] |
| iMac 24" (M1/M3/M4) | 1–2 fans | [ ] | [ ] | [ ] |
| Mac Studio (M1/M2/M3 Ultra/M4 Max) | 2 synced fans | [ ] | [ ] | [ ] |
| Mac Pro (M2 Ultra) | Multi-fan | [ ] | [ ] | [ ] |
