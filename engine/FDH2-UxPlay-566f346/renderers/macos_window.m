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
static int find_video_window(NSWindow **out_win, NSScreen **out_scr) {
    @try {
        NSApplication *app = [NSApplication sharedApplication];
        if (!app) return -1;
        for (NSWindow *w in [app windows]) {
            if (![w isVisible]) continue;
            *out_win = w;
            *out_scr = [w screen] ?: [NSScreen mainScreen];
            return 1;
        }
    } @catch (NSException *e) {
        return -1;
    }
    return 0;
}

/* 必须在 Cocoa 主线程调用 */
static int fill_screen_on_main_thread(void) {
    @autoreleasepool {
        NSWindow *win = nil;
        NSScreen *scr = nil;
        int r = find_video_window(&win, &scr);
        if (r <= 0) return r;
        if (!win || !scr) return 0;

        NSRect full = [scr frame];
        NSRect vis = [scr visibleFrame];
        if (NSIsEmptyRect(full) || NSIsEmptyRect(vis)) return -1;

        /* 高度取工作区高度(超过就会让 GStreamer 隐藏窗口), 顶部上移到屏幕顶 */
        NSRect target = NSMakeRect(0.0, 0.0, full.size.width, vis.size.height);
        @try {
            [win setFrame:target display:NO];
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
        return block();
    }
    __block int result = 0;
    __block BOOL done = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            result = block();
            done = YES;
            dispatch_semaphore_signal(sem);
        }
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC))) != 0) {
        return 0;
    }
    return done ? result : 0;
}

int macos_fill_screen(void) {
    return run_on_main_thread(^int { return fill_screen_on_main_thread(); });
}

int macos_fit_to_source(int src_w, int src_h) {
    return run_on_main_thread(^int { return fit_to_source_on_main_thread(src_w, src_h); });
}
