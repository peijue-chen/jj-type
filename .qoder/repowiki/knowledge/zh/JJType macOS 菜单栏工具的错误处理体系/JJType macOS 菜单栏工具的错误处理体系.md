---
kind: error_handling
name: JJType macOS 菜单栏工具的错误处理体系
category: error_handling
scope:
    - '**'
source_files:
    - jj-type/Core/AIClient.swift
    - jj-type/Core/DiagnosticLog.swift
    - jj-type/Core/KeychainStore.swift
    - jj-type/Cleaner/CleanerService.swift
    - jj-type/Core/SettingsStore.swift
    - jj-type/Core/TextCaptureService.swift
    - jj-type/Downloader/DownloadModels.swift
    - jj-type/Launcher/LaunchItem.swift
    - jj-type/Launcher/SystemCommand.swift
    - jj-type/ScreenCapture/CaptureExporter.swift
    - jj-type/ScreenCapture/GifExporter.swift
    - jj-type/ScreenCapture/ScreenCaptureService.swift
    - jj-type/ScreenCapture/ScreenRecorder.swift
    - jj-type/ScreenCapture/ScreenshotVisionTask.swift
    - jj-type/ScreenCapture/ScrollFrameSource.swift
    - jj-type/ScreenCapture/TextRecognizer.swift
    - jj-type/Share/LANShareServer.swift
    - jj-type/Share/ShareModels.swift
    - jj-type/Tools/KeepAwakeService.swift
    - jj-type/Tools/QRService.swift
    - jj-type/Vault/Vault.swift
---

## 1. 整体方案

仓库采用 **Swift 原生 `throws` + 领域级 `enum: LocalizedError`** 的错误模型，没有引入第三方错误库（如 Result/AnyError），也没有使用 `do/catch` 之外的中间件式拦截层。每个子系统在自身模块内定义自己的错误枚举，由调用方决定如何展示或重试。

## 2. 关键文件与错误类型

- `jj-type/Core/AIClient.swift`：`AIError`（`invalidURL` / `http(status:message:)` / `noValidResult(truncated:)` / `malformedResponse` / `network(message)`），是网络/I/O 错误向 UI 翻译的集中点。
- `jj-type/Core/KeychainStore.swift`：`KeychainError.saveFailed(OSStatus)`，封装钥匙串失败码。
- `jj-type/Core/SettingsStore.swift`：`ProviderError`（用于 Provider 配置读写）。
- `jj-type/Core/TextCaptureService.swift`：`CaptureError`。
- `jj-type/Downloader/DownloadModels.swift`：`DownloadError`（`Sendable`）。
- `jj-type/Launcher/LaunchItem.swift`：`LaunchError`；`Launcher/SystemCommand.swift`：`SystemCommandError`。
- `jj-type/ScreenCapture/`：`CaptureExportError`、`GifExportError`、`ScreenCaptureError`、`ScreenRecordingError`、`PrepareError`、`ScrollCaptureError`、`TextRecognitionError`。
- `jj-type/Share/LANShareServer.swift`：`ShareServerError`、`ShareErrorPayload`；`Share/ShareModels.swift`：`ShareError`。
- `jj-type/Tools/KeepAwakeService.swift`：`KeepAwakeError`；`Tools/QRService.swift`：`QRError`。
- `jj-type/Vault/Vault.swift`：`VaultError`（`Sendable`）。

## 3. 架构与约定

### 3.1 错误枚举统一实现 `LocalizedError`
所有领域错误枚举都遵循同一模式：声明为 `nonisolated enum XxxError: LocalizedError`（部分还加 `Sendable` / `Equatable`），并通过 `errorDescription` 返回面向用户的中文文案。例如 `AIError.errorDescription` 把 `invalidURL`、`http(status:message:)`、`noValidResult(truncated:)`、`malformedResponse`、`network(message)` 分别映射为「无效的服务地址」「请求失败（HTTP X）」「AI 返回异常…」「AI 返回格式异常…」「网络错误…」等提示。

