/*  AirMirror —— 局域网 AirPlay 屏幕镜像接收端（macOS App 外壳, Objective-C 版）
    与 Swift 版功能一致; ObjC 无 Swift 运行时依赖,可交叉编译 x86_64 (macOS 12) */
#import <Cocoa/Cocoa.h>
#include <CoreWLAN/CoreWLAN.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <sys/socket.h>

static NSString *NowStamp(void) {
    static NSDateFormatter *f = nil;
    if (!f) { f = [[NSDateFormatter alloc] init]; f.dateFormat = @"HH:mm:ss"; }
    return [f stringFromDate:[NSDate date]];
}

static NSString *ResolveEnginePath(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *p = [[NSBundle mainBundle] executablePath];
    NSString *bundled = [[p stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"uxplay"];
    if ([fm isExecutableFileAtPath:bundled]) return bundled;
    for (NSString *c in @[@"/opt/homebrew/bin/uxplay", @"/usr/local/bin/uxplay"]) {
        if ([fm isExecutableFileAtPath:c]) return c;
    }
    return nil;
}

/* 网络诊断: 列出活跃接口并判断 AirPlay 发现(Bonjour 组播)是否可用。
   关键事实: AirPlay 的媒体流走 TCP, 跨接口没问题; 但"发现"这一步靠 mDNS 组播,
   而 macOS 的 Bonjour 在 169.254.x.x 链路本地地址上不工作 —— 两台电脑用网线
   直接相连时双方拿到的就是链路本地地址, 于是发送端根本发现不到本机。
   所以要让用户看清自己属于哪种情况。 */

/* 用 CoreWLAN 判断某接口是否为 Wi-Fi。
   (SCDynamicStore 在 SSH 会话里读不到 Setup 域, 不可用; CoreWLAN 可用) */
static BOOL AMIsWifiInterface(NSString *name) {
    return [CWInterface interfaceWithName:name] != nil;
}

static NSString *NetworkSummary(void) {
    NSMutableArray *lines = [NSMutableArray array];
    NSMutableArray *wiredIf = [NSMutableArray array];
    BOOL hasLinkLocalWired = NO;
    BOOL hasNormalWired = NO;

    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) == 0) {
        for (struct ifaddrs *ifa = list; ifa; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
            if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK)) continue;
            char buf[INET_ADDRSTRLEN];
            memset(buf, 0, sizeof(buf));
            struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
            if (!inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) continue;
            NSString *name = [NSString stringWithUTF8String:ifa->ifa_name] ?: @"?";
            NSString *addr = [NSString stringWithUTF8String:buf] ?: @"?";
            BOOL linkLocal = [addr hasPrefix:@"169.254."];
            BOOL isWifi = AMIsWifiInterface(name);
            BOOL isWired = (!isWifi && ([name hasPrefix:@"en"] || [name hasPrefix:@"bridge"]));
            if (isWired) {
                [wiredIf addObject:name];
                if (linkLocal) hasLinkLocalWired = YES; else hasNormalWired = YES;
            }
            [lines addObject:[NSString stringWithFormat:@"%@ %@ %@%@",
                name, addr, isWifi ? @"Wi-Fi" : (isWired ? @"有线" : @"其它"),
                linkLocal ? @" (链路本地)" : @""]];
        }
        freeifaddrs(list);
    }

    NSMutableString *out = [NSMutableString string];
    if (lines.count == 0) {
        [out appendString:@"未检测到可用网络接口"];
        return out;
    }
    [out appendString:[lines componentsJoinedByString:@"\n"]];

    if (hasLinkLocalWired) {
        [out appendString:@"\n\n⚠️ 有线接口使用链路本地地址(169.254.x.x)"];
        [out appendString:@"\n这是「网线直连两台电脑」的典型状态: 该地址下 mDNS 组播不工作,"];
        [out appendString:@"\nAirPlay 发送端会发现不到本机, 无线投屏也会受影响。"];
        [out appendString:@"\n解决办法: ① 用交换机/路由器把两台电脑接在同一网段(推荐);"];
        [out appendString:@"\n② 或给有线口配一个常规网段 IP(终端执行):"];
        [out appendString:[NSString stringWithFormat:@"\n   sudo ifconfig %@ inet 10.0.0.2 netmask 255.255.255.0",
            [wiredIf firstObject] ?: @"en1"]];
    } else if (hasNormalWired) {
        [out appendString:@"\n\n✅ 有线接口已就绪: 两台电脑用网线接在同一个交换机/路由器上即可投屏,"];
        [out appendString:@"\nBonjour 会在所有接口广播, 发送端可发现本机。"];
    } else {
        [out appendString:@"\n\nℹ️ 未检测到有线网卡。网线连接两台电脑时, 本机需要有活动的有线接口。"];
    }
    return out;
}

