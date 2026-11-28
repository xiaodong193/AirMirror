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
