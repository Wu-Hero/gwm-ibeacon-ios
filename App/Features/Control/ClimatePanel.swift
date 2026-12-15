import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

@MainActor
struct ComfortControls {
    let model: AppModel
    let identity: ProjectionIdentity
    let measured: VehicleComfort

    func allowed(_ action: ComfortCommand) -> Bool {
        model.allowed(.init(command: .comfort(action), identity: identity))
    }

    func send(_ action: ComfortCommand) {
        guard model.tab == .control else { return }
        model.request(.init(command: .comfort(action), identity: identity))
    }
}

struct ClimatePanel: View {
    let controls: ComfortControls
    @Binding var draft: ClimateDraft
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var scheme
    @State private var draftOnly = false

    private var measured: VehicleComfort { controls.measured }
    private var power: ComfortCommand? { draft.power(measured: measured) }
    private var duration: ClimateDuration { draft.duration }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            header
            slider
            tools
            if draftOnly {
                Text("温度只存为草稿，不会自动发送。")
            } else if measured[.airConditioner] == nil {
                Text("空调状态未知，请刷新车况。调温只存草稿。")
            } else if measured[.airConditioner] == false {
                Text("空调关闭时调温只存草稿，开启清洁或除霜需先开空调。")
            } else if measured[.frontDefrost] == nil || measured[.rearDefrost] == nil {
                Text("请刷新除霜状态，避免改变另一侧的设置。")
            }
        }
        .font(.caption)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .gwmGlass(radius: 18)
    }

    private func durationLabel(_ option: ClimateDuration) -> String {
        option == .vehicleDefault ? "默认" : "\(option.rawValue) 分钟"
    }

    private var header: some View {
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        let action = power
        let title = measured[.airConditioner].map { $0 ? "关空调" : "开空调" } ?? "未知"
        let temperature = draft.preview != nil ? "预览" : (draftOnly ? "草稿" : "目标")
        return layout {
            HStack(spacing: 4) {
                Text("空调").font(.headline).accessibilityAddTraits(.isHeader)
                Menu {
                    Picker("运行时长", selection: $draft.duration) {
                        ForEach(ClimateDuration.allCases, id: \.self) { option in
                            Text(durationLabel(option)).tag(option)
                        }
                    }.pickerStyle(.inline)
                } label: {
                    HStack(spacing: 4) {
                        Text(durationLabel(duration)).monospacedDigit()
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                    .font(.subheadline).fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6).frame(minHeight: 36).contentShape(Rectangle())
                }
                .accessibilityLabel("运行时长").accessibilityValue(durationLabel(duration))
                .accessibilityIdentifier("climate.duration")
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Text("\(temperature) \(draft.displayed.rawValue)℃")
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
                    .accessibilityIdentifier("climate.target")
                Button {
                    guard let action else { return }
                    draftOnly = false
                    controls.send(action)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "power").font(.body.bold())
                        Text(title).font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 8).frame(minHeight: 36)
                    .background(Color.accentColor.opacity(0.13), in: Capsule())
                }
                .disabled(action.map { controls.allowed($0) } != true)
                .accessibilityLabel(action?.title ?? "空调开关")
                .accessibilityValue(switchValue(.airConditioner))
                .accessibilityIdentifier("climate.power")
            }
        }
    }

    private var slider: some View {
        HStack(spacing: 8) {
            Text("16°").foregroundStyle(.secondary)
            Slider(value: Binding(
                get: { Double(draft.displayed.rawValue) },
                set: { draft.preview = ClimateTemperature.nearest(to: $0) }
            ), in: 16...32, step: 1, onEditingChanged: { editing in
                if !editing { finishTemperature() }
            })
            .accessibilityLabel("空调目标温度")
            .accessibilityValue("\(draft.displayed.rawValue) 摄氏度")
            .accessibilityHint("上次上报空调已开启且可操作时，松开提交一次，否则只存草稿")
            .accessibilityIdentifier("climate.temperature")
            Text("32°").foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .onDisappear { draft.preview = nil }
    }

    private var tools: some View {
        let count = size >= .xxLarge ? 2 : 4
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: count), spacing: 5) {
            tool("AUTO", "fan", .airConditioner, power)
            tool("座舱清洁", "sparkles", .cabinClean,
                 measured[.cabinClean].map { .cabinClean(on: !$0, duration: duration) })
            tool("前除霜", "windshield.front.and.heat.waves", .frontDefrost, draft.defrost(.front, measured: measured))
            tool("后除霜", "windshield.rear.and.heat.waves", .rearDefrost, draft.defrost(.rear, measured: measured))
            tool("空气净化", "leaf", .purifier, measured[.purifier].map { .purifier(on: !$0, duration: duration) })
            tool("方向盘加热", "steeringwheel", .steeringHeat,
                 measured[.steeringHeat].map { .steeringHeat(on: !$0, duration: duration) })
            preset("升温", "sun.max", .c28, .orange)
            preset("降温", "snowflake", .c18, .blue)
        }
    }

    private func switchValue(_ sensor: ClimateSwitch) -> String {
        measured[sensor].map { $0 ? "上次上报已开启" : "上次上报已关闭" } ?? "状态未知"
    }

    private func tool(_ label: String, _ icon: String, _ sensor: ClimateSwitch, _ action: ComfortCommand?) -> some View {
        let style = VehicleSwitchStyle(measured: measured[sensor])
        let tint = style.tone.color(scheme)
        let direction = measured[sensor].map { $0 ? "关" : "开" } ?? ""
        return Button {
            if let action {
                if sensor == .airConditioner { draftOnly = false }
                controls.send(action)
            }
        } label: {
            VStack(spacing: 3) {
                HStack(spacing: 3) {
                    Image(systemName: icon).font(.body)
                    Image(systemName: style.symbol).font(.caption2.weight(.bold))
                    Text(measured[sensor] == nil ? "未知" : "已" + style.label).font(.caption2)
                }
                Text(action == nil ? label : direction + label).font(.caption2.weight(.medium))
            }
            .foregroundStyle(style.tone == .neutral ? Color.primary : tint)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(tint.opacity(fill(style.tone)), in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tint.opacity(style.tone == .unknown ? 0.45 : 0),
                                  style: StrokeStyle(lineWidth: 1, dash: style.tone == .unknown ? [3, 3] : []))
            }
            .gwmGlass(radius: 10)
        }
        .buttonStyle(.plain)
        .disabled(action.map { controls.allowed($0) } != true)
        .accessibilityLabel(action?.title ?? (sensor == .airConditioner ? "空调" : label))
        .accessibilityValue(switchValue(sensor))
        .accessibilityIdentifier("climate.\(sensor.rawValue)")
    }

    private func fill(_ tone: VehicleStateTone) -> Double {
        switch tone {
        case .active: 0.16
        case .neutral, .unknown: 0
        case .safe, .attention: 0.12
        }
    }

    private func preset(_ title: String, _ icon: String, _ temperature: ClimateTemperature, _ color: Color) -> some View {
        Button {
            draft.preview = temperature
            finishTemperature()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.body).foregroundStyle(color)
                Text("\(title) \(temperature.rawValue)°").font(.caption2.weight(.medium))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(color.opacity(0.12), in: .rect(cornerRadius: 10))
            .gwmGlass(radius: 10)
        }
        .buttonStyle(.plain)
        .accessibilityHint("上次上报空调已开启且可操作时提交一次，否则只存草稿")
    }

    private func finishTemperature() {
        guard draft.preview != nil else { return }
        let controls = self.controls
        let action = draft.finish(measured: controls.measured, allowed: { controls.allowed($0) })
        draftOnly = action == nil
        if let action { controls.send(action) }
    }
}
