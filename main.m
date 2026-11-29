/*  AirMirror —— 局域网 AirPlay 屏幕镜像接收端（macOS App 外壳, Objective-C 版）
    与 Swift 版功能一致; ObjC 无 Swift 运行时依赖,可交叉编译 x86_64 (macOS 12) */
#import <Cocoa/Cocoa.h>
#include <CoreWLAN/CoreWLAN.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <net/if.h>
#import "clientinfo.h"
#import "lifecycle.h"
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
@property (nonatomic) BOOL hwDecode;    /* -vd vtdec  VideoToolbox 硬件解码 */
@property (nonatomic, copy) NSString *videoSize;  /* -s wxh[@60] 请求发送端分辨率; nil=引擎默认 */
@property (nonatomic) NSInteger frameRate;        /* -fps 30/60 */
@property (nonatomic) BOOL h265;                  /* -h265      请求 H.265(HEVC) */
@property (nonatomic) BOOL prescale;              /* AM_PRESCALE=1 高质量缩放(lanczos 预缩放至屏幕像素) */
@property (nonatomic, copy) NSString *vsync;      /* 界面上的秒值; 引擎侧 -vsync 单位=毫秒; nil=不传 */
@property (nonatomic) BOOL pin;                   /* -pin       连接需要 4 位 PIN */
@property (nonatomic) BOOL p2p;                   /* -p2p       AWDL 点对点(自动带 PIN) */
@end

@implementation EngineOptions
- (instancetype)init {
    if ((self = [super init])) {
        _serverName = @"AirMirror";
        _screenMode = @"fill";
        _targetScreen = -1;
        _srgb = YES;
        _hwDecode = YES;
        _videoSize = @"1920x1080";  /* H.264 镜像的上限就是 ~1080p60; 更高需 HEVC + >1080p 请求 */
        _frameRate = 60;
        _h265 = NO;
        _prescale = NO;             /* 高质量缩放默认关, 待真机 A/B 实测后再定默认值 */
        _vsync = @"no";             /* 默认最低延迟: 关闭时钟同步 */
        _pin = NO;
        _p2p = NO;
    }
    return self;
}
@end

@interface EngineRunner : NSObject
@property (nonatomic, copy) NSString *binaryPath;
/* 当前引擎进程的归属: 旧进程晚退出不许动当前进程 */
@property (nonatomic, strong) AMEngineHandle *handle;
/* 引擎 stdout 的切行缓冲: 每轮启动一个独立实例, 攒够整行再解码 */
@property (nonatomic, strong) AMEngineLogBuffer *logBuffer;
@property (nonatomic, copy) void (^onLog)(NSString *);
/* onExit(code, isCurrent): isCurrent=NO 表示这是上一轮引擎进程的退出 */
@property (nonatomic, copy) void (^onExit)(int, BOOL);
- (BOOL)isRunning;
- (BOOL)startWithOptions:(EngineOptions *)opt;
- (void)stop;
@end

