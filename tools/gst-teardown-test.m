/*
 * 目标机闪退复现程序: 只做一件事, 就是反复"建窗 -> 拆窗"。
 *
 * 背景(2026-11-28 真机崩溃报告):
 *   EXC_BAD_ACCESS @0x18, 崩在 AppKit 显示周期里:
 *     NSDisplayCycleFlush -> -[NSWindow displayIfNeeded] -> -[NSView _oldDisplayRect...]
 *       -> -[NSWindow _verifyDefaultButtonCell:] -> objc_msgSend(野 contentView)
 *   即: GStreamer 的 osxvideosink 在管线拆掉时释放了窗口, 而 AppKit 的显示周期
 *   还引用着这个已释放的窗口, 于是读到野的 contentView -> isa 被清零 -> 0x18 崩溃。
 *
 * 本程序用 videotestsrc + osxvideosink 走同一套"建窗/拆窗"路径, 每次循环后
 * 记录一轮结果, 用来在真机上快速验证各种修法是否真的消除了崩溃。
 *
 * 用法(在目标机上):
 *   open -a /tmp/GstTeardownTest.app --args <mode> <loops>
 *     mode 0 = 裸拆(基线, 预期会崩)
 *     mode 1 = 拆之前先在主线程把窗口的 contentView 摘掉
 *     mode 2 = 拆之前把窗口 orderOut(关掉)但不摘 contentView
 *   结果写到 /tmp/gst-teardown-test.log
 */
#import <Cocoa/Cocoa.h>
#include <gst/gst.h>
#include <gst/video/video.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define FW_PATH "/Applications/AirMirror-Monterey.app/Contents/Frameworks/GStreamer.framework"
#define LOG_PATH "/tmp/gst-teardown-test.log"

static int g_mode = 0;
static int g_loops = 20;
static FILE *g_logf = NULL;

static void logline(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  if (g_logf) {
    vfprintf(g_logf, fmt, ap);
    fputc('\n', g_logf);
    fflush(g_logf);
  }
  va_end(ap);
  va_start(ap, fmt);
  vfprintf(stderr, fmt, ap);
  va_end(ap);
}

/* 主线程上找 GStreamer 建的视频窗口 */
static NSWindow *find_video_window(void) {
  NSWindow *found = nil;
  for (NSWindow *w in [[NSApplication sharedApplication] windows]) {
    if (![w isVisible]) continue;
    if (![w.contentView isKindOfClass:[NSView class]]) continue;
    found = w;
    break;
  }
  return found;
}


/* ---- 复刻我们 App 的窗口挑选逻辑 ------------------------------------ */
/* 旧逻辑: 取 [app windows] 里第一个可见窗口 */
static NSWindow *pick_first_visible(void) {
  for (NSWindow *w in [[NSApplication sharedApplication] windows]) {
    if ([w isVisible]) return w;
  }
  return nil;
}

/* 新逻辑: 只认 GStreamer 建的视频窗口 */
static NSWindow *pick_video_window_by_class(void) {
  for (NSWindow *w in [[NSApplication sharedApplication] windows]) {
    if (![w isVisible]) continue;
    if (![[w class] isEqual:NSClassFromString(@"GstOSXVideoSinkWindow")]) continue;
    return w;
  }
  return nil;
}

/* 复刻 macos_fullscreen_try 的行为: 每 200ms 查一次, 没进全屏就 toggle */
static int g_poll_count = 0;
static NSString *g_poll_last = nil;
static int run_fullscreen_poll(int by_class, int ticks) {
  int entered = 0;
  for (int k = 0; k < ticks; k++) {
    g_usleep(200000);
    __block BOOL fs = NO;
    __block NSString *cls = @"none";
    dispatch_sync(dispatch_get_main_queue(), ^{
      NSWindow *w = by_class ? pick_video_window_by_class() : pick_first_visible();
      if (w) {
        cls = NSStringFromClass([w class]);
        fs = ([w styleMask] & NSWindowStyleMaskFullScreen) != 0;
        if (!fs) [w toggleFullScreen:nil];      /* 和我们 App 完全一致 */
      }
    });
    if (![cls isEqualToString:g_poll_last]) {
      logline("    POLL %d -> window=%s", k, [cls UTF8String]);
      g_poll_last = cls;
    }
    if (fs) { entered = 1; break; }
  }
  return entered;
}

