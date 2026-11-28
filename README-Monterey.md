# AirMirror Monterey 版（Intel Mac / macOS 12+）

AirPlay 局域网投屏接收 App。**自包含，解压双击即用**，不需要装 Homebrew、命令行或任何依赖。

---

## 一、装到 Monterey 机器上

1. 把 `AirMirror-Monterey.zip` 拷贝到目标 Mac（AirDrop / U盘 / 局域网共享都行）。
2. 双击 zip 解压，得到 `AirMirror-Monterey` 文件夹（里面是 `AirMirror-Monterey.app` 和本说明）。
3. 把 `AirMirror-Monterey.app` 拖进「应用程序」文件夹。
4. **首次打开要右键**：右键点 App →「打开」→ 弹窗里再点一次「打开」。
   - 原因：本 App 未做 Apple 公证、也未做开发者签名，macOS 12 的 Gatekeeper 会拦截直接双击。
   - 右键打开过一次之后，以后就能正常双击启动。

## 二、开始投屏

1. 双击启动 App。**服务会自动开始广播，不需要点任何按钮**，
   等窗口状态变成绿色的「服务已启动，等待投屏…」。
2. **第一次启动请等 1–2 分钟**（首次要扫描 250 多个 GStreamer 插件并生成插件缓存）。
3. iPhone / iPad：控制中心 →「屏幕镜像」→ 选 **AirMirror@<你的Mac名>**。
   - 广播名的规则是 `<服务名>@<主机名>`，所以在这台 Mac 上它叫 **AirMirror@xinjiedeMBP**。
     主机名可以在「系统设置 → 通用 → 关于本机 → 更多信息」看到。
   - 菜单里通常还有一条是 macOS 自带的接收器（名字就是你的 Mac 名，如 `xinjie的MacBook Pro`），
     **不要选它**，要选带 **AirMirror@** 前缀的那条。
4. 第一次投屏时 macOS 会弹防火墙询问，选「**允许**」。
5. 投屏开始后，**画面会自动铺满屏幕工作区**（不遮挡菜单栏和 Dock）。
   想进 macOS 原生独占全屏，可在投屏窗口上按 **⌃⌘F**。

## 三、显示 / 画质 / 延迟 选项

主窗口上有五个开关，**改完后需要点一次「停止投屏服务 / 启动投屏服务」才生效**：

| 开关 | 默认 | 作用 |
| --- | --- | --- |
| 投屏窗口全屏 | 开 | 投屏画面自动铺满屏幕工作区 |
| 画质增强（全色域 sRGB） | 开 | macOS 默认按 limited range(16-235) 显示，画面会发灰；打开后按 0-255 全色域显示 |
| 允许 60 帧（画面更跟手） | 开 | 允许更高帧率上限（引擎默认只允许 30 帧） |
| 硬件解码（VideoToolbox） | 开 | 用系统硬件解码 H.264/HEVC，CPU 占用和延迟都更低 |
| 最低延迟（关闭时钟同步） | 关 | 关闭显示时钟同步，延迟再降一点，但画面可能出现轻微抖动 |

> 如果打开「硬件解码」后出现黑屏（个别机器的 VideoToolbox 解码异常），
> 关掉这个开关重启服务即可，其它功能不受影响。

## 四、真机实测结论（macOS 12.7.6 / Intel i5 / Retina）

在目标机器（MacBookPro13,1）上用 iPhone 实投，v1.1.2 的实测结果：

| 项目 | 实测结果 |
| --- | --- |
| **全屏** | 投屏窗口 1440×786，与屏幕可见工作区 (0,89,1440×786) **完全一致**，画面铺满 |
| **清晰度** | 画面最亮像素 = 255，**10.07% 的像素落在 236–255**（若仍是 limited range 会被压到 ≤235）→ 全色域生效；放大后图标边缘锐利、文字清晰 |
| **延迟** | 5 次毫秒级采样，差值 −27 / −33 / −50 / −71 / −143 ms，即**端到端延迟在百毫秒量级**（局域网 AirPlay 镜像的正常水平） |
| 帧率 | iPhone 端渲染 60 fps，投屏端允许 60 帧（引擎默认只有 30） |

## 五、遇到问题

- **菜单里看不到 AirMirror@xxx**：先看 App 窗口状态是否为「服务已启动，等待投屏…」；
  启动后超过 3 分钟还没出现，关掉 App 重开一次；仍然不行就看窗口日志里的红色错误行。
- **画面不够清晰**：接收端能做的已经做了（全色域 + lanczos 缩放 + 硬解）。
  但**清晰度上限由发送端决定** —— iPhone/iPad 镜像通常发的是 1080p@30fps，
  接收端无法凭空提升分辨率或码率。
- **感觉有延迟**：依次确认「允许 60 帧」和「硬件解码」是开的；
  还觉得慢就打开「最低延迟」。镜像是实时视频流，天然比有线投屏慢一点。
- **投屏画面没有铺满**：看 App 日志里的 `macOS: video window filled the screen`（成功）
  / `no video window found`（没找到窗口）/ `could not resize`（调整失败），
  对应不同原因；也可以直接把投屏窗口拖大或按 ⌃⌘F。

## 六、包里有什么

```
AirMirror-Monterey/
├── AirMirror-Monterey.app        自包含应用（约 514 MB）
│   └── Contents/
│       ├── MacOS/AirMirror         原生外壳（Objective-C）
│       ├── MacOS/uxplay            投屏引擎 UxPlay 1.74（x86_64 / macOS 12.0）
│       ├── Frameworks/GStreamer.framework   GStreamer 1.24.13 官方 universal 框架（含 x86_64）
│       └── Resources/gstreamer/registry.bin 预热的插件注册表（加速首次启动）
├── README-Monterey.md             本说明
└── source/                        本 App 完整对应源码（GPLv3 要求随附）
    ├── LICENSE                     GPLv3 全文
    ├── AirMirror-main.m           外壳源码
    ├── AirMirror-Info.plist       外壳配置
    └── UxPlay-1.74/               引擎源码（对应 upstream commit 566f346，含本项目的 macOS 改动）
```

## 七、许可

- 投屏引擎 UxPlay 采用 **GPLv3**，本 App 内含其二进制，完整对应源码见 `source/`；
  上游项目：https://github.com/FDH2/UxPlay
- GStreamer 采用 LGPL，其框架与插件由 GStreamer 官方 pkg 打包进本 App。
- 本外壳代码同样按 GPLv3 发布，许可证全文见 `source/LICENSE`。
