# GWMShared 接入与验证

主 App 和 Widget 分别通过 `AppBootstrap.live(.app)` 和 `AppBootstrap.live(.widget)` 获得 `VehicleRuntime`。两端共用 App Group、安装标识和同一份车辆主状态。测试使用临时目录、模拟传输、可控时钟和合成数据。

## 本地车况与迁移

- 主 App 持锁读取 `command-ledger.json`，转换为 `vehicle-state.json` 并回读验证。v2 记录保留身份、时间和操作证据。无归属的 v1 记录隔离。迁移中断后相同副本可继续清理，内容冲突时保留两份文件并暂停控制。
- `runtime.observations.current()` 读取当前会话、车型、实测数据和操作摘要，不发网络请求。`runtime.polling` 在车辆和车控页启动，结束一次读取后等待 1 秒，低电量至少 10 秒。连续失败三次或 HTTP 429 后逐步退避至 30 秒。手动刷新最多排队一次。
- 车端采样时间和本机请求时间分开保存。状态超过 5 分钟标记过期。尾门、哨兵分别检查自己的采样时间。逆编码写入复查身份与成对坐标，位置改变时旧地址失效。
- `runtime.widgetSnapshot(allowDueReadback: false)` 只读本地。真实时间线允许在确认到期时与前台共享一次受限读取。Apple 系统决定实际重绘时机。变更通知不携带车辆数据，前台收到后重新读取当前身份。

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
| `doorControl`、`trunkControl`、`sentinelControl` | 临时目标与资源实测值分离。到期或出现更新的相反采样时以实测为准。 |

界面通过 `runtime.perform(_:for:)` 或经本机认证的 `performWidget` 提交。Widget 不传 VIN 或凭证，按按钮 ID 和当前车辆的状态核对方向。操作预算从点击开始共 60 秒，包含续期和排队。两端共用 3 秒发送间隔，门锁、尾门和哨兵分别占用资源。只有同一身份且采样晚于发送与基线的匹配实测才能确认。寻车和发动机启停只报告网关结果。

## 验证

在 Mac 的仓库根目录运行 `swift test --package-path Packages/GWMShared`。入口测试在 Xcode 的 `GwmIbeacon` 方案中选 iOS 26 模拟器执行。CI 通过 `tools/verify_tests.py` 核对源码声明和逐项通过记录。独立服务实例共享隔离目录的测试覆盖迁移、竞态、延迟回查、时间预算和重复投递。真实扩展挂起、认证和进程隔离见[真机清单](../../README.md)。
