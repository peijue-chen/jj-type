#!/bin/bash
# Fast local iteration build: Debug configuration, host architecture only,
# incremental compilation. NOT for distribution — use build-release.sh for that.
#
# Output: apps/debug/JJType.app (stable path, no version folder)
# Usage:  ./build-debug.sh            # filtered progress + warnings/errors
#         VERBOSE=1 ./build-debug.sh  # raw xcodebuild stream
set -euo pipefail
cd "$(dirname "$0")"

BUILD_DIR="./build-debug"
OUT_DIR="./apps/debug"
NATIVE_ARCH="$(uname -m)"
START=$SECONDS

echo "==> JJType · Debug · ${NATIVE_ARCH} 单架构 · 增量编译"

set +e
if [ "${VERBOSE:-0}" = "1" ]; then
  xcodebuild -project jj-type.xcodeproj -scheme jj-type -configuration Debug \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$BUILD_DIR" \
    ARCHS="$NATIVE_ARCH" ONLY_ACTIVE_ARCH=YES build 2>&1
  STATUS=$?
else
  xcodebuild -project jj-type.xcodeproj -scheme jj-type -configuration Debug \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$BUILD_DIR" \
    ARCHS="$NATIVE_ARCH" ONLY_ACTIVE_ARCH=YES build 2>&1 \
    | awk '
        /^(CompileSwift|SwiftCompile|SwiftDriver) / { work++; next }
        /^Ld / { print "   · 链接"; next }
        /^CodeSign / {
          n = split($2, p, "/"); print "   · 签名 " p[n]; next
        }
        /^(ProcessInfoPlistFile|CpResource|CompileAssetCatalog|Touch) / { next }
        /^\*\* BUILD/ { result = $0; next }
        /error:|warning:|^=== / { print }
        END {
          if (work == 0) print "   （增量构建：没有需要重新编译的文件）"
          else print "   · 编译 " work " 个任务"
          if (result != "") print result
        }'
  STATUS=${PIPESTATUS[0]}
fi
set -e

if [ "$STATUS" -ne 0 ]; then
  echo "" >&2
  echo "!! 编译失败（exit ${STATUS}）— 用 VERBOSE=1 ./build-debug.sh 看完整日志" >&2
  exit "$STATUS"
fi

SRC="$BUILD_DIR/Build/Products/Debug/jj-type.app"
if [ ! -d "$SRC" ]; then
  echo "Build succeeded but product not found: $SRC" >&2
  exit 1
fi

echo "==> 编译完成（$((SECONDS - START))s），复制产物…"
mkdir -p "$OUT_DIR"
rm -rf "$OUT_DIR/JJType.app"
cp -R "$SRC" "$OUT_DIR/JJType.app"

echo "Built: $OUT_DIR/JJType.app ($((SECONDS - START))s)"

if pgrep -f "$OUT_DIR/JJType.app/Contents/MacOS" >/dev/null 2>&1; then
  echo "⚠️  旧实例仍在运行，退出并重新打开才会加载新构建"
else
  open "$OUT_DIR/JJType.app"
fi
