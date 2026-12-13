import Foundation

/// Minimal transport port. It only reports what the network did: status code
/// plus bytes. It never refreshes credentials, retries, or re-signs anything.
public protocol HTTPTransporting: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public enum HTTPTransportError: Error, Sendable, Equatable {
    case notHTTPResponse
    case cancelled
    case transport(String)
}

/// `URLSession`-backed transport for dynamic gateway traffic. Per §7.7 of the
/// architecture document, no response may come from a shared `URLCache`: the
/// cache is disabled on both the session and every request.
public struct URLSessionTransport: HTTPTransporting, @unchecked Sendable {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = URLSessionTransport.dynamicConfiguration()) {
        self.session = URLSession(configuration: configuration)
    }

    public static func dynamicConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        return configuration
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw HTTPTransportError.notHTTPResponse
            }
            return (data, http)
        } catch let error as HTTPTransportError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw HTTPTransportError.cancelled
        } catch {
            throw HTTPTransportError.transport(error.localizedDescription)
        }
    }
}
