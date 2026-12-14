import Foundation
import GWMCore

public enum PollEvent: Sendable, Equatable {
    case updated(VehicleScreen)
    case failed(String)
}

struct PollDelay: Sendable {
    private var consecutive = 0
    private var backoff = 0

    mutating func next(failure: (any Error)?, lowPower: Bool) -> Int {
        if let failure {
            consecutive += 1
            if let error = failure as? VehicleStatusFailure, error == .upstream(.httpStatus(429)) {
                consecutive = max(consecutive, 3)
            }
            if consecutive >= 3 { backoff = min(30, max(2, backoff * 2)) }
        } else {
            consecutive = 0
            backoff = 0
        }
        return max(lowPower ? 10 : 1, backoff)
    }
}

extension StatusDiagnostics.Outcome {
    var pollFailureMessage: String {
        switch self {
        case .sessionExpired: "登录会话已失效，请重新登录后刷新车况。"
        case .authorizationFailed: "暂时无法验证车况查询权限，请稍后重试。"
        case .businessRefused: "服务端拒绝了车况查询，保留上次采样。"
        case .rateLimited: "车况查询过于频繁，已降低刷新频率。"
        case .transportError: "车况请求未能完成，请检查网络连接。"
        case .httpError: "车况服务请求失败，保留上次采样。"
        case .missingStatus: "未收到车辆上报的车况，保留上次采样。"
        case .missingTime: "车况缺少有效上报时间，保留上次采样。"
        case .future: "车况上报时间晚于当前时间，保留上次采样。"
        case .invalidResponse: "无法识别车况响应，保留上次采样。"
        default: "车况刷新失败，保留上次采样。"
        }
    }
}

/// One worker per subscription. Only the timer is interrupted by a manual refresh.
public actor PollingCoordinator {
    typealias Receive = @MainActor @Sendable (PollEvent) -> Void
    private let service: VehicleService
    private let observations: VehicleObservationService
    private let sleep: @Sendable (Int) async throws -> Void
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var generation = UUID()
    private var queued = false

    init(service: VehicleService, observations: VehicleObservationService,
         sleep: @escaping @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.service = service
        self.observations = observations
        self.sleep = sleep
    }

    public func start(for identity: ProjectionIdentity, lowPower: @escaping @Sendable () -> Bool,
                      receive: @escaping @MainActor @Sendable (PollEvent) -> Void) {
        stop()
        let ticket = generation
        worker = Task { [weak self] in
            await self?.poll(identity, ticket: ticket, lowPower: lowPower, receive: receive)
        }
    }

    public func manualRefresh() {
        guard worker != nil else { return }
        queued = true
        timer?.cancel()
    }

    public func stop() {
        generation = UUID()
        queued = false
        timer?.cancel()
        timer = nil
        worker?.cancel()
        worker = nil
    }

    private func poll(_ identity: ProjectionIdentity, ticket: UUID, lowPower: @Sendable () -> Bool,
                      receive: Receive) async {
        var policy = PollDelay()
        var trigger = StatusTrigger.initial
        var previous: StatusReport?
        while ticket == generation && !Task.isCancelled {
            let delay: Int
            var report: StatusReport?
            do {
                let result = try await service.refreshStatus(for: identity, trigger: trigger, previous: previous)
                report = result.report
                _ = try result.value()
                let screen = try await observations.current()
                guard ticket == generation, !Task.isCancelled, screen.session == .ready(identity) else { return }
                await receive(.updated(screen))
                delay = policy.next(failure: nil, lowPower: lowPower())
            } catch is CancellationError {
                return
            } catch {
                guard ticket == generation, !Task.isCancelled else { return }
                if case SessionIdentityFailure.stale = error { return }
                // The GET owner already marked its own failure while releasing its lease.
                if report?.interface != .getLastStatus || report?.details.outcome.isFailure != true {
                    try? await observations.markFailure(for: identity)
                }
                guard ticket == generation, !Task.isCancelled else { return }
                let failure = report?.details.outcome.isFailure == true ? report : nil
                let outcome = (failure ?? StatusReport(error: error)).details.outcome
                await receive(.failed(outcome.pollFailureMessage))
                delay = policy.next(failure: error, lowPower: lowPower())
            }
            guard ticket == generation, !Task.isCancelled else { return }
            previous = report
            if !queued {
                let wait = Task<Void, Never> { [sleep] in try? await sleep(delay) }
                timer = wait
                await wait.value
                guard ticket == generation else { return }
                timer = nil
            }
            trigger = queued ? .manual : .automatic
            queued = false
        }
    }
}
