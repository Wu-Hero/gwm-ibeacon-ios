import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class BootstrapTests: ServiceTestCase {
    private func boot(_ role: AppBootstrap.Role = .app, db: AtomicJSONStore? = nil) async throws -> VehicleRuntime {
        let config = try RuntimeConfiguration([
            "GWMGroupID": "fixture", "GWMBusinessKey": "test", "GWMBusinessSecret": "test"
        ])
        return try await AppBootstrap.prepare(role, config: config, db: db ?? store.db, transport: MockTransport { _ in
            XCTFail("Local startup must not send a request")
            throw CancellationError()
        }, clock: { Fixture.now })
    }

    func testStartupIgnoresRetiredSettingsAndPendingActionsInEitherLaunchOrder() async throws {
        let session = Fixture.session()
        let owner = try XCTUnwrap(session.vehicleIdentity)
        let identity = String(decoding: try JSONEncoder().encode(owner), as: UTF8.self)
        let stamp = Fixture.now.gwmMilliseconds - 1_000
        let config = try RuntimeConfiguration([
            "GWMGroupID": "fixture", "GWMBusinessKey": "test", "GWMBusinessSecret": "test",
            "GWMControlCredential": "synthetic"
        ])
        for direction in ["enter", "exit"] {
            let db = AtomicJSONStore(layout: StorageLayout(root: layout.directory(direction)))
            try db.save(session, to: SessionStore.fileName)
            try db.save(session.deviceId, to: StorageSelection.installation)
            let file = db.layout.url("beacon-automation.json")
            let old = Data("""
            {"schemaVersion":1,"enabled":true,
             "binding":{"beacon":{"uuid":"\(UUID().uuidString)","major":1,"minor":2},
                        "owner":\(identity),"generation":"old","enabledAtMs":\(stamp - 1_000)},
             "pendingAction":{"eventID":"\(UUID().uuidString)","direction":"\(direction)","owner":\(identity),
                              "eventDateMs":\(stamp),"createdAtMs":\(stamp),"phase":"pending"}}
            """.utf8)
            try old.write(to: file)
            let mock = MockTransport { _ in XCTFail("Unexpected startup request"); throw CancellationError() }
            let roles: [AppBootstrap.Role] = direction == "enter" ? [.app, .widget] : [.widget, .app]
            for role in roles {
                let runtime = try await AppBootstrap.prepare(role, config: config, db: db, transport: mock,
                                                             clock: { Fixture.now })
                XCTAssertTrue(runtime.canControl)
                if role == .app {
                    let restored = try await runtime.service.restore()
                    XCTAssertEqual(restored, .ready(owner))
                } else {
                    let snapshot = try await runtime.readForWidgetProvider(timeline: false)
                    XCTAssertEqual(snapshot.projection?.identity, owner)
                }
                XCTAssertEqual(try Data(contentsOf: file), old)
                XCTAssertTrue(try CommandLedgerStore(layout: db.layout).load().entries.isEmpty)
            }
            let calls = await mock.count()
            XCTAssertEqual(calls, 0)
        }
    }

    func testWidgetCannotInstallAndAppReusesIdentifier() async throws {
        do {
            _ = try await boot(.widget)
            XCTFail("Widget created installation")
        } catch { XCTAssertEqual(error as? BootstrapFailure, .migrationRequired) }
        XCTAssertNil(try store.db.load(String.self, from: "installation.json"))
        let app = try await boot()
        let id = try XCTUnwrap(store.db.load(String.self, from: "installation.json"))
        XCTAssertEqual(id.count, 32)
        XCTAssertTrue(id.allSatisfy(\.isHexDigit))
        XCTAssertFalse(app.canControl)
        XCTAssertFalse(app.canLogin)
        _ = try await boot(.widget)
        _ = try await boot()
        XCTAssertEqual(try store.db.load(String.self, from: "installation.json"), id)
        try store.seed(Fixture.session())
        _ = try await boot()
        XCTAssertEqual(try store.db.load(String.self, from: "installation.json"), Fixture.session().deviceId)
    }

    func testProviderReadAloneAcknowledgesCurrentPackageAndInstallationWithoutIdentifiers() async throws {
        let db = AtomicJSONStore(layout: StorageLayout(root: layout.root, location: .shared, packageDate: Fixture.now))
        try db.save("synthetic-installation", to: StorageSelection.installation)
        try FileManager.default.setAttributes([.modificationDate: Fixture.now],
                                              ofItemAtPath: layout.url(StorageSelection.installation).path)
        let app = try await boot(db: db)
        let widget = try await boot(.widget, db: db)
        _ = try await widget.widgetSnapshot(allowDueReadback: false)
        let before = await app.widgetSharingStatus()
        XCTAssertEqual(before, .hostOnly)
        XCTAssertNil(try db.load(WidgetReadReceipt.self, from: WidgetReadReceipt.file))
        do {
            _ = try await app.readForWidgetProvider(timeline: false)
            XCTFail("Host acknowledged a widget read")
        } catch { XCTAssertEqual(error as? BootstrapFailure, .configuration) }
        XCTAssertNil(try db.load(WidgetReadReceipt.self, from: WidgetReadReceipt.file))
        let snapshot = try await widget.readForWidgetProvider(timeline: false)
        XCTAssertEqual(snapshot.state, .signedOut)
        let connected = await app.widgetSharingStatus()
        XCTAssertEqual(connected, .connected)
        let data = try Data(contentsOf: layout.url(WidgetReadReceipt.file))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Double])
        XCTAssertEqual(Set(fields.keys), ["installedAt", "packageDate"])
        let package = StorageLayout(root: layout.root, location: .shared, packageDate: Fixture.now.addingTimeInterval(1))
        let replacement = try await boot(db: AtomicJSONStore(layout: package))
        let replaced = await replacement.widgetSharingStatus()
        XCTAssertEqual(replaced, .hostOnly)

        try store.seed(Fixture.session())
        let nextApp = try await boot(db: db)
        XCTAssertNil(try db.load(WidgetReadReceipt.self, from: WidgetReadReceipt.file))
        _ = try await widget.readForWidgetProvider(timeline: false)
        let stale = await nextApp.widgetSharingStatus()
        XCTAssertEqual(stale, .hostOnly, "An old runtime cannot confirm the replacement installation")
        let nextWidget = try await boot(.widget, db: db)
        _ = try await nextWidget.readForWidgetProvider(timeline: false)
        let confirmed = await nextApp.widgetSharingStatus()
        XCTAssertEqual(confirmed, .connected)
    }

    func testFailedReadProtectionAndMigrationNeverClaimSharing() async throws {
        let app = try await boot()
        let widget = try await boot(.widget)
        let locked = await app.widgetSharingStatus(protectedDataAvailable: false)
        XCTAssertEqual(locked, .protectedData)
        try store.db.save(true, to: StorageSelection.pending)
        do {
            _ = try await widget.readForWidgetProvider(timeline: true)
            XCTFail("Widget read an incomplete transfer")
        } catch { XCTAssertEqual(error as? BootstrapFailure, .migrationRequired) }
        let migration = await app.widgetSharingStatus()
        XCTAssertEqual(migration, .migrationRequired)
        XCTAssertNil(try store.db.load(WidgetReadReceipt.self, from: WidgetReadReceipt.file))
        try store.db.remove(StorageSelection.pending)
        try store.db.save(true, to: WidgetReadReceipt.file)
        let malformed = await app.widgetSharingStatus()
        XCTAssertEqual(malformed, .hostOnly)
        _ = try await widget.readForWidgetProvider(timeline: true)
        let repaired = await app.widgetSharingStatus()
        XCTAssertEqual(repaired, .connected)
        for location in [StorageLayout.Location.standalone, .noCommonGroup] {
            let local = StorageLayout(root: layout.directory("local"), location: location)
            let runtime = try await boot(db: AtomicJSONStore(layout: local))
            let status = await runtime.widgetSharingStatus()
            XCTAssertEqual(status, location == .noCommonGroup ? .noCommonGroup : .standalone)
            XCTAssertFalse(FileManager.default.fileExists(atPath: local.url(WidgetReadReceipt.file).path))
        }
    }

    func testConfigurationSeparatesAccountAndControl() throws {
        XCTAssertThrowsError(try RuntimeConfiguration([:]))
        let values = ["GWMGroupID": "fixture", "GWMBusinessKey": "test", "GWMBusinessSecret": "test",
                      "GWMAccountSecret32": String(repeating: "a", count: 32),
                      "GWMAccountSecret36": String(repeating: "b", count: 36), "GWMAccountPassword": "fixture",
                      "GWMControlCredential": "$(UNRESOLVED)"]
        let config = try RuntimeConfiguration(values)
        XCTAssertNil(config.control)
        XCTAssertNotNil(config.account)
        XCTAssertNil(config.deviceToken)
        XCTAssertEqual(BootstrapFailure.mapped(CocoaError(.fileReadNoPermission)), .protectedData)
    }

    private func seedV2() throws -> CommandLedger {
        let session = Fixture.session()
        try store.seed(session)
        let owner = try XCTUnwrap(session.vehicleIdentity)
        let time = Fixture.now.gwmMilliseconds
        var entry = CommandLedgerEntry(id: UUID().uuidString, resource: .locked, command: "lock",
                                       phase: .accepted, target: .init(locked: true), createdAtMs: time)
        entry.identity = owner
        entry.sentAtMs = time
        entry.deadlineMs = time + 60_000
        entry.confirmDueAtMs = time + 3_000
        var old = CommandLedger(identity: owner, lastStartMs: time)
        old.schemaVersion = 2
        old.version = 17
        old.entries = [entry]
        old.observed = WidgetProjection(version: 1, sampleAtMs: time, generatedAtMs: time, identity: owner, locked: false)
        try store.db.save(old, to: CommandLedgerStore.legacyName)
        old.schemaVersion = 3
        return old
    }

    func testInterruptedMigrationRetainsOriginalAndRestoresLedger() async throws {
        let expected = try seedV2()
        do {
            _ = try await boot(.widget)
            XCTFail("Widget migrated storage")
        } catch { XCTAssertEqual(error as? BootstrapFailure, .migrationRequired) }
        let broken = AtomicJSONStore(layout: layout) { name in
            if name == CommandLedgerStore.fileName { throw CocoaError(.fileWriteNoPermission) }
        }
        do {
            _ = try await boot(db: broken)
            XCTFail("Migration should fail")
        } catch { XCTAssertEqual(error as? BootstrapFailure, .protectedData) }
        XCTAssertEqual(try store.db.load(CommandLedger.self, from: CommandLedgerStore.legacyName), expected)
        XCTAssertNil(try store.db.load(CommandLedger.self, from: CommandLedgerStore.fileName))
        _ = try await boot()
        XCTAssertNil(try store.db.load(CommandLedger.self, from: CommandLedgerStore.legacyName))
        XCTAssertEqual(try ledger.load(), expected)
        _ = try await boot(.widget)
        XCTAssertEqual(try ledger.load(), expected)
    }

    func testConflictIsPreservedAndIdenticalCopiesResumeCleanup() async throws {
        let expected = try seedV2()
        var conflict = expected
        conflict.version += 1
        try store.db.save(conflict, to: CommandLedgerStore.fileName)
        do {
            _ = try await boot()
            XCTFail("Conflict was ignored")
        } catch { XCTAssertEqual(error as? BootstrapFailure, .corrupt) }
        XCTAssertEqual(try store.db.load(CommandLedger.self, from: CommandLedgerStore.fileName), conflict)
        XCTAssertEqual(try store.db.load(CommandLedger.self, from: CommandLedgerStore.legacyName), expected)
        XCTAssertThrowsError(try ledger.load())
        try store.db.save(expected, to: CommandLedgerStore.fileName)
        _ = try await boot()
        XCTAssertEqual(try ledger.load(), expected)
        XCTAssertNil(try store.db.load(CommandLedger.self, from: CommandLedgerStore.legacyName))
    }
}