/* 引擎参数配置(对应 UxPlay 命令行选项) */
@interface EngineOptions : NSObject
@property (nonatomic, copy) NSString *serverName;
@property (nonatomic, copy) NSString *screenMode;  /* fill=铺满整屏 fit=1:1原分辨率 stretch=拉伸铺满 auto=自动 */
@property (nonatomic) NSInteger targetScreen;  /* 投到哪块屏: -1=跟随窗口, 0=主屏, 1=第二块... */
@property (nonatomic) BOOL srgb;        /* -srgb      全色域 0-255, 画面不发灰 */
@property (nonatomic) BOOL highFps;     /* -fps 60    允许更高帧率, 更跟手 */
@property (nonatomic) BOOL hwDecode;    /* -vd vtdec  VideoToolbox 硬件解码 */
@property (nonatomic) BOOL lowLatency;  /* -vsync no  关闭时钟同步, 延迟更低 */
@end

@implementation EngineOptions
- (instancetype)init {
    if ((self = [super init])) {
        _serverName = @"AirMirror";
        _screenMode = @"fill";
        _targetScreen = -1;
        _srgb = YES;
        _highFps = YES;
        _hwDecode = YES;
        _lowLatency = YES;  /* 默认开: 投屏要跟手; 画面偶尔轻微抖动可关掉 */
    }
    return self;
}
@end

@interface EngineRunner : NSObject
@property (nonatomic, copy) NSString *binaryPath;
@property (nonatomic, strong) NSTask *task;
@property (nonatomic, copy) void (^onLog)(NSString *);
@property (nonatomic, copy) void (^onExit)(int);
- (BOOL)isRunning;
- (BOOL)startWithOptions:(EngineOptions *)opt;
- (void)stop;
@end

@implementation EngineRunner
- (BOOL)isRunning { return self.task != nil && self.task.isRunning; }

