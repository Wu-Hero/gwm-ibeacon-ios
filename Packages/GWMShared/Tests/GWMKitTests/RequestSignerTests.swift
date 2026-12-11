import Foundation
import XCTest
@testable import GWMKit

/// Expected digests were computed independently with Python's `hashlib`, so a
/// mismatch here means the Swift signer diverged from the gateway contract.
final class RequestSignerTests: XCTestCase {
    private let credentials = SigningCredentials(appKey: "APPKEY", authSecret: "SECRET")

    func testNonceIsFirstSixteenHexOfSeedDigest() {
        XCTAssertEqual(RequestSigner.nonce(seed: "123456789012345"), "e27a7686b8028cfe")
        XCTAssertEqual(RequestSigner.nonce(seed: "123456789012345").count, 16)
    }

    func testPercentEncodingKeepsOnlyUnreservedBytes() {
        XCTAssertEqual(RequestSigner.percentEncoded("a b!{}('*"), "a%20b%21%7B%7D%28%27%2A")
        XCTAssertEqual(RequestSigner.percentEncoded("~-_."), "~-_.")
        XCTAssertEqual(RequestSigner.percentEncoded("中文"), "%E4%B8%AD%E6%96%87")
    }

    func testPlainTextUsesLiteralTimestampHeaderName() {
        let plain = RequestSigner.plainText(
            method: "post",
            path: "/app-api/api/v1.0/vehicle/T5/sendCmd",
            tail: "json={\"vin\":\"ABC1234567890123\"}",
            gateway: .vehicle,
            credentials: credentials,
            timestampMs: "1710000000123",
            nonce: "e27a7686b8028cfe"
        )
        XCTAssertEqual(
            plain,
            "POST/app-api/api/v1.0/vehicle/T5/sendCmd"
                + "gwm-auth-appkey:APPKEY"
                + "gwm-auth-nonce:e27a7686b8028cfeb"
                + "t-auth-timestamp:1710000000123"
                + "json={\"vin\":\"ABC1234567890123\"}"
        )
    }

    func testVehicleCommandSignatureMatchesReferenceDigest() {
        let signature = RequestSigner.signature(
            method: "POST",
            path: "/app-api/api/v1.0/vehicle/T5/sendCmd",
            tail: "json={\"vin\":\"ABC1234567890123\"}",
            gateway: .vehicle,
            credentials: credentials,
            timestampMs: "1710000000123",
            nonce: "e27a7686b8028cfe"
        )
        XCTAssertEqual(signature, "c3436bc44bf2235461b31fd4235d6ca3162cb6a0385cbff4f0a160cbb45c0946")
    }

    func testGatewayHeadersDifferOnlyByPrefix() {
        let vehicle = RequestSigner.headers(
            method: "GET",
            path: "/app-api/api/v3.0/vehicle/security/info",
            tail: "version=1",
            gateway: .vehicle,
            credentials: credentials,
            timestampMs: "1710000000123",
            nonce: "e27a7686b8028cfe"
        )
        XCTAssertEqual(vehicle["gwm-auth-appkey"], "APPKEY")
        XCTAssertEqual(vehicle["gwm-auth-nonce"], "e27a7686b8028cfe")
        XCTAssertEqual(vehicle["gwm-auth-timestamp"], "1710000000123")
        XCTAssertEqual(vehicle["gwm-auth-sign"]?.count, 64)
        XCTAssertNil(vehicle["bt-auth-sign"])

        let business = RequestSigner.headers(
            method: "GET",
            path: "/app-api/api/v3.0/vehicle/security/info",
            tail: "version=1",
            gateway: .business,
            credentials: credentials,
            timestampMs: "1710000000123",
            nonce: "e27a7686b8028cfe"
        )
        XCTAssertNotEqual(business["bt-auth-sign"], vehicle["gwm-auth-sign"])
    }
}
