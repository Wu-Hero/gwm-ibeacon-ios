import Foundation
import GWMCore

// MARK: - Frame purpose context (extra shard checks beyond id/cmd)

public enum BoardFrameContext: Equatable, Sendable {
    case cloudField(batchId: String, name: String, expectedReceived: Int)
    case otaChunk(attemptId: String, expectedReceived: Int)

    public var replyCmd: String {
        switch self {
        case .cloudField: return "cloud.field"
        case .otaChunk: return "ota.chunk"
        }
    }

    public var expectedReceived: Int {
        switch self {
        case .cloudField(_, _, let received), .otaChunk(_, let received): return received
        }
    }
}

// MARK: - Strict response envelope validation

/// Only JSONSerialization with immutable containers can construct this value. The decoded
/// tree never mutates as it crosses the BLE queue and the waiting task.
public struct BoardReplyEnvelope: @unchecked Sendable {
    fileprivate let object: [String: Any]

    public init(_ bytes: Data) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            throw BoardKeyError(code: .transport, message: "无法读取设备回复。")
        }
        self.object = object
    }

    public func validatedData(expectedId: Int, expectedCmd: String) throws -> Any? {
        guard object["event"] == nil else { throw BoardKeyError(code: .transport) }
        guard let replyId = BoardJSON.int(object["id"]), replyId == expectedId else {
            throw BoardKeyError(code: .transport, message: "设备回复与本次请求不符。")
        }
        guard let replyCmd = BoardJSON.string(object["cmd"]), replyCmd == expectedCmd else {
            throw BoardKeyError(code: .transport, message: "设备回复与本次操作不符。")
        }
        guard let ok = BoardJSON.strictBool(object["ok"]) else {
            throw BoardKeyError(code: .transport, message: "设备未返回有效的操作结果。")
        }
        if !ok {
            throw Self.boardError(from: object)
        }
        return object["data"]
    }

    func frameData(expectedCmd: String) throws -> [String: Any] {
        let data = try validatedData(expectedId: 0, expectedCmd: expectedCmd)
        guard let dict = BoardJSON.dict(data) else {
            throw BoardKeyError(code: .transport, message: "设备返回的分片确认无效。")
        }
        return dict
    }

    private static func boardError(from object: [String: Any]) -> BoardKeyError {
        let codeRaw = object["error"] as? String
        let code = codeRaw.flatMap(BoardKeyErrorCode.init(rawValue:)) ?? .transport
        let rawMessage = object["message"] as? String
        let message = rawMessage.flatMap { $0.isEmpty || $0 == codeRaw ? nil : $0 }
        return BoardKeyError(code: code, message: message, isBoardErrorReply: true)
    }
}

public struct BoardRequestSpec: Sendable, Equatable {
    public var requestId: Int
    public var replyCmd: String
    public var frameContext: BoardFrameContext?
    public var timeoutSeconds: Double

    public init(requestId: Int, replyCmd: String, frameContext: BoardFrameContext? = nil, timeoutSeconds: Double = 15) {
        self.requestId = requestId
        self.replyCmd = replyCmd
        self.frameContext = frameContext
        self.timeoutSeconds = timeoutSeconds
    }
}

public final class BoardCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

public enum BoardRequestID {
    private final class CounterBox: @unchecked Sendable {
        let lock = NSLock()
        var nextValue = Int.random(in: 1 ... 1_000_000)
    }

    private static let box = CounterBox()

    public static func next() -> Int {
        let lock = box.lock
        lock.lock()
        defer { lock.unlock() }
        let value = box.nextValue
        box.nextValue = box.nextValue >= 2_000_000_000 ? 1 : box.nextValue + 1
        return value
    }
}

// MARK: - Unit-testable BLE request queue (06)
//
// Invariants:
// - Serial FIFO start of send closures, invoked while holding the recursive lock (send must be non-blocking).
// - close/failAll disables accepting AND starting-next FIRST, then finishes open/active/queued waiters once.
// - Continuations are nilled before being queued for resumption; resumption runs outside the lock at outermost scope.
// - Timeout or in-flight cancellation tears down the whole session via onInvalidate; writes are never auto-replayed.

public final class BoardRequestQueue: @unchecked Sendable {
    private final class Entry: @unchecked Sendable {
        let id: UUID
        let spec: BoardRequestSpec
        let send: @Sendable (UUID) -> Void
        var continuation: CheckedContinuation<BoardReplyEnvelope, Error>?
        var timeoutWork: DispatchWorkItem?

