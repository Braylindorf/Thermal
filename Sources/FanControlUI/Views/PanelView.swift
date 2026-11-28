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

    private var pageTransition: AnyTransition {
        reduceMotion ? .identity : .opacity
    }

    var body: some View {
        ZStack(alignment: .top) {
            if showingSettings {
                SettingsPage(model: model) { setShowingSettings(false) }
                    .transition(pageTransition)
            } else {
                MainPage(model: model) { setShowingSettings(true) }
                    .transition(pageTransition)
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
    @State private var keepingDetailsMounted = false
    @State private var revealProgress: CGFloat = 0
    @State private var detailsGeneration = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var moduleTransition: AnyTransition {
        reduceMotion ? .identity : .opacity
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
            PanelHeader(model: model, openSettings: openSettings)

            if let notice = model.notice {
                NoticeBanner(model: model, notice: notice)
                    .transition(moduleTransition)
            }
            if let message = model.message {
                MessageBanner(message: message) { model.dismissMessage() }
                    .transition(moduleTransition)
            }

            if model.controlAvailable {
                PresetPicker(model: model)
            } else if let step = model.setupStep {
                SetupCard(model: model, step: step)
            }

            DetailsTogglePill(model: model, expanded: showingDetails, action: toggleDetails)

            if keepingDetailsMounted {
                VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
                    FansSection(model: model)
                    TemperatureSection(model: model)
                }
                .modifier(DetailsRevealModifier(progress: revealProgress, reduceMotion: reduceMotion))
                .allowsHitTesting(showingDetails)
            }
        }
        .animation(reduceMotion ? nil : Motion.control, value: model.notice != nil)
        .animation(reduceMotion ? nil : Motion.control, value: model.message != nil)
        .onChange(of: model.isPanelOpen) { _, isOpen in
            if !isOpen {
                detailsGeneration += 1
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    showingDetails = false
                    keepingDetailsMounted = false
                    revealProgress = 0
                }
            }
        }
    }

    private func toggleDetails() {
        detailsGeneration += 1
        let generation = detailsGeneration

        if showingDetails {
            showingDetails = false
            if reduceMotion {
                revealProgress = 0
                keepingDetailsMounted = false
            } else {
                withAnimation(Motion.collapse) {
                    revealProgress = 0
                } completion: {
                    if detailsGeneration == generation && !showingDetails {
                        keepingDetailsMounted = false
                    }
                }
            }
        } else {
            showingDetails = true
            if reduceMotion {
                keepingDetailsMounted = true
                revealProgress = 1
            } else if keepingDetailsMounted {
                withAnimation(Motion.expand) {
                    revealProgress = 1
                }
            } else {
                // Mount invisible at progress 0 on this tick so NSGlassEffectView initializes
                // in its steady clear-glass shader, then drive 0 -> 1 smoothly on the next tick.
                revealProgress = 0
                keepingDetailsMounted = true
                DispatchQueue.main.async {
                    guard detailsGeneration == generation && showingDetails else { return }
                    withAnimation(Motion.expand) {
                        revealProgress = 1
                    }
                }
            }
        }
    }
}

/// Drives `glassRevealAlpha` (fed directly into each card's `NSGlassEffectView.alphaValue`),
/// content opacity, and a gentle vertical glide in frame-by-frame lockstep.
private struct DetailsRevealModifier: ViewModifier, Animatable {
    var progress: CGFloat
    let reduceMotion: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let clamped = min(max(progress, 0), 1)
        content
            .environment(\.glassRevealAlpha, clamped)
            .opacity(clamped)
            .offset(y: reduceMotion ? 0 : (1 - clamped) * -12)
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
