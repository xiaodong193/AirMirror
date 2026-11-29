# 构建笔记（踩坑与实测记录）

这份文档记录把 AirMirror 做成「Intel / macOS 12 Monterey 可直接双击用」的过程中真实踩到的坑，
每条都对应实际现象，不是推测。

## 1. Homebrew 的 x86_64 bottle 已经断供

`brew` 的 `glib` / `gobject` 等 formulae 现在只提供 arm64 标签（实测 `glib` 目录下只剩 arm64），
Intel 目标不能靠 Homebrew 装依赖。

**解决**：改用 GStreamer 官方 universal pkg：

~~~
https://gstreamer.freedesktop.org/data/pkg/osx/1.24.13/gstreamer-1.0-1.24.13-universal.pkg
sha256 = a18458c7cd61e5f2c71bb17c6eb88d54493adb964ec30dd53d96244aac537839
~~~

这个 pkg 里的 dylib **全部是 universal**（同时含 arm64 与 x86_64），且 `minos` 为 11.0，
Monterey 12 可用。用 `pkgutil --expand` + `--expand-full` 展开后，把各子包的 Payload 合并成一个
扁平的 `GStreamer.framework`（`bin/` + `lib/` + `libexec/`），再把 `lib/` 与 `libexec/` 打进 App 包。

> 注意：官方 macOS 1.x 二进制在 `/data/pkg/osx/<版本>/`，不在 `/src/gstreamer/` 下（后者只有源码 tarball）。
> 本地 pkg 的 sha256 与官方 `.sha256sum` 文件实测一致。

## 2. Homebrew 的 libplist 静态库只有 arm64

UxPlay 依赖 libplist。直接链 `/opt/homebrew/lib/libplist-2.0.a` 编 x86_64 时，
链接器报一堆 undefined symbol —— 因为那个 `.a` 是 arm64 产物。

**解决**：下载 libplist 2.8.1 源码自己编静态库：

~~~
CC="clang -arch x86_64 -mmacosx-version-min=12.0" ./configure --disable-shared --enable-static
~~~

源码来自 GitHub release（`libplist-2.8.1.tar.bz2`，sha256 已记录在 `build-monterey.sh` 里并做校验）。

## 3. Command Line Tools 的 Swift 编不出 x86_64

原外壳用 Swift 写。CLT 自带的 Swift 运行时只有 arm64 版
（`libswiftCompatibility56.a` 只有 arm64 切片），交叉编译 x86_64 失败。

**解决**：把外壳改写为 Objective-C（`main.m`），只依赖系统 Cocoa 框架：

~~~
clang -arch x86_64 -mmacosx-version-min=12.0 -fobjc-arc main.m -framework Cocoa
~~~

Swift 版源码保留在仓库里（`main.swift` + `build.sh`），用于 Apple Silicon 的 arm64 旧版。

## 4. 引擎默认链接指向 Homebrew 的 arm64 库

CMake 生成的 `link.txt` 里写死了 `/opt/homebrew/lib/libgstreamer-*.dylib` 等路径。
用 `sed` 把它们改成 `-L<framework>/lib -l<name>`、把 libplist 换成自编静态库、
把 libcrypto 换成框架内的 dylib，再手工执行改写后的 `link.txt`，最后补 rpath：

~~~
install_name_tool -add_rpath "@executable_path/../Frameworks/GStreamer.framework/lib"
~~~

框架内所有 dylib 的 install_name 本来就是 `@rpath/...`，所以只需要加一条 rpath 即可解析。

**实测坑（BSD sed）**：macOS 自带的 BSD sed **不支持** BRE 里的 `\|` 分支。
用 `sed 's#...lib\(gst[a-z]*\|glib-2.0\)...#'` 改写会**静默不替换**——
实测只命中了 libplist 和 libcrypto，GStreamer/glib 的 dylib 绝对路径原样留在链接命令里，
产物就悄悄变成「非自包含」。另外 `gst[a-z]*` 也匹配不到 `libgstreamer-1.0.dylib`
这种带 `-1.0` 的文件名。正确写法是 `sed -E` 的扩展正则 + `gst[a-z]*(-[0-9.]+)?`。

这条改写逻辑单独放在 `tools/relink-engine.sh`，并带两道闸门：

1. 链接命令里若残留框架目录以外的绝对 dylib 路径 → 打印原因并 `exit 1`；
2. 链接完成后检查 `otool -L`，若出现非 `@rpath` 依赖 → `exit 1`。

改写脚本本身用真实生成的 `link.txt` 做过端到端验证：按脚本逻辑重链出的二进制，
其依赖列表与已发布二进制**逐行一致**。

## 5. GStreamer 冷注册表 + 默认 fork 会把进程卡死

全新机器上 GStreamer 要重建插件注册表。实测中「冷注册表 + 默认 fork」会让引擎和
`gst-inspect` 停在 `U`（uninterruptible wait）状态，既不报错也不退出。

**解决**：

1. 构建时用包内 `gst-inspect-1.0` 预热一份 `registry.bin`，放进
   `Contents/Resources/gstreamer/registry.bin`；
2. 外壳启动时把它拷到一个**随机后缀**的临时路径，注入 `GST_REGISTRY` +
   `GST_REGISTRY_UPDATE=yes`；
3. 注入 `GST_REGISTRY_FORK=no`，避免 fork 子进程去扫插件；
4. 注入 `GST_PLUGIN_SYSTEM_PATH`（包内插件目录）与 `GST_PLUGIN_SCANNER`
   （包内 `libexec/gstreamer-1.0/gst-plugin-scanner`），保证只扫描包内插件。

实测：从零解压 + 清缓存后冷启动约 60–70 秒后服务就绪；之后有缓存则秒起。

## 6. uxplay 的参数与端口

- `-a on/off` **不是** uxplay 的合法参数，传了进程会秒退；
- 默认端口 7000 会被 macOS 自带的「隔空播放接收器」占用 → 外壳改为每次启动
  在 40000–60000 之间随机取一个高位端口；
- 服务名用 `-n <name>`，菜单里显示为 `@<name>@<主机名>`。

## 7. GUI 自动化在本 App 上不可行

GStreamer 的辅助窗口会污染 macOS 辅助功能树：`computer_app_state` 返回空/降级、
原生菜单调用报「target accessibility window is unavailable」、前台 HID 按键报焦点验证失败。

