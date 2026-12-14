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
            try vehicle(expired).controls.map(\.active),
            [false, true, false, false, true]
        )
        XCTAssertEqual(
            try vehicle(plan.current).controls.map(\.active),
            [true, false, false, true, false]
        )
        XCTAssertEqual(snapshot.projection, value)
        let last = try vehicle(XCTUnwrap(plan.future.last))
        XCTAssertTrue(last.status?.contains("待刷新") == true)
        XCTAssertEqual(last.sampledAt, now)
        let late = CarKeyTimeline(snapshot: snapshot, at: expired.date)
        XCTAssertGreaterThan(late.reloadAfter, expired.date)
        XCTAssertEqual(late.current, expired)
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
        XCTAssertTrue(result.rawValue.contains("打开 App 刷新"))
    }

    func testNoRetryOrGatewayText() async {
        let intent = CarActionIntent(action(.find))
        for status in [CommandOutcome.Status.busy, .unknown, .rejected] {
            var calls = 0
            let result = await intent.submit { _ in
                calls += 1
                return CommandOutcome(status: status, message: "private")
            }
            XCTAssertEqual(calls, 1)
            XCTAssertNotEqual(result, .accepted)
            XCTAssertFalse(result.rawValue.contains("private"))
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
