import AppKit
import SwiftUI
import FanControlCore

struct FansSection: View {
    let model: AppModel

    var body: some View {
        if let error = model.fanReadError {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Fans")
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.supporting)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(Theme.modulePadding)
            .controlCenterGlass(cornerRadius: Theme.moduleRadius)
            .detailsStage(0)
        } else if model.fans.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Fans")
                if model.hasLoadedFans {
                    Text("This Mac has no fans.")
                        .font(.callout)
                        .foregroundStyle(.supporting)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading fans…").font(.callout).foregroundStyle(.supporting)
                    }
                    .frame(maxWidth: .infinity, minHeight: 54)
                }
            }
            .padding(Theme.modulePadding)
            .controlCenterGlass(cornerRadius: Theme.moduleRadius)
            .detailsStage(0)
        } else {
            VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
                if model.fans.count > 1 && model.controlAvailable {
                    LinkFansPill(model: model)
                        .detailsStage(0)
                }
                let stageOffset = (model.fans.count > 1 && model.controlAvailable) ? 1 : 0
                ForEach(Array(model.fans.enumerated()), id: \.element.id) { idx, fan in
                    FanCard(model: model, fan: fan)
                        .detailsStage(idx + stageOffset)
                }
            }
        }
    }
}

/// Compact toggle pill shown when a Mac has 2+ fans, linking speed sliders and sensor curves.
private struct LinkFansPill: View {
    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let linked = model.settings.linkFans
        Button {
            withAnimation(reduceMotion ? nil : Motion.control) {
                model.settings.linkFans.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: linked ? "link" : "link")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(linked ? Color.white : Color.secondary)
                Text(linked ? "Fans linked" : "Link all fans")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(linked ? Color.white : Color.primary)
                Spacer(minLength: 4)
                Text(linked ? "Synced" : "Independent")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(linked ? Color.white.opacity(0.85) : Color.secondary)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 32)
            .contentShape(Capsule())
        }
        .buttonStyle(LinkFansButtonStyle(linked: linked))
        .accessibilityLabel(linked ? "Unlink fans" : "Link all fans")
        .accessibilityHint("When linked, changing one fan's mode, speed, or curve adjusts every fan together.")
    }
}

private struct LinkFansButtonStyle: ButtonStyle {
    let linked: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let base = configuration.label
            .controlCenterCapsuleGlass(tint: linked ? Color.accentColor : nil, interactive: true)
        if #available(macOS 26.0, *) {
            base
        } else {
            base
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
                .animation(reduceMotion ? nil : Motion.control, value: configuration.isPressed)
        }
    }
}

/// One fan in its own floating Control Center-style Liquid Glass module (mirroring Display and
/// Sound): name and mode, measured speed, and either the range bar or the speed slider.
struct FanCard: View {
    let model: AppModel
    let fan: FanReading
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mode: FanMode { model.mode(for: fan.index) }
    private var applied: Int? { model.appliedRPM(for: fan.index) }
    /// A change for this fan hasn't been answered by the helper yet, so neither "Holding" the
    /// old speed nor "Auto" would be true.
    private var isApplying: Bool { model.isApplying(fan.index) }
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
                    .contentTransition(.numericText(value: fan.currentRPM))
                    .animation(reduceMotion ? nil : Motion.readout, value: fan.currentRPM)
                Text("rpm").font(.callout).foregroundStyle(.supporting)
                Spacer(minLength: 8)
                statusText
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(fan.name) speed")
            .accessibilityValue("\(Format.rpm(fan.currentRPM)) rpm, \(statusSpoken)")

            ZStack {
                if case .sensorBased(let curve) = mode, model.controlAvailable, fan.hasValidRange {
                    CurveControl(model: model, fan: fan, curve: curve)
                        .transition(.opacity)
                } else if mode.isFixed && model.controlAvailable && fan.hasValidRange {
                    SpeedControl(model: model, fan: fan)
                        .transition(.opacity)
                } else {
                    RangeBar(fan: fan)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : Motion.control, value: modeKind)

            if model.controlAvailable && !fan.hasValidRange {
                Text("This fan's rated range couldn't be read, so manual control is off for it.")
                    .font(.caption).foregroundStyle(.supporting)
            }
        }
        .padding(Theme.modulePadding)
        .controlCenterGlass(cornerRadius: Theme.moduleRadius)
    }

    private enum ModeKind: Hashable { case auto, fixed, curve }

    private var modeKind: ModeKind {
        switch mode {
        case .auto: return .auto
        case .custom: return .fixed
        case .sensorBased: return .curve
        }
    }

    private var modePicker: some View {
        Picker("\(fan.name) mode", selection: Binding(
            get: { modeKind },
            set: { kind in
                switch kind {
                case .auto: model.setMode(.auto, for: fan.index)
                case .fixed: model.beginCustom(for: fan.index)
                case .curve: model.beginSensorCurve(for: fan.index)
                }
            }
        )) {
            Text("Auto").tag(ModeKind.auto)
            Text("Fixed").tag(ModeKind.fixed)
            Text("Curve").tag(ModeKind.curve)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .disabled(!mode.isCustom && !model.canUseCustom(fan))
        .accessibilityLabel("\(fan.name) mode")
        .accessibilityHint(customHelp)
    }

    private var customHelp: String {
        if model.failsafeActive { return "Manual modes return once your Mac cools below \(model.resumeTemperatureText)." }
        if !fan.hasValidRange { return "This fan's rated range couldn't be read." }
        return "Auto lets macOS decide. Fixed holds one speed. Curve scales speed with a temperature sensor."
    }

    @ViewBuilder private var statusText: some View {
        Group {
            if isApplying {
                Text("Applying…")
            } else if case .sensorBased(let curve) = mode {
                if let applied {
                    Label("Curve · \(Format.rpm(applied))", systemImage: "chart.line.uptrend.xyaxis")
                        .labelStyle(TightLabel())
                } else {
                    Text("\(curve.sensor.displayName) curve")
                }
            } else if mode.isFixed {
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
        .foregroundStyle(.supporting)
        .monospacedDigit()
        .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
        .animation(reduceMotion ? nil : Motion.control, value: statusSpoken)
    }

    private var statusSpoken: String {
        if isApplying { return mode.isCustom ? "applying custom speed" : "returning to automatic" }
        if case .sensorBased(let curve) = mode {
            return applied.map { "\(curve.sensor.displayName) curve, targeting \(Format.rpm($0)) rpm" }
                ?? "\(curve.sensor.displayName) curve"
        }
        if mode.isFixed {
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
                    Capsule().fill(Color.primary.opacity(contrast == .increased ? 0.28 : 0.16))
                    Capsule()
                        .fill(Color.primary.opacity(0.88))
                        .frame(width: max(6, proxy.size.width * fraction))
                        .opacity(fan.currentRPM < fan.minRPM - 50 ? 0 : 1)
                }
            }
            .frame(height: 6)
            .frame(height: Theme.speedBandHeight)
            HStack {
                Text("Min \(Format.rpm(fan.minRPM))")
                Spacer()
                Text("Max \(Format.rpm(fan.maxRPM))")
            }
            .font(.caption)
            .foregroundStyle(.supporting)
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
            .frame(height: Theme.speedBandHeight)
            // While too warm, only full speed is accepted, so there is nothing to drag to.
            .disabled(model.failsafeActive)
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
            .font(.caption)
            .foregroundStyle(.supporting)
            .monospacedDigit()
            .accessibilityHidden(true)
        }
    }
}

