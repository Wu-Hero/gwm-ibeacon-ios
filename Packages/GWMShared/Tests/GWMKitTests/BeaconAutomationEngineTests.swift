import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class BeaconAutomationEngineTests: ServiceTestCase {
    private let time = TestClock()
    private var engine: BeaconAutomationEngine!
    private let beacon = BeaconIdentity(uuid: "d6f988946efb48268e17f7dd7152327a", major: 7, minor: 9)!
    private var owner: ProjectionIdentity { Fixture.session().vehicleIdentity! }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
        let clock = time
        engine = BeaconAutomationEngine(layout: layout, clock: { clock.now })
    }

    private func nowMs() -> Int64 { time.now.gwmMilliseconds }

    @discardableResult
    private func activate() throws -> BeaconBinding {
        let binding = try engine.saveBinding(beacon, owner: owner)
        try engine.setEnabled(true, owner: owner)
        return binding
    }

    private func runtime(_ mock: MockTransport, controls: Bool = true) async throws -> VehicleRuntime {
        let config = try RuntimeConfiguration([
            "GWMGroupID": "fixture", "GWMBusinessKey": "fixture", "GWMBusinessSecret": "fixture",
            "GWMControlCredential": controls ? "synthetic" : ""
        ])
        let clock = time
        return try await AppBootstrap.prepare(.app, config: config, db: store.db, transport: mock, clock: { clock.now })
    }


    /// Install an accepted unlock operation that still holds the `locked` resource.
    private func installInFlightUnlock(at stamp: Int64) throws {
        try ledger.update(identity: owner, nowMs: stamp) { state, _ in
            var entry = CommandLedgerEntry(
                id: UUID().uuidString, resource: .locked, command: "unlock",
                phase: .accepted, target: .init(locked: false), createdAtMs: stamp
            )
            entry.identity = owner
            entry.source = .beacon
            entry.sentAtMs = stamp
            entry.receiptAtMs = stamp
            entry.deadlineMs = stamp + 60_000
            entry.confirmDueAtMs = stamp + 3_000
            state.entries.append(entry)
        }
    }

    func testClaimPersistsBoundaryBeforeNetworkAndEnterSendsUnlockFromBeaconSource() async throws {
        try activate()
        let t0 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t0, receivedAtMs: t0)
        time.advance(5)
        let t1 = nowMs()
        let claim = try engine.claim(presence: .inside, eventDateMs: t1, receivedAtMs: t1)
        guard case let .dispatch(boundary) = claim else { return XCTFail("Expected a dispatchable boundary") }
        XCTAssertEqual(boundary.direction, .enter)
        XCTAssertEqual(try engine.state().boundary.adopted, .inside)
        let mock = MockTransport { _ in (200, #"{"code":"000000"}"#) }
        let rt = try await runtime(mock)
        let outcome = await engine.dispatch(boundary, runtime: rt, started: time.now, deadlineMs: t1 + 20_000)
        XCTAssertEqual(outcome, .accepted)
        let calls = await mock.count("sendCmd")
        XCTAssertEqual(calls, 1)
        let entries = try ledger.load().entries
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.source, .beacon)
        XCTAssertEqual(entries.first?.command, "unlock")
        XCTAssertEqual(entries.first?.phase, .accepted)
        XCTAssertEqual(try engine.state().unlockActionTimesMs.count, 1)
    }

    func testSameBoundaryDeliveredTwiceSendsOnce() async throws {
        try activate()
        let t0 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t0, receivedAtMs: t0)
        time.advance(5)
        let t1 = nowMs()
        guard case let .dispatch(boundary) = try engine.claim(
            presence: .inside, eventDateMs: t1, receivedAtMs: t1
        ) else { return XCTFail("Expected a dispatchable boundary") }
        let mock = MockTransport { _ in (200, #"{"code":"000000"}"#) }
        let rt = try await runtime(mock)
        let first = await engine.dispatch(boundary, runtime: rt, started: time.now, deadlineMs: t1 + 20_000)
        XCTAssertEqual(first, .accepted)
        let duplicate = try engine.claim(presence: .inside, eventDateMs: t1, receivedAtMs: nowMs())
        XCTAssertEqual(duplicate, .ignored(.duplicate))
        time.advance(2)
        let replay = try engine.claim(presence: .inside, eventDateMs: nowMs(), receivedAtMs: nowMs())
        XCTAssertEqual(replay, .ignored(.duplicate))
        let calls = await mock.count("sendCmd")
        XCTAssertEqual(calls, 1)
    }

    func testDisabledClaimConsumesBoundaryWithoutNetwork() throws {
        _ = try engine.saveBinding(beacon, owner: owner)
        let t0 = nowMs()
        let first = try engine.claim(presence: .inside, eventDateMs: t0, receivedAtMs: t0)
        XCTAssertEqual(first, .adopted(.inside))
        time.advance(1)
        let t1 = nowMs()
        let second = try engine.claim(presence: .outside, eventDateMs: t1, receivedAtMs: t1)
        XCTAssertEqual(second, .blocked(.disabled))
        XCTAssertEqual(try engine.state().boundary.adopted, .outside)
    }

    func testIdentityChangeBlocksAndConsumesBoundary() throws {
        try activate()
        let t0 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t0, receivedAtMs: t0)
        try store.seed(Fixture.session(epoch: "second"))
        time.advance(1)
        let t1 = nowMs()
        let claim = try engine.claim(presence: .inside, eventDateMs: t1, receivedAtMs: t1)
        XCTAssertEqual(claim, .blocked(.identityChanged))
        XCTAssertEqual(try engine.state().boundary.adopted, .inside)
    }

    func testUnlockBrakeBlocksFifthUnlockButNeverBlocksLock() async throws {
        try activate()
        let now = nowMs()
        let store = BeaconAutomationStore(layout: layout)
        _ = try store.update { state, _ in
            state.unlockActionTimesMs = [now - 1_000, now - 2_000, now - 3_000, now - 4_000]
        }
        time.advance(1)
        let t1 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t1, receivedAtMs: t1)
        time.advance(1)
        let enterAt = nowMs()
        let blocked = try engine.claim(presence: .inside, eventDateMs: enterAt, receivedAtMs: enterAt)
        XCTAssertEqual(blocked, .blocked(.unlockBrake))
        time.advance(1)
        let exitAt = nowMs()
        guard case let .dispatch(boundary) = try engine.claim(
            presence: .outside, eventDateMs: exitAt, receivedAtMs: exitAt
        ) else { return XCTFail("Exit must be dispatchable regardless of the unlock brake") }
        XCTAssertEqual(boundary.direction, .exit)
        let mock = MockTransport { _ in (200, #"{"code":"000000"}"#) }
        let rt = try await runtime(mock)
        let outcome = await engine.dispatch(boundary, runtime: rt, started: time.now, deadlineMs: exitAt + 20_000)
        XCTAssertEqual(outcome, .accepted)
        let entries = try ledger.load().entries
        XCTAssertEqual(entries.last?.command, "lock")
        XCTAssertEqual(entries.last?.source, .beacon)
    }

    func testExitBusyReadsBackOnceAndRetriesTheLock() async throws {
        try activate()
        let t0 = nowMs()
        try installInFlightUnlock(at: t0)
        time.advance(5)
        let t1 = nowMs()
        try engine.noteInitial(.inside, eventDateMs: t1, receivedAtMs: t1)
        time.advance(1)
        let t2 = nowMs()
        guard case let .dispatch(boundary) = try engine.claim(
            presence: .outside, eventDateMs: t2, receivedAtMs: t2
        ) else { return XCTFail("Expected an exit boundary") }
        let clock = time
        let mock = MockTransport { request in
            if request.httpMethod == "GET" {
                let stamp = clock.now.gwmMilliseconds
                return (200, #"{"code":"000000","data":{"acquisitionTime":\#(stamp),"mainDrveDoorLockSts":1}}"#)
            }
            return (200, #"{"code":"000000"}"#)
        }
        let rt = try await runtime(mock)
        let outcome = await engine.dispatch(boundary, runtime: rt, started: time.now, deadlineMs: t2 + 20_000)
        XCTAssertEqual(outcome, .accepted)
        let gets = await mock.count("getLastStatus")
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(gets, 1)
        XCTAssertEqual(sends, 1)
        let entries = try ledger.load().entries
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first?.phase, .confirmed)
        XCTAssertEqual(entries.last?.command, "lock")
        XCTAssertEqual(entries.last?.source, .beacon)
        XCTAssertNil(try engine.state().deferredLock)
    }

    func testExitBusyWithoutSettlementPersistsDeferredLockAndNextLaunchSendsOnce() async throws {
        try activate()
        let t0 = nowMs()
        try installInFlightUnlock(at: t0)
        time.advance(5)
        let t1 = nowMs()
        try engine.noteInitial(.inside, eventDateMs: t1, receivedAtMs: t1)
        time.advance(1)
        let t2 = nowMs()
        guard case let .dispatch(boundary) = try engine.claim(
            presence: .outside, eventDateMs: t2, receivedAtMs: t2
        ) else { return XCTFail("Expected an exit boundary") }
        let clock = time
        let mock = MockTransport { request in
            if request.httpMethod == "GET" {
                let stamp = clock.now.gwmMilliseconds
                return (200, #"{"code":"000000","data":{"acquisitionTime":\#(stamp),"mainDrveDoorLockSts":0}}"#)
            }
            return (200, #"{"code":"000000"}"#)
        }
        let rt = try await runtime(mock)
        let first = await engine.dispatch(boundary, runtime: rt, started: time.now, deadlineMs: t2 + 20_000)
        XCTAssertEqual(first, .lockPending)
        XCTAssertNotNil(try engine.state().deferredLock)
        let earlySends = await mock.count("sendCmd")
        XCTAssertEqual(earlySends, 0)

        time.advance(70)
        let resumed = await engine.runDeferredLockIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000
        )
        XCTAssertEqual(resumed, .accepted)
        XCTAssertNil(try engine.state().deferredLock)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
        let again = await engine.runDeferredLockIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000
        )
        XCTAssertNil(again)
        let finalSends = await mock.count("sendCmd")
        XCTAssertEqual(finalSends, 1)
    }

    func testDeferredLockExpiresAfterTenMinutes() async throws {
        try activate()
        let t0 = nowMs()
        let store = BeaconAutomationStore(layout: layout)
        _ = try store.update { state, _ in
            state.deferredLock = BeaconDeferredLock(owner: owner, createdAtMs: t0)
        }
        time.advance(601)
        let mock = MockTransport { _ in XCTFail("Expired deferral must not use the network"); return (500, "") }
        let rt = try await runtime(mock)
        let outcome = await engine.runDeferredLockIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000
        )
        XCTAssertEqual(outcome, .lockDeferredDropped)
        XCTAssertNil(try engine.state().deferredLock)
        let calls = await mock.count()
        XCTAssertEqual(calls, 0)
    }

    func testSaveBindingRefreshesGenerationAndClearsBoundary() throws {
        let first = try activate()
        let t0 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t0, receivedAtMs: t0)
        time.advance(1)
        let t1 = nowMs()
        guard case .dispatch = try engine.claim(presence: .inside, eventDateMs: t1, receivedAtMs: t1) else {
            return XCTFail("Expected an enter boundary")
        }
        let replacement = BeaconIdentity(uuid: "11111111222233334444555566667777", major: 1, minor: 2)!
        let next = try engine.saveBinding(replacement, owner: owner)
        XCTAssertNotEqual(first.generation, next.generation)
        let state = try engine.state()
        XCTAssertNil(state.boundary.adopted)
        XCTAssertNil(state.deferredLock)
        XCTAssertEqual(state.unlockActionTimesMs, [])
        XCTAssertTrue(state.enabled)
    }

    func testDisableClearsPendingWorkAndTimestamps() throws {
        try activate()
        let t0 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t0, receivedAtMs: t0)
        let store = BeaconAutomationStore(layout: layout)
        _ = try store.update { state, _ in
            state.unlockActionTimesMs = [t0]
            state.deferredLock = BeaconDeferredLock(owner: owner, createdAtMs: t0)
        }
        time.advance(1)
        let t1 = nowMs()
        _ = try engine.claim(presence: .inside, eventDateMs: t1, receivedAtMs: t1)
        try engine.setEnabled(false, owner: owner)
        let state = try engine.state()
        XCTAssertFalse(state.enabled)
        XCTAssertNil(state.boundary.adopted)
        XCTAssertNil(state.deferredLock)
        XCTAssertEqual(state.unlockActionTimesMs, [])
    }

    func testCorruptedStateFallsBackToDisabledBaselineWithoutTouchingLedger() throws {
        try Data("not json".utf8).write(to: layout.url(BeaconAutomationStore.fileName))
        let before = try ledger.load()
        let state = try engine.state()
        XCTAssertFalse(state.enabled)
        XCTAssertNil(state.binding)
        XCTAssertEqual(try ledger.load(), before)
        let logClock = time
        let log = DiagnosticsLog(layout: layout, now: { logClock.now })
        let events = try diagnosticEvents(try log.export()).filter { $0.kind == "beacon" }
        XCTAssertTrue(events.contains { $0.outcome == "corrupted" })
        XCTAssertFalse(try engine.state().enabled)
    }

    func testBeaconDiagnosticsSanitizeAllowlistedValues() throws {
        let logClock = time
        let log = DiagnosticsLog(layout: layout, now: { logClock.now })
        let stamp = nowMs()
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "enter", outcome: "wake"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "evil", outcome: "rm -rf"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "admitted", source: "beacon", outcome: "pending"))
        let events = try diagnosticEvents(try log.export()).filter { $0.ts == stamp }
        let beaconEvents = events.filter { $0.kind == "beacon" }
        XCTAssertTrue(beaconEvents.contains { $0.source == "enter" && $0.outcome == "wake" })
        XCTAssertTrue(beaconEvents.contains { $0.source == nil && $0.outcome == "unknown" })
        let command = events.first { $0.kind == "admitted" }
        XCTAssertEqual(command?.source, "beacon")
    }
}
