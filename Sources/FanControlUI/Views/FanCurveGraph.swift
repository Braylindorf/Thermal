import SwiftUI
import FanControlCore

/// Coordinate conversion and hit-testing for `FanCurveGraph`, kept pure so it can be unit-tested.
struct CurveGraphGeometry: Equatable {
    let plotRect: CGRect
    let minTempC: Double = SensorCurve.minAllowedTempC
    let maxTempC: Double = SensorCurve.maxAllowedTempC

    func x(forTempC celsius: Double) -> CGFloat {
        let span = max(1, maxTempC - minTempC)
        let t = min(1, max(0, (celsius - minTempC) / span))
        return plotRect.minX + CGFloat(t) * plotRect.width
    }

    func y(forFraction fraction: Double) -> CGFloat {
        let clamped = min(1, max(0, fraction))
        return plotRect.maxY - CGFloat(clamped) * plotRect.height
    }

    func point(for curvePoint: CurvePoint) -> CGPoint {
        CGPoint(x: x(forTempC: curvePoint.tempC), y: y(forFraction: curvePoint.speedFraction))
    }

    func tempC(forX x: CGFloat) -> Double {
        guard plotRect.width > 0 else { return minTempC }
        let t = min(1, max(0, Double((x - plotRect.minX) / plotRect.width)))
        return (minTempC + t * (maxTempC - minTempC)).rounded()
    }

    func fraction(forY y: CGFloat) -> Double {
        guard plotRect.height > 0 else { return 0 }
        let f = min(1, max(0, Double((plotRect.maxY - y) / plotRect.height)))
        return (f * 100).rounded() / 100
    }

    func nearestPointIndex(to location: CGPoint, in points: [CurvePoint], hitRadius: CGFloat = 20) -> Int? {
        var bestIndex: Int?
        var bestDistance = hitRadius
        for (index, pt) in points.enumerated() {
            let pos = point(for: pt)
            let dist = hypot(pos.x - location.x, pos.y - location.y)
            if dist <= bestDistance {
                bestDistance = dist
                bestIndex = index
            }
        }
        return bestIndex
    }
}

/// Interactive minimalist temperature-to-RPM fan curve graph.
///
/// - Drag any node in 2D to adjust its temperature and speed simultaneously.
/// - Double-click empty plot space to add a node (up to 5); double-click or right-click a node
///   to remove it (down to 2).
/// - Displays the live operating point directly on the curve so the user can see what speed the
///   curve is targeting at the current sensor temperature.
struct FanCurveGraph: View {
    let model: AppModel
    let fan: FanReading
    let curve: SensorCurve
    let currentReading: TemperatureReading?
    @Binding var activePointIndex: Int?