**解决**：窗口/服务验证改用不依赖 AX 的组合：
Quartz `CGWindowListCopyWindowInfo`（查窗口）+ `dns-sd -B/-L _airplay._tcp`（查广播与端口）
+ `lsof -nP -a -p <pid> -iTCP -sTCP:LISTEN`（查端口，注意必须带 `-a`，否则会被其他进程污染）。

## 8. 已验证 / 未验证

**已实测通过**（Apple Silicon + Rosetta 模拟 Intel 环境）：

- 冷启动后引擎进程存活、TCP 端口监听（IPv4 + IPv6）；
- mDNS `_airplay._tcp` 广播出 `AirMirror@Mac`，且 **广播出去的端口与实际监听端口一致**
  （用 `dns-sd -L` 解析比对，例：广播 51036 = `lsof` 监听 51036）；
- 窗口在屏幕上可见（Quartz 查询）；
- zip 全新解压后的二进制与磁盘产物 sha256 一致，`unzip -t` 无错误；
- 引擎二进制为 `Mach-O 64-bit executable x86_64`、`minos 12.0`。

**尚未验证**：

- 真实 Intel + macOS 12.7.6 机器上的运行（本仓库所有实测都在 Apple Silicon 上用 Rosetta 模拟）；
- 真正的投屏画面链路（收流 → 解码 → 显示）从未端到端跑过，需要真实发送端设备；
- 停止/重启按钮的完整点击周期（自动化被上述 AX 问题阻断）。

## 9. 真机反馈后的三项改进（画质 / 延迟 / 全屏）

在真实 Monterey 机器上使用后反馈：画面偏灰不够清晰、鼠标有延迟感、没有全屏。
逐条查源码后确认了成因，并做了对应改动。

### 9.1 画质：macOS 上视频是 limited range，天然发灰

UxPlay 的 `CMakeLists.txt` 里：

~~~
if( UNIX AND NOT APPLE )
  add_definitions( -DFULL_RANGE_RGB_FIX )
endif()
~~~

即 `FULL_RANGE_RGB_FIX` **只在非 Apple 平台定义**，所以 macOS 上 `srgb_fix` 默认是 false，
视频按 limited range(16-235) 显示 —— 这就是「发灰、不清晰」的直接原因。
修法：给引擎传 `-srgb`；同时把 macOS 上的 `SRGB_FIX` caps 改成不锁死像素格式
（原来的 `colorimetry=sRGB,format=RGBx` 在 macOS 上可能协商失败导致黑屏，
改成只写 `colorimetry=sRGB`，让 sink 自己协商格式）。

另外 `videoscale` 默认是 bilinear(1)，缩放时偏糊，已改成 `method=lanczos`。

### 9.2 延迟：帧率上限、软解码、时钟同步

- UxPlay 默认 `-fps 30`（`display[3]`），已改成 60；
- 默认解码器是 `decodebin`（通常落到软件解码 `avdec_h264`），
  改成 `-vd vtdec`（VideoToolbox 硬件解码，Intel 的 H.264/HEVC 硬解也走它）；
- `-vsync no` 可以关掉显示时钟同步，延迟再降一点，但可能轻微抖动，所以默认关。

### 9.3 全屏：macOS 上 `-fs` 根本不管用

踩了三个坑才做对：

1. **UxPlay 的 `-fs` 只对 Linux/Windows 的 sink 生效**：
   `uxplay.cpp` 里只在 waylandsink / vaapisink / kmssink / d3d11 / d3d12 分支里拼
   `fullscreen=true`。而 macOS 的 `osxvideosink` **根本没有 fullscreen 属性**
   （gst-inspect 确认），所以传 `-fs` 没有任何效果。
2. **`retrieve-embedded-window` 信号在 `GstOSXVideoSink` 上不存在**：
   拿不到 GstMacOSXWindow 指针，这条路走不通（glib 会报「signal name is invalid」）。
3. **`toggleFullScreen:` 会把进程打崩**：GstMacOSXWindow 不支持 macOS 原生全屏，
   调用它抛 ObjC 异常，没人接就直接 abort（实测 SIGABRT）。

**最终方案**：在 uxplay 进程内用 Objective-C 找到 GStreamer 创建的视频窗口，
把它 `setFrame:` 成主屏的 `visibleFrame`（铺满工作区，不遮菜单栏和 Dock），
见 `renderers/macos_window.m`。所有 Cocoa 调用都包在 `@try/@catch` 里，
任何异常都不会影响投屏主流程（返回 -1 即放弃）。

### 9.4 顺带踩到的 CMake 坑

顶层 `CMakeLists.txt` 里的 `add_definitions(-DGST_MACOS)` **不会传递到 renderers 子目录**
（实测 renderers 的 `flags.make` 里没有这个宏），所以判断 macOS 时要用编译期一定成立的
`__APPLE__`，不能依赖 `GST_MACOS`。

### 9.5 构建流程上的一处修正

`make` 的链接步骤会失败——因为此刻的 `link.txt` 还是 CMake 生成的原始版本，
指向 Homebrew 的 arm64 库。正确流程是：`make`（忽略链接失败，但要确认 .o 产物存在）
→ 改写 `link.txt` → 手动执行链接 → 补 rpath。`build-monterey.sh` 已按此流程调整。

## 10. 真机(Monterey 12.7.6)暴露的窗口操作坑 —— 必须在主线程改窗口

v1.1.1 在 macOS 27 上验证通过，但在**真实 Monterey 12.7.6** 上全屏功能是**完全失效**的
（macos_fill_screen 返回 -1，窗口保持原样）。逐行追踪定位到：

~~~
S1 isMainThread=0
S7 setFrame:display:NO EXC NSInternalInconsistencyException:
   "NSWindow drag regions should only be invalidated on the Main Thread!"
~~~

**原因**：UxPlay 通过 `g_timeout_add` 在 GLib 主循环线程里调用铺屏函数，
而该线程**不是 Cocoa 主线程**；AppKit 的窗口几何变更（`setFrame:`）强制要求主线程，
于是在 Monterey 上抛异常。macOS 27 上恰好没有触发这个断言，所以本地测不出来 ——
**只有真机能暴露**。

**修法**：把整个窗口操作 `dispatch_async` 到 Cocoa 主线程执行，用信号量等待结果（2 秒超时）。
修完在真机验证：

~~~
macos_fill_screen returned 1
[AFTER] frame=(0,87,1440x788)  visibleFrame=(0,87,1440x788)   # 完全铺满
~~~

