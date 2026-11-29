# AirMirror Monterey 版（Intel Mac / macOS 12+）

AirPlay 局域网投屏接收 App。**自包含**，解压双击即用，不需要装 Homebrew、命令行或任何依赖。

> **v1.4.0：画质上限突破 + 高质量缩放**
>
> 1. **画质上限由发送端决定，但可以往上谈**：iPhone/iPad 用 H.264 镜像最高只发约 1080p；
>    **较新的 Apple 设备在「请求分辨率 > 1080p 且接收端声明支持 HEVC」时会改发 H.265，最高 4K**
>    （上游 UxPlay 1.70 发布说明；建议有线或 5GHz Wi-Fi）。主窗口现在有「请求分辨率 / 视频编码」
>    下拉框：选 **H.265/HEVC + 2560×1440 或 3840×2160**，重连投屏后在日志
>    （`/tmp/airmirror-engine.log` 的 `*** codec is …` 行）确认发送端实际发来的分辨率。
> 2. **修复接收端"假 lanczos"**：实测发现管线里的 `videoscale method=lanczos` 因为没有下游
>    caps 一直是**空操作**，真正把 1080p 放大到 Retina 全屏的是 sink 内部的 **GL_LINEAR
>    双线性插值**——这是全屏发糊的接收端根因。新增「**高质量缩放**」开关（默认关）：
>    开启后按屏幕模式的设备像素动态设置目标尺寸，lanczos 缩放在管线内完成，sink 只做 1:1 贴图。
>    真机实测（iPhone→M4/Rosetta，662x1440 HEVC 流）：开与关的 CPU 中位数都 ≈100%（约 1 核当量，
>    属管线基线开销），开启预缩放**无系统性增量**；仅 4K 级大目标时 lanczos 才有可测成本
>    （见 docs/BUILD-NOTES.md 第 22 节）。另在 2x Retina 屏实测到一个现象：不开预缩放时视频
>    只按一半比例渲染，开启后按设备像素 1:1 铺满（三轮复现，机制未完全定位，第 22.8 节）。
>    **建议 Retina/高分屏用户开启**；老机器若掉帧可关闭。

> **v1.3.1：闪退补丁升级——直接改 GStreamer 插件（osxvideosink）**
>
> v1.3.0 的三处外围修复没能拦住闪退（真机又新增一份同样签名的报告，且崩溃瞬间
> RAOP 线程已消失 = 崩在**拆解路径**中）。v1.3.1 改为釜底抽薪：
>
> - **给 `libgstosxvideo.dylib` 打了补丁**（源码在 `cross/src/osxvideo-patched/`）：
>   拆窗时先摘掉 contentView → 移出屏幕 → close/release，然后**把窗口对象 retain 成
>   "墓碑"永不释放**——就算 AppKit 显示周期仍引用它，读到的也永远是有效对象
>   （空视图、不在屏幕上），物理上杜绝野指针。
>   代价：每次视频会话泄漏一个空 NSWindow（几 KB），会话数量有限，可接受。
> - 引擎两条拆解路径（stop 与 destroy）现在都会先把窗口收尾（退出全屏、移出屏幕）。
> - 新增窗口时序日志：`/tmp/airmirror-window.log`，用于核对全屏切换与收尾的实际顺序。
> - 冒烟已过：补丁插件正常加载（窗口创建/全屏/拆窗循环无崩溃）。
>
> **是否根治仍需真机实投验证**（崩溃报告基线：17 份，数量不变 = 没再崩）。

