import AppIntents
import GWMDesign
import GWMKit
import SwiftUI
import WidgetKit

struct CarKeyWidgetView: View {
    static let vehicleURL = URL(string: "gwmibeacon://vehicle")
    let entry: CarKeyEntry
    @Environment(\.colorScheme) private var scheme

    private var accent: Color {
        scheme == .dark ? Color(red: 0.50, green: 0.91, blue: 0.86) : Color(red: 0.0, green: 0.37, blue: 0.36)
    }

    var body: some View {
        Group {
            switch entry.content {
            case let .vehicle(vehicle):
                VStack(spacing: 0) {
                    header(vehicle)
                    Spacer(minLength: 1)
                    energy(vehicle)
                    Spacer(minLength: 1)
                    location(vehicle)
                    Spacer(minLength: 4)
                    HStack(spacing: 5) {
                        ForEach(vehicle.controls, id: \.symbol) { control in
                            controlView(control)
                        }
                    }
                    .buttonStyle(.plain)
                    .privacySensitive()
                }
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .dynamicTypeSize(...DynamicTypeSize.xLarge)
            case let .notice(title, instruction):
                VStack(alignment: .leading, spacing: 6) {
                    Label("WEY 车况", systemImage: "car.side.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(accent)
                    Text(title).font(.title3.bold())
                    Text(instruction).font(.callout)
                }
                .minimumScaleFactor(0.8)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .widgetURL(Self.vehicleURL)
        .containerBackground(for: .widget) {
            LinearGradient(colors: [Color(.systemBackground), Color(.secondarySystemBackground)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    private func header(_ vehicle: CarKeyVehicle) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "car.side.fill").foregroundStyle(accent).accessibilityHidden(true)
            Text(vehicle.modelName ?? "—").font(.subheadline.bold())
            Spacer(minLength: 0)
            VehicleBadge(vehicle.tireNormal.map { $0 ? "胎压正常" : "胎压异常" } ?? "胎压 —",
                         symbol: "tirepressure", active: vehicle.tireNormal != nil)
            VehicleBadge(vehicle.windowsClosed.map { $0 ? "车窗已关" : "车窗未关" } ?? "车窗 —",
                         symbol: "rectangle.split.2x1", active: vehicle.windowsClosed != nil)
        }
        .layoutPriority(1)
        .privacySensitive()
    }

    private func energy(_ vehicle: CarKeyVehicle) -> some View {
        let range = vehicle.evRangeKm.map { "\($0)" } ?? "—"
        let battery = vehicle.batteryPercent.map { "\($0)%" } ?? "—"
        let fuel = vehicle.fuelLiters.map { $0.formatted(.number.precision(.fractionLength(0...1))) + " L" } ?? "—"
        return HStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("纯电").font(.caption.bold())
                Text(range).font(.system(.title, design: .rounded, weight: .bold))
                Text("km").font(.caption.bold())
            }
            .foregroundStyle(accent)
            .widgetAccentable()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("纯电续航 \(range) 公里")
            Spacer(minLength: 0)
            metric(battery, name: "电量", symbol: "bolt.fill")
            Spacer(minLength: 0)
            metric(fuel, name: "油量", symbol: "fuelpump.fill")
        }
        .monospacedDigit()
        .privacySensitive()
    }

    private func metric(_ value: String, name: String, symbol: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.caption).foregroundStyle(accent)
            Text(value).font(.subheadline.weight(.semibold))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name) \(value)")
    }

    private func location(_ vehicle: CarKeyVehicle) -> some View {
        let sampled = vehicle.sampledAt?.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()) ?? "—"
        return HStack(spacing: 4) {
            Image(systemName: "location.fill").foregroundStyle(accent).accessibilityHidden(true)
            Text(vehicle.address ?? "—")
                .accessibilityLabel("位置 \(vehicle.address ?? "未知")")
                .privacySensitive()
            Spacer(minLength: 0)
            if let status = vehicle.status {
                Text(status).fontWeight(.bold).foregroundStyle(accent).layoutPriority(1)
            }
            HStack(spacing: 3) {
                Image(systemName: "clock")
                Text(sampled).monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("采集时间 \(sampled)")
            .layoutPriority(1)
            .privacySensitive()
        }
        .font(.caption2)
    }

    @ViewBuilder
    private func controlView(_ control: CarKeyVehicle.Control) -> some View {
        if let action = control.action {
            Button(intent: CarActionIntent(action)) {
                controlLabel(control)
            }
            .accessibilityLabel(Text(control.buttonTitle))
            .accessibilityValue(Text(control.value))
        } else {
            controlLabel(control)
                .accessibilityLabel(Text(control.title))
                .accessibilityValue(Text(control.value.isEmpty ? "暂不可用" : control.value + "，暂不可用"))
                .accessibilityHint("打开 App 刷新车况")
        }
    }

    private func controlLabel(_ control: CarKeyVehicle.Control) -> some View {
        VehicleActionLabel(symbol: control.symbol, title: control.buttonTitle, active: control.active, compact: true)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.primary.opacity(control.action == nil ? 0.035 : 0.085),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
    }
}

private extension CarKeyVehicle.Control {
    var buttonTitle: String {
        switch action?.command {
        case .openTrunk: "开后备箱"
        case .closeTrunk: "关后备箱"
        case .enableSentinel: "开哨兵"
        case .disableSentinel: "关哨兵"
        default: title
        }
    }
}