**其它真机限制**（同样只在 Monterey 上暴露）：

- `toggleFullScreen:` 抛异常并把进程 abort 掉 → 不能用；
- `zoom:` 抛 `NSInternalInconsistencyException` → 不能用；
- `setFrame:display:YES` 即使在主线程也抛异常 → 一律用 `display:NO` 落定 frame。

**另一个坑**：通过 SSH 启动的 GUI 程序不在登录用户的图形会话里，窗口不会显示；
`launchctl asuser` 也报 `Could not switch to audit session ... Operation not permitted`。
真机自动化测试要取窗口截图时，得考虑这个限制。
v1.1.3: 画面按原分辨率适配 + 网线投屏诊断。

## 11. 扩展屏上画面被放大 -> 按源分辨率 1:1 显示

AirPlay 镜像发的是固定分辨率(iPhone 通常 1080x1920)。原先把窗口拉到整个屏幕(扩展屏上就是 4K),
等于把 1080p 放大 3.5 倍 —— 必然发糊, 鼠标移动时边缘还有插值抖动, 观感就是"不跟手"。

新增 fit 模式(AM_SCREEN_MODE=fit, 由外壳的"画面适配"下拉框控制):
- 目标缩放比 f = min(1, 工作区设备像素宽/源宽, 工作区设备像素高/源高)  => 只缩小, 绝不放大;
- 窗口点尺寸 = 源像素 x f / backingScaleFactor => Retina 下就是源像素 1:1;
- 居中于工作区, 四周留白。

源分辨率取自 AirPlay 流的 video_geometry.width_source/height_source,
在 video_renderer_choose_codec_and_size() 里拿到后传给 macos_fit_to_source()。

## 12. 网线连接两台电脑能不能投屏: 取决于 mDNS, 不取决于媒体流

AirPlay 分两步:
1. 发现(找接收端): mDNS 组播(Bonjour)。UxPlay 在 macOS 上用 Apple Bonjour
   (CMakeLists.txt:60 的 APPLE AND NOT USE_MDNS), 系统 mDNSResponder 会跨接口注册,
   所以有线接口上也能被发现。
2. 传输(传画面): TCP。接收端在所有接口监听, 跨网卡毫无问题, 且流量会自动优先走有线。

真正的坑: **mDNS 组播在 169.254.x.x 链路本地地址上不工作**, 而两台电脑网线直接相连时
双方拿到的正是链路本地地址 => 发送端根本发现不到本机(无线也一起失效)。

所以:
- 两台电脑都插在同一个交换机/路由器 -> 普通局域网 -> 可用;
- 一台有线一台 Wi-Fi 且同一路由器 -> 可用, 媒体流自动走有线;
- 网线对插 -> 默认不可用, 需加交换机, 或给有线口配常规网段 IP
  (sudo ifconfig en1 inet 10.0.0.2 netmask 255.255.255.0)。

为了不让人靠猜, 外壳加了网络诊断: 列出所有活动接口(区分有线/Wi-Fi, 标出链路本地),
在"关于 AirMirror…"窗口和启动日志里给出结论与解法。

实现踩坑:
- 用 SCDynamicStore 读 "Setup:/Network/Interfaces/<name>" 的 IOPathMatch 来判 Wi-Fi,
  在 SSH 会话里返回 NULL(读不到 Setup 域), 不可用;
- macOS 的 CFDictionaryGetValue 只有 2 个参数(没有 out 参数), CFStringFind 的第 3 参是 CFRange
  而不是比较标志 —— 这两个都踩过;
- 最终改用 CoreWLAN: [CWInterface interfaceWithName:name] != nil 判定 Wi-Fi, 准确可靠。

## 13. 修复真机崩溃: GstOSXVideoSinkWindow 不实现 isFullScreen

真机(Monterey 12.7.6)连续崩溃 6 次, 崩溃报告在
~/Library/Logs/DiagnosticReports/uxplay-*.ips, 每次都是启动后 58~61 秒:

~~~
主线程: _objc_terminate -> std::terminate -> abort (SIGABRT)
调用链: _dispatch_main_queue_callback  <- 我们 dispatch 到主线程的 block
~~~

两个原因叠加:

1. **`[win isFullScreen]` 这个方法 GstOSXVideoSinkWindow 根本没实现**,
   调用即抛 unrecognized selector, 而它不在 @try 内 -> 异常穿过 ObjC 边界
   -> C++ std::terminate -> 进程 abort。
   (编译器其实一直在警告 "instance method '-isFullScreen' not found", 当时没重视)
   改用 NSWindow 标准 API `styleMask & NSWindowStyleMaskFullScreen`。
2. **run_on_main_thread 超时后不撤销已排队的 block**:
   每 200ms 排一个到主线程, 主线程执行不过来就堆积, 窗口被反复 resize 压垮 GStreamer。
   加 pending 标志(上一次没执行完就跳过本次), 超时 3s -> 2s。

另外把 sink 的查找从定时回调里移出去(只在请求时找一次并缓存),
避免在 GLib 线程遍历 GStreamer 对象。

修完真机验证: 连续存活 180 秒以上不再崩溃(此前必在 60 秒内崩)。

## 14. 降低延迟: 管线里的 queue 是主要来源

UxPlay 的视频管线里有一个 `queue`, GStreamer 默认参数允许它攒
**200 帧 / 1 秒 / 10MB** —— 这就是延迟的大头。改成:

~~~
queue max-size-buffers=3 max-size-time=200000000 max-size-bytes=4000000 leaky=downstream
~~~

`leaky=downstream` = 满了丢掉最旧的帧, 延迟恒定(实时性优先, 宁可掉帧也不排队),
这是直播/投屏的标准做法。

同时把外壳的「最低延迟」开关默认改为开(传 -vsync no 关闭显示时钟同步)。
注意: EngineOptions 的默认值会被 UI 复选框覆盖, 两处都要改。

## 15. 全屏: 整屏优先 + 自动降级

用户要的「全屏」= 投屏窗口占满全部屏幕(含菜单栏与 Dock 区)。
之前只铺到工作区高度(底部留 Dock), 看着就是"窗口"。

现在的策略:
1. 先按整屏设置(frame = 屏幕全尺寸);
2. 如果窗口因此被系统隐藏(下一轮在可见窗口列表里找不到它),
   用缓存的窗口句柄把它改回工作区大小并 orderFront 重新显示;
