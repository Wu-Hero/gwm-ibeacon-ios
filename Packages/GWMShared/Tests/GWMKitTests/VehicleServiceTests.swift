import Foundation
import GWMCore
import XCTest
@testable import GWMKit

extension ServiceTestCase {
    func makeService(
        _ mock: MockTransport, clock: @escaping @Sendable () -> Date = { Fixture.now },
        security: @escaping VehicleService.SecurityCredential = { _ in nil }
    ) throws -> VehicleService {
        try VehicleService(
            layout: layout, transport: mock, account: Fixture.account, signing: Fixture.signing,
            deviceId: "test-device-id", securityCredential: security, clock: clock
        )
    }
}

private enum LoginScript {
    static let single = #"{"code":0,"data":{"acquireVehiclesList":[{"vin":"ABC12345678901234 "}]}}"#
    static let multiple = #"{"code":0,"data":{"acquireVehiclesList":[{"vin":"ABC12345678901234"},{"vin":"XYZ12345678901234"}]}}"#
    static let none = #"{"code":0,"data":{"acquireVehiclesList":[]}}"#
    static let grant = #"{"code":0,"data":{"accessToken":"AT","ssoToken":"rotated"}}"#
    static let status = #"{"code":0,"data":{"acquisitionTime":1760000000000,"mainDrveDoorLockSts":0}}"#

    static func account() throws -> String {
        let data = #"{"userId":"user","ssoToken":"SSO","gToken":"GT","beanId":"bean"}"#
        let encrypted = try GAEnvelope.encrypt(data, password: Fixture.account.aesPassword, salt: Data(repeating: 1, count: 8))
        return #"{"code":0,"data":"\#(encrypted)"}"#
    }
}

final class VehicleServiceTests: ServiceTestCase {
    func testBlankInstallThroughReadAndRestoreWithIndependentService() async throws {
        let mock = MockTransport { request in
            switch request.url?.lastPathComponent {
            case "send": return (200, #"{"code":0}"#)
            case "sms-login": return (200, try LoginScript.account())
            case "loginSSOAccount":
                XCTAssertNil(request.value(forHTTPHeaderField: "accessToken"))
                return (200, LoginScript.grant)
            case "query-vehicle-list":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "AT")
                return (200, LoginScript.single)
            case "getLastStatus":
                XCTAssertEqual(request.value(forHTTPHeaderField: "vin"), Fixture.vin)
                XCTAssertNil(request.value(forHTTPHeaderField: "securityToken"))
                return (200, LoginScript.status)
            default: XCTFail("unexpected endpoint"); return (500, "")
            }
        }
        let service = try makeService(mock)
        try await service.requestCode(phone: "13800000000")
        let choices = try await service.login(phone: "13800000000", code: "123456", deviceToken: "test")
        let identity = try XCTUnwrap(choices.selected)
        XCTAssertEqual(identity.vin, Fixture.vin)
        XCTAssertEqual(try store.load()?.ssoToken, "rotated")
        let projection = try await service.refresh()
        XCTAssertEqual(projection.locked, true)
        let second = try makeService(mock)
        let state = try await second.restore()
        XCTAssertEqual(state, .ready(identity))
        let reopened = try await second.projection()
        XCTAssertEqual(reopened?.locked, true)
        let calls = await mock.count()
        XCTAssertEqual(calls, 5)
    }

