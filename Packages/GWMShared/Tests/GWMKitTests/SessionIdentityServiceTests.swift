import Foundation
import GWMCore
import XCTest
@testable import GWMKit

/// Deterministic epoch source; `NSLock` is fine here because it is only called
/// from synchronous code.
private final class EpochSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String]

    init(_ values: [String]) {
        self.values = values
    }

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        return values.isEmpty ? "EXHAUSTED" : values.removeFirst()
    }
}

final class SessionIdentityServiceTests: XCTestCase {
    private var root: URL!
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeStore() -> SessionStore {
        SessionStore(layout: StorageLayout(root: root))
    }

    private func makeService(
        epochs: [String],
        store: SessionStore
    ) -> SessionIdentityService {
        let sequence = EpochSequence(epochs)
        let fixedNow = now
        return SessionIdentityService(
            store: store,
            clock: { fixedNow },
            epochGenerator: { sequence.next() }
        )
    }

    private func draft(accessToken: String = "AT-1", vin: String? = Fixture.vin) -> SessionDraft {
        SessionDraft(
            ssoId: "SSO-1",
            phone: "13800000000",
            accessToken: accessToken,
            accessTokenExpiresAt: Int64(now.timeIntervalSince1970 + 7 * 24 * 3600),
            ssoToken: "SSO-TOKEN-1",
            ptToken: "PT-1",
            vin: vin,
            deviceId: "device-id"
        )
    }

    func testFirstLoginCreatesGenerationAndRevisionOne() async throws {
        let store = makeStore()
        let service = makeService(epochs: ["EPOCH-A"], store: store)
        let session = try await service.establish(draft(), attempt: store.beginLogin())

        XCTAssertEqual(session.identityEpoch, "EPOCH-A")
        XCTAssertEqual(session.sessionRevision, 1)
        XCTAssertEqual(session.status, .active)
        XCTAssertEqual(session.accessToken, "AT-1")
        XCTAssertEqual(session.securityToken, "")
        XCTAssertNil(session.securityTokenExpiresAt)
        XCTAssertEqual(try store.load(), session)
    }

    func testRepeatedLoginMintsANewGenerationAndKeepsDeviceId() async throws {
        let store = makeStore()
        _ = try await makeService(epochs: ["EPOCH-A"], store: store).establish(draft(), attempt: store.beginLogin())
        let second = try await makeService(epochs: ["EPOCH-B"], store: store)
            .establish(SessionDraft(accessToken: "AT-2", deviceId: ""), attempt: store.beginLogin())

        XCTAssertEqual(second.identityEpoch, "EPOCH-B")
        XCTAssertEqual(second.sessionRevision, 2)
        XCTAssertEqual(second.deviceId, "device-id")
        XCTAssertNil(second.securityTokenExpiresAt)
    }

    func testSwitchActiveVINMintsNewGenerationAndClearsProjection() async throws {
        let store = makeStore()
        let projectionStore = ProjectionStore(layout: StorageLayout(root: root))
        let service = makeService(epochs: ["EPOCH-A", "EPOCH-B", "EPOCH-C"], store: store)
        let first = try await service.establish(draft(), attempt: store.beginLogin())
        let identity = try XCTUnwrap(first.vehicleIdentity)
        var withSecurity = first
        withSecurity.securityToken = "old-car"
        withSecurity.securityTokenExpiresAt = 2_000_000_000
        try store.seed(withSecurity)
        let ledger = CommandLedgerStore(layout: StorageLayout(root: root))
        try ledger.update(identity: identity, nowMs: now.gwmMilliseconds) { state, _ in
            state.observed = WidgetProjection(version: 0, generatedAtMs: 1, identity: identity, locked: true)
        }
        XCTAssertEqual(try projectionStore.load()?.locked, true)

        let switched = try await service.switchActiveVIN(to: Fixture.otherVIN, expectedEpoch: first.identityEpoch)
        XCTAssertTrue(switched.securityToken.isEmpty)
        XCTAssertNil(switched.securityTokenExpiresAt)
        XCTAssertEqual(switched.identityEpoch, "EPOCH-B")
        XCTAssertEqual(switched.sessionRevision, 2)
        XCTAssertEqual(switched.vin, Fixture.otherVIN)
        XCTAssertNil(try projectionStore.load())

        let unchanged = try await service.switchActiveVIN(to: Fixture.otherVIN + "  ", expectedEpoch: switched.identityEpoch)
        XCTAssertEqual(unchanged.identityEpoch, "EPOCH-B")
        XCTAssertEqual(unchanged.sessionRevision, 2)
        let back = try await service.switchActiveVIN(to: Fixture.vin, expectedEpoch: switched.identityEpoch)
        XCTAssertEqual(back.identityEpoch, "EPOCH-C")
        let stale = WidgetProjection(version: 99, generatedAtMs: 1, identity: identity, locked: true)
        XCTAssertThrowsError(try ledger.update(identity: identity, nowMs: now.gwmMilliseconds) { state, _ in
            state.observed = stale
        })
        try store.db.save(stale, to: ProjectionStore.fileName)
        XCTAssertNil(try projectionStore.load())
    }

