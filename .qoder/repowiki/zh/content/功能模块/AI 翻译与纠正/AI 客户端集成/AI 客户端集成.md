# AI 客户端集成

<cite>
**本文引用的文件**
- [AIClient.swift](file://jj-type/Core/AIClient.swift)
- [PromptBuilder.swift](file://jj-type/Core/PromptBuilder.swift)
- [LanguageRouter.swift](file://jj-type/Core/LanguageRouter.swift)
- [SSEParser.swift](file://jj-type/Core/SSEParser.swift)
- [SettingsStore.swift](file://jj-type/Core/SettingsStore.swift)
- [DiagnosticLog.swift](file://jj-type/Core/DiagnosticLog.swift)
- [AppDelegate.swift](file://jj-type/App/AppDelegate.swift)
- [QuickAction.swift](file://jj-type/SelectionAction/QuickAction.swift)
- [ai-pipeline.md](file://openwiki/architecture/ai-pipeline.md)
</cite>

## 目录
1. [简介](#简介)
2. [项目结构](#项目结构)
3. [核心组件](#核心组件)
4. [架构总览](#架构总览)
5. [详细组件分析](#详细组件分析)
6. [依赖关系分析](#依赖关系分析)
7. [性能与并发](#性能与并发)
8. [故障排查指南](#故障排查指南)
9. [结论](#结论)
10. [附录：配置与使用示例](#附录配置与使用示例)

## 简介
本技术文档聚焦于 AI 客户端集成子系统，围绕 OpenAI 兼容的聊天补全接口，说明请求构建、流式响应解析、提示词构建、语言识别与路由、错误处理与重试、超时控制、连接复用与并发策略。目标是帮助开发者快速理解并正确集成翻译、纠错、截图理解等能力。

## 项目结构
AI 相关代码集中在 Core 层，配合 App 层的调用入口和 SelectionAction 的快速动作管线。关键文件职责如下：
- AIClient：OpenAI 兼容 API 客户端，封装非流式、流式、视觉输入三种调用路径，统一解码与恢复逻辑。
- PromptBuilder：智能提示词构建、JSON 契约、思考标签清理、健壮提取。
- LanguageRouter：本地语言检测与任务分支决策。
- SSEParser：增量 SSE 数据帧解析与部分 JSON 字段预览。
- SettingsStore：Provider 配置、活跃 Provider、密钥持久化（Keychain）。
- DiagnosticLog：AI 流程诊断日志。
- AppDelegate：翻译窗口、结果面板、快捷动作的调用入口。
- QuickAction：内置翻译动作与模板动作的差异说明。

```mermaid
graph TB
subgraph "应用层"
AD["AppDelegate<br/>翻译窗口/结果面板"]
QA["QuickAction<br/>内置翻译动作"]
end
subgraph "AI 核心"
LR["LanguageRouter<br/>语言检测与任务"]
PB["PromptBuilder<br/>提示词与解析"]
AC["AIClient<br/>请求/流式/视觉"]
SP["SSEParser<br/>SSE 增量解析"]
SS["SettingsStore<br/>Provider/密钥"]
DL["DiagnosticLog<br/>诊断日志"]
end
AD --> LR
AD --> PB
AD --> AC
AD --> SS
QA --> LR
QA --> PB
QA --> AC
AC --> SP
AC --> DL
PB --> DL
```

图表来源
- [AppDelegate.swift:1451-1550](file://jj-type/App/AppDelegate.swift#L1451-L1550)
- [QuickAction.swift:35-46](file://jj-type/SelectionAction/QuickAction.swift#L35-L46)
- [LanguageRouter.swift:1-74](file://jj-type/Core/LanguageRouter.swift#L1-L74)
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [SettingsStore.swift:1-665](file://jj-type/Core/SettingsStore.swift#L1-L665)
- [DiagnosticLog.swift:1-64](file://jj-type/Core/DiagnosticLog.swift#L1-L64)

章节来源
- [AppDelegate.swift:1451-1550](file://jj-type/App/AppDelegate.swift#L1451-L1550)
- [QuickAction.swift:35-46](file://jj-type/SelectionAction/QuickAction.swift#L35-L46)

## 核心组件
- AIClient：提供 complete、stream、completeVision 三个入口；统一消息编码、请求构建、HTTP 错误映射、SSE 流式解析、推理内容恢复、max_tokens 截断重试。
- PromptBuilder：生成英文系统提示词以强制 JSON 输出；按模式×语言分支；解析最终 JSON；清理思考标签与代码围栏；健壮提取纯文本。
- LanguageRouter：基于 CJK/Latin 扫描与 NLLanguageRecognizer 进行四向分类（英语/中文/混合/其他），产出 TranslationTask 供上层决定翻译方向与是否纠错。
- SSEParser：增量消费字节流，按行拆分 data: 负载，支持 CRLF 安全分割；PartialJSONField 用于流式预览。
- SettingsStore：ProviderConfig 列表、活跃 Provider、API Key 通过 Keychain 存储；提供增删改查与回调。
- DiagnosticLog：将 AI 流程写入用户可访问的日志文件，便于线上问题定位。

章节来源
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)
- [LanguageRouter.swift:1-74](file://jj-type/Core/LanguageRouter.swift#L1-L74)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [SettingsStore.swift:1-665](file://jj-type/Core/SettingsStore.swift#L1-L665)
- [DiagnosticLog.swift:1-64](file://jj-type/Core/DiagnosticLog.swift#L1-L64)

## 架构总览
整体调用链从 UI 触发开始，经 LanguageRouter 判定语言，PromptBuilder 构造提示词，AIClient 发起请求（非流或流式），SSEParser 增量解析，最终由 PromptBuilder.parse 得到结构化结果。

```mermaid
sequenceDiagram
participant UI as "UI(翻译窗口/结果面板)"
participant LR as "LanguageRouter"
participant PB as "PromptBuilder"
participant AC as "AIClient"
participant NET as "URLSession"
participant SP as "SSEParser"
UI->>LR : makeTask(text)
LR-->>UI : TranslationTask(language)
UI->>PB : systemPrompt(mode, language)
UI->>PB : userPrompt(text, mode)
UI->>AC : stream(provider, apiKey, systemPrompt, userPrompt, jsonMode, onDelta)
AC->>NET : POST /chat/completions (Accept : text/event-stream)
NET-->>AC : AsyncBytes
AC->>SP : consume(line)
SP-->>AC : payloads
AC->>AC : decodeStreamChunk + previewText
AC-->>UI : onDelta(preview)
AC-->>UI : finalText
UI->>PB : parse(finalText)
PB-->>UI : GrammarResult(corrected, translation)
```

图表来源
- [AppDelegate.swift:1451-1550](file://jj-type/App/AppDelegate.swift#L1451-L1550)
- [LanguageRouter.swift:30-54](file://jj-type/Core/LanguageRouter.swift#L30-L54)
- [PromptBuilder.swift:29-119](file://jj-type/Core/PromptBuilder.swift#L29-L119)
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)

## 详细组件分析

### AIClient：OpenAI 兼容 API 客户端
- 请求构建
  - 统一拼接 base URL 与 /chat/completions。
  - 设置 Content-Type、Authorization Bearer、Accept（流式时）。
  - 构建 RequestBody：model、messages、temperature、response_format、max_tokens、stream。
- 非流式 complete
  - 默认 max_tokens=4096；若 finish_reason=length 且结果为空，自动以 8192 重试一次。
  - 支持 response_format=json_object 兼容性回退（遇到 400 时去掉该字段重试）。
- 流式 stream
  - 使用 longSession（请求 60s、资源 300s）避免长段落被短超时打断。
  - 对非 SSE 响应做兼容降级：整包读取后走共享解码器。
  - 对 400 且发送了 response_format 的情况，自动重试不带 response_format。
  - 流内累积 raw 与 reasoning_content，支持推理模型“仅 thinking”场景的恢复。
  - 当 finish_reason=length 且未完整闭合 JSON，回退为非流式 8192 重试。
- 视觉输入 completeVision
  - 单图+指令，图片以 data URL 发送，无需上传端点。
- 错误与诊断
  - 统一抛出 AIError（无效地址、HTTP 状态、网络错误、格式异常、无有效结果）。
  - 记录 DiagnosticLog 以便线上排查。

```mermaid
flowchart TD
Start(["进入 stream"]) --> BuildReq["构建请求<br/>POST /chat/completions"]
BuildReq --> Send["longSession.bytes(for:)"]
Send --> Status{"HTTP 2xx?"}
Status --> |否| HandleErr["读取错误体/兼容回退/抛错"]
Status --> |是| CT{"Content-Type 含 event-stream?"}
CT --> |否| NonSSE["整包读取 -> 共享解码器 -> onDelta 一次"]
CT --> |是| ParseSSE["SSEParser.consume 逐行解析"]
ParseSSE --> Delta["累积 content/reasoning_content"]
Delta --> Preview["previewText(jsonMode) -> onDelta"]
Delta --> Finish{"finish_reason?"}
Finish --> |length 且未完整| RetryNS["非流式 8192 重试"]
Finish --> |其他| Final["finalText -> 返回"]
NonSSE --> End(["结束"])
RetryNS --> End
Final --> End
HandleErr --> End
```

图表来源
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [AIClient.swift:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

章节来源
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:220-254](file://jj-type/Core/AIClient.swift#L220-L254)
- [AIClient.swift:256-291](file://jj-type/Core/AIClient.swift#L256-L291)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [AIClient.swift:480-529](file://jj-type/Core/AIClient.swift#L480-L529)
- [AIClient.swift:531-595](file://jj-type/Core/AIClient.swift#L531-L595)
- [AIClient.swift:597-628](file://jj-type/Core/AIClient.swift#L597-L628)

### PromptBuilder：智能提示词构建与解析
- 提示词策略
  - 系统提示词为英文，强制单一 JSON 对象 {"corrected","translation"}。
  - 根据 TranslateMode × DetectedLanguage 分支：
    - translate + English：仅拼写修复到 corrected，翻译到 Chinese。
    - translate + Chinese/Mixed：跳过纠正，翻译到 English。
    - translate + Other：跳过纠正，翻译到 Chinese。
    - correctAndTranslate + English：语法+拼写纠正，再翻译到 Chinese。
    - correctAndTranslate + Chinese/Mixed/Other：跳过纠正，翻译到 English/Chinese。
- 解析与健壮性
  - stripThinkingTags 移除 <think>…</think> 块。
  - stripFences 移除 ```json 围栏。
  - extractLastValidJSON 扫描所有平衡的顶层 {...}，取最后一个可解码 DTO。
  - parse 优先 DTO，其次短纯文本（≤200 字符且无 {）作为翻译。
  - extractPlainText 针对弱模型的包装 JSON 做保守解包。

```mermaid
classDiagram
class PromptBuilder {
+systemPrompt(mode, language) String
+userPrompt(text, mode) String
+parse(text) GrammarResult?
+extractLastValidJSON(in) String?
+extractPlainText(text) String
+stripFences(text) String
+stripThinkingTags(text) String
}
class GrammarResult {
+corrected String
+translation String
}
PromptBuilder --> GrammarResult : "返回"
```

图表来源
- [PromptBuilder.swift:18-27](file://jj-type/Core/PromptBuilder.swift#L18-L27)
- [PromptBuilder.swift:29-119](file://jj-type/Core/PromptBuilder.swift#L29-L119)
- [PromptBuilder.swift:121-194](file://jj-type/Core/PromptBuilder.swift#L121-L194)
- [PromptBuilder.swift:196-271](file://jj-type/Core/PromptBuilder.swift#L196-L271)

章节来源
- [PromptBuilder.swift:29-119](file://jj-type/Core/PromptBuilder.swift#L29-L119)
- [PromptBuilder.swift:121-194](file://jj-type/Core/PromptBuilder.swift#L121-L194)
- [PromptBuilder.swift:196-271](file://jj-type/Core/PromptBuilder.swift#L196-L271)
- [ai-pipeline.md:26-36](file://openwiki/architecture/ai-pipeline.md#L26-L36)

### LanguageRouter：语言识别与路由决策
- 检测顺序
  - 先判断是否同时包含 CJK 与 Latin → mixed。
  - 否则若包含 CJK → chinese。
  - 否则使用 NLLanguageRecognizer 判断 dominantLanguage：english/simplifiedChinese/traditionalChinese/other。
- 任务决策
  - makeTask 返回 TranslationTask(language)，方向规则：English→Chinese；Chinese/Mixed→English；Other→Chinese。
  - 纠错仅在 English 分支生效，具体在提示词中约束。

```mermaid
flowchart TD
In(["输入文本"]) --> CheckMixed{"包含CJK且Latin?"}
CheckMixed --> |是| Mixed["DetectedLanguage.mixed"]
CheckMixed --> |否| CheckCJK{"包含CJK?"}
CheckCJK --> |是| CN["DetectedLanguage.chinese"]
CheckCJK --> |否| NL["NLLanguageRecognizer"]
NL --> EN["DetectedLanguage.english"]
NL --> CN2["DetectedLanguage.chinese"]
NL --> OT["DetectedLanguage.other"]
Mixed --> Task["TranslationTask(language)"]
CN --> Task
EN --> Task
CN2 --> Task
OT --> Task
```

图表来源
- [LanguageRouter.swift:30-54](file://jj-type/Core/LanguageRouter.swift#L30-L54)
- [LanguageRouter.swift:56-73](file://jj-type/Core/LanguageRouter.swift#L56-L73)

章节来源
- [LanguageRouter.swift:1-74](file://jj-type/Core/LanguageRouter.swift#L1-L74)

### SSEParser：流式解析与部分 JSON 预览
- 增量解析
  - consume 追加 chunk，按 UTF-8 的换行标量切分，兼容 CRLF。
  - payload 提取 data: 行值，去除可选空格。
  - flush 处理服务器关闭时的尾行。
- 部分 JSON 字段预览
  - PartialJSONField.stringValue 支持不完整的 JSON 字符串值，包括转义与 \uXXXX（含代理对）。
  - 用于 UI 实时显示 growing translation/corrected 值。

```mermaid
flowchart TD
Feed["consume(chunk)"] --> Split["按 \\n 切分(CRLF安全)"]
Split --> Lines{"data: 行?"}
Lines --> |是| Payload["payload = 值(去前导空格)"]
Lines --> |否| Skip["忽略"]
Payload --> Return["返回完整 payloads"]
Flush["flush()"] --> Tail["处理尾行"]
Tail --> Return
```

图表来源
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

章节来源
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)

### 调用入口与数据流
- 翻译窗口
  - 选择 activeProvider，加载 API Key。
  - LanguageRouter.makeTask → PromptBuilder.systemPrompt/userPrompt → AIClient.stream → onDelta 更新预览 → PromptBuilder.parse 得到结果。
- 快捷动作
  - 内置翻译动作走与翻译窗口完全相同的管道（LanguageRouter → PromptBuilder → JSON 契约与恢复），避免模板管道对纯文本指令强制 JSON 导致的失败。

```mermaid
sequenceDiagram
participant Win as "翻译窗口"
participant Store as "SettingsStore"
participant LR as "LanguageRouter"
participant PB as "PromptBuilder"
participant AC as "AIClient"
participant KB as "KeychainStore"
Win->>Store : activeProvider
Store-->>Win : ProviderConfig
Win->>KB : loadAPIKey(id)
KB-->>Win : apiKey
Win->>LR : makeTask(text)
LR-->>Win : TranslationTask
Win->>PB : systemPrompt(mode, language)
Win->>PB : userPrompt(text, mode)
Win->>AC : stream(...)
AC-->>Win : onDelta(preview)
AC-->>Win : finalText
Win->>PB : parse(finalText)
PB-->>Win : GrammarResult
```

图表来源
- [AppDelegate.swift:1451-1550](file://jj-type/App/AppDelegate.swift#L1451-L1550)
- [QuickAction.swift:35-46](file://jj-type/SelectionAction/QuickAction.swift#L35-L46)

章节来源
- [AppDelegate.swift:1451-1550](file://jj-type/App/AppDelegate.swift#L1451-L1550)
- [QuickAction.swift:35-46](file://jj-type/SelectionAction/QuickAction.swift#L35-L46)

## 依赖关系分析
- AIClient 依赖
  - URLSession（shortSession 30s；longSession 60s/300s）。
  - PromptBuilder（stripThinkingTags、stripFences、extractLastValidJSON、extractPlainText）。
  - SSEParser（增量解析）。
  - DiagnosticLog（诊断）。
  - SettingsStore（ProviderConfig）。
- PromptBuilder 依赖
  - Foundation（JSON 编解码、正则替换）。
- LanguageRouter 依赖
  - NaturalLanguage（NLLanguageRecognizer）。
- SSEParser 依赖
  - Foundation（UTF-8 视图、Unicode 转义）。
- SettingsStore 依赖
  - UserDefaults（持久化）、KeychainStore（API Key）。

```mermaid
graph LR
AC["AIClient"] --> PB["PromptBuilder"]
AC --> SP["SSEParser"]
AC --> DL["DiagnosticLog"]
AC --> SS["SettingsStore"]
PB --> DL
LR["LanguageRouter"] --> PB
AD["AppDelegate"] --> LR
AD --> PB
AD --> AC
AD --> SS
```

图表来源
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)
- [LanguageRouter.swift:1-74](file://jj-type/Core/LanguageRouter.swift#L1-L74)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [SettingsStore.swift:1-665](file://jj-type/Core/SettingsStore.swift#L1-L665)
- [AppDelegate.swift:1451-1550](file://jj-type/App/AppDelegate.swift#L1451-L1550)

章节来源
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)
- [LanguageRouter.swift:1-74](file://jj-type/Core/LanguageRouter.swift#L1-L74)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [SettingsStore.swift:1-665](file://jj-type/Core/SettingsStore.swift#L1-L665)
- [AppDelegate.swift:1451-1550](file://jj-type/App/AppDelegate.swift#L1451-L1550)

## 性能与并发
- 连接池与会话
  - shortSession：ephemeral，请求/资源均为 30s，适合探测与短请求。
  - longSession：ephemeral，请求 60s、资源 300s，专为长段落流式设计。
- 超时控制
  - 非流式 complete 默认 30s；testConnection 10s；stream 使用 longSession 资源预算。
  - 可在 send 中传入 timeout 覆盖。
- 重试机制
  - max_tokens=length 且结果为空：complete/stream 均会回退至 8192 的非流式重试。
  - response_format 400：自动去掉 response_format 重试一次。
- 并发控制
  - UI 侧使用 Task 管理 inFlightTask，新请求取消旧任务，避免竞态。
  - onDelta 通过 MainActor.run 保证 UI 线程安全。
- 优化建议
  - 合理设置 temperature（当前固定 0.2）与 max_tokens。
  - 对长文本优先使用 stream，减少超时风险。
  - 对严格服务端，启用 response_format 兼容性回退。

[本节为通用指导，不直接分析具体文件]

## 故障排查指南
- 常见错误类型
  - invalidURL：Base URL 无效。
  - http(status,message)：HTTP 非 2xx，附带服务端 message。
  - noValidResult(truncated)：未恢复出有效 JSON 或为空，可能因截断。
  - malformedResponse：响应体无法解码。
  - network(message)：URLError 网络异常。
- 诊断日志
  - DiagnosticLog 将 AI 流程写入 ~/Library/Logs/JJType/ai.log，带北京时间戳，超过 256KB 轮转。
- 排查步骤
  - 检查 Base URL 与 Authorization。
  - 查看 ai.log 中的 sse/http 标记行，确认 status、content-type、finish_reason、字符数。
  - 对 400 情况，确认服务端是否拒绝 response_format。
  - 对 length 截断，尝试增大 max_tokens 或改用非流式重试。

章节来源
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:332-360](file://jj-type/Core/AIClient.swift#L332-L360)
- [AIClient.swift:425-467](file://jj-type/Core/AIClient.swift#L425-L467)
- [DiagnosticLog.swift:14-63](file://jj-type/Core/DiagnosticLog.swift#L14-L63)

## 结论
该 AI 客户端集成以 AIClient 为核心，结合 PromptBuilder 的强 JSON 契约与健壮解析、LanguageRouter 的本地快速语言识别、SSEParser 的增量流式解析，形成高可用、低延迟、可观测的翻译与纠错流水线。通过会话复用、超时分层、兼容性回退与自动重试，兼顾了不同 OpenAI 兼容服务的差异性与长文本场景的稳定性。

[本节为总结，不直接分析具体文件]

## 附录：配置与使用示例

- 配置 AI 服务
  - 通过 SettingsStore.addProvider 添加 ProviderConfig（name、baseURL、model），并将 API Key 存入 KeychainStore。
  - 使用 setActiveProvider 指定活跃 Provider。
  - 参考：[SettingsStore.swift:480-518](file://jj-type/Core/SettingsStore.swift#L480-L518)

- 发送翻译请求（非流式）
  - 调用 AIClient.complete(provider, apiKey, systemPrompt, userPrompt, jsonMode)。
  - 内部自动处理 response_format 400 回退与 length 截断重试。
  - 参考：[AIClient.swift:220-254](file://jj-type/Core/AIClient.swift#L220-L254)

- 发送翻译请求（流式）
  - 调用 AIClient.stream(provider, apiKey, systemPrompt, userPrompt, jsonMode, onDelta)。
  - onDelta 在主线程回调，用于实时更新 UI。
  - 参考：[AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)

- 处理流式响应
  - SSEParser.consume 增量解析 data: 行，PartialJSONField 提取 growing 字段。
  - 参考：[SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)、[SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

- 解析最终结果
  - 使用 PromptBuilder.parse 得到 GrammarResult(corrected, translation)。
  - 参考：[PromptBuilder.swift:103-119](file://jj-type/Core/PromptBuilder.swift#L103-L119)

- 错误处理与重试
  - 捕获 AIError，区分网络、HTTP、格式、无有效结果。
  - 对 length 截断与 400 兼容性回退已内置。
  - 参考：[AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)、[AIClient.swift:480-529](file://jj-type/Core/AIClient.swift#L480-L529)

- 环境变量与密钥管理
  - API Key 通过 KeychainStore 存取，不在 UserDefaults 中明文保存。
  - Provider 配置（baseURL、model）保存在 UserDefaults。
  - 参考：[SettingsStore.swift:480-518](file://jj-type/Core/SettingsStore.swift#L480-L518)

章节来源
- [SettingsStore.swift:480-518](file://jj-type/Core/SettingsStore.swift#L480-L518)
- [AIClient.swift:220-254](file://jj-type/Core/AIClient.swift#L220-L254)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)
- [PromptBuilder.swift:103-119](file://jj-type/Core/PromptBuilder.swift#L103-L119)