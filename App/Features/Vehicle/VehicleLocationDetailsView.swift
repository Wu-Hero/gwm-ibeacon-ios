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
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                            LabeledContent("位置状态", value: Self.status(screen, identity: identity, nowMs: nowMs))
                        }
                        if VehiclePlace(screen) != nil {
                            LabeledContent("位置上报时间", value: VehicleText.time(VehiclePlace.sampleTime(in: screen)))
                        }
                    } footer: {
                        Text("位置来自车辆上报，可能与车辆当前所在地点有差异。")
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

    nonisolated static func status(_ screen: VehicleScreen, identity: ProjectionIdentity, nowMs: Int64) -> String {
        guard VehiclePlace(screen)?.identity.matches(identity) == true,
              let sampled = VehiclePlace.sampleTime(in: screen), sampled > 0 else { return "暂不可用" }
        guard sampled <= nowMs else { return "等待车辆更新" }
        return nowMs - sampled >= 300_000 ? "位置已过期" : "最近上报"
    }
}
