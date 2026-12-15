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
- `vehicle-state.json` 按账号、会话代次和车辆隔离，分别保存逐项实测及车端采样时间、手机最近一次实际查车尝试的时间和结果、操作目标与回执。新增字段可选，旧文件缺值时不推断请求时间或车辆状态。
- 部分响应只更新实际返回的有效字段。重复采样保留原时间，乱序响应不覆盖更新值，缺失或未来时间不能让旧值变新。整车时间更新后仍标明沿用历史值的项目或分组，无可信值才显示未知。逆编码写入复查身份与成对坐标，位置改变时旧地址失效，定位明确关闭时清除旧位置。
- 满 5 分钟显示“上次上报”和原采样时间。查询失败且有历史时另提示“刷新失败，显示上次车况”。`stale` 只影响时效提示。采样变旧、重复或查询失败均不单独限制手动车控，也不能作为执行确认。

## 小组件读取与独立查车

| 入口 | 读取范围 |
| --- | --- |
| `runtime.widgetSnapshot(allowDueReadback: false)` | 仅读本地。普通展示快照、图库和设置预览以及未来展示节点均不联网。预览保留隐私遮蔽，不绑定真实操作。 |
| `runtime.widgetSnapshot(allowDueReadback: true)` | 允许在读取本地时处理已到期的车控确认。`widgetSnapshot(allowDueReadback:)` 两种调用均不做例行补查。 |
| 真实 `getTimeline` → `readForWidgetProvider(timeline:)` | 唯一允许小组件例行补查的入口。已有到期确认时不另发补查，每轮合计最多一次 `getLastStatus`。 |

- 同一身份和车辆每 15 分钟最多例行补查一次。首次未查可直接补查，此后从最近一次实际查车尝试起算。前台查车、组件查询、操作回查均计入，失败和重复旧采样也计时。读缓存和复用在途请求不另计。到期确认优先，不受 15 分钟间隔限制，一份响应可同时更新车况和核对操作。
- 同一短事务内复核身份、检查查询占用与间隔、登记请求，锁外等待网络。App 与多个小组件并发时复用已有查询结果或读取缓存。组件只用现有有效查询授权，单次上限 8 秒且受剩余执行时间限制。无可用授权、超时、限流或中断时保留同一身份的历史，等下次调度，不申请车控授权、不发指令、不循环重试。
- 切车、退出或授权环境改变时重新核验，丢弃失效响应，不回显前车缓存。提交后只通知前台重读，通知不带车辆数据。App 按 1 秒窗口合并桌面更新，退后台前提交。历史提示、失败与恢复、按钮可用性等变化才触发同步，重复结果和单纯请求时间变化不触发相互刷新。
- App 无需常驻。常规重载按 15 分钟申请，实际唤醒和重绘由 iOS 调度，可能延迟或中断。“小组件已连通”只表示扩展读取过共享数据，车况时效看车端采样时间。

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
| `projection()`、`restore()` | 到达 `nextConfirmationAtMs` 时可领取一次只读回查。默认受理后约 3 秒申请，单次上限 8 秒，受剩余窗口限制。多个入口共享领取记录。 |
| `refresh()` | 正常刷新车况，可继续确认待处理操作。若系统没有在指定时间唤醒扩展，下次读取或恢复再处理。 |
| `doorControl`、`trunkControl`、`sentinelControl` | 临时目标与资源实测值分离。到期或出现更新的相反采样时以实测为准。 |

界面通过 `runtime.perform(_:for:)` 或经本机认证的 `performWidget` 提交。Widget 不传 VIN 或凭证，按按钮 ID 核对车辆绑定与所见方向。已登录、已选车且共享身份核验通过时，即使没有历史投影也可核验首次点按。空卡显示“暂无车况”和数据占位，保留五个按钮，具备车控权限时仅解锁、闭锁、寻车三项可用，不写入虚假测量。未登录、未选车、共享空间异常、身份不符和车控未配置分别处理。

