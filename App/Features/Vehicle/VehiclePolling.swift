import Foundation
import GWMCore
import GWMKit

/// Serialize start/stop so a slow stop for the previous tab cannot stop a new subscription.
@MainActor
final class VehiclePolling {
    private var identity: ProjectionIdentity?
    private var subscription = UUID()
    private var transition: Task<Void, Never>?
    private var refresh: Task<Void, Never>?

    func start(_ next: ProjectionIdentity, services: AppServices, receive: @escaping AppServices.PollHandler) {
        guard identity != next else { return }
        stop(services)
        identity = next
        let ticket = subscription
        transition = Task { [weak self, previous = transition] in
            await previous?.value
            guard self?.subscription == ticket else { return }
            await services.startPolling(next) { [weak self] event in
                guard self?.subscription == ticket else { return }
                receive(event)
            }
        }
    }

    func requestRefresh(_ services: AppServices) {
        guard identity != nil, refresh == nil else { return }
        let ticket = subscription
        refresh = Task { [weak self, previous = transition] in
            await previous?.value
            guard self?.subscription == ticket else { return }
            await services.manualRefresh()
            guard self?.subscription == ticket else { return }
            self?.refresh = nil
        }
    }

    func stop(_ services: AppServices) {
        guard identity != nil else { return }
        identity = nil
        subscription = UUID()
        refresh?.cancel()
        refresh = nil
        transition = Task { [previous = transition] in
            await previous?.value
            await services.stopPolling()
        }
    }
}
