# Mac Fan Control

A menu bar app for macOS that shows fan speeds and temperatures and lets you set fan speed safely.

- **Presets:** Silent (every fan at its rated minimum), Auto (macOS in control), Full Blast (every fan at its rated maximum).
- **Per fan:** Auto, or Custom with a slider bounded to that fan's rated range.
- **Temperatures:** CPU, GPU, storage and battery at a glance, with the full named sensor list on demand.
- **Background:** no Dock icon; optional Launch at login; optional temperature or speed readout beside the icon.

Built and verified on a MacBook Pro (M1 Pro, 2 fans), macOS 27.2. No third-party dependencies.

## Build and run

```sh
scripts/build-app.sh      # builds build/Mac Fan Control.app (ad-hoc signed)
open "build/Mac Fan Control.app"
scripts/install-app.sh    # optional: copies it to /Applications
```

Turn on **Launch at login** in the app's Settings after putting the app where it will live; macOS registers the app at its current location.

`swift test` runs the test suites. `scripts/build-demo.sh --run` builds and runs the SDK-stamped interface against simulated hardware (native Liquid Glass on macOS 26+, no fan access, no helper). `swift run smcprobe --report` prints an anonymized hardware report of what the SMC exposes.

## What it touches on your Mac

Reading fan speeds and temperatures needs no special rights. Changing fan speed needs root, so the first time you choose **Enable Fan Control…** macOS asks for your administrator password once and the app installs one small helper:

| File | Purpose |
| --- | --- |
| `/Library/PrivilegedHelperTools/dev.braylin.MacFanControl.helper` | The helper (owned by root, not writable by anyone else) |
| `/Library/LaunchDaemons/dev.braylin.MacFanControl.helper.plist` | Tells macOS to start the helper when the app asks for it |

Beyond those two files the app writes only its own preferences (`dev.braylin.MacFanControl`) and, if you turn it on, its Launch at login entry. It makes no network connections.

**To remove everything:** Settings → Remove Helper… (deletes both files), turn off Launch at login, then delete the app. To clear preferences: `defaults delete dev.braylin.MacFanControl`.

## Safety rules

The helper enforces these itself, whatever the app (or any other program) asks for:

- It can only hand a fan to macOS or hold a fan at a speed. It cannot write anything else, touch files or run programs.
- Every speed is limited to the fan's rated minimum and maximum, read from the hardware at the moment of the request. A fan whose range can't be read can't be controlled.
- Fans return to macOS when the app quits or crashes, when the app is silent for 30 seconds, and when the helper stops. The helper exits when nothing needs it.
- Thermal failsafe: if the hottest sensor reaches 102 °C while any fan is held below full speed, every fan returns to macOS and lower speeds are refused until it cools below 85 °C. Full Blast is never overridden, because nothing cools harder.
- The app hands fans back before sleep and puts your speeds back on wake. After a failsafe it waits for you instead of re-applying.

The failsafe uses the hottest of every temperature sensor the hardware exposes, including unnamed ones, so its figure can be several degrees above the hottest named sensor in the panel.

The app is ad-hoc signed (no Apple Developer ID), so the helper cannot verify that a caller is this app. It accepts one connection at a time from the logged-in user, and the rules above are what keep any caller harmless.

## Layout

| Path | What it is |
| --- | --- |
| `Sources/FanControlCore` | Shared models, protocols, the helper's interface and the safety constants |
| `Sources/SMCKit` | Access to the Apple SMC (reads; fan writes used only by the helper) |
| `Sources/FanHelperCore`, `Sources/FanControlHelper` | The helper's rules and the root daemon around them |
| `Sources/HelperClient` | The app's connection to the helper, and install / remove |
| `Sources/TemperatureKit` | Temperature sensor discovery and naming |
| `Sources/FanControlUI` | The interface and the app model |
| `Sources/MacFanControl` | The app executable: wires the real services into the interface |
| `Sources/FanControlDemo`, `Sources/smcprobe` | Simulated-hardware demo; read-only diagnostic |
| `scripts/`, `Support/` | App bundle build, install script, `Info.plist`, icon |

The helper's version is `FanControlIdentifiers.helperVersion`. Change it whenever the helper's code changes, so the app offers to update the installed copy.
