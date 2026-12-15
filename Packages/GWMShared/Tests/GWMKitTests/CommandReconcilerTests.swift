import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class CommandReconcilerTests: ServiceTestCase {
    private let time = TestClock()
    private let base = Fixture.now.gwmMilliseconds
    private let accepted = MockTransport { _ in (200, #"{"code":0}"#) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
    }

    private func observe(_ sample: VehicleSnapshot) throws -> WidgetProjection {
        let identity = try XCTUnwrap(store.load()?.vehicleIdentity)
        let clock = time
        let reconciler = CommandReconciler(
            ledger: ledger, gateway: GatewayClient(transport: accepted, credentials: Fixture.signing), clock: { clock.now }
        )
        return try reconciler.observe(sample, identity: identity)
    }

    func testOnlyNewerMatchingMeasurementConfirmsAndOlderSampleCannotRollItBack() async throws {
        _ = try observe(.init(capturedAtMs: base - 100, locked: false))
        let action = try operation(.lock)
        _ = try await makeExecutor(accepted).execute(action)
        let projection = ProjectionStore(layout: layout)
        let pending = try XCTUnwrap(projection.load(now: time.now))
        XCTAssertEqual(pending.locked, false)
        XCTAssertEqual(pending.displayLocked(), true)
        XCTAssertEqual(pending.doorControl?.phase, .accepted)
        XCTAssertEqual(pending.nextConfirmationAtMs, base + 3_000)
        XCTAssertEqual(try ledger.load().entries.first?.baselineAtMs, base - 100)
        time.advance(2)
        let stamps: [Int64?] = [nil, base - 200, base - 100, base, base + 10_000]
        for stamp in stamps {
            let stale = try observe(.init(capturedAtMs: stamp, locked: true))
            XCTAssertEqual(stale.doorControl?.phase, .accepted)
        }
        let other = try observe(.init(capturedAtMs: base + 500, trunkOpen: true))
        XCTAssertEqual(other.doorControl?.phase, .accepted)
        let opposite = try observe(.init(capturedAtMs: base + 1_000, locked: false))
        XCTAssertEqual(opposite.displayLocked(), false)
        XCTAssertEqual(opposite.doorControl?.phase, .accepted)
        let confirmed = try observe(.init(capturedAtMs: base + 1_500, locked: true))
        XCTAssertEqual(confirmed.doorControl?.phase, .confirmed)
        XCTAssertNil(confirmed.nextConfirmationAtMs)
        let late = try observe(.init(capturedAtMs: base + 1_100, locked: false))
        XCTAssertEqual(late.locked, true)
        XCTAssertEqual(late.lockSampleAtMs, base + 1_500)
        XCTAssertEqual(late.doorControl?.phase, .confirmed)
        let release = try await makeExecutor(accepted, clock: { Fixture.now.addingTimeInterval(2) }).execute(operation(.unlock))
        XCTAssertEqual(release.status, .accepted)
    }

    func testDoorAndTrunkSettleIndependentlyAndExpiredTargetDisappears() async throws {
        _ = try observe(.init(capturedAtMs: base - 1, locked: true, trunkOpen: false))
        let executor = makeExecutor(accepted)
        _ = try await executor.execute(operation(.unlock))
        _ = try await executor.execute(operation(.openTrunk, source: .widget))
        time.advance(1)
        let one = try observe(.init(capturedAtMs: base + 1_000, locked: false))
        XCTAssertEqual(one.doorControl?.phase, .confirmed)
        XCTAssertEqual(one.trunkControl?.phase, .accepted)
        XCTAssertEqual(one.trunkOpen, false)
        XCTAssertEqual(one.displayTrunkOpen(), true)
        time.advance(59)
        let two = try XCTUnwrap(ProjectionStore(layout: layout).load(now: time.now))
        XCTAssertEqual(two.doorControl?.phase, .confirmed)
        XCTAssertEqual(two.trunkControl?.phase, .unconfirmed)
        XCTAssertEqual(two.displayTrunkOpen(), false)
        XCTAssertEqual(two.trunkSampleAtMs, base - 1)
        XCTAssertNil(two.nextConfirmationAtMs)
        let late = try observe(.init(capturedAtMs: base + 59_000, trunkOpen: true))
        XCTAssertEqual(late.trunkOpen, true)
        XCTAssertEqual(late.trunkControl?.phase, .unconfirmed)
    }

    func testUnknownRollsBackThenRestoredServiceReadsOnceWithoutResending() async throws {
        _ = try observe(.init(capturedAtMs: base - 100, locked: true))
        let clock = time
        let mock = MockTransport { request in
            if request.url?.lastPathComponent == "sendCmd" { throw HTTPTransportError.transport("synthetic") }
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertLessThanOrEqual(request.timeoutInterval, 8)
            XCTAssertNil(request.value(forHTTPHeaderField: "securityToken"))
            return (200, #"{"code":0,"data":{"acquisitionTime":1760000002000,"mainDrveDoorLockSts":1}}"#)
        }
        let first = try makeService(mock, clock: { clock.now })
        let action = try operation(.unlock, source: .widget)
        let outcome = try await first.execute(action)
        XCTAssertEqual(outcome.status, .unknown)
        let initial = try await first.projection()
        XCTAssertEqual(initial?.displayLocked(), true)
        XCTAssertEqual(initial?.doorControl?.phase, .unknown)
        clock.advance(3)
        let reopened = try makeService(mock, clock: { clock.now })
        async let restored = reopened.restore()
        async let competing = first.projection()
        _ = try await (restored, competing)
        let result = try await reopened.projection()
        XCTAssertEqual(result?.doorControl?.phase, .confirmed)
        XCTAssertEqual(result?.locked, false)
        let controls = await mock.count("sendCmd")
        let queries = await mock.count("getLastStatus")
        XCTAssertEqual(controls, 1)
        XCTAssertEqual(queries, 1)
        let log = DiagnosticsLog(layout: layout)
        let data = try Data(contentsOf: log.fileURL(for: Fixture.now))
        let events = try diagnosticEvents(data)
        XCTAssertTrue(events.allSatisfy { $0.operationID == action.id && $0.source == "widget" })
        XCTAssertEqual(events.map(\.kind), ["admitted", "dispatch", "receipt", "readStarted", "readReturned", "finished"])
        let text = String(decoding: data, as: UTF8.self)
        for forbidden in [Fixture.vin, "13800000000", "synthetic", "securityToken", "accessToken", "instructions"] {
            XCTAssertFalse(text.contains(forbidden))
        }
    }

    func testFailedReadIsConsumedAndNextNormalRefreshCanConfirm() async throws {
        let clock = time
        let mock = MockTransport { request in
            if request.httpMethod == "GET" { return (503, "") }
            return (200, #"{"code":0}"#)
        }
        let service = try makeService(mock, clock: { clock.now })
        _ = try await service.execute(operation(.lock))
        clock.advance(4)
        let afterFailure = try await service.projection()
        XCTAssertEqual(afterFailure?.doorControl?.phase, .accepted)
        XCTAssertNil(afterFailure?.nextConfirmationAtMs)
        _ = try await service.projection()
        let calls = await mock.count("getLastStatus")
        XCTAssertEqual(calls, 1)
        let other = try makeService(MockTransport { _ in
            (200, #"{"code":0,"data":{"acquisitionTime":1760000003000,"mainDrveDoorLockSts":0}}"#)
        }, clock: { clock.now })
        let refreshed = try await other.refresh()
        XCTAssertEqual(refreshed.doorControl?.phase, .confirmed)
    }

    func testLateReceiptCannotReopenConfirmedOperation() async throws {
        let started = TestLatch()
        let release = TestLatch()
        let mock = MockTransport { _ in
            await started.signal()
            await release.wait()
            return (200, #"{"code":0}"#)
        }
        let clock = time
        let action = try operation(.openTrunk)
        let executor = makeExecutor(mock, clock: { clock.now })
        async let receipt = executor.execute(action)
        await started.wait()
        clock.advance(2)
        let observed = try observe(.init(capturedAtMs: base + 1_000, trunkOpen: true))
        await release.signal()
        _ = try await receipt
        XCTAssertEqual(observed.trunkControl?.phase, .confirmed)
        let stored = try XCTUnwrap(ledger.load().entries.last)
        XCTAssertEqual(stored.phase, .confirmed)
        XCTAssertNil(stored.confirmDueAtMs)
        XCTAssertFalse(stored.isOpen)
    }

    func testBudgetExhaustedDuringReservationPreservesPriorAttemptAndDueRead() async throws {
        let clock = time
        let op = try operation(.unlock)
        _ = try await makeExecutor(accepted).execute(op)
        let last = base - 10_000
        try ledger.update(identity: op.identity, nowMs: base) { state, _ in
            state.lastStatusAttemptAtMs = last
            state.lastStatusOutcome = .repeated
        }
        clock.advance(3)
        let db = AtomicJSONStore(layout: layout) { file in
            if file == CommandLedgerStore.fileName { clock.advance(0.1) }
        }
        let reconciler = CommandReconciler(ledger: CommandLedgerStore(db: db),
            gateway: GatewayClient(transport: accepted, credentials: Fixture.signing), clock: { clock.now })
        let result = try await reconciler.readStatus(identity: op.identity, trigger: .widgetTimeline,
                                                     deadlineMs: clock.now.gwmMilliseconds + 10)
        XCTAssertNil(result.report)
        let saved = try ledger.load()
        XCTAssertNil(saved.lastRead)
        XCTAssertEqual(saved.lastStatusAttemptAtMs, last)
        XCTAssertEqual(saved.lastStatusOutcome, .repeated)
        XCTAssertEqual(saved.entries.first?.confirmDueAtMs, base + 3000)
        let queries = await accepted.count("getLastStatus")
        XCTAssertEqual(queries, 0)
    }

    func testJoiningCallerHonorsLeaseIdentityAndReportsRateLimitOrFailedAuthorization() throws {
        let lease = StatusReadLease(id: UUID(), expiresAtMs: base + 8000)
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        var saved = CommandLedger(identity: owner)
        ProjectionBuilder.merge(.init(capturedAtMs: base - 1, locked: true), into: &saved, identity: owner, nowMs: base)
        saved.lastStatusResultID = lease.id
        for (outcome, code) in [(StatusDiagnostics.Outcome.rateLimited, 429), (.authorizationFailed, 403), (.sessionExpired, 401)] {
            saved.lastStatusOutcome = outcome
            XCTAssertThrowsError(try saved.joinedProjection(for: lease, nowMs: base)) { error in
                XCTAssertEqual(error as? VehicleStatusFailure, .upstream(.httpStatus(code)))
            }
        }
        saved.lastStatusOutcome = .repeated
        XCTAssertEqual(try saved.joinedProjection(for: lease, nowMs: base)?.locked, true)
        saved.lastStatusResultID = UUID()
        XCTAssertThrowsError(try saved.joinedProjection(for: lease, nowMs: base))
    }

    func testOldRefreshAfterVehicleSwitchCannotWriteToNewIdentity() async throws {
        let lifecycle = SessionIdentityService(store: store)
        let mock = MockTransport { _ in
            try await lifecycle.switchActiveVIN(to: Fixture.otherVIN, expectedEpoch: "first")
            return (200, #"{"code":0,"data":{"acquisitionTime":1760000000000,"mainDrveDoorLockSts":0}}"#)
        }
        do { _ = try await makeService(mock).refresh(); XCTFail("old owner") }
        catch SessionIdentityFailure.stale { }
        XCTAssertNil(try ProjectionStore(layout: layout).load(now: time.now))
        XCTAssertEqual(try store.load()?.vin, Fixture.otherVIN)
    }

    func testInterruptedProjectionWriteAndCorruptCacheRebuildFromLedger() async throws {
        let db = AtomicJSONStore(layout: layout) { name in
            if name == ProjectionStore.fileName { throw StorageError.corruptedFile(name) }
        }
        let gateway = GatewayClient(transport: accepted, credentials: Fixture.signing)
        let repository = CommandLedgerStore(db: db)
        let reconciler = CommandReconciler(ledger: repository, gateway: gateway, clock: { Fixture.now })
        let action = try operation(.unlock)
        _ = try reconciler.observe(.init(capturedAtMs: base - 1, locked: true), identity: action.identity)
        _ = try await CommandExecutor(
            gateway: gateway, gate: CommandGate(), ledgerStore: repository, clock: { Fixture.now }
        ).execute(action)
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.url(ProjectionStore.fileName).path))
        let projection = ProjectionStore(layout: layout)
        let restored = try XCTUnwrap(projection.load(now: time.now))
        XCTAssertEqual(restored.locked, true)
        XCTAssertEqual(restored.displayLocked(), false)
        XCTAssertEqual(restored.doorControl?.phase, .accepted)
        try Data("{".utf8).write(to: layout.url(ProjectionStore.fileName))
        let repaired = try XCTUnwrap(projection.load(now: time.now))
        XCTAssertEqual(repaired, restored)
        XCTAssertEqual(try db.load(WidgetProjection.self, from: ProjectionStore.fileName), restored)
        let count = await accepted.count()
        XCTAssertEqual(count, 1)
    }

    func testRejectionAndStatelessReceiptsDoNotScheduleConfirmation() async throws {
        _ = try observe(.init(capturedAtMs: base, locked: true))
        let rejected = MockTransport { _ in (200, #"{"code":"551020","message":"sensitive sample"}"#) }
        _ = try await makeExecutor(rejected).execute(operation(.unlock))
        for command in [VehicleCommand.find, .startEngine, .stopEngine] {
            _ = try await makeExecutor(accepted).execute(operation(command))
        }
        let projection = try XCTUnwrap(ProjectionStore(layout: layout).load(now: time.now))
        XCTAssertEqual(projection.doorControl?.phase, .rejected)
        XCTAssertEqual(projection.displayLocked(), true)
        XCTAssertNil(projection.nextConfirmationAtMs)
        XCTAssertTrue(try ledger.load().entries.allSatisfy { !$0.isOpen && $0.phase != .confirmed })
        let data = try Data(contentsOf: DiagnosticsLog(layout: layout).fileURL(for: time.now))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("sensitive sample"))
    }

    func testCancelledCallerDoesNotDiscardSuccessfulReadback() async throws {
        let entered = TestLatch()
        let release = TestLatch()
        let clock = time
        let mock = MockTransport { request in
            if request.httpMethod == "GET" {
                await entered.signal()
                await release.wait()
                return (200, #"{"code":0,"data":{"acquisitionTime":1760000002000,"mainDrveDoorLockSts":0}}"#)
            }
            return (200, #"{"code":0}"#)
        }
        let service = try makeService(mock, clock: { clock.now })
        _ = try await service.execute(operation(.lock))
        clock.advance(3)
        let read = Task { try await service.projection() }
        await entered.wait()
        read.cancel()
        await release.signal()
        do { _ = try await read.value; XCTFail("the caller was cancelled") }
        catch is CancellationError { }
        let projection = try await service.projection()
        XCTAssertEqual(projection?.doorControl?.phase, .confirmed)
        let reads = await mock.count("getLastStatus")
        XCTAssertEqual(reads, 1)
    }
}
