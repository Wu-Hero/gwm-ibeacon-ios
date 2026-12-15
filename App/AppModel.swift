import Foundation
import GWMCore
import GWMKit
import Observation

enum AppTab: Hashable {
    case vehicle, control, settings

    init?(url: URL) {
        guard url.absoluteString == "gwmibeacon://vehicle" else { return nil }
        self = .vehicle
    }
}

@MainActor @Observable
final class AppModel {
    private(set) var tab: AppTab = .vehicle
    private(set) var foreground = false
    private(set) var prepared = false
    private(set) var startupFailure: String?
    private(set) var activity: AccountActivity?
    private(set) var accountError: String?
    private(set) var cooldown = CodeCooldown()
    private(set) var choices: VehicleChoices?
    private(set) var choosingVehicle = false
    private(set) var screen: VehicleScreen?
    private(set) var refreshError: String?
    private(set) var sending: VehicleCommand?
    private(set) var confirmation: ControlRequest?
    private(set) var receipt: String?
    @ObservationIgnored private var trackedOperations = Set<String>()
    @ObservationIgnored private var uncertainReceiptID: String?
    private(set) var checkingDirection: DirectionRefresh?
    private(set) var imageRevision = 0
    let parking = VehicleParking()

    private let bootstrap: @MainActor () async throws -> AppServices
    private let widgets: WidgetUpdates
    private let now: @MainActor () -> Date
    private let polling = VehiclePolling()
    private let addresses = VehicleAddresses()
    private var services: AppServices?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var accountTask: Task<Void, Never>?
    @ObservationIgnored private var interruptedWrite: Task<Void, Never>?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var readAgain = false
    @ObservationIgnored private var commandTask: Task<Void, Never>?

    var session: VehicleSession { screen?.session ?? .signedOut }
    var identity: ProjectionIdentity? {
        guard case let .ready(identity) = session else { return nil }
        return identity
    }
    var canRequestCode: Bool { services?.canRequestCode == true }
    var canLogin: Bool { services?.canLogin == true }
    var canControl: Bool { services?.canControl == true }
    var runtime: VehicleRuntime? { services?.runtime }
    var loginIssue: String? { services?.loginIssue }
    var isStandalone: Bool { services?.isStandalone == true }
    var canQuery: Bool { services?.canQuery == true }

    func artwork(_ kind: VehicleArtworkKind, for owner: ProjectionIdentity) async -> Data? {
        guard let runtime, identity == owner else { return nil }
        let result = try? await runtime.artwork(kind, for: owner)
        guard !Task.isCancelled, identity == owner else { return nil }
        return result
    }

    func artworkChanged() {
        imageRevision &+= 1
        if !isStandalone { widgets.observe(screen, force: true) }
    }
    var available: Bool { foreground && prepared && startupFailure == nil && activity == nil }

    init(
        bootstrap: @escaping @MainActor () async throws -> AppServices,
        widgets: WidgetUpdates, now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.bootstrap = bootstrap
        self.widgets = widgets
        self.now = now
    }

    func setForeground(_ active: Bool) {
        guard active != foreground else { return }
        foreground = active
        if active {
            restore()
        } else {
            if activity == .signingOut || activity == .selecting { interruptedWrite = accountTask }
            accountTask?.cancel()
            accountTask = nil
            activity = nil
            suspendWork()
            widgets.flush()
        }
    }

    func restore() {
        guard foreground, activity == nil else { return }
        startupFailure = nil
        run(.restoring) { [weak self] services in
            // A local transaction may already be committing despite cancellation.
            await self?.interruptedWrite?.value
            try Task.checkCancellation()
            self?.interruptedWrite = nil
            let current = try await services.current()
            try Task.checkCancellation()
            self?.install(current)
        }
    }

    func open(_ url: URL) {
        guard let destination = AppTab(url: url) else { return }
        if choosingVehicle, activity == nil { closePicker() }
        selectTab(destination)
    }

