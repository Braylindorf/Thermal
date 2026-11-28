import AppKit
import SwiftUI
import FanControlCore

struct SettingsPage: View {
    @Bindable var model: AppModel
    let back: () -> Void
    @State private var confirmingRemoval = false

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
                Divider()
                row(caption: "Puts your Custom speeds back when the app starts. Off: every fan starts on Auto.") {
                    SettingSwitch(title: "Restore my fan settings on launch", isOn: $model.settings.restoreOnLaunch)
                }
            }

            group("Display") {
                row {
                    Text("Menu bar")
                    Spacer()
                    Picker("Menu bar", selection: $model.settings.readout) {
                        ForEach(MenuBarReadout.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Menu bar readout")
                }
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
                    .fixedSize()
                    .accessibilityLabel("Temperature unit")
                }
                Divider()
                row(caption: "Sensors without a known name are hidden unless this is on.") {
                    SettingSwitch(title: "Show all sensors", isOn: $model.settings.showAllSensors)
                }
            }

            group("Fan Control Helper") {
                helperSection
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
                    Label("Quit Mac Fan Control", systemImage: "power")
                        .font(.callout.weight(.medium))
                        .labelStyle(QuitLabelStyle())
                }
                .glassCapsuleButton()
                .controlSize(.regular)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .onExitCommand(perform: back) // Esc returns to the main panel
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
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: Helper

    @ViewBuilder private var helperSection: some View {
        let statusText: String = {
            switch model.helperStatus {
            case nil: return "Checking…"
            case .notInstalled: return "Not installed"
            case .needsUpdate: return "Update available"
            case .unreachable: return "Installed, not responding"
            case .ready: return "Installed"
            }
        }()
        let installed: Bool = {
            switch model.helperStatus {
            case .ready, .needsUpdate, .unreachable: return true
            default: return false
            }
        }()

        HStack {
            Text("Status")
            Spacer()
            Text(statusText).foregroundStyle(.supporting)
        }
        .font(.callout)

        if installed {
            if confirmingRemoval {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Fans go back to macOS, then the helper and its launch settings are removed. macOS asks for your administrator password.")
                        .font(.caption)
                        .foregroundStyle(.supporting)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { confirmingRemoval = false }
                        Button(role: .destructive) {
                            confirmingRemoval = false
                            Task { await model.removeHelper() }
                        } label: {
                            Text("Remove Helper")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                    .controlSize(.small)
                }
            } else {
                HStack {
                    Text("Removing it hands every fan back to macOS.")
                        .font(.caption)
                        .foregroundStyle(.supporting)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button {
                        confirmingRemoval = true
                    } label: {
                        ZStack {
                            Text("Remove Helper…").opacity(model.isRemovingHelper ? 0 : 1)
                            if model.isRemovingHelper { ProgressView().controlSize(.mini) }
                        }
                    }
                    .disabled(model.isRemovingHelper)
                    .controlSize(.small)
                }
            }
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
            Button("Simulate Overheating") { demo.simulateOverheat() }
            Button("Restart Helper") { demo.simulateHelperRestart() }
        }
        .controlSize(.small)
        HStack {
            Text("Next setup")
            Spacer()
            Picker("Next setup", selection: $outcome) {
                ForEach(DemoInstallOutcome.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Next setup")
        }
        .font(.callout)
        .onAppear { outcome = demo.nextInstallOutcome }
        .onChange(of: outcome) { _, value in demo.nextInstallOutcome = value }
    }
}

/// Label on the leading edge, switch on the trailing edge, like System Settings.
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
                .accessibilityLabel(title)
        }
    }
}

/// The power glyph a touch smaller than the words, the way the system sets its own.
private struct QuitLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.imageScale(.small).fontWeight(.semibold)
            configuration.title
        }
    }
}
