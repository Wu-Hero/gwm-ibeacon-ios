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

    private let configured = "group.com.gwm.ibeacon"
    private let renamed = "group.org.example.resigned"

    private func grants(_ role: AppBootstrap.Role, _ groups: Set<String>, team: String = "TEAM123456") -> SharedContainer.Grants {
        .init(bundleID: "org.example.resigned" + (role == .widget ? ".CarKeyWidget" : ""), team: team, groups: groups)
    }

    func testConfiguredGroupWinsAndAccessErrorsNeverTryAnotherGroup() throws {
        let groups: Set = [configured, renamed, renamed + ".TEAM123456"]
        let host = grants(.app, groups)
        let widget = grants(.widget, groups)
        var probes: [String] = []
        let selected = try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            probes.append(name)
            return layout.root
        }
        XCTAssertEqual(selected.root, layout.root)
        XCTAssertThrowsError(try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            probes.append(name)
            throw CocoaError(.fileReadNoPermission)
        }) { XCTAssertEqual(BootstrapFailure.mapped($0), .protectedData) }
        XCTAssertThrowsError(try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            probes.append(name)
            return nil
        }) { XCTAssertEqual($0 as? StorageError, .missingContainer) }
        XCTAssertEqual(probes, [configured, configured, configured])
        let onlyTeamSuffix = grants(.app, [configured + ".TEAM123456"])
        _ = try SharedContainer.resolve(configured: configured, host: onlyTeamSuffix,
                                        widget: grants(.widget, onlyTeamSuffix.groups)) { name in
            XCTAssertEqual(name, configured + ".TEAM123456")
            return layout.root
        }
    }

    func testBothRolesChooseSameUniqueRenameAndOnlyHostMigratesAndReloadsOnce() throws {
        try seedPrivate()
        try store.db.save(true, to: WidgetReadReceipt.file)
        let host = grants(.app, [renamed, configured, "group.foreign"])
        let widget = grants(.widget, [renamed, "group.foreign", renamed + ".TEAM123456"])
        var probes: [String] = []
        var reloads = 0
        func select(_ role: AppBootstrap.Role) throws -> StorageLayout {
            try StorageSelection.resolve(role, group: configured, protectedDataAvailable: true,
                privateRoot: privateLayout.root, onTransfer: {
                    reloads += 1
                    XCTAssertFalse(FileManager.default.fileExists(atPath: self.layout.url(StorageSelection.pending).path))
                }, resolveGroup: { group in
                    try SharedContainer.resolve(configured: group, host: host, widget: widget) { name in
                        probes.append(name)
                        return layout.root
                    }
                })
        }
        XCTAssertEqual(try select(.widget).root, layout.root)
        XCTAssertEqual(try local.session(), Fixture.session())
        XCTAssertEqual(reloads, 0)
        XCTAssertEqual(try select(.app).root, layout.root)
        XCTAssertNil(try local.session())
        XCTAssertNil(try store.db.load(Bool.self, from: WidgetReadReceipt.file))
        XCTAssertEqual(try store.load(), Fixture.session())
        XCTAssertEqual(try select(.app).root, layout.root)
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(probes, [renamed, renamed, renamed])
    }

    func testAmbiguousForeignOrUnpairedGrantsNeverProbeContainers() throws {
        let related: Set = [renamed, configured + ".TEAM123456"]
        let unrelated: Set = ["group.foreign", renamed + ".unrelated", renamed + "-copy", "group.*"]
        let host = grants(.app, [renamed])
        let widget = grants(.widget, [renamed])
        let pairs: [(SharedContainer.Grants?, SharedContainer.Grants?)] = [
            (grants(.app, related), grants(.widget, related)),
            (grants(.app, unrelated), grants(.widget, unrelated)),
            (host, grants(.widget, [configured])), (host, grants(.widget, [renamed], team: "OTHER12345")),
            (host, host), (nil, widget), (host, nil), (host, grants(.widget, []))
        ]
        for (app, extensionGrants) in pairs {
            XCTAssertThrowsError(try SharedContainer.resolve(configured: configured, host: app, widget: extensionGrants) { _ in
                XCTFail("Unexpected group lookup")
                return nil
            }) { XCTAssertEqual(BootstrapFailure.mapped($0), .noCommonGroup) }
        }
        let privateStore = try StorageSelection.resolve(.app, group: configured, protectedDataAvailable: true,
            privateRoot: privateLayout.root, resolveGroup: { _ in throw StorageError.noCommonGroup })
        XCTAssertEqual(privateStore.location, .noCommonGroup)
        XCTAssertTrue(privateStore.isStandalone)
        XCTAssertThrowsError(try StorageSelection.resolve(.widget, group: configured, protectedDataAvailable: true,
            privateRoot: privateLayout.root, resolveGroup: { _ in throw StorageError.noCommonGroup }))
    }

    func testSignedGroupEvidenceUsesOnlyBoundedEntitlementSlot() throws {
        let bundle = "org.example.resigned"
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "application-identifier": "TEAM123456." + bundle,
            "com.apple.developer.team-identifier": "TEAM123456",
            "com.apple.security.application-groups": [renamed]
        ] as [String: Any], format: .xml, options: 0)
        let size = UInt32(28 + plist.count)
        let header: [UInt32] = [0xfeedfacf, 0x0100000c, 0, 2, 1, 16, 0, 0, 0x1d, 16, 48, size]
        let signature: [UInt32] = [0xfade0cc0, size, 1, 5, 20, 0xfade7171, size - 20]
        var image = header.map(\.littleEndian).withUnsafeBytes { Data($0) }
        image.append(signature.map(\.bigEndian).withUnsafeBytes { Data($0) })
        image.append(plist)
        let url = layout.url("synthetic-image")
        try image.write(to: url)
        let result = try XCTUnwrap(SharedContainer.signedGrants(at: url, bundleID: bundle))
        XCTAssertEqual(result.groups, [renamed])
        XCTAssertEqual(result.team, "TEAM123456")
        XCTAssertThrowsError(try SharedContainer.signedGrants(at: url, bundleID: bundle + ".CarKeyWidget"))
        image[64] = 0xff // Out-of-bounds offset to otherwise intact entitlements.
        try image.write(to: url)
        XCTAssertThrowsError(try SharedContainer.signedGrants(at: url, bundleID: bundle))
        try image.prefix(20).write(to: url)
        XCTAssertThrowsError(try SharedContainer.signedGrants(at: url, bundleID: bundle))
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
        XCTAssertFalse(access.canRequestCode)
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
        XCTAssertThrowsError(try StorageSelection.resolve(.app, group: configured, protectedDataAvailable: true,
            privateRoot: privateLayout.root, onTransfer: { XCTFail("Migration conflict requested a reload") },
            resolveGroup: { _ in self.layout })) { XCTAssertEqual($0 as? BootstrapFailure, .corrupt) }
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

    func testOnlyAccountConfigurationCanRequestCodeWithPersistentInstallationID() async throws {
        let config = try RuntimeConfiguration([
            "GWMGroupID": "fixture", "GWMAccountSecret32": Fixture.account.secret32,
            "GWMAccountSecret36": Fixture.account.secret36, "GWMAccountPassword": Fixture.account.aesPassword
        ])
        let initial = try await AppBootstrap.application(config: empty, db: local, transport: MockTransport { _ in
            XCTFail("Cold start must not send a request"); throw CancellationError()
        })
        XCTAssertFalse(initial.canRequestCode)
        let id = try XCTUnwrap(local.load(String.self, from: StorageSelection.installation))
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.path, LoginService.sendCodePath)
            XCTAssertEqual(request.value(forHTTPHeaderField: "DeviceId"), id)
            let encrypted = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            let body = try GAEnvelope.decrypt(encrypted, password: Fixture.account.aesPassword)
            XCTAssertEqual(body, #"{"flag":"LOGIN","phone":"13800000000"}"#)
            return (200, #"{"code":0}"#)
        }
        let access = try await AppBootstrap.application(config: config, db: local, transport: mock)
        XCTAssertTrue(access.canRequestCode)
        XCTAssertNil(access.runtime)
        XCTAssertNotNil(access.loginIssue)
        do {
            try await access.requestCode(phone: "")
            XCTFail("Expected empty phone rejection")
        } catch LoginFailure.invalidCredential("phone") {}
        try await access.requestCode(phone: "13800000000")
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
        XCTAssertNil(try local.session())
    }

    func testEachMissingAccountParameterPreventsSMSWithoutSending() async throws {
        let mock = MockTransport { _ in XCTFail("Unexpected request"); throw CancellationError() }
        for missing in ["GWMAccountSecret32", "GWMAccountSecret36", "GWMAccountPassword"] {
            var values = ["GWMGroupID": "fixture", "GWMBusinessKey": "test", "GWMBusinessSecret": "test",
                          "GWMAccountSecret32": Fixture.account.secret32, "GWMAccountSecret36": Fixture.account.secret36,
                          "GWMAccountPassword": Fixture.account.aesPassword, "GWMDeviceToken": "synthetic"]
            values[missing] = nil
            let access = try await AppBootstrap.application(config: RuntimeConfiguration(values), db: local, transport: mock)
            XCTAssertFalse(access.canRequestCode, missing)
            XCTAssertEqual(access.runtime?.canLogin, false, missing)
            do {
                try await access.requestCode(phone: "13800000000")
                XCTFail("Unexpected SMS delivery")
            } catch BootstrapFailure.configuration {}
        }
        let calls = await mock.count()
        XCTAssertEqual(calls, 0)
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
        XCTAssertTrue(access.canRequestCode)
        try await access.requestCode(phone: "13800000000")
        values["GWMDeviceToken"] = "<DEVICE_TOKEN>"
        let noToken = try await AppBootstrap.application(config: RuntimeConfiguration(values), db: local, transport: mock)
        let limited = try XCTUnwrap(noToken.runtime)
        XCTAssertFalse(limited.canLogin)
        XCTAssertNotNil(noToken.loginIssue)
        XCTAssertTrue(noToken.canRequestCode)
        try await noToken.requestCode(phone: "13800000000")
        do {
            _ = try await limited.login(phone: "13800000000", code: "000001")
            XCTFail("Missing device token must block login")
        } catch BootstrapFailure.configuration {}
        let calls = await mock.count()
        let sms = await mock.count(LoginService.sendCodePath)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(sms, 2)
    }
}
