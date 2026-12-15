import Foundation
import GWMCore
import GWMKit
import XCTest

final class ArtworkWidgetTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private let stamp: Int64 = 1_760_000_000_000
    private let owner = ProjectionIdentity(vin: String(repeating: "A", count: 17), ssoId: "fixture", identityEpoch: "first")

    private var sample: WidgetProjection {
        var value = WidgetProjection(version: 3, sampleAtMs: stamp, generatedAtMs: stamp, identity: owner,
                                     rangeKm: 262, evRangeKm: 126, batteryPercent: 0, locked: true,
                                     trunkOpen: false, sentinelOn: true)
        value.trunkSampleAtMs = stamp
        value.sentinelSampleAtMs = stamp
        return value
    }

    func testSettingsPreviewHasFiveLabelsWithoutBindingsAndRejectsOldIdentity() {
        let bytes = Data([1, 2, 3])
        let screen = VehicleScreen(session: .ready(owner), projection: sample)
        let preview = WidgetSnapshot.preview(screen, for: owner, artwork: bytes, at: now)
        XCTAssertEqual(preview.state, .ready)
        XCTAssertEqual(preview.artwork, bytes)
        XCTAssertEqual(preview.controls.map(\.title), ["解锁", "闭锁", "寻车", "开后备箱", "关哨兵"])
        XCTAssertEqual(preview.controls.map(\.active), [false, true, false, false, true])
        XCTAssertTrue(preview.controls.compactMap(\.action).isEmpty)
        let stale = WidgetSnapshot.preview(screen, for: owner, artwork: bytes, at: now.addingTimeInterval(301))
        XCTAssertEqual(stale.state, .stale)
        XCTAssertTrue(stale.actions.isEmpty)
        XCTAssertNil(stale.statusText)
        XCTAssertEqual(stale.projection?.fetchLabel, "—")
        XCTAssertEqual(preview.controls.map(\.available), [true, true, true, true, true])
        let empty = WidgetSnapshot.preview(VehicleScreen(session: .ready(owner)), for: owner, artwork: bytes, at: now)
        XCTAssertNil(empty.statusText)
        XCTAssertEqual(empty.projection?.fetchLabel, "暂无车况")
        XCTAssertEqual(empty.controls.map(\.available), [true, true, true, false, false])
        XCTAssertEqual(empty.controls.count, 5)
        XCTAssertTrue(empty.actions.isEmpty)
        let unavailable = WidgetSnapshot.preview(screen, for: owner, artwork: bytes, at: now, canControl: false)
        XCTAssertEqual(unavailable.state, .controlUnavailable)
        XCTAssertTrue(unavailable.actions.isEmpty)
        XCTAssertTrue(unavailable.statusText?.contains("车控未配置") == true)
        var changed = owner
        changed.identityEpoch = "second"
        for invalid in [screen, VehicleScreen(session: .ready(changed), projection: sample), VehicleScreen(session: .signedOut)] {
            let blocked = WidgetSnapshot.preview(invalid, for: changed, artwork: bytes, at: now)
            XCTAssertNil(blocked.projection)
            XCTAssertNil(blocked.artwork)
            XCTAssertTrue(blocked.controls.isEmpty)
        }
    }

    func testTimelineKeepsArtworkAndAllValidActionsWhenSampleAges() throws {
        let commands: [VehicleCommand] = [.unlock, .lock, .find, .openTrunk, .disableSentinel, .startEngine, .stopEngine]
        let actions = commands.map { WidgetAction(command: $0, binding: "test-only", id: UUID()) }
        let data = Data([4, 3, 2, 1])
        let snapshot = WidgetSnapshot(state: .ready, projection: sample, actions: actions, artwork: data)
        let timeline = CarKeyTimeline(snapshot: snapshot, at: now)
        XCTAssertTrue(timeline.future.isEmpty)
        let future = CarKeyEntry(snapshot: snapshot, at: now.addingTimeInterval(300))
        guard case let .vehicle(current) = timeline.current.content, case let .vehicle(expired) = future.content else {
            return XCTFail("Missing vehicle card")
        }
        XCTAssertEqual(current.rangeKm, 262)
        XCTAssertEqual(current.evRangeKm, 126)
        XCTAssertEqual(current.artwork, data)
        XCTAssertEqual(expired.artwork, data)
        XCTAssertEqual(snapshot.actions, Array(actions.prefix(5)))
        XCTAssertEqual(current.controls.compactMap(\.action), snapshot.actions)
        XCTAssertEqual(expired.controls.compactMap(\.action), snapshot.actions)
        XCTAssertNil(expired.status)
        XCTAssertEqual(expired.fetchLabel, current.fetchLabel)
        let fields = Mirror(reflecting: current).children.compactMap(\.label)
        XCTAssertTrue(Set(fields).isDisjoint(with: ["identity", "owner", "projection", "vin", "ssoId"]))
    }
}
