#!/usr/bin/env bash
# Builds an unsigned/ad-hoc signed Release app and packages it as a DMG for direct distribution.
# Output: dist/SandWork-<version>.dmg (ignored by git). Signing/notarization for public
# releases is expected to be layered on top by the release maintainer.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="SandWork"
DIST_DIR="$REPO_ROOT/dist"
DERIVED_DIR="${SANDWORK_DERIVED_DIR:-${TMPDIR:-/tmp}/SandWorkReleaseDerivedData}"

cd "$REPO_ROOT"

VERSION="$(awk -F'"' '/MARKETING_VERSION:/ { print $2; exit }' project.yml)"
if [[ -z "${VERSION}" ]]; then
  echo "error: 无法从 project.yml 读取 MARKETING_VERSION" >&2
  exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "error: 未找到 xcodegen，请先执行 brew install xcodegen" >&2
  exit 1
fi

echo "==> 生成 Xcode 工程"
xcodegen generate >/dev/null

echo "==> 构建 Release（临时签名）"
xcodebuild \
  -project "$REPO_ROOT/SandWork.xcodeproj" \
  -scheme "$APP_NAME" \
  -configuration Release \
  -derivedDataPath "$DERIVED_DIR" \
  build >/dev/null

APP_PATH="$DERIVED_DIR/Build/Products/Release/$APP_NAME.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "error: 未找到构建产物：$APP_PATH" >&2
  exit 1
fi

echo "==> 打包 DMG"
mkdir -p "$DIST_DIR"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/SandWorkDmg.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
cp -R "$APP_PATH" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

DMG_PATH="$DIST_DIR/$APP_NAME-$VERSION.dmg"
rm -f "$DMG_PATH"
diskutil image create from \
  --format UDZO \
  --volumeName "$APP_NAME $VERSION" \
  "$STAGING" \
  "$DMG_PATH" >/dev/null

echo "已生成：$DMG_PATH"
echo "提示：当前为临时签名，适合本机与测试分发；面向公众发布时请使用 Developer ID 签名并公证。"