# SSE 流式解析器

<cite>
**本文档引用的文件**   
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
10. [附录：API 参考与使用示例](#附录api-参考与使用示例)

## 简介
本技术文档聚焦于 JJType 中的 Server-Sent Events（SSE）流式解析器，围绕 SSEParser 的增量解析机制、与 AIClient 的协作流程、错误恢复策略、内存与性能优化以及调试监控能力进行系统化说明。目标是帮助开发者在流式 AI 响应中正确集成并扩展 SSE 解析能力，同时保障稳定性与可观测性。

## 项目结构
- Core 模块包含两个关键文件：
  - SSEParser.swift：实现 SSE 字节流缓冲、事件分割与协议解析算法，并提供部分 JSON 字段提取能力。
  - AIClient.swift：封装 OpenAI 兼容的聊天补全客户端，提供非流式、视觉和 SSE 流式三种入口，内部组合 SSEParser 完成流式数据解析与结果合成。

```mermaid
graph TB
subgraph "Core"
A["AIClient<br/>流式/非流式/视觉"]
P["SSEParser<br/>SSE 行缓冲 + payload 提取"]
J["PartialJSONField<br/>部分 JSON 字段提取"]
end
A --> P
A --> J
```

图表来源
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [SSEParser.swift:61-153](file://jj-type/Core/SSEParser.swift#L61-L153)

章节来源
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)

## 核心组件
- SSEParser：负责将解码后的字符串行按 SSE 协议切分为 data: payload，支持跨行缓冲、CRLF 安全分割、尾行 flush 与 payload 提取。
- PartialJSONField：从可能不完整的 JSON 文本中提取指定键的值，用于 UI 实时预览；对转义与 Unicode 代理对进行安全处理。
- AIClient：负责网络请求、SSE 流读取、错误恢复、进度回调与最终结果合成；在流式模式下组合 SSEParser 与 PartialJSONField。

章节来源
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [SSEParser.swift:61-153](file://jj-type/Core/SSEParser.swift#L61-L153)
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)

## 架构总览
SSE 流式解析的整体流程如下：
- AIClient 发起流式请求，获取 AsyncBytes 流。
- 逐行读取后交给 SSEParser.consume 进行增量解析，产出 data: payload。
- 每个 payload 被解码为 StreamChunk，累积 delta.content 与 delta.reasoning_content。
- 通过 PartialJSONField 或思考标签剥离生成预览文本，并通过 onDelta 回调推送给 UI。
- 流结束后进行最终文本合成，必要时触发重试或回退逻辑。

```mermaid
sequenceDiagram
participant Client as "调用方"
participant AC as "AIClient.stream"
participant Net as "URLSession.bytes"
participant SP as "SSEParser"
participant PJ as "PartialJSONField"
participant UI as "onDelta 回调"
Client->>AC : 调用 stream(...)
AC->>Net : bytes(for : request)
loop 逐行读取
Net-->>AC : line
AC->>SP : consume(line + "\\n")
SP-->>AC : payloads[data...]
AC->>AC : decode(StreamChunk)
AC->>PJ : previewText(raw/rawReasoning, jsonMode)
PJ-->>AC : 预览文本
AC->>UI : onDelta(预览文本)
end
AC->>AC : finalText(raw, jsonMode)
AC-->>Client : 返回最终文本
```

图表来源
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [SSEParser.swift:61-153](file://jj-type/Core/SSEParser.swift#L61-L153)

## 详细组件分析

### SSEParser：流式数据处理机制
- 字节流缓冲与行分割
  - 维护一个 buffer 字符串，每次 consume 追加新 chunk，基于 UTF-8 视图查找换行符（0x0A），确保 CRLF 安全分割，避免以 Character 搜索导致的无限增长问题。
  - 每行去除尾部 \r，再交由 payload 提取逻辑。
- 事件分割与协议解析
  - payload 仅接受以 "data:" 开头的行，跳过可选空格，返回纯负载值。
  - flush 方法处理服务器提前关闭导致的不完整尾行，保证最后一次 payload 能被提取。
- 复杂度与内存
  - 时间复杂度近似 O(n)，其中 n 为已消费字节数；空间复杂度取决于 buffer 大小，随流增长而线性增加，直到行结束释放。
- 健壮性
  - 对畸形行直接忽略；半写转义在预览阶段安全截断，不影响最终解析。

```mermaid
flowchart TD
Start(["consume(chunk)"]) --> Append["buffer += chunk"]
Append --> FindNL{"找到换行符?"}
FindNL --> |否| ReturnEmpty["返回空 payloads"]
FindNL --> |是| SplitLine["按 0x0A 切分行<br/>更新 buffer 为剩余部分"]
SplitLine --> TrimCR["去除尾部 \\r"]
TrimCR --> ExtractPayload["payload(from: line)"]
ExtractPayload --> HasPayload{"是否 data: 行?"}
HasPayload --> |是| AddPayload["加入 payloads"]
HasPayload --> |否| NextLine["继续下一行"]
AddPayload --> NextLine
NextLine --> FindNL
ReturnEmpty --> End(["返回 payloads"])
```

图表来源
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)

章节来源
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)

