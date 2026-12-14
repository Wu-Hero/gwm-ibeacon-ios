import Foundation
import XCTest
@testable import GWMKit

final class AccountGatewayCryptoTests: XCTestCase {
    private let credentials = AccountCredentials(
        secret32: String(repeating: "S", count: 32),
        secret36: "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJ",
        aesPassword: "pass"
    )

    // MARK: - G_A envelope

    /// OpenSSL `EVP_BytesToKey`, cross-checked with Python `hashlib`.
    func testKeyAndIVMatchesOpenSSLDerivation() {
        let salt = Data([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        let (key, iv) = GAEnvelope.keyAndIV(password: "pass", salt: salt)
        XCTAssertEqual(
            key.map { String(format: "%02x", $0) }.joined(),
            "bd8384cf89612fc070ee615156d32202985b6eeb417d7beb46c6a70a4ee6229f"
        )
        XCTAssertEqual(
            iv.map { String(format: "%02x", $0) }.joined(),
            "f3136cf99936eb330955b0c679f1aea1"
        )
    }

    /// NIST SP 800-38A AES-256-CBC vector; PKCS#7 appends a full padding block,
    /// so only the first block is compared with the published ciphertext.
    func testAESMatchesNISTVector() throws {
        let key = Data(hex: "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4")
        let iv = Data(hex: "000102030405060708090a0b0c0d0e0f")
        let plain = Data(hex: "6bc1bee22e409f96e93d7e117393172a")
        let cipher = try GAEnvelope.aes(key: key, iv: iv, encrypt: true, data: plain)

        XCTAssertEqual(cipher.count, 32)
        XCTAssertEqual(
            cipher.prefix(16).map { String(format: "%02x", $0) }.joined(),
            "f58c4c04d6e5f1ba779eabfb5f7bfbd6"
        )
        let roundTrip = try GAEnvelope.aes(key: key, iv: iv, encrypt: false, data: cipher)
        XCTAssertEqual(roundTrip, plain)
    }

    func testEnvelopeRoundTripAndShape() throws {
        let salt = Data([0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17])
        let plaintext = #"{"phone":"13800000000","code":"123456"}"#
        let envelope = try GAEnvelope.encrypt(plaintext, password: credentials.aesPassword, salt: salt)

        XCTAssertTrue(envelope.hasPrefix("G_A("))
        XCTAssertTrue(envelope.hasSuffix(",2)"))
        XCTAssertTrue(GAEnvelope.isEnvelope(envelope))
        XCTAssertEqual(try GAEnvelope.decrypt(envelope, password: credentials.aesPassword), plaintext)

        let payload = try XCTUnwrap(
            Data(base64Encoded: String(envelope.dropFirst(4).dropLast(2)).components(separatedBy: ",")[0])
        )
        XCTAssertEqual(payload.prefix(8), Data("Salted__".utf8))
        XCTAssertEqual(payload.subdata(in: 8..<16), salt)
        XCTAssertEqual((payload.count - 16) % 16, 0)
    }

    func testWrongPasswordFailsToDecrypt() throws {
        let envelope = try GAEnvelope.encrypt(
            "{}",
            password: credentials.aesPassword,
            salt: Data(repeating: 0x01, count: 8)
        )
        XCTAssertThrowsError(try GAEnvelope.decrypt(envelope, password: "wrong"))
    }

    // MARK: - Account Sign

    /// Pinned against the reference implementation shared by `ha-gwm-ev` and
    /// `gwm_cn_ha`, not against this file's own output. Whole-second timestamps
    /// take the even branch; odd ones switch to the transposed alphabet.
    func testAccountSignatureMatchesReferenceDigest() {
        func signature(_ timestampMs: Int64) -> String {
            AccountSigner.signature(
                method: "post",
                url: "https://gapp-api.gwmapp-h.com/api-guser/v5/user/login-sms/send",
                body: "G_A(AAAA,2)",
                timestampMs: timestampMs,
                deviceId: "0123456789abcdef",
                credentials: credentials,
                context: AccountRequestContext()
            )
        }
        XCTAssertEqual(
            signature(1_710_000_000_000),
            "fe00655329af4d79c95601dab92abe5dcb910a2b1ca2e63d107eefce74a368c2"
        )
        XCTAssertEqual(
            signature(1_710_000_000_123),
            "907eab17b6743c164a3cabce4fe95f31b624cd31b091f6a264a68531960ff2f9"
        )
    }

    func testQueryIsExcludedFromSignatureBaseURL() {
        let withQuery = AccountSigner.signature(
            method: "POST",
            url: "https://gapp-api.gwmapp-h.com/x?a=1",
            body: "G_A(AAAA,2)",
            timestampMs: 1_710_000_000_123,
            deviceId: "0123456789abcdef",
            credentials: credentials,
            context: AccountRequestContext()
        )
        let withoutQuery = AccountSigner.signature(
            method: "POST",
            url: "https://gapp-api.gwmapp-h.com/x",
            body: "G_A(AAAA,2)",
            timestampMs: 1_710_000_000_123,
            deviceId: "0123456789abcdef",
            credentials: credentials,
            context: AccountRequestContext()
        )
        XCTAssertEqual(withQuery, withoutQuery)
    }

    func testSecret36TransposesOnOddTimestamps() {
        XCTAssertEqual(
            AccountSigner.transposed36("ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJ"),
            "AGMSYEBHNTZFCIOUAGDJPVBHEKQWCIFLRXDJ"
        )
        XCTAssertEqual(AccountSigner.transposed36("short"), "short")
    }

    func testDerivedSecretDoublesWindowAndUsesStrictAuthorizationBoundary() {
        // index 31 reads across the doubled seam instead of clamping to 30.
        let odd = AccountSigner.derivedSecret(
            timestampMs: 1_710_000_000_031,
            deviceId: "0123456789abcdef",
            credentials: credentials,
            context: AccountRequestContext()
        )
        XCTAssertEqual(odd, String(repeating: "S", count: 32) + "LRXDJA789abc")

        // A 9-character authorization stays out of the window; only > 9 joins it.
        let even = AccountSigner.derivedSecret(
            timestampMs: 1_710_000_000_000,
            deviceId: "0123456789abcdef",
            credentials: credentials,
            context: AccountRequestContext(authorization: "123456789")
        )
        XCTAssertEqual(even, String(repeating: "S", count: 32) + "ABCDEF012345")

        let long = AccountSigner.derivedSecret(
            timestampMs: 1_710_000_000_000,
            deviceId: "0123456789abcdef",
            credentials: credentials,
            context: AccountRequestContext(authorization: "ABCDEFGHIJ")
        )
        XCTAssertEqual(long, String(repeating: "S", count: 32) + "ABCDEF012345DEFGHI")
    }

    func testHeadersCarryFingerprintAndSignature() {
        let headers = AccountSigner.headers(
            method: "POST",
            url: "https://gapp-api.gwmapp-h.com/api-guser/v5/user/sms-login",
            body: "G_A(AAAA,2)",
            timestampMs: 1_710_000_000_123,
            deviceId: "0123456789abcdef",
            credentials: credentials,
            context: AccountRequestContext(authorization: "ACCESS-TOKEN-VALUE", ssoId: "S1")
        )
        XCTAssertEqual(headers["Sign"]?.count, 64)
        XCTAssertEqual(headers["AppId"], "GWM-APP-ANDROID-1100018")
        XCTAssertEqual(headers["NoteId"], "145765423214576567716671")
        XCTAssertEqual(headers["TimeStamp"], "1710000000123")
        XCTAssertEqual(headers["DeviceId"], "0123456789abcdef")
        XCTAssertEqual(headers["ssoId"], "S1")
        XCTAssertEqual(headers["Authorization"], "ACCESS-TOKEN-VALUE")
    }

    func testEnvelopeSelectsTheLegacyKey1Password() throws {
        let salt = Data([0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17])
        let plain = #"{"userId":"USER-1"}"#
        let envelope = try GAEnvelope.encrypt(
            plain, password: GAEnvelope.legacyKey1Password, salt: salt, keyId: 1
        )
        XCTAssertEqual(GAEnvelope.keyId(in: envelope), 1)
        XCTAssertEqual(try GAEnvelope.decrypt(envelope, password: "pass"), plain)
    }

    func testEnvelopeToleratesWrappedBase64AndKeySpacing() throws {
        let salt = Data([0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27])
        let envelope = try GAEnvelope.encrypt("{}", password: credentials.aesPassword, salt: salt)
        let inner = String(envelope.dropFirst(4).dropLast(2))
        let wrapped = "G_A(\n" + inner + " , 2 )\n"
        XCTAssertTrue(GAEnvelope.isEnvelope(wrapped))
        XCTAssertEqual(GAEnvelope.keyId(in: wrapped), 2)
        XCTAssertEqual(try GAEnvelope.decrypt(wrapped, password: credentials.aesPassword), "{}")
    }
}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        self.init(bytes)
    }
}
