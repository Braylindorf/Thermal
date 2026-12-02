import AppKit
import SwiftUI
import FanControlCore

struct SettingsPage: View {
    @Bindable var model: AppModel
    let back: () -> Void
    @State private var confirmingRemoval = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? FanControlIdentifiers.appVersion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
            HStack(spacing: 8) {
                Button(action: back) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(ControlCenterIconButtonStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Back")

                HStack {
                    Text("Settings").font(.headline)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: Theme.headerHeight)
                .controlCenterCapsuleGlass()
            }

            if let message = model.message {
                MessageBanner(message: message) { model.dismissMessage() }
            }

            group("General") {
                launchAtLogin
                if !model.isFanless {
                    Divider()
                    row(caption: "Puts your Custom speeds back when the app starts. Off: every fan starts on Auto.") {
                        SettingSwitch(title: "Restore my fan settings on launch", isOn: $model.settings.restoreOnLaunch)
                    }
                }
            }

            group("Display") {
                menuBarSection
                Divider()
                row {
                    Text("Temperature")
                    Spacer()
                    Picker("Temperature unit", selection: $model.settings.unit) {
                        Text("°C").tag(TemperatureUnit.celsius).accessibilityLabel("Celsius")
                        Text("°F").tag(TemperatureUnit.fahrenheit).accessibilityLabel("Fahrenheit")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel("Temperature unit")
                }
                Divider()
                row(caption: "Sensors without a known name are hidden unless this is on.") {
                    SettingSwitch(title: "Show all sensors", isOn: $model.settings.showAllSensors)
                }
            }

            if !model.isFanless && !model.settings.savedPresets.isEmpty {
                group("Saved Presets") {
                    ForEach(Array(model.settings.savedPresets.enumerated()), id: \.element.id) { index, preset in
                        if index > 0 { Divider() }
                        HStack {
                            Text(preset.name)
                                .font(.callout)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Button(role: .destructive) {
                                model.deleteSavedPreset(id: preset.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.supporting)
                            .accessibilityLabel("Delete \(preset.name)")
                        }
                    }
                }
            }

            if !model.isFanless || helperIsInstalled {
                group("Fan Control Helper") {
                    helperSection
                }
            }

            if let demo = model.demo {
                group("Demo") {
                    DemoControls(demo: demo)
                }
            }

            HStack(spacing: 8) {
                Text("Version \(version)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.supporting)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 30)
                    .controlCenterCapsuleGlass()
                Spacer()
                Button { NSApp.terminate(nil) } label: {
                    Label("Quit Thermal", systemImage: "power")
                        .labelStyle(CompactIconLabelStyle())
                }
                .nativeGlassButton()
            }
        }
        .onExitCommand(perform: back) // Esc returns to the main panel
    }

    // MARK: Menu bar display

    private var menuBarSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Menu bar")
                Spacer(minLength: 8)
                menuBarPreviewPill
            }
            .font(.callout)

            if model.isFanless {
                Picker("Menu bar", selection: Binding(
                    get: { model.settings.readout.showsTemperature ? MenuBarReadout.temperature : .iconOnly },
                    set: { model.settings.readout = $0 }
                )) {
                    Text("Icon").tag(MenuBarReadout.iconOnly).accessibilityLabel(MenuBarReadout.iconOnly.title)
                    Text("Temp").tag(MenuBarReadout.temperature).accessibilityLabel(MenuBarReadout.temperature.title)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Menu bar readout")
            } else {
                Picker("Menu bar", selection: $model.settings.readout) {
                    Text("Icon").tag(MenuBarReadout.iconOnly).accessibilityLabel(MenuBarReadout.iconOnly.title)
                    Text("Temp").tag(MenuBarReadout.temperature).accessibilityLabel(MenuBarReadout.temperature.title)
                    Text("Speed").tag(MenuBarReadout.fanSpeed).accessibilityLabel(MenuBarReadout.fanSpeed.title)
                    Text("Both").tag(MenuBarReadout.both).accessibilityLabel(MenuBarReadout.both.title)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Menu bar readout")
            }

            if model.settings.readout.showsTemperature {
                HStack(spacing: 8) {
                    Text("Sensor")
                        .font(.callout)
                        .foregroundStyle(.supporting)
                    Spacer()
                    Picker("Menu bar sensor", selection: $model.settings.menuBarSensor) {
                        ForEach(MenuBarTemperatureSource.choices, id: \.self) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel("Menu bar temperature sensor")
                }
            }
        }
    }

    var menuBarPreviewText: String? {
        var parts: [String] = []
        if model.settings.readout.showsTemperature {
            let celsius = model.menuBarTemperatureReading()?.celsius ?? model.hottest?.celsius ?? 58
            parts.append(Format.temperatureShort(celsius, unit: model.settings.unit))
        }
        if !model.isFanless && model.settings.readout.showsFanSpeed {
            let rpm = model.fans.isEmpty ? 1800 : Format.peakRPM(in: model.fans)
            parts.append(rpm.map(Format.rpmCompact) ?? "—")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var menuBarPreviewPill: some View {
        HStack(spacing: 4) {
            Image(systemName: model.anyFanForced ? "fan.fill" : "fan")
                .font(.system(size: 11, weight: .medium))
            if let text = menuBarPreviewText {
                Text(text)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(.supporting)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            Capsule()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                .overlay {
                    Capsule()
                        .strokeBorder(
                            Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08),
                            lineWidth: 0.5
                        )
                }
        }
        .animation(reduceMotion ? nil : Motion.control, value: model.settings.readout)
        .animation(reduceMotion ? nil : Motion.control, value: model.settings.unit)
        .accessibilityHidden(true)
    }

    // MARK: Launch at login

    @ViewBuilder private var launchAtLogin: some View {
        let state = model.loginItemState
        let caption: String? = {
            switch state {
            case .unavailable(let reason): return reason
            case .needsApproval: return "Waiting for your approval in System Settings › General › Login Items."
            default: return nil
            }
        }()
        row(caption: caption) {
            SettingSwitch(title: "Launch at login", isOn: Binding(
                get: { state.isOn },
                set: { model.setLaunchAtLogin($0) }
            ))
            .disabled({ if case .unavailable = state { return true } else { return false } }())
        }
        if state == .needsApproval {
            Button("Open Login Items…") { model.openLoginItemsSettings() }
                .nativeGlassButton()
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: Helper

    private var helperIsInstalled: Bool {
        switch model.helperStatus {
        case .ready, .needsUpdate, .unreachable: return true
        default: return false
        }
    }

    @ViewBuilder private var helperSection: some View {
        let statusInfo: (text: String, color: Color?) = {
            switch model.helperStatus {
            case nil: return ("Checking…", nil)
            case .notInstalled: return ("Not installed", .secondary)
            case .needsUpdate: return ("Update available", .orange)
            case .unreachable: return ("Installed, not responding", .orange)
            case .ready: return ("Installed", .green)
            }
        }()
        let installed = helperIsInstalled

        HStack(spacing: 8) {
            Text("Status")
            Spacer()
            HStack(spacing: 6) {
                if let dotColor = statusInfo.color {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                } else {
                    ProgressView().controlSize(.mini)
                }
                Text(statusInfo.text).foregroundStyle(.supporting)
            }
        }
        .font(.callout)

        if installed {
            Group {
                if confirmingRemoval {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.red)
                                .accessibilityHidden(true)
                            Text("Remove Fan Control Helper?")
                                .font(.callout.weight(.semibold))
                        }
                        Text("Fans go back to macOS, then the helper and its launch settings are removed. macOS asks for your administrator password.")
                            .font(.caption)
                            .foregroundStyle(.supporting)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button {
                                withAnimation(reduceMotion ? nil : Motion.control) {
                                    confirmingRemoval = false
                                }
                            } label: {
                                Text("Cancel")
                                    .frame(maxWidth: .infinity)
                            }
                            .nativeGlassButton()

                            Button(role: .destructive) {
                                withAnimation(reduceMotion ? nil : Motion.control) {
                                    confirmingRemoval = false
                                }
                                Task { await model.removeHelper() }
                            } label: {
                                Text("Remove Helper")
                                    .frame(maxWidth: .infinity)
                            }
                            .nativeGlassButton(prominent: true)
                            .tint(.red)
                        }
                    }
                    .padding(11)
                    .card(radius: 14, tint: .red)
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                } else {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Removing it hands every fan back to macOS.")
                            .font(.caption)
                            .foregroundStyle(.supporting)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(role: .destructive) {
                            withAnimation(reduceMotion ? nil : Motion.control) {
                                confirmingRemoval = true
                            }
                        } label: {
                            ZStack {
                                Label("Remove Helper…", systemImage: "trash")
                                    .labelStyle(CompactIconLabelStyle())
                                    .frame(maxWidth: .infinity)
                                    .opacity(model.isRemovingHelper ? 0 : 1)
                                if model.isRemovingHelper {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.mini)
                                        Text("Removing…")
                                    }
                                }
                            }
                        }
                        .nativeGlassButton()
                        .tint(.red)
                        .controlSize(.large)
                        .disabled(model.isRemovingHelper)
                    }
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : Motion.control, value: confirmingRemoval)
        } else {
            Text("Nothing is installed. Enable fan control from the main panel when you want to change fan speeds.")
                .font(.caption)
                .foregroundStyle(.supporting)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Layout helpers

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionHeader(title: title)
            content()
        }
        .padding(Theme.modulePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlCenterGlass(cornerRadius: Theme.moduleRadius)
    }

    private func row<Content: View>(caption: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                content()
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.supporting)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Only in the demo: drive the simulated hardware into the states worth seeing.
struct DemoControls: View {
    let demo: DemoControlling
    @State private var outcome: DemoInstallOutcome = .succeed

    var body: some View {
        HStack(spacing: 8) {
            Button { demo.simulateOverheat() } label: {
                Text("Overheat").frame(maxWidth: .infinity)
            }
            .nativeGlassButton()
            .accessibilityLabel("Simulate Overheating")

            Button { demo.simulateHelperRestart() } label: {
                Text("Restart Helper").frame(maxWidth: .infinity)
            }
            .nativeGlassButton()
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("Next setup")
                .font(.callout)
            Picker("Next setup", selection: $outcome) {
                Text("Succeed").tag(DemoInstallOutcome.succeed).accessibilityLabel(DemoInstallOutcome.succeed.title)
                Text("Cancel").tag(DemoInstallOutcome.cancel).accessibilityLabel(DemoInstallOutcome.cancel.title)
                Text("Fail").tag(DemoInstallOutcome.fail).accessibilityLabel(DemoInstallOutcome.fail.title)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Next setup")
        }
        .onAppear { outcome = demo.nextInstallOutcome }
        .onChange(of: outcome) { _, value in demo.nextInstallOutcome = value }
    }
}

/// Label on the leading edge, native macOS switch on the trailing edge, like System Settings.
struct SettingSwitch: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .accessibilityLabel(title)
        }
    }
}

/// Leading glyph a touch smaller than the words, the way the system sets its own pill buttons.
private struct CompactIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.imageScale(.small).fontWeight(.semibold)
            configuration.title
        }
    }
}