    func testSignOutWritesCredentialFreeBarrier() async throws {
        let store = makeStore()
        let projectionStore = ProjectionStore(layout: StorageLayout(root: root))
        let service = makeService(epochs: ["EPOCH-A", "EPOCH-OUT"], store: store)
        let session = try await service.establish(draft(), attempt: store.beginLogin())
        let identity = try XCTUnwrap(session.vehicleIdentity)
        let ledger = CommandLedgerStore(layout: StorageLayout(root: root))
        try ledger.update(identity: identity, nowMs: now.gwmMilliseconds) { state, _ in
            state.observed = WidgetProjection(version: 0, generatedAtMs: 1, identity: identity, locked: true)
        }
        XCTAssertEqual(try projectionStore.load()?.locked, true)

        let barrier = try await service.signOut()

        XCTAssertEqual(barrier.status, .signedOut)
        XCTAssertEqual(barrier.identityEpoch, "EPOCH-OUT")
        XCTAssertEqual(barrier.sessionRevision, 2)
        XCTAssertTrue(barrier.accessToken.isEmpty)
        XCTAssertTrue(barrier.securityToken.isEmpty)
        XCTAssertNil(barrier.accessTokenExpiresAt)
        XCTAssertNil(barrier.securityTokenExpiresAt)
        XCTAssertNil(barrier.ssoToken)
        XCTAssertNil(barrier.ptToken)
        XCTAssertNil(barrier.ssoId)
        XCTAssertNil(barrier.phone)
        XCTAssertNil(barrier.vin)
        XCTAssertNil(try projectionStore.load())
        XCTAssertEqual(try store.load(), barrier)
    }

    func testSignOutWithoutSessionFails() async throws {
        let store = makeStore()
        do {
            _ = try await makeService(epochs: ["EPOCH-OUT"], store: store).signOut()
            XCTFail("signing out without a session must fail")
        } catch let failure as SessionIdentityFailure {
            XCTAssertEqual(failure, .notSignedIn)
        }
    }

    func testEstablishedSessionRejectsInvalidDraft() async throws {
        let store = makeStore()
        do {
            try await makeService(epochs: ["EPOCH-A"], store: store).establish(
                draft(accessToken: ""), attempt: store.beginLogin()
            )
            XCTFail("an empty access token must be rejected")
        } catch let failure as SessionIdentityFailure {
            XCTAssertEqual(failure, .invalidDraft("accessToken"))
        }
        XCTAssertNil(try store.load())
    }

    func testCoordinatorRefusesToRefreshAfterSignOut() async throws {
        let store = makeStore()
        let identity = makeService(epochs: ["EPOCH-A", "EPOCH-OUT"], store: store)
        try await identity.establish(draft(), attempt: store.beginLogin())
        try await identity.signOut()

        let transport = ScriptedTransportForIdentityTests()
        let fixedNow = now
        let coordinator = SessionCoordinator(
            store: store,
            gateway: GatewayClient(transport: transport, credentials: SigningCredentials(appKey: "K", authSecret: "S")),
            clock: { fixedNow }
        )
        do {
            _ = try await coordinator.refreshSecurityTokenIfNeeded(securityPwd: "CIPHER")
            XCTFail("a signed-out session must not refresh")
        } catch let failure as SessionRefreshFailure {
            XCTAssertEqual(failure, .notSignedIn)
        }
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 0)
    }
}

private final class ScriptedTransportForIdentityTests: HTTPTransporting, @unchecked Sendable {
    private let counter = IdentityCallCounter()

    func callCount() async -> Int {
        await counter.value
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        await counter.bump()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(#"{"code":"000000","data":"SEC"}"#.utf8), response)
    }
}

private actor IdentityCallCounter {
    private var count = 0

    func bump() { count += 1 }
    var value: Int { count }
}
