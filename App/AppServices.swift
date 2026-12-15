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

/// Compare displayed measurements and sample minutes independently of fetches and ledger revisions.
struct WidgetContent: Equatable {
    let session: VehicleSession
    let projection: WidgetProjection?
    private let hasRetainedControls: Bool

    init(_ screen: VehicleScreen?) {
        session = screen?.session ?? .signedOut
        hasRetainedControls = screen?.projection?.hasRetainedControls == true
        var value = screen?.projection
        value?.version = 0
        value?.generatedAtMs = 0
        value?.lastFetchAtMs = nil
        // App-only sensors update frequently and are not rendered by the card.
        value?.comfort = nil
        value?.comfortControls = nil
        value?.engineTarget = nil
        value?.engineStartAcceptedAtMs = nil
        value?.engineRunning = nil
        value?.engineSampleAtMs = nil
        value?.lockSampleAtMs = screen?.projection?.lockSampleAtMs.map { $0 / 60_000 }
        value?.trunkSampleAtMs = screen?.projection?.trunkSampleAtMs.map { $0 / 60_000 }
        value?.sentinelSampleAtMs = screen?.projection?.sentinelSampleAtMs.map { $0 / 60_000 }
        value?.windowsSampleAtMs = screen?.projection?.windowsSampleAtMs.map { $0 / 60_000 }
        value?.sampleAtMs = screen?.projection?.sampleAtMs.map { $0 / 60_000 }
        projection = value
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
