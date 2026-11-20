import SwiftUI
import FanControlCore

struct TemperatureSection: View {
    @Bindable var model: AppModel
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var unit: TemperatureUnit { model.settings.unit }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Temperatures") {
                if let hot = model.hottest {
                    Text("Hottest \(Format.temperature(hot.celsius, unit: unit))")
                        .font(.caption)
                        .foregroundStyle(.supporting)
                        .monospacedDigit()
                        .help(hot.name)
                        .accessibilityLabel("Hottest sensor, \(hot.name), \(Format.temperatureSpoken(hot.celsius, unit: unit))")
                }
            }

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

                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { expanded.toggle() }
                } label: {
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

                if expanded {
                    SensorList(model: model)
                        .transition(.opacity)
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
        .help(item.sensorCount > 1 ? "Hottest of \(item.sensorCount): \(item.sensorName)" : item.sensorName)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.group.displayName)
        .accessibilityValue([Format.temperatureSpoken(item.celsius, unit: unit), heat.spoken].compactMap { $0 }.joined(separator: ", "))
    }
}

struct SensorList: View {
    @Bindable var model: AppModel

    var body: some View {
        let unit = model.settings.unit
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10, pinnedViews: []) {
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
            }
            .frame(maxHeight: 220)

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
