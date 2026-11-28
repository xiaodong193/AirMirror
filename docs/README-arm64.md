# AirMirror 投屏接收

一个类 AirServer 的 macOS 局域网投屏接收 App（AirPlay 屏幕镜像）。

## 使用

1. 双击打开 `AirMirror.app`（首次如被 Gatekeeper 拦截：右键 → 打开）。
2. 启动后自动开始广播 AirPlay 服务；投屏菜单里请选择名称带 **AirMirror** 的条目
   （默认显示为「AirMirror@Mac」；「daidai193MacBook Air」是 macOS 系统自带的接收器，不是本 App）。
3. 在 iPhone / iPad / 另一台 Mac 上打开「控制中心 → 屏幕镜像」→ 选「AirMirror@Mac」。
4. 投屏画面会以独立窗口显示；断开后可关闭该窗口。
5. 可在主窗口修改服务名，点「停止/启动投屏服务」重启生效。

## 技术架构

- 外壳：原生 Swift/AppKit（源码 main.swift，构建脚本 build.sh），负责窗口、菜单栏、引擎进程管理。
- 引擎：UxPlay 1.74，从源码（github.com/FDH2/UxPlay）本机编译后打包于
  AirMirror.app/Contents/MacOS/uxplay，负责 AirPlay 协议收流、解码与投屏窗口渲染。
- 依赖：/opt/homebrew 下的 GStreamer 1.28、libplist 等（brew install gstreamer gst-plugins-base
  gst-plugins-good gst-plugins-bad gst-libav libplist）；引擎启动时自动注入相应环境变量。
- 端口：每次启动随机选取 40000-60000 高位端口，避开 macOS 系统自带「隔空播放接收器」占用的 7000。

## 开源许可（GPLv3）

本 App 打包了 UxPlay 引擎的编译二进制。UxPlay 以 GNU General Public License v3 授权，
其源码获取方式：https://github.com/FDH2/UxPlay （本工程 engine/ 目录内亦保留了构建所用源码快照）。
外壳部分（main.swift）随本工程一并源码开放。

## 注意

- 首次投屏时 macOS 可能弹防火墙询问，请选择「允许」。
- 本 App 不含 Google Cast / Miracast / DLNA（按需求约定只做 AirPlay）。
