import GWMCore
import GWMKit
import SwiftUI

struct SeatPanel: View {
    let controls: ComfortControls
    let duration: ClimateDuration
    @Binding var frontOnly: Bool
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
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
                    .accessibilityIdentifier("seat.\(corner.rawValue)")
                }
            }
        }
    }

    private func summary(_ corner: VehicleCorner) -> String {
        let heat = controls.measured[corner, .heat]
        let vent = controls.measured[corner, .ventilate]
        if heat == .off && vent == .off { return "已关闭" }
        var states: [String] = []
        if let heat, heat != .off { states.append("加热 \(heat.rawValue) 档") }
        if let vent, vent != .off { states.append("通风 \(vent.rawValue) 档") }
        return states.isEmpty ? "状态未知" : states.joined(separator: " · ")
    }

    private func levelRow(_ corner: VehicleCorner, _ mode: SeatMode) -> some View {
        let heat = mode == .heat
        let color = heat ? Color.orange : Color.blue
        let measured = controls.measured[corner, mode]
        return HStack(spacing: 3) {
            Image(systemName: heat ? "flame.fill" : "fan.fill")
                .foregroundStyle(color).frame(minWidth: 18)
                .accessibilityLabel(heat ? "加热" : "通风")
            ForEach(SeatLevel.allCases, id: \.self) { level in
                let action = ComfortCommand.seat(corner, mode: mode, level: level, duration: duration)
                let selected = measured == level
                Button {
                    controls.send(action)
                } label: {
                    Text(level == .off ? "关" : String(level.rawValue))
                        .font(.caption.weight(selected ? .bold : .regular)).underline(selected)
                        .frame(maxWidth: .infinity, minHeight: 35)
                        .background(selected ? color.opacity(0.22) : Color.secondary.opacity(0.08),
                                    in: .rect(cornerRadius: 9))
                }
                .buttonStyle(.plain).disabled(selected || !controls.allowed(action))
                .accessibilityLabel(action.title)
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
                Text("车窗").font(.headline).accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    windowButton(.closePair, "双窗关闭")
                    windowButton(.ventPair, "双窗通风")
                    moreWindows
                }
            }
            layout {
                window(.leftFront, close: .closeLeftFront, vent: .ventLeftFront)
                window(.rightBack, close: .closeRightBack, vent: .ventRightBack)
            }
        }
    }

    private func window(_ corner: VehicleCorner, close: WindowAction, vent: WindowAction) -> some View {
        let actual = VehicleText.state(controls.measured[windowOpen: corner], yes: "已打开", no: "已关闭")
        return VStack(spacing: 3) {
            HStack {
                Text(corner.cornerName).font(.subheadline.bold())
                Spacer()
                Text(actual).foregroundStyle(.secondary).font(.caption)
            }
            HStack(spacing: 6) {
                windowButton(close, "关闭")
                windowButton(vent, "通风")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
    }

    private func windowButton(_ action: WindowAction, _ title: String) -> some View {
        let command = ComfortCommand.windows(action)
        return Button {
            controls.send(command)
        } label: {
            Text(title).font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(Color.accentColor.opacity(0.09), in: .rect(cornerRadius: 10))
        }
        .disabled(!controls.allowed(command))
        .accessibilityLabel(command.title)
        .accessibilityIdentifier("window.\(action.rawValue)")
    }

    private var moreWindows: some View {
        Menu {
            ForEach([WindowAction.closeRightFront, .closeLeftBack], id: \.self) { action in
                let command = ComfortCommand.windows(action)
                let corner = action == .closeRightFront ? VehicleCorner.rightFront : .leftBack
                let actual = VehicleText.state(controls.measured[windowOpen: corner], yes: "已打开", no: "已关闭")
                Button("\(command.title) · \(actual)") { controls.send(command) }
                    .disabled(!controls.allowed(command))
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.title3).frame(minWidth: 40, minHeight: 36)
        }
        .accessibilityLabel("其他车窗，只支持关闭右前窗或左后窗")
    }
}