### 3.2 错误传播路径
- 底层 I/O（`URLSession`、`FileManager`、`SecItem*`、`NSAppleScript`）抛出原生错误 → 被上层捕获并转换为领域错误枚举。
- 领域方法以 `async throws` 暴露给调用方（如 `AIClient.complete/stream/testConnection`、`KeychainStore.saveAPIKey`、`Vault` 相关 API）。
- 顶层 UI 控制器通过 `do/catch` 消费错误，并把 `localizedDescription` 直接呈现给用户（见 `CleanerService.swift` 中 `catch { result.failures.append(CleanFailure(url:reason:)) }` 的模式）。

### 3.3 可恢复错误的特殊处理
`AIClient` 对两类错误做了内置重试/降级，不直接上抛：
- HTTP 400 + `jsonMode`：自动重试一次不带 `response_format` 的请求（兼容严格端点）。
- `finishReason == "length"`：非流式/流式均自动以 `maxTokens` 翻倍重试一次，仍为空才抛 `AIError.noValidResult(truncated: true)`。
- 流式中途 `URLError`：若已收到内容则保留部分结果，否则抛 `AIError.network`。
- 非 SSE 响应：按普通 JSON 解码复用同一解析逻辑。

### 3.4 诊断日志作为“不可见失败”的兜底
`Core/DiagnosticLog.swift` 提供 `DiagnosticLog.note(_:file:)`，写入 `~/Library/Logs/JJType/ai.log`，带 256 KB 轮转，时间戳使用 `Asia/Shanghai`。注释明确指出 release build 下 `NSLog` 不会进入 unified log，因此该文件是唯一持久化追踪手段。网络/HTTP/SSE 各分支在抛错前都会先 `DiagnosticLog.note("✗ …")` 记录原始信息（含 status code、耗时、chunk 长度等）。

### 3.5 返回值 vs 抛错的取舍
- 需要区分“成功/无权限/具体失败”的场景用枚举返回值而非抛错，例如 `CleanerService.emptyTrashViaFinder()` 返回 `FinderEmptyTrashResult.success/notPermitted/failed(String)`，其中 `-1743`（`errAEEventNotPermitted`）被显式识别为引导用户开启自动化权限的信号。
- `KeychainStore.saveWiFiPassword` 返回 `Bool` 表示写失败，而 `saveAPIKey` 抛 `KeychainError`——两者语义不同，前者是可选能力，后者是关键数据写入。

### 3.6 `fatalError` 的使用范围
仓库中大量 `fatalError("init(coder:) is not supported")` 集中在 `required init?(coder:)` 实现处（`CleanerLargeFilesPage`、`CleanerUI`、`LauncherWindowController`、`DownloadWindowController`、`Theme`、`EyedropperController`、`VaultSheets` 等），属于 IB 反序列化不被支持的占位实现，不属于运行时错误处理路径。

## 4. 约定与约束

- **领域错误必须实现 `LocalizedError`**：所有 `XxxError` 枚举都提供 `errorDescription`，使 UI 层可直接取 `localizedDescription` 展示。
- **网络/系统错误统一收敛到领域枚举**：`URLSession`、`FileManager`、`SecItem`、`NSAppleScript` 的原生错误不在 UI 层直接暴露，而是被包装为 `AIError`、`KeychainError`、`FinderEmptyTrashResult` 等。
- **可恢复错误在客户端内部重试**：HTTP 400 + jsonMode、`finishReason:length` 的重试逻辑位于 `AIClient` 内部，调用方只看到最终结果或明确的 `noValidResult` 错误。
- **诊断日志是 release 构建的唯一持久化通道**：`DiagnosticLog.note` 是记录失败上下文的强制入口（代码注释明确说明 release 下 `NSLog` 不进入 unified log）。
- **`Sendable` 标记跨线程安全**：`DownloadError`、`ShareError`、`ShareServerError`、`VaultError` 等在网络/后台任务中使用的错误枚举显式标注 `Sendable`。
- **`fatalError` 仅用于 IB 初始化占位**：所有 `fatalError` 都出现在 `init?(coder:)` 中，且消息统一为 `"init(coder:) is not supported"`，不构成业务错误路径。
- **无全局 panic/recover 或中间件**：错误通过 `throws` 逐层冒泡至窗口控制器，不存在统一的 `catch-all` 中间件或 `defer` 错误收集器。