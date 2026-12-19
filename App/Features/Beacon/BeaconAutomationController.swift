import CoreLocation
import Foundation
import GWMCore
import GWMKit
import Observation
import UIKit

struct BeaconBoundarySummary: Equatable {
    let presence: BeaconPresence
    let dateMs: Int64
}
enum BeaconMonitoring: Equatable {
    case inactive
    case disabled
    case awaitingPermission
    case registered
    case failed
}

/// Owns the Core Location service session, the fixed-name monitor, the single event
/// iteration task and the bounded background dispatch for automatic beacon control.
@MainActor
@Observable
final class BeaconAutomationController {
    private(set) var enabled = false
    private(set) var binding: BeaconBinding?
    private(set) var authorization: BeaconAuthorizationStatus = .undetermined
    private(set) var monitoring: BeaconMonitoring = .inactive
    private(set) var lastBoundary: BeaconBoundarySummary?
    private(set) var lastOutcome: String?
    private(set) var pendingAction: BeaconPendingAction?
    private(set) var identity: ProjectionIdentity?
    private(set) var canControl = false
    private(set) var conditionPresent = false
    private(set) var ready = false
    private(set) var message: String?

    @ObservationIgnored private var engine: BeaconAutomationEngine?
    @ObservationIgnored private var didBootstrap = false
    @ObservationIgnored private var prepared = false
    @ObservationIgnored private var preparing = false
    @ObservationIgnored private var requestingPermission = false
    @ObservationIgnored private var pendingAttemptAtMs: Int64 = 0
    @ObservationIgnored private var adoptFirstEvent = false
    @ObservationIgnored private var pendingConditionAdopt = false
    @ObservationIgnored private var lastForegroundAtMs: Int64 = 0
    @ObservationIgnored private var protectedDataObserver: NSObjectProtocol?
    @ObservationIgnored private var session: CLServiceSession?
    @ObservationIgnored private var sessionDiagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var sessionToken: UUID?
    @ObservationIgnored private var monitor: CLMonitor?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var eventsToken: UUID?
    @ObservationIgnored private var wakeTail: Task<Void, Never>?
    @ObservationIgnored private var eventsFailures = 0
    @ObservationIgnored private var eventsRetryTask: Task<Void, Never>?

    private static let monitorName = "gwmBeaconV1"
    private static let eventsRetryDelaysMs: [Int64] = [5_000, 30_000, 120_000]
    private static let identifierPrefix = "gwm.beacon.v1."

    init() {}

    // MARK: - Entry points

