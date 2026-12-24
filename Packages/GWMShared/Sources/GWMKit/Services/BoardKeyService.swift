import Foundation
import GWMCore

// MARK: - Local binding record (board-key.json, same store/file protection as SessionFile)

public struct BoardKeyRecord: Codable, Equatable, Sendable {
    public var adminKeyHex: String
    public var peripheralId: String?
    public var label: String
    public var updatedAtMs: Int64

    public init(adminKeyHex: String, peripheralId: String? = nil, label: String = "车载蓝牙钥匙", updatedAtMs: Int64) {
        self.adminKeyHex = adminKeyHex
        self.peripheralId = peripheralId
        self.label = label
        self.updatedAtMs = updatedAtMs
    }
}

public struct BoardKeyStore: Sendable {
    public static let fileName = "board-key.json"
    let db: AtomicJSONStore

    public init(layout: StorageLayout) { db = AtomicJSONStore(layout: layout) }

    public func load() throws -> BoardKeyRecord? {
        try db.transaction { try $0.load(BoardKeyRecord.self, from: Self.fileName) }
    }

    public func save(_ record: BoardKeyRecord) throws {
        try db.transaction { try $0.save(record, to: Self.fileName) }
    }

    public func remove() throws {
        try db.transaction { try $0.remove(Self.fileName) }
    }
}

// MARK: - Transport abstraction (CoreBluetooth in the App, mock in tests)

public protocol BoardConnection: Sendable {
    func open() async throws
    func close() async
    /// Contract §2: only accepted within the board's power-on window; may overwrite an existing key.
    func setAdminKey(_ keyHex: String) async throws
    /// Writes a JSON request to the management service and returns the matching JSON response.
    func perform(_ requestJSON: Data) async throws -> Data
    /// Writes one binary chunk frame (offset/len/crc32/payload) and returns the JSON acknowledgement.
    func writeFrame(_ frame: Data) async throws -> Data
}

// MARK: - Service (JSON-RPC mapping of docs/gatt-contract.md v1)

public struct BoardKeyService: Sendable {
    public let link: any BoardConnection
    private let now: @Sendable () -> Int64

    public init(
        link: any BoardConnection,
        now: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
    ) {
        self.link = link
        self.now = now
    }

    public func open() async throws { try await link.open() }
    public func close() async { await link.close() }

    public func bindAdminKey(_ keyHex: String) async throws {
        guard BoardKeyAuth.isHex(keyHex, count: 64) else {
            throw BoardKeyError(code: .invalid, message: "管理密钥格式不正确。")
        }
        try await link.setAdminKey(keyHex)
    }

    public func authenticate(adminKeyHex: String) async throws {
        guard BoardKeyAuth.isHex(adminKeyHex, count: 64) else {
            throw BoardKeyError(code: .invalid, message: "本地管理密钥记录损坏，请重新绑定板子。")
        }
        let helloData = try await request("hello")
        let nonce = BoardJSON.string(helloData) ?? BoardJSON.string(BoardJSON.dict(helloData)?["nonce"])
        guard let nonce, let mac = BoardKeyAuth.authenticationMAC(adminKeyHex: adminKeyHex, nonceHex: nonce) else {
            throw BoardKeyError(code: .authRequired)
        }
        _ = try await request("auth", ["mac": mac])
    }

    // MARK: Generic request

