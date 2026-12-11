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

## 简介
本文件面向 Server-Sent Events（SSE）流式解析器，聚焦于 SSEParser 的增量解析实现、数据分块处理与边界识别算法，并说明其与上层流式消费逻辑的协作方式。文档覆盖：
- 事件流读取与增量解析机制（部分数据累积、完整性检查、错误恢复策略）
- SSE 协议的具体实现要点（data: 行解析、event/id/retry 字段现状与扩展建议）
- 流式响应的实时处理（缓冲、内存管理、性能优化）
- 异常情况处理（连接中断、数据损坏、协议不兼容容错）
- 使用示例路径（初始化、消费、状态管理、错误处理）

## 项目结构
SSE 解析相关代码位于 Core 模块中，主要包含：
- SSEParser：纯 Foundation 实现的增量 SSE data: 载荷解析器，以及用于 UI 预览的 PartialJSONField 工具
- AIClient：负责发起网络请求、读取流式响应、调用 SSEParser 进行增量解析，并向上层回调实时结果

```mermaid
graph TB
subgraph "Core"
Parser["SSEParser<br/>增量解析 data: 载荷"]
JSONPreview["PartialJSONField<br/>部分 JSON 字段提取"]
Client["AIClient<br/>流式消费与状态管理"]
end
Client --> Parser
Client --> JSONPreview
```

