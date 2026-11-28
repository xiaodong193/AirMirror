#!/bin/bash
# =============================================================================
#  改写 uxplay 的链接命令: 把 Homebrew 的库换成包内 GStreamer.framework 的 dylib
# =============================================================================
#  用法:
#    relink-engine.sh <link.txt> <framework_dir> <libplist.a> <homebrew_lib_dir>
#
#  为什么需要这一步:
#    UxPlay 的 CMake 链接命令会把 Homebrew 里的 gstreamer/glib dylib 写成绝对路径,
#    而那些库是 arm64 的、也不在 App 包内。必须换成包内框架的 dylib,
#    框架内 dylib 的 install_name 本来就是 @rpath/..., 只要再补一条 rpath 即可。
#
#  注意(实测踩坑):
#    macOS 自带的是 BSD sed, **不支持** BRE 里的 \| 分支写法,
#    必须用 sed -E 的扩展正则, 否则替换会静默失败。
# =============================================================================
set -euo pipefail

LINK="${1:?需要 link.txt 路径}"
FW="${2:?需要 framework 目录}"
PLIST_A="${3:?需要 libplist 静态库}"
HOME_LIB="${4:?需要 Homebrew 的 lib 目录}"

# 规整成单行: cmake 生成的是单行命令, 历史残留可能多出一行
if [ "$(wc -l < "$LINK")" -gt 1 ]; then
  awk 'NR==1 { printf "%s ", $0; next } { printf "%s ", $0 }' "$LINK" > "$LINK.tmp"
  mv "$LINK.tmp" "$LINK"
fi

[ -f "$LINK" ] || { echo "错误: 找不到链接命令文件 $LINK"; exit 1; }
[ -f "$PLIST_A" ] || { echo "错误: 找不到 libplist 静态库 $PLIST_A"; exit 1; }

# libplist: Homebrew 只有 arm64, 换成自己编的 x86_64 静态库
# libcrypto: Homebrew 的 .a 换成框架内的动态库(框架自带 libcrypto.dylib)
# 其余 dylib: 绝对路径 -> -L<framework>/lib -l<名字>
sed -E -i.bak \
  -e "s#$HOME_LIB/libplist-2\.0\.a#$PLIST_A#g" \
  -e "s#$HOME_LIB/libcrypto\.a##g" \
  -e "s#$HOME_LIB/lib(gst[a-z]*(-[0-9.]+)?|glib-2\.0|gobject-2\.0|intl)\.dylib#-L$FW/lib -l\1#g" \
  "$LINK"

# 闸门 1: 不允许残留框架目录以外的绝对 dylib 路径(否则产物不是自包含的)
LEFTOVER="$(grep -oE "/[^ ]+\.dylib" "$LINK" | grep -vF "$FW/" || true)"
if [ -n "$LEFTOVER" ]; then
  echo "错误: 链接命令里仍有框架外的绝对 dylib 路径, 产物将无法自包含:"
  echo "$LEFTOVER" | sort -u
  exit 1
fi

# macOS: renderers 库用 Cocoa 来调整视频窗口, 链接时需要带上 Cocoa
if [ "$(uname -s)" = "Darwin" ] && ! grep -q -- "-framework Cocoa" "$LINK"; then
  sed -i.bak -E 's#^(.*)$# -framework Cocoa#' "$LINK"
fi

# 闸门 2: 必须有 crypto(否则 AirPlay 配对握手会失败)
# pkg-config 桩解析出来的链接命令不一定带 -lcrypto, 这里补上框架内的那份
if ! grep -q -- "-lcrypto" "$LINK"; then
  echo "链接命令里没有 -lcrypto, 补上框架内的 libcrypto"
  # 必须插到同一行末尾: link.txt 原本是单行命令,
  # 用 >> 追加会落到下一行变成独立命令, 用 sed 的 $ 又会被 shell 转义吃掉, 所以用 awk。
  awk -v extra=" -L$FW/lib -lcrypto" 'NR==1 { print $0 extra; next } { print }' "$LINK" > "$LINK.tmp"
  mv "$LINK.tmp" "$LINK"
fi
if ! grep -q -- "-lcrypto" "$LINK"; then
  echo "错误: 链接命令里仍然没有 -lcrypto"
  exit 1
fi

echo "链接命令已改写(框架: $FW):"
cat "$LINK"
