import Foundation
import GWMCore
@testable import GWMKit
import XCTest
@testable import GwmIbeacon

final class AppEntryTests: XCTestCase {
    func testHistoryOriginLabels() {
        XCTAssertEqual(OperationOriginLabel.text(.app), "主 App")
        XCTAssertEqual(OperationOriginLabel.text(.widget), "小组件")
        XCTAssertEqual(OperationOriginLabel.text(nil), "来源未知")
    }

    func testAppDoesNotDeclarePhoneLocationAccess() {
        let info = Bundle.main.infoDictionary
        XCTAssertNotNil(info?["GWMGroupID"])
        XCTAssertNil(info?["NSLocationWhenInUseUsageDescription"])
        XCTAssertNil(info?["NSLocationAlwaysAndWhenInUseUsageDescription"])
        XCTAssertFalse((info?["UIBackgroundModes"] as? [String] ?? []).contains("location"))
    }

    func testLoginValidationAndCooldown() {
        let phone = "1" + String(repeating: "0", count: 10)
        XCTAssertNil(LoginField.invalid(phone: phone, code: "000001"))
        XCTAssertEqual(LoginField.invalid(phone: "123"), .phone)
        XCTAssertEqual(LoginField.invalid(phone: phone, code: "１２３４５６"), .code)
        XCTAssertEqual(LoginField.invalid(phone: phone, code: "12345a"), .code)

        let start = Date(timeIntervalSince1970: 100)
        var cooldown = CodeCooldown()
        cooldown.start(at: start)
        XCTAssertEqual(cooldown.secondsLeft(at: start), 60)
        XCTAssertEqual(cooldown.secondsLeft(at: start.addingTimeInterval(59.5)), 1)
        XCTAssertEqual(cooldown.secondsLeft(at: start.addingTimeInterval(60)), 0)
    }

    func testLoginDiagnosticsDoNotEchoServerFieldsOrBlameUnconfirmedCodeErrors() {
        let privateText = "13800000000 000123 fixture-token"
        let cases: [(LoginFailure, String)] = [
            (.rejected(code: "4001", message: privateText), "L-SIGN"),
            (.signRetriesExhausted(attempts: 8), "L-SIGN"),
            (.rejected(code: "4001", message: "验证码错误"), "L-SIGN"),
            (.rejected(code: nil, message: "serverSign invalid " + privateText), "L-SIGN"),
            (.rejected(code: "13800000000", message: "验证码服务繁忙 " + privateText), "L-REJECT"),
            (.rejected(code: "000123", message: "验证码错误次数过多"), "L-REJECT"),
            (.rejected(code: nil, message: nil), "L-REJECT"),
            (.invalidResponse, "L-FORMAT"),
            (.invalidCredential(privateText), "L-FORMAT"),
            (.account(.invalidEnvelope), "L-FORMAT"),
            (.account(.crypto(.invalidBase64)), "L-FORMAT"),
            (.account(.transport(.transport(privateText))), "L-NET"),
            (.account(.httpStatus(503)), "L-HTTP")
        ]
        for (failure, diagnostic) in cases {
            let text = AccountMessage.failure(failure, during: .loggingIn)
            XCTAssertTrue(text.contains(diagnostic))
            for field in ["验证码", "13800000000", "000123", "fixture-token", "serverSign"] {
                XCTAssertFalse(text.contains(field))
            }
        }
        let grant = GatewayFailure.business(code: "4001", message: privateText)
        let grantText = AccountMessage.failure(grant, during: .loggingIn)
        XCTAssertTrue(grantText.contains("L-GRANT"))
        XCTAssertFalse(grantText.contains(privateText))
        XCTAssertFalse(grantText.contains("验证码"))
        let unknown = AccountMessage.failure(CocoaError(.fileReadUnknown), during: .loggingIn)
        XCTAssertFalse(unknown.contains("验证码"))
        XCTAssertTrue(unknown.contains("L-OTHER"))
    }

    func testExplicitCodeErrorsHaveDistinctActionsOnlyDuringLogin() {
        let wrong = LoginFailure.rejected(code: nil, message: "短信验证码错误")
        let expired = LoginFailure.rejected(code: nil, message: "验证码已过期，请重新获取。")
        let check = AccountMessage.failure(wrong, during: .loggingIn)
        let replace = AccountMessage.failure(expired, during: .loggingIn)
        XCTAssertTrue(check.contains("L-CODE") && check.contains("核对"))
        XCTAssertTrue(replace.contains("L-EXPIRED") && replace.contains("重新获取"))
        let request = AccountMessage.failure(expired, during: .requestingCode)
        XCTAssertTrue(request.contains("短信请求"))
        XCTAssertFalse(request.contains("L-EXPIRED"))
    }

