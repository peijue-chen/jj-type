# Base64 与 URI 编解码

<cite>
**本文引用的文件**   
- [DevToolTransforms.swift](file://jj-type/Tools/DevToolTransforms.swift)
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

## 简介
本文档聚焦 JJType 开发工具中的 Base64 与 URI 编解码能力，覆盖以下要点：
- Base64 编码（base64Encode）与解码（base64Decode）的实现细节、容错策略与输入验证。
- URI 编码（uriEncode）遵循 JavaScript encodeURIComponent 语义的字符集与百分号编码规则。
- URI 解码（uriDecode）的处理逻辑与错误检测机制。
- 输入验证策略，尤其是 base64Decode 对空白字符的过滤和对非法字符的严格拒绝。
- 常见格式支持说明，包括 PEM、JWT chunks、email 等换行场景。
- 错误处理模式与最佳实践建议。

## 项目结构
Base64 与 URI 编解码逻辑集中在开发者工具的纯字符串转换模块中，UI 层仅负责按钮绑定与结果展示。

```mermaid
graph TB
UI["界面控制器<br/>DevToolWindowController"] --> API["转换入口<br/>DevToolTransforms.apply"]
API --> Core["核心实现<br/>applyLegacy"]
Core --> B64E["Base64 编码"]
Core --> B64D["Base64 解码"]
Core --> URIE["URI 编码"]
Core --> URID["URI 解码"]
```

**图表来源**
- [DevToolWindowController.swift:120-319](file://jj-type/Tools/DevToolWindowController.swift#L120-L319)
- [DevToolTransforms.swift:53-75](file://jj-type/Tools/DevToolTransforms.swift#L53-L75)
- [DevToolTransforms.swift:77-165](file://jj-type/Tools/DevToolTransforms.swift#L77-L165)

**章节来源**
- [DevToolTransforms.swift:1-15](file://jj-type/Tools/DevToolTransforms.swift#L1-L15)
- [DevToolWindowController.swift:120-319](file://jj-type/Tools/DevToolWindowController.swift#L120-L319)

## 核心组件
- DevToolTransforms：提供统一的 apply(kind, to:) 入口，内部通过 applyLegacy 分发 JSON、Base64、URI 等转换。
- DevToolWindowController：定义 Base64 与 URI 相关按钮，并将点击事件映射到 DevToolTransforms.Kind。

关键职责划分：
- UI 层不直接实现编解码逻辑，仅负责用户交互与状态展示。
- 转换逻辑保持无 AppKit 依赖，便于测试与复用。

**章节来源**
- [DevToolTransforms.swift:16-51](file://jj-type/Tools/DevToolTransforms.swift#L16-L51)
- [DevToolTransforms.swift:53-75](file://jj-type/Tools/DevToolTransforms.swift#L53-L75)
- [DevToolWindowController.swift:127-141](file://jj-type/Tools/DevToolWindowController.swift#L127-L141)
- [DevToolWindowController.swift:264-273](file://jj-type/Tools/DevToolWindowController.swift#L264-L273)

## 架构总览
Base64 与 URI 编解码在统一入口下被调用，返回 Result 对象包含 output、error、object、note 字段，便于 UI 层区分成功与失败并显示额外提示。

```mermaid
sequenceDiagram
participant User as "用户"
participant UI as "DevToolWindowController"
participant API as "DevToolTransforms.apply"
participant Core as "DevToolTransforms.applyLegacy"
participant OS as "Foundation Data/String"
User->>UI : 点击 Base64/URI 按钮
UI->>API : apply(.base64Encode/.base64Decode/.uriEncode/.uriDecode, input)
API->>Core : applyLegacy(kind, input)
alt Base64 编码
Core->>OS : UTF-8 数据 -> base64EncodedString()
OS-->>Core : 输出字符串
else Base64 解码
Core->>Core : 过滤空白字符
Core->>OS : Data(base64Encoded : )
OS-->>Core : Data?
Core->>OS : String(data, .utf8)
OS-->>Core : 文本?
else URI 编码
Core->>OS : addingPercentEncoding(withAllowedCharacters : )
OS-->>Core : 编码后字符串
else URI 解码
Core->>OS : removingPercentEncoding
OS-->>Core : 解码后字符串
end
Core-->>API : Result(output?, error?)
API-->>UI : Result
UI-->>User : 显示结果或错误信息
```

**图表来源**
- [DevToolTransforms.swift:53-75](file://jj-type/Tools/DevToolTransforms.swift#L53-L75)
- [DevToolTransforms.swift:133-161](file://jj-type/Tools/DevToolTransforms.swift#L133-L161)

## 详细组件分析

### Base64 编码（base64Encode）
- 输入：任意 UTF-8 字符串。
- 处理：将输入转为 UTF-8 字节序列，再调用系统 API 生成 Base64 字符串。
- 输出：标准 Base64 字符串（无换行）。
- 错误：若无法转换为 UTF-8 数据，返回“编码失败”。

适用场景：
- 将普通文本、JSON、图片二进制等编码为 Base64，便于嵌入 JSON、HTML、URL 参数或传输。

**章节来源**
- [DevToolTransforms.swift:133-137](file://jj-type/Tools/DevToolTransforms.swift#L133-L137)

### Base64 解码（base64Decode）
- 输入：Base64 文本，可能包含换行符（PEM、JWT chunks、email 等常见格式）。
- 处理：
  - 先过滤所有空白字符（isWhitespace），得到紧凑 Base64 文本。
  - 使用系统 API 尝试解码为 Data；再将 Data 以 UTF-8 解析为字符串。
- 输出：解码后的 UTF-8 文本。
- 错误：
  - 若输入不是有效 Base64 或解码结果无法表示为 UTF-8 文本，返回“不是有效的 Base64 文本”。
- 输入验证策略：
  - 仅容忍空白字符（空格、制表符、换行等），其他非法字符会触发严格错误，避免静默解码出垃圾数据。

常见格式支持：
- PEM：通常每行固定长度并以换行分隔，空白过滤后可正确解码。
- JWT chunks：分块 Base64 文本，空白过滤后拼接解码。
- email：MIME 内容常含换行与空白，过滤后解码。

```mermaid
flowchart TD
Start(["进入 base64Decode"]) --> Filter["过滤空白字符"]
Filter --> TryDecode{"Data(base64Encoded:) 成功?"}
TryDecode --> |否| ErrorB64["返回错误：不是有效的 Base64 文本"]
TryDecode --> |是| ToText{"UTF-8 转字符串成功?"}
ToText --> |否| ErrorB64
ToText --> |是| Output["返回解码文本"]
```

**图表来源**
- [DevToolTransforms.swift:138-147](file://jj-type/Tools/DevToolTransforms.swift#L138-L147)

**章节来源**
- [DevToolTransforms.swift:138-147](file://jj-type/Tools/DevToolTransforms.swift#L138-L147)

### URI 编码（uriEncode）
- 语义：遵循 JavaScript encodeURIComponent 的行为。
- 允许字符集（不编码）：字母数字以及安全标记 A-Za-z0-9 - _ . ! ~ * ' ( )。
- 处理：使用系统 API addingPercentEncoding(withAllowedCharacters:) 对不在允许集中的字符进行百分号编码。
- 输出：符合 encodeURIComponent 语义的编码字符串。
- 错误：若编码失败，返回“编码失败”。

允许的字符集与规则：
- 未保留字符（unreserved）：A–Z a–z 0–9 - _ . ~
- 额外安全标记：! * ' ( )
- 其余字符一律进行百分号编码，确保与 JS 行为一致。

**章节来源**
- [DevToolTransforms.swift:148-156](file://jj-type/Tools/DevToolTransforms.swift#L148-L156)

### URI 解码（uriDecode）
- 处理：使用系统 API removingPercentEncoding 进行解码。
- 错误检测：若输入不是有效的百分号编码文本，返回“不是有效的百分号编码文本”。
- 输出：解码后的原始字符串。

注意：
- 该实现不做额外的合法性校验，仅依赖系统 API 的返回值判断是否可解码。

**章节来源**
- [DevToolTransforms.swift:157-161](file://jj-type/Tools/DevToolTransforms.swift#L157-L161)

### 输入验证与错误处理模式
- 统一返回 Result 结构，包含 output、error、object、note，便于 UI 层区分成功与失败。
- 所有转换函数均为“全函数”设计：坏输入返回错误字符串，不抛出异常。
- Base64 解码严格拒绝非空白非法字符，防止静默解码产生不可信数据。
- URI 编码/解码基于系统 API，失败时返回明确错误消息。

**章节来源**
- [DevToolTransforms.swift:44-51](file://jj-type/Tools/DevToolTransforms.swift#L44-L51)
- [DevToolTransforms.swift:1-11](file://jj-type/Tools/DevToolTransforms.swift#L1-L11)

## 依赖关系分析
- UI 层（DevToolWindowController）通过按钮 tag 与 Transform 枚举关联，调用 DevToolTransforms.apply。
- 转换逻辑完全解耦于 UI，仅依赖 Foundation 与 CryptoKit（哈希与 JWT 部分）。
- Base64 与 URI 编解码不引入外部库，保证稳定性与可移植性。

```mermaid
classDiagram
class DevToolWindowController {
+present()
+transformClicked(_)
+statusText(for : output : result : suffix : )
}
class DevToolTransforms {
+apply(kind, to) Result
-applyLegacy(kind, to) Result
}
class Result {
+output : String?
+error : String?
+object : Any?
+note : String?
}
DevToolWindowController --> DevToolTransforms : "调用 apply"
DevToolTransforms --> Result : "返回"
```

**图表来源**
- [DevToolWindowController.swift:127-141](file://jj-type/Tools/DevToolWindowController.swift#L127-L141)
- [DevToolWindowController.swift:264-273](file://jj-type/Tools/DevToolWindowController.swift#L264-L273)
- [DevToolTransforms.swift:44-51](file://jj-type/Tools/DevToolTransforms.swift#L44-L51)
- [DevToolTransforms.swift:53-75](file://jj-type/Tools/DevToolTransforms.swift#L53-L75)

**章节来源**
- [DevToolWindowController.swift:120-319](file://jj-type/Tools/DevToolWindowController.swift#L120-L319)
- [DevToolTransforms.swift:1-15](file://jj-type/Tools/DevToolTransforms.swift#L1-L15)

## 性能考量
- Base64 编码/解码使用系统 API，时间复杂度近似 O(n)，空间开销主要为中间 Data 与字符串。
- Base64 解码前过滤空白字符为单次遍历，整体仍为线性复杂度。
- URI 编码/解码同样为线性复杂度，适合处理较长文本。
- 建议在批量处理大文件时考虑流式处理或分块处理，但当前实现面向交互式工具，已满足典型使用场景。

[本节为通用指导，不直接分析具体文件]

## 故障排查指南
- Base64 解码失败：
  - 检查输入是否包含非空白非法字符（如多余符号、不可见字符）。
  - 确认输入确实是 Base64 文本，且最终可表示为 UTF-8 文本。
- URI 解码失败：
  - 检查是否存在不合法的百分号序列（如 % 后不足两位十六进制）。
- URI 编码结果与预期不符：
  - 确认是否需要保留某些特殊字符不被编码；如需自定义允许字符集，应调整 allowed CharacterSet。
- 错误信息显示：
  - UI 层会读取 Result.error 并展示给用户，便于快速定位问题。

**章节来源**
- [DevToolTransforms.swift:138-161](file://jj-type/Tools/DevToolTransforms.swift#L138-L161)

## 结论
JJType 开发工具的 Base64 与 URI 编解码功能以清晰的分层与严格的输入验证为基础，提供了稳定、可预测的行为：
- Base64 解码对空白字符宽容，但对非法字符严格拒绝，兼顾常见格式与安全性。
- URI 编码遵循 encodeURIComponent 语义，确保与前端行为一致。
- 错误处理统一且友好，便于用户快速定位问题。
在实际使用中，建议遵循上述最佳实践，以获得更可靠的编解码体验。

[本节为总结，不直接分析具体文件]