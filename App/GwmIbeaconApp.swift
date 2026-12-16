import Foundation
import GWMCore
import SwiftUI

@main
@MainActor
struct GwmIbeaconApp: App {
    @UIApplicationDelegateAdaptor(BeaconAppDelegate.self) private var appDelegate
    @State private var model: AppModel?
    @State private var checkin = CheckinController()
    @Environment(\.scenePhase) private var phase

    init() {
        let environment = ProcessInfo.processInfo.environment
        let isolated = NSClassFromString("XCTestCase") != nil
            || environment["XCTestConfigurationFilePath"] != nil
            || environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        let initial = isolated ? nil : AppModel(bootstrap: { try await AppServices.live() }, widgets: .live())
        _model = State(initialValue: initial)
    }

    var body: some Scene {
        WindowGroup {
            if let model {
                RootView(model: model, beacon: appDelegate.beacon, checkin: checkin)
                    .onOpenURL { model.open($0) }
                    .onChange(of: phase, initial: true) { _, next in
                        if next == .active {
                            model.setForeground(true)
                            appDelegate.beacon.reconcile(identity: model.identity, canControl: model.canControl)
                        }
                        if next == .background { model.setForeground(false) }
                        checkin.reconcile(identity: model.identity, foreground: next == .active)
                    }
                    .onChange(of: model.identity, initial: true) { _, identity in
                        appDelegate.beacon.reconcile(identity: identity, canControl: model.canControl)
                        checkin.reconcile(identity: identity, foreground: phase == .active)
                    }
                    .overlay {
                        if phase == .background { Color(uiColor: .systemBackground).ignoresSafeArea() }
                    }
            } else {
                Color.clear
            }
        }
    }
}