    func testFailedSMSLoginStopsBeforeExchangeWithoutRetryOrSession() async throws {
        let cases: [(String, LoginFailure)] = [
            (#"{"code":4002,"message":"验证码错误"}"#, .rejected(code: "4002", message: "验证码错误")),
            (#"{"successful":false}"#, .rejected(code: nil, message: nil)),
            ("not JSON", .invalidResponse)
        ]
        for (reply, expected) in cases {
            let mock = MockTransport { request in
                XCTAssertEqual(request.url?.path, LoginService.smsLoginPath)
                return (200, reply)
            }
            let service = try makeService(mock)
            do {
                _ = try await service.login(phone: "13800000000", code: "000001", deviceToken: "fixture")
                XCTFail("Unexpected login success")
            } catch let failure as LoginFailure {
                XCTAssertEqual(failure, expected)
            }
            let calls = await mock.count()
            XCTAssertEqual(calls, 1)
            XCTAssertNil(try store.load())
            let state = try await service.restore()
            XCTAssertEqual(state, .signedOut)
        }
    }

    func testSignGlitchLoginStopsAfterBoundedRetriesBeforeExchange() async throws {
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.path, LoginService.smsLoginPath)
            return (200, #"{"code":4001,"message":"serverSign invalid"}"#)
        }
        let service = try makeService(mock)
        do {
            _ = try await service.login(phone: "13800000000", code: "000001", deviceToken: "fixture")
            XCTFail("Unexpected login success")
        } catch let failure as LoginFailure {
            XCTAssertEqual(failure, .signRetriesExhausted(attempts: 8))
        }
        let calls = await mock.count()
        XCTAssertEqual(calls, 8)
        XCTAssertNil(try store.load())
        let state = try await service.restore()
        XCTAssertEqual(state, .signedOut)
    }

    func testExchangeFailureDoesNotCreateActiveSession() async throws {
        let mock = MockTransport { request in
            if request.url?.lastPathComponent == "sms-login" { return (200, try LoginScript.account()) }
            return (200, #"{"code":0,"data":{}}"#)
        }
        do {
            _ = try await makeService(mock).login(phone: "1", code: "2", deviceToken: "test")
            XCTFail("invalid grant")
        } catch GatewayFailure.invalidEnvelope { }
        XCTAssertNil(try store.load())
        let calls = await mock.count()
        XCTAssertEqual(calls, 2)
    }

    func testFirstLoginCannotUndoLogoutDuringExchange() async throws {
        let logout = SessionIdentityService(store: store)
        let mock = MockTransport { request in
            if request.url?.lastPathComponent == "sms-login" { return (200, try LoginScript.account()) }
            try await logout.signOut()
            return (200, LoginScript.grant)
        }
        do {
            _ = try await makeService(mock).login(phone: "1", code: "2", deviceToken: "test")
            XCTFail("late grant")
        } catch SessionIdentityFailure.stale { }
        XCTAssertEqual(try store.load()?.status, .signedOut)
        let calls = await mock.count("sendCmd")
        XCTAssertEqual(calls, 0)
    }

    func testListFailureCanRetryWithoutReusingOldVehicle() async throws {
        try store.seed(Fixture.session(vin: Fixture.otherVIN))
        let mock = MockTransport { request in
            switch request.url?.lastPathComponent {
            case "sms-login": return (200, try LoginScript.account())
            case "loginSSOAccount": return (200, LoginScript.grant)
            default: return (503, "")
            }
        }
        let service = try makeService(mock)
        do {
            _ = try await service.login(phone: "1", code: "2", deviceToken: "test")
            XCTFail("list unavailable")
        } catch VehicleListFailure.account { }
        let state = try await service.restore()
        XCTAssertEqual(state, .needsVehicle)
        XCTAssertNil(try store.load()?.vin)
        let old = try XCTUnwrap(Fixture.session().vehicleIdentity)
        XCTAssertThrowsError(try service.operation(.lock, for: old, source: .app))
        let retry = try makeService(MockTransport { _ in (200, LoginScript.single) })
        let choices = try await retry.loadVehicles()
        XCTAssertEqual(choices.selected?.vin, Fixture.vin)
        let calls = await mock.count("sendCmd")
        XCTAssertEqual(calls, 0)
    }

    func testEmptyInvalidAndMultipleVehiclesRequireExplicitSelection() async throws {
        try store.seed(Fixture.session())
        let empty = try makeService(MockTransport { _ in (200, LoginScript.none) })
        let noVehicles = try await empty.loadVehicles()
        XCTAssertTrue(noVehicles.vehicles.isEmpty)
        XCTAssertNil(noVehicles.selected)
        let invalid = try makeService(MockTransport { _ in
            (200, #"{"code":0,"data":{"acquireVehiclesList":[{"vin":"short"}]}}"#)
        })
        do { _ = try await invalid.loadVehicles(); XCTFail("malformed list") }
        catch VehicleListFailure.invalidResponse { }
        let service = try makeService(MockTransport { _ in (200, LoginScript.multiple) })
        let choices = try await service.loadVehicles()
        XCTAssertNil(choices.selected)
        do { _ = try await service.select(vin: "BAD", from: choices); XCTFail("invalid VIN") }
        catch VehicleServiceFailure.vehicleUnavailable { }
        let chosen = try await service.select(vin: Fixture.otherVIN, from: choices)
        XCTAssertEqual(chosen.vin, Fixture.otherVIN)
        do { _ = try await service.select(vin: Fixture.vin, from: choices); XCTFail("stale picker") }
        catch SessionIdentityFailure.stale { }
        XCTAssertEqual(try store.load()?.vin, Fixture.otherVIN)
    }

    func testOnlyOneDistinctDefaultAutoSelectsAndMissingCredentialSendsNothing() async throws {
        try store.seed(Fixture.session(vin: nil))
        let mock = MockTransport { _ in
            (200, #"{"code":0,"data":{"acquireVehiclesList":[{"vin":"ABC12345678901234"},{"vin":"XYZ12345678901234","defaultVehicle":true},{"vin":"XYZ12345678901234 "}]}}"#)
        }
        let service = try makeService(mock)
        let choices = try await service.loadVehicles()
        XCTAssertEqual(choices.vehicles.count, 2)
        let identity = try XCTUnwrap(choices.selected)
        XCTAssertEqual(identity.vin, Fixture.otherVIN)
        let action = try service.operation(.lock, for: identity, source: .widget)
        do { _ = try await service.execute(action); XCTFail("no credential") }
        catch VehicleServiceFailure.missingConfiguration { }
        let count = await mock.count()
        XCTAssertEqual(count, 1)
    }

    func testNoConfigurationOrNoLoginSendsNoRequest() async throws {
        let mock = MockTransport { _ in XCTFail("unexpected request"); return (500, "") }
        XCTAssertThrowsError(try VehicleService(
            layout: layout, transport: mock, account: Fixture.account, signing: Fixture.signing, deviceId: ""
        ))
        let service = try makeService(mock)
        let state = try await service.restore()
        XCTAssertEqual(state, .signedOut)
        let stale = try XCTUnwrap(Fixture.session().vehicleIdentity)
        XCTAssertThrowsError(try service.operation(.lock, for: stale, source: .app))
        let count = await mock.count()
        XCTAssertEqual(count, 0)
    }

    func testFirstCommandAcquiresCredentialForSelectedCarOnly() async throws {
        let mock = MockTransport { request in
            switch request.url?.lastPathComponent {
            case "sms-login": return (200, try LoginScript.account())
            case "loginSSOAccount": return (200, LoginScript.grant)
            case "query-vehicle-list": return (200, LoginScript.single)
            case "getLastStatus": return (200, LoginScript.status)
            case "generate-token":
                XCTAssertEqual(request.value(forHTTPHeaderField: "vin"), Fixture.vin)
                return (200, #"{"code":0,"data":"synthetic-control"}"#)
            case "sendCmd":
                XCTAssertEqual(request.value(forHTTPHeaderField: "securityToken"), "synthetic-control")
                return (200, #"{"code":0}"#)
            default: XCTFail("unexpected request"); return (500, "")
            }
        }
        let service = try makeService(mock, security: { owner in
            owner.vin == Fixture.vin ? "synthetic-credential" : nil
        })
        let list = try await service.login(phone: "1", code: "2", deviceToken: "test")
        let identity = try XCTUnwrap(list.selected)
        _ = try await service.refresh()
        let before = await mock.count("generate-token")
        XCTAssertEqual(before, 0)
        let action = try service.operation(.unlock, for: identity, source: .widget)
        let result = try await service.execute(action)
        XCTAssertEqual(result.status, .accepted)
        let duplicate = try await makeService(mock).execute(action)
        XCTAssertEqual(duplicate.status, .busy)
        try await service.signOut()
        do { _ = try await service.execute(action); XCTFail("logged-out action") }
        catch SessionIdentityFailure.notSignedIn { }
        let grants = await mock.count("generate-token")
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(grants, 1)
        XCTAssertEqual(sends, 1)
        XCTAssertNil(try ProjectionStore(layout: layout).load())
    }

    func testCancelledLoginDoesNotCommitEvenWhenExchangeReturnsSuccess() async throws {
        let entered = TestLatch()
        let release = TestLatch()
        let mock = MockTransport { request in
            if request.url?.lastPathComponent == "sms-login" { return (200, try LoginScript.account()) }
            await entered.signal()
            await release.wait()
            return (200, LoginScript.grant)
        }
        let service = try makeService(mock)
        let task = Task { try await service.login(phone: "1", code: "2", deviceToken: "test") }
        await entered.wait()
        task.cancel()
        await release.signal()
        do { _ = try await task.value; XCTFail("cancelled login") }
        catch is CancellationError { }
        XCTAssertNil(try store.load())
        let requests = await mock.count()
        XCTAssertEqual(requests, 2)
    }

    func testStandaloneLoginReadLogoutAndDifferentAccountDoNotShareVehicle() async throws {
        let db = AtomicJSONStore(layout: StorageLayout(root: layout.directory("single"), isStandalone: true))
        let config = try RuntimeConfiguration([
            "GWMGroupID": "group.test", "GWMBusinessKey": Fixture.signing.appKey,
            "GWMBusinessSecret": Fixture.signing.authSecret, "GWMDeviceToken": "synthetic",
            "GWMAccountSecret32": Fixture.account.secret32, "GWMAccountSecret36": Fixture.account.secret36,
            "GWMAccountPassword": Fixture.account.aesPassword
        ])
        let first = MockTransport { request in
            switch request.url?.lastPathComponent {
            case "send": return (200, #"{"code":0}"#)
            case "sms-login": return (200, try LoginScript.account())
            case "loginSSOAccount": return (200, LoginScript.grant)
            case "query-vehicle-list": return (200, LoginScript.single)
            case "getLastStatus": return (200, LoginScript.status)
            default: XCTFail("Unexpected first account request"); throw CancellationError()
            }
        }
        let one = try await AppBootstrap.application(config: config, db: db, transport: first)
        let runtime = try XCTUnwrap(one.runtime)
        XCTAssertTrue(one.isStandalone)
        XCTAssertFalse(runtime.canControl)
        try await runtime.service.requestCode(phone: "13800000000")
        let list = try await runtime.login(phone: "13800000000", code: "123456")
        let owner = try XCTUnwrap(list.selected)
        XCTAssertEqual(owner.vin, Fixture.vin)
        _ = try await runtime.service.refresh()
        let cached = try await one.observations.current()
        XCTAssertEqual(cached.session, .ready(owner))
        XCTAssertEqual(cached.snapshot?.locked, true)
        let originalID = try XCTUnwrap(db.session()?.deviceId)
        try await one.signOut()
        XCTAssertEqual(try db.session()?.status, .signedOut)
        let second = MockTransport { request in
            switch request.url?.lastPathComponent {
            case "sms-login":
                let clear = #"{"userId":"other","ssoToken":"other-ticket"}"#
                let body = try GAEnvelope.encrypt(clear, password: Fixture.account.aesPassword, salt: Data(repeating: 3, count: 8))
                return (200, #"{"code":0,"data":"\#(body)"}"#)
            case "loginSSOAccount": return (200, LoginScript.grant)
            case "query-vehicle-list": return (200, LoginScript.none)
            default: XCTFail("Unexpected second account request"); throw CancellationError()
            }
        }
        let two = try await AppBootstrap.application(config: config, db: db, transport: second)
        let other = try XCTUnwrap(two.runtime)
        let empty = try await other.login(phone: "13800000001", code: "654321")
        XCTAssertNil(empty.selected)
        XCTAssertTrue(empty.vehicles.isEmpty)
        let screen = try await two.observations.current()
        XCTAssertEqual(screen.session, .needsVehicle)
        XCTAssertNil(screen.snapshot)
        XCTAssertNil(screen.projection)
        XCTAssertEqual(try db.session()?.deviceId, originalID)
        XCTAssertNotEqual(try db.session()?.identityEpoch, owner.identityEpoch)
        XCTAssertEqual(try db.session()?.ssoId, "other")
        let firstCalls = await first.count()
        let secondCalls = await second.count()
        XCTAssertEqual(firstCalls, 5)
        XCTAssertEqual(secondCalls, 3)
    }
}
