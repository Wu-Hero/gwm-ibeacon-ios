import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private final class PayloadTransport: HTTPTransporting, @unchecked Sendable {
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

private actor DelayRecorder {
    private var recorded: [TimeInterval] = []

    func record(_ seconds: TimeInterval) {
        recorded.append(seconds)
    }

    var delays: [TimeInterval] { recorded }
}

private actor AttemptCounter {
    private var count = 0

    func bump() -> Int {
        count += 1
        return count
    }

    var value: Int { count }
}

final class VehicleStatusServiceTests: XCTestCase {
    private static let statusPayload = #"""
    {"code":"000000","data":{"vehicleStatusInfo":{"door":{"mainDrveDoorLockSts":0},"powerBatteryPercent":80,"acquisitionTime":1710000000000},"latitude":31.1,"longitude":121.2}}
    """#

    private func makeService(
        delays: DelayRecorder = DelayRecorder(),
        handler: @escaping @Sendable (URLRequest) async throws -> (Int, String)
    ) -> VehicleStatusService {
        let gateway = GatewayClient(
            transport: PayloadTransport(handler: handler),
            credentials: SigningCredentials(appKey: "APPKEY", authSecret: "SECRET")
        )
        return VehicleStatusService(
            gateway: gateway,
            policy: .init(maxAttempts: 3, initialDelay: 0.5, multiplier: 2, maxDelay: 4),
            sleep: { seconds in await delays.record(seconds) }
        )
    }

    func testFetchesSanitizedVINAndParsesSnapshot() async throws {
        let service = makeService { request in
            XCTAssertEqual(request.url?.query, "vin=ABC12345678901234")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "gwm-auth-sign")?.count, 64)
            XCTAssertNil(request.value(forHTTPHeaderField: "securityToken"))
            return (200, Self.statusPayload)
        }

        let result = try await service.fetchStatus(
            vin: "  ABC12345678901234  ",
            session: SessionHeaders(accessToken: "AT", vin: "ABC12345678901234")
        )

        XCTAssertEqual(result.code, "000000")
        let snapshot = try XCTUnwrap(result.snapshot)
        XCTAssertEqual(snapshot.batteryPercent, 80)
        XCTAssertEqual(snapshot.locked, true)
        XCTAssertEqual(snapshot.latitude, 31.1)
        XCTAssertEqual(snapshot.longitude, 121.2)
    }

    func testRetriesServerErrorsWithExponentialBackoff() async throws {
        let attempts = AttemptCounter()
        let delays = DelayRecorder()
        let service = makeService(delays: delays) { _ in
            let attempt = await attempts.bump()
            return attempt < 3 ? (503, "boom") : (200, Self.statusPayload)
        }

        let result = try await service.fetchStatus(
            vin: "ABC12345678901234",
            session: SessionHeaders(accessToken: "AT", vin: "ABC12345678901234")
        )

        XCTAssertNotNil(result.snapshot)
        let calls = await attempts.value
        XCTAssertEqual(calls, 3)
        let recorded = await delays.delays
        XCTAssertEqual(recorded, [0.5, 1.0])
    }

    func testBusinessRejectionIsNotRetried() async throws {
        let attempts = AttemptCounter()
        let delays = DelayRecorder()
        let service = makeService(delays: delays) { _ in
            _ = await attempts.bump()
            return (200, #"{"code":"551021","message":"安防校验错误"}"#)
        }

        do {
            _ = try await service.fetchStatus(
                vin: "ABC12345678901234",
                session: SessionHeaders(accessToken: "AT", vin: "ABC12345678901234")
            )
            XCTFail("a business rejection must surface as a failure")
        } catch let failure as VehicleStatusFailure {
            XCTAssertEqual(failure, .upstream(.business(code: "551021", message: "安防校验错误")))
        }
        let calls = await attempts.value
        XCTAssertEqual(calls, 1)
        let recorded = await delays.delays
        XCTAssertTrue(recorded.isEmpty)
    }

    func testInvalidVINRejectsBeforeAnyRequest() async throws {
        let attempts = AttemptCounter()
        let service = makeService { _ in
            _ = await attempts.bump()
            return (200, Self.statusPayload)
        }

        do {
            _ = try await service.fetchStatus(vin: "SHORT-VIN", session: SessionHeaders())
            XCTFail("an invalid VIN must be rejected")
        } catch let failure as VehicleStatusFailure {
            XCTAssertEqual(failure, .invalidVIN)
        }
        let calls = await attempts.value
        XCTAssertEqual(calls, 0)
    }
}