    private func extractData(_ reply: Data) throws -> Any? {
        guard let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw BoardKeyError(code: .transport, message: "板端返回内容无法解析。")
        }
        guard let ok = object["ok"] as? Bool else {
            throw BoardKeyError(code: .transport, message: "板端响应缺少 ok 字段。")
        }
        if !ok {
            let codeRaw = object["error"] as? String
            let code = codeRaw.flatMap(BoardKeyErrorCode.init(rawValue:)) ?? .transport
            // A bare error code repeated as the message is not helpful; fall back
            // to the Chinese default text for that code.
            let rawMessage = object["message"] as? String
            let message = (rawMessage != nil && rawMessage != codeRaw) ? rawMessage : nil
            throw BoardKeyError(code: code, message: message)
        }
        return object["data"]
    }

    private func request(_ command: String, _ params: [String: Any]? = nil) async throws -> Any? {
        var body: [String: Any] = ["id": Int.random(in: 1...999_999), "version": 1, "cmd": command]
        if let params { body["params"] = params }
        let payload = try JSONSerialization.data(withJSONObject: body, options: [])
        let reply = try await link.perform(payload)
        return try extractData(reply)
    }

    // MARK: Commands

    public func status() async throws -> BoardStatus {
        let data = try await request("status.get")
        guard let status = BoardJSON.status(data) else {
            throw BoardKeyError(code: .transport, message: "板端状态返回无法解析。")
        }
        return status
    }

    public func config() async throws -> BoardConfig {
        let data = try await request("config.get")
        guard let config = BoardJSON.config(data) else {
            throw BoardKeyError(code: .transport, message: "板端配置返回无法解析。")
        }
        return config
    }

    public func setConfig(_ config: BoardConfig) async throws -> BoardConfig {
        if let error = config.validationError() {
            throw BoardKeyError(code: .invalid, message: error)
        }
        let params: [String: Any] = [
            "enterRssi": config.enterRssi, "exitRssi": config.exitRssi,
            "enterHoldS": config.enterHoldS, "exitHoldS": config.exitHoldS,
            "coolDownS": config.coolDownS, "unlockWindowMax": config.unlockWindowMax,
            "hidMode": config.hidMode, "flowSoft": config.flowSoftBytes, "flowHard": config.flowHardBytes,
        ]
        let data = try await request("config.set", params)
        return BoardJSON.config(data) ?? config
    }

    public func pairOpen(seconds: Int = 120) async throws -> Int64 {
        let bounded = min(300, max(30, seconds))
        let data = try await request("pair.open", ["sec": bounded])
        return BoardJSON.int64(BoardJSON.dict(data)?["expiresAtMs"]) ?? (now() + Int64(bounded) * 1000)
    }

    public func pairStop() async throws {
        _ = try await request("pair.stop")
    }

    public func devices() async throws -> [BoardBoundDevice] {
        let data = try await request("devices.list")
        guard let devices = BoardJSON.devices(data) else {
            throw BoardKeyError(code: .transport, message: "板端设备列表返回无法解析。")
        }
        return devices
    }

    public func updateDevice(_ patch: BoardDevicePatch) async throws -> BoardBoundDevice {
        var params: [String: Any] = ["id": patch.id]
        if let label = patch.label { params["label"] = label }
        if let enabled = patch.enabled { params["enabled"] = enabled }
        if let allowUnlock = patch.allowUnlock { params["allowUnlock"] = allowUnlock }
        if let allowLock = patch.allowLock { params["allowLock"] = allowLock }
        let data = try await request("devices.update", params)
        guard let device = BoardJSON.device(data) else {
            throw BoardKeyError(code: .transport, message: "板端设备更新返回无法解析。")
        }
        return device
    }

    public func kick(id: String) async throws {
        _ = try await request("devices.kick", ["id": id])
    }

    public func forget(id: String) async throws {
        _ = try await request("devices.forget", ["id": id])
    }

    /// Writes cloud credentials through the board's sharded field protocol
    /// (cloud.fieldBegin -> gw_frame chunks on ...0005 -> cloud.commit). A single
    /// cloud.provision JSON with real JWTs exceeds the ATT write limit, and the
    /// board parses expiry fields only on this path (audit finding A1).
    public func provision(_ provision: BoardCloudProvision) async throws {
        let order = ["vin", "phone", "ssoId", "deviceId", "ssoToken", "accessToken",
                     "securityToken", "secPwdEnc", "accessExpMs", "securityExpMs"]
        for name in order {
            guard let raw = provision.fields[name], !raw.isEmpty else { continue }
            let payload = Array(raw.utf8)
            _ = try await request("cloud.fieldBegin", ["name": name, "total": payload.count])
            var offset = 0
            while offset < payload.count {
                let n = min(BoardFirmwareImage.chunkSize, payload.count - offset)
                let frame = BoardFirmwareOta.frame(offset: offset, payload: Data(payload[offset..<(offset + n)]))
                let reply = try await link.writeFrame(frame)
                let ack = try extractData(reply)
                /* Board ack is {"data":{"received":N}} — parse the nested field,
                 * falling back to a bare-int data for robustness. */
                let received = BoardJSON.int(BoardJSON.dict(ack)?["received"]) ?? BoardJSON.int(ack)
                guard received == offset + n else {
                    throw BoardKeyError(code: .transport, message: "凭据分片确认不连续（\(name)）。")
                }
                offset += n
            }
        }
        let data = try await request("cloud.commit")
        guard BoardJSON.bool(BoardJSON.dict(data)?["provisioned"]) == true else {
            throw BoardKeyError(code: .notProvisioned, message: "板端凭据校验未通过（缺少必填字段）。")
        }
    }

    public func cloudClear() async throws {
        _ = try await request("cloud.clear")
    }

    public func renewNow(kind: String = "all") async throws -> BoardTokenExpiry {
        let data = try await request("cloud.renewNow", ["kind": kind])
        return BoardJSON.tokenExpiry(data)
    }

    public func acknowledgeQuota() async throws {
        _ = try await request("flow.ackTrip")
    }

    /// Subscribes (or unsubscribes) to board event pushes on ...0004. The board
    /// auto-unsubscribes when the management link drops.
    public func subscribeEvents(_ enabled: Bool) async throws {
        _ = try await request("event.subscribe", ["enabled": enabled])
    }

    /// Board modem AT diagnostics (modem.status → {result}). The board serializes
    /// this with renew/send (B9), so it can take up to ~30 s.
    public func modemStatus() async throws -> String {
        let data = try await request("modem.status")
        if let d = BoardJSON.dict(data) { return BoardJSON.string(d["result"]) ?? "" }
        return BoardJSON.string(data) ?? ""
    }

    // MARK: Per-phone RSSI calibration

    public func calRead() async throws -> BoardCalSample {
        let data = try await request("cal.read")
        let d = BoardJSON.dict(data)
        return BoardCalSample(active: BoardJSON.bool(d?["active"]) ?? false, rssi: BoardJSON.int(d?["rssi"]))
    }

    @discardableResult
    public func calSet(id: String, enterRssi: Int, exitRssi: Int) async throws -> BoardBoundDevice? {
        let data = try await request("cal.set", [
            "id": id, "enterRssi": enterRssi, "exitRssi": exitRssi,
        ])
        return BoardJSON.device(data)
    }

    public func calClear(id: String) async throws {
        _ = try await request("cal.clear", ["id": id])
    }

    /// 结束板端标定模式：板端断开标定连接并恢复 HID 广播。
    public func calEnd() async throws {
        _ = try await request("cal.end")
    }

    public func logs(sinceSeq: UInt64, limit: Int = 50) async throws -> BoardLogPage {
        let bounded = min(50, max(1, limit))
        let data = try await request("log.list", ["sinceSeq": Int(sinceSeq), "limit": bounded])
        guard let page = BoardJSON.logs(data) else {
            throw BoardKeyError(code: .transport, message: "板端日志返回无法解析。")
        }
        return page
    }

    public func factoryReset() async throws {
        _ = try await request("factoryReset", ["confirm": true])
    }

    public func reboot() async throws {
        _ = try await request("board.reboot")
    }

    // MARK: Firmware update (BLE only, never over 4G)

    public func beginOta(image: BoardFirmwareImage) async throws -> Int {
        let params: [String: Any] = ["size": image.data.count, "sha256": image.sha256Hex, "version": image.version]
        let data = try await request("ota.begin", params)
        let maxChunk = BoardJSON.int(BoardJSON.dict(data)?["maxChunk"]) ?? BoardFirmwareImage.chunkSize
        return max(1, min(maxChunk, BoardFirmwareImage.chunkSize))
    }

    public func abortOta() async throws {
        _ = try await request("ota.abort")
    }

    /// Uploads every 180-byte chunk, then asks the board to verify and reboot.
    /// Any transport or board error is surfaced as BoardKeyError; the caller keeps the old firmware.
    public func uploadFirmware(
        image: BoardFirmwareImage,
        progress: @escaping @Sendable (BoardOtaProgress) -> Void
    ) async throws {
        let chunkLimit = try await beginOta(image: image)
        let total = image.data.count
        var sent = 0
        do {
            for chunk in BoardFirmwareOta.chunks(for: image) {
                if chunk.payload.count > chunkLimit {
                    throw BoardKeyError(code: .otaBadImage, message: "板端分片上限小于固件约定。")
                }
                let frame = BoardFirmwareOta.frame(offset: chunk.offset, payload: chunk.payload)
                let reply = try await link.writeFrame(frame)
                _ = try extractData(reply)
                sent = chunk.offset + chunk.payload.count
                progress(BoardOtaProgress(phase: .uploading, sentBytes: sent, totalBytes: total))
            }
            progress(BoardOtaProgress(phase: .verifying, sentBytes: total, totalBytes: total))
            let endData = try await request("ota.end")
            let rebooting = BoardJSON.bool(BoardJSON.dict(endData)?["reboot"]) ?? true
            if rebooting {
                progress(BoardOtaProgress(phase: .rebooting, sentBytes: total, totalBytes: total))
            }
            progress(BoardOtaProgress(phase: .done(image.version), sentBytes: total, totalBytes: total))
        } catch {
            try? await request("ota.abort")
            throw error
        }
    }
}
