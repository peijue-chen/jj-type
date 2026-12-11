# AI 服务客户端

<cite>
**本文引用的文件**
- [AIClient.swift](file://jj-type/Core/AIClient.swift)
- [PromptBuilder.swift](file://jj-type/Core/PromptBuilder.swift)
- [LanguageRouter.swift](file://jj-type/Core/LanguageRouter.swift)
- [SSEParser.swift](file://jj-type/Core/SSEParser.swift)
- [AppDelegate.swift](file://jj-type/App/AppDelegate.swift)
- [ai-pipeline.md](file://openwiki/architecture/ai-pipeline.md)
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
10. [附录：API 接口与集成示例](#附录api-接口与集成示例)

## 简介

本技术文档聚焦 JJType 的 AI 服务客户端，围绕以下目标展开：

- 解释 AIClient 对 OpenAI 兼容 API 的封装设计，包括 HTTP 请求构建、认证处理、响应解析。
- 详细说明 SSE 流式响应的处理机制，包括连接管理、数据流解析和错误恢复。
- 描述 PromptBuilder 的智能提示词生成系统，包括上下文分析、语言检测和模板填充。
- 解释 LanguageRouter 的语言识别和路由逻辑，包括多语言支持和翻译模式选择。
- 说明重试机制、超时处理和网络异常恢复策略。
- 提供完整的 API 接口文档，包括异步调用方法、回调处理和错误代码说明。
- 为开发者提供集成示例和性能优化建议。

该客户端以“OpenAI 兼容”为目标，统一了非流式、流式、视觉输入三种调用路径，并通过 PromptBuilder 强制 JSON 输出契约，从而让翻译、语法修正、快速动作等上层功能共享同一套解析与容错逻辑。

## 项目结构

AI 相关能力集中在 `Core` 目录中，由四个核心文件组成：

- `AIClient.swift`：HTTP 请求、认证、SSE 流式解析、重试与超时、错误模型。
- `PromptBuilder.swift`：提示词构造、JSON 提取、思考标签清理、纯文本回退。
- `LanguageRouter.swift`：本地语言检测、翻译模式分支。
- `SSEParser.swift`：SSE 增量解析、部分 JSON 字段预览。

应用层通过 `AppDelegate.swift` 将上述组件串联起来，形成从用户输入到 AI 结果展示的完整流水线。

```mermaid
graph TB
subgraph "应用层"
App["AppDelegate<br/>翻译窗口 / 快捷动作"]
end
subgraph "AI 客户端层"
Client["AIClient<br/>HTTP / SSE / 重试 / 超时"]
Parser["SSEParser<br/>SSE 增量解析"]
end
subgraph "提示与语言层"
Builder["PromptBuilder<br/>提示词 / JSON 提取"]
Router["LanguageRouter<br/>语言检测 / 模式分支"]
end
App --> Router
App --> Builder
App --> Client
Client --> Parser
Client --> Builder
```

**图表来源**
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)
- [LanguageRouter.swift:1-74](file://jj-type/Core/LanguageRouter.swift#L1-L74)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [AppDelegate.swift:1323-1568](file://jj-type/App/AppDelegate.swift#L1323-L1568)

**章节来源**
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)
- [LanguageRouter.swift:1-74](file://jj-type/Core/LanguageRouter.swift#L1-L74)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [AppDelegate.swift:1323-1568](file://jj-type/App/AppDelegate.swift#L1323-L1568)

## 核心组件

### AIClient：OpenAI 兼容客户端

AIClient 是 AI 能力的统一入口，提供三类调用：

- 非流式 `complete()`：适用于短查询、快速动作和兜底重试。
- 流式 `stream()`：适用于长段落翻译、实时预览。
- 视觉 `completeVision()`：一张图片加一条指令，用于截图理解。

它维护两个 URLSession：

- 短会话：默认 30 秒请求与资源超时，用于连接探测和普通请求。
- 长会话：60 秒请求、300 秒资源超时，用于流式和视觉请求，避免长段落被提前中断。

认证通过 `Authorization: Bearer <apiKey>` 头完成；Base URL 拼接 `/chat/completions`；请求体包含模型、消息、温度、可选的 `response_format`、最大 token 数和流标志。

**章节来源**
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [AIClient.swift:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

### PromptBuilder：智能提示词与结果提取

PromptBuilder 负责两件事：

- 构造英文系统提示词，强制返回 `{"corrected": "...", "translation": "..."}` 的 JSON 对象。
- 从模型输出中提取有效结果，支持思考标签清理、代码围栏清理、最后有效 JSON 查找、纯文本回退。

它根据 `TranslateMode` 与 `DetectedLanguage` 组合出不同的任务指令，确保提示词不与应用 UI 语言冲突，同时保持严格的 JSON 契约。

**章节来源**
- [PromptBuilder.swift:23-101](file://jj-type/Core/PromptBuilder.swift#L23-L101)
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)
- [PromptBuilder.swift:206-270](file://jj-type/Core/PromptBuilder.swift#L206-L270)

### LanguageRouter：语言识别与路由

LanguageRouter 提供本地快速语言预检：

- 先判断是否同时包含 CJK 与拉丁字符，得到“混合”。
- 再判断是否包含 CJK，得到“中文”。
- 否则使用 `NLLanguageRecognizer` 判断英语、简体中文或繁体中文，其余归为“其他”。

它输出 `TranslationTask`，其中携带 `DetectedLanguage`，供 PromptBuilder 决定翻译方向与是否进行语法修正。

**章节来源**
- [LanguageRouter.swift:12-28](file://jj-type/Core/LanguageRouter.swift#L12-L28)
- [LanguageRouter.swift:30-54](file://jj-type/Core/LanguageRouter.swift#L30-L54)
- [LanguageRouter.swift:56-73](file://jj-type/Core/LanguageRouter.swift#L56-L73)

### SSEParser：SSE 增量解析与部分 JSON 预览

SSEParser 将字节流按行切分为 `data:` 负载，并支持跨 chunk 的缓冲。它还提供 `PartialJSONField`，用于在流式过程中提取尚未闭合的 JSON 字段值，从而实现“边写边看”的预览体验。

**章节来源**
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

## 架构总览

下图展示从用户输入到 AI 结果展示的端到端流程。应用层先做语言检测与提示词构造，再通过 AIClient 发起请求；流式场景下，SSEParser 逐块解析，PromptBuilder 负责最终解析与容错。

```mermaid
sequenceDiagram
participant User as "用户"
participant App as "AppDelegate"
participant Router as "LanguageRouter"
participant Builder as "PromptBuilder"
participant Client as "AIClient"
participant Network as "URLSession"
participant Parser as "SSEParser"
User->>App : "触发翻译 / 修正"
App->>Router : "makeTask(text)"
Router-->>App : "DetectedLanguage"
App->>Builder : "systemPrompt(mode, language)"
App->>Builder : "userPrompt(text, mode)"
App->>Client : "stream(...) 或 complete(...)"
Client->>Network : "POST /chat/completions"
alt "SSE 流"
Network-->>Client : "text/event-stream"
loop "逐行读取"
Client->>Parser : "consume(line)"
Parser-->>Client : "payloads"
Client->>Builder : "previewText / finalText"
Client-->>App : "onDelta(preview)"
end
else "非流式"
Network-->>Client : "JSON 响应"
Client->>Builder : "decodeResponse / parse"
end
Client-->>App : "最终文本"
App-->>User : "显示结果"
```

**图表来源**
- [AppDelegate.swift:1323-1568](file://jj-type/App/AppDelegate.swift#L1323-L1568)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)

## 详细组件分析

### AIClient 组件分析

AIClient 的核心职责包括：

- 构建 OpenAI 兼容请求体，包括消息数组、温度、可选的 `response_format`、最大 token 数与流标志。
- 处理 HTTP 状态码与服务器错误体，抛出结构化 `AIError`。
- 在非流式场景中，当推理内容被截断时自动重试一次，并将最大 token 预算翻倍。
- 在流式场景中，兼容忽略 `stream: true` 的服务，回退为整包 JSON 解码。
- 在流式场景中，若收到 `finish_reason: length` 且答案不完整，则回退为非流式双倍预算重试。

```mermaid
classDiagram
class AIClient {
+complete(provider, apiKey, systemPrompt, userPrompt, jsonMode) String
+stream(provider, apiKey, systemPrompt, userPrompt, jsonMode, onDelta) String
+completeVision(provider, apiKey, systemPrompt, userPrompt, imageDataURL) String
-attempt(provider, apiKey, messages, maxTokens, jsonMode, timeout, useLongSession) Completion
-send(provider, apiKey, messages, responseFormat, maxTokens, timeout, useLongSession) Completion
-decodeResponse(data, jsonMode) Completion
-makeRequest(provider, apiKey, messages, responseFormat, maxTokens, timeout, stream) URLRequest
}
class Message {
+role String
+parts Part[]
+reasoningContent String?
+textContent String
}
class RequestBody {
+model String
+messages Message[]
+temperature Double
+response_format ResponseFormat?
+max_tokens Int?
+stream Bool?
}
class ResponseBody {
+choices Choice[]?
+error APIErrorBody?
}
class StreamChunk {
+choices StreamChoice[]?
+error APIErrorBody?
}
AIClient --> Message : "创建与解析"
AIClient --> RequestBody : "编码请求体"
AIClient --> ResponseBody : "解析响应体"
AIClient --> StreamChunk : "解析 SSE 分片"
```

**图表来源**
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [AIClient.swift:222-291](file://jj-type/Core/AIClient.swift#L222-L291)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [AIClient.swift:531-595](file://jj-type/Core/AIClient.swift#L531-L595)

#### 流式处理时序

```mermaid
sequenceDiagram
participant Caller as "调用方"
participant Client as "AIClient.stream"
participant Session as "URLSession"
participant Parser as "SSEParser"
participant Builder as "PromptBuilder"
Caller->>Client : "stream(systemPrompt, userPrompt, jsonMode, onDelta)"
Client->>Client : "makeRequest(stream=true)"
Client->>Session : "bytes(for : request)"
Session-->>Client : "AsyncBytes + HTTPURLResponse"
alt "非 SSE 内容类型"
Client->>Session : "读取完整 body"
Client->>Builder : "decodeResponse(body, jsonMode)"
Client-->>Caller : "onDelta(finalText)"
else "SSE 内容类型"
loop "逐行读取"
Client->>Parser : "consume(line)"
Parser-->>Client : "payloads"
Client->>Client : "解析 StreamChunk"
Client->>Builder : "previewText(raw, jsonMode)"
Client-->>Caller : "onDelta(preview)"
end
Client->>Builder : "finalText(raw, jsonMode)"
opt "finish_reason=length 且答案不完整"
Client->>Client : "attempt(maxTokens=8192)"
Client-->>Caller : "替换为最终文本"
end
end
Client-->>Caller : "返回最终文本"
```

**图表来源**
- [AIClient.swift:318-467](file://jj-type/Core/AIClient.swift#L318-L467)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)

**章节来源**
- [AIClient.swift:222-291](file://jj-type/Core/AIClient.swift#L222-L291)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [AIClient.swift:480-529](file://jj-type/Core/AIClient.swift#L480-L529)
- [AIClient.swift:531-595](file://jj-type/Core/AIClient.swift#L531-L595)

### PromptBuilder 组件分析

PromptBuilder 的关键逻辑包括：

- 系统提示词根据 `TranslateMode` 与 `DetectedLanguage` 分支，确保 JSON 契约与任务方向一致。
- 用户提示词根据模式生成简洁的任务描述。
- 解析器先清理思考标签与代码围栏，再扫描所有平衡的 `{...}` 候选，保留最后一个可解码且至少有一个非空字段的 DTO。
- 纯文本回退仅适用于短小且不含花括号的回答。

```mermaid
flowchart TD
Start(["输入模型输出"]) --> Clean["清理思考标签与代码围栏"]
Clean --> TryDTO["尝试解析 lastValidDTO"]
TryDTO --> |成功| ReturnDTO["返回 GrammarResult"]
TryDTO --> |失败| CheckPlain["检查是否为短纯文本"]
CheckPlain --> |是| ReturnPlain["返回 translation 回退"]
CheckPlain --> |否| ReturnNil["返回 nil"]
```

**图表来源**
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)
- [PromptBuilder.swift:136-194](file://jj-type/Core/PromptBuilder.swift#L136-L194)
- [PromptBuilder.swift:206-270](file://jj-type/Core/PromptBuilder.swift#L206-L270)

**章节来源**
- [PromptBuilder.swift:23-101](file://jj-type/Core/PromptBuilder.swift#L23-L101)
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)
- [PromptBuilder.swift:136-194](file://jj-type/Core/PromptBuilder.swift#L136-L194)
- [PromptBuilder.swift:206-270](file://jj-type/Core/PromptBuilder.swift#L206-L270)

### LanguageRouter 组件分析

LanguageRouter 的语言检测顺序如下：

1. 若同时包含 CJK 与拉丁字符，返回“混合”。
2. 若包含 CJK，返回“中文”。
3. 否则使用 `NLLanguageRecognizer` 判断英语、简体中文或繁体中文，其余归为“其他”。

该结果直接流入 PromptBuilder，使提示词不会与应用 UI 语言冲突，同时保证翻译方向正确。

```mermaid
flowchart TD
Input(["输入文本"]) --> Mixed{"同时包含 CJK 与拉丁?"}
Mixed --> |是| DetectMixed["返回 mixed"]
Mixed --> |否| CJK{"包含 CJK?"}
CJK --> |是| DetectChinese["返回 chinese"]
CJK --> |否| NLUse["使用 NLLanguageRecognizer"]
NLUse --> English{"英语?"}
English --> |是| DetectEnglish["返回 english"]
English --> |否| ChineseCheck{"简繁中文?"}
ChineseCheck --> |是| DetectChinese
ChineseCheck --> |否| DetectOther["返回 other"]
```

**图表来源**
- [LanguageRouter.swift:30-54](file://jj-type/Core/LanguageRouter.swift#L30-L54)
- [LanguageRouter.swift:56-73](file://jj-type/Core/LanguageRouter.swift#L56-L73)

**章节来源**
- [LanguageRouter.swift:12-28](file://jj-type/Core/LanguageRouter.swift#L12-L28)
- [LanguageRouter.swift:30-54](file://jj-type/Core/LanguageRouter.swift#L30-L54)
- [LanguageRouter.swift:56-73](file://jj-type/Core/LanguageRouter.swift#L56-L73)

### SSEParser 组件分析

SSEParser 的职责包括：

- 按行拆分 `data:` 负载，支持 CRLF 安全分割。
- 缓冲未完成的行，直到收到换行符。
- 提供 `flush()` 处理服务器提前关闭的情况。
- 提供 `PartialJSONField.stringValue` 从部分 JSON 中提取字符串值，支持转义与 Unicode 代理对。

```mermaid
flowchart TD
Feed(["feed(chunk)"]) --> Split["按换行标量拆分"]
Split --> Line{"行以 data: 开头?"}
Line --> |是| Payload["提取 payload"]
Line --> |否| Skip["跳过该行"]
Payload --> Buffer["追加到 payloads"]
Skip --> Buffer
Buffer --> Return(["返回完整 payloads"])
```

**图表来源**
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

**章节来源**
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

## 依赖关系分析

AI 客户端的依赖关系清晰且低耦合：

- `AppDelegate` 依赖 `LanguageRouter` 与 `PromptBuilder` 构造任务与提示词。
- `AppDelegate` 依赖 `AIClient` 发起请求。
- `AIClient` 依赖 `SSEParser` 解析流式数据。
- `AIClient` 依赖 `PromptBuilder` 进行最终解析与预览。

```mermaid
graph TB
App["AppDelegate"] --> Router["LanguageRouter"]
App --> Builder["PromptBuilder"]
App --> Client["AIClient"]
Client --> Parser["SSEParser"]
Client --> Builder
```

**图表来源**
- [AppDelegate.swift:1323-1568](file://jj-type/App/AppDelegate.swift#L1323-L1568)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)
- [LanguageRouter.swift:30-54](file://jj-type/Core/LanguageRouter.swift#L30-L54)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

**章节来源**
- [AppDelegate.swift:1323-1568](file://jj-type/App/AppDelegate.swift#L1323-L1568)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [PromptBuilder.swift:103-132](file://jj-type/Core/PromptBuilder.swift#L103-L132)
- [LanguageRouter.swift:30-54](file://jj-type/Core/LanguageRouter.swift#L30-L54)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

## 性能考量

- 流式优先：长段落翻译使用 `stream()`，避免 30 秒超时墙，提升用户体验。
- 会话分离：短请求使用 30 秒会话，长请求使用 60 秒请求与 300 秒资源会话。
- 兼容回退：当服务端忽略 `stream: true` 或拒绝 `response_format` 时，自动降级为整包 JSON 解码或移除格式约束。
- 截断重试：非流式与流式均在 `finish_reason: length` 且答案不完整时，自动以双倍 token 预算重试一次。
- 预览优化：流式预览只展示 `translation` 或 `corrected` 字段，避免思考文本泄露。

[本节为通用指导，不直接分析具体文件]

## 故障排查指南

常见错误与处理策略：

- 无效 Base URL：抛出 `invalidURL`，提示检查配置。
- HTTP 错误：抛出 `http(status, message)`，携带服务器错误消息。
- 无有效结果：抛出 `noValidResult(truncated:)`，区分是否被截断。
- 响应格式异常：抛出 `malformedResponse`。
- 网络错误：抛出 `network(message)`，携带底层错误信息。

流式场景中的中间断开仅在没有任何可用内容时才视为致命错误；否则部分答案仍可展示。

**章节来源**
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:330-360](file://jj-type/Core/AIClient.swift#L330-L360)
- [AIClient.swift:425-448](file://jj-type/Core/AIClient.swift#L425-L448)
- [AIClient.swift:517-529](file://jj-type/Core/AIClient.swift#L517-L529)

## 结论

JJType 的 AI 客户端以 OpenAI 兼容 API 为核心，通过统一的请求构建、认证处理、响应解析与 SSE 流式机制，为翻译、语法修正、视觉理解等场景提供稳定而灵活的支撑。PromptBuilder 的严格 JSON 契约与健壮提取逻辑，配合 LanguageRouter 的本地语言检测，使得提示词始终与应用意图一致。重试、超时与网络异常恢复策略进一步提升了鲁棒性。开发者可基于本文档的接口说明与集成示例，快速接入并优化 AI 能力。

[本节为总结，不直接分析具体文件]

## 附录：API 接口与集成示例

### 公共接口

- `complete(provider, apiKey, systemPrompt, userPrompt, jsonMode)`
  - 用途：非流式调用，返回解析后的文本。
  - 参数：
    - `provider`：服务提供者配置。
    - `apiKey`：API Key。
    - `systemPrompt`：系统提示词。
    - `userPrompt`：用户提示词。
    - `jsonMode`：是否强制 JSON 输出契约。
  - 返回值：字符串。
  - 异常：`AIError.invalidURL`、`AIError.http`、`AIError.noValidResult`、`AIError.malformedResponse`、`AIError.network`。

- `stream(provider, apiKey, systemPrompt, userPrompt, jsonMode, onDelta)`
  - 用途：流式调用，实时回调预览文本。
  - 参数：
    - `provider`：服务提供者配置。
    - `apiKey`：API Key。
    - `systemPrompt`：系统提示词。
    - `userPrompt`：用户提示词。
    - `jsonMode`：是否强制 JSON 输出契约。
    - `onDelta`：主线程回调，接收累积预览文本。
  - 返回值：字符串。
  - 异常：同上。

- `completeVision(provider, apiKey, systemPrompt, userPrompt, imageDataURL)`
  - 用途：一张图片加一条指令。
  - 参数：
    - `provider`：服务提供者配置。
    - `apiKey`：API Key。
    - `systemPrompt`：系统提示词。
    - `userPrompt`：用户提示词。
    - `imageDataURL`：图片 Data URL。
  - 返回值：字符串。
  - 异常：同上。

### 集成示例

应用层典型流程如下：

1. 调用 `LanguageRouter.makeTask(text:)` 获取语言检测结果。
2. 调用 `PromptBuilder.systemPrompt(mode:language:)` 与 `PromptBuilder.userPrompt(text:mode:)` 构造提示词。
3. 调用 `AIClient.stream(...)` 或 `AIClient.complete(...)` 发起请求。
4. 流式场景下，在 `onDelta` 中更新 UI 预览。
5. 最终调用 `PromptBuilder.parse(reply)` 解析结果。

```mermaid
sequenceDiagram
participant App as "AppDelegate"
participant Router as "LanguageRouter"
participant Builder as "PromptBuilder"
participant Client as "AIClient"
App->>Router : "makeTask(text)"
Router-->>App : "DetectedLanguage"
App->>Builder : "systemPrompt(mode, language)"
App->>Builder : "userPrompt(text, mode)"
App->>Client : "stream(...) 或 complete(...)"
Client-->>App : "最终文本"
App->>Builder : "parse(reply)"
Builder-->>App : "GrammarResult"
```

**图表来源**
- [AppDelegate.swift:1323-1568](file://jj-type/App/AppDelegate.swift#L1323-L1568)
- [LanguageRouter.swift:30-54](file://jj-type/Core/LanguageRouter.swift#L30-L54)
- [PromptBuilder.swift:23-101](file://jj-type/Core/PromptBuilder.swift#L23-L101)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)

### 错误代码说明

- `invalidURL(baseURL)`：Base URL 无效，请检查配置。
- `http(status, message)`：HTTP 状态码非 2xx，携带服务器错误消息。
- `noValidResult(truncated)`：未包含有效结果，可能已被截断。
- `malformedResponse`：响应体无法解析为预期结构。
- `network(message)`：底层网络错误。

**章节来源**
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:330-360](file://jj-type/Core/AIClient.swift#L330-L360)
- [AIClient.swift:425-448](file://jj-type/Core/AIClient.swift#L425-L448)
- [AIClient.swift:517-529](file://jj-type/Core/AIClient.swift#L517-L529)