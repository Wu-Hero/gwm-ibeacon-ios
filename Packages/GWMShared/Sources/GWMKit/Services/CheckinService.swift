import CryptoKit
import Foundation
import GWMCore

public struct CheckinCredentials: Sendable, Equatable {
    public let ssoId: String
    public let accessToken: String
    public let gToken: String

    public init(ssoId: String, accessToken: String, gToken: String) {
        self.ssoId = ssoId
        self.accessToken = accessToken
        self.gToken = gToken
    }
}

public enum CheckinOutcome: Sendable, Equatable {
    case signed
    case alreadySigned
    case waiting
    case exhausted
    case disabled
    case missingCredentials
    case failed(String)

    /// User-facing summary. Waiting and disabled have nothing to announce.
    public var message: String {
        switch self {
        case .signed: "签到成功"
        case .alreadySigned: "今日已签到"
        case .waiting: ""
        case .exhausted: "今日已尝试 \(CheckinService.maxTries) 次，放弃"
        case .disabled: ""
        case .missingCredentials: "未登录，跳过签到"
        case let .failed(text): text
        }
    }
}

/// Result of one HTTP call. Cancellation is preserved separately from failures so
/// a backgrounding task never triggers a blind submit or an auth-pause log.
private struct CheckinPostResult {
    let httpStatus: Int?
    let json: JSONValue?
    let transportFailed: Bool
    let cancelled: Bool

    var object: [String: JSONValue]? { json?.objectValue }
    var code: String? { CheckinService.codeText(object?["code"]) }

    var isAuthFailure: Bool {
        httpStatus == 401 || code == "401" || code == "UNAUTHORIZED"
    }

    var isSuccessEnvelope: Bool {
        guard let status = httpStatus, (200..<300).contains(status) else { return false }
        return CheckinService.isSuccessCode(code)
    }
}

private enum InfoQueryResult {
    case signed(http: Int?, code: String?)
    case notSigned
    case failed(message: String, http: Int?, code: String?, auth: Bool)
    case cancelled
}

private struct CheckinSubmitResult {
    let outcome: CheckinOutcome
    let http: Int?
    let code: String?
    let auth: Bool
    let cancelled: Bool
}

private let checkinAuthMessage = "签到授权已失效，请重新登录后再试"

