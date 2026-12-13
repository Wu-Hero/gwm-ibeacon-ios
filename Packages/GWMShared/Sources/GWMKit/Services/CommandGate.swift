import Foundation

/// Serialises command starts so two `sendCmd` calls are never closer than
/// three seconds (§7.4, measured against the live gateway). Waiting inside the
/// actor is intentional: callers queue instead of racing.
public actor CommandGate {
    public static let minimumSpacing: TimeInterval = 3

    private let spacing: TimeInterval
    private let clock: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    private var lastStart: Date?

    public init(
        spacing: TimeInterval = CommandGate.minimumSpacing,
        clock: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.spacing = spacing
        self.clock = clock
        self.sleep = sleep
    }

    public func waitForTurn() async {
        if let lastStart {
            let elapsed = clock().timeIntervalSince(lastStart)
            let remaining = spacing - elapsed
            if remaining > 0 { await sleep(remaining) }
        }
        lastStart = clock()
    }
}
