import Foundation
import GWMCore
import XCTest
@testable import GWMKit

enum Fixture {
    static let vin = "ABC12345678901234"
    static let otherVIN = "XYZ12345678901234"
    static let now = Date(timeIntervalSince1970: 1_760_000_000)
    static let signing = SigningCredentials(appKey: "synthetic", authSecret: "synthetic")
    static let account = AccountCredentials(
        secret32: String(repeating: "a", count: 32), secret36: String(repeating: "b", count: 36), aesPassword: "test"
    )

    static func session(epoch: String = "first", vin: String? = Fixture.vin) -> SessionFile {
        SessionFile(
            identityEpoch: epoch, sessionRevision: 1, ssoId: "user", phone: "13800000000",
            accessToken: "AT", accessTokenExpiresAt: 1_761_000_000,
            securityToken: "ST", securityTokenExpiresAt: 1_762_000_000,
            ssoToken: "SSO", deviceId: "test-device-id", vin: vin, updatedAtMs: now.gwmMilliseconds
        )
    }
}

extension SessionStore {
    /// Only fixtures can install arbitrary snapshots without a lifecycle transition.
    func seed(_ value: SessionFile) throws {
        try db.transaction { try $0.save(value, to: Self.fileName) }
    }
}

class ServiceTestCase: XCTestCase {
    var layout: StorageLayout!
    var store: SessionStore { SessionStore(layout: layout) }
    var ledger: CommandLedgerStore { CommandLedgerStore(layout: layout) }

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        layout = StorageLayout(root: root)
        try layout.ensureDirectory(root)
    }

    override func tearDownWithError() throws {
        if let layout { try? FileManager.default.removeItem(at: layout.root) }
    }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = Fixture.now
    var now: Date { lock.withLock { instant } }
    func advance(_ seconds: TimeInterval) { lock.withLock { instant = instant.addingTimeInterval(seconds) } }
}

/// Explicit rendezvous for inserting a second caller during a simulated request.
actor TestLatch {
    private var open = false

    func wait(file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !open {
            if Task.isCancelled { return }
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for test rendezvous", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func signal() { open = true }
}

actor MockTransport: HTTPTransporting {
    typealias Reply = @Sendable (URLRequest) async throws -> (Int, String)
    private let respond: Reply
    private var requests: [URLRequest] = []
    init(_ respond: @escaping Reply) { self.respond = respond }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (code, body) = try await respond(request)
        let http = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), http)
    }

    func count(_ suffix: String = "") -> Int {
        requests.filter { suffix.isEmpty || $0.url?.path.hasSuffix(suffix) == true }.count
    }
}

func diagnosticEvents(_ data: Data) throws -> [DiagnosticEvent] {
    try String(decoding: data, as: UTF8.self).split(separator: "\n").map {
        try JSONDecoder().decode(DiagnosticEvent.self, from: Data($0.utf8))
    }
}
