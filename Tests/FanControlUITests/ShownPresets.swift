import Foundation
import Observation
import FanControlCore
@testable import FanControlUI

/// Watches the preset tiles and saved preset chips the way the picker does, and holds them against
/// what the helper has told the app, what is queued and what the user chose. One is lit only while
/// the fans are where it wants them and nothing is about to move them. The one picked shows as
/// applying until then.
@MainActor
final class ShownPresets {
    struct Shown: Equatable {
        var tiles: [FanPreset: PresetTileState]
        var chip: UUID?
        var applying: Set<Int>
        var lit: FanPreset? { tiles.first { $0.value == .active }?.key }
        var onItsWay: FanPreset? { tiles.first { $0.value == .applying }?.key }
    }

    private final class Flag: @unchecked Sendable { var isSet = false }

    let model: AppModel
    /// The app has been told to quit.
    var isQuitting = false
    private var drawn: Shown?
    private var mustDrawAgain = Flag()

    init(_ model: AppModel) { self.model = model }

    var shown: Shown {
        let (active, pending) = (model.activePreset, model.applyingPreset)
        return Shown(tiles: Dictionary(uniqueKeysWithValues: FanPreset.allCases.map {
            ($0, PresetTileState(preset: $0, active: active, pending: pending))
        }), chip: model.activeSavedPresetID, applying: Set(model.fans.map(\.index).filter(model.isApplying)))
    }

    /// What is wrong with the picker right now, if anything.
    func problem() -> String? {
        let now = shown
        if let drawn, drawn != now, !mustDrawAgain.isSet { return "the picker still shows \(drawn), nothing told it of \(now)" }
        let flag = Flag()
        withObservationTracking { drawn = shown } onChange: { flag.isSet = true }
        mustDrawAgain = flag
        guard model.controlAvailable, !model.fans.isEmpty else {
            if now.chip != nil || now.onItsWay != nil || now.lit ?? .auto != .auto { return "without a helper, \(describe(now))" }
            return now.lit == .auto && model.fans.contains(where: \.isForced) ? "Auto is lit for a fan under manual control" : nil
        }
        if model.isAsleep || model.isRemovingHelper || isQuitting {
            // Every fan is on its way to Auto. What the user chose can follow, unless the app quits.
            if isQuitting && now.onItsWay ?? .auto != .auto || now.lit ?? .auto != .auto { return "while everything is handed back, \(describe(now))" }
            return now.lit == .auto && !model.forcedTargets.isEmpty ? "Auto is lit before the fans are back" : wrongChip(now.chip)
        }
        return wrongTile(now) ?? wrongChip(now.chip)
    }

    /// Nothing about to happen changes what is held, whichever part of it comes to pass.
    private var isSteady: Bool {
        outstanding.allSatisfy { op in
            switch op {
            case .target(let fan, let rpm, _): return model.forcedTargets[fan] == rpm
            case .auto(let fan): return model.forcedTargets[fan] == nil
            case .allAuto: return model.forcedTargets.isEmpty
            }
        }
    }

    private var outstanding: [AppModel.ControlOp] {
        let handBack: [AppModel.ControlOp] = model.isAsleep || model.isRemovingHelper || isQuitting ? [.allAuto] : []
        return model.queue + (model.currentOp.map { [$0] } ?? []) + handBack
    }

    private func speeds(of preset: FanPreset) -> [Int: Int]? {
        guard preset != .auto else { return [:] }
        guard model.fans.allSatisfy(\.hasValidRange) else { return nil }
        return Dictionary(uniqueKeysWithValues: model.fans.map {
            ($0.index, Int(preset == .silent ? $0.minRPM.rounded(.up) : $0.maxRPM.rounded(.down)))
        })
    }

