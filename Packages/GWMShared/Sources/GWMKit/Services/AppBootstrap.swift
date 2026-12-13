import Foundation
import GWMCore

public enum BootstrapFailure: Error, LocalizedError, Sendable, Equatable {
    case configuration, protectedData, migrationRequired, container, corrupt, unavailable

    public var errorDescription: String? {
        switch self {
        case .configuration: "尚未配置车辆服务，请使用已配置的个人构建。"
        case .protectedData: "请先解锁设备，再重试。"
        case .migrationRequired: "请打开主 App 完成车辆数据更新。"
        case .container: "无法访问共享空间，请检查主 App 与小组件的签名及 App Group。"
        case .corrupt: "车辆数据无法读取，已暂停控制。请检查数据后重试。"
        case .unavailable: "车辆服务暂不可用，请稍后重试。"
        }
    }

    static func mapped(_ error: Error) -> Self {
        if let posix = error as? POSIXError, [.EACCES, .EPERM].contains(posix.code) { return .protectedData }
        switch error {
        case let failure as BootstrapFailure: return failure
        case StorageError.protectedData, CocoaError.fileReadNoPermission, CocoaError.fileWriteNoPermission: return .protectedData
        case StorageError.migrationRequired: return .migrationRequired
        case StorageError.missingContainer: return .container
        case StorageError.corruptedFile: return .corrupt
        case VehicleServiceFailure.missingConfiguration: return .configuration
        default: return .unavailable
        }
    }
}

struct RuntimeConfiguration: Sendable {
    let group: String
    let signing: SigningCredentials
    let account: AccountCredentials?
    let deviceToken: String?
    let control: String?

    init(_ values: [String: String]) throws {
        func value(_ key: String) -> String? {
            guard let raw = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty, !raw.hasPrefix("$("), !raw.hasPrefix("$" + "{") else { return nil }
            return raw
        }
        guard let group = value("GWMGroupID"), let key = value("GWMBusinessKey"),
              let secret = value("GWMBusinessSecret") else { throw BootstrapFailure.configuration }
        self.group = group
        signing = SigningCredentials(appKey: key, authSecret: secret)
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
}

public enum AppBootstrap {
    public enum Role: Sendable { case app, widget }

    public static func live(_ role: Role) async throws -> VehicleRuntime {
        do {
            let values = Bundle.main.infoDictionary?.compactMapValues { $0 as? String } ?? [:]
            let config = try RuntimeConfiguration(values)
            let layout = try StorageLayout.appGroup(config.group)
            return try await prepare(role, config: config, db: AtomicJSONStore(layout: layout), transport: URLSessionTransport())
        } catch { throw BootstrapFailure.mapped(error) }
    }

    static func prepare(
        _ role: Role, config: RuntimeConfiguration, db: AtomicJSONStore, transport: any HTTPTransporting,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> VehicleRuntime {
        do {
            let device = try db.transaction { files -> String in
                let session = try files.session()
                if let session, session.schemaVersion != 1 { throw BootstrapFailure.migrationRequired }
                if role == .widget, let session, session.isActive,
                   session.identityEpoch.isEmpty || session.vin.map({ VehicleIdentity.normalizedVIN($0) != $0 }) == true {
                    throw BootstrapFailure.migrationRequired
                }
                try files.prepareVehicleState(role: role)
                let deviceFile = "installation.json"
                let installed = try files.load(String.self, from: deviceFile)
                let existing = session?.deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
                if let installed, installed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw BootstrapFailure.corrupt
                }
                if let session, session.isActive, existing?.isEmpty != false { throw BootstrapFailure.corrupt }
                let identifier = [existing, installed].compactMap { $0 }.first { !$0.isEmpty }
                if role == .widget {
                    guard let identifier else { throw BootstrapFailure.migrationRequired }
                    return identifier
                }
                let id = identifier ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                if installed != id { try files.save(id, to: deviceFile) }
                return id
            }
            let service = try VehicleService(
                layout: db.layout, transport: transport, account: role == .app ? config.account : nil,
                signing: config.signing, deviceId: device, securityCredential: { _ in config.control }, clock: clock
            )
            if role == .app { try await service.prepareApp() }
            let observations = VehicleObservationService(layout: db.layout, clock: clock)
            return VehicleRuntime(
                service: service, role: role,
                canLogin: role == .app && config.account != nil && config.deviceToken != nil,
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
    public let canLogin: Bool
    public let canControl: Bool
    public let observations: VehicleObservationService
    public let polling: PollingCoordinator
    let deviceToken: String?
    let clock: @Sendable () -> Date

    public func login(phone: String, code: String) async throws -> VehicleChoices {
        guard canLogin, let deviceToken else { throw BootstrapFailure.configuration }
        return try await service.login(phone: phone, code: code, deviceToken: deviceToken)
    }
}
