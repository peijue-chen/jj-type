#!/bin/bash
# Release contract (AGENTS.md § Versioning & Changelog), checked mechanically:
#   1. MARKETING_VERSION is one three-part value, identical in Debug and Release
#   2. CURRENT_PROJECT_VERSION is one integer, identical in Debug and Release
#   3. CHANGELOG.md documents that exact version, as the NEWEST section
#   4. no .app bundles are committed (apps/ is gitignored; they blew up .git once)
#
# Usage: ./check-release.sh          (also runs in CI)
set -euo pipefail
cd "$(dirname "$0")"

PBX=jj-type.xcodeproj/project.pbxproj
FAIL=0

note() { printf '%s\n' "$1"; }
bad() { printf '!! %s\n' "$1"; FAIL=1; }

if [ ! -f "$PBX" ]; then
  bad "missing $PBX"
  exit 1
fi

versions=$(grep -E '^[[:space:]]*MARKETING_VERSION = ' "$PBX" \
  | sed -E 's/.*= ([^;]+);.*/\1/' | tr -d ' "' | sort -u)
builds=$(grep -E '^[[:space:]]*CURRENT_PROJECT_VERSION = ' "$PBX" \
  | sed -E 's/.*= ([^;]+);.*/\1/' | tr -d ' "' | sort -u)
v_count=$(printf '%s\n' "$versions" | sed '/^$/d' | wc -l | tr -d ' ')
b_count=$(printf '%s\n' "$builds" | sed '/^$/d' | wc -l | tr -d ' ')
config_count=$(grep -cE '^[[:space:]]*(MARKETING_VERSION|CURRENT_PROJECT_VERSION) = ' "$PBX" || true)
# Both app build configurations must carry the pair, or Debug and Release disagree.
# The test target intentionally carries no version keys; require exactly the four
# app-target settings (Debug+Release × 2 keys).
if [ "$config_count" -ne 4 ]; then
  bad "expected 4 version settings (app Debug+Release × 2 keys), found $config_count"
fi

[ "$v_count" = "1" ] || bad "MARKETING_VERSION has $v_count distinct values: $(echo $versions)"
[ "$b_count" = "1" ] || bad "CURRENT_PROJECT_VERSION has $b_count distinct values: $(echo $builds)"

VERSION=$(printf '%s' "$versions" | head -1)
BUILD=$(printf '%s' "$builds" | head -1)

if [ -n "$VERSION" ]; then
  case "$VERSION" in
    [0-9]*.[0-9]*.[0-9]*) note "version   $VERSION (build $BUILD)" ;;
    *) bad "MARKETING_VERSION '$VERSION' is not MAJOR.MINOR.PATCH" ;;
  esac
fi
case "$BUILD" in
  ''|*[!0-9]*) bad "CURRENT_PROJECT_VERSION '$BUILD' is not an integer" ;;
  *) : ;;
esac

CHANGELOG=CHANGELOG.md
if [ ! -f "$CHANGELOG" ]; then
  bad "missing CHANGELOG.md"
else
  top=$(grep -m1 -E '^## \[' "$CHANGELOG" | sed -E 's/^## \[([^]]+)\].*/\1/' || true)
  if [ -z "$top" ]; then
    bad "CHANGELOG.md has no '## [x.y.z] — YYYY-MM-DD' section"
  elif [ "$top" != "$VERSION" ]; then
    bad "newest CHANGELOG section is [$top] but the build version is $VERSION"
  else
    note "changelog $top documented as the newest release"
  fi
  # A release entry with no date is unusable for "what shipped when".
  if grep -q -E "^## \[$VERSION\] *$" "$CHANGELOG"; then
    bad "CHANGELOG section for $VERSION has no date"
  fi
fi

if command -v git >/dev/null 2>&1 && [ -d .git ]; then
  tracked_apps=$(git ls-files 'apps/*' | head -1)
  if [ -n "$tracked_apps" ]; then
    bad "binary app bundles are tracked in git (e.g. $tracked_apps) — apps/ must stay ignored"
  fi
fi

if [ "$FAIL" -ne 0 ]; then
  echo ""
  echo "!! release check FAILED"
  exit 1
fi
echo "==> release check OK"
