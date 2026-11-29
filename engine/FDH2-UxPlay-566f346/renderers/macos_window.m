/*
 * macOS: 投屏窗口的两种显示模式。
 *
 * 真机踩坑记录 (macOS 12.7.6, GstOSXVideoSinkWindow):
 *  1. setFrame: 任何 display: 参数都会抛
 *     "NSWindow drag regions should only be invalidated on the Main Thread!",
 *     因为 UxPlay 的 GLib 定时器线程不是 Cocoa 主线程
 *     => 窗口操作必须 dispatch 到主线程执行, 并用 display:NO 落定 frame。
 *  2. 窗口高度不能超过工作区高度: 实测把 frame 设成整个屏幕
 *     (0,0,1440x900) 时, GStreamer 会把这个窗口隐藏掉(在窗口列表里直接消失)。
 *     所以 fill 模式保持"工作区高度", 只把顶部上移到屏幕顶端, 盖住菜单栏所在区域。
 *  3. 不要改 styleMask: 去掉 NSWindowStyleMaskUtilityWindow 后窗口同样会消失。
 *  4. 不要调 toggleFullScreen: GstOSXVideoSinkWindow 连 isFullScreen 都没实现,
 *     调它会把窗口切到另一个 Space, 而当前桌面不会跟着切过去,
 *     结果是投屏画面跑到用户看不见的桌面, 比不做更糟。
 *
 * 两种模式:
 *  fill —— 画面占满整块屏幕区域(盖住菜单栏), 底部留出 Dock 位置。
 *          好处是画面大; 代价是源分辨率小于屏幕时会被放大(在 4K 扩展屏上尤其糊)。
 *  fit  —— 按视频源分辨率 1:1 显示(绝不放大), 放不下工作区时才等比缩小, 并居中。
 *          好处是每个源像素对应一个屏幕像素, 最锐利; 代价是画面周围有留白。
 *
 * 返回值: 1 = 已设置, 0 = 暂未完成(稍后重试), -1 = 失败(放弃)
 */
#import <Cocoa/Cocoa.h>
#include <unistd.h>
#include <stdarg.h>
#include <time.h>

