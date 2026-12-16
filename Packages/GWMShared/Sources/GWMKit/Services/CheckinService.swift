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

private struct CheckinRequestFailure: Error {
    let message: String
}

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
    /// but never bypasses an existing success or the daily attempt limit.
    @discardableResult
    public func tick(force: Bool = false) async -> (state: CheckinState, outcome: CheckinOutcome) {
        let now = clock()
        let today = CheckinSchedule.day(of: now, calendar: calendar)
        let minute = CheckinSchedule.minute(of: now, calendar: calendar)

        var state = (try? store.load()) ?? CheckinState()
        guard state.enabled || force else {
            return (state, .disabled)
        }
        guard let credentials = currentCredentials() else {
            return (state, .missingCredentials)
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

        let already = await isSignedToday(credentials)
        let outcome: CheckinOutcome
        if already {
            outcome = .alreadySigned
        } else {
            outcome = await submit(credentials)
        }
        if outcome == .signed || outcome == .alreadySigned {
            state.doneDay = today
        }
        persistProgress(state)
        record(outcome, at: now)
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

    private func isSignedToday(_ credentials: CheckinCredentials) async -> Bool {
        do {
            let root = try await post(Self.infoPath, credentials: credentials)
            guard let flag = root.objectValue?["data"]?.objectValue?["todayIsSuccessSign"] else {
                return false
            }
            switch flag {
            case let .bool(value): return value
            case let .number(value): return value == 1
            case let .string(text): return text == "1"
            default: return false
            }
        } catch {
            // A missing or unreadable query reads as "not signed yet" (§9.2).
            return false
        }
    }

    private func submit(_ credentials: CheckinCredentials) async -> CheckinOutcome {
        do {
            let root = try await post(Self.signPath, credentials: credentials)
            guard let object = root.objectValue else { return .failed("签到失败 响应非 JSON") }
            let code = Self.codeText(object["code"])
            let hasData: Bool
            switch object["data"] {
            case .none, .some(.null): hasData = false
            default: hasData = true
            }
            if Self.isSuccessCode(code), hasData { return .signed }
            let detail = object["message"]?.stringValue ?? object["description"]?.stringValue ?? ""
            let parts = ["签到失败", code ?? "", detail].filter { !$0.isEmpty }
            return .failed(parts.joined(separator: " "))
        } catch let failure as CheckinRequestFailure {
            return .failed(failure.message)
        } catch {
            return .failed("签到失败 网络请求未能完成")
        }
    }

    private func post(_ path: String, credentials: CheckinCredentials) async throws -> JSONValue {
        guard let url = URL(string: Self.baseURL + path) else {
            throw CheckinRequestFailure(message: "签到失败 地址无效")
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
        let result: (Data, HTTPURLResponse)
        do {
            result = try await transport.send(request)
        } catch {
            throw CheckinRequestFailure(message: "签到失败 网络请求未能完成")
        }
        guard (200..<300).contains(result.1.statusCode) else {
            throw CheckinRequestFailure(message: "签到失败 HTTP \(result.1.statusCode)")
        }
        do {
            return try JSONDecoder().decode(JSONValue.self, from: result.0)
        } catch {
            throw CheckinRequestFailure(message: "签到失败 响应非 JSON")
        }
    }

    static func sign(timestamp: String) -> String {
        let digest = SHA256.hash(data: Data((timestamp + appId + secret).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func codeText(_ value: JSONValue?) -> String? {
        switch value {
        case let .string(text): return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case let .number(number): return Int(exactly: number).map(String.init)
        default: return nil
        }
    }

    private static func isSuccessCode(_ code: String?) -> Bool {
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

    private func record(_ outcome: CheckinOutcome, at date: Date) {
        let result: String
        switch outcome {
        case .signed: result = "signed"
        case .alreadySigned: result = "already"
        case .failed: result = "failed"
        case .exhausted, .waiting, .disabled, .missingCredentials: result = "skipped"
        }
        try? diagnostics.append(DiagnosticEvent(ts: date.gwmMilliseconds, kind: "checkin", outcome: result))
    }
}
