//  AirMirror —— 局域网 AirPlay 屏幕镜像接收端（macOS App 外壳）
//  架构说明：
//    · 本程序只负责「窗口界面 + 菜单栏控制 + 引擎进程管理」；
//    · AirPlay 协议收流、解码与投屏画面窗口由本机安装的 UxPlay 引擎完成；
//    · UxPlay 引擎为 GPLv3 开源软件（github.com/FDH2/UxPlay），
//      本 App 打包了其编译产物，依 GPL v3 提供源码获取说明（见 README.md）。

import Cocoa

// MARK: - 工具函数

func nowStamp() -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f.string(from: Date())
}

// 解析 UxPlay 引擎路径：环境变量 > Homebrew 常见位置 > PATH
func resolveEnginePath() -> String? {
    let fm = FileManager.default
    if let env = ProcessInfo.processInfo.environment["AIRMIRROR_ENGINE"],
       fm.isExecutableFile(atPath: env) {
        return env
    }
    // App 包内自带的引擎（首选）
    if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent().path {
        let p = exeDir + "/uxplay"
        if fm.isExecutableFile(atPath: p) { return p }
    }
    for c in ["/opt/homebrew/bin/uxplay", "/usr/local/bin/uxplay"] where fm.isExecutableFile(atPath: c) {
        return c
    }
    if let pathVar = ProcessInfo.processInfo.environment["PATH"] {
        for dir in pathVar.split(separator: ":") {
            let p = String(dir) + "/uxplay"
            if fm.isExecutableFile(atPath: p) { return p }
        }
    }
    return nil
}

// MARK: - 状态

enum ServiceStatus {
    case idle, running, error
}

// MARK: - UxPlay 引擎进程管理

final class EngineRunner: NSObject {
    let binaryPath: String
    private(set) var process: Process?
    var onLog: ((String) -> Void)?   // 主线程回调
    var onExit: ((Int32) -> Void)?   // 主线程回调

    init(binaryPath: String) {
        self.binaryPath = binaryPath
    }

    var isRunning: Bool { process?.isRunning ?? false }

    @discardableResult
    func start(serverName: String?) -> Bool {
        if let pr = process, pr.isRunning { return false }

        // 清理残留的同名引擎进程（上次异常退出可能占用 AirPlay 端口）
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-x", "uxplay"]
        let out = Pipe()
        pgrep.standardOutput = out
        pgrep.standardError = FileHandle.nullDevice
        if (try? pgrep.run()) != nil {
            pgrep.waitUntilExit()
            let d = out.fileHandleForReading.readDataToEndOfFile()
            let lines = (String(data: d, encoding: .utf8) ?? "")
                .split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            let pids = lines.compactMap { Int32($0) }
            if !pids.isEmpty {
                for pid in pids { kill(pid, SIGTERM) }
                onLog?("[\(nowStamp())] 已清理残留引擎进程：" + pids.map { String($0) }.joined(separator: ", "))
                usleep(800_000)  // 等待端口释放
            }
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: binaryPath)
        // 随机高位端口，避开 macOS 系统自带「隔空播放接收器」占用的 7000 端口
        let port = Int.random(in: 40000...60000)
        var args: [String] = ["-p", String(port)]
        if let n = serverName, !n.isEmpty { args += ["-n", n] }
        p.arguments = args

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.process = nil
                self.onExit?(proc.terminationStatus)
            }
        }
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            guard let self = self, let s = String(data: d, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                self.onLog?(s)
            }
        }
        // 注入 Homebrew 运行环境：GStreamer/glib 的动态库与插件扫描器
        // 都在 /opt/homebrew 下，GUI 启动的 App 默认 PATH 里没有它们
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:" + (env["PATH"] ?? "/usr/bin:/bin")
        env["DYLD_LIBRARY_PATH"] = "/opt/homebrew/lib"
        env["GST_PLUGIN_SCANNER"] = "/opt/homebrew/libexec/gstreamer-1.0/gst-plugin-scanner"
        env["GST_PLUGIN_SYSTEM_PATH"] = "/opt/homebrew/lib/gstreamer-1.0"
        env["GI_TYPELIB_PATH"] = "/opt/homebrew/lib/girepository-1.0"
        p.environment = env

        do {
            try p.run()
        } catch {
            process = nil
            onLog?("[\(nowStamp())] 引擎启动失败：" + error.localizedDescription)
            return false
        }
        process = p
        onLog?("[\(nowStamp())] 引擎已启动：" + binaryPath + " " + args.joined(separator: " "))
        return true
    }

    func stop() {
        guard let p = process, p.isRunning else {
            process = nil
            return
        }
        p.interrupt()  // SIGINT：UxPlay 收到后会优雅关闭
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak p] in
            if let p = p, p.isRunning { p.terminate() }
        }
    }
}

