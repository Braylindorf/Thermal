<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Support/Logo/lockup-on-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="Support/Logo/lockup-on-light.png">
    <img alt="Thermal" src="Support/Logo/lockup-on-light.png" height="60">
  </picture>
</p>

<h3 align="center">Fan control for Apple Silicon Macs, right in the menu bar</h3>

<p align="center">
  Free and open source. No network connections. No third-party code.
</p>

<p align="center">
  <a href="https://github.com/Braylindorf/Thermal/releases/latest">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/images/download-dark.png">
      <source media="(prefers-color-scheme: light)" srcset="docs/images/download-light.png">
      <img alt="Download for Mac" src="docs/images/download-light.png" height="52">
    </picture>
  </a>
</p>

<p align="center">
  <sub>macOS 14 or later · Apple Silicon</sub>
</p>

<p align="center">
  <a href="CHANGELOG.md">Release notes</a> ·
  <a href="#install">Install</a> ·
  <a href="#will-it-work-on-my-mac">Compatibility</a> ·
  <a href="#is-it-safe">Safety</a> ·
  <a href="#removing-thermal">Removing it</a> ·
  <a href="#for-developers">For developers</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/thermal-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/thermal-light.webp">
    <img alt="Three Thermal panels side by side: one fan held at 3,600 rpm, both fans linked and following a CPU temperature curve, and every fan on Auto with the full sensor list open." src="docs/images/thermal-light.webp" width="100%">
  </picture>
  <br>
  <sub>Thermal on macOS 27, showing simulated readings.</sub>
</p>

## What it does

<table>
  <tr>
    <td width="30%"><strong>One-click presets</strong></td>
    <td><strong>Silent</strong> runs every fan at its lowest rated speed, <strong>Full Blast</strong> at its highest, and <strong>Auto</strong> gives control back to macOS. Save up to four presets of your own.</td>
  </tr>
  <tr>
    <td width="30%"><strong>A fixed speed or a curve</strong></td>
    <td>Set a fixed speed or drag up to five points on a graph to shape the fan's response to heat. Follow the CPU, GPU, storage, battery, the hottest reading or any named sensor.</td>
  </tr>
  <tr>
    <td width="30%"><strong>Linked fans</strong></td>
    <td>Control every fan together. Fans with different ranges are scaled to match.</td>
  </tr>
  <tr>
    <td width="30%"><strong>Temperatures</strong></td>
    <td>CPU, GPU, storage and battery at a glance, and every sensor one click away.</td>
  </tr>
  <tr>
    <td width="30%"><strong>Menu bar readout</strong></td>
    <td>Show only the icon, or add a temperature, the fan speed or both.</td>
  </tr>
  <tr>
    <td width="30%"><strong>Light when idle</strong></td>
    <td>With the panel closed and every fan on Auto, the fan control helper soon quits and uses no memory or CPU.</td>
  </tr>
</table>

On a Mac without fans, such as a MacBook Air, Thermal works as a temperature monitor.

## Install

