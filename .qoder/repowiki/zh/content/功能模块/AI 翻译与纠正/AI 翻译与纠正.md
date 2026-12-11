# AI 翻译与纠正

<cite>
**本文引用的文件**
- [TranslationWindowController.swift](file://jj-type/Translate/TranslationWindowController.swift)
- [ResultPanelController.swift](file://jj-type/Translate/ResultPanelController.swift)
- [AIClient.swift](file://jj-type/Core/AIClient.swift)
- [PromptBuilder.swift](file://jj-type/Core/PromptBuilder.swift)
- [LanguageRouter.swift](file://jj-type/Core/LanguageRouter.swift)
- [SSEParser.swift](file://jj-type/Core/SSEParser.swift)
- [SpeechService.swift](file://jj-type/Core/SpeechService.swift)
- [PhoneticService.swift](file://jj-type/Core/PhoneticService.swift)
- [TranslationHistory.swift](file://jj-type/Translate/TranslationHistory.swift)
- [AppDelegate.swift](file://jj-type/App/AppDelegate.swift)
</cite>

## 目录
1. [简介](#简介)
2. [项目结构](#项目结构)
3. [核心组件](#核心组件)
4. [架构总览](#架构总览)
5. [详细组件分析](#详细组件分析)
6. [依赖关系分析](#依赖关系分析)
7. [性能考虑](#性能考虑)
8. [故障排查指南](#故障排查指南)
9. [结论](#结论)

## 简介
本技术文档聚焦 JJType 的 AI 翻译与纠正能力，围绕以下关键实现展开：
- TranslationWindowController：翻译输入窗口的生命周期、输入输出处理、流式预览、拼写纠正行、语音朗读集成。
- ResultPanelController：非激活浮动结果面板的状态机、流式预览、自动复制与替换、快捷动作（Quick Actions）与二维码生成。
- AIClient：OpenAI 兼容的 chat-completions 调用、SSE 流式解析、错误恢复与重试策略。
- PromptBuilder：智能提示词构建、JSON 契约、思考标签剥离与健壮提取。
- LanguageRouter：本地语言检测与任务路由。
- 辅助能力：SSEParser、SpeechService、PhoneticService、TranslationHistoryStore。

该设计强调“一次请求、统一解码、多入口复用”，在 UI 层提供流畅的流式体验与可靠的错误恢复，同时通过防抖、节流与离线 IPA 查询优化交互性能。

## 项目结构
翻译相关代码主要分布在 Translate 与 Core 两个模块：
- Translate：UI 控制器与历史记录存储。
- Core：网络客户端、提示词构建、语言路由、SSE 解析、语音服务、IPA 查询等通用能力。

```mermaid
graph TB
subgraph "翻译界面"
TWC["TranslationWindowController"]
RPC["ResultPanelController"]
THS["TranslationHistoryStore"]
end
subgraph "AI 能力"
AC["AIClient"]
PB["PromptBuilder"]
LR["LanguageRouter"]
SSE["SSEParser"]
end
subgraph "系统服务"
SPK["SpeechService"]
PHO["PhoneticService"]
end
APP["AppDelegate"]
APP --> TWC
APP --> RPC
APP --> THS
TWC --> AC
RPC --> AC
AC --> PB
AC --> SSE
PB --> LR
TWC --> SPK
TWC --> PHO
RPC --> SPK
RPC --> PHO
```

**图表来源**
- [TranslationWindowController.swift:40-157](file://jj-type/Translate/TranslationWindowController.swift#L40-L157)
- [ResultPanelController.swift:14-95](file://jj-type/Translate/ResultPanelController.swift#L14-L95)
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [PromptBuilder.swift:18-101](file://jj-type/Core/PromptBuilder.swift#L18-L101)
- [LanguageRouter.swift:12-54](file://jj-type/Core/LanguageRouter.swift#L12-L54)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SpeechService.swift:24-140](file://jj-type/Core/SpeechService.swift#L24-L140)
- [PhoneticService.swift:22-79](file://jj-type/Core/PhoneticService.swift#L22-L79)
- [TranslationHistory.swift:25-151](file://jj-type/Translate/TranslationHistory.swift#L25-L151)
- [AppDelegate.swift:1406-1449](file://jj-type/App/AppDelegate.swift#L1406-L1449)

**章节来源**
- [TranslationWindowController.swift:40-157](file://jj-type/Translate/TranslationWindowController.swift#L40-L157)
- [ResultPanelController.swift:14-95](file://jj-type/Translate/ResultPanelController.swift#L14-L95)
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [PromptBuilder.swift:18-101](file://jj-type/Core/PromptBuilder.swift#L18-L101)
- [LanguageRouter.swift:12-54](file://jj-type/Core/LanguageRouter.swift#L12-L54)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SpeechService.swift:24-140](file://jj-type/Core/SpeechService.swift#L24-L140)
- [PhoneticService.swift:22-79](file://jj-type/Core/PhoneticService.swift#L22-L79)
- [TranslationHistory.swift:25-151](file://jj-type/Translate/TranslationHistory.swift#L25-L151)
- [AppDelegate.swift:1406-1449](file://jj-type/App/AppDelegate.swift#L1406-L1449)

## 核心组件
- TranslationWindowController：负责输入窗口展示、状态管理、流式预览、拼写纠正行、语音朗读、历史回填与剪贴板自动复制。
- ResultPanelController：负责浮动结果面板的状态机（加载中/结果/错误）、流式预览、自动复制/替换、快捷动作按钮与二维码生成。
- AIClient：封装 OpenAI 兼容 API，支持非流式、SSE 流式与视觉输入；具备 400 兼容回退、max_tokens 截断重试、推理内容恢复。
- PromptBuilder：构建英文系统提示词，强制 JSON 输出，并实现健壮的 JSON 提取与思考标签剥离。
- LanguageRouter：本地快速语言检测（CJK/Latin/NLLanguageRecognizer），决定翻译方向与是否启用纠错。
- SSEParser：增量解析 SSE data 行，支持 CRLF 安全与部分字段提取。
- SpeechService：全局文本转语音，单例共享，按语言选择发音人，支持停止/替换语义。
- PhoneticService：基于系统词典的离线 IPA 查询，带缓存与主线程回调。
- TranslationHistoryStore：本地持久化翻译历史，去重、收藏、容量限制与异步合并保存。

**章节来源**
- [TranslationWindowController.swift:40-744](file://jj-type/Translate/TranslationWindowController.swift#L40-L744)
- [ResultPanelController.swift:14-621](file://jj-type/Translate/ResultPanelController.swift#L14-L621)
- [AIClient.swift:45-654](file://jj-type/Core/AIClient.swift#L45-L654)
- [PromptBuilder.swift:18-272](file://jj-type/Core/PromptBuilder.swift#L18-L272)
- [LanguageRouter.swift:12-74](file://jj-type/Core/LanguageRouter.swift#L12-L74)
- [SSEParser.swift:15-154](file://jj-type/Core/SSEParser.swift#L15-L154)
- [SpeechService.swift:24-159](file://jj-type/Core/SpeechService.swift#L24-L159)
- [PhoneticService.swift:22-133](file://jj-type/Core/PhoneticService.swift#L22-L133)
- [TranslationHistory.swift:25-152](file://jj-type/Translate/TranslationHistory.swift#L25-L152)

## 架构总览
整体流程以“输入 → 语言检测 → 提示词构建 → AI 调用（含流式）→ 结果渲染 → 历史与剪贴板”为主线。UI 层通过回调将请求委托给 AppDelegate，再由其调度翻译逻辑。

```mermaid
sequenceDiagram
participant User as "用户"
participant TWC as "TranslationWindowController"
participant App as "AppDelegate"
participant AC as "AIClient"
participant PB as "PromptBuilder"
participant LR as "LanguageRouter"
participant Store as "TranslationHistoryStore"
User->>TWC : 输入文本/点击翻译
TWC->>App : onTranslate(text)
App->>LR : detect(text)
LR-->>App : DetectedLanguage
App->>PB : systemPrompt(mode, language), userPrompt(text)
PB-->>App : prompts
App->>AC : stream(...) or complete(...)
AC-->>App : delta/final text
App->>TWC : showStreamPreview()/showResult()
TWC->>Store : onTranslated(input,output)
Store-->>TWC : 记录成功
```

**图表来源**
- [TranslationWindowController.swift:556-567](file://jj-type/Translate/TranslationWindowController.swift#L556-L567)
- [AppDelegate.swift:1406-1449](file://jj-type/App/AppDelegate.swift#L1406-L1449)
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [PromptBuilder.swift:31-101](file://jj-type/Core/PromptBuilder.swift#L31-L101)
- [LanguageRouter.swift:31-54](file://jj-type/Core/LanguageRouter.swift#L31-L54)
- [TranslationHistory.swift:56-72](file://jj-type/Translate/TranslationHistory.swift#L56-L72)

## 详细组件分析

### TranslationWindowController：输入窗口与流式预览
- 窗口生命周期
  - 构造时创建 NSWindow 与内容视图，设置标题栏样式、关闭行为、自动保存位置，并在初始化后恢复上次翻译内容与窗口尺寸。
  - 监听移动/调整大小通知，立即持久化窗口帧；监听 willClose 通知，取消状态淡出、停止语音、保存帧。
- 输入输出处理
  - 支持三种打开路径：无选中文本时激活并聚焦输入框（保留上次结果）、预填充选中文本并立即翻译、直接显示不激活（用于捕获中）。
  - 输入框自定义 Return 键行为：普通回车触发翻译，Shift+回车插入换行。
- 流式预览显示
  - 使用 80ms 节流更新结果区，避免每 token 都重排布局；最终结果覆盖预览。
- 拼写纠正功能
  - 当模型返回 corrected 且与原文和译文不同，显示“拼写已纠正”行，包含“应用”按钮；应用仅替换输入框内容，不重新翻译。
  - 窗口高度随纠正行动态变化，顶部固定，底部增长，并钳制到可见屏幕区域。
- 语音朗读集成
  - 输入/译文朗读按钮跟随 SpeechService 全局状态；单英文单词显示 IPA 标签，延迟查询避免频繁字典访问。
- 自动复制与剪贴板
  - 成功翻译后将译文写入剪贴板，状态提示“已自动复制”。
- 历史回填
  - 从历史面板选择记录后回填输入与译文，再次复制到剪贴板并置顶窗口。

```mermaid
flowchart TD
Start(["开始"]) --> Input["用户输入或预填充"]
Input --> Debounce{"是否需防抖?"}
Debounce --> |是| Wait["等待 0.25s"]
Debounce --> |否| Direct["直接处理"]
Wait --> Apply["应用输入"]
Direct --> Apply
Apply --> Translate["触发翻译(onTranslate)"]
Translate --> Stream["流式预览(80ms节流)"]
Stream --> Final["最终结果"]
Final --> AutoCopy["自动复制到剪贴板"]
Final --> Corrected{"是否有拼写纠正?"}
Corrected --> |是| ShowRow["显示纠正行 + 应用按钮"]
Corrected --> |否| Skip["跳过纠正行"]
ShowRow --> Resize["调整窗口高度"]
Skip --> End(["结束"])
Resize --> End
```

**图表来源**
- [TranslationWindowController.swift:247-266](file://jj-type/Translate/TranslationWindowController.swift#L247-L266)
- [TranslationWindowController.swift:273-327](file://jj-type/Translate/TranslationWindowController.swift#L273-L327)
- [TranslationWindowController.swift:524-554](file://jj-type/Translate/TranslationWindowController.swift#L524-L554)
- [TranslationWindowController.swift:556-567](file://jj-type/Translate/TranslationWindowController.swift#L556-L567)
- [TranslationWindowController.swift:598-613](file://jj-type/Translate/TranslationWindowController.swift#L598-L613)

**章节来源**
- [TranslationWindowController.swift:40-157](file://jj-type/Translate/TranslationWindowController.swift#L40-L157)
- [TranslationWindowController.swift:159-238](file://jj-type/Translate/TranslationWindowController.swift#L159-L238)
- [TranslationWindowController.swift:240-336](file://jj-type/Translate/TranslationWindowController.swift#L240-L336)
- [TranslationWindowController.swift:338-479](file://jj-type/Translate/TranslationWindowController.swift#L338-L479)
- [TranslationWindowController.swift:498-554](file://jj-type/Translate/TranslationWindowController.swift#L498-L554)
- [TranslationWindowController.swift:556-613](file://jj-type/Translate/TranslationWindowController.swift#L556-L613)
- [TranslationWindowController.swift:615-744](file://jj-type/Translate/TranslationWindowController.swift#L615-L744)

### ResultPanelController：浮动结果面板与状态机
- 面板状态机
  - loading/error/result 三态切换，控制加载指示器、错误信息、纠正块、翻译块、快捷动作行与操作按钮的显隐。
- 流式预览
  - 同样采用 80ms 节流，先切换到 loading 状态再显示滚动中的翻译文本，保证长段落不会看起来冻结。
- 自动复制与替换
  - 结果就绪后立即写入剪贴板；“替换原文”优先使用纠正后的文本，否则使用译文；需要辅助功能权限才能执行替换。
- 快捷动作与二维码
  - 支持内置与自定义 QuickAction，点击后进入 loading 并显示对应结果；始终提供“二维码”芯片，无需 AI 服务即可生成。
- 自动消失与点击外部关闭
  - 复制后 0.8s 自动关闭；Esc 或点击面板外区域关闭；安装全局与本地事件监控确保正确响应。

```mermaid
stateDiagram-v2
[*] --> Loading : "showLoading()"
Loading --> Result : "showResult()/showQuickResult()"
Loading --> Error : "showError()"
Result --> Loading : "showQuickLoading()"
Result --> Error : "showError()"
Error --> Loading : "showLoading()"
Result --> [*] : "dismiss()"
Error --> [*] : "dismiss()"
Loading --> [*] : "dismiss()"
```

**图表来源**
- [ResultPanelController.swift:101-111](file://jj-type/Translate/ResultPanelController.swift#L101-L111)
- [ResultPanelController.swift:161-198](file://jj-type/Translate/ResultPanelController.swift#L161-L198)
- [ResultPanelController.swift:200-253](file://jj-type/Translate/ResultPanelController.swift#L200-L253)
- [ResultPanelController.swift:267-425](file://jj-type/Translate/ResultPanelController.swift#L267-L425)
- [ResultPanelController.swift:507-545](file://jj-type/Translate/ResultPanelController.swift#L507-L545)

**章节来源**
- [ResultPanelController.swift:14-95](file://jj-type/Translate/ResultPanelController.swift#L14-L95)
- [ResultPanelController.swift:101-198](file://jj-type/Translate/ResultPanelController.swift#L101-L198)
- [ResultPanelController.swift:200-253](file://jj-type/Translate/ResultPanelController.swift#L200-L253)
- [ResultPanelController.swift:267-425](file://jj-type/Translate/ResultPanelController.swift#L267-L425)
- [ResultPanelController.swift:427-501](file://jj-type/Translate/ResultPanelController.swift#L427-L501)
- [ResultPanelController.swift:507-621](file://jj-type/Translate/ResultPanelController.swift#L507-L621)

### AIClient：OpenAI 兼容 API 与 SSE 流式
- 非流式接口
  - complete() 默认开启 JSON 模式，失败时若被 max_tokens 截断则自动以双倍预算重试一次。
  - testConnection() 使用纯文本探测，避免不必要的 response_format 导致 400。
- 视觉接口
  - completeVision() 发送一张图片与指令，复用统一解码逻辑。
- 流式接口
  - stream() 支持 SSE 与非 SSE 兼容：若服务器忽略 stream，则整包读取并按共享解码器处理。
  - 对 400 错误进行 response_format 回退重试；对 mid-stream 网络中断，若有可用内容则保留部分结果。
  - 最终结果优先完整 JSON，否则尝试从 reasoning_content 恢复；若 finish_reason=length 且未闭合，则以非流式方式重试。
- 会话与超时
  - 短请求使用 30s 超时会话；长请求（流式/视觉）使用 60s 请求/300s 资源超时。

```mermaid
flowchart TD
Start(["stream()"]) --> BuildReq["构建请求(JSON/非JSON)"]
BuildReq --> Connect["建立连接(bytes)"]
Connect --> Status{"HTTP状态"}
Status --> |2xx| ParseSSE["解析SSE数据行"]
Status --> |400| RetryNoFmt["重试不带response_format"]
Status --> |其他| ThrowErr["抛出HTTP错误"]
ParseSSE --> Delta["累积delta/推理内容"]
Delta --> Preview["节流预览(80ms)"]
Preview --> Finish{"finish_reason?"}
Finish --> |length且未闭合| NonStreamRetry["非流式双倍预算重试"]
Finish --> |正常| Finalize["最终文本/JSON恢复"]
NonStreamRetry --> Finalize
Finalize --> Emit["回调onDelta(最后一次)"]
Emit --> End(["返回最终文本"])
```

**图表来源**
- [AIClient.swift:304-467](file://jj-type/Core/AIClient.swift#L304-L467)
- [AIClient.swift:233-254](file://jj-type/Core/AIClient.swift#L233-L254)
- [AIClient.swift:279-291](file://jj-type/Core/AIClient.swift#L279-L291)
- [AIClient.swift:500-529](file://jj-type/Core/AIClient.swift#L500-L529)

**章节来源**
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [AIClient.swift:220-291](file://jj-type/Core/AIClient.swift#L220-L291)
- [AIClient.swift:293-467](file://jj-type/Core/AIClient.swift#L293-L467)
- [AIClient.swift:469-629](file://jj-type/Core/AIClient.swift#L469-L629)

### PromptBuilder：智能提示词与健壮提取
- 提示词构建
  - systemPrompt(mode, language) 根据翻译模式与语言检测结果生成英文指令，强制 JSON 输出形状 {"corrected","translation"}。
  - userPrompt(text, mode) 根据模式附加用户指令。
- 提取与恢复
  - parse() 先剥离思考标签与围栏，尝试解析最后一个有效 JSON；若为短纯文本且不含花括号，则视为译文。
  - extractLastValidJSON(in:) 扫描所有平衡的顶层 {...} 子串，取最后一个可解码对象。
  - extractPlainText() 针对弱模型包裹的 JSON 做保守解包，仅接受字符串值与已知答案键。
- 清理工具
  - stripFences() 移除 ```json 围栏；stripThinkingTags() 移除 <think>…</think> 块。

**章节来源**
- [PromptBuilder.swift:18-101](file://jj-type/Core/PromptBuilder.swift#L18-L101)
- [PromptBuilder.swift:103-153](file://jj-type/Core/PromptBuilder.swift#L103-L153)
- [PromptBuilder.swift:155-214](file://jj-type/Core/PromptBuilder.swift#L155-L214)
- [PromptBuilder.swift:216-272](file://jj-type/Core/PromptBuilder.swift#L216-L272)

### LanguageRouter：语言检测与任务路由
- 检测顺序
  - 先判断是否同时包含 CJK 与拉丁字符（mixed），再判断是否包含 CJK（chinese），最后使用 NLLanguageRecognizer 判定 dominantLanguage（english/chinese/other）。
- 任务生成
  - makeTask(text) 依据规则确定方向：English→Chinese；Chinese/Mixed→English；Other→Chinese。

**章节来源**
- [LanguageRouter.swift:12-54](file://jj-type/Core/LanguageRouter.swift#L12-L54)
- [LanguageRouter.swift:56-74](file://jj-type/Core/LanguageRouter.swift#L56-L74)

### SSEParser：增量解析与部分字段提取
- SSE 解析
  - consume() 按行拆分 data: 负载，CRLF 安全处理，缓冲半行以便下次继续。
  - flush() 在流结束时冲刷尾部未换行的行。
- 部分字段提取
  - PartialJSONField.stringValue(for:in:) 从可能未闭合的 JSON 中提取指定字段的字符串值，支持转义与 Unicode 代理对。

**章节来源**
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SSEParser.swift:58-154](file://jj-type/Core/SSEParser.swift#L58-L154)

### SpeechService 与 PhoneticService：语音与音标
- SpeechService
  - 单例共享 AVSpeechSynthesizer，同一文本重复点击停止，不同文本替换；按语言选择发音人；通过通知同步各表面图标状态。
- PhoneticService
  - 基于系统词典离线查询 IPA，缓存最近 256 项；仅对单个英文单词生效；回调在主线程。

**章节来源**
- [SpeechService.swift:24-140](file://jj-type/Core/SpeechService.swift#L24-L140)
- [SpeechService.swift:142-159](file://jj-type/Core/SpeechService.swift#L142-L159)
- [PhoneticService.swift:22-79](file://jj-type/Core/PhoneticService.swift#L22-L79)
- [PhoneticService.swift:81-133](file://jj-type/Core/PhoneticService.swift#L81-L133)

### TranslationHistoryStore：历史记录与持久化
- 数据结构
  - TranslationRecord 包含 id、date、input、output、provider、isFavorite。
- 存储策略
  - 非收藏记录上限 200；收藏记录不受限；新增时去重（相同输入输出不重复添加）。
  - 异步串行 IO 队列保存，合并写入（0.3s 防抖），崩溃安全（原子写入）。
- 展示排序
  - displayRecords 先收藏后最新。

**章节来源**
- [TranslationHistory.swift:16-23](file://jj-type/Translate/TranslationHistory.swift#L16-L23)
- [TranslationHistory.swift:25-72](file://jj-type/Translate/TranslationHistory.swift#L25-L72)
- [TranslationHistory.swift:74-101](file://jj-type/Translate/TranslationHistory.swift#L74-L101)
- [TranslationHistory.swift:103-151](file://jj-type/Translate/TranslationHistory.swift#L103-L151)

## 依赖关系分析
- UI 层依赖
  - TranslationWindowController 依赖 AIClient 发起请求，依赖 SpeechService/PhoneticService 提供朗读与 IPA，依赖 TranslationHistoryStore 记录成功结果。
  - ResultPanelController 依赖 AIClient 发起请求，依赖 SpeechService/PhoneticService，支持 QuickActions 与二维码生成。
- 核心能力依赖
  - AIClient 依赖 PromptBuilder 进行提示词构建与结果提取，依赖 SSEParser 解析流式数据。
  - PromptBuilder 依赖 LanguageRouter 的语言检测结果来生成正确的指令。
- 系统集成
  - AppDelegate 作为协调者，绑定 TranslationWindowController 的回调，并将成功结果写入 TranslationHistoryStore。

```mermaid
classDiagram
class TranslationWindowController {
+onTranslate(text)
+prefillAndTranslate(text)
+showResult(translation, corrected)
+showStreamPreview(text)
+applyHistoryRecord(record)
}
class ResultPanelController {
+showLoading(near, mode, onDismiss)
+showStreamPreview(text)
+showResult(result, replaceEnabled)
+showQuickLoading(actionName)
+showQuickResult(title, text, replaceEnabled)
+showError(message)
}
class AIClient {
+complete(provider, apiKey, systemPrompt, userPrompt, jsonMode)
+stream(provider, apiKey, systemPrompt, userPrompt, jsonMode, onDelta)
+completeVision(provider, apiKey, systemPrompt, userPrompt, imageDataURL)
}
class PromptBuilder {
+systemPrompt(mode, language)
+userPrompt(text, mode)
+parse(text)
+extractLastValidJSON(in)
+extractPlainText(text)
}
class LanguageRouter {
+detect(text)
+makeTask(text)
}
class SSEParser {
+consume(chunk)
+flush()
}
class SpeechService {
+toggle(text)
+speak(text)
+stop()
}
class PhoneticService {
+isSingleEnglishWord(text)
+lookup(text, completion)
}
class TranslationHistoryStore {
+add(input, output, provider)
+toggleFavorite(id)
+remove(id)
+clear()
}
TranslationWindowController --> AIClient : "发起请求"
ResultPanelController --> AIClient : "发起请求"
AIClient --> PromptBuilder : "提示词/提取"
AIClient --> SSEParser : "SSE解析"
TranslationWindowController --> SpeechService : "朗读"
TranslationWindowController --> PhoneticService : "IPA"
ResultPanelController --> SpeechService : "朗读"
ResultPanelController --> PhoneticService : "IPA"
TranslationWindowController --> TranslationHistoryStore : "记录成功"
PromptBuilder --> LanguageRouter : "语言检测"
```

**图表来源**
- [TranslationWindowController.swift:40-157](file://jj-type/Translate/TranslationWindowController.swift#L40-L157)
- [ResultPanelController.swift:14-95](file://jj-type/Translate/ResultPanelController.swift#L14-L95)
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [PromptBuilder.swift:18-101](file://jj-type/Core/PromptBuilder.swift#L18-L101)
- [LanguageRouter.swift:12-54](file://jj-type/Core/LanguageRouter.swift#L12-L54)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SpeechService.swift:24-140](file://jj-type/Core/SpeechService.swift#L24-L140)
- [PhoneticService.swift:22-79](file://jj-type/Core/PhoneticService.swift#L22-L79)
- [TranslationHistory.swift:25-72](file://jj-type/Translate/TranslationHistory.swift#L25-L72)

**章节来源**
- [TranslationWindowController.swift:40-157](file://jj-type/Translate/TranslationWindowController.swift#L40-L157)
- [ResultPanelController.swift:14-95](file://jj-type/Translate/ResultPanelController.swift#L14-L95)
- [AIClient.swift:45-218](file://jj-type/Core/AIClient.swift#L45-L218)
- [PromptBuilder.swift:18-101](file://jj-type/Core/PromptBuilder.swift#L18-L101)
- [LanguageRouter.swift:12-54](file://jj-type/Core/LanguageRouter.swift#L12-L54)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [SpeechService.swift:24-140](file://jj-type/Core/SpeechService.swift#L24-L140)
- [PhoneticService.swift:22-79](file://jj-type/Core/PhoneticService.swift#L22-L79)
- [TranslationHistory.swift:25-72](file://jj-type/Translate/TranslationHistory.swift#L25-L72)

## 性能考虑
- 防抖与节流
  - 输入框 IPA 查询使用 0.25s 防抖，避免每次按键触发字典查找。
  - 流式预览统一使用 80ms 节流，减少 UI 重排与面板高度抖动。
- 异步与并发
  - 历史记录保存使用独立 IO 队列与 0.3s 合并写入，避免阻塞主线程。
  - AIClient 区分短请求与长请求会话，避免长段落因 30s 超时失败。
- 内存与布局
  - 结果面板使用滚动视口限制最大高度，避免超长翻译撑破屏幕。
  - 窗口尺寸持久化时扣除纠正行高度，防止重启后残留额外高度。

[本节为通用指导，不直接分析具体文件]

## 故障排查指南
- 常见错误类型
  - 无效 Base URL、HTTP 状态码错误、网络异常、AI 返回格式异常、无有效结果（可能被截断）。
- 恢复策略
  - 400 兼容回退：不带 response_format 重试一次。
  - max_tokens 截断：非流式与流式均会尝试以双倍预算重试。
  - 推理内容恢复：content 为空时尝试从 reasoning_content 提取 JSON 或纯文本。
- 调试建议
  - 检查 DiagnosticLog 输出的 sse/http 日志，确认 model、json 模式、maxTokens 与耗时。
  - 验证 PromptBuilder 的输出是否为合法 JSON，必要时查看 extractLastValidJSON 的候选集合。
  - 确认 SSEParser 是否正确拆分 data 行，尤其是 CRLF 场景。

**章节来源**
- [AIClient.swift:20-43](file://jj-type/Core/AIClient.swift#L20-L43)
- [AIClient.swift:349-359](file://jj-type/Core/AIClient.swift#L349-L359)
- [AIClient.swift:425-467](file://jj-type/Core/AIClient.swift#L425-L467)
- [AIClient.swift:531-565](file://jj-type/Core/AIClient.swift#L531-L565)
- [SSEParser.swift:15-56](file://jj-type/Core/SSEParser.swift#L15-L56)
- [PromptBuilder.swift:103-153](file://jj-type/Core/PromptBuilder.swift#L103-L153)

## 结论
JJType 的 AI 翻译与纠正功能通过清晰的职责划分与稳健的错误恢复机制，实现了高可用的跨平台桌面体验。TranslationWindowController 与 ResultPanelController 分别承担输入窗口与浮动结果面板的职责，配合 AIClient 的流式能力与 PromptBuilder 的健壮提取，保证了流畅的实时反馈与可靠的结果呈现。LanguageRouter 与辅助服务（SpeechService、PhoneticService、SSEParser）进一步提升了用户体验与性能表现。建议在后续迭代中持续优化提示词工程与错误提示文案，并根据用户反馈扩展快捷动作与多模态能力。