/*
 * macOS: 把 GStreamer 的视频窗口铺满主屏幕工作区。
 *
 * 真机实测踩坑 (macOS 12.7.6 + GStreamer 1.24 官方框架, GstOSXVideoSinkWindow):
 *  1. toggleFullScreen: 抛 ObjC 异常, 进程直接 abort —— 不能用。
 *  2. zoom: 抛 NSInternalInconsistencyException —— 不能用。
 *  3. setFrame:display:{YES,NO} 抛
 *       NSInternalInconsistencyException:
 *       "NSWindow drag regions should only be invalidated on the Main Thread!"
 *     关键: UxPlay 通过 g_timeout_add 在 GLib 主循环线程里调用本函数,
 *     该线程不是 Cocoa 主线程 (实测 isMainThread=0), 所以任何 setFrame 都会抛。
 *  4. 在主线程上 setFrame:display:NO 可以正常工作 (实测 frame 与 visibleFrame 一致)。
 *
 * 结论: 必须把整个窗口操作搬到 Cocoa 主线程执行; 跨线程时用信号量等待结果(带超时)。
 *       所有 Cocoa 调用仍包在 @try/@catch 里, 异常不影响投屏主流程。
 *
 * 返回值: 1 = 已铺满, 0 = 暂未完成/稍后重试, -1 = 明确失败(放弃)
 */
#import <Cocoa/Cocoa.h>

/* 必须在 Cocoa 主线程调用 */
static int fill_on_main_thread(void) {
    @autoreleasepool {
        NSWindow *win = nil;
        NSRect target = NSZeroRect;
        @try {
            NSApplication *app = [NSApplication sharedApplication];
            if (!app) return -1;
            for (NSWindow *w in [app windows]) {
                if (![w isVisible]) continue;
                NSScreen *scr = [w screen] ?: [NSScreen mainScreen];
                if (!scr) continue;
                win = w;
                target = [scr visibleFrame];
                break;
            }
        } @catch (NSException *e) {
            return -1;
        }
        if (!win) return 0;
        if (NSIsEmptyRect(target)) return -1;

        @try {
            [win setFrame:target display:NO];
        } @catch (NSException *e) {
            return -1;
        }
        /* 尽力重绘, 失败不影响已落定的 frame */
        @try { [win setFrame:target display:YES]; } @catch (NSException *e) { }
        return 1;
    }
}

int macos_fill_screen(void) {
    if ([NSThread isMainThread]) {
        return fill_on_main_thread();
    }
    __block int result = 0;
    __block BOOL done = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            result = fill_on_main_thread();
            done = YES;
            dispatch_semaphore_signal(sem);
        }
    });
    /* 主线程忙时不要卡太久, 让调用方稍后重试 */
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC))) != 0) {
        return 0;
    }
    return done ? result : 0;
}
