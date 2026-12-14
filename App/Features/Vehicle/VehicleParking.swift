import Foundation
import GWMCore
import GWMKit
import Observation

/// The visible vehicle page and its photo sheet share metadata, never image bytes.
@MainActor @Observable
final class VehicleParking {
    private(set) var info: ParkingInfo?
    private(set) var failed = false
    private(set) var loading = false
    private(set) var revision = 0
    @ObservationIgnored private var owner: ProjectionIdentity?
    @ObservationIgnored private var validUntil = Date.distantPast
    @ObservationIgnored private var retryAfter = Date.distantPast
    @ObservationIgnored private var task: Task<Void, Never>?

    var title: String { info?.parkingLot ?? "停车照片" }

    func load(owner: ProjectionIdentity, now: @escaping @MainActor () -> Date, force: Bool,
              fetch: @escaping @MainActor (ProjectionIdentity) async throws -> ParkingInfo) {
        if self.owner != owner {
            reset()
            self.owner = owner
        }
        guard task == nil else { return }
        let date = now()
        if date >= validUntil { info = nil }
        guard force || (info == nil && date >= retryAfter) else { return }
        loading = true
        failed = false
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await fetch(owner)
                guard let self, !Task.isCancelled, self.owner == owner else { return }
                info = result
                revision &+= 1
                validUntil = now().addingTimeInterval(180)
                retryAfter = .distantPast
            } catch {
                guard let self, !Task.isCancelled, self.owner == owner else { return }
                let date = now()
                if date >= validUntil { info = nil }
                failed = true
                retryAfter = date.addingTimeInterval(60)
            }
            self?.loading = false
            self?.task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        loading = false
    }

    func reset() {
        cancel()
        owner = nil
        info = nil
        failed = false
        validUntil = .distantPast
        retryAfter = .distantPast
    }
}
