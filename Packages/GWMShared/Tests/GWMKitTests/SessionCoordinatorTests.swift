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

    func testAccessRefreshObservesGTokenWithoutWritingIt() async throws {
        let cases: [(String, String)] = [
            (#"{"code":"000000","data":{"accessToken":"AT-2","gToken":"GT-NEW"}}"#, "changed"),
            (#"{"code":"000000","data":{"accessToken":"AT-2","gToken":"GT-OLD"}}"#, "same"),
            (#"{"code":"000000","data":{"accessToken":"AT-2"}}"#, "missing"),
            (#"{"code":"000000","data":{"accessToken":"AT-2","gToken":"  "}}"#, "missing")
        ]
        let fixedNow = now
        for (body, expected) in cases {
            let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let store = SessionStore(layout: StorageLayout(root: dir))
            var session = makeSession()
            session.gToken = "GT-OLD"
            try store.seed(session)
            let transport = ScriptedTransport { _ in (200, body) }
            let outcome = try await makeCoordinator(transport, store: store).refreshAccessTokenIfNeeded()
            XCTAssertEqual(outcome, .refreshed(revision: 1))
            let loaded = try XCTUnwrap(try store.load())
            XCTAssertEqual(loaded.gToken, "GT-OLD")
            XCTAssertEqual(loaded.accessToken, "AT-2")
            XCTAssertEqual(loaded.sessionRevision, 1)

            let log = DiagnosticsLog(layout: store.db.layout, now: { fixedNow })
            let events = try diagnosticEvents(log.export()).filter { $0.kind == "checkinRenewal" }
            XCTAssertEqual(events.count, 1)
            XCTAssertEqual(events.first?.outcome, expected)
            XCTAssertEqual(events.first?.source, "access")
        }
    }

    func testNonAccessAndFailedAccessSkipGTokenObservationAndIgnoreLogFailure() async throws {
        let fixedNow = now
        func events(_ store: SessionStore) throws -> [DiagnosticEvent] {
            try diagnosticEvents(DiagnosticsLog(layout: store.db.layout, now: { fixedNow }).export())
                .filter { $0.kind == "checkinRenewal" }
        }

        let securityDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let securityStore = SessionStore(layout: StorageLayout(root: securityDir))
        try securityStore.seed(makeSession())
        let security = ScriptedTransport { _ in (200, #"{"code":"000000","data":"SEC-NEW"}"#) }
        _ = try await makeCoordinator(security, store: securityStore).refreshSecurityTokenIfNeeded(securityPwd: "CIPHER")
        XCTAssertTrue(try events(securityStore).isEmpty)

        let failDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let failStore = SessionStore(layout: StorageLayout(root: failDir))
        var initial = makeSession()
        initial.gToken = "GT-OLD"
        try failStore.seed(initial)
        let rejected = ScriptedTransport { _ in (200, #"{"code":"401","message":"bad"}"#) }
        do {
            _ = try await makeCoordinator(rejected, store: failStore).refreshAccessTokenIfNeeded()
            XCTFail("Expected access renewal rejection")
        } catch let failure as SessionRefreshFailure {
            guard case .rejected = failure else { throw failure }
        }
        XCTAssertTrue(try events(failStore).isEmpty)
        XCTAssertEqual(try failStore.load()?.gToken, "GT-OLD")

        let blockedDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let blockedLayout = StorageLayout(root: blockedDir)
        let blockedStore = SessionStore(layout: blockedLayout)
        try blockedStore.seed(makeSession())
        try FileManager.default.createDirectory(at: blockedDir, withIntermediateDirectories: true)
        try Data("not-a-directory".utf8).write(to: blockedLayout.url("diagnostics"))
        let ok = ScriptedTransport { _ in (200, #"{"code":"000000","data":{"accessToken":"AT-2","gToken":"GT-NEW"}}"#) }
        let refreshed = try await makeCoordinator(ok, store: blockedStore).refreshAccessTokenIfNeeded()
        XCTAssertEqual(refreshed, .refreshed(revision: 1))
    }
}
