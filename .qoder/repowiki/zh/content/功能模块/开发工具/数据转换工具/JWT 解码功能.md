# JWT 解码功能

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

## 简介
本文件为 JJType 开发工具中的 JWT 解码能力提供技术文档。该功能位于“开发工具（⌥J）”面板，支持将 JWT 的 header 与 payload 展开为可折叠 JSON 树，并提示 exp 是否已过期、显示 iat 签发时间等用户友好信息。JWT 解码流程包括：分段验证、Base64URL 解码、JSON 解析、对象合并与格式化输出。

## 项目结构
JWT 解码逻辑集中在纯 Swift 转换模块中，不依赖 UI 框架，便于独立测试和复用。UI 层仅负责渲染结果。

```mermaid
graph TB
subgraph "开发工具"
UI["窗口控制器<br/>渲染结果"]
Core["DevToolTransforms<br/>字符串转换核心"]
end
subgraph "系统框架"
Foundation["Foundation<br/>JSONSerialization / Data / Date"]
CryptoKit["CryptoKit<br/>哈希算法非 JWT 路径"]
end
UI --> Core
Core --> Foundation
Core -.-> CryptoKit
```

图表来源
- [DevToolTransforms.swift:13-14](file://jj-type/Tools/DevToolTransforms.swift#L13-L14)
- [DevToolTransforms.swift:16-75](file://jj-type/Tools/DevToolTransforms.swift#L16-L75)

章节来源
- [README.md:124-138](file://README.md#L124-L138)
- [DevToolTransforms.swift:1-15](file://jj-type/Tools/DevToolTransforms.swift#L1-L15)

## 核心组件
- DevToolTransforms：统一的转换入口，包含 JWT 解码、Base64、URI、哈希、时间戳、命名风格、URL 解析等。
- decodeJWT：JWT 解码主流程，负责分段校验、Base64URL 解码、JSON 解析、合并与格式化。
- base64URLDecode：实现 URL 安全 Base64 变体的解码，处理字符替换与填充补全。
- jwtNote：从 payload 提取 exp 与 iat，生成用户友好的状态提示。

章节来源
- [DevToolTransforms.swift:16-75](file://jj-type/Tools/DevToolTransforms.swift#L16-L75)
- [DevToolTransforms.swift:187-239](file://jj-type/Tools/DevToolTransforms.swift#L187-L239)

## 架构总览
JWT 解码在 DevToolTransforms.apply 中被路由到 decodeJWT，随后依次执行分段验证、Base64URL 解码、JSON 解析、对象合并与序列化输出，最后通过 jwtNote 生成状态提示。

```mermaid
sequenceDiagram
participant User as "用户输入"
participant UI as "窗口控制器"
participant Core as "DevToolTransforms.apply"
participant JWT as "decodeJWT"
participant B64 as "base64URLDecode"
participant JSON as "JSONSerialization"
participant Note as "jwtNote"
User->>UI : 粘贴 JWT 字符串
UI->>Core : apply(.jwt, input)
Core->>JWT : decodeJWT(input)
JWT->>JWT : 分割段并校验数量
JWT->>B64 : 解码 header
B64-->>JWT : Data?
JWT->>B64 : 解码 payload
B64-->>JWT : Data?
JWT->>JSON : 解析 header/payload 为字典
JSON-->>JWT : [String : Any]?
JWT->>JWT : 合并为 {header,payload}
JWT->>JSON : 序列化为 pretty + sortedKeys
JSON-->>JWT : Data -> String
JWT->>Note : 生成 exp/iat 提示
Note-->>JWT : note?
JWT-->>Core : Result(output, object, note)
Core-->>UI : Result
UI-->>User : 展示 JSON 树与状态提示
```

图表来源
- [DevToolTransforms.swift:55-75](file://jj-type/Tools/DevToolTransforms.swift#L55-L75)
- [DevToolTransforms.swift:189-208](file://jj-type/Tools/DevToolTransforms.swift#L189-L208)
- [DevToolTransforms.swift:210-219](file://jj-type/Tools/DevToolTransforms.swift#L210-L219)
- [DevToolTransforms.swift:221-239](file://jj-type/Tools/DevToolTransforms.swift#L221-L239)

## 详细组件分析

### JWT 解码主流程 decodeJWT
- 输入预处理：去除首尾空白与换行。
- 分段验证：按 "." 切分，至少需要两段（header.payload）。
- Base64URL 解码：对 header 与 payload 分别调用 base64URLDecode。
- JSON 解析：将解码后的 Data 解析为 [String: Any] 字典。
- 对象合并：构造 {"header": ..., "payload": ...}。
- 序列化输出：使用 prettyPrinted 与 sortedKeys 生成可读 JSON。
- 状态提示：调用 jwtNote 生成 exp/iat 相关提示。

```mermaid
flowchart TD
Start(["开始"]) --> Trim["去除首尾空白与换行"]
Trim --> Split["按 '.' 切分"]
Split --> CheckSeg{"段数 >= 2 ?"}
CheckSeg -- 否 --> ErrSeg["返回错误：不是有效的 JWT"]
CheckSeg -- 是 --> DecodeH["base64URLDecode(header)"]
DecodeH --> DecodeP["base64URLDecode(payload)"]
DecodeP --> ParseH{"header 可解析为字典?"}
ParseH -- 否 --> ErrParse["返回错误：Base64URL JSON 无效"]
ParseH -- 是 --> ParseP{"payload 可解析为字典?"}
ParseP -- 否 --> ErrParse
ParseP -- 是 --> Merge["合并为 {header,payload}"]
Merge --> Serialize["prettyPrinted + sortedKeys 序列化"]
Serialize --> GenNote["jwtNote(payload)"]
GenNote --> Return(["返回 Result(output, object, note)"])
```

图表来源
- [DevToolTransforms.swift:189-208](file://jj-type/Tools/DevToolTransforms.swift#L189-L208)

章节来源
- [DevToolTransforms.swift:189-208](file://jj-type/Tools/DevToolTransforms.swift#L189-L208)

### Base64URL 解码 base64URLDecode
- 字符替换：将 "-" 替换为 "+"，"_" 替换为 "/"，以适配 URL 安全 Base64 变体。
- 填充补全：计算长度模 4 的余数，若不为 0，则补齐 "=" 至长度为 4 的倍数。
- 标准解码：使用系统 Data(base64Encoded:) 完成最终解码。

```mermaid
flowchart TD
S(["输入 segment"]) --> Replace["替换 '-' → '+', '_' → '/'"]
Replace --> Mod["计算 length % 4"]
Mod --> Pad{"余数 > 0 ?"}
Pad -- 是 --> Append["追加 '=' 直到长度能被 4 整除"]
Pad -- 否 --> Skip["跳过"]
Append --> Decode["Data(base64Encoded:)"]
Skip --> Decode
Decode --> Out(["返回 Data?"])
```

图表来源
- [DevToolTransforms.swift:210-219](file://jj-type/Tools/DevToolTransforms.swift#L210-L219)

章节来源
- [DevToolTransforms.swift:210-219](file://jj-type/Tools/DevToolTransforms.swift#L210-L219)

### 状态提示 jwtNote
- 字段提取：从 payload 中提取 exp 与 iat。
- 数值兼容：numberValue 支持 NSNumber、Double、Int 多种类型。
- 时间格式化：localString 输出本地时区格式；比较当前时间与 exp 判断是否过期。
- 提示拼接：将过期状态与签发时间拼接为用户友好的一行提示。

```mermaid
flowchart TD
NStart(["进入 jwtNote"]) --> HasExp{"存在 exp ?"}
HasExp -- 是 --> ExpDate["exp → Date(timeIntervalSince1970)"]
ExpDate --> Compare{"date < now ?"}
Compare -- 是 --> MarkExpired["标记 '已过期'"]
Compare -- 否 --> MarkValid["标记 '有效'"]
MarkExpired --> AddExp["加入提示文本"]
MarkValid --> AddExp
HasExp -- 否 --> SkipExp["跳过"]
AddExp --> HasIat{"存在 iat ?"}
HasIat -- 是 --> IatDate["iat → Date(timeIntervalSince1970)"]
IatDate --> AddIat["加入签发时间提示"]
HasIat -- 否 --> SkipIat["跳过"]
AddIat --> Join["拼接提示"]
SkipIat --> Join
Join --> NEnd(["返回 note?"])
```

图表来源
- [DevToolTransforms.swift:221-239](file://jj-type/Tools/DevToolTransforms.swift#L221-L239)

章节来源
- [DevToolTransforms.swift:221-239](file://jj-type/Tools/DevToolTransforms.swift#L221-L239)

### 错误处理机制
- 分段不足：当 JWT 缺少必要段时返回明确错误。
- Base64URL 或 JSON 解析失败：返回错误提示，避免静默失败。
- 序列化失败：返回错误提示。
- 所有函数均为“全函数”，对非法输入返回错误字符串而非抛出异常，便于上层统一处理。

章节来源
- [DevToolTransforms.swift:189-208](file://jj-type/Tools/DevToolTransforms.swift#L189-L208)
- [DevToolTransforms.swift:1-11](file://jj-type/Tools/DevToolTransforms.swift#L1-L11)

### 安全性考虑
- 仅解码 header 与 payload，不验证 signature，因此不应用于身份认证或信任决策。
- 输入清洗：去除首尾空白与换行，降低误输入影响。
- 严格解析：Base64URL 解码后必须能解析为 JSON 字典，否则拒绝。
- 建议：在生产环境中应结合签名验证与密钥管理策略，确保令牌可信。

章节来源
- [DevToolTransforms.swift:189-208](file://jj-type/Tools/DevToolTransforms.swift#L189-L208)

## 依赖关系分析
- 外部依赖：Foundation（JSONSerialization、Data、Date、Formatter）、CryptoKit（哈希算法，非 JWT 路径）。
- 内部依赖：DevToolTransforms.apply 路由到 decodeJWT；decodeJWT 依赖 base64URLDecode、JSONSerialization、jwtNote。

```mermaid
classDiagram
class DevToolTransforms {
+apply(kind, input) Result
+decodeJWT(input) Result
-base64URLDecode(segment) Data?
-jwtNote(payload) String?
-numberValue(value) Double?
}
class Result {
+output : String?
+error : String?
+object : Any?
+note : String?
}
DevToolTransforms --> Result : "返回"
```

图表来源
- [DevToolTransforms.swift:16-75](file://jj-type/Tools/DevToolTransforms.swift#L16-L75)
- [DevToolTransforms.swift:44-51](file://jj-type/Tools/DevToolTransforms.swift#L44-L51)

章节来源
- [DevToolTransforms.swift:13-14](file://jj-type/Tools/DevToolTransforms.swift#L13-L14)
- [DevToolTransforms.swift:16-75](file://jj-type/Tools/DevToolTransforms.swift#L16-L75)

## 性能考量
- 输入规模：JWT 通常较小，解码与 JSON 序列化开销低。
- 内存占用：Result.object 持有合并后的字典，适合树形视图渲染；关闭窗口即释放。
- 优化点：若需批量处理大量 JWT，可考虑缓存公共格式化器实例（如 DateFormatter），减少重复创建。

[本节为通用指导，不直接分析具体文件]

## 故障排查指南
- 常见错误
  - “不是有效的 JWT（应为 header.payload.signature）”：检查输入是否包含至少两段，且以 "." 分隔。
  - “JWT 的 header / payload 不是有效的 Base64URL JSON”：确认 header 与 payload 是否为合法的 URL 安全 Base64 编码的 JSON。
  - “JWT 序列化失败”：检查合并后的对象是否可被 JSONSerialization 序列化。
- 调试建议
  - 单独复制 header 与 payload 进行 base64URL 解码测试。
  - 使用在线 Base64URL 解码器比对结果。
  - 检查 exp 与 iat 是否为数字类型，避免解析失败。

章节来源
- [DevToolTransforms.swift:189-208](file://jj-type/Tools/DevToolTransforms.swift#L189-L208)

## 结论
JJType 的 JWT 解码功能提供了清晰的分段验证、Base64URL 解码、JSON 解析与对象合并流程，并通过 jwtNote 生成用户友好的状态提示。该实现保持无 UI 依赖，便于测试与复用。生产环境使用时应补充签名验证与密钥管理，以确保安全性。

[本节为总结性内容，不直接分析具体文件]