import UIKit

/// Process entry for the automatic iBeacon feature. Core Location can launch the app
/// into the background to deliver monitor events, so the controller starts here before
/// any SwiftUI content is created. Launch options are intentionally not inspected.
@MainActor
final class BeaconAppDelegate: NSObject, UIApplicationDelegate {
    let beacon = BeaconAutomationController()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        beacon.bootstrap()
        return true
    }
}