    @State private var hoveredPointIndex: Int?
    @State private var dragStartLocation: CGPoint?
    @State private var dragMoved = false
    @State private var lastTap: (time: TimeInterval, location: CGPoint)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let plotHeight: CGFloat = 100
    private static let plotPadding = EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)

    private var unit: TemperatureUnit { model.settings.unit }
    private var lowestRPM: Double { fan.ratedLowerRPM.map(Double.init) ?? fan.minRPM }
    private var highestRPM: Double { fan.ratedUpperRPM.map(Double.init) ?? fan.maxRPM }

    private func liveColor(for celsius: Double) -> Color {
        let heat = HeatLevel(celsius: celsius)
        return heat == .normal ? Color.accentColor : heat.color
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            GeometryReader { proxy in
                let plotRect = CGRect(
                    x: Self.plotPadding.leading,
                    y: Self.plotPadding.top,
                    width: max(1, proxy.size.width - Self.plotPadding.leading - Self.plotPadding.trailing),
                    height: max(1, proxy.size.height - Self.plotPadding.top - Self.plotPadding.bottom)
                )
                let geom = CurveGraphGeometry(plotRect: plotRect)

                ZStack {
                    graphCanvas(geom: geom)
                    cornerRPMBadges(geom: geom)
                    controlHandles(geom: geom)
                    if let activeIdx = activePointIndex, curve.points.indices.contains(activeIdx) {
                        floatingCallout(for: curve.points[activeIdx], geom: geom, containerWidth: proxy.size.width)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .gesture(graphGesture(geom: geom))
                .onContinuousHover { phase in
                    guard activePointIndex == nil else { return }
                    switch phase {
                    case .active(let location):
                        hoveredPointIndex = geom.nearestPointIndex(to: location, in: curve.points, hitRadius: 18)
                    case .ended:
                        hoveredPointIndex = nil
                    }
                }
            }
            .frame(height: Self.plotHeight)
            .card(radius: 12)
            .opacity(model.failsafeActive ? 0.55 : 1)
            .allowsHitTesting(!model.failsafeActive)

            HStack {
                Text(Format.temperature(SensorCurve.minAllowedTempC, unit: unit))
                Spacer()
                Text(Format.temperature((SensorCurve.minAllowedTempC + SensorCurve.maxAllowedTempC) / 2, unit: unit))
                Spacer()
                Text(Format.temperature(SensorCurve.maxAllowedTempC, unit: unit))
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.supporting)
            .monospacedDigit()
            .padding(.horizontal, 4)
            .accessibilityHidden(true)
        }
    }

    // MARK: - Canvas

    private func graphCanvas(geom: CurveGraphGeometry) -> some View {
        let gridOpacity: Double = contrast == .increased ? 0.22 : (colorScheme == .dark ? 0.11 : 0.08)
        let accent = Color.accentColor
        let liveTemp = currentReading?.celsius
        let liveFraction = liveTemp.map { curve.speedFraction(forCelsius: $0) }
        let liveTint = liveTemp.map { liveColor(for: $0) }

        return Canvas { context, _ in
            let rect = geom.plotRect

            // Subtle horizontal gridlines (min, mid, max).
            for frac in [0.0, 0.5, 1.0] {
                let y = geom.y(forFraction: frac)
                var line = Path()
                line.move(to: CGPoint(x: rect.minX, y: y))
                line.addLine(to: CGPoint(x: rect.maxX, y: y))
                context.stroke(line, with: .color(.primary.opacity(gridOpacity)), lineWidth: 0.75)
            }

            // Subtle interior vertical gridlines (25%, 50%, 75% of temperature span).
            for frac in [0.25, 0.5, 0.75] {
                let x = rect.minX + CGFloat(frac) * rect.width
                var line = Path()
                line.move(to: CGPoint(x: x, y: rect.minY))
                line.addLine(to: CGPoint(x: x, y: rect.maxY))
                context.stroke(line, with: .color(.primary.opacity(gridOpacity * 0.85)), lineWidth: 0.75)
            }

            let pts = curve.points.map { geom.point(for: $0) }
            guard let first = pts.first, let last = pts.last else { return }

            // Soft area fill beneath the full curve (including flat plateaus).
            var fillPath = Path()
            fillPath.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            fillPath.addLine(to: CGPoint(x: rect.minX, y: first.y))
            for pt in pts {
                fillPath.addLine(to: pt)
            }
            fillPath.addLine(to: CGPoint(x: rect.maxX, y: last.y))
            fillPath.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            fillPath.closeSubpath()

            context.fill(
                fillPath,
                with: .linearGradient(
                    Gradient(colors: [
                        accent.opacity(colorScheme == .dark ? 0.26 : 0.22),
                        accent.opacity(0.02),
                    ]),
                    startPoint: CGPoint(x: rect.midX, y: rect.minY),
                    endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                )
            )

            // Flat lead-in and lead-out tails in softer accent tone.
            var tails = Path()
            if first.x > rect.minX {
                tails.move(to: CGPoint(x: rect.minX, y: first.y))
                tails.addLine(to: first)
            }
            if last.x < rect.maxX {
                tails.move(to: last)
                tails.addLine(to: CGPoint(x: rect.maxX, y: last.y))
            }
            context.stroke(
                tails,
                with: .color(accent.opacity(0.45)),
                style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round)
            )

            // Active piecewise-linear ramp stroke.
            var ramp = Path()
            ramp.move(to: first)
            for pt in pts.dropFirst() {
                ramp.addLine(to: pt)
            }
            context.stroke(
                ramp,
                with: .color(accent),
                style: StrokeStyle(lineWidth: 2.25, lineCap: .round, lineJoin: .round)
            )

            // Live operating point: subtle dashed vertical hairline + glowing dot on the curve.
            if let liveTemp, let liveFraction, let liveTint {
                let lx = geom.x(forTempC: liveTemp)
                let ly = geom.y(forFraction: liveFraction)

                var guide = Path()
                guide.move(to: CGPoint(x: lx, y: rect.maxY))
                guide.addLine(to: CGPoint(x: lx, y: ly))
                context.stroke(
                    guide,
                    with: .color(liveTint.opacity(0.38)),
                    style: StrokeStyle(lineWidth: 1, dash: [2.5, 2.5])
                )

                let haloRect = CGRect(x: lx - 6.5, y: ly - 6.5, width: 13, height: 13)
                context.fill(Path(ellipseIn: haloRect), with: .color(liveTint.opacity(0.26)))

                let dotRect = CGRect(x: lx - 3, y: ly - 3, width: 6, height: 6)
                context.fill(Path(ellipseIn: dotRect), with: .color(liveTint))
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Quiet Y-axis labels

    private func cornerRPMBadges(geom: CurveGraphGeometry) -> some View {
        let topAnchor = CGPoint(x: geom.plotRect.minX + 16, y: geom.plotRect.minY + 7)
        let bottomAnchor = CGPoint(x: geom.plotRect.minX + 16, y: geom.plotRect.maxY - 7)
        let hideTop = curve.points.contains { hypot(geom.point(for: $0).x - topAnchor.x, geom.point(for: $0).y - topAnchor.y) < 30 }
        let hideBottom = curve.points.contains { hypot(geom.point(for: $0).x - bottomAnchor.x, geom.point(for: $0).y - bottomAnchor.y) < 30 }

        return VStack(alignment: .leading) {
            Text(Format.rpmCompact(highestRPM))
                .opacity(hideTop ? 0 : 0.78)
            Spacer(minLength: 0)
            Text(Format.rpmCompact(lowestRPM))
                .opacity(hideBottom ? 0 : 0.78)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.leading, Self.plotPadding.leading + 3)
        .padding(.top, Self.plotPadding.top + 2)
        .padding(.bottom, Self.plotPadding.bottom + 2)
        .font(.system(size: 9.5, weight: .medium))
        .foregroundStyle(.supporting)
        .monospacedDigit()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Draggable handles

    private func controlHandles(geom: CurveGraphGeometry) -> some View {
        ForEach(Array(curve.points.enumerated()), id: \.offset) { index, pt in
            let pos = geom.point(for: pt)
            let isActive = activePointIndex == index
            let isHovered = hoveredPointIndex == index
            let diameter: CGFloat = isActive ? 13 : (isHovered ? 11.5 : 9.5)
            let rpm = curve.rpm(forFraction: pt.speedFraction, fan: fan)

            ZStack {
                if isActive || isHovered {
                    Circle()
                        .fill(Color.accentColor.opacity(isActive ? 0.28 : 0.18))
                        .frame(width: diameter + 9, height: diameter + 9)
                }
                Circle()
                    .fill(Color.white)
                    .overlay {
                        Circle()
                            .strokeBorder(Color.accentColor, lineWidth: isActive ? 2.5 : 2)
                    }
                    .frame(width: diameter, height: diameter)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.18), radius: 2, y: 1)
            }
            .frame(width: 24, height: 24)
            .contentShape(Circle())
            .position(pos)
            .animation(reduceMotion ? nil : .spring(duration: 0.18, bounce: 0.15), value: isActive)
            .animation(reduceMotion ? nil : .spring(duration: 0.18, bounce: 0.15), value: isHovered)
            .contextMenu {
                if curve.points.count > SensorCurve.minPoints {
                    Button("Remove Point", role: .destructive) {
                        model.editSensorCurve(for: fan.index, isFinal: true) {
                            _ = $0.removePoint(at: index)
                        }
                    }
                }
                Button("Reset Curve") {
                    model.editSensorCurve(for: fan.index, isFinal: true) {
                        $0 = SensorCurve.recommended(sensor: $0.sensor)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(fan.name) curve point \(index + 1) of \(curve.points.count)")
            .accessibilityValue(
                "\(Format.temperatureSpoken(pt.tempC, unit: unit)), \(rpm.map { "\(Format.rpm($0)) rpm" } ?? "\(Int((pt.speedFraction * 100).rounded())) percent")"
            )
            .accessibilityAdjustableAction { direction in
                let delta: Double = direction == .increment ? 1 : -1
                model.editSensorCurve(for: fan.index, isFinal: true) {
                    guard $0.points.indices.contains(index) else { return }
                    let current = $0.points[index]
                    $0.movePoint(at: index, tempC: current.tempC + delta, speedFraction: current.speedFraction)
                }
            }
        }
    }

    // MARK: - Live drag callout

    private func floatingCallout(for pt: CurvePoint, geom: CurveGraphGeometry, containerWidth: CGFloat) -> some View {
        let pos = geom.point(for: pt)
        let rpmText = curve.rpm(forFraction: pt.speedFraction, fan: fan).map { "\(Format.rpm($0)) rpm" }
            ?? "\(Int((pt.speedFraction * 100).rounded()))%"
        let label = "\(Format.temperature(pt.tempC, unit: unit)) · \(rpmText)"

        let nearTop = pos.y < 34
        let calloutY = nearTop ? min(geom.plotRect.maxY - 6, pos.y + 22) : max(12, pos.y - 22)
        let calloutX = min(max(pos.x, 54), max(54, containerWidth - 54))

        return Text(label)
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(colorScheme == .dark ? Color.white : Color.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background {
                Capsule()
                    .fill(colorScheme == .dark ? Color.black.opacity(0.68) : Color.white.opacity(0.9))
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 0.75)
                    }
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
            }
            .position(x: calloutX, y: calloutY)
    }

    // MARK: - Gesture handling

    private func graphGesture(geom: CurveGraphGeometry) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if dragStartLocation == nil {
                    dragStartLocation = value.startLocation
                    dragMoved = false
                    activePointIndex = geom.nearestPointIndex(to: value.startLocation, in: curve.points, hitRadius: 20)
                }

                guard let idx = activePointIndex, let start = dragStartLocation else { return }
                let distance = hypot(value.location.x - start.x, value.location.y - start.y)
                if distance > 3 {
                    dragMoved = true
                }
                if dragMoved {
                    let tempC = geom.tempC(forX: value.location.x)
                    let fraction = geom.fraction(forY: value.location.y)
                    model.editSensorCurve(for: fan.index, isFinal: false) {
                        $0.movePoint(at: idx, tempC: tempC, speedFraction: fraction)
                    }
                }
            }
            .onEnded { value in
                let idx = activePointIndex
                let moved = dragMoved
                activePointIndex = nil
                dragStartLocation = nil
                dragMoved = false

                if moved, idx != nil {
                    model.editSensorCurve(for: fan.index, isFinal: true)
                    lastTap = nil
                    return
                }

                let now = ProcessInfo.processInfo.systemUptime
                if let prev = lastTap,
                   now - prev.time < 0.35,
                   hypot(value.location.x - prev.location.x, value.location.y - prev.location.y) < 16 {
                    lastTap = nil
                    if let idx {
                        if curve.points.count > SensorCurve.minPoints {
                            model.editSensorCurve(for: fan.index, isFinal: true) {
                                _ = $0.removePoint(at: idx)
                            }
                        }
                    } else if curve.points.count < SensorCurve.maxPoints {
                        let tempC = geom.tempC(forX: value.location.x)
                        let fraction = geom.fraction(forY: value.location.y)
                        model.editSensorCurve(for: fan.index, isFinal: true) {
                            _ = $0.addPoint(tempC: tempC, speedFraction: fraction)
                        }
                    }
                } else {
                    lastTap = (now, value.location)
                }
            }
    }
}