> **v1.3.0：针对「停止投屏/投屏过程中闪退」的三处修复**
>
> 真机崩溃报告（`~/Library/Logs/DiagnosticReports/uxplay-*.ips`）显示：
> `EXC_BAD_ACCESS @0x18`，崩在 AppKit 显示周期里：
> `NSDisplayCycleFlush → -[NSWindow displayIfNeeded] → -[NSView _oldDisplayRect…] →
> -[NSWindow _verifyDefaultButtonCell:] → objc_msgSend(野 contentView)`。
> 即 **AppKit 显示周期还在引用已被释放的窗口/视图**。
>
> 1. **认准视频窗口**：以前取「第一个可见窗口」，而全屏过渡期间 AppKit 会临时创建
>    `_NSFullScreenTransitionOverlayWindow` 等辅助窗口，同样可见；
>    现在只认 GStreamer 自己的 `GstOSXVideoSinkWindow`（或 contentView 是 `GstGLView` 的窗口）。
> 2. **不再反复发起全屏切换**：两次 `toggleFullScreen:` 之间至少隔 3 秒，
>    避免把 AppKit 的全屏过渡反复打断、让临时窗口被提前释放。
> 3. **拆管线前先把窗口收干净**：先退出原生全屏并等动画结束 → 摘掉 `contentView` → 移出屏幕，
>    之后 GStreamer 释放窗口时，显示周期就不会再拿到野指针。
>
> 另外修正了一个对照实验的漏洞：`AM_NO_WINDOW_ADJUST=1` 以前只在「铺满」分支生效、
> 全屏分支漏掉了，所以之前「完全不碰窗口仍然闪退」的结论其实不成立——
> 那次实验里程序一直在切全屏。
>
> **这版是否彻底消除闪退，需要你在目标机上实测几轮投屏来确认**（本机无法自动发起 AirPlay 投屏）。
> 复现/自检工具见源码目录 `tools/gst-teardown-test.m`。

---

## 一、装到 Monterey 机器上

1. 把 `AirMirror-Monterey.zip` 拷贝到目标 Mac（AirDrop / U盘 / 局域网共享都行）。
2. 双击 zip 解压，得到 `AirMirror-Monterey` 文件夹（里面有 `AirMirror-Monterey.app` 和本说明）。
3. 把 `AirMirror-Monterey.app` 拖进「应用程序」文件夹。
4. **首次打开要右键**：右键点 App →「打开」→ 弹窗里再点一次「打开」。
   - 原因：本 App 未做 Apple 公证、也未做开发者签名，macOS 12 的 Gatekeeper 会拦截直接双击。
   - 右键打开过一次之后，以后就能正常双击启动。

## 二、开始投屏

1. 双击启动 App。**服务会自动开始广播，不需要点任何按钮**，
   等窗口状态变成绿色的「服务已启动，等待投屏…」。
   - 手机连上后，这一行会变成**蓝色**的「投屏中：<设备名>（<型号>） · <手机IP> · <分辨率>」，
     下面还会多出「设备 / 地址 / 画面 / 时长」四行连接信息；手机断开后自动退回「等待投屏…」。
2. **第一次启动请等 1–2 分钟**（首次要扫描 250 多个 GStreamer 插件并生成插件缓存）；之后秒起。
3. iPhone / iPad：控制中心 →「屏幕镜像」→ 选 **AirMirror@<你的Mac名>**。
   - 广播名规则是 `<服务名>@<主机名>`，那台 Mac 上它叫 **AirMirror@xinjiedeMBP**。
   - 菜单里另一条（名字就是你的 Mac 名，如 `xinjie的MacBook Pro`）是 macOS 自带的接收器，**不要选**。
4. 第一次投屏时 macOS 会弹防火墙询问，选「**允许**」。
5. 投屏画面会自动进入 **macOS 原生全屏**（独立 Space，盖住菜单栏与 Dock）。
   按 **⌃⌘F** 或 **Esc** 可退出全屏回到窗口。

## 三、画面适配（四档）

主窗口「画面适配」下拉框，**改完需要点一次「停止投屏服务 / 启动投屏服务」才生效**：

| 档位 | 行为 | 适用 |
| --- | --- | --- |
| **macOS 原生全屏**（默认） | 独立 Space 独占整屏，盖住菜单栏和 Dock | 想大画面、像本机全屏 |
| 铺满工作区 | 只占工作区（盖住菜单栏，底部留 Dock 位置） | 不想切 Space |
| 按原分辨率 1:1 | 源像素 1:1 显示，**绝不放大**，最锐利，四周留白 | 追求清晰度 |
| 拉伸铺满 | 填满无黑边，但会变形 | 比例接近时可用 |

另有「**投屏屏幕**」下拉：跟随窗口所在屏 / 指定第几块屏。**扩展屏请在这里选对应那块屏**，
扩展屏的工作区就是整块屏，能真正铺满。

> 想让**主屏**也占满"全部屏幕"（含 Dock 区）：开启系统的「自动隐藏程序坞」即可。
> 命令：`defaults write com.apple.dock autohide -bool true && killall Dock`
> 开启后工作区等于整屏，窗口就能铺满。

## 四、画质 / 延迟选项

