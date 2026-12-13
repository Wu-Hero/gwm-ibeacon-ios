# GWMShared 接入与验证

App 与 Widget 各自创建一个 `VehicleService`，共用同一个 App Group 目录和设备标识。服务构造时显式注入传输、账号配置和业务配置。测试使用临时目录、`MockTransport` 和合成数据，示例见 `Tests/GWMKitTests/VehicleServiceTests.swift`。

## 首次使用与恢复

```swift
import GWMCore
import GWMKit

func firstRead(_ service: VehicleService, phone: String, code: String, deviceToken: String) async throws -> VehicleChoices {
    let choices = try await service.login(phone: phone, code: code, deviceToken: deviceToken)
    if choices.selected != nil {
        _ = try await service.refresh()
    }
    return choices
}

func choose(_ service: VehicleService, from choices: VehicleChoices, vin: String) async throws -> WidgetProjection {
    _ = try await service.select(vin: vin, from: choices)
    return try await service.refresh()
}
```

- 获取短信码使用 `requestCode(phone:)`。账号交换成功后才建立新会话，初始 VIN 为空。只有一辆有效车或唯一默认车时自动选车。已有有效选择时，刷新列表保留该选择。
- `vehicles.isEmpty` 表示明确的空列表。有多个候选且 `selected == nil` 时展示选择器。请求失败或列表格式错误会抛错。若已完成登录，可用 `loadVehicles()` 重查。切车后旧列表失效。
- 冷启动调用 `restore()` 获取 `.signedOut`、`.needsVehicle` 或 `.ready(identity)`。`ready` 表示已有车辆身份，后续网络操作仍会校验凭证。退出时等待 `signOut()` 正常返回再报告成功。

## 模拟控车与确认

以下函数用于注入模拟传输的测试服务。调用方从当前页面或投影取得 `identity`，每次用户操作仅创建一次 `VehicleOperation`。同一事件被多个入口投递时，传递同一操作值。两个独立点击会产生不同的 UUID。

```swift
func simulatedAction(_ service: VehicleService, identity: ProjectionIdentity) async throws -> CommandOutcome {
    let action = try service.operation(.lock, for: identity, source: .widget)
    return try await service.execute(action)
}
```

| 调用或字段 | 使用约定 |
| --- | --- |
| `execute(_:)` | 只返回发送结果。`.accepted` 表示网关受理。`.unknown` 表示可能已经发送，禁止自动补发。`.busy` 和 `.cancelled` 不会再次发送。 |
| `ProjectionStore.load()` | 仅在本地读取当前身份的账本并恢复投影。读取时会处理过期操作。 |
| `projection()`、`restore()` | 到达 `nextConfirmationAtMs` 时可领取一次只读回查。默认回执后 3 秒到期，单次请求超时上限 8 秒，受剩余窗口限制。多个入口共享领取记录。 |
| `refresh()` | 正常刷新车况，可继续确认待处理操作。若系统没有在指定时间唤醒扩展，下次读取或恢复再处理。 |
| `doorControl`、`trunkControl` | 分别显示门锁和尾门的阶段。`displayLocked()`、`displayTrunkOpen()` 提供临时显示值。实测值用 `locked`、`trunkOpen` 和各自的采集时间。 |

门锁、尾门在发送后有 60 秒确认窗口。只有同一身份下晚于发送和基线、未超出当前时间且字段明确的采样才能确认已观测到目标。相反的新实测值优先显示。窗口到期仍无证据时显示未确认。寻车、启停仅报告网关结果。进程恢复只读车况，禁止重放历史操作。

## 验证范围

本次 Windows 静态检查以 `ca8ecef` 为基线。51 个 Swift 文件通过语法解析，`git diff --check` 通过。七种指令的报文构造和网关代码与基线一致。基线的 72 个测试方法中，71 个保留原名，1 个调整为验证网关受理后仍待车况确认，新增 40 个，共 112 个。当前环境缺少 Swift 和 Xcode，尚未进行类型检查、执行 XCTest 或归档 IPA。

在装有 Apple 工具链的 macOS 环境从仓库根目录运行 `swift test --package-path Packages/GWMShared`。重点核对 `SharedSessionTests`、`VehicleServiceTests`、`CommandConcurrencyTests`、`CommandReconcilerTests` 和 `StorageTests`。这些测试使用同进程的独立服务实例共享临时目录，覆盖续期竞争、退出、写入故障、延迟确认、缓存重建及脱敏诊断。

后续接入时需在 `project.yml` 为 Widget 添加共享模块依赖，替换 App 和 Widget 占位入口，并利用 `nextConfirmationAtMs` 和到期时间安排后续读取。真实双进程、扩展退出和主 App 未启动场景需在签名后的 Apple 环境单独验证。归档与未签名 IPA 结构检查沿用仓库现有的 `build-ios.yml` 工作流。
