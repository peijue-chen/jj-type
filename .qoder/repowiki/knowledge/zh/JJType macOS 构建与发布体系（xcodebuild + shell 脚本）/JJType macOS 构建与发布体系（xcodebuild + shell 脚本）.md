---
kind: build_system
name: JJType macOS 构建与发布体系（xcodebuild + shell 脚本）
category: build_system
scope:
    - '**'
source_files:
    - build-debug.sh
    - build-release.sh
    - publish-release.sh
    - openwiki/operations/build-release.md
    - .github/workflows/openwiki-update.yml
    - build-support/make-icon.swift
    - CHANGELOG.md
---

## 1. 使用的系统/工具

- **Xcode / xcodebuild**：唯一构建后端，通过 `jj-type.xcodeproj` 的 scheme `jj-type` 编译 AppKit 菜单栏应用（Swift 5，无 SwiftUI、无 Storyboard）。
- **Shell 脚本**：仓库根三个脚本承担全部构建/发布编排——`build-debug.sh`、`build-release.sh`、`publish-release.sh`。
- **GitHub CLI (`gh`)**：发布流程依赖 `gh release create/upload`，要求本地已 `gh auth login`。
- **ditto**：将 `.app` bundle 打包为 zip 供 GitHub Release 附件上传。
- **CI**：`.github/workflows/openwiki-update.yml` 仅用于 OpenWiki 文档更新（每日 08:00 UTC + workflow_dispatch），**不构建应用**；应用构建完全由本地脚本驱动。

## 2. 关键文件

| 文件 | 作用 |
|---|---|
| `build-debug.sh` | Debug 配置、单架构（`uname -m`）、增量编译，产物 `apps/debug/JJType.app` |
| `build-release.sh` | Release 配置、universal（`ARCHS="x86_64 arm64" ONLY_ACTIVE_ARCH=NO`），产物 `apps/<version>/JJType.app` + `JJType-<version>.zip` |
| `publish-release.sh` | 一键发布：干净工作区 + main 分支 + 远端同步 → 构建 → `gh release` |
| `openwiki/operations/build-release.md` | 官方构建/版本/发布操作手册（含签名、版本规则、图标管线） |
| `.github/workflows/openwiki-update.yml` | OpenWiki 文档 CI（非应用构建） |
| `jj-type.xcodeproj/project.pbxproj` | 版本来源：`MARKETING_VERSION`、`CURRENT_PROJECT_VERSION`、`CODE_SIGN_STYLE`、`CODE_SIGN_IDENTITY`、`DEVELOPMENT_TEAM` |
| `build-support/make-icon.swift` | 图标生成脚本（CoreGraphics → sips/iconutil → `jj-type/AppIcon.icns`） |
| `CHANGELOG.md` | 发布说明来源，被 `publish-release.sh` 按 `## [x.y.z]` 段落抽取 |

## 3. 架构与约定

### 3.1 双配置构建模型

- **Debug**：`build-debug.sh` 使用 `-configuration Debug`、`ONLY_ACTIVE_ARCH=YES`、`ARCHS=$(uname -m)`，输出到独立 derived data `./build-debug`，产物固定路径 `apps/debug/JJType.app`，便于快速迭代。
- **Release**：`build-release.sh` 使用 `-configuration Release`、`-destination 'generic/platform=macOS'`、`ARCHS="x86_64 arm64" ONLY_ACTIVE_ARCH=NO`，输出到 `./build`，产物放入 `apps/<version>/` 并按版本号清理旧目录。
- 两个脚本都通过 `awk` 过滤 `xcodebuild` 日志：只打印 `CompileSwift/SwiftCompile/SwiftDriver`、`Ld`、`CodeSign`、`error:/warning:` 行，成功时提示“增量构建：没有需要重新编译的文件”。`VERBOSE=1` 可回退到原始流式日志。

### 3.2 版本号单一来源