两端在生成按钮、点按、排队和发送前统一检查身份、授权、操作白名单、参数及资源冲突。固定本次目标，记录操作依赖字段的变化。发送前已知相关字段变化，即使随后恢复也取消并更新显示，不自动反向发送。同值新采样、无关变化或跨过 5 分钟不取消。交给网络后不能视作已撤回。

操作预算从点击开始共 60 秒，包含续期和排队。两端共用 3 秒发送间隔，同资源互斥，一次点击最多发送一次。可核对的操作只接受同一身份下晚于发送和基线、且相关字段匹配的车端采样。新实测相反时撤下临时目标，超时保留未确认结果并回到上次实测或未知。寻车和发动机启停只报告网关结果，受理不等于车辆已执行。

## 车控与本机资源

- 解锁和闭锁共用门锁资源，寻车无状态，均按明确目标提交。后备箱、哨兵分别占用资源，各用单按钮按最后已知值标明“开”或“关”，直接提交所见方向，不强制先查车。对应字段确实未知时 App 点按只刷新，组件提示打开 App，刷新后需重新点按。
- 空调、净化、方向盘加热、座椅和车窗保留最近有效读数。空调最后已知为开时，松开温度滑杆或点按升降温预设各提交一次调温。关闭或未知时只保存草稿，刷新、恢复前台或以后开空调均不补发。清洁和除霜保留空调依赖，除霜缺少另一侧状态时不猜值，不自动开空调或发送关联指令。
- 空调、座椅、车窗共用原有执行器。座椅加热与通风共享座位，历史高亮档可重新明确选择。左前、右后和双窗支持关闭与通风，双窗与任一对应单窗互斥，历史账本仍可解码其他窗位的旧记录。
- 发动机显示最后上报值和时间。启动和熄火均须二次确认，启动固定 30 分钟。按同一身份的有效受理窗口和更新的实测确定方向。历史运行记录不延长窗口，受理目标不写回或覆盖实测。
- `service.parkingInfo(for:)` 在读取前后核验当前身份。车辆页与相册合并同一车辆的在途查询，成功缓存 180 秒，自动查询失败后等待 60 秒。图片仅在打开相册后下载，不附带账号网关凭证。图片和历史记录按账号与车辆隔离。
- `runtime.history(for:)` 以操作 ID 合并可归属的记录。`runtime.diagnostics(for:)` 分别汇总传输层请求和车况业务结果，区分 App 查车、组件例行补查和车控确认，记录请求时间、采样年龄、是否重复及失败原因。复用请求不重复计数。导出只含白名单字段，排除原报文、身份信息、位置、车位号和操作标识。切车后拒绝旧页面的查询。

## 验证

在 Mac 的仓库根目录运行 `swift test --package-path Packages/GWMShared`。入口测试在 Xcode 的 `GwmIbeacon` 方案中选 iOS 26 模拟器执行。CI 通过 `tools/verify_tests.py` 核对源码声明和逐项通过记录。独立服务实例共享隔离目录的测试覆盖迁移、竞态、延迟回查、时间预算和重复投递。真实扩展挂起、认证和进程隔离见[真机清单](../../README.md)。

使用合成车况、可控时钟和模拟传输核对以下边界。

- `GWMKitTests` 核对 299 秒、300 秒、1 小时、24 小时及多日停车，覆盖部分、乱序、重复、缺失或未来时间和查询失败。已有值不丢，旧采样不确认，更新的相反值撤下目标，60 秒超时零重发。
- 统计真实发起的模拟请求。首次及满 15 分钟可补查，间隔内即使上次失败也不补查。App 同步刷新、多组件竞争、确认同时到期时每轮最多一次查车。无授权、超时、限流和中断不触发重试或车控，复用不增加诊断计数。
- `EntryTests` 对照 App 与中号组件的无历史、历史、单项未知、失败与恢复截图，检查深浅色、大字体、VoiceOver 和隐私遮蔽。核对三项与五项可用的条件、方向变化后恢复零发送、调温一次与草稿零补发、取消认证及旧卡重复投递。预览和未来节点零联网。