- (BOOL)startWithOptions:(EngineOptions *)opt {
    if (self.isRunning) return NO;
    // 清理残留引擎进程
    NSTask *pg = [[NSTask alloc] init];
    pg.launchPath = @"/usr/bin/pgrep"; pg.arguments = @[@"-x", @"uxplay"];
    NSPipe *po = [NSPipe pipe]; pg.standardOutput = po; pg.standardError = [NSFileHandle fileHandleWithNullDevice];
    @try { [pg launch]; [pg waitUntilExit]; } @catch (NSException *e) {}
    NSData *d = [[po fileHandleForReading] readDataToEndOfFile];
    NSString *out = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
    NSMutableArray *pids = [NSMutableArray array];
    for (NSString *line in [out componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (t.length) [pids addObject:t];
    }
    if (pids.count) {
        for (NSString *pidS in pids) {
            NSTask *k = [[NSTask alloc] init];
            k.launchPath = @"/bin/kill"; k.arguments = @[@"-TERM", pidS];
            @try { [k launch]; [k waitUntilExit]; } @catch (NSException *e) {}
        }
        if (self.onLog) self.onLog([NSString stringWithFormat:@"[%@] 已清理残留引擎进程: %@", NowStamp(), [pids componentsJoinedByString:@", "]]);
        [NSThread sleepForTimeInterval:0.8];
    }
    int port = 40000 + arc4random_uniform(20001);
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = self.binaryPath;
    NSMutableArray *args = [NSMutableArray arrayWithObjects:@"-p", [NSString stringWithFormat:@"%d", port], nil];
    if (opt.serverName.length) [args addObjectsFromArray:@[@"-n", opt.serverName]];
    /* 两种画面模式都需要引擎在收到视频后自动调整窗口 */
    [args addObject:@"-fs"];
    if (opt.srgb) [args addObject:@"-srgb"];
    if (opt.highFps) [args addObjectsFromArray:@[@"-fps", @"60"]];
    if (opt.hwDecode) [args addObjectsFromArray:@[@"-vd", @"vtdec"]];
    if (opt.lowLatency) [args addObjectsFromArray:@[@"-vsync", @"no"]];
    t.arguments = args;
    // 注入环境:引擎依赖与 App 同目录的 GStreamer.framework
    NSMutableDictionary *env = [[[NSProcessInfo processInfo] environment] mutableCopy];
    NSString *fwLib = [[[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Contents/Frameworks/GStreamer.framework"] stringByAppendingPathComponent:@"lib"];
    NSString *fwScanner = [[[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Contents/Frameworks/GStreamer.framework"] stringByAppendingPathComponent:@"libexec/gstreamer-1.0/gst-plugin-scanner"];
    NSString *fwPlugins = [[fwLib stringByAppendingPathComponent:@"gstreamer-1.0"] stringByAppendingString:@""];
    NSString *homebrewLib = @"/opt/homebrew/lib";
    env[@"PATH"] = [NSString stringWithFormat:@"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:%@", env[@"PATH"] ?: @""];
    /* 画面模式: fit = 按源分辨率 1:1 显示(不放大), fill = 铺满屏幕 */
    env[@"AM_SCREEN_MODE"] = opt.screenMode.length ? opt.screenMode : @"fill";
    env[@"AM_STATE_FILE"] = @"/tmp/airmirror-screen-state.txt";
    env[@"AM_TARGET_SCREEN"] = [NSString stringWithFormat:@"%ld", (long)opt.targetScreen];
    /* 对照实验: 默认不调整投屏窗口尺寸(反复 setFrame 会让 AppKit 的显示周期
       引用窗口, 视频流断开窗口被释放后就会 EXC_BAD_ACCESS)。确认为安全后再放开。 */
    /* 对照实验结论: 停止投屏时闪退与是否调整窗口无关(不碰窗口也崩),
       所以窗口调整可以正常开, 全屏功能不受影响。 */
    env[@"AM_NO_WINDOW_ADJUST"] = @"0";
    env[@"GST_PLUGIN_SCANNER"] = fwScanner;
    env[@"GST_PLUGIN_SYSTEM_PATH"] = [[fwLib stringByAppendingPathComponent:@"gstreamer-1.0"] stringByAppendingString:@""];
    // 包内只读 registry 副本拷到临时目录(GStreamer 会重建校验),禁 fork 避免冷启动卡死
    NSString *resReg = [[NSBundle mainBundle] pathForResource:@"registry" ofType:@"bin" inDirectory:@"gstreamer"];
    if (resReg) {
        NSString *dst = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"airmirror-gst-registry-%u.bin", arc4random()]];
        NSFileManager *fm2 = [NSFileManager defaultManager];
        NSError *ce = nil;
        if ([fm2 copyItemAtPath:resReg toPath:dst error:&ce]) {
            env[@"GST_REGISTRY"] = dst;
            env[@"GST_REGISTRY_UPDATE"] = @"yes";
        }
    }
    env[@"GST_REGISTRY_FORK"] = @"no";
    env[@"GIO_MODULE_DIR"] = @"/tmp/emptygio-airmirror";
    [[NSFileManager defaultManager] createDirectoryAtPath:@"/tmp/emptygio-airmirror" withIntermediateDirectories:YES attributes:nil error:nil];
    t.environment = env;
    NSPipe *pipe = [NSPipe pipe];
    t.standardOutput = pipe; t.standardError = pipe;
    __weak typeof(self) wself = self;
    t.terminationHandler = ^(NSTask *task) {
        __strong typeof(wself) s = wself;
        if (!s) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            s.task = nil;
            if (s.onExit) s.onExit(task.terminationStatus);
        });
    };
    [[pipe fileHandleForReading] setReadabilityHandler:^(NSFileHandle *h) {
        __strong typeof(wself) s = wself;
        NSData *dd = [h availableData];
        if (!dd.length) { [h setReadabilityHandler:nil]; return; }
        NSString *line = [[NSString alloc] initWithData:dd encoding:NSUTF8StringEncoding];
        if (s && line && s.onLog) dispatch_async(dispatch_get_main_queue(), ^{ s.onLog(line); });
    }];
    @try { [t launch]; } @catch (NSException *e) {
        if (self.onLog) self.onLog([NSString stringWithFormat:@"[%@] 引擎启动失败: %@", NowStamp(), e.reason]);
        return NO;
    }
    self.task = t;
    if (self.onLog) self.onLog([NSString stringWithFormat:@"[%@] 引擎已启动: %@ %@", NowStamp(), self.binaryPath, [args componentsJoinedByString:@" "]]);
    return YES;
}

- (void)stop {
    if (!self.task || !self.task.isRunning) { self.task = nil; return; }
    [self.task interrupt];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.task && self.task.isRunning) [self.task terminate];
    });
}
@end

