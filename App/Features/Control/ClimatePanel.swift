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

    func progress(_ action: ComfortCommand?) -> ControlProgress {
        guard let action else { return .idle }
        return model.progress(for: .comfort(action))
    }
}

struct ClimatePanel: View {
    let controls: ComfortControls
    @Binding var draft: ClimateDraft
    @Environment(\.dynamicTypeSize) private var size
    @State private var draftOnly = false
    @State private var tappedPreset: ClimateTemperature?

    private var measured: VehicleComfort { controls.measured }
    private var duration: ClimateDuration { draft.duration }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            slider
            let count = size.isAccessibilitySize ? 1 : (size >= .xxLarge ? 2 : 3)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: count), spacing: 8) {
                tool("座舱清洁", "sparkles", .cabinClean,
                     measured[.cabinClean].map { .cabinClean(on: !$0, duration: duration) })
                tool("前除霜", "windshield.front.and.heat.waves", .frontDefrost, draft.defrost(.front, measured: measured))
                tool("后除霜", "windshield.rear.and.heat.waves", .rearDefrost, draft.defrost(.rear, measured: measured))
                tool("空气净化", "leaf", .purifier, measured[.purifier].map { .purifier(on: !$0, duration: duration) })
                tool("方向盘加热", "steeringwheel", .steeringHeat,
                     measured[.steeringHeat].map { .steeringHeat(on: !$0, duration: duration) })
            }
        }
        .padding(12).gwmGlass(radius: 16)
    }

    private func durationLabel(_ option: ClimateDuration) -> String {
        option == .vehicleDefault ? "默认" : "\(option.rawValue) 分钟"
    }

    private var header: some View {
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        let action = draft.power(measured: measured)
        let title = measured[.airConditioner].map { $0 ? "关空调" : "开空调" } ?? "空调未知"
        return layout {
            HStack(spacing: 8) {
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
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("运行时长").accessibilityValue(durationLabel(duration))
                .accessibilityIdentifier("climate.duration")
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                if draftOnly && draft.preview == nil {
                    Text("草稿").font(.caption).foregroundStyle(.secondary)
                }
                Text("\(draft.displayed.rawValue)℃")
                    .font(.title2.weight(.semibold)).monospacedDigit()
                    .accessibilityLabel("目标温度 \(draft.displayed.rawValue) 摄氏度")
                    .accessibilityIdentifier("climate.target")
                Button {
                    guard let action else { return }
                    draftOnly = false
                    controls.send(action)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "power").font(.title3).vehicleControlIcon(measured[.airConditioner])
                        Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(ControlPressStyle())
                .disabled(action.map { controls.allowed($0) } != true)
                .accessibilityLabel(action?.title ?? "空调开关")
                .controlFeedback(controls.progress(action), value: switchValue(.airConditioner))
                .accessibilityIdentifier("climate.power")
            }
        }
    }

    private var slider: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Text("16°").foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { Double(draft.displayed.rawValue) },
                    set: {
                        tappedPreset = nil
                        draft.preview = ClimateTemperature.nearest(to: $0)
                    }
                ), in: 16...32, step: 1, onEditingChanged: { editing in
                    if !editing { finishTemperature(preset: nil) }
                })
                .tint(.primary)
                .accessibilityLabel("空调目标温度")
                .controlFeedback(tappedPreset == nil ? adjustmentProgress : .idle,
                                 value: "\(draft.displayed.rawValue) 摄氏度")
                .accessibilityHint("空调开启且可操作时，松开提交一次，否则只存草稿")
                .accessibilityIdentifier("climate.temperature")
                Text("32°").foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                preset("降温", "snowflake", .c18)
                preset("升温", "sun.max", .c28)
            }
        }
        .monospacedDigit()
        .onDisappear { draft.preview = nil }
    }

    private func switchValue(_ sensor: ClimateSwitch) -> String {
        measured[sensor].map { $0 ? "已开启" : "已关闭" } ?? "状态未知"
    }

    private func tool(_ label: String, _ icon: String, _ sensor: ClimateSwitch, _ action: ComfortCommand?) -> some View {
        let on = measured[sensor]
        let direction = on.map { $0 ? "关" : "开" } ?? ""
        let enabled = action.map { controls.allowed($0) } == true
        return Button {
            if let action { controls.send(action) }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.title3).vehicleControlIcon(on)
                Text(action == nil ? label : direction + label)
                    .font(.caption.weight(on == true ? .semibold : .regular))
                    .foregroundStyle(enabled ? Color.primary : Color.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 52).contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle()).disabled(!enabled)
        .accessibilityLabel(action?.title ?? label)
        .controlFeedback(controls.progress(action), value: switchValue(sensor))
        .accessibilityIdentifier("climate.\(sensor.rawValue)")
    }

    private var adjustmentProgress: ControlProgress {
        if case .comfort(.airConditioner(.adjust, _, _))? = controls.model.sending { return .sending }
        return .idle
    }

    private func preset(_ title: String, _ icon: String, _ temperature: ClimateTemperature) -> some View {
        Button {
            draft.preview = temperature
            finishTemperature(preset: temperature)
        } label: {
            Label("\(title) \(temperature.rawValue)°", systemImage: icon)
                .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.quaternary, in: .rect(cornerRadius: 10))
        }
        .buttonStyle(ControlPressStyle())
        .controlFeedback(tappedPreset == temperature ? adjustmentProgress : .idle)
        .accessibilityHint("空调开启且可操作时提交一次，否则只存草稿")
    }

    private func finishTemperature(preset: ClimateTemperature?) {
        guard draft.preview != nil else { return }
        let controls = self.controls
        let action = draft.finish(measured: controls.measured, allowed: { controls.allowed($0) })
        draftOnly = action == nil
        if let action {
            tappedPreset = preset
            controls.send(action)
        } else {
            tappedPreset = nil
        }
    }
}