    @MainActor
    func testLoginRejectionPreservesCooldownUntilManualRetrySucceeds() async {
        let stub = EntryStub()
        stub.local = VehicleScreen(session: .signedOut)
        var attempts = 0
        let model = stub.launch { phone, code in
            attempts += 1
            XCTAssertEqual(phone, "13800000000")
            XCTAssertEqual(code, attempts == 1 ? "000001" : "000002")
            if attempts == 1 {
                throw LoginFailure.rejected(code: "4001", message: "13800000000 000001 fixture-token")
            }
            stub.local = VehicleScreen(session: .needsVehicle)
            return VehicleChoices(vehicles: [], selected: nil, epoch: "retry")
        }
        defer { model.setForeground(false) }
        await waitForEntry { model.available }
        model.requestCode(phone: "13800000000")
        await waitForEntry { model.available }
        model.login(phone: "13800000000", code: "000001")
        model.login(phone: "13800000000", code: "000001")
        await waitForEntry { model.available }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(model.session, .signedOut)
        XCTAssertNil(model.choices)
        XCTAssertTrue(model.accountError?.contains("L-SIGN") == true)
        XCTAssertGreaterThan(model.cooldown.secondsLeft(at: Date()), 0)
        model.requestCode(phone: "13800000000")
        XCTAssertNil(model.activity)
        XCTAssertEqual(stub.sms, 1)
        model.login(phone: "13800000000", code: "000002")
        await waitForEntry { model.available }
        XCTAssertEqual(attempts, 2)
        XCTAssertNil(model.accountError)
        XCTAssertEqual(model.session, .needsVehicle)
        XCTAssertEqual(stub.sms, 1)
        XCTAssertEqual(stub.commands, 0)
    }

    func testOnlyVehicleURLNavigates() throws {
        let valid = try XCTUnwrap(URL(string: "gwmibeacon://vehicle"))
        XCTAssertEqual(AppTab(url: valid), .vehicle)
        for raw in ["gwmibeacon://unlock", "gwmibeacon://vehicle/lock",
                    "gwmibeacon://vehicle?cmd=find", "gwmibeacon://user@vehicle",
                    "gwmibeacon://vehicle#find", "https://vehicle"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(AppTab(url: url))
        }
    }

    func testUnknownStateAndExplicitDirections() {
        let owner = ProjectionIdentity(vin: nil, ssoId: nil)
        var value = WidgetProjection(version: 1, generatedAtMs: 1, identity: owner)
        XCTAssertNil(ControlRequest.trunk(value))
        XCTAssertNil(ControlRequest.sentinel(value))
        XCTAssertEqual(VehicleText.decimal(nil), "—")
        XCTAssertEqual(VehicleText.time(nil), "—")
        value.trunkOpen = true
        value.sentinelOn = false
        XCTAssertEqual(ControlRequest.trunk(value), .closeTrunk)
        XCTAssertEqual(ControlRequest.sentinel(value), .enableSentinel)
        value.trunkOpen = false
        value.sentinelOn = true
        XCTAssertEqual(ControlRequest.trunk(value), .openTrunk)
        XCTAssertEqual(ControlRequest.sentinel(value), .disableSentinel)
    }

    @MainActor
    func testRestorePollingAndOldCallbacks() async throws {
        let stub = EntryStub()
        let model = stub.launch()
        model.setForeground(true)
        await waitForEntry { stub.handlers.count == 1 }
        XCTAssertEqual(stub.reads, 1)
        XCTAssertEqual(model.screen, stub.local)
        let old = try XCTUnwrap(stub.handlers.first)
        model.selectTab(.control)
        XCTAssertEqual(stub.handlers.count, 1)
        old(.updated(stub.screen(revision: 5)))
        old(.updated(stub.screen(revision: 2)))
        XCTAssertEqual(model.screen?.revision, 5)
        model.selectTab(.settings)
        await waitForEntry { stub.stops == 1 }
        old(.failed("旧错误"))
        XCTAssertNil(model.refreshError)
        stub.local = stub.screen(revision: 7)
        stub.notify?.yield(())
        await waitForEntry { model.screen?.revision == 7 }
        model.setForeground(false)
        stub.owner.identityEpoch = "second"
        stub.local = stub.screen()
        model.setForeground(true)
        await waitForEntry { model.available }
        old(.failed("旧身份"))
        XCTAssertNil(model.refreshError)
        XCTAssertEqual(model.identity, stub.owner)
        XCTAssertEqual(stub.commands, 0)
        model.setForeground(false)
    }