static EngineRunner *gEngine = nil;
/* 服务是否应当运行(用于引擎异常退出后自动拉起) */
static BOOL gServiceShouldRun = NO;
static int gEngineRestartCount = 0;
static NSTextField *gStatusDot, *gStatusText, *gNameField;
static NSTextView *gLogView;
static NSButton *gStartButton;
static NSPopUpButton *gScreenModePop, *gScreenPop;
static NSButton *gSrgbBtn, *gHighFpsBtn, *gHwDecodeBtn, *gLowLatencyBtn;
static NSStatusItem *gStatusItem;
static NSMenu *gStatusMenu;
static NSMenuItem *gToggleItem;
static NSWindow *gWindow;

static void AppendLog(NSString *raw) {
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!s.length) return;
    NSMutableAttributedString *a = [[NSMutableAttributedString alloc] initWithString:[s stringByAppendingString:@"\n"] attributes:@{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: NSColor.secondaryLabelColor }];
    [[gLogView textStorage] appendAttributedString:a];
    [gLogView scrollToEndOfDocument:nil];
}

static void SetStatus(NSColor *c, NSString *text) {
    gStatusDot.textColor = c;
    gStatusText.stringValue = text;
}

static NSString *ToggleTitle(void) { return gEngine.isRunning ? @"停止投屏服务" : @"启动投屏服务"; }

static void RefreshStatusItem(void) { gToggleItem.title = ToggleTitle(); }

