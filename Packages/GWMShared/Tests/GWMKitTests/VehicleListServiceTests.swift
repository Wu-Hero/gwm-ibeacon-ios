import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private final class ListClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private actor ListRecorder {
    private(set) var stamps: [String] = []
    private(set) var calls = 0

    func record(_ stamp: String?) {
        calls += 1
        stamps.append(stamp ?? "")
    }
}

private final class ListTransport: HTTPTransporting, @unchecked Sendable {
    private let recorder: ListRecorder
    private let handler: @Sendable (URLRequest) async throws -> (Int, String)

    init(
        recorder: ListRecorder,
        handler: @escaping @Sendable (URLRequest) async throws -> (Int, String)
    ) {
        self.recorder = recorder
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        await recorder.record(request.value(forHTTPHeaderField: "TimeStamp"))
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

final class VehicleListServiceTests: XCTestCase {
    private static let successPayload = #"""
    {"code":0,"message":"ok","data":{"acquireVehiclesList":[{"vin":"ABC12345678901234 ","defaultVehicle":true,"licenseNumber":"京A12345","commonModelName":"WEY 摩卡","bleMacAddress":"AA:BB:CC:DD:EE:FF"}]}}
    """#

    private let start = Date(timeIntervalSince1970: 1_710_000_000.123)

    private var credentials: AccountCredentials {
        AccountCredentials(
            secret32: String(repeating: "S", count: 32),
            secret36: "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJ",
            aesPassword: "pass"
        )
    }

    private func makeService(
        clock: ListClock,
        recorder: ListRecorder,
        maxAttempts: Int = 5,
        handler: @escaping @Sendable (URLRequest) async throws -> (Int, String)
    ) -> VehicleListService {
        let fixedSalt = Data([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        let client = AccountGatewayClient(
            transport: ListTransport(recorder: recorder, handler: handler),
            credentials: credentials,
            deviceId: { "0123456789abcdef" },
            clock: { clock.now },
            salt: { fixedSalt }
        )
        return VehicleListService(
            client: client,
            maxAttempts: maxAttempts,
            retryDelay: 1,
            sleep: { seconds in clock.advance(seconds) }
        )
    }

    func testSendsPlainBodyWithAccountSignature() async throws {
        let clock = ListClock(start)
        let recorder = ListRecorder()
        let service = makeService(clock: clock, recorder: recorder) { request in
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://gapp-api.gwmapp-h.com/gcar/v1/app/android/vehicle/query-vehicle-list"
            )
            let body = try XCTUnwrap(String(data: XCTUnwrap(request.httpBody), encoding: .utf8))
            XCTAssertEqual(body, #"{"vehicleVersion":13}"#)
            XCTAssertFalse(body.hasPrefix("G_A("), "this endpoint sends plain JSON")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Sign"),
                "bb81122a77df53865d2b62678807a53ea1f21377c06dcc3c849b9d67ffc3e001"
            )
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "ACCESS-TOKEN-VALUE")
            XCTAssertEqual(request.value(forHTTPHeaderField: "DeviceId"), "0123456789abcdef")
            return (200, Self.successPayload)
        }

        let vehicles = try await service.fetch(
            context: AccountRequestContext(authorization: "ACCESS-TOKEN-VALUE")
        )

        let vehicle = try XCTUnwrap(vehicles.first)
        XCTAssertEqual(vehicle.vin, "ABC12345678901234")
        XCTAssertTrue(vehicle.isDefault)
        XCTAssertEqual(vehicle.licenseNumber, "京A12345")
        XCTAssertEqual(vehicle.modelName, "WEY 摩卡")
        XCTAssertEqual(vehicle.bleMacAddress, "AA:BB:CC:DD:EE:FF")
        let calls = await recorder.calls
        XCTAssertEqual(calls, 1)
    }

    /// The retry delay advances the test clock by a whole second, so the retry
    /// visibly signs a new `TimeStamp`.
    func testSignGlitchIsRetriedWithFreshTimestamp() async throws {
        let clock = ListClock(start)
        let recorder = ListRecorder()
        let service = makeService(clock: clock, recorder: recorder) { _ in
            // The first attempt is rejected by a gateway node with skewed clock.
            let stamps = await recorder.stamps
            if stamps.count == 1 {
                return (200, #"{"code":4001,"message":"serverSign mismatch"}"#)
            }
            return (200, Self.successPayload)
        }

        let vehicles = try await service.fetch(context: AccountRequestContext())
        XCTAssertEqual(vehicles.count, 1)

        let stamps = await recorder.stamps
        XCTAssertEqual(stamps.count, 2)
        XCTAssertNotEqual(stamps[0], stamps[1], "a retry must sign a new timestamp")
        XCTAssertNotEqual(stamps[1], "1710000000123")
    }

    func testSignGlitchExhaustsBoundedRetries() async throws {
        let clock = ListClock(start)
        let recorder = ListRecorder()
        let service = makeService(clock: clock, recorder: recorder, maxAttempts: 2) { _ in
            (200, #"{"code":4001,"message":"serverSign mismatch"}"#)
        }

        do {
            _ = try await service.fetch(context: AccountRequestContext())
            XCTFail("repeated sign glitches must surface")
        } catch let failure as VehicleListFailure {
            XCTAssertEqual(failure, .signRetriesExhausted)
        }
        let calls = await recorder.calls
        XCTAssertEqual(calls, 2)
    }

    func testMissingVehicleListIsNotTreatedAsEmpty() async throws {
        let clock = ListClock(start)
        let recorder = ListRecorder()
        let service = makeService(clock: clock, recorder: recorder) { _ in
            (200, #"{"code":0,"data":{}}"#)
        }

        do {
            _ = try await service.fetch(context: AccountRequestContext())
            XCTFail("a missing acquireVehiclesList must fail")
        } catch let failure as VehicleListFailure {
            XCTAssertEqual(failure, .invalidResponse)
        }
    }

    func testOtherBusinessCodeIsNotRetried() async throws {
        let clock = ListClock(start)
        let recorder = ListRecorder()
        let service = makeService(clock: clock, recorder: recorder) { _ in
            (200, #"{"code":5001,"message":"account disabled"}"#)
        }

        do {
            _ = try await service.fetch(context: AccountRequestContext())
            XCTFail("5001 must surface as a rejection")
        } catch let failure as VehicleListFailure {
            XCTAssertEqual(failure, .rejected(code: "5001", message: "account disabled"))
        }
        let calls = await recorder.calls
        XCTAssertEqual(calls, 1)
    }
}
