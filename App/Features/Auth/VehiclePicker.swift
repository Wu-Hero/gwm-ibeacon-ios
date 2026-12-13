import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct VehiclePicker: View {
    let model: AppModel

    var body: some View {
        NavigationStack {
            List {
                if let error = model.accountError {
                    AccountErrorLabel(message: error)
                }
                if model.activity == .loadingVehicles || model.activity == .restoring {
                    ProgressView("正在查询车辆…")
                } else if let choices = model.choices {
                    if choices.vehicles.isEmpty {
                        ContentUnavailableView(
                            "暂无可用车辆", systemImage: "car",
                            description: Text("请确认此账号已绑定车辆，再重新查询。")
                        )
                    } else {
                        Section("账号下的车辆") {
                            ForEach(choices.vehicles, id: \.vin) { vehicle in
                                Button {
                                    model.choose(vehicle, from: choices)
                                } label: {
                                    row(vehicle)
                                }
                                .buttonStyle(.plain)
                                .disabled(!model.available)
                            }
                        }
                    }
                }
                Section {
                    Button(action: model.loadVehicles) {
                        Label("重新查询车辆", systemImage: "arrow.clockwise")
                    }
                    .disabled(!model.available)
                    if model.activity == .selecting { ProgressView("正在选择车辆…") }
                }
                if !model.choosingVehicle { SignOutSection(model: model) }
            }
            .navigationTitle(model.choosingVehicle ? "切换车辆" : "选择车辆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.choosingVehicle {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消", action: model.closePicker).disabled(!model.available)
                    }
                }
            }
        }
    }

    private func row(_ vehicle: VehicleSummary) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(VehicleText.value(vehicle.modelName)).font(.headline)
            Text("\(VehicleText.value(vehicle.licenseNumber)) · 车架号尾号 \(String(vehicle.vin.suffix(6)))")
                .font(.subheadline).foregroundStyle(.secondary).privacySensitive()
            if vehicle.vin == model.identity?.vin {
                VehicleBadge("当前车辆", symbol: "checkmark.circle.fill", active: true)
            } else if vehicle.isDefault {
                VehicleBadge("默认车辆", symbol: "star.fill", active: true)
            }
        }
        .padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}
