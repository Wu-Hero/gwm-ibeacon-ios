import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct SeatPanel: View {
    let controls: ComfortControls
    let duration: ClimateDuration
    @Binding var frontOnly: Bool
    let date: Date
    @Environment(\.dynamicTypeSize) private var size

    static func corners(frontOnly: Bool) -> [VehicleCorner] {
        frontOnly ? [.leftFront, .rightFront] : VehicleCorner.allCases
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("座椅舒适").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Picker("座椅布局", selection: $frontOnly) {
                    Text("前排").tag(true)
                    Text("四座").tag(false)
                }
                .pickerStyle(.segmented).frame(maxWidth: 146)
                .disabled(controls.model.sending != nil)
                .accessibilityIdentifier("seats.layout")
            }
            let count = size >= .xxLarge ? 1 : 2
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: count), spacing: 5) {
                ForEach(Self.corners(frontOnly: frontOnly), id: \.self) { corner in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(corner.seatName).font(.subheadline.bold())
                            Spacer(minLength: 0)
                            Text(summary(corner)).font(.caption2).foregroundStyle(.secondary)
                        }
                        levelRow(corner, .heat)
                        levelRow(corner, .ventilate)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .gwmGlass(radius: 16)
                    .accessibilityIdentifier("seat.\(corner.rawValue)")
                }
            }
        }
    }

    private func historical(_ corner: VehicleCorner, _ mode: SeatMode) -> Bool {
        guard controls.measured[corner, mode] != nil else { return false }
        let projection = controls.model.screen?.projection
        return projection?.refreshFailed == true || controls.measured.isHistorical(
            corner, mode, relativeTo: projection?.sampleAtMs, at: date
        )
    }

    private func summary(_ corner: VehicleCorner) -> String {
        let heat = controls.measured[corner, .heat]
        let vent = controls.measured[corner, .ventilate]
        guard heat != nil || vent != nil else { return "状态未知" }
        let prefix = historical(corner, .heat) || historical(corner, .ventilate) ? "历史 · " : ""
        if heat == .off && vent == .off { return prefix + "已关闭" }
        if heat == .off && vent == nil { return prefix + "加热关 · 通风未知" }
        if vent == .off && heat == nil { return prefix + "通风关 · 加热未知" }
        var states: [String] = []
        if let heat, heat != .off { states.append("加热 \(heat.rawValue) 档") }
        if let vent, vent != .off { states.append("通风 \(vent.rawValue) 档") }
        if heat == nil { states.append("加热未知") }
        if vent == nil { states.append("通风未知") }
        return prefix + states.joined(separator: " · ")
    }

    private func levelRow(_ corner: VehicleCorner, _ mode: SeatMode) -> some View {
        let heat = mode == .heat
        let color = heat ? Color.orange : Color.blue
        let measured = controls.measured[corner, mode]
        let retained = historical(corner, mode)
        let reading = measured.map { $0 == .off ? "关闭" : "\($0.rawValue) 档" }
        let value = reading.map { (retained ? "历史上报" : "上报") + $0 } ?? "状态未知"
        return HStack(spacing: 3) {
            Group {
                if heat { VehicleGlyph(.heatedSeat, size: 19) }
                else { VehicleGlyph(.ventilatedSeat, size: 19) }
            }
            .foregroundStyle(color).frame(minWidth: 19)
            .accessibilityLabel(heat ? "座椅加热" : "座椅通风")
            ForEach(SeatLevel.allCases, id: \.self) { level in
                let action = ComfortCommand.seat(corner, mode: mode, level: level, duration: duration)
                let selected = measured == level
                let enabled = (!selected || retained) && controls.allowed(action)
                Button {
                    controls.send(action)
                } label: {
                    Text(level == .off ? "关" : String(level.rawValue))
                        .font(.caption.weight(selected ? .bold : .regular))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 35)
                        .background(selected ? color : Color.secondary.opacity(0.08),
                                    in: .rect(cornerRadius: 9))
                }
                .buttonStyle(.plain).disabled(!enabled)
                .accessibilityLabel(action.title)
                .accessibilityValue(value)
                .accessibilityHint(selected && enabled ? "可再次设置此档" : "")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("seat.\(corner.rawValue).\(mode.rawValue).\(level.rawValue)")
            }
        }
    }
}

struct WindowPanel: View {
    let controls: ComfortControls
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 7))
        VStack(alignment: .leading, spacing: 4) {
            layout {
                Text("车窗控制").font(.headline).accessibilityAddTraits(.isHeader).fixedSize()
                HStack(spacing: 6) {
                    windowButton(.closePair, "双窗关闭")
                    windowButton(.ventPair, "双窗通风")
                }
            }
            layout {
                window(.leftFront, close: .closeLeftFront, vent: .ventLeftFront)
                window(.rightBack, close: .closeRightBack, vent: .ventRightBack)
            }
        }
    }

    private func window(_ corner: VehicleCorner, close: WindowAction, vent: WindowAction) -> some View {
        let state = VehicleFlagStyle.windows(controls.measured[windowOpen: corner].map { !$0 })
        return VStack(spacing: 3) {
            HStack {
                VehicleGlyph(.window, size: 17).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(corner.cornerName + "车窗").font(.subheadline.bold())
                Spacer()
                VehicleStateChip(state, size: .compact)
                    .accessibilityLabel(corner.cornerName + state.accessibilityLabel)
            }
            HStack(spacing: 6) {
                windowButton(close, "关闭")
                windowButton(vent, "通风")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .gwmGlass(radius: 16)
    }

    private func windowButton(_ action: WindowAction, _ title: String) -> some View {
        let command = ComfortCommand.windows(action)
        return Button {
            controls.send(command)
        } label: {
            Text(title).font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(Color.accentColor.opacity(0.12), in: .rect(cornerRadius: 10))
                .gwmGlass(radius: 10)
        }
        .disabled(!controls.allowed(command))
        .accessibilityLabel(command.title)
        .accessibilityIdentifier("window.\(action.rawValue)")
    }
}