/* 窗口操作日志(追加写), 便于在真机上核对全屏/收尾的实际时序 */
static void am_log(const char *fmt, ...) {
    FILE *f = fopen("/tmp/airmirror-window.log", "a");
    if (!f) return;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tmv;
    localtime_r(&ts.tv_sec, &tmv);
    fprintf(f, "[%02d:%02d:%02d.%03ld] ", tmv.tm_hour, tmv.tm_min, tmv.tm_sec, ts.tv_nsec / 1000000);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

/* 找到 GStreamer 的视频窗口(当前唯一可见窗口)与其所在屏幕 */
/* 记住上一次找到的视频窗口。
   整屏设置有可能让 GStreamer 把窗口隐藏(不在可见窗口列表里),
   但对象还在, 可以用缓存的句柄把它改回工作区大小并重新显示。 */
/* 必须用弱引用: 视频流断开时 GStreamer 会销毁这个窗口,
   缓存里的强引用会变成野指针, 之后再去 setFrame/orderFront
   会让 AppKit 的显示周期回调访问已释放对象 -> EXC_BAD_ACCESS。
   弱引用在窗口销毁后自动置 nil, 从根上避免。 */
static __weak NSWindow *am_last_win = nil;
/* 整屏是否可用: 一旦发现整屏把窗口藏了, 就降级为"只占工作区高度" */
static int am_full_ok = 1;

/* 判断某个窗口是不是 GStreamer 的视频窗口。
   必须认准类名, 不能只看"可见窗口":
   进入/退出原生全屏时, AppKit 会临时创建 _NSFullScreenTransitionOverlayWindow
   (它的 contentView 是 _NSFullScreenTransitionOverlayWindowContentView)、
   NSToolbarFullScreenWindow 等辅助窗口, 它们同样是"可见窗口"。
   真机闪退报告(EXC_BAD_ACCESS @0x18, 崩在 AppKit 显示周期里
   -[NSWindow _verifyDefaultButtonCell:] -> objc_msgSend(野 contentView))
   的野指针就指向这种临时窗口的 contentView:
   全屏过渡被反复打断 -> 临时窗口被释放 -> 显示周期仍引用它 -> 野指针。 */
static int am_is_video_window(NSWindow *w) {
    if (!w) return 0;
    /* 真机(Monterey 12.7.6)窗口实况(find miss 转储, 2026-11-28):
       win[0] class=GstGLNSWindow visible=1 content=GstGLNSView
       即真机上 uxplay 实际用的是 GStreamer OpenGL 一族的窗口类(glimagesink 后端),
       不是 osxvideosink 的 GstOSXVideoSinkWindow/GstGLView。
       两套类名都要认, 否则真机 100% miss —— 这正是 v1.3.0/v1.3.1 全屏失效的根因。 */
    static Class win_cls[2] = { nil, nil };
    static Class view_cls[2] = { nil, nil };
    static int cls_checked = 0;
    if (!cls_checked) {
        cls_checked = 1;
        win_cls[0]  = NSClassFromString(@"GstOSXVideoSinkWindow");
        view_cls[0] = NSClassFromString(@"GstGLView");
        win_cls[1]  = NSClassFromString(@"GstGLNSWindow");
        view_cls[1] = NSClassFromString(@"GstGLNSView");
        if ((!win_cls[0] && !win_cls[1]) || (!view_cls[0] && !view_cls[1])) {
            am_log("matcher: class lookup failed win=[osx:%p glns:%p] view=[gl:%p glns:%p]",
                   win_cls[0], win_cls[1], view_cls[0], view_cls[1]);
        }
    } else if ((!win_cls[0] && !win_cls[1]) || (!view_cls[0] && !view_cls[1])) {
        /* 插件加载晚于首次调用时补查(查到即止, 不刷日志) */
        if (!win_cls[0])  win_cls[0]  = NSClassFromString(@"GstOSXVideoSinkWindow");
        if (!view_cls[0]) view_cls[0] = NSClassFromString(@"GstGLView");
        if (!win_cls[1])  win_cls[1]  = NSClassFromString(@"GstGLNSWindow");
        if (!view_cls[1]) view_cls[1] = NSClassFromString(@"GstGLNSView");
    }
    for (int i = 0; i < 2; i++) {
        if (win_cls[i] && [w isKindOfClass:win_cls[i]]) return 1;
    }
    for (int i = 0; i < 2; i++) {
        if (view_cls[i] && [w.contentView isKindOfClass:view_cls[i]]) return 1;
    }
    /* 保守兜底: GStreamer 自建窗口类名都以 "Gst" 开头; AppKit 的全屏过渡辅助窗口
       (_NSFullScreenTransitionOverlayWindow / NSToolbarFullScreenWindow 等)
       类名不含 Gst 前缀, 天然排除。到这里还不认的窗口一律不碰。 */
    @try {
        NSString *wc = NSStringFromClass([w class]);
        if ([wc hasPrefix:@"Gst"]) return 1;
    } @catch (NSException *e) {}
    return 0;
}

/* 上次发起原生全屏切换的时间(秒)。
   一次切换动画要 0.3~1 秒, 这期间 AppKit 会创建/销毁临时 overlay 窗口;
   动画没结束就再 toggle 一次, 会把过渡反复打断, 临时窗口被提前释放,
   而 AppKit 的显示周期还引用着它 -> EXC_BAD_ACCESS。
   所以两次发起之间必须留够间隔。 */
static double am_fs_last_toggle = 0;
static const double AM_FS_TOGGLE_MIN_INTERVAL = 3.0;

static int find_video_window(NSWindow **out_win, NSScreen **out_scr) {
    @try {
        NSApplication *app = [NSApplication sharedApplication];
        if (!app) return -1;
        for (NSWindow *w in [app windows]) {
            if (![w isVisible]) continue;
            if (!am_is_video_window(w)) continue;   /* 只要 GStreamer 的视频窗口 */
            if (am_last_win != w) {
                am_fs_last_toggle = 0;  /* 换了新窗口 => 允许重新发起 */
                /* 记录命中的是哪一类窗口: osxvideosink 与 glimagesink 的类名不同,
                   换窗口时打一次, 便于真机确认当前生效的是哪条渲染路径。 */
                NSString *wc = NSStringFromClass([w class]);
                NSString *cc = w.contentView ? NSStringFromClass([w.contentView class]) : @"(nil)";
                am_log("match: win class=%s content=%s", [wc UTF8String], [cc UTF8String]);
            }
            am_last_win = w;
            *out_win = w;
            *out_scr = [w screen] ?: [NSScreen mainScreen];
            return 1;
        }
    } @catch (NSException *e) {
        am_log("find_video_window: exception %s", [[e name] UTF8String]);
        return -1;
    }
    if (am_last_win) {
        /* 上次可见、现在不见了 => 整屏把它藏了 => 降级并把它救回来 */
        am_full_ok = 0;
        *out_win = am_last_win;
        *out_scr = [am_last_win screen] ?: [NSScreen mainScreen];
        return 2;
    }
    /* 一个可见窗口都没匹配上: 打印引擎实际看到的全部窗口, 诊断匹配为何失败。
       只在每次"从找不到到仍然找不到"时打印一次, 避免刷屏。 */
    static int miss_logged = 0;
    if (!miss_logged) {
        miss_logged = 1;
        @try {
            int idx = 0;
            for (NSWindow *w in [[NSApplication sharedApplication] windows]) {
                NSString *wc = NSStringFromClass([w class]);
                NSString *cc = w.contentView ? NSStringFromClass([w.contentView class]) : @"(nil)";
                am_log("find miss: win[%d] class=%s visible=%d content=%s",
                       idx++, [wc UTF8String], [w isVisible] ? 1 : 0, [cc UTF8String]);
            }
            if (idx == 0) am_log("find miss: [app windows] 为空");
        } @catch (NSException *e) {}
    }
    /* 窗口对象已经被销毁(弱引用已置 nil): 什么都不做, 等下一轮 */
    return 0;
}

/* 目标屏: AM_TARGET_SCREEN 为屏幕序号(0=主屏, 1=第二块...); 缺省或 -1 = 窗口所在屏 */
static NSScreen *am_target_screen(NSWindow *win) {
    const char *v = getenv("AM_TARGET_SCREEN");
    int idx = v ? atoi(v) : -1;
    if (idx >= 0) {
        NSArray *screens = [NSScreen screens];
        if (idx < (int)[screens count]) {
            NSScreen *s = [screens objectAtIndex:idx];
            if (s) return s;
        }
    }
    return [win screen] ?: [NSScreen mainScreen];
}

/* 必须在 Cocoa 主线程调用 */
static int fill_screen_on_main_thread(void) {
    @autoreleasepool {
        /* 对照开关: 设了 AM_NO_WINDOW_ADJUST=1 就完全不碰窗口。
           用来验证"停止投屏时闪退"到底是不是我们调整窗口引起的。 */
        const char *noadj = getenv("AM_NO_WINDOW_ADJUST");
        if (noadj && *noadj == '1') return 2;   /* 2 = 什么都不做 */
        NSWindow *win = nil;
        NSScreen *scr = nil;
        int r = find_video_window(&win, &scr);
        if (r <= 0) return r;
        if (!win || !scr) return 0;

        /* 窗口已经是 macOS 原生全屏时不要动它, 否则会被拽出全屏。
           注意: GstOSXVideoSinkWindow 并未实现 isFullScreen,
           直接调用会抛 unrecognized selector, 必须在 @try 内并先 respondsToSelector。 */
        /* 用 NSWindow 标准 API 判断原生全屏。
           (不能用 -isFullScreen: GstOSXVideoSinkWindow 没实现它,
            调用会抛 unrecognized selector -> 逃出 ObjC 边界 -> std::terminate -> 进程 abort) */
        if ([win styleMask] & NSWindowStyleMaskFullScreen) return 1;

        scr = am_target_screen(win);
        if (!scr) return 0;

        NSRect full = [scr frame];
        NSRect vis = [scr visibleFrame];
        if (NSIsEmptyRect(full) || NSIsEmptyRect(vis)) return -1;

        /* 铺满目标屏的整个区域。
           - 扩展屏: visibleFrame 就是整块屏(菜单栏与 Dock 只在主屏), 所以可以铺满整屏;
           - 主屏: 高度不能超过工作区(超过 GStreamer 会把窗口隐藏), 所以用工作区高度,
             并把顶边贴到屏幕顶端(盖住菜单栏), 底部留出 Dock 位置。
           坐标系: NSScreen/NSWindow 是左下角原点, 屏幕顶边 y = full.size.height。 */
        /* 目标: 占满整块屏幕(用户要的"全屏"), 高度=屏幕高, 顶边贴屏幕顶。
           若上一轮发现整屏把窗口藏了(am_full_ok=0), 则退回到工作区高度。
           坐标系: 左下角原点, 屏幕顶边 y = full.size.height。 */
        CGFloat h = am_full_ok ? full.size.height : vis.size.height;
        NSRect target = NSMakeRect(full.origin.x, full.origin.y + (full.size.height - h),
                                    full.size.width, h);
        @try {
            [win setFrame:target display:NO];
            /* 注意: 这里不要立刻用 isVisible 判断"是否被隐藏"。
               setFrame 之后窗口还没重新布局, isVisible 可能瞬时为 NO(实测会误判),
               于是刚设成整屏就被降级回去, 结果永远只是工作区大小。
               真正的判定交给下一轮: 下一轮如果连可见窗口都找不到,
               说明整屏确实把窗口藏了, 那时再降级并 orderFront 救回来。 */
        } @catch (NSException *e) {
            return -1;
        }
        return 1;
    }
}

/* 必须在 Cocoa 主线程调用: 按源分辨率 1:1 放置窗口, 不放大, 居中 */
static int fit_to_source_on_main_thread(int src_w, int src_h) {
    @autoreleasepool {
        if (src_w <= 0 || src_h <= 0) return -1;
        NSWindow *win = nil;
        NSScreen *scr = nil;
        int r = find_video_window(&win, &scr);
        if (r <= 0) return r;
        if (!win || !scr) return 0;

        scr = am_target_screen(win);
        if (!scr) return 0;
        if ([win styleMask] & NSWindowStyleMaskFullScreen) return 1;

        NSRect vis = [scr visibleFrame];
        if (NSIsEmptyRect(vis)) return -1;

        CGFloat scale = [scr backingScaleFactor];
        if (scale <= 0) scale = 1.0;

        /* 工作区能容纳的设备像素 */
        CGFloat work_dev_w = vis.size.width * scale;
        CGFloat work_dev_h = vis.size.height * scale;

        /* 只缩小, 绝不放大: f <= 1 */
        CGFloat f = 1.0;
        if ((CGFloat)src_w > work_dev_w) f = work_dev_w / (CGFloat)src_w;
        if ((CGFloat)src_h * f > work_dev_h) f = work_dev_h / (CGFloat)src_h;

        CGFloat target_w = (CGFloat)src_w * f / scale;
        CGFloat target_h = (CGFloat)src_h * f / scale;

        /* 居中于工作区 */
        CGFloat ox = vis.origin.x + (vis.size.width - target_w) / 2.0;
        CGFloat oy = vis.origin.y + (vis.size.height - target_h) / 2.0;
        NSRect target = NSMakeRect(ox, oy, target_w, target_h);

        @try {
            [win setFrame:target display:NO];
        } @catch (NSException *e) {
            return -1;
        }
        return 1;
    }
}

/* 把一段在主线程执行的代码跑起来, 并等待结果(带超时) */
static int run_on_main_thread_timeout(int (^block)(void), double timeout_sec) {
    if ([NSThread isMainThread]) {
        int r = -1;
        @try {
            r = block();
        } @catch (NSException *e) {
            r = -1;
        }
        return r;
    }
    /* 主线程忙时不要反复排队: 上一次还没执行完就跳过本次,
       否则每 200ms 排一个 block, 主线程执行不过来会堆积,
       窗口被反复 resize 会把 GStreamer 拖崩(真机实测过)。 */
    static int pending = 0;
    if (pending) return 0;
    pending = 1;
    __block int result = 0;
    __block BOOL done = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            @try {
                result = block();
            } @catch (NSException *e) {
                result = -1;
            }
            done = YES;
            dispatch_semaphore_signal(sem);
            pending = 0;
        }
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout_sec * NSEC_PER_SEC))) != 0) {
        /* 超时: block 仍会在主线程执行, 但这里不再等它 */
        return 0;
    }
    return done ? result : 0;
}