3. 之后一直维持工作区大小(不再折腾)。

另外新增「投屏屏幕」下拉(AM_TARGET_SCREEN): 跟随窗口所在屏 / 指定第几块屏,
扩展屏场景下可以明确指定铺满哪块屏。

## 16. 花屏(乱码): leaky queue 放错位置, 丢掉了解码器的参考帧

v1.1.4 真机投屏出现画面乱码/花屏。根因是上一节把
`leaky=downstream` 的 queue 放在了**解码器之前**:

~~~
appsrc ! queue(leaky=downstream) ! parser ! decoder ! ...
~~~

丢掉的正是解码器的参考帧(I/P 帧), 解码器拿不到正确的参考 -> 直接花屏。
v1.1.3 之前没有这个现象, 正是从引入这个 queue 开始的。

正确做法 —— **丢帧只能发生在解码之后**:

~~~
appsrc ! queue(max-size-time=500ms, 不 leaky) ! parser ! decoder
        ! queue(max-size-buffers=2, leaky=downstream) ! videoconvert ! videoscale ! sink
~~~

- 解码前的 queue: 绝不能 leaky, 只限制缓冲时长; 满了会反压回 appsrc(宁可等也不丢帧)。
- 解码后的 queue: 丢的是已经解码好的旧帧, 不会花屏, 但能让显示端永远跟着最新帧走,
  这才是低延迟的正确实现。

低延迟的三个来源(按效果排序): 硬件解码 > 解码后 leaky queue > sink 关闭时钟同步。

## 17. 停止投屏时闪退: 定时器还在操作已被销毁的窗口

真机现象: 停止投屏后 uxplay 闪退。崩溃报告(uxplay-*.ips):

~~~
EXC_BAD_ACCESS (SIGSEGV)  主线程
  objc_msgSend
  -[NSWindow _verifyDefaultButtonCell:]
  -[NSWindow displayIfNeeded]
  ...
~~~

原因: 视频流断开时 GStreamer 销毁了视频窗口, 但我们的定时回调还在每 200ms 跑,
而且缓存了那个窗口的**强引用**, 于是继续去 setFrame/orderFront 一个已释放的对象,
AppKit 的显示周期回调再去访问它 -> 野指针 SIGSEGV。

三处修复:

1. 缓存改成 **__weak**: 窗口销毁后弱引用自动置 nil, 从根上避免野指针。
   (因此 macos_window.m 必须用 ARC 编译: renderers/CMakeLists.txt 里给这个文件
   加 set_source_files_properties(macos_window.m PROPERTIES COMPILE_FLAGS "-fobjc-arc"))
2. **渲染器销毁时摘掉定时器**: video_renderer_destroy() 里 g_source_remove。
3. 找不到可见窗口时直接放弃, 不再拿缓存窗口去操作。

## 18. 全屏一直退化成"窗口": 是我自己的误判

整屏设置(setFrame 成整个屏幕)之后**立刻**用 isVisible 判断"窗口是不是被隐藏了"——
但 setFrame 之后窗口还没重新布局, isVisible 会瞬时为 NO, 于是刚设成整屏就被降级回工作区高度,
结果永远只是工作区大小, 看着就是"还是窗口"。

改成: 设完不判断, 由**下一轮**来判断(下一轮如果连可见窗口都找不到, 说明整屏确实把窗口藏了,
那时才降级并 orderFront 救回来)。

另外实测确认: GStreamer 的窗口**确实不能超过工作区高度**, 超了会被隐藏。
所以主屏上想占满"全部屏幕"(含 Dock 区), 需要让 macOS 自动隐藏 Dock;
扩展屏上工作区就是整屏, 可以直接铺满。

## 19. 真正的 macOS 原生全屏(full screen)与"铺满工作区"是两回事

用户要的"全屏"是 **macOS 原生 full screen**: 窗口进入独立 Space, 盖住菜单栏与 Dock。
而之前一直在做的只是"把窗口 frame 设成工作区大小" —— 那还是窗口。

之前代码注释里写着 "toggleFullScreen 不可用", 但那是个**没验证过的结论**:
真正测过抛异常的是 `zoom:` 和 `setFrame:display:YES`, 从没测过 `toggleFullScreen:`。
补测之后发现它可以用, 于是新增 `fullscreen` 模式:

~~~
if (![win respondsToSelector:@selector(toggleFullScreen:)]) return -1;
[win toggleFullScreen:nil];
~~~

真机实测: 投屏后确实进入了独占整屏(菜单栏与 Dock 都被画面盖住)。

现在画面适配有四档:
| UI | 引擎模式 | 行为 |
| --- | --- | --- |
| macOS 原生全屏 | fullscreen | 独立 Space, 独占整屏 |
| 铺满工作区 | fill | 只占工作区(盖住菜单栏, 底部留 Dock) |
| 按原分辨率 1:1 | fit | 源像素 1:1, 最清晰, 四周留白 |
| 拉伸铺满 | stretch | 无黑边, 会变形 |

## 20. 主屏 vs 扩展屏

GStreamer 会把视频窗口**限制在工作区(visibleFrame)内**, 超过就被隐藏。所以:
- 扩展屏: 工作区就是整块屏(菜单栏与 Dock 只在主屏) -> 能铺满整屏, 源 1920x1080 遇到 1920x1080 屏正好 1:1;
- 主屏: 想占满"全部屏幕"就得让 macOS 自动隐藏 Dock(工作区 = 整屏),
  命令: defaults write com.apple.dock autohide -bool true && killall Dock
  (实测开启后 visibleFrame 从 (0,89,1440x786) 变成 (0,0,1440x875))。

## 21. 停止投屏闪退 = GStreamer 1.24 在 Monterey 上销毁 osxvideosink 窗口的 bug

对照实验: 部署一个**完全不碰窗口**的版本(AM_NO_WINDOW_ADJUST=1), 结果**照样崩**,
而且崩溃栈里没有我们的任何函数:

~~~
EXC_BAD_ACCESS (SIGSEGV)  主线程
  objc_msgSend
  -[NSWindow _verifyDefaultButtonCell:]
  -[NSWindow displayIfNeeded]
  NSDisplayCycleFlush -> CATransaction::commit
~~~

=> 是 AppKit 的显示周期回调在访问已被 GStreamer 释放的窗口, 属上游问题。

结论: 开启窗口调整**不会增加**崩溃风险(崩不崩与 setFrame 无关), 所以全屏照常开。

