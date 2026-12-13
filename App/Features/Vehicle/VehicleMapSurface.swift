import GWMCore
@preconcurrency import MapKit
import Network
import SwiftUI

struct VehicleMapViewport: Equatable {
    let place: VehiclePlace
    let size: CGSize
    let focusY: CGFloat
    let dark: Bool

    // Use the actual glass-panel gap as the point of interest in both MapKit renderers.
    var rect: MKMapRect {
        let point = MKMapPoint(place.coordinate)
        let unit = MKMapPointsPerMeterAtLatitude(place.latitude) * 1.4
        return MKMapRect(x: point.x - size.width * unit / 2, y: point.y - focusY * unit,
                         width: size.width * unit, height: size.height * unit)
    }

    @MainActor
    func snapshot() async throws -> VehicleMapSnapshot {
        let options = MKMapSnapshotter.Options()
        options.preferredConfiguration = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
        options.mapRect = rect
        options.size = size
        options.traitCollection = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        options.scale = min(2, 2_048 / max(size.width, size.height))
        let renderer = MKMapSnapshotter(options: options)
        let result = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await renderer.start()
        } onCancel: {
            Task { @MainActor in renderer.cancel() }
        }
        try Task.checkCancellation()
        let point = result.point(for: place.coordinate)
        guard CGRect(origin: .zero, size: result.image.size).contains(point), result.image.cgImage != nil else {
            throw URLError(.cannotDecodeContentData)
        }
        return VehicleMapSnapshot(viewport: self, image: result.image, point: point, created: .now)
    }
}

/// One in-memory entry owned by the vehicle view. No map image or coordinates go to disk.
struct VehicleMapSnapshot {
    static let lifetime: TimeInterval = 300
    let viewport: VehicleMapViewport
    let image: UIImage
    let point: CGPoint
    let created: Date

    func valid(for target: VehicleMapViewport, at now: Date) -> Bool {
        let age = now.timeIntervalSince(created)
        return viewport.place == target.place && viewport.dark == target.dark && age >= 0 && age < Self.lifetime
    }
}

struct VehicleMapSurface: View {
    let model: AppModel
    let viewport: VehicleMapViewport
    let retry: Int
    @State private var online: Bool?
    @State private var cached: VehicleMapSnapshot?
    @State private var failed: VehicleMapViewport?

    private struct Request: Equatable {
        let viewport: VehicleMapViewport
        let online: Bool
        let retry: Int
    }

    private var active: Bool {
        model.foreground && model.tab == .vehicle && model.identity?.matches(viewport.place.identity) == true
    }

    var body: some View {
        ZStack {
            if active, online == true, failed != viewport {
                Map(position: .constant(.rect(viewport.rect)), interactionModes: []) {
                    Annotation("车辆位置", coordinate: viewport.place.coordinate) { marker }
                        .annotationTitles(.hidden)
                }
                .id([viewport.place.latitude, viewport.place.longitude])
                .mapStyle(.standard(elevation: .flat, emphasis: .muted))
                .mapControls { }
            } else if active, let cached, cached.valid(for: viewport, at: .now) {
                fallback(cached)
            } else if active {
                Group {
                    if online == nil {
                        ProgressView("正在载入地图…")
                    } else {
                        Label("地图暂不可用，请刷新重试", systemImage: "map")
                    }
                }
                .font(.callout).padding(12).vehicleGlass(radius: 18)
                .frame(maxWidth: max(1, viewport.size.width - 44))
                .position(x: viewport.size.width / 2, y: viewport.focusY)
            }
        }
        .frame(width: viewport.size.width, height: viewport.size.height)
        .clipped().allowsHitTesting(false).privacySensitive()
        .task(id: active) {
            online = nil
            guard active else { return }
            for await up in Self.connectivity() {
                guard !Task.isCancelled else { return }
                online = up
            }
        }
        .task(id: Request(viewport: viewport, online: online == true && active, retry: retry)) {
            if cached?.valid(for: viewport, at: .now) != true { cached = nil }
            guard active, online == true, viewport.size.width > 0, viewport.size.height > 0 else { return }
            failed = nil
            do {
                // Coalesce layout changes and postpone work while the vehicle is moving.
                try await Task.sleep(for: .milliseconds(400))
                while !Task.isCancelled {
                    let fresh = try await viewport.snapshot()
                    guard !Task.isCancelled, active, online == true else { return }
                    cached = fresh
                    try await Task.sleep(for: .seconds(270))
                }
            } catch {
                if !Task.isCancelled, active, online == true { failed = viewport }
            }
        }
        .task(id: cached?.created) {
            guard let date = cached?.created else { return }
            let remaining = VehicleMapSnapshot.lifetime - Date.now.timeIntervalSince(date)
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            if !Task.isCancelled, cached?.created == date { cached = nil }
        }
    }

    private var marker: some View {
        VehicleMapMarker(model: model, identity: viewport.place.identity, revision: model.imageRevision)
    }

    private func fallback(_ entry: VehicleMapSnapshot) -> some View {
        // Fit the complete snapshot (including MapKit's logo) even if a refresh error changed the header height.
        let fit = min(viewport.size.width / entry.image.size.width, viewport.size.height / entry.image.size.height)
        let x = (viewport.size.width - entry.image.size.width * fit) / 2 + entry.point.x * fit
        let y = viewport.size.height - (entry.image.size.height - entry.point.y) * fit
        return ZStack(alignment: .bottom) {
            Image(uiImage: entry.image).resizable().scaledToFit().accessibilityHidden(true)
            marker.position(x: x, y: y)
            Text("离线快照 · Apple 地图 · \(entry.created.formatted(date: .omitted, time: .standard))")
                .font(.caption.weight(.medium)).monospacedDigit().multilineTextAlignment(.center)
                .padding(.horizontal, 10).padding(.vertical, 6).vehicleGlass(radius: 14)
                .frame(maxWidth: max(1, viewport.size.width - 28))
                .position(x: viewport.size.width / 2, y: viewport.focusY + 55)
        }
        .frame(width: viewport.size.width, height: viewport.size.height, alignment: .bottom)
    }

    private static func connectivity() -> AsyncStream<Bool> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in continuation.yield(path.status == .satisfied) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "vehicle.map.connectivity"))
        }
    }
}

private struct VehicleMapMarker: View {
    let model: AppModel
    let identity: ProjectionIdentity
    let revision: Int
    @State private var artwork: UIImage?

    var body: some View {
        Group {
            if let artwork {
                Image(uiImage: artwork).resizable().scaledToFit().padding(3)
            } else {
                Image(systemName: "car.fill").font(.title2.weight(.semibold)).foregroundStyle(.white)
            }
        }
        .frame(width: 48, height: 48).background(.blue.gradient).clipShape(Circle())
        .overlay(Circle().stroke(.white, lineWidth: 3))
        .shadow(color: .black.opacity(0.22), radius: 5, y: 3)
        .background(Circle().fill(.blue.opacity(0.16)).padding(-9))
        .accessibilityElement().accessibilityLabel("车辆位置")
        .task(id: revision) {
            artwork = nil
            let data = await model.artwork(.marker, for: identity)
            guard !Task.isCancelled, model.identity?.matches(identity) == true, revision == model.imageRevision else { return }
            if let data { artwork = UIImage(data: data) }
        }
    }
}
