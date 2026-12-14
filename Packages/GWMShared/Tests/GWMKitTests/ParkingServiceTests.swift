import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class ParkingServiceTests: ServiceTestCase {
    func testParkingLotKeepsFormattingAndIsIndependentOfPhotos() throws {
        for raw in ["", "  ", "NULL", "(null)", "--", "—", "N/A", "暂无车位号"] {
            let info = try ParkingService.parse(.object([
                "parkingLot": .string(raw), "images": .array([.string("https://example.invalid/photo")])
            ]), vin: Fixture.vin)
            XCTAssertNil(info.parkingLot)
            XCTAssertEqual(info.images.count, 1)
        }
        for text in ["0012", "B2-A-0150", "车位 A-0150", String(repeating: "车库", count: 35) + "-0123"] {
            let info = try ParkingService.parse(.object(["parkingLot": .string(" \(text)\n")]), vin: Fixture.vin)
            XCTAssertEqual(info.parkingLot, text)
            XCTAssertTrue(info.images.isEmpty)
        }
    }

    func testOnDemandAuthenticatedGETWithoutControlCredential() async throws {
        let session = Fixture.session()
        try store.seed(session)
        let owner = try XCTUnwrap(session.vehicleIdentity)
        let mock = MockTransport { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.url?.path, "/cobdm/hu-parkfinder/app/parkfinder/v1.0/query/parkingInfoV2")
            XCTAssertEqual(request.url?.query, "vin=" + Fixture.vin)
            XCTAssertEqual(request.value(forHTTPHeaderField: "vin"), Fixture.vin)
            XCTAssertEqual(request.value(forHTTPHeaderField: "accessToken"), session.accessToken)
            XCTAssertNil(request.value(forHTTPHeaderField: "securityToken"))
            return (200, #"{"code":"000000","data":{"parkingLot":" B1-32 ","parkingTime":"1760000000000"}}"#)
        }
        let service = try makeService(mock)
        _ = try await service.restore()
        let before = await mock.count()
        XCTAssertEqual(before, 0)
        let response = try await service.parkingInfo(for: owner)
        XCTAssertEqual(response.parkingLot, "B1-32")
        XCTAssertEqual(response.parkingTimeMs, Fixture.now.gwmMilliseconds)
        XCTAssertTrue(response.images.isEmpty)
        let count = await mock.count()
        XCTAssertEqual(count, 1)
    }

    func testExpiredAccessUsesSessionRenewalOnce() async throws {
        var initial = Fixture.session()
        initial.accessTokenExpiresAt = 1
        try store.seed(initial)
        let owner = try XCTUnwrap(initial.vehicleIdentity)
        let mock = MockTransport { request in
            if request.url?.lastPathComponent == "parkingInfoV2" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "accessToken"), "rotated")
                return (200, #"{"code":0,"data":null}"#)
            }
            return (200, #"{"code":0,"data":{"accessToken":"rotated"}}"#)
        }
        _ = try await makeService(mock).parkingInfo(for: owner)
        let count = await mock.count()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(try store.load()?.accessToken, "rotated")
    }

    func testVehicleSwitchDiscardsResponseAndPreventsOldPickerFromRequerying() async throws {
        try store.seed(Fixture.session())
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        let entered = TestLatch(), release = TestLatch()
        let mock = MockTransport { _ in
            await entered.signal()
            await release.wait()
            return (200, #"{"code":0,"data":{"parkingLot":"old"}}"#)
        }
        let service = try makeService(mock)
        let job = Task { try await service.parkingInfo(for: owner) }
        await entered.wait()
        try store.seed(Fixture.session(epoch: "new", vin: Fixture.otherVIN))
        await release.signal()
        do {
            _ = try await job.value
            XCTFail("Old response accepted")
        } catch SessionIdentityFailure.stale { }
        do {
            _ = try await service.parkingInfo(for: owner)
            XCTFail("Old owner accepted")
        } catch SessionIdentityFailure.stale { }
        let count = await mock.count()
        XCTAssertEqual(count, 1)
    }

    func testCancelledQueryRejectsLateMetadata() async throws {
        try store.seed(Fixture.session())
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        let entered = TestLatch(), release = TestLatch()
        let mock = MockTransport { _ in
            await entered.signal()
            await release.wait()
            return (200, #"{"code":0,"data":{}}"#)
        }
        let service = try makeService(mock)
        let job = Task { try await service.parkingInfo(for: owner) }
        await entered.wait()
        job.cancel()
        await release.signal()
        do {
            _ = try await job.value
            XCTFail("Cancelled request returned metadata")
        } catch is CancellationError { }
    }

    func testStringifiedDataAndPhotosAreOrderedAndDeduplicated() throws {
        let images = #"[{"type":"right","url":"https://example.invalid/r"},{"type":" PARKING_SPACE ","url":"https://example.invalid/p","description":" 车位 "},{"type":"FRONT","url":"https://example.invalid/f"},{"type":"LEFT","url":"https://example.invalid/l"},{"type":"BACK","url":"https://example.invalid/b"},{"url":"https://example.invalid/l"}]"#
        let object = JSONValue.object(["images": .string(images), "parkingTime": .number(1_760_000_000),
                                       "parkingLot": .number(28)])
        let text = String(decoding: try JSONEncoder().encode(object), as: UTF8.self)
        let info = try ParkingService.parse(.string(text), vin: Fixture.vin)
        XCTAssertEqual(info.parkingLot, "28")
        XCTAssertEqual(info.parkingTimeMs, Fixture.now.gwmMilliseconds)
        XCTAssertEqual(info.images.map(\.direction), [.parkingSpace, .front, .back, .left, .right])
        XCTAssertEqual(info.images.first?.caption, "车位")
        XCTAssertFalse(info.hasUnavailablePhotos)
    }

    func testPartialInvalidPhotosAndEmptyMetadata() throws {
        let data: JSONValue = .object(["parkingLot": .string("null"), "parkingTime": .string("invalid"),
                                      "images": .array([.null, .object(["url": .string("http://example.invalid/r")]),
                                                        .string("https://example.invalid/other")])])
        let info = try ParkingService.parse(data, vin: Fixture.vin)
        XCTAssertTrue(info.hasUnavailablePhotos)
        XCTAssertNil(info.parkingLot)
        XCTAssertNil(info.parkingTimeMs)
        XCTAssertEqual(info.images.map(\.direction), [.other])
        let empty = try ParkingService.parse(nil, vin: Fixture.vin)
        XCTAssertEqual(empty, try ParkingService.parse(.string("  "), vin: Fixture.vin))
        XCTAssertEqual(empty, try ParkingService.parse(.null, vin: Fixture.vin))
        XCTAssertThrowsError(try ParkingService.parse(.string("invalid"), vin: Fixture.vin))
        XCTAssertThrowsError(try ParkingService.parse(.object(["vin": .string(Fixture.otherVIN)]), vin: Fixture.vin))
        let many: [JSONValue] = (1...50).map { .string("https://example.invalid/\($0)") }
        let bounded = try ParkingService.parse(.object(["images": .array(many)]), vin: Fixture.vin)
        XCTAssertEqual(bounded.images.count, 8)
        XCTAssertTrue(bounded.hasUnavailablePhotos)
    }

    func testImageRequestsAndRedirectsRequireCredentialFreeHTTPS() throws {
        let config = ParkingImageDownload.configuration()
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        for raw in ["http://example.invalid/p", "file:///p", "https://user@example.invalid/p", "//example.invalid/p"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(ParkingImageDownload.request(for: url))
        }
        let url = try XCTUnwrap(URL(string: "https://example.invalid/p"))
        let request = try XCTUnwrap(ParkingImageDownload.request(for: url))
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.allHTTPHeaderFields, ["Accept": "image/*"])
    }

    func testImageLimitsIncludeChunkedAndMisreportedResponses() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/photo"))
        func response(_ status: Int, _ type: String, _ size: Int) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                         headerFields: ["Content-Type": type, "Content-Length": String(size)]))
        }
        let limit = ParkingImageDownload.byteLimit
        XCTAssertNoThrow(try ParkingImageDownload.validate(response(200, "image/jpeg", limit)))
        XCTAssertThrowsError(try ParkingImageDownload.validate(response(200, "image/jpeg", limit + 1)))
        XCTAssertThrowsError(try ParkingImageDownload.validate(response(200, "text/html", 4)))
        XCTAssertThrowsError(try ParkingImageDownload.validate(response(302, "image/jpeg", 4)))
        func stream() -> AsyncStream<UInt8> {
            AsyncStream { continuation in
                for byte: UInt8 in 1...4 { continuation.yield(byte) }
                continuation.finish()
            }
        }
        let result = try await ParkingImageDownload.read(stream(), limit: 4)
        XCTAssertEqual(result, Data([1, 2, 3, 4]))
        do {
            _ = try await ParkingImageDownload.read(stream(), limit: 3)
            XCTFail("Oversized stream completed")
        } catch let error as URLError { XCTAssertEqual(error.code, .dataLengthExceedsMaximum) }
    }
}
