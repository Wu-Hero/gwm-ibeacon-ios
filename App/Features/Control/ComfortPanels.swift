import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct SeatPanel: View {
    let controls: ComfortControls
    let duration: ClimateDuration
    @Environment(\.dynamicTypeSize) private var size

    private static let levels: [SeatLevel] = [.low, .medium, .high]

    var body: some View {
        VStack(spacing: 8) {
            Text("座椅舒适").font(.headline).accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
            let count = size >= .xxLarge ? 1 : 2
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: count), spacing: 8) {
                ForEach(VehicleCorner.allCases, id: \.self) { corner in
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
        let value = measured.map { $0 == .off ? "关闭" : "\($0.rawValue) 档" } ?? "状态未知"
        return HStack(spacing: 3) {
            VehicleGlyph(heat ? .heatedSeat : .ventilatedSeat, size: 19)
                .vehicleControlIcon(measured.map { $0 != .off })
                .frame(width: 22)
            ForEach(Self.levels, id: \.self) { level in
                let selected = measured == level
                // A second tap on the lit level turns the seat function off.
                let action = ComfortCommand.seat(corner, mode: mode, level: selected ? .off : level,
                                                 duration: duration)
                let enabled = controls.allowed(action)
                Button {
                    controls.send(action)
                } label: {
                    Text(String(level.rawValue))
                        .font(.footnote.weight(selected ? .bold : .regular))
                        .vehicleControlText(selected)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ControlPressStyle()).disabled(!enabled)
                .accessibilityLabel(action.title)
                .accessibilityValue(value)
                .accessibilityHint(selected ? "再次点按关闭" : "")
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
            Text("车窗控制").font(.headline).accessibilityAddTraits(.isHeader)
            layout {
                window(.leftFront)
                window(.rightBack)
            }
        }
    }

    private func window(_ corner: VehicleCorner) -> some View {
        let open = controls.measured[windowOpen: corner]
        let action: WindowAction
        if corner == .leftFront {
            action = open == true ? .closeLeftFront : .ventLeftFront
        } else {
            action = open == true ? .closeRightBack : .ventRightBack
        }
        let command = ComfortCommand.windows(action)
        let value = open.map { $0 ? "已开启" : "已关闭" } ?? "状态未知"
        return VStack(alignment: .leading, spacing: 4) {
            Text(corner.cornerName + "车窗").font(.subheadline.weight(.semibold))
            HStack(spacing: 6) {
                VehicleGlyph(.window, size: 19).vehicleControlIcon(open).frame(width: 22)
                Button {
                    controls.send(command)
                } label: {
                    Text("通风")
                        .font(.footnote.weight(open == true ? .bold : .regular))
                        .vehicleControlText(open)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ControlPressStyle()).disabled(!controls.allowed(command))
                .accessibilityLabel(command.title)
                .accessibilityValue(value)
                .accessibilityHint(open == true ? "再次点按关闭车窗" : "")
                .accessibilityIdentifier("window.\(action.rawValue)")
            }
        }
        .padding(8).gwmGlass(radius: 16)
    }
}
