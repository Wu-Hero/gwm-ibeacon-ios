import Foundation
import GWMKit

@MainActor
final class VehicleAddresses {
    private struct Entry {
        let place: VehiclePlace
        let text: String
        let expires: Date
    }

    private var cache: [Entry] = []
    private var requested: VehiclePlace?
    private var retryAfter: Date?
    private var task: Task<Void, Never>?

    func stop(clearCache: Bool = false) {
        task?.cancel()
        task = nil
        requested = nil
        retryAfter = nil
        if clearCache { cache.removeAll() }
    }

    func resolve(
        _ screen: VehicleScreen, services: AppServices, now: Date,
        saved: @escaping @MainActor () -> Void
    ) {
        guard let place = VehiclePlace(screen) else { stop(clearCache: true); return }
        if requested?.covers(place) != true { stop() }
        if screen.projection?.resolvedAddress != nil {
            stop()
            return
        }
        guard requested == nil || retryAfter.map({ $0 <= now }) == true else { return }
        requested = place
        retryAfter = nil
        cache.removeAll { $0.expires <= now || $0.place.identity != place.identity }
        let cached = cache.first { $0.place == place }?.text
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let address = try await services.resolveAddress(place, cached)
                try Task.checkCancellation()
                guard let self, requested == place else { return }
                guard let text = address?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    retryAfter = now.addingTimeInterval(60)
                    return
                }
                if cached == nil {
                    if cache.count >= 12 { cache.removeFirst() }
                    cache.append(.init(place: place, text: text, expires: now.addingTimeInterval(86_400)))
                }
                saved()
            } catch {
                guard !Task.isCancelled, self?.requested == place else { return }
                self?.retryAfter = now.addingTimeInterval(60)
            }
        }
    }
}