static int run_on_main_thread(int (^block)(void)) {
    return run_on_main_thread_timeout(block, 2.0);
}

/* 源宽高比与屏幕工作区是否接近(±18%)。
   接近时 1:1 显示基本等于铺满屏幕, 且不会有拉伸感; 差异大(如竖屏投横屏)时
   改用铺满+保持比例, 否则要么留大片黑边、要么严重变形。 */
static int aspect_close_on_main_thread(int src_w, int src_h) {
    if (src_w <= 0 || src_h <= 0) return 0;
    NSScreen *scr = nil;
    @try {
        scr = [NSScreen mainScreen];
    } @catch (NSException *e) {
        return 0;
    }
    if (!scr) return 0;
    NSRect vis = [scr visibleFrame];
    CGFloat scale = [scr backingScaleFactor];
    if (scale <= 0) scale = 1.0;
    double sw = (double)(vis.size.width * scale);
    double sh = (double)(vis.size.height * scale);
    if (sw <= 0 || sh <= 0) return 0;
    double sa = sw / sh;
    double va = (double)src_w / (double)src_h;
    if (sa < va) { double t = sa; sa = va; va = t; }
    return ((sa - va) / sa) < 0.18;
}

int macos_aspect_close(int src_w, int src_h) {
    return run_on_main_thread(^int { return aspect_close_on_main_thread(src_w, src_h); });
}

