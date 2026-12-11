# API 参考

<cite>
**本文引用的文件**
- [SettingsStore.swift](file://jj-type/Core/SettingsStore.swift)
- [HotkeyManager.swift](file://jj-type/Core/HotkeyManager.swift)
- [AIClient.swift](file://jj-type/Core/AIClient.swift)
- [WindowManager.swift](file://jj-type/Core/WindowManager.swift)
</cite>

## 目录
1. [简介](#简介)
2. [项目结构](#项目结构)
3. [核心组件](#核心组件)
4. [架构总览](#架构总览)
5. [详细组件分析](#详细组件分析)
6. [依赖关系分析](#依赖关系分析)
7. [性能注意事项](#性能注意事项)
8. [故障排查指南](#故障排查指南)
9. [结论](#结论)
10. [附录：集成与最佳实践](#附录集成与最佳实践)

## 简介
本参考文档面向第三方开发者，聚焦 JJType 的四个核心 API：
- SettingsStore：配置管理（提供者、快捷键、截图/录制、选择栏、输入源保持、网络监控、保险库等）
- HotkeyManager：全局快捷键注册、事件分发与冲突处理
- AIClient：OpenAI 兼容聊天补全客户端（非流式、SSE 流式、视觉请求），含错误处理与重试策略
- WindowManager：基于 Accessibility API 的前台窗口平铺（左半屏、右半屏、最大化、居中、下一显示器）

每个 API 均提供参数说明、返回值定义、异常处理与代码示例路径，帮助快速集成。

## 项目结构
JJType 的核心能力集中在 Core 目录，上述四个模块分别承担配置、快捷键、AI 通信与窗口操作职责。它们通过统一的键空间、枚举和回调机制协同工作。

```mermaid
graph TB
subgraph "Core"
SS["SettingsStore<br/>配置存储"]
HM["HotkeyManager<br/>全局快捷键"]
AC["AIClient<br/>AI 客户端"]
WM["WindowManager<br/>窗口平铺"]
end
SS --> HM
SS --> AC
SS --> WM
HM --> WM
```

图表来源
- [SettingsStore.swift:29-128](file://jj-type/Core/SettingsStore.swift#L29-L128)
- [HotkeyManager.swift:122-176](file://jj-type/Core/HotkeyManager.swift#L122-L176)
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [WindowManager.swift:50-107](file://jj-type/Core/WindowManager.swift#L50-L107)

章节来源
- [SettingsStore.swift:1-128](file://jj-type/Core/SettingsStore.swift#L1-L128)
- [HotkeyManager.swift:1-176](file://jj-type/Core/HotkeyManager.swift#L1-L176)
- [AIClient.swift:1-218](file://jj-type/Core/AIClient.swift#L1-L218)
- [WindowManager.swift:1-107](file://jj-type/Core/WindowManager.swift#L1-L107)

## 核心组件
- SettingsStore：以 UserDefaults 为持久化后端，集中管理所有用户设置；暴露属性读写与列表型资源的增删改方法；在变更时触发回调通知菜单或热键系统重建。
- HotkeyManager：基于 Carbon EventHotKey 实现全局快捷键；提供批量注册、冲突返回、主线程回调分发；支持内置动作与动态启动项槽位。
- AIClient：封装 OpenAI 兼容 chat-completions 接口；提供 complete/stream/completeVision 三种入口；统一解码、思考内容恢复、JSON 模式与非 JSON 模式兼容、自动重试与超时控制。
- WindowManager：通过 Accessibility API 读取并修改前台应用焦点窗口的 frame；支持多显示器、可见区域约束与最小尺寸保护。

章节来源
- [SettingsStore.swift:29-128](file://jj-type/Core/SettingsStore.swift#L29-L128)
- [HotkeyManager.swift:122-176](file://jj-type/Core/HotkeyManager.swift#L122-L176)
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [WindowManager.swift:50-107](file://jj-type/Core/WindowManager.swift#L50-L107)

## 架构总览
下图展示四个核心组件之间的交互关系与数据流向：

```mermaid
sequenceDiagram
participant User as "用户"
participant HM as "HotkeyManager"
participant SS as "SettingsStore"
participant AC as "AIClient"
participant WM as "WindowManager"
User->>HM : 按下全局快捷键
HM->>SS : 读取对应快捷键绑定
HM->>HM : 校验冲突并分发给 on* 回调
alt 翻译/纠正/选择栏等
HM-->>AC : 调用 AI 服务complete/stream/vision
AC-->>HM : 返回结果或抛出 AIError
else 窗口平铺
HM-->>WM : 执行 WindowAction
WM-->>HM : 返回是否成功
end
```

图表来源
- [HotkeyManager.swift:188-283](file://jj-type/Core/HotkeyManager.swift#L188-L283)
- [SettingsStore.swift:222-312](file://jj-type/Core/SettingsStore.swift#L222-L312)
- [AIClient.swift:233-291](file://jj-type/Core/AIClient.swift#L233-L291)
- [WindowManager.swift:58-107](file://jj-type/Core/WindowManager.swift#L58-L107)

## 详细组件分析

### SettingsStore：配置管理 API
- 配置项定义
  - 键常量 Key.* 集中定义，涵盖提供者、活跃提供者、各类快捷键、颜色历史、截图/录制选项、选择栏开关、输入法保持、网络监控、启动项、AI 快捷动作、保险库等。
  - 类型安全的属性访问器封装了 UserDefaults 的读写，并提供默认值与范围校验。
- 读写方法与监听机制
  - 列表型资源：providers、launchItems、vaults、aiActions 提供 add/update/delete 方法，并在变更后持久化并触发对应 on*Changed 回调。
  - 快捷键属性：translateHotkey/correctHotkey/captureHotkey/launcherHotkey/clipboardHotkey/colorPickerHotkey/qrCodeHotkey/devToolHotkey/cleanerHotkey/selectionBarHotkey/recordingHotkey/downloaderHotkey/windowLeftHotkey/windowRightHotkey/windowMaximizeHotkey/windowCenterHotkey/windowNextDisplayHotkey 等，写入后触发 onHotkeyChanged。
  - 其他关键属性：activeProviderId、activeProvider、netWatchConfig、recordingOptions、gifOptions、captureSaveDirectory、captureFormat、recordingFrameRate/Quality/Codec、recordingShowsCursor/RevealInFinder/IncludeOwnWindows、recordingDirectory、colorHistory、inputSourceKeeperEnabled/Mode/Target、keepAwakeAllowsDisplaySleep、preferredTerminalRawValue、accessibilityGuidedShown、selectionBarEnabled、selectionBarDirectTranslate。
- 异常处理
  - ProviderError.notFound：更新或删除不存在的提供者。
  - KeychainStore.saveAPIKey 失败会向上抛出 KeychainError（包含 OSStatus），供上层提示真实原因。
- 代码示例路径
  - 添加/更新/删除提供者：[addProvider:484-489](file://jj-type/Core/SettingsStore.swift#L484-L489)、[updateProvider:493-502](file://jj-type/Core/SettingsStore.swift#L493-L502)、[deleteProvider:504-511](file://jj-type/Core/SettingsStore.swift#L504-L511)
  - 设置活跃提供者：[setActiveProvider:513-518](file://jj-type/Core/SettingsStore.swift#L513-L518)
  - 快捷键读写：[translateHotkey:222-225](file://jj-type/Core/SettingsStore.swift#L222-L225) 等
  - 截图/录制配置：[captureSaveDirectory:329-340](file://jj-type/Core/SettingsStore.swift#L329-L340)、[recordingOptions:461-467](file://jj-type/Core/SettingsStore.swift#L461-L467)
  - 选择栏与输入法保持：[selectionBarEnabled:146-153](file://jj-type/Core/SettingsStore.swift#L146-L153)、[inputSourceKeeperEnabled:165-168](file://jj-type/Core/SettingsStore.swift#L165-L168)

```mermaid
classDiagram
class SettingsStore {
+onProvidersChanged()
+onHotkeyChanged()
+onLaunchItemsChanged()
+onVaultsChanged()
+providers : [ProviderConfig]
+activeProviderId : UUID?
+launchItems : [LaunchItem]
+vaults : [Vault]
+aiActions : [QuickAction]
+translateHotkey : Hotkey
+correctHotkey : Hotkey
+captureHotkey : Hotkey
+launcherHotkey : Hotkey
+clipboardHotkey : Hotkey
+colorPickerHotkey : Hotkey
+qrCodeHotkey : Hotkey
+devToolHotkey : Hotkey
+cleanerHotkey : Hotkey
+selectionBarHotkey : Hotkey
+recordingHotkey : Hotkey
+downloaderHotkey : Hotkey
+windowLeftHotkey : Hotkey
+windowRightHotkey : Hotkey
+windowMaximizeHotkey : Hotkey
+windowCenterHotkey : Hotkey
+windowNextDisplayHotkey : Hotkey
+captureSaveDirectory : URL
+captureFormat : CaptureFormat
+recordingFrameRate : Int
+recordingQuality : RecordingQuality
+recordingCodec : RecordingCodec
+recordingShowsCursor : Bool
+recordingRevealInFinder : Bool
+recordingIncludeOwnWindows : Bool
+recordingDirectory : URL?
+gifFrameRate : Int
+gifMaxWidth : Int
+gifTargetMB : Int
+netWatchConfig : NetWatchConfig
+inputSourceKeeperEnabled : Bool
+inputSourceKeeperMode : InputSourceKeeperMode
+inputSourceKeeperTarget : String?
+keepAwakeAllowsDisplaySleep : Bool
+preferredTerminalRawValue : String?
+accessibilityGuidedShown : Bool
+selectionBarEnabled : Bool
+selectionBarDirectTranslate : Bool
+addProvider(config, apiKey) throws
+updateProvider(config, apiKey?) throws
+deleteProvider(id)
+setActiveProvider(id)
+addLaunchItem(item)
+updateLaunchItem(item)
+deleteLaunchItem(id)
+addVault(vault)
+updateVault(vault)
+deleteVault(id)
+addAIAction(action)
+updateAIAction(action)
+deleteAIAction(id)
}
```

图表来源
- [SettingsStore.swift:29-128](file://jj-type/Core/SettingsStore.swift#L29-L128)
- [SettingsStore.swift:146-312](file://jj-type/Core/SettingsStore.swift#L146-L312)
- [SettingsStore.swift:329-478](file://jj-type/Core/SettingsStore.swift#L329-L478)
- [SettingsStore.swift:484-608](file://jj-type/Core/SettingsStore.swift#L484-L608)

章节来源
- [SettingsStore.swift:29-128](file://jj-type/Core/SettingsStore.swift#L29-L128)
- [SettingsStore.swift:146-312](file://jj-type/Core/SettingsStore.swift#L146-L312)
- [SettingsStore.swift:329-478](file://jj-type/Core/SettingsStore.swift#L329-L478)
- [SettingsStore.swift:484-608](file://jj-type/Core/SettingsStore.swift#L484-L608)

### HotkeyManager：全局快捷键 API
- 快捷键注册
  - reregister(_:) 接收 [UInt32: Hotkey] 映射，内部先 unregisterAll 再逐个 register，返回未成功注册的 id 列表（用于冲突提示）。
  - 内置 ID 使用 1..=17，动态启动项槽位使用 100..=999，避免冲突。
- 事件处理
  - installCarbonHandler 安装键盘事件处理器，将 EventHotKeyPressed 事件解析出 hotkey id 后 dispatch 到主线程，按 HotkeyID 路由到对应的 on* 闭包。
  - 窗口平铺类快捷键统一走 onWindowAction(WindowAction)。
- 冲突解决
  - Carbon RegisterEventHotKey 返回 noErr 才视为成功；失败 id 由 reregister 返回，调用方可据此提示用户或回退。
- 代码示例路径
  - 批量注册与冲突返回：[reregister:188-200](file://jj-type/Core/HotkeyManager.swift#L188-L200)
  - 单条注册：[register:204-212](file://jj-type/Core/HotkeyManager.swift#L204-L212)
  - 事件分发：[dispatch:239-283](file://jj-type/Core/HotkeyManager.swift#L239-L283)

```mermaid
flowchart TD
Start(["开始"]) --> Unreg["unregisterAll()"]
Unreg --> Loop{"遍历 bindings"}
Loop --> |是| Reg["RegisterEventHotKey(id, hotkey)"]
Reg --> Ok{"注册成功?"}
Ok --> |否| Fail["记录失败 id"]
Ok --> |是| Next["继续下一个"]
Loop --> |否| Done["返回失败 id 列表"]
Fail --> Next
Next --> Loop
Done --> End(["结束"])
```

图表来源
- [HotkeyManager.swift:188-212](file://jj-type/Core/HotkeyManager.swift#L188-L212)

章节来源
- [HotkeyManager.swift:122-176](file://jj-type/Core/HotkeyManager.swift#L122-L176)
- [HotkeyManager.swift:188-283](file://jj-type/Core/HotkeyManager.swift#L188-L283)

### AIClient：AI 服务 API
- 请求构造
  - Message 支持纯文本或多模态 content-part（text/image_url），reasoning_content 用于推理模型。
  - RequestBody 包含 model、messages、temperature、response_format、max_tokens、stream。
  - makeRequest 组装 URL、Authorization、Accept（流式）、timeout 与 JSON body。
- 响应解析
  - decodeResponse 统一解码 ResponseBody，优先取 content，其次在 reasoning_content 中恢复 JSON（jsonMode）或纯文本（plain mode）。
  - stream 内部使用 SSEParser 逐行消费，累积 delta.content 与 delta.reasoning_content，并通过 onDelta 在主线程推送预览。
- 错误处理
  - AIError 覆盖无效 URL、HTTP 状态码、无有效结果（含截断）、格式异常、网络错误。
  - 兼容策略：当服务端拒绝 response_format 时，自动重试一次不带该字段；当 finishReason=length 且答案不完整时，自动以双倍 maxTokens 重试。
- 代码示例路径
  - 非流式补全：[complete:233-254](file://jj-type/Core/AIClient.swift#L233-L254)
  - 连接探测：[testConnection:258-272](file://jj-type/Core/AIClient.swift#L258-L272)
  - 视觉请求：[completeVision:279-291](file://jj-type/Core/AIClient.swift#L279-L291)
  - 流式补全：[stream:304-312](file://jj-type/Core/AIClient.swift#L304-L312) 与内部实现 [stream(...):318-467](file://jj-type/Core/AIClient.swift#L318-L467)
  - 请求构建：[makeRequest:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

```mermaid
sequenceDiagram
participant Caller as "调用方"
participant Client as "AIClient"
participant Session as "URLSession"
participant Server as "AI 服务"
Caller->>Client : complete(provider, apiKey, systemPrompt, userPrompt, jsonMode)
Client->>Client : attempt(...)
Client->>Server : POST /chat/completions (JSON)
Server-->>Client : ResponseBody
Client->>Client : decodeResponse(jsonMode)
alt 结果为空且 finishReason=length
Client->>Server : 再次请求(maxTokens*2)
Server-->>Client : ResponseBody
end
Client-->>Caller : 返回最终文本或抛出 AIError
```

图表来源
- [AIClient.swift:233-254](file://jj-type/Core/AIClient.swift#L233-L254)
- [AIClient.swift:482-498](file://jj-type/Core/AIClient.swift#L482-L498)
- [AIClient.swift:536-565](file://jj-type/Core/AIClient.swift#L536-L565)

章节来源
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [AIClient.swift:233-291](file://jj-type/Core/AIClient.swift#L233-L291)
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [AIClient.swift:536-619](file://jj-type/Core/AIClient.swift#L536-L619)

### WindowManager：窗口操作 API
- 窗口定位与尺寸调整
  - perform(_:) 对前台应用的焦点窗口执行 WindowAction：leftHalf/rightHalf/maximize/center/nextDisplay。
  - 坐标转换：AX 坐标系（左上原点）与 AppKit（左下原点）通过主屏高度转换；目标矩形限制在 visibleFrame 内，并保证最小尺寸。
- 多显示器支持
  - screenContaining(point:) 根据窗口中心点判断所在屏幕。
  - nextScreenVisibleFrame(after:) 按从左到右顺序循环切换到下一显示器的 visibleFrame。
- 安全性
  - 跳过自身应用窗口；位置先于尺寸设置，避免部分应用移动时裁剪宽度导致错位。
- 代码示例路径
  - 执行动作：[perform:58-107](file://jj-type/Core/WindowManager.swift#L58-L107)
  - 半屏计算：[frameForHalf:111-118](file://jj-type/Core/WindowManager.swift#L111-L118)
  - 屏幕查找：[screenContaining:120-122](file://jj-type/Core/WindowManager.swift#L120-L122)、[nextScreenVisibleFrame:126-135](file://jj-type/Core/WindowManager.swift#L126-L135)
  - AX 读写：[frame:176-193](file://jj-type/Core/WindowManager.swift#L176-L193)、[setFrame:195-207](file://jj-type/Core/WindowManager.swift#L195-L207)

```mermaid
flowchart TD
Start(["开始"]) --> GetApp["获取前台应用"]
GetApp --> CheckSelf{"是否为自身应用?"}
CheckSelf --> |是| ReturnFalse["返回 false"]
CheckSelf --> |否| GetWin["获取焦点窗口"]
GetWin --> ReadFrame["读取当前 frame"]
ReadFrame --> Compute["根据 action 计算目标 rect"]
Compute --> Clamp["限制在 visibleFrame 且满足最小尺寸"]
Clamp --> Apply["设置 position 与 size"]
Apply --> ReturnTrue["返回 true"]
```

图表来源
- [WindowManager.swift:58-107](file://jj-type/Core/WindowManager.swift#L58-L107)
- [WindowManager.swift:111-135](file://jj-type/Core/WindowManager.swift#L111-L135)
- [WindowManager.swift:176-207](file://jj-type/Core/WindowManager.swift#L176-L207)

章节来源
- [WindowManager.swift:50-107](file://jj-type/Core/WindowManager.swift#L50-L107)
- [WindowManager.swift:111-135](file://jj-type/Core/WindowManager.swift#L111-L135)
- [WindowManager.swift:176-207](file://jj-type/Core/WindowManager.swift#L176-L207)

## 依赖关系分析
- SettingsStore 依赖 KeychainStore 保存 API Key，并通过 UserDefaults 持久化所有配置；变更时触发 on*Changed 回调，供 UI 或热键系统重建。
- HotkeyManager 依赖 Carbon HIToolbox 进行全局快捷键注册与事件分发；与 SettingsStore 配合，从配置中读取快捷键绑定。
- AIClient 依赖 URLSession 与 SSEParser，结合 PromptBuilder 做文本清洗与 JSON 恢复；与 SettingsStore 中的 ProviderConfig 协作完成请求构造。
- WindowManager 依赖 ApplicationServices（Accessibility API）与 AppKit NSScreen，实现跨显示器窗口布局。

```mermaid
graph LR
SS["SettingsStore"] --> KS["KeychainStore"]
SS --> UD["UserDefaults"]
HM["HotkeyManager"] --> CT["Carbon HIToolbox"]
AC["AIClient"] --> US["URLSession"]
AC --> SP["SSEParser"]
AC --> PB["PromptBuilder"]
WM["WindowManager"] --> AX["ApplicationServices"]
WM --> NS["AppKit NSScreen"]
```

图表来源
- [SettingsStore.swift:86-128](file://jj-type/Core/SettingsStore.swift#L86-L128)
- [HotkeyManager.swift:8-10](file://jj-type/Core/HotkeyManager.swift#L8-L10)
- [AIClient.swift:18-19](file://jj-type/Core/AIClient.swift#L18-L19)
- [WindowManager.swift:19-20](file://jj-type/Core/WindowManager.swift#L19-L20)

章节来源
- [SettingsStore.swift:86-128](file://jj-type/Core/SettingsStore.swift#L86-L128)
- [HotkeyManager.swift:8-10](file://jj-type/Core/HotkeyManager.swift#L8-L10)
- [AIClient.swift:18-19](file://jj-type/Core/AIClient.swift#L18-L19)
- [WindowManager.swift:19-20](file://jj-type/Core/WindowManager.swift#L19-L20)

## 性能注意事项
- AIClient
  - 短请求使用 30s 超时会话，长任务（流式/视觉）使用 60s 请求/300s 资源超时，避免长段落被截断。
  - 流式场景增量推送预览，减少 UI 卡顿；遇到 finishReason=length 时自动以双倍 maxTokens 重试。
- WindowManager
  - 仅对前台应用焦点窗口操作，避免误伤；坐标转换与可见区域钳制确保稳定布局。
- SettingsStore
  - 列表型资源变更触发一次性持久化与回调，避免频繁刷新；快捷键写入后立即触发 onHotkeyChanged，确保热键系统及时重建。

## 故障排查指南
- SettingsStore
  - ProviderError.notFound：检查提供者是否存在，或先添加后再更新。
  - KeychainError：查看 OSStatus 并提示用户重新授权或更换密钥。
- HotkeyManager
  - reregister 返回失败 id：提示用户该组合被占用，建议更换快捷键。
- AIClient
  - AIError.invalidURL：检查 Base URL 末尾斜杠与拼接逻辑。
  - AIError.http：查看 HTTP 状态码与服务端 message；若 400 且发送了 response_format，会自动重试一次不带该字段。
  - AIError.noValidResult：可能因模型输出为空或截断；可重试或更换模型。
  - AIError.malformedResponse：服务端返回非标准 JSON；检查服务端兼容性。
  - AIError.network：网络异常；检查 DNS、代理与证书。
- WindowManager
  - perform 返回 false：无前台应用、无焦点窗口、或应用拒绝 AX 写入；检查辅助功能权限与应用行为。

章节来源
- [SettingsStore.swift:493-511](file://jj-type/Core/SettingsStore.swift#L493-L511)
- [HotkeyManager.swift:188-200](file://jj-type/Core/HotkeyManager.swift#L188-L200)
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:338-360](file://jj-type/Core/AIClient.swift#L338-L360)
- [AIClient.swift:517-529](file://jj-type/Core/AIClient.swift#L517-L529)
- [WindowManager.swift:58-107](file://jj-type/Core/WindowManager.swift#L58-L107)

## 结论
JJType 的四个核心 API 提供了完整的配置管理、全局快捷键、AI 通信与窗口操作能力。通过统一的键空间、枚举与回调机制，各模块之间耦合清晰、职责明确。第三方开发者可基于此快速集成翻译、纠正、截图、录制、选择栏、窗口平铺等功能，并获得良好的错误处理与性能表现。

## 附录：集成与最佳实践
- 配置管理
  - 使用 SettingsStore 的属性读写代替直接操作 UserDefaults，确保默认值与校验生效。
  - 列表型资源（providers、launchItems、vaults、aiActions）变更后务必调用对应 persist 方法（已封装在 add/update/delete 中）。
  - 监听 onProvidersChanged/onHotkeyChanged/onLaunchItemsChanged/onVaultsChanged 以重建菜单或热键。
- 快捷键
  - 使用 reregister 批量注册，并处理返回的失败 id，提示用户冲突。
  - 自定义启动项使用 launchItemSlotRange（100..=999），避免与内置动作冲突。
- AI 服务
  - 短请求用 complete，长任务用 stream；必要时使用 completeVision 进行图像理解。
  - 合理设置 jsonMode：需要结构化输出时使用 true，纯文本场景传 false。
  - 捕获 AIError 并给出友好提示；遇到 400 或 length 时，客户端已自动重试。
- 窗口操作
  - 仅在拥有辅助功能权限时调用 perform；对不支持 AX 的应用 gracefully 降级。
  - 注意多显示器布局，使用 nextDisplay 在屏幕间迁移窗口。