    @MainActor
    func testWidgetQueryClearsAppFailureWhileSettingsHasNoPoller() async throws {
        let stub = EntryStub()
        let model = stub.launch()
        defer { model.setForeground(false) }
        await waitForEntry { !stub.handlers.isEmpty }
        let now: Int64 = 1_760_000_000_000
        var old = WidgetProjection(version: 2, sampleAtMs: now - 3_600_000, generatedAtMs: now,
                                   identity: stub.owner, locked: true, stale: true)
        old.refreshFailed = true
        stub.local = VehicleScreen(session: .ready(stub.owner), projection: old, revision: 2)
        stub.handlers.first?(.failed("模拟查询失败"))
        await waitForEntry { model.screen?.revision == 2 }
        XCTAssertNotNil(model.refreshError)
        model.selectTab(.settings)
        old.refreshFailed = nil
        old.lastFetchAtMs = now + 1_000
        stub.local = VehicleScreen(session: .ready(stub.owner), projection: old, revision: 3)
        stub.notify?.yield(())
        await waitForEntry { model.screen?.revision == 3 }
        XCTAssertNil(model.refreshError)
        XCTAssertEqual(model.screen?.projection?.sampleAtMs, now - 3_600_000)
        XCTAssertEqual(stub.commands, 0)
    }

    @MainActor
    func testSignOutRequiresCommit() async {
        let stub = EntryStub()
        let model = stub.launch()
        await waitForEntry { model.available }
        model.selectTab(.settings)
        stub.failSignOut = true
        model.signOut()
        await waitForEntry { model.available }
        XCTAssertEqual(model.screen, stub.local)
        XCTAssertNotNil(model.accountError)
        stub.failSignOut = false
        model.signOut()
        await waitForEntry { model.available }
        XCTAssertEqual(model.session, .signedOut)
        XCTAssertNil(model.screen)
        XCTAssertEqual(model.tab, .vehicle)
        model.setForeground(false)
        XCTAssertEqual(stub.reloads, 1)
    }

    @MainActor
    func testUnconfiguredColdStartShowsLoginAndSendsNothing() async {
        let stub = EntryStub()
        stub.local = VehicleScreen(session: .signedOut)
        let model = stub.launch(configured: false, standalone: true)
        await waitForEntry { model.available }
        XCTAssertNil(model.startupFailure)
        XCTAssertTrue(model.prepared)
        XCTAssertEqual(model.session, .signedOut)
        XCTAssertTrue(model.isStandalone)
        XCTAssertFalse(model.canRequestCode)
        XCTAssertFalse(model.canLogin)
        model.requestCode(phone: "13800000000")
        XCTAssertEqual(model.accountError, model.loginIssue)
        XCTAssertEqual(stub.sms, 0)
        XCTAssertEqual(stub.commands, 0)
        XCTAssertTrue(stub.handlers.isEmpty)
        model.setForeground(false)
    }

    @MainActor
    func testSMSOnlyConfigurationKeepsLoginDisabledAndRespectsCooldown() async {
        let stub = EntryStub()
        stub.local = VehicleScreen(session: .signedOut)
        let model = stub.launch(configured: false, smsOnly: true)
        defer { model.setForeground(false) }
        await waitForEntry { model.available }
        XCTAssertTrue(model.canRequestCode)
        XCTAssertFalse(model.canLogin)
        XCTAssertNotNil(model.loginIssue)
        model.requestCode(phone: "123")
        XCTAssertEqual(stub.sms, 0)
        model.requestCode(phone: "13800000000")
        await waitForEntry { model.available }
        model.requestCode(phone: "13800000000")
        XCTAssertEqual(stub.sms, 1)
        model.login(phone: "13800000000", code: "000001")
        XCTAssertNil(model.activity)
        XCTAssertEqual(model.accountError, model.loginIssue)
        XCTAssertEqual(model.session, .signedOut)
        XCTAssertEqual(stub.commands, 0)
    }

