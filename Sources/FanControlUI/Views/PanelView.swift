import AppKit
import SwiftUI
import FanControlCore

/// The window that opens from the menu bar icon.
struct PanelView: View {
    @Bindable var model: AppModel
    @State private var showingSettings: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) {
        self.model = model
        let openSettings = model.isDemo && ProcessInfo.processInfo.environment["FANCONTROL_DEMO_SETTINGS"] == "1"
        _showingSettings = State(initialValue: openSettings)
    }

    private func setShowingSettings(_ show: Bool) {
        withAnimation(reduceMotion ? nil : Motion.page) {
            showingSettings = show
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Settings pushes in from the trailing edge and the main page steps back toward
            // the leading edge, then the reverse on the way back.
            if showingSettings {
                SettingsPage(model: model) { setShowingSettings(false) }
                    .transition(.glassPage(from: .trailing, reduceMotion: reduceMotion))
            } else {
                MainPage(model: model) { setShowingSettings(true) }
                    .transition(.glassPage(from: .leading, reduceMotion: reduceMotion))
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

    @State private var showingDetails: Bool
    @State private var keepingDetailsMounted: Bool
    @State private var revealProgress: CGFloat
    @State private var detailsGeneration = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel, openSettings: @escaping () -> Void) {
        self.model = model
        self.openSettings = openSettings
        let expand = model.isDemo && ProcessInfo.processInfo.environment["FANCONTROL_DEMO_EXPAND_DETAILS"] == "1"
        _showingDetails = State(initialValue: expand)
        _keepingDetailsMounted = State(initialValue: expand)
        _revealProgress = State(initialValue: expand ? 1 : 0)
    }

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

            if model.isFanless {
                FanlessInfoPill()
                TemperatureSection(model: model)
            } else {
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
                            .detailsStage(max(model.fans.count, 1))
                    }
                    .modifier(DetailsRevealModifier(progress: revealProgress))
                    .allowsHitTesting(showingDetails)
                }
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

/// Publishes the reveal's progress frame by frame. Each module reads it through
/// `detailsStage(_:)` and fades its own glass (`NSGlassEffectView.alphaValue`), content and
/// glide in lockstep, a beat after the module above it.
private struct DetailsRevealModifier: ViewModifier, Animatable {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.environment(\.detailsRevealProgress, progress)
    }
}

/// Calm glass note shown on passively cooled Macs (such as Apple Silicon MacBook Air).
private struct FanlessInfoPill: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "leaf.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.supporting)
                .accessibilityHidden(true)
            Text("Passively cooled · No fans")
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 38)
        .controlCenterCapsuleGlass()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("This Mac is passively cooled and has no fans. Showing temperatures only.")
    }
}

/// Compact floating Control Center glass pill that reveals or hides individual fan controls
/// and temperature sensors, showing a live one-line summary while collapsed.
struct DetailsTogglePill: View {
    let model: AppModel
    let expanded: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var fanSummary: String? {
        guard !model.fans.isEmpty || (model.fanReadError != nil && !model.isFanless) else { return nil }
        guard let peakRPM = Format.peakRPM(in: model.fans) else { return "Fan speed unavailable" }
        if peakRPM < 100 {
            if let startWait { return startWait }
            if isSpinningUp { return "Spinning up…" }
            if !model.anyFanForced { return "Resting" }
        }
        return "\(Format.rpm(peakRPM)) rpm"
    }

    /// When every held fan that macOS is still stopping can start, if any is.
    private var startWait: String? {
        var waits: [Int?] = []
        for fan in model.fans {
            if case .waitingToStart(_, let seconds) = model.status(for: fan) { waits.append(seconds) }
        }
        guard !waits.isEmpty else { return nil }
        let known = waits.compactMap { $0 }
        guard known.count == waits.count, let last = known.max() else { return "Starting shortly" }
        return "Starts in \(last) s"
    }

    private var isSpinningUp: Bool {
        if model.controlAvailable {
            return !model.isRecovering && model.forcedTargets.values.contains { $0 >= 100 }
        }
        return model.fans.contains { $0.isForced && ($0.targetRPM ?? 0) >= 100 }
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
        let base = configuration.label
            .controlCenterCapsuleGlass(interactive: true)
        if #available(macOS 26.0, *) {
            base
        } else {
            base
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
                Text("Thermal")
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
