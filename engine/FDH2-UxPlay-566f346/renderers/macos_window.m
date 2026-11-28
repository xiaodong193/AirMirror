/*
 * macOS: 把 GStreamer 的视频窗口铺满主屏幕工作区。
 *
 * 为什么不用 toggleFullScreen:
 *   GstMacOSXWindow 不支持 macOS 的原生全屏, 调用 toggleFullScreen: 会抛 ObjC 异常
 *   (实测直接 abort 掉进程)。所以这里只改窗口 frame, 把画面铺满屏幕工作区
 *   (visibleFrame, 不遮挡菜单栏与 Dock)。
 *
 * 所有 Cocoa 调用都包在 @try/@catch 里: 任何异常都不会影响投屏主流程。
 *
 * 返回值: 1 = 已铺满, 0 = 暂未找到可见窗口(可稍后重试), -1 = 发生异常(放弃)
 */
#import <Cocoa/Cocoa.h>

int macos_fill_screen(void) {
    @autoreleasepool {
        @try {
            NSApplication *app = [NSApplication sharedApplication];
            if (!app) return -1;
            NSArray *wins = [app windows];
            for (NSWindow *w in wins) {
                if (![w isVisible]) continue;
                NSScreen *scr = [w screen];
                if (!scr) scr = [NSScreen mainScreen];
                if (!scr) continue;
                NSRect target = [scr visibleFrame];
                [w setFrame:target display:YES];
                return 1;
            }
            return 0;
        } @catch (NSException *e) {
            return -1;
        }
    }
}
