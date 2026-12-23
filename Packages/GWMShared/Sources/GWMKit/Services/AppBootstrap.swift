import Foundation
import GWMCore

public enum BootstrapFailure: Error, LocalizedError, Sendable, Equatable {
    case configuration, protectedData, migrationRequired, container, noCommonGroup, corrupt, unavailable

    public var errorDescription: String? {
        switch self {
        case .configuration: "当前安装包缺少所需的服务参数。"
        case .protectedData: "请先解锁设备，再重试。"
        case .migrationRequired: "请打开主 App 完成车辆数据更新。"
        case .container: "无法访问共享空间，请检查主 App 与小组件的签名及 App Group。"
        case .noCommonGroup: "无法确认共同授权。请用同一团队为主 App 和小组件启用相同的 App Group 后重新签名。"
        case .corrupt: "车辆数据无法读取，已暂停控制。请检查数据后重试。"
        case .unavailable: "车辆服务暂不可用，请稍后重试。"
        }
    }

    static func mapped(_ error: Error) -> Self {
        if let posix = error as? POSIXError, [.EACCES, .EPERM].contains(posix.code) { return .protectedData }
        switch error {
        case let failure as BootstrapFailure: return failure
        case let failure as SharedContainer.Failure: return mapped(failure.reason)
        case StorageError.protectedData, CocoaError.fileReadNoPermission, CocoaError.fileWriteNoPermission: return .protectedData
        case StorageError.migrationRequired: return .migrationRequired
        case StorageError.missingContainer: return .container
        case StorageError.noCommonGroup: return .noCommonGroup
        case StorageError.corruptedFile: return .corrupt
        case VehicleServiceFailure.missingConfiguration: return .configuration
        default: return .unavailable
        }
    }
}

struct RuntimeConfiguration: Sendable {
    let group: String
    let signing: SigningCredentials?
    let account: AccountCredentials?
    let deviceToken: String?
    let control: String?

    init(_ values: [String: String]) throws {
        func value(_ key: String) -> String? {
            guard let raw = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty, !raw.hasPrefix("$("), !raw.hasPrefix("$" + "{"),
                  !raw.hasPrefix("<") else { return nil }
            return raw
        }
        guard let group = value("GWMGroupID") else { throw BootstrapFailure.configuration }
        self.group = group
        if let key = value("GWMBusinessKey"), let secret = value("GWMBusinessSecret") {
            signing = SigningCredentials(appKey: key, authSecret: secret)
        } else {
            signing = nil
        }
        if let short = value("GWMAccountSecret32"), short.count == 32,
           let long = value("GWMAccountSecret36"), long.count == 36,
           let password = value("GWMAccountPassword") {
            account = AccountCredentials(secret32: short, secret36: long, aesPassword: password)
        } else {
            account = nil
        }
        deviceToken = value("GWMDeviceToken")
        control = value("GWMControlCredential")
    }

    var loginIssue: String? {
        if account == nil { return "此安装包缺少短信服务参数，暂时无法获取验证码。" }
        if signing == nil { return "此安装包缺少车辆查询服务参数，收到验证码后也无法完成登录。" }
        if deviceToken == nil { return "此安装包缺少设备令牌，收到验证码后也无法完成登录。" }
        return nil
    }
}

/// Local state survives a build change even if the new installation cannot go online.
public struct ApplicationAccess: Sendable {
    public let runtime: VehicleRuntime?
    public let observations: VehicleObservationService
    public let loginIssue: String?
    fileprivate let sms: LoginService?
    public var canRequestCode: Bool { sms != nil }
    public var isStandalone: Bool { observations.store.db.layout.isStandalone }

    public func requestCode(phone: String) async throws {
        guard let sms else { throw BootstrapFailure.configuration }
        try await sms.requestCode(phone: phone)
    }

    public func signOut() async throws {
        let layout = observations.store.db.layout
        let store = SessionStore(layout: layout)
        _ = try await SessionIdentityService(store: store).signOut()
        try? CheckinStore(layout: layout).clear()
    }
}

public enum AppBootstrap {
    public enum Role: Sendable { case app, widget }

    public static func application(protectedDataAvailable: Bool) async throws -> ApplicationAccess {
        do {
            let config = try configuration()
            let layout = try storage(.app, config: config, available: protectedDataAvailable)
            return try await application(config: config, db: AtomicJSONStore(layout: layout), transport: URLSessionTransport())
        } catch { throw BootstrapFailure.mapped(error) }
    }

    /// Resolve app storage for check-in without constructing a vehicle runtime.
    public static func applicationLayout(protectedDataAvailable: Bool) throws -> StorageLayout {
        do {
            let config = try configuration()
            return try storage(.app, config: config, available: protectedDataAvailable)
        } catch {
            throw BootstrapFailure.mapped(error)
        }
    }