    func selectTab(_ value: AppTab) {
        guard tab != value else { return }
        tab = value
        checkingDirection = nil
        confirmation = nil
        updatePolling()
    }

    func requestCode(phone: String) {
        guard available, session == .signedOut, cooldown.secondsLeft(at: now()) == 0 else { return }
        guard canRequestCode else { accountError = loginIssue ?? BootstrapFailure.configuration.localizedDescription; return }
        if let invalid = LoginField.invalid(phone: phone) { accountError = invalid.message; return }
        run(.requestingCode) { [weak self] services in
            try await services.requestCode(phone)
            try Task.checkCancellation()
            guard let self else { return }
            cooldown.start(at: now())
        }
    }

    func login(phone: String, code: String) {
        guard available, session == .signedOut else { return }
        guard canLogin else { accountError = loginIssue ?? BootstrapFailure.configuration.localizedDescription; return }
        if let invalid = LoginField.invalid(phone: phone, code: code) { accountError = invalid.message; return }
        run(.loggingIn) { [weak self] services in
            let result = try await services.login(phone, code)
            try Task.checkCancellation()
            try await self?.reloadSession(services, choices: result, forceWidget: true)
        }
    }

    func loadVehicles() {
        guard available, session != .signedOut else { return }
        guard canQuery else { accountError = "当前安装包未配置车辆查询，无法更新车辆列表。"; return }
        if identity != nil { choosingVehicle = true }
        choices = nil
        run(.loadingVehicles) { [weak self] services in
            let result = try await services.loadVehicles()
            try Task.checkCancellation()
            try await self?.reloadSession(services, choices: result)
        }
    }

    func choose(_ vehicle: VehicleSummary, from list: VehicleChoices) {
        guard available, choices == list, list.vehicles.contains(vehicle),
              choosingVehicle || session == .needsVehicle else { return }
        run(.selecting) { [weak self] services in
            let selected = try await services.select(vehicle.vin, list)
            try Task.checkCancellation()
            try await self?.reloadSession(services, expected: selected, forceWidget: true)
            self?.choosingVehicle = false
            self?.choices = nil
            self?.tab = .vehicle
        }
    }

    func closePicker() {
        guard choosingVehicle, activity == nil else { return }
        choosingVehicle = false
        choices = nil
        accountError = nil
        updatePolling()
    }

    func signOut() {
        guard available, session != .signedOut else { return }
        run(.signingOut) { [weak self] services in
            try await services.signOut()
            try Task.checkCancellation()
            self?.install(nil, forceWidget: true)
        }
    }

    // Session-changing operations are exclusive. Only their authoritative local read can replace an identity.
    private func run(
        _ operation: AccountActivity,
        action: @escaping @MainActor (AppServices) async throws -> Void
    ) {
        suspendWork()
        activity = operation
        accountError = nil
        let ticket = generation
        accountTask = Task { [weak self] in
            guard let self, valid(ticket) else { return }
            do {
                if services == nil {
                    let created = try await bootstrap()
                    guard valid(ticket) else { return }
                    services = created
                }
                if let services { try await action(services) }
            } catch {
                guard valid(ticket) else { return }
                await recover(error, during: operation)
            }
            guard valid(ticket) else { return }
            activity = nil
            accountTask = nil
            guard startupFailure == nil else { return }
            if operation == .restoring, session == .needsVehicle, choices == nil {
                loadVehicles()
            } else {
                resumeWork()
            }
        }
    }

    private func reloadSession(
        _ services: AppServices, choices list: VehicleChoices? = nil,
        expected: ProjectionIdentity? = nil, forceWidget: Bool = false
    ) async throws {
        let current = try await services.current()
        try Task.checkCancellation()
        if let selected = expected ?? list?.selected, current.session != .ready(selected) {
            throw SessionIdentityFailure.stale
        }
        install(current, forceWidget: forceWidget)
        if session == .needsVehicle || choosingVehicle { choices = list }
    }

