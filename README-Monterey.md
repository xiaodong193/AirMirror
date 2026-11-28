# AirMirror Monterey 版（Intel Mac / macOS 12+）

AirPlay 局域网投屏接收 App。**自包含，解压双击即用**，不需要装 Homebrew、命令行或任何依赖。

---

## 一、装到 Monterey 机器上

1. 把 `AirMirror-Monterey.zip` 拷到目标 Mac（AirDrop / U盘 / 局域网共享都行）。
2. 双击 zip 解压，得到 `AirMirror-Monterey` 文件夹（里面是 `AirMirror-Monterey.app`、本说明和 `source/` 源码）。
3. 把 `AirMirror-Monterey.app` 拖进「应用程序」文件夹。
4. **首次打开要右键**：右键点 App → 「打开」→ 弹窗里再点一次「打开」。
   - 原因：本 App 未做 Apple 公证、也未做开发者签名，macOS 12 的 Gatekeeper 会拦截直接双击。
   - 右键打开过一次之后，以后就能正常双击启动。

## 二、开始投屏

1. 双击启动 App。**服务会自动开始广播，不需要点任何按钮**，等窗口状态变成绿色的「服务已启动，等待投屏…」。
2. **第一次启动请等 1–2 分钟**。App 要首次扫描 250 多个 GStreamer 插件并生成插件缓存，实测冷启动约 60–70 秒；之后每次再开都是秒起。窗口里的日志会显示进度，别着急重复点。
3. iPhone / iPad：控制中心 →「屏幕镜像」→ 选 **AirMirror@Mac**。
   - 菜单里通常有两条 AirPlay 条目：一条是本 App 广播的 **AirMirror@Mac**，另一条是 macOS 自带的「你的Mac名」（例如 `xxxMacBook Air`）。**要选 AirMirror@Mac**，选到系统自带那条会连到系统自己的接收端。
   - 想改服务名：改窗口里的「服务名称」（默认 `AirMirror`）后点一次按钮重启服务，菜单里会变成新名字 + `@你的Mac名`。
   - 窗口上的按钮在运行时显示为「停止投屏服务」，点它可停止；停掉后再点一次重新启动。
4. 第一次投屏时 macOS 会弹防火墙询问，选「**允许**」。

## 三、遇到问题

- **菜单里看不到 AirMirror@Mac**：先看 App 窗口状态是否为「服务已启动，等待投屏…」；启动后超过 3 分钟还没出现，关掉 App 重开一次；仍然不行就看窗口日志里的红色错误行。
- **想固定端口**：App 每次启动会在 40000–60000 之间随机选一个空闲端口，避开系统占用；改端口需重新编译。
- **画面链路说明**：本版已验证「接收端服务能正常建立」（端口监听 + 局域网广播 + 窗口可见，且广播出去的端口与实际监听端口一致）。但「真正投屏出画面」（收流 → 解码 → 显示）这一段**尚未在真实设备上端到端跑过**，需要你用 iPhone/iPad 实投一次来确认。

## 四、包里有什么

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
    └── UxPlay-1.74/               引擎源码（对应 upstream commit 566f346）
```

## 五、许可

- 投屏引擎 UxPlay 采用 **GPLv3**，本 App 内含其二进制，完整对应源码见 `source/`；上游项目：https://github.com/FDH2/UxPlay
- GStreamer 采用 LGPL，其框架与插件由 GStreamer 官方 pkg 打包进本 App。
- 本外壳代码同样按 GPLv3 发布，许可证全文见 `source/LICENSE`。