    /// Called from `didFinishLaunching`. Never reads launch options or shows UI.
    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        // A background launch by Core Location may run while protected data is unavailable.
        // Retry preparation and pending-action replay as soon as the device unlocks.
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.engine == nil || !self.ready { await self.prepareIfNeeded() }
                await self.sync()
            }
        }
        Task { @MainActor [weak self] in
            await self?.prepareIfNeeded()
            await self?.sync()
        }
    }

    /// Account, vehicle or scene changes call this. Identity mismatches revoke authority.
    func reconcile(identity: ProjectionIdentity?, canControl: Bool) {
        self.canControl = canControl
        noteForegroundIfActive()
        Task { @MainActor [weak self] in
            await self?.sync()
        }
    }

    func refreshAll() async {
        noteForegroundIfActive()
        await sync()
    }

    private func noteForegroundIfActive() {
        if UIApplication.shared.applicationState != .background {
            lastForegroundAtMs = nowMs()
        }
    }

    /// Saves the user-maintained beacon identity for the current account and vehicle.
    /// Returns a user-facing message or nil.
    func saveBinding(uuid: String, major: String, minor: String) async -> String? {
        if let message = BeaconIdentity.validate(uuid: uuid, major: major, minor: minor) { return message }
        let trimmedMajor = major.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMinor = minor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let majorValue = Int(trimmedMajor), let minorValue = Int(trimmedMinor),
              let beacon = BeaconIdentity(uuid: uuid, major: majorValue, minor: minorValue) else {
            return "信标参数不合法。"
        }
        await prepareIfNeeded()
        await sync()
        guard let engine else { return "自动解闭锁暂不可用。" }
        guard let current = try? engine.currentIdentity() else { return "请先登录并选择车辆。" }
        guard canControl else { return "当前安装包未配置车控授权。" }
        let oldIdentifier = binding?.beacon.identifier
        do {
            _ = try engine.saveBinding(beacon, owner: current)
        } catch {
            return "无法保存绑定，请确认当前账号与车辆。"
        }
        identity = current
        if let oldIdentifier, oldIdentifier != beacon.identifier {
            // Rebinding swaps the monitored condition: stop the old event loop first so a
            // stale stream cannot deliver events for the replaced condition.
            stopEvents()
            if conditionPresent { await removeCondition() }
            pendingConditionAdopt = true
        }
        refreshState()
        await reconcileMonitor(probe: true)
        refreshState()
        return nil
    }

    /// Returns a user-facing message or nil.
    func setEnabled(_ on: Bool) async -> String? {
        await prepareIfNeeded()
        await sync()
        guard let engine else { return "自动解闭锁暂不可用。" }
        guard let current = try? engine.currentIdentity() else { return "请先登录并选择车辆。" }
        identity = current
        requestingPermission = false
        lastOutcome = nil
        if on {
            guard let binding else { return "请先保存信标身份。" }
            guard BeaconEnableEligibility.allowsToggleOn(canControl: canControl, identity: current, binding: binding) else {
                return canControl ? "信标绑定与当前账号或车辆不匹配，请重新保存绑定。" : "当前安装包未配置车控授权。"
            }
            do {
                try engine.setEnabled(true, owner: current)
            } catch {
                return "无法保存开关状态，请重试。"
            }
            cancelEventsRetry()
            refreshState()
            await reconcileMonitor(probe: true)
        } else {
            do {
                try engine.setEnabled(false, owner: current)
            } catch {
                try? engine.clearForIdentityChange()
            }
            cancelEventsRetry()
            refreshState()
            await reconcileMonitor(probe: false)
        }
        refreshState()
        return nil
    }

    /// Creates the service session that asks the system for Always authorization.
    func requestAuthorization() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.prepareIfNeeded()
            guard self.engine != nil else { return }
            self.requestingPermission = true
            if self.session == nil {
                self.createSession()
            } else {
                self.engine?.trace("permission", source: "foreground")
            }
        }
    }

    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: - Preparation

    private func prepareIfNeeded() async {
        if prepared || preparing { return }
        preparing = true
        defer { preparing = false }
        do {
            let layout = try AppBootstrap.applicationLayout(
                protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
            )
            let engine = BeaconAutomationEngine(layout: layout)
            self.engine = engine
            engine.trace("processStart", source: "foreground")
            prepared = true
            ready = true
            message = nil
            identity = try engine.currentIdentity()
            apply(state: try engine.stateRepairingCorruption())
        } catch let failure as BootstrapFailure {
            message = failure.errorDescription
            ready = false
        } catch {
            message = "无法读取自动解闭锁配置。"
            ready = false
        }
    }

    private func sync() async {
        await prepareIfNeeded()
        guard let engine, ready else { return }
        do {
            let current = try engine.currentIdentity()
            identity = current
            var state = try engine.state()
            if state.enabled, let binding = state.binding, !binding.matches(current) {
                try engine.clearForIdentityChange()
                engine.trace("identityChanged", source: "reconcile")
                state = try engine.state()
            }
            apply(state: state)
        } catch {
            message = "无法读取自动解闭锁配置。"
            return
        }
        await reconcileMonitor(probe: false)
        await runPendingActionIfDue()
        refreshState()
    }

    // MARK: - Core Location lifecycle

    private func reconcileMonitor(probe: Bool) async {
        guard let engine else { return }
        let state = (try? engine.state()) ?? BeaconAutomationState()
        let matches = state.binding?.matches(identity) ?? false
        let plan = BeaconMonitorPlan.resolve(
            enabled: state.enabled,
            bindingMatches: matches,
            authorization: authorization,
            conditionPresent: conditionPresent,
            eventsRunning: eventsTask != nil
        )
        if plan.invalidateSession, !requestingPermission {
            invalidateSession()
        }
        if plan.createSession || (requestingPermission && session == nil), session == nil {
            createSession()
        }
        if plan.removeCondition {
            await removeCondition()
        }
        if plan.addCondition, let binding = state.binding, matches {
            await addConditionIfNeeded(binding)
        }
        if plan.stopEvents {
            stopEvents()
        }
        if probe, state.enabled, matches, authorization == .always, conditionPresent,
           let binding = state.binding, binding.matches(identity) {
            await probeInitial(binding: binding)
        }
        if plan.startEvents {
            startEvents()
        }
        updateMonitoring(state: state)
    }

    private func createSession() {
        let created = CLServiceSession(authorization: .always)
        session = created
        let token = UUID()
        sessionToken = token
        engine?.trace("sessionCreated", source: "foreground")
        sessionDiagnosticsTask?.cancel()
        sessionDiagnosticsTask = Task { @MainActor [weak self] in
            guard let self, let active = self.session else { return }
            do {
                for try await diagnostic in active.diagnostics {
                    if Task.isCancelled || self.sessionToken != token { break }
                    self.apply(diagnostic: diagnostic)
                }
            } catch {
                // The diagnostics stream ended or was cancelled; the owner decides whether to recreate it.
            }
        }
    }

    private func invalidateSession() {
        guard session != nil else { return }
        sessionToken = nil
        sessionDiagnosticsTask?.cancel()
        sessionDiagnosticsTask = nil
        session?.invalidate()
        session = nil
        engine?.trace("sessionInvalidated", source: "foreground")
    }

    private func apply(diagnostic: CLServiceSession.Diagnostic) {
        let signals = BeaconAuthorizationSignals(
            alwaysAuthorizationDenied: diagnostic.alwaysAuthorizationDenied,
            authorizationDenied: diagnostic.authorizationDenied,
            authorizationDeniedGlobally: diagnostic.authorizationDeniedGlobally,
            authorizationRestricted: diagnostic.authorizationRestricted,
            authorizationRequestInProgress: diagnostic.authorizationRequestInProgress,
            insufficientlyInUse: diagnostic.insufficientlyInUse,
            servicesSessionRequired: diagnostic.serviceSessionRequired
        )
        let next = signals.status
        guard next != authorization else { return }
        authorization = next
        traceAuthorization(signals)
        Task { @MainActor [weak self] in
            await self?.reconcileMonitor(probe: false)
            self?.refreshState()
        }
    }

    private func traceAuthorization(_ signals: BeaconAuthorizationSignals) {
        guard let engine else { return }
        let outcome: String
        if signals.authorizationDeniedGlobally {
            outcome = "authorizationDeniedGlobally"
        } else if signals.authorizationRestricted {
            outcome = "authorizationRestricted"
        } else if signals.authorizationRequestInProgress {
            outcome = "authorizationRequestInProgress"
        } else if signals.authorizationDenied {
            outcome = "authorizationDenied"
        } else if signals.alwaysAuthorizationDenied {
            outcome = "alwaysAuthorizationDenied"
        } else {
            outcome = "permission"
        }
        engine.trace(outcome, source: "foreground")
    }

    private func ensureMonitor() async -> CLMonitor {
        if let monitor { return monitor }
        let created = await CLMonitor(Self.monitorName)
        if let existing = monitor { return existing }
        monitor = created
        return created
    }

    private func addConditionIfNeeded(_ binding: BeaconBinding) async {
        guard let engine else { return }
        guard let uuid = UUID(uuidString: binding.beacon.uuid),
              let major = UInt16(exactly: binding.beacon.major),
              let minor = UInt16(exactly: binding.beacon.minor) else {
            engine.trace("conditionUnsupported", source: "foreground")
            return
        }
        let monitor = await ensureMonitor()
        let identifier = binding.beacon.identifier
        let identifiers = await monitor.identifiers
        if !identifiers.contains(identifier) {
            let condition = CLMonitor.BeaconIdentityCondition(uuid: uuid, major: major, minor: minor)
            await monitor.add(condition, identifier: identifier)
            engine.trace("conditionAdded", source: "foreground")
            pendingConditionAdopt = true
        } else {
            engine.trace("conditionPresent", source: "foreground")
        }
        conditionPresent = true
    }

    private func removeCondition() async {
        guard let monitor else {
            conditionPresent = false
            return
        }
        let identifiers = await monitor.identifiers
        let tracked = identifiers.filter { $0.hasPrefix(Self.identifierPrefix) }
        for identifier in tracked {
            await monitor.remove(identifier)
        }
        if !tracked.isEmpty {
            engine?.trace("conditionRemoved", source: "foreground")
        }
        conditionPresent = false
        self.monitor = nil
    }

    private func startEvents() {
        guard eventsTask == nil, eventsRetryTask == nil else { return }
        // A stream started by a user-visible launch, by adding a condition, or by a
        // rebuilt stream re-reports its current state as a baseline, never as a crossing.
        // Only a background location launch keeps normal boundary semantics on its first event.
        let userVisible = UIApplication.shared.applicationState != .background
            || nowMs() - lastForegroundAtMs <= 15_000
        if pendingConditionAdopt || userVisible {
            adoptFirstEvent = true
        } else {
            adoptFirstEvent = false
        }
        pendingConditionAdopt = false
        let token = UUID()
        eventsToken = token
        eventsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let monitor = await self.ensureMonitor()
            let events = await monitor.events
            var lost = false
            do {
                for try await event in events {
                    if Task.isCancelled { break }
                    self.eventsFailures = 0
                    self.handle(event: event)
                }
                lost = !Task.isCancelled
            } catch is CancellationError {
                // Stopped by disable or reconcile.
            } catch {
                lost = !Task.isCancelled
            }
            if lost {
                self.eventsFailures += 1
                self.engine?.trace("monitorFailed", source: "foreground")
            }
            if self.eventsToken == token {
                self.eventsTask = nil
                self.eventsToken = nil
            }
            if lost, self.eventsToken == nil {
                // The iteration ended on its own. Never iterate the same CLMonitor twice:
                // drop the instance so the retry rebuilds it from scratch.
                self.monitor = nil
                self.conditionPresent = false
                self.refreshState()
                self.scheduleEventsRetry()
            }
        }
    }

    /// Bounded restart after a lost event stream, so one dead monitor cannot turn every
    /// foreground sync into another "monitorFailed" line.
    private func scheduleEventsRetry() {
        guard eventsRetryTask == nil, eventsFailures > 0 else { return }
        let index = min(eventsFailures - 1, Self.eventsRetryDelaysMs.count - 1)
        let delay = Self.eventsRetryDelaysMs[index]
        eventsRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay)))
            guard let self, !Task.isCancelled else { return }
            self.eventsRetryTask = nil
            // A rebuilt stream re-reports the current state; treat its first event as a
            // baseline exactly like a newly added condition, never as a crossing.
            self.pendingConditionAdopt = true
            await self.reconcileMonitor(probe: false)
            self.refreshState()
        }
    }

    private func stopEvents() {
        eventsToken = nil
        eventsTask?.cancel()
        eventsTask = nil
        cancelEventsRetry()
        monitor = nil
        adoptFirstEvent = false
        pendingConditionAdopt = false
    }

    /// A deliberate user toggle always starts the stream fresh, without waiting out a backoff.
    private func cancelEventsRetry() {
        eventsRetryTask?.cancel()
        eventsRetryTask = nil
        eventsFailures = 0
    }

    /// Foreground activation probe: adopts the current presence once, never dispatches.
    private func probeInitial(binding: BeaconBinding) async {
        guard let engine else { return }
        let monitor = await ensureMonitor()
        let identifier = binding.beacon.identifier
        for attempt in 0..<3 {
            if Task.isCancelled { return }
            if let record = await monitor.record(for: identifier) {
                let event = record.lastEvent
                let value = presence(from: event.state)
                let dateMs = Int64((event.date.timeIntervalSince1970 * 1000).rounded())
                if value != .unknown {
                    try? engine.noteInitial(value, eventDateMs: dateMs, receivedAtMs: nowMs())
                    engine.trace("adopted", source: "initial")
                }
            }
            if (try? engine.state().boundary.adopted) != nil { break }
            if attempt < 2 {
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        refreshState()
    }

    // MARK: - Event handling

    private func handle(event: CLMonitor.Event) {
        guard let engine else { return }
        guard let binding = (try? engine.state())?.binding,
              event.identifier == binding.beacon.identifier else { return }
        let value = presence(from: event.state)
        let source = value == .inside ? "enter" : "exit"
        recordEventFlags(event, source: source)
        let eventDateMs = Int64((event.date.timeIntervalSince1970 * 1000).rounded())
        var adoptOnly = false
        if value != .unknown, adoptFirstEvent {
            adoptOnly = true
            adoptFirstEvent = false
        }
        do {
            let claim = try engine.claim(
                presence: value, eventDateMs: eventDateMs, receivedAtMs: nowMs(), adoptOnly: adoptOnly
            )
            switch claim {
            case let .ignored(reason):
                engine.trace(reason.rawValue, source: source)
            case .adopted:
                engine.trace(adoptOnly ? "streamAdopted" : "adopted", source: source)
            case let .blocked(reason):
                engine.trace(reason.rawValue, source: source)
            case let .dispatch(boundary):
                engine.trace("boundary", source: source)
                enqueueWake(boundary)
            }
        } catch {
            engine.trace("cancelled", source: source)
        }
        refreshState()
    }

    private func recordEventFlags(_ event: CLMonitor.Event, source: String) {
        guard let engine else { return }
        var flags: [String] = []
        if event.conditionUnsupported { flags.append("conditionUnsupported") }
        if event.persistenceUnavailable { flags.append("persistenceUnavailable") }
        if event.serviceSessionRequired { flags.append("servicesSessionRequired") }
        if event.insufficientlyInUse { flags.append("insufficientlyInUse") }
        if event.authorizationDenied { flags.append("authorizationDenied") }
        if event.authorizationDeniedGlobally { flags.append("authorizationDeniedGlobally") }
        if event.authorizationRestricted { flags.append("authorizationRestricted") }
        if event.authorizationRequestInProgress { flags.append("authorizationRequestInProgress") }
        for flag in flags {
            engine.trace(flag, source: source)
        }
    }

    private func presence(from state: CLMonitor.Event.State) -> BeaconPresence {
        if state == .satisfied { return .inside }
        if state == .unsatisfied { return .outside }
        return .unknown
    }

    // MARK: - Bounded dispatch

    private func enqueueWake(_ boundary: BeaconClaimedBoundary) {
        let previous = wakeTail
        wakeTail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.runWithLease(
                name: "gwm.beacon.\(boundary.direction.rawValue)",
                source: boundary.direction.rawValue
            ) { deadlineMs in
                await self.performWake(boundary, deadlineMs: deadlineMs)
            }
            self.refreshState()
        }
    }

    private func performWake(_ boundary: BeaconClaimedBoundary, deadlineMs: Int64) async {
        guard let engine else { return }
        do {
            let access = try await AppBootstrap.application(
                protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
            )
            guard let runtime = access.runtime else {
                engine.trace("noSession", source: boundary.direction.rawValue)
                return
            }
            let result = await engine.dispatch(
                boundary, runtime: runtime, started: Date(), deadlineMs: deadlineMs
            )
            lastOutcome = result.rawValue
        } catch let failure as BootstrapFailure {
            if failure == .protectedData {
                engine.trace("protectedData", source: boundary.direction.rawValue)
                engine.trace(
                    engine.probeStorageRead() ? "accessProbeOK" : "accessProbeDenied",
                    source: boundary.direction.rawValue
                )
            } else {
                engine.trace("cancelled", source: boundary.direction.rawValue)
            }
        } catch {
            engine.trace("cancelled", source: boundary.direction.rawValue)
        }
    }

    private func runPendingActionIfDue() async {
        guard let engine, let state = try? engine.state(), state.pendingAction != nil else { return }
        if nowMs() - pendingAttemptAtMs < 5_000 { return }
        pendingAttemptAtMs = nowMs()
        await runWithLease(name: "gwm.beacon.pending", source: "reconcile") { deadlineMs in
            await self.performPendingAction(deadlineMs: deadlineMs)
        }
        refreshState()
    }

    private func performPendingAction(deadlineMs: Int64) async {
        guard let engine else { return }
        do {
            let access = try await AppBootstrap.application(
                protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
            )
            guard let runtime = access.runtime else {
                engine.trace("noSession", source: "reconcile")
                return
            }
            let presence = await currentPresence()
            if let result = await engine.runPendingActionIfDue(
                runtime: runtime, started: Date(), deadlineMs: deadlineMs, currentPresence: presence
            ) {
                lastOutcome = result.rawValue
            }
        } catch let failure as BootstrapFailure {
            if failure == .protectedData {
                engine.trace("protectedData", source: "reconcile")
            } else {
                engine.trace("cancelled", source: "reconcile")
            }
        } catch {
            engine.trace("cancelled", source: "reconcile")
        }
    }

    private func currentPresence() async -> BeaconPresence? {
        guard let binding = (try? engine?.state())?.binding else { return nil }
        let monitor = await ensureMonitor()
        guard let record = await monitor.record(for: binding.beacon.identifier) else { return nil }
        return presence(from: record.lastEvent.state)
    }

    /// One background task lease with a software deadline derived from the real OS allowance.
    private func runWithLease(
        name: String, source: String, body: @escaping @MainActor @Sendable (Int64) async -> Void
    ) async {
        guard let engine else { return }
        let lease = BeaconWakeLease()
        lease.source = source
        let startedMs = nowMs()
        lease.taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self, weak lease] in
            Task { @MainActor in
                guard let self, let lease else { return }
                self.osExpired(lease)
            }
        }
        guard lease.taskID != .invalid else {
            engine.trace("budgetUnavailable", source: source)
            return
        }
        guard let window = BeaconTaskBudget.windowMs(
            backgroundTimeRemaining: UIApplication.shared.backgroundTimeRemaining
        ), window >= BeaconTaskBudget.minimumMs else {
            lease.end()
            engine.trace("budgetUnavailable", source: source)
            return
        }
        let deadlineMs = startedMs + window
        let work = Task { @MainActor in
            await body(deadlineMs)
        }
        lease.work = work
        lease.timer = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(window))
            guard !Task.isCancelled else { return }
            lease.work?.cancel()
            engine.trace("deadline", source: source)
        }
        _ = await work.value
        lease.end()
    }

    private func osExpired(_ lease: BeaconWakeLease) {
        guard !lease.ended else { return }
        engine?.trace("osExpired", source: lease.source)
        lease.end()
    }

    // MARK: - Published state

    private func refreshState() {
        guard let engine, let state = try? engine.state() else { return }
        apply(state: state)
    }

    private func apply(state: BeaconAutomationState) {
        enabled = state.enabled
        if !state.enabled { lastOutcome = nil }
        binding = state.binding
        pendingAction = state.pendingAction
        if let adopted = state.boundary.adopted, adopted != .unknown,
           let date = state.boundary.lastEventDateMs {
            lastBoundary = BeaconBoundarySummary(presence: adopted, dateMs: date)
        } else {
            lastBoundary = nil
        }
        updateMonitoring(state: state)
    }

    private func updateMonitoring(state: BeaconAutomationState? = nil) {
        guard ready, let current = state ?? (try? engine?.state()) else {
            monitoring = .inactive
            return
        }
        if !current.enabled || !(current.binding?.matches(identity) ?? false) {
            monitoring = .disabled
        } else if authorization != .always {
            monitoring = .awaitingPermission
        } else if conditionPresent, eventsTask != nil {
            monitoring = .registered
        } else {
            monitoring = .failed
        }
    }

    private func nowMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}

@MainActor
private final class BeaconWakeLease {
    var taskID: UIBackgroundTaskIdentifier = .invalid
    var work: Task<Void, Never>?
    var timer: Task<Void, Never>?
    var source = "foreground"
    var ended = false

    func end() {
        guard !ended else { return }
        ended = true
        work?.cancel()
        timer?.cancel()
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
    }
}