1. **[Download the latest release](https://github.com/Braylindorf/Thermal/releases/latest)**, unzip it and drag **Thermal** into your **Applications** folder.
2. **Open Thermal.** Thermal isn't notarized by Apple yet. If macOS says it can't verify the developer, review [Apple's guidance on opening downloaded apps](https://support.apple.com/en-us/102445). If you trust the download, go to **System Settings → Privacy & Security** and choose **Open Anyway** for Thermal.
3. **Click the fan icon** in your menu bar.
4. **Click Enable Fan Control…** and enter your Mac password once. This installs the small helper that changes fan speeds. Temperatures work without it.

To start Thermal with your Mac, open its settings and turn on **Launch at login**.

> [!NOTE]
> **Updating?** Quit Thermal, replace the app in Applications and repeat step 2. If the new version shows **Update Helper…**, click it.

Prefer to compile it yourself? See [Build from source](#build-from-source).

## Will it work on my Mac?

Thermal supports M1 to M5. So far it has been tested on one Mac, a 14" MacBook Pro with M1 Pro. The others are supported in code and covered by simulated tests, and need someone to confirm them on the real thing.

| Mac | Fans | Status |
| :--- | :--- | :--- |
| MacBook Pro 14", M1 Pro | 2 | **Tested on hardware** |
| Other MacBook Pro 14" and 16", M1 to M5 Pro and Max | 2 | Supported, not yet confirmed |
| MacBook Pro 13" and 14", M1 to M5 | 1 | Supported, not yet confirmed |
| Mac mini and 24" iMac | 1 or 2 | Supported, not yet confirmed |
| Mac Studio and Mac Pro | 2 or more | Supported, not yet confirmed |
| MacBook Air | None | Temperatures only, not yet confirmed |

Have one of these? **[Send a hardware report](https://github.com/Braylindorf/Thermal/issues/new?template=hardware_report.yml)** to help confirm it.

The Liquid Glass design appears on macOS 26 and later. Earlier versions get a standard macOS look.

## Is it safe?

The app itself can't change your fans. Only the helper can, and it checks every request against its own rules:

- **Never outside the rated range.** Every speed stays between the minimum and maximum your Mac reports for that fan.
- **Your Mac takes over when it gets hot.** If any sensor reaches **102 °C** while a fan is held below full speed, or temperatures can't be read, every fan goes back to macOS. Lower speeds are refused until the Mac cools below **85 °C**. Full Blast keeps running.
- **Your fans go back to macOS** when Thermal quits or crashes, when it stops responding for 30 seconds, and before sleep.
- **It does very little.** The helper can read the fan state, set a fan's speed and return fans to Auto. It can't run commands for the app.

<details>
<summary><strong>What Thermal puts on your Mac</strong></summary>
<br>

| File | Purpose |
| :--- | :--- |
| `/Library/PrivilegedHelperTools/dev.braylin.Thermal.helper` | The helper, owned by root and not writable by other users |
| `/Library/LaunchDaemons/dev.braylin.Thermal.helper.plist` | Lets macOS start the helper when the app needs it |

Thermal also saves its own preferences (`dev.braylin.Thermal`) and, if you turn it on, a login item.

</details>

<details>
<summary><strong>The technical details</strong></summary>
<br>

- The helper offers four XPC methods: `getState`, `setFanAuto`, `setFanTarget` and `setAllFansAuto`. None of them takes an SMC key, a path or a command.
- Targets are clamped to the range read fresh from the SMC (`F<n>Mn` to `F<n>Mx`). Without a valid range, a fan can be returned to Auto but not set.
- Readings count as temperatures between 1 and 125 °C, so disconnected sensors don't trigger the failsafe.
- Before sleep, Thermal holds sleep back for up to one second while every fan is confirmed to be back with macOS.
- On M3 to M5, the helper handles the `Ftst` unlock and the Mode 3 state that `thermalmonitord` sets.

</details>

[SECURITY.md](SECURITY.md) explains what is trusted and how to report a vulnerability.

## Removing Thermal

1. In Thermal's settings, click **Remove Helper…** to return every fan to macOS and delete both helper files.
2. Turn off **Launch at login** and quit Thermal.
3. Delete **Thermal** from Applications.

To clear its preferences too, run `defaults delete dev.braylin.Thermal` in Terminal.

## For developers

Thermal is written in Swift 6 and uses only Apple's frameworks.

### Build from source

You need Xcode 16 or later to build Thermal. Use Xcode 26 or later for Liquid Glass, or Xcode 27 or later for the native glass selector that follows your drag on macOS 27.

```sh
git clone https://github.com/Braylindorf/Thermal.git
cd Thermal
scripts/build-app.sh      # builds build/Thermal.app and updates an existing installation
scripts/install-app.sh    # first install only
```

After the first install, run `scripts/build-app.sh` to refresh `/Applications/Thermal.app`. If the bundle changed and Thermal is running, it quits cleanly and reopens from Applications. This hands fan control back to macOS on quit. Your normal launch preferences apply when Thermal reopens.

Use `scripts/build-app.sh --no-install` to build without updating Applications. CI, releases, custom output directories, prebuilt binaries and demo builds also skip installation. Set `THERMAL_INSTALL_DIR` for both scripts if you keep Thermal elsewhere.

### Try it without touching your fans

```sh
scripts/build-demo.sh --run     # the full interface on simulated hardware
swift test                      # the test suite, no root or fans needed
swift run smcprobe --report     # a read-only, anonymized report of your Mac's sensors and fans
```

<details>
<summary><strong>Project layout</strong></summary>
<br>

| Path | Role |
| :--- | :--- |
| `Sources/Thermal` | The app |
| `Sources/FanControlUI` | Menu bar item, panel, curves, presets and app model |
| `Sources/FanControlHelper`, `Sources/FanHelperCore` | The root helper and its safety rules |
| `Sources/HelperClient` | The app's connection to the helper, and its installation and removal |
| `Sources/SMCKit` | Access to AppleSMC; only the helper writes |
| `Sources/TemperatureKit` | Finds and names temperature sensors |
| `Sources/FanControlCore` | Shared models, protocols and safety limits |
| `Sources/FanControlDemo`, `Sources/smcprobe` | The simulated demo and the diagnostic tool |
| `scripts`, `Support` | Build, install and release scripts, icons and logos |

</details>

## Contributing and license

Created by **Braylin**.

[Bug reports](https://github.com/Braylindorf/Thermal/issues/new?template=bug_report.yml) and [hardware reports](https://github.com/Braylindorf/Thermal/issues/new?template=hardware_report.yml) are welcome. Thermal is a solo project and doesn't accept pull requests, but you're free to fork it under the [Apache License 2.0](LICENSE).

Forks and copies must keep the copyright notice and the [NOTICE](NOTICE) file, state what they changed, and not use the Thermal name or logo to suggest endorsement.