// MARK: - App 委托与界面

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var engine: EngineRunner?

    private var statusDot: NSTextField!
    private var statusText: NSTextField!
    private var nameField: NSTextField!
    private var logView: NSTextView!
    private var startButton: NSButton!

    private var menuToggleTitle: String {
        (engine?.isRunning == true) ? "停止投屏服务" : "启动投屏服务"
    }

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildUI()
        buildStatusItem()
        showMainWindow()
        if resolveEnginePath() != nil {
            startEngine()   // 类 AirServer 体验：启动即开始广播服务
        } else {
            setStatus(.error, "未找到 UxPlay 引擎")
            appendLog("[\(nowStamp())] 未找到 UxPlay 引擎，请先在终端运行：brew install uxplay")
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine?.stop()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: 界面搭建

    private func buildUI() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 540),
                           styleMask: [.titled, .closable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "AirMirror 投屏接收"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.contentMinSize = NSSize(width: 420, height: 480)

        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.distribution = .fill
        content.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        win.contentView = content

        // 状态行
        statusDot = NSTextField(labelWithString: "●")
        statusDot.font = NSFont.systemFont(ofSize: 14, weight: .bold)
        statusText = NSTextField(labelWithString: "正在初始化…")
        statusText.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        let statusRow = NSStackView(views: [statusDot, statusText])
        statusRow.orientation = .horizontal
        statusRow.spacing = 8

        // 使用提示
        let tip = NSTextField(wrappingLabelWithString: "使用方法：在 iPhone / iPad / 另一台 Mac 上打开「控制中心 → 屏幕镜像」，选择本机名称即可开始投屏；投屏画面会以独立窗口显示。设备需与本机在同一 Wi-Fi。")
        tip.font = NSFont.systemFont(ofSize: 11)
        tip.textColor = .secondaryLabelColor
        tip.preferredMaxLayoutWidth = 440

        // 分隔线
        let sep1 = NSBox()
        sep1.boxType = .separator
        let sep2 = NSBox()
        sep2.boxType = .separator

        // 配置区：服务名称
        let nameLabel = NSTextField(labelWithString: "服务名称：")
        nameLabel.font = NSFont.systemFont(ofSize: 12)
        nameField = NSTextField(string: "AirMirror")
        nameField.placeholderString = "留空 = 使用本机名称"
        nameField.font = NSFont.systemFont(ofSize: 12)
        nameField.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let nameRow = NSStackView(views: [nameLabel, nameField])
        nameRow.orientation = .horizontal
        nameRow.spacing = 8

        // 日志区
        let logLabel = NSTextField(labelWithString: "运行日志")
        logLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let tv = NSTextView()
        tv.isEditable = false
        tv.autoresizingMask = [.width]
        tv.isVerticallyResizable = true
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        scroll.documentView = tv
        logView = tv
        scroll.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true

        // 启动/停止按钮
        startButton = NSButton(title: "启动投屏服务", target: self, action: #selector(toggleEngine))
        startButton.bezelStyle = .rounded
        startButton.controlSize = .large
        startButton.keyEquivalent = "\r"
        startButton.widthAnchor.constraint(equalToConstant: 200).isActive = true

        // 组装
        content.addArrangedSubview(statusRow)
        content.addArrangedSubview(tip)
        content.addArrangedSubview(sep1)
        content.addArrangedSubview(nameRow)
        content.addArrangedSubview(sep2)
        content.addArrangedSubview(logLabel)
        content.addArrangedSubview(scroll)
        content.addArrangedSubview(startButton)

        // 让提示、分隔线、日志区占满整行宽度
        for v in [tip, sep1, sep2, scroll] as [NSView] {
            v.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -36).isActive = true
        }

        window = win
        appendLog("[--:--:--] 提示：首次投屏时 macOS 可能弹出防火墙询问，请选择「允许」。")
        appendLog("[--:--:--] 投屏画面将以独立窗口显示，断开后可关闭该窗口。")
    }

    private func showMainWindow() {
        guard let win = window else { return }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: 状态显示

    private func setStatus(_ s: ServiceStatus, _ text: String) {
        switch s {
        case .running: statusDot.textColor = .systemGreen
        case .idle:    statusDot.textColor = .systemGray
        case .error:   statusDot.textColor = .systemRed
        }
        statusText.stringValue = text
    }

    private func appendLog(_ raw: String) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        let attr = NSAttributedString(
            string: s + "\n",
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        logView.textStorage?.append(attr)
        logView.scrollToEndOfDocument(nil)
    }

    // MARK: 引擎控制

    private func startEngine() {
        guard let bin = resolveEnginePath() else {
            setStatus(.error, "未找到 UxPlay 引擎")
            appendLog("[\(nowStamp())] 未找到 UxPlay 引擎，请先在终端运行：brew install uxplay")
            return
        }
        if engine == nil {
            engine = EngineRunner(binaryPath: bin)
        }
        engine?.onLog = { [weak self] s in self?.appendLog(s) }
        engine?.onExit = { [weak self] code in
            guard let self = self else { return }
            self.appendLog("[\(nowStamp())] 引擎已退出（退出码 " + String(code) + "）")
            self.setStatus(.idle, "服务未运行")
            self.startButton.title = "启动投屏服务"
            self.refreshStatusItem()
        }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let ok = engine!.start(serverName: name.isEmpty ? nil : name)
        if ok {
            setStatus(.running, "服务已启动，等待投屏…")
            startButton.title = "停止投屏服务"
        } else {
            setStatus(.error, "服务启动失败，请查看运行日志")
        }
        refreshStatusItem()
    }

    private func stopEngine() {
        engine?.stop()
        setStatus(.idle, "正在停止…")
        startButton.title = "启动投屏服务"
        refreshStatusItem()
    }

    @objc private func toggleEngine() {
        if engine?.isRunning == true { stopEngine() } else { startEngine() }
    }

    // MARK: 菜单栏

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "投屏"
        let menu = NSMenu()
        menu.addItem(withTitle: "显示主窗口", action: #selector(showMainWindowAction), keyEquivalent: "")
        let toggleItem = NSMenuItem(title: menuToggleTitle, action: #selector(toggleEngine), keyEquivalent: "")
        toggleItem.identifier = NSUserInterfaceItemIdentifier("toggle")
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 AirMirror", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    private func refreshStatusItem() {
        guard let menu = statusItem?.menu else { return }
        for it in menu.items where it.identifier == NSUserInterfaceItemIdentifier("toggle") {
            it.title = menuToggleTitle
        }
    }

    @objc private func showMainWindowAction() { showMainWindow() }
}

// MARK: - 程序入口

let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.regular)
app.run()
