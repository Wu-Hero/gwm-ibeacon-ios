import Foundation
import GWMCore

public struct AccountLoginResult: Sendable, Equatable {
    public let ssoId: String
    public let ssoToken: String
    public let ptToken: String?
    public let gToken: String?
    public let beanId: String?
    public let nickName: String?
    public let securityToken: String?

    public init(
        ssoId: String,
        ssoToken: String,
        ptToken: String? = nil,
        gToken: String? = nil,
        beanId: String? = nil,
        nickName: String? = nil,
        securityToken: String? = nil
    ) {
        self.ssoId = ssoId
        self.ssoToken = ssoToken
        self.ptToken = ptToken
        self.gToken = gToken
        self.beanId = beanId
        self.nickName = nickName
        self.securityToken = securityToken
    }
}

public enum LoginFailure: Error, Sendable, Equatable {
    case rejected(code: String?, message: String?)
    case account(AccountGatewayFailure)
    case invalidCredential(String)
    case invalidResponse
}

/// SMS code request and SMS login. Both bodies are `G_A`-encrypted inside the
/// account gateway client; this service only owns the JSON and the response
/// interpretation (§7.1, §7.2).
public struct LoginService: Sendable {
    public static let sendCodePath = "/api-guser/v5/user/login-sms/send"
    public static let smsLoginPath = "/api-guser/v5/user/sms-login"

    private struct CodeBody: Encodable {
        let flag: String
        let phone: String
    }

    private struct LoginBody: Encodable {
        let code: String
        let deviceToken: String
        let phone: String
    }

    private let client: AccountGatewayClient

    public init(client: AccountGatewayClient) {
        self.client = client
    }

    public func requestCode(
        phone: String,
        context: AccountRequestContext = AccountRequestContext()
    ) async throws {
        guard !phone.isEmpty else { throw LoginFailure.invalidCredential("phone") }
        let body = try Self.encode(CodeBody(flag: "LOGIN", phone: phone))
        let response = try await send(path: Self.sendCodePath, body: body, context: context)
        guard response.isAccepted else {
            throw LoginFailure.rejected(code: response.code, message: response.message)
        }
    }

    public func login(
        phone: String,
        code: String,
        deviceToken: String,
        context: AccountRequestContext = AccountRequestContext()
    ) async throws -> AccountLoginResult {
        let body = try Self.encode(
            LoginBody(code: code, deviceToken: deviceToken, phone: phone)
        )
        let response = try await send(path: Self.smsLoginPath, body: body, context: context)
        // sendRaw also returns an empty result for a malformed or non-JSON response.
        guard response.code != nil || response.successful != nil else {
            throw LoginFailure.invalidResponse
        }
        guard response.isAccepted else {
            throw LoginFailure.rejected(code: response.code, message: response.message)
        }
        guard let data = response.data,
              let text = data.stringValue,
              GAEnvelope.isEnvelope(text) else {
            throw LoginFailure.invalidResponse
        }
        let encrypted = GatewayResponse(
            code: response.code ?? "0",
            message: response.message,
            data: data
        )
        let decrypted: JSONValue?
        do {
            decrypted = try client.decryptedData(encrypted)
        } catch let failure as AccountGatewayFailure {
            throw LoginFailure.account(failure)
        }
        guard let object = decrypted?.objectValue else {
            throw LoginFailure.invalidResponse
        }
        guard let ssoId = object["userId"]?.stringValue, !ssoId.isEmpty else {
            throw LoginFailure.invalidCredential("userId")
        }
        guard let ssoToken = object["ssoToken"]?.stringValue, !ssoToken.isEmpty else {
            throw LoginFailure.invalidCredential("ssoToken")
        }
        return AccountLoginResult(
            ssoId: ssoId,
            ssoToken: ssoToken,
            ptToken: object["ptToken"]?.stringValue,
            gToken: object["gToken"]?.stringValue,
            beanId: object["beanId"]?.stringValue,
            nickName: object["nickName"]?.stringValue,
            securityToken: object["securityToken"]?.stringValue
        )
    }

    private func send(
        path: String,
        body: Data,
        context: AccountRequestContext
    ) async throws -> AccountRawResponse {
        do {
            return try await client.sendRaw(path: path, json: body, context: context)
        } catch let failure as AccountGatewayFailure {
            throw LoginFailure.account(failure)
        }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
