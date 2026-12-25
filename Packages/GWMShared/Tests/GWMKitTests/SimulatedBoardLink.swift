import Foundation
import GWMCore
import GWMKit

// Compiled only by GWMKitTests and EntryTests. No Bluetooth, file or network access.
func makeSyntheticFirmwareBin(
    size: Int = 500, version: String = "4.0.20", project: String = "gwmkey_c3",
    buildByte: UInt8 = 0x5A, chip: UInt16 = 5
) -> Data {
    var data = Data(repeating: 0, count: max(size, 208))
    data[0] = 0xE9
    data[12] = UInt8(chip & 0xFF)
    data[13] = UInt8(chip >> 8)
    // esp_app_desc_t magic 0xABCD5432 little-endian at file offset 32.
    data[32] = 0x32
    data[33] = 0x54
    data[34] = 0xCD
    data[35] = 0xAB
    for (i, b) in Array(version.utf8.prefix(31)).enumerated() { data[48 + i] = b }
    for (i, b) in Array(project.utf8.prefix(31)).enumerated() { data[80 + i] = b }
    for i in 0 ..< 32 { data[176 + i] = buildByte }
    if size < 208 { return data.subdata(in: 0 ..< max(0, size)) }
    if size != data.count { return data.subdata(in: 0 ..< size) }
    return data
}

enum FrameAckMode: Sendable {
    case normal
    case wrongReceived
    case wrongBatch
    case wrongField
    case wrongAttempt
    case boardError(String)
    case dropTransport
    case custom(String)
}

/// Stateful in-memory board model for tests. Strictly echoes request id/cmd (or frame ack rules)
/// unless a fault override is configured. Computes targetMatch locally like the board.
final class SimulatedBoardLink: BoardConnection, @unchecked Sendable {
    let lock = NSRecursiveLock()
    let maxWriteLength: Int
    let boardId = "BOARD-SIM-0001"
    var statusFields: [String: Any] = [:]
    var configFields: [String: Any]
    var devicesList: [[String: Any]] = []
    var logItems: [[String: Any]] = []
    var modemResult = "AT+CGMM => ML307C\r\n+CPIN: READY\r\n+CEREG: 1"
    var renewData: [String: Any] = ["ok": true, "accessOk": true, "securityOk": true]

    private(set) var commands: [String] = []
    private(set) var parsedParams: [[String: Any]] = []
    private(set) var adminKeys: [String] = []
    private(set) var closedCount = 0
    private(set) var commitAppliedCount = 0
    private(set) var cloudFrameCount = 0
    private(set) var lastOtaFrames: [Data] = []

    var nonceHex = "000102030405060708090a0b0c0d0e0f"
    var forceRejectAuth = false
    var rawOverrides: [String: String] = [:]
    var commandError: [String: (String, String)] = [:]
    var frameAckMode: FrameAckMode = .normal
    var dropCommitReceipt = false
    var dropClearReceipt = false
    var statusFailuresBeforeSuccess = 0
    var configSetOmitsData = false
    var pairRemainingMs = 90_000
    var pairExpiresAtMs: Int64 = 1_700_000_090_000
    var ackTripLeavesTripped = false
    var calFallback: [String: Any] = ["active": true, "rssi": -62, "remainingMs": 90_000]
    var factoryResetMode: String = "ok" // ok | partial | explicitError | dropReply | keepOldKey
    var otaBeginMaxChunk = 180
    var otaEndMode: String = "ok" // ok | reject | dropTransport
    var legacyLogsOnly = false

    var provisionedVin = ""
    var provisionedAccount = ""
    let connectedPeripheralIdentifier: String? = "fixture-normal-peripheral"
    private var openFails = false
    private var onWriteFrame: (@Sendable (BoardFrameContext) -> Void)?
    private var otaAttempt = ""
    private var otaTargetBuild = ""
    private var otaVersion = ""

    private var stagingBatch: String?
    private var stagingBaseRev: Int = 0
    private var currentFieldName: String?
    private var currentFieldTotal = 0
    private var stagedBytes: [String: [Int: Data]] = [:]

