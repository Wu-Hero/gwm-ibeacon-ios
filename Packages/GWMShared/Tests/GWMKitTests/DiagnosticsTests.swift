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
}
