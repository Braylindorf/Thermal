import AppKit
import SwiftUI
import FanControlCore

struct FansSection: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Fans")
            if let error = model.fanReadError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(Theme.cardPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .card()
            } else if model.fans.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading fans…").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 60)
                .card()
            } else {
                ForEach(model.fans) { fan in
                    FanCard(model: model, fan: fan)
                }
            }
        }
    }
}

struct FanCard: View {
    let model: AppModel
    let fan: FanReading
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mode: FanMode { model.mode(for: fan.index) }
    private var applied: Int? { model.appliedRPM(for: fan.index) }
    private var isResting: Bool { fan.currentRPM < 100 && !mode.isCustom }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SpinningFan(rpm: fan.currentRPM, maxRPM: fan.maxRPM, animate: model.isPanelOpen, highlighted: mode.isCustom)
                Text(fan.name).font(.callout.weight(.semibold))
                Spacer(minLength: 8)
                // Hidden during the thermal failsafe (the notice above explains, and a greyed-out
                // control reads poorly), except on a fan still held at full speed, which the
                // user must be able to hand back to Auto.
                if model.controlAvailable && (!model.failsafeActive || mode.isCustom) {
                    modePicker
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(Format.rpm(fan.currentRPM))
                    .font(.system(.title2, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText(value: fan.currentRPM))
                    // Roll the digits for real changes (ramping), not for every bit of jitter.
                    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: Int(fan.currentRPM / 100))
                Text("rpm").font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                statusText
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(fan.name) speed")
            .accessibilityValue("\(Format.rpm(fan.currentRPM)) rpm, \(statusSpoken)")

            if mode.isCustom && model.controlAvailable && fan.hasValidRange {
                SpeedControl(model: model, fan: fan)
            } else {
                RangeBar(fan: fan)
            }

            if model.controlAvailable && !fan.hasValidRange {
                Text("This fan's rated range couldn't be read, so manual control is off for it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(Theme.cardPadding)
        .card()
    }

    private var modePicker: some View {
        Picker("\(fan.name) mode", selection: Binding(
            get: { mode.isCustom },
            set: { custom in
                if custom { model.beginCustom(for: fan.index) } else { model.setMode(.auto, for: fan.index) }
            }
        )) {
            Text("Auto").tag(false)
            Text("Custom").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .disabled(!mode.isCustom && !model.canUseCustom(fan))
        .help(customHelp)
        .accessibilityHint(customHelp)
    }

    private var customHelp: String {
        if model.failsafeActive { return "Custom returns once your Mac cools below \(model.resumeTemperatureText)." }
        if !fan.hasValidRange { return "This fan's rated range couldn't be read." }
        return "Auto lets macOS decide. Custom holds the speed you choose."
    }

    @ViewBuilder private var statusText: some View {
        Group {
            if mode.isCustom {
                if let applied {
                    Label("Holding \(Format.rpm(applied))", systemImage: "lock.fill")
                        .labelStyle(TightLabel())
                } else {
                    Text("Applying…")
                }
            } else if isResting {
                Text("Resting")
            } else {
                Text("Auto")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    private var statusSpoken: String {
        if mode.isCustom {
            return applied.map { "held at \(Format.rpm($0)) rpm" } ?? "applying custom speed"
        }
        return isResting ? "resting, macOS has stopped it while cool" : "automatic"
    }
}

/// Where the measured speed sits in the fan's rated range.
struct RangeBar: View {
    let fan: FanReading
    @Environment(\.colorSchemeContrast) private var contrast

    private var fraction: Double {
        guard fan.hasValidRange else { return 0 }
        return min(1, max(0, (fan.currentRPM - fan.minRPM) / (fan.maxRPM - fan.minRPM)))
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(contrast == .increased ? 0.2 : 0.1))
                    Capsule()
                        .fill(Color.secondary)
                        .frame(width: max(6, proxy.size.width * fraction))
                        .opacity(fan.currentRPM < fan.minRPM - 50 ? 0 : 1)
                }
            }
            .frame(height: 6)
            HStack {
                Text("Min \(Format.rpm(fan.minRPM))")
                Spacer()
                Text("Max \(Format.rpm(fan.maxRPM))")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Rated range")
        .accessibilityValue(fan.hasValidRange
            ? "\(Format.rpm(fan.minRPM)) to \(Format.rpm(fan.maxRPM)) rpm, now at \(Int((fraction * 100).rounded())) percent"
            : "unknown")
    }
}

/// The Custom speed slider: bounded to exactly the rated range, throttled while dragging,
/// final value always sent on release.
struct SpeedControl: View {
    let model: AppModel
    let fan: FanReading

    private var requested: Double {
        Double(model.mode(for: fan.index).customRPM ?? Int(fan.minRPM))
    }

    var body: some View {
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { min(max(requested, fan.minRPM), fan.maxRPM) },
                    set: { model.setCustomSpeed($0, for: fan.index, isFinal: false) }
                ),
                in: fan.minRPM...fan.maxRPM,
                onEditingChanged: { editing in
                    if !editing { model.setCustomSpeed(requested, for: fan.index, isFinal: true) }
                }
            )
            .controlSize(.small)
            // While too warm, only full speed is accepted, so there is nothing to drag to.
            .disabled(model.failsafeActive)
            .help(model.failsafeActive ? "Lower speeds return once your Mac cools below \(model.resumeTemperatureText)." : "")
            .accessibilityLabel("\(fan.name) custom speed")
            .accessibilityValue("\(Format.rpm(requested)) rpm")
            .accessibilityAdjustableAction { direction in
                let step = 100.0
                let next = direction == .increment ? requested + step : requested - step
                model.setCustomSpeed(next, for: fan.index, isFinal: true)
            }

            HStack(alignment: .firstTextBaseline) {
                Text(Format.rpm(fan.minRPM))
                Spacer()
                Text("Target \(Format.rpm(requested)) rpm")
                    .foregroundStyle(.primary)
                    .fontWeight(.medium)
                Spacer()
                Text(Format.rpm(fan.maxRPM))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .accessibilityHidden(true)
        }
    }
}

/// A fan glyph that turns with the measured speed while the panel is open.
/// Still under Reduce Motion, when the fan is resting, or when the panel is closed.
/// The rotation is a Core Animation animation, so the window server does the per-frame
/// work and the app itself stays idle while it spins.
struct SpinningFan: View {
    let rpm: Double
    let maxRPM: Double
    let animate: Bool
    let highlighted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let moving = animate && !reduceMotion && rpm >= 100
        // A readable turn rate, proportional to speed (revolutions per second).
        let rate = moving ? 0.2 + 1.1 * min(1, rpm / max(maxRPM, 1)) : 0
        SpinnerLayerView(revolutionsPerSecond: (rate * 20).rounded() / 20, highlighted: highlighted)
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
    }
}

struct SpinnerLayerView: NSViewRepresentable {
    let revolutionsPerSecond: Double
    let highlighted: Bool

