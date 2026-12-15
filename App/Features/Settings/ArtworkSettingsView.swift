import CoreTransferable
import Foundation
import GWMCore
import GWMDesign
import GWMKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ArtworkSettingsView: View {
    let model: AppModel
    let identity: ProjectionIdentity

    var body: some View {
        ScrollView {
            if model.identity == identity, let runtime = model.runtime {
                VStack(alignment: .leading, spacing: 16) {
                    Text("图片仅保存在本机，按账号和车辆分别管理。支持 PNG、JPEG、HEIC 和 WebP 静态图片，每张不超过 2 MB。")
                        .font(.footnote).foregroundStyle(.secondary)
                    ArtworkEditor(model: model, runtime: runtime, identity: identity, kind: .controlBackground)
                    ArtworkEditor(model: model, runtime: runtime, identity: identity, kind: .vehicle)
                    ArtworkEditor(model: model, runtime: runtime, identity: identity, kind: .marker)
                }
                .id(identity.identityEpoch)
                .frame(maxWidth: 620).padding()
            } else {
                ContentUnavailableView("当前车辆不可用", systemImage: "car.side")
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("自定义图片")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Read a bounded prefix while the picker grants access to the temporary file.
private struct PickedArtwork: Transferable {
    let bytes: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { item in
            let handle = try FileHandle(forReadingFrom: item.file)
            defer { try? handle.close() }
            let bytes = try handle.read(upToCount: VehicleArtwork.byteLimit + 1) ?? Data()
            return PickedArtwork(bytes: bytes)
        }
    }
}

private struct ArtworkEditor: View {
    let model: AppModel
    let runtime: VehicleRuntime
    let identity: ProjectionIdentity
    let kind: VehicleArtworkKind
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.redactionReasons) private var redaction
    @State private var selection: PhotosPickerItem?
    @State private var saved: Data?
    @State private var draft: VehicleArtwork?
    @State private var loading = true
    @State private var saving = false
    @State private var confirmingReset = false
    @State private var corrupt = false
    @State private var readFailed = false
    @State private var error: String?

    private var title: String {
        switch kind {
        case .controlBackground: "车控页背景图片"
        case .vehicle: "小组件车辆图片"
        case .marker: "地图定位图标"
        }
    }

    private var symbol: String {
        switch kind {
        case .controlBackground: "photo.on.rectangle.angled"
        case .vehicle: "car.side.fill"
        case .marker: "location.fill"
        }
    }
    private var busy: Bool { loading || selection != nil || saving }
    private var hasCustomImage: Bool { saved != nil || corrupt }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: symbol)
                .font(.headline).accessibilityAddTraits(.isHeader)
            preview
            if let error {
                Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.red)
            }
            if readFailed {
                Button("重新读取") { Task { await read() } }.disabled(busy)
            } else {
                actions.disabled(!model.available || busy)
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
        .task(id: model.imageRevision) { await read() }
        .task(id: selection) {
            if let selection { await prepare(selection) }
        }
        .confirmationDialog("恢复默认\(title)？", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("恢复默认", role: .destructive) { commit(nil) }
            Button("取消", role: .cancel) { confirmingReset = false }
        } message: {
            Text("将移除当前车辆的这张自定义图片。")
        }
    }

    private var preview: some View {
        let data = draft?.data ?? saved
        let description = draft != nil ? "待保存" : (saved == nil ? "默认" : "自定义")
        return ZStack {
            if busy {
                ProgressView()
            } else if kind == .vehicle {
                VehicleWidgetArtwork(data: data).padding(8)
            } else if kind == .controlBackground {
                if redaction.isEmpty, let data, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(maxWidth: .infinity).frame(height: 112).clipped()
                } else {
                    Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                }
            } else {
                Group {
                    if redaction.isEmpty, let data, let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFit().padding(3)
                    } else {
                        Image(systemName: "car.fill").font(.title2.weight(.semibold)).foregroundStyle(.white)
                    }
                }
                .frame(width: 48, height: 48).background(.blue.gradient).clipShape(Circle())
                .overlay(Circle().stroke(.white, lineWidth: 3))
                .background(Circle().fill(.blue.opacity(0.16)).padding(-9))
            }
        }
        .frame(maxWidth: .infinity).frame(height: kind == .marker ? 84 : 112)
        .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)预览")
        .accessibilityValue(busy ? "处理中" : description)
        .privacySensitive()
    }

    private var actions: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            if let draft {
                Button("保存图片") { commit(draft) }
                    .buttonStyle(.borderedProminent).accessibilityLabel("保存\(title)")
                Button("取消") { self.draft = nil; error = nil }
            } else {
                PhotosPicker(selection: $selection, matching: .images, preferredItemEncoding: .current) {
                    Label(hasCustomImage ? "替换图片" : "选择图片", systemImage: "photo.on.rectangle")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel((hasCustomImage ? "替换" : "选择") + title)
                Button("恢复默认") { confirmingReset = true }
                    .disabled(!hasCustomImage).accessibilityLabel("恢复默认\(title)")
            }
        }
        .buttonStyle(.bordered).controlSize(.large)
    }

    private func read() async {
        loading = true
        defer { loading = false }
        do {
            let data = try await runtime.artwork(kind, for: identity)
            guard !Task.isCancelled, model.identity == identity else { return }
            saved = data
            readFailed = false
            corrupt = false
            error = nil
        } catch {
            guard !Task.isCancelled, model.identity == identity else { return }
            corrupt = error is VehicleArtworkError
            readFailed = !corrupt
            self.error = corrupt ? "图片已损坏，可替换图片或恢复默认。" : "无法读取图片，请解锁设备后重试。"
        }
    }

    private func prepare(_ item: PhotosPickerItem) async {
        defer { if selection == item { selection = nil } }
        do {
            guard let picked = try await item.loadTransferable(type: PickedArtwork.self) else {
                throw VehicleArtworkError.invalidImage
            }
            let image = try await VehicleArtwork(picked.bytes, for: kind)
            guard !Task.isCancelled, selection == item, model.identity == identity else { return }
            draft = image
            error = nil
        } catch {
            guard !Task.isCancelled, selection == item, model.identity == identity else { return }
            self.error = (error as? VehicleArtworkError)?.errorDescription ?? "无法载入照片，请重新选择。"
        }
    }

    private func commit(_ image: VehicleArtwork?) {
        guard !busy, model.available, model.identity == identity else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                if let image {
                    try await runtime.saveArtwork(image, for: identity)
                } else {
                    try await runtime.resetArtwork(kind, for: identity)
                }
                guard model.identity == identity else { return }
                saved = image?.data
                draft = nil
                corrupt = false
                error = nil
                model.artworkChanged()
            } catch {
                self.error = "图片未更新，请稍后重试。"
            }
        }
    }
}
