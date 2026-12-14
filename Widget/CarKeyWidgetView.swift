import AppIntents
import GWMDesign
import GWMKit
import SwiftUI
import WidgetKit

struct CarKeyWidgetView: View {
    static let vehicleURL = URL(string: "gwmibeacon://vehicle")
    let entry: CarKeyEntry

    var body: some View {
        Group {
            switch entry.content {
            case let .vehicle(vehicle):
                VehicleWidgetCard(
                    rangeKm: vehicle.rangeKm, evRangeKm: vehicle.evRangeKm,
                    fuelRangeKm: vehicle.fuelRangeKm,
                    batteryPercent: vehicle.batteryPercent, fuelLiters: vehicle.fuelLiters,
                    tireNormal: vehicle.tireNormal, windowsClosed: vehicle.windowsClosed,
                    address: vehicle.address, sampledAt: vehicle.sampledAt, modelName: vehicle.modelName,
                    status: vehicle.status, artwork: vehicle.artwork
                ) {
                    ForEach(vehicle.controls, id: \.symbol) { control in
                        controlView(control)
                    }
                }
                .privacySensitive()
            case let .notice(title, instruction):
                VStack(alignment: .leading, spacing: 6) {
                    Label("WEY 车况", systemImage: "car.side.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(.teal)
                    Text(title).font(.title3.bold())
                    Text(instruction).font(.callout)
                }
                .padding(.horizontal, 13).padding(.vertical, 9)
                .minimumScaleFactor(0.8)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .widgetURL(Self.vehicleURL)
        .containerBackground(for: .widget) {
            LinearGradient(colors: [Color(.systemBackground), Color(.secondarySystemBackground)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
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

private extension WidgetSnapshot.Control {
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