/// Sensor-based curve control: pick a temperature source and ramp start/full thresholds.
struct CurveControl: View {
    let model: AppModel
    let fan: FanReading
    let curve: SensorCurve

    private var unit: TemperatureUnit { model.settings.unit }

    private var currentReading: TemperatureReading? {
        model.temperature(for: curve.sensor)
    }

    private var namedSensors: [TemperatureReading] {
        model.temperatures.filter(\.isWellKnown)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("Sensor", selection: Binding(
                    get: { curve.sensor },
                    set: { newSensor in
                        var updated = curve
                        updated.sensor = newSensor
                        model.setSensorCurve(updated, for: fan.index, isFinal: true)
                    }
                )) {
                    ForEach(CurveSensor.defaultGroupChoices, id: \.self) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                    if !namedSensors.isEmpty {
                        Divider()
                        ForEach(namedSensors) { reading in
                            Text(reading.name).tag(CurveSensor.sensor(id: reading.id, name: reading.name))
                        }
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .disabled(model.failsafeActive)
                .accessibilityLabel("\(fan.name) curve sensor")

                Spacer(minLength: 6)

                if let reading = currentReading {
                    Text(Format.temperature(reading.celsius, unit: unit))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(HeatLevel(celsius: reading.celsius).color)
                } else {
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(.supporting)
                }
            }

            VStack(spacing: 4) {
                HStack {
                    Text("Start ramp")
                        .foregroundStyle(.supporting)
                    Spacer()
                    Text(Format.temperature(curve.minTempC, unit: unit))
                        .fontWeight(.medium)
                        .monospacedDigit()
                }
                .font(.caption)

                Slider(
                    value: Binding(
                        get: { curve.minTempC },
                        set: { value in
                            let rounded = value.rounded()
                            var updated = curve
                            updated.minTempC = rounded
                            if updated.maxTempC < rounded + SensorCurve.minimumSpanC {
                                updated.maxTempC = rounded + SensorCurve.minimumSpanC
                            }
                            model.setSensorCurve(updated, for: fan.index, isFinal: false)
                        }
                    ),
                    in: SensorCurve.minAllowedTempC...(SensorCurve.maxAllowedTempC - SensorCurve.minimumSpanC),
                    onEditingChanged: { editing in
                        if !editing { model.setSensorCurve(curve, for: fan.index, isFinal: true) }
                    }
                )
                .controlSize(.small)
                .disabled(model.failsafeActive)
                .accessibilityLabel("Start ramp temperature")
                .accessibilityValue(Format.temperatureSpoken(curve.minTempC, unit: unit))
            }

            VStack(spacing: 4) {
                HStack {
                    Text("Full speed")
                        .foregroundStyle(.supporting)
                    Spacer()
                    Text(Format.temperature(curve.maxTempC, unit: unit))
                        .fontWeight(.medium)
                        .monospacedDigit()
                }
                .font(.caption)

                Slider(
                    value: Binding(
                        get: { curve.maxTempC },
                        set: { value in
                            let rounded = value.rounded()
                            var updated = curve
                            updated.maxTempC = rounded
                            if updated.minTempC > rounded - SensorCurve.minimumSpanC {
                                updated.minTempC = rounded - SensorCurve.minimumSpanC
                            }
                            model.setSensorCurve(updated, for: fan.index, isFinal: false)
                        }
                    ),
                    in: (SensorCurve.minAllowedTempC + SensorCurve.minimumSpanC)...SensorCurve.maxAllowedTempC,
                    onEditingChanged: { editing in
                        if !editing { model.setSensorCurve(curve, for: fan.index, isFinal: true) }
                    }
                )
                .controlSize(.small)
                .disabled(model.failsafeActive)
                .accessibilityLabel("Full speed temperature")
                .accessibilityValue(Format.temperatureSpoken(curve.maxTempC, unit: unit))
            }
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
            let color: NSColor = highlighted ? .controlAccentColor : .labelColor.withAlphaComponent(0.88)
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
