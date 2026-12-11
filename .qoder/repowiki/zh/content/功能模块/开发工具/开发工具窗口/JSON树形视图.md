# JSON树形视图

<cite>
**本文档引用的文件**
- [DevToolWindowController.swift](file://jj-type/Tools/DevToolWindowController.swift)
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
10. [附录](#附录)

## 简介
本技术文档聚焦 JJType 开发工具窗口中的 JSON 树形视图功能，重点说明：
- JSONNode 的懒加载机制与节点类型判断（字符串、数字、布尔值、null、数组、字典）
- 子节点的按需构建与缓存策略
- NSOutlineView 的数据源与代理实现（展开/折叠、行视图复用）
- 自定义 JSONRowView 的渲染逻辑
- 树形视图的性能优化（分支懒加载、内存管理、大文件处理）
- 扩展新节点类型、自定义节点样式、优化树形渲染的实践方法

该功能通过“树形/文本”切换展示 JSON 结果，默认以可折叠的树形视图呈现，仅在用户切换到文本模式时才填充完整文本视图，从而避免不必要的渲染开销。

## 项目结构
JSON 树形视图的实现集中在开发者工具窗口的控制器中，包含数据模型、NSOutlineView 配置、数据源/代理协议实现以及自定义行视图。

```mermaid
graph TB
A["DevToolWindowController<br/>窗口控制器"] --> B["JSONNode<br/>懒加载节点"]
A --> C["NSOutlineView<br/>树形控件"]
A --> D["JSONRowView<br/>自定义行视图"]
A --> E["NSTextView(TextKit 2)<br/>文本视图"]
A --> F["NSSegmentedControl<br/>树形/文本切换"]
A --> G["按钮组<br/>格式化/压缩/复制等"]
C --> H["数据源/代理<br/>children/numberOfChildrenOfItem/viewFor"]
D --> I["keyLabel/valueLabel<br/>键/值标签"]
```

图表来源
- [DevToolWindowController.swift:34-98](file://jj-type/Tools/DevToolWindowController.swift#L34-L98)
- [DevToolWindowController.swift:116-127](file://jj-type/Tools/DevToolWindowController.swift#L116-L127)
- [DevToolWindowController.swift:247-259](file://jj-type/Tools/DevToolWindowController.swift#L247-L259)
- [DevToolWindowController.swift:681-709](file://jj-type/Tools/DevToolWindowController.swift#L681-L709)
- [DevToolWindowController.swift:712-767](file://jj-type/Tools/DevToolWindowController.swift#L712-L767)

章节来源
- [DevToolWindowController.swift:1-26](file://jj-type/Tools/DevToolWindowController.swift#L1-L26)
- [DevToolWindowController.swift:100-192](file://jj-type/Tools/DevToolWindowController.swift#L100-L192)

## 核心组件
- JSONNode：封装单个 JSON 值的懒加载节点，负责类型判断、子节点按需构建与缓存。
- DevToolWindowController：窗口控制器，负责 NSOutlineView 的配置、数据源/代理实现、视图模式切换、右键菜单与复制操作。
- JSONRowView：自定义 NSTableCellView，负责每行的键/值渲染与类型着色。
- TextKit 2 NSTextView：用于文本模式下的结果展示，采用惰性布局避免全量排版。

章节来源
- [DevToolWindowController.swift:34-98](file://jj-type/Tools/DevToolWindowController.swift#L34-L98)
- [DevToolWindowController.swift:112-127](file://jj-type/Tools/DevToolWindowController.swift#L112-L127)
- [DevToolWindowController.swift:712-767](file://jj-type/Tools/DevToolWindowController.swift#L712-L767)

## 架构总览
JSON 树形视图的核心流程如下：
- 解析输入后生成 JSON 对象，创建根 JSONNode（仅根节点），子节点在展开时按需构建并缓存。
- NSOutlineView 通过数据源/代理获取子节点数量与视图，触发懒加载。
- JSONRowView 根据节点类型渲染键/值，并进行类型着色。
- 树形/文本模式切换控制 NSOutlineView 与 NSTextView 的可见性，避免不必要的文本渲染。

```mermaid
sequenceDiagram
participant User as "用户"
participant Ctrl as "DevToolWindowController"
participant Outline as "NSOutlineView"
participant Node as "JSONNode"
participant Row as "JSONRowView"
User->>Ctrl : 点击“格式化/压缩”等操作
Ctrl->>Ctrl : 后台线程执行转换
Ctrl->>Ctrl : present(result, transform)
Ctrl->>Node : 创建根节点(JSONNode(key : nil, value : object))
Ctrl->>Outline : reloadData() + expandItem(nil)
Outline->>Ctrl : numberOfChildrenOfItem(item)
Ctrl->>Node : children.count(首次访问构建子节点)
Outline->>Ctrl : child(index, ofItem)
Ctrl->>Node : children[index]
Outline->>Ctrl : viewFor(tableColumn, item)
Ctrl->>Row : makeView(withIdentifier : "jsonRow") + configure(node)
Row-->>Outline : 返回渲染后的行视图
Outline-->>User : 显示树形节点
```

图表来源
- [DevToolWindowController.swift:551-587](file://jj-type/Tools/DevToolWindowController.swift#L551-L587)
- [DevToolWindowController.swift:681-709](file://jj-type/Tools/DevToolWindowController.swift#L681-L709)
- [DevToolWindowController.swift:712-767](file://jj-type/Tools/DevToolWindowController.swift#L712-L767)

## 详细组件分析

### JSONNode 懒加载与类型判断
JSONNode 是树形视图的数据模型，具有以下特性：
- 节点类型判断：支持字符串、数字、布尔值、null、数组、字典；布尔值通过 CFBooleanGetTypeID 区分。
- 子节点按需构建：children 属性在首次访问时构建当前分支的子节点，并缓存到 cachedChildren。
- 可展开性：isExpandable 对数组和字典返回 true，其他类型为 false。
- 计数摘要：countText 为容器节点提供“项数/键数”的摘要文本。

```mermaid
classDiagram
class JSONNode {
+String? key
+Any value
+Kind kind
-JSONNode[] cachedChildren
+children() JSONNode[]
+isExpandable() Bool
+countText() String
+init(key, value)
}
class Kind {
<<enumeration>>
string
number
bool
nullValue
array
dictionary
}
JSONNode --> Kind : "使用"
```

图表来源
- [DevToolWindowController.swift:34-98](file://jj-type/Tools/DevToolWindowController.swift#L34-L98)

章节来源
- [DevToolWindowController.swift:34-98](file://jj-type/Tools/DevToolWindowController.swift#L34-L98)

### NSOutlineView 数据源与代理实现
NSOutlineView 的数据源与代理由 DevToolWindowController 实现，关键方法包括：
- numberOfChildrenOfItem：返回子节点数量，首次访问 children 时构建当前分支。
- child：返回指定索引的子节点。
- isItemExpandable：根据节点的可展开性决定是否显示展开箭头。
- viewFor：复用标识为 "jsonRow" 的行视图，调用 JSONRowView.configure(node) 进行渲染。

```mermaid
flowchart TD
Start(["outlineView 请求"]) --> CheckExpand{"节点可展开?"}
CheckExpand --> |否| ReturnZero["返回 0"]
CheckExpand --> |是| AccessChildren["访问 children"]
AccessChildren --> BuildBranch{"cachedChildren 为空?"}
BuildBranch --> |是| BuildNodes["构建当前分支子节点并缓存"]
BuildBranch --> |否| UseCache["使用缓存子节点"]
BuildNodes --> ReturnCount["返回子节点数量"]
UseCache --> ReturnCount
ReturnCount --> RequestView["请求行视图"]
RequestView --> ReuseView["makeView(withIdentifier:'jsonRow')"]
ReuseView --> Configure["configure(node)"]
Configure --> Render["渲染键/值与类型着色"]
Render --> End(["完成"])
```

图表来源
- [DevToolWindowController.swift:681-709](file://jj-type/Tools/DevToolWindowController.swift#L681-L709)
- [DevToolWindowController.swift:712-767](file://jj-type/Tools/DevToolWindowController.swift#L712-L767)

章节来源
- [DevToolWindowController.swift:681-709](file://jj-type/Tools/DevToolWindowController.swift#L681-L709)

### JSONRowView 渲染逻辑
JSONRowView 继承自 NSTableCellView，负责每行的键/值渲染：
- 键标签：显示带引号的键名（如 "key":）。
- 值标签：根据节点类型设置颜色与内容：
  - 容器（字典/数组）：显示 "{…}" 或 "[…]" 及计数摘要。
  - 字符串：绿色，显示带引号的字符串。
  - 数字：蓝色，显示数值。
  - 布尔值：紫色，显示 true/false。
  - null：灰色，显示 "null"。

```mermaid
classDiagram
class JSONRowView {
-NSTextField keyLabel
-NSTextField valueLabel
+configure(node : JSONNode) void
}
class NSTableCellView {
<<AppKit>>
}
JSONRowView --|> NSTableCellView : "继承"
```

图表来源
- [DevToolWindowController.swift:712-767](file://jj-type/Tools/DevToolWindowController.swift#L712-L767)

章节来源
- [DevToolWindowController.swift:712-767](file://jj-type/Tools/DevToolWindowController.swift#L712-L767)

### 视图模式切换与文本视图惰性填充
- 树形/文本切换：NSSegmentedControl 控制 NSOutlineView 与 NSTextView 的可见性。
- 文本视图惰性填充：resultTextStale 标记文本视图是否需要填充，仅在切换到文本模式时赋值，避免树形模式下不必要的文本渲染。
- 复制与交换：始终从 prettyText 读取完整输出，而非视图内容，确保剪贴板与输入框的一致性。

章节来源
- [DevToolWindowController.swift:421-440](file://jj-type/Tools/DevToolWindowController.swift#L421-L440)
- [DevToolWindowController.swift:551-587](file://jj-type/Tools/DevToolWindowController.swift#L551-L587)
- [DevToolWindowController.swift:624-644](file://jj-type/Tools/DevToolWindowController.swift#L624-L644)

## 依赖关系分析
- DevToolWindowController 依赖：
  - JSONNode：作为树形数据模型。
  - NSOutlineView：作为树形控件，需实现数据源与代理。
  - JSONRowView：作为自定义行视图，负责渲染。
  - NSTextView：用于文本模式的结果展示。
  - NSSegmentedControl：用于树形/文本模式切换。
- 外部依赖：
  - AppKit：提供 NSOutlineView、NSTableCellView、NSTextView 等 UI 组件。
  - Foundation：提供 JSONSerialization、CFBooleanGetTypeID 等基础能力。

```mermaid
graph LR
Ctrl["DevToolWindowController"] --> Node["JSONNode"]
Ctrl --> Outline["NSOutlineView"]
Ctrl --> Row["JSONRowView"]
Ctrl --> Text["NSTextView"]
Ctrl --> Seg["NSSegmentedControl"]
Outline --> DataSrc["数据源/代理"]
Row --> Labels["keyLabel/valueLabel"]
```

图表来源
- [DevToolWindowController.swift:116-127](file://jj-type/Tools/DevToolWindowController.swift#L116-L127)
- [DevToolWindowController.swift:247-259](file://jj-type/Tools/DevToolWindowController.swift#L247-L259)
- [DevToolWindowController.swift:681-709](file://jj-type/Tools/DevToolWindowController.swift#L681-L709)
- [DevToolWindowController.swift:712-767](file://jj-type/Tools/DevToolWindowController.swift#L712-L767)

章节来源
- [DevToolWindowController.swift:100-192](file://jj-type/Tools/DevToolWindowController.swift#L100-L192)
- [DevToolWindowController.swift:233-399](file://jj-type/Tools/DevToolWindowController.swift#L233-L399)

## 性能考量
- 分支懒加载：子节点仅在展开时构建，未展开分支不分配内存，适合大文件场景。
- 缓存策略：cachedChildren 缓存已构建的子节点，避免重复计算。
- 文本视图惰性布局：TextKit 2 的 NSTextView 仅布局屏幕内内容，避免全量排版导致的卡顿。
- 内存管理：关闭窗口时释放所有重型状态（文本、树根、prettyText），确保大 JSON 不会驻留内存。
- 后台处理：转换操作在后台队列执行，避免阻塞主线程。

章节来源
- [DevToolWindowController.swift:1-26](file://jj-type/Tools/DevToolWindowController.swift#L1-L26)
- [DevToolWindowController.swift:222-229](file://jj-type/Tools/DevToolWindowController.swift#L222-L229)
- [DevToolWindowController.swift:539-547](file://jj-type/Tools/DevToolWindowController.swift#L539-L547)

## 故障排查指南
- 树形视图无响应：检查 NSOutlineView 的数据源与代理是否正确设置，确认 numberOfChildrenOfItem 与 child 方法返回有效数据。
- 行视图未渲染：确认 JSONRowView 的 identifier 是否为 "jsonRow"，并确保 makeView 成功复用。
- 文本模式空白：检查 resultTextStale 标记是否在切换到文本模式时被正确消费。
- 内存泄漏：确保关闭窗口时调用 releaseHeavyState 清空 treeRoot、prettyText 等变量。

章节来源
- [DevToolWindowController.swift:222-229](file://jj-type/Tools/DevToolWindowController.swift#L222-L229)
- [DevToolWindowController.swift:421-440](file://jj-type/Tools/DevToolWindowController.swift#L421-L440)
- [DevToolWindowController.swift:681-709](file://jj-type/Tools/DevToolWindowController.swift#L681-L709)
- [DevToolWindowController.swift:712-767](file://jj-type/Tools/DevToolWindowController.swift#L712-L767)

## 结论
JSON 树形视图通过 JSONNode 的懒加载机制与 NSOutlineView 的数据源/代理实现，实现了高效的大文件 JSON 展示。结合 TextKit 2 的惰性布局与严格的内存管理策略，确保了良好的用户体验与性能表现。扩展新节点类型或自定义样式时，只需在 JSONNode 的类型判断与 JSONRowView 的渲染逻辑中添加相应分支即可。

## 附录
- 扩展新节点类型：
  - 在 JSONNode 的 init 中添加新的类型判断分支。
  - 在 JSONRowView 的 configure 中添加对应的渲染逻辑。
- 自定义节点样式：
  - 修改 JSONRowView 中的 keyLabel 与 valueLabel 字体、颜色与布局约束。
- 优化树形渲染性能：
  - 确保 children 的构建逻辑尽可能轻量，避免在首次访问时执行耗时操作。
  - 合理使用缓存，避免重复构建相同分支。

章节来源
- [DevToolWindowController.swift:34-98](file://jj-type/Tools/DevToolWindowController.swift#L34-L98)
- [DevToolWindowController.swift:712-767](file://jj-type/Tools/DevToolWindowController.swift#L712-L767)