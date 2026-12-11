---
kind: external_dependency
name: Xcode / xcodebuild —— macOS 原生应用构建工具
slug: xcode-xcodebuild
category: external_dependency
category_hints:
    - framework_behavior
scope:
    - '**'
---

### 身份与用途
项目以 Xcode project (`jj-type.xcodeproj`) 形式组织，Release 产物通过 `xcodebuild` 从命令行构建，输出 universal `.app`（同时包含 `x86_64` 与 `arm64`）。

### 集成点
- `build-release.sh`：第 23–38 行调用 `xcodebuild -project jj-type.xcodeproj -scheme jj-type -configuration Release -destination 'generic/platform=macOS' -derivedDataPath ./build ARCHS="x86_64 arm64" ONLY_ACTIVE_ARCH=NO`。
- 版本来源：从 `jj-type.xcodeproj/project.pbxproj` 中解析 `MARKETING_VERSION`，而非硬编码。

### 稳定用法要点
- 双架构：`ARCHS="x86_64 arm64"` + `ONLY_ACTIVE_ARCH=NO` 生成 universal binary；开发构建保持 host-arch 更快（pbxproj 未被修改）。
- 日志模式：默认用 awk 过滤出编译/链接/签名进度行，`VERBOSE=1` 时输出完整原始日志。
- 产物路径固定：`./build/Build/Products/Release/jj-type.app`，随后被复制到 `apps/<VERSION>/JJType.app`。
- 构建失败会直接 `exit`，不会继续复制产物。