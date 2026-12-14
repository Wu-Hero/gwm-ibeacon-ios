import Foundation
import GWMCore

/// What the gateway said, before any domain interpretation. `code` is kept as
/// the raw string: success codes appear both as `0` and `000000`, and business
/// codes such as `551021` must reach diagnostics unchanged.
public struct GatewayResponse: Sendable, Equatable {
    public let code: String
    public let message: String?
    public let data: JSONValue?

    public init(code: String, message: String?, data: JSONValue?) {
        self.code = code
        self.message = message
        self.data = data
    }

    /// All-zero codes are acceptance, never proof that the vehicle acted.
    public var isAccepted: Bool { Self.isSuccessCode(code) }

    public static func isSuccessCode(_ code: String) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.allSatisfy { $0 == "0" }
    }

    /// `data` is sometimes an object and sometimes a JSON string; both are
    /// supported and neither is re-serialised before use.
    public var decodedData: JSONValue? { data?.decodedJSONValue }
}

/// Errors keep their layer: transport and HTTP evidence stay separate from a
/// business code, and none of them is translated into a vehicle fact here.
public enum GatewayFailure: Error, Sendable, Equatable {
    case invalidURL
    case invalidBodyEncoding
    case transport(HTTPTransportError)
    case httpStatus(Int)
    case invalidEnvelope
    case business(code: String, message: String?)
}

/// Signs and sends one logical request, then decodes the envelope. Retries,
/// credential refresh and command pacing belong to the services above.
public struct GatewayClient: Sendable {
    public typealias BaseURLProvider = @Sendable (GatewayHost) -> String
    public typealias DateProvider = @Sendable () -> Date
    public typealias NonceSeedProvider = @Sendable () -> String

    private let transport: any HTTPTransporting
    private let credentials: SigningCredentials
    private let baseURL: BaseURLProvider
    private let clock: DateProvider
    private let nonceSeed: NonceSeedProvider
    private let defaultTimeout: TimeInterval

    public init(
        transport: any HTTPTransporting,
        credentials: SigningCredentials,
        baseURL: @escaping BaseURLProvider = { $0.defaultBaseURL },
        clock: @escaping DateProvider = { Date() },
        nonceSeed: @escaping NonceSeedProvider = {
            String(format: "%015d", Int.random(in: 0..<1_000_000_000_000_000))
        },
        defaultTimeout: TimeInterval = 8
    ) {
        self.transport = transport
        self.credentials = credentials
        self.baseURL = baseURL
        self.clock = clock
        self.nonceSeed = nonceSeed
        self.defaultTimeout = defaultTimeout
    }

    public func send(
        _ request: GatewayRequest,
        session: SessionHeaders,
        timeout: TimeInterval? = nil
    ) async throws -> GatewayResponse {
        let urlRequest = try makeURLRequest(
            request,
            session: session,
            timeout: timeout ?? defaultTimeout
        )
        let data: Data
        let http: HTTPURLResponse
        do {
            let result = try await transport.send(urlRequest)
            data = result.0
            http = result.1
        } catch let error as HTTPTransportError {
            throw GatewayFailure.transport(error)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw GatewayFailure.httpStatus(http.statusCode)
        }
        return try Self.decode(data)
    }

    /// Builds the exact request that will be sent, so tests can assert URL,
    /// headers and body without any network involved.
    func makeURLRequest(
        _ request: GatewayRequest,
        session: SessionHeaders,
        timeout: TimeInterval
    ) throws -> URLRequest {
        guard let url = URL(string: baseURL(request.host) + request.path + Self.querySuffix(request.rawQuery)) else {
            throw GatewayFailure.invalidURL
        }

        var headers = CommonHeaders.business(
            session: session,
            requiresSecurityToken: request.requiresSecurityToken
        )
        if request.body != nil {
            headers["Content-Type"] = "application/json; charset=utf-8"
        }

        if let gateway = request.gateway {
            let timestampMs = String(Int64((clock().timeIntervalSince1970 * 1000).rounded()))
            let nonce = RequestSigner.nonce(seed: nonceSeed())
            let tail: String
            switch request.method {
            case "GET":
                tail = request.rawQuery
            default:
                guard let body = request.body,
                      let bodyText = String(data: body, encoding: .utf8) else {
                    throw GatewayFailure.invalidBodyEncoding
                }
                tail = "json=" + bodyText
            }
            let signatureHeaders = RequestSigner.headers(
                method: request.method,
                path: request.path,
                tail: tail,
                gateway: gateway,
                credentials: credentials,
                timestampMs: timestampMs,
                nonce: nonce
            )
            headers.merge(signatureHeaders) { _, signing in signing }
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = timeout
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (field, value) in headers {
            urlRequest.setValue(value, forHTTPHeaderField: field)
        }
        return urlRequest
    }

    private static func querySuffix(_ rawQuery: String) -> String {
        rawQuery.isEmpty ? "" : "?" + rawQuery
    }

    static func decode(_ data: Data) throws -> GatewayResponse {
        guard let value = try? JSONValue.from(data: data),
              let object = value.objectValue else {
            throw GatewayFailure.invalidEnvelope
        }
        let code = codeString(object["code"]) ?? codeString(object["status"])
        guard let code else { throw GatewayFailure.invalidEnvelope }
        let message = object["message"]?.stringValue
            ?? object["msg"]?.stringValue
            ?? object["description"]?.stringValue
        let response = GatewayResponse(code: code, message: message, data: object["data"])
        if !response.isAccepted {
            throw GatewayFailure.business(code: code, message: message)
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
            return Int(exactly: number).map { String($0) }
        default:
            return nil
        }
    }
}