/* macOS 原生全屏(full screen): 窗口进入独立的 Space, 盖住菜单栏与 Dock。
   这是与"铺满工作区"完全不同的形态。之前的结论说 toggleFullScreen 不可用,
   但那其实只测过 zoom: 和 setFrame:, 没真测过 toggleFullScreen —— 这里补上,
   并且用 respondsToSelector + @try/@catch 兜住所有异常。 */
static int fullscreen_on_main_thread(void) {
    @autoreleasepool {
        /* 对照开关: 设了 AM_NO_WINDOW_ADJUST=1 就完全不碰窗口。
           (以前这个开关只在 fill 分支里判断, 全屏分支漏了,
            导致"完全不碰窗口"的对照实验其实一直在 toggleFullScreen, 结论不可信) */
        const char *noadj = getenv("AM_NO_WINDOW_ADJUST");
        if (noadj && *noadj == '1') return 2;   /* 2 = 什么都不做 */

        NSWindow *win = nil;
        NSScreen *scr = nil;
        int r = find_video_window(&win, &scr);
        am_log("fullscreen: find_video_window r=%d", r);
        if (r <= 0) return r;
        if (!win) return 0;
        @try {
            if (![win respondsToSelector:@selector(toggleFullScreen:)]) {
                return -1;
            }
            /* 幂等: 已经处于原生全屏时直接返回 1(确认态), 绝不再 toggle。
               否则 200ms 一次的轮询会让窗口反复进出全屏。 */
            if (([win styleMask] & NSWindowStyleMaskFullScreen) != 0) {
                am_log("fullscreen: confirmed fullscreen");
                return 1;
            }
            /* 上一次切换的动画还没结束 => 只等, 不再发起。
               反复发起会把 AppKit 的全屏过渡打断, 临时 overlay 窗口被提前释放,
               显示周期随后访问已释放的 contentView -> EXC_BAD_ACCESS。 */
            double now = CFAbsoluteTimeGetCurrent();
            if (now - am_fs_last_toggle < AM_FS_TOGGLE_MIN_INTERVAL) return 0;
            am_fs_last_toggle = now;
            am_log("fullscreen: issuing toggleFullScreen");
            [win toggleFullScreen:nil];
            return 0;   /* 已发起切换, 由下一次轮询确认是否真的进入 */
        } @catch (NSException *e) {
            return -1;
        }
    }
}