static void StartEngine(void) {
    NSString *bin = ResolveEnginePath();
    if (!bin) {
        SetStatus(NSColor.systemRedColor, @"未找到 UxPlay 引擎");
        AppendLog([NSString stringWithFormat:@"[%@] 未找到 UxPlay 引擎", NowStamp()]);
        return;
    }
    if (!gEngine) { gEngine = [[EngineRunner alloc] init]; gEngine.binaryPath = bin; }
    __weak typeof(gEngine) we = gEngine;
    gEngine.onLog = ^(NSString *l) { AppendLog(l); };
    gEngine.onExit = ^(int code) {
        AppendLog([NSString stringWithFormat:@"[%@] 引擎已退出（退出码 %d）", NowStamp(), code]);
        SetStatus(NSColor.systemGrayColor, @"服务未运行");
        gStartButton.title = @"启动投屏服务";
        RefreshStatusItem();
        /* 已知 GStreamer 在停止投屏、销毁视频窗口时可能让 uxplay 异常退出。
           这里兜底: 自动把引擎拉起来, 用户无感; 连续失败 5 次后停止并提示。 */
        if (gServiceShouldRun && code != 0) {
            int n = ++gEngineRestartCount;
            if (n <= 5) {
                AppendLog([NSString stringWithFormat:@"[%@] 2 秒后自动重启引擎（第 %d/5 次）", NowStamp(), n]);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    if (gServiceShouldRun && !gEngine.isRunning) StartEngine();
                });
            } else {
                AppendLog(@"[--:--:--] 引擎连续异常退出 5 次，已停止自动重启，请查看运行日志");
            }
        }
    };
    NSString *name = [gNameField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    EngineOptions *opt = [[EngineOptions alloc] init];
    opt.serverName = name;
    NSArray *modes = @[@"fullscreen", @"fill", @"fit", @"stretch"];
    NSInteger smi = gScreenModePop.indexOfSelectedItem;
    opt.screenMode = (smi >= 0 && smi < (NSInteger)modes.count) ? modes[smi] : @"fill";
    opt.targetScreen = (gScreenPop.indexOfSelectedItem > 0) ? (gScreenPop.indexOfSelectedItem - 1) : -1;
    opt.srgb = (gSrgbBtn.state == NSControlStateValueOn);
    opt.highFps = (gHighFpsBtn.state == NSControlStateValueOn);
    opt.hwDecode = (gHwDecodeBtn.state == NSControlStateValueOn);
    opt.lowLatency = (gLowLatencyBtn.state == NSControlStateValueOn);
    BOOL ok = [gEngine startWithOptions:opt];
    if (ok) {
        gServiceShouldRun = YES;
        gEngineRestartCount = 0;
        SetStatus(NSColor.systemGreenColor, @"服务已启动，等待投屏…");
        gStartButton.title = @"停止投屏服务";
    }
    else SetStatus(NSColor.systemRedColor, @"服务启动失败，请查看运行日志");
    RefreshStatusItem();
}

static void StopEngine(void) {
    [gEngine stop];
    SetStatus(NSColor.systemGrayColor, @"正在停止…");
    gStartButton.title = @"启动投屏服务";
    RefreshStatusItem();
}

