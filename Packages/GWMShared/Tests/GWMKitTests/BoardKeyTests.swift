import Foundation
import GWMCore
import XCTest
@testable import GWMKit

func syntheticSession(vin: String? = "VIN12345678901234") -> SessionFile {
    SessionFile(
        identityEpoch: "epoch-1", sessionRevision: 1, status: .active, ssoId: "sso-user-1",
        phone: "13800000000", accessToken: "access-token", accessTokenExpiresAt: 1_800_000_000,
        securityToken: "security-token", securityTokenExpiresAt: 1_850_000_000,
        ssoToken: "sso-token", deviceToken: "device-token", deviceId: "device-id",
        vin: vin, updatedAtMs: 1_700_000_000_000
    )
}

final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [BoardOtaProgress] = []
    func record(_ progress: BoardOtaProgress) { lock.lock(); items.append(progress); lock.unlock() }
    var all: [BoardOtaProgress] { lock.lock(); defer { lock.unlock() }; return items }
}

final class BoardKeyTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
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

    func testAllNineDistancePairsAndWireValues() throws {
        let distances: [BoardDistance] = [.near, .standard, .far]
        XCTAssertEqual(BoardDistance.allCases, distances)
        XCTAssertEqual(distances.map(\.rawValue), ["near", "standard", "far"])
        XCTAssertEqual(distances.map(\.title), ["近", "标准", "远"])
        XCTAssertEqual(distances.reversed().sorted(), distances)
        XCTAssertEqual(BoardConfig(), BoardConfig(unlockDistance: .standard, lockDistance: .standard))
        let allowed = [[true, true, true], [false, true, true], [false, false, true]]
        for (i, unlock) in distances.enumerated() {
            for (j, lock) in distances.enumerated() {
                let config = BoardConfig(unlockDistance: unlock, lockDistance: lock)
                XCTAssertEqual(config.isValid, allowed[i][j])
                let reply: [String: Any] = [
                    "unlockDistance": unlock.rawValue, "lockDistance": lock.rawValue, "configRev": 3,
                ]
                XCTAssertEqual(BoardJSON.config(reply), allowed[i][j] ? config : nil)
            }
        }
        let bytes = try JSONEncoder().encode(distances)
        XCTAssertEqual(try JSONDecoder().decode([BoardDistance].self, from: bytes), distances)
    }

    func testDistanceRepliesRejectIncompleteLegacyMixedAndMalformedFields() throws {
        let valid: [String: Any] = ["unlockDistance": "near", "lockDistance": "far", "configRev": 3]
        XCTAssertNil(BoardJSON.config(["enterRssi": -65, "exitRssi": -71]))
        for key in valid.keys {
            var reply = valid
            reply[key] = nil
            XCTAssertNil(BoardJSON.config(reply))
        }
        for (key, value) in [
            ("enterRssi", -65), ("expectedRev", 2), ("unlockDistance", "Near"),
            ("lockDistance", 1), ("lockDistance", NSNull()), ("configRev", -1),
            ("configRev", true), ("configRev", "3"), ("configRev", 1.5),
        ] as [(String, Any)] {
            var reply = valid
            reply[key] = value
            XCTAssertNil(BoardJSON.config(reply), "\(key): \(value)")
        }

        let status = try XCTUnwrap(BoardJSON.status(parseJSON(#"""
        {"caps":3,"configRev":"3","effectiveRev":false,"cloudRev":-1,"currentDevice":null,
         "unlockDistance":"far","lockDistance":"near","effectiveLockDistance":"standard"}
        """#)))
        XCTAssertNil(status.savedConfig)
        XCTAssertNil(status.effectiveConfig)
        XCTAssertNil(status.currentDevice)
        XCTAssertNil(status.configRev)
        XCTAssertNil(status.effectiveRev)
        XCTAssertNil(status.cloudRev)
    }

    func testDevicePermissionsRequireCompleteStrictSingleSwitchObject() throws {
        let valid: [String: Any] = [
            "id": "p1", "label": "手机", "connected": true, "blocked": false,
            "enabled": true, "autoEnabled": true, "deviceRev": 1,
        ]
        XCTAssertEqual(BoardJSON.device(valid)?.permissionsKnown, true)
        XCTAssertFalse(BoardBoundDevice(id: "p1", label: "手机").permissionsKnown)
        XCTAssertNil(BoardJSON.device(["label": "手机"]))
        XCTAssertNil(BoardJSON.device(["id": " "]))
        for key in valid.keys where key != "id" {
            var sparse = valid
            sparse[key] = nil
            XCTAssertEqual(BoardJSON.device(sparse)?.permissionsKnown, false, "缺少 \(key)")
        }
        let old = try XCTUnwrap(BoardJSON.device(parseJSON(#"""
        {"id":"p1","label":"手机","connected":true,"blocked":false,"enabled":true,"allowUnlock":true,"allowLock":true}
        """#)))
        XCTAssertFalse(old.permissionsKnown)
        XCTAssertFalse(old.autoEnabled)
        for (key, value) in [
            ("autoEnabled", 1), ("autoEnabled", "true"), ("autoEnabled", NSNull()),
            ("enabled", 0), ("blocked", "false"), ("connected", 1), ("label", 2),
            ("deviceRev", 0), ("deviceRev", -1), ("deviceRev", true), ("deviceRev", "1"),
            ("deviceRev", 1.5), ("allowUnlock", false), ("allowLock", true), ("calibrated", false),
        ] as [(String, Any)] {
            var malformed = valid
            malformed[key] = value
            let device = try XCTUnwrap(BoardJSON.device(malformed))
            XCTAssertFalse(device.permissionsKnown, "\(key): \(value)")
            XCTAssertTrue(device.permissionSummary.contains("权限未知"))
        }
        let mismatch: [String: Any] = ["caps": 3, "slotDeviceId": "other", "currentDevice": valid]
        let unknown: [String: Any] = ["caps": 99, "slotDeviceId": "p1", "currentDevice": valid,
                                      "unlockDistance": "near", "lockDistance": "near"]
        XCTAssertNil(BoardJSON.status(unknown)?.currentDevice)
        XCTAssertNil(BoardJSON.status(unknown)?.savedConfig)
        XCTAssertNil(BoardJSON.status(mismatch)?.currentDevice)
    }

    func testProvisionUsesShardedFieldProtocol() async throws {
        let link = SimulatedBoardLink()
        link.setStatus("cloudRev", 7)
        let service = BoardKeyService(link: link)
        guard case .success(let provision) = BoardCloudProvision.make(session: syntheticSession(), controlCredential: "ENC'PWD") else {
            return XCTFail("expected success")
        }
        let target = BoardCloudTargetIdentity(vin: "VIN12345678901234", accountId: "sso-user-1", identityEpoch: "epoch-1")
        let batchId = UUID().uuidString
        let savedBox = MetadataHistoryBox()
        let hooks = BoardCloudHooks(
            sessionGuard: { true },
            reconnect: {},
            currentTarget: { target },
            saveMetadata: { meta in savedBox.append(meta) }
        )
        let outcome = try await service.provisionVerified(
            provision: provision, target: target, batchId: batchId,
            expectedBoardId: "BOARD-SIM-0001", expectedBaseRev: 7, hooks: hooks
        )
        XCTAssertEqual(outcome, .committed(cloudRev: 8, controlReady: true))
        XCTAssertNil(savedBox.items.last ?? nil, "对账确认完成后本地待核对元数据应清除")
        let commitSentSaved = savedBox.items.compactMap { $0 }.last(where: { $0.commitSent })
        XCTAssertNotNil(commitSentSaved, "commitSent=true 必须先于 cloud.commit 落盘")

        let commands = link.commandList()
        XCTAssertEqual(commands.first, "status.get")
        XCTAssertTrue(commands.contains("cloud.begin"))
        XCTAssertTrue(commands.contains("cloud.fieldBegin"))
        XCTAssertTrue(commands.contains("cloud.commit"))
        XCTAssertFalse(commands.contains("cloud.provision"), "单包 cloud.provision 不应再被使用")
        let commitIndex = try XCTUnwrap(commands.firstIndex(of: "cloud.commit"))
        let afterCommitCommands = Array(commands.suffix(from: commands.index(after: commitIndex)))
        XCTAssertTrue(afterCommitCommands.allSatisfy { $0 == "status.get" }, "commit 后只允许 status.get 对账，不重写: \(afterCommitCommands)")

        let commitCount = link.commandCount("cloud.commit")
        let beginBatch = link.stringParam("cloud.begin", "batchId")
        let beginRev = link.intParam("cloud.begin", "baseRev")
        let fieldBeginHasBatch = link.hasParam("cloud.fieldBegin", "batchId")
        XCTAssertEqual(commitCount, 1)
        XCTAssertEqual(beginBatch, batchId)
        XCTAssertEqual(beginRev, 7)
        XCTAssertTrue(fieldBeginHasBatch)
        let stagedTotal = link.intParam("cloud.fieldBegin", "total")
        XCTAssertGreaterThan(stagedTotal ?? 0, 0)
        let securityTotal = await link.intParamForFieldBegin("securityExpMs")
        XCTAssertEqual(securityTotal, Int(provision.fields["securityExpMs"]!.utf8.count))
        // Every fieldBegin and commit carries the same batchId.
        let rawBatchIds = await link.allParamValues(command: "cloud.fieldBegin", key: "batchId")
        let batchIds = rawBatchIds.compactMap { $0 as? String }
        XCTAssertFalse(batchIds.isEmpty)
        XCTAssertTrue(batchIds.allSatisfy { $0 == batchId })
        let frameCount = link.cloudFrameCountSnapshot()
        XCTAssertGreaterThan(frameCount, 0)
    }

    func testProvisionShardAckMismatchThrows() async throws {
        // 1. Strict frame envelope validation throws on bad cmd / missing strict ok / bad id.
        XCTAssertThrowsError(
            try BoardReplyEnvelope(Data(#"{"id":0,"ok":true,"cmd":"ota.chunk","data":{"received":12}}"#.utf8)).frameData(expectedCmd: "cloud.field")
        )
        XCTAssertThrowsError(
            try BoardReplyEnvelope(Data(#"{"id":0,"ok":1,"cmd":"cloud.field","data":{"received":12}}"#.utf8)).frameData(expectedCmd: "cloud.field")
        )
        XCTAssertThrowsError(
            try BoardReplyEnvelope(Data(#"{"id":9,"ok":true,"cmd":"cloud.field","data":{"received":12}}"#.utf8)).frameData(expectedCmd: "cloud.field")
        )

        // 2. Cloud shard received mismatch: staging aborts via cloud.abort, never commits, reports old config retained.
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: "VIN12345678901234", account: "sso-user-1", provisioned: true)
        link.setFrameAckMode(.wrongReceived)
        let service = BoardKeyService(link: link)
        guard case .success(let provision) = BoardCloudProvision.make(session: syntheticSession(), controlCredential: "ENC") else {
            return XCTFail("expected success")
        }
        let target = BoardCloudTargetIdentity(vin: "VIN12345678901234", accountId: "sso-user-1", identityEpoch: "epoch-1")
        let outcome = try await service.provisionVerified(
            provision: provision, target: target, batchId: UUID().uuidString,
            expectedBoardId: "BOARD-SIM-0001", expectedBaseRev: nil, hooks: BoardCloudHooks(
                sessionGuard: { true }, reconnect: {}, currentTarget: { target },
                saveMetadata: { _ in }
            )
        )
        if case .oldConfigRetained = outcome {
            // Expected: aborted before commit and original config retained.
        } else {
            XCTFail("分片确认不匹配且未提交时，应确认原配置保留，实际: \(outcome)")
        }
        let commands = link.commandList()
        XCTAssertTrue(commands.contains("cloud.abort"))
        XCTAssertFalse(commands.contains("cloud.commit"), "分片确认失败绝不能发送 cloud.commit")

        // 3. OTA chunk mismatch / cross-attempt ack throws directly and aborts pre-switch.
        let otaLink = SimulatedBoardLink()
        otaLink.setFrameAckMode(.wrongAttempt)
        let otaService = BoardKeyService(link: otaLink)
        let image = try BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin()).get()
        do {
            _ = try await otaService.uploadFirmware(image: image) { _ in }
            XCTFail("跨 attempt 的 OTA 分片确认必须抛错")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .otaBadImage)
        }
        let otaCommands = otaLink.commandList()
        XCTAssertTrue(otaCommands.contains("ota.abort"))
        XCTAssertFalse(otaCommands.contains("ota.end"), "分片确认失败时不得进入 ota.end 切换")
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
        // Strict boolean: numeric 1 must not be treated as tripped=true.
        let numericBool = BoardJSON.event(parseJSON(#"{"event":"quota","tripped":1,"total":10}"#))
        XCTAssertNil(numericBool?.tripped)
    }

    func testResponsesWithoutOkFieldAreRejected() async throws {
        let badReplies = [
            #"{"id":1,"cmd":"status.get"}"#, // missing ok
            #"{"id":1,"ok":1,"cmd":"status.get","data":{}}"#, // non-bool ok
            #"{"id":1,"ok":"true","cmd":"status.get","data":{}}"#, // string ok
            #"{"ok":true,"cmd":"status.get","data":{}}"#, // missing id
            #"{"id":99999999,"ok":true,"cmd":"status.get","data":{}}"#, // wrong id
            #"{"id":1,"ok":true,"data":{}}"#, // missing cmd
            #"{"id":1,"ok":true,"cmd":"config.get","data":{}}"#, // wrong cmd
            #"not-json"#, // non-JSON
        ]
        for reply in badReplies {
            let link = SimulatedBoardLink()
            link.setRawOverride("status.get", reply)
            let service = BoardKeyService(link: link)
            do {
                _ = try await service.status()
                XCTFail("应拒绝非法回包: \(reply)")
            } catch let error as BoardKeyError {
                XCTAssertEqual(error.code, .transport)
                XCTAssertFalse(error.isBoardErrorReply, "协议/信封错误不是板端业务拒绝")
            }
        }
    }

    func testBareErrorCodeUsesChineseDefaultMessage() async throws {
        // Board error replies are matched by strict id + cmd: use a dynamic override echoing the actual id/cmd.
        let link = SimulatedBoardLink()
        link.setCommandError("status.get", code: "authRequired", message: "authRequired")
        let service = BoardKeyService(link: link)
        do {
            _ = try await service.status()
            XCTFail("expected authRequired")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .authRequired)
            XCTAssertEqual(error.message, BoardKeyError.defaultMessage(.authRequired))
            XCTAssertTrue(error.isBoardErrorReply, "板端显式 ok:false 回包标记 isBoardErrorReply")
        }
        // Error envelope with mismatched cmd must NOT be accepted as board rejection.
        link.setRawOverride("status.get", #"{"id":0,"ok":false,"cmd":"","error":"authRequired","message":"authRequired"}"#)
        do {
            _ = try await service.status()
            XCTFail("cmd 不匹配的 ok:false 不应作为板端明确拒绝")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .transport)
            XCTAssertFalse(error.isBoardErrorReply)
        }
    }

    func testProvisioningUsesActiveSessionOnly() {
        let control = "ENC'PWD"
        let ok = BoardCloudProvision.make(session: syntheticSession(), controlCredential: control)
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

        var signedOut = syntheticSession()
        signedOut.status = .signedOut
        guard case .failure = BoardCloudProvision.make(session: signedOut, controlCredential: control) else {
            return XCTFail("signed-out session must not provision")
        }
        guard case .failure(let missing) = BoardCloudProvision.make(session: syntheticSession(), controlCredential: nil) else {
            return XCTFail("missing control credential must fail")
        }
        XCTAssertTrue(missing.message.contains("secPwdEnc"))
        var noSSO = syntheticSession()
        noSSO.ssoToken = nil
        guard case .failure(let missingSSO) = BoardCloudProvision.make(session: noSSO, controlCredential: control) else {
            return XCTFail("missing ssoToken must fail")
        }
        XCTAssertTrue(missingSSO.message.contains("ssoToken"))
        // Missing deviceId also blocks provisioning (deviceId is a required board field).
        var emptyDevice = syntheticSession()
        emptyDevice.deviceId = ""
        XCTAssertTrue(BoardCloudProvision.make(session: emptyDevice, controlCredential: control).isFailure)
    }

    func testOtaValidationChunkingAndFrames() throws {
        let imageData = makeSyntheticFirmwareBin(size: 500, version: " 4.0.20 ", buildByte: 0x7B)
        guard case .success(let image) = BoardFirmwareOta.validate(data: imageData) else {
            return XCTFail("valid synthetic image rejected")
        }
        XCTAssertEqual(image.version, "4.0.20")
        XCTAssertEqual(image.project, "gwmkey_c3")
        XCTAssertEqual(image.buildId, String(repeating: "7b", count: 32))
        XCTAssertEqual(image.buildId.count, 64)
        XCTAssertEqual(image.sha256Hex, BoardFirmwareOta.sha256Hex(imageData))
        XCTAssertNotEqual(image.buildId, image.sha256Hex, "ELF 构建标识与整包传输 SHA-256 必须分开")

        let chunks = BoardFirmwareOta.chunks(for: image)
        XCTAssertEqual(chunks.map(\.offset), [0, 180, 360])
        XCTAssertEqual(chunks.map(\.payload.count), [180, 180, 140])
        XCTAssertEqual(chunks.reduce(Int(0)) { $0 + $1.payload.count }, 500)
        XCTAssertEqual(BoardFirmwareOta.crc32(Data("123456789".utf8)), 0xcbf4_3926)

        let frame = BoardFirmwareOta.frame(offset: 360, payload: Data([0xAA, 0xBB]))
        XCTAssertEqual(Array(frame.prefix(10)), [0x68, 0x01, 0x00, 0x00, 0x02, 0x00, 0x98, 0x2C, 0x82, 0x49])
        XCTAssertEqual(Array(frame.suffix(2)), [0xAA, 0xBB])

        // Length safety before reading offsets 32/48/80/176.
        XCTAssertNil(BoardFirmwareOta.leUInt32(Data([0x01, 0x02, 0x03]), offset: 0))
        XCTAssertNil(BoardFirmwareOta.slice(Data([0x01, 0x02]), offset: 1, count: 2))
        for shortLen in [0, 1, 13, 31, 32, 35, 100, 175, 207] {
            var short = makeSyntheticFirmwareBin(size: 208)
            short = short.subdata(in: 0 ..< shortLen)
            if shortLen > 0 { short[0] = 0xE9 }
            if shortLen > 12 { short[12] = 5 }
            if shortLen > 13 { short[13] = 0 }
            guard case .failure(let error) = BoardFirmwareOta.validate(data: short) else {
                return XCTFail("长度 \(shortLen) 的不完整描述符不应通过")
            }
            XCTAssertEqual(error.code, .otaBadImage)
        }

        var wrongMagic = imageData
        wrongMagic[0] = 0xEA
        guard case .failure(let badMagic) = BoardFirmwareOta.validate(data: wrongMagic) else {
            return XCTFail("wrong magic accepted")
        }
        XCTAssertEqual(badMagic.code, .otaBadImage)

        var wrongDesc = imageData
        wrongDesc[32] = 0x33
        guard case .failure = BoardFirmwareOta.validate(data: wrongDesc) else {
            return XCTFail("wrong app_desc magic accepted")
        }

        var wrongChip = imageData
        wrongChip[12] = 9
        guard case .failure = BoardFirmwareOta.validate(data: wrongChip) else {
            return XCTFail("wrong chip accepted")
        }
        var blankVersion = imageData
        for i in 0 ..< 32 { blankVersion[48 + i] = 0 }
        guard case .failure = BoardFirmwareOta.validate(data: blankVersion) else {
            return XCTFail("blank version accepted")
        }
        var zeroBuild = imageData
        for i in 0 ..< 32 { zeroBuild[176 + i] = 0 }
        guard case .failure = BoardFirmwareOta.validate(data: zeroBuild) else {
            return XCTFail("all-zero app_elf_sha256 must not be accepted as buildId")
        }
        guard case .failure(let tooLarge) = BoardFirmwareOta.validate(
            data: Data(repeating: 0, count: BoardFirmwareImage.maxImageBytes + 1)
        ) else {
            return XCTFail("oversized image accepted")
        }
        XCTAssertEqual(tooLarge.code, .otaBadImage)

        let progress = BoardOtaProgress(phase: .uploading, sentBytes: 90, totalBytes: 180)
        XCTAssertEqual(progress.fraction, 0.5, accuracy: 0.001)
        XCTAssertEqual(progress.statusText, "正在上传 50%")
        XCTAssertTrue(progress.isActive)
        XCTAssertTrue(progress.canCancelTransfer)
        XCTAssertFalse(BoardOtaProgress(phase: .done("1.0")).isActive)
        let waiting = BoardOtaProgress(phase: .waitingRestart, sentBytes: 500, totalBytes: 500)
        XCTAssertTrue(waiting.isActive)
        XCTAssertFalse(waiting.canCancelTransfer, "ota.end 后不可中止启动切换")
        XCTAssertFalse(waiting.statusText.contains("已确认升级"))
    }

    func testFlowSummaryFormatting() {
        // windowBytes is 30-day rolling estimate; sinceAck is the trip circuit-breaker counter.
        let flow = BoardFlowStatus(
            todayBytes: 1024 * 1024, windowBytes: 40 * 1024 * 1024,
            softBytes: 60 * 1024 * 1024, hardBytes: 80 * 1024 * 1024, tripped: false,
            sinceAckBytes: 4 * 1024 * 1024, softExceeded: false
        )
        XCTAssertEqual(flow.cycleBytes, 4 * 1024 * 1024)
        XCTAssertEqual(flow.remainingBytes, 76 * 1024 * 1024)
        XCTAssertTrue(flow.summary.contains("40.0 MB") && flow.summary.contains("4.0 MB") && flow.summary.contains("80.0 MB"))
        XCTAssertEqual(flow.fractionUsed, 0.05, accuracy: 0.0001)
        XCTAssertFalse(flow.tripped)

        // Without sinceAck, fall back to windowBytes honestly (legacy).
        let legacy = BoardFlowStatus(
            todayBytes: 1024, windowBytes: 4 * 1024 * 1024,
            softBytes: 60 * 1024 * 1024, hardBytes: 80 * 1024 * 1024, tripped: false
        )
        XCTAssertEqual(legacy.cycleBytes, 4 * 1024 * 1024)
        XCTAssertEqual(legacy.fractionUsed, 0.05, accuracy: 0.0001)

        let tripped = BoardFlowStatus(
            todayBytes: 0, windowBytes: 20 * 1024 * 1024,
            softBytes: 60 * 1024 * 1024, hardBytes: 80 * 1024 * 1024, tripped: true,
            sinceAckBytes: 80 * 1024 * 1024, softExceeded: true
        )
        XCTAssertEqual(tripped.remainingBytes, 0)
        XCTAssertTrue(tripped.stateText.contains("手动解除"))

        let softOnly = BoardFlowStatus(
            todayBytes: 0, windowBytes: 20 * 1024 * 1024,
            softBytes: 60 * 1024 * 1024, hardBytes: 80 * 1024 * 1024, tripped: false,
            sinceAckBytes: 10 * 1024 * 1024, softExceeded: true
        )
        XCTAssertTrue(softOnly.softExceeded)
        XCTAssertFalse(softOnly.tripped)
        XCTAssertNotEqual(softOnly.stateText, flow.stateText)
    }

    func testBoardJSONParsers() throws {
        let statusJSON = #"""
        {"caps":3,"boardId":"B-1","bootId":"boot-9","fwVersion":"4.0.20","uptimeMs":1234,"hidMode":1,"activeHidMode":2,"pendingRestart":true,
         "slotDeviceId":"ab12","blockedDevices":["x","y"],"cloudProvisioned":true,"tokens":{"accessDays":6,"securityDays":29},
         "maintenance":"normal","storageState":"ok","configRev":5,"effectiveRev":4,"cloudRev":9,
         "unlockDistance":"near","lockDistance":"far","effectiveUnlockDistance":"standard","effectiveLockDistance":"standard",
         "currentDevice":{"id":"ab12","label":"我的手机","connected":true,"enabled":true,"blocked":false,"autoEnabled":false,"deviceRev":7},
         "lastCommit":{"batchId":"B-1","result":"committed","rev":9},"vehicleHint":"1234","targetMatch":"match","controlReady":true,
         "runningProject":"gwmkey_c3","runningBuildId":"ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789",
         "otaState":"VALID","lastOta":{"attemptId":"A-1","targetBuildId":"ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789","result":"confirmed"},
         "pairRemainingMs":61000,"logSeq":77,
         "flow":{"today":100,"windowTotal":2000,"soft":62914560,"hard":83886080,"tripped":false,"sinceAck":500,"softExceeded":false},
         "lastEvent":{"type":"unlock","atMs":1,"result":"accepted"},"lastCommand":{"cmd":"lock","result":"busy"}}
        """#
        let status = try XCTUnwrap(BoardJSON.status(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8))))
        XCTAssertTrue(status.isModernBoard)
        XCTAssertEqual(status.firmwareVersion, "4.0.20")
        XCTAssertEqual(status.caps, 3)
        XCTAssertEqual(status.boardId, "B-1")
        XCTAssertEqual(status.bootId, "boot-9")
        XCTAssertEqual(status.maintenance, .normal)
        XCTAssertEqual(status.storageState, .ok)
        XCTAssertEqual(status.configRev, 5)
        XCTAssertEqual(status.effectiveRev, 4)
        XCTAssertEqual(status.cloudRev, 9)
        XCTAssertEqual(status.savedConfig, BoardConfig(unlockDistance: .near, lockDistance: .far))
        XCTAssertEqual(status.effectiveConfig, BoardConfig())
        XCTAssertEqual(status.currentDevice, BoardBoundDevice(
            id: "ab12", label: "我的手机", connected: true, blocked: false, enabled: true,
            autoEnabled: false, deviceRev: 7, permissionsKnown: true
        ))
        XCTAssertEqual(status.pendingRestart, true)
        XCTAssertEqual(status.lastCommit?.result, .committed)
        XCTAssertEqual(status.vehicleHint, "1234")
        XCTAssertEqual(status.targetMatch, .match)
        XCTAssertEqual(status.controlReady, true)
        XCTAssertEqual(status.runningProject, "gwmkey_c3")
        XCTAssertEqual(status.runningBuildId?.count, 64)
        XCTAssertEqual(status.runningBuildId, status.runningBuildId?.lowercased())
        XCTAssertEqual(status.otaState, .VALID)
        XCTAssertEqual(status.lastOta?.result, .confirmed)
        XCTAssertEqual(status.pairRemainingMs, 61_000)
        XCTAssertEqual(status.logSeq, 77)
        XCTAssertEqual(status.slotDeviceId, "ab12")
        XCTAssertEqual(status.blockedCount, 2)
        XCTAssertEqual(status.accessTokenDays, 6)
        XCTAssertEqual(status.securityTokenDays, 29)
        XCTAssertEqual(status.flow?.todayBytes, 100)
        XCTAssertEqual(status.flow?.sinceAckBytes, 500)
        XCTAssertEqual(status.lastEvent, "unlock · accepted")
        XCTAssertEqual(status.lastCommand, "lock · busy")
        XCTAssertEqual(status.tokenSummary, "登录授权剩余 6 天 · 车控授权剩余 29 天")

        // Legacy board without caps stays read-only.
        let legacyStatus = BoardJSON.status(parseJSON(#"{"fwVersion":"3.0","uptimeMs":5,"hidMode":0}"#))
        XCTAssertEqual(legacyStatus?.isModernBoard, false)

        let configJSON = #"{"unlockDistance":"near","lockDistance":"far","configRev":5}"#
        XCTAssertEqual(BoardJSON.config(parseJSON(configJSON)), status.savedConfig)

        // Missing permission switches must yield permissionsKnown == false (never shown as allowed).
        let partialPerm = BoardJSON.device(parseJSON(#"{"id":"p1","label":"手机","connected":true,"blocked":false}"#))
        XCTAssertEqual(partialPerm?.permissionsKnown, false)
        XCTAssertEqual(partialPerm?.permissionSummary.contains("权限未知"), true)

        let devicesJSON = #"{"items":[{"id":"ab12","label":"我的手机","connected":true,"blocked":false,"enabled":true,"autoEnabled":false,"deviceRev":7,"lastSeenMs":99}]}"#
        let devices = BoardJSON.devices(try JSONSerialization.jsonObject(with: Data(devicesJSON.utf8)))
        XCTAssertEqual(devices?.count, 1)
        XCTAssertEqual(devices?.first?.connected, true)
        XCTAssertEqual(devices?.first?.permissionsKnown, true)
        XCTAssertEqual(devices?.first?.autoEnabled, false)
        XCTAssertEqual(devices?.first?.deviceRev, 7)
        XCTAssertEqual(devices?.first?.lastSeenMs, 99)

        let logsJSON = #"""
        {"items":[{"seq":7,"atMs":9500,"kind":"cloud","result":"unlockSent","bytes":2048,"flowToday":4096,"detail":"VIN12345678901234","deviceId":"dev-raw-id"}],
         "nextSeq":8,"oldestSeq":1,"snapshotSeq":50,"bootId":"boot-9","hasMore":true,"gap":false}
        """#
        let page = try XCTUnwrap(BoardJSON.logs(try JSONSerialization.jsonObject(with: Data(logsJSON.utf8))))
        XCTAssertEqual(page.items.first?.seq, 7)
        XCTAssertEqual(page.items.first?.deviceId, "dev-raw-id")
        XCTAssertEqual(page.nextSeq, 8)
        XCTAssertEqual(page.oldestSeq, 1)
        XCTAssertEqual(page.snapshotSeq, 50)
        XCTAssertEqual(page.bootId, "boot-9")
        XCTAssertTrue(page.hasMore)
        XCTAssertFalse(page.gap)
        XCTAssertFalse(page.isLegacy)
        let item = try XCTUnwrap(page.items.first)
        XCTAssertTrue(item.exportLine.contains("cloud | unlockSent | 2048B"))
        XCTAssertTrue(item.exportLine.contains("T+9.5s"))
        XCTAssertFalse(item.exportLine.contains("VIN"))
        XCTAssertFalse(item.exportLine.contains("dev-raw-id"))
        XCTAssertFalse(item.exportLine.contains("1970"))
    }

    // MARK: Store / service

    func testBoardKeyStoreRoundTripAndRemove() throws {
        let root = try makeTempDir()
        let store = BoardKeyStore(layout: StorageLayout(root: root))
        XCTAssertNil(try store.load())
        let target = BoardCloudTargetIdentity(vin: "VIN-SECRET-00001234", accountId: "sso-secret-account", identityEpoch: "ep-1")
        var pending = BoardPendingCloudOp(
            batchId: UUID().uuidString, baseRev: 3, kind: .commit, boardId: "B-1",
            targetDigest: target.digest, previousProvisioned: true, commitSent: true, createdAtMs: 100
        )
        pending.targetDigest = target.digest
        let ota = BoardPendingOta(
            attemptId: UUID().uuidString, boardId: "B-1", preBootId: "boot-0",
            beforeBuildId: String(repeating: "a", count: 64), targetBuildId: String(repeating: "b", count: 64),
            targetProject: "gwmkey_c3", targetVersion: "2.0.0", otaEndSent: true, createdAtMs: 101
        )
        var record = BoardKeyRecord(
            adminKeyHex: BoardKeyAuth.generateAdminKeyHex(), peripheralId: "peripheral-1", updatedAtMs: 42,
            boardId: "B-1", pendingCloudOp: pending, pendingOta: ota, pendingFactoryReset: true
        )
        try store.save(record)
        let loaded = try store.load()
        XCTAssertEqual(loaded, record)

        // On-disk JSON stores only digest (no raw VIN / account / tokens).
        let fileData = try Data(contentsOf: root.appendingPathComponent(BoardKeyStore.fileName))
        let text = String(decoding: fileData, as: UTF8.self)
        XCTAssertFalse(text.contains("VIN-SECRET-00001234"))
        XCTAssertFalse(text.contains("sso-secret-account"))
        XCTAssertTrue(text.contains(target.digest))

        // A retired local fence must not strand an existing binding or drop other pending operations.
        var oldRecord = try XCTUnwrap(JSONSerialization.jsonObject(with: fileData) as? [String: Any])
        oldRecord["pendingPolicy"] = ["scope": "trial"]
        try JSONSerialization.data(withJSONObject: oldRecord).write(to: root.appendingPathComponent(BoardKeyStore.fileName))
        XCTAssertEqual(try store.load(), record)
        oldRecord["pendingPolicy"] = ["scope": "quota"]
        let corrupt = try JSONSerialization.data(withJSONObject: oldRecord)
        XCTAssertThrowsError(try JSONDecoder().decode(BoardKeyRecord.self, from: corrupt))

        // Atomic update transforms read-modify-write.
        try store.update { r in r.pendingCloudOp?.commitSent = false; r.updatedAtMs = 99 }
        record.pendingCloudOp?.commitSent = false
        record.updatedAtMs = 99
        XCTAssertEqual(try store.load(), record)

        // Legacy record JSON without new optional keys still decodes with defaults.
        let legacyJSON = #"{"adminKeyHex":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","label":"旧板","updatedAtMs":7}"#
        try Data(legacyJSON.utf8).write(to: root.appendingPathComponent(BoardKeyStore.fileName))
        let legacyLoaded = try XCTUnwrap(try store.load())
        XCTAssertNil(legacyLoaded.boardId)
        XCTAssertNil(legacyLoaded.pendingCloudOp)
        XCTAssertNil(legacyLoaded.pendingOta)
        XCTAssertFalse(legacyLoaded.pendingFactoryReset)

        try store.remove()
        XCTAssertNil(try store.load())
        // Updating a non-existent record must fail with notBound rather than creating a phantom record.
        XCTAssertThrowsError(try store.update { $0.label = "x" }) { err in
            XCTAssertEqual((err as? BoardKeyError)?.code, .notBound)
        }
    }

    func testBondedHandshakeDoesNotUseKeysAndRechecksModeAfterRollback() async throws {
        let link = SimulatedBoardLink()
        let service = BoardKeyService(link: link)
        let record = BoardKeyRecord(adminKeyHex: String(repeating: "1", count: 64), updatedAtMs: 1)
        link.setReplyData("hello", ["managementMode": "bonded"])
        let mode = try await service.beginManagement(record: record, reconnecting: true)
        XCTAssertEqual(mode, .bonded)
        _ = try await service.status()
        XCTAssertEqual(link.commandList(), ["hello", "status.get", "event.subscribe"])
        link.setReplyData("hello", ["nonce": String(repeating: "a", count: 32)])
        let rollback = try await service.beginManagement(record: record, reconnecting: true)
        XCTAssertEqual(rollback, .legacy)
        _ = try await service.status()
        XCTAssertEqual(Array(link.commandList().suffix(4)), ["hello", "auth", "status.get", "event.subscribe"])
        XCTAssertTrue(link.adminKeyList().isEmpty)
    }

    func testInvalidHelloDoesNotFallBackToAuthenticationOrBinding() async throws {
        let nonce = String(repeating: "a", count: 32)
        let invalid: [[String: Any]] = [[:], ["nonce": "abc"], ["nonce": String(repeating: "g", count: 32)],
            ["managementMode": "other"], ["managementMode": NSNull(), "nonce": nonce],
            ["managementMode": "bonded", "nonce": nonce], ["managementMode": "bonded", "nonce": NSNull()]]
        for fields in invalid {
            let link = SimulatedBoardLink()
            link.setReplyData("hello", fields)
            let service = BoardKeyService(link: link)
            do {
                _ = try await service.beginManagement(record: nil)
                XCTFail("Malformed hello must not select a mode")
            } catch { XCTAssertEqual((error as? BoardKeyError)?.code, .transport) }
            XCTAssertEqual(link.commandList(), ["hello"])
        }
    }

    func testKeylessRecordRoundTrip() throws {
        XCTAssertThrowsError(try JSONDecoder().decode(BoardKeyRecord.self, from: Data("{}".utf8)))
        let record = BoardKeyRecord(updatedAtMs: 1, boardId: "board")
        let data = try JSONEncoder().encode(record)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(fields["adminKeyHex"])
        XCTAssertNil(fields["stagedAdminKeyHex"])
        XCTAssertEqual(try JSONDecoder().decode(BoardKeyRecord.self, from: data), record)
    }

    func testServiceAuthenticationHelloAuthAndErrorMapping() async throws {
        let link = SimulatedBoardLink()
        let service = BoardKeyService(link: link)
        let key = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
        let mode = try await service.beginManagement(record: BoardKeyRecord(adminKeyHex: key, updatedAtMs: 1))
        XCTAssertEqual(mode, .legacy)
        let commands = link.commandList()
        XCTAssertEqual(commands, ["hello", "auth"])
        let mac = link.stringParam("auth", "mac")
        XCTAssertEqual(mac, "02ce051cceec5c64f96ba4406891195759aed145c515acdab5b300c42aa55003")

        link.setCommandError("status.get", code: "quotaExceeded", message: "monthly cap reached")
        do {
            _ = try await service.status()
            XCTFail("expected quotaExceeded")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .quotaExceeded)
            XCTAssertEqual(error.message, "monthly cap reached")
        }
        link.setRawOverride("status.get", #"{"id":0,"ok":false,"cmd":"status.get","error":"mystery"}"#)
        // Wrong id=0 must fail as transport envelope mismatch, not board rejection.
        do {
            _ = try await service.status()
            XCTFail("expected transport mapping for mismatched id")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .transport)
            XCTAssertFalse(error.isBoardErrorReply)
        }
        // Correct envelope with unknown business error code maps to .transport while remaining a board error reply.
        link.setRawOverride("status.get", nil)
        link.setCommandError("status.get", code: "mystery", message: "strange failure")
        do {
            _ = try await service.status()
            XCTFail("expected unknown code mapping")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .transport)
            XCTAssertEqual(error.message, "strange failure")
            XCTAssertTrue(error.isBoardErrorReply)
        }
    }

    func testServiceCommandsMapToContractParameters() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: "VIN12345678901234", account: "sso-user-1", provisioned: true, cloudRev: 2)
        link.setPairRemainingMs(45_000)
        let service = BoardKeyService(link: link, now: { 1_700_000_000_000 })

        try await service.bindAdminKey(String(repeating: "a", count: 64))
        let adminKeys = link.adminKeyList()
        XCTAssertEqual(adminKeys, [String(repeating: "a", count: 64)])

        let status = try await service.status()
        XCTAssertEqual(status.firmwareVersion, "2.0.3")
        // Ordinary status query must not carry target parameters.
        let ordinaryHasVin = link.hasParam("status.get", "expectedVin")
        let ordinaryHasAccount = link.hasParam("status.get", "expectedAccountId")
        XCTAssertFalse(ordinaryHasVin)
        XCTAssertFalse(ordinaryHasAccount)
        let targeted = try await service.status(expectedVin: "VIN12345678901234", expectedAccountId: "sso-user-1")
        XCTAssertEqual(targeted.targetMatch, .match)
        let sentVin = link.stringParam("status.get", "expectedVin")
        let sentAccount = link.stringParam("status.get", "expectedAccountId")
        XCTAssertEqual(sentVin, "VIN12345678901234")
        XCTAssertEqual(sentAccount, "sso-user-1")

        let window = try await service.pairAdd()
        XCTAssertEqual(window.remainingMs, 45_000)
        XCTAssertEqual(window.requestedSeconds, 120)
        XCTAssertEqual(link.commandCount("pair.add"), 1)
        XCTAssertTrue(link.paramKeys("pair.add").isEmpty)
        try await service.pairStop()

        let config = BoardConfig(unlockDistance: .near, lockDistance: .far)
        let saved = try await service.setConfig(config, expectedRev: 3)
        XCTAssertEqual(saved, config)
        XCTAssertEqual(link.intParam("config.set", "expectedRev"), 3)
        XCTAssertEqual(link.stringParam("config.set", "unlockDistance"), "near")
        XCTAssertEqual(link.stringParam("config.set", "lockDistance"), "far")
        XCTAssertEqual(link.paramKeys("config.set"), ["unlockDistance", "lockDistance", "expectedRev"])
        let readBack = try await service.config()
        let afterSet = try await service.status()
        XCTAssertEqual(readBack, saved)
        XCTAssertEqual(afterSet.savedConfig, saved)
        XCTAssertEqual(afterSet.effectiveConfig, saved)
        XCTAssertEqual(afterSet.configRev, 4)
        XCTAssertEqual(afterSet.effectiveRev, 4)

        // config.set reply without valid config must NOT substitute request values.
        await link.setConfigMissingDataForTest(true)
        do {
            _ = try await service.setConfig(BoardConfig(), expectedRev: 4)
            XCTFail("config.set 缺 data 时必须报错而不是冒充成功")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .transport)
        }
        await link.setConfigMissingDataForTest(false)

        let devices = try await service.devices()
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(status.currentDevice, devices.first)
        XCTAssertEqual(devices.first?.autoEnabled, true)
        XCTAssertEqual(devices.last?.autoEnabled, false)
        let off = try await service.updateDevice(BoardDevicePatch(
            id: "phone-aaaa1111", expectedDeviceRev: 1, expectedCloudRev: 2, autoEnabled: false
        ))
        XCTAssertFalse(off.autoEnabled)
        XCTAssertEqual(off.deviceRev, 2)
        XCTAssertEqual(link.boolParam("devices.update", "autoEnabled"), false)
        XCTAssertEqual(link.intParam("devices.update", "expectedDeviceRev"), 1)
        XCTAssertEqual(link.intParam("devices.update", "expectedCloudRev"), 2)
        XCTAssertEqual(link.paramKeys("devices.update"), ["id", "expectedDeviceRev", "expectedCloudRev", "autoEnabled"])
        // Over-31-byte UTF-8 label rejected locally with byte count, never sent.
        let longLabel = String(repeating: "车", count: 11) // 33 bytes
        do {
            _ = try await service.updateDevice(BoardDevicePatch(
                id: "phone-aaaa1111", expectedDeviceRev: 2, expectedCloudRev: 2, label: longLabel
            ))
            XCTFail("超长名称必须本地拒绝")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .invalid)
            XCTAssertTrue(error.message.contains("33"))
        }
        let updateSentCount = await link.devicesUpdateCount()
        XCTAssertEqual(updateSentCount, 1)

        try await service.kick(id: "phone-aaaa1111")
        try await service.forget(id: "phone-bbbb2222", expectedDeviceRev: 1, expectedCloudRev: 2)
        XCTAssertEqual(link.paramKeys("devices.forget"), ["id", "expectedDeviceRev", "expectedCloudRev"])
        link.setFlowTripped(true)
        link.setAckTripLeavesTripped(true)
        let stillTripped = try await service.acknowledgeQuota()
        XCTAssertEqual(stillTripped.flow?.tripped, true)
        link.setAckTripLeavesTripped(false)
        let cleared = try await service.acknowledgeQuota()
        XCTAssertEqual(cleared.flow?.tripped, false)
        XCTAssertEqual(cleared.storageState, .ok)
        XCTAssertEqual(cleared.networkMode, .resident)
        XCTAssertEqual(cleared.pdpOnline, false)
        XCTAssertEqual(cleared.initComplete, true)
        XCTAssertEqual(cleared.initGeneration, 1)

        try await service.setProxTrace(perMs: 1000)
        let proxSent = link.intParam("prox.trace", "perMs")
        XCTAssertEqual(proxSent, 1000)
        try await service.setProxTrace(perMs: 0)
        do {
            try await service.setProxTrace(perMs: 500)
            XCTFail("prox.trace 仅支持 1000 或 0")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .invalid)
        }

        await link.seedSimpleLogs(count: 5)
        let page = try await service.logPage(beforeSeq: 4, snapshotSeq: 5, bootId: "boot-1", limit: 999)
        XCTAssertEqual(page.items.map(\.seq), [1, 2, 3])
        let sentBefore = link.intParam("log.list", "beforeSeq")
        let sentLimit = link.intParam("log.list", "limit")
        XCTAssertEqual(sentBefore, 4)
        XCTAssertEqual(sentLimit, 50)

        let invalid = BoardConfig(unlockDistance: .far, lockDistance: .standard)
        do {
            _ = try await service.setConfig(invalid, expectedRev: 1)
            XCTFail("invalid config must not be sent")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .invalid)
        }
        let commands = link.commandList()
        // Both well-formed requests were sent earlier; local validation must block the third.
        XCTAssertEqual(commands.filter { $0 == "config.set" }.count, 2)
    }

    func testCapsTwoRetainsStatusAndOtaButNotSingleSwitchPermissions() async throws {
        let link = SimulatedBoardLink()
        link.setStatus("caps", 2)
        let service = BoardKeyService(link: link)
        let status = try await service.status()
        XCTAssertTrue(status.isModernBoard)
        XCTAssertEqual(status.cloudRev, 4)
        XCTAssertEqual(status.otaState, .VALID)
        XCTAssertNil(status.currentDevice)
        XCTAssertNil(status.savedConfig)
        XCTAssertNil(status.effectiveConfig)
        let devices = try await service.devices()
        XCTAssertTrue(devices.allSatisfy { !$0.permissionsKnown })
        await expectBoardError(.unsupported, fromBoard: true) {
            _ = try await service.setConfig(BoardConfig(), expectedRev: 3)
        }
        let image = try BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin()).get()
        _ = try await service.uploadFirmware(image: image, progress: { _ in })
        XCTAssertEqual(link.commandCount("ota.end"), 1)
    }

    func testSingleSwitchChecksBothTargetFieldsAndReadsBackSameDevice() async throws {
        let link = SimulatedBoardLink()
        let service = BoardKeyService(link: link)
        let id = "phone-aaaa1111"
        // No credentials or target are needed to turn off. Cloud revision zero is a valid base.
        link.setStatus("cloudRev", 0)
        let off = try await service.updateDevice(.init(id: id, expectedDeviceRev: 1, expectedCloudRev: 0, autoEnabled: false))
        XCTAssertFalse(off.autoEnabled)
        XCTAssertFalse(link.hasParam("devices.update", "expectedVin"))
        let afterOff = try await service.status()
        XCTAssertEqual(afterOff.currentDevice, off)

        let vin = "VIN12345678901234"
        let account = "user-A"
        link.setProvisionedState(vin: vin, account: account, cloudRev: 8)
        var on = BoardDevicePatch(id: id, expectedDeviceRev: 2, expectedCloudRev: 8, autoEnabled: true,
                                  expectedVin: vin, expectedAccountId: account)
        for (badVin, badAccount) in [("OTHER-VIN-1234", account), (vin, "user-B")] {
            on.expectedVin = badVin
            on.expectedAccountId = badAccount
            await expectBoardError(.invalid, fromBoard: true) { _ = try await service.updateDevice(on) }
        }
        let afterMismatch = try await service.status()
        XCTAssertEqual(afterMismatch.currentDevice, off)
        on.expectedVin = vin
        on.expectedAccountId = account
        let enabled = try await service.updateDevice(on)
        XCTAssertEqual(link.paramKeys("devices.update"), [
            "id", "expectedDeviceRev", "expectedCloudRev", "autoEnabled", "expectedVin", "expectedAccountId",
        ])
        XCTAssertEqual(link.stringParam("devices.update", "expectedVin"), vin)
        XCTAssertEqual(link.stringParam("devices.update", "expectedAccountId"), account)
        XCTAssertTrue(enabled.autoEnabled)
        XCTAssertEqual(enabled.deviceRev, 3)
        let renamed = try await service.updateDevice(.init(id: id, expectedDeviceRev: 3, expectedCloudRev: 8, label: "主手机"))
        XCTAssertEqual(renamed.label, "主手机")
        XCTAssertTrue(renamed.autoEnabled)
        XCTAssertEqual(link.paramKeys("devices.update"), ["id", "expectedDeviceRev", "expectedCloudRev", "label"])
        let disabled = try await service.updateDevice(.init(id: id, expectedDeviceRev: 4, expectedCloudRev: 8, enabled: false))
        XCTAssertFalse(disabled.enabled)
        let status = try await service.status()
        let list = try await service.devices()
        XCTAssertEqual(status.currentDevice, disabled)
        XCTAssertEqual(list.first, disabled)
        XCTAssertEqual(list.last?.deviceRev, 1)
        XCTAssertEqual(status.cloudRev, 8)
        link.setDevices([])
        let empty = try await service.status()
        XCTAssertNil(empty.currentDevice)
        XCTAssertNil(empty.slotDeviceId)
    }

    func testInvalidPatchAndRevisionNeverReachTransport() async {
        let link = SimulatedBoardLink()
        let service = BoardKeyService(link: link)
        let id = "phone-aaaa1111"
        let invalid: [BoardDevicePatch] = [
            .init(id: " ", expectedDeviceRev: 1, expectedCloudRev: 4, label: "x"),
            .init(id: id, expectedDeviceRev: 0, expectedCloudRev: 4, autoEnabled: false),
            .init(id: id, expectedDeviceRev: 1, expectedCloudRev: -1, enabled: false),
            .init(id: id, expectedDeviceRev: 1, expectedCloudRev: 4),
            .init(id: id, expectedDeviceRev: 1, expectedCloudRev: 4, label: "x", enabled: false),
            .init(id: id, expectedDeviceRev: 1, expectedCloudRev: 4, enabled: false, autoEnabled: false),
            .init(id: id, expectedDeviceRev: 1, expectedCloudRev: 4, autoEnabled: true),
            .init(id: id, expectedDeviceRev: 1, expectedCloudRev: 4, enabled: true, expectedAccountId: "u"),
            .init(id: id, expectedDeviceRev: 1, expectedCloudRev: 4, autoEnabled: true, expectedVin: "v", expectedAccountId: " "),
        ]
        for patch in invalid {
            await expectBoardError(.invalid) { _ = try await service.updateDevice(patch) }
        }
        await expectBoardError(.invalid) { _ = try await service.setConfig(BoardConfig(), expectedRev: -1) }
        XCTAssertTrue(link.commandList().isEmpty)
    }

    func testRevisionConflictsAndInvalidWireParametersNeverApplyOrRetry() async throws {
        let link = SimulatedBoardLink()
        let service = BoardKeyService(link: link)
        let before = try await service.status()
        XCTAssertEqual(before.caps, 3)
        XCTAssertEqual(before.savedConfig, BoardConfig())
        XCTAssertEqual(before.effectiveConfig, BoardConfig())
        await expectBoardError(.busy, fromBoard: true) {
            _ = try await service.setConfig(.init(lockDistance: .far), expectedRev: 2)
        }
        for (deviceRev, cloudRev) in [(2, 4), (1, 5)] {
            await expectBoardError(.busy, fromBoard: true) {
                _ = try await service.updateDevice(.init(id: "phone-aaaa1111", expectedDeviceRev: deviceRev,
                                                         expectedCloudRev: cloudRev, autoEnabled: false))
            }
        }
        XCTAssertEqual(link.commandCount("config.set"), 1)
        XCTAssertEqual(link.commandCount("devices.update"), 2)
        let badConfigs: [[String: Any]] = [
            ["enterRssi": -64], ["unlockDistance": "near", "lockDistance": "far", "hidMode": 1],
            ["unlockDistance": "far", "lockDistance": "near"], ["unlockDistance": "x", "lockDistance": "far"],
        ]
        for var params in badConfigs {
            params["expectedRev"] = 3
            await expectBoardError(.invalid, fromBoard: true) { _ = try await service.request("config.set", params) }
        }
        let badUpdates: [[String: Any]] = [
            ["allowLock": false], ["allowUnlock": false, "autoEnabled": false], ["enabled": false, "label": "x"],
            ["autoEnabled": 0], ["autoEnabled": "false"], ["autoEnabled": true], ["label": ""],
        ]
        for var params in badUpdates {
            params["id"] = "phone-aaaa1111"
            params["expectedDeviceRev"] = 1
            params["expectedCloudRev"] = 4
            await expectBoardError(.invalid, fromBoard: true) { _ = try await service.request("devices.update", params) }
        }
        let after = try await service.status()
        XCTAssertEqual(after, before)

        link.updateCurrentDevice { $0["deviceRev"] = 2 }
        let changed = try await service.status()
        let devices = try await service.devices()
        XCTAssertEqual(changed.currentDevice?.deviceRev, 2)
        XCTAssertEqual(changed.currentDevice, devices.first)
    }

    func testSuccessfulEnvelopeCannotMaskStalePartialOrWrongReceipts() async {
        let link = SimulatedBoardLink()
        let service = BoardKeyService(link: link)
        let id = "phone-aaaa1111"
        let patch = BoardDevicePatch(id: id, expectedDeviceRev: 1, expectedCloudRev: 4, autoEnabled: false)
        for (field, badValue) in [("id", "other"), ("deviceRev", 1), ("autoEnabled", true), ("enabled", NSNull())] as [(String, Any)] {
            var entry: [String: Any] = ["id": id, "label": "手机", "enabled": true, "connected": true,
                                        "blocked": false, "deviceRev": 2, "autoEnabled": false]
            entry[field] = badValue
            link.setReplyData("devices.update", entry)
            await expectBoardError(.transport) { _ = try await service.updateDevice(patch) }
        }
        link.setReplyData("config.set", ["unlockDistance": "near", "lockDistance": "far", "configRev": 3])
        await expectBoardError(.transport) {
            _ = try await service.setConfig(.init(unlockDistance: .near, lockDistance: .far), expectedRev: 3)
        }
        link.setReplyData("config.get", ["unlockDistance": "near", "lockDistance": "far"])
        await expectBoardError(.transport) { _ = try await service.config() }
    }

    private func expectBoardError(_ code: BoardKeyErrorCode, fromBoard: Bool = false,
                                  file: StaticString = #filePath, line: UInt = #line,
                                  operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? BoardKeyError)?.code, code, file: file, line: line)
            XCTAssertEqual((error as? BoardKeyError)?.isBoardErrorReply, fromBoard, file: file, line: line)
        }
    }

    func testUploadFirmwareStreamsChunksAndVerifies() async throws {
        let link = SimulatedBoardLink(maxWriteLength: 244)
        let service = BoardKeyService(link: link)
        let data = makeSyntheticFirmwareBin(size: 500, version: "4.0.21", buildByte: 0x33)
        guard case .success(let image) = BoardFirmwareOta.validate(data: data) else {
            return XCTFail("synthetic image invalid")
        }
        let recorder = ProgressRecorder()
        let orderBox = OrderRecorder()
        let result = try await service.uploadFirmware(
            image: image, attemptId: UUID().uuidString,
            progress: { p in recorder.record(p); orderBox.append("progress:\(p.phase)") },
            beforeEnd: { orderBox.append("beforeEnd") }
        )
        XCTAssertEqual(result, .rebootScheduled)
        let frames = link.otaFramesSnapshot()
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(frames[0].count, 10 + 180)
        XCTAssertEqual(Array(frames[0].prefix(6)), [0x00, 0x00, 0x00, 0x00, 0xB4, 0x00])
        XCTAssertEqual(frames[2].count, 10 + 140)
        XCTAssertEqual(Array(frames[2].prefix(4)), [0x68, 0x01, 0x00, 0x00])
        let commands = link.commandList()
        XCTAssertEqual(commands.filter { $0 == "ota.begin" || $0 == "ota.end" }, ["ota.begin", "ota.end"])
        let otaVersionSent = link.stringParam("ota.begin", "version")
        let otaShaSent = link.stringParam("ota.begin", "sha256")?.count
        let otaAttemptSent = link.stringParam("ota.begin", "attemptId")
        let otaBuildSent = link.stringParam("ota.begin", "targetBuildId")
        let endHasAttempt = link.hasParam("ota.end", "attemptId")
        XCTAssertEqual(otaVersionSent, "4.0.21")
        XCTAssertEqual(otaShaSent, 64)
        XCTAssertNotNil(otaAttemptSent)
        XCTAssertEqual(otaBuildSent, image.buildId)
        XCTAssertTrue(endHasAttempt)

        // Upload never claims .done by itself; last phase is waitingRestart.
        let phases = recorder.all.map(\.phase)
        XCTAssertEqual(phases.last, .waitingRestart)
        let hasDonePhase = phases.contains { phase in
            if case .done = phase { return true }
            return false
        }
        XCTAssertFalse(hasDonePhase, "uploadFirmware 本身绝不能报告 .done")
        let timeline = orderBox.items
        let beforeEndIndex = try XCTUnwrap(timeline.firstIndex(of: "beforeEnd"))
        let waitingAfter = timeline.indices.contains(where: { idx in
            idx > beforeEndIndex && timeline[idx] == "progress:waitingRestart"
        })
        XCTAssertTrue(waitingAfter, "beforeEnd 写前钩子必须先于 waitingRestart 进度执行")
        XCTAssertEqual(recorder.all.map(\.sentBytes).max(), 500)

        // ota.begin board rejection (otaInProgress) propagates without ota.end or ota.abort.
        link.setCommandError("ota.begin", code: "otaInProgress")
        do {
            _ = try await service.uploadFirmware(image: image) { _ in }
            XCTFail("expected otaInProgress")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .otaInProgress)
        }

        // Mid-upload chunk failure aborts pre-switch.
        link.setCommandError("ota.begin", code: nil)
        link.setFrameAckMode(.boardError("otaBadImage"))
        do {
            _ = try await service.uploadFirmware(image: image) { _ in }
            XCTFail("expected otaBadImage during chunk write")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .otaBadImage)
        }
        let cmdsAfterChunkFail = link.commandList()
        XCTAssertEqual(cmdsAfterChunkFail.last, "ota.abort")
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
            BoardLogItem(seq: 3, atMs: 300, kind: "prox", result: "inside"),
            BoardLogItem(seq: 4, atMs: 400, kind: "weird", result: "x"),
        ]
        XCTAssertEqual(items[0].displayCategory, .cloud)
        XCTAssertEqual(items[1].displayCategory, .management)
        XCTAssertEqual(items[2].displayCategory, .proximity)
        XCTAssertEqual(items[3].displayCategory, .other)
        XCTAssertEqual(items.latestLog(where: { $0.kind == "cloud" })?.seq, 1)
        XCTAssertEqual(items.latestLog(where: { $0.kind == "weird" })?.seq, 4)
        XCTAssertNil(items.latestLog(where: { $0.kind == "missing" }))
        XCTAssertEqual(BoardLogCategory.allCases.count, 5)
    }

    func testBootSummaryEstimatesFromUptime() {
        let base = BoardStatus(
            firmwareVersion: "4.0.20", uptimeMs: 0, hidMode: 1, slotDeviceId: nil,
            blockedCount: 0, cloudProvisioned: true, accessTokenDays: 6, securityTokenDays: 29,
            flow: nil, lastEvent: nil, lastCommand: nil
        )
        XCTAssertNil(base.bootSummary(nowMs: 1_700_000_000_000))

        var tracker = BoardTimeTracker()
        var status = base
        status.bootId = "boot-1"
        status.uptimeMs = 3_600_000 * 2 + 60_000
        let receivedAt: Int64 = 1_700_000_000_000
        tracker.record(status: status, receivedAtMs: receivedAt)
        let firstSummary = tracker.bootSummary(nowMs: receivedAt + 60_000)
        XCTAssertTrue(firstSummary?.contains("2 小时 2 分") == true, "开机时长随固定锚点推算: \(firstSummary ?? "nil")")

        // Refresh with new uptime must NOT reset/drift the anchor (first anchor retained).
        status.uptimeMs = 3_600_000 * 2 + 61_500
        tracker.record(status: status, receivedAtMs: receivedAt + 1_500)
        XCTAssertEqual(tracker.anchor?.phoneReceivedAtMs, receivedAt)
        let laterSummary = tracker.bootSummary(nowMs: receivedAt + 1_800_000)
        XCTAssertTrue(laterSummary?.contains("2 小时 31 分") == true, "固定锚点 30 分钟内按时推测算: \(laterSummary ?? "nil")")
        XCTAssertNil(tracker.bootSummary(nowMs: receivedAt + 1_800_001), "锚点超过 30 分钟后不再外推启动时长")
        XCTAssertNil(tracker.bootSummary(nowMs: receivedAt + 3_661_000))
        // Anchors from different boots reset; after reboot uptime jumps back far below anchor.
        status.bootId = "boot-2"
        status.uptimeMs = 5_000
        tracker.record(status: status, receivedAtMs: receivedAt + 10_000)
        XCTAssertEqual(tracker.anchor?.bootId, "boot-2")
        XCTAssertEqual(tracker.anchor?.boardUptimeMs, 5_000)
    }

    func testTokenDaysRequireNonnegativeJSONIntegersButAreNotWritePrerequisites() throws {
        var fields = SimulatedBoardLink().statusSnapshot()
        for key in ["accessDays", "securityDays"] {
            for invalid in [-1, true, false, "1", 1.5, 1.0, NSNull(), [1]] as [Any] {
                var tokens: [String: Any] = ["accessDays": 0, "securityDays": 0]
                tokens[key] = invalid
                fields["tokens"] = tokens
                let read = try XCTUnwrap(BoardJSON.status(fields))
                XCTAssertTrue(read.hasCompletePolicy)
                XCTAssertEqual(read.accessTokenDays, key == "accessDays" ? nil : 0)
                XCTAssertEqual(read.securityTokenDays, key == "securityDays" ? nil : 0)
            }
        }
        fields.removeValue(forKey: "tokens")
        let read = try XCTUnwrap(BoardJSON.status(fields))
        XCTAssertNil(read.accessTokenDays)
        XCTAssertNil(read.securityTokenDays)
        XCTAssertTrue(read.hasCompletePolicy)
    }

    func testMalformedPolicyNeverImpliesPermission() throws {
        let link = SimulatedBoardLink()
        for key in ["initComplete", "initGeneration", "cloudRev", "controlReady", "cloudProvisioned",
                    "lockDistance", "effectiveRev", "currentDevice", "pdpOnline"] {
            var fields = link.statusSnapshot()
            fields[key] = "1"
            let parsed = try XCTUnwrap(BoardJSON.status(fields))
            XCTAssertFalse(parsed.hasCompletePolicy, key)
        }
        link.setStatus("lastAction", "malformed")
        XCTAssertNil(BoardJSON.status(link.statusSnapshot())?.lastAction)
        link.setStatus("lastAction", "notSent")
        XCTAssertEqual(BoardJSON.status(link.statusSnapshot())?.lastAction, .notSent)
    }

    func testNetworkModeRequiresExplicitReportAndDoesNotImplyConnectivity() throws {
        var fields = SimulatedBoardLink().statusSnapshot()
        let resident = try XCTUnwrap(BoardJSON.status(fields))
        XCTAssertEqual(resident.networkMode, .resident)
        XCTAssertEqual(resident.pdpOnline, false)
        XCTAssertTrue(resident.hasCompletePolicy)
        for malformed in ["true", "false", 1, 0, NSNull()] as [Any] {
            fields["pdpOnline"] = malformed
            let status = try XCTUnwrap(BoardJSON.status(fields))
            XCTAssertNil(status.pdpOnline)
            XCTAssertFalse(status.hasCompletePolicy)
        }
        fields["pdpOnline"] = true
        fields.removeValue(forKey: "networkMode")
        let legacy = try XCTUnwrap(BoardJSON.status(fields))
        XCTAssertNil(legacy.networkMode)
        XCTAssertEqual(legacy.pdpOnline, true)
        XCTAssertTrue(legacy.hasCompletePolicy)
        XCTAssertTrue(legacy.hasUpgradeBaseline)
        for unsupported in ["Resident", "resident ", "other", true, 1, NSNull()] as [Any] {
            fields["networkMode"] = unsupported
            XCTAssertEqual(BoardJSON.status(fields), legacy)
        }
    }
}

// MARK: - Internal test support extensions (non-private so sibling BoardKey test suites reuse them)

final class MetadataHistoryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [BoardPendingCloudOp?] = []
    func append(_ item: BoardPendingCloudOp?) {
        lock.lock()
        storage.append(item)
        lock.unlock()
    }
    var items: [BoardPendingCloudOp?] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class OrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ item: String) {
        lock.lock()
        values.append(item)
        lock.unlock()
    }
    var items: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

extension Result where Success: Any, Failure: Error {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}

extension SimulatedBoardLink {
    func intParamForFieldBegin(_ name: String) async -> Int? {
        lock.withLock {
            let all = parsedParams.filter { ($0["_cmd"] as? String) == "cloud.fieldBegin" }
            for item in all where (item["name"] as? String) == name {
                return BoardJSON.int(item["total"])
            }
            return nil
        }
    }

    func allParamValues(command: String, key: String) async -> [Any?] {
        lock.withLock { parsedParams.filter { ($0["_cmd"] as? String) == command }.map { $0[key] } }
    }

    func setConfigMissingDataForTest(_ value: Bool) async {
        lock.withLock { configSetOmitsData = value }
    }

    func seedSimpleLogs(count: Int) async {
        let items = (1 ... max(1, count)).map { i in
            BoardLogItem(seq: UInt64(i), atMs: Int64(i * 1000), kind: "cloud", result: "lockSent")
        }
        setLogItems(items)
    }

    func devicesUpdateCount() async -> Int {
        lock.withLock { commands.filter { $0 == "devices.update" }.count }
    }
}
