import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class SharedSessionTests: ServiceTestCase {
    private func coordinator(_ mock: MockTransport) -> SessionCoordinator {
        SessionCoordinator(
            store: store, gateway: GatewayClient(transport: mock, credentials: Fixture.signing), clock: { Fixture.now }
        )
    }

    func testTwoOwnersShareOneRenewalAndRecoverExpiredLease() async throws {
        var initial = Fixture.session()
        initial.securityToken = ""
        try store.seed(initial)
        try store.db.save(
            RenewalLease(owner: UUID(), epoch: initial.identityEpoch, expiresAtMs: Fixture.now.gwmMilliseconds),
            to: RenewalKind.security.file
        )
        let started = TestLatch()
        let release = TestLatch()
        let mock = MockTransport { _ in
            await started.signal()
            await release.wait()
            return (200, #"{"code":0,"data":"fresh"}"#)
        }
        let a = coordinator(mock)
        let b = coordinator(mock)
        async let first = a.refreshSecurityTokenIfNeeded(securityPwd: "test")
        await started.wait()
        async let second = b.refreshSecurityTokenIfNeeded(securityPwd: "test")
        await release.signal()
        let results = try await (first, second)
        XCTAssertEqual(results.0, .refreshed(revision: 2))
        XCTAssertEqual(results.1, .notNeeded)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    func testParallelAccessSuccessAndSecurityBackoffMergeBothRevisions() async throws {
        var initial = Fixture.session()
        initial.accessTokenExpiresAt = 1
        initial.securityToken = ""
        try store.seed(initial)
        let started = TestLatch()
        let release = TestLatch()
        let security = coordinator(MockTransport { _ in
            await started.signal()
            await release.wait()
            return (503, "")
        })
        let access = coordinator(MockTransport { _ in (200, #"{"code":0,"data":{"accessToken":"rotated"}}"#) })
        async let delayed = security.refreshSecurityTokenIfNeeded(securityPwd: "test")
        await started.wait()
        let result = try await access.refreshAccessTokenIfNeeded()
        await release.signal()
        XCTAssertEqual(result, .refreshed(revision: 2))
        do {
            _ = try await delayed
            XCTFail("failed renewal must surface")
        } catch SessionRefreshFailure.retryable { }
        let saved = try XCTUnwrap(store.load())
        XCTAssertEqual(saved.sessionRevision, 3)
        XCTAssertEqual(saved.accessToken, "rotated")
        XCTAssertEqual(saved.securityRefreshBlockedUntilMs, Fixture.now.gwmMilliseconds + SessionCoordinator.failureBackoffMs)
    }

    func testLogoutDuringRenewalPersistsEvenWhenOldFailureArrives() async throws {
        var initial = Fixture.session()
        initial.securityToken = ""
        try store.seed(initial)
        let identity = SessionIdentityService(store: store)
        let mock = MockTransport { _ in
            try await identity.signOut()
            return (503, "")
        }
        let outcome = try await coordinator(mock).refreshSecurityTokenIfNeeded(securityPwd: "test")
        XCTAssertEqual(outcome, .stale)
        let saved = try XCTUnwrap(store.load())
        XCTAssertEqual(saved.status, .signedOut)
        XCTAssertNil(saved.securityRefreshBlockedUntilMs)
    }

    func testLegacySessionGetsNewEpochAndRejectsUnownedData() async throws {
        let payload = #"{"deviceId":"test","ssoId":"user","vin":"ABC12345678901234","accessToken":"AT","securityToken":"old"}"#
        try Data(payload.utf8).write(to: layout.url(SessionStore.fileName))
        let old = WidgetProjection(version: 42, generatedAtMs: 0, identity: .init(vin: Fixture.vin, ssoId: "user"))
        try store.db.save(old, to: ProjectionStore.fileName)
        let projection = ProjectionStore(layout: layout)
        XCTAssertNil(try projection.load())
        let restored = try await SessionIdentityService(store: store).restore()
        let session = try XCTUnwrap(restored)
        XCTAssertFalse(session.identityEpoch.isEmpty)
        XCTAssertEqual(session.sessionRevision, 1)
        XCTAssertTrue(session.securityToken.isEmpty)
        XCTAssertThrowsError(try ledger.update(identity: old.identity, nowMs: Fixture.now.gwmMilliseconds) { state, _ in
            state.observed = old
        })
        XCTAssertNil(try projection.load())
    }

    func testCorruptOrEmptyFileIsNotAnEmptyInstallation() throws {
        for data in [Data(), Data("{".utf8)] {
            try data.write(to: layout.url(SessionStore.fileName))
            XCTAssertThrowsError(try store.beginLogin()) { error in
                XCTAssertEqual(error as? StorageError, .corruptedFile(SessionStore.fileName))
            }
        }
    }

    func testBarrierFailureMustSurface() async throws {
        try store.seed(Fixture.session())
        let failing = SessionStore(db: AtomicJSONStore(layout: layout) { name in
            if name == SessionStore.fileName { throw StorageError.corruptedFile(name) }
        })
        do {
            try await SessionIdentityService(store: failing).signOut()
            XCTFail("must not report a persisted logout")
        } catch {
            XCTAssertEqual(try store.load()?.status, .active)
        }
    }
}
