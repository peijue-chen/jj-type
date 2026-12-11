# SSE 流式解析器

<cite>
**本文引用的文件**   
- [SSEParser.swift](file://jj-type/Core/SSEParser.swift)
- [AIClient.swift](file://jj-type/Core/AIClient.swift)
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
10. [附录：API 接口文档](#附录api-接口文档)

## 简介
本技术文档聚焦 JJType 中的 SSE（Server-Sent Events）流式解析器，围绕 SSEParser 的设计模式与实现原理展开，解释其在 OpenAI 兼容 API 的 SSE 响应处理中的数据分块、事件边界检测、缓冲区管理、增量解码、错误提取与连接中断恢复策略。同时提供 consume 方法的使用方式、回调参数说明、异常处理以及性能优化与内存管理的最佳实践。

## 项目结构
SSE 流式解析能力位于 Core 模块中，主要由两个文件协作完成：
- SSEParser.swift：负责将字节流按行切分为 SSE data: 载荷，并支持对部分 JSON 字段的增量预览提取。
- AIClient.swift：封装 OpenAI 兼容的 chat-completions 客户端，包含非流式与流式两种调用路径；在流式分支中使用 SSEParser 进行增量解析，并在 UI 上通过 onDelta 回调推送预览文本。

```mermaid
graph TB
subgraph "Core"
A["AIClient<br/>流式/非流式请求"]
S["SSEParser<br/>SSE 数据分块与预览"]
P["PromptBuilder<br/>思考标签清理/JSON 提取"]
end
subgraph "网络层"
U["URLSession<br/>AsyncBytes/bytes.lines"]
end
A --> U
A --> S
A --> P
S --> P
```

图表来源
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

章节来源
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)

## 核心组件
- SSEParser：纯 Foundation 实现的轻量级 SSE 解析器，具备以下特性：
  - 增量消费：consume(chunk) 接收一个已解码字符串片段，返回所有完整的 data: 载荷。
  - CRLF 安全：基于 UTF-8 视图查找换行符，避免 CRLF 作为单个字符导致的无限缓冲增长。
  - 行尾处理：自动去除末尾 \r，确保跨平台兼容性。
  - flush()：在服务器关闭时，尝试解析未带换行的尾部行。
  - payload(from:)：仅识别以 data: 开头的行，并剥离可选空格前缀。
- PartialJSONField：用于从“可能尚未闭合”的 JSON 文本中提取指定键的字符串值，支持转义序列与代理对解码，适合流式预览。

章节来源
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

## 架构总览
SSE 流式解析的整体流程如下：
- AIClient.stream 发起请求，使用 longSession（长资源超时）获取 AsyncBytes。
- 若 Content-Type 为 text/event-stream，进入 SSE 分支：
  - 逐行读取 bytes.lines，将每行追加到 SSEParser.consume。
  - 对每个 data: 载荷进行 JSON 解码，累积 delta.content 与 delta.reasoning_content。
  - 通过 PartialJSONField 或 PromptBuilder 生成预览文本，并通过 onDelta 回调推送到主线程。
- 若服务端忽略 stream，则回退为整包读取并使用 decodeResponse 解码。
- 错误处理：
  - HTTP 状态码非 2xx：读取错误体，必要时进行 response_format 400 兼容重试。
  - 流中断：若已有可用内容则保留部分结果，否则抛出网络错误。
  - finish_reason=length 且答案不完整：回退为非流式双倍 token 预算重试。

```mermaid
sequenceDiagram
participant Caller as "调用方"
participant Client as "AIClient"
participant Net as "URLSession.AsyncBytes"
participant Parser as "SSEParser"
participant Preview as "PartialJSONField/PromptBuilder"
Caller->>Client : stream(...)
Client->>Net : bytes(for : request)
loop 逐行读取
Net-->>Client : line
Client->>Parser : consume(line + "\\n")
Parser-->>Client : payloads[data : ]
Client->>Client : JSON 解码 StreamChunk
Client->>Preview : previewText(raw, jsonMode)
Preview-->>Client : 预览文本
Client-->>Caller : onDelta(预览文本)
end
Client-->>Caller : finalText(raw, jsonMode)
```

图表来源
- [AIClient.swift:318-467](file://jj-type/Core/AIClient.swift#L318-L467)
- [SSEParser.swift:20-55](file://jj-type/Core/SSEParser.swift#L20-L55)

## 详细组件分析

### SSEParser 设计与实现
- 数据结构与状态
  - buffer：累积未完整行的字符串。
  - consume(chunk)：追加新片段，循环扫描 UTF-8 视图中的换行符，切分行并解析 data: 载荷。
  - flush()：在连接结束时处理尾部无换行的行。
  - payload(from:)：识别 data: 前缀并剥离可选空格。
- 算法要点
  - CRLF 安全：使用 utf8.firstRange(of: [0x0A]) 定位换行，避免 Character 搜索在 CRLF 场景下的失效。
  - 增量解码：每次只返回完整载荷，不阻塞后续数据。
  - 容错性：非法载荷被忽略，半转义序列导致预览提前结束但不影响整体解析。

```mermaid
flowchart TD
Start(["进入 consume"]) --> Append["buffer += chunk"]
Append --> Scan{"找到换行?"}
Scan --> |是| Split["按换行切分行<br/>更新 buffer 为剩余部分"]
Split --> LineClean["去除末尾 \\r"]
LineClean --> Payload{"是否以 data: 开头?"}
Payload --> |是| Emit["收集 payload"]
Payload --> |否| NextScan["继续扫描"]
Emit --> NextScan
NextScan --> Scan
Scan --> |否| Return(["返回已收集的 payloads"])
```

图表来源
- [SSEParser.swift:20-55](file://jj-type/Core/SSEParser.swift#L20-L55)

章节来源
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

### PartialJSONField 增量字段提取
- 目标：在不完整 JSON 文本中提取指定键的字符串值，用于流式预览。
- 行为：
  - 跳过空白，定位 key、冒号与起始引号。
  - 逐字符解析字符串值，处理转义序列（含 \\uXXXX 及代理对）。
  - 遇到未闭合字符串或转义不完整时，返回当前已解析内容或 nil（空则 nil）。
- 适用场景：JSON mode 下优先显示 translation，其次 corrected。

```mermaid
flowchart TD
Entry(["stringValue(for:key,in:text)"]) --> FindKey["查找 \"key\""]
FindKey --> |未找到| NilReturn(["返回 nil"])
FindKey --> SkipWS["跳过空白"]
SkipWS --> CheckColon{"下一个字符是 ':' ?"}
CheckColon --> |否| NilReturn
CheckColon --> CheckQuote{"下一个字符是 '\"' ?"}
CheckQuote --> |否| NilReturn
CheckQuote --> Loop["逐字符解析字符串值"]
Loop --> Escaped{"是否转义?"}
Escaped --> |是| HandleEscape["处理转义序列<br/>\\n \\t \\r \\\" \\\\ / \\uXXXX"]
HandleEscape --> Loop
Escaped --> |否| IsQuote{"是否 '\"' ?"}
IsQuote --> |是| Done(["返回已解析值"])
IsQuote --> |否| AppendChar["追加字符"] --> Loop
```

图表来源
- [SSEParser.swift:62-153](file://jj-type/Core/SSEParser.swift#L62-L153)

章节来源
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

### AIClient 流式处理与错误恢复
- 流式入口：stream(...)
  - 构建请求，设置 Accept: text/event-stream。
  - 使用 longSession 获取 AsyncBytes，检查 HTTP 状态码与 Content-Type。
  - 若为 SSE：
    - 逐行解析，累积 raw 与 rawReasoning。
    - 通过 previewText 生成预览并回调 onDelta。
    - 最终通过 finalText 合成完整 JSON 或纯文本。
  - 若非 SSE：整包读取并复用 decodeResponse。
- 错误与恢复：
  - HTTP 400 且发送了 response_format：进行一次不带 response_format 的重试。
  - 流中断：若 raw 与 rawReasoning 均为空则抛网络错误，否则保留部分结果。
  - finish_reason=length 且答案不完整：回退为非流式双倍 token 预算重试。
  - 服务端错误消息：从 error.message 提取并包装为 AIError.http。

```mermaid
sequenceDiagram
participant Client as "AIClient"
participant Bytes as "AsyncBytes"
participant Parser as "SSEParser"
participant Builder as "PromptBuilder/PartialJSONField"
Client->>Bytes : 读取 lines
loop 每行
Client->>Parser : consume(line + "\\n")
Parser-->>Client : payloads
Client->>Client : JSON 解码 StreamChunk
alt 有 error.message
Client->>Client : 记录 sawError
else 有 delta
Client->>Client : 累积 raw/rawReasoning
Client->>Builder : previewText(raw, jsonMode)
Builder-->>Client : 预览文本
Client-->>Client : onDelta(预览)
end
end
Client->>Client : finalText(raw, jsonMode)
alt finish_reason=length 且答案不完整
Client->>Client : 非流式双倍 token 重试
end
```

图表来源
- [AIClient.swift:318-467](file://jj-type/Core/AIClient.swift#L318-L467)

章节来源
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)

## 依赖关系分析
- AIClient 依赖：
  - URLSession：发起请求与读取流。
  - SSEParser：增量解析 SSE data: 载荷。
  - PromptBuilder：清理思考标签、提取最后有效 JSON、纯文本抽取。
  - PartialJSONField：增量字段提取，用于预览。
- 外部协议：
  - OpenAI 兼容 API：chat/completions，支持 stream=true 与 response_format=json_object。
  - SSE 规范：data: 行、[DONE] 标记、finish_reason 字段。

```mermaid
classDiagram
class AIClient {
+stream(...)
+complete(...)
-decodeResponse(...)
-previewText(...)
-finalText(...)
}
class SSEParser {
+consume(chunk) [String]
+flush() [String]
-payload(from : ) String?
}
class PartialJSONField {
+stringValue(for : in : ) String?
}
class PromptBuilder {
+stripThinkingTags(...)
+extractLastValidJSON(in : )
+extractPlainText(...)
}
AIClient --> SSEParser : "增量解析"
AIClient --> PartialJSONField : "预览字段提取"
AIClient --> PromptBuilder : "清理/提取"
```

图表来源
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

章节来源
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)

## 性能考量
- 分块与缓冲
  - 使用 UTF-8 视图扫描换行符，避免 Character 级别搜索带来的额外开销。
  - 仅在完整行到达时才解析，减少中间态对象创建。
- 预览优化
  - 增量字段提取避免全量 JSON 解码，降低 CPU 占用。
  - 去重预览：仅当预览文本变化时触发 onDelta，减少 UI 刷新频率。
- 网络与超时
  - 长会话使用更长的资源超时，适配长文本流式输出。
  - 非 SSE 回退路径整包读取，复用统一解码逻辑，避免重复实现。
- 内存管理
  - 累积 raw/rawReasoning 用于最终合成，注意大文本场景下的内存峰值。
  - 建议在 UI 层对预览文本做截断或分页展示，避免一次性渲染超大字符串。

[本节为通用指导，不直接分析具体文件]

## 故障排查指南
- 常见错误类型
  - AIError.invalidURL：Base URL 无效。
  - AIError.http(status,message)：HTTP 非 2xx 或服务端错误消息。
  - AIError.noValidResult(truncated)：无有效结果或被截断。
  - AIError.malformedResponse：响应格式异常。
  - AIError.network(message)：网络错误。
- 排查步骤
  - 检查 Content-Type 是否为 text/event-stream，否则走非 SSE 回退路径。
  - 确认服务端是否忽略 stream=true，必要时禁用 response_format 重试。
  - 流中断时，若已有内容则保留部分结果；若无内容则抛出网络错误。
  - finish_reason=length 且答案不完整时，自动回退为非流式双倍 token 预算重试。
  - 查看 DiagnosticLog 日志，定位 sse →/✗/↺/⚠/✓ 等关键节点。

章节来源
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:338-360](file://jj-type/Core/AIClient.swift#L338-L360)
- [AIClient.swift:425-467](file://jj-type/Core/AIClient.swift#L425-L467)

## 结论
SSEParser 以极简设计实现了高鲁棒性的 SSE 数据分块与增量预览，配合 AIClient 的流式处理与错误恢复策略，能够在多种 OpenAI 兼容服务端环境下稳定工作。通过 CRLF 安全、部分 JSON 字段提取、连接中断容忍与 max_tokens 截断重试，系统在可用性、性能与可维护性之间取得良好平衡。

[本节为总结，不直接分析具体文件]

## 附录：API 接口文档

### SSEParser.consume
- 用途：向解析器喂入一个已解码字符串片段，返回所有完整的 data: 载荷。
- 签名要点
  - 输入：chunk（String），可为任意长度的已解码文本。
  - 输出：[String]，所有完整 data: 载荷列表。
- 行为说明
  - 内部维护 buffer，按换行切分行，识别 data: 前缀并剥离可选空格。
  - 支持 CRLF 安全，避免无限缓冲增长。
  - 非法载荷被忽略，不影响后续解析。
- 使用建议
  - 每次读取一行后调用 consume(line + "\n")，确保行边界正确。
  - 在连接结束时调用 flush() 处理尾部无换行的行。

章节来源
- [SSEParser.swift:20-55](file://jj-type/Core/SSEParser.swift#L20-L55)

### SSEParser.flush
- 用途：在服务器关闭时，尝试解析未带换行的尾部行。
- 输出：[String]，可能的最后一个 data: 载荷。

章节来源
- [SSEParser.swift:41-48](file://jj-type/Core/SSEParser.swift#L41-L48)

### PartialJSONField.stringValue
- 用途：从可能未闭合的 JSON 文本中提取指定键的字符串值，用于流式预览。
- 输入：key（String），text（String）。
- 输出：String?，若找到且可解析则返回值，否则 nil。
- 行为说明
  - 支持转义序列与代理对解码。
  - 遇到未闭合字符串或转义不完整时，返回已解析内容或 nil。

章节来源
- [SSEParser.swift:62-153](file://jj-type/Core/SSEParser.swift#L62-L153)

### AIClient.stream
- 用途：发起流式请求，增量推送预览文本，返回最终文本。
- 参数
  - provider：ProviderConfig，包含 baseURL、model 等。
  - apiKey：鉴权令牌。
  - systemPrompt：系统提示词。
  - userPrompt：用户提示词。
  - jsonMode：是否以 JSON 模式解码（默认 true）。
  - onDelta：@MainActor (String) -> Void，增量回调，推送预览文本。
- 返回值：最终文本（JSON 或纯文本）。
- 错误处理
  - 网络错误：抛出 AIError.network。
  - HTTP 错误：抛出 AIError.http。
  - 无有效结果：抛出 AIError.noValidResult。
  - 格式异常：抛出 AIError.malformedResponse。
- 兼容性
  - 若服务端忽略 stream，自动回退为整包读取并复用 decodeResponse。
  - 若 HTTP 400 且发送了 response_format，自动重试一次不带 response_format。

章节来源
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)