int macos_toggle_fullscreen(void) {
    return run_on_main_thread(^int { return fullscreen_on_main_thread(); });
}

int macos_fill_screen(void) {
    return run_on_main_thread(^int { return fill_screen_on_main_thread(); });
}

/* 管线销毁前先把视频窗口收拾干净(必须在主线程执行)。
 *
 * 为什么需要: GStreamer 的 osxvideosink 在管线拆掉时会
 *   [gstview release] -> [win close] -> [win release]
 * 直接把 NSWindow 释放掉。而 AppKit 的显示周期(NSDisplayCycleFlush)可能
 * 还引用着这个已释放的窗口, 下一次刷新就会读到野的 contentView ->
 * objc_msgSend 到 isa 被清零的对象 -> EXC_BAD_ACCESS @0x18。
 * 真机崩溃报告就是这个栈:
 *   NSDisplayCycleFlush -> -[NSWindow displayIfNeeded] -> -[NSView displayIfNeeded]
 *     -> -[NSView _oldDisplayRect...] -> -[NSWindow _verifyDefaultButtonCell:]
 *     -> objc_msgSend(野 contentView)
 *
 * 做法:
 *   1. 先退出原生全屏并等动画结束(否则全屏 Space 会在窗口释放之后才收尾);
 *   2. setContentView:nil —— 窗口之后被释放时, 不会再带着野指针;
 *      (引用计数是平的: gstview 原本被 alloc 和 setContentView 各持一次,
 *       这里放掉 setContentView 那一次, 之后 GStreamer 的 release 正好归零)
 *   3. orderOut 让它离开屏幕。
 * 返回: 1 = 已收拾, 0 = 没找到窗口, -1 = 出错 */
