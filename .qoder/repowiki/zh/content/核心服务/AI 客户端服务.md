# AI 客户端服务

<cite>
**本文引用的文件**   
- [AIClient.swift](file://jj-type/Core/AIClient.swift)
- [SSEParser.swift](file://jj-type/Core/SSEParser.swift)
- [PromptBuilder.swift](file://jj-type/Core/PromptBuilder.swift)
- [CleanerAIService.swift](file://jj-type/Cleaner/CleanerAIService.swift)
</cite>

## 目录

1. [简介](#简介)
2. [项目结构](#项目结构)
3. [核心组件](#核心组件)
4. [架构总览](#架构总览)
5. [详细组件分析](#详细组件分析)
6. [依赖关系分析](#依赖关系分析)
7. [性能考量](#性能考量)
8. [故障排查指南](#故障排查指南)
9. [结论](#结论)
10. [附录：集成与使用示例](#附录集成与使用示例)

## 简介

本技术文档面向 JJType 的 AI 客户端服务，重点说明 `AIClient` 类如何调用 OpenAI 兼容的 `chat-completions` API，并覆盖以下主题：

- 三种请求入口点：非流式 `complete`、流式 `stream`、视觉处理 `completeVision`。
- SSE（Server-Sent Events）流式响应解析、增量内容累积、错误处理与连接恢复策略。
- JSON 模式与平文本模式的区别，以及 `response_format` 参数的兼容性回退逻辑。
- 自动重试机制：`max_tokens` 截断检测、预算翻倍重试、HTTP 400 状态码下的 `response_format` 回退。
- 多 URLSession 实例设计：短请求会话与长请求会话的使用场景。
- 错误处理体系、诊断日志记录与性能优化建议。
- 如何集成和使用该服务的实践指引。

## 项目结构

AI 客户端服务位于 `jj-type/Core` 目录下，核心文件包括：

- `AIClient.swift`：OpenAI 兼容聊天补全客户端，封装请求构造、会话选择、SSE 流式解析、JSON/平文本解码、重试与错误处理。
- `SSEParser.swift`：SSE 增量解析器与部分 JSON 字段提取器，用于流式预览和最终结果合成。
- `PromptBuilder.swift`：提示词构建与输出解析工具，负责思考标签清理、JSON 提取、平文本包装提取等。
- `CleanerAIService.swift`：清洁器模块中的 AI 服务封装，演示如何在业务层调用 `AIClient.complete`。

```mermaid
graph TB
A["AIClient<br/>OpenAI 兼容客户端"] --> B["SSEParser<br/>SSE 增量解析"]
A --> C["PromptBuilder<br/>提示词与输出解析"]
D["CleanerAIService<br/>清洁器 AI 服务"] --> A
E["URLSession<br/>短请求会话"] --> A
F["URLSession<br/>长请求会话"] --> A
```

**图表来源**
- [AIClient.swift:203-218](file://jj-type/Core/AIClient.swift#L203-L218)
- [AIClient.swift:233-291](file://jj-type/Core/AIClient.swift#L233-L291)
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)
- [CleanerAIService.swift:32-85](file://jj-type/Cleaner/CleanerAIService.swift#L32-L85)

**章节来源**
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)
- [CleanerAIService.swift:1-139](file://jj-type/Cleaner/CleanerAIService.swift#L1-L139)

## 核心组件

`AIClient` 是 AI 客户端的核心类，提供三个公开入口：

- `complete(provider:apiKey:systemPrompt:userPrompt:jsonMode:)`：非流式请求，默认 JSON 模式，支持 `max_tokens` 截断后的预算翻倍重试。
- `stream(provider:apiKey:systemPrompt:userPrompt:jsonMode:onDelta:)`：SSE 流式请求，支持非 SSE 回退、`response_format` 400 回退、`max_tokens` 截断后降级为非流式重试。
- `completeVision(provider:apiKey:systemPrompt:userPrompt:imageDataURL:)`：单图+指令的视觉请求，使用长请求会话。

此外，`testConnection` 用于轻量连通性探测，返回毫秒耗时；内部 `attempt` 与 `send` 统一处理请求发送、超时、HTTP 状态、JSON 解码与 `response_format` 400 回退。

**章节来源**
- [AIClient.swift:233-291](file://jj-type/Core/AIClient.swift#L233-L291)
- [AIClient.swift:304-328](file://jj-type/Core/AIClient.swift#L304-L328)
- [AIClient.swift:482-529](file://jj-type/Core/AIClient.swift#L482-L529)

## 架构总览

下图展示 `AIClient` 与 SSE 解析、提示词解析、URLSession 及外部 OpenAI 兼容服务端之间的交互关系。

```mermaid
sequenceDiagram
participant Caller as "调用方"
participant Client as "AIClient"
participant Session as "URLSession"
participant Server as "OpenAI 兼容服务端"
participant Parser as "SSEParser"
participant Builder as "PromptBuilder"
Caller->>Client : complete / stream / completeVision
Client->>Client : makeRequest()
Client->>Session : data(for : ) 或 bytes(for : )
Session->>Server : POST /chat/completions
Server-->>Session : HTTP 200 + JSON 或 SSE
alt 非流式
Session-->>Client : Data + HTTPURLResponse
Client->>Client : decodeResponse()
Client->>Builder : stripThinkingTags / extractLastValidJSON
Client-->>Caller : String
else 流式
Session-->>Client : AsyncBytes
loop 逐行读取
Client->>Parser : consume(line)
Parser-->>Client : payloads
Client->>Client : previewText / finalText
Client-->>Caller : onDelta(preview)
end
Client->>Builder : stripThinkingTags / extractLastValidJSON
Client-->>Caller : String
end
```

**图表来源**
- [AIClient.swift:233-291](file://jj-type/Core/AIClient.swift#L233-L291)
- [AIClient.swift:318-467](file://jj-type/Core/AIClient.swift#L318-L467)
- [AIClient.swift:536-595](file://jj-type/Core/AIClient.swift#L536-L595)
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)

## 详细组件分析

### AIClient 类

`AIClient` 封装了 OpenAI 兼容的 `chat-completions` 调用流程，包含以下关键结构与职责：

- `Message`：消息体，支持纯文本与图文混合；编码时单文本直接写 `content` 字符串，多图或多部件写 `content` 数组。
- `RequestBody`：请求体，包含模型、消息列表、温度、`response_format`、`max_tokens`、`stream`。
- `ResponseBody` / `Choice` / `StreamChunk`：响应与流式分块的结构定义。
- `Completion`：内部完成结果，包含文本与结束原因。
- `session` 与 `longSession`：两个静态 URLSession 实例，分别用于短请求与长请求。

#### 非流式入口 complete

`complete` 默认使用 JSON 模式，先以 `maxTokens=4096` 发起请求；若结果为空且 `finishReason == "length"`，则用 `maxTokens=8192` 重试一次；若仍为空则抛出 `noValidResult`。

```mermaid
flowchart TD
Start(["complete 入口"]) --> Build["构建 system/user 消息"]
Build --> Attempt1["attempt(maxTokens=4096)"]
Attempt1 --> CheckEmpty{"text 为空?"}
CheckEmpty --> |否| Return1["返回 text"]
CheckEmpty --> |是| CheckLength{"finishReason == length?"}
CheckLength --> |否| ThrowNoResult["抛出 noValidResult(false)"]
CheckLength --> |是| Attempt2["attempt(maxTokens=8192)"]
Attempt2 --> CheckEmpty2{"text 为空?"}
CheckEmpty2 --> |否| Return2["返回 text"]
CheckEmpty2 --> |是| ThrowTruncated["抛出 noValidResult(true)"]
```

**图表来源**
- [AIClient.swift:233-254](file://jj-type/Core/AIClient.swift#L233-L254)

#### 流式入口 stream

`stream` 通过 `longSession.bytes(for:)` 获取字节流，按行解析 SSE payload，累积 `raw` 与 `rawReasoning`，并通过 `previewText` 与 `finalText` 生成 UI 预览与最终结果。若服务器忽略 `stream`，则整体读取并复用非流式解码；若 HTTP 400 且携带 `response_format`，则不带 `response_format` 重试一次。

```mermaid
flowchart TD
Start(["stream 入口"]) --> MakeReq["makeRequest(stream=true)"]
MakeReq --> Bytes["longSession.bytes(for:)"]
Bytes --> Status{"HTTP 2xx?"}
Status --> |否| ReadErr["读取错误体(≤4096)"]
ReadErr --> Retry400{"status==400 且 sendJSONFormat?"}
Retry400 --> |是| StreamRetry["stream(..., sendJSONFormat=false)"]
Retry400 --> |否| ThrowHTTP["抛出 http(status,message)"]
Status --> |是| CT{"Content-Type 含 event-stream?"}
CT --> |否| NonSSE["整体读取并 decodeResponse"]
NonSSE --> OnDeltaOnce["onDelta(final)"]
CT --> |是| ParseSSE["SSEParser.consume 逐行解析"]
ParseSSE --> Accumulate["累积 raw / rawReasoning"]
Accumulate --> Preview["previewText → onDelta"]
Preview --> Finish{"finish_reason == length?"}
Finish --> |是| HasComplete{"hasCompleteAnswer(raw,jsonMode)?"}
HasComplete --> |否| NonStreamRetry["attempt(maxTokens=8192)"]
HasComplete --> |是| Final["finalText → 返回"]
Finish --> |否| Final
```

**图表来源**
- [AIClient.swift:318-467](file://jj-type/Core/AIClient.swift#L318-L467)

#### 视觉入口 completeVision

`completeVision` 将图片以 data URL 形式随用户消息一起发送，使用 `useLongSession=true`，并关闭 JSON 模式。

```mermaid
sequenceDiagram
participant Caller as "调用方"
participant Client as "AIClient"
participant Session as "longSession"
participant Server as "OpenAI 兼容服务端"
Caller->>Client : completeVision(system,user,imageDataURL)
Client->>Client : 构建 system + user(text,imageURL)
Client->>Session : data(for : request)
Session->>Server : POST /chat/completions
Server-->>Session : HTTP 200 + JSON
Session-->>Client : Data + HTTPURLResponse
Client->>Client : decodeResponse(jsonMode=false)
Client-->>Caller : String
```

**图表来源**
- [AIClient.swift:279-291](file://jj-type/Core/AIClient.swift#L279-L291)
- [AIClient.swift:536-565](file://jj-type/Core/AIClient.swift#L536-L565)

#### 会话与超时

- `session`：ephemeral 配置，`timeoutIntervalForRequest=30`，`timeoutIntervalForResource=30`，用于短请求与连通性探测。
- `longSession`：ephemeral 配置，`timeoutIntervalForRequest=60`，`timeoutIntervalForResource=300`，用于流式与视觉请求。

**章节来源**
- [AIClient.swift:203-218](file://jj-type/Core/AIClient.swift#L203-L218)
- [AIClient.swift:233-291](file://jj-type/Core/AIClient.swift#L233-L291)
- [AIClient.swift:318-467](file://jj-type/Core/AIClient.swift#L318-L467)
- [AIClient.swift:536-595](file://jj-type/Core/AIClient.swift#L536-L595)

### SSEParser 与 PartialJSONField

`SSEParser` 负责将字节流切分为 `data:` payload，支持 CRLF 安全分割与缓冲残留；`PartialJSONField` 从部分 JSON 中提取字段值，用于流式预览。

```mermaid
classDiagram
class SSEParser {
-buffer : String
+consume(chunk) [String]
+flush() [String]
-payload(from) String?
}
class PartialJSONField {
+stringValue(for,in) String?
-skipWhitespace(in,index) void
-decodeUnicodeEscape(in,after) (Character,String.Index)?
-hex4(in,from) (UInt32,String.Index)?
}
SSEParser --> PartialJSONField : "预览阶段使用"
```

**图表来源**
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

**章节来源**
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)

### PromptBuilder 与输出解析

`PromptBuilder` 负责提示词构建与输出解析，包括：

- `parse(_:)`：优先提取最后一个有效 JSON DTO，否则对短平文本进行翻译回退。
- `extractLastValidJSON(in:)`：扫描所有平衡 `{...}` 子串，返回最后一个可解码 DTO。
- `stripThinkingTags(_:)` 与 `stripFences(_:)`：清理 `<think>` 标签与代码围栏。
- `extractPlainText(_:)`：弱模型可能将答案包装在 JSON 中，此方法尝试解包为纯文本。

```mermaid
flowchart TD
Input(["输入文本"]) --> Clean["stripThinkingTags + stripFences"]
Clean --> TryDTO{"lastValidDTO?"}
TryDTO --> |是| DTO["GrammarResult(corrected,translation)"]
TryDTO --> |否| ShortCheck{"长度≤200 且无'{'?"}
ShortCheck --> |是| Plain["translation=cleaned"]
ShortCheck --> |否| None["返回 nil"]
```

**图表来源**
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)
- [PromptBuilder.swift:250-270](file://jj-type/Core/PromptBuilder.swift#L250-L270)

**章节来源**
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)

### CleanerAIService 集成示例

`CleanerAIService` 演示如何在业务层调用 `AIClient.complete`，并将 JSON 结果解析为 `CleanerAdviceInfo`。

```mermaid
sequenceDiagram
participant Panel as "清洁器面板"
participant Service as "CleanerAIService"
participant Worker as "CleanerAIWorker"
participant Client as "AIClient"
participant Provider as "ProviderConfig"
Panel->>Service : advice(for item)
Service->>Worker : credentials()
Worker->>Client : complete(provider,apiKey,system,user,jsonMode=true)
Client-->>Worker : JSON 字符串
Worker->>Service : parse(JSON)
Service-->>Panel : CleanerAdviceInfo
```

**图表来源**
- [CleanerAIService.swift:32-85](file://jj-type/Cleaner/CleanerAIService.swift#L32-L85)
- [CleanerAIService.swift:88-139](file://jj-type/Cleaner/CleanerAIService.swift#L88-L139)

**章节来源**
- [CleanerAIService.swift:1-139](file://jj-type/Cleaner/CleanerAIService.swift#L1-L139)

## 依赖关系分析

`AIClient` 依赖 `SSEParser` 与 `PromptBuilder`，并通过 `URLSession` 与外部服务端通信。`CleanerAIService` 作为业务层封装，依赖 `AIClient`。

```mermaid
graph LR
Cleaner["CleanerAIService"] --> Client["AIClient"]
Client --> SSE["SSEParser"]
Client --> Builder["PromptBuilder"]
Client --> Net["URLSession"]
Net --> Server["OpenAI 兼容服务端"]
```

**图表来源**
- [AIClient.swift:203-218](file://jj-type/Core/AIClient.swift#L203-L218)
- [AIClient.swift:318-467](file://jj-type/Core/AIClient.swift#L318-L467)
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)
- [CleanerAIService.swift:32-85](file://jj-type/Cleaner/CleanerAIService.swift#L32-L85)

**章节来源**
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)
- [CleanerAIService.swift:1-139](file://jj-type/Cleaner/CleanerAIService.swift#L1-L139)

## 性能考量

- 会话选择：短请求使用 30s 超时，避免阻塞；长请求使用 60s/300s 超时，适配长段落与视觉任务。
- 流式预览：仅在前置内容变化时调用 `onDelta`，减少 UI 刷新频率。
- JSON 模式：默认强制 `response_format: json_object`，提升结构化输出稳定性；对严格端点提供 400 回退。
- 截断重试：`max_tokens` 截断时自动翻倍预算重试，降低失败率。
- 错误体限制：错误响应最多读取 4096 字节，避免大错误体影响性能。

[本节为通用指导，不直接分析具体文件]

## 故障排查指南

常见错误与处理：

- `invalidURL`：Base URL 无效，检查配置。
- `http(status,message)`：HTTP 非 2xx，记录状态码与服务器消息。
- `noValidResult(truncated)`：结果为空，可能因截断或模型未返回有效 JSON。
- `malformedResponse`：响应体无法解码为预期结构。
- `network(message)`：网络异常，如超时或连接中断。

诊断日志：

- `DiagnosticLog.note` 记录请求路径、JSON 模式、最大 token、状态码、耗时、字符数等。
- SSE 流式日志记录网络错误、状态码、中间流错误、最终字符数。

**章节来源**
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:328-360](file://jj-type/Core/AIClient.swift#L328-L360)
- [AIClient.swift:425-467](file://jj-type/Core/AIClient.swift#L425-L467)
- [AIClient.swift:507-529](file://jj-type/Core/AIClient.swift#L507-L529)

## 结论

`AIClient` 提供了稳定、兼容性强、容错能力好的 OpenAI 兼容客户端实现，涵盖非流式、流式与视觉三种入口，结合 SSE 解析、JSON/平文本解码、自动重试与多会话管理，满足复杂场景下的 AI 调用需求。配合 `PromptBuilder` 与 `SSEParser`，可在保证性能的同时提供流畅的用户体验。

[本节为总结，不直接分析具体文件]

## 附录：集成与使用示例

以下示例展示如何在业务层集成 `AIClient`：

- 非流式 JSON 请求：调用 `complete`，传入系统提示、用户提示与 `jsonMode=true`，解析返回的 JSON。
- 流式请求：调用 `stream`，在 `onDelta` 回调中更新 UI，最终返回完整文本。
- 视觉请求：调用 `completeVision`，传入图片 data URL 与指令，返回纯文本。
- 连通性探测：调用 `testConnection`，返回毫秒耗时，用于健康检查。

参考实现位置：

- 非流式与流式入口：[AIClient.swift:233-254](file://jj-type/Core/AIClient.swift#L233-L254)、[AIClient.swift:304-328](file://jj-type/Core/AIClient.swift#L304-L328)
- 视觉入口：[AIClient.swift:279-291](file://jj-type/Core/AIClient.swift#L279-L291)
- 业务层调用示例：[CleanerAIService.swift:60-85](file://jj-type/Cleaner/CleanerAIService.swift#L60-L85)

**章节来源**
- [AIClient.swift:233-291](file://jj-type/Core/AIClient.swift#L233-L291)
- [CleanerAIService.swift:60-85](file://jj-type/Cleaner/CleanerAIService.swift#L60-L85)