    init(maxWriteLength: Int = 244) {
        self.maxWriteLength = maxWriteLength
        self.configFields = [
            "enterRssi": -65, "exitRssi": -71, "enterHoldS": 3, "exitHoldS": 5,
            "coolDownS": 30, "unlockWindowMax": 4, "hidMode": 1,
            "flowSoft": 60 * 1024 * 1024, "flowHard": 80 * 1024 * 1024,
        ]
        self.statusFields = [
            "caps": 2, "boardId": boardId, "bootId": "boot-1", "fwVersion": "1.2.3",
            "uptimeMs": 123_456, "hidMode": 1, "activeHidMode": 1, "pendingRestart": false,
            "slotDeviceId": "phone-aaaa1111", "blockedDevices": [String](),
            "cloudProvisioned": false,
            "tokens": ["accessDays": 5, "securityDays": 20],
            "maintenance": "normal", "storageState": "ok",
            "configRev": 3, "effectiveRev": 3, "cloudRev": 4,
            "effectiveThresholds": ["enterRssi": -65, "exitRssi": -71],
            "thresholdSource": "global", "lastCommit": NSNull(), "vehicleHint": NSNull(),
            "targetMatch": "unknown", "controlReady": false,
            "runningProject": "gwmkey_c3",
            "runningBuildId": String(repeating: "a", count: 64),
            "otaState": "VALID", "lastOta": NSNull(),
            "pairRemainingMs": 0, "calRemainingMs": 0, "logSeq": 0,
            "flow": [
                "today": 100, "todayTx": 40, "todayRx": 60, "windowTotal": 2_000,
                "soft": 60 * 1024 * 1024, "hard": 80 * 1024 * 1024,
                "tripped": false, "sinceAck": 0, "softExceeded": false,
            ],
        ]
        self.devicesList = [
            [
                "id": "phone-aaaa1111", "label": "测试手机A", "connected": true,
                "blocked": false, "enabled": true, "allowUnlock": true, "allowLock": true,
                "lastSeenMs": 1000, "calibrated": false,
            ],
            [
                "id": "phone-bbbb2222", "label": "测试手机B", "connected": false,
                "blocked": false, "enabled": true, "allowUnlock": true, "allowLock": false,
                "lastSeenMs": 2000, "calibrated": false,
            ],
        ]
        self.provisionedVin = "VIN12345678901234"
        self.provisionedAccount = "sso-user-1"
    }

    // Synchronous inspection and fault injection; never hold the lock across suspension.
    func setRejectAuth(_ value: Bool) { lock.withLock { forceRejectAuth = value } }
    func setOpenFails(_ value: Bool) { lock.withLock { openFails = value } }
    func closeCount() -> Int { lock.withLock { closedCount } }
    func updateStatus(_ change: (inout [String: Any]) -> Void) { lock.withLock { change(&statusFields) } }
    func updateConfig(_ change: (inout [String: Any]) -> Void) { lock.withLock { change(&configFields) } }
    func statusSnapshot() -> [String: Any] { lock.withLock { statusFields } }
    func setDevices(_ devices: [[String: Any]]) { lock.withLock { devicesList = devices } }
    func setOnWriteFrame(_ hook: (@Sendable (BoardFrameContext) -> Void)?) { lock.withLock { onWriteFrame = hook } }

    func setStatus(_ key: String, _ value: Any?) {
        lock.withLock { statusFields[key] = value ?? NSNull() }
    }

    func setFlowTripped(_ tripped: Bool) {
        lock.withLock {
            var flow = (statusFields["flow"] as? [String: Any]) ?? [:]
            flow["tripped"] = tripped
            statusFields["flow"] = flow
        }
    }

    func setProvisionedState(vin: String, account: String, provisioned: Bool = true, cloudRev: Int? = nil) {
        lock.withLock {
            provisionedVin = vin
            provisionedAccount = account
            statusFields["cloudProvisioned"] = provisioned
            statusFields["vehicleHint"] = provisioned && vin.count >= 4 ? String(vin.suffix(4)) : NSNull()
            statusFields["controlReady"] = provisioned
            if let cloudRev { statusFields["cloudRev"] = cloudRev }
        }
    }

    func setLogItems(_ items: [BoardLogItem]) {
        lock.withLock {
            logItems = items.map { item in
                var d: [String: Any] = [
                    "seq": Int(item.seq), "atMs": Int(item.atMs), "kind": item.kind,
                    "result": item.result, "bytes": item.bytes, "flowToday": item.flowTodayBytes,
                ]
                if let detail = item.detail { d["detail"] = detail }
                if let dev = item.deviceId { d["deviceId"] = dev }
                return d
            }
            statusFields["logSeq"] = logItems.map { BoardJSON.int($0["seq"]) ?? 0 }.max() ?? 0
        }
    }

