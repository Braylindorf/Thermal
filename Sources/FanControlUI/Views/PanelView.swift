import AppKit
import SwiftUI
import FanControlCore

/// The window that opens from the menu bar icon.
struct PanelView: View {
    @Bindable var model: AppModel
    @State private var showingSettings = false

    var body: some View {
        Group {
            if showingSettings {
                SettingsPage(model: model) { showingSettings = false }
            } else {
                MainPage(model: model) { showingSettings = true }
            }
        }
        .background {
            // Keyboard shortcuts that work anywhere in the panel.
            Group {
                Button("Settings") { showingSettings.toggle() }.keyboardShortcut(",", modifiers: .command)
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q", modifiers: .command)
            }
            .opacity(0)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }
}

struct MainPage: View {
    @Bindable var model: AppModel
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
            PanelHeader(model: model, openSettings: openSettings)

            if let notice = model.notice {
                NoticeBanner(model: model, notice: notice)
            }
            if let message = model.message {
                MessageBanner(message: message) { model.dismissMessage() }
            }

            if model.controlAvailable {
                PresetPicker(model: model)
            } else if let step = model.setupStep {
                SetupCard(model: model, step: step)
            }

            FansSection(model: model)

            TemperatureSection(model: model)
        }
    }
}

struct PanelHeader: View {
    let model: AppModel
    let openSettings: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Text("Mac Fan Control")
                    .font(.headline)
                if model.isDemo {
                    Text("DEMO")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.supporting)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .card(radius: 4)
                        .accessibilityLabel("Demo mode, simulated hardware")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: Theme.headerHeight)
            .controlCenterCapsuleGlass()

            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .medium))
            }
            .buttonStyle(ControlCenterIconButtonStyle())
            .accessibilityLabel("Settings")
        }
    }
}