@implementation EngineRunner
- (BOOL)isRunning { return self.handle.isRunning; }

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
    /* -s 的 @r 后缀必须与 -fps 一致, 否则会出现"选 30 帧却按 @60 协商"的矛盾 */
    if (opt.videoSize.length)
        [args addObjectsFromArray:@[@"-s", [NSString stringWithFormat:@"%@@%ld", opt.videoSize, (long)opt.frameRate]]];
    [args addObjectsFromArray:@[@"-fps", [NSString stringWithFormat:@"%ld", (long)opt.frameRate]]];
    if (opt.srgb) [args addObject:@"-srgb"];
    if (opt.hwDecode) [args addObjectsFromArray:@[@"-vd", @"vtdec"]];
    if (opt.h265) [args addObject:@"-h265"];
    /* v1.3.3: 强制走 osxvideosink。
       实测(捆绑框架自带 gst-inspect 读 Rank): glimagesink=secondary(128), osxvideosink=marginal(64),
       autovideosink 取 Rank 高者 => 真机实际选中 glimagesink, 窗口类 GstGLNSWindow 定义在 libgstgl 里,
       不在 v1.3.1 墓碑补丁(osxvideosink)的覆盖范围 => 补丁对真机实际窗口不生效。
       强制 osxvideosink 后, 补丁才落在真正在用的窗口上。
       设 AM_VIDEOSINK=autovideosink 可切回旧路径, 供真机 A/B 对照。 */
    NSString *vsink = [[NSProcessInfo processInfo] environment][@"AM_VIDEOSINK"] ?: @"osxvideosink";
    [args addObjectsFromArray:@[@"-vs", vsink]];
    if (self.onLog) self.onLog([NSString stringWithFormat:@"[%@] 视频 sink: %@", NowStamp(), vsink]);
    [[NSString stringWithFormat:@"%@\n", vsink] writeToFile:@"/tmp/airmirror-sink.txt"
                                                     atomically:YES encoding:NSUTF8StringEncoding error:nil];
    /* -p2p 只在 macOS + Bonjour 下可用, 且必须与 -pin 同时使用 */
    if (opt.pin || opt.p2p) [args addObject:@"-pin"];
    if (opt.p2p) [args addObject:@"-p2p"];
    if (opt.vsync.length) {
        /* 界面上是「秒」(0.1 秒 / 0.2 秒), 引擎的 -vsync 单位是「毫秒」
           (引擎帮助原文 "x is optional audio delay: millisecs"; 运行期实测
            -vsync 1000 被引擎以 "must be smaller than +/- 1000 millisecs" 拒绝)。
           不换算的话,「偏稳 / 最稳」两档实际只偏移 0.1 / 0.2 毫秒, 等于没生效。 */
        NSString *vsyncArg = AMVsyncEngineArg(opt.vsync);
        if (vsyncArg.length) [args addObjectsFromArray:@[@"-vsync", vsyncArg]];
        /* 最低延迟档: 把上报给发送端的音频缓冲从 0.25s 降到 0.15s(实验性) */
        if ([opt.vsync isEqualToString:@"no"])
            [args addObjectsFromArray:@[@"-al", @"0.15"]];
    }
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
    env[@"AM_VIDEOSINK"] = vsink;
    env[@"AM_TARGET_SCREEN"] = [NSString stringWithFormat:@"%ld", (long)opt.targetScreen];
    /* v1.4.0 高质量缩放: 管线内 lanczos 预缩放至屏幕设备像素, 取代 sink 的 GL_LINEAR 双线性放大 */
    env[@"AM_PRESCALE"] = opt.prescale ? @"1" : @"0";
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
    /* 每次启动引擎都换一个独立的切行缓冲: 上一轮引擎残留的半行不能粘到这一轮第一行上,
       上一轮管道的回调也不能把字节写进这一轮的缓冲(跨会话串扰)。 */
    AMEngineLogBuffer *sessionBuf = [[AMEngineLogBuffer alloc] init];
    self.logBuffer = sessionBuf;
    if (!self.handle) self.handle = [[AMEngineHandle alloc] init];
    __weak typeof(self) wself = self;
    t.terminationHandler = ^(NSTask *task) {
        __strong typeof(wself) s = wself;
        if (!s) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            /* 只有「当前那个引擎」的退出才允许清引用:
               上一轮引擎晚退出时会把当前引擎的引用清成 nil(v1.4.2 的 bug)。 */
            BOOL isCurrent = [s.handle handleExitOfTask:task status:task.terminationStatus];
            if (s.onExit) s.onExit(task.terminationStatus, isCurrent);
        });
    };
    [[pipe fileHandleForReading] setReadabilityHandler:^(NSFileHandle *h) {
        __strong typeof(wself) s = wself;
        NSData *dd = [h availableData];
        if (!dd.length) { [h setReadabilityHandler:nil]; return; }
        /* 按字节攒, 凑够整行再交给上层:
             1) 一次读取不等于一行, 逐块解码会把半行丢掉;
             2) UTF-8 汉字可能被拆在两块之间, 逐块解码会整块变 nil(日志里汉字消失)。
           所以这里只解码「到最后一个换行为止」的完整片段, 剩下的半行留到下次。 */
        /* 缓冲是「本次启动」独有的对象, 上一轮管道回调写不进这一轮 */
        [sessionBuf appendData:dd];
        NSString *text = [sessionBuf takeCompleteText];
        if (!text) return;                      /* 还没攒够一行 */
        if (s.onLog) dispatch_async(dispatch_get_main_queue(), ^{ s.onLog(text); });
    }];
    @try { [t launch]; } @catch (NSException *e) {
        if (self.onLog) self.onLog([NSString stringWithFormat:@"[%@] 引擎启动失败: %@", NowStamp(), e.reason]);
        return NO;
    }
    [self.handle adoptTask:t];
    if (self.onLog) self.onLog([NSString stringWithFormat:@"[%@] 引擎已启动: %@ %@", NowStamp(), self.binaryPath, [args componentsJoinedByString:@" "]]);
    return YES;
}