| 选项 | 默认 | 作用 |
| --- | --- | --- |
| 请求分辨率 | 1920×1080 | 上报给发送端的显示能力。**H.264 镜像上限约 1080p**；选 1440p/4K 必须配合 HEVC，较新设备才会响应 |
| 请求帧率 | 60 | 4K 建议降到 30，负载小得多 |
| 视频编码 | H.264 | 选 **H.265/HEVC** 后同带宽更清晰，且是 >1080p 的前提（需较新 iPhone/iPad） |
| 画质增强（全色域 sRGB） | 开 | macOS 默认按 limited range(16-235) 显示，画面发灰；打开后按 0-255 全色域显示 |
| 硬件解码（VideoToolbox） | 开 | 系统硬件解码 H.264/HEVC，CPU 与延迟都更低 |
| **高质量缩放（v1.4.0 新增）** | 关 | 管线内 lanczos 预缩放至屏幕设备像素，取代 sink 的双线性放大，**全屏/铺满模式明显更锐利**；CPU 更高，老机器 60fps 源可能掉帧 |
| 音画同步 | 最低延迟 | 关闭时钟同步延迟最低；画面抖动时改「标准/偏稳/最稳」 |

> 开「硬件解码」后若黑屏（个别机器 VideoToolbox 异常），关掉它重启服务即可。
> 所有选项改完都要点一次「停止投屏服务 / 启动投屏服务」才生效。

## 五、实测数据（macOS 12.7.6 / Intel i5 / Retina）

| 项目 | 实测结果 |
| --- | --- |
| 全屏 | 已进入 macOS 原生全屏（独立 Space，独占整屏） |
| 清晰度 | 最亮像素 255，10.07% 像素落在 236–255（limited range 会压到 ≤235）→ 全色域生效；放大后边缘锐利 |
| 延迟 | 同源 5 次采样中位 ~44 ms（改动前 ~50 ms）→ 接收端已到极限，剩余延迟来自发送端 AirPlay 镜像本身 |
| 帧率 | 发送端渲染 60 fps，接收端已放开 60 帧上限 |

## 六、遇到问题

- **菜单里看不到 AirMirror@xxx**：确认窗口状态是「服务已启动，等待投屏…」；超过 3 分钟没出现就关掉 App 重开；仍不行看日志里的红色错误行。
- **想知道外壳到底看到了什么**：引擎日志会同步落在 \`/tmp/airmirror-engine.log\`，
  投屏一轮之后执行 \`grep -E "connection request from|starting mirroring|closed by client" /tmp/airmirror-engine.log\`
  就能看到设备名、型号、投屏开始/断开的时间点。
- **停止投屏时引擎闪退**：这是 GStreamer 在 macOS 12 上销毁视频窗口的已知问题（非本 App 逻辑）。本 App 已内置兜底——引擎异常退出后 **2 秒自动重新拉起**，日志里会写「引擎已退出」+「2 秒后自动重启引擎」，投屏服务不中断。
- **画面不够清晰**：按收益从大到小试——
  1. **要更多真像素**（收益最大）：「视频编码」选 H.265/HEVC，「请求分辨率」选 2560×1440 或
     3840×2160（4K 建议把帧率降到 30），重启服务后重新投屏。较新的 iPhone/iPad 才会响应
     >1080p 请求；是否生效看 `/tmp/airmirror-engine.log` 里 `*** codec is h265: geometry …` 的
     实际分辨率。**网线连接成功率明显更高**（上游实测无线可能被拒）。
  2. **同样的像素显示更锐**：开「高质量缩放」（v1.4.0），全屏/铺满模式下 lanczos 取代双线性放大。
  3. **绝不放大的显示方式**：「画面适配」选「按原分辨率 1:1」，每个源像素对应一个屏幕像素。
  4. 网络差时发送端会压码率：优先 5GHz Wi-Fi 或两台机器都走有线。
- **感觉有延迟**：镜像是实时视频流，天然比有线投屏慢一点；已开 60 帧 + 硬解 + 可选关闭时钟同步。

## 七、包里有什么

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
    └── UxPlay-1.74/               引擎源码（upstream commit 566f346 + 本项目的 macOS 改动）
```

## 八、许可

- 投屏引擎 UxPlay 采用 **GPLv3**，本 App 内含其二进制，完整对应源码见 `source/`；
  上游项目：https://github.com/FDH2/UxPlay
- GStreamer 采用 LGPL，其框架与插件由 GStreamer 官方 pkg 打包进本 App。
- 本外壳代码同样按 GPLv3 发布，许可证全文见 `source/LICENSE`。
