import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private actor TransportCounter {
    private(set) var count = 0

    func bump() -> Int {
        count += 1
        return count
    }
}

private final class CountingTransport: HTTPTransporting, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) async throws -> (Int, String)
    private let counter = TransportCounter()

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Int, String)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        _ = await counter.bump()
        let (status, body) = try await handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (Data(body.utf8), response)
    }

    func callCount() async -> Int {
        await counter.count
    }
}

final class CommandTests: XCTestCase {
    private var root: URL!
    private let vin = "ABC12345678901234"
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeExecutor(
        transport: CountingTransport,
        gate: CommandGate,
        layout: StorageLayout? = nil
    ) -> CommandExecutor {
        let fixedNow = now
        let store = CommandLedgerStore(layout: layout ?? StorageLayout(root: root))
        return CommandExecutor(
            gateway: GatewayClient(
                transport: transport,
                credentials: SigningCredentials(appKey: "APPKEY", authSecret: "SECRET"),
                clock: { fixedNow }
            ),
            gate: gate,
            ledgerStore: store,
            clock: { fixedNow },
            sequence: { "0123456789abcdef0123456789abcdef0007" }
        )
    }

    private func instantGate() -> CommandGate {
        CommandGate(spacing: 0)
    }

    // MARK: - Gate

    func testGateWaitsTheRemainderOfThreeSeconds() async {
        let clock = ManualClock(now)
        let delays = DelayLog()
        let gate = CommandGate(
            clock: { clock.now },
            sleep: { seconds in
                delays.record(seconds)
                clock.advance(seconds)
            }
        )

        await gate.waitForTurn()
        await gate.waitForTurn()

        XCTAssertEqual(delays.values, [CommandGate.minimumSpacing])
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

    // MARK: - Executor

    func testAcceptedCommandRecordsOneSettledEntry() async throws {
        let transport = CountingTransport { _ in (200, #"{"code":"000000"}"#) }
        let executor = makeExecutor(transport: transport, gate: instantGate())

        let outcome = try await executor.execute(
            .unlock,
            vin: vin,
            session: SessionHeaders(accessToken: "AT", vin: vin, securityToken: "ST")
        )

        XCTAssertEqual(outcome.status, .accepted)
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 1)
        let ledger = try CommandLedgerStore(layout: StorageLayout(root: root)).load()
        XCTAssertEqual(ledger.entries.count, 1)
        XCTAssertEqual(ledger.entries.first?.phase, .accepted)
        XCTAssertEqual(ledger.entries.first?.resource, .locked)
        XCTAssertEqual(ledger.entries.first?.command, "unlock")
        XCTAssertNotNil(ledger.entries.first?.settledAtMs)
    }

    func testServerErrorIsRecordedAsUnknownWithoutRetry() async throws {
        let transport = CountingTransport { _ in (503, "boom") }
        let executor = makeExecutor(transport: transport, gate: instantGate())

        let outcome = try await executor.execute(
            .lock,
            vin: vin,
            session: SessionHeaders(accessToken: "AT", vin: vin, securityToken: "ST")
        )

        XCTAssertEqual(outcome.status, .unknown)
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 1, "sendCmd must never be retried")
        let ledger = try CommandLedgerStore(layout: StorageLayout(root: root)).load()
        XCTAssertEqual(ledger.entries.first?.phase, .unknown)
    }

    func testUnsettledResourceBlocksASecondCommand() async throws {
        let store = CommandLedgerStore(layout: StorageLayout(root: root))
        try store.save(
            CommandLedger(entries: [
                CommandLedgerEntry(
                    id: "pending-1",
                    resource: .locked,
                    command: "lock",
                    phase: .pending,
                    createdAtMs: Int64(now.timeIntervalSince1970 * 1000)
                )
            ])
        )
        let transport = CountingTransport { _ in (200, #"{"code":"000000"}"#) }
        let executor = makeExecutor(transport: transport, gate: instantGate())

        let outcome = try await executor.execute(
            .unlock,
            vin: vin,
            session: SessionHeaders(accessToken: "AT", vin: vin, securityToken: "ST")
        )

        XCTAssertEqual(outcome.status, .busy)
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 0)
    }

    func testBusinessRejectionIsRecordedAsRejected() async throws {
        let transport = CountingTransport { _ in (200, #"{"code":"551020","message":"denied"}"#) }
        let executor = makeExecutor(transport: transport, gate: instantGate())

        let outcome = try await executor.execute(
            .openTrunk,
            vin: vin,
            session: SessionHeaders(accessToken: "AT", vin: vin, securityToken: "ST")
        )

        XCTAssertEqual(outcome.status, .rejected)
        XCTAssertEqual(outcome.code, "551020")
        let ledger = try CommandLedgerStore(layout: StorageLayout(root: root)).load()
        XCTAssertEqual(ledger.entries.first?.phase, .rejected)
        XCTAssertEqual(ledger.entries.first?.resource, .trunkOpen)
    }

    func testStatelessCommandDoesNotBlockTheNextOne() async throws {
        let transport = CountingTransport { _ in (200, #"{"code":"000000"}"#) }
        let executor = makeExecutor(transport: transport, gate: instantGate())

        _ = try await executor.execute(
            .find,
            vin: vin,
            session: SessionHeaders(accessToken: "AT", vin: vin, securityToken: "ST")
        )
        let second = try await executor.execute(
            .find,
            vin: vin,
            session: SessionHeaders(accessToken: "AT", vin: vin, securityToken: "ST")
        )

        XCTAssertEqual(second.status, .accepted)
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 2)
        let ledger = try CommandLedgerStore(layout: StorageLayout(root: root)).load()
        XCTAssertEqual(ledger.entries.map(\.resource), [.stateless, .stateless])
    }

    func testInvalidVINIsRejectedBeforeAnyRequest() async throws {
        let transport = CountingTransport { _ in (200, #"{"code":"000000"}"#) }
        let executor = makeExecutor(transport: transport, gate: instantGate())

        do {
            _ = try await executor.execute(.lock, vin: "SHORT", session: SessionHeaders())
            XCTFail("invalid VIN must fail")
        } catch let failure as CommandExecutionFailure {
            XCTAssertEqual(failure, .invalidVIN)
        }
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 0)
    }
}

private final class DelayLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []

    func record(_ seconds: TimeInterval) {
        lock.lock()
        recorded.append(seconds)
        lock.unlock()
    }

    var values: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}
