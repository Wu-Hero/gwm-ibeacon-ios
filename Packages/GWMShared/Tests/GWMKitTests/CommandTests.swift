import Foundation
import GWMCore
import XCTest
@testable import GWMKit

extension ServiceTestCase {
    func makeExecutor(
        _ transport: MockTransport, gate: CommandGate = CommandGate(spacing: 0),
        clock: @escaping @Sendable () -> Date = { Fixture.now }
    ) -> CommandExecutor {
        CommandExecutor(
            gateway: GatewayClient(transport: transport, credentials: Fixture.signing, clock: clock),
            gate: gate, ledgerStore: ledger, clock: clock
        )
    }

    func operation(
        _ command: VehicleCommand, source: CommandLedgerEntry.Source = .app, now: Date = Fixture.now
    ) throws -> VehicleOperation {
        let identity = try XCTUnwrap(store.load()?.vehicleIdentity)
        return VehicleOperation(command: command, identity: identity, source: source, createdAt: now)
    }
}

final class CommandTests: ServiceTestCase {
    private let vin = Fixture.vin

    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
    }

    func testGateWaitsTheRemainderOfThreeSeconds() async throws {
        let clock = TestClock()
        let gate = CommandGate { seconds in
            XCTAssertEqual(seconds, 2)
            clock.advance(seconds)
        }
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let executor = makeExecutor(mock, gate: gate, clock: { clock.now })
        _ = try await executor.execute(operation(.find))
        clock.advance(1)
        _ = try await executor.execute(operation(.find))
        XCTAssertEqual(try ledger.load().lastStartMs, Fixture.now.gwmMilliseconds + 3_000)
    }

    // MARK: - Request shape

    func testUnlockBodyMatchesDocumentedShape() throws {
        let request = try CommandEndpoint.sendCmd(vin: vin, command: .unlock, seqNo: "abc123")
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(
            request.path,
            "/mabdm/app-bff-vehicle/app-api/api/v1.0/vehicle/T5/sendCmd"
        )
        XCTAssertTrue(request.requiresSecurityToken)
        XCTAssertEqual(
            String(data: try XCTUnwrap(request.body), encoding: .utf8),
            #"{"deviceType":1,"instructions":{"0x05":{"doorLatch":{"operationTime":"0","switchOrder":"1"}}},"seqNo":"abc123","vin":"ABC12345678901234"}"#
        )
    }

    func testSequenceIsMd5HexPlusFourDigits() {
        XCTAssertEqual(
            CommandSequence.make(seed: "seed", digits: 7),
            "fe4c0f30aa359c41d9f9a5f69c8c4192" + "0007"
        )
    }

    func testAcceptedCommandRecordsOnePendingConfirmation() async throws {
        let mock = MockTransport { _ in (200, #"{"code":"000000"}"#) }
        let outcome = try await makeExecutor(mock).execute(operation(.unlock))
        XCTAssertEqual(outcome.status, .accepted)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
        let entries = try ledger.load().entries
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.phase, .accepted)
        XCTAssertEqual(entry.resource, .locked)
        XCTAssertEqual(entry.command, "unlock")
        XCTAssertEqual(entry.target?.locked, false)
        XCTAssertNotNil(entry.receiptAtMs)
        XCTAssertNil(entry.settledAtMs)
        XCTAssertTrue(entry.isOpen)
    }

    func testServerErrorIsRecordedAsUnknownWithoutRetry() async throws {
        let mock = MockTransport { _ in (503, "boom") }
        let outcome = try await makeExecutor(mock).execute(operation(.lock))
        XCTAssertEqual(outcome.status, .unknown)
        let next = try await makeExecutor(mock).execute(operation(.unlock))
        XCTAssertEqual(next.status, .busy)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try ledger.load().entries.first?.phase, .unknown)
    }

    func testUnsettledResourceBlocksASecondCommand() async throws {
        let gate = CommandGate()
        XCTAssertNil(try gate.reserve(operation(.lock), in: ledger, clock: { Fixture.now }))
        let mock = MockTransport { _ in XCTFail("occupied"); return (500, "") }
        let outcome = try await makeExecutor(mock).execute(operation(.unlock))
        XCTAssertEqual(outcome.status, .busy)
        let calls = await mock.count()
        XCTAssertEqual(calls, 0)
    }

    func testBusinessRejectionIsRecordedAsRejected() async throws {
        let mock = MockTransport { _ in (200, #"{"code":"551020","message":"denied"}"#) }
        let result = try await makeExecutor(mock).execute(operation(.openTrunk))
        XCTAssertEqual(result.status, .rejected)
        XCTAssertEqual(result.code, "551020")
        let entry = try XCTUnwrap(ledger.load().entries.first)
        XCTAssertEqual(entry.phase, .rejected)
        XCTAssertEqual(entry.resource, .trunkOpen)
        XCTAssertFalse(entry.isOpen)
        XCTAssertNil(entry.confirmDueAtMs)
    }

    func testStatelessCommandDoesNotBlockTheNextOne() async throws {
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let executor = makeExecutor(mock)
        _ = try await executor.execute(operation(.find))
        let second = try await executor.execute(operation(.find))
        XCTAssertEqual(second.status, .accepted)
        let calls = await mock.count()
        XCTAssertEqual(calls, 2)
        let entries = try ledger.load().entries
        XCTAssertEqual(entries.map(\.resource), [.stateless, .stateless])
        XCTAssertTrue(entries.allSatisfy { !$0.isOpen && $0.confirmDueAtMs == nil })
    }

    func testInvalidVINIsRejectedBeforeAnyRequest() async throws {
        let mock = MockTransport { _ in XCTFail("invalid VIN"); return (500, "") }
        let invalid = VehicleOperation(
            command: .lock, identity: .init(vin: "SHORT", ssoId: "user", identityEpoch: "first"),
            source: .app, createdAt: Fixture.now
        )
        do { _ = try await makeExecutor(mock).execute(invalid); XCTFail("invalid VIN must fail") }
        catch CommandExecutionFailure.invalidVIN { }
        let calls = await mock.count()
        XCTAssertEqual(calls, 0)
    }
}
