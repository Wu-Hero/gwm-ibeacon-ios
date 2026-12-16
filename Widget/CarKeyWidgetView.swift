import AppIntents
import GWMDesign
import GWMKit
import SwiftUI
import UIKit
import WidgetKit

struct CarKeyWidgetView: View {
    static let vehicleURL = URL(string: "gwmibeacon://vehicle")
    let entry: CarKeyEntry
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        cardContent
            .widgetURL(Self.vehicleURL)
            .containerBackground(for: .widget) { WidgetGlassBackground(reduceTransparency: reduceTransparency) }
    }

    var cardContent: some View {
        Group {
            switch entry.content {
            case let .vehicle(vehicle):
                VehicleWidgetCard(
                    rangeKm: vehicle.rangeKm, evRangeKm: vehicle.evRangeKm,
                    fuelRangeKm: vehicle.fuelRangeKm,
                    tireNormal: vehicle.tireNormal, windowsClosed: vehicle.windowsClosed,
                    address: vehicle.address, fetchLabel: vehicle.fetchLabel,
                    status: vehicle.status, artwork: vehicle.artwork,
                    addressScroll: entry.addressProgress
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
    }

    @ViewBuilder
    private func controlView(_ control: CarKeyVehicle.Control) -> some View {
        if let action = control.action {
            Button(intent: CarActionIntent(action)) {
                controlLabel(control)
            }
            .accessibilityLabel(Text(control.title))
            .accessibilityValue(Text(control.value))
        } else {
            controlLabel(control)
                .accessibilityLabel(Text(control.title))
                .accessibilityValue(Text(control.value.isEmpty ? "暂不可用" : control.value + "，暂不可用"))
                .accessibilityHint("可打开 App 查看车况")
        }
    }

    private func controlLabel(_ control: CarKeyVehicle.Control) -> some View {
        VehicleActionLabel(symbol: control.symbol, title: control.title, active: control.active,
                           compact: true)
            .opacity(control.available ? 1 : 0.5)
    }
}

/// WidgetKit renders a static snapshot without live blur, so the container rebuilds the
/// glass look with translucent fills and a specular top light instead of a flat gradient.
struct WidgetGlassBackground: View {
    @Environment(\.colorScheme) private var scheme
    let reduceTransparency: Bool

    init(reduceTransparency: Bool) {
        self.reduceTransparency = reduceTransparency
    }

    var body: some View {
        if reduceTransparency {
            Color(uiColor: .systemBackground)
        } else {
            ZStack {
                LinearGradient(colors: scheme == .dark
                               ? [Color(red: 0.14, green: 0.17, blue: 0.21), Color(red: 0.07, green: 0.09, blue: 0.12)]
                               : [Color(red: 0.95, green: 0.97, blue: 1.00), Color(red: 0.85, green: 0.90, blue: 0.97)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                LinearGradient(colors: [Color.white.opacity(scheme == .dark ? 0.10 : 0.55), .clear],
                               startPoint: .top, endPoint: .center)
            }
        }
    }
}
