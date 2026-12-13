import Foundation
import SwiftUI

@main
@MainActor
struct GwmIbeaconApp: App {
    @State private var model: AppModel?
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
                RootView(model: model)
                    .onOpenURL { model.open($0) }
                    .onChange(of: phase, initial: true) { _, next in
                        if next == .active { model.setForeground(true) }
                        if next == .background { model.setForeground(false) }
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
