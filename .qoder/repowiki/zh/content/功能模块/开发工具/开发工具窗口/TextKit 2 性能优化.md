# TextKit 2 性能优化

<cite>
**本文引用的文件**   
- [DevToolWindowController.swift](file://jj-type/Tools/DevToolWindowController.swift)
- [tools.md](file://openwiki/capability/tools.md)
</cite>

## 目录
1. [引言](#引言)
2. [项目结构](#项目结构)
3. [核心组件](#核心组件)
4. [架构总览](#架构总览)
5. [详细组件分析](#详细组件分析)
6. [依赖关系分析](#依赖关系分析)
7. [性能考量](#性能考量)
8. [故障排查指南](#故障排查指南)
9. [结论](#结论)
10. [附录](#附录)

## 引言
本文面向 JJType 开发工具窗口（⌥J）中基于 TextKit 2 的文本视图性能优化，系统梳理从 TextKit 1 迁移到 TextKit 2 的技术决策、布局引擎差异、内存与性能对比，并给出 NSTextView(usingTextLayoutManager:) 的配置要点、懒加载布局、估算布局、增量更新等高级特性的使用建议。文档同时覆盖多 MB 级 JSON 大文档的处理策略、滚动与编辑响应性保障、以及监控与极端场景处理实践。

## 项目结构
- 开发工具窗口位于 jj-type/Tools 目录，核心实现集中在 DevToolWindowController.swift。
- 能力说明与工程背景在 openwiki/capability/tools.md 中补充。

```mermaid
graph TB
subgraph "开发工具窗口"
DVC["DevToolWindowController<br/>窗口控制器"]
TVI["inputTextView<br/>NSTextView(TextKit 2)"]
TVR["resultTextView<br/>NSTextView(TextKit 2)"]
OUT["outlineView<br/>NSOutlineView(树形模式)"]
BTN["转换按钮组<br/>JSON/Base64/URI/哈希/解析"]
end
DVC --> TVI
DVC --> TVR
DVC --> OUT
DVC --> BTN
```

图表来源
- [DevToolWindowController.swift:100-192](file://jj-type/Tools/DevToolWindowController.swift#L100-L192)
- [DevToolWindowController.swift:233-399](file://jj-type/Tools/DevToolWindowController.swift#L233-L399)

章节来源
- [DevToolWindowController.swift:1-26](file://jj-type/Tools/DevToolWindowController.swift#L1-L26)
- [tools.md:28-36](file://openwiki/capability/tools.md#L28-L36)

## 核心组件
- 输入与结果文本视图：均使用 TextKit 2（NSTextView(usingTextLayoutManager:)），避免全量布局，仅对可见区域进行布局，显著降低大文档赋值与编辑时的卡顿。
- 树形结果视图：NSOutlineView + 惰性 JSONNode 子节点构建，折叠分支不分配包装节点，按需展开。
- 转换流程：解析与序列化运行在后台队列，UI 在主线程更新；结果优先以 prettyText 作为权威副本，复制/回写不依赖视图渲染状态。
- 内存策略：关闭窗口前清空文本、树根与 prettyText，随后释放控制器引用，确保大对象不驻留。

章节来源
- [DevToolWindowController.swift:109-125](file://jj-type/Tools/DevToolWindowController.swift#L109-L125)
- [DevToolWindowController.swift:222-229](file://jj-type/Tools/DevToolWindowController.swift#L222-L229)
- [DevToolWindowController.swift:527-587](file://jj-type/Tools/DevToolWindowController.swift#L527-L587)
- [tools.md:35-36](file://openwiki/capability/tools.md#L35-L36)

## 架构总览
下图展示开发工具窗口的关键交互与数据流：用户点击转换按钮后，解析/序列化在后台执行，主线程更新 UI；结果可进入树形或文本模式；树形模式下跳过文本渲染，仅在切换到文本模式时填充 resultTextView。

```mermaid
sequenceDiagram
participant U as "用户"
participant B as "转换按钮"
participant C as "DevToolWindowController"
participant T as "DevToolTransforms(后台)"
participant R as "结果处理"
participant V as "TextKit 2 文本视图"
participant O as "NSOutlineView(树形)"
U->>B : 点击“格式化/压缩/编码/解码”
B->>C : transformClicked(sender)
C->>T : 后台队列执行解析/序列化
T-->>C : 返回 Result(output/object/note)
C->>R : present(result, transform)
alt 有 object(JSON)
R->>O : 设置 treeRoot + reloadData()
R->>V : 标记 resultTextStale = true
R->>C : 切换至树形模式
else 纯文本结果
R->>V : 标记 resultTextStale = true
R->>C : 切换至文本模式
end
Note over V,O : 树形模式跳过文本渲染；文本模式首次显示时填充 resultTextView
```

图表来源
- [DevToolWindowController.swift:527-587](file://jj-type/Tools/DevToolWindowController.swift#L527-L587)
- [DevToolWindowController.swift:421-440](file://jj-type/Tools/DevToolWindowController.swift#L421-L440)

## 详细组件分析

### TextKit 2 文本视图配置与使用
- 初始化：通过 NSTextView(usingTextLayoutManager:) 创建，启用懒/估算布局，避免全量布局。
- 字体与富文本：使用等宽字体，关闭富文本以提升性能。
- 只读与选择：结果视图禁用编辑但允许选择，便于复制。
- 滚动容器：圆角滚动视图包裹文本视图，提升视觉一致性。

```mermaid
classDiagram
class DevToolWindowController {
- inputTextView : NSTextView
- resultTextView : NSTextView
- outlineView : NSOutlineView
- prettyText : String
- resultTextStale : Bool
+ buildLayout(in : )
+ applyViewMode()
+ present(result : , transform : )
}
class NSTextView {
+ string : String
+ isEditable : Bool
+ isRichText : Bool
+ font : NSFont
}
class NSOutlineView {
+ dataSource
+ delegate
+ reloadData()
}
DevToolWindowController --> NSTextView : "配置与绑定"
DevToolWindowController --> NSOutlineView : "树形结果"
```

图表来源
- [DevToolWindowController.swift:112-113](file://jj-type/Tools/DevToolWindowController.swift#L112-L113)
- [DevToolWindowController.swift:233-245](file://jj-type/Tools/DevToolWindowController.swift#L233-L245)
- [DevToolWindowController.swift:247-259](file://jj-type/Tools/DevToolWindowController.swift#L247-L259)

章节来源
- [DevToolWindowController.swift:233-245](file://jj-type/Tools/DevToolWindowController.swift#L233-L245)
- [DevToolWindowController.swift:247-259](file://jj-type/Tools/DevToolWindowController.swift#L247-L259)

### 懒加载布局与估算布局
- 懒加载布局：TextKit 2 仅对可见区域进行布局，赋值多 MB 字符串保持在毫秒级，避免全量布局导致的卡顿。
- 估算布局：对于不可见内容，采用估算尺寸减少计算开销；滚动和编辑过程中不会触发整篇重排。
- 增量更新：编辑事件由 TextKit 2 内部增量处理，避免全篇重新布局。

章节来源
- [DevToolWindowController.swift:12-20](file://jj-type/Tools/DevToolWindowController.swift#L12-L20)
- [DevToolWindowController.swift:109-113](file://jj-type/Tools/DevToolWindowController.swift#L109-L113)

### 树形结果与惰性子节点
- JSONNode.children 惰性构建：仅在展开分支时生成子节点包装，折叠分支不分配。
- 全部展开/折叠：显式操作会触发全量构建，属于用户明确请求。
- 右键菜单：支持复制值、复制子树 JSON、复制键。

```mermaid
flowchart TD
Start(["展开分支"]) --> CheckExpand{"是否可展开?"}
CheckExpand --> |否| End(["结束"])
CheckExpand --> |是| BuildChildren["构建当前分支子节点"]
BuildChildren --> CacheChildren["缓存子节点"]
CacheChildren --> UpdateOutline["刷新 NSOutlineView"]
UpdateOutline --> End
```

图表来源
- [DevToolWindowController.swift:44-58](file://jj-type/Tools/DevToolWindowController.swift#L44-L58)
- [DevToolWindowController.swift:442-453](file://jj-type/Tools/DevToolWindowController.swift#L442-L453)
- [DevToolWindowController.swift:681-708](file://jj-type/Tools/DevToolWindowController.swift#L681-L708)

章节来源
- [DevToolWindowController.swift:34-98](file://jj-type/Tools/DevToolWindowController.swift#L34-L98)
- [DevToolWindowController.swift:442-453](file://jj-type/Tools/DevToolWindowController.swift#L442-L453)
- [DevToolWindowController.swift:681-708](file://jj-type/Tools/DevToolWindowController.swift#L681-L708)

### 转换流程与后台执行
- 转换按钮点击后，解析与序列化在后台队列执行，避免阻塞主线程。
- 结果在主线程应用：设置按钮可用状态、更新状态标签、切换视图模式。
- prettyText 作为权威副本：复制与回写始终读取完整文本，不依赖视图渲染状态。

```mermaid
sequenceDiagram
participant U as "用户"
participant B as "转换按钮"
participant C as "DevToolWindowController"
participant Q as "后台队列"
participant M as "主线程"
U->>B : 点击
B->>C : transformClicked(sender)
C->>Q : 异步执行解析/序列化
Q-->>M : 回调主线程
M->>C : setTransformButtonsEnabled(true)
M->>C : present(result, transform)
C->>C : 设置 prettyText / treeRoot
C->>C : 切换视图模式并更新状态
```

图表来源
- [DevToolWindowController.swift:527-587](file://jj-type/Tools/DevToolWindowController.swift#L527-L587)

章节来源
- [DevToolWindowController.swift:527-587](file://jj-type/Tools/DevToolWindowController.swift#L527-L587)

### 大文档处理策略
- 多 MB 级 JSON：赋值保持毫秒级，避免全量布局；树形模式跳过文本渲染，仅在文本模式打开时填充视图。
- 滚动性能：TextKit 2 仅布局可见区域，滚动不触发全篇重排。
- 编辑响应性：编辑事件增量处理，不导致整篇重新布局。
- 统计与提示：使用 utf8.count 快速计算字节大小，避免 String.count 的图素遍历开销。

章节来源
- [DevToolWindowController.swift:12-20](file://jj-type/Tools/DevToolWindowController.swift#L12-L20)
- [DevToolWindowController.swift:608-619](file://jj-type/Tools/DevToolWindowController.swift#L608-L619)
- [tools.md:35-36](file://openwiki/capability/tools.md#L35-L36)

### 内存管理与生命周期
- 关闭窗口路径：clear texts + tree + prettyText，再隐藏窗口并通知所有者释放控制器。
- 红色关闭按钮：windowWillClose 中同样先释放重型状态，再异步通知 onClosed。
- 持有者释放：AppDelegate 在 onClosed 中置空控制器引用，确保大对象不再存活。

章节来源
- [DevToolWindowController.swift:204-229](file://jj-type/Tools/DevToolWindowController.swift#L204-L229)
- [DevToolWindowController.swift:217-220](file://jj-type/Tools/DevToolWindowController.swift#L217-L220)

## 依赖关系分析
- DevToolWindowController 依赖 NSTextView（TextKit 2）、NSOutlineView、主题与按钮组件。
- 转换逻辑解耦至 DevToolTransforms，保证可测试性与无 AppKit 依赖。
- 树形结果依赖 JSONNode 惰性构建与 NSOutlineView 的数据源/代理协议。

```mermaid
graph LR
DVC["DevToolWindowController"] --> TVI["NSTextView(TextKit 2)"]
DVC --> TVR["NSTextView(TextKit 2)"]
DVC --> OUT["NSOutlineView"]
DVC --> BTN["转换按钮组"]
DVC --> TRANS["DevToolTransforms(后台)"]
OUT --> NODE["JSONNode(惰性子节点)"]
```

图表来源
- [DevToolWindowController.swift:100-192](file://jj-type/Tools/DevToolWindowController.swift#L100-L192)
- [DevToolWindowController.swift:233-399](file://jj-type/Tools/DevToolWindowController.swift#L233-L399)
- [DevToolWindowController.swift:34-98](file://jj-type/Tools/DevToolWindowController.swift#L34-L98)

章节来源
- [DevToolWindowController.swift:100-192](file://jj-type/Tools/DevToolWindowController.swift#L100-L192)
- [DevToolWindowController.swift:233-399](file://jj-type/Tools/DevToolWindowController.swift#L233-L399)

## 性能考量
- 布局引擎差异：TextKit 1 在赋值时全量布局，TextKit 2 仅布局可见区域，显著降低大文档赋值与编辑时的卡顿。
- 内存占用：树形模式跳过文本渲染，prettyText 作为权威副本，避免视图滞后导致的重复渲染。
- 后台执行：解析与序列化在后台队列，主线程仅负责 UI 更新，保证窗口响应性。
- 统计优化：使用 utf8.count 计算字节数，避免 String.count 的图素遍历开销。

章节来源
- [DevToolWindowController.swift:12-20](file://jj-type/Tools/DevToolWindowController.swift#L12-L20)
- [DevToolWindowController.swift:527-587](file://jj-type/Tools/DevToolWindowController.swift#L527-L587)
- [DevToolWindowController.swift:608-619](file://jj-type/Tools/DevToolWindowController.swift#L608-L619)
- [tools.md:35-36](file://openwiki/capability/tools.md#L35-L36)

## 故障排查指南
- 窗口关闭后仍占用内存：确认 releaseHeavyState() 已清空文本、树根与 prettyText，且 onClosed 已释放控制器引用。
- 树形模式复制结果不完整：确保复制操作读取 prettyText 而非视图内容，避免视图未填充导致的截断。
- 大文档赋值卡顿：检查是否误用 TextKit 1 视图或未启用懒/估算布局；确认 NSTextView(usingTextLayoutManager:) 正确初始化。
- 编辑响应性差：确认转换逻辑在后台执行，主线程仅做 UI 更新；避免在主线程进行解析/序列化。

章节来源
- [DevToolWindowController.swift:222-229](file://jj-type/Tools/DevToolWindowController.swift#L222-L229)
- [DevToolWindowController.swift:624-644](file://jj-type/Tools/DevToolWindowController.swift#L624-L644)
- [DevToolWindowController.swift:527-587](file://jj-type/Tools/DevToolWindowController.swift#L527-L587)

## 结论
通过将文本视图迁移到 TextKit 2，JJType 开发工具窗口在处理多 MB 级 JSON 等大文档时实现了显著的布局与内存优化。懒加载布局、估算布局与增量更新有效避免了全量重排，后台执行保证编辑与滚动响应性，树形模式进一步跳过不必要的文本渲染。配合严格的内存管理策略，大对象在窗口关闭后立即释放，整体体验流畅稳定。

## 附录
- 配置要点：
  - 使用 NSTextView(usingTextLayoutManager:) 创建文本视图。
  - 设置等宽字体、关闭富文本、禁用编辑但允许选择。
  - 将文本视图放入圆角滚动视图中。
- 监控指标：
  - 使用 utf8.count 快速计算输出大小，避免 String.count 的图素遍历。
  - 状态标签显示转换完成信息与输出大小。
- 极端场景：
  - 全部展开会触发全量子节点构建，属于用户显式请求。
  - 树形模式切换至文本模式时，首次填充 resultTextView，避免不必要的渲染。

章节来源
- [DevToolWindowController.swift:233-245](file://jj-type/Tools/DevToolWindowController.swift#L233-L245)
- [DevToolWindowController.swift:608-619](file://jj-type/Tools/DevToolWindowController.swift#L608-L619)
- [DevToolWindowController.swift:421-440](file://jj-type/Tools/DevToolWindowController.swift#L421-L440)