/// Daily check-in against the H5 style endpoints of the interface document (§9).
/// One attempt signs at most once and never exceeds the daily attempt limit.
public actor CheckinService {
    public static let appId = "GWM-H5-110001"
    public static let secret = "8bc742859a7849ec9a924c979afa5a9a"
    public static let maxTries = 5

    static let baseURL = "https://gapp-api.gwmapp-h.com"
    static let infoPath = "/community-u/v1/app/uc/sign/info"
    static let signPath = "/community-u/v1/user/sign/sureNew"

    private let layout: StorageLayout
    private let store: CheckinStore
    private let transport: any HTTPTransporting
    private let clock: @Sendable () -> Date
    private let calendar: Calendar
    private let diagnostics: DiagnosticsLog
    private let timeout: TimeInterval
    /// In-memory pause for the rejected token. Any token rotation or login clears it.
    private var pausedAccessToken: String?

    public init(
        layout: StorageLayout, transport: any HTTPTransporting,
        clock: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .current, timeout: TimeInterval = 8
    ) {
        self.layout = layout
        self.store = CheckinStore(layout: layout)
        self.transport = DiagnosticTransport(base: transport, layout: layout, clock: clock)
        self.clock = clock
        self.calendar = calendar
        self.diagnostics = DiagnosticsLog(layout: layout, now: clock)
        self.timeout = timeout
    }

    public func state() throws -> CheckinState {
        try store.load()
    }

    /// Only the preference changes here. Progress fields stay untouched.
    @discardableResult
    public func setEnabled(_ enabled: Bool) throws -> CheckinState {
        try store.update { state in
            state.enabled = enabled
            return state
        }
    }

    public func clear() throws {
        try store.clear()
    }

    /// One scheduled pass. `force` is the manual button: it ignores the planned minute
    /// but never bypasses an existing success, an auth pause or the daily limit.
    @discardableResult
    public func tick(force: Bool = false) async -> (state: CheckinState, outcome: CheckinOutcome) {
        let now = clock()
        let today = CheckinSchedule.day(of: now, calendar: calendar)
        let minute = CheckinSchedule.minute(of: now, calendar: calendar)

        var state = (try? store.load()) ?? CheckinState()
        guard state.enabled || force else {
            return (state, .disabled)
        }

        var rolled = false
        if state.planDay != today {
            state.planDay = today
            state.planMin = CheckinSchedule.planMinute(for: today)
            state.triesDay = today
            state.tries = 0
            rolled = true
        }
        if state.triesDay != today {
            state.triesDay = today
            state.tries = 0
            rolled = true
        }

        if state.doneDay == today {
            if rolled { persistProgress(state) }
            return (state, .alreadySigned)
        }

        guard let credentials = currentCredentials() else {
            return (state, .missingCredentials)
        }

        if credentials.accessToken == pausedAccessToken {
            return (state, .failed(checkinAuthMessage))
        }

        if !force, minute < state.planMin {
            if rolled { persistProgress(state) }
            return (state, .waiting)
        }
        guard state.tries < Self.maxTries else {
            if rolled { persistProgress(state) }
            return (state, .exhausted)
        }

        state.tries += 1
        persistProgress(state)

        let query = await queryInfo(credentials)
        let outcome: CheckinOutcome
        switch query {
        case .cancelled:
            return (state, .waiting)
        case let .signed(http, code):
            outcome = .alreadySigned
            state.doneDay = today
            persistProgress(state)
            record(outcome, stage: "query", http: http, code: code, at: clock())
            return (state, outcome)
        case let .failed(message, http, code, auth):
            if auth { pausedAccessToken = credentials.accessToken }
            outcome = .failed(message)
            persistProgress(state)
            record(outcome, stage: "query", http: http, code: code, at: clock())
            return (state, outcome)
        case .notSigned:
            break
        }

        let submitted = await submit(credentials)
        if submitted.cancelled || Task.isCancelled {
            return (state, .waiting)
        }
        if submitted.auth { pausedAccessToken = credentials.accessToken }
        outcome = submitted.outcome
        if outcome == .signed || outcome == .alreadySigned {
            state.doneDay = today
        }
        persistProgress(state)
        record(outcome, stage: "submit", http: submitted.http, code: submitted.code, at: clock())
        return (state, outcome)
    }

    // MARK: - Protocol

    private func currentCredentials() -> CheckinCredentials? {
        guard let session = try? SessionStore(layout: layout).load(),
              let ssoId = session.ssoId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ssoId.isEmpty, !session.accessToken.isEmpty else { return nil }
        return CheckinCredentials(ssoId: ssoId, accessToken: session.accessToken,
                                  gToken: session.gToken ?? "")
    }

    private func queryInfo(_ credentials: CheckinCredentials) async -> InfoQueryResult {
        let response = await post(Self.infoPath, credentials: credentials)
        if response.cancelled || Task.isCancelled { return .cancelled }
        if response.isAuthFailure {
            return .failed(message: checkinAuthMessage, http: response.httpStatus,
                           code: response.code, auth: true)
        }
        guard !response.transportFailed, response.isSuccessEnvelope else {
            let message: String
            if let status = response.httpStatus, !(200..<300).contains(status) {
                message = "签到查询失败 HTTP \(status)"
            } else if response.transportFailed {
                message = "签到查询失败 网络请求未能完成"
            } else {
                message = "签到查询失败 响应异常"
            }
            return .failed(message: message, http: response.httpStatus,
                           code: response.code, auth: false)
        }
        guard let data = response.object?["data"]?.objectValue else { return .notSigned }
        switch data["todayIsSuccessSign"] {
        case .bool(true), .number(1), .string("1"):
            return .signed(http: response.httpStatus, code: response.code)
        default:
            // Per §9.2 a readable response with a missing/invalid flag is treated as unsigned.
            return .notSigned
        }
    }

    private func submit(_ credentials: CheckinCredentials) async -> CheckinSubmitResult {
        let response = await post(Self.signPath, credentials: credentials)
        if response.cancelled || Task.isCancelled {
            return CheckinSubmitResult(outcome: .waiting, http: nil, code: nil, auth: false, cancelled: true)
        }
        if response.isAuthFailure {
            return CheckinSubmitResult(outcome: .failed(checkinAuthMessage), http: response.httpStatus,
                                       code: response.code, auth: true, cancelled: false)
        }
        if response.transportFailed {
            return CheckinSubmitResult(outcome: .failed("签到失败 网络请求未能完成"), http: nil,
                                       code: nil, auth: false, cancelled: false)
        }
        guard let status = response.httpStatus, (200..<300).contains(status) else {
            let message = response.httpStatus.map { "签到失败 HTTP \($0)" } ?? "签到失败 网络请求未能完成"
            return CheckinSubmitResult(outcome: .failed(message), http: response.httpStatus,
                                       code: response.code, auth: false, cancelled: false)
        }
        guard let object = response.object else {
            return CheckinSubmitResult(outcome: .failed("签到失败 响应非 JSON"), http: response.httpStatus,
                                       code: nil, auth: false, cancelled: false)
        }
        let code = Self.codeText(object["code"])
        let hasData: Bool
        switch object["data"] {
        case .none, .some(.null): hasData = false
        default: hasData = true
        }
        if Self.isSuccessCode(code), hasData {
            return CheckinSubmitResult(outcome: .signed, http: response.httpStatus,
                                       code: code, auth: false, cancelled: false)
        }
        let detail = object["message"]?.stringValue ?? object["description"]?.stringValue ?? ""
        let parts = ["签到失败", code ?? "", detail].filter { !$0.isEmpty }
        return CheckinSubmitResult(outcome: .failed(parts.joined(separator: " ")),
                                   http: response.httpStatus, code: code, auth: false, cancelled: false)
    }

    private func post(_ path: String, credentials: CheckinCredentials) async -> CheckinPostResult {
        guard let url = URL(string: Self.baseURL + path) else {
            return CheckinPostResult(httpStatus: nil, json: nil, transportFailed: true, cancelled: false)
        }
        let timestamp = String(clock().gwmMilliseconds)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(credentials.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue(credentials.gToken, forHTTPHeaderField: "G-TOKEN")
        request.setValue(Self.appId, forHTTPHeaderField: "AppID")
        request.setValue(Self.secret, forHTTPHeaderField: "Secret")
        request.setValue("BMP", forHTTPHeaderField: "Authtype")
        request.setValue("GWM", forHTTPHeaderField: "sourceApp")
        request.setValue("H5", forHTTPHeaderField: "sourcetype")
        request.setValue(timestamp, forHTTPHeaderField: "TimeStamp")
        request.setValue(Self.sign(timestamp: timestamp), forHTTPHeaderField: "sign")
        request.setValue("okhttp/4.2.2", forHTTPHeaderField: "User-Agent")
        request.setValue("https://hippo-app-hw.gwmapp-h.com", forHTTPHeaderField: "Origin")
        request.setValue("https://hippo-app-hw.gwmapp-h.com/", forHTTPHeaderField: "Referer")
        request.httpBody = try? JSONEncoder().encode(["userId": credentials.ssoId])
        do {
            let result = try await transport.send(request)
            let json = try? JSONDecoder().decode(JSONValue.self, from: result.0)
            return CheckinPostResult(httpStatus: result.1.statusCode, json: json,
                                     transportFailed: false, cancelled: Task.isCancelled)
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
                || (error as? HTTPTransportError) == .cancelled
                || (error as? URLError)?.code == .cancelled
            return CheckinPostResult(httpStatus: nil, json: nil,
                                     transportFailed: true, cancelled: cancelled)
        }
    }

    static func sign(timestamp: String) -> String {
        let digest = SHA256.hash(data: Data((timestamp + appId + secret).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func codeText(_ value: JSONValue?) -> String? {
        switch value {
        case let .string(text): return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case let .number(number): return Int(exactly: number).map(String.init)
        default: return nil
        }
    }

    static func isSuccessCode(_ code: String?) -> Bool {
        code == "0" || code == "000000"
    }

    // MARK: - Persistence and diagnostics

    /// Copies only the progress fields; the user's switch is never written here.
    private func persistProgress(_ state: CheckinState) {
        _ = try? store.update { stored in
            stored.planDay = state.planDay
            stored.planMin = state.planMin
            stored.triesDay = state.triesDay
            stored.tries = state.tries
            stored.doneDay = state.doneDay
        }
    }

    private func record(_ outcome: CheckinOutcome, stage: String, http: Int?, code: String?, at date: Date) {
        let result: String
        switch outcome {
        case .signed: result = "signed"
        case .alreadySigned: result = "already"
        case .failed: result = "failed"
        case .exhausted, .waiting, .disabled, .missingCredentials: result = "skipped"
        }
        try? diagnostics.append(DiagnosticEvent(ts: date.gwmMilliseconds, kind: "checkin",
                                                source: stage, http: http, code: code, outcome: result))
    }
}
