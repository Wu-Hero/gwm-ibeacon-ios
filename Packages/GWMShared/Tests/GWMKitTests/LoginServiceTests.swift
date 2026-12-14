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
        handler: @escaping @Sendable (URLRequest) async throws -> (Int, String)
    ) -> LoginService {
        let fixedDate = fixedNow
        let fixedSalt = salt
        let client = AccountGatewayClient(
            transport: AccountTransport(handler: handler),
            credentials: credentials,
            deviceId: { "0123456789abcdef" },
            clock: { fixedDate },
            salt: { fixedSalt }
        )
        return LoginService(client: client)
    }

    func testCodeRequestEncryptsBodyAndSignsIt() async throws {
        let service = makeService { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://gapp-api.gwmapp-h.com/api-guser/v5/user/login-sms/send")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Sign")?.count, 64)
            XCTAssertEqual(request.value(forHTTPHeaderField: "TimeStamp"), "1710000000123")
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

    func testLoginRejectsBusinessCode() async throws {
        let service = makeService { _ in
            (200, #"{"code":4001,"message":"serverSign invalid"}"#)
        }
        do {
            _ = try await service.login(phone: "1", code: "2", deviceToken: "3")
            XCTFail("4001 must be surfaced")
        } catch let failure as LoginFailure {
            XCTAssertEqual(failure, .rejected(code: "4001", message: "serverSign invalid"))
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
}