    private func wrongTile(_ now: Shown) -> String? {
        let modes = model.fans.map { ($0, model.mode(for: $0.index)) }
        let hasCurve = modes.contains { $0.1.isSensorBased }
        let isDone = isSteady && !model.isRecovering && !hasCurve
        let expected = !isDone ? nil : FanPreset.allCases.first { speeds(of: $0) == model.forcedTargets }
        // What the user wants, and whether the helper has turned any of it down.
        let chosen = ([.auto, .silent, .fullBlast] as [FanPreset]).first { preset in
            modes.allSatisfy { fan, mode in
                let speed = preset == .auto || !fan.hasValidRange ? nil : speeds(of: preset)?[fan.index]
                    ?? Int(preset == .silent ? fan.minRPM.rounded(.up) : fan.maxRPM.rounded(.down))
                return mode.isCustom ? speed != nil && mode.customRPM.flatMap { fan.clampedRPM(Double($0)) } == speed : speed == nil
            }
        }
        // Without one fan's range the others can still get there, which is all that can come of it.
        let wanted = Dictionary(uniqueKeysWithValues: modes.compactMap { fan, mode in mode.customRPM.map { (fan.index, fan.clampedRPM(Double($0)) ?? $0) } })
        let isReached = isDone && model.forcedTargets == wanted
        let isRefused = model.failedFans.contains { model.forcedTargets[$0] == nil || model.forcedTargets[$0] != wanted[$0] }
        // A fan whose curve was set aside in the heat keeps cooling at full speed, though it is on Auto.
        let staysFull = model.failsafeActive && !model.isRecovering && modes.contains { fan, mode in
            guard mode == .auto, model.suspendedIntent?[fan.index]?.isSensorBased == true, let held = model.forcedTargets[fan.index],
                  !outstanding.contains(where: { $0.fan == fan.index || $0 == .allAuto }) else { return false }
            return !fan.hasValidRange || held == Int(fan.maxRPM.rounded(.down))
        }
        if let chosen, !isReached, !isRefused, !staysFull {
            if now.onItsWay != chosen { return "\(chosen) is on its way, the tiles show \(describe(now))" }
            return now.lit == nil ? nil : "two tiles are emphasised"
        }
        if let onItsWay = now.onItsWay { return "\(onItsWay) isn't on its way: \(facts)" }
        return now.lit == expected ? nil : "\(expected.map { "\($0)" } ?? "nothing") is in effect, the tiles show \(describe(now))"
    }

    private func wrongChip(_ chip: UUID?) -> String? {
        let chosen = model.settings.savedPresets.first { preset in
            model.fans.allSatisfy { model.mode(for: $0.index) == preset.modes[$0.index] ?? .auto }
        }
        guard let chosen else { return chip == nil ? nil : "a chip is lit for something else" }
        var isFollowed = !model.isRecovering
        for fan in model.fans {
            let held = model.forcedTargets[fan.index]
            let moves = outstanding.filter { $0.fan == fan.index || $0 == .allAuto }
            let isLeaving = moves.contains { if case .target = $0 { return false } else { return true } }
            switch model.mode(for: fan.index) {
            case .auto: isFollowed = isFollowed && held == nil && moves.allSatisfy { $0 == .allAuto || $0 == .auto(fan: fan.index) }
            case .custom(let rpm):
                isFollowed = isFollowed && held != nil && held == fan.clampedRPM(Double(rpm)) && !isLeaving
                    && moves.allSatisfy { if case .target(_, held, _) = $0 { return true } else { return false } }
            case .sensorBased(let curve):
                // The curve's own moves are no change. Without a reading, macOS has to have the fan.
                let hasReading = model.temperature(for: curve.sensor, in: model.latestTemperatures) != nil && fan.hasValidRange
                if model.failedFans.contains(fan.index) || model.newCurves.contains(fan.index) && held != nil {
                    isFollowed = false
                } else if hasReading || !model.curvesWithoutReading.contains(fan.index) {
                    isFollowed = isFollowed && held != nil && !isLeaving
                } else {
                    isFollowed = isFollowed && held == nil && moves.allSatisfy { $0 == .allAuto || $0 == .auto(fan: fan.index) }
                }
            }
        }
        if isFollowed == (chip == chosen.id) { return nil }
        return isFollowed ? "the chip of what is in effect is dark: \(facts)" : "a chip is lit too early: \(facts)"
    }

    private func describe(_ shown: Shown) -> String {
        "\(shown.lit.map { "\($0) lit" } ?? "none lit"), \(shown.onItsWay.map { "\($0) applying" } ?? "none applying"): \(facts)"
    }

    private var facts: String {
        "held \(model.forcedTargets), outstanding \(outstanding), recovering \(model.isRecovering), refused \(model.failedFans), chosen \(model.intent)"
    }
}
