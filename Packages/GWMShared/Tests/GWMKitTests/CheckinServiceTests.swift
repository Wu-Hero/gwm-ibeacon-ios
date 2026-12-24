import CryptoKit
import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private struct CheckinCancelledTransport: HTTPTransporting {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw HTTPTransportError.cancelled
    }
}

private actor CheckinStubTransport: HTTPTransporting {
    struct Reply: Sendable {
        let status: Int
        let body: String

        init(_ body: String, status: Int = 200) {
            self.status = status
            self.body = body
        }
    }

    struct Seen: Sendable {
        let url: String
        let method: String
        let headers: [String: String]
        let body: String
        let timeout: TimeInterval
    }

    private var replies: [Reply]
    private(set) var seen: [Seen] = []

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        seen.append(Seen(
            url: request.url?.absoluteString ?? "", method: request.httpMethod ?? "",
            headers: request.allHTTPHeaderFields ?? [:],
            body: request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? "",
            timeout: request.timeoutInterval
        ))
        let reply = replies.isEmpty ? Reply("", status: 500) : replies.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                       httpVersion: nil, headerFields: nil)!
        return (Data(reply.body.utf8), response)
    }
}

private final class CheckinClock: @unchecked Sendable {
    var now: Date

    init(_ now: Date) {
        self.now = now
    }
}

final class CheckinServiceTests: XCTestCase {
    private let infoPath = "/community-u/v1/app/uc/sign/info"
    private let signPath = "/community-u/v1/user/sign/sureNew"
    private let host = "https://gapp-api.gwmapp-h.com"
    private let notSigned = #"{"code":0,"data":{"todayIsSuccessSign":0}}"#
    private let signed = #"{"code":0,"data":{"signId":"sign-1"},"message":"success"}"#

    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    private func date(_ hour: Int, _ minute: Int = 0, day: Int = 16) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private struct Fixture {
        let service: CheckinService
        let transport: CheckinStubTransport
        let layout: StorageLayout
        let clock: CheckinClock
        let calendar: Calendar

        func seen() async -> [CheckinStubTransport.Seen] {
            await transport.seen
        }
    }

    private func makeFixture(
        _ replies: [CheckinStubTransport.Reply] = [], at instant: Date, enabled: Bool = false,
        session: Bool = true
    ) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("checkin-\(UUID().uuidString)", isDirectory: true)
        let layout = StorageLayout(root: root, isStandalone: true)
        try layout.ensureDirectory(root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        if session {
            let file = SessionFile(status: .active, ssoId: "u-1", accessToken: "access-1",
                                   gToken: "g-1", deviceId: "device-1", updatedAtMs: 1_760_000_000_000)
            try AtomicJSONStore(layout: layout).save(file, to: SessionStore.fileName)
        }
        let clock = CheckinClock(instant)
        let transport = CheckinStubTransport(replies)
        let service = CheckinService(layout: layout, transport: transport, clock: { clock.now },
                                     calendar: calendar)
        if enabled { try await service.setEnabled(true) }
        return Fixture(service: service, transport: transport, layout: layout, clock: clock,
                       calendar: calendar)
    }