    private func recover(_ error: any Error, during operation: AccountActivity) async {
        if operation == .restoring {
            startupFailure = AccountMessage.failure(error, during: .restoring)
            services = nil
            return
        }
        if let services, operation == .loggingIn || operation == .loadingVehicles || operation == .selecting {
            // SMS login can commit the account before the list request fails. Never repeat the exchange.
            do {
                let current = try await services.current()
                try Task.checkCancellation()
                let changed = current.session != session
                install(current)
                if changed && current.session != .needsVehicle { return }
            } catch {
                guard !Task.isCancelled else { return }
                startupFailure = AccountMessage.failure(error, during: .restoring)
                return
            }
        }
        accountError = AccountMessage.failure(error, during: operation)
    }

    private func install(_ next: VehicleScreen?, forceWidget: Bool = false) {
        let nextSession = next?.session ?? .signedOut
        if case let .ready(owner) = nextSession {
            guard owner.matches(owner), next?.projection.map({ owner.matches($0.identity) }) != false,
                  next?.summary.map({ $0.vin == owner.vin }) != false else {
                startupFailure = "车辆数据与当前账号不符，请重新读取。"
                return
            }
            if session == nextSession, let next, let screen, next.revision < screen.revision { return }
        }
        if session != nextSession {
            parking.reset()
            tab = .vehicle
            imageRevision &+= 1
            choices = nil
            choosingVehicle = false
            refreshError = nil
            receipt = nil
            uncertainReceiptID = nil
            trackedOperations.removeAll()
            accountError = nil
            cooldown = CodeCooldown()
            addresses.stop(clearCache: true)
        }
        prepared = true
        replaceScreen(next)
        if !isStandalone { widgets.observe(next, force: forceWidget) }
    }

    private func valid(_ ticket: UUID) -> Bool {
        foreground && ticket == generation && !Task.isCancelled
    }

    private func suspendWork() {
        generation = UUID()
        listener?.cancel()
        listener = nil
        readTask?.cancel()
        readTask = nil
        readAgain = false
        commandTask?.cancel()
        commandTask = nil
        sending = nil
        confirmation = nil
        parking.cancel()
        checkingDirection = nil
        addresses.stop()
        if let services { polling.stop(services) }
    }

    private func resumeWork() {
        guard available, let services, let identity else { return }
        let ticket = generation
        let changes = services.changes()
        listener = Task { [weak self] in
            for await _ in changes {
                guard let self, valid(ticket), self.identity == identity else { return }
                reread()
            }
        }
        updatePolling()
        resolveAddress()
    }

    private func updatePolling() {
        guard let services else { return }
        guard available, canQuery, let identity, !choosingVehicle, tab != .settings else {
            polling.stop(services)
            return
        }
        let ticket = generation
        polling.start(identity, services: services) { [weak self] event in
            guard let self, valid(ticket), self.identity == identity else { return }
            checkingDirection = nil
            switch event {
            case let .updated(next):
                guard accept(next, for: identity) else { return }
                refreshError = nil
            case let .failed(message):
                refreshError = message.isEmpty ? "车况刷新失败，请稍后重试。" : message
                reread()
            }
        }
    }

    func refresh() {
        guard available, let services else { return }
        guard canQuery else { refreshError = "当前仅能查看缓存，未配置车辆查询服务。"; return }
        polling.requestRefresh(services)
        if let identity { loadParking(for: identity, force: true) }
    }

    var canRefreshDirection: Bool {
        available && canControl && canQuery && !choosingVehicle && tab != .settings && checkingDirection == nil && sending == nil
    }

    func refreshDirection(_ target: DirectionRefresh, for owner: ProjectionIdentity) {
        guard let services, owner == identity, canRefreshDirection else { return }
        checkingDirection = target
        polling.requestRefresh(services)
    }

    func loadParking(for owner: ProjectionIdentity, force: Bool = false) {
        guard available, tab == .vehicle, identity == owner, !choosingVehicle, let services else { return }
        parking.load(owner: owner, now: now, force: force, fetch: services.parkingInfo)
    }

