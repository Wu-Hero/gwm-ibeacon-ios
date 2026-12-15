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
            if projection?.hasRetainedControls == true {
                Label("部分开关状态来自更早的上报", systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns),
                      alignment: .leading, spacing: 6) {
                VehicleStateChip(VehicleFlagStyle.lock(projection?.locked ?? snapshot?.locked))
                VehicleStateChip(VehicleFlagStyle.windows(snapshot?.windowsClosed ?? projection?.windowsClosed))
                VehicleStateChip(VehicleFlagStyle.trunk(projection?.trunkOpen ?? snapshot?.trunkOpen))
                VehicleStateChip(VehicleFlagStyle.sentinel(projection?.sentinelOn ?? snapshot?.sentinelOn))
            }
            VehiclePendingTarget(control: projection?.doorControl, on: .lock, off: .unlock)
            VehiclePendingTarget(control: projection?.trunkControl, on: .openTrunk, off: .closeTrunk)
            VehiclePendingTarget(control: projection?.sentinelControl, on: .enableSentinel, off: .disableSentinel)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 9)
        .gwmGlass(radius: 16)
    }
}

struct VehiclePendingTarget: View {
    let control: WidgetProjection.Control?
    let on: VehicleCommand
    let off: VehicleCommand

    var body: some View {
        if let control, let target = control.optimisticValue {
            let deadline = Date(timeIntervalSince1970: Double(control.deadlineMs) / 1_000)
            if deadline > .now {
                TimelineView(.explicit([Date.now, deadline])) { context in
                    if context.date < deadline {
                        Label("目标为\((target ? on : off).title)，等待车况确认", systemImage: "clock.arrow.circlepath")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