static void ShowMainWindow(void) {
    [gWindow makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@end
@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    // 窗口
    gWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,500,680)
                                          styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable
                                            backing:NSBackingStoreBuffered defer:NO];
    gWindow.title = @"AirMirror 投屏接收";
    gWindow.delegate = self;
    [gWindow center];
    NSStackView *content = [NSStackView stackViewWithViews:@[]];
    content.orientation = NSUserInterfaceLayoutOrientationVertical;
    content.alignment = NSLayoutAttributeLeading;
    content.spacing = 10;
    content.edgeInsets = NSEdgeInsetsMake(18, 18, 18, 18);
    gWindow.contentView = content;

    gStatusDot = [NSTextField labelWithString:@"●"];
    gStatusDot.font = [NSFont systemFontOfSize:14 weight:NSFontWeightBold];
    gStatusText = [NSTextField labelWithString:@"正在初始化…"];
    gStatusText.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    NSStackView *statusRow = [NSStackView stackViewWithViews:@[gStatusDot, gStatusText]];
    statusRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    statusRow.spacing = 8;

    NSTextField *tip = [NSTextField wrappingLabelWithString:@"使用方法：在 iPhone / iPad / 另一台 Mac 上打开「控制中心 → 屏幕镜像」，选择本机名称即可开始投屏；投屏画面会以独立窗口显示。设备需与本机在同一 Wi-Fi。"];
    tip.font = [NSFont systemFontOfSize:11];
    tip.textColor = NSColor.secondaryLabelColor;
    tip.preferredMaxLayoutWidth = 440;

    NSBox *sep1 = [[NSBox alloc] init]; sep1.boxType = NSBoxSeparator;
    NSBox *sep2 = [[NSBox alloc] init]; sep2.boxType = NSBoxSeparator;

    NSTextField *nameLabel = [NSTextField labelWithString:@"服务名称："];
    nameLabel.font = [NSFont systemFontOfSize:12];
    gNameField = [[NSTextField alloc] init];
    gNameField.stringValue = @"AirMirror";
    gNameField.font = [NSFont systemFontOfSize:12];
    [gNameField.widthAnchor constraintEqualToConstant:220].active = YES;
    NSStackView *nameRow = [NSStackView stackViewWithViews:@[nameLabel, gNameField]];
    nameRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    nameRow.spacing = 8;

    // 显示 / 画质 / 延迟 选项(改完需要重启投屏服务才生效)
    NSStackView *optStack = [NSStackView stackViewWithViews:@[]];
    optStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    optStack.alignment = NSLayoutAttributeLeading;
    optStack.spacing = 3;
    /* 画面适配: 按原分辨率(不放大, 最清晰) / 铺满屏幕(画面更大) */
    NSTextField *modeLabel = [NSTextField labelWithString:@"画面适配："];
    modeLabel.font = [NSFont systemFontOfSize:12];
    gScreenModePop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 250, 24) pullsDown:NO];
    [gScreenModePop addItemWithTitle:@"macOS 原生全屏（full screen，独占整屏）"];
    [gScreenModePop addItemWithTitle:@"铺满工作区（不独占整屏）"];
    [gScreenModePop addItemWithTitle:@"按原分辨率 1:1（最清晰，四周留白）"];
    [gScreenModePop addItemWithTitle:@"拉伸铺满（无黑边，会变形）"];
    gScreenModePop.font = [NSFont systemFontOfSize:12];
    NSStackView *modeRow = [NSStackView stackViewWithViews:@[modeLabel, gScreenModePop]];
    modeRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    modeRow.spacing = 8;
    [optStack addArrangedSubview:modeRow];

    /* 投到哪块屏: 多显示器时可以让画面铺满扩展屏 */
    NSTextField *scrLabel = [NSTextField labelWithString:@"投屏屏幕："];
    scrLabel.font = [NSFont systemFontOfSize:12];
    gScreenPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 250, 24) pullsDown:NO];
    gScreenPop.font = [NSFont systemFontOfSize:12];
    [self refreshScreenList];
    NSStackView *scrRow = [NSStackView stackViewWithViews:@[scrLabel, gScreenPop]];
    scrRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    scrRow.spacing = 8;
    [optStack addArrangedSubview:scrRow];

    gSrgbBtn = [self switchBox:@"画质增强(全色域 sRGB)" on:YES];
    gHighFpsBtn = [self switchBox:@"允许 60 帧(画面更跟手)" on:YES];
    gHwDecodeBtn = [self switchBox:@"硬件解码(VideoToolbox,延迟更低)" on:YES];
    gLowLatencyBtn = [self switchBox:@"最低延迟(关闭时钟同步,可能轻微抖动)" on:YES];
    for (NSButton *b in @[gSrgbBtn, gHighFpsBtn, gHwDecodeBtn, gLowLatencyBtn]) {
        [optStack addArrangedSubview:b];
    }

    NSTextField *logLabel = [NSTextField labelWithString:@"运行日志"];
    logLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];

    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    NSTextView *tv = [[NSTextView alloc] init];
    tv.editable = NO; tv.autoresizingMask = NSViewWidthSizable;
    tv.verticallyResizable = YES;
    tv.textContainer.containerSize = NSMakeSize(0, CGFLOAT_MAX);
    tv.textContainer.widthTracksTextView = YES;
    scroll.documentView = tv;
    gLogView = tv;
    [scroll setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [[scroll heightAnchor] constraintGreaterThanOrEqualToConstant:170].active = YES;

    gStartButton = [[NSButton alloc] init];
    gStartButton.title = @"启动投屏服务";
    gStartButton.bezelStyle = NSBezelStyleRounded;
    gStartButton.controlSize = NSControlSizeLarge;
    gStartButton.keyEquivalent = @"\r";
    gStartButton.target = self;
    gStartButton.action = @selector(toggleEngine);
    [[gStartButton widthAnchor] constraintEqualToConstant:200].active = YES;

    [content addArrangedSubview:statusRow];
    [content addArrangedSubview:tip];
    [content addArrangedSubview:sep1];
    [content addArrangedSubview:nameRow];
    [content addArrangedSubview:optStack];
    [content addArrangedSubview:sep2];
    [content addArrangedSubview:logLabel];
    [content addArrangedSubview:scroll];
    [content addArrangedSubview:gStartButton];
    for (NSView *v in @[tip, sep1, sep2, scroll, optStack])
        [[v widthAnchor] constraintEqualToAnchor:content.widthAnchor constant:-36].active = YES;

    AppendLog(@"[--:--:--] 提示：首次投屏时 macOS 可能弹出防火墙询问，请选择「允许」。");
    AppendLog(@"[--:--:--] 投屏画面将以独立窗口显示，断开后可关闭该窗口。");
    AppendLog(@"[--:--:--] 上方开关改完后，点一次「停止/启动投屏服务」生效。");
    AppendLog([NSString stringWithFormat:@"[%@] 网络: %@", NowStamp(), NetworkSummary()]);

    // 菜单栏
    gStatusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    gStatusItem.button.title = @"投屏";
    NSMenu *menu = [[NSMenu alloc] init];
    NSMenuItem *show = [[NSMenuItem alloc] initWithTitle:@"显示主窗口" action:@selector(showMain) keyEquivalent:@""];
    show.target = self;
    [menu addItem:show];
    gToggleItem = [[NSMenuItem alloc] initWithTitle:ToggleTitle() action:@selector(toggleEngine) keyEquivalent:@""];
    gToggleItem.target = self;
    [menu addItem:gToggleItem];
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:@"关于 AirMirror…" action:@selector(showAbout) keyEquivalent:@""];
    about.target = self;
    [menu addItem:about];
    [menu addItem:[[NSMenuItem alloc] initWithTitle:@"退出 AirMirror" action:@selector(terminate:) keyEquivalent:@"q"]];
    gStatusItem.menu = menu;

    [self setupMainMenu];

    [gWindow makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    if (ResolveEnginePath()) StartEngine();
    else {
        SetStatus(NSColor.systemRedColor, @"未找到 UxPlay 引擎");
        AppendLog([NSString stringWithFormat:@"[%@] 未找到 UxPlay 引擎", NowStamp()]);
    }
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return NO; }
- (BOOL)applicationShouldHandleReopen:(NSApplication *)a hasVisibleWindows:(BOOL)f { if (!f) ShowMainWindow(); return YES; }
- (void)applicationWillTerminate:(NSNotification *)n { if (gEngine) [gEngine stop]; }
- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)a { return YES; }
/* 列出本机显示器: 第一项"跟随窗口", 其后按序排列 */
- (void)refreshScreenList {
    NSArray *screens = [NSScreen screens];
    NSInteger keep = gScreenPop.indexOfSelectedItem;
    [gScreenPop removeAllItems];
    [gScreenPop addItemWithTitle:@"跟随窗口所在屏"];
    for (NSUInteger i = 0; i < [screens count]; i++) {
        NSScreen *sc = [screens objectAtIndex:i];
        NSRect f = [sc frame];
        NSString *title = (i == 0) ? @"主屏" : [NSString stringWithFormat:@"显示器 %lu (%lux%lu)",
            (unsigned long)(i + 1), (unsigned long)f.size.width, (unsigned long)f.size.height];
        [gScreenPop addItemWithTitle:title];
    }
    if (keep >= 0 && keep < (NSInteger)[gScreenPop numberOfItems]) {
        [gScreenPop selectItemAtIndex:keep];
    }
}

