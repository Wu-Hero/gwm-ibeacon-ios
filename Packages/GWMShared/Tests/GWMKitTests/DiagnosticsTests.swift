import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class DiagnosticsTests: ServiceTestCase {
    private let now = Fixture.now.gwmMilliseconds

    func testTransportCountsActualAttemptsAndPreservesResponsesAndErrors() async throws {
        let clock = TestClock()
        let fake = MockTransport { request in
            switch request.url?.lastPathComponent {
            case "ok": clock.advance(0.1); return (200, "private-response")
            case "limited": clock.advance(0.2); return (429, "private-response")
            case "server": clock.advance(0.3); return (503, "private-response")
            default: clock.advance(0.4); throw HTTPTransportError.transport("private-error")
            }
        }
        let transport = DiagnosticTransport(base: fake, layout: layout, clock: { clock.now })
        let log = DiagnosticsLog(layout: layout, now: { clock.now })
        for (path, status) in [("ok", 200), ("limited", 429), ("server", 503), ("offline", 0)] {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "https://example.invalid/\(path)?vin=\(Fixture.vin)")))
            request.setValue("private-header", forHTTPHeaderField: "Authorization")
            request.httpBody = Data("private-body".utf8)
            do {
                let (body, response) = try await transport.send(request)
                XCTAssertEqual(response.statusCode, status)
                XCTAssertEqual(body, Data("private-response".utf8))
            } catch let failure as HTTPTransportError {
                XCTAssertEqual(status, 0)
                XCTAssertEqual(failure, .transport("private-error"))
            }
        }
        try log.append(.init(ts: now, kind: "readFailed", source: "app", outcome: "unknown", operationID: UUID()))
        let calls = await fake.count()
        let report = try log.report()
        XCTAssertEqual(calls, 4)
        XCTAssertEqual(report.attempts, calls)
        XCTAssertEqual(report.failures, 3)
        XCTAssertEqual(report.rateLimited, 1)
        XCTAssertEqual(report.averageLatencyMs, 250)
        XCTAssertEqual(report.p95LatencyMs, 400)
        XCTAssertEqual(report.eventCount, 5)
        let disk = try Data(contentsOf: log.fileURL(for: clock.now))
        for data in [disk, try log.export()] {
            let text = String(decoding: data, as: UTF8.self)
            for forbidden in [Fixture.vin, "example.invalid", "private-", "Authorization", "vin="] {
                XCTAssertFalse(text.contains(forbidden))
            }
        }
    }

    func testRollingWindowsCrossMidnightAndRetentionTrimsOnlyExpiredLines() throws {
        let instant = Date(timeIntervalSince1970: 20_000 * 86_400 + 900)
        for age in [90_000, 86_401, 86_400, 3_601, 3_600, 1, 0] {
            let date = instant.addingTimeInterval(-Double(age))
            let log = DiagnosticsLog(layout: layout, now: { date })
            try log.append(.init(ts: date.gwmMilliseconds, kind: "network", http: 429, latencyMs: 100, outcome: "httpError"))
        }
        let log = DiagnosticsLog(layout: layout, now: { instant })
        try log.append(.init(ts: instant.gwmMilliseconds + 1000, kind: "network", http: 200, outcome: "ok"))
        try log.prune()
        let report = try log.report()
        XCTAssertEqual(report.attempts, 3)
        XCTAssertEqual(report.failures, 3)
        XCTAssertEqual(report.rateLimited, 3)
        XCTAssertEqual(report.eventCount, 5)
        XCTAssertEqual(try diagnosticEvents(log.export()).count, 5)
        let previous = log.fileURL(for: instant.addingTimeInterval(-86_400))
        let persisted = try diagnosticEvents(Data(contentsOf: previous))
        XCTAssertEqual(persisted.map(\.ts).min(), instant.gwmMilliseconds - 86_400_000)
    }

    func testCorruptLineAndTornTailCannotLeakOrSwallowNextWrite() throws {
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        let id = UUID()
        let event = DiagnosticEvent(ts: now, kind: "private-kind", source: "private-source", http: 99999,
                                    code: "private-code", latencyMs: Int.max, outcome: "private-result", operationID: id)
        try log.append(event)
        let url = log.fileURL(for: Fixture.now)
        var contents = try Data(contentsOf: url)
        XCTAssertFalse(String(decoding: contents, as: UTF8.self).contains("private-"))
        contents.append(Data("bad record\n".utf8))
        contents.append(try JSONEncoder().encode(event))
        contents.append(Data("\n{\"ts\":1".utf8))
        try contents.write(to: url)
        XCTAssertEqual(try log.report().eventCount, 2)
        try log.append(.init(ts: now, kind: "network", http: 204, latencyMs: 10, outcome: "ok"))
        let result = try log.report()
        XCTAssertEqual(result.attempts, 1)
        XCTAssertEqual(result.eventCount, 3)
        XCTAssertTrue(result.recent.allSatisfy { $0.operationID == nil && $0.code == nil })
        let output = try log.export()
        let text = String(decoding: output, as: UTF8.self)
        for item in ["private-", "bad record", "99999", id.uuidString] { XCTAssertFalse(text.contains(item)) }
        XCTAssertEqual(try diagnosticEvents(output).count, 3)
    }

    func testConcurrentReportsAndCapPreserveNewestCompleteEvents() async throws {
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        let base = now - 1000
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                group.addTask {
                    try log.append(.init(ts: base + Int64(index), kind: "network", http: 200, outcome: "ok"))
                    _ = try diagnosticEvents(log.export())
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(try log.report().attempts, 24)
        try log.append(.init(ts: now, kind: "network", http: 429, outcome: "httpError"))
        try log.prune(maxBytes: 220)
        let data = try Data(contentsOf: log.fileURL(for: Fixture.now))
        XCTAssertLessThanOrEqual(data.count, 220)
        XCTAssertEqual(try diagnosticEvents(data).last?.http, 429)
        XCTAssertEqual(try log.report().rateLimited, 1)
    }

    func testObservationCountsMatchingCommandsIncrementallyAfterExternalAppendAndRotation() async throws {
        try store.seed(Fixture.session())
        let action = try operation(.find)
        let observer = VehicleObservationService(layout: layout, clock: { Fixture.now })
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        _ = try CommandGate().reserve(action, in: ledger, clock: { Fixture.now })
        let first = try await observer.current()
        XCTAssertEqual(first.diagnosticCount, 1)
        try log.append(.init(ts: now, kind: "network", http: 200, outcome: "ok"))
        try log.append(.init(ts: now, kind: "dispatch", outcome: "sending", operationID: UUID()))
        try log.append(.init(ts: now, kind: "dispatch", outcome: "sending", operationID: action.id))
        let next = try await observer.current()
        let same = try await observer.current()
        XCTAssertEqual(next.diagnosticCount, 2)
        XCTAssertEqual(same.diagnosticCount, next.diagnosticCount)
        try log.prune(maxBytes: 0)
        try log.append(.init(ts: now, kind: "network", http: 200, outcome: "ok"))
        let rotated = try await observer.current()
        XCTAssertEqual(rotated.diagnosticCount, 0)
    }

    func testFailedLogWriteCannotReplaceTransportResult() async throws {
        try Data("unavailable".utf8).write(to: layout.url("diagnostics"))
        let fake = MockTransport { _ in (429, "unchanged") }
        let transport = DiagnosticTransport(base: fake, layout: layout, clock: { Fixture.now })
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://example.invalid/")))
        let (data, response) = try await transport.send(request)
        XCTAssertEqual(data, Data("unchanged".utf8))
        XCTAssertEqual(response.statusCode, 429)
        let count = await fake.count()
        XCTAssertEqual(count, 1)
    }

    func testRuntimeInstrumentsFakeTransportOnceAndDeniesStaleExport() async throws {
        try store.seed(Fixture.session())
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        let fake = MockTransport { _ in (429, "") }
        let config = try RuntimeConfiguration([
            "GWMGroupID": "fixture", "GWMBusinessKey": "test", "GWMBusinessSecret": "test"
        ])
        let app = try await AppBootstrap.prepare(.app, config: config, db: store.db, transport: fake, clock: { Fixture.now })
        do {
            _ = try await app.service.refresh()
            XCTFail("Expected rate limit")
        } catch VehicleStatusFailure.upstream(.httpStatus(429)) {}
        let report = try await app.diagnostics(for: owner)
        let export = try await app.exportDiagnostics(for: owner)
        XCTAssertEqual(report.attempts, 1)
        XCTAssertEqual(report.rateLimited, 1)
        XCTAssertEqual(try diagnosticEvents(export).first?.http, 429)
        try store.seed(Fixture.session(epoch: "rotated"))
        do {
            _ = try await app.exportDiagnostics(for: owner)
            XCTFail("Stale session exported a file")
        } catch SessionIdentityFailure.stale {}
        let count = await fake.count()
        XCTAssertEqual(count, 1)
    }

    func testStatusErrorsPreserveHTTPCountsAndDropMessagesAndUntrustedCodes() async throws {
        try store.seed(Fixture.session())
        let responses: [(Int, String, StatusDiagnostics.Outcome, String?)] = [
            (200, #"{"code":"551021","message":"private-reason"}"#, .businessRefused, "551021"),
            (200, #"{"code":"13800000000","message":"private-phone"}"#, .businessRefused, nil),
            (200, #"{"code":"private-code"}"#, .businessRefused, nil),
            (200, #"{"code":"UNAUTHORIZED"}"#, .sessionExpired, "UNAUTHORIZED"),
            (200, "private-malformed", .invalidResponse, nil),
            (401, "private-auth", .sessionExpired, nil),
            (429, "private-busy", .rateLimited, nil),
            (503, "private-offline", .httpError, nil),
            (0, "private-transport", .transportError, nil)
        ]
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        for (http, body, outcome, code) in responses {
            let fake = MockTransport { request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.lastPathComponent, "getLastStatus")
                if http == 0 { throw HTTPTransportError.transport(body) }
                return (http, body)
            }
            let traced = DiagnosticTransport(base: fake, layout: layout, clock: { Fixture.now })
            let service = try VehicleService(layout: layout, transport: traced, account: nil, signing: Fixture.signing,
                                             deviceId: "test-device-id", clock: { Fixture.now })
            do {
                _ = try await service.refresh()
                XCTFail("A refused or failed request returned a projection")
            } catch VehicleStatusFailure.upstream { }
            let count = await fake.count()
            XCTAssertEqual(count, 1)
            let event = try XCTUnwrap(log.report().latestStatus)
            XCTAssertEqual(event.status?.outcome, outcome)
            XCTAssertEqual(event.code, code)
            XCTAssertNil(event.status?.present)
            XCTAssertEqual(event.status?.platform, .unknown)
        }
        let report = try log.report()
        XCTAssertEqual(report.attempts, responses.count)
        XCTAssertEqual(report.failures, 4)
        XCTAssertEqual(report.rateLimited, 1)
        XCTAssertEqual(report.eventCount, responses.count * 2)
        XCTAssertTrue(report.recent.allSatisfy { $0.interface == .getLastStatus })
        for data in [try Data(contentsOf: log.fileURL(for: Fixture.now)), try log.export()] {
            let text = String(decoding: data, as: UTF8.self)
            for value in ["private-", "13800000000", Fixture.vin, "test-device-id", "operationID", "vin="] {
                XCTAssertFalse(text.contains(value))
            }
        }
    }

    func testStatusPresenceAndPlatformUseClosedValuesOnDiskAndOnReexport() async throws {
        try store.seed(Fixture.session())
        let identity = try XCTUnwrap(store.load()?.vehicleIdentity)
        var summary = VehicleSummary(vin: Fixture.vin, isDefault: true, licenseNumber: "private-plate")
        summary.belongPlatform = "private-platform"
        summary.vehicleNetworkType = 987654321
        XCTAssertEqual(StatusDiagnostics.Platform(summary), .unknown)
        summary.belongPlatform = "gtsp"
        try ledger.update(identity: identity, nowMs: now) { state, _ in state.summary = summary }
        let fake = MockTransport { _ in
            (200, #"""
            {"code":"000000","data":{"acquisitionTime":1759999999000,"mileage":98765,
            "powerBatteryPercent":0,"mainDrveDoorLockSts":1,"latitude":23.4123,"longitude":112.1278,
            "address":"private-address","parkingLot":"A-0150","url":"https://example.invalid/photo",
            "seqNo":"private-sequence","accessToken":"private-token","vin":"ABC12345678901234"}}
            """#)
        }
        _ = try await makeService(fake).refresh()
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        var event = try XCTUnwrap(log.report().latestStatus)
        XCTAssertEqual(event.requestedAtMs, now)
        XCTAssertEqual(event.code, "000000")
        XCTAssertEqual(event.status?.age, .underOneMinute)
        XCTAssertEqual(event.status?.platform, .gtsp)
        XCTAssertEqual(event.status?.present, [.mileage, .battery, .lock])
        XCTAssertEqual(event.changed, true)
        let url = log.fileURL(for: Fixture.now)
        let id = UUID()
        event.source = "private-source"
        event.code = "１２３"
        event.operationID = id
        event.outcome = "private-result"
        event.version = 987654321
        event.http = 98765
        event.requestedAtMs = now + 1
        try log.append(event)
        var disk = try Data(contentsOf: url)
        let forbidden = [Fixture.vin, "private-", "A-0150", "example.invalid", "latitude", "longitude", "parkingLot",
                         "23.4123", "112.1278", "seqNo", "accessToken", "1759999999000", "98765", "１２３", id.uuidString]
        for value in forbidden { XCTAssertFalse(String(decoding: disk, as: UTF8.self).contains(value)) }
        // Simulate a record written before redaction, bypassing append's allowlist.
        disk.append(try JSONEncoder().encode(event))
        disk.append(0x0A)
        try disk.write(to: url)
        for data in [try log.export(), try JSONEncoder().encode(log.report().recent)] {
            let text = String(decoding: data, as: UTF8.self)
            for value in forbidden { XCTAssertFalse(text.contains(value)) }
        }
        let events = try diagnosticEvents(log.export())
        XCTAssertEqual(events.map(\.code), ["000000", nil, nil])
        XCTAssertEqual(events.compactMap(\.requestedAtMs), [now])
        XCTAssertTrue(events.allSatisfy { $0.status?.platform == .gtsp && $0.operationID == nil })
    }

    func testLostReceiptAndConcurrentReadbackShareOneGETWithoutReplayingCommand() async throws {
        try store.seed(Fixture.session())
        let entered = TestLatch(), release = TestLatch(), clock = TestClock()
        let mock = MockTransport { request in
            if request.url?.lastPathComponent == "sendCmd" { throw HTTPTransportError.transport("private-receipt") }
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.lastPathComponent, "getLastStatus")
            await entered.signal()
            await release.wait()
            return (200, #"{"code":"999999","message":"private-reason"}"#)
        }
        let service = try makeService(mock, clock: { clock.now })
        let action = try operation(.lock)
        let outcome = try await service.execute(action)
        XCTAssertEqual(outcome.status, .unknown)
        clock.advance(3)
        async let first = service.projection()
        await entered.wait()
        let competing = try await service.projection()
        await release.signal()
        let result = try await first
        XCTAssertEqual(competing?.doorControl?.phase, .unknown)
        XCTAssertEqual(result?.doorControl?.phase, .unknown)
        XCTAssertNil(result?.nextConfirmationAtMs)
        _ = try await service.projection()
        let commands = await mock.count("sendCmd")
        let reads = await mock.count("getLastStatus")
        XCTAssertEqual(commands, 1)
        XCTAssertEqual(reads, 1)
        let log = DiagnosticsLog(layout: layout, now: { clock.now })
        let events = try diagnosticEvents(log.export())
        XCTAssertEqual(events.map(\.kind), ["admitted", "dispatch", "receipt", "readStarted", "readFailed"])
        XCTAssertEqual(events.last?.status?.outcome, .businessRefused)
        XCTAssertEqual(events.last?.code, "999999")
        XCTAssertEqual(events.last?.requestedAtMs, clock.now.gwmMilliseconds)
        XCTAssertTrue(events.allSatisfy { $0.operationID == nil })
        let screen = try await VehicleObservationService(layout: layout, clock: { clock.now }).current()
        XCTAssertEqual(screen.diagnosticCount, events.count)
        let text = String(decoding: try log.export(), as: UTF8.self)
        for value in [action.id.uuidString, Fixture.vin, "private-", "seqNo"] { XCTAssertFalse(text.contains(value)) }
    }

    func testZeroAndFalseArePresentAndMissingOneControlFieldIsPartial() {
        var comfort = VehicleComfort()
        comfort[.airConditioner] = false
        comfort[.frontDefrost] = false
        comfort[.rearDefrost] = false
        var sample = VehicleSnapshot(capturedAtMs: now, mileageKm: 0, evRangeKm: 0, fuelLiters: 0,
                                     batteryPercent: 0, cabinTemperatureC: 0, locked: false,
                                     trunkOpen: false, sentinelOn: false, comfort: comfort)
        sample.fuelRangeKm = 0
        sample.engineRunning = false
        let complete = StatusReport(.init(code: "0", snapshot: sample), previous: nil, platform: .unknown, nowMs: now)
        XCTAssertEqual(complete.details.outcome, .ok)
        XCTAssertEqual(complete.details.present, StatusDiagnostics.Field.allCases)
        sample.trunkOpen = nil
        let partial = StatusReport(.init(code: "0", snapshot: sample), previous: nil, platform: .unknown, nowMs: now)
        XCTAssertEqual(partial.details.outcome, .partial)
        XCTAssertEqual(partial.details.present, StatusDiagnostics.Field.allCases.filter { $0 != .trunk })
    }

    func testLoginEventsKeepOnlyClosedEnumsAndDigitCodes() async throws {
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        try log.append(DiagnosticEvent(
            ts: now, kind: "loginSign", http: 200, code: "13800000000",
            latencyMs: 7, outcome: "signGlitch", version: 3
        ))
        try log.append(DiagnosticEvent(
            ts: now, kind: "loginSign", http: 200, code: "4001",
            latencyMs: 7, outcome: "signExhausted", version: 8
        ))
        try log.append(DiagnosticEvent(
            ts: now, kind: "loginSign", http: 500, code: "4001",
            latencyMs: 99_999, outcome: "text", version: 99
        ))
        try log.append(DiagnosticEvent(ts: now, kind: "signKeys", source: "zzzz", outcome: "secret32"))
        try log.append(DiagnosticEvent(
            ts: now, kind: "signKeys", source: "1862f84c", outcome: "secret32"
        ))

        let events = try diagnosticEvents(try log.export())
        let sign = events.filter { $0.kind == "loginSign" }
        XCTAssertEqual(sign.count, 3)
        XCTAssertEqual(sign.map { $0.code }, [nil, "4001", "4001"])
        XCTAssertEqual(sign.map { $0.outcome }, ["signGlitch", "signExhausted", "unknown"])
        XCTAssertEqual(sign.map { $0.version }, [3, 8, nil])
        XCTAssertEqual(sign.map { $0.http }, [200, 200, nil])
        XCTAssertEqual(sign.map { $0.latencyMs }, [7, 7, nil])

        let keys = events.filter { $0.kind == "signKeys" }
        XCTAssertEqual(keys.map { $0.source }, [nil, "1862f84c"])
        // The allowlist applies per field: a non-hex `source` is cleared while the
        // recognised `outcome` label survives.
        XCTAssertEqual(keys.map { $0.outcome }, ["secret32", "secret32"])
    }


    func testLoginFormatEventsKeepOnlyClosedEnums() async throws {
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        try log.append(DiagnosticEvent(
            ts: now, kind: "loginFormat", http: 200, code: "0", outcome: "nonEnvelope", version: 1
        ))
        try log.append(DiagnosticEvent(
            ts: now, kind: "loginFormat", http: 200, code: "13800000000",
            outcome: "decryptFailed", version: 99
        ))
        let events = try diagnosticEvents(try log.export()).filter { $0.kind == "loginFormat" }
        XCTAssertEqual(events.map { $0.code }, ["0", nil])
        XCTAssertEqual(events.map { $0.version }, [1, nil])
        XCTAssertEqual(events.map { $0.outcome }, ["nonEnvelope", "decryptFailed"])
    }

    func testCheckinAndRenewalSanitizeClosedFields() throws {
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        try log.append(DiagnosticEvent(ts: now, kind: "checkin", source: "query",
                                       http: 401, code: "401", outcome: "failed"))
        try log.append(DiagnosticEvent(ts: now, kind: "checkin", source: "submit",
                                       http: 200, code: "500123", outcome: "failed"))
        try log.append(DiagnosticEvent(ts: now, kind: "checkin", source: "app",
                                       http: 9999, code: "private-code", outcome: "failed"))
        try log.append(DiagnosticEvent(ts: now, kind: "checkin", outcome: "failed"))
        try log.append(DiagnosticEvent(ts: now, kind: "checkinRenewal", source: "access",
                                       code: "private", outcome: "changed"))
        try log.append(DiagnosticEvent(ts: now, kind: "checkinRenewal", source: "private-source",
                                       outcome: "unexpected"))

        let disk = try Data(contentsOf: log.fileURL(for: Fixture.now))
        let report = try log.report()
        let exported = try log.export()
        for text in [String(decoding: disk, as: UTF8.self), String(decoding: exported, as: UTF8.self)] {
            for forbidden in ["500123", "private-code", "private-source", "private"] {
                XCTAssertFalse(text.contains(forbidden), text)
            }
        }

        for events in [try diagnosticEvents(disk), report.recent, try diagnosticEvents(exported)] {
            let checks = events.filter { $0.kind == "checkin" }
            XCTAssertEqual(checks.count, 4)
            let queryChecks = checks.filter { $0.source == "query" }
            XCTAssertEqual(queryChecks.count, 1)
            XCTAssertEqual(queryChecks.first?.http, 401)
            XCTAssertEqual(queryChecks.first?.code, "401")
            let submitChecks = checks.filter { $0.source == "submit" }
            XCTAssertEqual(submitChecks.count, 1)
            XCTAssertEqual(submitChecks.first?.http, 200)
            XCTAssertNil(submitChecks.first?.code)
            let legacy = checks.filter { $0.source == nil }
            XCTAssertEqual(legacy.count, 2)
            XCTAssertTrue(legacy.allSatisfy { $0.http == nil && $0.code == nil && $0.outcome == "failed" })
            for event in events where event.kind == "checkin" || event.kind == "checkinRenewal" {
                XCTAssertNil(event.status)
                XCTAssertNil(event.operationID)
            }
            let renewals = events.filter { $0.kind == "checkinRenewal" }
            XCTAssertEqual(Set(renewals.map(\.outcome)), Set(["changed", "missing"]))
            XCTAssertEqual(Set(renewals.map(\.source)), Set(["access", nil]))
            XCTAssertTrue(renewals.allSatisfy { $0.http == nil && $0.code == nil })
        }
        XCTAssertEqual(report.attempts, 0)
    }
}