    func makeNSView(context: Context) -> SpinnerNSView { SpinnerNSView() }

    func updateNSView(_ view: SpinnerNSView, context: Context) {
        view.highlighted = highlighted
        view.setRate(revolutionsPerSecond)
    }

    final class SpinnerNSView: NSView {
        private let glyph = CALayer()
        private var rate: Double = 0
        var highlighted = false {
            didSet { if highlighted != oldValue { updateImage() } }
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(glyph)
            glyph.contentsGravity = .resizeAspect
            glyph.speed = 0
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi // clockwise
            spin.duration = 1 // one turn per second at speed 1
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            glyph.add(spin, forKey: "spin")
            updateImage()
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glyph.bounds = bounds
            glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
            glyph.contentsScale = window?.backingScaleFactor ?? 2
            CATransaction.commit()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateImage()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateImage()
            needsLayout = true
        }

        /// Changes speed without the glyph jumping: re-anchor the layer's local time.
        func setRate(_ newRate: Double) {
            guard newRate != rate else { return }
            rate = newRate
            let now = CACurrentMediaTime()
            let local = glyph.convertTime(now, from: nil)
            glyph.speed = Float(newRate)
            glyph.timeOffset = local
            glyph.beginTime = now
        }

        private func updateImage() {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            guard let symbol = NSImage(systemSymbolName: "fan", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return }
            let color: NSColor = highlighted ? .controlAccentColor : .secondaryLabelColor
            var image: CGImage?
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let size = NSSize(width: 20, height: 20)
                let tinted = NSImage(size: size, flipped: false) { rect in
                    let s = symbol.size
                    let origin = NSPoint(x: (rect.width - s.width) / 2, y: (rect.height - s.height) / 2)
                    symbol.draw(in: NSRect(origin: origin, size: s))
                    color.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                var proposed = NSRect(origin: .zero, size: size)
                let scale = window?.backingScaleFactor ?? 2
                let rep = tinted.bestRepresentation(for: proposed, context: nil, hints: [.ctm: AffineTransform(scale: scale)])
                image = rep?.cgImage(forProposedRect: &proposed, context: nil, hints: [.ctm: AffineTransform(scale: scale)])
                    ?? tinted.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
            }
            glyph.contents = image
        }
    }
}

struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}
