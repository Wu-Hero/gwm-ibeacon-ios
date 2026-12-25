import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private final class QueueBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T

    init(_ initial: T) { stored = initial }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func mutate(_ body: (inout T) -> Void) {
        lock.lock()
        body(&stored)
        lock.unlock()
    }
}

private final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        lock.lock()
        isOpen = true
        let current = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in current { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

private func waitUntil(timeout: Double = 2.0, _ predicate: @escaping @Sendable () -> Bool) async -> Bool {
    let deadline = Date().timeIntervalSince1970 + timeout
    while Date().timeIntervalSince1970 < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return predicate()
}

private func jsonReply(id: Int, cmd: String, ok: Bool = true, data: [String: Any] = [:]) -> Data {
    var obj: [String: Any] = ["id": id, "ok": ok, "cmd": cmd, "data": data]
    if !ok { obj["error"] = "busy" }
    return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}

final class BoardKeyQueueTests: XCTestCase {
    func testFIFOMatchingAndStaleOrMismatchedRepliesIgnored() async throws {
        let queue = BoardRequestQueue()
        queue.openSession()
        let sent = QueueBox<[Int]>([])

        let t1 = Task {
            try await queue.submit(spec: BoardRequestSpec(requestId: 101, replyCmd: "status.get", timeoutSeconds: 10)) { _ in
                sent.mutate { $0.append(101) }
            }
        }
        let started1 = await waitUntil { sent.value == [101] }
        XCTAssertTrue(started1)

        let t2 = Task {
            try await queue.submit(spec: BoardRequestSpec(requestId: 102, replyCmd: "config.get", timeoutSeconds: 10)) { _ in
                sent.mutate { $0.append(102) }
            }
        }
        let queuedOne = await waitUntil { queue.pendingCount == 1 }
        XCTAssertTrue(queuedOne)
        let t3 = Task {
            try await queue.submit(spec: BoardRequestSpec(requestId: 103, replyCmd: "status.get", timeoutSeconds: 10)) { _ in
                sent.mutate { $0.append(103) }
            }
        }
        let queuedBoth = await waitUntil { queue.pendingCount == 2 }
        XCTAssertTrue(queuedBoth)
        XCTAssertEqual(sent.value, [101], "串行泵在首项完成前不得启动后续请求")

        let gen = queue.currentGeneration
        queue.handleReply(data: jsonReply(id: 999, cmd: "status.get"))
        queue.handleReply(data: jsonReply(id: 101, cmd: "config.get"))
        let event = Data(#"{"event":"proximity","type":"unlock"}"#.utf8)
        XCTAssertNil(queue.handleReply(generation: gen &+ 1, data: event))
        XCTAssertEqual(queue.handleReply(generation: gen, data: event)?.kind, .proximity)
        queue.handleReply(data: Data("not-json".utf8))
        queue.handleReply(generation: gen &+ 100, data: jsonReply(id: 101, cmd: "status.get"))

        XCTAssertTrue(queue.hasActive, "错 id / 错 cmd / 事件 / 旧代次回复均不得完成当前请求")
        XCTAssertEqual(sent.value, [101])

        queue.handleReply(data: jsonReply(id: 101, cmd: "status.get", data: ["step": 1]))
        let r1 = try await t1.value
        let payload = try r1.validatedData(expectedId: 101, expectedCmd: "status.get")
        XCTAssertEqual(BoardJSON.int(BoardJSON.dict(payload)?["step"]), 1)

        let started2 = await waitUntil { sent.value == [101, 102] }
        XCTAssertTrue(started2)
        queue.handleReply(data: jsonReply(id: 102, cmd: "config.get"))
        _ = try await t2.value

        let started3 = await waitUntil { sent.value == [101, 102, 103] }
        XCTAssertTrue(started3)
        queue.handleReply(data: jsonReply(id: 103, cmd: "status.get"))
        _ = try await t3.value

        XCTAssertFalse(queue.hasActive)
        XCTAssertEqual(queue.pendingCount, 0)
        XCTAssertEqual(sent.value, [101, 102, 103])
    }

    func testCloseWithActiveAndQueuedResumesEachOnceWithoutExtraSend() async {
        let queue = BoardRequestQueue()
        queue.openSession()
        let sent = QueueBox<[Int]>([])
        let completions = QueueBox(0)

        func makeTask(_ id: Int) -> Task<Result<BoardReplyEnvelope, Error>, Never> {
            Task {
                defer { completions.mutate { $0 += 1 } }
                do {
                    let data = try await queue.submit(
                        spec: BoardRequestSpec(requestId: id, replyCmd: "config.get", timeoutSeconds: 30)
                    ) { _ in
                        sent.mutate { $0.append(id) }
                    }
                    return .success(data)
                } catch {
                    return .failure(error)
                }
            }
        }

        let t1 = makeTask(201)
        let started = await waitUntil { sent.value == [201] }
        XCTAssertTrue(started)
        let t2 = makeTask(202)
        let oneWaiting = await waitUntil { queue.pendingCount == 1 }
        XCTAssertTrue(oneWaiting)
        let t3 = makeTask(203)
        let twoWaiting = await waitUntil { queue.pendingCount == 2 }
        XCTAssertTrue(twoWaiting)

        queue.close(error: BoardKeyError(code: .cancelled, message: "主动关闭"))

        var failures: [Error] = []
        for t in [t1, t2, t3] {
            let result = await t.value
            switch result {
            case .success:
                XCTFail("close 后请求不应成功")
            case .failure(let error):
                failures.append(error)
            }
        }
        XCTAssertEqual(failures.count, 3)
        XCTAssertEqual(completions.value, 3, "1 active + 2 queued 各完成恰好一次")
        for err in failures {
            XCTAssertEqual((err as? BoardKeyError)?.code, .cancelled)
        }
        XCTAssertFalse(queue.isAccepting)
        XCTAssertEqual(queue.pendingCount, 0)
        XCTAssertFalse(queue.hasActive)
        XCTAssertEqual(sent.value, [201], "close 后绝不再泵出后续写入")

        // New submission on closed queue fails fast without invoking send.
        do {
            _ = try await queue.submit(spec: BoardRequestSpec(requestId: 204, replyCmd: "status.get")) { _ in
                sent.mutate { $0.append(204) }
            }
            XCTFail("关闭后提交必须立即失败")
        } catch {
            XCTAssertEqual((error as? BoardKeyError)?.code, .cancelled)
        }
        XCTAssertEqual(sent.value, [201])
    }

    func testQueuedCancellationNeverSendsAndLeavesActiveIntact() async throws {
        let queue = BoardRequestQueue()
        queue.openSession()
        let sent = QueueBox<[Int]>([])

        let t1 = Task {
            try await queue.submit(spec: BoardRequestSpec(requestId: 301, replyCmd: "status.get", timeoutSeconds: 10)) { _ in
                sent.mutate { $0.append(301) }
            }
        }
        let started1 = await waitUntil { sent.value == [301] }
        XCTAssertTrue(started1)
        let t2 = Task {
            try await queue.submit(spec: BoardRequestSpec(requestId: 302, replyCmd: "config.get", timeoutSeconds: 10)) { _ in
                sent.mutate { $0.append(302) }
            }
        }
        let queued = await waitUntil { queue.pendingCount == 1 }
        XCTAssertTrue(queued)

        t2.cancel()
        do {
            _ = try await t2.value
            XCTFail("排队任务取消后必须抛错")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .cancelled)
        }

        XCTAssertEqual(sent.value, [301], "排队取消的任务从未调用 send")
        XCTAssertTrue(queue.hasActive)
        XCTAssertTrue(queue.isAccepting, "仅取消排队项不影响当前会话")

        queue.handleReply(data: jsonReply(id: 301, cmd: "status.get"))
        _ = try await t1.value
        XCTAssertEqual(sent.value, [301])
        XCTAssertFalse(queue.hasActive)
    }

    func testPreCancelledTaskNeverSends() async {
        let queue = BoardRequestQueue()
        queue.openSession()
        let sent = QueueBox(0)
        let gate = TestGate()

        let task = Task { () -> Bool in
            await gate.wait()
            do {
                _ = try await queue.submit(
                    spec: BoardRequestSpec(requestId: 401, replyCmd: "status.get", timeoutSeconds: 5)
                ) { _ in
                    sent.mutate { $0 += 1 }
                }
                return false
            } catch {
                return true
            }
        }
        task.cancel()
        gate.open()
        let didThrow = await task.value
        XCTAssertTrue(didThrow, "预先取消的任务必须在发送前取消")
        XCTAssertEqual(sent.value, 0, "预先取消绝不能触发底层 BLE 写入")

        // Also verify BoardCancelBox semantics used by upload/cloud guard flags.
        let cancelBox = BoardCancelBox()
        XCTAssertFalse(cancelBox.isCancelled)
        cancelBox.cancel()
        XCTAssertTrue(cancelBox.isCancelled)
    }

    func testActiveCancellationInvalidatesWholeSessionWithoutReplay() async {
        let queue = BoardRequestQueue()
        queue.openSession()
        let sent = QueueBox<[Int]>([])
        let invalidations = QueueBox<[String]>([])
        queue.onInvalidate = { error in
            let message = (error as? BoardKeyError)?.message ?? "\(error)"
            invalidations.mutate { $0.append(message) }
        }

        let t1 = Task { () -> Error? in
            do {
                _ = try await queue.submit(spec: BoardRequestSpec(requestId: 501, replyCmd: "status.get", timeoutSeconds: 30)) { _ in
                    sent.mutate { $0.append(501) }
                }
                return nil
            } catch {
                return error
            }
        }
        let started = await waitUntil { sent.value == [501] }
        XCTAssertTrue(started)
        let t2 = Task { () -> Error? in
            do {
                _ = try await queue.submit(spec: BoardRequestSpec(requestId: 502, replyCmd: "config.get", timeoutSeconds: 30)) { _ in
                    sent.mutate { $0.append(502) }
                }
                return nil
            } catch {
                return error
            }
        }
        let queued = await waitUntil { queue.pendingCount == 1 }
        XCTAssertTrue(queued)

        t1.cancel()
        let err1 = await t1.value
        let err2 = await t2.value
        XCTAssertNotNil(err1)
        XCTAssertNotNil(err2)
        XCTAssertEqual(sent.value, [501], "在途取消触发整会话排空，不重发、不继续写后续队列")
        XCTAssertEqual(invalidations.value.count, 1)
        XCTAssertFalse(queue.isAccepting)

        // Late reply after teardown cannot resurrect the queue.
        queue.handleReply(data: jsonReply(id: 501, cmd: "status.get"))
        XCTAssertFalse(queue.isAccepting)
        XCTAssertEqual(sent.value, [501])
    }

    func testTimeoutFailsAllOnceInvalidatesAndNeverReplays() async {
        let queue = BoardRequestQueue()
        queue.openSession()
        let sent = QueueBox<[Int]>([])
        let invalidations = QueueBox(0)
        queue.onInvalidate = { _ in
            invalidations.mutate { $0 += 1 }
        }

        let t1 = Task { () -> Result<BoardReplyEnvelope, Error> in
            do {
                let d = try await queue.submit(
                    spec: BoardRequestSpec(requestId: 601, replyCmd: "status.get", timeoutSeconds: 0.2)
                ) { _ in
                    sent.mutate { $0.append(601) }
                }
                return .success(d)
            } catch {
                return .failure(error)
            }
        }
        let started601 = await waitUntil { sent.value == [601] }
        XCTAssertTrue(started601)
        let t2 = Task { () -> Result<BoardReplyEnvelope, Error> in
            do {
                let d = try await queue.submit(
                    spec: BoardRequestSpec(requestId: 602, replyCmd: "config.get", timeoutSeconds: 30)
                ) { _ in
                    sent.mutate { $0.append(602) }
                }
                return .success(d)
            } catch {
                return .failure(error)
            }
        }

        let r1 = await t1.value
        let r2 = await t2.value
        for r in [r1, r2] {
            switch r {
            case .success:
                XCTFail("超时清理后不应有请求成功")
            case .failure(let error):
                XCTAssertEqual((error as? BoardKeyError)?.code, .timeout)
            }
        }
        XCTAssertEqual(sent.value, [601], "超时绝不自动重发，也不继续泵出排队项")
        XCTAssertEqual(invalidations.value, 1, "超时只触发一次统一断链清理通知")
        XCTAssertFalse(queue.isAccepting)

        // Late response arriving after timeout is dropped harmlessly.
        queue.handleReply(data: jsonReply(id: 601, cmd: "status.get"))
        XCTAssertEqual(sent.value, [601])

        // Fresh session works again.
        queue.openSession()
        XCTAssertTrue(queue.isAccepting)
        let t3 = Task {
            try await queue.submit(spec: BoardRequestSpec(requestId: 603, replyCmd: "status.get", timeoutSeconds: 5)) { _ in
                sent.mutate { $0.append(603) }
            }
        }
        let restarted = await waitUntil { sent.value == [601, 603] }
        XCTAssertTrue(restarted)
        queue.handleReply(data: jsonReply(id: 603, cmd: "status.get"))
        let data3 = try? await t3.value
        XCTAssertNotNil(data3)
        XCTAssertEqual(invalidations.value, 1, "新会话不受影响且不会重复触发旧超时通知")
    }

    func testGenerationAndCrossBatchFrameDiscrimination() async throws {
        let queue = BoardRequestQueue()
        let genA = queue.openSession()
        let sent = QueueBox<[Int]>([])

        let oldTask = Task {
            try await queue.submit(spec: BoardRequestSpec(requestId: 701, replyCmd: "status.get", timeoutSeconds: 20)) { _ in
                sent.mutate { $0.append(701) }
            }
        }
        let oldStarted = await waitUntil { sent.value == [701] }
        XCTAssertTrue(oldStarted)

        // Rebuilding session fails leftovers without starting their queued siblings.
        let genB = queue.openSession()
        XCTAssertNotEqual(genA, genB)
        do {
            _ = try await oldTask.value
            XCTFail("旧会话活动请求应在重建时被结束")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .cancelled)
        }

        // Frame context checks: wrong batchId / name / attemptId acks are dropped by queue matcher.
        let fieldSpec = BoardRequestSpec(
            requestId: 0, replyCmd: "cloud.field",
            frameContext: .cloudField(batchId: "BATCH-A", name: "vin", expectedReceived: 12),
            timeoutSeconds: 10
        )
        let frameTask = Task {
            try await queue.submit(spec: fieldSpec) { _ in
                sent.mutate { $0.append(0) }
            }
        }
        let frameStarted = await waitUntil { sent.value == [701, 0] }
        XCTAssertTrue(frameStarted)

        let wrongBatch = jsonReply(id: 0, cmd: "cloud.field", data: ["received": 12, "batchId": "BATCH-B", "name": "vin"])
        let wrongName = jsonReply(id: 0, cmd: "cloud.field", data: ["received": 12, "batchId": "BATCH-A", "name": "phone"])
        let wrongCmd = jsonReply(id: 0, cmd: "ota.chunk", data: ["received": 12, "batchId": "BATCH-A", "name": "vin"])

        // Old-generation-tagged reply must be ignored.
        queue.handleReply(generation: genA, data: jsonReply(id: 0, cmd: "cloud.field", data: ["received": 12, "batchId": "BATCH-A", "name": "vin"]))
        queue.handleReply(generation: genB, data: wrongBatch)
        queue.handleReply(generation: genB, data: wrongName)
        queue.handleReply(generation: genB, data: wrongCmd)
        XCTAssertTrue(queue.hasActive, "跨批次/跨字段/旧代次分片确认必须忽略")

        queue.handleReply(generation: genB, data: jsonReply(id: 0, cmd: "cloud.field", data: ["received": 12, "batchId": "BATCH-A", "name": "vin"]))
        _ = try await frameTask.value
        XCTAssertFalse(queue.hasActive)

        // Pure matcher unit checks for ota.chunk attemptId discrimination.
        let otaSpec = BoardRequestSpec(
            requestId: 0, replyCmd: "ota.chunk",
            frameContext: .otaChunk(attemptId: "attempt-1", expectedReceived: 50)
        )
        let staleOtaAck: [String: Any] = ["id": 0, "cmd": "ota.chunk", "ok": true, "data": ["received": 50, "attemptId": "attempt-0"]]
        let currentOtaAck: [String: Any] = ["id": 0, "cmd": "ota.chunk", "ok": true, "data": ["received": 50, "attemptId": "attempt-1"]]
        XCTAssertFalse(BoardRequestQueue.matches(object: staleOtaAck, spec: otaSpec))
        XCTAssertTrue(BoardRequestQueue.matches(object: currentOtaAck, spec: otaSpec))

        // Strict envelope unit checks (id, cmd, bool ok, ok:false board errors).
        XCTAssertThrowsError(try BoardReplyEnvelope(jsonReply(id: 3, cmd: "status.get")).validatedData(expectedId: 4, expectedCmd: "status.get"))
        let boardErr = Data(#"{"id":4,"ok":false,"cmd":"status.get","error":"busy","message":"busy"}"#.utf8)
        XCTAssertThrowsError(try BoardReplyEnvelope(boardErr).validatedData(expectedId: 4, expectedCmd: "status.get")) { error in
            let berr = error as? BoardKeyError
            XCTAssertEqual(berr?.code, .busy)
            XCTAssertEqual(berr?.isBoardErrorReply, true)
            XCTAssertEqual(berr?.message, BoardKeyError.defaultMessage(.busy))
        }
    }
}
