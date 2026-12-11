# JSON 转换功能

<cite>
**本文引用的文件**   
- [DevToolTransforms.swift](file://jj-type/Tools/DevToolTransforms.swift)
- [DevToolWindowController.swift](file://jj-type/Tools/DevToolWindowController.swift)
- [README.md](file://README.md)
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
10. [附录：使用示例与边界情况](#附录使用示例与边界情况)

## 简介

JJType 的开发工具窗口提供一组常用的数据格式转换能力，其中 JSON 相关功能包括：

- **JSON 格式化**：将紧凑或缩进混乱的 JSON 转换为可读的多行格式。
- **JSON 压缩**：将 JSON 转换为最小化的单行字符串。
- **JSON 转字符串**：将 JSON 序列化为一个可直接粘贴到代码常量中的带引号字符串字面量。
- **字符串转 JSON**：接受带引号的完整 JSON 字符串字面量，或只包含转义内容的原始文本，并还原为纯 JSON 文本。

这些功能由纯 Swift 转换逻辑和 AppKit 展示层共同实现：转换逻辑不依赖 UI，便于测试；UI 负责输入、按钮、结果展示、树形浏览、复制和内存释放。

**章节来源**
- [DevToolTransforms.swift:1-15](file://jj-type/Tools/DevToolTransforms.swift#L1-L15)
- [DevToolWindowController.swift:1-27](file://jj-type/Tools/DevToolWindowController.swift#L1-L27)
- [README.md:124-138](file://README.md#L124-L138)

## 项目结构

JSON 转换功能主要分布在两个文件中：

| 文件 | 职责 |
|---|---|
| `DevToolTransforms.swift` | 定义转换类型、统一入口、JSON/Base64/URI/哈希/JWT/时间戳/命名/URL 等具体转换逻辑 |
| `DevToolWindowController.swift` | 开发工具窗口控制器，负责 UI、按钮绑定、后台执行、结果呈现、树形视图、复制与交换 |

```mermaid
graph TB
A["用户输入"] --> B["DevToolWindowController<br/>按钮点击处理"]
B --> C["后台队列执行转换"]
C --> D["DevToolTransforms.apply"]
D --> E["JSON 格式化 / 压缩"]
D --> F["JSON 转字符串"]
D --> G["字符串转 JSON"]
E --> H["结果对象 + 文本"]
F --> H
G --> H
H --> I["树形视图或文本视图"]
I --> J["复制结果 / 结果回写输入"]
```

**图表来源**
- [DevToolWindowController.swift:527-547](file://jj-type/Tools/DevToolWindowController.swift#L527-L547)
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)

**章节来源**
- [DevToolTransforms.swift:16-75](file://jj-type/Tools/DevToolTransforms.swift#L16-L75)
- [DevToolWindowController.swift:100-154](file://jj-type/Tools/DevToolWindowController.swift#L100-L154)

## 核心组件

### DevToolTransforms

`DevToolTransforms` 是纯 Swift 转换引擎，对外暴露统一的 `apply(_:to:)` 方法。它把 JSON 格式化、压缩、JSON 转字符串、字符串转 JSON 等逻辑集中在 `applyLegacy(_:to:)` 中，并通过枚举 `Kind` 区分不同操作。

关键设计点：

- 所有转换函数都是“全函数”风格：非法输入返回错误信息，而不是抛出异常。
- JSON 解析统一使用 `JSONSerialization.jsonObject(with:options:)`，并启用 `.fragmentsAllowed`。
- JSON 序列化统一使用 `JSONSerialization.data(withJSONObject:options:)`。
- 格式化结果会附带可被树形视图使用的解析对象。

**章节来源**
- [DevToolTransforms.swift:16-51](file://jj-type/Tools/DevToolTransforms.swift#L16-L51)
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)
- [DevToolTransforms.swift:79-165](file://jj-type/Tools/DevToolTransforms.swift#L79-L165)

### DevToolWindowController

`DevToolWindowController` 是开发工具的窗口控制器，负责：

- 创建输入框、结果文本框、JSON 树形视图和操作按钮。
- 将按钮点击映射到 `DevToolTransforms.Kind`。
- 在后台队列执行耗时转换，避免冻结主线程。
- 根据是否有解析对象决定显示树形还是文本。
- 管理大 JSON 的内存释放策略。

**章节来源**
- [DevToolWindowController.swift:100-154](file://jj-type/Tools/DevToolWindowController.swift#L100-L154)
- [DevToolWindowController.swift:527-547](file://jj-type/Tools/DevToolWindowController.swift#L527-L547)
- [DevToolWindowController.swift:551-596](file://jj-type/Tools/DevToolWindowController.swift#L551-L596)

## 架构总览

JSON 转换的整体流程如下：

```mermaid
sequenceDiagram
participant U as "用户"
participant W as "DevToolWindowController"
participant Q as "后台队列"
participant T as "DevToolTransforms"
participant S as "JSONSerialization"
participant V as "结果视图"
U->>W : "点击 JSON 转换按钮"
W->>W : "读取输入并校验非空"
W->>Q : "提交转换任务"
Q->>T : "apply(kind, to : input)"
T->>S : "解析 JSON"
S-->>T : "对象或失败"
T->>S : "序列化输出"
S-->>T : "字节流"
T-->>W : "Result(output, error, object)"
W->>V : "设置树形或文本结果"
V-->>U : "显示结果"
```

**图表来源**
- [DevToolWindowController.swift:527-547](file://jj-type/Tools/DevToolWindowController.swift#L527-L547)
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)
- [DevToolTransforms.swift:79-165](file://jj-type/Tools/DevToolTransforms.swift#L79-L165)

## 详细组件分析

### JSON 格式化 jsonPretty

**目标**

将任意合法 JSON 转换为可读的多行格式，同时保留键顺序。

**实现原理**

1. 将输入字符串转为 UTF-8 数据。
2. 使用 `JSONSerialization.jsonObject(with:options:)` 解析，选项为 `[.fragmentsAllowed]`。
3. 若解析失败，返回错误。
4. 使用 `JSONSerialization.data(withJSONObject:options:)` 序列化，选项为 `[.prettyPrinted, .fragmentsAllowed]`。
5. 将字节流转为字符串。
6. 对于格式化模式，额外返回解析后的对象，供树形视图使用。

**使用场景**

- 查看结构复杂的 JSON。
- 调试 API 响应。
- 生成人类可读的配置或日志片段。

**输入验证规则**

- 输入必须是合法 JSON。
- 支持片段式 JSON，例如单个值或数组。

**错误处理**

- 解析失败时返回“不是有效的 JSON”。
- 序列化失败时返回“序列化失败”。

**性能特点**

- 解析和序列化都在后台队列执行。
- 格式化结果会附带对象，用于树形视图。

```mermaid
flowchart TD
Start(["开始"]) --> ToData["UTF-8 编码"]
ToData --> Parse["JSONSerialization 解析<br/>允许片段"]
Parse --> Valid{"是否合法 JSON"}
Valid --> |否| Error["返回错误"]
Valid --> |是| Serialize["JSONSerialization 序列化<br/>格式化 + 允许片段"]
Serialize --> Text["转为字符串"]
Text --> Object["附带解析对象"]
Object --> End(["返回结果"])
Error --> End
```

**图表来源**
- [DevToolTransforms.swift:81-95](file://jj-type/Tools/DevToolTransforms.swift#L81-L95)

**章节来源**
- [DevToolTransforms.swift:81-95](file://jj-type/Tools/DevToolTransforms.swift#L81-L95)

### JSON 压缩 jsonMinify

**目标**

将 JSON 压缩为最小化字符串，适合嵌入配置、日志或传输负载。

**实现原理**

1. 将输入字符串转为 UTF-8 数据。
2. 使用 `JSONSerialization.jsonObject(with:options:)` 解析，选项为 `[.fragmentsAllowed]`。
3. 使用 `JSONSerialization.data(withJSONObject:options:)` 序列化，选项为 `[.fragmentsAllowed]`，不启用 `.prettyPrinted`。
4. 将字节流转为字符串。
5. 不附带解析对象，因为压缩结果不需要树形视图。

**使用场景**

- 生成最小化 JSON。
- 作为常量或配置值。
- 减少存储或传输体积。

**输入验证规则**

- 输入必须是合法 JSON。
- 支持片段式 JSON。

**错误处理**

- 解析失败时返回“不是有效的 JSON”。
- 序列化失败时返回“序列化失败”。

**性能特点**

- 不生成格式化输出，也不构建树形对象，开销更低。

```mermaid
flowchart TD
Start(["开始"]) --> ToData["UTF-8 编码"]
ToData --> Parse["JSONSerialization 解析<br/>允许片段"]
Parse --> Valid{"是否合法 JSON"}
Valid --> |否| Error["返回错误"]
Valid --> |是| Serialize["JSONSerialization 序列化<br/>仅允许片段"]
Serialize --> Text["转为字符串"]
Text --> End(["返回结果"])
Error --> End
```

**图表来源**
- [DevToolTransforms.swift:81-95](file://jj-type/Tools/DevToolTransforms.swift#L81-L95)

**章节来源**
- [DevToolTransforms.swift:81-95](file://jj-type/Tools/DevToolTransforms.swift#L81-L95)

### JSON 转字符串 jsonToString

**目标**

将 JSON 序列化为一个带双引号的字符串字面量，可以直接粘贴到代码常量中。

**实现原理**

1. 将输入字符串转为 UTF-8 数据。
2. 使用 `JSONSerialization.jsonObject(with:options:)` 解析，选项为 `[.fragmentsAllowed]`。
3. 将对象序列化为最小化 JSON 文本。
4. 再次将该文本作为 JSON 字符串进行序列化，从而自动添加外层双引号和必要的转义。
5. 最终结果是带引号的 JSON 字符串字面量。

**使用场景**

- 将 JSON 放入 Swift、Objective-C、Java、JavaScript 等语言的字符串常量。
- 生成测试数据。
- 将 JSON 作为配置值传递。

**输入验证规则**

- 输入必须是合法 JSON。
- 内部字符会被正确转义。

**错误处理**

- 解析失败时返回“不是有效的 JSON”。
- 转义失败时返回“转义失败”。

**安全性考虑**

- 通过 JSON 序列化完成转义，避免手动拼接带来的注入风险。
- 输出始终是一个合法 JSON 字符串字面量。

```mermaid
flowchart TD
Start(["开始"]) --> ToData["UTF-8 编码"]
ToData --> Parse["JSONSerialization 解析<br/>允许片段"]
Parse --> Valid{"是否合法 JSON"}
Valid --> |否| Error["返回错误"]
Valid --> |是| Compact["序列化为最小化 JSON"]
Compact --> Escape["再次序列化为 JSON 字符串字面量"]
Escape --> Literal["得到带引号的字符串"]
Literal --> End(["返回结果"])
Error --> End
```

**图表来源**
- [DevToolTransforms.swift:96-112](file://jj-type/Tools/DevToolTransforms.swift#L96-L112)

**章节来源**
- [DevToolTransforms.swift:96-112](file://jj-type/Tools/DevToolTransforms.swift#L96-L112)

### 字符串转 JSON stringToJson

**目标**

接受带引号的完整 JSON 字符串字面量，或只包含转义内容的原始文本，还原为纯 JSON 文本。

**实现原理**

1. 如果输入以双引号开头和结尾，则去掉外层双引号。
2. 对回车、换行、制表符进行规范化处理，使其成为合法的 JSON 字符串内容。
3. 重新加上双引号，构造一个完整的 JSON 字符串字面量。
4. 使用 `JSONSerialization.jsonObject(with:options:)` 解析。
5. 将解析结果强制转换为字符串。
6. 返回原始 JSON 文本。

**使用场景**

- 从代码常量中提取 JSON 内容。
- 将编辑器中复制的带引号字符串还原为 JSON。
- 清理来自日志或剪贴板的 JSON 字符串。

**输入验证规则**

- 输入必须能被解析为 JSON 字符串。
- 支持带引号和不带引号两种形式。
- 换行和制表符会被规范化。

**错误处理**

- 无法解析为 JSON 字符串时返回“不是有效的 JSON 字符串文本”。

**安全性考虑**

- 通过 JSON 解析器验证内容，而不是直接拼接。
- 对常见空白字符做规范化，提高兼容性。

```mermaid
flowchart TD
Start(["开始"]) --> CheckQuotes{"是否以双引号开头和结尾"}
CheckQuotes --> |是| Strip["去掉外层双引号"]
CheckQuotes --> |否| Keep["保持原输入"]
Strip --> Normalize["规范化换行和制表符"]
Keep --> Normalize
Normalize --> Wrap["重新加上双引号"]
Wrap --> Parse["JSONSerialization 解析"]
Parse --> StringCheck{"是否为字符串"}
StringCheck --> |否| Error["返回错误"]
StringCheck --> |是| Output["返回原始 JSON 文本"]
Error --> End(["结束"])
Output --> End
```

**图表来源**
- [DevToolTransforms.swift:113-132](file://jj-type/Tools/DevToolTransforms.swift#L113-L132)

**章节来源**
- [DevToolTransforms.swift:113-132](file://jj-type/Tools/DevToolTransforms.swift#L113-L132)

### JSONSerialization 的使用方式与安全说明

#### 解析阶段

解析时使用：

- `JSONSerialization.jsonObject(with:options:)`
- 选项：`.fragmentsAllowed`

`.fragmentsAllowed` 的作用是允许解析非完整 JSON 文档，例如单个字符串、数字、布尔值或数组。这在开发工具中很有用，因为用户可能只粘贴了 JSON 的一部分。

#### 序列化阶段

序列化时使用：

- `JSONSerialization.data(withJSONObject:options:)`
- 格式化模式：`.prettyPrinted` 和 `.fragmentsAllowed`
- 压缩模式：仅 `.fragmentsAllowed`
- JSON 转字符串：先最小化 JSON，再将其作为字符串序列化

#### 安全性考虑

- 使用官方 `JSONSerialization`，避免手写解析器带来的安全风险。
- `.fragmentsAllowed` 提高了兼容性，但不会降低 JSON 语法校验强度。
- 非法输入统一返回错误字符串，不会静默崩溃。
- 字符串字面量通过 JSON 序列化生成，自动处理转义。

**章节来源**
- [DevToolTransforms.swift:81-132](file://jj-type/Tools/DevToolTransforms.swift#L81-L132)

## 依赖关系分析

JSON 转换功能的依赖关系如下：

```mermaid
graph LR
W["DevToolWindowController"] --> K["DevToolTransforms.Kind"]
W --> R["DevToolTransforms.Result"]
W --> T["DevToolTransforms.apply"]
T --> S["JSONSerialization"]
T --> O["解析对象"]
T --> X["错误字符串"]
W --> V["NSTextView"]
W --> N["NSOutlineView"]
N --> J["JSONNode"]
```

**图表来源**
- [DevToolWindowController.swift:100-154](file://jj-type/Tools/DevToolWindowController.swift#L100-L154)
- [DevToolWindowController.swift:30-98](file://jj-type/Tools/DevToolWindowController.swift#L30-L98)
- [DevToolTransforms.swift:16-75](file://jj-type/Tools/DevToolTransforms.swift#L16-L75)

### 组件耦合与内聚性

- `DevToolTransforms` 高内聚：所有转换逻辑集中在一个枚举和静态方法中。
- `DevToolWindowController` 低耦合：只负责 UI 和调度，不直接实现 JSON 转换。
- `JSONNode` 封装树形节点，延迟构建子节点，降低内存占用。

### 外部依赖

- Foundation 的 `JSONSerialization`。
- AppKit 的 `NSTextView`、`NSOutlineView`、`NSWindowController`。
- CryptoKit 用于哈希（不属于 JSON 转换，但同属开发工具）。

**章节来源**
- [DevToolTransforms.swift:13-15](file://jj-type/Tools/DevToolTransforms.swift#L13-L15)
- [DevToolWindowController.swift:28-27](file://jj-type/Tools/DevToolWindowController.swift#L28-L27)
- [DevToolWindowController.swift:30-98](file://jj-type/Tools/DevToolWindowController.swift#L30-L98)

## 性能考虑

### 后台执行

转换逻辑在后台队列执行，避免阻塞主线程：

- 输入读取在主线程。
- 解析和序列化在后台队列。
- UI 更新回到主线程。

### 大 JSON 优化

- 使用 TextKit 2 文本视图，避免全文布局。
- JSON 树形视图延迟构建子节点。
- 关闭窗口时清空输入、结果、树根和缓存文本。
- 状态栏使用 `utf8.count` 计算大小，避免逐字符统计。

### 序列化优化

- 压缩模式不启用格式化。
- JSON 转字符串先最小化，再转义。
- 格式化模式才附带解析对象。

**章节来源**
- [DevToolWindowController.swift:1-27](file://jj-type/Tools/DevToolWindowController.swift#L1-L27)
- [DevToolWindowController.swift:527-547](file://jj-type/Tools/DevToolWindowController.swift#L527-L547)
- [DevToolWindowController.swift:551-596](file://jj-type/Tools/DevToolWindowController.swift#L551-L596)
- [DevToolWindowController.swift:608-619](file://jj-type/Tools/DevToolWindowController.swift#L608-L619)

## 故障排查指南

### 常见问题

| 现象 | 可能原因 | 处理方式 |
|---|---|---|
| 提示“不是有效的 JSON” | 输入不符合 JSON 语法 | 检查括号、逗号、引号、键名 |
| 提示“序列化失败” | 对象无法序列化 | 检查数据类型 |
| 提示“转义失败” | JSON 字符串转义过程出错 | 检查嵌套字符串和特殊字符 |
| 提示“不是有效的 JSON 字符串文本” | 输入无法解析为 JSON 字符串 | 确认是否带引号或是否需要规范化换行 |
| 界面卡顿 | 大 JSON 正在解析或序列化 | 等待后台任务完成，避免重复点击 |
| 内存占用高 | 大 JSON 未释放 | 关闭窗口以释放内存 |

### 调试建议

- 先用 JSON 格式化确认输入是否合法。
- 再用 JSON 压缩确认最小输出。
- 使用 JSON 转字符串生成代码常量。
- 使用字符串转 JSON 还原带引号的字符串。
- 查看状态栏的错误信息和结果大小。

**章节来源**
- [DevToolTransforms.swift:81-132](file://jj-type/Tools/DevToolTransforms.swift#L81-L132)
- [DevToolWindowController.swift:551-596](file://jj-type/Tools/DevToolWindowController.swift#L551-L596)

## 结论

JJType 的 JSON 转换功能以清晰的职责分离为基础：

- `DevToolTransforms` 负责纯逻辑转换。
- `DevToolWindowController` 负责 UI、调度和内存管理。
- `JSONSerialization` 提供稳定、安全的解析和序列化能力。
- `.fragmentsAllowed` 提升兼容性，同时保持语法校验。
- 四种转换模式覆盖常见 JSON 使用场景。
- 错误处理统一返回错误字符串，便于用户理解。
- 后台执行和大对象优化保证交互流畅。

**章节来源**
- [DevToolTransforms.swift:1-15](file://jj-type/Tools/DevToolTransforms.swift#L1-L15)
- [DevToolWindowController.swift:1-27](file://jj-type/Tools/DevToolWindowController.swift#L1-L27)
- [README.md:124-138](file://README.md#L124-L138)

## 附录：使用示例与边界情况

### 使用示例

以下示例描述典型操作流程，不展示具体代码内容。

#### JSON 格式化

1. 在输入区粘贴紧凑 JSON。
2. 点击“格式化”。
3. 查看多行结果。
4. 切换到树形视图浏览结构。
5. 复制结果或回写到输入区继续转换。

#### JSON 压缩

1. 在输入区粘贴 JSON。
2. 点击“压缩”。
3. 查看最小化字符串。
4. 复制到配置或日志中。

#### JSON 转字符串

1. 在输入区粘贴 JSON。
2. 点击“转字符串”。
3. 得到带双引号的字符串字面量。
4. 粘贴到代码常量中。

#### 字符串转 JSON

1. 在输入区粘贴带双引号的 JSON 字符串字面量。
2. 点击“转JSON”。
3. 得到原始 JSON 文本。
4. 继续格式化或压缩。

### 边界情况

| 输入 | 行为 |
|---|---|
| 单个 JSON 值 | 支持，因为启用 `.fragmentsAllowed` |
| 带引号的字符串字面量 | 字符串转 JSON 会去掉外层引号并还原内容 |
| 含换行和制表符的字符串 | 字符串转 JSON 会规范化 |
| 非法 JSON | 返回明确错误 |
| 超大 JSON | 后台执行，树形视图延迟构建，关闭窗口释放内存 |

**章节来源**
- [DevToolTransforms.swift:81-132](file://jj-type/Tools/DevToolTransforms.swift#L81-L132)
- [DevToolWindowController.swift:527-596](file://jj-type/Tools/DevToolWindowController.swift#L527-L596)