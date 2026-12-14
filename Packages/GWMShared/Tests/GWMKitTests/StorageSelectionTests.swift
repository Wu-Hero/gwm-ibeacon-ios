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
    private var namespaceRoot: URL {
        layout.root.appendingPathComponent(SharedContainer.namespace, isDirectory: true)
    }

    private func grants(_ role: AppBootstrap.Role, _ groups: Set<String>,
                        team: String = "TEAM123456") -> SharedContainer.Grants {
        .init(bundleID: "org.example.resigned" + (role == .widget ? ".CarKeyWidget" : ""), team: team, groups: groups)
    }

    func testConfiguredGroupWinsWhenTheOsGrantsIt() throws {
        let groups: Set = [configured, renamed]
        let host = grants(.app, groups)
        let widget = grants(.widget, groups)
        var probes: [String] = []
        let selected = try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            probes.append(name)
            return self.layout.root
        }
        XCTAssertEqual(selected.group, configured)
        XCTAssertEqual(selected.groupSource, .configured)
        XCTAssertEqual(selected.root, namespaceRoot)
        XCTAssertEqual(selected.report?.candidates.first, configured)
        XCTAssertEqual(probes, [configured, renamed, renamed + ".TEAM123456"])
        // A locked container is reported instead of quietly falling through to another group.
        XCTAssertThrowsError(try SharedContainer.resolve(configured: configured, host: host, widget: widget) { _ in
            throw CocoaError(.fileReadNoPermission)
        }) { XCTAssertEqual(BootstrapFailure.mapped($0), .protectedData) }
    }

    func testUnauthorizedConfiguredGroupFallsBackToTheSignedIntersection() throws {
        let signed: Set = ["group.db27e36704266dc0.2", "group.db27e36704266dc0.1"]
        let host = grants(.app, signed)
        let widget = grants(.widget, signed)
        var probes: [String] = []
        let selected = try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            probes.append(name)
            return signed.contains(name) ? self.layout.root : nil
        }
        XCTAssertEqual(selected.group, "group.db27e36704266dc0.1")
        XCTAssertEqual(selected.groupSource, .signature)
        XCTAssertEqual(probes, [configured, "group.db27e36704266dc0.1", "group.db27e36704266dc0.2",
                                renamed, renamed + ".TEAM123456"])
        XCTAssertEqual(selected.report?.attempts.map(\.group), [configured, "group.db27e36704266dc0.1"])
    }

    func testContainerHoldingThisInstallationKeepsThePreviousGroup() throws {
        let previous = layout.directory("previous")
        let namespaced = previous.appendingPathComponent(SharedContainer.namespace, isDirectory: true)
        try layout.ensureDirectory(namespaced)
        try Data("{}".utf8).write(to: namespaced.appendingPathComponent(StorageSelection.installation))
        let groups: Set = [configured, renamed]
        let host = grants(.app, groups)
        let widget = grants(.widget, groups)
        func select() throws -> StorageLayout {
            try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
                name == configured ? self.layout.root : (name == renamed ? previous : nil)
            }
        }
        let app = try select()
        let extensionSide = try select()
        XCTAssertEqual(app.group, renamed)
        XCTAssertEqual(app.groupSource, .signature)
        XCTAssertEqual(app.group, extensionSide.group)
        XCTAssertEqual(app.root, namespaced)
    }

    func testProfileEvidenceAloneSelectsTheAuthorizedGroup() throws {
        let shared = "group.db27e36704266dc0.5"
        let host = SharedContainer.Grants(bundleID: "org.example.host", team: "TEAM123456",
                                          signatureGroups: nil, profileGroups: [shared])
        let widget = SharedContainer.Grants(bundleID: "org.example.host.CarKeyWidget", team: "TEAM123456",
                                            signatureGroups: nil, profileGroups: [shared])
        let selected = try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            name == shared ? self.layout.root : nil
        }
        XCTAssertEqual(selected.group, shared)
        XCTAssertEqual(selected.groupSource, .profile)
    }

    func testNoEvidenceFallsBackToConfiguredAndBundleDerivedNames() throws {
        let host = SharedContainer.Grants(bundleID: "org.example.host")
        let widget = SharedContainer.Grants(bundleID: "org.example.host.CarKeyWidget")
        var probes: [String] = []
        XCTAssertThrowsError(try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            probes.append(name)
            return nil
        }) { error in
            let failure = error as? SharedContainer.Failure
            XCTAssertEqual(failure?.reason, .missingContainer)
            XCTAssertEqual(failure?.report.candidates, [configured, "group.org.example.host"])
            XCTAssertEqual(failure?.report.notes.count, 4)
        }
        XCTAssertEqual(probes, [configured, "group.org.example.host"])
    }

    func testDifferentSigningTeamsNeverContributeEvidence() throws {
        let signed = "group.db27e36704266dc0.1"
        let host = grants(.app, [signed], team: "TEAM123456")
        let widget = grants(.widget, [signed], team: "OTHER12345")
        var probes: [String] = []
        XCTAssertThrowsError(try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            probes.append(name)
            return nil
        }) { XCTAssertEqual(($0 as? SharedContainer.Failure)?.reason, .missingContainer) }
        XCTAssertEqual(probes.first, configured)
        XCTAssertFalse(probes.contains(signed))
    }

    func testBothRolesChooseTheSameGroupFromAsymmetricEvidence() throws {
        let signed: Set = ["group.db27e36704266dc0.1", "group.db27e36704266dc0.2"]
        let host = grants(.app, signed)
        let widget = SharedContainer.Grants(bundleID: "org.example.resigned.CarKeyWidget", team: "TEAM123456",
                                            signatureGroups: nil, profileGroups: signed)
        func select(_ role: AppBootstrap.Role) throws -> StorageLayout {
            try StorageSelection.resolve(role, group: configured, protectedDataAvailable: true,
                privateRoot: privateLayout.root, resolveGroup: { group in
                    try SharedContainer.resolve(configured: group, host: host, widget: widget) { name in
                        signed.contains(name) ? self.layout.root : nil
                    }
                })
        }
        let app = try select(.app)
        let extensionSide = try select(.widget)
        XCTAssertEqual(app.group, "group.db27e36704266dc0.1")
        XCTAssertEqual(app.groupSource, .profile)
        XCTAssertEqual(app.group, extensionSide.group)
        XCTAssertEqual(app.root, namespaceRoot)
    }

    func testOnlyHostMigratesOnceIntoTheSharedNamespace() throws {
        try seedPrivate()
        let signed: Set = [renamed, "group.foreign"]
        let host = grants(.app, signed)
        let widget = grants(.widget, signed)
        var reloads = 0
        func select(_ role: AppBootstrap.Role) throws -> StorageLayout {
            try StorageSelection.resolve(role, group: configured, protectedDataAvailable: true,
                privateRoot: privateLayout.root, onTransfer: {
                    reloads += 1
                    XCTAssertNil(try? AtomicJSONStore(layout: self.privateLayout).session())
                }, resolveGroup: { group in
                    try SharedContainer.resolve(configured: group, host: host, widget: widget) { name in
                        signed.contains(name) ? self.layout.root : nil
                    }
                })
        }
        let widgetSide = try select(.widget)
        XCTAssertEqual(widgetSide.group, "group.foreign")
        XCTAssertEqual(reloads, 0)
        XCTAssertEqual(try local.session(), Fixture.session())
        let appSide = try select(.app)
        XCTAssertEqual(appSide.group, widgetSide.group)
        XCTAssertEqual(reloads, 1)
        XCTAssertNil(try local.session())
        XCTAssertEqual(try AtomicJSONStore(layout: appSide).session(), Fixture.session())
    }

    func testSignedEntitlementsNeverRequireTheBundleIdentifier() throws {
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "application-identifier": "TEAM123456.app.shared.certificate",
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
        let result = try XCTUnwrap(SharedContainer.signatureEntitlements(at: url))
        XCTAssertEqual(result.groups, [renamed])
        XCTAssertEqual(result.team, "TEAM123456")
        image[64] = 0xff // Out-of-bounds offset to otherwise intact entitlements.
        try image.write(to: url)
        XCTAssertNil(SharedContainer.signatureEntitlements(at: url))
        try image.prefix(20).write(to: url)
        XCTAssertNil(SharedContainer.signatureEntitlements(at: url))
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
