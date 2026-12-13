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
        while ticket == generation && !Task.isCancelled {
            let delay: Int
            do {
                _ = try await service.refresh(for: identity)
                let screen = try await observations.current()
                guard ticket == generation, !Task.isCancelled, screen.session == .ready(identity) else { return }
                await receive(.updated(screen))
                delay = policy.next(failure: nil, lowPower: lowPower())
            } catch is CancellationError {
                return
            } catch {
                guard ticket == generation, !Task.isCancelled else { return }
                if case SessionIdentityFailure.stale = error { return }
                try? await observations.markFailure(for: identity)
                guard ticket == generation, !Task.isCancelled else { return }
                await receive(.failed("车况刷新失败，保留上次采样。"))
                delay = policy.next(failure: error, lowPower: lowPower())
            }
            guard ticket == generation, !Task.isCancelled else { return }
            if !queued {
                let wait = Task<Void, Never> { [sleep] in try? await sleep(delay) }
                timer = wait
                await wait.value
                guard ticket == generation else { return }
                timer = nil
            }
            queued = false
        }
    }
}
