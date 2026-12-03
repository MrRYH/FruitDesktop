#!/bin/bash
# 生成 README / Release 用的界面素材：静态截图 + GIF 动图
#
#   ./docs/shoot.sh            生成全部素材
#   ./docs/shoot.sh shots      只生成静态截图
#   ./docs/shoot.sh frames     只录制动图帧序列
#   ./docs/shoot.sh gif        只合成 GIF
#
# 依赖：macOS 自带 sips；GIF 合成用 ImageMagick（brew install imagemagick）
# 产物：docs/desktop.jpg、docs/tree.jpg、docs/wallpaper.jpg、docs/preview.gif
#
# 说明：动图帧由应用自身的 --record 模式录制（前合成壁纸+树的画面），
#      相比反复启动应用截图，既快又能保证每帧都是真实渲染结果。

set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-all}"
OUT="docs"
TMP="build/shoot"
BIN="build/FruitDesktop.app/Contents/MacOS/FruitDesktop"
FRAMES=32
FPS=10
GIF_WIDTH=720
GIF_COLORS=96

[ -x "$BIN" ] || { echo "× 请先执行 ./build.sh 编译"; exit 1; }
command -v magick >/dev/null 2>&1 || { echo "× 缺少 ImageMagick：brew install imagemagick"; exit 1; }
mkdir -p "$OUT" "$TMP"

# 拍一张整界面截图：shot <输出png> <应用数量>
shot() {
  local dest="$1" limit="$2"
  rm -f "$dest"
  "$BIN" --self-test \
    --snapshot="$dest" \
    --report="${dest%.png}.json" \
    --limit="$limit" >/dev/null 2>&1 || true
  [ -f "$dest" ]
}

# ---------------------------------------------------------------- 静态截图
shoot_shots() {
  echo "› 静态截图"
  # 整界面：菜单栏 + 时钟 + 桌面文件 + 程序坞 + 树
  if shot "$PWD/$TMP/full.png" 28; then
    magick "$TMP/full.png" -resize 1400x -quality 86 "$OUT/desktop.jpg"
    echo "  ✓ desktop.jpg"
  else
    echo "  × desktop 失败"
  fi
  # 树的特写：取自帧序列（只有壁纸 + 树，不含桌面文件名，比整界面截图更干净）
  local frame
  frame=$(ls "$TMP/frames"/frame-*.png 2>/dev/null | sed -n '16p')
  if [ -z "$frame" ]; then
    frame=$(ls "$TMP/frames"/frame-*.png 2>/dev/null | head -1)
  fi
  if [ -n "$frame" ]; then
    magick "$frame" -crop 760x600+230+90 +repage -resize 1100x -quality 90 "$OUT/tree.jpg"
    echo "  ✓ tree.jpg"
  else
    echo "  × tree 失败（需要先录帧：./docs/shoot.sh frames）"
  fi
}

# ---------------------------------------------------------------- 帧序列
shoot_frames() {
  echo "› 录制动图帧（$FRAMES 帧 @ ${FPS}fps）"
  rm -rf "$TMP/frames"
  mkdir -p "$TMP/frames"
  "$BIN" --record="$PWD/$TMP/frames" --frames="$FRAMES" --fps="$FPS" --limit=28 2>&1 \
    | grep -E "录制|失败" || true
  local n
  n=$(ls "$TMP/frames"/*.png 2>/dev/null | wc -l | tr -d ' ')
  echo "  ✓ $n 帧 → $TMP/frames"
}

# ---------------------------------------------------------------- 合成 GIF
make_gif() {
  echo "› 合成 GIF"
  [ -d "$TMP/frames" ] || { echo "  × 没有帧序列，先跑 shoot.sh frames"; return 1; }
  magick -delay $((100 / FPS)) -loop 0 "$TMP/frames"/frame-*.png \
    -resize "${GIF_WIDTH}x" -colors "$GIF_COLORS" +dither -layers OptimizeTransparency \
    "$OUT/preview.gif"
  echo "  ✓ preview.gif（$(du -h "$OUT/preview.gif" | cut -f1)）"
}

case "$MODE" in
  shots)  shoot_shots ;;
  frames) shoot_frames ;;
  gif)    make_gif ;;
  # 顺序：先录帧（tree.jpg 依赖帧），再出图，最后合成 GIF
  all)    shoot_frames; shoot_shots; make_gif ;;
  *)      echo "× 未知参数：$MODE"; exit 1 ;;
esac

echo ""
echo "✓ 素材目录：$OUT"
ls -lh "$OUT"/*.jpg "$OUT"/*.gif 2>/dev/null | tail -12