应对:
1. 外壳兜底: 引擎异常退出后 2 秒自动拉起(最多 5 次), 用户基本无感;
2. 根治: 升级到 GStreamer 1.26.11(官方有 1.24 之后 10 个小版本, macOS 修复都在里面),
   换框架后重编引擎再验。
   下载提示: 官方单连接只有 ~0.4MB/分, 用 10 线程 range 分块下载可快 10 倍。

---

## 22. v1.4.0 画质改进: 假 lanczos 修复(AM_PRESCALE 预缩放) + HEVC 协商配方

### 22.1 定位: 管线里的 lanczos 是空操作(实证)

v1.3.x 的 video_renderer 管线里写了 videoscale method=lanczos, 但**下游没有 capsfilter**,
GStreamer 语义下 videoscale 无目标 caps 时不缩放、原样透传。实证(本机 gst-launch -v):

~~~
videotestsrc num-buffers=5 ! video/x-raw,width=640,height=360 ! \
  videoscale method=lanczos ! videoconvert ! fakesink
# -v 输出: caps 全程 640x360 不变

... ! videoscale method=lanczos ! video/x-raw,width=1280,height=720 ! ...
# 加了 caps 后 fakesink 才收到 1280x720
~~~

真正的放大发生在 osxvideosink 的 GstGLView 用 **GL_LINEAR 双线性插值**做纹理 blit
(cross/src/osxvideo-patched/cocoawindow.m:474)。即旧版全屏放大的清晰度一直是
bilinear 水平, 此前 README 宣称的 lanczos 属误读。

### 22.2 修复: AM_PRESCALE 动态预缩放(引擎改动)

- video_renderer.c: AM_PRESCALE=1 且非 jpeg 管线时, 在 leaky queue 之后、converter 之前插入
  "videoscale method=lanczos ! capsfilter name=prescale"; video_renderer_choose_codec_and_size()
  (管线进 PAUSED 前、已知源实际宽高)用 gst_bin_get_by_name("prescale") **无条件**覆盖 caps
  ——含 NULL 清空, 防跨会话横竖屏残留旧目标。日志行:
  "*** prescale: source WxH -> lanczos target WxH"。
  ("prescale" 不含 h264/h265 子串, 不撞既有元素改名循环。)
- macos_window.m: 新增 macos_prescale_target()(main-thread 包装), 目标算法与窗口落位逻辑同源:
  fullscreen=整屏 frame; fill/auto=与 fill_screen 同式(含 am_full_ok 降级)保源比例;
  stretch=整窗不保比例; fit=跳过(1:1 本就最锐利); 缩放比 ±2% 内跳过; 输出偶数像素;
  屏幕选择与 am_target_screen 同规则(窗口未建时 -1 → 主屏)。
- 外壳 main.m: 新增开关「高质量缩放(lanczos 预缩放至屏幕像素, 全屏更锐利, CPU 更高)」,
  默认关(opt-in), 开启时注入 AM_PRESCALE=1。
- 插入点选在解码后、色彩转换前(NV12 域), 数据量约为 UYVY/RGB 域的一半。
- 会话中途旋转不重协商 prescale caps(与既有窗口调整行为一致), 重连生效。

冒烟(arm64, AM_PRESCALE=1 -d): 日志出现 AM_PRESCALE 开启行、管线串含
videoscale method=lanczos ! capsfilter name=prescale、renderer 正常初始化、端口监听正常。

### 22.3 性能实测(全部实跑, 非静态推断)

方法: gst-launch-1.0, videotestsrc 200 帧 1080p60 NV12 → 2880x1620,
完整链路 = videoscale lanczos + videoconvert sRGB 双转换 + fakesink sync=false。

| 环境 | 完整链路 | 基线(直通无缩放) |
|---|---|---|
| M4 原生 + brew GStreamer 1.28.9 | ~20.2ms/帧(~50fps) | ~2.8ms/帧 |
| Rosetta x86_64 + 包内框架 1.24.13(实际交付代码) | ~11.5ms/帧(~87fps) | ~3.9ms/帧 |

- 隔离实测: lanczos 单独 ~12.5ms/帧(M4); bilinear 几乎同价;
  bicubic/spline(method 2/3)反而更慢 ~19.6ms → 保留 lanczos。
- 方差记录: 首次冷缓存 3.97s, 复测 3 次 2.48-2.54s 为准。
- 协商证据: fakesink caps 回读 width=2880, height=1620, format=NV12。
- Rosetta 数据是最接近真机的证据口径; 真实 Intel i5 会再打折扣(估 25-40fps 量级, 未实测)。

### 22.4 发送端上限与 HEVC 配方(外壳文案依据)

- AirServer 官方文档: AirPlay H.264 镜像上限约 1080p60。
- UxPlay 1.70 发布说明: 较新 Apple 设备在请求分辨率 h>1080 且接收端声明 HEVC 时
  会发 H.265, 最高 3840x2160; 有线连接优先/可能是硬性要求。
- 机制: -s wxh@r 写入 /info 的 width/height/refreshRate(uxplay.cpp:3287-3291 → raop.c raop_set_plist)。
- 据此 v1.4.0 分辨率下拉标注 H.264 上限, 编码下拉标注「>1080p 必须选 HEVC」, 并新增画质提示 label。

### 22.5 不可行项: 锐化插件(留档)

包内 235 插件 strings 扫描、本机 brew GStreamer 1.28.9(279 插件/1542 features)
gst-inspect 全表 grep -i sharp, 均无 unsharp 等锐化元素 → 放弃, 后续可自建插件。

### 22.6 构建与产物验证(x86_64 Monterey 交付包, BUILD_RC=0)

- uxplay 与 AirMirror 均 Mach-O x86_64; 引擎二进制 strings 含 AM_PRESCALE/prescale;
  外壳二进制含「高质量缩放」UTF-16LE 文案; Info.plist CFBundleShortVersionString=1.4.0;
  osxvideosink registry 与连接信息字符串闸门均过; zip ~193MB。

### 22.7 真机未验证清单(需 iPhone/iPad + Monterey Intel i5 实测)

1. HEVC + >1080p 是否被手机实际响应: 看 /tmp/airmirror-engine.log 的
   "*** codec is h265: geometry ..." 行确认实际分辨率;
2. Intel i5 上开启高质量缩放的持续帧率与发热;
3. fill 模式首会话 am_full_ok 降级边界;
4. 高质量缩放开/关的 A/B 截图对比(同一源、同一窗口大小)。

