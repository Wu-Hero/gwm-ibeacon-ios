import CoreBluetooth
import Foundation
import GWMCore
import GWMKit

// MARK: - CoreBluetooth transport (GATT management service, contract v1, extracted from controller)

final class CoreBluetoothBoardConnection: NSObject, BoardConnection, @unchecked Sendable {
    static var serviceUUID: CBUUID { CBUUID(string: "67774D4B-4B45-5931-8000-000000000001") }
    static var authUUID: CBUUID { CBUUID(string: "67774D4B-4B45-5931-8000-000000000002") }
    static var commandUUID: CBUUID { CBUUID(string: "67774D4B-4B45-5931-8000-000000000003") }
    static var notifyUUID: CBUUID { CBUUID(string: "67774D4B-4B45-5931-8000-000000000004") }
    static var dataUUID: CBUUID { CBUUID(string: "67774D4B-4B45-5931-8000-000000000005") }

    static let advertisementName = "GWM-Key C3"

    enum WriteTarget {
        case auth, command, data
    }

    /// Strips stray trailing NUL bytes (legacy 11-byte length label bug) and outer whitespace.
    static func normalizedAdvertisedName(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw.trimmingCharacters(in: CharacterSet(charactersIn: "\0")).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isBoardAdvertisement(name: String?, serviceUUIDs: [CBUUID]?) -> Bool {
        if normalizedAdvertisedName(name) == advertisementName { return true }
        if let serviceUUIDs, serviceUUIDs.contains(serviceUUID) { return true }
        return false
    }

    static func timeoutSeconds(for cmd: String) -> Double {
        switch cmd {
        case "cloud.renewNow": return 60
        case "modem.status": return 45
        case "ota.end": return 30
        default: return 15
        }
    }

    private let cbQueue = DispatchQueue(label: "com.gwm.ibeacon.boardkey.ble")
    private let queueKey = DispatchSpecificKey<Bool>()
    private let preferenceLock = NSLock()
    private var preferredIDStorage: String?

    let requests = BoardRequestQueue()

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var authChar: CBCharacteristic?
    private var commandChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var dataChar: CBCharacteristic?
    private var buffer = Data()
    private var poweredOn = false
    private var scanned = false
    private var connectIssued = false
    private var fallbackWork: DispatchWorkItem?
    private var generation: UInt64 = 0

    private var openWaiters: [CheckedContinuation<Void, Error>] = []
    private var openTimeoutWork: DispatchWorkItem?
    private var openToken = UUID()
    private var didNotifyDisconnect = false
    private var closeWaitToken: UUID?
    private var closeWaitPeripheral: UUID?
    private var closeWaitContinuation: CheckedContinuation<Bool, Never>?
    private var closeTimeoutWork: DispatchWorkItem?

    var onEvent: (@Sendable (BoardEvent) -> Void)?
    var onDisconnected: (@Sendable () -> Void)?

    var preferredPeripheralIdentifier: String? {
        get {
            preferenceLock.lock()
            defer { preferenceLock.unlock() }
            return preferredIDStorage
        }
        set {
            preferenceLock.lock()
            preferredIDStorage = newValue
            preferenceLock.unlock()
        }
    }

    override init() {
        super.init()
        cbQueue.setSpecific(key: queueKey, value: true)
        requests.onInvalidate = { [weak self] error in
            self?.handleQueueInvalidated(error)
        }
    }

    var maxWriteLength: Int {
        let read: () -> Int = {
            min(512, self.peripheral?.maximumWriteValueLength(for: .withResponse) ?? 182)
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil { return read() }
        return cbQueue.sync(execute: read)
    }

    var connectedPeripheralIdentifier: String? {
        let read: () -> String? = { self.peripheral?.identifier.uuidString }
        if DispatchQueue.getSpecific(key: queueKey) != nil { return read() }
        return cbQueue.sync(execute: read)
    }

    // MARK: Open / close (all CB state below runs on serial cbQueue)

    func open() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            cbQueue.async {
                self.startOpen(continuation)
            }
        }
    }

