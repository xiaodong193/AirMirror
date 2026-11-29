#!/bin/bash
# =============================================================================
#  AirMirror —— 自包含 Intel / macOS 12+ (Monterey) 版本构建脚本
# =============================================================================
#  产物:
#    cross/AirMirror-Monterey.app    自包含应用(GStreamer 框架已打进包内)
#    cross/AirMirror-Monterey.zip    交付压缩包(App + README + 对应源码)
#
#  构建机要求(在 Apple Silicon 上做 x86_64 交叉编译, 产物可在 Intel Mac 上运行):
#    - Xcode Command Line Tools(clang / make / pkgutil / codesign)
#    - cmake >= 3.13、pkg-config
#    - automake autoconf libtool(编译 libplist 用)
#    - Homebrew 的 glib/gobject/gstreamer 头文件 + openssl@3 头文件
#      (只取头文件, 不链接 Homebrew 的库)
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
CROSS="$ROOT/cross"
FW="$CROSS/GStreamer.framework"
EXP="$CROSS/pkg-expanded"
BUILD="$ROOT/engine/build-x64"
APP="$CROSS/AirMirror-Monterey.app"
ZIP="$CROSS/AirMirror-Monterey.zip"

ARCH=x86_64
MINOS=12.0

GST_VER=1.24.13
GST_URL="https://gstreamer.freedesktop.org/data/pkg/osx/1.24.13/gstreamer-1.0-1.24.13-universal.pkg"
GST_SHA="a18458c7cd61e5f2c71bb17c6eb88d54493adb964ec30dd53d96244aac537839"

LIBPLIST_VER=2.8.1
LIBPLIST_URL="https://github.com/libimobiledevice/libplist/releases/download/2.8.1/libplist-2.8.1.tar.bz2"
LIBPLIST_SHA="2a1792e5820e1657c173735fde75baeebd6dd967d2ac47be1e3891ddc64ebefa"

BREW_PREFIX="${BREW_PREFIX:-/opt/homebrew}"
if [ ! -d "$BREW_PREFIX/include/glib-2.0" ]; then BREW_PREFIX=/usr/local; fi
OPENSSL_INC="$BREW_PREFIX/opt/openssl@3/include"
[ -d "$OPENSSL_INC" ] || OPENSSL_INC="$BREW_PREFIX/include"

say() { printf "\033[1;36m==> %s\033[0m\n" "$*"; }

say "0/8 准备目录"
mkdir -p "$CROSS" "$ROOT/engine"

say "1/8 获取 GStreamer $GST_VER universal pkg"
GST_PKG="$CROSS/gst-$GST_VER.pkg"
if [ ! -f "$GST_PKG" ]; then curl -fL "$GST_URL" -o "$GST_PKG"; fi
echo "$GST_SHA  $GST_PKG" | shasum -a 256 -c -

say "2/8 展开 pkg 并合并成单个 GStreamer.framework"
# 已展开过就复用: 这一步要解 500MB+, 每次全量重来没有意义。
if [ -f "$FW/lib/libgstreamer-1.0.dylib" ]; then
  echo "复用已有 $FW"
  echo "框架内容: $(ls "$FW/lib" | wc -l | tr -d ' ') 个 lib 条目, $(ls "$FW/lib/gstreamer-1.0" | wc -l | tr -d ' ') 个插件"
else
rm -rf "$EXP" "$CROSS/expand" "$FW"
pkgutil --expand "$GST_PKG" "$EXP"
mkdir -p "$CROSS/expand" "$FW"
for p in "$EXP"/*.pkg; do
  [ -e "$p" ] || continue
  d="$CROSS/expand/$(basename "$p" .pkg)"
  # macOS 26+ 的 pkgutil 已无法展开嵌套的组件包(报 Could not open package for expansion),
  # 所以直接解子包的 Payload(gzip cpio)。除 osx-framework 外的子包 install-location 都是
  # /Library/Frameworks/GStreamer.framework/Versions/1.0, 其 payload 根目录就是框架根。
  case "$p" in
    */osx-framework-*) continue ;;   # 只含 Versions/ 软链脚手架, 扁平布局用不到
  esac
  mkdir -p "$d"
  if ! ditto -x -z "$p/Payload" "$d" 2>/dev/null; then
    # 老系统仍可走 pkgutil, 兼容保留
    pkgutil --expand-full "$p" "$d" || { echo "展开失败: $p"; exit 1; }
  fi
  ditto "$d" "$FW"
