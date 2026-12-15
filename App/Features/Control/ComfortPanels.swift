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
        VStack(spacing: 8) {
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
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: count), spacing: 8) {
                ForEach(Self.corners(frontOnly: frontOnly), id: \.self) { corner in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(corner.seatName).font(.subheadline.weight(.semibold))
                        levelRow(corner, .heat)
                        levelRow(corner, .ventilate)
                    }
                    .padding(8).gwmGlass(radius: 16)
                    .accessibilityIdentifier("seat.\(corner.rawValue)")
                }
            }
        }
    }

    private func levelRow(_ corner: VehicleCorner, _ mode: SeatMode) -> some View {
        let heat = mode == .heat
        let measured = controls.measured[corner, mode]
        let projection = controls.model.screen?.projection
        let retained = projection?.refreshFailed == true || controls.measured.isHistorical(
            corner, mode, relativeTo: projection?.sampleAtMs, at: date
        )
        let value = measured.map { $0 == .off ? "关闭" : "\($0.rawValue) 档" } ?? "状态未知"
        return HStack(spacing: 3) {
            VehicleGlyph(heat ? .heatedSeat : .ventilatedSeat, size: 19)
                .vehicleControlIcon(measured.map { $0 != .off })
                .frame(width: 22)
            ForEach(SeatLevel.allCases, id: \.self) { level in
                let action = ComfortCommand.seat(corner, mode: mode, level: level, duration: duration)
                let selected = measured == level
                let enabled = (!selected || retained) && controls.allowed(action)
                Button {
                    controls.send(action)
                } label: {
                    Text(level == .off ? "关" : String(level.rawValue))
                        .font(.footnote.weight(selected ? .bold : .regular))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(Color.primary.opacity(selected ? 0.1 : 0), in: .rect(cornerRadius: 9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(ControlPressStyle()).disabled(!enabled)
                .accessibilityLabel(action.title)
                .controlFeedback(controls.progress(action), value: value)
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
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        VStack(alignment: .leading, spacing: 8) {
            layout {
                Text("车窗控制").font(.headline).accessibilityAddTraits(.isHeader).fixedSize()
                HStack(spacing: 8) {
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
        let open = controls.measured[windowOpen: corner]
        let state = VehicleFlagStyle.windows(open.map { !$0 })
        return VStack(spacing: 8) {
            HStack(spacing: 6) {
                VehicleGlyph(.window, size: 18).vehicleControlIcon(open)
                Text(corner.cornerName + "车窗").font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Text(state.label).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(corner.cornerName + state.accessibilityLabel)
            HStack(spacing: 8) {
                windowButton(close, "关闭")
                windowButton(vent, "通风")
            }
        }
        .padding(8).gwmGlass(radius: 16)
    }

    private func windowButton(_ action: WindowAction, _ title: String) -> some View {
        let command = ComfortCommand.windows(action)
        return Button {
            controls.send(command)
        } label: {
            Text(title).font(.footnote.weight(.medium)).foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(.quaternary, in: .rect(cornerRadius: 10))
        }
        .buttonStyle(ControlPressStyle()).disabled(!controls.allowed(command))
        .accessibilityLabel(command.title)
        .controlFeedback(controls.progress(command))
        .accessibilityIdentifier("window.\(action.rawValue)")
    }
}
