import Foundation
import GWMCore
import GWMKit
import XCTest
@testable import GwmIbeacon

private actor EntryCheckinTransport: HTTPTransporting {
    private var replies: [(Int, String)]
    private(set) var paths: [String] = []

    init(_ replies: [(Int, String)]) {
        self.replies = replies
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        paths.append(request.url?.path ?? "")
        let reply = replies.isEmpty ? (500, "") : replies.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.0,
                                       httpVersion: nil, headerFields: nil)!
        return (Data(reply.1.utf8), response)
    }

    func seenPaths() -> [String] { paths }
}

final class CheckinSettingsTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    private let instant = Date(timeIntervalSince1970: 1_797_457_800) // 2026-12-16 21:50 UTC

    @MainActor
    private func makeService(
        enabled: Bool, replies: [(Int, String)]
    ) async throws -> (service: CheckinService, transport: EntryCheckinTransport, layout: StorageLayout) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("entry-checkin-\(UUID().uuidString)", isDirectory: true)
        let layout = StorageLayout(root: root, isStandalone: true)
        try layout.ensureDirectory(root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let session = SessionFile(status: .active, ssoId: "u-1", accessToken: "access-1",
                                  gToken: "g-1", deviceId: "device-1", updatedAtMs: 1_797_400_000_000)
        try AtomicJSONStore(layout: layout).save(session, to: SessionStore.fileName)
        let transport = EntryCheckinTransport(replies)
        let service = CheckinService(layout: layout, transport: transport,
                                     clock: { [instant] in instant }, calendar: calendar)
        if enabled { try await service.setEnabled(true) }
        return (service, transport, layout)
    }

    private let notSigned = #"{"code":0,"data":{"todayIsSuccessSign":0}}"#
    private let signed = #"{"code":0,"data":{"signId":"sign-1"},"message":"success"}"#

    private let owner = ProjectionIdentity(vin: String(repeating: "A", count: 17), ssoId: "u-1",
                                           identityEpoch: "first")

    @MainActor
    private func waitFor(_ ready: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testStatusTextCoversDoneOffAndPlan() {
        let today = CheckinSchedule.day(of: instant, calendar: calendar)
        var state = CheckinState(enabled: false, doneDay: today)
        XCTAssertEqual(CheckinController.statusText(for: state, now: instant, calendar: calendar), "今日已签到")
        state = CheckinState(enabled: false)
        XCTAssertEqual(CheckinController.statusText(for: state, now: instant, calendar: calendar), "未开启")
        state = CheckinState(enabled: true, planDay: today, planMin: 600)
        XCTAssertEqual(CheckinController.statusText(for: state, now: instant, calendar: calendar),
                       "今日计划 10:00（9:00–21:00 随机）")
        // A plan from another day is never shown as today's plan.
        state = CheckinState(enabled: true, planDay: "2026-12-15", planMin: 600)
        let plan = CheckinSchedule.planMinute(for: today)
        let expected = String(format: "今日计划 %02d:%02d（9:00–21:00 随机）", plan / 60, plan % 60)
        XCTAssertEqual(CheckinController.statusText(for: state, now: instant, calendar: calendar), expected)
    }

    @MainActor
    func testManualSignKeepsTheSavedSwitchOff() async throws {
        let fixture = try await makeService(enabled: false, replies: [(200, notSigned), (200, signed)])
        let controller = CheckinController(service: fixture.service, now: { [instant] in instant },
                                           calendar: calendar)
        await controller.signNow()
        XCTAssertEqual(controller.message, "签到成功")
        XCTAssertFalse(controller.enabled)
        XCTAssertEqual(controller.statusText, "今日已签到")
        let stored = try await fixture.service.state()
        XCTAssertFalse(stored.enabled)

        await controller.signNow()
        XCTAssertEqual(controller.message, "今日已签到")
        let paths = await fixture.transport.seenPaths()
        XCTAssertEqual(paths, ["/community-u/v1/app/uc/sign/info", "/community-u/v1/user/sign/sureNew"])
        let afterSecond = try await fixture.service.state()
        XCTAssertFalse(afterSecond.enabled)
    }

    @MainActor
    func testReconcileSignsOnceAndRepeatedCallsDoNotRestartTheLoop() async throws {
        let fixture = try await makeService(enabled: true, replies: [(200, notSigned), (200, signed)])
        let controller = CheckinController(service: fixture.service, now: { [instant] in instant },
                                           calendar: calendar)
        defer { controller.reconcile(identity: nil, foreground: false) }
        controller.reconcile(identity: owner, foreground: true)
        try await waitFor { controller.statusText == "今日已签到" }
        XCTAssertEqual(controller.message, "签到成功")
        XCTAssertTrue(controller.enabled)
        let afterSign = await fixture.transport.seenPaths()
        XCTAssertEqual(afterSign.count, 2)

        controller.reconcile(identity: owner, foreground: true)
        controller.reconcile(identity: owner, foreground: true)
        try await Task.sleep(for: .milliseconds(80))
        let afterRepeat = await fixture.transport.seenPaths()
        XCTAssertEqual(afterRepeat.count, 2)

        controller.reconcile(identity: nil, foreground: true)
        XCTAssertFalse(controller.enabled)
        XCTAssertEqual(controller.statusText, "未开启")
        XCTAssertNil(controller.message)
    }

    @MainActor
    func testEnablingFromSettingsSavesPreferenceAndSignsWhenDue() async throws {
        let fixture = try await makeService(enabled: false, replies: [(200, notSigned), (200, signed)])
        let controller = CheckinController(service: fixture.service, now: { [instant] in instant },
                                           calendar: calendar)
        await controller.setEnabled(true)
        XCTAssertTrue(controller.enabled)
        XCTAssertEqual(controller.message, "签到成功")
        XCTAssertEqual(controller.statusText, "今日已签到")
        let stored = try await fixture.service.state()
        XCTAssertTrue(stored.enabled)
        XCTAssertEqual(stored.doneDay, CheckinSchedule.day(of: instant, calendar: calendar))

        await controller.setEnabled(false)
        XCTAssertFalse(controller.enabled)
        XCTAssertEqual(controller.message, "已关闭")
    }

    @MainActor
    func testAuthFailureMessageAppearsThroughSignNow() async throws {
        let fixture = try await makeService(enabled: false, replies: [(401, #"{"code":401}"#)])
        let controller = CheckinController(service: fixture.service, now: { [instant] in instant },
                                           calendar: calendar)
        await controller.signNow()
        XCTAssertEqual(controller.message, "签到授权已失效，请重新登录后再试")
        XCTAssertFalse(controller.enabled)
        let paths = await fixture.transport.seenPaths()
        XCTAssertEqual(paths, ["/community-u/v1/app/uc/sign/info"])
        let view = CheckinSettingsView(checkin: controller)
        XCTAssertNotNil(view.body)
    }
}
