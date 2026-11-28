/*  AirMirror —— 局域网 AirPlay 屏幕镜像接收端（macOS App 外壳, Objective-C 版）
    与 Swift 版功能一致; ObjC 无 Swift 运行时依赖,可交叉编译 x86_64 (macOS 12) */
#import <Cocoa/Cocoa.h>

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

/* 引擎参数配置(对应 UxPlay 命令行选项) */
@interface EngineOptions : NSObject
@property (nonatomic, copy) NSString *serverName;
@property (nonatomic) BOOL fullscreen;  /* -fs        投屏窗口全屏 */
@property (nonatomic) BOOL srgb;        /* -srgb      全色域 0-255, 画面不发灰 */
@property (nonatomic) BOOL highFps;     /* -fps 60    允许更高帧率, 更跟手 */
@property (nonatomic) BOOL hwDecode;    /* -vd vtdec  VideoToolbox 硬件解码 */
@property (nonatomic) BOOL lowLatency;  /* -vsync no  关闭时钟同步, 延迟更低 */
@end

@implementation EngineOptions
- (instancetype)init {
    if ((self = [super init])) {
        _serverName = @"AirMirror";
        _fullscreen = YES;
        _srgb = YES;
        _highFps = YES;
        _hwDecode = YES;
        _lowLatency = NO;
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
    if (opt.fullscreen) [args addObject:@"-fs"];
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
static NSTextField *gStatusDot, *gStatusText, *gNameField;
static NSTextView *gLogView;
static NSButton *gStartButton;
static NSButton *gFullscreenBtn, *gSrgbBtn, *gHighFpsBtn, *gHwDecodeBtn, *gLowLatencyBtn;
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
    };
    NSString *name = [gNameField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    EngineOptions *opt = [[EngineOptions alloc] init];
    opt.serverName = name;
    opt.fullscreen = (gFullscreenBtn.state == NSControlStateValueOn);
    opt.srgb = (gSrgbBtn.state == NSControlStateValueOn);
    opt.highFps = (gHighFpsBtn.state == NSControlStateValueOn);
    opt.hwDecode = (gHwDecodeBtn.state == NSControlStateValueOn);
    opt.lowLatency = (gLowLatencyBtn.state == NSControlStateValueOn);
    BOOL ok = [gEngine startWithOptions:opt];
    if (ok) { SetStatus(NSColor.systemGreenColor, @"服务已启动，等待投屏…"); gStartButton.title = @"停止投屏服务"; }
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
    gFullscreenBtn = [self switchBox:@"投屏窗口全屏" on:YES];
    gSrgbBtn = [self switchBox:@"画质增强(全色域 sRGB)" on:YES];
    gHighFpsBtn = [self switchBox:@"允许 60 帧(画面更跟手)" on:YES];
    gHwDecodeBtn = [self switchBox:@"硬件解码(VideoToolbox,延迟更低)" on:YES];
    gLowLatencyBtn = [self switchBox:@"最低延迟(关闭时钟同步,可能轻微抖动)" on:NO];
    for (NSButton *b in @[gFullscreenBtn, gSrgbBtn, gHighFpsBtn, gHwDecodeBtn, gLowLatencyBtn]) {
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
    [menu addItem:[[NSMenuItem alloc] initWithTitle:@"退出 AirMirror" action:@selector(terminate:) keyEquivalent:@"q"]];
    gStatusItem.menu = menu;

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
- (NSButton *)switchBox:(NSString *)title on:(BOOL)on {
    NSButton *b = [[NSButton alloc] init];
    b.buttonType = NSButtonTypeSwitch;
    b.title = title;
    b.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    b.font = [NSFont systemFontOfSize:12];
    return b;
}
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
