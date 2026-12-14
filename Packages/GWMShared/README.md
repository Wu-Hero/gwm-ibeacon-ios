# GWMShared 接入与验证

主 App 通过 `AppBootstrap.application(protectedDataAvailable:)` 取得本地观测、登录诊断和可用的联网运行时。Widget 使用 `AppBootstrap.live(.widget)`。没有业务参数时主 App 仍可读取本机状态和退出，禁止创建带虚假凭证的网络客户端。测试使用临时目录、模拟传输、可控时钟和合成数据。

## 七项运行参数与首次安装

仓库中的 [Shared.xcconfig](../../Config/Shared.xcconfig) 保留空的服务配置。本机使用 Git 忽略的 `Config/Secrets.local.xcconfig`，CI 仅在归档时从同名仓库 Actions Secrets 注入下表七项。主 App 使用七项，Widget 只接收两项业务配置和一项车控配置。IPA 中的字段可被读取。请仅使用服务方授权的配置，并限制安装包的接收范围。

| 配置及 Secret 名称 | 用途 | 缺少该项时的影响 |
| --- | --- | --- |
| `GWM_ACCOUNT_SECRET32` | 账号网关的第一项固定签名参数 | 不能发码、短信登录或拉取车辆列表 |
| `GWM_ACCOUNT_SECRET36` | 账号网关的第二项固定签名参数 | 同上 |
| `GWM_ACCOUNT_PASSWORD` | 账号服务的固定报文加解密参数，独立于用户密码 | 账号客户端不可用 |
| `GWM_DEVICE_TOKEN` | 提交验证码登录时携带的设备令牌 | 可单独发码，不能提交登录 |
| `GWM_APP_KEY` | 业务网关固定应用标识，用于登录换票、车况和控制请求 | 无法完成登录换票或使用车辆服务 |
| `GWM_AUTH_SECRET` | 业务网关固定签名参数 | 同上 |
| `GWM_CONTROL_CREDENTIAL` | 用于申请或更新车控授权的安防凭据 | 手动车控不可用，登录和只读查询单独判断 |

首次安装会在本机生成 `deviceId`，与上述设备令牌相互独立。用户登录后才建立个人会话并同步车辆。应用在确认当前车辆身份后按需取得车控授权。`SERVICE_CHECK=PRESENT` 仅确认包内字段通过检查，短信登录、车况读取与实际车控权限需分别验证。

## 本地车况与迁移

- 主 App 在设备保护允许后才选择存储。系统未提供 App Group 时使用应用私有的 Application Support/VehicleStore。扩展不会进入私有模式。文件、权限或内容异常会终止当前恢复流程。
- App Group 不是配置的常量：App 与扩展各自解析自己和对方的签名 entitlements 与 `embedded.mobileprovision`，按“已有本 App 数据 → 配置组 → 两份签名授权交集 → 两份描述文件授权交集 → 推导名”排序，再由系统容器与写入探针裁决。共享证书只授权描述文件里的组，全部文件写在容器内的 `GwmIbeacon/` 子目录。`application-identifier` 与 bundle 标识不一致不算失败，共享证书下它恒不成立。
- 重签恢复共享空间后，主 App 依次锁住私有和共享目录。迁移标记阻止并发读取未验证数据。安装标识、账号代次、会话、未结操作、发送时间、图片及历史完成校验和写后回读才清理原件。冲突时保留两份，暂停操作。登录或退出凭据不从历史和诊断重建。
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

- 主 App 先检查 `ApplicationAccess.canRequestCode`，用户点击后调用 `ApplicationAccess.requestCode(phone:)`。`runtime.canLogin` 另行检查完成登录所需的配置。账号换票成功后才建立新会话，初始 VIN 为空。只有一辆有效车或唯一默认车时自动选车。已有有效选择时，刷新列表保留该选择。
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

## 车控与本机资源

- 空调、座椅、车窗共用原有执行器。左前、右后和双窗支持关闭与通风，历史账本仍可解码其他窗位的旧记录。座椅加热与通风共享座位，双窗与任一对应单窗互斥。状态缺失或过期时，手动明确目标按操作依赖判断，组件继续校验采样时效。发动机方向从同一身份的受理记录和更新的有效观测派生，不写回实测字段。
- `service.parkingInfo(for:)` 在读取前后核验当前身份。车辆页与相册合并同一车辆的在途查询，成功缓存 180 秒，自动查询失败后等待 60 秒。图片仅在打开相册后下载，不附带账号网关凭证。图片和历史记录按账号与车辆隔离。
- `runtime.history(for:)` 以操作 ID 合并可归属的记录。`runtime.diagnostics(for:)` 分别汇总传输层请求和车况业务结果。导出只含白名单字段，排除业务正文、账号、位置、车位号和操作标识。切车后拒绝旧页面的查询。

## 验证

在 Mac 的仓库根目录运行 `swift test --package-path Packages/GWMShared`。入口测试在 Xcode 的 `GwmIbeacon` 方案中选 iOS 26 模拟器执行。CI 通过 `tools/verify_tests.py` 核对源码声明和逐项通过记录。独立服务实例共享隔离目录的测试覆盖迁移、竞态、延迟回查、时间预算和重复投递。真实扩展挂起、认证和进程隔离见[真机清单](../../README.md)。
