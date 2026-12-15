import CoreGraphics
import CryptoKit
import Foundation
import GWMCore
import ImageIO
import UniformTypeIdentifiers

public enum VehicleArtworkKind: String, Sendable {
    case vehicle, marker, controlBackground

    var maxPixels: Int {
        switch self {
        case .vehicle: 512
        case .marker: 192
        case .controlBackground: 1600
        }
    }

    /// The full-screen page background keeps photographic detail in JPEG; the two
    /// transparent-capable artwork kinds stay lossless PNG.
    fileprivate var contentType: UTType { self == .controlBackground ? .jpeg : .png }
    fileprivate var fileExtension: String { self == .controlBackground ? "jpg" : "png" }
}

public enum VehicleArtworkError: Error, LocalizedError, Sendable, Equatable {
    case tooLarge, invalidImage

    public var errorDescription: String? {
        switch self {
        case .tooLarge: "图片超过 2 MB，请选择较小的图片。"
        case .invalidImage: "无法读取图片，请选择有效的 PNG、JPEG、HEIC 或 WebP 静态图片。"
        }
    }
}

/// An import draft contains only the pixels the user can preview and save.
public struct VehicleArtwork: Sendable {
    public static let byteLimit = 2 * 1024 * 1024
    public let kind: VehicleArtworkKind
    public let data: Data

    public init(_ bytes: Data, for kind: VehicleArtworkKind) async throws {
        try Task.checkCancellation()
        let source = try Self.source(bytes, storedAs: nil)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: kind.maxPixels
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              max(thumbnail.width, thumbnail.height) <= kind.maxPixels,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: thumbnail.width, height: thumbnail.height,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw VehicleArtworkError.invalidImage
        }
        // Flatten orientation and color into a fresh RGBA bitmap. Never copy source properties or profiles.
        canvas.draw(thumbnail, in: CGRect(x: 0, y: 0, width: CGFloat(thumbnail.width), height: CGFloat(thumbnail.height)))
        let output = NSMutableData()
        let properties: CFDictionary? = kind == .controlBackground
            ? [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary : nil
        guard let pixels = canvas.makeImage(),
              let destination = CGImageDestinationCreateWithData(
                  output, kind.contentType.identifier as CFString, 1, nil) else {
            throw VehicleArtworkError.invalidImage
        }
        CGImageDestinationAddImage(destination, pixels, properties)
        guard CGImageDestinationFinalize(destination), output.length > 0 else {
            throw VehicleArtworkError.invalidImage
        }
        guard output.length <= Self.byteLimit else { throw VehicleArtworkError.tooLarge }
        try Task.checkCancellation()
        self.kind = kind
        data = output as Data
    }

    fileprivate static func source(_ bytes: Data, storedAs kind: VehicleArtworkKind?) throws -> CGImageSource {
        guard bytes.count <= byteLimit else { throw VehicleArtworkError.tooLarge }
        let stored: [UTType] = kind == nil ? [.png, .jpeg, .heic, .heif, .webP] : [kind?.contentType ?? .png]
        let edge = kind?.maxPixels ?? 16_384
        guard !bytes.isEmpty,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source), stored.contains(where: { $0.identifier == type as String }),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...edge).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...edge).contains(height),
              width * height <= 64_000_000 else { throw VehicleArtworkError.invalidImage }
        return source
    }
}

/// Construct and use only within the session transaction. Epoch fences access, but the
/// on-disk key survives switching away and back to the same account and vehicle.
struct VehicleArtworkStore {
    private let files: AtomicJSONStore
    private let kind: VehicleArtworkKind
    private let url: URL

    init(_ kind: VehicleArtworkKind, for identity: ProjectionIdentity, files: AtomicJSONStore) throws {
        guard let account = identity.ssoId, let vin = identity.vin,
              try files.session()?.vehicleIdentity?.matches(identity) == true else { throw SessionIdentityFailure.stale }
        let key = Data("\(account.utf8.count):\(account)\(vin)".utf8)
        let hash = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        self.files = files
        self.kind = kind
        url = files.layout.directory("artwork").appendingPathComponent("\(hash)-\(kind.rawValue).\(kind.fileExtension)")
    }

    func load() throws -> Data? {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: VehicleArtwork.byteLimit + 1) ?? Data()
            _ = try VehicleArtwork.source(data, storedAs: kind)
            return data
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        } catch CocoaError.fileReadNoPermission {
            throw StorageError.protectedData
        }
    }

    fileprivate func replace(with image: VehicleArtwork?) throws {
        try Task.checkCancellation()
        if let image {
            try files.layout.ensureDirectory(url.deletingLastPathComponent())
            try files.writeProtected(image.data, to: url)
        } else {
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { return }
        }
    }
}

public extension VehicleRuntime {
    func artwork(_ kind: VehicleArtworkKind, for identity: ProjectionIdentity) async throws -> Data? {
        try observations.store.db.transaction { files in
            try Task.checkCancellation()
            return try VehicleArtworkStore(kind, for: identity, files: files).load()
        }
    }

    func saveArtwork(_ image: VehicleArtwork, for identity: ProjectionIdentity) async throws {
        try updateArtwork(image.kind, with: image, for: identity)
    }

    func resetArtwork(_ kind: VehicleArtworkKind, for identity: ProjectionIdentity) async throws {
        try updateArtwork(kind, with: nil, for: identity)
    }

    private func updateArtwork(_ kind: VehicleArtworkKind, with image: VehicleArtwork?, for identity: ProjectionIdentity) throws {
        guard role == .app else { throw BootstrapFailure.configuration }
        try observations.store.db.transaction { files in
            try VehicleArtworkStore(kind, for: identity, files: files).replace(with: image)
        }
        VehicleObservationService.notifyChange()
    }
}
