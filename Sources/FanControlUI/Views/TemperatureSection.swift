import SwiftUI
import FanControlCore

struct TemperatureSection: View {
    @Bindable var model: AppModel
    @State private var expanded: Bool
    /// Stays true until the collapse animation finishes so `SensorList` remains visible right up
    /// to the closing bottom edge of the panel and is unmounted cleanly once collapsed.
    @State private var keepingListMounted: Bool
    /// Cached across collapse/expand so reopening opens straight to the measured height.
    @State private var measuredListHeight: CGFloat?
    /// Full height of the disclosure body (8 pt top gap + `SensorList`) so the container can
    /// animate `0 <-> disclosureHeight` while keeping `SensorList` pinned to its top edge.
    @State private var measuredDisclosureHeight: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) {
        self.model = model
        let expandSensors = model.isDemo && ProcessInfo.processInfo.environment["FANCONTROL_DEMO_EXPAND_SENSORS"] == "1"
        _expanded = State(initialValue: expandSensors)
        _keepingListMounted = State(initialValue: expandSensors)
    }

    private var unit: TemperatureUnit { model.settings.unit }

    private var disclosureHeight: CGFloat {
        if let measuredDisclosureHeight, measuredDisclosureHeight > 0 {
            return measuredDisclosureHeight
        }
        return estimatedDisclosureHeight
    }

    private var estimatedDisclosureHeight: CGFloat {
        let groups = model.groupedTemperatures
        let rowCount = groups.reduce(0) { $0 + $1.readings.count }
        let scrollHeight = min(
            max(20 + CGFloat(max(0, groups.count - 1)) * 10 + CGFloat(groups.count) * 14 + CGFloat(rowCount) * 18, 44),
            SensorList.maxScrollHeight
        )
        let toggleExtra: CGFloat = model.hiddenSensorCount > 0 ? 29 : 0
        return 8 + scrollHeight + toggleExtra
    }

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
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .rotationEffect(.degrees(expanded ? 90 : 0))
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

                    // Animating the container height `0 <-> disclosureHeight` while keeping the
                    // sensor list top-aligned at its natural height inside an overlay reveals and
                    // masks the list in lockstep with the surrounding Liquid Glass card.
                    Color.clear
                        .frame(height: expanded ? disclosureHeight : 0)
                        .overlay(alignment: .top) {
                            if keepingListMounted {
                                SensorList(model: model, measuredContentHeight: $measuredListHeight)
                                    .padding(.top, 8)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .background {
                                        GeometryReader { proxy in
                                            Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                                                if height > 0 { measuredDisclosureHeight = height }
                                            }
                                        }
                                    }
                                    .opacity(expanded ? 1 : 0)
                                    .allowsHitTesting(expanded)
                            }
                        }
                        .clipped()
                }
            }
        }
        .padding(Theme.modulePadding)
        .controlCenterGlass(cornerRadius: Theme.moduleRadius)
        .onChange(of: model.visibleTemperatures.count) { _, _ in
            if !keepingListMounted {
                measuredListHeight = nil
                measuredDisclosureHeight = nil
            }
        }
        .onDisappear {
            if !expanded { keepingListMounted = false }
        }
    }

    private func toggleExpanded() {
        let animation: Animation? = reduceMotion ? nil : Motion.expand
        if expanded {
            if let animation {
                withAnimation(animation) {
                    expanded = false
                } completion: {
                    if !expanded { keepingListMounted = false }
                }
            } else {
                expanded = false
                keepingListMounted = false
            }
        } else {
            if !keepingListMounted {
                if measuredDisclosureHeight == nil {
                    measuredDisclosureHeight = estimatedDisclosureHeight
                }
                keepingListMounted = true
            }
            withAnimation(animation) {
                expanded = true
            }
        }
    }
}

struct HeadlineTile: View {
    let item: HeadlineTemperature
    let unit: TemperatureUnit
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                .contentTransition(.numericText(value: item.celsius))
                .animation(reduceMotion ? nil : Motion.readout, value: item.celsius)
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

    static let maxScrollHeight: CGFloat = 220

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
