import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

/// Every measured switch on the vehicle page in one place: lock, windows, trunk and
/// sentinel. Colour carries the reading first; the glyph and the label stay for colour
/// blind users and screen readers. The pending-target lines moved here from the row of
/// control buttons so one state never has two looks.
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
        VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns),
                      alignment: .leading, spacing: 6) {
                VehicleStateChip(VehicleFlagStyle.lock(projection?.locked ?? snapshot?.locked))
                VehicleStateChip(VehicleFlagStyle.windows(snapshot?.windowsClosed ?? projection?.windowsClosed))
                VehicleStateChip(VehicleFlagStyle.trunk(projection?.trunkOpen ?? snapshot?.trunkOpen))
                VehicleStateChip(VehicleFlagStyle.sentinel(projection?.sentinelOn ?? snapshot?.sentinelOn))
            }
            if let target = projection?.doorControl?.optimisticValue {
                pending(target ? "目标为闭锁，等待车况确认" : "目标为解锁，等待车况确认")
            }
            if let target = projection?.trunkControl?.optimisticValue {
                pending(target ? "目标为开启后备箱，等待车况确认" : "目标为关闭后备箱，等待车况确认")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 9)
        .gwmGlass(radius: 16)
    }

    private func pending(_ text: String) -> some View {
        Label(text, systemImage: "clock.arrow.circlepath")
            .font(.caption2)
            .foregroundStyle(Color(uiColor: .secondaryLabel))
    }
}
