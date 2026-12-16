import Foundation
import GWMCore
import GWMKit
import Observation
import UIKit

/// UI state and the foreground minute loop for daily check-in. The service owns the
/// protocol; this controller only watches the app lifecycle and presents the result.
@MainActor @Observable
final class CheckinController {
    private(set) var available = false
    private(set) var enabled = false
    private(set) var statusText = "未开启"
    private(set) var message: String?
    private(set) var working = false

    @ObservationIgnored private var service: CheckinService?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var identity: ProjectionIdentity?
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var loopIdentity: ProjectionIdentity?
    @ObservationIgnored private var loopToken: UUID?

    init(service: CheckinService? = nil, now: @escaping () -> Date = { Date() },
         calendar: Calendar = .current) {
        self.service = service
        self.available = service != nil
        self.now = now
        self.calendar = calendar
    }

    /// Called when the scene phase or the signed-in vehicle identity changes.
    func reconcile(identity: ProjectionIdentity?, foreground: Bool) {
        self.identity = identity
        self.foreground = foreground
        guard foreground, let identity else {
            stopLoop()
            if identity == nil { reset() }
            return
        }
        startLoopIfNeeded(identity: identity)
    }

    /// Saves the switch. An enabling tap may sign immediately when today's minute has passed.
    func setEnabled(_ on: Bool) async {
        guard !working else { return }
        working = true
        defer { working = false }
        guard let service = preparedService() else {
            message = "当前环境不可用"
            return
        }
        do {
            apply(try await service.setEnabled(on))
            message = on ? "已开启 · 每日 9:00–21:00 随机签到" : "已关闭"
        } catch {
            message = "无法保存签到开关，请稍后重试"
            return
        }
        if on { await performTick() }
    }

    /// Manual check-in never changes the saved switch.
    func signNow() async {
        guard !working else { return }
        working = true
        defer { working = false }
        guard let service = preparedService() else {
            message = "当前环境不可用"
            return
        }
        let result = await service.tick(force: true)
        apply(result.state)
        if !result.outcome.message.isEmpty { message = result.outcome.message }
    }

    nonisolated static func statusText(for state: CheckinState, now: Date, calendar: Calendar) -> String {
        let today = CheckinSchedule.day(of: now, calendar: calendar)
        if state.doneDay == today { return "今日已签到" }
        guard state.enabled else { return "未开启" }
        let plan = state.planDay == today && state.planMin >= 0
            ? state.planMin : CheckinSchedule.planMinute(for: today)
        let minute = max(0, min(plan, 24 * 60 - 1))
        return String(format: "今日计划 %02d:%02d（9:00–21:00 随机）", minute / 60, minute % 60)
    }

    // MARK: - Loop

    private func startLoopIfNeeded(identity: ProjectionIdentity) {
        if loop != nil, loopIdentity == identity { return }
        stopLoop()
        let token = UUID()
        loopToken = token
        loopIdentity = identity
        loop = Task { [weak self] in
            await self?.runLoop(identity: identity, token: token)
        }
    }

    private func stopLoop() {
        loop?.cancel()
        loop = nil
        loopToken = nil
        loopIdentity = nil
    }

    private func runLoop(identity: ProjectionIdentity, token: UUID) async {
        await refreshState()
        while !Task.isCancelled, foreground, self.identity == identity {
            await performTick()
            guard !Task.isCancelled, loopToken == token else { return }
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                return
            }
        }
        // Only clear the loop this task still owns; stopLoop already cleared cancelled ones.
        if loopToken == token {
            loop = nil
            loopToken = nil
            loopIdentity = nil
        }
    }

    private func performTick() async {
        guard let service = preparedService() else { return }
        let result = await service.tick(force: false)
        apply(result.state)
        // A quiet repeat never replaces the last real result; the status line already
        // says "今日已签到" for a completed day.
        if !result.outcome.message.isEmpty, result.outcome != .alreadySigned {
            message = result.outcome.message
        }
    }

    // MARK: - State

    private func preparedService() -> CheckinService? {
        if let service { return service }
        do {
            let layout = try AppBootstrap.applicationLayout(
                protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
            )
            let live = CheckinService(layout: layout, transport: URLSessionTransport())
            service = live
            available = true
            return live
        } catch {
            available = false
            statusText = "当前环境不可用"
            return nil
        }
    }

    private func refreshState() async {
        guard let service = preparedService() else { return }
        do {
            apply(try await service.state())
            available = true
        } catch {
            available = false
        }
    }

    private func apply(_ next: CheckinState) {
        enabled = next.enabled
        statusText = Self.statusText(for: next, now: now(), calendar: calendar)
    }

    private func reset() {
        enabled = false
        statusText = "未开启"
        message = nil
    }
}
