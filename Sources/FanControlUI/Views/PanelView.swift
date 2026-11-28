import AppKit
import SwiftUI
import FanControlCore

/// The window that opens from the menu bar icon.
struct PanelView: View {
    @Bindable var model: AppModel
    @State private var showingSettings = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func setShowingSettings(_ show: Bool) {
        withAnimation(reduceMotion ? nil : Motion.page) {
            showingSettings = show
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            if showingSettings {
                SettingsPage(model: model) { setShowingSettings(false) }
                    .transition(
                        reduceMotion
                            ? .identity
                            : .opacity.combined(with: .offset(x: 14))
                    )
            } else {
                MainPage(model: model) { setShowingSettings(true) }
                    .transition(
                        reduceMotion
                            ? .identity
                            : .opacity.combined(with: .offset(x: -14))
                    )
            }
        }
        .background {
            // Keyboard shortcuts that work anywhere in the panel.
            Group {
                Button("Settings") { setShowingSettings(!showingSettings) }.keyboardShortcut(",", modifiers: .command)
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

    @State private var showingDetails = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
            PanelHeader(model: model, openSettings: openSettings)

            if let notice = model.notice {
                NoticeBanner(model: model, notice: notice)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -6)))
            }
            if let message = model.message {
                MessageBanner(message: message) { model.dismissMessage() }
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -6)))
            }

            if model.controlAvailable {
                PresetPicker(model: model)
            } else if let step = model.setupStep {
                SetupCard(model: model, step: step)
            }

            DetailsTogglePill(model: model, expanded: showingDetails, action: toggleDetails)

            // Conditional insertion inside ControlCenterGlassGroup lets macOS 26+ drive each
            // card's native `.glassEffectTransition(.materialize)` in one uninterrupted spring
            // pass without swapping view identity or clipping outer Liquid Glass shadows.
            if showingDetails {
                VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
                    FansSection(model: model)
                    TemperatureSection(model: model)
                }
                .transition(
                    reduceMotion
                        ? .identity
                        : .asymmetric(
                            insertion: .opacity.combined(with: .offset(y: -10)),
                            removal: .opacity.combined(with: .offset(y: -8))
                        )
                )
            }
        }
        .animation(reduceMotion ? nil : Motion.control, value: model.notice != nil)
        .animation(reduceMotion ? nil : Motion.control, value: model.message != nil)
        .onChange(of: model.isPanelOpen) { _, isOpen in
            if !isOpen {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    showingDetails = false
                }
            }
        }
    }

    private func toggleDetails() {
        withAnimation(reduceMotion ? nil : Motion.expand) {
            showingDetails.toggle()
        }
    }
}

/// Compact floating Control Center glass pill that reveals or hides individual fan controls
/// and temperature sensors, showing a live one-line summary while collapsed.
private struct DetailsTogglePill: View {
    let model: AppModel
    let expanded: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fanSummary: String? {
        guard !model.fans.isEmpty else { return nil }
        let peak = model.fans.map(\.currentRPM).max() ?? 0
        if peak < 100 && !model.anyFanForced {
            return "Resting"
        }
        return "\(Format.rpm(peak)) rpm"
    }

    private var tempSummary: (text: String, heat: HeatLevel)? {
        guard let reading = model.headlineTemperatures.max(by: { $0.celsius < $1.celsius }) else { return nil }
        return (
            Format.temperature(reading.celsius, unit: model.settings.unit),
            HeatLevel(celsius: reading.celsius)
        )
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.supporting)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .animation(reduceMotion ? nil : Motion.control, value: expanded)
                Text("Fans & Sensors")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    if let fanSummary {
                        Text(fanSummary)
                            .foregroundStyle(.supporting)
                    }
                    if fanSummary != nil && tempSummary != nil {
                        Text("·")
                            .foregroundStyle(.supporting)
                    }
                    if let tempSummary {
                        Text(tempSummary.text)
                            .foregroundStyle(tempSummary.heat == .normal ? AnyShapeStyle(.supporting) : AnyShapeStyle(tempSummary.heat.color))
                    }
                }
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .opacity(expanded ? 0 : 1)
                .animation(reduceMotion ? nil : Motion.control, value: expanded)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 38)
            .contentShape(Capsule())
        }
        .buttonStyle(DetailsToggleButtonStyle())
        .accessibilityLabel(expanded ? "Hide fans and sensors" : "Show fans and sensors")
        .accessibilityValue([fanSummary, tempSummary?.text].compactMap { $0 }.joined(separator: ", "))
    }
}

private struct DetailsToggleButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        if #available(macOS 26.0, *) {
            // Native `.interactive()` Liquid Glass supplies press/hover lensing without
            // distorting the glass boundary via an external scale transform.
            configuration.label
                .controlCenterCapsuleGlass(interactive: true)
        } else {
            configuration.label
                .controlCenterCapsuleGlass(interactive: true)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
                .animation(reduceMotion ? nil : Motion.control, value: configuration.isPressed)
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