static void *worker(void *arg) {
  (void) arg;
  for (int i = 0; i < g_loops; i++) {
    GError *err = NULL;
    GstElement *p = gst_parse_launch("videotestsrc is-live=true ! video/x-raw,width=1920,height=1080 ! videoconvert ! osxvideosink", &err);
    if (!p) {
      logline("ROUND %d parse failed: %s", i, err ? err->message : "?");
      return NULL;
    }
    gst_element_set_state(p, GST_STATE_PLAYING);
    g_usleep(1200000);   /* 让窗口出来并进入显示周期 */

    /* 统计窗口情况 */
    __block NSWindow *w = nil;
    __block NSString *desc = @"none";
    dispatch_sync(dispatch_get_main_queue(), ^{
      w = find_video_window();
      if (w) {
        desc = [NSString stringWithFormat:@"%@ content=%@",
                NSStringFromClass([w class]),
                NSStringFromClass([w.contentView class])];
      }
    });
    logline("ROUND %d before-teardown: %s winCount=%d", i, [desc UTF8String], (int)[[[NSApplication sharedApplication] windows] count]);
    /* AIRMIRROR 诊断: 复刻引擎的窗口匹配逻辑, 打印真实判定过程 */
    dispatch_sync(dispatch_get_main_queue(), ^{
      Class vc = NSClassFromString(@"GstOSXVideoSinkWindow");
      Class gc = NSClassFromString(@"GstGLView");
      logline("MATCHER: NSClassFromString(GstOSXVideoSinkWindow)=%p NSClassFromString(GstGLView)=%p",
              (__bridge void *)vc, (__bridge void *)gc);
      int idx = 0;
      for (NSWindow *x in [[NSApplication sharedApplication] windows]) {
        NSString *wc = NSStringFromClass([x class]);
        NSString *cc = x.contentView ? NSStringFromClass([x.contentView class]) : @"(nil)";
        int m = (vc && [x isKindOfClass:vc]) || (gc && [x.contentView isKindOfClass:gc]);
        logline("  win[%d] class=%s visible=%d content=%s matcher=%d", idx++,
                [wc UTF8String], [x isVisible] ? 1 : 0, [cc UTF8String], m);
      }
    });

    if (g_mode == 6 || g_mode == 7) {
      /* 复刻我们 App 的全屏轮询: 旧逻辑(6)取第一个可见窗口, 新逻辑(7)按类名认准视频窗口 */
      int by_class = (g_mode == 7) ? 1 : 0;
      int entered = run_fullscreen_poll(by_class, 150);
      logline("ROUND %d poll done entered=%d", i, entered);
    }

    if (g_mode >= 3) {
      /* 模拟我们 App 的原生全屏: toggleFullScreen: 是异步动画, 要等它真的生效 */
      dispatch_sync(dispatch_get_main_queue(), ^{
        NSWindow *win = find_video_window();
        if (win) [win toggleFullScreen:nil];
      });
      for (int k = 0; k < 30; k++) {
        g_usleep(100000);
        __block BOOL fs = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
          NSWindow *win = find_video_window();
          if (win) fs = ([win styleMask] & NSWindowStyleMaskFullScreen) != 0;
        });
        if (fs) break;
      }
      {
        __block BOOL fsnow = NO; __block int viscount = 0;
        dispatch_sync(dispatch_get_main_queue(), ^{
          NSWindow *win = find_video_window();
          if (win) fsnow = ([win styleMask] & NSWindowStyleMaskFullScreen) != 0;
          viscount = (int)[[[NSApplication sharedApplication] windows] count];
        });
        logline("ROUND %d fullscreen=%d winCount=%d", i, fsnow ? 1 : 0, viscount);
      dispatch_sync(dispatch_get_main_queue(), ^{
        for (NSWindow *x in [[NSApplication sharedApplication] windows]) {
          logline("    WIN class=%s visible=%d fullscreen=%d content=%s",
                  [NSStringFromClass([x class]) UTF8String],
                  [x isVisible] ? 1 : 0,
                  ([x styleMask] & NSWindowStyleMaskFullScreen) ? 1 : 0,
                  [NSStringFromClass([x.contentView class]) UTF8String]);
        }
      });

        if (g_mode == 5) g_usleep(3000000);   /* 等全屏动画稳定后再拆 */
      }
    }

    if (g_mode == 4) {
      /* 拆之前先退出全屏 */
      dispatch_sync(dispatch_get_main_queue(), ^{
        NSWindow *win = find_video_window();
        if (win) [win toggleFullScreen:nil];
      });
      g_usleep(1500000);
    }

    if (g_mode == 1) {
      dispatch_sync(dispatch_get_main_queue(), ^{
        NSWindow *win = find_video_window();
        if (win) [win setContentView:nil];       /* 摘掉 contentView, 避免窗口被释放后仍指向野视图 */
      });
    } else if (g_mode == 2) {
      dispatch_sync(dispatch_get_main_queue(), ^{
        NSWindow *win = find_video_window();
        if (win) [win orderOut:nil];              /* 只关掉, 不摘 contentView */
      });
    }

    gst_element_set_state(p, GST_STATE_NULL);   /* 触发 osxvideosink 的 destroy */
    gst_object_unref(p);
    g_usleep(700000);
    logline("ROUND %d teardown done", i);
  }
  logline("HARNESS_DONE mode=%d loops=%d", g_mode, g_loops);
  fflush(NULL);
  /* 必须真的退出: [NSApp run] 不会自己返回, 否则下次 open 只会激活旧实例 */
  exit(0);
  return NULL;
}

int main(int argc, char **argv) {
  if (argc > 1) g_mode = atoi(argv[1]);
  if (argc > 2) g_loops = atoi(argv[2]);

  setenv("GST_PLUGIN_SYSTEM_PATH", FW_PATH "/lib/gstreamer-1.0", 1);
  setenv("GST_PLUGIN_SCANNER", FW_PATH "/libexec/gstreamer-1.0/gst-plugin-scanner", 1);
  setenv("GST_REGISTRY", "/tmp/gst-teardown-registry.bin", 1);
  setenv("GST_REGISTRY_FORK", "no", 1);
  setenv("GST_PLUGIN_SYSTEM_PATH_1_0", FW_PATH "/lib/gstreamer-1.0", 1);

  g_logf = fopen(LOG_PATH, "w");
  logline("HARNESS_START mode=%d loops=%d pid=%d", g_mode, g_loops, getpid());
  gst_init(&argc, &argv);

  @autoreleasepool {
    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    pthread_t th;
    pthread_create(&th, NULL, worker, NULL);
    [app run];
  }
  return 0;
}
