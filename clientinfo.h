/*  AirMirror —— 投屏连接信息解析（纯 Foundation, 不依赖 AppKit, 便于单测）

    作用: 把 UxPlay 引擎的 stdout 日志流解析成「当前有没有客户端连上、
    客户端是谁、连的是哪台机、画面多大、投了多久」这些信息。

    数据来源(全部是引擎源码里 INFO 级别的日志, 已逐条核对):
      lib/raop.c:162              "Remote: %s"                     -> 客户端 IP
      lib/raop.c:159              "Local : %s"                     -> 本机 IP(忽略)
      uxplay.cpp:2808             "connection request from %s (%s) with deviceID = %s"
                                                              -> 设备名 / 型号 / deviceID
      renderers/video_renderer.c:1253
                                 "*** codec is %s: geometry is (w,h)=(%d,%d) (source); ..."
                                                              -> 编码 / 源分辨率
      lib/raop_rtp_mirror.c:909   "raop_rtp_mirror starting mirroring" -> 投屏开始
      lib/raop_rtp_mirror.c:208   "raop_rtp_mirror->running is no longer true" -> 投屏停止
      lib/raop_rtp_mirror.c:383   "raop_rtp_mirror tcp socket was closed by client ..." -> 投屏停止
    上面这些字符串已用 strings 在随包发布的引擎二进制里核对过, 逐字一致。 */
#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, AMClientState) {
    AMClientStateNone = 0,     /* 没有任何客户端 */
    AMClientStatePending = 1,  /* 客户端已经握手, 但画面还没开始 */
    AMClientStateActive = 2,   /* 正在投屏 */
};

/* 服务在跑、但还没有客户端时, 状态行显示的固定文案 */
extern NSString *const AMStatusWaiting;

@interface AMClientInfo : NSObject

@property (nonatomic, assign) AMClientState state;
@property (nonatomic, copy)   NSString *deviceName;    /* 设备名, 例如 "呆呆的 iPhone" */
@property (nonatomic, copy)   NSString *deviceModel;   /* 型号, 例如 "iPhone14,2" */
@property (nonatomic, copy)   NSString *deviceID;      /* AirPlay deviceID */
@property (nonatomic, copy)   NSString *clientIP;      /* 客户端 IP */
@property (nonatomic, copy)   NSString *codec;         /* "h264" / "h265" */
@property (nonatomic, assign) int sourceWidth;         /* 源画面宽 */
@property (nonatomic, assign) int sourceHeight;        /* 源画面高 */
@property (nonatomic, strong) NSDate   *activeSince;   /* 投屏开始时刻 */
@property (nonatomic, strong) NSDate   *pendingSince;  /* 客户端握手时刻 */

/* 清空(引擎重启 / 停止 / 退出时调用) */
- (void)reset;

/* 喂一段引擎日志。引擎 stdout 是按块来的, 内部按行缓冲, 跨块也能正确拼行。 */
- (void)feedLogChunk:(NSString *)chunk;

- (BOOL)isActive;

/* 状态行文案(状态栏 / 窗口标题行) */
- (NSString *)statusText;
/* "呆呆的 iPhone（iPhone14,2）", 拿不到就返回 nil */
- (NSString *)deviceDisplay;
/* "1170 × 2532", 没有就返回 nil */
- (NSString *)resolutionText;
/* "00:01:23", 没在投屏就返回 nil */
- (NSString *)durationText;

/* 客户端握手了但一直没开始投屏(例如用户在手机上取消了), 超过 seconds 还没起流,
   就把状态收回成「无客户端」, 免得界面一直挂着一条已经不存在的「已连接」。
   正在投屏(Active)时不受影响。返回 YES 表示状态被改掉了。 */
- (BOOL)expirePendingIfOlderThan:(NSTimeInterval)seconds;

@end
