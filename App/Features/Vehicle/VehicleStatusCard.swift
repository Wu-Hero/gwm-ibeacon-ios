import GWMCore
import GWMDesign
import SwiftUI

/// The card displays measurements only. Pending actions stay on their buttons.
struct VehicleStatusCard: View {
    let snapshot: VehicleSnapshot?
    let projection: WidgetProjection?
    @Environment(\.dynamicTypeSize) private var size

    init(snapshot: VehicleSnapshot?, projection: WidgetProjection?) {
        self.snapshot = snapshot
        self.projection = projection
    }

    private var columns: Int {
        size.isAccessibilitySize ? 1 : (size >= .xxLarge ? 2 : 4)
    }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns),
                  alignment: .leading, spacing: 6) {
            VehicleStateChip(VehicleFlagStyle.lock(projection?.displayLocked() ?? snapshot?.locked))
            VehicleStateChip(VehicleFlagStyle.windows(snapshot?.windowsClosed ?? projection?.windowsClosed))
            VehicleStateChip(VehicleFlagStyle.trunk(projection?.displayTrunkOpen() ?? snapshot?.trunkOpen))
            VehicleStateChip(VehicleFlagStyle.sentinel(projection?.displaySentinelOn() ?? snapshot?.sentinelOn))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 9)
        .gwmGlass(radius: 16)
    }
}
