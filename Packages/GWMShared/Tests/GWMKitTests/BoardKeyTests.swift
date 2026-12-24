import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private actor MockBoardLink: BoardConnection {
    private(set) var opened = false
    private(set) var closed = false
    private(set) var adminKeys: [String] = []
    private(set) var requests: [Data] = []
    private(set) var commands: [String] = []
    private(set) var frames: [Data] = []
    private var responses: [String: String] = [:]
    private var frameReply = "auto"

    func setResponse(_ command: String, _ json: String) { responses[command] = json }
    func setFrameReply(_ json: String) { frameReply = json }
    func adminKeyList() -> [String] { adminKeys }
    func commandList() -> [String] { commands }
    func requestData() -> [Data] { requests }
    func frameList() -> [Data] { frames }
    private func paramValue(for command: String, _ key: String) -> Any? {
        for data in requests.reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["cmd"] as? String == command,
                  let params = object["params"] as? [String: Any] else { continue }
            return params[key]
        }
        return nil
    }
    func stringParam(_ command: String, _ key: String) -> String? { paramValue(for: command, key) as? String }
    func intParam(_ command: String, _ key: String) -> Int? { (paramValue(for: command, key) as? NSNumber)?.intValue }
    func boolParam(_ command: String, _ key: String) -> Bool? { paramValue(for: command, key) as? Bool }
    func wasClosed() -> Bool { closed }

    func open() async throws { opened = true }
    func close() async { closed = true }
    func setAdminKey(_ keyHex: String) async throws { adminKeys.append(keyHex) }

    func perform(_ requestJSON: Data) async throws -> Data {
        requests.append(requestJSON)
        if let object = try? JSONSerialization.jsonObject(with: requestJSON) as? [String: Any],
           let command = object["cmd"] as? String {
            commands.append(command)
            if let reply = responses[command] { return Data(reply.utf8) }
        }
        return Data(#"{"ok":true,"data":{}}"#.utf8)
    }

    func writeFrame(_ frame: Data) async throws -> Data {
        frames.append(frame)
        if frameReply == "auto" {
            // Ack with the board semantics: received == offset + len (gw_frame LE header).
            let offset = Int(frame[0]) | (Int(frame[1]) << 8) | (Int(frame[2]) << 16) | (Int(frame[3]) << 24)
            let len = Int(frame[4]) | (Int(frame[5]) << 8)
            return Data(#"{"id":0,"ok":true,"data":{"received":\#(offset + len)}}"#.utf8)
        }
        return Data(frameReply.utf8)
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [BoardOtaProgress] = []
    func record(_ progress: BoardOtaProgress) { lock.withLock { items.append(progress) } }
    var all: [BoardOtaProgress] { lock.withLock { items } }
}

final class BoardKeyTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func layout() -> StorageLayout { StorageLayout(root: root) }

    private func activeSession(vin: String? = "VIN12345678901234") -> SessionFile {
        SessionFile(
            identityEpoch: "epoch", sessionRevision: 1, ssoId: "sso", phone: "13800000000",
            accessToken: "access", accessTokenExpiresAt: 1_800_000_000,
            securityToken: "security", securityTokenExpiresAt: 1_850_000_000,
            ssoToken: "sso-token", deviceToken: "device-token", deviceId: "device-id",
            vin: vin, updatedAtMs: 1_700_000_000_000
        )
    }

    // MARK: Contract / crypto

    func testAuthenticationMACMatchesIndependentVector() {
        let key = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
        let nonce = "000102030405060708090a0b0c0d0e0f"
        XCTAssertEqual(
            BoardKeyAuth.authenticationMAC(adminKeyHex: key, nonceHex: nonce),
            "02ce051cceec5c64f96ba4406891195759aed145c515acdab5b300c42aa55003"
        )
        XCTAssertNil(BoardKeyAuth.authenticationMAC(adminKeyHex: "zz", nonceHex: nonce))
        let generated = BoardKeyAuth.generateAdminKeyHex()
        XCTAssertTrue(BoardKeyAuth.isHex(generated, count: 64))
        XCTAssertNotEqual(generated, BoardKeyAuth.generateAdminKeyHex())
    }

    func testConfigValidationRules() {
        XCTAssertNil(BoardConfig.recommended.validationError())
        var bad = BoardConfig.recommended
        bad.enterRssi = -75
        bad.exitRssi = -65
        XCTAssertEqual(bad.validationError(), "进入阈值必须高于离开阈值（滞回）。")
        bad = BoardConfig.recommended
        bad.enterRssi = 10
        XCTAssertNotNil(bad.validationError())
        bad = BoardConfig.recommended
        bad.hidMode = 9
        XCTAssertEqual(bad.validationError(), "HID 类型无效。")
        bad = BoardConfig.recommended
        bad.flowHardBytes = bad.flowSoftBytes
        XCTAssertEqual(bad.validationError(), "流量硬上限必须大于软上限。")
        bad = BoardConfig.recommended
        bad.flowHardBytes = 100 * 1024 * 1024 + 1
        XCTAssertEqual(bad.validationError(), "流量硬上限不能超过 100 MB。")
        bad = BoardConfig.recommended
        bad.coolDownS = 601
        XCTAssertNotNil(bad.validationError())
    }

    func testProvisionUsesShardedFieldProtocol() async throws {
        let mock = MockBoardLink()
        await mock.setResponse("cloud.commit", #"{"id":9,"ok":true,"cmd":"cloud.commit","data":{"provisioned":true}}"#)
        let service = BoardKeyService(link: mock)
        guard case .success(let provision) = BoardCloudProvision.make(session: activeSession(), controlCredential: "ENC'PWD") else {
            return XCTFail("expected success")
        }
        try await service.provision(provision)
        let commands = await mock.commandList()
        XCTAssertTrue(commands.contains("cloud.fieldBegin"))
        XCTAssertTrue(commands.contains("cloud.commit"))
        XCTAssertFalse(commands.contains("cloud.provision"), "单包 cloud.provision 不应再被使用")
        let frames = await mock.frameList()
        XCTAssertGreaterThan(frames.count, 0)
        let total = await mock.intParam("cloud.fieldBegin", "total")
        XCTAssertEqual(total, Int(provision.fields["securityExpMs"]!.utf8.count))
        // Expiry travels as a decimal string on the field path; the board parses it with strtoll.
        let stagedName = await mock.stringParam("cloud.fieldBegin", "name")
        XCTAssertEqual(stagedName, "securityExpMs")
    }

    func testProvisionShardAckMismatchThrows() async throws {
        let mock = MockBoardLink()
        await mock.setFrameReply(#"{"id":0,"ok":true,"data":{"received":0}}"#) // never advances
        let service = BoardKeyService(link: mock)
        guard case .success(let provision) = BoardCloudProvision.make(session: activeSession(), controlCredential: "ENC") else {
            return XCTFail("expected success")
        }
        do {
            try await service.provision(provision)
            XCTFail("expected shard mismatch error")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .transport)
        }
    }

    private func parseJSON(_ text: String) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8))
    }

    func testBoardEventParsing() {
        let proximity = BoardJSON.event(parseJSON(#"{"event":"proximity","type":"unlock","atMs":5,"result":"accepted"}"#))
        XCTAssertEqual(proximity?.kind, .proximity)
        XCTAssertEqual(proximity?.result, "accepted")
        // device 事件的 "id" 是设备哈希（不是请求 id），必须按 "event" 键分流。
        let device = BoardJSON.event(parseJSON(#"{"event":"device","type":"blocked","id":"4c820c340bab"}"#))
        XCTAssertEqual(device?.kind, .device)
        XCTAssertEqual(device?.id, "4c820c340bab")
        let quota = BoardJSON.event(parseJSON(#"{"event":"quota","tripped":true,"total":21750}"#))
        XCTAssertEqual(quota?.tripped, true)
        XCTAssertEqual(quota?.total, 21750)
        let trace = BoardJSON.event(parseJSON(
            #"{"event":"rssiTrace","state":"INSIDE","med":-40,"avg1s":-40,"med3s":-40,"samples":30,"enter":-65,"exit":-71,"sim":true}"#
        ))
        XCTAssertEqual(trace?.state, "INSIDE")
        XCTAssertEqual(trace?.sim, true)
        XCTAssertNil(BoardJSON.event(parseJSON(#"{"id":1,"ok":true,"data":{}}"#)))
    }

    func testResponsesWithoutOkFieldAreRejected() async throws {
        let mock = MockBoardLink()
        await mock.setResponse("status.get", #"{"id":1,"cmd":"status.get"}"#) // missing ok
        let service = BoardKeyService(link: mock)
        do {
            _ = try await service.status()
            XCTFail("expected transport error")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .transport)
        }
    }

    func testBareErrorCodeUsesChineseDefaultMessage() async throws {
        let mock = MockBoardLink()
        await mock.setResponse("status.get", #"{"id":1,"ok":false,"error":"authRequired","message":"authRequired"}"#)
        let service = BoardKeyService(link: mock)
        do {
            _ = try await service.status()
            XCTFail("expected authRequired")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .authRequired)
            XCTAssertEqual(error.message, BoardKeyError.defaultMessage(.authRequired))
        }
    }

    func testProvisioningUsesActiveSessionOnly() {
        let control = "ENC'PWD"
        let ok = BoardCloudProvision.make(session: activeSession(), controlCredential: control)
        guard case .success(let provision) = ok else { return XCTFail("expected success") }
        XCTAssertEqual(provision.fields["vin"], "VIN12345678901234")
        XCTAssertEqual(provision.fields["ssoToken"], "sso-token")
        XCTAssertEqual(provision.fields["secPwdEnc"], control)
        XCTAssertEqual(provision.fields["accessExpMs"], "1800000000000")
        XCTAssertEqual(provision.fields["securityExpMs"], "1850000000000")

        guard case .failure(let error) = BoardCloudProvision.make(session: nil, controlCredential: control) else {
            return XCTFail("expected failure")
        }
        XCTAssertEqual(error.code, .notProvisioned)
        XCTAssertEqual(error.message, "当前未登录，无法写入云端凭据。")

        var signedOut = activeSession()
        signedOut.status = .signedOut
        guard case .failure = BoardCloudProvision.make(session: signedOut, controlCredential: control) else {
            return XCTFail("signed-out session must not provision")
        }
        guard case .failure(let missing) = BoardCloudProvision.make(session: activeSession(), controlCredential: nil) else {
            return XCTFail("missing control credential must fail")
        }
        XCTAssertTrue(missing.message.contains("secPwdEnc"))
        var noSSO = activeSession()
        noSSO.ssoToken = nil
        guard case .failure(let missingSSO) = BoardCloudProvision.make(session: noSSO, controlCredential: control) else {
            return XCTFail("missing ssoToken must fail")
        }
        XCTAssertTrue(missingSSO.message.contains("ssoToken"))
    }

    func testOtaValidationChunkingAndFrames() {
        var imageData = Data(repeating: 0, count: 500)
        imageData[0] = 0xE9
        imageData[12] = 5
        imageData[13] = 0
        guard case .success(let image) = BoardFirmwareOta.validate(data: imageData, version: " 4.0.20 ") else {
            return XCTFail("valid synthetic image rejected")
        }
        XCTAssertEqual(image.version, "4.0.20")
        XCTAssertEqual(image.sha256Hex, BoardFirmwareOta.sha256Hex(imageData))
        let chunks = BoardFirmwareOta.chunks(for: image)
        XCTAssertEqual(chunks.map(\.offset), [0, 180, 360])
        XCTAssertEqual(chunks.map(\.payload.count), [180, 180, 140])
        XCTAssertEqual(chunks.reduce(Int(0)) { $0 + $1.payload.count }, 500)
        XCTAssertEqual(BoardFirmwareOta.crc32(Data("123456789".utf8)), 0xcbf4_3926)

        let frame = BoardFirmwareOta.frame(offset: 360, payload: Data([0xAA, 0xBB]))
        XCTAssertEqual(Array(frame.prefix(10)), [0x68, 0x01, 0x00, 0x00, 0x02, 0x00, 0x98, 0x2C, 0x82, 0x49]) /* crc32([AA,BB]) = 0x49822C98 (zlib-verified) */
        XCTAssertEqual(Array(frame.suffix(2)), [0xAA, 0xBB])

        var wrongMagic = imageData
        wrongMagic[0] = 0xEA
        guard case .failure(let badMagic) = BoardFirmwareOta.validate(data: wrongMagic, version: "1") else {
            return XCTFail("wrong magic accepted")
        }
        XCTAssertEqual(badMagic.code, .otaBadImage)
        var wrongChip = imageData
        wrongChip[12] = 9
        guard case .failure = BoardFirmwareOta.validate(data: wrongChip, version: "1") else {
            return XCTFail("wrong chip accepted")
        }
        guard case .failure = BoardFirmwareOta.validate(data: imageData, version: " ") else {
            return XCTFail("blank version accepted")
        }
        guard case .failure(let tooLarge) = BoardFirmwareOta.validate(
            data: Data(repeating: 0, count: BoardFirmwareImage.maxImageBytes + 1), version: "1"
        ) else {
            return XCTFail("oversized image accepted")
        }
        XCTAssertEqual(tooLarge.code, .otaBadImage)
        let progress = BoardOtaProgress(phase: .uploading, sentBytes: 90, totalBytes: 180)
        XCTAssertEqual(progress.fraction, 0.5, accuracy: 0.001)
        XCTAssertEqual(progress.statusText, "正在上传 50%")
        XCTAssertTrue(progress.isActive)
        XCTAssertEqual(BoardOtaProgress(phase: .done("1.0")).statusText, "已更新到 1.0")
    }

    func testFlowSummaryFormatting() {
        let flow = BoardFlowStatus(
            todayBytes: 1024 * 1024, windowBytes: 4 * 1024 * 1024,
            softBytes: 60 * 1024 * 1024, hardBytes: 80 * 1024 * 1024, tripped: false
        )
        XCTAssertEqual(flow.summary, "今日 1.0 MB · 近 30 天 4.0 MB / 硬上限 80.0 MB")
        XCTAssertEqual(flow.fractionUsed, 0.05, accuracy: 0.0001)
    }

    func testBoardJSONParsers() {
        let statusJSON = #"""
        {"fwVersion":"4.0.20","uptimeMs":1234,"hidMode":1,"slotDeviceId":"ab12","blockedDevices":["x","y"],
         "cloudProvisioned":true,"tokens":{"accessDays":6,"securityDays":29},
         "flow":{"today":100,"windowTotal":2000,"soft":62914560,"hard":83886080,"tripped":false},
         "lastEvent":{"type":"unlock","atMs":1,"result":"accepted"},"lastCommand":{"cmd":"lock","result":"busy"}}
        """#
        let status = BoardJSON.status(try? JSONSerialization.jsonObject(with: Data(statusJSON.utf8)))
        XCTAssertEqual(status?.firmwareVersion, "4.0.20")
        XCTAssertEqual(status?.hidMode, 1)
        XCTAssertEqual(status?.hidTitle, "手柄")
        XCTAssertEqual(status?.slotDeviceId, "ab12")
        XCTAssertEqual(status?.blockedCount, 2)
        XCTAssertEqual(status?.accessTokenDays, 6)
        XCTAssertEqual(status?.securityTokenDays, 29)
        XCTAssertEqual(status?.flow?.todayBytes, 100)
        XCTAssertEqual(status?.lastEvent, "unlock · accepted")
        XCTAssertEqual(status?.lastCommand, "lock · busy")
        XCTAssertEqual(status?.tokenSummary, "access 6 天 · security 29 天")

        let configJSON = #"{"enterRssi":-64,"exitRssi":-72,"enterHoldS":2,"exitHoldS":4,"coolDownS":15,"unlockWindowMax":4,"hidMode":2,"flowSoft":1048576,"flowHard":2097152}"#
        XCTAssertEqual(BoardJSON.config(try? JSONSerialization.jsonObject(with: Data(configJSON.utf8)))?.hidTitle, "鼠标")

        let devicesJSON = #"{"items":[{"id":"ab12","label":"我的手机","connected":true,"blocked":false,"enabled":true,"allowUnlock":true,"allowLock":false,"lastSeenMs":99}]}"#
        let devices = BoardJSON.devices(try? JSONSerialization.jsonObject(with: Data(devicesJSON.utf8)))
        XCTAssertEqual(devices?.count, 1)
        XCTAssertEqual(devices?.first?.stateText, "当前占用连接槽")
        XCTAssertEqual(devices?.first?.allowLock, false)

        let logsJSON = #"{"items":[{"seq":7,"atMs":1700000000000,"kind":"cloud","result":"accepted","bytes":2048,"flowToday":4096,"detail":"unlock"}],"nextSeq":8}"#
        let page = BoardJSON.logs(try? JSONSerialization.jsonObject(with: Data(logsJSON.utf8)))
        XCTAssertEqual(page?.items.first?.seq, 7)
        XCTAssertEqual(page?.nextSeq, 8)
        XCTAssertTrue(page?.items.first?.exportLine.contains("cloud | accepted | 2048B | unlock") == true)
    }

    // MARK: Store / service

    func testBoardKeyStoreRoundTripAndRemove() throws {
        let store = BoardKeyStore(layout: layout())
        XCTAssertNil(try store.load())
        let record = BoardKeyRecord(
            adminKeyHex: BoardKeyAuth.generateAdminKeyHex(), peripheralId: "peripheral-1", updatedAtMs: 42
        )
        try store.save(record)
        XCTAssertEqual(try store.load(), record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout().url(BoardKeyStore.fileName).path))
        try store.remove()
        XCTAssertNil(try store.load())
    }

    func testServiceAuthenticationHelloAuthAndErrorMapping() async throws {
        let link = MockBoardLink()
        await link.setResponse("hello", #"{"ok":true,"data":{"nonce":"000102030405060708090a0b0c0d0e0f"}}"#)
        await link.setResponse("auth", #"{"ok":true}"#)
        let service = BoardKeyService(link: link)
        let key = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
        try await service.authenticate(adminKeyHex: key)
        let commands = await link.commandList()
        XCTAssertEqual(commands, ["hello", "auth"])
        let mac = await link.stringParam("auth", "mac")
        XCTAssertEqual(mac, "02ce051cceec5c64f96ba4406891195759aed145c515acdab5b300c42aa55003")

        await link.setResponse("status.get", #"{"ok":false,"error":"quotaExceeded","message":"monthly cap reached"}"#)
        do {
            _ = try await service.status()
            XCTFail("expected quotaExceeded")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .quotaExceeded)
            XCTAssertEqual(error.message, "monthly cap reached")
        }
        await link.setResponse("status.get", #"{"ok":false,"error":"mystery"}"#)
        do {
            _ = try await service.status()
            XCTFail("expected transport mapping for unknown code")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .transport)
        }
    }

    func testServiceCommandsMapToContractParameters() async throws {
        let link = MockBoardLink()
        await link.setResponse("status.get", #"{"ok":true,"data":{"fwVersion":"4.0.20","uptimeMs":5,"hidMode":1,"cloudProvisioned":false}}"#)
        await link.setResponse("config.set", #"{"ok":true,"data":{"enterRssi":-64,"exitRssi":-70,"enterHoldS":3,"exitHoldS":5,"coolDownS":30,"unlockWindowMax":4,"hidMode":1,"flowSoft":1048576,"flowHard":2097152}}"#)
        await link.setResponse("pair.open", #"{"ok":true,"data":{"expiresAtMs":777777}}"#)
        await link.setResponse("devices.list", #"{"ok":true,"data":[{"id":"ab12","label":"手机","connected":false,"blocked":true,"enabled":true,"allowUnlock":true,"allowLock":true}]}"#)
        await link.setResponse("cloud.renewNow", #"{"ok":true,"data":{"accessTokenExpiresAtMs":123,"securityTokenExpiresAtMs":456}}"#)
        await link.setResponse("log.list", #"{"ok":true,"data":{"items":[],"nextSeq":3}}"#)
        await link.setResponse("devices.update", #"{"ok":true,"data":{"id":"ab12","label":"手机","connected":false,"blocked":true,"enabled":true,"allowUnlock":false,"allowLock":true}}"#)
        let service = BoardKeyService(link: link, now: { 1_000 })
        try await service.bindAdminKey(String(repeating: "a", count: 64))
        let adminKeys = await link.adminKeyList()
        XCTAssertEqual(adminKeys, [String(repeating: "a", count: 64)])

        let status = try await service.status()
        XCTAssertEqual(status.firmwareVersion, "4.0.20")
        let pairExpiry = try await service.pairOpen(seconds: 999)
        XCTAssertEqual(pairExpiry, 777777)
        var config = BoardConfig.recommended
        config.enterRssi = -64
        config.exitRssi = -70
        _ = try await service.setConfig(config)
        let sentHid = await link.intParam("config.set", "hidMode")
        let sentHold = await link.intParam("config.set", "enterHoldS")
        XCTAssertEqual(sentHid, BoardConfig.recommended.hidMode)
        XCTAssertEqual(sentHold, 3)
        let sentPairSec = await link.intParam("pair.open", "sec")
        XCTAssertEqual(sentPairSec, 300) /* pairOpen(seconds: 999) clamps to the contract max 300 */
        let devices = try await service.devices()
        XCTAssertEqual(devices.first?.stateText, "刚被拒绝，短时拉黑中")
        _ = try await service.updateDevice(BoardDevicePatch(id: "ab12", allowUnlock: false))
        let allowUnlock = await link.boolParam("devices.update", "allowUnlock")
        XCTAssertEqual(allowUnlock, false)
        try await service.kick(id: "ab12")
        try await service.forget(id: "ab12")
        try await service.acknowledgeQuota()
        let expiry = try await service.renewNow()
        XCTAssertEqual(expiry.accessExpiresAtMs, 123)
        XCTAssertEqual(expiry.securityExpiresAtMs, 456)
        let page = try await service.logs(sinceSeq: 0, limit: 999)
        XCTAssertEqual(page.nextSeq, 3)
        let sentLimit = await link.intParam("log.list", "limit")
        XCTAssertEqual(sentLimit, 50)

        var invalid = BoardConfig.recommended
        invalid.enterRssi = -80
        invalid.exitRssi = -60
        do {
            _ = try await service.setConfig(invalid)
            XCTFail("invalid config must not be sent")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .invalid)
        }
        let commands = await link.commandList()
        XCTAssertFalse(commands.filter { $0 == "config.set" }.count > 1)
    }

    func testUploadFirmwareStreamsChunksAndVerifies() async throws {
        let link = MockBoardLink()
        await link.setResponse("ota.begin", #"{"ok":true,"data":{"maxChunk":180}}"#)
        await link.setResponse("ota.end", #"{"ok":true,"data":{"reboot":true}}"#)
        let service = BoardKeyService(link: link)
        var data = Data(repeating: 0, count: 500)
        data[0] = 0xE9
        data[12] = 5
        guard case .success(let image) = BoardFirmwareOta.validate(data: data, version: "4.0.21") else {
            return XCTFail("synthetic image invalid")
        }
        let recorder = ProgressRecorder()
        try await service.uploadFirmware(image: image) { recorder.record($0) }
        let frames = await link.frameList()
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(frames[0].count, 10 + 180)
        XCTAssertEqual(Array(frames[0].prefix(6)), [0x00, 0x00, 0x00, 0x00, 0xB4, 0x00])
        XCTAssertEqual(frames[2].count, 10 + 140)
        XCTAssertEqual(Array(frames[2].prefix(4)), [0x68, 0x01, 0x00, 0x00])
        let commands = await link.commandList()
        XCTAssertEqual(commands, ["ota.begin", "ota.end"])
        XCTAssertEqual(recorder.all.last?.phase, BoardOtaProgress.Phase.done("4.0.21"))
        XCTAssertEqual(recorder.all.map(\.sentBytes).max(), 500)

        await link.setResponse("ota.begin", #"{"ok":false,"error":"otaInProgress"}"#)
        do {
            try await service.uploadFirmware(image: image) { _ in }
            XCTFail("expected otaInProgress")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .otaInProgress)
        }
        await link.setResponse("ota.begin", #"{"ok":true,"data":{"maxChunk":180}}"#)
        await link.setFrameReply(#"{"ok":false,"error":"otaBadImage"}"#)
        let before = await link.frameList().count
        do {
            try await service.uploadFirmware(image: image) { _ in }
            XCTFail("expected otaBadImage during chunk write")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .otaBadImage)
        }
        let after = await link.frameList().count
        XCTAssertEqual(after, before + 1)
        let abort = await link.commandList().last
        XCTAssertEqual(abort, "ota.abort")
    }

    // MARK: Batch 4 (RSSI curve / log helpers / boot summary / modem status)

    func testRssiSampleFromEvent() {
        let trace = BoardJSON.event(parseJSON(
            #"{"event":"rssiTrace","state":"INSIDE","med":-63,"enter":-60,"exit":-72,"sim":true}"#
        ))
        let sample = trace.flatMap { BoardRssiSample(event: $0, atMs: 1_700_000_000_000) }
        XCTAssertEqual(sample?.med, -63)
        XCTAssertEqual(sample?.state, "INSIDE")
        XCTAssertEqual(sample?.enter, -60)
        XCTAssertEqual(sample?.exit, -72)
        XCTAssertEqual(sample?.simulated, true)
        let prox = BoardJSON.event(parseJSON(#"{"event":"proximity","type":"unlock","result":"accepted"}"#))
        XCTAssertNil(prox.flatMap { BoardRssiSample(event: $0, atMs: 0) })
        let noMedian = BoardJSON.event(parseJSON(#"{"event":"rssiTrace","state":"IDLE"}"#))
        XCTAssertNil(noMedian.flatMap { BoardRssiSample(event: $0, atMs: 0) })
    }

    func testLogCategoryAndLatestHelpers() {
        let items = [
            BoardLogItem(seq: 1, atMs: 100, kind: "cloud", result: "unlockSent"),
            BoardLogItem(seq: 2, atMs: 200, kind: "mgmt", result: "kick"),
            BoardLogItem(seq: 3, atMs: 300, kind: "prox", result: "enter"),
            BoardLogItem(seq: 4, atMs: 400, kind: "weird", result: "x"),
        ]
        XCTAssertEqual(items[0].displayCategory, .cloud)
        XCTAssertEqual(items[1].displayCategory, .management)
        XCTAssertEqual(items[2].displayCategory, .proximity)
        XCTAssertEqual(items[3].displayCategory, .other)
        XCTAssertEqual(items.latestLog(where: { $0.kind == "cloud" })?.seq, 1)
        XCTAssertEqual(items.latestLog(where: { $0.kind == "weird" })?.seq, 4)
        XCTAssertNil(items.latestLog(where: { $0.kind == "missing" }))
    }

    func testBootSummaryEstimatesFromUptime() {
        var status = BoardStatus(
            firmwareVersion: "4.0.20", uptimeMs: 0, hidMode: 1, slotDeviceId: nil,
            blockedCount: 0, cloudProvisioned: true, accessTokenDays: 6, securityTokenDays: 29,
            flow: nil, lastEvent: nil, lastCommand: nil
        )
        XCTAssertNil(status.bootSummary(nowMs: 1_700_000_000_000))
        status.uptimeMs = 3_600_000 * 2 + 60_000
        let summary = status.bootSummary(nowMs: 1_700_000_000_000)
        XCTAssertTrue(summary?.contains("2 小时") == true)
    }

    func testModemStatusReadsResultField() async throws {
        let link = MockBoardLink()
        await link.setResponse("modem.status", #"{"ok":true,"data":{"result":"AT+CGMM => ML307C\n+CPIN: READY"}}"#)
        let service = BoardKeyService(link: link)
        let out = try await service.modemStatus()
        XCTAssertTrue(out.contains("ML307C"))
        XCTAssertTrue(out.contains("+CPIN: READY"))
    }
}