**图表来源**
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)
- [AIClient.swift:380-467](file://jj-type/Core/AIClient.swift#L380-L467)

**章节来源**
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [AIClient.swift:330-467](file://jj-type/Core/AIClient.swift#L330-L467)

## 核心组件
- SSEParser
  - 职责：将字节/文本流按行切分，识别以 data: 开头的行，返回完整 data: 载荷；支持跨 chunk 的行边界保持
  - 关键方法：consume、flush、payload
- PartialJSONField
  - 职责：从可能未完成的 JSON 文本中提取指定键的字符串值，用于 UI 实时预览
  - 关键方法：stringValue(for:in:)、内部辅助方法

**章节来源**
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

## 架构总览
SSE 流式解析的整体流程如下：
- AIClient 建立长连接并获取 AsyncBytes
- 逐行读取流，将每行追加换行符后交给 SSEParser.consume
- SSEParser 按行扫描，遇到 data: 行即产出载荷
- AIClient 对每个载荷尝试解码为 StreamChunk，聚合 content 与 reasoning_content
- 通过 PartialJSONField 生成 UI 预览，并在结束时输出最终结果或触发重试

```mermaid
sequenceDiagram
participant Net as "URLSession.AsyncBytes"
participant Client as "AIClient.stream(...)"
participant Parser as "SSEParser"
participant Preview as "PartialJSONField"
Net-->>Client : 逐行数据
loop 逐行
Client->>Parser : consume(line + "\\n")
Parser-->>Client : [data : 载荷...]
Client->>Client : 解码为 StreamChunk 并聚合
Client->>Preview : 生成预览文本
Preview-->>Client : 预览字符串
Client-->>Net : 继续读取
end
Client->>Client : 收尾与错误恢复
```

**图表来源**
- [AIClient.swift:380-467](file://jj-type/Core/AIClient.swift#L380-L467)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

## 详细组件分析

### SSEParser：增量解析与边界识别
- 行分割策略
  - 使用 UTF-8 视图查找换行符标量，避免 CRLF 作为整体字符导致无法匹配的问题
  - 每次找到换行符时，将已读行从缓冲区剥离，剩余内容保留到下一次调用
- data: 行解析
  - 仅识别以 data: 开头的行，去除可选前导空格后返回载荷
  - 非 data: 行直接忽略
- 流式累积与刷新
  - consume 累积 buffer，直到出现完整行；flush 在连接关闭时强制输出尾部不完整行（若存在）
- 复杂度与内存
  - 每次扫描基于 UTF-8 视图，线性时间 O(n)；buffer 仅保存未完整行的尾部，避免重复拷贝

```mermaid
flowchart TD
Start(["进入 consume"]) --> Append["追加新块到 buffer"]
Append --> Scan{"buffer 中存在换行符?"}
Scan --> |否| ReturnEmpty["返回空数组"]
Scan --> |是| Split["按换行符切分行<br/>更新 buffer 为剩余部分"]
Split --> TrimCR["去除行尾 \\r"]
TrimCR --> CheckData{"行是否以 data: 开头?"}
CheckData --> |是| Emit["产出载荷"]
CheckData --> |否| NextLine["丢弃该行"]
Emit --> Loop{"还有换行符?"}
NextLine --> Loop
Loop --> |是| Split
Loop --> |否| ReturnPayloads["返回所有载荷"]
```

**图表来源**
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

**章节来源**
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

### PartialJSONField：部分 JSON 字段提取
- 目标：在不完整 JSON 文本中提取指定键的字符串值，用于 UI 实时预览
- 行为
  - 定位键名后跳过空白，寻找冒号与起始引号
  - 逐字符解析字符串值，处理转义序列（包括 \uXXXX 及代理对）
  - 遇到未闭合字符串或转义未完成时，返回当前已解析内容（若无内容则返回 nil）
- 适用场景：模型仍输出 {"corrected","translation"} 等 JSON 对象时的增量预览

```mermaid
flowchart TD
Start(["开始提取"]) --> FindKey["查找键名 \"key\""]
FindKey --> |未找到| ReturnNil["返回 nil"]
FindKey --> SkipWS["跳过空白"]
SkipWS --> ExpectColon{"期望 ':' ?"}
ExpectColon --> |否| ReturnNil
ExpectColon --> ExpectQuote{"期望 '\"' ?"}
ExpectQuote --> |否| ReturnNil
ExpectQuote --> ParseString["逐字符解析字符串值"]
ParseString --> Escaped{"转义字符?"}
Escaped --> |是| HandleEscape["处理转义序列<br/>含 \\uXXXX 与代理对"]
Escaped --> |否| AppendChar["追加字符"]
HandleEscape --> Continue["继续解析"]
AppendChar --> Continue
Continue --> EndQuote{"遇到结束引号?"}
EndQuote --> |是| ReturnStr["返回已解析字符串"]
EndQuote --> |否| Continue
Continue --> EOF{"到达末尾?"}
EOF --> |是| ReturnPartial["返回部分结果或 nil"]
EOF --> |否| Continue
```

**图表来源**
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

**章节来源**
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

### AIClient：流式消费与状态管理
- 流式读取
  - 使用 URLSession.AsyncBytes.lines 逐行读取
  - 每行追加换行符后交给 SSEParser.consume，收集 data: 载荷
- 载荷处理
  - 尝试将载荷解码为 StreamChunk，忽略无效载荷
  - 聚合 delta.content 与 delta.reasoning_content
  - 记录 finish_reason 与可能的 error.message
- 预览与最终结果
  - 使用 PartialJSONField 生成预览文本（JSON 模式优先 translation，其次 corrected）
  - 结束时根据 jsonMode 选择最终文本，必要时从 reasoning_content 恢复
- 错误恢复
  - 中途 URLError：若已有可用内容则展示部分结果，否则抛出网络错误
  - max_tokens 截断且答案不完整：回退为非流式请求重试一次
  - 非 SSE Content-Type：整包读取并按非流式解码

```mermaid
sequenceDiagram
participant Client as "AIClient"
participant Bytes as "AsyncBytes"
participant Parser as "SSEParser"
participant Decoder as "JSONDecoder"
participant Preview as "PartialJSONField"
Client->>Bytes : 读取行
loop 直到流结束
Client->>Parser : consume(line + "\\n")
Parser-->>Client : payloads
Client->>Decoder : decode(StreamChunk)
Decoder-->>Client : chunk or error
Client->>Client : 聚合 content / reasoning_content
Client->>Preview : previewText(raw, jsonMode)
Preview-->>Client : preview
Client-->>Client : onDelta(preview)
end
Client->>Client : 收尾、恢复、重试判断
```

**图表来源**
- [AIClient.swift:380-467](file://jj-type/Core/AIClient.swift#L380-L467)

**章节来源**
- [AIClient.swift:380-467](file://jj-type/Core/AIClient.swift#L380-L467)

## 依赖关系分析
- SSEParser 依赖 Foundation 的 String/UTF-8 能力，无外部依赖
- AIClient 依赖：
  - URLSession.AsyncBytes 进行流式读取
  - JSONDecoder 解码 StreamChunk
  - PromptBuilder 提供思考标签清理、最后有效 JSON 提取等工具
  - DiagnosticLog 记录诊断信息

```mermaid
graph LR
SSEParser["SSEParser"] --> Foundation["Foundation"]
AIClient["AIClient"] --> SSEParser
AIClient --> JSONDecoder["JSONDecoder"]
AIClient --> PromptBuilder["PromptBuilder"]
AIClient --> DiagnosticLog["DiagnosticLog"]
```

**图表来源**
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [AIClient.swift:330-467](file://jj-type/Core/AIClient.swift#L330-L467)

**章节来源**
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)
- [AIClient.swift:330-467](file://jj-type/Core/AIClient.swift#L330-L467)

## 性能考量
- 行分割与缓冲
  - 使用 UTF-8 视图扫描换行符，避免 CRLF 导致的匹配失败与无限增长
  - 仅保留未完整行的尾部，降低内存占用
- 增量预览
  - PartialJSONField 采用单遍扫描，遇到不完整转义即停止，避免阻塞
- 流式解码
  - 对每个载荷尝试解码，失败即跳过，保证健壮性
- 重试与恢复
  - max_tokens 截断时回退非流式请求，确保最终结果完整性

[本节为通用指导，无需引用具体文件]

## 故障排查指南
- 连接中断
  - 现象：URLError 抛出
  - 处理：若已有内容则展示部分结果；否则抛出网络错误
  - 参考位置：AIClient 流式循环中的 URLError 分支
- 数据损坏
  - 现象：载荷解码失败
  - 处理：跳过该载荷，继续后续解析
  - 参考位置：AIClient 对载荷解码的 catch 分支
- 协议不兼容
  - 现象：Content-Type 非 text/event-stream
  - 处理：整包读取并按非流式解码
  - 参考位置：AIClient 对 Content-Type 的检查与回退逻辑
- 服务器返回错误消息
  - 现象：StreamChunk.error.message 非空
  - 处理：记录 sawError，若最终结果为空则抛出 HTTP 错误
  - 参考位置：AIClient 对 error.message 的处理

**章节来源**
- [AIClient.swift:380-467](file://jj-type/Core/AIClient.swift#L380-L467)

## 结论
SSEParser 提供了轻量、健壮的增量 SSE data: 载荷解析能力，配合 AIClient 的流式消费与错误恢复策略，能够在网络波动、数据不完整或协议不兼容的情况下保持稳定输出。PartialJSONField 为 UI 实时预览提供了低开销的增量提取方案。建议在需要更完整的 SSE 语义（如 event/id/retry）时，在 SSEParser 基础上扩展对应字段解析与重连逻辑。

[本节为总结，无需引用具体文件]