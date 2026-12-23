import Foundation
import GWMCore

typealias AddressLookup = @Sendable (VehiclePlace) async throws -> String?

/// Shared across processes, but contains neither identity nor location. A new area,
/// GPS shutdown or a new session invalidates even an interrupted writer's claim.
private struct AddressAttempt: Codable, Equatable, Sendable {
    static let file = "address-attempt.json"
    let area: UUID
    let id: UUID
    let untilMs: Int64
}

#if os(iOS)
extension VehicleObservationService {
    public func resolveAddress(for place: VehiclePlace, cached: String?) async throws -> String? {
        if let cached {
            try await saveAddress(cached, for: place.identity, latitude: place.latitude, longitude: place.longitude)
            return cached
        }
        return try await resolveAddress(identity: place.identity, expected: place) { try await $0.reverseGeocode() }
    }
}
#endif

extension VehicleObservationService {
    /// A provider uses the latest fix after its GET. The app also binds its request to
    /// the place on screen. Admission and commit are short, separate store transactions.
    func resolveAddress(identity: ProjectionIdentity, expected: VehiclePlace? = nil,
                        deadlineMs: Int64? = nil, geocode: @escaping AddressLookup) async throws -> String? {
        let start = clock().gwmMilliseconds
        let end = min(deadlineMs ?? .max, start + (deadlineMs == nil ? 8_000 : 2_000))
        guard !Task.isCancelled, start < end else { return nil }
        let claim = try store.update(identity: identity, nowMs: start) { state, _ -> (VehiclePlace, AddressAttempt)? in
            guard !Task.isCancelled, clock().gwmMilliseconds < end,
                  state.observed?.identity == identity, state.observed?.resolvedAddress == nil,
                  let point = VehiclePoint(state.snapshot) else { return nil }
            if deadlineMs != nil {
                guard (state.lastRead?.expiresAtMs ?? 0) <= start,
                      !state.entries.contains(where: { $0.isOpen && $0.confirmDueAtMs != nil }) else { return nil }
            }
            let current = VehiclePlace(identity: identity, point: point)
            let place = expected ?? current
            guard current.covers(place) else { throw SessionIdentityFailure.stale }
            var area = state.addressAnchor ?? AddressAnchor(point)
            if let previous = try? store.db.load(AddressAttempt.self, from: AddressAttempt.file),
               previous.area == area.id, previous.untilMs > start, previous.untilMs <= start + 60_000 { return nil }
            // A retry may start near the edge of a failed lookup's area. Bind this
            // attempt to the point actually sent to MapKit, never to that old edge.
            if area.point != place.point { area = AddressAnchor(place.point) }
            let attempt = AddressAttempt(area: area.id, id: UUID(), untilMs: start + 60_000)
            try store.db.save(attempt, to: AddressAttempt.file)
            state.addressAnchor = area
            return (place, attempt)
        }
        guard let (place, attempt) = claim else { return nil }
        let remaining = end - clock().gwmMilliseconds
        guard remaining > 0, !Task.isCancelled else { release(attempt); return nil }
        // Do not make a widget wait for the cancelled app's MapKit task to unwind.
        let answer = await withTaskCancellationHandler {
            await Self.lookup(place, timeoutMs: remaining, geocode: geocode)
        } onCancel: {
            release(attempt)
        }
        guard let text = answer?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, clock().gwmMilliseconds < end else { return nil }
        try commitAddress(text, for: place, attempt: attempt, deadlineMs: end)
        return text
    }

    private func release(_ attempt: AddressAttempt) {
        try? store.db.transaction { files in
            if try files.load(AddressAttempt.self, from: AddressAttempt.file) == attempt {
                try files.remove(AddressAttempt.file)
            }
        }
    }

    /// The stream finishes at the deadline even if MapKit is still unwinding its
    /// cancellation. Only this caller can commit; a late callback cannot touch storage.
    private static func lookup(_ place: VehiclePlace, timeoutMs: Int64,
                               geocode: @escaping AddressLookup) async -> String? {
        guard !Task.isCancelled else { return nil }
        let (stream, result) = AsyncStream<String>.makeStream()
        let request = Task {
            defer { result.finish() }
            guard !Task.isCancelled else { return }
            let text = try? await geocode(place)
            if let text { result.yield(text) }
        }
        let timeout = Task {
            try await Task.sleep(for: .milliseconds(timeoutMs))
            result.finish()
        }
        defer { request.cancel(); timeout.cancel() }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    public func saveAddress(_ text: String, for identity: ProjectionIdentity, latitude: Double, longitude: Double) async throws {
        let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        guard let point = VehiclePoint(latitude: latitude, longitude: longitude) else { throw SessionIdentityFailure.stale }
        try commitAddress(address, for: VehiclePlace(identity: identity, point: point), attempt: nil, deadlineMs: .max)
    }

    private func commitAddress(_ text: String, for place: VehiclePlace, attempt: AddressAttempt?, deadlineMs: Int64) throws {
        try store.update(identity: place.identity, nowMs: clock().gwmMilliseconds) { state, _ in
            try Task.checkCancellation()
            guard state.observed?.identity == place.identity, let current = VehiclePoint(state.snapshot),
                  place.point.covers(current), clock().gwmMilliseconds < deadlineMs else { throw SessionIdentityFailure.stale }
            if let attempt {
                guard state.addressAnchor?.id == attempt.area,
                      try store.db.load(AddressAttempt.self, from: AddressAttempt.file) == attempt
                else { throw SessionIdentityFailure.stale }
            }
            guard state.observed?.resolvedAddress == nil else { return }
            state.observed?.address = text
            state.observed?.addressLocale = WidgetProjection.addressMarker
            state.addressAnchor = AddressAnchor(place.point)
            try? store.db.remove(AddressAttempt.file)
        }
        Self.notifyChange()
    }
}
