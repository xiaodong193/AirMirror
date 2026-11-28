#!/bin/bash
# 编译 AirMirror.app（无需 Xcode，仅需 Command Line Tools）
set -euo pipefail
cd "$(dirname "$0")"
APP=AirMirror.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -swift-version 5 -O -framework AppKit main.swift -o "$APP/Contents/MacOS/AirMirror"
cp Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
plutil -lint "$APP/Contents/Info.plist" > /dev/null && echo "Info.plist OK"
codesign --force -s - "$APP" 2>/dev/null || echo "警告：codesign 失败（本地运行通常不受影响）"
echo BUILD_OK "$PWD/$APP"
