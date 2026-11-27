import AppKit
import SwiftUI
import FanControlCore

/// The window that opens from the menu bar icon.
struct PanelView: View {
    @Bindable var model: AppModel
    var onContentHeightChange: ((CGFloat) -> Void)? = nil
    @State private var showingSettings = false

    var body: some View {
        Group {
            if showingSettings {
                SettingsPage(model: model) { showingSettings = false }
            } else {
                MainPage(model: model) { showingSettings = true }
            }
        }
        .frame(width: Theme.panelWidth)
        // Report the ideal height so the panel grows and shrinks smoothly with its content.
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: PanelContentHeightKey.self, value: proxy.size.height)
            }
        }
        .onPreferenceChange(PanelContentHeightKey.self) { height in
            if height > 0 { onContentHeightChange?(height) }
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

private struct PanelContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct MainPage: View {
    @Bindable var model: AppModel
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
            PanelHeader(model: model, openSettings: openSettings)

            if let notice = model.notice {
                NoticeBanner(model: model, notice: notice)
            }
            if let message = model.message {
                MessageBanner(message: message) { model.dismissMessage() }
            }

            // One sheet of glass, sections straight on it, a hairline between sections.
            Divider()

            if model.controlAvailable {
                PresetPicker(model: model)
            } else if let step = model.setupStep {
                SetupCard(model: model, step: step)
            }

            Divider()

            FansSection(model: model)

            Divider()

            TemperatureSection(model: model)
        }
        .padding(Theme.outerPadding)
    }
}

struct PanelHeader: View {
    let model: AppModel
    let openSettings: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(spacing: 6) {
                Text("Mac Fan Control").font(.headline)
                if model.isDemo {
                    Text("DEMO")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.supporting)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .card(radius: 4)
                        .accessibilityLabel("Demo mode, simulated hardware")
                }
            }
            Spacer()
            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 14, weight: .regular))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Settings")
        }
    }
}