    private func startOpen(_ continuation: CheckedContinuation<Void, Error>) {
        if !openWaiters.isEmpty {
            openWaiters.append(continuation)
            return
        }
        if peripheral?.state == .connected, commandChar != nil, authChar != nil, notifyChar != nil, dataChar != nil, requests.isAccepting {
            continuation.resume()
            return
        }

        openWaiters = [continuation]
        didNotifyDisconnect = false
        buffer = Data()
        scanned = false
        connectIssued = false
        generation = requests.openSession()

        let token = UUID()
        openToken = token
        openTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cbQueue.async {
                guard self.openToken == token, !self.openWaiters.isEmpty else { return }
                self.failOpenAndDisconnect(
                    BoardKeyError(
                        code: .timeout,
                        message: "连接超时。请靠近车载板，确认其他手机已在系统蓝牙中断开。"
                    ),
                    cancelPeripheral: true
                )
            }
        }
        openTimeoutWork = work
        cbQueue.asyncAfter(deadline: .now() + 25, execute: work)

        if central == nil {
            central = CBCentralManager(delegate: self, queue: cbQueue)
        } else {
            poweredOn = central?.state == .poweredOn
            if poweredOn {
                beginIfReady()
            } else if let state = central?.state, state != .unknown, state != .resetting {
                failOpenAndDisconnect(
                    BoardKeyError(code: .transport, message: "蓝牙不可用，请在系统设置中开启蓝牙后重试。"),
                    cancelPeripheral: false
                )
            }
        }
    }

    private func completeOpenSuccess() {
        guard !openWaiters.isEmpty else { return }
        openTimeoutWork?.cancel()
        openTimeoutWork = nil
        fallbackWork?.cancel()
        fallbackWork = nil
        let waiters = openWaiters
        openWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func failOpenAndDisconnect(_ error: Error, cancelPeripheral: Bool) {
        // Runs on cbQueue. Resumes each open waiter once, fails active+queued without starting next.
        openTimeoutWork?.cancel()
        openTimeoutWork = nil
        openToken = UUID()
        requests.failAll(error, notifyInvalidation: false)
        let waiters = openWaiters
        openWaiters.removeAll()
        for waiter in waiters { waiter.resume(throwing: error) }

        central?.stopScan()
        let target = peripheral
        clearPeripheralState()
        if cancelPeripheral, let target {
            central?.cancelPeripheralConnection(target)
        }
    }

    private func clearPeripheralState() {
        fallbackWork?.cancel()
        fallbackWork = nil
        peripheral?.delegate = nil
        peripheral = nil
        authChar = nil
        commandChar = nil
        notifyChar = nil
        dataChar = nil
        buffer = Data()
        scanned = false
        connectIssued = false
    }

    private func finishCloseWait(_ token: UUID, disconnected: Bool = false) {
        guard closeWaitToken == token else { return }
        closeTimeoutWork?.cancel()
        closeTimeoutWork = nil
        closeWaitToken = nil
        closeWaitPeripheral = nil
        let continuation = closeWaitContinuation
        closeWaitContinuation = nil
        continuation?.resume(returning: disconnected)
    }

    func close() async {
        _ = await closeForVerification()
    }

    func closeForVerification() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            cbQueue.async {
                if let previous = self.closeWaitToken {
                    self.finishCloseWait(previous)
                }
                let error = BoardKeyError(code: .cancelled)
                let target = self.peripheral
                let needsWait = target != nil && target?.state != .disconnected
                if needsWait, let target {
                    // 等待系统真正回调旧连接的 didDisconnect，避免其晚到打断随后同 UUID 的新连接。
                    let token = UUID()
                    self.closeWaitToken = token
                    self.closeWaitPeripheral = target.identifier
                    self.closeWaitContinuation = continuation
                    let work = DispatchWorkItem { [weak self] in
                        self?.finishCloseWait(token)
                    }
                    self.closeTimeoutWork = work
                    self.cbQueue.asyncAfter(deadline: .now() + 0.8, execute: work)
                    self.failOpenAndDisconnect(error, cancelPeripheral: true)
                } else {
                    self.failOpenAndDisconnect(error, cancelPeripheral: true)
                    continuation.resume(returning: target?.state == .disconnected)
                }
            }
        }
    }

    private func handleQueueInvalidated(_ error: Error) {
        let closedGeneration = requests.currentGeneration
        cbQueue.async {
            guard !self.requests.isAccepting, self.requests.currentGeneration == closedGeneration else { return }
            let shouldNotify = (self.peripheral != nil || !self.openWaiters.isEmpty) && !self.didNotifyDisconnect
            self.didNotifyDisconnect = true
            self.failOpenAndDisconnect(error, cancelPeripheral: true)
            if shouldNotify {
                self.onDisconnected?()
            }
        }
    }

    // MARK: Peripheral discovery & recovery (05: verified id -> system-connected -> scan)

    private func beginIfReady() {
        guard poweredOn, !openWaiters.isEmpty, let central else { return }

        if let existing = peripheral {
            switch existing.state {
            case .connected:
                discoverIfNeeded(existing)
            case .disconnected where !connectIssued:
                connectIssued = true
                central.connect(existing, options: nil)
            default:
                break
            }
            return
        }

        // A saved HID identity may be offline. Give it a bounded head start, then scan.
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID])
        if let saved = preferredPeripheralIdentifier.flatMap(UUID.init(uuidString:)),
           let candidate = central.retrievePeripherals(withIdentifiers: [saved]).first {
            attachAndConnect(candidate)
        } else if let candidate = connected.first {
            attachAndConnect(candidate)
        } else {
            startScan()
        }
    }

    private func startScan() {
        guard !scanned, poweredOn, !openWaiters.isEmpty else { return }
        scanned = true
        central?.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func attachAndConnect(_ candidate: CBPeripheral) {
        guard !openWaiters.isEmpty else { return }
        peripheral = candidate
        candidate.delegate = self
        connectIssued = true
        // Even when iOS is already connected for HID, the app needs its own link.
        central?.connect(candidate, options: nil)
        let token = openToken
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.openToken == token, !self.openWaiters.isEmpty,
                  let current = self.peripheral, current.state != .connected else { return }
            self.clearPeripheralState()
            self.central?.cancelPeripheralConnection(current)
            self.startScan()
        }
        fallbackWork?.cancel()
        fallbackWork = work
        cbQueue.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func discoverIfNeeded(_ target: CBPeripheral) {
        guard let service = target.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            target.discoverServices([Self.serviceUUID])
            return
        }
        if authChar != nil, commandChar != nil, notifyChar != nil, dataChar != nil,
           let notify = notifyChar, notify.isNotifying {
            completeOpenSuccess()
            return
        }
        target.discoverCharacteristics([Self.authUUID, Self.commandUUID, Self.notifyUUID, Self.dataUUID], for: service)
    }

    // MARK: Writes

    func perform(_ command: BoardCommand) async throws -> BoardReplyEnvelope {
        let target: WriteTarget = ["hello", "auth", "setAdminKey"].contains(command.name) ? .auth : .command
        let spec = BoardRequestSpec(requestId: command.id, replyCmd: command.name,
                                    timeoutSeconds: Self.timeoutSeconds(for: command.name))
        return try await write(command.bytes, target: target, spec: spec)
    }

    func writeFrame(_ frame: Data, context: BoardFrameContext) async throws -> BoardReplyEnvelope {
        let spec = BoardRequestSpec(requestId: 0, replyCmd: context.replyCmd, frameContext: context)
        return try await write(frame, target: .data, spec: spec)
    }

    private func write(_ data: Data, target: WriteTarget, spec: BoardRequestSpec) async throws -> BoardReplyEnvelope {
        let maxWrite = maxWriteLength
        guard data.count <= maxWrite else {
            throw BoardKeyError(code: target == .data ? .invalid : .transport,
                                message: "数据超过本次蓝牙连接的写入上限，未发送。请重新连接。")
        }
        return try await requests.submit(spec: spec) { [weak self] entryID in
            self?.scheduleWrite(data, target: target, entryID: entryID)
        }
    }

    /// Dispatches non-blocking write onto cbQueue and verifies the queue entry is still current right before writeValue.
    private func scheduleWrite(_ data: Data, target: WriteTarget, entryID: UUID) {
        cbQueue.async { [weak self] in
            guard let self else { return }
            // Last-line guard against writes after close/cancel/timeout: nothing is written when not current.
            guard self.requests.isCurrent(entryID) else { return }
            guard let peripheral = self.peripheral, peripheral.state == .connected else {
                self.requests.failAll(BoardKeyError(code: .transport, message: "板子连接已断开，写入未发送。"), notifyInvalidation: true)
                return
            }
            let characteristic: CBCharacteristic?
            switch target {
            case .auth: characteristic = self.authChar
            case .command: characteristic = self.commandChar
            case .data: characteristic = self.dataChar
            }
            guard let characteristic else {
                self.requests.failAll(BoardKeyError(code: .transport, message: "管理特征尚未就绪。"), notifyInvalidation: true)
                return
            }
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
        }
    }

    // MARK: Notify framing

    static func firstJSONObjectLength(in data: Data) -> Int? {
        var depth = 0
        var inString = false
        var escaped = false
        var started = false
        for (index, byte) in data.enumerated() {
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true }
                else if byte == 0x22 { inString = false }
                continue
            }
            switch byte {
            case 0x22: inString = true
            case 0x7B, 0x5B:
                if !started && byte == 0x5B { return nil }
                started = true
                depth += 1
            case 0x7D, 0x5D:
                guard started, depth > 0 else { return nil }
                depth -= 1
                if depth == 0 { return index + 1 }
            default:
                break
            }
        }
        return nil
    }
}

