---
kind: configuration_system
name: 基于 UserDefaults + Keychain 的本地配置系统
category: configuration_system
scope:
    - '**'
source_files:
    - jj-type/Core/SettingsStore.swift
    - jj-type/Core/KeychainStore.swift
    - jj-type/NetWatch/NetWatchConfig.swift
    - jj-type/Info.plist
    - jj-type/Core/LaunchAtLoginService.swift
    - jj-type/Settings/SettingsWindowController.swift
---

## 1. 采用的方案

JJType 没有引入第三方配置框架，而是使用 macOS 原生能力组合实现：
- **用户偏好**：`UserDefaults.standard`（对应 `~/Library/Preferences/com.aigens.jj-type.plist`）。
- **敏感凭据**：Security 框架钥匙串（Keychain），通过 `KeychainStore` 封装。
- **应用元数据**：`Info.plist`（bundle 标识、权限描述、`LSUIElement` 等）。
- **系统级开关**：`SMAppService`（开机自启）、TCC 权限（辅助功能/自动化/位置）。

没有 `.env`、`.yaml`、`.toml`、`application.properties` 或外部 JSON 配置文件；所有运行时配置均落地到上述三处。构建期变量（如 `MARKETING_VERSION`、`CURRENT_PROJECT_VERSION`）由 Xcode 在编译时注入 `Info.plist`，不属于运行时配置层。

## 2. 关键文件

| 文件 | 职责 |
|---|---|
| `jj-type/Core/SettingsStore.swift` | 唯一集中式设置门面：定义全部 key 常量、读写 `UserDefaults`、触发变更回调 |
| `jj-type/Core/KeychainStore.swift` | 钥匙串封装：AI provider API Key、NetWatch Wi-Fi 密码 |
| `jj-type/NetWatch/NetWatchConfig.swift` | NetWatch 配置的 Codable 模型 + 默认值 + 范围钳制 + 向后兼容解码 |
| `jj-type/Info.plist` | Bundle 元数据与 TCC usage description |
| `jj-type/Core/LaunchAtLoginService.swift` | 开机自启状态（以系统为单一事实来源，不镜像到 UserDefaults） |
| `jj-type/Settings/SettingsWindowController.swift` | 设置 UI 页面目录（通用/AI/快捷键/快捷启动/终端/截图/录屏/下载器/划词动作/输入法/网络守护/保险箱/共享） |
| `jj-type/Settings/Theme.swift` | 设计系统（非运行时配置，但统一了设置页视觉） |

## 3. 架构与约定

### 3.1 分层存储策略
- **普通配置** → `UserDefaults`，key 统一以 `jjtype.` 前缀集中在 `SettingsStore.Key` 枚举中（如 `jjtype.providers`、`jjtype.hotkey.translate`、`jjtype.capture.saveDirectory`）。键名是唯一的字符串常量，避免散落的魔法字符串。
- **敏感凭据** → 钥匙串，服务名按用途拆分：`com.aigens.jj-type.provider`（AI provider API Key）、`com.aigens.jj-type.netwatch`（Wi-Fi 密码）。访问级别固定为 `kSecAttrAccessibleAfterFirstUnlock`。
- **系统状态** → 直接查询 `SMAppService.mainApp.status` / TCC，不在本地做镜像副本（见 `LaunchAtLoginService` 注释："The system status is the single source of truth — a UserDefaults mirror would drift"）。

### 3.2 配置对象的生命周期
- 复杂结构体（`ProviderConfig`、`LaunchItem`、`Vault`、`QuickAction`、`NetWatchConfig`）通过 `Codable` 序列化为 `Data` 存入 `UserDefaults.data(forKey:)`。
- 每个集合类都有对应的 `persistXxx()` 私有方法，写入后触发 `onProvidersChanged` / `onHotkeyChanged` / `onLaunchItemsChanged` / `onVaultsChanged` 闭包回调，供菜单/窗口重建。
- 热键属性（如 `translateHotkey`）在 setter 中调用 `saveHotkey` 并立即触发 `onHotkeyChanged?()`，保证 HotkeyManager 实时重注册。

