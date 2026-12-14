import CommonCrypto
import CryptoKit
import Foundation

public enum AccountCryptoError: Error, Sendable, Equatable {
    case invalidEnvelope
    case invalidBase64
    case cipherFailed(Int32)
    case invalidUTF8
}

/// `G_A(...)` envelope used by the account gateway: `"Salted__" + salt + AES-256-CBC`
/// with an OpenSSL-style key/IV derivation (§5.1).
public enum GAEnvelope {
    static let prefix = "G_A("
    /// Published `keyId = 1` password; only the envelope's own key id selects it.
    public static let legacyKey1Password = "Qin.1^0123456789abcdef0123456789abcdef0123456789abcdef012345cdef"
    private static let salted = Data("Salted__".utf8)

    public static func encrypt(
        _ plaintext: String,
        password: String,
        salt: Data,
        keyId: Int = 2
    ) throws -> String {
        guard salt.count == 8 else { throw AccountCryptoError.invalidEnvelope }
        let (key, iv) = keyAndIV(password: password, salt: salt)
        let cipher = try aes(key: key, iv: iv, encrypt: true, data: Data(plaintext.utf8))
        var payload = salted
        payload.append(salt)
        payload.append(cipher)
        return "G_A(\(payload.base64EncodedString()),\(keyId))"
    }

    /// Decrypts with the password selected by the envelope's key id. `keyId = 1`
    /// uses the published legacy password; every other key uses `password`.
    public static func decrypt(
        _ envelope: String,
        password: String,
        key1Password: String? = legacyKey1Password
    ) throws -> String {
        guard let payload = decodedPayload(envelope) else {
            throw AccountCryptoError.invalidEnvelope
        }
        guard payload.count > salted.count + 8, payload.prefix(salted.count) == salted else {
            throw AccountCryptoError.invalidEnvelope
        }
        let salt = payload.subdata(in: salted.count..<(salted.count + 8))
        let cipher = payload.subdata(in: (salted.count + 8)..<payload.count)
        var candidates = [password]
        if keyId(in: envelope) == 1, let key1Password, !key1Password.isEmpty {
            candidates = [key1Password, password]
        }
        var failure: AccountCryptoError = .invalidEnvelope
        for candidate in candidates {
            let (key, iv) = keyAndIV(password: candidate, salt: salt)
            do {
                let plain = try aes(key: key, iv: iv, encrypt: false, data: cipher)
                guard let text = String(data: plain, encoding: .utf8) else {
                    failure = .invalidUTF8
                    continue
                }
                return text
            } catch let error as AccountCryptoError {
                failure = error
            }
        }
        throw failure
    }

    /// `G_A(<base64>,<keyId>)`; surrounding whitespace is tolerated.
    public static func isEnvelope(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(prefix) && trimmed.hasSuffix(")")
    }

    /// Trailing key id of the envelope, which selects its password (§5.1).
    public static func keyId(in envelope: String) -> Int? {
        let trimmed = envelope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isEnvelope(trimmed) else { return nil }
        let inner = trimmed.dropFirst(prefix.count).dropLast()
        guard let comma = inner.lastIndex(of: ",") else { return nil }
        let value = inner[inner.index(after: comma)...].trimmingCharacters(in: .whitespaces)
        return Int(value)
    }

    /// OpenSSL `EVP_BytesToKey` with MD5: D1 = MD5(pw+salt), Dn = MD5(Dn-1+pw+salt),
    /// truncated to 32-byte key + 16-byte IV.
    static func keyAndIV(password: String, salt: Data) -> (Data, Data) {
        let passwordBytes = Data(password.utf8)
        var material = Data()
        var previous = Data()
        while material.count < 48 {
            var block = previous
            block.append(passwordBytes)
            block.append(salt)
            previous = Data(Insecure.MD5.hash(data: block))
            material.append(previous)
        }
        return (material.prefix(32), material.subdata(in: 32..<48))
    }

    static func aes(key: Data, iv: Data, encrypt: Bool, data: Data) throws -> Data {
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = output.count
        var written = 0
        let status = output.withUnsafeMutableBytes { outputBuffer in
            data.withUnsafeBytes { dataBuffer in
                key.withUnsafeBytes { keyBuffer in
                    iv.withUnsafeBytes { ivBuffer in
                        CCCrypt(
                            CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuffer.baseAddress,
                            key.count,
                            ivBuffer.baseAddress,
                            dataBuffer.baseAddress,
                            data.count,
                            outputBuffer.baseAddress,
                            capacity,
                            &written
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw AccountCryptoError.cipherFailed(status) }
        output.removeSubrange(written..<output.count)
        return output
    }

    private static func decodedPayload(_ envelope: String) -> Data? {
        let trimmed = envelope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isEnvelope(trimmed) else { return nil }
        let inner = trimmed.dropFirst(prefix.count).dropLast()
        let base64 = inner.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
        // The reference clients strip whitespace before base64 decoding; some
        // gateways wrap long payloads.
        return Data(base64Encoded: base64.filter { !$0.isWhitespace })
    }
}
