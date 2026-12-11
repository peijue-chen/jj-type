# AI视觉任务处理

<cite>
**本文引用的文件**   
- [ScreenshotVisionTask.swift](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift)
- [AIClient.swift](file://jj-type/Core/AIClient.swift)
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
7. [性能考量](#性能考量)
8. [故障排查指南](#故障排查指南)
9. [结论](#结论)
10. [附录：扩展与最佳实践](#附录扩展与最佳实践)

## 简介
本技术文档聚焦 JJType 的 AI 视觉任务处理，围绕 ScreenshotVisionTask 的“AI 解释”和“提取表格”两大能力，系统说明 OCR 文字识别、表格提取、内容分析与智能描述的实现路径；阐述与 AIClient 的集成方式、Prompt 构建策略、流式响应处理；并给出异步执行流程、错误重试机制、结果缓存策略（当前未实现）、不同 AI 服务适配层设计、API 版本兼容性以及性能优化方案。文末提供如何新增视觉分析功能、自定义提示词模板、处理大图片优化的实操指引。

## 项目结构
视觉任务相关代码主要分布在以下模块：
- ScreenCapture：截图与视觉任务定义、图像预处理
- Core：AI 客户端、Prompt 构建、SSE 解析
- App：截图工具入口，调用视觉任务并展示结果

```mermaid
graph TB
subgraph "App"
AppDelegate["AppDelegate<br/>runScreenshotVision"]
end
subgraph "ScreenCapture"
VisionTask["ScreenshotVisionTask<br/>explain / table"]
ImagePrep["VisionImagePreparer<br/>dataURL + downsample"]
end
subgraph "Core"
Client["AIClient<br/>completeVision / stream"]
Prompt["PromptBuilder<br/>extractPlainText / stripThinkingTags"]
SSE["SSEParser<br/>增量解析"]
end
AppDelegate --> VisionTask
AppDelegate --> ImagePrep
AppDelegate --> Client
VisionTask --> Prompt
Client --> Prompt
Client --> SSE
```

**图表来源**
- [AppDelegate.swift:1801-1841](file://jj-type/App/AppDelegate.swift#L1801-L1841)
- [ScreenshotVisionTask.swift:19-75](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L19-L75)
- [ScreenshotVisionTask.swift:77-133](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L77-L133)
- [AIClient.swift:274-291](file://jj-type/Core/AIClient.swift#L274-L291)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [PromptBuilder.swift:206-270](file://jj-type/Core/PromptBuilder.swift#L206-L270)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

**章节来源**
- [AppDelegate.swift:1801-1841](file://jj-type/App/AppDelegate.swift#L1801-L1841)
- [ScreenshotVisionTask.swift:1-134](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L1-L134)
- [AIClient.swift:1-654](file://jj-type/Core/AIClient.swift#L1-L654)
- [PromptBuilder.swift:1-272](file://jj-type/Core/PromptBuilder.swift#L1-L272)
- [SSEParser.swift:1-154](file://jj-type/Core/SSEParser.swift#L1-L154)

## 核心组件
- ScreenshotVisionTask：定义视觉任务类型（解释、表格），提供显示名、系统提示词、用户提示词。
- VisionImagePreparer：将 CGImage 降采样到最长边 1600 px，编码为 PNG data URL，避免超大请求体。
- AIClient：OpenAI 兼容 chat-completions 客户端，支持非流式 complete、流式 stream、视觉 completeVision；统一解码与推理恢复逻辑。
- PromptBuilder：Prompt 构建与输出清洗，包含思考标签剥离、JSON 抽取、纯文本提取等。
- SSEParser：增量解析 Server-Sent Events，支持 CRLF 安全分割与部分 JSON 字段预览。

**章节来源**
- [ScreenshotVisionTask.swift:19-75](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L19-L75)
- [ScreenshotVisionTask.swift:77-133](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L77-L133)
- [AIClient.swift:45-143](file://jj-type/Core/AIClient.swift#L45-L143)
- [AIClient.swift:274-291](file://jj-type/Core/AIClient.swift#L274-L291)
- [PromptBuilder.swift:103-270](file://jj-type/Core/PromptBuilder.swift#L103-L270)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

## 架构总览
视觉任务的端到端流程如下：
- 用户在截图工具触发“AI 解释”或“提取表格”。
- AppDelegate 获取当前 Provider 与 API Key，后台线程准备图片 data URL。
- AIClient.completeVision 构造 system/user 消息（含 image_url），发送请求。
- 服务端返回文本结果；PromptBuilder.extractPlainText 清理输出。
- 结果面板展示最终文本。

```mermaid
sequenceDiagram
participant UI as "截图工具UI"
participant App as "AppDelegate"
participant Prep as "VisionImagePreparer"
participant Client as "AIClient"
participant Model as "AI模型服务"
participant Panel as "结果面板"
UI->>App : 触发视觉任务(explain/table)
App->>App : 读取Provider与API Key
App->>Prep : 降采样+PNG(dataURL)
Prep-->>App : dataURL
App->>Client : completeVision(system,user,imageDataURL)
Client->>Model : POST /chat/completions(含image_url)
Model-->>Client : 文本结果
Client-->>App : 原始文本
App->>App : PromptBuilder.extractPlainText
App->>Panel : 展示结果
```

**图表来源**
- [AppDelegate.swift:1801-1841](file://jj-type/App/AppDelegate.swift#L1801-L1841)
- [ScreenshotVisionTask.swift:77-133](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L77-L133)
- [AIClient.swift:274-291](file://jj-type/Core/AIClient.swift#L274-L291)
- [PromptBuilder.swift:206-270](file://jj-type/Core/PromptBuilder.swift#L206-L270)

## 详细组件分析

### ScreenshotVisionTask 与图像预处理
- 任务枚举：explain（AI 解释）与 table（提取表格）。
- 系统提示词：
  - explain：要求简体中文回答，保留标识符原样，输出纯文本短段落与列表，不输出 Markdown 标题或代码围栏。
  - table：要求以 GitHub-Flavored Markdown 精确还原表格，保持列顺序与单元格原文，不合并行、不虚构数据。
- 用户提示词：
  - explain：引导模型识别应用/页面、关键内容与下一步操作。
  - table：直接要求提取为 Markdown 表格。
- 图像预处理：
  - 最长边限制 1600 px，按比例缩放，避免 5K 截图导致 ~10 MB base64 请求体。
  - 使用 CoreGraphics 与 ImageIO 编码 PNG，失败抛出 PrepareError.encodeFailed。

```mermaid
flowchart TD
Start(["开始"]) --> CheckSize["检查图像最长边"]
CheckSize --> |超过1600| Downsample["按比例降采样"]
CheckSize --> |未超过| Keep["保持原图"]
Downsample --> Encode["PNG编码"]
Keep --> Encode
Encode --> DataURL["生成data:image/png;base64,..."]
DataURL --> End(["结束"])
```

**图表来源**
- [ScreenshotVisionTask.swift:77-133](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L77-L133)

**章节来源**
- [ScreenshotVisionTask.swift:19-75](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L19-L75)
- [ScreenshotVisionTask.swift:77-133](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L77-L133)

### AIClient 视觉与流式处理
- 视觉接口 completeVision：
  - 构造 system 与 user 消息（user 含 text 与 image_url）。
  - 复用 attempt/send/decodeResponse 统一解码与 reasoning 恢复。
  - 使用长会话（请求 60s/资源 300s）避免长文本被截断。
- 流式接口 stream：
  - 通过 URLSession.bytes(for:) 逐行解析 SSE，累积 delta.content。
  - 若 Content-Type 非 text/event-stream，回退为普通响应解码。
  - JSON 模式下仅推送已提取的部分译文/修正值作为预览。
  - 遇到 finish_reason=length 且答案不完整时，自动重试一次（max_tokens 翻倍）。
- 兼容性：
  - response_format=400 时自动重试不带 response_format。
  - 支持 reasoning_content 恢复（thinking 标签剥离后提取 JSON 或纯文本）。

```mermaid
classDiagram
class AIClient {
+completeVision(provider, apiKey, systemPrompt, userPrompt, imageDataURL) String
+stream(provider, apiKey, systemPrompt, userPrompt, jsonMode, onDelta) String
-attempt(...) Completion
-send(...) Completion
-decodeResponse(data, jsonMode) Completion
-makeRequest(...) URLRequest
}
class Message {
+role String
+parts Part[]
+reasoningContent String?
}
class StreamChunk {
+choices StreamChoice[]
+error APIErrorBody?
}
AIClient --> Message : "构造消息"
AIClient --> StreamChunk : "解析SSE"
```

**图表来源**
- [AIClient.swift:45-143](file://jj-type/Core/AIClient.swift#L45-L143)
- [AIClient.swift:183-195](file://jj-type/Core/AIClient.swift#L183-L195)
- [AIClient.swift:274-291](file://jj-type/Core/AIClient.swift#L274-L291)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)

**章节来源**
- [AIClient.swift:274-291](file://jj-type/Core/AIClient.swift#L274-L291)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [AIClient.swift:480-529](file://jj-type/Core/AIClient.swift#L480-L529)
- [AIClient.swift:531-595](file://jj-type/Core/AIClient.swift#L531-L595)

### PromptBuilder 输出清洗与提取
- extractPlainText：剥离思考标签与代码围栏，尝试从 JSON 对象中提取字符串值，否则返回清理后的纯文本。
- stripThinkingTags：移除 <think>...</think> 块，未闭合则截断尾部。
- stripFences：移除 ```json 与 ``` 围栏。
- 在视觉任务中用于清理模型输出，确保结果面板展示干净文本。

**章节来源**
- [PromptBuilder.swift:206-270](file://jj-type/Core/PromptBuilder.swift#L206-L270)

### SSEParser 增量解析与部分字段预览
- consume：按行增量解析 SSE，CRLF 安全分割，返回完整 data: payload。
- flush：处理服务器关闭时的尾行。
- PartialJSONField.stringValue：从部分 JSON 中提取指定字段的字符串值，用于流式预览。

**章节来源**
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-153](file://jj-type/Core/SSEParser.swift#L58-L153)

### AppDelegate 视觉任务入口
- runScreenshotVision：
  - 校验 Provider 与 API Key。
  - 后台线程准备 data URL。
  - 调用 AIClient.completeVision。
  - 使用 PromptBuilder.extractPlainText 清理结果。
  - 结果面板展示或错误提示。

**章节来源**
- [AppDelegate.swift:1801-1841](file://jj-type/App/AppDelegate.swift#L1801-L1841)

## 依赖关系分析
- AppDelegate 依赖 ScreenshotVisionTask（任务定义）与 VisionImagePreparer（图像预处理）。
- AppDelegate 依赖 AIClient（网络与解码）与 PromptBuilder（输出清洗）。
- AIClient 依赖 PromptBuilder（JSON/纯文本提取）与 SSEParser（SSE 解析）。
- ScreenshotVisionTask 与 PromptBuilder 无直接耦合，但共享 Prompt 语言策略（简体中文输出）。

```mermaid
graph LR
AppDelegate --> ScreenshotVisionTask
AppDelegate --> VisionImagePreparer
AppDelegate --> AIClient
AppDelegate --> PromptBuilder
AIClient --> PromptBuilder
AIClient --> SSEParser
```

**图表来源**
- [AppDelegate.swift:1801-1841](file://jj-type/App/AppDelegate.swift#L1801-L1841)
- [ScreenshotVisionTask.swift:19-75](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L19-L75)
- [AIClient.swift:274-291](file://jj-type/Core/AIClient.swift#L274-L291)
- [PromptBuilder.swift:206-270](file://jj-type/Core/PromptBuilder.swift#L206-L270)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

**章节来源**
- [AppDelegate.swift:1801-1841](file://jj-type/App/AppDelegate.swift#L1801-L1841)
- [ScreenshotVisionTask.swift:19-75](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L19-L75)
- [AIClient.swift:274-291](file://jj-type/Core/AIClient.swift#L274-L291)
- [PromptBuilder.swift:206-270](file://jj-type/Core/PromptBuilder.swift#L206-L270)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

## 性能考量
- 图像尺寸控制：最长边 1600 px，显著降低 base64 请求体大小，提升上传速度与兼容性。
- 会话超时：
  - 短请求会话：请求 30s/资源 30s。
  - 长会话（视觉/流式）：请求 60s/资源 300s，避免长文本被截断。
- 流式预览：SSE 增量推送，减少首字节延迟，提升用户体验。
- 自动重试：
  - max_tokens=length 且答案不完整时，自动重试一次（max_tokens 翻倍）。
  - response_format=400 时自动重试不带 response_format。
- 解码优化：统一 decodeResponse，避免重复逻辑，提高可维护性。

[本节为通用性能指导，无需具体文件引用]

## 故障排查指南
- 无效服务地址：检查 Base URL 配置。
- HTTP 错误：查看状态码与服务端 message。
- 无有效结果：可能因推理内容被截断或格式异常，建议重试或更换模型。
- 网络错误：检查网络连接与代理设置。
- 编码失败：图像无法编码为 PNG，请重试或检查图像源。

**章节来源**
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [ScreenshotVisionTask.swift:81-90](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L81-L90)

## 结论
JJType 的 AI 视觉任务处理通过 ScreenshotVisionTask 与 AIClient 的紧密协作，实现了高效的 OCR 文字识别、表格提取、内容分析与智能描述。图像预处理、流式响应、错误重试与兼容性回退共同保障了在不同 AI 服务下的稳定表现。未来可在结果缓存、多模态扩展与更细粒度的 Prompt 定制方面进一步优化。

[本节为总结性内容，无需具体文件引用]

## 附录：扩展与最佳实践

### 添加新的视觉分析功能
- 在 ScreenshotVisionTask 中添加新 case，并提供 displayName、systemPrompt、userPrompt。
- 在 AppDelegate.runScreenshotVision 中复用现有流程，无需修改 AIClient。
- 示例路径：
  - 新增任务定义：[ScreenshotVisionTask.swift:19-75](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L19-L75)
  - 调用入口：[AppDelegate.swift:1801-1841](file://jj-type/App/AppDelegate.swift#L1801-L1841)

### 自定义提示词模板
- systemPrompt：定义角色、输出格式、语言约束。
- userPrompt：简洁明确的任务指令。
- 示例路径：
  - 解释任务提示词：[ScreenshotVisionTask.swift:30-74](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L30-L74)
  - 表格任务提示词：[ScreenshotVisionTask.swift:52-73](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L52-L73)

### 处理大图片优化
- 使用 VisionImagePreparer.dataURL 进行降采样与 PNG 编码。
- 最长边 1600 px 策略平衡清晰度与请求体大小。
- 示例路径：
  - 图像预处理：[ScreenshotVisionTask.swift:77-133](file://jj-type/ScreenCapture/ScreenshotVisionTask.swift#L77-L133)

### 流式响应与错误重试
- 使用 AIClient.stream 实现增量预览，结合 SSEParser 解析。
- 自动重试机制覆盖 max_tokens 截断与 response_format 兼容性。
- 示例路径：
  - 流式处理：[AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
  - SSE 解析：[SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)

### 结果缓存策略
- 当前未实现结果缓存。建议在 AppDelegate 或独立缓存层引入 LRU 缓存，基于图像哈希与任务类型键值存储，以提升重复请求性能。

[本节为概念性指导，无需具体文件引用]