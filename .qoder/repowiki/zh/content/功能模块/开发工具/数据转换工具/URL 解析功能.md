# URL 解析功能

<cite>
**本文引用的文件**
- [DevToolTransforms.swift](file://jj-type/Tools/DevToolTransforms.swift)
- [README.md](file://README.md)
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
10. [附录：输入示例与输出对照](#附录输入示例与输出对照)

## 简介
本章节面向 JJType 开发工具中的“URL 解析”能力，聚焦 parseURL 函数的解析逻辑、输入验证规则、查询参数处理与格式化输出。该功能位于开发者工具（快捷键 ⌥J）中，用于将用户输入的 URL 标准化并逐行展示 scheme、host、port、user、path、query、fragment 等组件信息。

## 项目结构
URL 解析逻辑集中在开发者工具的转换模块中，通过统一的入口分发到具体转换器。URL 解析作为其中一种 Kind，由统一入口调用 parseURL 完成解析。

```mermaid
graph TB
A["开发者工具入口<br/>apply(kind, to:)"] --> B["URL 解析分支<br/>.url -> parseURL(input)"]
B --> C["输入预处理<br/>trim + 协议补全"]
C --> D["URLComponents 解析"]
D --> E["组件提取<br/>scheme / host / port / user / path"]
D --> F["查询项提取<br/>queryItems"]
D --> G["片段提取<br/>fragment"]
E --> H["结果组装<br/>Result(output, note)"]
F --> H
G --> H
```

图表来源
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

章节来源
- [DevToolTransforms.swift:1-15](file://jj-type/Tools/DevToolTransforms.swift#L1-L15)
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

## 核心组件
- DevToolTransforms：提供统一的转换入口 apply(kind, to:)，并将 .url 路由到 parseURL。
- Result：封装解析结果，包含 output、error、object、note 字段。
- URLComponents：Foundation 提供的 URL 解析器，负责按 RFC 规范拆分 URL 各组件。

章节来源
- [DevToolTransforms.swift:44-51](file://jj-type/Tools/DevToolTransforms.swift#L44-L51)
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

## 架构总览
下图展示了从开发者工具入口到 URL 解析的完整调用链，以及内部的数据流。

```mermaid
sequenceDiagram
participant UI as "开发者工具界面"
participant Entry as "DevToolTransforms.apply"
participant Parser as "parseURL"
participant Comp as "URLComponents"
participant Out as "Result"
UI->>Entry : 选择 "URL 解析" 并传入 input
Entry->>Parser : apply(.url, to : input)
Parser->>Parser : 去除首尾空白
alt 不含 " : //"
Parser->>Parser : 自动补全 "https : //"
end
Parser->>Comp : URLComponents(string : candidate)
alt 无法解析或 host 为空
Parser-->>Out : Result(error : "不是有效的网址")
else 成功
Parser->>Parser : 提取 scheme/host/port/user/path
Parser->>Parser : 提取 queryItems 并逐项解码
Parser->>Parser : 提取 fragment
Parser-->>Out : Result(output : 多行文本, note : "URL 解析")
end
Out-->>UI : 显示结果或错误提示
```

图表来源
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

## 详细组件分析

### parseURL 函数解析逻辑
- 输入预处理
  - 去除首尾空白字符。
  - 若输入不包含 "://"，则自动在开头补全 "https://"。
- 使用 URLComponents 进行解析
  - 尝试用 URLComponents(string:) 解析候选字符串。
  - 校验 host 是否存在且非空；否则返回错误。
- 组件提取与格式化
  - scheme：直接取自 components.scheme，可能为空。
  - host：取自 components.host。
  - port：仅在存在时输出。
  - user：仅在存在且非空时输出。
  - path：若为空则输出 "/"。
  - query：
    - 若 queryItems 为空，输出“（无）”。
    - 否则逐行列出每个键值对，value 为 nil 时输出空串。
  - fragment：仅在存在且非空时输出。
- 结果封装
  - 将各行拼接为 output，note 固定为 "URL 解析"。

```mermaid
flowchart TD
Start(["进入 parseURL"]) --> Trim["去除首尾空白"]
Trim --> CheckEmpty{"是否为空？"}
CheckEmpty --> |是| ErrEmpty["返回错误：请先输入一个网址"]
CheckEmpty --> |否| HasScheme{"是否包含 '://' ?"}
HasScheme --> |否| Prepend["前置补全 'https://'"]
HasScheme --> |是| Parse["URLComponents(string:)"]
Prepend --> Parse
Parse --> ValidHost{"host 存在且非空？"}
ValidHost --> |否| ErrInvalid["返回错误：不是有效的网址"]
ValidHost --> |是| Extract["提取 scheme / host / port / user / path"]
Extract --> Query["提取 queryItems 并逐项输出"]
Query --> Fragment["提取 fragment可选"]
Fragment --> Build["拼接多行文本并封装 Result"]
Build --> End(["返回结果"])
```

图表来源
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

章节来源
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

### 输入验证规则
- 空输入检查
  - 去除空白后仍为空，返回错误：“请先输入一个网址”。
- 协议前缀自动补全
  - 若输入不含 "://"，自动补全 "https://"。
- 主机名有效性检查
  - 解析成功后必须存在 host 且非空，否则返回错误：“不是有效的网址”。

章节来源
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

### 查询参数的解析与格式化
- 解析
  - 通过 components.queryItems 获取键值对数组。
- 格式化
  - 若无查询项，输出“query：（无）”。
  - 若有查询项，逐行列出“键 = 值”，值为 nil 时输出空串。
- 多值参数处理
  - 当前实现以 queryItems 列表形式呈现，同一 key 多次出现会生成多条记录，便于查看。

章节来源
- [DevToolTransforms.swift:397-405](file://jj-type/Tools/DevToolTransforms.swift#L397-L405)

### 错误处理机制
- 空输入：返回错误 “请先输入一个网址”。
- 无效 URL：URLComponents 解析失败或 host 为空时，返回错误 “不是有效的网址”。
- 结果封装：所有错误均通过 Result.error 返回，避免抛出异常。

章节来源
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

### 扩展 URL 组件显示的方法
- 当前已支持的组件：scheme、host、port、user、path、query、fragment。
- 可扩展点
  - 可新增 userinfo 的 password 字段显示。
  - 可为 query 增加聚合视图（如按 key 分组）。
  - 可为 path 增加 segment 分割展示。
  - 可在 Result 中携带 object 以便树形展示（参考 JSON/JWT 的实现方式）。

章节来源
- [DevToolTransforms.swift:391-410](file://jj-type/Tools/DevToolTransforms.swift#L391-L410)

## 依赖关系分析
- 外部依赖
  - Foundation：URLComponents 提供 URL 解析能力。
- 内部依赖
  - DevToolTransforms.apply 将 .url 路由到 parseURL。
  - Result 统一封装输出与错误。

```mermaid
classDiagram
class DevToolTransforms {
+apply(kind, to) Result
+parseURL(input) Result
}
class Result {
+output String?
+error String?
+object Any?
+note String?
}
class URLComponents {
+string : String?
+scheme : String?
+host : String?
+port : Int?
+user : String?
+path : String
+queryItems : [QueryItem]?
+fragment : String?
}
DevToolTransforms --> Result : "返回"
DevToolTransforms --> URLComponents : "使用"
```

图表来源
- [DevToolTransforms.swift:44-51](file://jj-type/Tools/DevToolTransforms.swift#L44-L51)
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

章节来源
- [DevToolTransforms.swift:44-51](file://jj-type/Tools/DevToolTransforms.swift#L44-L51)
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

## 性能考量
- 解析复杂度
  - URLComponents 解析为线性时间，整体开销较低。
- 内存占用
  - 仅构建少量字符串行，不持有大对象。
- 优化建议
  - 若需支持大量 URL 批量解析，可考虑并行化批次处理。
  - 对 queryItems 的聚合展示可按 key 分组以减少行数。

[本节为通用指导，不直接分析具体文件]

## 故障排查指南
- 常见问题
  - 输入为空：请确保输入不为空，去除空白后仍需有内容。
  - 无效 URL：请检查是否缺少主机名或格式不符合 URL 规范。
  - 查询项未显示：确认 URL 中包含 "?" 及键值对。
- 定位方法
  - 观察 Result.error 的提示信息。
  - 检查 URLComponents 的 host 是否为空。

章节来源
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)

## 结论
parseURL 提供了简洁可靠的 URL 解析能力，具备协议前缀自动补全、严格的输入验证、清晰的组件提取与查询参数格式化。其设计遵循“总函数式”原则，错误通过 Result.error 返回，便于上层统一处理。未来可按需扩展更多组件展示与聚合视图。

[本节为总结性内容，不直接分析具体文件]

## 附录：输入示例与输出对照
以下为常见 URL 格式的解析结果说明（基于实现行为归纳）：
- 纯域名（不带协议）
  - 输入：example.com
  - 行为：自动补全 https://
  - 输出要点：scheme=https、host=example.com、path=/、query=（无）
- 带端口
  - 输入：https://example.com:8080/path
  - 输出要点：port=8080、path=/path
- 含用户信息
  - 输入：https://user@example.com/path
  - 输出要点：user=user
- 含查询参数
  - 输入：https://example.com/path?a=1&b=2
  - 输出要点：query 列出 a=1、b=2
- 含片段
  - 输入：https://example.com/path#section
  - 输出要点：fragment=section
- 无效 URL
  - 输入：not-a-url
  - 输出要点：错误“不是有效的网址”

章节来源
- [DevToolTransforms.swift:381-410](file://jj-type/Tools/DevToolTransforms.swift#L381-L410)
- [README.md:124-138](file://README.md#L124-L138)