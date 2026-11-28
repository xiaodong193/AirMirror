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

static int find_video_window(NSWindow **out_win, NSScreen **out_scr) {
    @try {
        NSApplication *app = [NSApplication sharedApplication];
        if (!app) return -1;
        for (NSWindow *w in [app windows]) {
            if (![w isVisible]) continue;
            am_last_win = w;
            *out_win = w;
            *out_scr = [w screen] ?: [NSScreen mainScreen];
            return 1;
        }
    } @catch (NSException *e) {
        return -1;
    }
    if (am_last_win) {
        /* 上次可见、现在不见了 => 整屏把它藏了 => 降级并把它救回来 */
        am_full_ok = 0;
        *out_win = am_last_win;
        *out_scr = [am_last_win screen] ?: [NSScreen mainScreen];
        return 2;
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
static int run_on_main_thread(int (^block)(void)) {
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
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC))) != 0) {
        /* 超时: block 仍会在主线程执行, 但这里不再等它 */
        return 0;
    }
    return done ? result : 0;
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
        NSWindow *win = nil;
        NSScreen *scr = nil;
        int r = find_video_window(&win, &scr);
        if (r <= 0) return r;
        if (!win) return 0;
        @try {
            if (![win respondsToSelector:@selector(toggleFullScreen:)]) {
                return -1;
            }
            [win toggleFullScreen:nil];
            return 1;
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

int macos_fit_to_source(int src_w, int src_h) {
    return run_on_main_thread(^int { return fit_to_source_on_main_thread(src_w, src_h); });
}
