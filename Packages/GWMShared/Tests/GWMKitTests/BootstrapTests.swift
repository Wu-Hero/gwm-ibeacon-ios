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
