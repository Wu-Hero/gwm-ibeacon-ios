# WEY · iOS 26 原生 App 与中号桌面小组件

SwiftUI 主 App 提供手机号短信登录、选车和切车、车况与地图、停车照片、手动车控、图片管理、使用记录和运行诊断。中号 Widget 共享当前车辆的车况与图片，提供解锁、闭锁、寻车、后备箱、哨兵五个原地操作。卡片链接只打开车辆页。

## 先确认这个安装包能做什么

每次通过发布检查的构建只生成一份未签名 IPA。先看 `evidence/release-check.txt`。自签会改变签名及权限，无法补齐缺失的服务参数。

| 检查结果 | 可验证范围 |
| --- | --- |
| `SERVICE_CHECK=INCOMPLETE` | 服务字段缺失、格式不符或两端配置不一致。发布工作流停止，不上传 IPA。 |
| `SERVICE_CHECK=PRESENT` | 安装包中的七项配置已通过字段检查。短信登录、本人车辆数据、车型支持和实际回执仍需真机验证。 |

[Shared.xcconfig](Config/Shared.xcconfig) 中的服务默认值为空。主 App 分别检查发码与提交登录的条件。账号、会话和车辆信息在用户登录后获取。请勿将个人会话、短信验证码、VIN、车控密码或开发账号文件打包。**拿到 IPA 的人可以读取内嵌配置**，请妥善保管。

本地构建时，把 [Secrets.example.xcconfig](Config/Secrets.example.xcconfig) 复制为 Git 忽略的 `Config/Secrets.local.xcconfig`，逐项填写获授权的服务参数。CI 使用 [同名的七项仓库 Actions Secrets](Packages/GWMShared/README.md#七项运行参数与首次安装)。密钥只在归档步骤使用，结束时删除临时覆盖文件。

## 自签与首次打开

1. 已收到解密后的 IPA 时，在交付目录执行 `shasum -a 256 -c SHA256SUMS.txt`。若直接从 Actions 下载，先按下方“构建和回归”一节解密。签名前可用源码仓库中的 `python3 tools/verify_ipa.py --release <IPA路径>` 复核结构和服务配置。省略 `--release` 仅适用于服务配置为空的测试包。
2. 用自己的证书、匹配的描述文件及同一开发团队先签扩展，再签主 App。保留扩展和 App Group。若签名工具修改标识，核对主 App、扩展的共享标识与两个描述文件的权限。
3. 在 iOS 26 或更新版本的 iPhone 安装，先启动主 App。首次运行会创建安装标识，无会话时进入短信登录。有有效会话时展示已选车辆的缓存或车辆选择页。多辆车且没有唯一默认车时需明确选择。车辆列表失败可直接重查，无需重复短信验证。
4. 打开“设置 → 桌面小组件”查看共享状态。若签名没有提供可用的 App Group，主 App 使用独立存储，桌面组件不可操作。恢复相同共享容器后先打开主 App 完成迁移。发现账号冲突、数据损坏或设备保护错误时请保留数据，解锁设备后重试。

| 目标 | 默认标识 |
| --- | --- |
| 主 App | `com.gwm.ibeacon` |
| Widget | `com.gwm.ibeacon.CarKeyWidget` |
| App Group | `group.com.gwm.ibeacon` |

## 功能与限制

- 在车辆页查看采样时间、实测车况和停车位置。轻点地址可查看位置上报时间及车锁状态。位置满 5 分钟显示过期，缺少坐标时隐藏旧地址。停车照片按需查询。环视区暂未接入实时视频。
- 车控页支持空调、分座加热与通风、车窗通风与关闭。空调时长初始为 15 分钟，支持车辆默认、10、15 和 30 分钟。升温、降温分别选择 28℃ 和 18℃。关闭或状态未知时调整温度只保留草稿。具体执行结果取决于车型和实测数据。
- 发动机启停需在主 App 二次确认。网关受理后还需核对实际车况。结果未知不会自动重发。未经用户触发，页面恢复和导航不发起车控。
- 设置页可分别替换车辆图片与定位图标，单个文件上限 2 MB。操作历史按当前账号和车辆隔离，清理历史不会清除在途操作。诊断页统计最近一小时实际请求、HTTP 限流及耗时，支持导出最近 24 小时内的脱敏记录。诊断存储上限 20 MB。
- 当前范围不包含 iBeacon 自动解闭锁及用车分析。

## 构建和回归

在装有 iOS 26 SDK 与 XcodeGen 的 Mac 上运行 `xcodegen generate`，选择 `GwmIbeacon` 方案。本地覆盖文件仅供本地构建。CI 在干净检出中先检查公开配置，使用合成数据运行 Swift 6 共享测试和 iPhone 模拟器入口测试，逐项核对用例并收集截图。[Build iOS IPA](.github/workflows/build-ios.yml) 在 `main` 更新后运行，归档前检查七项配置。发布需通过 `--release` 严格校验，并复核下载产物的 SHA-256 和源码树。

仓库公开，Actions 的 `gwm-ibeacon-ios-unsigned` 只上传加密的 IPA 和回归证据。仓库变量 `IPA_RECIPIENT_CERT` 存放接收方的 PEM 格式 RSA 公钥证书。对应私钥仅保存在接收方本地，和 Apple 签名证书相互独立。更换接收方时要同步更新该变量并重新构建。请保管好旧私钥，旧产物仍需它解密。

构建维护者从 Actions 下载并解压成功运行的产物，确认 `evidence/build.txt` 中的提交和运行编号。使用 OpenSSL 3，在解压目录内执行以下命令。`SOURCE_DIR` 指向源码仓库根目录，`KEY_DIR` 指向本机收件证书和私钥所在目录（本项目为 `.local/ios-delivery`）。校验通过后，只将单份 IPA 和对应校验和交给授权接收者。

```bash
set -eu
shasum -a 256 -c SHA256SUMS.txt
openssl cms -decrypt -binary -inform DER -in GwmIbeacon-unsigned.ipa.cms \
  -recip "$KEY_DIR/recipient.crt" -inkey "$KEY_DIR/recipient.key" -out GwmIbeacon-unsigned.ipa
shasum -a 256 -c evidence/IPA-SHA256.txt
python3 "$SOURCE_DIR/tools/verify_ipa.py" --release GwmIbeacon-unsigned.ipa
```

## 签名真机验收清单

- [ ] 安装后首次打开出现登录页。用本人手机号获取验证码、登录、选车并核实首份实时车况。退出后重登，切换账号时不显示上一辆车的数据。
- [ ] 验证独立模式、共享权限恢复后的一次性迁移、首次解锁前的数据保护和冲突提示。
- [ ] 主 App 未运行时读取中号组件。锁屏操作要求本机认证，取消认证后零请求。切车后旧组件不执行操作。
- [ ] 通过隔离传输核对并发点击、挂起、扩展终止、回执丢失和延迟回查次数。记录每项受支持车控的真机实测结果。
- [ ] 验证地图与地址、停车照片、图片替换及恢复、断网、低电量、前后台切换、深浅色、大字体、VoiceOver 和隐私遮蔽。