- (void)stop {
    NSTask *t = self.handle.currentTask;
    if (!t || !t.isRunning) {
        /* 进程已经不在了, 但它的退出回调可能还没轮到主线程执行:
           这时**不能**把引用抢过来清掉 —— 退出回调会以为「这不是当前引擎」,
           界面状态就不会被复位。让退出回调自己收尾。 */
        return;
    }
    /* 立刻 SIGINT(引擎优雅退出), 3 秒后仍未退出才 SIGTERM;
       3 秒后被处理的是「当初这一个进程」, 不是「当前那个 task」——
       用户在这 3 秒内重新启动服务时, 旧的延迟任务不会把新引擎打死。 */
    AMEngineRequestStop(t);
}
@end

static EngineRunner *gEngine = nil;
/* 引擎生命周期策略: 决定异常退出后要不要自动拉起、拉起几次。
   计数只在用户主动启动时清零; 用户停止后一律不再拉起。 */
static AMRestartPolicy *gRestartPolicy = nil;
static NSTextField *gStatusDot, *gStatusText, *gNameField;
static NSTextView *gLogView;
static NSButton *gStartButton;
static NSPopUpButton *gScreenModePop, *gScreenPop, *gResPop, *gFpsPop, *gCodecPop, *gVsyncPop;
static NSButton *gSrgbBtn, *gHwDecodeBtn, *gPrescaleBtn, *gPinBtn, *gP2PBtn;
static NSTextField *gPinLabel;
static NSStatusItem *gStatusItem;

/* 投屏连接信息: 由引擎日志解析而来(设备名/型号/IP/分辨率/时长) */
static AMClientInfo *gClientInfo = nil;
static NSTextField *gConnDevice, *gConnAddr, *gConnVideo, *gConnDur;
static NSStackView *gConnStack = nil;
static NSTimer *gConnTimer = nil;
/* 服务是否在运行: 只有服务在跑时, 状态行才由连接状态接管 */
static BOOL gServiceRunning = NO;
/* 上一次刷新界面时显示的连接状态, 用来避免重复刷菜单栏标题 */
static AMClientState gShownState = AMClientStateNone;
static NSMenu *gStatusMenu;
static NSMenuItem *gToggleItem;
static NSWindow *gWindow;

/* 引擎日志同时落一份到 /tmp/airmirror-engine.log:
   目标机上不方便看窗口日志时, 可以直接 grep 这个文件核对连接信息。 */
static NSString *const AMEngineLogPath = @"/tmp/airmirror-engine.log";

static void AppendEngineLogFile(NSString *raw) {
    NSString *line = [raw stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!line.length) return;
    NSString *text = [line stringByAppendingString:@"\n"];
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!d.length) return;
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:AMEngineLogPath];
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:AMEngineLogPath contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:AMEngineLogPath];
    }
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:d];
        [fh closeFile];
    } @catch (NSException *e) { /* 落盘失败不影响主流程 */ }
}

static void AppendLog(NSString *raw) {
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!s.length) return;
    NSMutableAttributedString *a = [[NSMutableAttributedString alloc] initWithString:[s stringByAppendingString:@"\n"] attributes:@{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: NSColor.secondaryLabelColor }];
    [[gLogView textStorage] appendAttributedString:a];
    [gLogView scrollToEndOfDocument:nil];
}

/* 4 位 PIN 用大号红字显示 + 响一声, 避免用户在日志里翻找 */
static void ShowPin(NSString *pin) {
    if (!pin.length) return;
    gPinLabel.stringValue = [NSString stringWithFormat:@"PIN 码：%@", pin];
    gPinLabel.hidden = NO;
    NSBeep();
    AppendLog([NSString stringWithFormat:@"[%@] 请在发送端输入 PIN 码：%@", NowStamp(), pin]);
}

/* 从引擎日志流里抓 PIN。日志是按 chunk 到达的(可能把一行拆成两块),
   所以保留一个跨 chunk 的缓冲区, 匹配成功后再清空。 */