    @MainActor
    func testRepeatedSMSAndReturningFromBackgroundRespectCooldown() async {
        let stub = EntryStub()
        stub.local = VehicleScreen(session: .signedOut)
        let model = stub.launch()
        await waitForEntry { model.available }
        for _ in 0..<2 { model.requestCode(phone: "13800000000") }
        await waitForEntry { model.available }
        XCTAssertEqual(stub.sms, 1)
        model.setForeground(false)
        model.setForeground(true)
        await waitForEntry { model.available }
        model.requestCode(phone: "13800000000")
        XCTAssertNil(model.activity)
        XCTAssertEqual(stub.sms, 1)
        model.setForeground(false)
    }
}

@MainActor
func waitForEntry(_ predicate: @MainActor () -> Bool) async {
    for _ in 0..<1000 {
        if predicate() { return }
        await Task.yield()
    }
    XCTFail("Expected app transition did not complete")
}

@MainActor
final class EntryStub {
    var owner = ProjectionIdentity(
        vin: String(repeating: "A", count: 17),
        ssoId: "test", identityEpoch: "first"
    )
    lazy var local = screen()
    var reads = 0
    var stops = 0
    var commands = 0
    var performed: [VehicleCommand] = []
    var commandResult: @MainActor (VehicleCommand) -> CommandOutcome = { _ in .init(status: .rejected) }
    var manualReads = 0
    var photoDownloads = 0
    var geocode: @MainActor (VehiclePlace) async throws -> String? = { _ in throw CancellationError() }
    var savePlace: @MainActor (String, VehiclePlace) -> Void = { _, _ in XCTFail("Unexpected address") }
    var reloads = 0
    var sms = 0
    var failSignOut = false
    var handlers: [AppServices.PollHandler] = []
    var notify: AsyncStream<Void>.Continuation?
    var parkingQuery: @MainActor (ProjectionIdentity) async throws -> ParkingInfo = { _ in throw CancellationError() }
    var clock: @MainActor () -> Date = { Date() }

    func screen(revision: Int = 1) -> VehicleScreen {
        VehicleScreen(
            session: .ready(owner), phone: nil, summary: nil,
            snapshot: nil, projection: nil, recent: [],
            revision: revision, diagnosticCount: 0
        )
    }

    func launch(
        configured: Bool = true, standalone: Bool = false, smsOnly: Bool = false,
        login: @escaping @MainActor (String, String) async throws -> VehicleChoices = { _, _ in
            throw LoginFailure.invalidResponse
        }
    ) -> AppModel {
        let issue = smsOnly ? "缺少设备令牌，无法完成登录。" : "此安装包缺少短信服务参数，暂时无法获取验证码。"
        let services = AppServices(
            canRequestCode: configured || smsOnly, canLogin: configured, canControl: configured,
            current: {
                self.reads += 1
                return self.local
            },
            requestCode: { _ in self.sms += 1 },
            login: login,
            loadVehicles: { throw VehicleListFailure.invalidResponse },
            select: { _, _ in throw SessionIdentityFailure.stale },
            signOut: {
                if self.failSignOut { throw CocoaError(.fileWriteNoPermission) }
            },
            perform: { command, _, _ in
                self.commands += 1
                self.performed.append(command)
                return self.commandResult(command)
            },
            changes: {
                let pair = AsyncStream<Void>.makeStream()
                self.notify = pair.continuation
                return pair.stream
            },
            startPolling: { _, receive in self.handlers.append(receive) },
            stopPolling: { self.stops += 1 },
            manualRefresh: { self.manualReads += 1 },
            resolveAddress: { place, cached in
                let address: String?
                if let cached { address = cached } else { address = try await self.geocode(place) }
                guard let text = address?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
                try Task.checkCancellation()
                self.savePlace(text, place)
                return text
            },
            parkingInfo: { try await self.parkingQuery($0) },
            parkingImage: { _ in self.photoDownloads += 1; throw URLError(.cannotDecodeContentData) },
            loginIssue: configured ? nil : issue, isStandalone: standalone, canQuery: configured
        )
        let model = AppModel(
            bootstrap: { services },
            widgets: WidgetUpdates { self.reloads += 1 }, now: { self.clock() }
        )
        model.setForeground(true)
        return model
    }
}