done
echo "框架内容: $(ls "$FW/lib" | wc -l | tr -d ' ') 个 lib 条目, $(ls "$FW/lib/gstreamer-1.0" | wc -l | tr -d ' ') 个插件"
fi

say "3/8 编译 libplist $LIBPLIST_VER($ARCH 静态库)"
LP_TAR="$CROSS/libplist-$LIBPLIST_VER.tar.bz2"
if [ ! -f "$LP_TAR" ]; then curl -fL "$LIBPLIST_URL" -o "$LP_TAR"; fi
echo "$LIBPLIST_SHA  $LP_TAR" | shasum -a 256 -c -
rm -rf "$CROSS/libplist-$LIBPLIST_VER"
tar -xjf "$LP_TAR" -C "$CROSS"
cd "$CROSS/libplist-$LIBPLIST_VER"
# 官方发行 tarball 里已带生成好的 configure(没有 autogen.sh), 只有 git 检出才需要 autogen
[ -x ./autogen.sh ] && ./autogen.sh
./configure --disable-shared --enable-static \
  CC="clang -arch $ARCH -mmacosx-version-min=$MINOS" \
  CXX="clang++ -arch $ARCH -mmacosx-version-min=$MINOS"
# 只需要 src/ 下的静态库; C++ 测试程序(plist_test++)在跨架构构建时会链接失败,
# 所以允许 make 整体失败, 但下面必须校验静态库真的生成了。
make -j"$(sysctl -n hw.ncpu)" || true
PLIST_A="$CROSS/libplist-$LIBPLIST_VER/src/.libs/libplist-2.0.a"
[ -f "$PLIST_A" ] || { echo "libplist 静态库未生成"; exit 1; }
cd "$ROOT"

say "4/8 生成 pkg-config 桩(库指向框架内, 头文件指向 Homebrew)"
PCDIR="$FW/lib/pkgconfig"
mkdir -p "$PCDIR"
mk_pc() {
  cat > "$PCDIR/$1.pc" <<PCEOF
prefix=$FW
libdir=$FW/lib
includedir=$BREW_PREFIX/include

Name: $1
Description: AirMirror cross-compile stub
Version: $GST_VER
Libs: $2
Cflags: $3
PCEOF
}
GLIB_CFLAGS="-I$BREW_PREFIX/include/glib-2.0 -I$BREW_PREFIX/lib/glib-2.0/include"
mk_pc glib-2.0 "-L$FW/lib -lglib-2.0 -lintl -L$BREW_PREFIX/opt/gettext/lib" "$GLIB_CFLAGS"
mk_pc gobject-2.0 "-L$FW/lib -lgobject-2.0" "$GLIB_CFLAGS"
for m in gstreamer-1.0 gstreamer-base-1.0 gstreamer-app-1.0 gstreamer-video-1.0 gstreamer-sdp-1.0 gstreamer-rtsp-1.0 gstreamer-rtp-1.0 gstreamer-gl-1.0 gstreamer-audio-1.0 gstreamer-pbutils-1.0 gstreamer-tag-1.0 gstreamer-plugins-base-1.0; do
  mk_pc "$m" "-L$FW/lib -l$m" "$GLIB_CFLAGS"
done
cat > "$PCDIR/libplist-2.0.pc" <<PCEOF
prefix=$CROSS/libplist-$LIBPLIST_VER
libdir=$CROSS/libplist-$LIBPLIST_VER/src/.libs
includedir=$CROSS/libplist-$LIBPLIST_VER/include

Name: libplist
Description: libplist static
Version: $LIBPLIST_VER
Libs: -L$CROSS/libplist-$LIBPLIST_VER/src/.libs -lplist-2.0
Cflags: -I$CROSS/libplist-$LIBPLIST_VER/include
PCEOF

