# AI 客户端核心实现

<cite>
**本文引用的文件**   
- [AIClient.swift](file://jj-type/Core/AIClient.swift)
- [SettingsStore.swift](file://jj-type/Core/SettingsStore.swift)
- [PromptBuilder.swift](file://jj-type/Core/PromptBuilder.swift)
- [SSEParser.swift](file://jj-type/Core/SSEParser.swift)
- [AppDelegate.swift](file://jj-type/App/AppDelegate.swift)
</cite>

## 目录

1. [简介](#简介)
2. [项目结构](#项目结构)
3. [核心组件](#核心组件)
4. [架构总览](#架构总览)
5. [详细组件分析](#详细组件分析)
6. [依赖关系分析](#依赖关系分析)
7. [性能与超时控制](#性能与超时控制)
8. [错误处理与恢复策略](#错误处理与恢复策略)
9. [使用示例与最佳实践](#使用示例与最佳实践)
10. [故障排查指南](#故障排查指南)
11. [结论](#结论)

## 简介

本技术文档聚焦于 `AIClient` 类的完整实现，说明其作为 OpenAI 兼容聊天补全客户端的职责边界、三个主要入口点、请求构建机制、URLSession 配置管理、超时控制策略、多模态消息结构、JSON 序列化、响应格式选项、错误处理、重试逻辑、截断处理以及 JSON 模式与纯文本模式的差异。文档同时给出如何配置不同 AI 服务提供者、发送不同类型请求和处理各种响应格式的指引。

该客户端统一封装了非流式请求、SSE 流式请求和视觉请求三种调用路径，并通过共享的解码器与提示词工具类保证行为一致。

## 项目结构

AI 客户端相关代码集中在 `Core` 模块中，围绕以下文件协作：

- `AIClient.swift`：客户端主类，包含错误枚举、消息结构、请求体、响应体、SSE 分块、会话配置、三个入口方法、请求构建、解码与预览逻辑。
- `SettingsStore.swift`：定义 `ProviderConfig`，用于持久化和管理 AI 服务提供者信息。
- `PromptBuilder.swift`：提供思考标签清理、围栏清理、有效 JSON 提取等提示词后处理工具。
- `SSEParser.swift`：增量解析 SSE 数据流，并支持从部分 JSON 中提取字段值以进行实时预览。
- `AppDelegate.swift`：在应用层调用视觉请求，展示结果或错误。

```mermaid
graph TB
A["应用层<br/>AppDelegate"] --> B["AIClient<br/>三个入口点"]
B --> C["ProviderConfig<br/>服务提供者配置"]
B --> D["Message<br/>多模态消息"]
B --> E["RequestBody<br/>JSON 请求体"]
B --> F["ResponseFormat<br/>响应格式选项"]
B --> G["URLSession<br/>短请求与会话"]
B --> H["SSEParser<br/>SSE 增量解析"]
B --> I["PromptBuilder<br/>提示词后处理"]
B --> J["AIError<br/>错误类型"]
```

**图表来源**
- [AIClient.swift:20-654](file://jj-type/Core/AIClient.swift#L20-L654)
- [SettingsStore.swift:11-16](file://jj-type/Core/SettingsStore.swift#L11-L16)
- [PromptBuilder.swift:250-271](file://jj-type/Core/PromptBuilder.swift#L250-L271)
- [SSEParser.swift:15-70](file://jj-type/Core/SSEParser.swift#L15-L70)

**章节来源**
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [SettingsStore.swift:1-511](file://jj-type/Core/SettingsStore.swift#L1-L511)
- [PromptBuilder.swift:155-271](file://jj-type/Core/PromptBuilder.swift#L155-L271)
- [SSEParser.swift:1-70](file://jj-type/Core/SSEParser.swift#L1-L70)
- [AppDelegate.swift:1822-1841](file://jj-type/App/AppDelegate.swift#L1822-L1841)

## 核心组件

`AIClient` 是 OpenAI 兼容聊天补全客户端的核心类，负责：

- 非流式请求 `complete()`
- SSE 流式请求 `stream()`
- 视觉请求 `completeVision()`
- 连接探测 `testConnection()`
- 请求构建 `makeRequest()`
- 响应解码 `decodeResponse()`
- 预览与最终文本处理 `previewText()`、`finalText()`
- 错误类型 `AIError`
- 多模态消息 `Message`
- 请求体 `RequestBody`
- 响应格式 `ResponseFormat`
- 会话配置 `session` 与 `longSession`

这些组件共同实现了统一的请求生命周期：构建请求、选择会话、发送网络请求、解析响应、处理错误、必要时重试。

**章节来源**
- [AIClient.swift:20-654](file://jj-type/Core/AIClient.swift#L20-L654)

## 架构总览

下图展示了 `AIClient` 与外部依赖及内部组件的交互关系。

```mermaid
classDiagram
class AIClient {
+complete(provider, apiKey, systemPrompt, userPrompt, jsonMode) String
+stream(provider, apiKey, systemPrompt, userPrompt, jsonMode, onDelta) String
+completeVision(provider, apiKey, systemPrompt, userPrompt, imageDataURL) String
-attempt(provider, apiKey, messages, maxTokens, jsonMode, timeout, useLongSession) Completion
-send(provider, apiKey, messages, responseFormat, maxTokens, timeout, useLongSession) Completion
-makeRequest(provider, apiKey, messages, responseFormat, maxTokens, timeout, stream) URLRequest
-decodeResponse(data, jsonMode) Completion
-previewText(raw, jsonMode) String
-finalText(raw, jsonMode) String
-session : URLSession
-longSession : URLSession
}
class ProviderConfig {
+id UUID
+name String
+baseURL String
+model String
}
class Message {
+role String
+parts Array
+reasoningContent String?
+textContent String
}
class RequestBody {
+model String
+messages Array
+temperature Double
+response_format ResponseFormat?
+max_tokens Int?
+stream Bool?
}
class ResponseFormat {
+type String
}
class SSEParser {
+consume(line) Array
}
class PromptBuilder {
+stripThinkingTags(text) String
+stripFences(text) String
+extractLastValidJSON(in) String?
+extractPlainText(text) String
}
class AIError {
+invalidURL(String)
+http(Int, String)
+noValidResult(Bool)
+malformedResponse
+network(String)
}
AIClient --> ProviderConfig : "使用"
AIClient --> Message : "构建"
AIClient --> RequestBody : "序列化"
AIClient --> ResponseFormat : "配置"
AIClient --> SSEParser : "SSE 解析"
AIClient --> PromptBuilder : "后处理"
AIClient --> AIError : "抛出"
```

**图表来源**
- [AIClient.swift:20-654](file://jj-type/Core/AIClient.swift#L20-L654)
- [SettingsStore.swift:11-16](file://jj-type/Core/SettingsStore.swift#L11-L16)
- [PromptBuilder.swift:250-271](file://jj-type/Core/PromptBuilder.swift#L250-L271)
- [SSEParser.swift:15-70](file://jj-type/Core/SSEParser.swift#L15-L70)

## 详细组件分析

### 三个主要入口点

#### 非流式请求 complete()

`complete()` 用于普通文本补全，默认启用 JSON 模式，适合需要结构化输出的场景。它先尝试一次最大 token 为 4096 的请求；如果返回内容为空且完成原因为长度截断，则自动重试一次并将最大 token 提升到 8192。若仍无有效结果，抛出 `AIError.noValidResult(truncated:)`。

该方法通过 `attempt()` 统一处理响应格式 400 兼容性回退：当服务端拒绝 `response_format` 时，会再次发送不带该字段的请求。

#### 流式请求 stream()

`stream()` 使用 SSE 流式传输，回调 `onDelta` 输出已累积的纯文本预览。它优先使用长会话 `longSession`，并在收到非 SSE 响应时自动降级为一次性读取并复用共享解码器。若服务端返回 HTTP 400 且当前发送了 `response_format`，则自动重试一次不携带该字段。

流式过程中会累积 `delta.content` 与 `delta.reasoning_content`，并根据 JSON 模式决定是否仅显示结构化字段值。若流结束前未完成有效答案且完成原因为长度截断，则降级为非流式重试。

#### 视觉请求 completeVision()

`completeVision()` 接收一张图片的 data URL 与一条用户指令，构造包含文本与图片的消息，并使用长会话与非 JSON 模式。它同样检查返回内容是否为空，为空时抛出 `AIError.noValidResult(truncated:)`。

```mermaid
sequenceDiagram
participant Caller as "调用方"
participant Client as "AIClient"
participant Session as "URLSession"
participant Server as "AI 服务"
Caller->>Client : "completeVision(provider, apiKey, systemPrompt, userPrompt, imageDataURL)"
Client->>Client : "构造系统消息与用户消息含图片"
Client->>Client : "attempt(messages, maxTokens=4096, jsonMode=false, useLongSession=true)"
Client->>Server : "POST /chat/completions"
Server-->>Client : "ResponseBody"
Client->>Client : "decodeResponse(data, jsonMode=false)"
alt "返回内容为空"
Client-->>Caller : "抛出 AIError.noValidResult(truncated)"
else "返回内容有效"
Client-->>Caller : "返回文本"
end
```

**图表来源**
- [AIClient.swift:274-291](file://jj-type/Core/AIClient.swift#L274-L291)
- [AIClient.swift:482-498](file://jj-type/Core/AIClient.swift#L482-L498)
- [AIClient.swift:536-565](file://jj-type/Core/AIClient.swift#L536-L565)

**章节来源**
- [AIClient.swift:220-291](file://jj-type/Core/AIClient.swift#L220-L291)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)

### 请求构建机制

`makeRequest()` 负责将 `ProviderConfig`、API Key、消息列表、响应格式、最大 token、超时与流标志转换为 `URLRequest`：

- 拼接基础 URL 与 `/chat/completions` 路径
- 设置 `Content-Type: application/json`
- 设置 `Authorization: Bearer <apiKey>`
- 流式请求时设置 `Accept: text/event-stream`
- 可选覆盖 `timeoutInterval`
- 将 `RequestBody` 序列化为 JSON 写入请求体

```mermaid
flowchart TD
Start(["开始构建请求"]) --> TrimBase["清理 Base URL 空白字符"]
TrimBase --> AppendPath["拼接 /chat/completions"]
AppendPath --> ValidateURL{"URL 有效?"}
ValidateURL --> |否| ThrowInvalid["抛出 AIError.invalidURL"]
ValidateURL --> |是| SetHeaders["设置 Content-Type 与 Authorization"]
SetHeaders --> StreamCheck{"是否流式?"}
StreamCheck --> |是| SetAccept["设置 Accept: text/event-stream"]
StreamCheck --> |否| SkipAccept["跳过 Accept"]
SetAccept --> TimeoutCheck{"是否指定超时?"}
SkipAccept --> TimeoutCheck
TimeoutCheck --> |是| SetTimeout["设置 request.timeoutInterval"]
TimeoutCheck --> |否| EncodeBody["序列化 RequestBody"]
SetTimeout --> EncodeBody
EncodeBody --> ReturnRequest["返回 URLRequest"]
ThrowInvalid --> End(["结束"])
ReturnRequest --> End
```

**图表来源**
- [AIClient.swift:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

**章节来源**
- [AIClient.swift:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

### URLSession 配置管理与超时控制

客户端维护两个静态会话：

- `session`：短请求会话，请求与资源超时均为 30 秒，适用于普通补全与连接探测
- `longSession`：长请求会话，请求超时 60 秒、资源超时 300 秒，适用于流式与视觉请求

`send()` 根据 `useLongSession` 参数选择会话；`stream()` 始终使用 `longSession`；`completeVision()` 也使用 `longSession`。

**章节来源**
- [AIClient.swift:203-218](file://jj-type/Core/AIClient.swift#L203-L218)
- [AIClient.swift:500-529](file://jj-type/Core/AIClient.swift#L500-L529)

### Message 结构体的多模态支持

`Message` 支持文本与图片两种内容部分：

- 单文本部分编码为字符串，保持与旧版一致的线格式
- 多模态部分编码为 OpenAI 兼容的内容数组，其中图片部分使用 `image_url` 字段
- 支持推理模型返回的 `reasoning_content` 字段
- 提供 `textContent` 属性聚合所有文本部分

```mermaid
classDiagram
class Message {
+role String
+parts Array
+reasoningContent String?
+textContent String
}
class Part {
<<enumeration>>
text(String)
imageURL(String)
}
class ContentPart {
+type String
+text String?
+imageURL ImageURL?
}
class ImageURL {
+url String
}
Message --> Part : "包含"
Message --> ContentPart : "编码"
ContentPart --> ImageURL : "引用"
```

**图表来源**
- [AIClient.swift:45-143](file://jj-type/Core/AIClient.swift#L45-L143)

**章节来源**
- [AIClient.swift:45-143](file://jj-type/Core/AIClient.swift#L45-L143)

### RequestBody 的 JSON 序列化

`RequestBody` 包含模型名称、消息列表、温度、响应格式、最大 token 与流标志。它通过 `JSONEncoder` 序列化为 JSON 请求体。`ResponseFormat` 目前仅支持 `json_object` 类型。

**章节来源**
- [AIClient.swift:145-167](file://jj-type/Core/AIClient.swift#L145-L167)
- [AIClient.swift:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

### ResponseFormat 的配置选项

`ResponseFormat` 是一个简单的 Codable 结构，包含 `type` 字段。当前唯一预置值为 `jsonObject`，对应 `json_object`。当 `jsonMode` 为真时，请求会携带该字段；当服务端返回 HTTP 400 时，客户端会自动重试不带该字段的请求。

**章节来源**
- [AIClient.swift:145-148](file://jj-type/Core/AIClient.swift#L145-L148)
- [AIClient.swift:482-498](file://jj-type/Core/AIClient.swift#L482-L498)

### 错误处理机制

`AIError` 枚举定义了五种错误类型：

- `invalidURL`：无效的服务地址
- `http`：HTTP 状态码与服务器消息
- `noValidResult`：未包含有效结果，可区分是否被截断
- `malformedResponse`：响应格式异常
- `network`：网络错误

HTTP 状态码处理集中在 `send()` 与 `stream()` 中，非 2xx 状态码会尝试解析服务器错误消息并抛出 `AIError.http`。网络异常统一包装为 `AIError.network`。

**章节来源**
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:500-529](file://jj-type/Core/AIClient.swift#L500-L529)
- [AIClient.swift:332-360](file://jj-type/Core/AIClient.swift#L332-L360)

### 重试逻辑与截断处理

- `complete()` 在内容为空且完成原因为长度截断时，自动重试一次并将最大 token 翻倍
- `stream()` 在流结束前未完成有效答案且完成原因为长度截断时，降级为非流式重试
- `attempt()` 在收到 HTTP 400 且当前启用 JSON 模式时，自动重试不带 `response_format` 的请求
- `stream()` 在收到 HTTP 400 且当前发送了 `response_format` 时，自动重试不带该字段的请求

截断判断依据为 `finish_reason == "length"`，并结合 `Completion.text` 是否为空决定抛出何种 `AIError.noValidResult`。

**章节来源**
- [AIClient.swift:233-254](file://jj-type/Core/AIClient.swift#L233-L254)
- [AIClient.swift:449-461](file://jj-type/Core/AIClient.swift#L449-L461)
- [AIClient.swift:482-498](file://jj-type/Core/AIClient.swift#L482-L498)

### JSON 模式与平铺模式的差异

- **JSON 模式**：请求携带 `response_format: json_object`，解码时优先从 `content` 提取文本，其次从 `reasoning_content` 提取最后一个有效 JSON 对象，最后回退到已完成的 `translation` 与 `corrected` 字段
- **平铺模式**：不携带 `response_format`，解码时优先从 `content` 提取文本，其次从 `reasoning_content` 提取纯文本
- **流式预览**：JSON 模式仅显示正在增长的 `translation` 或 `corrected` 字段值；平铺模式显示去除思考标签后的文本

**章节来源**
- [AIClient.swift:536-595](file://jj-type/Core/AIClient.swift#L536-L595)
- [PromptBuilder.swift:250-271](file://jj-type/Core/PromptBuilder.swift#L250-L271)

## 依赖关系分析

`AIClient` 依赖以下组件：

- `ProviderConfig`：服务提供者配置
- `Message`：多模态消息
- `RequestBody`：请求体
- `ResponseFormat`：响应格式
- `SSEParser`：SSE 增量解析
- `PromptBuilder`：提示词后处理
- `URLSession`：网络会话
- `AIError`：错误类型

```mermaid
graph LR
AIClient --> ProviderConfig
AIClient --> Message
AIClient --> RequestBody
AIClient --> ResponseFormat
AIClient --> SSEParser
AIClient --> PromptBuilder
AIClient --> URLSession
AIClient --> AIError
```

**图表来源**
- [AIClient.swift:20-654](file://jj-type/Core/AIClient.swift#L20-L654)
- [SettingsStore.swift:11-16](file://jj-type/Core/SettingsStore.swift#L11-L16)

**章节来源**
- [AIClient.swift:20-654](file://jj-type/Core/AIClient.swift#L20-L654)
- [SettingsStore.swift:11-16](file://jj-type/Core/SettingsStore.swift#L11-L16)

## 性能与超时控制

- 短请求会话使用 30 秒请求与资源超时，适合快速探测与普通补全
- 长请求会话使用 60 秒请求超时与 300 秒资源超时，避免长段落流式生成被提前中断
- 流式请求在中间断开时，若已累积内容则保留部分结果，否则抛出网络错误
- 截断时自动重试并提升最大 token，减少因长度限制导致的失败

**章节来源**
- [AIClient.swift:203-218](file://jj-type/Core/AIClient.swift#L203-L218)
- [AIClient.swift:425-432](file://jj-type/Core/AIClient.swift#L425-L432)
- [AIClient.swift:449-461](file://jj-type/Core/AIClient.swift#L449-L461)

## 错误处理与恢复策略

错误处理遵循以下原则：

- 网络异常统一包装为 `AIError.network`
- HTTP 非 2xx 状态码尝试解析服务器错误消息并抛出 `AIError.http`
- 响应解码失败抛出 `AIError.malformedResponse`
- 无有效结果时抛出 `AIError.noValidResult(truncated:)`
- URL 构建失败抛出 `AIError.invalidURL`

恢复策略包括：

- HTTP 400 且启用 JSON 模式时自动重试不带 `response_format`
- 流式请求在非 SSE 响应时降级为一次性读取并复用解码器
- 截断时自动重试并提升最大 token
- 流式中间断开时保留已有内容

**章节来源**
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:332-360](file://jj-type/Core/AIClient.swift#L332-L360)
- [AIClient.swift:482-498](file://jj-type/Core/AIClient.swift#L482-L498)

## 使用示例与最佳实践

### 配置不同的 AI 服务提供者

服务提供者通过 `ProviderConfig` 配置，包含标识、名称、基础 URL 与模型名称。API Key 由钥匙串存储，不在配置对象中直接暴露。

```swift
// 示例路径：SettingsStore.swift 中的 ProviderConfig 定义
```

**章节来源**
- [SettingsStore.swift:11-16](file://jj-type/Core/SettingsStore.swift#L11-L16)

### 发送不同类型的请求

- 普通文本补全：调用 `complete()`，默认 JSON 模式
- 流式文本补全：调用 `stream()`，传入 `onDelta` 回调
- 视觉请求：调用 `completeVision()`，传入图片 data URL

```swift
// 示例路径：AIClient.swift 中的三个入口方法
```

**章节来源**
- [AIClient.swift:220-291](file://jj-type/Core/AIClient.swift#L220-L291)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)

### 处理各种响应格式

- JSON 模式：优先提取结构化 JSON，回退到已完成字段
- 平铺模式：提取纯文本，去除思考标签
- 流式预览：JSON 模式仅显示增长字段值，平铺模式显示清理后的文本

```swift
// 示例路径：AIClient.swift 中的 decodeResponse、previewText、finalText
```

**章节来源**
- [AIClient.swift:536-595](file://jj-type/Core/AIClient.swift#L536-L595)

## 故障排查指南

常见问题与定位方式：

- **无效的服务地址**：检查 `ProviderConfig.baseURL` 是否正确，错误类型为 `AIError.invalidURL`
- **HTTP 状态码错误**：查看日志中的状态码与服务器消息，错误类型为 `AIError.http`
- **响应格式异常**：确认服务端返回符合 OpenAI 兼容格式，错误类型为 `AIError.malformedResponse`
- **网络错误**：检查网络连接与代理设置，错误类型为 `AIError.network`
- **无有效结果**：确认模型是否返回内容，可能因截断导致，错误类型为 `AIError.noValidResult`

日志记录位置：

- 网络请求成功与失败
- SSE 流式事件解析
- HTTP 状态码与服务器消息
- 解码结果与完成原因

**章节来源**
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:500-529](file://jj-type/Core/AIClient.swift#L500-L529)
- [AIClient.swift:332-360](file://jj-type/Core/AIClient.swift#L332-L360)

## 结论

`AIClient` 提供了统一、健壮且兼容多种服务端的 AI 客户端实现。它通过三个入口点覆盖普通文本、流式文本与视觉请求，通过共享解码器与提示词工具保证行为一致，通过错误枚举与恢复策略提升鲁棒性。合理配置 `ProviderConfig`、选择合适的会话与超时策略、理解 JSON 模式与平铺模式的差异，是稳定集成该客户端的关键。