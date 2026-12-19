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
        // Injected wait keeps the post-acceptance confirmation read from sleeping for
        // real. Tests that need the clock past the confirm-due time build their own
        // engine and advance the clock inside their injected closure.
        engine = BeaconAutomationEngine(layout: layout, clock: { clock.now }, waitUntilDue: { _ in })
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

    /// Install an accepted lock operation that still holds the `locked` resource.
    private func installInFlightLock(at stamp: Int64) throws {
        try ledger.update(identity: owner, nowMs: stamp) { state, _ in
            var entry = CommandLedgerEntry(
                id: UUID().uuidString, resource: .locked, command: "lock",
                phase: .accepted, target: .init(locked: true), createdAtMs: stamp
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
        // Tight budget: the confirmation due time (receipt + 3 s, +2 s margin) exceeds the
        // deadline, so the readback below stays the only status GET.
        let outcome = await engine.dispatch(boundary, runtime: rt, started: time.now, deadlineMs: t2 + 4_500)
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
        XCTAssertNil(try engine.state().pendingAction)
    }

    func testExitBusyWithoutSettlementPersistsPendingActionAndNextLaunchSendsOnce() async throws {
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
        let pending = try engine.state().pendingAction
        XCTAssertNotNil(pending)
        XCTAssertEqual(pending?.phase, .pending)
        XCTAssertEqual(pending?.direction, .exit)
        let earlySends = await mock.count("sendCmd")
        XCTAssertEqual(earlySends, 0)

        time.advance(70)
        let resumed = await engine.runPendingActionIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000, currentPresence: .outside
        )
        XCTAssertEqual(resumed, .accepted)
        XCTAssertNil(try engine.state().pendingAction)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
        let again = await engine.runPendingActionIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000, currentPresence: .outside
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
        let outcome = await engine.runPendingActionIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000, currentPresence: .outside
        )
        XCTAssertEqual(outcome, .lockDeferredDropped)
        XCTAssertNil(try engine.state().pendingAction)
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
        XCTAssertNil(state.pendingAction)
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
        XCTAssertNil(state.pendingAction)
        XCTAssertEqual(state.unlockActionTimesMs, [])
    }

    func testCorruptedStateFallsBackToDisabledBaselineWithoutTouchingLedger() throws {
        try Data("not json".utf8).write(to: layout.url(BeaconAutomationStore.fileName))
        let before = try ledger.load()
        // A pure read reports the disabled baseline without repairing or logging.
        let state = try engine.state()
        XCTAssertFalse(state.enabled)
        XCTAssertNil(state.binding)
        XCTAssertEqual(try ledger.load(), before)
        let logClock = time
        let log = DiagnosticsLog(layout: layout, now: { logClock.now })
        let beforeEvents = try diagnosticEvents(try log.export()).filter { $0.kind == "beacon" }
        XCTAssertFalse(beforeEvents.contains { $0.outcome == "corrupted" })
        // The first foreground read repairs the file exactly once and traces it.
        let repaired = try engine.stateRepairingCorruption()
        XCTAssertFalse(repaired.enabled)
        XCTAssertNil(repaired.binding)
        let events = try diagnosticEvents(try log.export()).filter { $0.kind == "beacon" }
        XCTAssertTrue(events.contains { $0.outcome == "corrupted" })
        XCTAssertFalse(try engine.state().enabled)
        XCTAssertEqual(try ledger.load(), before)
    }

    func testBeaconDiagnosticsSanitizeAllowlistedValues() throws {
        let logClock = time
        let log = DiagnosticsLog(layout: layout, now: { logClock.now })
        let stamp = nowMs()
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "enter", outcome: "wake"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "evil", outcome: "rm -rf"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "admitted", source: "beacon", outcome: "pending"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "reconcile", outcome: "flap"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "reconcile", outcome: "streamAdopted"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "reconcile", outcome: "pendingReplayed"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "exit", outcome: "unlockPending"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "enter", outcome: "confirmRead"))
        try log.append(DiagnosticEvent(ts: stamp, kind: "beacon", source: "enter", outcome: "notAllowlisted"))
        let events = try diagnosticEvents(try log.export()).filter { $0.ts == stamp }
        let beaconEvents = events.filter { $0.kind == "beacon" }
        XCTAssertTrue(beaconEvents.contains { $0.source == "enter" && $0.outcome == "wake" })
        XCTAssertTrue(beaconEvents.contains { $0.source == "reconcile" && $0.outcome == "flap" })
        XCTAssertTrue(beaconEvents.contains { $0.source == "reconcile" && $0.outcome == "streamAdopted" })
        XCTAssertTrue(beaconEvents.contains { $0.source == "reconcile" && $0.outcome == "pendingReplayed" })
        XCTAssertTrue(beaconEvents.contains { $0.source == "exit" && $0.outcome == "unlockPending" })
        XCTAssertTrue(beaconEvents.contains { $0.source == "enter" && $0.outcome == "confirmRead" })
        // Unlisted outcomes collapse to "unknown" and unlisted sources are dropped.
        XCTAssertEqual(beaconEvents.filter { $0.outcome == "unknown" }.count, 2)
        XCTAssertTrue(beaconEvents.contains { $0.source == nil && $0.outcome == "unknown" })
        let command = events.first { $0.kind == "admitted" }
        XCTAssertEqual(command?.source, "beacon")
    }

    func testClaimRecordsPendingActionAndAcceptanceClearsIt() async throws {
        try activate()
        let t0 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t0, receivedAtMs: t0)
        time.advance(1)
        let t1 = nowMs()
        guard case let .dispatch(boundary) = try engine.claim(
            presence: .inside, eventDateMs: t1, receivedAtMs: t1
        ) else { return XCTFail("Expected a dispatchable boundary") }
        let pending = try engine.state().pendingAction
        XCTAssertNotNil(pending)
        XCTAssertEqual(pending?.phase, .pending)
        XCTAssertEqual(pending?.eventID, boundary.eventID)
        XCTAssertEqual(pending?.direction, .enter)
        XCTAssertEqual(pending?.eventDateMs, t1)
        let mock = MockTransport { _ in (200, #"{"code":"000000"}"#) }
        let rt = try await runtime(mock)
        // Tight budget: the accepted unlock has no room for a confirmation read
        // (receipt + 3 s due, +2 s margin, exceeds the 4 s deadline).
        let outcome = await engine.dispatch(boundary, runtime: rt, started: time.now, deadlineMs: t1 + 4_000)
        XCTAssertEqual(outcome, .accepted)
        XCTAssertNil(try engine.state().pendingAction)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
    }

    func testUnsettledPendingActionReplaysOnNextWake() async throws {
        try activate()
        let t0 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t0, receivedAtMs: t0)
        time.advance(1)
        let t1 = nowMs()
        guard case let .dispatch(boundary) = try engine.claim(
            presence: .inside, eventDateMs: t1, receivedAtMs: t1
        ) else { return XCTFail("Expected a dispatchable boundary") }
        XCTAssertNotNil(try engine.state().pendingAction)
        // Simulate protected data staying unavailable: the dispatch never runs.
        time.advance(30)
        let mock = MockTransport { _ in (200, #"{"code":"000000"}"#) }
        let rt = try await runtime(mock)
        let replay = await engine.runPendingActionIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000, currentPresence: .inside
        )
        XCTAssertEqual(replay, .accepted)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
        XCTAssertNil(try engine.state().pendingAction)
        let again = await engine.runPendingActionIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000, currentPresence: .inside
        )
        XCTAssertNil(again)
        let finalSends = await mock.count("sendCmd")
        XCTAssertEqual(finalSends, 1)
    }

    func testExpiredAndPresenceMismatchedPendingActionsDropWithoutNetwork() async throws {
        try activate()
        let t0 = nowMs()
        let store = BeaconAutomationStore(layout: layout)
        _ = try store.update { state, _ in
            state.pendingAction = BeaconPendingAction(
                eventID: UUID(), direction: .enter, owner: owner,
                eventDateMs: t0, createdAtMs: t0, phase: .pending
            )
        }
        time.advance(121)
        let expiredMock = MockTransport {
            _ in XCTFail("Expired pending action must not use the network"); return (500, "")
        }
        let expiredRt = try await runtime(expiredMock)
        let expired = await engine.runPendingActionIfDue(
            runtime: expiredRt, started: time.now, deadlineMs: nowMs() + 20_000, currentPresence: .inside
        )
        XCTAssertEqual(expired, .lockDeferredDropped)
        XCTAssertNil(try engine.state().pendingAction)
        let expiredCalls = await expiredMock.count()
        XCTAssertEqual(expiredCalls, 0)

        // A lock action while the phone is inside cannot be replayed blind.
        let t1 = nowMs()
        _ = try store.update { state, _ in
            state.pendingAction = BeaconPendingAction(
                eventID: UUID(), direction: .exit, owner: owner,
                eventDateMs: t1, createdAtMs: t1, phase: .pending
            )
        }
        let mismatchMock = MockTransport {
            _ in XCTFail("Presence mismatch must not use the network"); return (500, "")
        }
        let mismatchRt = try await runtime(mismatchMock)
        let mismatch = await engine.runPendingActionIfDue(
            runtime: mismatchRt, started: time.now, deadlineMs: nowMs() + 20_000, currentPresence: .inside
        )
        XCTAssertEqual(mismatch, .lockDeferredDropped)
        XCTAssertNil(try engine.state().pendingAction)
        let mismatchCalls = await mismatchMock.count()
        XCTAssertEqual(mismatchCalls, 0)
    }

    func testSendingPendingActionWaitsThenDropsAsAmbiguous() async throws {
        try activate()
        let t0 = nowMs()
        let store = BeaconAutomationStore(layout: layout)
        _ = try store.update { state, _ in
            state.pendingAction = BeaconPendingAction(
                eventID: UUID(), direction: .enter, owner: owner,
                eventDateMs: t0, createdAtMs: t0, phase: .sending
            )
        }
        time.advance(5)
        let mock = MockTransport {
            _ in XCTFail("An ambiguous send must wait, never replay"); return (500, "")
        }
        let rt = try await runtime(mock)
        let waiting = await engine.runPendingActionIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000, currentPresence: .inside
        )
        XCTAssertNil(waiting)
        let earlyCalls = await mock.count()
        XCTAssertEqual(earlyCalls, 0)
        XCTAssertEqual(try engine.state().pendingAction?.phase, .sending)
        time.advance(7)
        let dropped = await engine.runPendingActionIfDue(
            runtime: rt, started: time.now, deadlineMs: nowMs() + 20_000, currentPresence: .inside
        )
        XCTAssertEqual(dropped, .lockDeferredDropped)
        let finalCalls = await mock.count()
        XCTAssertEqual(finalCalls, 0)
        XCTAssertNil(try engine.state().pendingAction)
    }

    func testEnterBusyReadsBackOnceAndSendsTheUnlock() async throws {
        try activate()
        let t0 = nowMs()
        try installInFlightLock(at: t0)
        time.advance(5)
        let t1 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t1, receivedAtMs: t1)
        time.advance(1)
        let t2 = nowMs()
        guard case let .dispatch(boundary) = try engine.claim(
            presence: .inside, eventDateMs: t2, receivedAtMs: t2
        ) else { return XCTFail("Expected an enter boundary") }
        let clock = time
        let mock = MockTransport { request in
            if request.httpMethod == "GET" {
                let stamp = clock.now.gwmMilliseconds
                return (200, #"{"code":"000000","data":{"acquisitionTime":\#(stamp),"mainDrveDoorLockSts":0}}"#)
            }
            return (200, #"{"code":"000000"}"#)
        }
        let rt = try await runtime(mock)
        // Tight budget: the confirmation due time (receipt + 3 s, +2 s margin) exceeds the
        // deadline, so the readback below stays the only status GET.
        let outcome = await engine.dispatch(boundary, runtime: rt, started: time.now, deadlineMs: t2 + 4_500)
        XCTAssertEqual(outcome, .accepted)
        let gets = await mock.count("getLastStatus")
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(gets, 1)
        XCTAssertEqual(sends, 1)
        let entries = try ledger.load().entries
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first?.phase, .confirmed)
        XCTAssertEqual(entries.last?.command, "unlock")
        XCTAssertEqual(entries.last?.phase, .accepted)
        XCTAssertNil(try engine.state().pendingAction)
    }

    func testLegacyDeferredLockNormalizesToExitPendingAction() throws {
        try activate()
        let t0 = nowMs()
        let store = BeaconAutomationStore(layout: layout)
        _ = try store.update { state, _ in
            state.deferredLock = BeaconDeferredLock(owner: owner, createdAtMs: t0)
        }
        let state = try engine.state()
        XCTAssertEqual(state.pendingAction?.direction, .exit)
        XCTAssertEqual(state.pendingAction?.owner, owner)
        XCTAssertEqual(state.pendingAction?.createdAtMs, t0)
        XCTAssertNil(state.deferredLock)
        // The legacy migration derives a stable eventID so CAS across loads still matches.
        XCTAssertEqual(try engine.state().pendingAction?.eventID, state.pendingAction?.eventID)
    }

    func testAcceptedUnlockPerformsOneConfirmationRead() async throws {
        try activate()
        let t0 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t0, receivedAtMs: t0)
        time.advance(1)
        let t1 = nowMs()
        guard case let .dispatch(boundary) = try engine.claim(
            presence: .inside, eventDateMs: t1, receivedAtMs: t1
        ) else { return XCTFail("Expected a dispatchable boundary") }
        let clock = time
        let mock = MockTransport { request in
            if request.httpMethod == "GET" {
                let stamp = clock.now.gwmMilliseconds
                return (200, #"{"code":"000000","data":{"acquisitionTime":\#(stamp),"mainDrveDoorLockSts":1}}"#)
            }
            return (200, #"{"code":"000000"}"#)
        }
        let rt = try await runtime(mock)
        let waiting = BeaconAutomationEngine(
            layout: layout, clock: { clock.now },
            waitUntilDue: { _ in clock.advance(11) }
        )
        let outcome = await waiting.dispatch(boundary, runtime: rt, started: clock.now, deadlineMs: t1 + 20_000)
        XCTAssertEqual(outcome, .accepted)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
        let gets = await mock.count("getLastStatus")
        XCTAssertEqual(gets, 1)
        let entries = try ledger.load().entries
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.phase, .confirmed)
        XCTAssertNil(try waiting.state().pendingAction)
        let log = DiagnosticsLog(layout: layout, now: { clock.now })
        let events = try diagnosticEvents(try log.export()).filter { $0.kind == "beacon" }
        XCTAssertTrue(events.contains { $0.outcome == "confirmRead" })
    }

    func testConfirmationReadSkippedWithoutBudget() async throws {
        try activate()
        let t0 = nowMs()
        try engine.noteInitial(.outside, eventDateMs: t0, receivedAtMs: t0)
        time.advance(1)
        let t1 = nowMs()
        guard case let .dispatch(boundary) = try engine.claim(
            presence: .inside, eventDateMs: t1, receivedAtMs: t1
        ) else { return XCTFail("Expected a dispatchable boundary") }
        let mock = MockTransport { _ in (200, #"{"code":"000000"}"#) }
        let rt = try await runtime(mock)
        let outcome = await engine.dispatch(boundary, runtime: rt, started: time.now, deadlineMs: t1 + 4_000)
        XCTAssertEqual(outcome, .accepted)
        let gets = await mock.count("getLastStatus")
        XCTAssertEqual(gets, 0)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
        XCTAssertNil(try engine.state().pendingAction)
        let logClock = time
        let log = DiagnosticsLog(layout: layout, now: { logClock.now })
        let events = try diagnosticEvents(try log.export()).filter { $0.kind == "beacon" }
        XCTAssertTrue(events.contains { $0.outcome == "confirmSkipped" })
    }
}