    func setFrameAckMode(_ mode: FrameAckMode) { lock.withLock { frameAckMode = mode } }
    func setRawOverride(_ cmd: String, _ json: String?) {
        lock.withLock {
            if let json {
                rawOverrides[cmd] = json
            } else {
                rawOverrides.removeValue(forKey: cmd)
            }
        }
    }
    func setPairRemainingMs(_ value: Int) { lock.withLock { pairRemainingMs = value } }
    func setAckTripLeavesTripped(_ value: Bool) { lock.withLock { ackTripLeavesTripped = value } }
    func setLegacyLogsOnly(_ value: Bool) { lock.withLock { legacyLogsOnly = value } }
    func setOtaEndMode(_ value: String) { lock.withLock { otaEndMode = value } }
    func setFactoryResetMode(_ value: String) { lock.withLock { factoryResetMode = value } }
    func setCalFallback(_ item: [String: Any]) { lock.withLock { calFallback = item } }
    func setCommandError(_ cmd: String, code: String?, message: String? = nil) {
        lock.withLock { if let code { commandError[cmd] = (code, message ?? code) } else { commandError[cmd] = nil } }
    }
    func setDropCommitReceipt(_ value: Bool) { lock.withLock { dropCommitReceipt = value } }
    func setStatusFailures(_ count: Int) { lock.withLock { statusFailuresBeforeSuccess = count } }

    func commandList() -> [String] { lock.withLock { return commands } }
    func commandCount(_ cmd: String) -> Int { lock.withLock { return commands.filter { $0 == cmd }.count } }
    func adminKeyList() -> [String] { lock.withLock { return adminKeys } }
    private func paramDictUnlocked(forCommand cmd: String, occurrence: Int) -> [String: Any]? {
        let matching = parsedParams.filter { ($0["_cmd"] as? String) == cmd }
        if matching.isEmpty { return nil }
        if occurrence >= 0 { return occurrence < matching.count ? matching[occurrence] : nil }
        return matching.last
    }
    func intParam(_ cmd: String, _ key: String) -> Int? {
        lock.withLock { BoardJSON.int(paramDictUnlocked(forCommand: cmd, occurrence: -1)?[key]) }
    }
    func stringParam(_ cmd: String, _ key: String) -> String? {
        lock.withLock { BoardJSON.string(paramDictUnlocked(forCommand: cmd, occurrence: -1)?[key]) }
    }
    func boolParam(_ cmd: String, _ key: String) -> Bool? {
        lock.withLock { BoardJSON.strictBool(paramDictUnlocked(forCommand: cmd, occurrence: -1)?[key]) }
    }
    func hasParam(_ cmd: String, _ key: String) -> Bool {
        lock.withLock {
            guard let d = paramDictUnlocked(forCommand: cmd, occurrence: -1) else { return false }
            return d[key] != nil
        }
    }

    // MARK: BoardConnection

    func open() async throws {
        try lock.withLock {
            if openFails { throw BoardKeyError(code: .transport) }
        }
    }

    func close() async {
        lock.withLock { closedCount += 1 }
    }

    func otaFramesSnapshot() -> [Data] {
        lock.withLock { lastOtaFrames }
    }

    func cloudFrameCountSnapshot() -> Int {
        lock.withLock { cloudFrameCount }
    }

