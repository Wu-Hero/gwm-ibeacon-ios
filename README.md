# GWM iOS 26 原生重构

iOS 26+ SwiftUI 主 App + WidgetKit 扩展，用于替换原 Flutter 界面。

当前为 **P0 工程骨架**：App 三个 Tab 占位、Widget 扩展与原地 AppIntent 占位、App Group entitlements、GitHub Actions 未签名 IPA 构建。

## 构建

仓库为公开仓库，构建在 GitHub Actions 的 macOS runner 上完成：

1. 推送 `main` 或在 Actions 中手动运行 `Build iOS IPA`。
2. 工作流会校验 runner 具备 iOS 26 SDK、安装 XcodeGen、生成工程并归档未签名 IPA。
3. 产物 `gwm-ibeacon-ios-unsigned`（含 `SHA256SUMS.txt`）从 Actions Artifacts 下载。

## 自签名

本仓库不提供企业证书签名包。使用者需要：

1. 自备 Apple Developer 账号（App Group 与 Widget 扩展需要付费账号能力）。
2. 在各自 Team 下注册：

   - App ID `com.gwm.ibeacon`
   - Widget App ID `com.gwm.ibeacon.CarKeyWidget`
   - App Group `group.com.gwm.ibeacon`

3. 用自己的证书与 provisioning profile 对未签名 IPA 或源码构建重新签名后安装。

## 说明

- 仓库不含任何账号令牌、`securityPwd` 密文、`APP_KEY`、`AUTH_SECRET` 或 `deviceToken`。
- P0 仅验证工程、Widget 扩展与 CI 出包链路；业务页面、登录、TAP/TSP 接口、App Group 数据流在后续阶段接入。
- 详细设计见内部文档（不随本仓库分发）。

## 构建验证

- 2026-12-11：`Build iOS IPA` 运行 `48789074717` 成功。
- 产物：`GwmIbeacon-unsigned.ipa`，23,475 字节。
- SHA-256：`2eed45df9b53888876ef0fca847ac2e8a0358983b38c7b635f3037351ecd13a5`。
- 已验证 App 与 Widget 均为 arm64、最低 iOS 26.0、含 AppIntents 元数据且未签名；签名安装与真机行为尚未验证。
