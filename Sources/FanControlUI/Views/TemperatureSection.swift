import SwiftUI
import FanControlCore

struct TemperatureSection: View {
    @Bindable var model: AppModel
    @State private var expanded = false
    /// Stays true briefly while the glass panel glides shut so the sensor list fades cleanly
    /// behind the shrinking bottom edge instead of vanishing before the resize finishes.
    @State private var keepingListMounted = false
    /// Drives only the sensor list's fade so expanding fades in cleanly and collapsing fades out
    /// slightly ahead of the bottom edge without ever animating layout positions.
    @State private var listOpacity: Double = 0
    /// Cached across collapse/expand so reopening opens directly to the measured height.
    @State private var measuredListHeight: CGFloat?
    @State private var transitionTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var unit: TemperatureUnit { model.settings.unit }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Temperatures")

            if model.temperatures.isEmpty {
                Text("No temperature sensors could be read.")
                    .font(.callout)
                    .foregroundStyle(.supporting)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            } else {
                HStack(spacing: 8) {
                    ForEach(model.headlineTemperatures) { item in
                        HeadlineTile(item: item, unit: unit)
                    }
                }

                VStack(alignment: .leading, spacing: 0) {
                    Button(action: toggleExpanded) {
                        HStack(spacing: 6) {
                            // Scoped `.animation(_:body:)` animates ONLY the rotation, never the
                            // chevron's layout position when the surrounding VStack changes height.
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .animation(reduceMotion ? nil : .easeInOut(duration: GlassPanel.resizeDuration)) { view in
                                    view.rotationEffect(.degrees(expanded ? 90 : 0))
                                }
                            Text(expanded ? "Hide sensors" : "All sensors")
                            Text("\(model.visibleTemperatures.count)")
                                .foregroundStyle(.supporting)
                                .monospacedDigit()
                            Spacer()
                        }
                        .font(.caption.weight(.medium))
                        .frame(minHeight: 22)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.primary)
                    .accessibilityLabel(expanded ? "Hide all sensors" : "Show all sensors")
                    .accessibilityValue("\(model.visibleTemperatures.count) sensors")

                    if keepingListMounted {
                        SensorList(model: model, measuredContentHeight: $measuredListHeight)
                            .padding(.top, 8)
                            // Keep the list at its natural height while collapsing so the 0-height
                            // frame never crushes the ScrollView/checkbox or shifts its position.
                            .fixedSize(horizontal: false, vertical: true)
                            .animation(reduceMotion ? nil : .easeInOut(duration: expanded ? 0.18 : 0.15)) { view in
                                view.opacity(listOpacity)
                            }
                            .allowsHitTesting(expanded)
                            .frame(height: expanded ? nil : 0, alignment: .top)
                    }
                }
            }
        }
        .onChange(of: model.visibleTemperatures.count) { _, _ in
            if !keepingListMounted { measuredListHeight = nil }
        }
        .onDisappear {
            transitionTask?.cancel()
            transitionTask = nil
            if !expanded {
                keepingListMounted = false
                listOpacity = 0
            }
        }
    }

    private func toggleExpanded() {
        transitionTask?.cancel()
        transitionTask = nil
        if expanded {
            expanded = false
            listOpacity = 0
            if reduceMotion {
                keepingListMounted = false
            } else {
                let unmountDelayMs = Int((GlassPanel.resizeDuration * 1000).rounded()) + 30
                transitionTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(unmountDelayMs))
                    guard !Task.isCancelled, !expanded else { return }
                    keepingListMounted = false
                    transitionTask = nil
                }
            }
        } else {
            let wasMounted = keepingListMounted
            keepingListMounted = true
            expanded = true
            if reduceMotion || wasMounted {
                listOpacity = 1
            } else {
                listOpacity = 0
                transitionTask = Task { @MainActor in
                    await Task.yield()
                    guard !Task.isCancelled, expanded else { return }
                    listOpacity = 1
                    transitionTask = nil
                }
            }
        }
    }
}

struct HeadlineTile: View {
    let item: HeadlineTemperature
    let unit: TemperatureUnit

    var body: some View {
        let heat = HeatLevel(celsius: item.celsius)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Text(item.group.displayName)
                if let symbol = heat.symbol {
                    Image(systemName: symbol).imageScale(.small).foregroundStyle(heat.color)
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.supporting)
            .lineLimit(1)
            Text(Format.temperature(item.celsius, unit: unit))
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(heat.color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.group.displayName)
        .accessibilityValue([Format.temperatureSpoken(item.celsius, unit: unit), heat.spoken].compactMap { $0 }.joined(separator: ", "))
    }
}

struct SensorList: View {
    @Bindable var model: AppModel
    @Binding var measuredContentHeight: CGFloat?

    private static let maxScrollHeight: CGFloat = 220

    /// Deterministic initial height before the first layout pass completes so the panel opens
    /// directly to its target height without a second resize step.
    private var scrollHeight: CGFloat {
        if let measuredContentHeight, measuredContentHeight > 0 {
            return min(measuredContentHeight, Self.maxScrollHeight)
        }
        let groups = model.groupedTemperatures
        let rowCount = groups.reduce(0) { $0 + $1.readings.count }
        let estimated = 20 + CGFloat(max(0, groups.count - 1)) * 10 + CGFloat(groups.count) * 14 + CGFloat(rowCount) * 18
        return min(max(estimated, 44), Self.maxScrollHeight)
    }

    var body: some View {
        let unit = model.settings.unit
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.groupedTemperatures, id: \.group) { section in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(section.group.displayName.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.supporting)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(section.readings) { reading in
                                HStack {
                                    Text(reading.name)
                                        .foregroundStyle(reading.isWellKnown ? AnyShapeStyle(.primary) : AnyShapeStyle(.supporting))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(Format.temperature(reading.celsius, unit: unit))
                                        .monospacedDigit()
                                        .foregroundStyle(HeatLevel(celsius: reading.celsius).color)
                                }
                                .font(.caption)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(reading.name)
                                .accessibilityValue(Format.temperatureSpoken(reading.celsius, unit: unit))
                            }
                        }
                    }
                }
                .padding(10)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: SensorListHeightKey.self, value: proxy.size.height)
                    }
                }
            }
            .frame(height: scrollHeight)
            .onPreferenceChange(SensorListHeightKey.self) { height in
                if height > 0 { measuredContentHeight = height }
            }

            if model.hiddenSensorCount > 0 {
                Divider()
                Toggle(isOn: $model.settings.showAllSensors) {
                    Text("Show unnamed sensors (\(model.hiddenSensorCount))").font(.caption)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .card()
    }
}

private struct SensorListHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
