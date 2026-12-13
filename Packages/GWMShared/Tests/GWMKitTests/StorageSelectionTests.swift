import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class StorageSelectionTests: ServiceTestCase {
    private var privateLayout: StorageLayout { StorageLayout(root: layout.directory("private"), isStandalone: true) }
    private var local: AtomicJSONStore { AtomicJSONStore(layout: privateLayout) }
    private var empty: RuntimeConfiguration {
        get throws { try RuntimeConfiguration(["GWMGroupID": "group.test"]) }
    }

    private func seedPrivate(_ session: SessionFile = Fixture.session()) throws {
        try local.save(session.deviceId, to: StorageSelection.installation)
        try local.save(session, to: SessionStore.fileName)
    }

    func testFreshPrivateInstallNeedsNoNetworkAndKeepsItsID() async throws {
        let selected = try StorageSelection.resolve(.app, group: "group.test", protectedDataAvailable: true,
            privateRoot: privateLayout.root, resolveGroup: { _ in throw StorageError.missingContainer })
        XCTAssertTrue(selected.isStandalone)
        let transport = MockTransport { _ in XCTFail("Unexpected network"); throw CancellationError() }
        let access = try await AppBootstrap.application(config: empty, db: local, transport: transport)
        let screen = try await access.observations.current()
        XCTAssertTrue(access.isStandalone)
        XCTAssertEqual(screen.session, .signedOut)
        XCTAssertNil(access.runtime)
        XCTAssertNotNil(access.loginIssue)
        let id = try XCTUnwrap(local.load(String.self, from: StorageSelection.installation))
        XCTAssertEqual(id.count, 32)
        _ = try await AppBootstrap.application(config: empty, db: local, transport: transport)
        XCTAssertEqual(try local.load(String.self, from: StorageSelection.installation), id)
        let count = await transport.count()
        XCTAssertEqual(count, 0)
    }

    func testNoPrivateStoreForWidgetOrProtectedOrInaccessibleGroup() throws {
        let root = privateLayout.root
        for role in [AppBootstrap.Role.app, .widget] {
            XCTAssertThrowsError(try StorageSelection.resolve(role, group: "test", protectedDataAvailable: false,
                privateRoot: root, resolveGroup: { _ in XCTFail("Must wait for unlock"); throw StorageError.missingContainer }))
            XCTAssertThrowsError(try StorageSelection.resolve(role, group: "test", protectedDataAvailable: true,
                privateRoot: root, resolveGroup: { _ in throw CocoaError(.fileReadNoPermission) }))
        }
        XCTAssertThrowsError(try StorageSelection.resolve(.widget, group: "test", protectedDataAvailable: true,
            privateRoot: root, resolveGroup: { _ in throw StorageError.missingContainer }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testVerifiedTransferResumesAndPreservesOpenOperationWithoutReplay() async throws {
        try seedPrivate()
        let owner = try XCTUnwrap(Fixture.session().vehicleIdentity)
        let now = Fixture.now.gwmMilliseconds
        var entry = CommandLedgerEntry(id: UUID().uuidString, resource: .locked, command: "lock", phase: .sending,
                                       target: .init(locked: true), createdAtMs: now)
        entry.identity = owner
        entry.sentAtMs = now
        entry.deadlineMs = now + 60_000
        entry.source = .app
        var state = CommandLedger(identity: owner, lastStartMs: now)
        state.entries = [entry]
        try local.save(state, to: CommandLedgerStore.fileName)
        let assets = privateLayout.directory("artwork")
        try privateLayout.ensureDirectory(assets)
        try Data([1, 2, 3]).write(to: assets.appendingPathComponent("a.bin"))
        let fail = AtomicJSONStore(layout: layout) { filename in
            if filename == SessionStore.fileName { throw CocoaError(.fileWriteNoPermission) }
        }
        XCTAssertThrowsError(try StorageSelection.transfer(from: local, to: fail))
        XCTAssertEqual(try local.session(), Fixture.session())
        XCTAssertThrowsError(try store.load())
        try StorageSelection.transfer(from: local, to: store.db)
        XCTAssertNil(try local.session())
        XCTAssertEqual(try store.load(), Fixture.session())
        XCTAssertEqual(try ledger.load(), state)
        XCTAssertEqual(try Data(contentsOf: layout.url("artwork/a.bin")), Data([1, 2, 3]))
        let barrier = try await SessionIdentityService(store: store).signOut()
        try StorageSelection.transfer(from: local, to: store.db)
        XCTAssertEqual(try store.load(), barrier)
        XCTAssertEqual(barrier.status, .signedOut)
    }

    func testConflictingLogoutAndAccountAreNeverOverwritten() throws {
        try seedPrivate()
        let barrier = SessionFile(identityEpoch: "logout", sessionRevision: 2, status: .signedOut,
                                  deviceId: Fixture.session().deviceId, updatedAtMs: Fixture.now.gwmMilliseconds)
        try store.seed(barrier)
        XCTAssertThrowsError(try StorageSelection.transfer(from: local, to: store.db))
        XCTAssertEqual(try local.session(), Fixture.session())
        XCTAssertEqual(try store.db.session(), barrier)
        XCTAssertThrowsError(try store.load(), "A widget must not act during conflict")
    }

    func testPrivateLogoutMigratesAsBarrierAndCorruptionIsPreserved() async throws {
        try seedPrivate()
        let access = try await AppBootstrap.application(config: empty, db: local, transport: MockTransport { _ in
            XCTFail("Unexpected network"); throw CancellationError()
        })
        try await access.signOut()
        try StorageSelection.transfer(from: local, to: store.db)
        XCTAssertEqual(try store.load()?.status, .signedOut)
        let data = Data("broken".utf8)
        try data.write(to: privateLayout.url(SessionStore.fileName))
        XCTAssertThrowsError(try StorageSelection.transfer(from: local, to: store.db))
        XCTAssertEqual(try Data(contentsOf: privateLayout.url(SessionStore.fileName)), data)
    }

    func testLoginReadAndControlCapabilitiesAreIndependent() async throws {
        var values = ["GWMGroupID": "fixture", "GWMBusinessKey": "test", "GWMBusinessSecret": "test",
                      "GWMAccountSecret32": Fixture.account.secret32, "GWMAccountSecret36": Fixture.account.secret36,
                      "GWMAccountPassword": Fixture.account.aesPassword, "GWMDeviceToken": "synthetic"]
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let access = try await AppBootstrap.application(config: RuntimeConfiguration(values), db: local, transport: mock)
        let runtime = try XCTUnwrap(access.runtime)
        XCTAssertTrue(runtime.canLogin)
        XCTAssertFalse(runtime.canControl)
        try await runtime.service.requestCode(phone: "13800000000")
        values["GWMDeviceToken"] = "<DEVICE_TOKEN>"
        let queryOnly = try await AppBootstrap.application(config: RuntimeConfiguration(values), db: local, transport: mock)
        XCTAssertEqual(queryOnly.runtime?.canLogin, false)
        XCTAssertNotNil(queryOnly.loginIssue)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }
}
