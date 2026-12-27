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
    private static let configKeys: Set<String> = ["unlockDistance", "lockDistance", "configRev"]
    var configFields: [String: Any] {
        get { statusFields.filter { Self.configKeys.contains($0.key) } }
        set { for key in Self.configKeys { statusFields[key] = newValue[key] } }
    }
    var devicesList: [[String: Any]] = [] {
        didSet { syncCurrentDevice() }
    }
    var logItems: [[String: Any]] = []

    private(set) var commands: [String] = []
    private(set) var parsedParams: [[String: Any]] = []
    private(set) var adminKeys: [String] = []
    private(set) var closedCount = 0
    private var disconnectConfirmed = true
    func setDisconnectConfirmed(_ value: Bool) { lock.withLock { disconnectConfirmed = value } }
    private(set) var commitAppliedCount = 0
    private(set) var cloudFrameCount = 0
    private(set) var lastOtaFrames: [Data] = []

    var nonceHex = "000102030405060708090a0b0c0d0e0f"
    var forceRejectAuth = false
    var rawOverrides: [String: String] = [:]
    private var replyData: [String: Any] = [:]
    var commandError: [String: (String, String)] = [:]
    var frameAckMode: FrameAckMode = .normal
    var dropCommitReceipt = false
    var dropClearReceipt = false
    var statusFailuresBeforeSuccess = 0
    private var rosterIncomplete = false
    func setRosterIncomplete(_ value: Bool) { lock.withLock { rosterIncomplete = value } }
    var configSetOmitsData = false
    var pairRemainingMs = 90_000
    var pairExpiresAtMs: Int64 = 1_700_000_090_000
    var ackTripLeavesTripped = false
    var factoryResetMode: String = "ok" // ok | partial | storageFailure | busy | invalid | unsupported | dropBeforeBoard | dropReply | keepOldKey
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
        self.statusFields = [
            "caps": 3, "boardId": boardId, "bootId": "boot-1", "fwVersion": "2.0.3",
            "initGeneration": 1, "initComplete": true, "networkMode": "resident",
            "pdpOnline": false, "lastAction": "lockSent",
            "uptimeMs": 123_456, "hidMode": 1, "activeHidMode": 1, "pendingRestart": false,
            "blockedDevices": [String](),
            "cloudProvisioned": false,
            "tokens": ["accessDays": 5, "securityDays": 20],
            "maintenance": "normal", "storageState": "ok",
            "configRev": 3, "effectiveRev": 3, "cloudRev": 4,
            "unlockDistance": "standard", "lockDistance": "standard",
            "effectiveUnlockDistance": "standard", "effectiveLockDistance": "standard",
            "lastCommit": NSNull(), "vehicleHint": NSNull(),
            "targetMatch": "unknown", "controlReady": false,
            "runningProject": "gwmkey_c3",
            "runningBuildId": String(repeating: "a", count: 64),
            "otaState": "VALID", "lastOta": NSNull(),
            "pairRemainingMs": 0, "logSeq": 0,
            "flow": [
                "today": 100, "todayTx": 40, "todayRx": 60, "windowTotal": 2_000,
                "soft": 60 * 1024 * 1024, "hard": 80 * 1024 * 1024,
                "tripped": false, "sinceAck": 0, "softExceeded": false,
            ],
        ]
        self.devicesList = [
            [
                "id": "phone-aaaa1111", "label": "测试手机A", "connected": true,
                "blocked": false, "enabled": true, "autoEnabled": true, "deviceRev": 1, "lastSeenMs": 1000,
            ],
            [
                "id": "phone-bbbb2222", "label": "测试手机B", "connected": false,
                "blocked": false, "enabled": true, "autoEnabled": false, "deviceRev": 1, "lastSeenMs": 2000,
            ],
        ]
        syncCurrentDevice()
        self.provisionedVin = "VIN12345678901234"
        self.provisionedAccount = "sso-user-1"
    }

    private var supportsPolicy: Bool { BoardJSON.revision(statusFields["caps"]) == 3 }

    private func syncCurrentDevice() {
        guard let current = devicesList.first(where: { BoardJSON.strictBool($0["connected"]) == true }) else {
            statusFields["slotDeviceId"] = NSNull()
            statusFields["currentDevice"] = NSNull()
            return
        }
        statusFields["slotDeviceId"] = current["id"]
        statusFields["currentDevice"] = current
    }

    // Synchronous inspection and fault injection; never hold the lock across suspension.
    func setRejectAuth(_ value: Bool) { lock.withLock { forceRejectAuth = value } }
    func setOpenFails(_ value: Bool) { lock.withLock { openFails = value } }
    func closeCount() -> Int { lock.withLock { closedCount } }
    func updateStatus(_ change: (inout [String: Any]) -> Void) { lock.withLock { change(&statusFields) } }
    func updateConfig(_ change: (inout [String: Any]) -> Void) { lock.withLock { change(&configFields) } }
    func statusSnapshot() -> [String: Any] { lock.withLock { statusFields } }
    func setDevices(_ devices: [[String: Any]]) { lock.withLock { devicesList = devices } }
    func updateCurrentDevice(_ change: (inout [String: Any]) -> Void) {
        lock.withLock {
            guard let slot = BoardJSON.string(statusFields["slotDeviceId"]),
                  let index = devicesList.firstIndex(where: { BoardJSON.string($0["id"]) == slot }) else { return }
            change(&devicesList[index])
        }
    }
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

    /// Simulates the board finishing the handover window, optionally after a new phone saved its bond.
    func finishHandover(addDeviceId: String? = nil, label: String = "新手机") {
        lock.withLock {
            pairRemainingMs = 0
            statusFields["pairRemainingMs"] = 0
            if BoardJSON.string(statusFields["maintenance"]) == "pair" {
                statusFields["maintenance"] = "normal"
            }
            guard let addDeviceId,
                  !devicesList.contains(where: { BoardJSON.string($0["id"]) == addDeviceId }) else { return }
            devicesList.append([
                "id": addDeviceId, "label": label, "connected": false, "blocked": false,
                "enabled": true, "autoEnabled": false, "deviceRev": 1, "lastSeenMs": 3000,
            ])
        }
    }
    func setAckTripLeavesTripped(_ value: Bool) { lock.withLock { ackTripLeavesTripped = value } }
    func setLegacyLogsOnly(_ value: Bool) { lock.withLock { legacyLogsOnly = value } }
    func setOtaEndMode(_ value: String) { lock.withLock { otaEndMode = value } }
    func setFactoryResetMode(_ value: String) { lock.withLock { factoryResetMode = value } }
    /// Inject just the payload, preserving the actual request id, command and a successful envelope.
    func setReplyData(_ cmd: String, _ data: Any?) { lock.withLock { replyData[cmd] = data } }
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
    func paramKeys(_ cmd: String) -> Set<String> {
        lock.withLock {
            let params = paramDictUnlocked(forCommand: cmd, occurrence: -1) ?? [:]
            return Set(params.keys).subtracting(["_cmd"])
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

    func closeForVerification() async -> Bool {
        await close()
        return lock.withLock { disconnectConfirmed }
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

    /// Unmodified board_status_json outputs from test/test_cross.c (synthetic identities).
    /// Use setReplyData to bypass simulated status merging, including default token days.
    static let firmwareStatuses: [(id: Int, payload: String)] = [
        (46, #"{"caps":3,"boardId":"0000000000000002","bootId":"0000000000000003","uptimeMs":6000,"storageState":"ok","maintenance":"normal","fwVersion":"fixture","runningProject":"gwmkey_c3","runningBuildId":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","otaState":"VALID","lastOta":null,"cloudRev":1,"cloudProvisioned":true,"controlReady":true,"lastCommit":{"batchId":"one","result":"committed","rev":1},"vehicleHint":"ock1","targetMatch":"match","slotDeviceId":"060504030201","blockedDevices":[],"logSeq":3,"pairRemainingMs":0,"configRev":1,"unlockDistance":"standard","lockDistance":"standard","effectiveRev":1,"effectiveUnlockDistance":"standard","effectiveLockDistance":"standard","currentDevice":{"id":"060504030201","label":"手机","connected":true,"blocked":false,"enabled":true,"autoEnabled":true,"deviceRev":2},"hidMode":1,"activeHidMode":1,"pendingRestart":false,"initGeneration":1,"initComplete":true,"networkMode":"resident","pdpOnline":true,"tokens":{"accessDays":2335,"securityDays":2335},"flow":{"today":0,"todayTx":0,"todayRx":0,"windowTotal":0,"windowTx":0,"windowRx":0,"soft":62914560,"hard":83886080,"sinceAck":0,"tripped":false,"softExceeded":false}}"#),
        (47, #"{"caps":3,"boardId":"0000000000000002","bootId":"0000000000000003","uptimeMs":6000,"storageState":"ok","maintenance":"normal","fwVersion":"fixture","runningProject":"gwmkey_c3","runningBuildId":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","otaState":"VALID","lastOta":null,"cloudRev":1,"cloudProvisioned":true,"controlReady":true,"lastCommit":{"batchId":"one","result":"committed","rev":1},"vehicleHint":"ock1","targetMatch":"match","slotDeviceId":"060504030201","blockedDevices":[],"logSeq":4,"pairRemainingMs":0,"configRev":1,"unlockDistance":"standard","lockDistance":"standard","effectiveRev":1,"effectiveUnlockDistance":"standard","effectiveLockDistance":"standard","currentDevice":{"id":"060504030201","label":"手机","connected":true,"blocked":false,"enabled":true,"autoEnabled":true,"deviceRev":2},"hidMode":1,"activeHidMode":1,"pendingRestart":false,"initGeneration":1,"initComplete":true,"networkMode":"resident","pdpOnline":true,"tokens":{"securityDays":2335},"flow":{"today":1509,"todayTx":1236,"todayRx":273,"windowTotal":1509,"windowTx":1236,"windowRx":273,"soft":62914560,"hard":83886080,"sinceAck":1509,"tripped":false,"softExceeded":false}}"#),
        (48, #"{"caps":3,"boardId":"0000000000000002","bootId":"0000000000000003","uptimeMs":6000,"storageState":"ok","maintenance":"normal","fwVersion":"fixture","runningProject":"gwmkey_c3","runningBuildId":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","otaState":"VALID","lastOta":null,"cloudRev":1,"cloudProvisioned":true,"controlReady":true,"lastCommit":{"batchId":"one","result":"committed","rev":1},"vehicleHint":"ock1","targetMatch":"match","slotDeviceId":"060504030201","blockedDevices":[],"logSeq":3,"pairRemainingMs":0,"configRev":1,"unlockDistance":"standard","lockDistance":"standard","effectiveRev":1,"effectiveUnlockDistance":"standard","effectiveLockDistance":"standard","currentDevice":{"id":"060504030201","label":"手机","connected":true,"blocked":false,"enabled":true,"autoEnabled":true,"deviceRev":2},"hidMode":1,"activeHidMode":1,"pendingRestart":false,"initGeneration":1,"initComplete":true,"networkMode":"resident","pdpOnline":true,"tokens":{},"flow":{"today":0,"todayTx":0,"todayRx":0,"windowTotal":0,"windowTx":0,"windowRx":0,"soft":62914560,"hard":83886080,"sinceAck":0,"tripped":false,"softExceeded":false}}"#),
        (60, #"{"caps":3,"boardId":"0000000000000002","bootId":"0000000000000003","uptimeMs":6000,"storageState":"ok","maintenance":"normal","fwVersion":"fixture","runningProject":"gwmkey_c3","runningBuildId":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","otaState":"VALID","lastOta":null,"cloudRev":1,"cloudProvisioned":true,"controlReady":true,"lastCommit":{"batchId":"one","result":"committed","rev":1},"vehicleHint":"ock1","targetMatch":"match","slotDeviceId":"060504030201","blockedDevices":[],"logSeq":3,"pairRemainingMs":0,"configRev":1,"unlockDistance":"standard","lockDistance":"standard","effectiveRev":1,"effectiveUnlockDistance":"standard","effectiveLockDistance":"standard","currentDevice":{"id":"060504030201","label":"手机","connected":true,"blocked":false,"enabled":true,"autoEnabled":true,"deviceRev":2},"hidMode":1,"activeHidMode":1,"pendingRestart":false,"initGeneration":1,"initComplete":true,"networkMode":"resident","pdpOnline":true,"tokens":{"accessDays":0,"securityDays":0},"flow":{"today":0,"todayTx":0,"todayRx":0,"windowTotal":0,"windowTx":0,"windowRx":0,"soft":62914560,"hard":83886080,"sinceAck":0,"tripped":false,"softExceeded":false}}"#),
        (85, #"{"caps":3,"boardId":"0000000000000002","bootId":"0000000000000003","uptimeMs":6000,"storageState":"ok","maintenance":"normal","fwVersion":"fixture","runningProject":"gwmkey_c3","runningBuildId":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","otaState":"VALID","lastOta":null,"cloudRev":1,"cloudProvisioned":true,"controlReady":true,"lastCommit":{"batchId":"one","result":"committed","rev":1},"vehicleHint":"ock1","targetMatch":"match","slotDeviceId":"060504030201","blockedDevices":[],"logSeq":4,"pairRemainingMs":0,"configRev":1,"unlockDistance":"standard","lockDistance":"standard","effectiveRev":1,"effectiveUnlockDistance":"standard","effectiveLockDistance":"standard","currentDevice":{"id":"060504030201","label":"手机","connected":true,"blocked":false,"enabled":true,"autoEnabled":true,"deviceRev":2},"hidMode":1,"activeHidMode":1,"pendingRestart":false,"initGeneration":1,"initComplete":true,"networkMode":"resident","pdpOnline":true,"tokens":{"accessDays":0,"securityDays":2335},"flow":{"today":1509,"todayTx":1236,"todayRx":273,"windowTotal":1509,"windowTx":1236,"windowRx":273,"soft":62914560,"hard":83886080,"sinceAck":1509,"tripped":false,"softExceeded":false}}"#),
    ]

    private func statusData(params: [String: Any]) -> [String: Any] {
        var d = statusFields
        if !supportsPolicy {
            for key in ["unlockDistance", "lockDistance", "effectiveUnlockDistance", "effectiveLockDistance", "currentDevice",
                        "initGeneration", "initComplete", "installProof", "networkMode", "pdpOnline", "lastAction"] {
                d[key] = nil
            }
        }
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

    private func setDistances(id: Int, params: [String: Any]) -> Data {
        let cmd = "config.set"
        guard supportsPolicy else { return errData(id: id, cmd: cmd, code: "unsupported") }
        guard params.count == 3, let rev = BoardJSON.revision(params["expectedRev"]),
              let unlock = BoardJSON.string(params["unlockDistance"]).flatMap(BoardDistance.init(rawValue:)),
              let lock = BoardJSON.string(params["lockDistance"]).flatMap(BoardDistance.init(rawValue:)),
              unlock <= lock else { return errData(id: id, cmd: cmd, code: "invalid") }
        guard rev == BoardJSON.revision(statusFields["configRev"]) else {
            return errData(id: id, cmd: cmd, code: "busy", message: "距离版本已变化，请刷新。")
        }
        if configSetOmitsData { return okData(id: id, cmd: cmd, data: [String: Any]()) }
        configFields = ["unlockDistance": unlock.rawValue, "lockDistance": lock.rawValue, "configRev": rev + 1]
        statusFields["effectiveRev"] = rev + 1
        statusFields["effectiveUnlockDistance"] = unlock.rawValue
        statusFields["effectiveLockDistance"] = lock.rawValue
        return okData(id: id, cmd: cmd, data: configFields)
    }

    private func updateDevice(id: Int, params: [String: Any]) -> Data {
        let cmd = "devices.update"
        guard supportsPolicy else { return errData(id: id, cmd: cmd, code: "unsupported") }
        let changes = ["label", "enabled", "autoEnabled"].filter { params[$0] != nil }
        guard changes.count == 1, let field = changes.first,
              let target = BoardJSON.string(params["id"]),
              let index = devicesList.firstIndex(where: { BoardJSON.string($0["id"]) == target }),
              let device = BoardJSON.device(devicesList[index]), device.permissionsKnown,
              let rev = BoardJSON.revision(params["expectedDeviceRev"]), rev > 0,
              let cloudRev = BoardJSON.revision(params["expectedCloudRev"]) else {
            return errData(id: id, cmd: cmd, code: "invalid")
        }
        if field == "label" {
            guard params.count == 4, let label = BoardJSON.string(params[field]),
                  BoardDeviceLabel.validationError(for: label) == nil else { return errData(id: id, cmd: cmd, code: "invalid") }
        } else {
            guard let on = BoardJSON.strictBool(params[field]), params.count == (on ? 6 : 4) else {
                return errData(id: id, cmd: cmd, code: "invalid")
            }
            if on {
                guard BoardJSON.strictBool(statusFields["cloudProvisioned"]) == true,
                      let vin = BoardJSON.string(params["expectedVin"]), !vin.isEmpty, vin == provisionedVin,
                      let account = BoardJSON.string(params["expectedAccountId"]), !account.isEmpty, account == provisionedAccount else {
                    return errData(id: id, cmd: cmd, code: "invalid", message: "无法核对车辆和账号。")
                }
            }
        }
        guard rev == device.deviceRev, cloudRev == BoardJSON.revision(statusFields["cloudRev"]) else {
            return errData(id: id, cmd: cmd, code: "busy", message: "手机或车辆配置版本已变化，请刷新。")
        }
        var entry = devicesList[index]
        entry[field] = params[field]
        if field == "enabled" { entry["autoEnabled"] = false }
        entry["deviceRev"] = rev + 1
        devicesList[index] = entry
        return okData(id: id, cmd: cmd, data: entry)
    }

    private func disableAllPhones() {
        for i in devicesList.indices {
            let rev = BoardJSON.revision(devicesList[i]["deviceRev"]) ?? 0
            devicesList[i]["autoEnabled"] = false
            devicesList[i]["deviceRev"] = rev + 1
        }
    }

    private func resetBusinessState() {
        forceRejectAuth = true
        let nextGeneration = supportsPolicy ? (BoardJSON.revision(statusFields["initGeneration"]) ?? 0) + 1 : 1
        statusFields["caps"] = 3
        statusFields["bootId"] = UUID().uuidString
        statusFields["initGeneration"] = nextGeneration
        statusFields["initComplete"] = true
        statusFields["maintenance"] = "normal"
        statusFields["lastOta"] = nil
        statusFields["installProof"] = nil
        statusFields["cloudProvisioned"] = false
        statusFields["controlReady"] = false
        statusFields["pdpOnline"] = false
        for field in ["unlockDistance", "lockDistance", "effectiveUnlockDistance", "effectiveLockDistance"] {
            statusFields[field] = "standard"
        }
        // Model the newly paired slot, not the original bond.
        devicesList = [["id": "new-phone", "label": "新手机", "connected": true, "blocked": false,
                        "enabled": true, "autoEnabled": false, "deviceRev": 1]]
    }

    private var afterStatus: (@Sendable () async -> Void)?
    func setAfterStatus(_ hook: (@Sendable () async -> Void)?) {
        lock.withLock { afterStatus = hook }
    }

    func perform(_ command: BoardCommand) async throws -> BoardReplyEnvelope {
        let reply = try BoardReplyEnvelope(lock.withLock { try buildReply(command.bytes) })
        if command.name == "status.get", let hook = lock.withLock({ afterStatus }) { await hook() }
        return reply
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

        guard BoardJSON.revision(obj["version"]) == 1 else { return errData(id: id, cmd: cmd, code: "invalid") }
        if let raw = rawOverrides[cmd] { return Data(raw.utf8) }
        if let (code, message) = commandError[cmd] { return errData(id: id, cmd: cmd, code: code, message: message) }
        if let data = replyData[cmd] { return okData(id: id, cmd: cmd, data: data) }

        switch cmd {
        case "setAdminKey":
            guard let key = BoardJSON.string(params["key"]) else { return errData(id: id, cmd: cmd, code: "invalid") }
            adminKeys.append(key)
            forceRejectAuth = false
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
            guard supportsPolicy else { return errData(id: id, cmd: cmd, code: "unsupported") }
            return okData(id: id, cmd: cmd, data: configFields)
        case "config.set":
            return setDistances(id: id, params: params)
        case "pair.add":
            guard supportsPolicy, params.isEmpty,
                  BoardJSON.string(statusFields["maintenance"]) == "normal" else {
                return errData(id: id, cmd: cmd, code: "busy", message: "交接不可用")
            }
            let remain = pairRemainingMs
            statusFields["maintenance"] = "pair"
            statusFields["pairRemainingMs"] = remain
            return okData(id: id, cmd: cmd, data: ["remainingMs": remain, "expiresAtMs": pairExpiresAtMs])
        case "pair.stop":
            guard supportsPolicy else { return errData(id: id, cmd: cmd, code: "unsupported") }
            pairRemainingMs = 0
            statusFields["pairRemainingMs"] = 0
            if BoardJSON.string(statusFields["maintenance"]) == "pair" {
                statusFields["maintenance"] = "normal"
            }
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "devices.list":
            let list = supportsPolicy ? devicesList : devicesList.map { row in
                row.filter { $0.key != "autoEnabled" && $0.key != "deviceRev" }
            }
            return okData(id: id, cmd: cmd, data: ["items": list, "hasMore": rosterIncomplete])
        case "devices.update":
            return updateDevice(id: id, params: params)
        case "devices.kick":
            return okData(id: id, cmd: cmd, data: [String: Any]())
        case "devices.forget":
            guard supportsPolicy, params.count == 3, let target = BoardJSON.string(params["id"]),
                  let index = devicesList.firstIndex(where: { BoardJSON.string($0["id"]) == target }),
                  let revision = BoardJSON.revision(params["expectedDeviceRev"]), revision > 0,
                  revision == BoardJSON.revision(devicesList[index]["deviceRev"]),
                  BoardJSON.revision(params["expectedCloudRev"]) == BoardJSON.revision(statusFields["cloudRev"]) else {
                return errData(id: id, cmd: cmd, code: "busy")
            }
            devicesList.remove(at: index)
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
            if BoardJSON.bool(statusFields["cloudProvisioned"]) != true || merged["vin"] != provisionedVin || merged["ssoId"] != provisionedAccount {
                disableAllPhones()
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
            disableAllPhones()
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
        case "install.ack":
            guard supportsPolicy, params.count == 2, BoardJSON.string(params["attemptId"]) == otaAttempt,
                  BoardJSON.revision(params["initGeneration"]) == BoardJSON.revision(statusFields["initGeneration"]) else {
                return errData(id: id, cmd: cmd, code: "invalid")
            }
            statusFields["installProof"] = nil
            return okData(id: id, cmd: cmd, data: [String: Any]())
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
        case "log.list":
            return okData(id: id, cmd: cmd, data: buildLogPage(params: params))
        case "factoryReset":
            switch factoryResetMode {
            case "partial":
                statusFields["storageState"] = "degraded"
                statusFields["initComplete"] = false
                statusFields["maintenance"] = "boot"
                return okData(id: id, cmd: cmd, data: ["ok": false, "bondsCleared": true, "storageOk": false])
            case "storageFailure":
                // Mirrors board_reset_begin failing after a storage write/verify failure:
                // storage becomes degraded and initialization is no longer complete.
                statusFields["storageState"] = "degraded"
                statusFields["initComplete"] = false
                statusFields["maintenance"] = "normal"
                return errData(id: id, cmd: cmd, code: "storage", message: "NVS erase failed")
            case "busy", "invalid", "unsupported":
                // Rejections that happen before board_reset_begin; board state is unchanged.
                return errData(id: id, cmd: cmd, code: factoryResetMode, message: "模拟重置开始前拒绝")
            case "dropBeforeBoard":
                throw BoardKeyError(code: .transport, message: "模拟恢复出厂请求未送达")
            case "dropReply":
                resetBusinessState()
                throw BoardKeyError(code: .transport, message: "模拟恢复出厂回执丢失")
            case "keepOldKey":
                // Reset already began (generation advanced, storage reset-pending/degraded)
                // but the board has not rebooted/erased the old RAM admin key yet.
                let nextGeneration = (BoardJSON.revision(statusFields["initGeneration"]) ?? 0) + 1
                statusFields["initGeneration"] = nextGeneration
                statusFields["storageState"] = "degraded"
                statusFields["initComplete"] = false
                statusFields["maintenance"] = "reset"
                return okData(id: id, cmd: cmd, data: ["reboot": true, "ok": true])
            default:
                resetBusinessState()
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
            case "firstInstall":
                resetBusinessState()
                statusFields["runningBuildId"] = otaTargetBuild
                statusFields["fwVersion"] = otaVersion
                statusFields["installProof"] = ["attemptId": otaAttempt, "targetBuildId": otaTargetBuild]
            case "failed":
                statusFields["bootId"] = UUID().uuidString
                statusFields["runningBuildId"] = String(repeating: "a", count: 64)
                statusFields["fwVersion"] = "2.0.3"
                statusFields["otaState"] = "VALID"
                statusFields["maintenance"] = "normal"
                statusFields["lastOta"] = ["attemptId": otaAttempt, "targetBuildId": otaTargetBuild,
                                           "result": "failed"]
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