- 版本字符串**不硬编码在 Swift 中**，而是从 `project.pbxproj` 解析 `MARKETING_VERSION`（`grep -m1 ... MARKETING_VERSION`），同时 `Info.plist` 以 `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)` 引用。
- 版本格式为 `MAJOR.MINOR.PATCH`，`CURRENT_PROJECT_VERSION` 每次发布 +1。`CHANGELOG.md` 顶部新增 `## [x.y.z] — YYYY-MM-DD` 段落，`publish-release.sh` 用 `awk` 抽取该段落作为 Release notes。

### 3.3 产物与分发约定

- `.app` 目录约 13 MB，**`apps/` 已加入 `.gitignore`**，不提交 git；发布走 GitHub Release 附件。
- Release zip 使用 `ditto -c -k --sequesterRsrc --keepParent` 生成，文件名 `JJType-<version>.zip`。
- `publish-release.sh` 强制三条前置检查：(1) `git status --porcelain` 为空；(2) 当前分支为 `main` 且与 `origin/main` 一致；(3) `gh` 已安装且已登录。任一失败即 `die` 退出。
- 若 tag 对应的 Release 已存在，则 `gh release upload --clobber` 覆盖附件，否则 `gh release create` 新建。

### 3.4 签名与权限

- `CODE_SIGN_STYLE = Automatic`、`CODE_SIGN_IDENTITY = "Apple Development"`、`DEVELOPMENT_TEAM = 36RXHYW79N`（需本机持有对应证书）。
- 运行验证需要真实 GUI 会话并授予 Accessibility；截图还需独立的 Screen Recording 授权并在重启后生效。

### 3.5 图标管线

- 图标由 `build-support/make-icon.swift` 渲染 `icon_1024.png`（indigo→violet→azure 渐变圆角正方形 + “JJ”字标 + 暖黄光标），经 `sips` + `iconutil` 生成 `.iconset`/`.icns` 到 `jj-type/AppIcon.icns`，由 `CFBundleIconFile` 引用。
- 不使用 asset catalog 的单尺寸 `AppIcon.appiconset`（Xcode 26.1 actool 会报 “unassigned child”）；菜单栏图标使用 SF Symbol `translate` + `isTemplate = true`。

### 3.6 源码组织与 Xcode 集成

- `PBXFileSystemSynchronizedRootGroup` 启用：拖入 `jj-type/` 的源文件自动参与编译，**不要手工编辑 `project.pbxproj` 注册源**。
- 并发相关 flag：`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` + `SWIFT_APPROACH_CONCURRENCY = YES`。

## 4. 约定与约束（描述性）

- 构建命令统一通过 `xcodebuild -project jj-type.xcodeproj -scheme jj-type` 调用，`-derivedDataPath` 分别指向 `./build`（Release）或 `./build-debug`（Debug）。
- 发布前必须保证工作区干净、位于 `main` 分支且与 `origin/main` 同步；`publish-release.sh` 显式拒绝未推送的代码。
- 版本变更必须同时修改 `MARKETING_VERSION`、`CURRENT_PROJECT_VERSION` 并在 `CHANGELOG.md` 添加对应段落，三者缺一不可。
- 所有构建脚本使用 `set -euo pipefail`，失败时输出 `!! 编译失败（exit N）— 用 VERBOSE=1 ./build-release.sh 看完整日志` 并返回非零退出码。
- `apps/` 目录中的旧版本会被脚本自动删除（保留当前版本和 `debug` 目录）。
- 文档侧 CI（`.github/workflows/openwiki-update.yml`）使用 OpenRouter provider（`z-ai/glm-5.2`）并需要 `OPENROUTER_API_KEY`、`LANGSMITH_API_KEY` 两个 secret，生成的 wiki 页面不应手工编辑。
- 二进制签名策略（ad-hoc vs 团队证书）尚未确定，脚本注释明确禁止在未获用户同意时切回 ad-hoc `-`。