### 22.8 真机实测（2026-11-29：iPhone → 交付版 x86_64 引擎，M4 MacBook Air + Rosetta）

方法：直接运行交付包内 x86_64 引擎（-s 2560x1440@60 -h265 -vd vtdec -srgb -vs osxvideosink，
AM_SCREEN_MODE=fullscreen），iPhone「屏幕镜像」直连 AMTest1440@Mac。三轮会话：
A=修复前二进制+预缩放开；B=修复版二进制+预缩放关（对照）；C=修复版二进制+预缩放开。
采样：ps 每 5 秒 %CPU；screencapture 截屏；引擎日志与 /tmp/airmirror-window.log。
截图存 cross/ab-screenshots/（A-旧目标496x1080 / B-预缩放关 / C-修复版预缩放开）。

1) HEVC 协商 3/3 复现 —— ①「发送端真机响应」验证通过：
   - dns-sd 读 mDNS TXT：features=0x527FFEE6,0x400（bit42 SupportsScreenMultiCodec 置位）；
   - 三轮引擎日志均为："*** codec is h265: geometry is (w,h)=(662,1440)"；
   - iPhone 确实响应 HEVC 声明并发来 H.265。发来 662x1440 而非 2560x1440，
     是发送端按手机屏幕（竖屏）决定的镜像流尺寸，属发送端行为，非接收端限制；
   - 边界说明：本次仅证明 H.265 协商成功 + 流尺寸由发送端决定；横屏及 1440p/4K 级
     更大镜像流未在实测中出现，仍属未验证。

2) 多屏 mainScreen bug：真机暴露并已修复 —— ③边界实例：
   - 测试 Mac 同时连着 1920x1080 的 AirPlay 扩展屏、光标在扩展屏上；
   - A 轮日志："prescale_target: mode=fullscreen src=662x1440 win=1920x1080@1.0x -> 496x1080 (f=0.750)"
     —— [NSScreen mainScreen] 落到扩展屏，而 GStreamer 窗口建在内建主屏 → 目标与落位不一致；
   - 修复：窗口未创建时兜底从 mainScreen 改为 screens[0]（主屏，GStreamer 建窗所在屏）；
   - C 轮日志："prescale_target: mode=fullscreen src=662x1440 win=1470x956@2.0x -> 878x1912 (f=1.328)" ✓。

3) CPU：预缩放增量成本 ≈ 0（此流尺寸下）：
   - A（开，496x1080 目标）：avg 100.0%（n=36，min 90.5 / max 104.0）
   - B（关）：avg 100.7%（n=30，p50 100.1 / max 109.8）
   - C（开，878x1912 目标）：avg 106.8%（n=30，p50 99.7，min 74.3 / max 184.2，
     尖峰 159-184 出现在会话建立与拆除阶段）
   - 口径说明：ps %CPU 为聚合值；三轮中位数均 ≈100%（约 1 核当量），开/关差异 <1 个百分点，
     无系统性差别；~1 核满载是管线基线（Rosetta x86_64 + sRGB 双转换 + GL 渲染 + vtdec），与 lanczos 无关；
     4K 级大目标的 lanczos 成本见 22.3 隔离实测（Intel i5 上的外推仍需真机，未实测）。

4) 意外发现：Retina 2x 屏上的渲染密度差异：
   - B（关）与 A（错目标）：视频只渲染在 212x461pt 区域 = C 轮的恰好 1/2 线性（1/4 面积），底部锚定；
     A 轮截图为窗口级捕获（screencapture -l 窗口id），半尺寸视频确在视频窗口内部，
     排除「窗口跑到扩展屏/别的 Space」的解释；B 轮为显示级截图，内容 bbox 与 A 完全一致，
     且与 C 轮呈严格 1:2 几何关系（底-中锚定），判定为渲染路径的结构性差异而非画面内容差异；
   - C（开且目标=窗口设备像素）：视频以 845x1845px 铺满 fit 矩形，与窗口像素 1:1，
     区域 Laplacian 方差 ≈207（B 轮同区域为黑边，不可同框对比）；
   - 机制未完全定位（疑似 GL view 对小尺寸纹理按 point-size drawable 渲染），标注未验证；
     三轮均在本机「内建 Retina + AirPlay 扩展屏」双屏环境下测得，未做单屏复现实验；
     非 Retina(scaleFactor=1) 屏按机制推断不受影响，但未实测 1x 屏；
   - 实用结论：Retina 内建屏/高分屏建议开启「高质量缩放」。

5) 剩余未验证项（更新）：
   - Intel i5 Monterey 的持续帧率与发热（②，本机 Rosetta 数据不能线性外推）；
   - 1x 非 Retina 屏上的渲染行为（推断不受影响，未实测）；
   - fill 模式 am_full_ok 降级未单独专项测试（C 轮 fullscreen 路径观察到
     find_video_window r=2 降级 + toggleFullScreen + confirmed，行为符合设计）。

## 23. 外壳生命周期的六处修复（2026-11-29）

这一轮把「引擎进程生命周期」从 AppKit 回调里抽成纯逻辑（`lifecycle.{h,m}`），
每一条都有 **A/B 实跑证据**：同一个场景、同一组参数，一边跑 v1.4.2 的旧实现，
一边跑修好的实现。旧实现那一侧的断言必须成立 —— 否则说明测试根本没在复现原缺陷。

自测：```
clang -fobjc-arc -framework Foundation -I. lifecycle.m tools/selftest-lifecycle.m -o /tmp/am-lifecycle
/tmp/am-lifecycle
```
（28 项全通过，约 9 秒；其中两轮要真的等 3 秒后的延迟任务）

