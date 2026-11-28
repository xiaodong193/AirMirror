#!/bin/bash
# =============================================================================
#  把 GStreamer 框架从 1.24.13 换成 1.26.11
# =============================================================================
#  用法: bash tools/switch-gstreamer.sh <pkg文件>
#  步骤: 展开 pkg -> 合并各子包 Payload -> 检查部署目标(minos 必须 <= 12.7 才能在 Monterey 上跑)
#        -> 替换 cross/GStreamer.framework
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CROSS="$ROOT/cross"
PKG="${1:?需要 pkg 路径}"
WORK="$CROSS/gst126"
FW="$CROSS/GStreamer.framework"

say() { printf '\033[1;36m==> %s\033[0m\n' "$*"; }

say "展开 $PKG"
rm -rf "$WORK"
mkdir -p "$WORK/full"
pkgutil --expand "$PKG" "$WORK/outer"

say "展开各子包"
for p in "$WORK"/outer/*.pkg; do
  [ -e "$p" ] || continue
  pkgutil --expand-full "$p" "$WORK/full/$(basename "$p" .pkg)"
done

say "合并 Payload"
mkdir -p "$WORK/merged"
for d in "$WORK"/full/*/; do
  [ -d "$d" ] || continue
  ditto "$d" "$WORK/merged/"
done

say "检查部署目标"
MINOS=$(otool -l "$WORK/merged/lib/libgstreamer-1.0.dylib" 2>/dev/null | awk '
  /LC_BUILD_VERSION/ { found=1 }
  found && /minos/ { print $2; exit }
')
echo "minos = ${MINOS:-未知}"
case "$MINOS" in
  ""|unknown|未知) echo "警告: 读不到 minos, 需要人工确认" ;;
  1[3-9].*|2[0-9].*) echo "错误: minos=$MINOS 高于 macOS 12, Monterey 跑不了"; exit 1 ;;
esac

say "替换框架(旧版先备份)"
[ -d "$FW" ] && mv "$FW" "$FW.bak-1.24.13"
mkdir -p "$FW"
ditto "$WORK/merged" "$FW"

say "结果"
ls "$FW"
echo "lib 条目: $(ls "$FW/lib" | wc -l | tr -d ' ')"
echo "插件数: $(ls "$FW/lib/gstreamer-1.0" 2>/dev/null | wc -l | tr -d ' ')"
echo "SWITCH_DONE"