### PartialJSONField：部分 JSON 字段提取
- 目标
  - 在不完整 JSON 文本中定位 key，跳过空白，识别冒号与起始引号，逐字符解析字符串值，处理转义序列与 Unicode 代理对。
- 算法要点
  - 遇到反斜杠进入转义模式，支持常见转义字符与 \uXXXX；若 \uXXXX 不完整则安全返回当前结果或 nil。
  - 遇到闭合引号即返回已解析值；未闭合则返回累积值（供 UI 预览）。
- 适用场景
  - 流式预览：在 content 尚未完整时，优先提取 translation/corrected 字段的增量值，避免思考文本泄漏到面板。

```mermaid
flowchart TD
S(["stringValue(for:key,in:text)"]) --> FindKey["查找 \"key\""]
FindKey --> FoundKey{"找到 key?"}
FoundKey --> |否| ReturnNil["返回 nil"]
FoundKey --> |是| SkipWS["跳过空白"]
SkipWS --> CheckColon{"下一个字符是 ':' ?"}
CheckColon --> |否| ReturnNil
CheckColon --> |是| AfterColon["移动到 ':' 之后"]
AfterColon --> SkipWS2["跳过空白"]
SkipWS2 --> CheckQuote{"下一个字符是 '\"' ?"}
CheckQuote --> |否| ReturnNil
CheckQuote --> |是| ParseString["逐字符解析字符串值<br/>处理转义与 \\uXXXX"]
ParseString --> Closed{"遇到闭合引号?"}
Closed --> |是| ReturnVal["返回已解析值"]
Closed --> |否| Eof{"到达文本末尾?"}
Eof --> |是| ReturnPartial["返回部分值或 nil"]
Eof --> |否| ParseString
```

