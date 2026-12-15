# Thermal release notes

## 1.1.2 · December 14, 2026

### Fixed

- **Fan mode spacing.** Auto, Fixed, and Curve now have room for all three labels as soon as you open fan controls. Switching modes keeps the selector the same width.

## 1.1.1 · December 13, 2026

### Fixed

- **Menu bar spacing.** When the temperature drops from 100° to 99°, Thermal gives back the extra space immediately in both Celsius and Fahrenheit. The fan and readout also sit closer together, with more even spacing between Thermal and neighboring icons.

## 1.1.0 · December 13, 2026

You can now shape how your fans respond to heat directly on a graph. Keep a gentle slope through everyday temperatures, then make the fans speed up more quickly under sustained load. A live dot shows where the current temperature falls on your curve.

### Added

- **An interactive fan curve editor.** Choose **Curve** on a fan card to start with three points. Drag a point to change its temperature and speed. Double-click empty space to add a point, or double-click a point to remove it. Each curve supports two to five points. Right-click a point and choose **Reset Curve** to start over.
- **A clearer view of fan starts.** If macOS is still stopping a fan when you request a speed, Thermal shows a countdown when it saw the stop begin. Otherwise it shows **Starting shortly** on Macs that report this state.

### Changed

- **Save presets beside the fans.** Choose **Save Preset** above the fan cards and name your setup in place. On Macs with multiple fans, the save button shares a row with **Link all fans**.
- **Native Liquid Glass controls.** The main panel and Settings share the same glass treatment on macOS 26 and later. On macOS 27, drag across **Auto**, **Fixed**, and **Curve** to see the highlight refract the labels and track edges. Release to select a mode.
- **Less work with Fans & Sensors collapsed.** Thermal skips unnecessary temperature reads when the summary is enough. In a simulation with 224 sensors, a typical collapsed refresh read 24 registers instead of 224. Expanding the panel refreshed all 224. The helper's independent temperature checks are unchanged.
- **A new red app icon** makes Thermal easier to spot in Applications.

### Fixed

- **Fan cards could say “Holding” too early.** They now distinguish a fan speeding up or slowing down from one that has settled near its target. VoiceOver announces the change too.

### Updating from 1.0.5

Your saved presets and two-point curves carry over. If you already installed the 1.0.5 helper, you can keep it. Thermal still supports macOS 14 and later on Apple silicon.

### Building from source

`scripts/build-app.sh` now updates an existing installation after verifying the build. It reopens Thermal if it was running and skips the restart when the bundle is unchanged. Use `scripts/build-app.sh --no-install` to build without replacing the installed app.
