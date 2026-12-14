import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private final class AccountTransport: HTTPTransporting, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) async throws -> (Int, String)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Int, String)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = try await handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (Data(body.utf8), response)
    }
}

private actor LoginRecorder {
    private(set) var stamps: [String] = []
    private(set) var bodies: [String] = []
    private(set) var calls = 0

    func record(_ request: URLRequest) {
        calls += 1
        stamps.append(request.value(forHTTPHeaderField: "TimeStamp") ?? "")
        bodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
    }
}

/// Distinct 8-byte salts so a retry is visible as a new `G_A` envelope.
private final class SaltSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt8 = 0

    func next() -> Data {
        lock.withLock {
            value &+= 1
            return Data(repeating: value, count: 8)
        }
    }
}

final class LoginServiceTests: XCTestCase {
    private let password = "pass"
    private let salt = Data([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
    private let fixedNow = Date(timeIntervalSince1970: 1_710_000_000.123)

    private var credentials: AccountCredentials {
        AccountCredentials(
            secret32: String(repeating: "S", count: 32),
            secret36: "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJ",
            aesPassword: password
        )
    }

    private func makeService(
        maxSignAttempts: Int = 8,
        retryDelay: TimeInterval = 0.15,
        layout: StorageLayout? = nil,
        clock: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_710_000_000.123) },
        salt: @escaping @Sendable () -> Data = {
            Data([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { _ in },
        handler: @escaping @Sendable (URLRequest) async throws -> (Int, String)
    ) -> LoginService {
        let client = AccountGatewayClient(
            transport: AccountTransport(handler: handler),
            credentials: credentials,
            deviceId: { "0123456789abcdef" },
            clock: clock,
            salt: salt
        )
        return LoginService(
            client: client, layout: layout, maxSignAttempts: maxSignAttempts,
            retryDelay: retryDelay, sleep: sleep, clock: clock
        )
    }

    func testCodeRequestEncryptsBodyAndSignsIt() async throws {
        let service = makeService { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://gapp-api.gwmapp-h.com/api-guser/v5/user/login-sms/send")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Sign")?.count, 64)
            XCTAssertEqual(request.value(forHTTPHeaderField: "TimeStamp"), "1710000000000")
            XCTAssertEqual(request.value(forHTTPHeaderField: "DeviceId"), "0123456789abcdef")

            let body = try XCTUnwrap(String(data: XCTUnwrap(request.httpBody), encoding: .utf8))
            XCTAssertTrue(GAEnvelope.isEnvelope(body))
            let plain = try GAEnvelope.decrypt(body, password: "pass")
            XCTAssertEqual(plain, #"{"flag":"LOGIN","phone":"13800000000"}"#)
            return (200, #"{"code":0,"message":"ok"}"#)
        }

        try await service.requestCode(phone: "13800000000")
    }

    func testCodeRequestAcceptsSuccessfulFlag() async throws {
        let service = makeService { _ in
            (200, #"{"code":123,"successful":true}"#)
        }
        try await service.requestCode(phone: "13800000000")
    }

    func testLoginDecryptsAccountObject() async throws {
        let accountJSON = #"{"userId":"USER-1","ssoToken":"SSO-TOKEN","ptToken":"PT","gToken":"GT","beanId":"BEAN"}"#
        let envelope = try GAEnvelope.encrypt(accountJSON, password: password, salt: salt)
        let response = #"{"code":0,"message":"ok","data":"\#(envelope)"}"#
        let service = makeService { request in
            let body = try XCTUnwrap(String(data: XCTUnwrap(request.httpBody), encoding: .utf8))
            let plain = try GAEnvelope.decrypt(body, password: "pass")
            if request.url?.path == LoginService.sendCodePath {
                XCTAssertEqual(plain, #"{"flag":"LOGIN","phone":"13800000001"}"#)
                return (200, #"{"code":0}"#)
            }
            XCTAssertEqual(request.url?.path, LoginService.smsLoginPath)
            XCTAssertEqual(plain, #"{"code":"000123","deviceToken":"DEVICE","phone":"13800000001"}"#)
            return (200, response)
        }

        let phone = "13800000001"
        try await service.requestCode(phone: phone)
        let result = try await service.login(
            phone: phone,
            code: "000123",
            deviceToken: "DEVICE"
        )

        XCTAssertEqual(result.ssoId, "USER-1")
        XCTAssertEqual(result.ssoToken, "SSO-TOKEN")
        XCTAssertEqual(result.ptToken, "PT")
        XCTAssertEqual(result.gToken, "GT")
        XCTAssertEqual(result.beanId, "BEAN")
    }

    func testSignGlitchIsRetriedWithFreshTimestampAndSalt() async throws {
        let accountJSON = #"{"userId":"USER-1","ssoToken":"SSO-TOKEN"}"#
        let envelope = try GAEnvelope.encrypt(accountJSON, password: password, salt: salt)
        let recorder = LoginRecorder()
        let clock = TestClock()
        let salts = SaltSequence()
        let service = makeService(
            retryDelay: 1,
            clock: { clock.now },
            salt: { salts.next() },
            sleep: { clock.advance($0) }
        ) { request in
            await recorder.record(request)
            let calls = await recorder.calls
            if calls == 1 {
                return (200, #"{"code":4001,"message":"serverSign mismatch"}"#)
            }
            return (200, #"{"code":0,"data":"\#(envelope)"}"#)
        }

        let result = try await service.login(phone: "13800000000", code: "000123", deviceToken: "DEVICE")
        XCTAssertEqual(result.ssoId, "USER-1")

        let stamps = await recorder.stamps
        let bodies = await recorder.bodies
        XCTAssertEqual(stamps.count, 2)
        XCTAssertNotEqual(stamps[0], stamps[1], "a retry must sign a new second")
        XCTAssertNotEqual(bodies[0], bodies[1], "a retry must encrypt with a new salt")
    }

    func testWholeSecondStampIsStableWithinTheSameSecond() async throws {
        let recorder = LoginRecorder()
        let clock = TestClock()
        let service = makeService(clock: { clock.now }) { request in
            await recorder.record(request)
            return (200, #"{"code":0,"message":"ok"}"#)
        }

        try await service.requestCode(phone: "13800000000")
        clock.advance(0.4)
        try await service.requestCode(phone: "13800000000")

        let stamps = await recorder.stamps
        XCTAssertEqual(stamps.count, 2)
        XCTAssertEqual(stamps[0], "1760000000000")
        XCTAssertEqual(stamps[0], stamps[1])
    }

    func testSignRetriesAreBounded() async throws {
        let recorder = LoginRecorder()
        let service = makeService { request in
            await recorder.record(request)
            return (200, #"{"code":4001,"message":"serverSign mismatch"}"#)
        }
        do {
            _ = try await service.login(phone: "1", code: "2", deviceToken: "3")
            XCTFail("repeated signing refusals must surface")
        } catch let failure as LoginFailure {
            XCTAssertEqual(failure, .signRetriesExhausted(attempts: 8))
        }
        let calls = await recorder.calls
        XCTAssertEqual(calls, 8)
    }

    func testNonSignBusinessCodeIsNotRetried() async throws {
        let recorder = LoginRecorder()
        let service = makeService { request in
            await recorder.record(request)
            return (200, #"{"code":4002,"message":"验证码错误"}"#)
        }
        do {
            _ = try await service.login(phone: "1", code: "2", deviceToken: "3")
            XCTFail("4002 must be a plain rejection")
        } catch let failure as LoginFailure {
            XCTAssertEqual(failure, .rejected(code: "4002", message: "验证码错误"))
        }
        let calls = await recorder.calls
        XCTAssertEqual(calls, 1)
    }

    func testInvalidJSONIsNotRetried() async throws {
        let recorder = LoginRecorder()
        let service = makeService { request in
            await recorder.record(request)
            return (200, "not JSON")
        }
        do {
            _ = try await service.login(phone: "1", code: "2", deviceToken: "3")
            XCTFail("a non-JSON response must not be accepted")
        } catch let failure as LoginFailure {
            XCTAssertEqual(failure, .invalidResponse)
        }
        let calls = await recorder.calls
        XCTAssertEqual(calls, 1)
    }

    func testSignGlitchDiagnosticsStayRedacted() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let layout = StorageLayout(root: root)
        try layout.ensureDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock()
        let service = makeService(
            maxSignAttempts: 2,
            layout: layout,
            clock: { clock.now }
        ) { _ in
            (200, #"{"code":4001,"message":"serverSign 13800000000 000123"}"#)
        }

        do {
            _ = try await service.login(phone: "13800000000", code: "000123", deviceToken: "DEVICE")
            XCTFail("bounded retries must surface")
        } catch let failure as LoginFailure {
            XCTAssertEqual(failure, .signRetriesExhausted(attempts: 2))
        }

        let log = DiagnosticsLog(layout: layout, now: { clock.now })
        let data = try log.export()
        let events = try diagnosticEvents(data)
        let sign = events.filter { $0.kind == "loginSign" }
        XCTAssertEqual(sign.map { $0.outcome }, ["signGlitch", "signExhausted"])
        XCTAssertEqual(sign.map { $0.code }, ["4001", "4001"])
        XCTAssertEqual(sign.map { $0.version }, [1, 2])
        let keys = events.filter { $0.kind == "signKeys" }
        XCTAssertEqual(keys.count, 3)
        XCTAssertEqual(Set(keys.compactMap { $0.source }).count, 3)
        let text = String(decoding: data, as: UTF8.self)
        for field in ["13800000000", "000123", "serverSign"] {
            XCTAssertFalse(text.contains(field), "diagnostics must not echo \(field)")
        }
    }

    func testLoginDistinguishesExplicitRejectionFromMissingResult() async throws {
        let cases: [(String, LoginFailure)] = [
            (#"{"successful":false,"msg":"denied"}"#, .rejected(code: nil, message: "denied")),
            (#"{"status":"5001"}"#, .rejected(code: "5001", message: nil)),
            ("", .invalidResponse),
            ("<html>unavailable</html>", .invalidResponse),
            ("[]", .invalidResponse),
            ("{}", .invalidResponse),
            (#"{"message":"验证码错误"}"#, .invalidResponse),
            (#"{"code":"  ","successful":"false","data":"unexpected"}"#, .invalidResponse)
        ]
        for (body, expected) in cases {
            let service = makeService { _ in (200, body) }
            do {
                _ = try await service.login(phone: "1", code: "2", deviceToken: "3")
                XCTFail("Login must not accept a rejected or malformed response")
            } catch let failure as LoginFailure {
                XCTAssertEqual(failure, expected)
            }
        }
    }

    func testLoginRejectsNonEnvelopeData() async throws {
        let service = makeService { _ in
            (200, #"{"code":0,"data":"not-an-envelope"}"#)
        }
        do {
            _ = try await service.login(phone: "1", code: "2", deviceToken: "3")
            XCTFail("data must be a G_A envelope")
        } catch let failure as LoginFailure {
            XCTAssertEqual(failure, .invalidResponse)
        }
    }

    func testAccountClientSurfacesHTTPFailure() async throws {
        let fixedDate = fixedNow
        let fixedSalt = salt
        let client = AccountGatewayClient(
            transport: AccountTransport { _ in (503, "boom") },
            credentials: credentials,
            deviceId: { "0123456789abcdef" },
            clock: { fixedDate },
            salt: { fixedSalt }
        )
        do {
            _ = try await client.send(
                path: "/x",
                json: Data("{}".utf8),
                context: AccountRequestContext()
            )
            XCTFail("503 must fail")
        } catch let failure as AccountGatewayFailure {
            XCTAssertEqual(failure, .httpStatus(503))
        }
    }

    func testPlainJSONDataIsAccepted() async throws {
        let service = makeService { _ in
            (200, #"{"code":0,"data":{"userId":"USER-1","ssoToken":"SSO-TOKEN"}}"#)
        }
        let result = try await service.login(phone: "1", code: "2", deviceToken: "3")
        XCTAssertEqual(result.ssoId, "USER-1")
    }

    func testLegacyKeyEnvelopeIsDecrypted() async throws {
        let json = #"{"userId":"USER-1","ssoToken":"SSO-TOKEN"}"#
        let envelope = try GAEnvelope.encrypt(
            json, password: GAEnvelope.legacyKey1Password, salt: salt, keyId: 1
        )
        let service = makeService { _ in
            (200, #"{"code":0,"data":"\#(envelope)"}"#)
        }
        let result = try await service.login(phone: "1", code: "2", deviceToken: "3")
        XCTAssertEqual(result.ssoId, "USER-1")
    }

    func testFormatDiagnosticsRecordTheShapeOnly() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let layout = StorageLayout(root: root)
        try layout.ensureDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock()
        let service = makeService(layout: layout, clock: { clock.now }) { _ in
            (200, #"{"code":0,"data":{"unexpected":true}}"#)
        }
        do {
            _ = try await service.login(phone: "13800000000", code: "000123", deviceToken: "DEVICE")
            XCTFail("a response without userId must fail")
        } catch let failure as LoginFailure {
            XCTAssertEqual(failure, .invalidCredential("userId"))
        }
        let log = DiagnosticsLog(layout: layout, now: { clock.now })
        let data = try log.export()
        let formats = try diagnosticEvents(data).filter { $0.kind == "loginFormat" }
        XCTAssertEqual(formats.map { $0.outcome }, ["missingUserId"])
        XCTAssertEqual(formats.map { $0.code }, ["0"])
        XCTAssertNil(formats.first?.version)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("unexpected"))
    }
}