say "5/8 交叉编译 UxPlay 引擎($ARCH / macOS $MINOS)"
rm -rf "$BUILD"
PKG_CONFIG_PATH="$PCDIR" cmake -S "$ROOT/engine/FDH2-UxPlay-566f346" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=$ARCH \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=$MINOS \
  -DCMAKE_C_FLAGS="-I$OPENSSL_INC -L$FW/lib" \
  -DPKG_CONFIG_PATH="$PCDIR"
# 注意: 此刻 make 的链接步骤会失败——链接命令还指向 Homebrew 的 arm64 库。
# 我们在下面改写 link.txt 后手动链接, 所以这里允许 make 失败, 但必须确认编译产物存在。
if ! make -C "$BUILD" -j"$(sysctl -n hw.ncpu)"; then
  echo "make 结束(链接阶段失败是预期的, 下面会改写链接命令后手动链接)"
fi
[ -f "$BUILD/CMakeFiles/uxplay.dir/uxplay.cpp.o" ] || { echo "引擎编译失败"; exit 1; }
[ -f "$BUILD/renderers/CMakeFiles/renderers.dir/video_renderer.c.o" ] || { echo "渲染器编译失败"; exit 1; }

# 引擎默认链接指向 Homebrew 的库(arm64 的, 也不在包内), 换成包内框架的 dylib
# 改写逻辑见 tools/relink-engine.sh, 里面有 BSD sed 的坑和两道闸门
LINK="$BUILD/CMakeFiles/uxplay.dir/link.txt"
bash "$ROOT/tools/relink-engine.sh" "$LINK" "$FW" "$PLIST_A" "$BREW_PREFIX/lib"
( cd "$BUILD" && bash "$LINK" )
install_name_tool -add_rpath "@executable_path/../Frameworks/GStreamer.framework/lib" "$BUILD/uxplay"

# 闸门: 引擎依赖必须全部走 @rpath, 出现绝对路径就说明产物不是自包含的
if otool -L "$BUILD/uxplay" | grep -vE "@rpath|/usr/lib/" | grep -qE "^[[:space:]]+[^[:space:]]+\.dylib"; then
  echo "错误: 引擎仍存在非 @rpath 依赖, 产物无法自包含:"
  otool -L "$BUILD/uxplay"
  exit 1
fi

say "6/8 编译外壳(Objective-C: CLT 的 Swift 运行时没有 x86_64 切片)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
clang -arch $ARCH -mmacosx-version-min=$MINOS -fobjc-arc \
  -I"$ROOT" -framework Cocoa -framework CoreWLAN \
  "$ROOT/main.m" "$ROOT/clientinfo.m" "$ROOT/lifecycle.m" -o "$APP/Contents/MacOS/AirMirror"
cp "$BUILD/uxplay" "$APP/Contents/MacOS/uxplay"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
printf "APPL????" > "$APP/Contents/PkgInfo"

say "7/8 组装自包含框架 + 预热插件注册表"
mkdir -p "$APP/Contents/Frameworks/GStreamer.framework"
ditto "$FW/lib"     "$APP/Contents/Frameworks/GStreamer.framework/lib"
ditto "$FW/libexec" "$APP/Contents/Frameworks/GStreamer.framework/libexec"

# 预热 registry: 让首启不必重建 235 个插件的注册表
mkdir -p "$APP/Contents/Resources/gstreamer"
REG_TMP="$CROSS/registry-warm.bin"
rm -f "$REG_TMP"
# 预热 registry 必须按 x86_64 跑: 打��补丁的 libgstosxvideo.dylib 是 x86_64-only,
# 在 Apple Silicon 上按本机架构预热会因为架构不匹配而加载失败,
# 结果 registry 里独缺 osxvideosink(实测 234 个插件里只有它没进去)。
# 产物只跑在 Intel 上, 所以用 Rosetta 预热才是对的。
ROSA=""
if /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; then
  ROSA="/usr/bin/arch -x86_64"
  echo "预热 registry: 用 Rosetta(x86_64)"
else
  echo "警告: 没有 Rosetta, 只能按本机架构预热; 若本机是 arm64, osxvideosink 会缺失"
