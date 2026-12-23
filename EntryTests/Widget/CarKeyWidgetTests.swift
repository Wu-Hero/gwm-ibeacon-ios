import AppIntents
import Foundation
import GWMCore
import GWMKit
import XCTest

final class CarKeyWidgetTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let ms: Int64 = 1_700_000_000_000

    private var sample: WidgetProjection {
        var value = WidgetProjection(
            version: 1, sampleAtMs: ms, generatedAtMs: ms,
            lastFetchAtMs: ms,
            identity: .init(vin: nil, ssoId: nil),
            batteryPercent: 0, locked: true,
            trunkOpen: false, sentinelOn: true
        )
        value.lockSampleAtMs = ms
        value.trunkSampleAtMs = ms
        value.sentinelSampleAtMs = ms
        return value
    }

    private func vehicle(_ entry: CarKeyEntry) throws -> CarKeyVehicle {
        guard case let .vehicle(value) = entry.content else {
            throw BootstrapFailure.unavailable
        }
        return value
    }

    private func action(_ command: VehicleCommand) -> WidgetAction {
        WidgetAction(command: command, binding: "opaque-test", id: UUID())
    }

    func testPreviewsNeverReadRuntime() async throws {
        let provider = CarKeyProvider(read: { _ in
            XCTFail("Unexpected runtime access")
            throw BootstrapFailure.unavailable
        })
        for timeline in [false, true] {
            let plan = await provider.load(preview: true, timeline: timeline)
            let value = try vehicle(plan.current)
            XCTAssertEqual(value.status, "预览")
            XCTAssertEqual(value.controls.count, 5)
            XCTAssertTrue(value.controls.compactMap(\.action).isEmpty)
        }
    }

    func testNoDataAndReadbackPolicy() async {
        for timeline in [false, true] {
            let provider = CarKeyProvider(read: { allowed in
                XCTAssertEqual(allowed, timeline)
                return WidgetSnapshot(state: .noData)
            })
            let plan = await provider.load(preview: false, timeline: timeline)
            XCTAssertEqual(
                plan.current.content,
                .notice("暂无车况", "打开 App 刷新车辆数据")
            )
            XCTAssertTrue(plan.future.isEmpty)
        }
    }

    func testDistinctRecoveryStates() {
        let states: [WidgetAvailability] = [.signedOut, .needsVehicle, .noData]
        let failures: [BootstrapFailure] = [
            .configuration, .protectedData, .migrationRequired,
            .container, .noCommonGroup, .corrupt, .unavailable
        ]
        let entries = states.map {
            CarKeyEntry(snapshot: WidgetSnapshot(state: $0), at: now)
        } + failures.map { CarKeyEntry.unavailable($0, at: now) }

        var titles = Set<String>()
        for entry in entries {
            guard case let .notice(title, recovery) = entry.content else {
                return XCTFail("Expected recovery notice")
            }
            XCTAssertTrue(titles.insert(title).inserted)
            XCTAssertFalse(recovery.isEmpty)
        }
    }

    func testSharingFailureShowsSigningAdviceOnlyForRealReads() async throws {
        let provider = CarKeyProvider(read: { _ in throw BootstrapFailure.noCommonGroup })
        for timeline in [false, true] {
            let preview = await provider.load(preview: true, timeline: timeline)
            XCTAssertEqual(try vehicle(preview.current).status, "预览")
            let plan = await provider.load(preview: false, timeline: timeline)
            guard case let .notice(title, help) = plan.current.content else { return XCTFail("Expected signing advice") }
            XCTAssertTrue(title.contains("共同授权"))
            XCTAssertTrue(help.contains("App Group"))
            XCTAssertTrue(help.contains("重新签名"))
            XCTAssertTrue(plan.future.isEmpty)
        }
    }

    func testFirstCardAndPendingDirectionsSurviveDisplayTransitions() throws {
        let owner = ProjectionIdentity(vin: String(repeating: "A", count: 17), ssoId: "fixture", identityEpoch: "first")
        let empty = WidgetProjection(version: 0, generatedAtMs: ms, identity: owner)
        let explicit = [action(.unlock), action(.lock), action(.find)]
        let noData = WidgetSnapshot(state: .noData, projection: empty, actions: explicit)
        let first = try vehicle(CarKeyEntry(snapshot: noData, at: now))
        XCTAssertEqual(first.fetchLabel, "暂无车况")
        XCTAssertNil(first.status)
        XCTAssertEqual(first.controls.compactMap(\.action), explicit)
        var value = sample
        value.identity = owner
        value.trunkControl = .init(id: "tap", phase: .accepted, deadlineMs: ms + 60_000, optimisticValue: true)
        let open = action(.openTrunk)
        let close = action(.closeTrunk)
        let pending = WidgetSnapshot(state: .ready, projection: value, actions: explicit + [open, close]).forDisplay(at: now)
        XCTAssertEqual(pending.controls[3].title, "关后备箱")
        XCTAssertEqual(pending.controls[3].action, close)
        XCTAssertNil(pending.statusText)
        XCTAssertTrue(pending.controls[3].active)
        XCTAssertTrue(pending.controls[3].available)
        let later = pending.forDisplay(at: now.addingTimeInterval(60))
        XCTAssertEqual(later.controls[3].action, open)
        XCTAssertEqual(later.controls[3].title, "开后备箱")
        XCTAssertFalse(later.controls[3].active)
        XCTAssertTrue(later.controls[3].available)
        XCTAssertNil(later.statusText)
        value.refreshFailed = true
        let failed = WidgetSnapshot(state: .stale, projection: value, actions: explicit)
            .forDisplay(at: now.addingTimeInterval(61))
        XCTAssertEqual(failed.statusText, "刷新失败")
        XCTAssertEqual(failed.actions, explicit)
    }

    func testTimelineFallbackAndOverdueReload() throws {
        var value = sample
        value.nextConfirmationAtMs = ms + 3_000
        value.doorControl = .init(
            id: "door", phase: .accepted,
            deadlineMs: ms + 60_000, optimisticValue: false
        )
        value.trunkControl = .init(
            id: "trunk", phase: .accepted,
            deadlineMs: ms + 60_000, optimisticValue: true
        )
        value.sentinelControl = .init(
            id: "guard", phase: .accepted,
            deadlineMs: ms + 60_000, optimisticValue: false
        )
        let snapshot = WidgetSnapshot(state: .ready, projection: value)
        let plan = CarKeyTimeline(snapshot: snapshot, at: now)
        XCTAssertEqual(plan.reloadAfter, now.addingTimeInterval(3))
        let expired = try XCTUnwrap(plan.future.first {
            $0.date >= now.addingTimeInterval(60)
        })
        XCTAssertEqual(
            try vehicle(plan.current).controls.map(\.active),
            [true, false, false, true, false]
        )
        XCTAssertEqual(
            try vehicle(expired).controls.map(\.active),
            [false, true, false, false, true]
        )
        XCTAssertEqual(plan.future.count, 1)
        XCTAssertEqual(snapshot.projection, value)
        let last = try vehicle(XCTUnwrap(plan.future.last))
        XCTAssertNil(last.status)
        XCTAssertEqual(last.fetchLabel, value.fetchLabel)
        let late = CarKeyTimeline(snapshot: snapshot, at: expired.date)
        XCTAssertGreaterThan(late.reloadAfter, expired.date)
        XCTAssertEqual(late.current, expired)
    }

    func testAddressPendingIsPresentationOnlyAndDoesNotHideFetchTime() throws {
        var value = sample
        value.hasPosition = true
        let missing = WidgetSnapshot(state: .stale, projection: value)
        let pending = try vehicle(CarKeyEntry(snapshot: missing, at: now))
        XCTAssertEqual(pending.address, "地址待更新")
        XCTAssertEqual(pending.fetchLabel, value.fetchLabel)
        XCTAssertNil(missing.projection?.address)
        value.address = "旧位置"
        value.addressLocale = WidgetProjection.addressLanguage
        XCTAssertEqual(value.widgetAddress, "地址待更新")
        value.addressLocale = WidgetProjection.addressMarker
        XCTAssertEqual(value.widgetAddress, "旧位置")
        value.hasPosition = false
        let hidden = try vehicle(CarKeyEntry(snapshot: .init(state: .ready, projection: value), at: now))
        XCTAssertNil(hidden.address)
        XCTAssertEqual(hidden.fetchLabel, pending.fetchLabel)
    }

    func testLongAddressAddsOrderedScrollFramesToTheTimeline() throws {
        var value = sample
        value.address = "重庆市两江新区金开大道与人和大道交叉口地下停车场"
        value.addressLocale = WidgetProjection.addressMarker
        let snapshot = WidgetSnapshot(state: .ready, projection: value)
        let plan = CarKeyTimeline(snapshot: snapshot, at: now)
        XCTAssertEqual(plan.reloadAfter, now.addingTimeInterval(WidgetSnapshot.routineReloadInterval))
        XCTAssertEqual(plan.current.addressProgress, 0)
        let scroll = plan.future.filter { $0.addressProgress > 0 }
        XCTAssertGreaterThan(scroll.count, 10)
        XCTAssertLessThanOrEqual(scroll.count, 120)
        XCTAssertEqual(plan.future.map(\.date), plan.future.map(\.date).sorted())
        XCTAssertTrue(plan.future.allSatisfy { (0...1).contains($0.addressProgress) })
        let short = CarKeyTimeline(snapshot: WidgetSnapshot(state: .ready, projection: sample), at: now)
        XCTAssertTrue(short.future.allSatisfy { $0.addressProgress == 0 })
    }

    @MainActor
    func testLocalAuthenticationAndNavigation() {
        XCTAssertFalse(CarActionIntent.isDiscoverable)
        XCTAssertEqual(CarActionIntent.supportedModes, .background)
        guard case .requiresLocalDeviceAuthentication =
            CarActionIntent.authenticationPolicy else {
            return XCTFail("Local authentication required")
        }
        XCTAssertEqual(
            CarKeyWidgetView.vehicleURL?.absoluteString,
            "gwmibeacon://vehicle"
        )
    }

    func testIntentHasOnlyThreeStableParameters() {
        for command in [
            VehicleCommand.openTrunk, .closeTrunk,
            .enableSentinel, .disableSentinel
        ] {
            let original = action(command)
            let intent = CarActionIntent(original)
            let fields = Set(Mirror(reflecting: intent).children.compactMap {
                $0.label
            })
            XCTAssertEqual(fields, ["_command", "_binding", "_operationID"])
            XCTAssertEqual(intent.command, command.rawValue)
            XCTAssertEqual(intent.binding, original.binding)
            XCTAssertEqual(intent.operationID, original.id.uuidString)
            XCTAssertEqual(intent.action, original)
            XCTAssertEqual(intent.action?.id, original.id)
        }
    }

    func testIdentityMismatchRequiresRefresh() async {
        let original = action(.unlock)
        let intent = CarActionIntent(original)
        var sends = 0
        let result = await intent.submit { received in
            XCTAssertEqual(received, original)
            guard received.binding == "different-binding" else {
                return CommandOutcome(status: .cancelled)
            }
            sends += 1
            return CommandOutcome(status: .accepted)
        }
        XCTAssertEqual(sends, 0)
        XCTAssertEqual(result, .refresh)
        XCTAssertTrue(result?.rawValue.contains("打开 App 刷新") == true)
    }

    func testNoRetryOrGatewayText() async {
        let intent = CarActionIntent(action(.find))
        let success = await intent.submit { _ in CommandOutcome(status: .accepted) }
        XCTAssertNil(success)
        for status in [CommandOutcome.Status.busy, .unknown, .rejected] {
            var calls = 0
            let result = await intent.submit { _ in
                calls += 1
                return CommandOutcome(status: status, message: "private")
            }
            XCTAssertEqual(calls, 1)
            XCTAssertNotNil(result)
            XCTAssertFalse(result?.rawValue.contains("private") == true)
        }
    }

    func testInvalidActionsCannotDispatch() async {
        var malformed = CarActionIntent(action(.find))
        malformed.operationID = "invalid"
        for intent in [
            malformed, CarActionIntent(action(.startEngine)),
            CarActionIntent(action(.stopEngine))
        ] {
            let result = await intent.submit { _ in
                XCTFail("Unexpected dispatch")
                return CommandOutcome(status: .accepted)
            }
            XCTAssertEqual(result, .refresh)
        }
    }
}