static void ScanForPin(NSString *chunk) {
    static NSMutableString *buf = nil;
    static NSRegularExpression *re = nil;
    if (!buf) buf = [NSMutableString string];
    if (!re) {
        /* AIRMIRROR_PIN=1234 (引擎新加的专用行) 或
           *** CLIENT MUST NOW ENTER PIN = "1234" (UxPlay 原有行) */
        re = [NSRegularExpression regularExpressionWithPattern:@"(?:AIRMIRROR_PIN=|MUST NOW ENTER PIN = \")([0-9]{4})"
                                                       options:0 error:nil];
    }
    if (chunk.length) [buf appendString:chunk];
    NSTextCheckingResult *m = [re firstMatchInString:buf options:0 range:NSMakeRange(0, buf.length)];
    if (m && m.numberOfRanges > 1) {
        NSString *pin = [buf substringWithRange:[m rangeAtIndex:1]];
        [buf setString:@""];
        /* 同一个 PIN 会被引擎打印两遍(专用行 + UxPlay 原文行),
           界面上已经显示这个 PIN 时就不再重复提示、不再反复响铃 */
        NSString *want = [NSString stringWithFormat:@"PIN 码：%@", pin];
        if (![gPinLabel.stringValue isEqualToString:want]) ShowPin(pin);
        return;
    }
    if (buf.length > 8192) [buf deleteCharactersInRange:NSMakeRange(0, buf.length - 4096)];
}

/* 系统「隔空播放接收器」开关: 引擎带 -p2p 启动时会读这个键,
   读不到值就直接 exit(1), 所以外壳必须先探一次。 */
static BOOL SystemAirPlayReceiverEnabled(void) {
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = @"/usr/bin/defaults";
    t.arguments = @[@"-currentHost", @"read", @"com.apple.controlcenter", @"AirplayReceiverEnabled"];
    NSPipe *p = [NSPipe pipe];
    t.standardOutput = p;
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    @try { [t launch]; } @catch (NSException *e) { return NO; }
    NSData *d = [[p fileHandleForReading] readDataToEndOfFile];
    [t waitUntilExit];
    NSString *s = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]
                   stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return ([s isEqualToString:@"1"] || [s isEqualToString:@"true"]);
}

static void SetStatus(NSColor *c, NSString *text) {
    gStatusDot.textColor = c;
    gStatusText.stringValue = text;
}

/* 把解析出来的连接信息刷到界面上(必须在主线程调用) */
static void RefreshClientUI(void) {
    if (!gClientInfo) return;
    AMClientState st = gClientInfo.state;

    /* 状态行: 服务在跑时, 由连接状态决定显示什么 */
    if (gServiceRunning) {
        NSString *txt = [gClientInfo statusText];
        if (![gStatusText.stringValue isEqualToString:txt]) {
            gStatusText.stringValue = txt;
            gStatusDot.textColor = (st == AMClientStateActive) ? NSColor.systemBlueColor
                                 : (st == AMClientStatePending ? NSColor.systemOrangeColor
                                 : NSColor.systemGreenColor);
        }
    }

    /* 连接信息面板: 没有客户端时整块隐藏(NSStackView 会自动折叠) */
    if (gConnStack) {
        BOOL show = (st != AMClientStateNone);
        gConnStack.hidden = !show;
        if (show) {
            gConnDevice.stringValue = [gClientInfo deviceDisplay] ?: @"（未知设备）";
            gConnAddr.stringValue = gClientInfo.clientIP.length ? gClientInfo.clientIP : @"—";
            NSString *res = [gClientInfo resolutionText];
            NSString *codec = gClientInfo.codec.length ? [gClientInfo.codec uppercaseString] : @"";
            gConnVideo.stringValue = res.length ? (codec.length ? [NSString stringWithFormat:@"%@  %@", res, codec] : res)
                                                 : @"—";
            gConnDur.stringValue = [gClientInfo durationText] ?: @"—";
        }
    }

    /* 菜单栏: 投屏中时把标题改成「投屏中」 */
    if (st != gShownState) {
        gShownState = st;
        if (gStatusItem && gStatusItem.button)
            gStatusItem.button.title = (st == AMClientStateActive) ? @"投屏中" : @"投屏";
    }
}

/* 引擎日志入口: 喂给连接信息解析器 */
static void ScanForClientInfo(NSString *chunk) {
    if (!gClientInfo) return;
    [gClientInfo feedLogChunk:chunk];
    RefreshClientUI();
}

static NSString *ToggleTitle(void) { return gEngine.isRunning ? @"停止投屏服务" : @"启动投屏服务"; }

static void RefreshStatusItem(void) { gToggleItem.title = ToggleTitle(); }

