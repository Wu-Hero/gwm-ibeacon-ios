import GWMCore
import GWMKit
import XCTest
@testable import GwmIbeacon

final class BeaconSettingsTests: XCTestCase {
    private let uuid = "d6f988946efb48268e17f7dd7152327a"

    func testBeaconFieldValidationMessages() {
        XCTAssertEqual(BeaconIdentity.validate(uuid: "", major: "1", minor: "2"), "请输入 UUID")
        XCTAssertEqual(
            BeaconIdentity.validate(uuid: "not-a-uuid", major: "1", minor: "2"),
            "UUID 须为 32 位十六进制字符，或 8-4-4-4-12 格式（连字符位置固定），可含大小写"
        )
        XCTAssertEqual(BeaconIdentity.validate(uuid: uuid, major: "", minor: "2"), "请输入 Major")
        XCTAssertEqual(BeaconIdentity.validate(uuid: uuid, major: "65536", minor: "2"), "Major 须为 0–65535 的整数")
        XCTAssertEqual(BeaconIdentity.validate(uuid: uuid, major: "1", minor: ""), "请输入 Minor")
        XCTAssertEqual(BeaconIdentity.validate(uuid: uuid, major: "1", minor: "12a"), "Minor 须为 0–65535 的整数")
        XCTAssertNil(BeaconIdentity.validate(uuid: uuid, major: "0", minor: "65535"))
        XCTAssertNil(BeaconIdentity.validate(uuid: "D6F98894-6EFB-4826-8E17-F7DD7152327A", major: "7", minor: "9"))
        XCTAssertEqual(BeaconIdentity.normalize(uuid: uuid), "d6f98894-6efb-4826-8e17-f7dd7152327a")
    }

    func testEnableEligibilityMatrix() {
        let owner = ProjectionIdentity(vin: "ABC12345678901234", ssoId: "user", identityEpoch: "first")
        let otherVehicle = ProjectionIdentity(vin: "XYZ12345678901234", ssoId: "user", identityEpoch: "first")
        let otherEpoch = ProjectionIdentity(vin: "ABC12345678901234", ssoId: "user", identityEpoch: "second")
        let beacon = BeaconIdentity(uuid: uuid, major: 7, minor: 9)!
        let binding = BeaconBinding(beacon: beacon, owner: owner, generation: "gen", enabledAtMs: 1)
        XCTAssertTrue(BeaconEnableEligibility.allowsToggleOn(canControl: true, identity: owner, binding: binding))
        XCTAssertFalse(BeaconEnableEligibility.allowsToggleOn(canControl: false, identity: owner, binding: binding))
        XCTAssertFalse(BeaconEnableEligibility.allowsToggleOn(canControl: true, identity: nil, binding: binding))
        XCTAssertFalse(BeaconEnableEligibility.allowsToggleOn(canControl: true, identity: owner, binding: nil))
        XCTAssertFalse(BeaconEnableEligibility.allowsToggleOn(canControl: true, identity: otherVehicle, binding: binding))
        XCTAssertFalse(BeaconEnableEligibility.allowsToggleOn(canControl: true, identity: otherEpoch, binding: binding))
    }

    func testMonitoringRequiresAlwaysAuthorization() {
        let whenInUse = BeaconMonitorPlan.resolve(
            enabled: true, bindingMatches: true, authorization: .whenInUse,
            conditionPresent: false, eventsRunning: false
        )
        XCTAssertTrue(whenInUse.createSession)
        XCTAssertFalse(whenInUse.addCondition)
        XCTAssertFalse(whenInUse.startEvents)

        let always = BeaconMonitorPlan.resolve(
            enabled: true, bindingMatches: true, authorization: .always,
            conditionPresent: false, eventsRunning: false
        )
        XCTAssertTrue(always.addCondition)
        XCTAssertTrue(always.startEvents)

        let revoked = BeaconMonitorPlan.resolve(
            enabled: true, bindingMatches: true, authorization: .always,
            conditionPresent: true, eventsRunning: true
        )
        let off = BeaconMonitorPlan.resolve(
            enabled: false, bindingMatches: true, authorization: .always,
            conditionPresent: true, eventsRunning: true
        )
        XCTAssertTrue(revoked.createSession)
        XCTAssertTrue(off.invalidateSession)
        XCTAssertTrue(off.removeCondition)
        XCTAssertTrue(off.stopEvents)
    }

    func testHistoryOriginLabelsIncludeBeacon() {
        XCTAssertEqual(OperationOriginLabel.text(.beacon), "自动信标")
        XCTAssertEqual(OperationOriginLabel.text(.app), "主 App")
        XCTAssertEqual(OperationOriginLabel.text(.widget), "小组件")
        XCTAssertEqual(OperationOriginLabel.text(nil), "来源未知")
    }

    func testBeaconTextMappings() {
        XCTAssertEqual(BeaconText.authorization(.always), "始终允许")
        XCTAssertEqual(BeaconText.authorization(.whenInUse), "使用期间（后台不会自动拉起）")
        XCTAssertEqual(BeaconText.authorization(.globallyDenied), "系统定位已关闭")
        XCTAssertEqual(BeaconText.monitoring(.inactive), "不可用")
        XCTAssertEqual(BeaconText.monitoring(.disabled), "已关闭")
        XCTAssertEqual(BeaconText.monitoring(.awaitingPermission), "等待始终允许定位")
        XCTAssertEqual(BeaconText.monitoring(.registered), "已注册")
        XCTAssertEqual(BeaconText.monitoring(.failed), "监控未注册")
        XCTAssertEqual(BeaconText.direction(.enter), "进入")
        XCTAssertEqual(BeaconText.direction(.exit), "离开")
        XCTAssertEqual(BeaconText.outcome("accepted"), "已受理")
        XCTAssertEqual(BeaconText.outcome("rejected"), "未获受理")
        XCTAssertEqual(BeaconText.outcome("unknown"), "结果未知")
        XCTAssertEqual(BeaconText.outcome("busy"), "资源占用，未发送")
        XCTAssertEqual(BeaconText.outcome("cancelled"), "未发送")
        XCTAssertEqual(BeaconText.outcome("lockPending"), "闭锁待补发")
        XCTAssertEqual(BeaconText.outcome("unlockPending"), "解锁待补发")
        XCTAssertEqual(BeaconText.outcome("lockDeferredResolved"), "补发闭锁完成")
        XCTAssertEqual(BeaconText.outcome("lockDeferredDropped"), "补发动作已放弃")
        XCTAssertEqual(BeaconText.outcome("pendingReplayed"), "补发待执行动作")
        XCTAssertEqual(BeaconText.outcome("pendingExpired"), "待执行动作已过期")
        XCTAssertEqual(BeaconText.outcome("pendingDropped"), "待执行动作已放弃")
        XCTAssertEqual(BeaconText.outcome("confirmRead"), "已核对车况")
        XCTAssertEqual(BeaconText.outcome("flap"), "边界抖动已忽略")
        XCTAssertEqual(BeaconText.outcome("streamAdopted"), "已校准边界基线")
        XCTAssertEqual(BeaconText.outcome("deadline"), "超时")
        XCTAssertEqual(BeaconText.outcome("custom"), "custom")
    }
}
