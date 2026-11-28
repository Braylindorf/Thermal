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

    @State private var showingDetails = false
    @State private var keepingDetailsMounted = false
    @State private var isAnimatingDetails = false
    @State private var measuredDetailsHeight: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var detailsHeight: CGFloat {
        if let measuredDetailsHeight, measuredDetailsHeight > 0 {
            return measuredDetailsHeight
        }
        return estimatedDetailsHeight
    }

    private var estimatedDetailsHeight: CGFloat {
        let fanCount = max(1, model.fans.count)
        let fansHeight = CGFloat(fanCount) * 126 + CGFloat(max(0, fanCount - 1)) * Theme.moduleSpacing
        return Theme.moduleSpacing + fansHeight + Theme.moduleSpacing + 122
    }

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

            VStack(alignment: .leading, spacing: 0) {
                DetailsTogglePill(model: model, expanded: showingDetails, action: toggleDetails)

                Color.clear
                    .frame(width: Theme.panelWidth, height: showingDetails ? detailsHeight : 0)
                    .overlay(alignment: .top) {
                        if keepingDetailsMounted {
                            VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
                                FansSection(model: model)
                                TemperatureSection(model: model)
                            }
                            .padding(.top, Theme.moduleSpacing)
                            .frame(width: Theme.panelWidth)
                            .fixedSize(horizontal: false, vertical: true)
                            .background {
                                GeometryReader { proxy in
                                    Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                                        if height > 0 { measuredDetailsHeight = height }
                                    }
                                }
                            }
                            .opacity(showingDetails ? 1 : 0)
                            .allowsHitTesting(showingDetails)
                        }
                    }
                    .padding(.horizontal, GlassPanel.shadowRoom.left)
                    .modifier(ConditionalClip(active: isAnimatingDetails))
                    .padding(.horizontal, -GlassPanel.shadowRoom.left)
            }
        }
        .onChange(of: model.isPanelOpen) { _, isOpen in
            if !isOpen {
                showingDetails = false
                keepingDetailsMounted = false
                isAnimatingDetails = false
            }
        }
    }

    private func toggleDetails() {
        let animation: Animation? = reduceMotion ? nil : .snappy(duration: GlassPanel.resizeDuration, extraBounce: 0)
        if showingDetails {
            if let animation {
                isAnimatingDetails = true
                withAnimation(animation) {
                    showingDetails = false
                } completion: {
                    if !showingDetails {
                        keepingDetailsMounted = false
                        isAnimatingDetails = false
                    }
                }
            } else {
                showingDetails = false
                keepingDetailsMounted = false
                isAnimatingDetails = false
            }
        } else {
            if !keepingDetailsMounted {
                if measuredDetailsHeight == nil {
                    measuredDetailsHeight = estimatedDetailsHeight
                }
                keepingDetailsMounted = true
            }
            if let animation {
                isAnimatingDetails = true
                withAnimation(animation) {
                    showingDetails = true
                } completion: {
                    isAnimatingDetails = false
                }
            } else {
                showingDetails = true
                isAnimatingDetails = false
            }
        }
    }
}

/// Compact floating Control Center glass pill that reveals or hides individual fan controls
/// and temperature sensors, showing a live one-line summary while collapsed.
private struct DetailsTogglePill: View {
    let model: AppModel
    let expanded: Bool
    let action: () -> Void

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
                Text("Fans & Sensors")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if !expanded {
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
                }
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
        configuration.label
            .controlCenterCapsuleGlass(interactive: true)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.2, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

private struct ConditionalClip: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            content.clipped()
        } else {
            content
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