static void StartEngine(BOOL userInitiated) {
    /* 重启计数只在「用户主动启动」时清零;
       自动拉起不再清零, 否则「第 n/5 次」永远停在 1/5, 崩溃循环永不收敛。 */
    if (!gRestartPolicy) gRestartPolicy = [[AMRestartPolicy alloc] init];
    if (userInitiated) [gRestartPolicy noteUserStart];
    /* 每次(重)启动都清掉上一次的 PIN, 避免旧 PIN 一直挂在界面上误导人 */
    [[NSFileManager defaultManager] removeItemAtPath:AMEngineLogPath error:nil];
    if (gPinLabel) { gPinLabel.stringValue = @""; gPinLabel.hidden = YES; }
    NSString *bin = ResolveEnginePath();
    if (!bin) {
        SetStatus(NSColor.systemRedColor, @"未找到 UxPlay 引擎");
        AppendLog([NSString stringWithFormat:@"[%@] 未找到 UxPlay 引擎", NowStamp()]);
        return;
    }
    if (!gEngine) { gEngine = [[EngineRunner alloc] init]; gEngine.binaryPath = bin; }
    __weak typeof(gEngine) we = gEngine;
    gEngine.onLog = ^(NSString *l) {
        AppendLog(l);
        AppendEngineLogFile(l);
        ScanForPin(l);
        ScanForClientInfo(l);
    };
    gEngine.onExit = ^(int code, BOOL isCurrent) {
        if (!isCurrent) {
            /* 上一轮引擎进程的退出: 与当前引擎无关, 不动界面也不触发自动拉起 */
            AppendLog([NSString stringWithFormat:@"[%@] 上一轮引擎进程已退出（退出码 %d），忽略", NowStamp(), code]);
            return;
        }
        AppendLog([NSString stringWithFormat:@"[%@] 引擎已退出（退出码 %d）", NowStamp(), code]);
        if (gPinLabel) { gPinLabel.stringValue = @""; gPinLabel.hidden = YES; }
        gServiceRunning = NO;
        [gClientInfo reset];
        RefreshClientUI();
        SetStatus(NSColor.systemGrayColor, @"服务未运行");
        gStartButton.title = @"启动投屏服务";
        RefreshStatusItem();
        /* 已知 GStreamer 在停止投屏、销毁视频窗口时可能让 uxplay 异常退出。
           这里兜底: 自动把引擎拉起来, 用户无感; 连续失败 5 次后停止并提示。
           判定全部交给 AMRestartPolicy:
             · 用户已停止  -> 一律不拉起(v1.4.2 的 bug: 停止后引擎被杀仍会被拉起来);
             · 正常退出(0) -> 不拉起;
             · 异常退出    -> 拉起, 但最多 5 次。 */
        if (!gRestartPolicy.wantsRunning) {
            AppendLog([NSString stringWithFormat:@"[%@] 服务已停止, 不再自动拉起引擎", NowStamp()]);
        } else if (code == 0) {
            AppendLog([NSString stringWithFormat:@"[%@] 引擎正常退出, 不再自动拉起", NowStamp()]);
        } else if ([gRestartPolicy shouldRestartAfterExitCode:code]) {
            int n = gRestartPolicy.restartCount;
            AppendLog([NSString stringWithFormat:@"[%@] 2 秒后自动重启引擎（第 %d/%d 次）",
                       NowStamp(), n, gRestartPolicy.maxRestarts]);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                if (gRestartPolicy.wantsRunning && !gEngine.isRunning) StartEngine(NO);
            });
        } else {
            AppendLog([NSString stringWithFormat:@"[%@] 引擎连续异常退出 %d 次，已停止自动重启，请查看运行日志",
                       NowStamp(), gRestartPolicy.maxRestarts]);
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
    opt.hwDecode = (gHwDecodeBtn.state == NSControlStateValueOn);
    id rv = gResPop.selectedItem.representedObject;
    opt.videoSize = ([rv isKindOfClass:[NSString class]] && [(NSString *)rv length]) ? rv : nil;
    opt.frameRate = [gFpsPop.selectedItem.representedObject integerValue] == 30 ? 30 : 60;
    opt.h265 = (gCodecPop.indexOfSelectedItem == 1);
    opt.prescale = (gPrescaleBtn.state == NSControlStateValueOn);
    id vv = gVsyncPop.selectedItem.representedObject;
    opt.vsync = [vv isKindOfClass:[NSString class]] ? vv : nil;
    opt.pin = (gPinBtn.state == NSControlStateValueOn);
    opt.p2p = (gP2PBtn.state == NSControlStateValueOn);
    /* 引擎带 -p2p 启动时会去读系统「隔空播放接收器」开关, 读不到就 exit(1)。
       这里先自己探, 没开就如实告知并退回普通 Wi-Fi 投屏, 不让引擎秒退。 */
    if (opt.p2p && !SystemAirPlayReceiverEnabled()) {
        opt.p2p = NO;
        gP2PBtn.state = NSControlStateValueOff;
        gPinBtn.enabled = YES;
        AppendLog([NSString stringWithFormat:@"[%@] AWDL 点对点暂不可用：系统「隔空播放接收器」未开启"
                   @"（系统设置 → 通用 → 隔空播放与接力），本次改用普通 Wi-Fi 投屏", NowStamp()]);
    }
    if (opt.p2p) opt.pin = YES;  /* AWDL 必须带 PIN */
    BOOL ok = [gEngine startWithOptions:opt];
    if (ok) {
        gServiceRunning = YES;
        [gClientInfo reset];
        RefreshClientUI();
        SetStatus(NSColor.systemGreenColor, AMStatusWaiting);
        gStartButton.title = @"停止投屏服务";
    }
    else SetStatus(NSColor.systemRedColor, @"服务启动失败，请查看运行日志");
    RefreshStatusItem();
}

