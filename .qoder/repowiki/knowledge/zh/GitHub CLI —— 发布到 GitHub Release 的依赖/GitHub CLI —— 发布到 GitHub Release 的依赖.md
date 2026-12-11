---
kind: external_dependency
name: GitHub CLI —— 发布到 GitHub Release 的依赖
slug: github-cli
category: external_dependency
category_hints:
    - vendor_identity
    - auth_protocol
scope:
    - '**'
---

### 身份与用途
`gh`（GitHub CLI）是 JJType 发布流程的外部依赖，用于在构建成功后创建/覆盖 GitHub Release 并上传 `JJType-<version>.zip` 附件。

### 集成点
- `publish-release.sh`：第 43–45 行要求 `gh` 已安装且 `gh auth login` 通过，否则直接 `die`；第 68–75 行根据 tag 是否存在选择 `gh release upload --clobber` 或 `gh release create`，并用 `gh release view --json url --jq` 打印下载链接。
- `build-release.sh`：仅打印 `gh release create ...` 命令供手动执行，不实际调用。

### 稳定用法要点
- 认证方式：`gh auth login`（token 由 `gh` 管理，脚本不读取任何密钥文件）。
- 幂等策略：tag 不存在 → 创建 Release；已存在 → 只覆盖附件，不报错。
- 分支约束：发布前必须位于 `main` 且 `HEAD == origin/main`，保证 tag 指向的 commit 与远程一致。
- 校验顺序：先检查 git 干净、分支、`gh` 可用，再进入约 2 分钟的 xcodebuild 构建，避免浪费构建时间。
- 注意：仓库地址使用 `https://github.aigens/peijue-chen/jj-type`（企业内网镜像），非 github.com。