    func parkingImage(_ photo: ParkingPhoto, for owner: ProjectionIdentity) async throws -> Data {
        guard let services, identity == owner, foreground, tab == .vehicle,
              parking.info?.images.contains(photo) == true else { throw CancellationError() }
        let revision = parking.revision
        let data = try await services.parkingImage(photo)
        guard !Task.isCancelled, identity == owner, foreground, tab == .vehicle,
              parking.revision == revision else { throw CancellationError() }
        return data
    }

    private func reread() {
        guard available, let identity, let services else { return }
        if readTask != nil { readAgain = true; return }
        let ticket = generation
        readTask = Task { [weak self] in
            guard let self, valid(ticket) else { return }
            repeat {
                readAgain = false
                let revision = screen?.revision
                do {
                    let next = try await services.current()
                    guard valid(ticket), self.identity == identity else { return }
                    _ = accept(next, for: identity)
                } catch {
                    guard valid(ticket), self.identity == identity else { return }
                    if revision == screen?.revision {
                        refreshError = AccountMessage.failure(error, during: .restoring)
                    }
                }
            } while readAgain
            readTask = nil
        }
    }

    private func replaceScreen(_ next: VehicleScreen?) {
        if screen?.projection?.refreshFailed == true, let value = next?.projection,
           value.refreshFailed != true, value.lastFetchAtMs != nil {
            refreshError = nil
        }
        screen = next
        updateFeedback()
    }

    private func accept(_ next: VehicleScreen, for owner: ProjectionIdentity) -> Bool {
        guard next.session == .ready(owner), next.revision >= (screen?.revision ?? 0),
              next.projection.map({ owner.matches($0.identity) }) != false,
              next.summary.map({ $0.vin == owner.vin }) != false else { return false }
        replaceScreen(next)
        if !isStandalone { widgets.observe(next) }
        resolveAddress()
        return true
    }

    private func resolveAddress() {
        guard let services, let screen else { return }
        let ticket = generation
        addresses.resolve(screen, services: services, now: now()) { [weak self] in
            guard let self, valid(ticket) else { return }
            reread()
        }
    }

    private func updateFeedback() {
        if let confirmation, !eligible(confirmation) {
            self.confirmation = nil
            uncertainReceiptID = nil
            receipt = "操作条件已变化，未发送指令。"
        }
        guard let screen, !trackedOperations.isEmpty else { return }
        // Acknowledgements, new commands and observations can arrive in different orders.
        for entry in screen.recent where entry.source == .app && trackedOperations.contains(entry.operationID) {
            switch entry.phase {
            case .confirmed:
                if uncertainReceiptID == entry.operationID { dismissReceipt() }
            case .unconfirmed:
                if receipt == nil {
                    receipt = "「\(entry.command.title)」未确认，请核对车况。不会自动重发。"
                }
            case .rejected, .cancelled:
                if receipt == nil { receipt = "「\(entry.command.title)」未完成，请核对车况。" }
            default: continue
            }
            trackedOperations.remove(entry.operationID)
        }
        if screen.recent.count >= 50 {
            trackedOperations.formIntersection(screen.recent.map(\.operationID))
        }
    }

    var engineCommand: VehicleCommand { VehicleActionPolicy.engineCommand(in: screen?.projection, at: now()) }

    var engineMeasured: Bool? {
        guard let value = screen?.projection, let stamp = value.engineSampleAtMs,
              stamp > 0, stamp <= Int64(now().timeIntervalSince1970 * 1000) else { return nil }
        return value.engineRunning
    }

