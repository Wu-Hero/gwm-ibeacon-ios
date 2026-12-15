import Foundation
import GWMCore
import GWMKit
import WidgetKit
import UIKit

/// Adapts the shared runtime to operations replaceable in an isolated app host.
@MainActor
struct AppServices {
    typealias PollHandler = @MainActor @Sendable (PollEvent) -> Void

    let canRequestCode: Bool
    let canLogin: Bool
    let canControl: Bool
    var current: @MainActor () async throws -> VehicleScreen
    var requestCode: @MainActor (String) async throws -> Void
    var login: @MainActor (String, String) async throws -> VehicleChoices
    var loadVehicles: @MainActor () async throws -> VehicleChoices
    var select: @MainActor (String, VehicleChoices) async throws -> ProjectionIdentity
    var signOut: @MainActor () async throws -> Void
    var perform: @MainActor (VehicleCommand, ProjectionIdentity, String) async throws -> CommandOutcome
    var changes: @MainActor () -> AsyncStream<Void>
    var startPolling: @MainActor (ProjectionIdentity, @escaping PollHandler) async -> Void
    var stopPolling: @MainActor () async -> Void
    var manualRefresh: @MainActor () async -> Void
    var geocode: @MainActor (VehiclePlace) async throws -> String?
    var saveAddress: @MainActor (String, VehiclePlace) async throws -> Void
    var parkingInfo: @MainActor (ProjectionIdentity) async throws -> ParkingInfo
    var parkingImage: @MainActor (ParkingPhoto) async throws -> Data = { try await $0.imageData() }
    var runtime: VehicleRuntime?
    var loginIssue: String?
    var isStandalone = false
    var canQuery = true

    static func live() async throws -> Self {
        let access = try await AppBootstrap.application(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
        return connected(access)
    }

    static func connected(_ access: ApplicationAccess) -> Self {
        let runtime = access.runtime
        @Sendable func online() throws -> VehicleRuntime {
            guard let runtime else { throw BootstrapFailure.configuration }
            return runtime
        }
        return Self(
            canRequestCode: access.canRequestCode,
            canLogin: runtime?.canLogin == true,
            canControl: runtime?.canControl == true,
            current: { try await access.observations.current() },
            requestCode: { try await access.requestCode(phone: $0) },
            login: { try await online().login(phone: $0, code: $1) },
            loadVehicles: { try await online().service.loadVehicles() },
            select: { try await online().service.select(vin: $0, from: $1) },
            signOut: { try await access.signOut() },
            perform: { try await online().perform($0, for: $1, observedAtTap: $2) },
            changes: { VehicleObservationService.changes() },
            startPolling: { identity, receive in
                guard let runtime else { return }
                await runtime.polling.start(
                    for: identity, lowPower: { ProcessInfo.processInfo.isLowPowerModeEnabled }
                ) { event in
                    receive(event)
                }
            },
            stopPolling: { await runtime?.polling.stop() },
            manualRefresh: { await runtime?.polling.manualRefresh() },
            geocode: { try await $0.reverseGeocode() },
            saveAddress: { text, place in
                try await access.observations.saveAddress(
                    text, for: place.identity, latitude: place.latitude, longitude: place.longitude
                )
            },
            parkingInfo: { try await online().service.parkingInfo(for: $0) },
            runtime: runtime, loginIssue: access.loginIssue, isStandalone: access.isStandalone,
            canQuery: runtime != nil
        )
    }
}

/// Only card content, action bindings and pending deadlines can cause a reload.
struct WidgetContent: Equatable {
    let session: VehicleSession
    private let fetchMinute: Int64?
    private let hasData: Bool
    private let refreshFailed: Bool
    private let rangeKm, evRangeKm, fuelRangeKm: Int?
    private let tireNormal, windowsClosed, locked, trunkOpen, sentinelOn: Bool?
    private let address: String?
    private let controls: [WidgetProjection.Control?]
    private let canToggleTrunk, canToggleSentinel: Bool
    private let nextConfirmation: Int64?

    init(_ screen: VehicleScreen?) {
        session = screen?.session ?? .signedOut
        let value = screen?.projection
        hasData = (value?.sampleAtMs ?? 0) > 0
        fetchMinute = hasData ? value?.lastFetchAtMs.flatMap { $0 > 0 ? $0 / 60_000 : nil } : nil
        refreshFailed = value?.refreshFailed == true
        rangeKm = value?.rangeKm
        evRangeKm = value?.evRangeKm
        fuelRangeKm = value?.fuelRangeKm
        tireNormal = value?.tireNormal
        windowsClosed = value?.windowsClosed
        locked = value?.locked
        trunkOpen = value?.trunkOpen
        sentinelOn = value?.sentinelOn
        address = value?.address
        controls = [value?.doorControl, value?.trunkControl, value?.sentinelControl]
        let date = Date(timeIntervalSince1970: Double(value?.generatedAtMs ?? 0) / 1_000)
        canToggleTrunk = ControlRequest.trunk(value).map {
            VehicleActionPolicy.allowed($0, in: value, at: date, source: .widget)
        } ?? false
        canToggleSentinel = ControlRequest.sentinel(value).map {
            VehicleActionPolicy.allowed($0, in: value, at: date, source: .widget)
        } ?? false
        nextConfirmation = value?.nextConfirmationAtMs
    }
}

@MainActor
final class WidgetUpdates {
    private let reload: @MainActor () -> Void
    private var last: WidgetContent?
    private var pending: Task<Void, Never>?

    init(reload: @escaping @MainActor () -> Void) {
        self.reload = reload
    }

    static func live() -> WidgetUpdates {
        WidgetUpdates { WidgetCenter.shared.reloadTimelines(ofKind: "CarKeyWidget") }
    }

    func observe(_ screen: VehicleScreen?, force: Bool = false) {
        let next = WidgetContent(screen)
        let changed = last != nil && last != next
        last = next
        guard (changed || force), pending == nil else { return }
        // A fixed window still delivers when measurements change continuously.
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.flush()
        }
    }

    func flush() {
        guard let pending else { return }
        pending.cancel()
        self.pending = nil
        reload()
    }
}
