#!/bin/bash
# One-shot publish: clean git → build Release → upload the zip to a GitHub Release.
#
#   ./publish-release.sh            # 干净且已 push 才发；同版本已存在则覆盖附件
#   DRY_RUN=1 ./publish-release.sh  # 只跑检查，不构建、不上传
#
# 为什么要「干净 + 已 push」：Release 的 tag 指向远程 commit，未提交的改动或
# 未推送的提交会让别人下载到的二进制和仓库代码对不上——发布前必须先落到远程。
set -euo pipefail
cd "$(dirname "$0")"

# gh 在 TTY 下默认把输出交给 less，脚本会永远停在 (END) 等按键 —— 必须禁用分页。
export GH_PAGER=cat
export GH_NO_UPDATE_NOTIFIER=1

VERSION="$(grep -m1 'MARKETING_VERSION' jj-type.xcodeproj/project.pbxproj \
  | sed -E 's/.*MARKETING_VERSION = ([^;]+);.*/\1/' | tr -d '\r')"
if [ -z "$VERSION" ]; then
  echo "无法从 project.pbxproj 读取 MARKETING_VERSION" >&2
  exit 1
fi
TAG="v${VERSION}"
ZIP="apps/${VERSION}/JJType-${VERSION}.zip"

die() {
  echo "" >&2
  echo "!! $*" >&2
  exit 1
}

echo "==> 发布 JJType ${VERSION}（${TAG}）"

# 1) 工作区必须干净
if [ -n "$(git status --porcelain)" ]; then
  git status --short >&2
  die "工作区不干净：先 commit 或 stash 再发布（发布包必须对应一个确定的 commit）"
fi

# 2) 必须在 main，且与远端完全同步
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
[ "$BRANCH" = "main" ] || die "当前分支是 ${BRANCH}，请切回 main 再发布"
git fetch --quiet origin main
if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]; then
  die "main 与 origin/main 不一致（领先/落后：$(git rev-list --left-right --count origin/main...main)）— 先 push 或 pull"
fi

# 3) gh 必须可用且已登录
command -v gh >/dev/null 2>&1 || die "未安装 gh：brew install gh"
gh auth status >/dev/null 2>&1 || die "gh 未登录：gh auth login"

echo "    ✔ 干净 · main · $(git rev-parse --short HEAD)"

if [ "${DRY_RUN:-0}" = "1" ]; then
  echo "==> DRY_RUN：检查通过，跳过构建与上传"
  exit 0
fi

# 4) 构建（NO_OPEN 关掉产物窗口，避免打断流程）
NO_OPEN=1 ./build-release.sh
[ -f "$ZIP" ] || die "构建完成但找不到 $ZIP"

# 5) Release 说明取自 CHANGELOG 的当前版本段落
NOTES="$(mktemp -t jjtype-notes)"
trap 'rm -f "$NOTES"' EXIT
awk -v v="$VERSION" '
  index($0, "## [" v "]") == 1 { on = 1; next }
  on && /^## \[/ { exit }
  on { print }
' CHANGELOG.md > "$NOTES"
[ -s "$NOTES" ] || printf 'JJType %s\n' "$VERSION" > "$NOTES"

# 6) 上传：同 tag 的 Release 已存在时只覆盖附件，不重复建
if gh release view "$TAG" >/dev/null 2>&1; then
  echo "==> Release ${TAG} 已存在 → 覆盖附件"
  gh release upload "$TAG" "$ZIP" --clobber
else
  echo "==> 创建 Release ${TAG}"
  gh release create "$TAG" "$ZIP" \
    --title "JJType ${VERSION}" --notes-file "$NOTES"
fi

gh release view "$TAG" --json url --jq '"    ✔ " + .url' || true