static void StopEngine(void) {
    /* 用户主动停止: 之后引擎再异常退出也不自动拉起
       (v1.4.2 的 bug: StopEngine 从不清「服务应该运行」标志,
        引擎被信号杀死时退出码非 0, 会把服务又拉起来)。 */
    if (!gRestartPolicy) gRestartPolicy = [[AMRestartPolicy alloc] init];
    [gRestartPolicy noteUserStop];
    [gEngine stop];
    if (gPinLabel) { gPinLabel.stringValue = @""; gPinLabel.hidden = YES; }
    gServiceRunning = NO;
    [gClientInfo reset];
    RefreshClientUI();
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
    // 连接信息解析器(解析引擎日志)
    gClientInfo = [[AMClientInfo alloc] init];
    // 窗口
    gWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,520,800)
                                          styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable
                                            backing:NSBackingStoreBuffered defer:NO];
    gWindow.title = @"AirMirror 投屏接收";
    // 关键: 关窗后窗口对象不许被释放。默认 releasedWhenClosed=YES,
    // 关掉主窗口后 gWindow 就成了悬垂指针, 再点 Dock 图标或菜单栏"显示主窗口"
    // 会 objc_msgSend 到已释放对象 -> SIGSEGV -> 整个 App 退出。
    gWindow.releasedWhenClosed = NO;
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

    /* 连接信息面板: 客户端连上后显示 设备 / 地址 / 画面 / 时长;
       没有客户端时整块隐藏(NSStackView 会自动折叠隐藏项, 不留空行) */
    gConnStack = [NSStackView stackViewWithViews:@[]];
    gConnStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    gConnStack.alignment = NSLayoutAttributeLeading;
    gConnStack.spacing = 2;
    gConnStack.hidden = YES;
    gConnDevice = [self connValueField];
    gConnAddr = [self connValueField];
    gConnVideo = [self connValueField];
    gConnDur = [self connValueField];
    [gConnStack addArrangedSubview:[self connRow:@"设备" value:gConnDevice]];
    [gConnStack addArrangedSubview:[self connRow:@"地址" value:gConnAddr]];
    [gConnStack addArrangedSubview:[self connRow:@"画面" value:gConnVideo]];
    [gConnStack addArrangedSubview:[self connRow:@"时长" value:gConnDur]];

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

    /* 分辨率 / 帧率 / 编码 / 音画同步: 改完需点一次「停止/启动投屏服务」才生效 */
    gResPop = [self popupWithTitles:@[@"自动（由发送端协商）", @"1920×1080（1080p，H.264 上限）",
                                      @"1470×956（缩放原生 1:1，H.264 即可）", @"1440×900（16:10，与屏逻辑 1:1，H.264 即可）",
                                      @"1280×720（720p，省带宽）",
                                      @"2560×1440（1440p，需选 HEVC）", @"2560×1600（1600p，16:10，需选 HEVC）",
                                      @"3840×2160（4K，需选 HEVC，负载高）"]
                             values:@[@"", @"1920x1080", @"1470x956", @"1440x900", @"1280x720", @"2560x1440", @"2560x1600", @"3840x2160"]
                           selected:1];
    [optStack addArrangedSubview:[self rowOf:@[[self labelOf:@"请求分辨率："], gResPop]]];

    gFpsPop = [self popupWithTitles:@[@"60 帧（更跟手，默认）", @"30 帧（省资源，更稳）"]
                             values:@[@60, @30]
                           selected:0];
    [optStack addArrangedSubview:[self rowOf:@[[self labelOf:@"请求帧率："], gFpsPop]]];

    gCodecPop = [self popupWithTitles:@[@"H.264（兼容性最好，镜像上限约 1080p）", @"H.265 / HEVC（同带宽更清晰，>1080p 必须选它）"]
                               values:@[@0, @1]
                             selected:0];
    [optStack addArrangedSubview:[self rowOf:@[[self labelOf:@"视频编码："], gCodecPop]]];

    /* v1.4.0: 画质上限由发送端决定的事实要讲清楚, 免得用户在接收端选项里白找 */
    NSTextField *qualityTip = [self labelOf:@"提示：iPhone/iPad 用 H.264 镜像最高约 1080p；想更清晰选「HEVC + 1440p/1600p/4K」"
                                     @"（较新设备才会响应），并尽量用有线或 5GHz Wi-Fi。改完点一次「停止/启动投屏服务」。"];
    qualityTip.font = [NSFont systemFontOfSize:11];
    qualityTip.textColor = NSColor.secondaryLabelColor;
    [optStack addArrangedSubview:qualityTip];

    /* 界面上是「秒」, 引擎的 -vsync 参数单位是「毫秒」, 由 AMVsyncEngineArg 换算后传入 */
    gVsyncPop = [self popupWithTitles:@[@"最低延迟（关闭时钟同步，可能轻微抖动）",
                                        @"标准同步（音频偏移 0 秒）",
                                        @"偏稳（音频偏移 0.1 秒）",
                                        @"最稳（音频偏移 0.2 秒）"]
                               values:@[@"no", @"0", @"0.1", @"0.2"]
                             selected:0];
    [optStack addArrangedSubview:[self rowOf:@[[self labelOf:@"音画同步："], gVsyncPop]]];

    gSrgbBtn = [self switchBox:@"画质增强(全色域 sRGB)" on:YES];
    gHwDecodeBtn = [self switchBox:@"硬件解码(VideoToolbox,延迟更低)" on:YES];
    gPrescaleBtn = [self switchBox:@"高质量缩放(lanczos 预缩放至屏幕像素, 全屏更锐利, CPU 更高)" on:NO];
    gPinBtn = [self switchBox:@"连接需要 PIN 码（-pin）" on:NO];
    gPinBtn.target = self; gPinBtn.action = @selector(pinChanged:);
    gP2PBtn = [self switchBox:@"AWDL 点对点直连（-p2p，自动带 PIN）" on:NO];
    gP2PBtn.target = self; gP2PBtn.action = @selector(p2pChanged:);
    for (NSButton *b in @[gSrgbBtn, gHwDecodeBtn, gPrescaleBtn, gPinBtn, gP2PBtn]) {
        [optStack addArrangedSubview:b];
    }

    /* PIN 大号红字: 平时隐藏, 抓到 PIN 才显示(NSStackView 会自动折叠隐藏项) */
    gPinLabel = [NSTextField labelWithString:@""];
    gPinLabel.font = [NSFont monospacedSystemFontOfSize:24 weight:NSFontWeightBold];
    gPinLabel.textColor = NSColor.systemRedColor;
    gPinLabel.hidden = YES;
    [optStack addArrangedSubview:gPinLabel];

    NSTextField *pinTip = [NSTextField labelWithString:@"勾选 PIN / AWDL 后，发送端连接时上方会大字显示 4 位 PIN"];
    pinTip.font = [NSFont systemFontOfSize:11];
    pinTip.textColor = NSColor.secondaryLabelColor;
    [optStack addArrangedSubview:pinTip];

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
    [[scroll heightAnchor] constraintGreaterThanOrEqualToConstant:120].active = YES;

    gStartButton = [[NSButton alloc] init];
    gStartButton.title = @"启动投屏服务";
    gStartButton.bezelStyle = NSBezelStyleRounded;
    gStartButton.controlSize = NSControlSizeLarge;
    gStartButton.keyEquivalent = @"\r";
    gStartButton.target = self;
    gStartButton.action = @selector(toggleEngine);
    [[gStartButton widthAnchor] constraintEqualToConstant:200].active = YES;

    [content addArrangedSubview:statusRow];
    [content addArrangedSubview:gConnStack];
    [content addArrangedSubview:tip];
    [content addArrangedSubview:sep1];
    [content addArrangedSubview:nameRow];
    [content addArrangedSubview:optStack];
    [content addArrangedSubview:sep2];
    [content addArrangedSubview:logLabel];
    [content addArrangedSubview:scroll];
    [content addArrangedSubview:gStartButton];
    for (NSView *v in @[tip, sep1, sep2, scroll, optStack, gConnStack])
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

    /* 每秒刷新一次「投屏时长」 */
    gConnTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                 target:self
                                               selector:@selector(connTick:)
                                               userInfo:nil
                                                repeats:YES];

    [gWindow makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    if (ResolveEnginePath()) StartEngine(YES);
    else {
        SetStatus(NSColor.systemRedColor, @"未找到 UxPlay 引擎");
        AppendLog([NSString stringWithFormat:@"[%@] 未找到 UxPlay 引擎", NowStamp()]);
    }
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return NO; }
- (BOOL)applicationShouldHandleReopen:(NSApplication *)a hasVisibleWindows:(BOOL)f { if (!f) ShowMainWindow(); return YES; }
- (void)applicationWillTerminate:(NSNotification *)n {
    [gConnTimer invalidate]; gConnTimer = nil;
    /* 退出 App 时同样清标志: 退出流程里若引擎以非 0 码退出, 不该再触发自动拉起 */
    if (!gRestartPolicy) gRestartPolicy = [[AMRestartPolicy alloc] init];
    [gRestartPolicy noteUserStop];
    if (gEngine) [gEngine stop];
}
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

