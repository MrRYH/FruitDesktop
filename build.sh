#!/bin/bash
# 果实桌面 · Xcode 工程构建 / 部署
#
#   open FruitDesktop.xcodeproj          在 Xcode 中打开、编辑、⌘R 运行、Archive
#   ./build.sh                           用 xcodebuild 编译 Release（默认）
#   ./build.sh --install                同时安装到 ~/Applications/FruitDesktop.app
#   ./build.sh --test                   构建后运行一次 GUI 自测（截图 + JSON 报告）
#   ./build.sh --archive                生成 .xcarchive（可在 Xcode Organizer 中分发）
#   ./build.sh --dmg                    额外打包 DMG
#   ./build.sh --swiftc                 不用 Xcode，直接用 swiftc 编译（仅需命令行工具）
#
# 运行：open build/FruitDesktop.app     退出：⌘Q（恢复系统菜单栏与 Dock）
# 窗口模式调试：build/FruitDesktop.app/Contents/MacOS/FruitDesktop --windowed

set -euo pipefail
cd "$(dirname "$0")"

OUT="build"
APP="$OUT/FruitDesktop.app"
BIN="$APP/Contents/MacOS/FruitDesktop"
PROJ="FruitDesktop.xcodeproj"
SCHEME="FruitDesktop"
DD="$OUT/DerivedData"
WANT_DMG=0 WANT_INSTALL=0 WANT_TEST=0 WANT_ARCHIVE=0 USE_SWIFTC=0 WANT_MSGPROBE=0

for arg in "$@"; do
  case "$arg" in
    --dmg) WANT_DMG=1 ;;
    --install) WANT_INSTALL=1 ;;
    --test) WANT_TEST=1 ;;
    --archive) WANT_ARCHIVE=1 ;;
    --messages) WANT_MSGPROBE=1 ;;
    --swiftc) USE_SWIFTC=1 ;;
    --current-arch|--xcode) ;;
    *) echo "× 未知参数：$arg"; exit 1 ;;
  esac
done

[ -f main.swift ] && [ -f Info.plist ] && [ -f web/index.html ] || { echo "× 缺少源码或资源文件"; exit 1; }
[ -d "$PROJ" ] || { echo "× 缺少 $PROJ"; exit 1; }

echo "› 工具链"
if [ "$USE_SWIFTC" = 0 ]; then
  command -v xcodebuild >/dev/null 2>&1 || { echo "× 未找到 xcodebuild，请安装 Xcode 或改用 --swiftc"; exit 1; }
  xcodebuild -version | head -2
else
  command -v xcrun >/dev/null 2>&1 || { echo "× 未找到 xcrun"; exit 1; }
  xcrun swiftc --version | head -1
fi
echo "  架构：$(uname -m) · 系统：$(sw_vers -productVersion)"

echo "› 清理旧产物"
rm -rf -- "$APP" "$OUT/FruitDesktop.dmg" "$OUT/fd_arm64" "$OUT/fd_x86_64"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web"

if [ "$USE_SWIFTC" = 1 ]; then
  echo "› 编译 Swift（swiftc 回退路径）"
  xcrun swiftc -O -o "$BIN" main.swift MessageHub.swift DesktopSync.swift MenuBarSync.swift \
    -framework Cocoa -framework WebKit -framework Carbon -framework ApplicationServices \
    -framework EventKit -framework ServiceManagement -lsqlite3
  cp Info.plist "$APP/Contents/Info.plist"
  cp web/index.html "$APP/Contents/Resources/web/index.html"
  [ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
  printf 'APPL????' > "$APP/Contents/PkgInfo"
else
  echo "› xcodebuild 编译（scheme: $SCHEME / Release / arm64 + x86_64）"
  xcodebuild -project "$PROJ" -scheme "$SCHEME" -configuration Release \
    -derivedDataPath "$DD" -quiet build
  PRODUCT="$DD/Build/Products/Release/FruitDesktop.app"
  [ -d "$PRODUCT" ] || { echo "× 未找到 Xcode 产物：$PRODUCT"; exit 1; }
  rm -rf -- "$APP"
  cp -R "$PRODUCT" "$APP"
  echo "  产物资源：$(ls "$APP/Contents/Resources" | tr '\n' ' ')"
fi

echo "› 签名"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP" >/dev/null 2>&1 && echo "  ad-hoc 签名校验通过" || echo "! 签名校验有提示（ad-hoc 可忽略）"
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
echo "  二进制：$(file -b "$BIN")"

if [ "$WANT_ARCHIVE" = 1 ]; then
  echo "› 生成 Xcode Archive"
  xcodebuild -project "$PROJ" -scheme "$SCHEME" -configuration Release \
    -derivedDataPath "$DD" -archivePath "$OUT/FruitDesktop.xcarchive" -quiet archive
  echo "  $OUT/FruitDesktop.xcarchive"
fi

if [ "$WANT_DMG" = 1 ]; then
  echo "› 打包 DMG"
  hdiutil create -volname "果实桌面" -srcfolder "$APP" -ov -format UDZO "$OUT/FruitDesktop.dmg" >/dev/null
fi

if [ "$WANT_INSTALL" = 1 ]; then
  DEST="$HOME/Applications/FruitDesktop.app"
  mkdir -p "$HOME/Applications"
  if [ -e "$DEST" ]; then
    BAK="$PWD/$OUT/previous/FruitDesktop.app"
    mkdir -p "$PWD/$OUT/previous"
    rm -rf -- "$BAK"
    echo "› 备份已安装版本到 $BAK"
    mv "$DEST" "$BAK"
  fi
  echo "› 安装到 $DEST"
  cp -R "$APP" "$DEST"
  codesign --verify --deep --strict "$DEST" >/dev/null 2>&1 && echo "  已安装副本校验通过" || echo "! 已安装副本校验有提示"
  echo "  打开： open \"$DEST\""
fi

if [ "$WANT_TEST" = 1 ]; then
  SNAP="$PWD/$OUT/selftest.png"
  REPORT="$PWD/$OUT/selftest.json"
  rm -f -- "$SNAP" "$REPORT"
  echo "› GUI 自测（普通窗口模式，约 5 秒）"
  "$BIN" --self-test --snapshot="$SNAP" --report="$REPORT" --limit=28
  [ -f "$REPORT" ] || { echo "× 未生成自测报告"; exit 1; }
  [ -f "$SNAP" ] || { echo "× 未生成自测截图"; exit 1; }
  echo "  报告：$REPORT"
  echo "  截图：$SNAP ($(stat -f%z "$SNAP") bytes)"
fi

if [ "$WANT_MSGPROBE" = 1 ]; then
  PROBE="$PWD/$OUT/messages.json"
  echo "› 系统真实消息源探测（不启动界面）"
  "$BIN" --messages --report="$PROBE" || echo "! 探测进程返回非零"
  [ -f "$PROBE" ] && echo "  报告：$PROBE" || echo "! 未生成消息探测报告"
fi

echo ""
echo "✓ 完成：$APP"
echo "  Xcode：  open \"$PROJ\"     （⌘R 运行，scheme 默认带 --windowed）"
echo "  运行：   open \"$APP\"       （⌘Q 退出并恢复系统菜单栏/Dock）"