| # | 缺陷 | 现象 | 修复 |
| --- | --- | --- | --- |
| D1 | 停止后被自动拉起 | `StopEngine` 从不清「服务应该运行」标志；引擎被信号杀死时退出码非 0 → 2 秒后自动重启，用户点了停止还会复活 | 重启判定收进 `AMRestartPolicy`，用户停止 / App 退出即 `noteUserStop` |
| D2 | 重启计数每次归零 | `StartEngine` 成功分支无条件 `gEngineRestartCount = 0`，自动拉起也走同一条路径 → 「第 n/5 次」永远停在 1/5，崩溃循环不收敛 | 计数只在「用户主动启动」时清零，自动拉起不清零 |
| D3 | 停旧进程误杀新引擎 | `EngineRunner.stop` 的 `dispatch_after` 3 秒后读的是可变 `self.task`；用户在 3 秒内重启服务，旧延迟任务把新引擎 SIGTERM 掉 | `AMEngineRequestStop` 捕获「当初这一个进程」 |
| D4 | `-vsync` 单位差 1000 倍 | 界面标「0.1 秒 / 0.2 秒」，引擎按**毫秒**解析 → 实际只偏移 0.1 / 0.2 毫秒，「偏稳 / 最稳」两档等于没生效 | `AMVsyncEngineArg` 把秒换算成毫秒（0.1 秒 → 100） |
| D5 | 引擎日志跨会话串扰 | stdout 缓冲挂在 runner 上复用，上一轮的半行会粘到这一轮第一行 | 每轮启动一个独立 `AMEngineLogBuffer` |
| D7 | 旧进程晚退出清空新进程引用 | `terminationHandler` 无条件 `self.task = nil`；上一轮引擎晚退出会把当前引擎的引用清掉 → 误判「引擎没在跑」并触发自动拉起 | `AMEngineHandle` 按 task 身份判定 |

### 23.1 引擎 `-vsync` 的单位：运行期实测

引擎帮助原文（`uxplay -h`）：

```
-vsync [x]Mirror mode: sync audio to video using timestamps (default)
          x is optional audio delay: millisecs, decimal, can be neg.
```

边界实测（本机 `engine/build/uxplay`，arm64）：

| 参数 | 结果 |
| --- | --- |
| `-vsync 999` | 接受，引擎正常运行 |
| `-vsync 1000` | 拒绝：`invalid -vsync 1000: requested delays must be smaller than +/- 1000 millisecs` |
| `-vsync 0.1` | 接受，但只偏移 **0.1 毫秒**（v1.4.2 外壳的传法） |

源码侧对应 `uxplay.cpp`：`int n = (int)(strtof(argv[i+1], &end) * 1000);`（毫秒 → 微秒），
再 `audio_delay_aac = n * 1000;`（→ 纳秒，直接加在 NTP 时间戳上）。
所以外壳必须传毫秒：「偏稳 / 最稳」两档要传 `100` / `200`，不是 `0.1` / `0.2`。

### 23.2 踩坑：`NSRunLoop runMode:beforeDate:` 会提前返回

自测要等 3 秒后的延迟任务，最初写成：

```objc
[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:4.5]];
```

实测**延迟任务根本没触发**：该 API 处理到任一 source 就会提前返回，
中途 NSTask 的进程回收 source 先被处理，run loop 立刻退出，3 秒还没到。
改成切片轮询到截止时间才可靠：

```objc
NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
while ([deadline timeIntervalSinceNow] > 0)
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
```

### 23.3 这次没有动的三处（实测证明无害）

| 项 | 结论 |
| --- | --- |
| `-al 0.15` | 引擎按秒解析（`strtof * SECOND_IN_USECS`），合法 |
| `CWInterface interfaceWithName:` 废弃告警 | macOS 27 上实测仍可用（en0 → YES），Wi-Fi 判定没失效 |
| `-fs` 在 macOS 上无效 | 引擎只对 wayland/vaapi/kms/d3d sink 加 fullscreen 属性，不会给 osxvideosink 加，故不会报错；全屏是本项目自己在 `macos_window.m` 里实现的 |

### 23.4 App 级 A/B 实跑（同一台机器、同一份引擎二进制、同一组参数）

对照物：用 `git show HEAD:main.m`（v1.4.2 修复前的外壳）单独编一份二进制，
装进与修复版同一个 arm64 测试包的副本里；两边跑的是**完全相同**的引擎二进制、
相同的参数（`-s 1920x1080@60 -fps 60 -srgb -vd vtdec -vs osxvideosink`）、
相同的操作序列。

| 场景 | 修复前（v1.4.2 外壳） | 修复后 |
| --- | --- | --- |
| 连杀引擎 3 次（模拟崩溃循环） | 日志每次都是「第 **1**/5 次」→ 计数永不前进，崩溃循环不收敛 | 「第 1/5 → 第 2/5 → 第 3/5 次」，计数正常前进 |
| 点「停止投屏服务」后引擎被 SIGKILL（退出码 9） | 日志「2 秒后自动重启引擎（第 1/5 次）」，**引擎复活**（新 pid 35070） | 日志「服务已停止, 不再自动拉起引擎」，**无新引擎** |
| 停止后 1 秒内点「启动投屏服务」 | 新引擎启动 1 秒后被杀（退出码 0），8 秒后**一个 uxplay 都没有** → 服务彻底停摆 | 新引擎存活（7 秒后仍在跑） |
| 界面「音画同步」选「偏稳（0.1 秒）」 | 引擎参数是 `-vsync 0.1`（= 0.1 毫秒） | 引擎参数是 `-vsync 100`（= 100 毫秒） |
| 退出 App | 无残留 uxplay | 无残留 uxplay |

复现「停止后引擎被杀」的手法：先把引擎 `kill -STOP` 冻住，再点「停止投屏服务」，
再 `kill -9`。这样引擎必然以「被信号杀死」收场（NSTask 的 `terminationStatus` = 信号号，非 0），
才会走到 v1.4.2 的自动拉起分支；正常点停止时引擎是优雅退出（码 0），两版行为一样，
看不出差别。

D4 的引擎侧证据（界面选「偏稳」后外壳实际拼出的命令行，取自 App 界面日志）：

```
[22:35:06] 引擎已启动: .../uxplay -p 54260 -n AirMirror -fs -s 1920x1080@60 -fps 60 -srgb -vd vtdec -vs osxvideosink -vsync 100
```

同一份外壳在「最低延迟」档拼出的是 `-vsync no -al 0.15`，符合预期。

## 24. v1.4.3 真机端到端投屏验证（xinjieMBP，2026-11-29）

本节记录 v1.4.3 发布后的一次**真机端到端投屏验证**（收流 → 解码 → 显示），
目的是补上此前发布说明里「真机画面链路本轮未重新验证」的空白。
所有结论都来自运行期日志与像素级比对，**没有一条是看代码推出来的**。

### 24.1 验证对象与环境