int macos_prepare_for_teardown(void) {
    /* 这里不用 run_on_main_thread: 它有"上一次没跑完就跳过"的保护,
       而拆管线前的收尾必须一定执行, 所以自己排队并等结果。 */
    __block int result = 0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            @try {
                NSWindow *win = nil;
                NSScreen *scr = nil;
                int r = find_video_window(&win, &scr);
                if (r <= 0 || !win) { result = 0; }
                else {
                    /* v1.3.1: contentView 的摘除与窗口的"墓碑化"已移入 GStreamer 插件
                       (libgstosxvideo.dylib 的 destroy 方法, 见源码 osxvideo-patched/)。
                       这里不能再 setContentView:nil —— 插件的 destroy 还会 release gstview,
                       我们先摘会让它对已释放对象再 release 一次, 反而制造野指针。 */
                    if (([win styleMask] & NSWindowStyleMaskFullScreen) != 0) {
                        [win toggleFullScreen:nil];
                        for (int i = 0; i < 30; i++) {   /* 最多等 1.5 秒退完全屏 */
                            usleep(50000);
                            if (([win styleMask] & NSWindowStyleMaskFullScreen) == 0) break;
                        }
                    }
                    [win orderOut:nil];
                    result = 1;
                }
                am_log("prepare_for_teardown: r=%d result=%d", r, result);
            } @catch (NSException *e) {
                result = -1;
            }
            dispatch_semaphore_signal(sem);
        }
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))) != 0) {
        return 0;
    }
    return result;
}

int macos_fit_to_source(int src_w, int src_h) {
    return run_on_main_thread(^int { return fit_to_source_on_main_thread(src_w, src_h); });
}

/* v1.4.0 高质量缩放: 计算 lanczos 预缩放目标(设备像素)。
 *
 * 背景: 管线里 videoscale 没有下游 caps 时是空操作(实测), 真正的放大发生在
 * sink 内部的 GL_LINEAR 双线性插值 —— Retina 全屏下 1080p 被双线性放大 ~2x,
 * 这是接收端画面发糊的根因。这里按窗口最终落位算出设备像素目标,
 * 让 lanczos 在管线内完成缩放, sink 只做 1:1 贴图。
 *
 * 目标矩形必须与各模式的窗口定位算法完全一致:
 *   fullscreen —— 原生全屏盖住整块 [scr frame];
 *   fill/auto  —— 与 fill_screen_on_main_thread 同式: 宽=整屏宽,
 *                 高= am_full_ok ? 整屏高 : 工作区高(含降级状态);
 *   stretch    —— 窗口同 fill, 但 sink force-aspect-ratio=FALSE, 目标=整窗(不保比例);
 *   fit        —— 窗口本身就是源分辨率 1:1, 无需预缩放(返回 0)。
 *
 * 已知边界: am_full_ok 的降级发生在首次 fill 尝试之后, 所以真机上第一个会话
 * 的目标可能按整屏高计算而窗口最终落在工作区高 —— 目标偏大时 sink 做轻微
 * 缩小(仍优于原始的双线性放大), 下一个会话起 am_full_ok 已收敛, 目标精确一致。
 *
 * 返回: 1 = out_w/out_h 有效(偶数); 0 = 跳过(fit 模式 / 已接近 1:1); -1 = 失败 */
