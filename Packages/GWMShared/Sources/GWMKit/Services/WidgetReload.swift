import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Asks WidgetKit to render the ledger's pending target while a command is still running.
enum WidgetReload {
    static func request() {
        #if os(iOS) && canImport(WidgetKit)
        Task { @MainActor in WidgetCenter.shared.reloadTimelines(ofKind: "CarKeyWidget") }
        #endif
    }
}
