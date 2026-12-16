import GWMCore
import GWMKit
import SwiftUI

struct RootView: View {
    let model: AppModel
    var beacon: BeaconAutomationController? = nil
    var checkin: CheckinController? = nil
    var mapLayer: VehicleMapLayer = { model, viewport, retry in
        AnyView(VehicleMapSurface(model: model, viewport: viewport, retry: retry))
    }

    var body: some View {
        if let message = model.startupFailure {
            ScrollView {
                ContentUnavailableView {
                    Label("暂时无法读取本机数据", systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    Text(message)
                } actions: {
                    Button("重新读取", action: model.restore).buttonStyle(.borderedProminent)
                }
                .padding(.top, 64)
            }
        } else if !model.prepared {
            ProgressView("正在读取本机数据…")
        } else {
            switch model.session {
            case .signedOut:
                LoginView(model: model)
                    .accessibilityIdentifier("login-screen")
            case .needsVehicle:
                VehiclePicker(model: model)
            case let .ready(identity):
                if let screen = model.screen {
                    tabs(for: identity, screen: screen)
                        .id(identity.identityEpoch)
                        .sheet(isPresented: Binding(
                            get: { model.choosingVehicle },
                            set: { if !$0 { model.closePicker() } }
                        )) {
                            VehiclePicker(model: model)
                                .presentationDetents([.medium, .large])
                                .presentationDragIndicator(.visible)
                                .interactiveDismissDisabled(model.activity != nil)
                        }
                }
            }
        }
    }

    private func tabs(for identity: ProjectionIdentity, screen: VehicleScreen) -> some View {
        TabView(selection: Binding(get: { model.tab }, set: { model.selectTab($0) })) {
            Tab("车辆", systemImage: "car.fill", value: AppTab.vehicle) {
                NavigationStack {
                    VehicleView(model: model, screen: screen, identity: identity, mapLayer: mapLayer)
                        .toolbarBackground(.hidden, for: .tabBar)
                }
            }
            Tab("车控", systemImage: "slider.horizontal.3", value: AppTab.control) {
                NavigationStack {
                    ControlView(model: model, screen: screen, identity: identity)
                }
            }
            Tab("设置", systemImage: "gearshape.fill", value: AppTab.settings) {
                NavigationStack {
                    SettingsView(model: model, screen: screen, identity: identity, beacon: beacon,
                                 checkin: checkin)
                }
            }
        }
    }
}