- (NSButton *)switchBox:(NSString *)title on:(BOOL)on {
    NSButton *b = [[NSButton alloc] init];
    b.buttonType = NSButtonTypeSwitch;
    b.title = title;
    b.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    b.font = [NSFont systemFontOfSize:12];
    return b;
}
/* 读取随包引擎的版本串(uxplay -v 会立即打印版本并退出) */
- (NSString *)engineVersionText {
    NSString *bin = ResolveEnginePath();
    if (!bin) return @"未找到";
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = bin;
    t.arguments = @[@"-v"];
    NSPipe *p = [NSPipe pipe];
    t.standardOutput = p;
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    @try { [t launch]; } @catch (NSException *e) { return @"未找到"; }
    NSData *d = [[p fileHandleForReading] readDataToEndOfFile];
    [t waitUntilExit];
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : @"未知";
}

- (void)showAbout {
    NSBundle *b = [NSBundle mainBundle];
    NSString *ver = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"—";
    NSString *build = [b objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"—";
    NSString *engine = [self engineVersionText];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"AirMirror 投屏接收";
    alert.informativeText = [NSString stringWithFormat:
        @"版本 %@ (build %@)\n"
        @"投屏引擎 %@\n"
        @"支持系统 macOS 12.0 及以上 · Intel (x86_64)\n"
        @"接收协议 AirPlay 屏幕镜像 (AirPlay Mirroring)\n"
        @"服务端口 每次启动随机取 40000–60000\n\n"
        @"许可证 GPLv3\n"
        @"源码与下载 https://github.com/xiaodong193/AirMirror\n\n"
        @"—— 网络 ——\n%@",
        ver, build, engine, NetworkSummary()];
    NSImage *icon = [NSImage imageNamed:NSImageNameApplicationIcon];
    if (icon) alert.icon = icon;
    [alert addButtonWithTitle:@"好"];
    [alert runModal];
}

/* 让应用菜单里的「关于」也打开同一个对话框 */
- (void)setupMainMenu {
    NSMenu *mainMenu = [[NSMenu alloc] init];

    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    NSMenu *appMenu = [[NSMenu alloc] init];
    NSMenuItem *aboutItem = [[NSMenuItem alloc] initWithTitle:@"关于 AirMirror…" action:@selector(showAbout) keyEquivalent:@""];
    aboutItem.target = self;
    [appMenu addItem:aboutItem];
    [appMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *hideItem = [[NSMenuItem alloc] initWithTitle:@"隐藏 AirMirror" action:@selector(hide:) keyEquivalent:@"h"];
    hideItem.target = NSApp;
    [appMenu addItem:hideItem];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出 AirMirror" action:@selector(terminate:) keyEquivalent:@"q"];
    quitItem.target = NSApp;
    [appMenu addItem:quitItem];
    [appItem setSubmenu:appMenu];
    [mainMenu addItem:appItem];

    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    [editMenu addItemWithTitle:@"撤销" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItemWithTitle:@"重做" action:@selector(redo:) keyEquivalent:@"Z"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"剪切" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"拷贝" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"粘贴" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editItem setSubmenu:editMenu];
    [mainMenu addItem:editItem];

    [NSApp setMainMenu:mainMenu];
}
- (void)standardAboutPanel:(id)sender { [self showAbout]; }

- (void)toggleEngine { gEngine.isRunning ? StopEngine() : StartEngine(); }
- (void)showMain { ShowMainWindow(); }
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *del = [[AppDelegate alloc] init];
        app.delegate = del;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app run];
    }
    return 0;
}
