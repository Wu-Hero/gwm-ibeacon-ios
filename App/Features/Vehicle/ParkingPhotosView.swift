import GWMCore
import GWMKit
import ImageIO
import SwiftUI

struct ParkingPhotosView: View {
    let model: AppModel
    let identity: ProjectionIdentity
    @Environment(\.dismiss) private var dismiss
    @State private var request = UUID()
    @State private var info: ParkingInfo?
    @State private var failed = false
    @State private var preview: ParkingPreview?

    private var current: Bool {
        model.foreground && model.tab == .vehicle && model.identity?.matches(identity) == true
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if current {
                    VStack(alignment: .leading, spacing: 16) {
                        if let info {
                            gallery(info)
                        } else if failed {
                            unavailable("无法查询停车信息", message: "请检查网络连接后重试。")
                        } else {
                            ProgressView("正在查询停车信息…").frame(maxWidth: .infinity).padding(.top, 80)
                        }
                    }
                    .frame(maxWidth: 680).padding().privacySensitive()
                    .task(id: request) { await load(request) }
                    .sheet(item: $preview) { item in
                        if current { ParkingZoom(preview: item) }
                    }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("停车照片").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("重新查询", systemImage: "arrow.clockwise", action: reload)
                        .disabled(!current || (info == nil && !failed))
                }
            }
        }
        .onChange(of: current) { _, active in
            if !active { preview = nil; info = nil; dismiss() }
        }
    }

    @ViewBuilder private func gallery(_ info: ParkingInfo) -> some View {
        if info.parkingLot != nil || info.parkingTimeMs != nil || !info.images.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("车位 \(VehicleText.value(info.parkingLot))", systemImage: "parkingsign.square.fill")
                    .font(.title3.bold()).accessibilityAddTraits(.isHeader)
                Label("停车时间 \(VehicleText.time(info.parkingTimeMs))", systemImage: "clock")
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            .vehiclePanel()
        }
        if info.images.isEmpty {
            unavailable(info.hasUnavailablePhotos ? "照片不可用" : "暂无停车照片",
                        message: info.hasUnavailablePhotos ? "照片链接无效，请重新查询。" : "车辆暂未上传停车照片。")
        } else {
            if info.hasUnavailablePhotos {
                VStack(alignment: .leading) {
                    Label("部分照片暂不可用", systemImage: "exclamationmark.triangle")
                    Button("重新查询", action: reload).buttonStyle(.bordered)
                }
                .font(.subheadline)
            }
            ForEach(info.images.indices, id: \.self) { index in
                ParkingPhotoCard(photo: info.images[index], model: model, identity: identity) { preview = $0 }
            }
            .id(request)
        }
    }

    private func unavailable(_ title: String, message: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: "photo.on.rectangle.angled")
        } description: {
            Text(message)
        } actions: {
            Button("重试", action: reload).buttonStyle(.borderedProminent)
        }
    }

    private func reload() {
        info = nil
        failed = false
        request = UUID()
    }

    private func load(_ id: UUID) async {
        guard current, info == nil, !failed, !Task.isCancelled else { return }
        guard let service = model.runtime?.service else { failed = true; return }
        do {
            let response = try await service.parkingInfo(for: identity)
            guard !Task.isCancelled, current, request == id else { return }
            info = response
        } catch {
            guard !Task.isCancelled, current, request == id else { return }
            failed = true
        }
    }
}

private struct ParkingPhotoCard: View {
    let photo: ParkingPhoto
    let model: AppModel
    let identity: ProjectionIdentity
    let show: (ParkingPreview) -> Void
    @State private var request = UUID()
    @State private var image: CGImage?
    @State private var failed = false

    private var title: String {
        switch photo.direction {
        case .parkingSpace: "车位"
        case .front: "车前"
        case .back: "车后"
        case .left: "左侧"
        case .right: "右侧"
        case .other: "停车实拍"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if let image {
                Button {
                    show(ParkingPreview(title: title, image: image))
                } label: {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .clipShape(.rect(cornerRadius: 15))
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "plus.magnifyingglass").padding(10)
                                .background(.regularMaterial, in: Circle()).padding(8)
                        }
                }
                .buttonStyle(.plain).accessibilityLabel("放大\(title)照片")
            } else if failed {
                Label("这张照片加载失败", systemImage: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                Button("重试\(title)照片") { failed = false; request = UUID() }.buttonStyle(.bordered)
            } else {
                ProgressView("正在加载\(title)照片…").frame(maxWidth: .infinity, minHeight: 100)
            }
            if let caption = photo.caption { Text(caption).font(.caption).foregroundStyle(.secondary) }
        }
        .vehiclePanel()
        .task(id: request) { await load(request) }
    }

    private func load(_ id: UUID) async {
        guard image == nil, !failed, model.identity?.matches(identity) == true, !Task.isCancelled else { return }
        let data = try? await photo.imageData()
        guard !Task.isCancelled, let owner = model.identity, owner.matches(identity), request == id else { return }
        let decoded = await ParkingImageDecoder.shared.decode(data)
        guard !Task.isCancelled, model.identity?.matches(identity) == true, model.foreground, request == id else { return }
        image = decoded
        failed = decoded == nil
    }
}

/// Serialize and downsample untrusted camera images before the sheet retains them.
actor ParkingImageDecoder {
    static let shared = ParkingImageDecoder()

    func decode(_ data: Data?) -> CGImage? {
        guard !Task.isCancelled, let data,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...12_000).contains(width), (1...12_000).contains(height), width * height <= 36_000_000 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceShouldCacheImmediately: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 1_440]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private struct ParkingPreview: Identifiable {
    let id = UUID()
    let title: String
    let image: CGImage
}

private struct ParkingZoom: View {
    let preview: ParkingPreview
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let factor = bounded(scale * magnification)
                ScrollView([.vertical, .horizontal]) {
                    Image(decorative: preview.image, scale: 1).resizable().scaledToFit()
                        .frame(width: proxy.size.width * factor, height: proxy.size.height * factor)
                        .accessibilityLabel("\(preview.title)照片")
                }
                .defaultScrollAnchor(.center).scrollIndicators(.hidden)
                .simultaneousGesture(MagnifyGesture()
                    .updating($magnification) { value, state, _ in state = value.magnification }
                    .onEnded { scale = bounded(scale * $0.magnification) })
                .onTapGesture(count: 2) { scale = scale == 1 ? 2 : 1 }
            }
            .privacySensitive().background(.black)
            .navigationTitle(preview.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("缩小", systemImage: "minus.magnifyingglass") { scale = bounded(scale / 1.5) }
                        .disabled(scale <= 1)
                    Spacer()
                    Button(Double(scale).formatted(.percent.precision(.fractionLength(0)))) { scale = 1 }
                        .accessibilityLabel("恢复原始大小")
                    Spacer()
                    Button("放大", systemImage: "plus.magnifyingglass") { scale = bounded(scale * 1.5) }
                        .disabled(scale >= 4)
                }
            }
        }
    }

    private func bounded(_ factor: CGFloat) -> CGFloat { min(max(factor, 1), 4) }
}