    static func application(config: RuntimeConfiguration, db: AtomicJSONStore,
                            transport: any HTTPTransporting) async throws -> ApplicationAccess {
        if config.signing == nil {
            let device = try install(.app, db: db).id
            let lifecycle = SessionIdentityService(store: SessionStore(layout: db.layout))
            _ = try await lifecycle.restore()
            // SMS delivery uses only the account gateway and this installation's identity.
            let sms = config.account.map { credentials in
                let traced = DiagnosticTransport(base: transport, layout: db.layout, clock: { Date() })
                return LoginService(
                    client: AccountGatewayClient(
                        transport: traced, credentials: credentials, deviceId: { device }
                    ),
                    layout: db.layout
                )
            }
            return ApplicationAccess(runtime: nil, observations: VehicleObservationService(layout: db.layout),
                                     loginIssue: config.loginIssue, sms: sms)
        }
        let runtime = try await prepare(.app, config: config, db: db, transport: transport)
        return ApplicationAccess(runtime: runtime, observations: runtime.observations,
                                 loginIssue: config.loginIssue, sms: runtime.service.loginService)
    }

    private static func configuration() throws -> RuntimeConfiguration {
        try RuntimeConfiguration(Bundle.main.infoDictionary?.compactMapValues { $0 as? String } ?? [:])
    }

    private static func storage(_ role: Role, config: RuntimeConfiguration, available: Bool) throws -> StorageLayout {
        try StorageSelection.resolve(role, group: config.group, protectedDataAvailable: available,
            privateRoot: URL.applicationSupportDirectory.appendingPathComponent("VehicleStore", isDirectory: true),
            onTransfer: { WidgetReload.request() },
            resolveGroup: { try SharedContainer.resolve(configured: $0, main: .main, role: role) })
    }

    public static func live(_ role: Role) async throws -> VehicleRuntime {
        do {
            let config = try configuration()
            let layout = try storage(role, config: config, available: true)
            return try await prepare(role, config: config, db: AtomicJSONStore(layout: layout), transport: URLSessionTransport())
        } catch { throw BootstrapFailure.mapped(error) }
    }

    private static func install(_ role: Role, db: AtomicJSONStore) throws -> (id: String, stamp: WidgetReadReceipt?) {
        guard role == .app || !db.layout.isStandalone else { throw BootstrapFailure.container }
        return try db.transaction { files in
            let session = try files.session()
            if let session, session.schemaVersion != 1 { throw BootstrapFailure.migrationRequired }
            if role == .widget, let session, session.isActive,
               session.identityEpoch.isEmpty || session.vin.map({ VehicleIdentity.normalizedVIN($0) != $0 }) == true {
                throw BootstrapFailure.migrationRequired
            }
            try files.prepareVehicleState(role: role)
            let deviceFile = StorageSelection.installation
            let installed = try files.load(String.self, from: deviceFile)
            let existing = session?.deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
            if let installed, installed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw BootstrapFailure.corrupt
            }
            if let session, session.isActive, existing?.isEmpty != false { throw BootstrapFailure.corrupt }
            let identifier = [existing, installed].compactMap { $0 }.first { !$0.isEmpty }
            if role == .widget {
                guard let identifier else { throw BootstrapFailure.migrationRequired }
                let stamp = installed == identifier ? (try? WidgetReadReceipt(files)) : nil
                return (identifier, stamp)
            }
            let id = identifier ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            if installed != id {
                if !files.layout.isStandalone { try files.remove(WidgetReadReceipt.file) }
                try files.save(id, to: deviceFile)
            }
            return (id, files.layout.isStandalone ? nil : (try? WidgetReadReceipt(files)))
        }
    }

    static func prepare(
        _ role: Role, config: RuntimeConfiguration, db: AtomicJSONStore, transport: any HTTPTransporting,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> VehicleRuntime {
        do {
            let installation = try install(role, db: db)
            guard let signing = config.signing else { throw BootstrapFailure.configuration }
            let traced = DiagnosticTransport(base: transport, layout: db.layout, clock: clock)
            let service = try VehicleService(
                layout: db.layout, transport: traced, account: role == .app ? config.account : nil,
                signing: signing, deviceId: installation.id, securityCredential: { _ in config.control }, clock: clock
            )
            if role == .app { try await service.prepareApp() }
            let observations = VehicleObservationService(layout: db.layout, clock: clock)
            return VehicleRuntime(
                service: service, role: role, installationStamp: installation.stamp,
                canLogin: role == .app && config.loginIssue == nil,
                canControl: config.control != nil, observations: observations,
                polling: PollingCoordinator(service: service, observations: observations),
                deviceToken: role == .app ? config.deviceToken : nil, clock: clock
            )
        } catch { throw BootstrapFailure.mapped(error) }
    }
}

