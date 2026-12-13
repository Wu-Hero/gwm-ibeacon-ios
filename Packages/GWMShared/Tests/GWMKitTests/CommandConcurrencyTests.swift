import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class CommandConcurrencyTests: ServiceTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
    }

    func testIndependentServicesContendForOneResourceAndSameAction() async throws {
        let entered = TestLatch()
        let release = TestLatch()
        let mock = MockTransport { _ in
            await entered.signal()
            await release.wait()
            return (200, #"{"code":0}"#)
        }
        let first = try makeService(mock)
        let second = try makeService(mock)
        let action = try operation(.unlock)
        let competing = try operation(.lock, source: .widget)
        async let owner = first.execute(action)
        await entered.wait()
        let duplicate = try await second.execute(action)
        let other = try await second.execute(competing)
        await release.signal()
        let result = try await owner
        XCTAssertEqual(result.status, .accepted)
        XCTAssertEqual(duplicate.status, .busy)
        XCTAssertEqual(other.status, .busy)
        let count = await mock.count("sendCmd")
        XCTAssertEqual(count, 1)
        XCTAssertEqual(try ledger.load().entries.map(\.id), [action.id.uuidString])
    }

    func testThreeSimultaneousCallersRecheckSharedSpacingAfterWake() async throws {
        let clock = TestClock()
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let gate = CommandGate { seconds in clock.advance(seconds) }
        let first = makeExecutor(mock, gate: gate, clock: { clock.now })
        let second = makeExecutor(mock, gate: gate, clock: { clock.now })
        let third = makeExecutor(mock, gate: gate, clock: { clock.now })
        let one = try operation(.find)
        let two = try operation(.find, source: .widget)
        let three = try operation(.find)
        async let a = first.execute(one)
        async let b = second.execute(two)
        async let c = third.execute(three)
        _ = try await (a, b, c)
        let starts = try ledger.load().entries.compactMap(\.sentAtMs).sorted()
        XCTAssertEqual(starts.count, 3)
        for (earlier, later) in zip(starts, starts.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later - earlier, 3_000)
        }
        let count = await mock.count()
        XCTAssertEqual(count, 3)
    }

    func testWaitingCancellationNeverHandsRequestToTransport() async throws {
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        _ = try await makeExecutor(mock).execute(operation(.find))
        let entered = TestLatch()
        let gate = CommandGate { _ in
            await entered.signal()
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }
        let executor = makeExecutor(mock, gate: gate)
        let action = try operation(.lock)
        let task = Task { try await executor.execute(action) }
        await entered.wait()
        task.cancel()
        let result = try await task.value
        XCTAssertEqual(result.status, .cancelled)
        XCTAssertEqual(try ledger.load().entries.last?.phase, .cancelled)
        let count = await mock.count()
        XCTAssertEqual(count, 1)
    }

    func testVehicleChangeAndLogoutWhileWaitingCancelOldAdmission() async throws {
        for logout in [false, true] {
            let epoch = UUID().uuidString
            try store.seed(Fixture.session(epoch: epoch))
            let mock = MockTransport { _ in (200, #"{"code":0}"#) }
            _ = try await makeExecutor(mock).execute(operation(.find))
            let lifecycle = SessionIdentityService(store: store)
            let gate = CommandGate { _ in
                if logout { try await lifecycle.signOut() }
                else { try await lifecycle.switchActiveVIN(to: Fixture.otherVIN, expectedEpoch: epoch) }
            }
            let result = try await makeExecutor(mock, gate: gate).execute(operation(.lock))
            XCTAssertEqual(result.status, .cancelled)
            XCTAssertTrue(try ledger.load().entries.isEmpty)
            let count = await mock.count()
            XCTAssertEqual(count, 1)
        }
    }

    func testCrashMarkerAndStatelessRedeliveryNeverResend() async throws {
        let action = try operation(.lock)
        let gate = CommandGate()
        XCTAssertNil(try gate.reserve(action, in: ledger, clock: { Fixture.now }))
        guard case .send = try gate.handoff(action, in: ledger, clock: { Fixture.now }) else {
            return XCTFail("expected durable dispatch marker")
        }
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let replay = try JSONDecoder().decode(VehicleOperation.self, from: JSONEncoder().encode(action))
        let result = try await makeExecutor(mock).execute(replay)
        XCTAssertEqual(result.status, .busy)
        let stateless = try operation(.find)
        _ = try await makeExecutor(mock).execute(stateless)
        let duplicate = try await makeExecutor(mock).execute(stateless)
        XCTAssertEqual(duplicate.status, .busy)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    func testWriteFailureBeforeSendAndAfterResponseDoesNotReplay() async throws {
        let beforeSend = LedgerWriteFault(failOn: 2)
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let action = try operation(.lock)
        do {
            _ = try await failingExecutor(mock, fault: beforeSend).execute(action)
            XCTFail("sending marker write must fail")
        } catch is StorageError { }
        let beforeCalls = await mock.count()
        XCTAssertEqual(beforeCalls, 0)
        let second = try operation(.openTrunk)
        let result = try await failingExecutor(mock, fault: LedgerWriteFault(failOn: 3)).execute(second)
        XCTAssertEqual(result.status, .unknown)
        XCTAssertEqual(try ledger.load().entries.last?.phase, .sending)
        let repeatResult = try await makeExecutor(mock).execute(second)
        XCTAssertEqual(repeatResult.status, .busy)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    func testCorruptLedgerFailsClosedAndExpiredActionsCannotBeReplayed() async throws {
        let action = try operation(.lock)
        let mock = MockTransport { _ in XCTFail("no send"); return (500, "") }
        let expired = makeExecutor(mock, clock: { Fixture.now.addingTimeInterval(60) })
        let cancelled = try await expired.execute(action)
        XCTAssertEqual(cancelled.status, .cancelled)
        try Data("{".utf8).write(to: layout.url(CommandLedgerStore.fileName))
        do { _ = try await makeExecutor(mock).execute(action); XCTFail("corrupt ledger") }
        catch StorageError.corruptedFile { }
        let count = await mock.count()
        XCTAssertEqual(count, 0)
    }

    func testSuspendedSenderMustRevalidateBeforeTransport() async throws {
        let action = try operation(.lock)
        let gate = CommandGate()
        let clock = TestClock()
        XCTAssertNil(try gate.reserve(action, in: ledger, clock: { clock.now }))
        // Another process dispatches while the first reservation is suspended.
        clock.advance(4)
        let other = try operation(.find, source: .widget, now: clock.now)
        _ = try await makeExecutor(MockTransport { _ in (200, #"{"code":0}"#) }, gate: gate, clock: { clock.now }).execute(other)
        clock.advance(1)
        guard case let .wait(delay) = try gate.handoff(action, in: ledger, clock: { clock.now }) else {
            return XCTFail("the current global start must win")
        }
        XCTAssertEqual(delay, 2)
        XCTAssertNil(try ledger.load().entries.first?.sentAtMs)
        clock.advance(56)
        guard case .cancelled = try gate.handoff(action, in: ledger, clock: { clock.now }) else {
            return XCTFail("expired reservation")
        }
        let lifecycle = SessionIdentityService(store: store)
        try await lifecycle.switchActiveVIN(to: Fixture.otherVIN, expectedEpoch: "first")
        XCTAssertThrowsError(try gate.handoff(action, in: ledger, clock: { clock.now })) { error in
            XCTAssertEqual(error as? SessionIdentityFailure, .stale)
        }
    }

    func testCancellationPreservesOutcomeWhenReservationCleanupFails() async throws {
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        _ = try await makeExecutor(mock).execute(operation(.find))
        let fault = LedgerWriteFault(failOn: 2)
        let db = AtomicJSONStore(layout: layout) { name in try fault.check(name) }
        let executor = CommandExecutor(
            gateway: GatewayClient(transport: mock, credentials: Fixture.signing),
            gate: CommandGate { _ in throw CancellationError() },
            ledgerStore: CommandLedgerStore(db: db), clock: { Fixture.now }
        )
        let action = try operation(.lock)
        let cancelled = try await executor.execute(action)
        XCTAssertEqual(cancelled.status, .cancelled)
        XCTAssertEqual(cancelled.entryId, action.id.uuidString)
        XCTAssertNil(try ledger.load().entries.last?.sentAtMs)
        let after = try ProjectionStore(layout: layout).load(now: Fixture.now.addingTimeInterval(60))
        XCTAssertEqual(after?.doorControl?.phase, .cancelled)
        let sends = await mock.count()
        XCTAssertEqual(sends, 1)
    }

    func testLogoutErasesMeasuredStateAndRetainsOnlyGlobalStart() async throws {
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        _ = try await makeExecutor(mock).execute(operation(.lock))
        try await SessionIdentityService(store: store).signOut()
        let cleared = try XCTUnwrap(store.db.load(CommandLedger.self, from: CommandLedgerStore.fileName))
        XCTAssertNil(cleared.identity)
        XCTAssertNil(cleared.observed)
        XCTAssertTrue(cleared.entries.isEmpty)
        XCTAssertEqual(cleared.lastStartMs, Fixture.now.gwmMilliseconds)
        try store.seed(Fixture.session(epoch: "second", vin: Fixture.otherVIN))
        let next = try operation(.find)
        let gate = CommandGate()
        XCTAssertNil(try gate.reserve(next, in: ledger, clock: { Fixture.now }))
        guard case let .wait(seconds) = try gate.handoff(next, in: ledger, clock: { Fixture.now }) else {
            return XCTFail("a new account must respect global pacing")
        }
        XCTAssertEqual(seconds, 3)
    }

    private func failingExecutor(_ mock: MockTransport, fault: LedgerWriteFault) -> CommandExecutor {
        let db = AtomicJSONStore(layout: layout) { name in try fault.check(name) }
        return CommandExecutor(
            gateway: GatewayClient(transport: mock, credentials: Fixture.signing),
            gate: CommandGate(spacing: 0), ledgerStore: CommandLedgerStore(db: db), clock: { Fixture.now }
        )
    }
}

private final class LedgerWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    init(failOn: Int) { remaining = failOn }

    func check(_ name: String) throws {
        guard name == CommandLedgerStore.fileName else { return }
        try lock.withLock {
            remaining -= 1
            if remaining == 0 { throw StorageError.corruptedFile(name) }
        }
    }
}