extension CoreBluetoothBoardConnection: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        poweredOn = central.state == .poweredOn
        if poweredOn {
            beginIfReady()
        } else if central.state != .unknown && central.state != .resetting {
            let wasActive = peripheral != nil || !openWaiters.isEmpty
            failOpenAndDisconnect(
                BoardKeyError(code: .transport, message: "蓝牙不可用，请在系统设置中开启蓝牙后重试。"),
                cancelPeripheral: true
            )
            if wasActive && !didNotifyDisconnect {
                didNotifyDisconnect = true
                onDisconnected?()
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanned, self.peripheral == nil, !openWaiters.isEmpty else { return }
        let advertisedName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]
        guard Self.isBoardAdvertisement(name: advertisedName, serviceUUIDs: services) else { return }
        central.stopScan()
        scanned = false
        attachAndConnect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        discoverIfNeeded(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if let token = closeWaitToken, closeWaitPeripheral == peripheral.identifier {
            finishCloseWait(token)
            return
        }
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        failOpenAndDisconnect(
                BoardKeyError(code: .transport, message: "无法连接车载板。请确认设备在附近，且没有其他手机连接。"),
            cancelPeripheral: false
        )
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if let token = closeWaitToken, closeWaitPeripheral == peripheral.identifier {
            finishCloseWait(token, disconnected: true)
            return
        }
        // Only handle if we still track this peripheral; intentional close and queue-invalidation clear it first.
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        failOpenAndDisconnect(
                BoardKeyError(code: .transport, message: "与车载板的连接已断开。"),
            cancelPeripheral: false
        )
        if !didNotifyDisconnect {
            didNotifyDisconnect = true
            onDisconnected?()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if let error {
            failOpenAndDisconnect(BoardKeyError(code: .transport, message: "发现管理服务失败：\(error.localizedDescription)"), cancelPeripheral: true)
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            failOpenAndDisconnect(BoardKeyError(code: .transport, message: "外设未提供本板管理服务。"), cancelPeripheral: true)
            return
        }
        peripheral.discoverCharacteristics([Self.authUUID, Self.commandUUID, Self.notifyUUID, Self.dataUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if let error {
            failOpenAndDisconnect(BoardKeyError(code: .transport, message: "发现管理特征失败：\(error.localizedDescription)"), cancelPeripheral: true)
            return
        }
        guard service.uuid == Self.serviceUUID else { return }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case Self.authUUID: authChar = characteristic
            case Self.commandUUID: commandChar = characteristic
            case Self.notifyUUID: notifyChar = characteristic
            case Self.dataUUID: dataChar = characteristic
            default: break
            }
        }
        guard let notify = notifyChar, authChar != nil, commandChar != nil, dataChar != nil else {
            failOpenAndDisconnect(BoardKeyError(code: .transport, message: "管理特征不完整。"), cancelPeripheral: true)
            return
        }
        peripheral.setNotifyValue(true, for: notify)
        if notify.isNotifying { completeOpenSuccess() }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if let error {
            failOpenAndDisconnect(BoardKeyError(code: .transport, message: "订阅管理通知失败：\(error.localizedDescription)"), cancelPeripheral: true)
            return
        }
        if characteristic.uuid == Self.notifyUUID, characteristic.isNotifying {
            completeOpenSuccess()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if error != nil {
            requests.failAll(BoardKeyError(code: .transport, message: "写入板子失败。"), notifyInvalidation: true)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if error != nil {
            requests.failAll(BoardKeyError(code: .transport, message: "读取板子通知失败。"), notifyInvalidation: true)
            return
        }
        guard characteristic.uuid == Self.notifyUUID, let value = characteristic.value else { return }
        buffer.append(value)
        while let length = Self.firstJSONObjectLength(in: buffer) {
            let message = buffer.subdata(in: 0..<length)
            buffer.removeSubrange(0..<length)
            if let event = requests.handleReply(generation: generation, data: message) {
                onEvent?(event)
            }
        }
        if buffer.count > 8192 {
            buffer = Data()
            requests.failAll(BoardKeyError(code: .transport, message: "板子返回内容过长，无法解析。"), notifyInvalidation: true)
        }
    }
}
