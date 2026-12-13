import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private actor CallCounter {
    private(set) var count = 0

    func bump() -> Int {
        count += 1
        return count
    }
}

private final class ScriptedTransport: HTTPTransporting, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) async throws -> (Int, String)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Int, String)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = try await handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (Data(body.utf8), response)
    }
}

final class SessionCoordinatorTests: XCTestCase {
    private var root: URL!
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private let contract = SigningCredentials(appKey: "APPKEY", authSecret: "SECRET")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private func seconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970.rounded())
    }

    private func makeStore() -> SessionStore {
        SessionStore(layout: StorageLayout(root: root))
    }

    private func makeSession(securityRemaining: TimeInterval = 2 * 24 * 3600) -> SessionFile {
        SessionFile(
            identityEpoch: "EPOCH-1",
            sessionRevision: 0,
            ssoId: "SSO-1",
            phone: "13800000000",
            accessToken: "AT-1",
            accessTokenExpiresAt: seconds(now.addingTimeInterval(24 * 3600)),
            securityToken: "SEC-OLD",
            securityTokenExpiresAt: seconds(now.addingTimeInterval(securityRemaining)),
            ssoToken: "SSO-TOKEN-1",
            ptToken: "PT-1",
            deviceId: "device-id",
            vin: "ABC1234567890123",
            updatedAtMs: milliseconds(now.addingTimeInterval(-6 * 24 * 3600))
        )
    }

    private func makeCoordinator(
        _ transport: ScriptedTransport,
        store: SessionStore
    ) -> SessionCoordinator {
        let fixedNow = now
        return SessionCoordinator(
            store: store,
            gateway: GatewayClient(transport: transport, credentials: contract),
            clock: { fixedNow }
        )
    }

    func testSecurityRefreshCommitsNewTokenAndRevision() async throws {
        let store = makeStore()
        try store.seed(makeSession())
        let transport = ScriptedTransport { _ in (200, #"{"code":"000000","data":"SEC-NEW"}"#) }
        let coordinator = makeCoordinator(transport, store: store)

        let outcome = try await coordinator.refreshSecurityTokenIfNeeded(securityPwd: "CIPHER")
        XCTAssertEqual(outcome, .refreshed(revision: 1))

        let loaded = try XCTUnwrap(try store.load())
        XCTAssertEqual(loaded.securityToken, "SEC-NEW")
        XCTAssertEqual(loaded.sessionRevision, 1)
        XCTAssertEqual(loaded.securityTokenExpiresAt, seconds(now.addingTimeInterval(30 * 24 * 3600)))
        XCTAssertNil(loaded.securityRefreshBlockedUntilMs)
        XCTAssertEqual(loaded.identityEpoch, "EPOCH-1")
    }

    func testMissingSecurityTokenIsFetchedOnFirstLogin() async throws {
        let store = makeStore()
        var session = makeSession()
        session.securityToken = ""
        session.securityTokenExpiresAt = nil
        try store.seed(session)
        let transport = ScriptedTransport { _ in (200, #"{"code":"000000","data":"SEC-FIRST"}"#) }

        let outcome = try await makeCoordinator(transport, store: store)
            .refreshSecurityTokenIfNeeded(securityPwd: "CIPHER")

        XCTAssertEqual(outcome, .refreshed(revision: 1))
        XCTAssertEqual(try store.load()?.securityToken, "SEC-FIRST")
    }

    func testNoRequestWhenSecurityTokenIsStillFresh() async throws {
        let store = makeStore()
        try store.seed(makeSession(securityRemaining: 20 * 24 * 3600))
        let counter = CallCounter()
        let transport = ScriptedTransport { _ in
            _ = await counter.bump()
            return (200, #"{"code":"000000","data":"SEC-NEW"}"#)
        }
        let outcome = try await makeCoordinator(transport, store: store)
            .refreshSecurityTokenIfNeeded(securityPwd: "CIPHER")

        XCTAssertEqual(outcome, .notNeeded)
        let calls = await counter.count
        XCTAssertEqual(calls, 0)
    }

    func testStaleCommitIsRejectedWhenIdentityChangesMidFlight() async throws {
        let store = makeStore()
        try store.seed(makeSession())
        let staleNow = now
        let intruderStore = store
        let transport = ScriptedTransport { _ in
            // A logout (or another login) lands while the refresh is in flight.
            var replacement = SessionFile(
                identityEpoch: "EPOCH-2",
                sessionRevision: 1,
                accessToken: "",
                securityToken: "THEIRS",
                securityTokenExpiresAt: Int64(staleNow.timeIntervalSince1970 + 30 * 24 * 3600),
                deviceId: "device-id",
                updatedAtMs: Int64(staleNow.timeIntervalSince1970 * 1000)
            )
            replacement.status = .active
            try? intruderStore.seed(replacement)
            return (200, #"{"code":"000000","data":"SEC-NEW"}"#)
        }
        let outcome = try await makeCoordinator(transport, store: store)
            .refreshSecurityTokenIfNeeded(securityPwd: "CIPHER")

        XCTAssertEqual(outcome, .stale)
        let loaded = try XCTUnwrap(try store.load())
        XCTAssertEqual(loaded.identityEpoch, "EPOCH-2")
        XCTAssertEqual(loaded.securityToken, "THEIRS")
        XCTAssertEqual(loaded.sessionRevision, 1)
    }

    func testFailureRecordsSixHourBackoffAndBlocksTheNextAttempt() async throws {
        let store = makeStore()
        try store.seed(makeSession())
        let counter = CallCounter()
        let transport = ScriptedTransport { _ in
            _ = await counter.bump()
            return (503, "boom")
        }
        let coordinator = makeCoordinator(transport, store: store)

        do {
            _ = try await coordinator.refreshSecurityTokenIfNeeded(securityPwd: "CIPHER")
            XCTFail("503 must surface as a retryable failure")
        } catch let failure as SessionRefreshFailure {
            XCTAssertEqual(
                failure,
                .retryable(
                    backoffUntilMs: milliseconds(now) + SessionCoordinator.failureBackoffMs,
                    reason: "httpStatus(503)"
                )
            )
        }

        let loaded = try XCTUnwrap(try store.load())
        XCTAssertEqual(loaded.sessionRevision, 1)
        XCTAssertEqual(
            loaded.securityRefreshBlockedUntilMs,
            milliseconds(now) + SessionCoordinator.failureBackoffMs
        )

        let second = try await coordinator.refreshSecurityTokenIfNeeded(securityPwd: "CIPHER")
        XCTAssertEqual(
            second,
            .blocked(untilMs: milliseconds(now) + SessionCoordinator.failureBackoffMs)
        )
        let calls = await counter.count
        XCTAssertEqual(calls, 1)
    }

    func testAccessRefreshRotatesTokensFromObjectData() async throws {
        let store = makeStore()
        try store.seed(makeSession())
        let transport = ScriptedTransport { _ in
            (200, #"{"code":"000000","data":{"accessToken":"AT-2","ssoToken":"SSO-TOKEN-2","ptToken":"PT-2"}}"#)
        }
        let outcome = try await makeCoordinator(transport, store: store)
            .refreshAccessTokenIfNeeded()

        XCTAssertEqual(outcome, .refreshed(revision: 1))
        let loaded = try XCTUnwrap(try store.load())
        XCTAssertEqual(loaded.accessToken, "AT-2")
        XCTAssertEqual(loaded.ssoToken, "SSO-TOKEN-2")
        XCTAssertEqual(loaded.ptToken, "PT-2")
        XCTAssertEqual(loaded.accessTokenExpiresAt, seconds(now.addingTimeInterval(7 * 24 * 3600)))
        XCTAssertNil(loaded.accessRefreshBlockedUntilMs)
    }

    func testAccessRefreshRequiresStoredSSOCredentials() async throws {
        let store = makeStore()
        var session = makeSession()
        session.ssoToken = nil
        try store.seed(session)
        let transport = ScriptedTransport { _ in
            XCTFail("no request may be sent without an ssoToken")
            return (200, #"{"code":"000000","data":{}}"#)
        }

        do {
            _ = try await makeCoordinator(transport, store: store).refreshAccessTokenIfNeeded()
            XCTFail("missing ssoToken must fail")
        } catch let failure as SessionRefreshFailure {
            XCTAssertEqual(failure, .missingCredential("ssoToken"))
        }
    }
}
