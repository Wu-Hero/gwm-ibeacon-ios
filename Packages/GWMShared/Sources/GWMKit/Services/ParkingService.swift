import Foundation
import GWMCore

public struct ParkingInfo: Sendable, Equatable {
    public let parkingLot: String?
    public var parkingLabel: String? {
        parkingLot.map { $0.contains("车位") ? $0 : "车位 \($0)" }
    }
    public let parkingTimeMs: Int64?
    public let images: [ParkingPhoto]
    public let hasUnavailablePhotos: Bool
}

public struct ParkingPhoto: Sendable, Equatable {
    public enum Direction: Int, Sendable {
        case parkingSpace, front, back, left, right, other

        init(_ type: String?) {
            switch type?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
            case "PARKING_SPACE": self = .parkingSpace
            case "FRONT": self = .front
            case "BACK", "REAR": self = .back
            case "LEFT": self = .left
            case "RIGHT": self = .right
            default: self = .other
            }
        }
    }

    public let direction: Direction
    public let caption: String?
    let url: URL

    public func imageData() async throws -> Data {
        try await ParkingImageDownload.fetch(url)
    }
}

struct ParkingService: Sendable {
    let gateway: GatewayClient

    func fetch(vin: String, accessToken: String) async throws -> ParkingInfo {
        try Task.checkCancellation()
        let request = GatewayRequest(
            host: .vehicleTSP, method: "GET",
            path: "/cobdm/hu-parkfinder/app/parkfinder/v1.0/query/parkingInfoV2",
            rawQuery: "vin=" + vin, gateway: .vehicle
        )
        let response = try await gateway.send(request, session: .init(accessToken: accessToken, vin: vin))
        try Task.checkCancellation()
        return try Self.parse(response.data, vin: vin)
    }

    /// Both the envelope's data and its images field may contain JSON encoded as text.
    static func parse(_ payload: JSONValue?, vin: String) throws -> ParkingInfo {
        let value = payload?.decodedJSONValue
        if value == nil || value == .null || value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) == "" {
            return ParkingInfo(parkingLot: nil, parkingTimeMs: nil, images: [], hasUnavailablePhotos: false)
        }
        guard let data = value?.objectValue else { throw GatewayFailure.invalidEnvelope }
        if let reported = data["vin"], reported != .null,
           VehicleIdentity.normalizedVIN(reported.stringValue ?? "") != vin {
            throw SessionIdentityFailure.stale
        }
        let raw = data["images"]?.decodedJSONValue ?? .null
        let items = raw.arrayValue ?? []
        var incomplete = raw != .null && raw != .string("") && raw.arrayValue == nil
        var photos: [ParkingPhoto] = []
        var seen = Set<URL>()
        for item in items.prefix(32) {
            let fields = item.decodedJSONValue?.objectValue
            guard let text = (fields?["url"]?.stringValue ?? item.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  text.utf8.count <= 8_192, let url = URL(string: text), ParkingImageDownload.permits(url) else {
                incomplete = true
                continue
            }
            guard seen.insert(url).inserted else { continue }
            let direction = ParkingPhoto.Direction(fields?["type"]?.stringValue)
            photos.append(.init(direction: direction, caption: label(fields?["description"]), url: url))
        }
        photos.sort { $0.direction.rawValue < $1.direction.rawValue }
        let lot = label(data["parkingLot"]).flatMap { number -> String? in
            let placeholders = ["-", "--", "—", "–", "n/a", "nil", "(null)", "<null>", "未知", "暂无", "暂无车位", "暂无车位号", "无"]
            return placeholders.contains(number.lowercased()) ? nil : number
        }
        return ParkingInfo(parkingLot: lot, parkingTimeMs: timestamp(data["parkingTime"]),
                           images: Array(photos.prefix(8)), hasUnavailablePhotos: incomplete || photos.count > 8 || items.count > 32)
    }

    private static func label(_ value: JSONValue?) -> String? {
        if let number = value?.numberValue, let integer = Int64(exactly: number) { return String(integer) }
        guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.lowercased() != "null" else { return nil }
        return String(text.prefix(96))
    }

    private static func timestamp(_ value: JSONValue?) -> Int64? {
        guard let number = value?.numberValue ?? label(value).flatMap(Double.init),
              let stamp = Int64(exactly: number), stamp > 0, stamp < 253_402_300_800_000 else { return nil }
        return stamp < 10_000_000_000 ? stamp * 1_000 : stamp
    }
}

/// Private, single-use image sessions. Never hand the signed gateway request or its headers to a CDN.
final class ParkingImageDownload: NSObject, URLSessionTaskDelegate {
    static let byteLimit = 4 * 1_024 * 1_024

    static func permits(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionTransport.dynamicConfiguration()
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 20
        return config
    }

    static func request(for url: URL) -> URLRequest? {
        guard permits(url) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpShouldHandleCookies = false
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url.flatMap { Self.request(for: $0) })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    static func fetch(_ url: URL) async throws -> Data {
        try Task.checkCancellation()
        guard let request = request(for: url) else { throw URLError(.badURL) }
        let session = URLSession(configuration: configuration(), delegate: ParkingImageDownload(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            try validate(response)
            return try await read(bytes)
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let url = http.url, permits(url),
              let mime = http.mimeType?.lowercased(), mime.hasPrefix("image/") || mime == "application/octet-stream" else {
            throw URLError(.badServerResponse)
        }
        guard http.expectedContentLength <= byteLimit else { throw URLError(.dataLengthExceedsMaximum) }
    }

    /// Enforce the limit on the actual decoded stream even with a missing or inaccurate Content-Length.
    static func read<Bytes: AsyncSequence>(_ bytes: Bytes, limit: Int = byteLimit) async throws -> Data where Bytes.Element == UInt8 {
        var data = Data()
        for try await byte in bytes {
            if data.count.isMultiple(of: 16_384) { try Task.checkCancellation() }
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard !data.isEmpty else { throw URLError(.zeroByteResource) }
        return data
    }
}
