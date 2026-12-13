import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private final class RecordingTransport: HTTPTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let payload: Data
    private let status: Int

    init(payload: String, status: Int = 200) {
        self.payload = Data(payload.utf8)
        self.status = status
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock()
        recorded.append(request)
        lock.unlock()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (payload, response)
    }
}

/// Signatures are pinned against Python `hashlib` output for a fixed clock and
/// nonce seed, so the wire format cannot drift silently.
final class GatewayClientTests: XCTestCase {
    private func makeClient(_ transport: RecordingTransport) -> GatewayClient {
        GatewayClient(
            transport: transport,
            credentials: SigningCredentials(appKey: "APPKEY", authSecret: "SECRET"),
            baseURL: { $0.defaultBaseURL },
            clock: { Date(timeIntervalSince1970: 1_710_000_000.123) },
            nonceSeed: { "123456789012345" },
            defaultTimeout: 8
        )
    }

    func testStatusRequestIsSignedWithRawQueryAndNoCache() throws {
        let transport = RecordingTransport(payload: #"{"code":"000000","data":{}}"#)
        let client = makeClient(transport)
        let endpoint = GatewayRequest(
            host: .vehicleTSP,
            method: "GET",
            path: "/mabdm/app-bff-vehicle/app-api/api/v2.0/vehicle/getLastStatus",
            rawQuery: "vin=ABC1234567890123",
            gateway: .vehicle
        )
        let request = try client.makeURLRequest(
            endpoint,
            session: SessionHeaders(accessToken: "AT", vin: "ABC1234567890123"),
            timeout: 8
        )

        XCTAssertEqual(
            request.url?.absoluteString,
            "https://apgdm.gwmcloudcn.com/mabdm/app-bff-vehicle/app-api/api/v2.0/vehicle/getLastStatus?vin=ABC1234567890123"
        )
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.timeoutInterval, 8)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "gwm-auth-sign"),
            "c1472a0ee8b84ddb3e603e1cc82d9e3236457045764a6c1333a5f13cc815d7e1"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "gwm-auth-nonce"), "e27a7686b8028cfe")
        XCTAssertEqual(request.value(forHTTPHeaderField: "gwm-auth-timestamp"), "1710000000123")
        XCTAssertEqual(request.value(forHTTPHeaderField: "gwm-auth-appkey"), "APPKEY")
        XCTAssertEqual(request.value(forHTTPHeaderField: "accessToken"), "AT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "vin"), "ABC1234567890123")
        XCTAssertEqual(request.value(forHTTPHeaderField: "tenantId"), "1")
        XCTAssertNil(request.value(forHTTPHeaderField: "securityToken"))
        XCTAssertNil(request.value(forHTTPHeaderField: "bt-auth-sign"))
    }

    func testCommandSignatureCoversExactBodyAndSendsSecurityToken() throws {
        let transport = RecordingTransport(payload: #"{"code":"000000"}"#)
        let client = makeClient(transport)
        let body = Data(#"{"vin":"ABC1234567890123","command":"lock"}"#.utf8)
        let endpoint = GatewayRequest(
            host: .vehicleTSP,
            method: "post",
            path: "/app-api/api/v1.0/vehicle/T5/sendCmd",
            body: body,
            gateway: .vehicle,
            requiresSecurityToken: true
        )
        let request = try client.makeURLRequest(
            endpoint,
            session: SessionHeaders(
                accessToken: "AT",
                vin: "ABC1234567890123",
                securityToken: "ST"
            ),
            timeout: 8
        )

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, body)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Content-Type"),
            "application/json; charset=utf-8"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "securityToken"), "ST")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "gwm-auth-sign"),
            "1e53d1b061ca8a9e73c7e28bb21c71f217b15427a1d8bda5a8615dcc98925a80"
        )
    }

    func testSendAcceptsZeroCodeAndDecodesStringifiedData() async throws {
        let transport = RecordingTransport(
            payload: #"{"code":0,"message":"ok","data":"{\"vin\":\"ABC\"}"}"#
        )
        let client = makeClient(transport)
        let endpoint = GatewayRequest(
            host: .business,
            method: "GET",
            path: "/app-api/api/v3.0/vehicle/security/info",
            rawQuery: "version=1",
            gateway: .business
        )
        let response = try await client.send(endpoint, session: SessionHeaders())

        XCTAssertEqual(response.code, "0")
        XCTAssertTrue(response.isAccepted)
        XCTAssertEqual(response.message, "ok")
        XCTAssertEqual(response.decodedData?.objectValue?["vin"]?.stringValue, "ABC")
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testBusinessFailureKeepsRawCode() async throws {
        let transport = RecordingTransport(
            payload: #"{"code":"551021","message":"安防校验错误"}"#
        )
        let client = makeClient(transport)
        let endpoint = GatewayRequest(
            host: .business,
            method: "POST",
            path: "/app-api/api/v3.0/vehicle/security/generate-token",
            body: Data(#"{"expireTime":43200,"eventType":1,"version":1,"securityPwd":"X"}"#.utf8),
            gateway: .business
        )
        do {
            _ = try await client.send(endpoint, session: SessionHeaders())
            XCTFail("a 551021 envelope must not be treated as accepted")
        } catch let failure as GatewayFailure {
            XCTAssertEqual(failure, .business(code: "551021", message: "安防校验错误"))
        }
    }

    func testDescriptionFieldIsReadAsMessage() async throws {
        let transport = RecordingTransport(
            payload: #"{"code":"000000","description":"success","data":"token-value"}"#
        )
        let endpoint = GatewayRequest(
            host: .business,
            method: "POST",
            path: "/app-api/api/v3.0/vehicle/security/generate-token",
            body: Data(#"{"expireTime":43200,"eventType":1,"version":1,"securityPwd":"X"}"#.utf8),
            gateway: .business
        )
        let response = try await makeClient(transport).send(endpoint, session: SessionHeaders())

        XCTAssertTrue(response.isAccepted)
        XCTAssertEqual(response.message, "success")
        XCTAssertEqual(response.data?.stringValue, "token-value")
    }

    func testHTTPStatusAndGarbageEnvelopeAreClassified() async throws {
        let serverError = RecordingTransport(payload: "boom", status: 503)
        let endpoint = GatewayRequest(
            host: .vehicleTSP,
            method: "GET",
            path: "/mabdm/app-bff-vehicle/app-api/api/v2.0/vehicle/getLastStatus",
            rawQuery: "vin=ABC1234567890123",
            gateway: .vehicle
        )
        do {
            _ = try await makeClient(serverError).send(endpoint, session: SessionHeaders())
            XCTFail("503 must fail")
        } catch let failure as GatewayFailure {
            XCTAssertEqual(failure, .httpStatus(503))
        }

        let garbage = RecordingTransport(payload: "not json")
        do {
            _ = try await makeClient(garbage).send(endpoint, session: SessionHeaders())
            XCTFail("a non-JSON body must fail")
        } catch let failure as GatewayFailure {
            XCTAssertEqual(failure, .invalidEnvelope)
        }
    }

    func testTransportConfigurationDisablesSharedCache() {
        let configuration = URLSessionTransport.dynamicConfiguration()
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(configuration.waitsForConnectivity)
    }
}
