# Web资源管理

<cite>
**本文引用的文件**   
- [ShareWebAssets.swift](file://jj-type/Share/ShareWebAssets.swift)
- [LANShareServer.swift](file://jj-type/Share/LANShareServer.swift)
- [ShareService.swift](file://jj-type/Share/ShareService.swift)
- [ShareModels.swift](file://jj-type/Share/ShareModels.swift)
- [QRService.swift](file://jj-type/Tools/QRService.swift)
- [QRWindowController.swift](file://jj-type/Tools/QRWindowController.swift)
</cite>

## 目录

1. [简介](#简介)
2. [项目结构](#项目结构)
3. [核心组件](#核心组件)
4. [架构总览](#架构总览)
5. [详细组件分析](#详细组件分析)
6. [依赖关系分析](#依赖关系分析)
7. [性能与缓存](#性能与缓存)
8. [故障排查](#故障排查)
9. [结论](#结论)
10. [附录：扩展指南](#附录扩展指南)

## 简介

本技术文档聚焦 JJType 的局域网共享 Web 资源管理，说明前端资源如何以内联方式嵌入、后端如何通过轻量 HTTP 服务暴露 RESTful 接口、二维码生成能力如何被复用，以及访问控制、错误处理和国际化文本的组织方式。目标是帮助开发者快速理解“页面 + API + 二维码”的整体链路，并安全地扩展新的端点或前端功能。

## 项目结构

共享相关的前端资源并非独立静态文件，而是作为 Swift 字符串常量内嵌在 `ShareWebAssets` 中；HTTP 路由由 `LANShareServer` 提供；业务编排由 `ShareService` 负责；数据模型和错误类型集中在 `ShareModels`；二维码生成位于 `QRService`，并由 `QRWindowController` 驱动界面。

```mermaid
graph TB
A["ShareWebAssets<br/>内联 HTML/CSS/JS"] --> B["LANShareServer<br/>HTTP 路由与响应"]
C["ShareService<br/>快照与服务生命周期"] --> B
D["ShareModels<br/>数据模型与错误"] --> C
D --> B
E["QRService<br/>二维码生成与识别"] --> F["QRWindowController<br/>二维码窗口"]
G["浏览器客户端"] --> B
B --> H["本地文件系统<br/>共享副本 / 链接源"]
```

**图表来源** 
- [ShareWebAssets.swift:18-540](file://jj-type/Share/ShareWebAssets.swift#L18-L540)
- [LANShareServer.swift:18-234](file://jj-type/Share/LANShareServer.swift#L18-L234)
- [ShareService.swift:16-273](file://jj-type/Share/ShareService.swift#L16-L273)
- [ShareModels.swift:14-149](file://jj-type/Share/ShareModels.swift#L14-L149)
- [QRService.swift:29-54](file://jj-type/Tools/QRService.swift#L29-L54)
- [QRWindowController.swift:266-292](file://jj-type/Tools/QRWindowController.swift#L266-L292)

**章节来源**
- [ShareWebAssets.swift:1-540](file://jj-type/Share/ShareWebAssets.swift#L1-L540)
- [LANShareServer.swift:1-234](file://jj-type/Share/LANShareServer.swift#L1-L234)
- [ShareService.swift:1-273](file://jj-type/Share/ShareService.swift#L1-L273)
- [ShareModels.swift:1-149](file://jj-type/Share/ShareModels.swift#L1-L149)
- [QRService.swift:1-56](file://jj-type/Tools/QRService.swift#L1-L56)
- [QRWindowController.swift:266-292](file://jj-type/Tools/QRWindowController.swift#L266-L292)

## 核心组件

- **前端资源容器**：将完整的 HTML、CSS 与 JavaScript 以单字符串形式嵌入，避免外部资源依赖，便于打包和离线使用。
- **HTTP 服务器**：基于 Network.framework 实现最小化 HTTP/1.1 服务，提供页面、列表、文件下载与删除等端点。
- **共享服务**：维护共享项、访问码、端口、快照，并在状态变化时更新服务器可见数据。
- **数据模型**：定义共享项、快照、错误、访问码生成与格式化逻辑。
- **二维码服务**：使用 CoreImage 生成二维码，并使用 Vision 进行识别。

**章节来源**
- [ShareWebAssets.swift:18-540](file://jj-type/Share/ShareWebAssets.swift#L18-L540)
- [LANShareServer.swift:18-234](file://jj-type/Share/LANShareServer.swift#L18-L234)
- [ShareService.swift:16-273](file://jj-type/Share/ShareService.swift#L16-L273)
- [ShareModels.swift:14-149](file://jj-type/Share/ShareModels.swift#L14-L149)
- [QRService.swift:29-54](file://jj-type/Tools/QRService.swift#L29-L54)

## 架构总览

下图展示从浏览器到本地文件的完整请求路径，包括访问码校验、快照解析、Range 分块传输与错误返回。

```mermaid
sequenceDiagram
participant Browser as "浏览器"
participant Server as "LANShareServer"
participant Service as "ShareService"
participant Store as "ShareStore"
participant FS as "本地文件系统"
Browser->>Server : "GET /?c=CODE"
Server->>Server : "校验访问码"
Server-->>Browser : "HTML 页面"
Browser->>Server : "GET /api/items?c=CODE"
Server->>Service : "读取当前快照"
Service->>Store : "读取共享项"
Store-->>Service : "共享项集合"
Service-->>Server : "ShareSnapshot"
Server-->>Browser : "JSON 列表"
Browser->>Server : "GET /api/file?id&path&dl=1?c=CODE"
Server->>FS : "打开文件句柄"
FS-->>Server : "字节流"
Server-->>Browser : "200 或 206 分块响应"
Browser->>Server : "DELETE /api/delete?id&path?c=CODE"
Server->>Service : "移动到回收站"
Service-->>Server : "成功或失败"
Server-->>Browser : "200 或错误 JSON"
```

**图表来源**
- [LANShareServer.swift:183-413](file://jj-type/Share/LANShareServer.swift#L183-L413)
- [ShareService.swift:227-268](file://jj-type/Share/ShareService.swift#L227-L268)

## 详细组件分析

### 前端资源组织与加载策略

前端资源以单一字符串常量嵌入，包含以下部分：

- **HTML 模板**：包含根节点、灯箱、播放器、确认弹窗、页脚与 Toast 容器。
- **CSS 样式**：通过 CSS 变量定义主题色、圆角、网格布局、移动端适配与动画。
- **JavaScript 脚本**：处理访问码、API 调用、列表渲染、图片灯箱、音视频播放、下载与删除确认。

资源加载机制要点：

- 页面通过服务端直接返回内联 HTML，不依赖外部 JS/CSS 文件。
- 所有动态文本通过 `textContent` 设置，仅静态图标使用内联 SVG 字符串。
- GET 请求附加时间戳参数并设置 `cache: 'no-store'`，避免 Safari 缓存导致刷新无效。
- 文件 URL 支持下载模式与版本参数，用于触发浏览器下载行为。

```mermaid
flowchart TD
Start(["页面加载"]) --> LoadHTML["服务端返回内联 HTML"]
LoadHTML --> InitJS["初始化状态与事件"]
InitJS --> ReadCode["读取访问码"]
ReadCode --> CallItems["调用 /api/items"]
CallItems --> RenderHome["渲染首页卡片"]
RenderHome --> UserAction{"用户操作"}
UserAction --> |浏览文件夹| ListAPI["调用 /api/list"]
UserAction --> |查看图片| Lightbox["打开灯箱"]
UserAction --> |播放媒体| Player["打开播放器"]
UserAction --> |下载文件| Download["构造下载 URL"]
UserAction --> |删除文件| Confirm["显示确认弹窗"]
Confirm --> DeleteAPI["调用 /api/delete"]
DeleteAPI --> Refresh["刷新列表"]
```

**图表来源**
- [ShareWebAssets.swift:540-800](file://jj-type/Share/ShareWebAssets.swift#L540-L800)

**章节来源**
- [ShareWebAssets.swift:18-540](file://jj-type/Share/ShareWebAssets.swift#L18-L540)
- [ShareWebAssets.swift:540-800](file://jj-type/Share/ShareWebAssets.swift#L540-L800)

### HTTP 路由与 RESTful 接口设计

服务端提供以下端点：

| 方法 | 路径 | 查询参数 | 用途 | 主要状态码 |
|---|---|---|---|---|
| GET | `/` | 无 | 返回内联 HTML 页面 | 200 |
| GET | `/api/items` | `c` | 获取共享根列表 | 200、401、429 |
| GET | `/api/list` | `id`、`path`、`c` | 列出文件夹内容 | 200、400、404、423 |
| GET | `/api/file` | `id`、`path`、`dl`、`v`、`c` | 下载或流式播放 | 200、206、400、404、423 |
| DELETE | `/api/delete` | `id`、`path`、`c` | 删除 COPY 模式文件 | 200、400、403、404、500 |

访问码校验规则：

- 每个请求必须携带 `c` 参数。
- 除会话访问码外，还提供管理员访问码，忽略大小写匹配。
- 连续失败超过阈值会按远程地址限流，返回 429。

错误响应统一为 JSON，包含 `error` 字段。

```mermaid
flowchart TD
Req["收到请求"] --> Route["路径分发"]
Route --> |"/"| HTML["返回内联 HTML"]
Route --> |"/api/*"| Auth["校验访问码"]
Auth --> |失败| RateLimit["记录失败并限流"]
Auth --> |成功| Switch["按路径分支"]
Switch --> |"/api/items"| Items["返回共享根"]
Switch --> |"/api/list"| List["解析路径并列出目录"]
Switch --> |"/api/file"| File["校验文件并发送 Range"]
Switch --> |"/api/delete"| Delete["移动到回收站"]
Items --> Resp["JSON 响应"]
List --> Resp
File --> Resp
Delete --> Resp
```

**图表来源**
- [LANShareServer.swift:183-413](file://jj-type/Share/LANShareServer.swift#L183-L413)

**章节来源**
- [LANShareServer.swift:18-234](file://jj-type/Share/LANShareServer.swift#L18-L234)
- [LANShareServer.swift:249-413](file://jj-type/Share/LANShareServer.swift#L249-L413)
- [LANShareServer.swift:586-624](file://jj-type/Share/LANShareServer.swift#L586-L624)

### 二维码生成服务

二维码生成使用 CoreImage 的 QR 过滤器，默认每模块 10 像素，保证钉住预览时清晰。识别使用 Vision 的条形码检测，仅启用 QR 符号。

关键行为：

- 生成函数接收文本与模块像素数，返回 CGImage。
- 识别函数接收 CGImage，返回解码后的字符串数组。
- 窗口控制器在输入变化时取消上一次生成任务，避免旧结果覆盖新结果。
- PNG 编码在后台任务完成后再回到主线程更新界面。

```mermaid
classDiagram
class QRService {
+generateQR(text, modulePixels) CGImage
+recognizeQR(image) [String]
}
class QRWindowController {
-pendingGenerate
-generateGeneration
-regenerateNow()
}
QRWindowController --> QRService : "调用生成与编码"
```

**图表来源**
- [QRService.swift:29-54](file://jj-type/Tools/QRService.swift#L29-L54)
- [QRWindowController.swift:266-292](file://jj-type/Tools/QRWindowController.swift#L266-L292)

**章节来源**
- [QRService.swift:1-56](file://jj-type/Tools/QRService.swift#L1-L56)
- [QRWindowController.swift:266-292](file://jj-type/Tools/QRWindowController.swift#L266-L292)

### 国际化与本地化

前端文案主要通过 `textContent` 注入，例如标题、提示、按钮标签与错误信息。后端错误描述也使用本地化字符串，例如“访问码不正确”“共享已不存在”。日期与文件大小在后端使用中文区域格式化。

建议扩展方式：

- 前端新增文案时，优先使用 `textContent` 而非 `innerHTML`。
- 后端新增错误时，使用 `LocalizedError` 并提供可读描述。
- 如需多语言切换，可在前端增加语言键表，并在 API 响应中附带语言配置。

**章节来源**
- [ShareWebAssets.swift:720-763](file://jj-type/Share/ShareWebAssets.swift#L720-L763)
- [ShareModels.swift:83-138](file://jj-type/Share/ShareModels.swift#L83-L138)
- [LANShareServer.swift:599-604](file://jj-type/Share/LANShareServer.swift#L599-L604)

### 数据模型与快照一致性

`ShareItem` 表示一个可共享的文件或文件夹，支持复制模式与链接模式。`ShareSnapshot` 是只读快照，包含条目、访问码与回收站根。`ShareService` 在主线程上解析可用性，并将不可用原因一并下发给服务器，使网页能显示“锁定”或“缺失”，而无需服务器直接访问保险箱或设置。

```mermaid
classDiagram
class ShareItem {
+id UUID
+name String
+mode Mode
+isFolder Bool
+sourcePath String?
+storagePath String?
+vaultID UUID?
+vaultRelativePath String?
+addedAt Date
+sizeBytes Int64?
}
class ShareSnapshot {
+entries [Entry]
+accessCode String
+trashRoot String
}
class ShareSnapshot_Entry {
+id UUID
+name String
+mode Mode
+isFolder Bool
+rootPath String?
+unavailableReason String?
+deletable Bool
+sizeBytes Int64?
+isShareFolder Bool
+missing Bool
}
ShareSnapshot --> ShareSnapshot_Entry : "包含"
ShareSnapshot_Entry --> ShareItem.Mode : "引用"
```

**图表来源**
- [ShareModels.swift:14-81](file://jj-type/Share/ShareModels.swift#L14-L81)

**章节来源**
- [ShareModels.swift:14-149](file://jj-type/Share/ShareModels.swift#L14-L149)
- [ShareService.swift:227-317](file://jj-type/Share/ShareService.swift#L227-L317)

## 依赖关系分析

- `ShareService` 持有 `ShareStore`，负责启动/停止 HTTP 服务，并在状态变化时推送快照。
- `LANShareServer` 接收快照，不直接访问保险箱或设置，从而保持安全边界。
- `ShareWebAssets` 仅提供页面字符串，不参与网络逻辑。
- `QRService` 与 `QRWindowController` 独立于共享服务，但可复用同一套错误与本地化风格。

```mermaid
graph LR
ShareService["ShareService"] --> LANShareServer["LANShareServer"]
ShareService --> ShareStore["ShareStore"]
ShareService --> ShareModels["ShareModels"]
LANShareServer --> ShareModels
ShareWebAssets["ShareWebAssets"] --> LANShareServer
QRWindowController["QRWindowController"] --> QRService["QRService"]
```

**图表来源**
- [ShareService.swift:16-273](file://jj-type/Share/ShareService.swift#L16-L273)
- [LANShareServer.swift:18-234](file://jj-type/Share/LANShareServer.swift#L18-L234)
- [ShareWebAssets.swift:18-540](file://jj-type/Share/ShareWebAssets.swift#L18-L540)
- [QRWindowController.swift:266-292](file://jj-type/Tools/QRWindowController.swift#L266-L292)
- [QRService.swift:29-54](file://jj-type/Tools/QRService.swift#L29-L54)

**章节来源**
- [ShareService.swift:16-273](file://jj-type/Share/ShareService.swift#L16-L273)
- [LANShareServer.swift:18-234](file://jj-type/Share/LANShareServer.swift#L18-L234)
- [ShareWebAssets.swift:18-540](file://jj-type/Share/ShareWebAssets.swift#L18-L540)
- [QRService.swift:29-54](file://jj-type/Tools/QRService.swift#L29-L54)
- [QRWindowController.swift:266-292](file://jj-type/Tools/QRWindowController.swift#L266-L292)

## 性能与缓存

- 页面与 JSON 响应均设置 `Cache-Control: no-store`，避免 Safari 重复使用缓存导致刷新无效。
- 文件下载支持 HTTP Range，返回 `206 Partial Content`，适合大视频流式播放。
- 列表与文件扫描在后台任务执行，避免阻塞主线程。
- 二维码生成在后台任务完成后再回到主线程更新 UI，防止输入卡顿。
- 访问码失败次数过多会按远程地址限流，降低暴力尝试风险。

[本节为通用指导，不直接分析具体文件]

## 故障排查

常见问题与定位思路：

- **401 未授权**：检查请求是否携带正确的 `c` 参数，或访问码是否被修改。
- **429 请求过多**：短时间内多次失败会被限流，等待一段时间重试。
- **404 未找到**：共享项已被移除或路径不存在。
- **423 锁定**：保险箱处于锁定状态，需解锁后重新加载。
- **400 请求错误**：路径非法、非文件或参数缺失。
- **500 内部错误**：删除移动失败，检查回收站权限与磁盘空间。

前端错误提示通过 `toast` 与弹窗显示，后端错误以 JSON `error` 字段返回。

**章节来源**
- [LANShareServer.swift:203-247](file://jj-type/Share/LANShareServer.swift#L203-L247)
- [LANShareServer.swift:270-413](file://jj-type/Share/LANShareServer.swift#L270-L413)
- [ShareWebAssets.swift:666-684](file://jj-type/Share/ShareWebAssets.swift#L666-L684)

## 结论

JJType 的 Web 资源共享采用“内联前端 + 轻量 HTTP + 只读快照”的设计，既保证了安全性，又简化了部署与维护。RESTful 接口清晰，错误处理统一，二维码生成与识别能力可独立复用。扩展时应遵循现有约定：新增端点需校验访问码、返回标准 JSON 错误、避免直接访问敏感状态，并通过快照传递可用性与原因。

[本节为总结性内容，不直接分析具体文件]

## 附录：扩展指南

### 添加新的 API 端点

步骤：

1. 在路由分发处新增路径分支。
2. 校验访问码与方法。
3. 解析查询参数并验证路径安全。
4. 返回 JSON 成功或错误响应。
5. 如涉及文件操作，使用 `resolve` 确保路径不出共享根。

参考路径：

- 路由分发与访问码校验：[LANShareServer.swift:183-234](file://jj-type/Share/LANShareServer.swift#L183-L234)
- 错误响应封装：[LANShareServer.swift:599-604](file://jj-type/Share/LANShareServer.swift#L599-L604)
- 路径安全解析：[LANShareServer.swift:417-437](file://jj-type/Share/LANShareServer.swift#L417-L437)

### 扩展前端功能

建议：

- 新增交互元素时使用 `h(tag, cls, text)` 创建节点，并通过 `textContent` 设置文案。
- 新增 API 调用时复用 `api(path, options)`，确保 GET 带时间戳并禁用缓存。
- 新增下载入口时复用 `fileURL(id, path, download, version)`。
- 新增弹窗或 Toast 时复用已有类名与动画样式。

参考路径：

- DOM 工具与状态：[ShareWebAssets.swift:610-693](file://jj-type/Share/ShareWebAssets.swift#L610-L693)
- 访问码与登录流程：[ShareWebAssets.swift:695-763](file://jj-type/Share/ShareWebAssets.swift#L695-L763)

### 自定义二维码样式

建议：

- 调整 `modulePixels` 控制清晰度。
- 在生成完成后对 `CGImage` 进行二次处理，例如添加边距或背景。
- 使用 `NSBitmapImageRep` 导出 PNG 供保存或分享。

参考路径：

- 生成与缩放：[QRService.swift:29-44](file://jj-type/Tools/QRService.swift#L29-L44)
- 窗口中的生成与编码：[QRWindowController.swift:266-292](file://jj-type/Tools/QRWindowController.swift#L266-L292)