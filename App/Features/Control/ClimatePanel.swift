import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

@MainActor
struct ComfortControls {
    let model: AppModel
    let identity: ProjectionIdentity
    /// Measured readings with any accepted or in-flight target applied.
    let measured: VehicleComfort

    /// Draft and toggle checks keep the single-flight send guard; an accepted command that
    /// waits for its readback still counts as operable.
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
    @State private var draftOnly = false

    private var measured: VehicleComfort { controls.measured }
    private var duration: ClimateDuration { draft.duration }

    private struct Tool: Identifiable {
        let id: String
        let label: String
        let icon: String
        let sensor: ClimateSwitch
        let action: ComfortCommand?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            slider
            tools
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
                        Text(title).font(.subheadline.weight(.medium)).vehicleControlText(measured[.airConditioner])
                    }
                    .padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(ControlPressStyle())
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
                if !editing { commitTemperature() }
            })
            .tint(.primary)
            .accessibilityLabel("空调目标温度")
            .accessibilityValue("\(draft.displayed.rawValue) 摄氏度")
            .accessibilityHint("空调开启且可操作时，松开提交一次，否则只存草稿")
            .accessibilityIdentifier("climate.temperature")
            Text("32°").foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .onDisappear { draft.preview = nil }
    }

    @ViewBuilder private var tools: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)
        let row = Array(repeating: GridItem(.flexible(), spacing: 4), count: 6)
        // Six icon-only toggles share one row; accessibility text sizes wrap to two rows of three.
        LazyVGrid(columns: size.isAccessibilitySize ? columns : row, spacing: 4) {
            ForEach(toolItems) { item in tool(item) }
        }
    }

    private var toolItems: [Tool] {
        [
            Tool(id: "auto", label: "自动空调", icon: "a.circle", sensor: .airConditioner,
                 action: draft.power(measured: measured)),
            Tool(id: "cabinClean", label: "座舱清洁", icon: "sparkles", sensor: .cabinClean,
                 action: measured[.cabinClean].map { .cabinClean(on: !$0, duration: duration) }),
            Tool(id: "frontDefrost", label: "前除霜", icon: "windshield.front.and.heat.waves", sensor: .frontDefrost,
                 action: draft.defrost(.front, measured: measured)),
            Tool(id: "rearDefrost", label: "后除霜", icon: "windshield.rear.and.heat.waves", sensor: .rearDefrost,
                 action: draft.defrost(.rear, measured: measured)),
            Tool(id: "purifier", label: "空气净化", icon: "leaf", sensor: .purifier,
                 action: measured[.purifier].map { .purifier(on: !$0, duration: duration) }),
            Tool(id: "steeringHeat", label: "方向盘加热", icon: "steeringwheel.and.heat.waves",
                 sensor: .steeringHeat,
                 action: measured[.steeringHeat].map { .steeringHeat(on: !$0, duration: duration) })
        ]
    }

    private func switchValue(_ sensor: ClimateSwitch) -> String {
        measured[sensor].map { $0 ? "已开启" : "已关闭" } ?? "状态未知"
    }

    private func tool(_ item: Tool) -> some View {
        let on = measured[item.sensor]
        let enabled = item.action.map { controls.allowed($0) } == true
        return Button {
            if let action = item.action { controls.send(action) }
        } label: {
            Image(systemName: item.icon).font(.title3).vehicleControlIcon(on)
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle()).disabled(!enabled)
        .accessibilityLabel(item.action?.title ?? item.label)
        .accessibilityValue(switchValue(item.sensor))
        .accessibilityIdentifier("climate.\(item.sensor.rawValue)")
    }

    private func commitTemperature() {
        guard draft.preview != nil else { return }
        let controls = self.controls
        let action = draft.finish(measured: controls.measured, allowed: { controls.allowed($0) })
        draftOnly = action == nil
        if let action { controls.send(action) }
    }
}