    private func expectedSign(_ timestamp: String) -> String {
        let digest = SHA256.hash(data: Data((timestamp + "GWM-H5-110001"
            + "8bc742859a7849ec9a924c979afa5a9a").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func testDisabledSwitchMakesNoRequest() async throws {
        let fixture = try await makeFixture(at: date(21, 30))
        let result = await fixture.service.tick()
        XCTAssertEqual(result.outcome, .disabled)
        let seen = await fixture.seen()
        XCTAssertTrue(seen.isEmpty)
    }

    func testBeforeThePlannedMinuteItWaitsAndPersistsTodaysPlan() async throws {
        let fixture = try await makeFixture(at: date(8, 0), enabled: true)
        let result = await fixture.service.tick()
        XCTAssertEqual(result.outcome, .waiting)
        let state = try await fixture.service.state()
        let plan = CheckinSchedule.planMinute(for: "2026-12-16")
        XCTAssertEqual(state.planDay, "2026-12-16")
        XCTAssertEqual(state.planMin, plan)
        XCTAssertEqual(state.tries, 0)
        XCTAssertEqual(state.triesDay, "2026-12-16")
        let seen = await fixture.seen()
        XCTAssertTrue(seen.isEmpty)

        // Moving to the next morning rolls the plan and the counter again.
        fixture.clock.now = date(7, 30, day: 17)
        let next = await fixture.service.tick()
        XCTAssertEqual(next.outcome, .waiting)
        let rolled = try await fixture.service.state()
        XCTAssertEqual(rolled.planDay, "2026-12-17")
        XCTAssertEqual(rolled.planMin, CheckinSchedule.planMinute(for: "2026-12-17"))
        XCTAssertEqual(rolled.tries, 0)
        XCTAssertEqual(rolled.triesDay, "2026-12-17")
    }

    func testRequestHeadersBodySignatureAndSuccess() async throws {
        let instant = date(21, 30)
        let fixture = try await makeFixture(
            [.init(notSigned), .init(signed)], at: instant, enabled: true)
        let result = await fixture.service.tick()
        XCTAssertEqual(result.outcome, .signed)
        XCTAssertEqual(result.state.doneDay, "2026-12-16")
        XCTAssertEqual(result.state.enabled, true)
        XCTAssertEqual(result.state.tries, 1)

        let seen = await fixture.seen()
        XCTAssertEqual(seen.count, 2)
        let first = seen[0]
        let second = seen[1]
        XCTAssertEqual(first.url, host + infoPath)
        XCTAssertEqual(second.url, host + signPath)
        for request in seen {
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.timeout, 8)
            XCTAssertEqual(request.body, #"{"userId":"u-1"}"#)
            XCTAssertEqual(request.headers["Content-Type"], "application/json")
            XCTAssertEqual(request.headers["Authorization"], "access-1")
            XCTAssertEqual(request.headers["G-TOKEN"], "g-1")
            XCTAssertEqual(request.headers["AppID"], "GWM-H5-110001")
            XCTAssertEqual(request.headers["Secret"], "8bc742859a7849ec9a924c979afa5a9a")
            XCTAssertEqual(request.headers["Authtype"], "BMP")
            XCTAssertEqual(request.headers["sourceApp"], "GWM")
            XCTAssertEqual(request.headers["sourcetype"], "H5")
            XCTAssertEqual(request.headers["User-Agent"], "okhttp/4.2.2")
            XCTAssertEqual(request.headers["Origin"], "https://hippo-app-hw.gwmapp-h.com")
            XCTAssertEqual(request.headers["Referer"], "https://hippo-app-hw.gwmapp-h.com/")
            let timestamp = try XCTUnwrap(request.headers["TimeStamp"])
            XCTAssertEqual(timestamp, String(Int64((instant.timeIntervalSince1970 * 1000).rounded())))
            XCTAssertEqual(request.headers["sign"], expectedSign(timestamp))
        }
        // Both requests use the same injected instant, so the header and digest stay paired.
        XCTAssertEqual(seen[0].headers["TimeStamp"], seen[1].headers["TimeStamp"])

        // A second pass on the same day neither repeats the call nor rewrites the switch.
        let again = await fixture.service.tick()
        XCTAssertEqual(again.outcome, .alreadySigned)
        let count = await fixture.seen().count
        XCTAssertEqual(count, 2)
        let stored = try await fixture.service.state()
        XCTAssertEqual(stored.enabled, true)
    }

    func testSignedInfoSkipsTheSubmitRequestForEveryAcceptedFlagShape() async throws {
        for flag in ["1", "\"1\"", "true"] {
            let fixture = try await makeFixture(
                [.init(#"{"code":0,"data":{"todayIsSuccessSign":\#(flag)}}"#)], at: date(21, 30), enabled: true)
            let result = await fixture.service.tick()
            XCTAssertEqual(result.outcome, .alreadySigned, flag)
            XCTAssertEqual(result.state.doneDay, "2026-12-16", flag)
            let seen = await fixture.seen()
            XCTAssertEqual(seen.count, 1, flag)
            XCTAssertEqual(seen.first?.url, host + infoPath, flag)
        }
    }

    func testUnreadableInfoDoesNotSubmit() async throws {
        for reply in [CheckinStubTransport.Reply("<html>private-body</html>"), .init(#"{"code":500}"#)] {
            let fixture = try await makeFixture([reply], at: date(21, 30), enabled: true)
            let result = await fixture.service.tick()
            guard case .failed = result.outcome else {
                return XCTFail("Query failure must not submit or report success")
            }
            let seen = await fixture.seen()
            XCTAssertEqual(seen.map(\.url), [host + infoPath])
            let directory = fixture.layout.directory("diagnostics")
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let text = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
            XCTAssertTrue(text.contains("\"source\":\"query\""), text)
            XCTAssertFalse(text.contains("private-body"), text)
        }
        let server = try await makeFixture([.init("upstream error", status: 500)], at: date(21, 30), enabled: true)
        let failed = await server.service.tick()
        XCTAssertEqual(failed.outcome, .failed("签到查询失败 HTTP 500"))
        let failedPaths = await server.seen()
        XCTAssertEqual(failedPaths.map(\.url), [host + infoPath])
    }

    func testAuthFailurePausesUntilAccessTokenChanges() async throws {
        let cases: [(reply: CheckinStubTransport.Reply, inQuery: Bool)] = [
            (.init(#"{"code":401,"message":"auth"}"#), true),
            (.init("denied", status: 401), true),
            (.init(#"{"code":"UNAUTHORIZED"}"#), true),
            (.init(#"{"code":401}"#), false)
        ]
        for item in cases {
            let prefix: [CheckinStubTransport.Reply] = item.inQuery ? [] : [.init(notSigned)]
            let fixture = try await makeFixture(
                prefix + [item.reply, .init(notSigned), .init(signed)], at: date(21, 30), enabled: true
            )
            let first = await fixture.service.tick()
            XCTAssertEqual(first.outcome, .failed("签到授权已失效，请重新登录后再试"))

            for _ in 0..<4 {
                let manual = await fixture.service.tick(force: true)
                XCTAssertEqual(manual.outcome, .failed("签到授权已失效，请重新登录后再试"))
                let auto = await fixture.service.tick()
                XCTAssertEqual(auto.outcome, .failed("签到授权已失效，请重新登录后再试"))
            }
            let pausedCount = (await fixture.seen()).count
            XCTAssertEqual(pausedCount, item.inQuery ? 1 : 2)

            let rotated = SessionFile(status: .active, ssoId: "u-1", accessToken: "access-2",
                                      gToken: "g-1", deviceId: "device-1", updatedAtMs: 1_760_000_000_000)
            try AtomicJSONStore(layout: fixture.layout).save(rotated, to: SessionStore.fileName)
            let resumed = await fixture.service.tick(force: true)
            XCTAssertEqual(resumed.outcome, .signed)
            let resumedCount = (await fixture.seen()).count
            XCTAssertEqual(resumedCount, pausedCount + 2)
        }
    }

    func testOrdinaryRejectionAndCancelledQueryDoNotPauseOrLogFailure() async throws {
        let ordinary = try await makeFixture(
            [.init(notSigned), .init(#"{"code":500123,"message":"风控拦截"}"#), .init(notSigned), .init(signed)],
            at: date(21, 30), enabled: true
        )
        let first = await ordinary.service.tick()
        XCTAssertEqual(first.outcome, .failed("签到失败 500123 风控拦截"))
        let second = await ordinary.service.tick(force: true)
        XCTAssertEqual(second.outcome, .signed)
        let ordinaryCount = (await ordinary.seen()).count
        XCTAssertEqual(ordinaryCount, 4)

        let fixture = try await makeFixture(at: date(21, 30), enabled: true)
        let clock = fixture.clock
        let service = CheckinService(layout: fixture.layout, transport: CheckinCancelledTransport(),
                                     clock: { clock.now }, calendar: fixture.calendar)
        let cancelled = await service.tick(force: true)
        XCTAssertEqual(cancelled.outcome, .waiting)
        let log = DiagnosticsLog(layout: fixture.layout, now: { clock.now })
        let exported = try log.export()
        let events = try diagnosticEvents(exported)
        XCTAssertTrue(events.allSatisfy { $0.kind != "checkin" })
    }

    func testSubmitAcceptsDocumentedSuccessCodesAndReportsFailures() async throws {
        for code in ["0", "\"0\"", "\"000000\""] {
            let reply = #"{"code":\#(code),"data":{"signId":"sign-1"}}"#
            let fixture = try await makeFixture([.init(notSigned), .init(reply)], at: date(21, 30), enabled: true)
            let result = await fixture.service.tick()
            XCTAssertEqual(result.outcome, .signed, code)
        }

        let fixtures: [(String, String)] = [
            (#"{"code":500123,"message":"风控拦截","description":"备用"}"#, "签到失败 500123 风控拦截"),
            (#"{"code":500123,"description":"备用描述"}"#, "签到失败 500123 备用描述"),
            (#"{"code":0,"data":null}"#, "签到失败 0")
        ]
        for (reply, expected) in fixtures {
            let fixture = try await makeFixture([.init(notSigned), .init(reply)], at: date(21, 30), enabled: true)
            let result = await fixture.service.tick()
            XCTAssertEqual(result.outcome, .failed(expected))
            let state = try await fixture.service.state()
            XCTAssertEqual(state.doneDay, "")
            XCTAssertEqual(state.tries, 1)
        }

        let nonJSON = try await makeFixture([.init(notSigned), .init("oops")], at: date(21, 30), enabled: true)
        let outcome = await nonJSON.service.tick()
        XCTAssertEqual(outcome.outcome, .failed("签到失败 响应非 JSON"))
    }

    func testFiveAttemptsPerDayThenExhaustedEvenWhenForced() async throws {
        var replies: [CheckinStubTransport.Reply] = []
        for _ in 0..<5 {
            replies.append(.init(notSigned))
            replies.append(.init(#"{"code":500123,"message":"风控拦截"}"#))
        }
        let fixture = try await makeFixture(replies, at: date(21, 30), enabled: true)
        for _ in 0..<5 {
            let result = await fixture.service.tick()
            XCTAssertEqual(result.outcome, .failed("签到失败 500123 风控拦截"))
        }
        let afterFive = await fixture.seen()
        XCTAssertEqual(afterFive.count, 10)
        let sixth = await fixture.service.tick()
        XCTAssertEqual(sixth.outcome, .exhausted)
        XCTAssertEqual(sixth.outcome.message, "今日已尝试 5 次，放弃")
        let forced = await fixture.service.tick(force: true)
        XCTAssertEqual(forced.outcome, .exhausted)
        let afterForce = await fixture.seen()
        XCTAssertEqual(afterForce.count, 10)
    }

    func testNextDayResetsTheAttemptCounter() async throws {
        var replies: [CheckinStubTransport.Reply] = []
        for _ in 0..<5 {
            replies.append(.init(notSigned))
            replies.append(.init(#"{"code":500123,"message":"风控拦截"}"#))
        }
        replies.append(.init(notSigned))
        replies.append(.init(signed))
        let fixture = try await makeFixture(replies, at: date(21, 30), enabled: true)
        for _ in 0..<5 { _ = await fixture.service.tick() }
        let exhausted = try await fixture.service.state()
        XCTAssertEqual(exhausted.tries, 5)

        fixture.clock.now = date(21, 30, day: 17)
        let next = await fixture.service.tick()
        XCTAssertEqual(next.outcome, .signed)
        let state = try await fixture.service.state()
        XCTAssertEqual(state.tries, 1)
        XCTAssertEqual(state.triesDay, "2026-12-17")
        XCTAssertEqual(state.doneDay, "2026-12-17")
    }

    func testForceSignsWhileDisabledAndKeepsTheSwitchOff() async throws {
        let fixture = try await makeFixture([.init(notSigned), .init(signed)], at: date(21, 30))
        let result = await fixture.service.tick(force: true)
        XCTAssertEqual(result.outcome, .signed)
        XCTAssertEqual(result.state.enabled, false)
        let stored = try await fixture.service.state()
        XCTAssertEqual(stored.enabled, false)
        XCTAssertEqual(stored.doneDay, "2026-12-16")
    }

    func testMissingCredentialsSkipWithoutARequest() async throws {
        let fixture = try await makeFixture(at: date(21, 30), enabled: true, session: false)
        let result = await fixture.service.tick(force: true)
        XCTAssertEqual(result.outcome, .missingCredentials)
        XCTAssertEqual(result.outcome.message, "未登录，跳过签到")
        let seen = await fixture.seen()
        XCTAssertTrue(seen.isEmpty)
    }

    func testSwitchWritesNeverEraseProgressAndProgressNeverRewritesTheSwitch() async throws {
        let failed = #"{"code":500123,"message":"风控拦截"}"#
        let fixture = try await makeFixture([.init(notSigned), .init(failed)], at: date(21, 30), enabled: true)
        _ = await fixture.service.tick()
        var stored = try await fixture.service.state()
        XCTAssertEqual(stored.tries, 1)
        XCTAssertEqual(stored.doneDay, "")

        _ = try await fixture.service.setEnabled(true)
        stored = try await fixture.service.state()
        XCTAssertEqual(stored.tries, 1)
        XCTAssertEqual(stored.planDay, "2026-12-16")

        _ = try await fixture.service.setEnabled(false)
        stored = try await fixture.service.state()
        XCTAssertFalse(stored.enabled)
        XCTAssertEqual(stored.tries, 1)
    }

    func testSignedResultIsRecordedInDiagnostics() async throws {
        let fixture = try await makeFixture([.init(notSigned), .init(signed)], at: date(21, 30), enabled: true)
        _ = await fixture.service.tick()
        let directory = fixture.layout.directory("diagnostics")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let text = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        XCTAssertTrue(text.contains("\"checkin\""), text)
        XCTAssertTrue(text.contains("\"signed\""), text)
    }
}