static int prescale_target_on_main_thread(int src_w, int src_h, int *out_w, int *out_h) {
    @autoreleasepool {
        if (src_w <= 0 || src_h <= 0) return -1;
        const char *mode = getenv("AM_SCREEN_MODE");
        int want_fit = 0, want_stretch = 0, want_fullscreen = 0;
        if (mode) {
            if (strcmp(mode, "fit") == 0) want_fit = 1;
            else if (strcmp(mode, "stretch") == 0) want_stretch = 1;
            else if (strcmp(mode, "fullscreen") == 0) want_fullscreen = 1;
        }
        if (want_fit) return 0;

        /* 屏幕选择: 与 am_target_screen 规则一致。此刻视频窗口通常还没创建,
           跟随窗口(AM_TARGET_SCREEN=-1)时取主屏 screens[0] —— GStreamer 把窗口建在主屏。
           不能用 mainScreen: 它是"当前 key window 所在屏", 多屏时可能不是主屏。
           真机实证(2026-11-29, 双屏含 1920x1080 AirPlay 扩展屏): mainScreen 落到扩展屏,
           prescale 目标算成 496x1080, 而视频窗口实际建在内建主屏 -> 目标与落位不一致。 */
        NSScreen *scr = nil;
        const char *tv = getenv("AM_TARGET_SCREEN");
        int idx = tv ? atoi(tv) : -1;
        if (idx >= 0) {
            NSArray *screens = [NSScreen screens];
            if (idx < (int)[screens count]) scr = [screens objectAtIndex:idx];
        }
        if (!scr) {
            NSArray *screens = [NSScreen screens];
            scr = [screens count] ? [screens objectAtIndex:0] : [NSScreen mainScreen];
        }
        if (!scr) return -1;

        NSRect full = [scr frame];
        NSRect vis = [scr visibleFrame];
        if (NSIsEmptyRect(full) || NSIsEmptyRect(vis)) return -1;
        CGFloat scale = [scr backingScaleFactor];
        if (scale <= 0) scale = 1.0;

        NSRect win;
        if (want_fullscreen) {
            win = full;
        } else {
            /* 与 fill_screen_on_main_thread 的目标矩形完全同式(含 am_full_ok 降级) */
            CGFloat h = am_full_ok ? full.size.height : vis.size.height;
            win = NSMakeRect(full.origin.x, full.origin.y + (full.size.height - h),
                             full.size.width, h);
        }
        CGFloat pw = win.size.width * scale;
        CGFloat ph = win.size.height * scale;
        if (pw < 16 || ph < 16) return -1;

        CGFloat f = MIN(pw / (CGFloat)src_w, ph / (CGFloat)src_h);
        if (want_stretch) {
            /* 拉伸铺满: sink 不保比例, 目标 = 整窗设备像素 */
            *out_w = ((int)pw) & ~1;
            *out_h = ((int)ph) & ~1;
        } else {
            *out_w = ((int)(src_w * f)) & ~1;
            *out_h = ((int)(src_h * f)) & ~1;
            /* 目标与源几乎一致(±2%)时跳过: 缩放没有收益, 白耗 CPU */
            if (f > 0.98 && f < 1.02) {
                am_log("prescale_target: skip (scale %.3f near 1:1, src=%dx%d)", f, src_w, src_h);
                return 0;
            }
        }
        if (*out_w < 16 || *out_h < 16) return -1;
        am_log("prescale_target: mode=%s src=%dx%d win=%.0fx%.0f@%.1fx -> %dx%d (f=%.3f)",
               mode ? mode : "(fill)", src_w, src_h, win.size.width, win.size.height,
               scale, *out_w, *out_h, f);
        return 1;
    }
}

int macos_prescale_target(int src_w, int src_h, int *out_w, int *out_h) {
    /* run_on_main_thread 只回传 int, 目标尺寸经 __block 变量带出 */
    __block int ow = 0, oh = 0;
    int r = run_on_main_thread(^int { return prescale_target_on_main_thread(src_w, src_h, &ow, &oh); });
    if (r == 1 && ow >= 16 && oh >= 16) {
        *out_w = ow;
        *out_h = oh;
        return 1;
    }
    return (r < 0) ? -1 : 0;
}