extension AtomicJSONStore {
    /// A surviving legacy file means a previous migration did not finish.
    /// Hold the shared lock until validation and keep both copies on disagreement.
    func prepareVehicleState(role: AppBootstrap.Role) throws {
        let old = CommandLedgerStore.legacyName
        let new = CommandLedgerStore.fileName
        let existing = try load(CommandLedger.self, from: new)
        guard let legacy = try load(CommandLedger.self, from: old) else { return }
        guard role == .app else { throw StorageError.migrationRequired }
        if let existing {
            guard existing == legacy else { throw StorageError.corruptedFile(new) }
        } else {
            try save(legacy, to: new)
        }
        guard try load(CommandLedger.self, from: new) == legacy else { throw StorageError.corruptedFile(new) }
        try remove(old)
    }
}

public struct VehicleRuntime: Sendable {
    public let service: VehicleService
    let role: AppBootstrap.Role
    let installationStamp: WidgetReadReceipt?
    public let canLogin: Bool
    public let canControl: Bool
    public let observations: VehicleObservationService
    public let polling: PollingCoordinator
    let deviceToken: String?
    let clock: @Sendable () -> Date

    /// Where this installation shares state and why that name was chosen.
    public var sharedGroup: String? { observations.store.db.layout.group }
    public var sharedGroupSource: GroupSource? { observations.store.db.layout.groupSource }
    public var containerReport: ContainerReport? { observations.store.db.layout.report }
    public func login(phone: String, code: String) async throws -> VehicleChoices {
        guard canLogin, let deviceToken else { throw BootstrapFailure.configuration }
        return try await service.login(phone: phone, code: code, deviceToken: deviceToken)
    }
}

public enum WidgetSharingStatus: Sendable, Equatable {
    case standalone, noCommonGroup, hostOnly, connected, protectedData, migrationRequired, unavailable
}

extension VehicleRuntime {
    /// A status check reads only the transfer fence, file metadata and optional receipt.
    public func widgetSharingStatus(protectedDataAvailable: Bool = true) async -> WidgetSharingStatus {
        guard protectedDataAvailable else { return .protectedData }
        let db = observations.store.db
        switch db.layout.location {
        case .standalone: return .standalone
        case .noCommonGroup: return .noCommonGroup
        case .shared: break
        }
        do {
            return try db.transaction { files in
                guard let installationStamp, try WidgetReadReceipt(files) == installationStamp else { return .hostOnly }
                return try installationStamp.isRecorded(in: files) ? .connected : .hostOnly
            }
        } catch {
            switch BootstrapFailure.mapped(error) {
            case .protectedData: return .protectedData
            case .migrationRequired: return .migrationRequired
            default: return .unavailable
            }
        }
    }

    /// Only a successful, non-preview provider read can acknowledge this installation.
    /// Failure to persist this optional receipt must never hide a valid snapshot.
    public func readForWidgetProvider(timeline: Bool, started: Date? = nil) async throws -> WidgetSnapshot {
        #if os(iOS)
        return try await readForWidgetProvider(timeline: timeline, started: started) { try await $0.reverseGeocode() }
        #else
        return try await readForWidgetProvider(timeline: timeline, started: started, geocode: nil)
        #endif
    }

    func readForWidgetProvider(timeline: Bool, started: Date? = nil, geocode: AddressLookup?) async throws -> WidgetSnapshot {
        guard role == .widget else { throw BootstrapFailure.configuration }
        if timeline {
            let deadline = (started ?? clock()).gwmMilliseconds + CommandReconciler.requestTimeoutMs
            let owner: ProjectionIdentity?
            do { owner = try await service.refreshTimelineIfNeeded(deadlineMs: deadline) }
            catch { throw BootstrapFailure.mapped(error) }
            // Never borrow time from the status read. Leave room for the final local snapshot.
            if let owner, let geocode, !Task.isCancelled, clock().gwmMilliseconds < deadline - 100 {
                _ = try? await observations.resolveAddress(identity: owner, deadlineMs: deadline - 100, geocode: geocode)
            }
        }
        // A timeline or account transition may have changed the store during the request.
        let snapshot = try await widgetSnapshot(allowDueReadback: false)
        guard !Task.isCancelled, let installationStamp else { return snapshot }
        try? observations.store.db.transaction { files in
            guard try WidgetReadReceipt(files) == installationStamp,
                  try !installationStamp.isRecorded(in: files) else { return }
            try files.save(installationStamp, to: WidgetReadReceipt.file)
        }
        return snapshot
    }
}
