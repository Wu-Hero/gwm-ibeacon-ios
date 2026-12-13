import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class WidgetRuntimeTests: ServiceTestCase {
    private let time = TestClock()
    private var owner: ProjectionIdentity { Fixture.session().vehicleIdentity! }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
        try observe(trunk: false, sentinel: false)
    }

    private func observe(trunk: Bool?, sentinel: Bool?) throws {
        let stamp = time.now.gwmMilliseconds
        let sample = VehicleSnapshot(capturedAtMs: stamp, locked: true, trunkOpen: trunk, sentinelOn: sentinel)
        try ledger.update(identity: owner, nowMs: stamp) { state, _ in
            ProjectionBuilder.merge(sample, into: &state, identity: owner, nowMs: stamp)
        }
    }

    private func runtime(_ mock: MockTransport, role: AppBootstrap.Role = .widget, controls: Bool = true) async throws -> VehicleRuntime {
        let config = try RuntimeConfiguration([
            "GWMGroupID": "fixture", "GWMBusinessKey": "fixture", "GWMBusinessSecret": "fixture",
            "GWMControlCredential": controls ? "synthetic" : ""
        ])
        let clock = time
        return try await AppBootstrap.prepare(role, config: config, db: store.db, transport: mock, clock: { clock.now })
    }

    private func action(_ command: VehicleCommand, from widget: VehicleRuntime) async throws -> WidgetAction {
        let snapshot = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(snapshot.actions.count, 5)
        let action = try XCTUnwrap(snapshot.actions.first { $0.command == command })
        XCTAssertFalse(action.binding.contains(Fixture.vin))
        return action
    }

    func testAuthenticationMissingControlAndStaleCardsMakeNoRequests() async throws {
        let mock = MockTransport { _ in XCTFail("No network"); return (500, "") }
        let widget = try await runtime(mock)
        let readOnly = try await runtime(mock, controls: false)
        let view = try await readOnly.widgetSnapshot(allowDueReadback: true)
        XCTAssertEqual(view.state, .controlUnavailable)
        XCTAssertTrue(view.actions.isEmpty)
        let trunk = try await action(.openTrunk, from: widget)
        let guardAction = try await action(.enableSentinel, from: widget)
        let lock = try await action(.unlock, from: widget)
        let forbidden = try await widget.performWidget(lock, authenticated: false)
        let unavailable = try await readOnly.performWidget(lock, authenticated: true)
        XCTAssertEqual(forbidden.status, .cancelled)
        XCTAssertEqual(unavailable.status, .cancelled)
        time.advance(1)
        try observe(trunk: true, sentinel: true)
        time.advance(1)
        try observe(trunk: false, sentinel: false)
        for old in [trunk, guardAction] {
            let result = try await widget.performWidget(old, authenticated: true)
            XCTAssertEqual(result.status, .cancelled)
        }
        time.advance(301)
        let stale = try await widget.performWidget(lock, authenticated: true)
        XCTAssertEqual(stale.status, .cancelled)
        try store.seed(Fixture.session(epoch: "second", vin: Fixture.otherVIN))
        let other = try await widget.performWidget(lock, authenticated: true)
        XCTAssertEqual(other.status, .cancelled)
        let count = await mock.count()
        XCTAssertEqual(count, 0)
    }

    func testOldPresentationStartsClockAtTapAndRedeliverySendsOnce() async throws {
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let first = try await runtime(mock)
        let button = try await action(.find, from: first)
        time.advance(90)
        let second = try await runtime(mock)
        async let a = first.performWidget(button, authenticated: true)
        async let b = second.performWidget(button, authenticated: true)
        let outcomes = try await [a, b]
        XCTAssertEqual(outcomes.filter { $0.status == .accepted }.count, 1)
        let entry = try XCTUnwrap(ledger.load().entries.first)
        XCTAssertEqual(entry.createdAtMs, time.now.gwmMilliseconds)
        XCTAssertEqual(entry.id, button.id.uuidString)
        time.advance(65)
        try ledger.update(identity: owner, nowMs: time.now.gwmMilliseconds) { state, _ in state.entries = [] }
        let replay = try await second.performWidget(button, authenticated: true)
        XCTAssertEqual(replay.status, .cancelled)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
    }

    func testSentinelConfirmationIsSharedWithForegroundRefresh() async throws {
        let entered = TestLatch(), release = TestLatch()
        let mock = MockTransport { request in
            if request.httpMethod == "GET" {
                await entered.signal()
                await release.wait()
                return (200, #"{"code":0,"data":{"acquisitionTime":1760000002000,"sentinelModests":1}}"#)
            }
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            XCTAssertTrue(body.contains(#""0x20":{"sentinelMode":{"operationType":"1"}}"#))
            return (200, #"{"code":0}"#)
        }
        let widget = try await runtime(mock)
        let app = try await runtime(mock, role: .app)
        let button = try await action(.enableSentinel, from: widget)
        let result = try await widget.performWidget(button, authenticated: true)
        XCTAssertEqual(result.status, .accepted)
        time.advance(3)
        let preview = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(preview.projection?.sentinelOn, false)
        XCTAssertEqual(preview.projection?.displaySentinelOn(), true)
        let before = await mock.count("getLastStatus")
        XCTAssertEqual(before, 0)
        async let refresh = app.service.refresh()
        await entered.wait()
        _ = try await widget.widgetSnapshot(allowDueReadback: true)
        await release.signal()
        let refreshed = try await refresh
        XCTAssertEqual(refreshed.sentinelControl?.phase, .confirmed)
        let after = try await widget.widgetSnapshot(allowDueReadback: true)
        XCTAssertNil(after.projection?.nextConfirmationAtMs)
        XCTAssertEqual(after.projection?.sentinelOn, true)
        XCTAssertTrue(after.actions.contains { $0.command == .disableSentinel })
        let queries = await mock.count("getLastStatus")
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(queries, 1)
        XCTAssertEqual(sends, 1)
    }

    func testAppAndWidgetCannotDispatchToSameResourceInFlight() async throws {
        let entered = TestLatch(), release = TestLatch()
        let mock = MockTransport { _ in
            await entered.signal()
            await release.wait()
            return (200, #"{"code":0}"#)
        }
        let widget = try await runtime(mock)
        let app = try await runtime(mock, role: .app)
        let action = try await action(.openTrunk, from: widget)
        async let first = widget.performWidget(action, authenticated: true)
        await entered.wait()
        let second = try await app.perform(.openTrunk, for: owner)
        await release.signal()
        let receipt = try await first
        XCTAssertEqual(receipt.status, .accepted)
        XCTAssertNotEqual(second.status, .accepted)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    func testRenewalExhaustsClickBudgetAndCannotSend() async throws {
        var session = Fixture.session()
        session.securityToken = ""
        try store.seed(session)
        let clock = time
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.lastPathComponent, "generate-token")
            XCTAssertLessThanOrEqual(request.timeoutInterval, 1)
            clock.advance(2)
            return (200, #"{"code":0,"data":"synthetic"}"#)
        }
        let widget = try await runtime(mock)
        let button = try await action(.find, from: widget)
        let result = try await widget.performWidget(button, authenticated: true, started: time.now.addingTimeInterval(-59))
        XCTAssertEqual(result.status, .cancelled)
        let sends = await mock.count("sendCmd")
        let renewals = await mock.count("generate-token")
        XCTAssertEqual(sends, 0)
        XCTAssertEqual(renewals, 1)
    }

    func testSentinelOppositeMeasurementAndTimeoutWithdrawTarget() async throws {
        let widget = try await runtime(MockTransport { _ in (200, #"{"code":0}"#) })
        let button = try await action(.enableSentinel, from: widget)
        _ = try await widget.performWidget(button, authenticated: true)
        time.advance(1)
        try observe(trunk: nil, sentinel: false)
        let opposite = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(opposite.projection?.displaySentinelOn(), false)
        time.advance(59)
        let expired = try await widget.widgetSnapshot(allowDueReadback: true)
        XCTAssertEqual(expired.projection?.sentinelControl?.phase, .unconfirmed)
        XCTAssertNil(expired.projection?.sentinelControl?.optimisticValue)
        XCTAssertNil(expired.projection?.nextConfirmationAtMs)
    }
}