### 3.3 默认值与容错
- 读取路径一律提供回退：`defaults.object(forKey:) == nil ? true : defaults.bool(...)`（如 `selectionBarEnabled`、`keepAwakeAllowsDisplaySleep`、`recordingShowsCursor`）。
- 类型转换失败时返回硬编码默认值：`CaptureFormat` 缺省 `.png`、`RecordingQuality` 缺省 `.medium`、`RecordingCodec` 缺省 `.hevc`、`gifFrameRate` 缺省 30、`gifMaxWidth` 缺省 960、`gifTargetMB` 缺省 0。
- `NetWatchConfig.sanitized()` 对数值字段做 `min(max(...))` 钳制，空 URL 回退到 `default` 中的值，防止 UI 输入导致死循环或禁用冷却。
- `NetWatchConfig.init(from:)` 用 `decodeIfPresent` + fallback 实现向前兼容：旧 build 写出的 plist 缺少新字段时不会抛错。

### 3.4 版本升级与内置项
- `seedBuiltInActions()` 在初始化时把内置 AI 动作（翻译/纠正/润色/改写）合并进持久化列表，缺失的插入到 `CATALOG` 指定位置，已存在的保留用户编辑过的 prompt，避免升级覆盖。
- `activeProviderId` 若指向已删除的 provider 会被清空，保持不变式。

### 3.5 Info.plist 中的权限声明
`NSAppleEventsUsageDescription`、`NSLocalNetworkUsageDescription`、`NSLocationWhenInUseUsageDescription` 三个 key 分别对应 Finder 控制、局域网共享、Wi-Fi SSID 读取三类权限请求文案，是 TCC 权限引导的必要前置。

## 4. 约定与约束

- **键命名约定**：所有 `UserDefaults` key 必须通过 `SettingsStore.Key` 静态常量引用，禁止直接使用字面量字符串（代码中全部遵循该模式）。
- **敏感数据隔离**：API Key 与 Wi-Fi 密码分属不同 `service`，且 `KeychainStore` 注释明确 "Keys are stored ONLY here — never in UserDefaults and never in the repo"。
- **系统状态不镜像**：开机自启状态以 `SMAppService` 为准，不在 `UserDefaults` 保存副本（`LaunchAtLoginService` 注释说明原因）。
- **默认值显式声明**：布尔型默认值通过 `object(forKey:) == nil` 判断而非 `bool(forKey:)`，使「未设置」与 `false` 可区分（`selectionBarEnabled`、`keepAwakeAllowsDisplaySleep`、`recordingShowsCursor`）。
- **数值范围钳制**：所有可调整数参数必须经 `sanitized()` 或 getter 中的白名单校验（如 `recordingFrameRate ∈ {24,30,60}`、`gifFrameRate ∈ {10,15,20}`、`gifMaxWidth ∈ {0,480,640,960,1280}`、`gifTargetMB ∈ {0,2,5,10}`）。
- **向后兼容解码**：新增配置字段时使用 `decodeIfPresent` + `fallback` 模式，保证旧版 build 生成的 plist 仍可加载（`NetWatchConfig` 的实现即为此模式的样板）。
- **删除语义**：删除 provider/vault/launch item 时只移除记录，不删除底层资源（vault 的加密映像、provider 的 Keychain 条目除外——`deleteProvider` 会同步清理 Keychain）。
- **无外部配置文件**：仓库中不存在 `.env`、`.yaml`、`.toml`、`application.properties` 等运行时配置文件；构建期变量仅通过 Xcode 的 `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)` 注入 `Info.plist`。

## 5. 结论

该仓库的配置系统是一个轻量但结构清晰的三层设计：`UserDefaults` 承载普通用户偏好，`KeychainStore` 承载敏感凭据，系统 API（`SMAppService`、TCC）承载不可本地化的系统状态。`SettingsStore` 作为统一门面，配合 `Codable` 模型、默认值回退、范围钳制与向后兼容解码，构成了完整的运行时配置生命周期。