        init(id: UUID, spec: BoardRequestSpec, send: @escaping @Sendable (UUID) -> Void, continuation: CheckedContinuation<BoardReplyEnvelope, Error>) {
            self.id = id
            self.spec = spec
            self.send = send
            self.continuation = continuation
        }
    }

    private let lock = NSRecursiveLock()
    private var lockDepth = 0
    private var pendingActions: [() -> Void] = []
    private let timeoutQueue = DispatchQueue(label: "com.gwm.ibeacon.boardkey.queue-timeouts", qos: .userInitiated)

    private var generationCounter: UInt64 = 0
    private var accepting = false
    private var closedError: Error = BoardKeyError(code: .cancelled)
    private var active: Entry?
    private var waiting: [Entry] = []
    private var cancelledBeforeStart = Set<UUID>()

    /// Called outside the lock when timeout / active-cancellation invalidates the whole transport session.
    public var onInvalidate: (@Sendable (Error) -> Void)?

    public init() {}

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        lockDepth += 1
        let result = body()
        lockDepth -= 1
        if lockDepth == 0 {
            let actions = pendingActions
            pendingActions.removeAll(keepingCapacity: true)
            lock.unlock()
            for action in actions { action() }
        } else {
            lock.unlock()
        }
        return result
    }

    public var currentGeneration: UInt64 {
        withLock { generationCounter }
    }

    public var isAccepting: Bool {
        withLock { accepting }
    }

    public var pendingCount: Int {
        withLock { waiting.count }
    }

    public var hasActive: Bool {
        withLock { active != nil }
    }

    /// Starts a fresh session generation. Any leftovers from an older session are failed once.
    @discardableResult
    public func openSession() -> UInt64 {
        withLock { () -> UInt64 in
            failAllLocked(BoardKeyError(code: .cancelled, message: "连接会话已重建。"), notifyInvalidation: false)
            accepting = true
            closedError = BoardKeyError(code: .cancelled, message: "连接已关闭。")
            return generationCounter
        }
    }

    /// Explicit close: no new enqueues, no next starts, active + queued each resumed exactly once.
    public func close(error: Error = BoardKeyError(code: .cancelled, message: "连接已主动关闭。")) {
        withLock { () -> Void in
            failAllLocked(error, notifyInvalidation: false)
        }
    }

    /// Unified failure cleanup for unexpected disconnect / Bluetooth off (link already down or transport handles it).
    public func failAll(_ error: Error, notifyInvalidation: Bool = false) {
        withLock { () -> Void in
            failAllLocked(error, notifyInvalidation: notifyInvalidation)
        }
    }

    private func failAllLocked(_ error: Error, notifyInvalidation: Bool) {
        // 1. Freeze enqueue and pump BEFORE touching continuations.
        accepting = false
        closedError = error
        generationCounter &+= 1
        cancelledBeforeStart.removeAll()

        var entries: [Entry] = []
        if let current = active { entries.append(current) }
        entries.append(contentsOf: waiting)
        active = nil
        waiting.removeAll()

        var continuations: [CheckedContinuation<BoardReplyEnvelope, Error>] = []
        for entry in entries {
            entry.timeoutWork?.cancel()
            entry.timeoutWork = nil
            if let continuation = entry.continuation {
                entry.continuation = nil
                continuations.append(continuation)
            }
        }
        let invalidate = notifyInvalidation ? onInvalidate : nil
        pendingActions.append {
            for continuation in continuations { continuation.resume(throwing: error) }
            invalidate?(error)
        }
    }

    private func startLocked() {
        guard accepting, active == nil, !waiting.isEmpty else { return }
        let entry = waiting.removeFirst()
        active = entry

        let entryID = entry.id
        let timeout = max(0.01, entry.spec.timeoutSeconds)
        let work = DispatchWorkItem { [weak self] in
            self?.timeoutFired(entryID)
        }
        entry.timeoutWork = work
        timeoutQueue.asyncAfter(deadline: .now() + timeout, execute: work)

        // Non-blocking send closure; called under lock so close cannot interleave and send afterwards.
        entry.send(entryID)
    }

    private func timeoutFired(_ entryID: UUID) {
        withLock { () -> Void in
            guard accepting, let current = active, current.id == entryID, current.continuation != nil else { return }
            failAllLocked(
                BoardKeyError(code: .timeout, message: "等待板子响应超时；已清空队列且不会自动重发写入。"),
                notifyInvalidation: true
            )
        }
    }

    private func cancelEntry(_ entryID: UUID) {
        withLock { () -> Void in
            if let current = active, current.id == entryID {
                // Write may already have reached the board: unified teardown, never continue on a desynced stream.
                failAllLocked(BoardKeyError(code: .cancelled, message: "任务已取消，连接写入队列已排空。"), notifyInvalidation: true)
                return
            }
            if let index = waiting.firstIndex(where: { $0.id == entryID }) {
                let entry = waiting.remove(at: index)
                entry.timeoutWork?.cancel()
                if let continuation = entry.continuation {
                    entry.continuation = nil
                    pendingActions.append { continuation.resume(throwing: BoardKeyError(code: .cancelled)) }
                }
                return
            }
            if accepting {
                if cancelledBeforeStart.count >= 128 { cancelledBeforeStart.removeAll() }
                cancelledBeforeStart.insert(entryID)
            }
        }
    }

    public func submit(
        spec: BoardRequestSpec,
        send: @escaping @Sendable (UUID) -> Void
    ) async throws -> BoardReplyEnvelope {
        try Task.checkCancellation()
        let entryID = UUID()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<BoardReplyEnvelope, Error>) in
                self.withLock { () -> Void in
                    if self.cancelledBeforeStart.contains(entryID) || Task.isCancelled {
                        self.cancelledBeforeStart.remove(entryID)
                        pendingActions.append { continuation.resume(throwing: BoardKeyError(code: .cancelled)) }
                        return
                    }
                    guard self.accepting else {
                        let error = self.closedError
                        pendingActions.append { continuation.resume(throwing: error) }
                        return
                    }
                    let entry = Entry(id: entryID, spec: spec, send: send, continuation: continuation)
                    self.waiting.append(entry)
                    self.startLocked()
                }
            }
        }, onCancel: {
            self.cancelEntry(entryID)
        })
    }

    public func isCurrent(_ entryID: UUID) -> Bool {
        withLock { active?.id == entryID && active?.continuation != nil && accepting }
    }

    /// Decode once, then route events separately from the active command. Stale generations
    /// cannot complete a request or deliver an event to a new connection.
    @discardableResult
    public func handleReply(generation replyGeneration: UInt64? = nil, data: Data) -> BoardEvent? {
        guard let reply = try? BoardReplyEnvelope(data) else { return nil }
        return withLock {
            guard accepting, replyGeneration == nil || replyGeneration == generationCounter else { return nil }
            if reply.object["event"] != nil { return BoardJSON.event(reply.object) }
            guard let entry = active, entry.continuation != nil,
                  Self.matches(object: reply.object, spec: entry.spec) else { return nil }

            let continuation = entry.continuation
            entry.continuation = nil
            entry.timeoutWork?.cancel()
            entry.timeoutWork = nil
            self.active = nil
            if let continuation {
                pendingActions.append { continuation.resume(returning: reply) }
            }
            self.startLocked()
            return nil
        }
    }

    /// Matches request id, expected reply cmd, and cross-batch/field/attempt discrimination for frame acks.
    /// Full strict field/byte equality on current-batch acks is then enforced by BoardKeyService so real desync fails fast.
    public static func matches(object: [String: Any], spec: BoardRequestSpec) -> Bool {
        if object["event"] != nil { return false }
        guard let replyId = BoardJSON.int(object["id"]), replyId == spec.requestId else { return false }
        guard let replyCmd = BoardJSON.string(object["cmd"]), replyCmd == spec.replyCmd else { return false }

        if let context = spec.frameContext, BoardJSON.strictBool(object["ok"]) == true {
            let data = BoardJSON.dict(object["data"])
            switch context {
            case .cloudField(let batchId, let name, _):
                if let ackBatch = BoardJSON.string(data?["batchId"]), ackBatch != batchId { return false }
                if let ackName = BoardJSON.string(data?["name"]), ackName != name { return false }
            case .otaChunk(let attemptId, _):
                if let ackAttempt = BoardJSON.string(data?["attemptId"]), ackAttempt != attemptId { return false }
            }
        }
        return true
    }
}
