# AirMirror · macOS 局域网 AirPlay 投屏接收

一个类 AirServer 的 macOS AirPlay 屏幕镜像接收 App。**自包含**：解压双击即用，
不装 Homebrew、不跑命令行、不依赖任何外部组件。

接收端用 [UxPlay](https://github.com/FDH2/UxPlay) 作为 AirPlay 协议引擎，
外面套一层原生 AppKit 外壳（负责窗口、菜单栏、引擎进程与 GStreamer 运行环境管理）。

> **范围**：只做 AirPlay 屏幕镜像。不含 Google Cast / Miracast / DLNA。

---

## 下载

前往 **[Releases](https://github.com/xiaodong193/AirMirror/releases)** 下载：

| 资产 | 适用 | 说明 |
| --- | --- | --- |
| `AirMirror-Monterey.zip` | Intel Mac / macOS 12 Monterey 及以上 | **自包含**：GStreamer 1.24.13 框架与 235 个插件都打包在 App 内，目标机不需要装 Homebrew 或任何依赖 |

安装：解压 → 把 `AirMirror.app` 拖进「应用程序」→ **右键 → 打开**（未做 Apple 公证，
Gatekeeper 会拦截直接双击；右键开过一次后就能正常双击）。

完整使用说明见 [README-Monterey.md](README-Monterey.md)。

> 想自己构建，看下文「自己构建」——本仓库同时提供完整源码与可复现的构建脚本。

## 使用

1. 启动 App，**服务会自动开始广播**（不需要点按钮）。
   - 手机连上后，窗口第一行会变成「投屏中：<设备名>（<型号>） · <手机IP> · <分辨率>」，
     下面多出「设备 / 地址 / 画面 / 时长」四行连接信息；断开后自动退回「等待投屏…」。
2. iPhone / iPad：控制中心 →「屏幕镜像」→ 选 **AirMirror@Mac**。
   - 菜单里通常有两条 AirPlay 条目：`AirMirror@Mac` 是本 App，
     `你的Mac名`（如 `xxxMacBook Air`）是 macOS 自带的接收器 —— **别选错**。
3. 首次投屏 macOS 弹防火墙询问，选「允许」。
4. 投屏画面以独立窗口显示，断开后可关闭该窗口。
5. 窗口里可改服务名，改完点一次按钮重启生效。

## 显示 / 画质 / 延迟 选项

主窗口上是 **6 个下拉框 + 5 个开关**，**改完需要点一次「停止投屏服务 / 启动投屏服务」才生效**：

**下拉框**

| 下拉框 | 默认 | 作用 |
| --- | --- | --- |
| 画面适配 | macOS 原生全屏 | 四档：原生全屏 / 铺满工作区 / 按原分辨率 1:1 / 拉伸铺满（UxPlay 自带的 `-fs` 在 macOS 上无效，全屏是本项目自己在 `renderers/macos_window.m` 里实现的） |
| 投屏屏幕 | 跟随窗口所在屏 | 多显示器时指定投到哪一块屏 |
| 请求分辨率 | 1920×1080 | 向发送端上报的显示能力；H.264 镜像上限约 1080p，更高分辨率需配合 HEVC |
| 请求帧率 | 60 帧 | 4K 建议降到 30，负载小得多 |
| 视频编码 | H.264 | 选 H.265 / HEVC 同带宽更清晰，且是 >1080p 的前提 |
| 音画同步 | 最低延迟（关闭时钟同步） | 标准同步（0 秒）/ 偏稳（0.1 秒）/ 最稳（0.2 秒）；引擎侧 `-vsync` 的单位是毫秒，外壳负责换算 |

**开关**

| 开关 | 默认 | 作用 |
| --- | --- | --- |
| 画质增强（全色域 sRGB） | 开 | macOS 默认按 limited range(16-235) 显示，画面发灰；打开后按 0-255 全色域显示 |
| 硬件解码（VideoToolbox, 延迟更低） | 开 | 硬件解码 H.264/HEVC，CPU 占用与延迟都更低 |
| 高质量缩放（lanczos 预缩放至屏幕像素） | 关 | 全屏放大时先按屏幕像素做 lanczos 预缩放，比窗口双线性放大更锐利；CPU 更高，老机器 60fps 源可能掉帧（实测见 docs/BUILD-NOTES.md 第 22 节） |
| 连接需要 PIN 码（`-pin`） | 关 | 发送端连接时需要 4 位 PIN，窗口上会大字显示 |
| AWDL 点对点直连（`-p2p`，自动带 PIN） | 关 | 走 AWDL 直连；需系统「隔空播放接收器」已开启，否则自动退回普通 Wi-Fi 投屏 |

细节与踩坑记录见 [docs/BUILD-NOTES.md](docs/BUILD-NOTES.md) 第 9 节。

## 它是怎么工作的

~~~
iPhone/iPad ──AirPlay──> uxplay 引擎(接收/解密/解码) ──GStreamer──> 屏幕上的投屏窗口
                              ↑
                     AirMirror 外壳(AppKit)
                     - 窗口 / 菜单栏 / 启停
                     - 注入 GStreamer 运行环境
                     - 随机高位端口(40000-60000)
~~~

- **外壳**：Objective-C（`main.m`，macOS 12 目标），只依赖系统 Cocoa 框架。
  Swift 版本保留在 `main.swift`（用于 arm64 旧版）。
- **引擎**：UxPlay 1.74（commit `566f346`，2026-11-26），本机编译后打进 App。
- **依赖**：GStreamer 1.24.13 官方 universal 框架，**整个框架和 235 个插件都打进 App 包内**，
  运行时用 `@rpath` 指向包内 `Frameworks/GStreamer.framework/lib`。
- **端口**：每次启动随机取 40000–60000 的高位端口，避开 macOS 自带接收器占用的 7000。

## 自己构建

Intel / Monterey 自包含版的完整构建流程（约 516MB 依赖，全部打进 App）：

~~~
./build-monterey.sh
~~~

构建机要求：Xcode Command Line Tools、cmake ≥ 3.13、pkg-config、automake/autoconf/libtool，
以及 Homebrew 的 glib/gobject/gstreamer 与 openssl@3 **头文件**（只取头文件）。
脚本会自动下载并**校验 sha256**：

- GStreamer 官方 universal pkg（1.24.13）
- libplist 2.8.1 源码（自编 x86_64 静态库）

产出：`cross/AirMirror-Monterey.app` 与 `cross/AirMirror-Monterey.zip`。

详细踩坑记录见 **[docs/BUILD-NOTES.md](docs/BUILD-NOTES.md)** —— 里面记的都是实测现象，
比如 Homebrew x86_64 bottle 断供、CLT 的 Swift 编不出 x86_64、
GStreamer 冷注册表 + 默认 fork 会把进程卡死、uxplay 参数与端口选择等。

## 仓库结构

~~~
main.m                     Objective-C 外壳（Monterey 版用的就是它）
main.swift                 Swift 外壳（arm64 旧版）
lifecycle.h / lifecycle.m   引擎生命周期策略（纯 Foundation，可单测）
clientinfo.h / clientinfo.m 连接信息解析（纯 Foundation，可单测）
build.sh                    arm64 版构建脚本
build-monterey.sh           Intel / Monterey 自包含版构建脚本
Info.plist                  App 配置
docs/BUILD-NOTES.md         构建踩坑与实测记录
tools/selftest-clientinfo.m 连接信息解析自测（40 项）
tools/selftest-lifecycle.m  引擎生命周期自测（28 项，含 v1.4.2 旧实现的 A/B 对照）
tools/relink-engine.sh       引擎重链改写脚本(带失败即中止的校验闸门)
engine/FDH2-UxPlay-566f346/ UxPlay 引擎源码快照（GPLv3）
~~~

## 自测

外壳里有两块纯逻辑可以脱离界面单测，改完先跑它们：

```
# 连接信息解析（40 项）
clang -fobjc-arc -framework Foundation -I. clientinfo.m tools/selftest-clientinfo.m -o /tmp/am-selftest
/tmp/am-selftest

# 引擎生命周期策略（28 项，含 v1.4.2 旧实现的 A/B 对照，约 9 秒）
clang -fobjc-arc -framework Foundation -I. lifecycle.m tools/selftest-lifecycle.m -o /tmp/am-lifecycle
/tmp/am-lifecycle
```

两个自测失败时退出码非 0，可直接接进 CI。

---

## 已验证 / 未验证

**已实测通过**（Apple Silicon + Rosetta 模拟 Intel 环境）：

- 冷启动后引擎进程存活、TCP 端口监听（IPv4 + IPv6）；
- mDNS `_airplay._tcp` 广播出 `AirMirror@Mac`，**广播端口与实际监听端口一致**；
- 投屏窗口在屏幕上可见；
- zip 全新解压后二进制 sha256 与磁盘产物一致，`unzip -t` 无错误；
- 引擎二进制为 `Mach-O 64-bit executable x86_64`、`minos 12.0`；
- 外壳两块纯逻辑的自测全绿：连接信息解析 40/40、引擎生命周期策略 28/28
  （后者每条缺陷都带 v1.4.2 旧实现的 A/B 对照，见 [docs/BUILD-NOTES.md](docs/BUILD-NOTES.md) 第 23 节）。

**已实测通过**（真实设备：Intel Mac / macOS 12.7.6 接收端 + MacBook Air 发送端。
**v1.4.3 本轮重新做了端到端验证**，原始数据见
[README-Monterey.md](README-Monterey.md) 与 [docs/screenshots/](docs/screenshots/)）：

- **投屏画面链路端到端跑通**（收流 → 解码 → 显示）：v1.4.3 的实拍帧在
  [docs/screenshots/](docs/screenshots/) 的 `v143-e2e-*.png`，
  引擎参数与协商结果逐条记录在 [README-Monterey.md](README-Monterey.md) 开头；
- **显示环节做了像素级取证**（不是目视）：发送端 AirPlay 扩展屏 ↔ 接收端物理屏
  Pearson r = **0.9935**、平均绝对差 2.7/255，洋红像素计数 81504 → 81329（偏差 0.21%），
  且「换画面 → 接收端立即跟随」证明是实时流而非回放旧帧；取证过程见
  [docs/BUILD-NOTES.md](docs/BUILD-NOTES.md) 第 24 节；
- macOS 原生全屏（独立 Space）确认可用（窗口时序日志 `confirmed fullscreen`）；
- 全色域 sRGB 生效（最亮像素 255）；同源 5 次采样延迟中位 ~44 ms
  —— 这两项是 v1.4.1 / v1.4.2 轮次的记录，本轮未复测。

**尚未验证**：

- 长时间连续投屏、多轮「停止 / 重启」交替等组合工况下的稳定性；
- Apple 生态之外的发送端（Windows / Android 端 App）。

## 许可

本仓库与打包的二进制按 **GNU General Public License v3** 发布，许可证全文见 [LICENSE](LICENSE)。

- **UxPlay**（GPLv3）—— AirPlay 协议引擎，源码见 `engine/FDH2-UxPlay-566f346/`，
  上游 https://github.com/FDH2/UxPlay 。交付压缩包里也随附了对应源码快照。
- **GStreamer**（LGPL）—— 官方 universal pkg 打包进 App。

## 致谢

- [UxPlay](https://github.com/FDH2/UxPlay) —— AirPlay 接收端实现
- [GStreamer](https://gstreamer.freedesktop.org/) —— 音视频框架
- [libplist](https://github.com/libimobiledevice/libplist) —— 设备属性列表解析
