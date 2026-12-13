import Foundation
import GWMCore

public enum AccountGatewayFailure: Error, Sendable, Equatable {
    case crypto(AccountCryptoError)
    case transport(HTTPTransportError)
    case httpStatus(Int)
    case invalidURL
    case invalidEnvelope
    case business(code: String, message: String?)
}

/// Some account-gateway endpoints (`query-vehicle-list`) send plain JSON while
/// still using the account `Sign`.
public enum BodyEncryption: Sendable, Equatable {
    case envelope
    case plaintext
}

/// Envelope that keeps `successful` (some account endpoints use it instead of a
/// zero `code`).
public struct AccountRawResponse: Sendable, Equatable {
    public let code: String?
    public let message: String?
    public let successful: Bool?
    public let data: JSONValue?

    public init(code: String?, message: String?, successful: Bool?, data: JSONValue?) {
        self.code = code
        self.message = message
        self.successful = successful
        self.data = data
    }

    public var isAccepted: Bool {
        successful == true || (code.map(GatewayResponse.isSuccessCode) ?? false)
    }
}

/// Account gateway: `G_A` request body, account `Sign` headers, and optional
/// `G_A`-encrypted responses (sms-login returns one).
public struct AccountGatewayClient: Sendable {
    private let transport: any HTTPTransporting
    private let credentials: AccountCredentials
    private let baseURL: String
    private let deviceId: @Sendable () -> String
    private let clock: @Sendable () -> Date
    private let salt: @Sendable () -> Data
    private let defaultTimeout: TimeInterval

    public init(
        transport: any HTTPTransporting,
        credentials: AccountCredentials,
        baseURL: String = "https://gapp-api.gwmapp-h.com",
        deviceId: @escaping @Sendable () -> String,
        clock: @escaping @Sendable () -> Date = { Date() },
        salt: @escaping @Sendable () -> Data = {
            Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        },
        defaultTimeout: TimeInterval = 8
    ) {
        self.transport = transport
        self.credentials = credentials
        self.baseURL = baseURL
        self.deviceId = deviceId
        self.clock = clock
        self.salt = salt
        self.defaultTimeout = defaultTimeout
    }

    public func send(
        path: String,
        json: Data,
        context: AccountRequestContext,
        bodyEncryption: BodyEncryption = .envelope,
        timeout: TimeInterval? = nil
    ) async throws -> GatewayResponse {
        let data = try await perform(
            path: path,
            json: json,
            context: context,
            bodyEncryption: bodyEncryption,
            timeout: timeout
        )
        return try Self.decode(data)
    }

    /// Lenient variant for endpoints whose success is not a zero `code`
    /// (for example `{"code":123,"successful":true}`).
    public func sendRaw(
        path: String,
        json: Data,
        context: AccountRequestContext,
        bodyEncryption: BodyEncryption = .envelope,
        timeout: TimeInterval? = nil
    ) async throws -> AccountRawResponse {
        let data = try await perform(
            path: path,
            json: json,
            context: context,
            bodyEncryption: bodyEncryption,
            timeout: timeout
        )
        if let value = try? JSONValue.from(data: data), let object = value.objectValue {
            let successful: Bool?
            switch object["successful"] {
            case let .bool(flag): successful = flag
            default: successful = nil
            }
            return AccountRawResponse(
                code: Self.codeString(object["code"]) ?? Self.codeString(object["status"]),
                message: object["message"]?.stringValue
                    ?? object["msg"]?.stringValue
                    ?? object["description"]?.stringValue,
                successful: successful,
                data: object["data"]
            )
        }
        return AccountRawResponse(code: nil, message: nil, successful: nil, data: nil)
    }

    private func perform(
        path: String,
        json: Data,
        context: AccountRequestContext,
        bodyEncryption: BodyEncryption,
        timeout: TimeInterval?
    ) async throws -> Data {
        guard let plaintext = String(data: json, encoding: .utf8) else {
            throw AccountGatewayFailure.invalidEnvelope
        }
        let body: String
        switch bodyEncryption {
        case .envelope:
            do {
                body = try GAEnvelope.encrypt(plaintext, password: credentials.aesPassword, salt: salt())
            } catch let error as AccountCryptoError {
                throw AccountGatewayFailure.crypto(error)
            }
        case .plaintext:
            body = plaintext
        }
        let urlString = baseURL + path
        guard let url = URL(string: urlString) else {
            throw AccountGatewayFailure.invalidURL
        }
        let timestampMs = Int64((clock().timeIntervalSince1970 * 1000).rounded())
        let device = deviceId()
        let headers = AccountSigner.headers(
            method: "POST",
            url: urlString,
            body: body,
            timestampMs: timestampMs,
            deviceId: device,
            credentials: credentials,
            context: context
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.timeoutInterval = timeout ?? defaultTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }

        let data: Data
        let http: HTTPURLResponse
        do {
            let result = try await transport.send(request)
            data = result.0
            http = result.1
        } catch let error as HTTPTransportError {
            throw AccountGatewayFailure.transport(error)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AccountGatewayFailure.httpStatus(http.statusCode)
        }
        return data
    }

    /// Some account endpoints answer with a `G_A` string inside `data`.
    public func decryptedData(_ response: GatewayResponse) throws -> JSONValue? {
        guard let value = response.data else { return nil }
        guard let text = value.stringValue, GAEnvelope.isEnvelope(text) else {
            return value.decodedJSONValue
        }
        do {
            let plain = try GAEnvelope.decrypt(text, password: credentials.aesPassword)
            return try JSONValue.from(data: Data(plain.utf8))
        } catch let error as AccountCryptoError {
            throw AccountGatewayFailure.crypto(error)
        } catch {
            throw AccountGatewayFailure.invalidEnvelope
        }
    }

    static func decode(_ data: Data) throws -> GatewayResponse {
        guard let value = try? JSONValue.from(data: data), let object = value.objectValue else {
            throw AccountGatewayFailure.invalidEnvelope
        }
        let code = codeString(object["code"]) ?? codeString(object["status"])
        guard let code else { throw AccountGatewayFailure.invalidEnvelope }
        let message = object["message"]?.stringValue
            ?? object["msg"]?.stringValue
            ?? object["description"]?.stringValue
        let response = GatewayResponse(code: code, message: message, data: object["data"])
        if !response.isAccepted {
            throw AccountGatewayFailure.business(code: code, message: message)
        }
        return response
    }

    private static func codeString(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case let .string(text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let .number(number):
            return String(Int(number))
        default:
            return nil
        }
    }
}