| 项 | 值（均为实测读取） |
| --- | --- |
| 接收端 | `scutil --get ComputerName` = `xinjie的MacBook Pro`，主机名 `xinjiedeMBP`，机型 `MacBookPro13,1`，macOS 12.7.6 (21H1320)，Intel |
| 发送端 | `daidai193MacBook Air`（Mac16,12） |
| 被验证的包 | GitHub Release `v1.4.3` 资产 `AirMirror-Monterey.zip`（传输后 sha256 与服务端 digest 一致） |
| 接收端安装位置 | `/Applications/AirMirror-Monterey.app`，`CFBundleShortVersionString` = `1.4.3` |
| 外壳二进制 sha256 | `6e2c0fecd05d63d3fbb44e86a3699e3f0cb6c075d1c47abef2dc118ef71a819e`（与发布资产内二进制逐字节一致） |
| 旧版留存 | `/Applications/AirMirror-Monterey-1.4.2.app.bak`（回滚用） |

### 24.2 收流与解码（接收端引擎日志原文）

```
connection request from daidai193MacBook Air (Mac16,12) with deviceID = E6:2F:42:DE:DE:76
Client identified as User-Agent: AirPlay/980.77.5
raop_rtp_mirror starting mirroring
*** codec is h264: geometry is (w,h)=(1440,900) (source); (x,y)=(0,0); (w,h)=(1440,900)
Begin streaming to GStreamer video pipeline
macOS: video window entered native full screen
```

引擎命令行（`ps` 实测）：

```
uxplay -p 42621 -n AirMirror -fs -s 1440x900@60 -fps 60 -srgb -vd vtdec -h265 -vs osxvideosink -vsync no -al 0.15
```

状态文件 `/tmp/airmirror-screen-state.txt`：`mode=fullscreen want_fit=0 src=1440x900 result=1`
窗口时序日志 `/tmp/airmirror-window.log`：

```
[23:33:34.555] fullscreen: issuing toggleFullScreen
[23:33:34.910] fullscreen: confirmed fullscreen
```

注意：界面上「视频编码」选了 H.265（命令行里确实有 `-h265`），但本次发送端仍以
**H.264** 回包（`codec is h264`）—— 与 README-Monterey 中「HEVC 需要较新的发送端」
一致。**因此本轮没有验证 HEVC 通路**，不能据此宣称 HEVC 可用。

### 24.3 显示环节：常规截图为什么抓不到

原生全屏落在**独立 Space**，SSH 会话里的 `screencapture` / `CGDisplayCreateImage`
抓到的始终是**当前 Space**（实测抓到的是另一个 Space 的桌面与壁纸），
拿不到投屏画面。这也是前几轮「显示环节取不到像素证据」的原因。

改用三层抓取（一次性脚本，未入库）：

- **源侧**：发送端 `screencapture -x -D 2` 抓 AirPlay 扩展显示器
  （1440×900，即被投出去的那块屏）；
- **窗口层**：`CGWindowListCreateImage(kCGWindowListOptionIncludingWindow)` 抓
  owner `AirMirror 投屏接收`、name `GStreamer Video Output` 的窗口（id 7205），
  尺寸 1440×900 —— 就是解码后送进 sink 的那一帧；
- **屏幕层**：`CGDisplayCreateImage` 抓接收端物理屏（2880×1800，Retina 2×），
  投屏窗口占满整屏。

### 24.4 显示环节的像素级证据

测试图（发送端 AirPlay 屏整屏显示，1440×900）：24px 洋红边框 + 四角 160px 黄块 +
中央青色块 + 黑字。源图用与抓图工具**完全相同**的分类器统计：

| 画面 | 洋红 | 黄 | 青 |
| --- | --- | --- | --- |
| 发送端 AirPlay 扩展屏（源，1440×900） | 81504 | 103041 | 51285 |
| 接收端 GStreamer 窗口（1440×900） | 81329 | 103162 | 50889 |
| 接收端物理屏（2880×1800，2× 放大） | 325242 | 411880 | 202420 |

颜色计数偏差 ≤ 0.21%（H.264 4:2:0 色度子采样在边框边缘造成的差异）；
物理屏计数约为窗口计数的 4 倍（2×2 放大），与 Retina 2× 吻合。

像素级比对（Python + numpy，**非目视**）：

| 比较 | 平均绝对差 (0–255) | Pearson r | 最大通道差 < 16 的像素占比 |
| --- | --- | --- | --- |
| 源 ↔ 接收端 GStreamer 窗口 | 2.708 | 0.9935 | 88.50% |
| 源 ↔ 接收端物理屏 | 2.744 | 0.9935 | 88.57% |
| 接收端窗口 ↔ 接收端物理屏 | 0.106 | **1.0000** | 100.00% |

第二组会话（不改动发送端画面，正常投一个真实页面）：

| 比较 | 平均绝对差 | Pearson r | <16 占比 |
| --- | --- | --- | --- |
| 源 ↔ 接收端 GStreamer 窗口 | 1.488 | 0.9993 | 99.36% |
| 接收端窗口 ↔ 接收端物理屏 | 0.197 | **1.0000** | 99.99% |

两条**结构断言**（不依赖肉眼判断）：

1. **形状**：接收端画面中心 20%×20% 区域的洋红像素 = **0**，四边 20px 带的洋红
   像素 = 67776（与源图同值）→ 洋红确实构成一圈边框，而不是随机色块；
2. **活流**：把发送端画面从「真实网页」换成测试图后，接收端两帧平均绝对差
   40.557、Pearson r = **−0.0856**（画面完全不同）→ 接收端跟随源实时变化，
   不是回放旧帧。

**结论**：发送端 AirPlay 扩展屏的像素 == 接收端物理屏幕的像素
（r = 0.9935，颜色计数一致，换画面即跟随），收流 → 解码 → 显示三段
全部拿到运行期证据。

证据图（已入库）：`docs/screenshots/v143-e2e-*.png`
（`compare` = 源 vs 接收端物理屏并排；`absdiff` = 差分图；
`receiver-physical-screen` = 接收端物理屏原图）。

### 24.5 本轮未覆盖（明确不宣称）

- HEVC / 2560×1600 / 4K 档位（本次发送端仍以 H.264 回包）；
- 长时间连续投屏、多轮「停止 / 重启」交替的稳定性；
- Windows / Android 端发送端；
- 「原生全屏」的整屏目视确认 —— 本轮以「窗口层 + 物理屏层」双向像素比对替代，
  全屏入口由引擎日志与窗口时序日志（`confirmed fullscreen`）确认。