图表来源
- [SSEParser.swift:61-153](file://jj-type/Core/SSEParser.swift#L61-L153)

章节来源
- [SSEParser.swift:61-153](file://jj-type/Core/SSEParser.swift#L61-L153)

### AIClient：与 SSEParser 的协作关系
- 流式数据传输
  - 使用 longSession（60s 请求超时、300s 资源超时）获取 AsyncBytes，逐行读取并交给 SSEParser.consume。
  - 对非 SSE 响应（Content-Type 不包含 text/event-stream）进行整包回退解码，保证兼容性。
- 进度回调与状态同步
  - 通过 onDelta(@MainActor) 推送预览文本；预览源优先 raw，若无内容则回退 rawReasoning。
  - 记录 lastPreview 去重，避免重复 UI 刷新。
- 错误恢复机制
  - 网络中断：捕获 URLError，若 raw 与 rawReasoning 均为空则抛出网络错误；否则保留已有部分结果。
  - 数据损坏：StreamChunk 解码失败直接跳过该行，继续后续解析。
  - 重连与重试：当 finish_reason 为 length 且答案不完整时，回退为非流式请求并以双倍 token 预算重试。
  - 兼容回退：HTTP 400 且发送了 response_format 时，自动重试一次不带 response_format 的请求。
- 最终结果合成
  - finalText 在 JSON 模式下尝试提取最后一个有效 JSON 对象；若不存在，则用 PartialJSONField 提取已完成的 translation/corrected 值，构造最小可用对象。
  - 非 JSON 模式剥离思考标签并裁剪空白。

```mermaid
sequenceDiagram
participant AC as "AIClient"
participant SP as "SSEParser"
participant PJ as "PartialJSONField"
participant DL as "DiagnosticLog"
AC->>AC : makeRequest(..., stream : true)
AC->>AC : longSession.bytes(for : )
loop 逐行
AC->>SP : consume(line+"\\n")
SP-->>AC : payloads
AC->>AC : decode(StreamChunk)
AC->>DL : note("sse → ...")
AC->>PJ : previewText(raw/rawReasoning, jsonMode)
PJ-->>AC : 预览文本
AC->>AC : onDelta(预览文本)
end
AC->>AC : finalText(raw, jsonMode)
AC->>DL : note("sse ✓ ...")
```

图表来源
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [AIClient.swift:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

章节来源
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [AIClient.swift:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

## 依赖关系分析
- SSEParser 依赖 Foundation 的 String、Data、UTF8 视图与 Unicode.Scalar，无外部库耦合。
- AIClient 依赖 URLSession、JSONEncoder/Decoder、PromptBuilder（用于思考标签剥离与 JSON 提取）、DiagnosticLog（日志）。
- 组件间耦合度低：SSEParser 与 PartialJSONField 为纯函数式工具，AIClient 作为编排者组合二者，职责清晰。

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
-skipWhitespace(in,index)
-decodeUnicodeEscape(in,after) (Character,String.Index)?
-hex4(in,from) (UInt32,String.Index)?
}
class AIClient {
+stream(...) async throws -> String
-makeRequest(...) URLRequest
-decodeResponse(data,jsonMode) Completion
-previewText(raw,jsonMode) String
-finalText(raw,jsonMode) String
}
AIClient --> SSEParser : "使用"
AIClient --> PartialJSONField : "使用"
```

图表来源
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)
- [SSEParser.swift:61-153](file://jj-type/Core/SSEParser.swift#L61-L153)
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)

章节来源
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)

## 性能考量
- 零拷贝与高效分割
  - 使用 UTF-8 视图进行换行符查找，避免 Character 级图素搜索带来的额外开销；行切片通过 UTF-8 范围操作，减少不必要的中间字符串分配。
- 缓冲区优化
  - 行级缓冲仅在需要时增长，行结束时立即释放；flush 确保尾行一次性处理，避免残留。
- 并行处理
  - 流式读取与解析串行化以保证顺序一致性；UI 回调在主线程执行，避免并发竞争。
- 资源回收
  - 长会话配置合理超时（60s 请求、300s 资源），避免长时间占用连接；错误路径及时抛出异常，释放底层资源。
- 背压处理
  - 通过逐行读取与增量解析，天然具备背压特性；UI 层可通过 onDelta 控制刷新频率。

[本节为通用指导，不直接分析具体文件]

## 故障排查指南
- 常见问题与定位
  - 网络中断：检查 URLError.code 与 DiagnosticLog 的 sse ✗ mid-stream 日志；若 raw 与 rawReasoning 为空，将抛出网络错误。
  - 数据损坏：StreamChunk 解码失败会被跳过，关注 sse → 与 sse ✓ 日志统计字符数。
  - 非 SSE 响应：Content-Type 不含 text/event-stream 时走整包回退解码，注意 sse ↺ non-SSE response 日志。
  - HTTP 400 兼容：自动重试不带 response_format 的请求，观察 sse ↺ 400 — retrying without response_format 日志。
  - 截断重试：finish_reason=length 且答案不完整时，回退为非流式请求并重试，查看 sse ⚠ max_tokens after ... chars — retrying non-streaming 日志。
- 诊断建议
  - 启用 DiagnosticLog.note 输出，结合 provider.model、jsonMode、sendJSONFormat 等上下文信息。
  - 对于预览异常，检查 PartialJSONField 的 key 是否存在、转义是否正确、\uXXXX 是否完整。

章节来源
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [AIClient.swift:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

## 结论
SSEParser 与 AIClient 的组合提供了稳定、高效的 SSE 流式解析能力。通过行级缓冲、CRLF 安全分割、部分 JSON 字段提取与完善的错误恢复策略，既保证了 UI 实时预览的流畅性，也确保了最终结果的完整性与可恢复性。配合合理的超时与重试机制，能够在复杂网络环境下保持鲁棒性。

[本节为总结，不直接分析具体文件]

## 附录：API 参考与使用示例

### SSEParser API
- consume(_ chunk: String) -> [String]
  - 输入：解码后的字符串块。
  - 输出：所有完整的 data: payload 列表。
  - 行为：追加到内部缓冲，按换行符切分行，提取 payload，返回完整负载。
- flush() -> [String]
  - 输入：无。
  - 输出：尾行 payload 列表（若存在）。
  - 行为：处理未闭合的尾行，清空缓冲。
- payload(from:line) -> String?
  - 私有静态方法，仅接受以 "data:" 开头的行，去除可选空格后返回负载。

章节来源
- [SSEParser.swift:17-56](file://jj-type/Core/SSEParser.swift#L17-L56)

### PartialJSONField API
- stringValue(for:key,in:text) -> String?
  - 输入：目标 key 与可能不完整的 JSON 文本。
  - 输出：该 key 对应的字符串值（若可解析）。
  - 行为：定位 key，跳过空白，识别冒号与引号，逐字符解析并处理转义与 Unicode 代理对。

章节来源
- [SSEParser.swift:61-153](file://jj-type/Core/SSEParser.swift#L61-L153)

### AIClient 流式接口
- stream(provider:apiKey:systemPrompt:userPrompt:jsonMode:onDelta:) async throws -> String
  - 初始化：构建消息体与请求，设置 Accept: text/event-stream。
  - 流式读取：逐行交给 SSEParser.consume，解码 StreamChunk，累积 delta.content 与 delta.reasoning_content。
  - 预览推送：通过 onDelta(@MainActor) 推送预览文本，去重避免重复刷新。
  - 错误恢复：网络中断、数据损坏、HTTP 400 兼容回退、max_tokens 截断重试。
  - 结果合成：finalText 在 JSON 模式下提取最后一个有效 JSON 对象或构造最小可用对象；非 JSON 模式剥离思考标签。

章节来源
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [AIClient.swift:597-619](file://jj-type/Core/AIClient.swift#L597-L619)

### 使用示例（概念性步骤）
- 初始化 AIClient 并调用 stream(...)，传入 ProviderConfig 与 apiKey。
- 在 onDelta 回调中更新 UI，展示增量预览。
- 捕获异常并依据 AIError 类型进行用户提示或重试。
- 若需非流式结果，可直接使用 complete(...) 或 completeVision(...)。

[本节为概念性说明，不直接分析具体文件]