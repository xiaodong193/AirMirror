#!/bin/bash
# =============================================================================
#  打包 AirMirror-Monterey.zip(App + README + 对应源码)
#  与 build-monterey.sh 的第 8 步一致, 单独抽出来便于只改说明/版本号后重打包。
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/cross/AirMirror-Monterey.app"
ZIP="$ROOT/cross/AirMirror-Monterey.zip"

STAGE_ROOT="$(mktemp -d)"
STAGE="$STAGE_ROOT/AirMirror-Monterey"
mkdir -p "$STAGE/source"
ditto "$APP" "$STAGE/AirMirror-Monterey.app"
cp "$ROOT/README-Monterey.md" "$STAGE/README-Monterey.md"
cp "$ROOT/main.m" "$STAGE/source/AirMirror-main.m"
cp "$ROOT/Info.plist" "$STAGE/source/AirMirror-Info.plist"
cp "$ROOT/engine/FDH2-UxPlay-566f346/LICENSE" "$STAGE/source/LICENSE"
mkdir -p "$STAGE/source/UxPlay-1.74"
(cd "$ROOT/engine/FDH2-UxPlay-566f346" && tar --exclude=./build --exclude=./build-x64 -cf - .) \
  | (cd "$STAGE/source/UxPlay-1.74" && tar -xf -)

TMPZIP="$STAGE_ROOT/AirMirror-Monterey.zip"
ditto -c -k --keepParent --norsrc --noextattr "$STAGE" "$TMPZIP"
mv -f "$TMPZIP" "$ZIP"
rm -rf "$STAGE_ROOT"

echo "打包完成: $ZIP"
ls -la "$ZIP"
shasum -a 256 "$ZIP"
unzip -t "$ZIP" > /dev/null && echo "zip 完整性: OK"
