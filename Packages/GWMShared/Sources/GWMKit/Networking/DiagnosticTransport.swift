import Foundation

/// Observe the transport boundary so each retry and each thrown request counts once.
/// Neither the request nor response bytes ever cross into the logger.
struct DiagnosticTransport: HTTPTransporting {
    private let base: any HTTPTransporting
    private let layout: StorageLayout
    private let clock: @Sendable () -> Date

    init(base: any HTTPTransporting, layout: StorageLayout, clock: @escaping @Sendable () -> Date) {
        self.base = base
        self.layout = layout
        self.clock = clock
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let start = clock()
        var status: Int?
        defer {
            let end = clock()
            let duration = max(0, end.timeIntervalSince(start))
            var event = DiagnosticEvent(
                ts: end.gwmMilliseconds, kind: "network", http: status,
                latencyMs: Int((min(duration, 86_400) * 1_000).rounded()),
                outcome: status.map { (200..<300).contains($0) ? "ok" : "httpError" } ?? "transportError"
            )
            if request.httpMethod == "GET", request.url?.lastPathComponent == DiagnosticInterface.getLastStatus.rawValue {
                event.interface = .getLastStatus
            }
            try? DiagnosticsLog(layout: layout, now: { end }).append(event)
        }
        let response = try await base.send(request)
        status = response.1.statusCode
        return response
    }
}