    func progress(for command: VehicleCommand) -> ControlProgress {
        if let sending, sending.usesSameButton(as: command) { return .sending }
        guard let screen, let projection = screen.projection else { return .idle }
        let control: WidgetProjection.Control?
        switch command {
        case .lock, .unlock: control = projection.doorControl
        case .openTrunk, .closeTrunk: control = projection.trunkControl
        case .enableSentinel, .disableSentinel: control = projection.sentinelControl
        case .comfort: control = projection.comfortControls?[command.ledgerResource]
        case .find: return .idle
        case .startEngine, .stopEngine:
            guard let target = projection.engineTarget,
                  target.valid(at: Int64(now().timeIntervalSince1970 * 1_000)),
                  (projection.engineSampleAtMs ?? 0) <= target.acceptedAtMs else { return .idle }
            return .pending
        }
        guard let control, control.deadlineMs > Int64(now().timeIntervalSince1970 * 1_000),
              control.phase == .pending || control.phase == .sending || control.phase == .accepted else { return .idle }
        if let target = control.optimisticValue {
            if command == .lock && !target || command == .unlock && target { return .idle }
        } else {
            guard let record = screen.recent.first(where: { $0.operationID == control.id }),
                  record.command.usesSameButton(as: command),
                  command.isComfortControl || control.phase == .pending else { return .idle }
        }
        return control.phase == .accepted ? .pending : .sending
    }

    func direction(_ command: VehicleCommand?) -> VehicleCommand? {
        guard let command, VehicleActionPolicy.hasDirection(for: command, in: screen?.projection, at: now()) else {
            return nil
        }
        return command
    }

    func allowed(_ request: ControlRequest) -> Bool {
        sending == nil && eligible(request)
    }

    private func eligible(_ request: ControlRequest) -> Bool {
        guard available, canControl, !choosingVehicle, tab != .settings,
              let identity, identity.matches(request.identity),
              screen?.projection.map({ identity.matches($0.identity) }) != false else { return false }
        return VehicleActionPolicy.allowed(request.command, in: screen?.projection, at: now())
    }

    func request(_ request: ControlRequest) {
        guard confirmation == nil, allowed(request) else { return }
        if request.needsConfirmation { confirmation = request } else { dispatch(request) }
    }

    func cancelConfirmation() { confirmation = nil }

    func confirm(_ request: ControlRequest) {
        guard confirmation == request else { return }
        confirmation = nil
        guard allowed(request) else {
            uncertainReceiptID = nil
            receipt = "操作条件已变化，未发送指令。"
            return
        }
        dispatch(request)
    }

    func dismissReceipt() {
        receipt = nil
        if let uncertainReceiptID { trackedOperations.remove(uncertainReceiptID) }
        uncertainReceiptID = nil
    }

    private func dispatch(_ request: ControlRequest) {
        guard let services, let screen,
              let binding = VehicleActionPolicy.observation(request.command, in: screen) else { return }
        let ticket = generation
        sending = request.command
        dismissReceipt()
        commandTask = Task { [weak self] in
            guard let self, valid(ticket), identity == request.identity else { return }
            guard eligible(request) else {
                sending = nil
                commandTask = nil
                receipt = "操作条件已变化，未发送指令。请刷新车况。"
                return
            }
            let result: String?
            do {
                let outcome = try await services.perform(request.command, request.identity, binding)
                guard valid(ticket), identity == request.identity else { return }
                result = request.message(for: outcome)
                if let id = outcome.entryId, request.command.expectsObservation,
                   outcome.status == .accepted || outcome.status == .unknown {
                    trackedOperations.insert(id)
                    if outcome.status == .unknown { uncertainReceiptID = id }
                }
                if outcome.status == .accepted, let next = try? await services.current(),
                   valid(ticket), identity == request.identity {
                    _ = accept(next, for: request.identity)
                }
            } catch SessionIdentityFailure.stale {
                result = "当前车辆已变化，未发送指令。"
            } catch is SessionRefreshFailure {
                result = "未能更新车控授权，未发送指令。请检查登录状态。"
            } catch is VehicleServiceFailure {
                result = "无法验证车辆或车控授权，未发送指令。"
            } catch {
                result = "未能确认\(request.command.title)的结果，请核对车况，操作不会自动重发。"
            }
            guard valid(ticket), identity == request.identity else { return }
            sending = nil
            commandTask = nil
            if let result { receipt = result }
            updateFeedback()
            reread()
        }
    }
}
