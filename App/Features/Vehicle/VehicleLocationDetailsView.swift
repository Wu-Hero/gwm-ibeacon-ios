import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct VehicleLocationDetailsView: View {
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if screen.session == .ready(identity), screen.projection?.identity.matches(identity) != false {
                    Section {
                        Label(Self.address(screen, identity: identity), systemImage: "mappin.and.ellipse")
                            .font(.headline).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("vehicle-location-address")
                        if VehiclePlace(screen) == nil {
                            Label("定位暂不可用", systemImage: "location.slash").foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        LabeledContent("车型", value: VehicleText.value(screen.summary?.modelName))
                        let lock = VehicleFlagStyle.lock(screen.snapshot?.locked ?? screen.projection?.locked)
                        LabeledContent("车锁") { VehicleStateChip(lock, size: .compact) }
                    }
                } else {
                    ContentUnavailableView("当前车辆不可用", systemImage: "car.side")
                }
            }
            .navigationTitle("车辆位置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .privacySensitive()
    }

    nonisolated static func address(_ screen: VehicleScreen, identity: ProjectionIdentity) -> String {
        guard VehiclePlace(screen)?.identity.matches(identity) == true else { return "暂无车辆位置" }
        guard let address = screen.projection?.address?.trimmingCharacters(in: .whitespacesAndNewlines),
              !address.isEmpty else { return "暂无详细地址" }
        return address
    }
}