    private func envelopeData(id: Int, cmd: String, ok: Bool, data: Any?, error: String? = nil, message: String? = nil) -> Data {
        var obj: [String: Any] = ["id": id, "ok": ok, "cmd": cmd]
        if ok {
            obj["data"] = data ?? [String: Any]()
        } else {
            obj["error"] = error ?? "transport"
            obj["message"] = message ?? error ?? "transport"
        }
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    private func okData(id: Int, cmd: String, data: Any) -> Data {
        envelopeData(id: id, cmd: cmd, ok: true, data: data)
    }

    private func errData(id: Int, cmd: String, code: String, message: String? = nil) -> Data {
        envelopeData(id: id, cmd: cmd, ok: false, data: nil, error: code, message: message)
    }

    private func statusData(params: [String: Any]) -> [String: Any] {
        var d = statusFields
        let cloudProvisioned = BoardJSON.bool(d["cloudProvisioned"]) ?? false
        if !cloudProvisioned {
            d["targetMatch"] = "unknown"
        } else if let expectedVin = BoardJSON.string(params["expectedVin"]),
                  let expectedAccount = BoardJSON.string(params["expectedAccountId"]) {
            let match = expectedVin == provisionedVin && expectedAccount == provisionedAccount
            d["targetMatch"] = match ? "match" : "mismatch"
        } else {
            // Ordinary status.get carries no target info: board reports unknown.
            d["targetMatch"] = "unknown"
        }
        return d
    }

    func perform(_ command: BoardCommand) async throws -> BoardReplyEnvelope {
        try BoardReplyEnvelope(lock.withLock { try buildReply(command.bytes) })
    }

    private func buildReply(_ requestJSON: Data) throws -> Data {
        guard let obj = (try? JSONSerialization.jsonObject(with: requestJSON)) as? [String: Any],
              let id = BoardJSON.int(obj["id"]),
              let cmd = BoardJSON.string(obj["cmd"]) else {
            return Data(#"{"id":0,"ok":false,"cmd":"","error":"invalid"}"#.utf8)
        }
        let params = (obj["params"] as? [String: Any]) ?? [:]
        var tracked = params
        tracked["_cmd"] = cmd
        parsedParams.append(tracked)
        commands.append(cmd)

        if let raw = rawOverrides[cmd] { return Data(raw.utf8) }
        if let (code, message) = commandError[cmd] { return errData(id: id, cmd: cmd, code: code, message: message) }

        switch cmd {
        case "setAdminKey":
            guard let key = BoardJSON.string(params["key"]) else { return errData(id: id, cmd: cmd, code: "invalid") }
            adminKeys.append(key)
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "hello":
            return okData(id: id, cmd: cmd, data: ["nonce": nonceHex])
        case "auth":
            if forceRejectAuth { return errData(id: id, cmd: cmd, code: "authRequired") }
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "status.get":
            if statusFailuresBeforeSuccess > 0 {
                statusFailuresBeforeSuccess -= 1
                throw BoardKeyError(code: .transport, message: "模拟 status.get 链路中断")
            }
            return okData(id: id, cmd: cmd, data: statusData(params: params))
        case "config.get":
            return okData(id: id, cmd: cmd, data: configFields)
        case "config.set":
            if configSetOmitsData { return okData(id: id, cmd: cmd, data: [String: Any]()) }
            for key in ["enterRssi", "exitRssi", "enterHoldS", "exitHoldS", "coolDownS", "unlockWindowMax", "hidMode"] {
                if let v = BoardJSON.int(params[key]) { configFields[key] = v }
            }
            if let soft = BoardJSON.int(params["flowSoft"]) { configFields["flowSoft"] = soft }
            if let hard = BoardJSON.int(params["flowHard"]) { configFields["flowHard"] = hard }
            let rev = (BoardJSON.int(statusFields["configRev"]) ?? 0) + 1
            statusFields["configRev"] = rev
            statusFields["effectiveRev"] = rev
            statusFields["effectiveThresholds"] = ["enterRssi": configFields["enterRssi"]!, "exitRssi": configFields["exitRssi"]!]
            return okData(id: id, cmd: cmd, data: configFields)
        case "pair.open":
            let remain = pairRemainingMs
            statusFields["pairRemainingMs"] = remain
            return okData(id: id, cmd: cmd, data: ["remainingMs": remain, "expiresAtMs": pairExpiresAtMs])
        case "pair.stop":
            pairRemainingMs = 0
            statusFields["pairRemainingMs"] = 0
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "devices.list":
            return okData(id: id, cmd: cmd, data: ["items": devicesList])
        case "devices.update":
            guard let targetID = BoardJSON.string(params["id"]),
                  let index = devicesList.firstIndex(where: { ($0["id"] as? String) == targetID }) else {
                return errData(id: id, cmd: cmd, code: "invalid", message: "unknown device")
            }
            var entry = devicesList[index]
            for key in ["label", "enabled", "allowUnlock", "allowLock"] where params[key] != nil {
                entry[key] = params[key]
            }
            devicesList[index] = entry
            return okData(id: id, cmd: cmd, data: entry)
        case "devices.kick":
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "devices.forget":
            if let targetID = BoardJSON.string(params["id"]) {
                devicesList.removeAll { ($0["id"] as? String) == targetID }
            }
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "cloud.begin":
            guard let batch = BoardJSON.string(params["batchId"]), UUID(uuidString: batch) != nil else {
                return errData(id: id, cmd: cmd, code: "invalid", message: "batchId must be UUID")
            }
            let baseRev = BoardJSON.int(params["baseRev"]) ?? -1
            guard baseRev == (BoardJSON.int(statusFields["cloudRev"]) ?? 0) else {
                return errData(id: id, cmd: cmd, code: "busy", message: "baseRev mismatch")
            }
            stagingBatch = batch
            stagingBaseRev = baseRev
            stagedBytes = [:]
            currentFieldName = nil
            return okData(id: id, cmd: cmd, data: ["batchId": batch, "baseRev": baseRev])
        case "cloud.fieldBegin":
            guard let batch = BoardJSON.string(params["batchId"]), batch == stagingBatch,
                  let name = BoardJSON.string(params["name"]),
                  let total = BoardJSON.int(params["total"]), total > 0 else {
                return errData(id: id, cmd: cmd, code: "invalid", message: "bad fieldBegin")
            }
            currentFieldName = name
            currentFieldTotal = total
            stagedBytes[name] = [:]
            return okData(id: id, cmd: cmd, data: ["batchId": batch, "name": name])
        case "cloud.abort":
            stagingBatch = nil
            stagedBytes = [:]
            currentFieldName = nil
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "cloud.commit":
            let batch = BoardJSON.string(params["batchId"])
            let baseRev = BoardJSON.int(params["baseRev"])
            guard let batch, batch == stagingBatch, baseRev == stagingBaseRev else {
                return errData(id: id, cmd: cmd, code: "invalid", message: "no matching staged batch")
            }
            var merged: [String: String] = [:]
            for (name, chunks) in stagedBytes {
                let sortedOffsets = chunks.keys.sorted()
                var data = Data()
                for off in sortedOffsets {
                    if let chunk = chunks[off] { data.append(chunk) }
                }
                if let text = String(data: data, encoding: .utf8) { merged[name] = text }
            }
            if let vin = merged["vin"] { provisionedVin = vin }
            if let account = merged["ssoId"] { provisionedAccount = account }
            statusFields["cloudProvisioned"] = true
            statusFields["vehicleHint"] = provisionedVin.count >= 4 ? String(provisionedVin.suffix(4)) : NSNull()
            statusFields["controlReady"] = true
            let newRev = (BoardJSON.int(statusFields["cloudRev"]) ?? 0) + 1
            statusFields["cloudRev"] = newRev
            statusFields["lastCommit"] = ["batchId": batch, "result": "committed", "rev": newRev]
            stagingBatch = nil
            stagedBytes = [:]
            commitAppliedCount += 1
            if dropCommitReceipt {
                throw BoardKeyError(code: .transport, message: "模拟 cloud.commit 回执丢失（板端已执行）")
            }
            return okData(id: id, cmd: cmd, data: ["provisioned": true, "batchId": batch, "rev": newRev])
        case "cloud.clear":
            let batch = BoardJSON.string(params["batchId"]) ?? UUID().uuidString
            let baseRev = BoardJSON.int(params["baseRev"]) ?? (BoardJSON.int(statusFields["cloudRev"]) ?? 0)
            provisionedVin = ""
            provisionedAccount = ""
            statusFields["cloudProvisioned"] = false
            statusFields["controlReady"] = false
            statusFields["vehicleHint"] = NSNull()
            let newRev = baseRev + 1
            statusFields["cloudRev"] = newRev
            statusFields["lastCommit"] = ["batchId": batch, "result": "cleared", "rev": newRev]
            if dropCommitReceipt || dropClearReceipt {
                throw BoardKeyError(code: .transport, message: "模拟 cloud.clear 回执丢失")
            }
            return okData(id: id, cmd: cmd, data: ["cleared": true, "batchId": batch, "rev": newRev])
        case "cloud.renewNow":
            return okData(id: id, cmd: cmd, data: renewData)
        case "flow.ackTrip":
            var flow = (statusFields["flow"] as? [String: Any]) ?? [:]
            if !ackTripLeavesTripped {
                flow["tripped"] = false
                flow["sinceAck"] = 0
            }
            statusFields["flow"] = flow
            return okData(id: id, cmd: cmd, data: ["ok": true])
        case "prox.trace":
            let perMs = BoardJSON.int(params["perMs"]) ?? 0
            return okData(id: id, cmd: cmd, data: ["perMs": perMs])
        case "event.subscribe":
            return okData(id: id, cmd: cmd, data: ["enabled": params["enabled"] ?? false])
        case "modem.status":
            return okData(id: id, cmd: cmd, data: ["result": modemResult])
        case "cal.read":
            return okData(id: id, cmd: cmd, data: calFallback)
        case "cal.set":
            guard let targetID = BoardJSON.string(params["id"]),
                  let index = devicesList.firstIndex(where: { ($0["id"] as? String) == targetID }) else {
                return errData(id: id, cmd: cmd, code: "invalid")
            }
            devicesList[index]["calibrated"] = true
            devicesList[index]["enterRssi"] = params["enterRssi"]
            devicesList[index]["exitRssi"] = params["exitRssi"]
            return okData(id: id, cmd: cmd, data: devicesList[index])
        case "cal.clear":
            if let targetID = BoardJSON.string(params["id"]),
               let index = devicesList.firstIndex(where: { ($0["id"] as? String) == targetID }) {
                devicesList[index]["calibrated"] = false
                devicesList[index].removeValue(forKey: "enterRssi")
                devicesList[index].removeValue(forKey: "exitRssi")
            }
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "cal.end":
            statusFields["maintenance"] = "normal"
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "log.list":
            return okData(id: id, cmd: cmd, data: buildLogPage(params: params))
        case "factoryReset":
            switch factoryResetMode {
            case "partial":
                return okData(id: id, cmd: cmd, data: ["ok": false, "bondsCleared": true, "storageOk": false])
            case "explicitError":
                return errData(id: id, cmd: cmd, code: "storage", message: "NVS erase failed")
            case "dropReply":
                forceRejectAuth = true
                throw BoardKeyError(code: .transport, message: "模拟恢复出厂回执丢失")
            case "keepOldKey":
                return okData(id: id, cmd: cmd, data: ["reboot": true])
            default:
                forceRejectAuth = true
                devicesList = []
                statusFields["cloudProvisioned"] = false
                return okData(id: id, cmd: cmd, data: ["reboot": true, "ok": true])
            }
        case "ota.begin":
            guard let attempt = BoardJSON.string(params["attemptId"]), UUID(uuidString: attempt) != nil else {
                return errData(id: id, cmd: cmd, code: "invalid", message: "bad attemptId")
            }
            otaAttempt = attempt
            otaTargetBuild = BoardJSON.string(params["targetBuildId"]) ?? ""
            otaVersion = BoardJSON.string(params["version"]) ?? ""
            statusFields["maintenance"] = "ota"
            return okData(id: id, cmd: cmd, data: ["maxChunk": otaBeginMaxChunk])
        case "ota.end":
            switch otaEndMode {
            case "reject":
                return errData(id: id, cmd: cmd, code: "otaBadImage", message: "image verify failed")
            case "dropTransport":
                throw BoardKeyError(code: .transport, message: "模拟 ota.end 后断链")
            case "confirmed", "rolledBack", "pendingVerify":
                let pending = otaEndMode == "pendingVerify"
                let rollback = otaEndMode == "rolledBack"
                statusFields["bootId"] = UUID().uuidString
                if !rollback {
                    statusFields["runningBuildId"] = otaTargetBuild
                    statusFields["fwVersion"] = otaVersion
                }
                statusFields["otaState"] = pending ? "PENDING_VERIFY" : "VALID"
                statusFields["maintenance"] = pending ? "boot" : "normal"
                statusFields["lastOta"] = ["attemptId": otaAttempt, "targetBuildId": otaTargetBuild,
                                           "result": pending ? "pending" : otaEndMode]
            default:
                statusFields["maintenance"] = "normal"
            }
            return okData(id: id, cmd: cmd, data: ["reboot": true])
        case "ota.abort":
            statusFields["maintenance"] = "normal"
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "board.reboot":
            return okData(id: id, cmd: cmd, data: [String: Any]())
        default:
            return errData(id: id, cmd: cmd, code: "unsupported")
        }
    }

    private func buildLogPage(params: [String: Any]) -> [String: Any] {
        let limit = min(50, max(1, BoardJSON.int(params["limit"]) ?? 50))
        let sorted = logItems.sorted { (BoardJSON.int($0["seq"]) ?? 0) < (BoardJSON.int($1["seq"]) ?? 0) }
        if legacyLogsOnly || (params["sinceSeq"] != nil && params["beforeSeq"] == nil) {
            let tail = Array(sorted.suffix(limit))
            let maxSeq = tail.last.flatMap { BoardJSON.int($0["seq"]) } ?? 0
            return ["items": tail, "nextSeq": maxSeq + 1]
        }
        let before = BoardJSON.int(params["beforeSeq"])
        let filtered: [[String: Any]]
        if let before {
            filtered = sorted.filter { (BoardJSON.int($0["seq"]) ?? 0) < before }
        } else {
            filtered = sorted
        }
        let pageItems = Array(filtered.suffix(limit))
        let hasMore = filtered.count > pageItems.count
        let seqs = sorted.compactMap { BoardJSON.int($0["seq"]) }
        let oldest = seqs.min() ?? 0
        let maxSeq = seqs.max() ?? 0
        let snapshot = BoardJSON.int(params["snapshotSeq"]) ?? maxSeq
        return [
            "items": pageItems,
            "nextSeq": maxSeq + 1,
            "oldestSeq": oldest,
            "snapshotSeq": snapshot,
            "bootId": BoardJSON.string(statusFields["bootId"]) ?? "boot-1",
            "hasMore": hasMore,
            "gap": false,
        ]
    }

    func writeFrame(_ frame: Data, context: BoardFrameContext) async throws -> BoardReplyEnvelope {
        let hook = lock.withLock { onWriteFrame }
        hook?(context)
        return try BoardReplyEnvelope(lock.withLock { try handleFrame(frame, context: context) })
    }

    private func handleFrame(_ frame: Data, context: BoardFrameContext) throws -> Data {
        guard frame.count >= 10 else {
            return errData(id: 0, cmd: context.replyCmd, code: "invalid", message: "short frame")
        }
        let values = Array(frame.prefix(10))
        let offset = Int(values[0]) | (Int(values[1]) << 8) | (Int(values[2]) << 16) | (Int(values[3]) << 24)
        let len = Int(values[4]) | (Int(values[5]) << 8)
        let expectedCRC = UInt32(values[6]) | (UInt32(values[7]) << 8) | (UInt32(values[8]) << 16) | (UInt32(values[9]) << 24)
        guard frame.count == 10 + len, BoardFirmwareOta.crc32(frame.subdata(in: 10 ..< frame.count)) == expectedCRC else {
            return errData(id: 0, cmd: context.replyCmd, code: "invalid", message: "crc/len mismatch")
        }

        switch context {
        case .cloudField(let batchId, let name, _):
            cloudFrameCount += 1
            guard stagingBatch == batchId, currentFieldName == name, offset + len <= currentFieldTotal else {
                return errData(id: 0, cmd: "cloud.field", code: "invalid", message: "field session mismatch")
            }
            stagedBytes[name, default: [:]][offset] = frame.subdata(in: 10 ..< frame.count)
            return try frameAckReply(
                cmd: "cloud.field", received: offset + len,
                extra: ["batchId": batchId, "name": name]
            )
        case .otaChunk(let attemptId, _):
            lastOtaFrames.append(frame)
            return try frameAckReply(cmd: "ota.chunk", received: offset + len, extra: ["attemptId": attemptId])
        }
    }

    private func frameAckReply(cmd: String, received: Int, extra: [String: Any]) throws -> Data {
        switch frameAckMode {
        case .normal:
            break
        case .wrongReceived:
            var d = extra
            d["received"] = 0
            return okData(id: 0, cmd: cmd, data: d)
        case .wrongBatch:
            var d = extra
            d["batchId"] = "WRONG-BATCH"
            d["received"] = received
            return okData(id: 0, cmd: cmd, data: d)
        case .wrongField:
            var d = extra
            d["name"] = "WRONG-FIELD"
            d["received"] = received
            return okData(id: 0, cmd: cmd, data: d)
        case .wrongAttempt:
            var d = extra
            d["attemptId"] = UUID().uuidString
            d["received"] = received
            return okData(id: 0, cmd: cmd, data: d)
        case .boardError(let code):
            return errData(id: 0, cmd: cmd, code: code)
        case .dropTransport:
            throw BoardKeyError(code: .transport, message: "模拟分片回执断链")
        case .custom(let json):
            return Data(json.utf8)
        }
        var d = extra
        d["received"] = received
        return okData(id: 0, cmd: cmd, data: d)
    }
}
