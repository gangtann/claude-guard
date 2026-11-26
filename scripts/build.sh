#!/bin/bash
# 编译并打包 Claude Guard.app（同时支持 Apple 芯片和 Intel），输出到 dist/
#   scripts/build.sh                 版本号取最近的 git 标签（v1.2.3 → 1.2.3），没有标签用 0.0.0
#   VERSION=1.2.3 scripts/build.sh   指定版本号
#   ARCHS=arm64 scripts/build.sh     只编当前架构（本机调试更快）
# 只需要 Xcode 命令行工具（xcode-select --install），不需要完整的 Xcode。
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.0.0}"
ARCHS="${ARCHS:-arm64 x86_64}"
MIN_OS="13.0"
APP_NAME="Claude Guard"
BUILD=".build/release"
APP="dist/${APP_NAME}.app"

rm -rf "$BUILD" "dist"
mkdir -p "$BUILD" dist

compile() {  # compile <输出名> <模块名> <源文件...>
  local out="$1" module="$2"; shift 2
  local bins=()
  for arch in $ARCHS; do
    swiftc -O -swift-version 5 -target "${arch}-apple-macos${MIN_OS}" -module-name "$module" \
      "$@" -o "$BUILD/${out}-${arch}"
    bins+=("$BUILD/${out}-${arch}")
  done
  lipo -create "${bins[@]}" -output "$BUILD/$out"
}

echo "==> 编译（${ARCHS}）"
compile ClaudeGuard ClaudeGuard Sources/ClaudeGuard/*.swift
compile claude-guard-dns ClaudeGuardDNS Sources/claude-guard-dns/main.swift

echo "==> 生成图标"
swiftc -O -swift-version 5 scripts/make-icon.swift -o "$BUILD/make-icon"
ICONSET="$BUILD/AppIcon.iconset"
mkdir -p "$ICONSET"
"$BUILD/make-icon" "$BUILD/icon-1024.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$BUILD/icon-1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$BUILD/icon-1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$BUILD/AppIcon.icns"

echo "==> 打包 ${APP}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/ClaudeGuard" "$BUILD/claude-guard-dns" "$APP/Contents/MacOS/"
cp Resources/claude-guard-pf.sh Resources/firewall-admin.sh "$BUILD/AppIcon.icns" "$APP/Contents/Resources/"
chmod 755 "$APP/Contents/Resources/"*.sh
sed -e "s/__VERSION__/${VERSION}/g" -e "s/__MIN_OS__/${MIN_OS}/g" Resources/Info.plist > "$APP/Contents/Info.plist"

# 没有苹果开发者证书，用临时签名（ad-hoc）。第一次打开时 macOS 会提示无法验证开发者，见 README
codesign --force --sign - "$APP/Contents/MacOS/claude-guard-dns"
codesign --force --sign - --identifier io.github.gangtann.claudeguard "$APP"

echo "==> 压缩"
ditto -c -k --sequesterRsrc --keepParent "$APP" "dist/ClaudeGuard-${VERSION}.zip"
echo "完成：${APP}（版本 ${VERSION}）和 dist/ClaudeGuard-${VERSION}.zip"