fi
env GST_REGISTRY="$REG_TMP" GST_REGISTRY_FORK=no \
    GST_PLUGIN_SYSTEM_PATH="$FW/lib/gstreamer-1.0" \
    GST_PLUGIN_SCANNER="$FW/libexec/gstreamer-1.0/gst-plugin-scanner" \
    DYLD_LIBRARY_PATH="$FW/lib" \
    $ROSA "$FW/bin/gst-inspect-1.0" > /dev/null
# 闸门: registry 里必须有 osxvideosink, 否则真机强制 -vs osxvideosink 会建不出 sink
grep -aq osxvideosink "$REG_TMP" || { echo "错误: 预热后的 registry 里没有 osxvideosink"; exit 1; }
[ -f "$REG_TMP" ] && cp "$REG_TMP" "$APP/Contents/Resources/gstreamer/registry.bin"

say "8/8 打包 zip(App + README + 对应源码)"
STAGE_ROOT="$(mktemp -d)"
STAGE="$STAGE_ROOT/AirMirror-Monterey"
mkdir -p "$STAGE/source"
ditto "$APP" "$STAGE/AirMirror-Monterey.app"
cp "$ROOT/README-Monterey.md" "$STAGE/README-Monterey.md"
mkdir -p "$STAGE/docs"
cp "$ROOT/docs/BUILD-NOTES.md" "$STAGE/docs/BUILD-NOTES.md"
# v1.4.2: README 里的实拍证据图引用 docs/screenshots/*.png, 打包时一并带上,
# 否则解压后 README 的图片链接全是死链。
if [ -d "$ROOT/docs/screenshots" ]; then
  mkdir -p "$STAGE/docs/screenshots"
  cp "$ROOT/docs/screenshots/"*.png "$STAGE/docs/screenshots/"
fi
cp "$ROOT/main.m" "$STAGE/source/AirMirror-main.m"
cp "$ROOT/clientinfo.h" "$STAGE/source/AirMirror-clientinfo.h"
cp "$ROOT/clientinfo.m" "$STAGE/source/AirMirror-clientinfo.m"
cp "$ROOT/lifecycle.h" "$STAGE/source/AirMirror-lifecycle.h"
cp "$ROOT/lifecycle.m" "$STAGE/source/AirMirror-lifecycle.m"
cp "$ROOT/Info.plist" "$STAGE/source/AirMirror-Info.plist"
cp "$ROOT/engine/FDH2-UxPlay-566f346/LICENSE" "$STAGE/source/LICENSE"
mkdir -p "$STAGE/source/UxPlay-1.74"
(cd "$ROOT/engine/FDH2-UxPlay-566f346" && tar --exclude=./build --exclude=./build-x64 -cf - .) \
  | (cd "$STAGE/source/UxPlay-1.74" && tar -xf -)
rm -f "$ZIP"
ditto -c -k --keepParent --norsrc --noextattr "$STAGE" "$ZIP"
rm -rf "$STAGE_ROOT"

say "完成"
echo "  App: $APP"
echo "  Zip: $ZIP"
du -sh "$APP" "$ZIP"
echo
echo "验证:"
echo "  file $APP/Contents/MacOS/uxplay    # 应为 x86_64"
echo "  otool -l $APP/Contents/MacOS/uxplay | grep -A2 LC_RPATH"
echo "  file $APP/Contents/MacOS/AirMirror # 应为 x86_64"
# 闸门: 外壳必须带连接信息解析(否则界面不会显示设备/IP/分辨率)
# 注意: Mach-O 里的 CFString 中文常量是 UTF-16LE, 用 grep 查 UTF-8 字符串会漏判,
# 所以这里用 python 同时按两种编码查。
python3 - "$APP/Contents/MacOS/AirMirror" <<'PYGATE'
import sys
data = open(sys.argv[1], "rb").read()
need = ["投屏中", "正在建立投屏", "connection request from", "raop_rtp_mirror starting mirroring"]
missing = [n for n in need
           if n.encode("utf-8") not in data and n.encode("utf-16-le") not in data]
if missing:
    print("错误: 外壳里缺少这些字符串:", missing)
    sys.exit(1)
print("  外壳含连接信息相关字符串: OK")
PYGATE
