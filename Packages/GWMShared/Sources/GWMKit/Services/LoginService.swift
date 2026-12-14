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
    /// Every bounded signing attempt was refused with `4001` / `serverSign`.
    case signRetriesExhausted(attempts: Int)
    case account(AccountGatewayFailure)
    case invalidCredential(String)
    case invalidResponse
}

/// SMS code request and SMS login. Both bodies are `G_A`-encrypted inside the
/// account gateway client; this service only owns the JSON, the bounded signing
/// retries and the response interpretation (§7.1, §7.2).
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

    private enum SignOutcome: String {
        case signGlitch, signExhausted, ok
    }

    /// Why a login response could not be turned into an account object.
    private enum FormatOutcome: String {
        case ok, nonEnvelope, decryptFailed, missingUserId, missingSsoToken
    }


    private let client: AccountGatewayClient
    private let maxSignAttempts: Int
    private let retryDelay: TimeInterval
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let clock: @Sendable () -> Date
    private let diagnostics: DiagnosticsLog?

    public init(
        client: AccountGatewayClient,
        layout: StorageLayout? = nil,
        maxSignAttempts: Int = 8,
        retryDelay: TimeInterval = 0.15,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.maxSignAttempts = max(1, maxSignAttempts)
        self.retryDelay = max(0, retryDelay)
        self.sleep = sleep
        self.clock = clock
        self.diagnostics = layout.map { DiagnosticsLog(layout: $0, now: clock) }
    }

    public func requestCode(
        phone: String,
        context: AccountRequestContext = AccountRequestContext()
    ) async throws {
        guard !phone.isEmpty else { throw LoginFailure.invalidCredential("phone") }
        let body = try Self.encode(CodeBody(flag: "LOGIN", phone: phone))
        _ = try await send(
            path: Self.sendCodePath,
            body: body,
            context: context,
            requiresIdentifiableResult: false
        )
    }

    public func login(
        phone: String,
        code: String,
        deviceToken: String,
        context: AccountRequestContext = AccountRequestContext()
    ) async throws -> AccountLoginResult {
        recordKeyFingerprints()
        let body = try Self.encode(
            LoginBody(code: code, deviceToken: deviceToken, phone: phone)
        )
        let response = try await send(
            path: Self.smsLoginPath,
            body: body,
            context: context,
            requiresIdentifiableResult: true
        )
        guard let data = response.data else {
            recordFormat(.nonEnvelope, envelope: nil, code: response.code)
            throw LoginFailure.invalidResponse
        }
        let keyId = data.stringValue.flatMap { GAEnvelope.keyId(in: $0) }
        let encrypted = GatewayResponse(
            code: response.code ?? "0",
            message: response.message,
            data: data
        )
        let decrypted: JSONValue?
        do {
            decrypted = try client.decryptedData(encrypted)
        } catch let failure as AccountGatewayFailure {
            recordFormat(.decryptFailed, envelope: keyId, code: response.code)
            throw LoginFailure.account(failure)
        }
        guard let object = decrypted?.objectValue else {
            recordFormat(.nonEnvelope, envelope: keyId, code: response.code)
            throw LoginFailure.invalidResponse
        }
        guard let ssoId = object["userId"]?.stringValue, !ssoId.isEmpty else {
            recordFormat(.missingUserId, envelope: keyId, code: response.code)
            throw LoginFailure.invalidCredential("userId")
        }
        guard let ssoToken = object["ssoToken"]?.stringValue, !ssoToken.isEmpty else {
            recordFormat(.missingSsoToken, envelope: keyId, code: response.code)
            throw LoginFailure.invalidCredential("ssoToken")
        }
        recordFormat(.ok, envelope: keyId, code: response.code)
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

    /// A signature refusal is regenerated and retried a bounded number of times,
    /// as §7.1/§7.2 require: each attempt carries a fresh timestamp and salt.
    private func send(
        path: String,
        body: Data,
        context: AccountRequestContext,
        requiresIdentifiableResult: Bool
    ) async throws -> AccountRawResponse {
        var attempt = 1
        while true {
            try Task.checkCancellation()
            let response: AccountRawResponse
            do {
                response = try await client.sendRaw(path: path, json: body, context: context)
            } catch let failure as AccountGatewayFailure {
                throw LoginFailure.account(failure)
            }
            // sendRaw also returns an empty result for a malformed or non-JSON response.
            if requiresIdentifiableResult, response.code == nil, response.successful == nil {
                throw LoginFailure.invalidResponse
            }
            if response.isAccepted {
                record(.ok, attempts: attempt, skew: response.serverSkewSeconds, code: nil)
                return response
            }
            let message = response.message ?? ""
            let signGlitch = response.code == "4001" || message.contains("serverSign")
            guard signGlitch else {
                throw LoginFailure.rejected(code: response.code, message: response.message)
            }
            guard attempt < maxSignAttempts else {
                record(.signExhausted, attempts: attempt,
                       skew: response.serverSkewSeconds, code: response.code)
                throw LoginFailure.signRetriesExhausted(attempts: attempt)
            }
            record(.signGlitch, attempts: attempt,
                   skew: response.serverSkewSeconds, code: response.code)
            attempt += 1
            await sleep(retryDelay)
        }
    }

    /// Local-only trace: outcome, attempt count, a digit-only code and the clock
    /// skew. Server text, credentials and account fields never reach the log.
    private func record(_ outcome: SignOutcome, attempts: Int, skew: Int?, code: String?) {
        guard let diagnostics else { return }
        try? diagnostics.append(DiagnosticEvent(
            ts: clock().gwmMilliseconds,
            kind: "loginSign",
            http: 200,
            code: code.flatMap(Self.digitCode),
            latencyMs: skew.map(abs),
            outcome: outcome.rawValue,
            version: attempts
        ))
    }

    /// Distinguishes a malformed login response by shape only; payload values,
    /// field contents and server text never reach the log.
    private func recordFormat(_ outcome: FormatOutcome, envelope: Int?, code: String?) {
        guard let diagnostics else { return }
        try? diagnostics.append(DiagnosticEvent(
            ts: clock().gwmMilliseconds,
            kind: "loginFormat",
            http: 200,
            code: code.flatMap(Self.digitCode),
            outcome: outcome.rawValue,
            version: envelope.flatMap { (0...16).contains($0) ? $0 : nil }
        ))
    }


    /// One-time fingerprint per build-time material, so a wrong injection can be
    /// told apart from a clock or gateway problem without storing the secrets.
    private func recordKeyFingerprints() {
        guard let diagnostics else { return }
        let instant = clock().gwmMilliseconds
        for material in client.materialFingerprints {
            try? diagnostics.append(DiagnosticEvent(
                ts: instant, kind: "signKeys", source: material.value, outcome: material.label
            ))
        }
    }

    static func digitCode(_ value: String) -> String? {
        guard (1...6).contains(value.count),
              value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return value
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