- (NSTextField *)labelOf:(NSString *)text {
    NSTextField *l = [NSTextField labelWithString:text];
    l.font = [NSFont systemFontOfSize:12];
    return l;
}
/* 下拉框: 每一项用 representedObject 携带真正要传给引擎的值 */
- (NSPopUpButton *)popupWithTitles:(NSArray<NSString *> *)titles values:(NSArray *)values selected:(NSInteger)idx {
    NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 300, 24) pullsDown:NO];
    p.font = [NSFont systemFontOfSize:12];
    for (NSUInteger i = 0; i < titles.count; i++) {
        [p addItemWithTitle:titles[i]];
        if (i < values.count) p.lastItem.representedObject = values[i];
    }
    if (idx >= 0 && idx < (NSInteger)titles.count) [p selectItemAtIndex:idx];
    return p;
}
- (NSStackView *)rowOf:(NSArray<NSView *> *)views {
    NSStackView *row = [NSStackView stackViewWithViews:views];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 8;
    return row;
}
/* AWDL 必须配 PIN: 勾上 AWDL 就自动勾上 PIN 并锁住, 取消 AWDL 再放开 */
- (void)p2pChanged:(NSButton *)sender {
    if (sender.state == NSControlStateValueOn) {
        gPinBtn.state = NSControlStateValueOn;
        gPinBtn.enabled = NO;
    } else {
        gPinBtn.enabled = YES;
    }
}
/* 关掉 PIN 就把残留的 PIN 大字清掉 */
- (void)pinChanged:(NSButton *)sender {
    if (sender.state == NSControlStateValueOff) {
        gPinLabel.stringValue = @"";
        gPinLabel.hidden = YES;
    }
}
/* 连接信息面板的值字段(等宽数字, 跳秒时不会左右抖) */
- (NSTextField *)connValueField {
    NSTextField *v = [NSTextField labelWithString:@"—"];
    v.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    v.textColor = [NSColor labelColor];
    return v;
}
/* 连接信息面板的一行: 固定宽度的标题 + 值 */
- (NSStackView *)connRow:(NSString *)title value:(NSTextField *)value {
    NSTextField *l = [NSTextField labelWithString:title];
    l.font = [NSFont systemFontOfSize:12];
    l.textColor = [NSColor secondaryLabelColor];
    [l.widthAnchor constraintEqualToConstant:40].active = YES;
    NSStackView *row = [NSStackView stackViewWithViews:@[l, value]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 8;
    return row;
}
/* 每秒刷新「投屏时长」; 顺带把"握手了却一直没投屏"的过期状态收掉 */
- (void)connTick:(NSTimer *)t {
    if (!gClientInfo) return;
    if ([gClientInfo expirePendingIfOlderThan:60]) {
        AppendLog([NSString stringWithFormat:@"[%@] 客户端握手后未开始投屏，连接状态已重置", NowStamp()]);
    }
    if (gClientInfo.state == AMClientStateActive && gConnDur)
        gConnDur.stringValue = [gClientInfo durationText] ?: @"—";
    RefreshClientUI();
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

- (void)toggleEngine { gEngine.isRunning ? StopEngine() : StartEngine(YES); }
- (void)showMain { ShowMainWindow(); }
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        // NSApplication.delegate 是弱引用, 用静态变量兜住生命周期, 防止 delegate 被提前释放。
        static AppDelegate *del = nil;
        if (!del) del = [[AppDelegate alloc] init];
        app.delegate = del;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app run];
    }
    return 0;
}
