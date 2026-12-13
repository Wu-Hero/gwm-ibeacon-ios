import GWMCore
import GWMKit
import MapKit
import SwiftUI

struct VehicleView: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                VehicleMap(screen: screen, error: model.refreshError)
                VStack(spacing: 14) {
                    VehicleMetrics(snapshot: screen.snapshot)
                    QuickControls(model: model, screen: screen, identity: identity)
                }
                .padding(.horizontal, 16)
            }
            .frame(maxWidth: 780).padding(.bottom, 18)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("车辆")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { RefreshButton(model: model) }
    }
}

struct RefreshButton: ToolbarContent {
    let model: AppModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("刷新车况", systemImage: "arrow.clockwise", action: model.refresh)
                .disabled(!model.available)
        }
    }
}

private struct VehicleMap: View {
    let screen: VehicleScreen
    let error: String?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let place = VehiclePlace(screen)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Label(VehicleText.value(screen.projection?.address), systemImage: "mappin.and.ellipse")
                    .accessibilityLabel("车辆地址 \(VehicleText.value(screen.projection?.address))")
                    .font(.subheadline.weight(.medium)).privacySensitive()
                    .fixedSize(horizontal: false, vertical: true)
                VehicleHeading(screen: screen, error: error, showMileage: true)
            }
            .padding(14)
            .modifier(MapPanelStyle(opaque: reduceTransparency || place == nil))
            .padding(.horizontal, 16).padding(.top, 8)
            // Keep the map center, marker and native attribution clear of the floating panel.
            if place != nil {
                Color.clear.frame(height: typeSize.isAccessibilitySize ? 215 : 192)
            } else {
                Label("暂无车辆坐标", systemImage: "location.slash")
                    .font(.caption).foregroundStyle(.secondary).padding(.leading, 24).padding(.top, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .bottom) {
            if let place {
                Map(position: .constant(.region(MKCoordinateRegion(
                    center: place.coordinate, latitudinalMeters: 750, longitudinalMeters: 750
                ))), interactionModes: []) {
                    Marker("车辆位置", systemImage: "car.fill", coordinate: place.coordinate)
                        .tint(.indigo)
                }
                .mapStyle(.standard(elevation: .flat, emphasis: .muted))
                .mapControls { }
                .frame(height: 278)
                .privacySensitive()
            }
        }
        .clipped()
    }
}

private struct MapPanelStyle: ViewModifier {
    let opaque: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if opaque {
            content.background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
        } else {
            content.glassEffect(.regular, in: .rect(cornerRadius: 22))
        }
    }
}
