/*  AirMirror —— 连接信息解析器的自测程序(真跑, 有断言, 失败退出码非 0)
    编译: clang -fobjc-arc -framework Foundation clientinfo.m tools/selftest-clientinfo.m -o /tmp/am-selftest
    运行: /tmp/am-selftest
    可选: /tmp/am-selftest <真实引擎日志文件>   把抓到的真实 stdout 逐行喂进去, 看解析结果 */
#import <Foundation/Foundation.h>
#import "clientinfo.h"

static int gFail = 0, gPass = 0;

static void check(BOOL ok, NSString *what, NSString *got) {
    if (ok) { gPass++; printf("  PASS  %s\n", what.UTF8String); }
    else    { gFail++; printf("  FAIL  %s   (实际: %s)\n", what.UTF8String,
                              got ? got.UTF8String : "(nil)"); }
}

static void checkEq(NSString *got, NSString *want, NSString *what) {
    BOOL ok = (got == want) || [got isEqualToString:want];
    check(ok, what, got);
}

/* 引擎日志里的真实行(逐字取自引擎源码) */
static NSString *const L_REMOTE   = @"Remote: 192.168.1.23";
static NSString *const L_DEVICE   = @"connection request from 呆呆的 iPhone (iPhone14,2) with deviceID = AA:BB:CC:DD:EE:FF";
static NSString *const L_GEO      = @"*** codec is h264: geometry is (w,h)=(1170,2532) (source); (x,y)=(0,0); (w,h)=(1170,2532)";
static NSString *const L_START    = @"raop_rtp_mirror starting mirroring";
static NSString *const L_STOP1    = @"raop_rtp_mirror->running is no longer true";
static NSString *const L_STOP2    = @"*** ERROR: raop_rtp_mirror tcp socket was closed by client (recv returned 0)";

int main(int argc, const char **argv) {
    @autoreleasepool {
        printf("=== AirMirror 连接信息解析器自测 ===\n");

        /* --- T1 初始状态 --- */
        AMClientInfo *ci = [[AMClientInfo alloc] init];
        check(ci.state == AMClientStateNone, @"T1 初始为无客户端", @"state != None");
        checkEq([ci statusText], AMStatusWaiting, @"T1 初始状态文案 = 等待投屏");
        check([ci durationText] == nil, @"T1 未连接时没有时长", [ci durationText]);

        /* --- T2 只有 Remote: 不算已连接 --- */
        [ci feedLogChunk:[L_REMOTE stringByAppendingString:@"\n"]];
        check(ci.state == AMClientStateNone, @"T2 只出现 Remote: 时仍是未连接(不能据此判定连上)", @"state != None");
        checkEq(ci.clientIP, @"192.168.1.23", @"T2 Remote: 解析出客户端 IP");

        /* --- T3 设备身份 --- */
        [ci feedLogChunk:[L_DEVICE stringByAppendingString:@"\n"]];
        check(ci.state == AMClientStatePending, @"T3 识别到连接请求后进入 Pending", nil);
        checkEq(ci.deviceName, @"呆呆的 iPhone", @"T3 设备名");
        checkEq(ci.deviceModel, @"iPhone14,2", @"T3 设备型号");
        checkEq(ci.deviceID, @"AA:BB:CC:DD:EE:FF", @"T3 deviceID");
        check([[ci statusText] containsString:@"已连接"], @"T3 Pending 状态文案含「已连接」", [ci statusText]);

        /* --- T4 编码与分辨率 --- */
        [ci feedLogChunk:[L_GEO stringByAppendingString:@"\n"]];
        checkEq(ci.codec, @"h264", @"T4 编码");
        check(ci.sourceWidth == 1170 && ci.sourceHeight == 2532, @"T4 源分辨率 1170x2532", nil);
        checkEq([ci resolutionText], @"1170 × 2532", @"T4 分辨率文案");

        /* --- T5 投屏开始 --- */
        [ci feedLogChunk:[L_START stringByAppendingString:@"\n"]];
        check(ci.state == AMClientStateActive, @"T5 投屏开始后进入 Active", nil);
        checkEq([ci statusText], @"投屏中：呆呆的 iPhone（iPhone14,2） · 192.168.1.23 · 1170 × 2532",
                @"T5 Active 状态文案含设备/IP/分辨率");
        check([ci durationText] != nil, @"T5 Active 时有时长", [ci durationText]);

        /* --- T6 断开(两种引擎日志) --- */
        [ci feedLogChunk:[L_STOP1 stringByAppendingString:@"\n"]];
        check(ci.state == AMClientStateNone, @"T6 停止日志 A 后回到未连接", nil);
        checkEq([ci statusText], AMStatusWaiting, @"T6 断开后状态文案回到等待投屏");
        [ci feedLogChunk:[L_DEVICE stringByAppendingString:@"\n"]];
        [ci feedLogChunk:[L_START stringByAppendingString:@"\n"]];
        check(ci.state == AMClientStateActive, @"T6 重新连上后回到 Active", nil);
        [ci feedLogChunk:[L_STOP2 stringByAppendingString:@"\n"]];
        check(ci.state == AMClientStateNone, @"T6 停止日志 B(客户端断开)后回到未连接", nil);

        /* --- T7 跨 chunk 拆行(日志被切成任意块) --- */
        AMClientInfo *ci2 = [[AMClientInfo alloc] init];
        NSString *whole = [NSString stringWithFormat:@"%@\n%@\n%@\n%@\n",
                           L_REMOTE, L_DEVICE, L_GEO, L_START];
        for (NSUInteger i = 0; i < whole.length; i += 7) {
            NSUInteger len = MIN((NSUInteger)7, whole.length - i);
            [ci2 feedLogChunk:[whole substringWithRange:NSMakeRange(i, len)]];
        }
        check(ci2.state == AMClientStateActive, @"T7 每 7 字符切一块也能拼出 Active", nil);
        checkEq(ci2.deviceName, @"呆呆的 iPhone", @"T7 跨块拼接后设备名正确");
        checkEq(ci2.clientIP, @"192.168.1.23", @"T7 跨块拼接后 IP 正确");
        check(ci2.sourceWidth == 1170 && ci2.sourceHeight == 2532, @"T7 跨块拼接后分辨率正确", nil);

        /* --- T8 乱序: 先来 IP / 后来说是哪台设备, 也要能拼上 --- */
        AMClientInfo *ci3 = [[AMClientInfo alloc] init];
        [ci3 feedLogChunk:[L_START stringByAppendingString:@"\n"]];
        [ci3 feedLogChunk:[L_DEVICE stringByAppendingString:@"\n"]];
        check(ci3.state == AMClientStateActive, @"T8 先投屏后报身份, 状态仍是 Active", nil);
        checkEq(ci3.deviceName, @"呆呆的 iPhone", @"T8 乱序时设备名仍能解析");

        /* --- T9 reset(引擎重启/停止) --- */
        [ci3 reset];
        check(ci3.state == AMClientStateNone && ci3.deviceName == nil && ci3.clientIP == nil,
              @"T9 reset 后清空全部连接信息", nil);

        /* --- T10 无关日志不影响状态 --- */
        AMClientInfo *ci4 = [[AMClientInfo alloc] init];
        [ci4 feedLogChunk:@"Local : 192.168.1.5\n"];
        [ci4 feedLogChunk:@"******\"nohold\" feature: switch to new connection request from 192.168.1.23\n"];
        [ci4 feedLogChunk:@"*** WARNING: rejecting new connection request from 192.168.1.23\n"];
        [ci4 feedLogChunk:@"Client authentication success\n"];
        check(ci4.state == AMClientStateNone, @"T10 无关日志不会误判为已连接", nil);

        /* --- T11 时长格式 --- */
        AMClientInfo *ci5 = [[AMClientInfo alloc] init];
        [ci5 feedLogChunk:[L_START stringByAppendingString:@"\n"]];
        NSString *dur = [ci5 durationText];
        NSRegularExpression *reDur = [NSRegularExpression
            regularExpressionWithPattern:@"^[0-9]{2}:[0-9]{2}$" options:0 error:nil];
        check([reDur firstMatchInString:dur options:0 range:NSMakeRange(0, dur.length)] != nil,
              @"T11 时长格式 mm:ss", dur);

        /* --- T16/T17 引擎销毁镜像线程时的几种错误写法 --- */
        AMClientInfo *ciE = [[AMClientInfo alloc] init];
        [ciE feedLogChunk:[L_START stringByAppendingString:@"\n"]];
        check(ciE.state == AMClientStateActive, @"T16 投屏中", nil);
        [ciE feedLogChunk:@"*** ERROR: raop_rtp_mirror error in select 9 Bad file descriptor\n"];
        check(ciE.state == AMClientStateNone, @"T16 select 出错 => 断开", nil);

        [ciE feedLogChunk:[L_START stringByAppendingString:@"\n"]];
        [ciE feedLogChunk:@"*** ERROR: raop_rtp_mirror error  in header recv: 9 Bad file descriptor\n"];
        check(ciE.state == AMClientStateNone, @"T17 双空格的 error 写法也能判为断开", nil);

        [ciE feedLogChunk:[L_START stringByAppendingString:@"\n"]];
        [ciE feedLogChunk:@"*** ERROR: raop_rtp_mirror error in accept 48 Address already in use\n"];
        check(ciE.state == AMClientStateNone, @"T17 accept 出错也能判为断开", nil);

        /* --- T13/T14/T15 握手后一直不投屏的过期处理 --- */
        AMClientInfo *ciP = [[AMClientInfo alloc] init];
        [ciP feedLogChunk:[L_DEVICE stringByAppendingString:@"\n"]];
        check(ciP.state == AMClientStatePending, @"T13 握手后处于 Pending", nil);
        check([ciP expirePendingIfOlderThan:60] == NO, @"T13 未到 60 秒不过期", nil);
        [NSThread sleepForTimeInterval:0.05];
        check([ciP expirePendingIfOlderThan:0.01] == YES, @"T13 超时后过期(返回 YES)", nil);
        check(ciP.state == AMClientStateNone, @"T13 过期后回到无客户端", nil);
        check([ciP statusText] == nil ? NO : [[ciP statusText] isEqualToString:AMStatusWaiting],
              @"T13 过期后状态文案回到等待投屏", [ciP statusText]);

        AMClientInfo *ciA = [[AMClientInfo alloc] init];
        [ciA feedLogChunk:[L_DEVICE stringByAppendingString:@"\n"]];
        [ciA feedLogChunk:[L_START stringByAppendingString:@"\n"]];
        check([ciA expirePendingIfOlderThan:0] == NO, @"T14 正在投屏时不受过期影响", nil);
        check(ciA.state == AMClientStateActive, @"T14 仍是 Active", nil);

        /* --- T12(可选)喂真实抓到的引擎日志 --- */
        if (argc > 1) {
            NSString *path = [NSString stringWithUTF8String:argv[1]];
            NSString *log = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
            if (log) {
                AMClientInfo *ciR = [[AMClientInfo alloc] init];
                [ciR feedLogChunk:log];
                printf("  真实日志 %s -> state=%ld name=%s model=%s ip=%s %dx%d status=%s\n",
                       path.lastPathComponent.UTF8String, (long)ciR.state,
                       ciR.deviceName.UTF8String ?: "", ciR.deviceModel.UTF8String ?: "",
                       ciR.clientIP.UTF8String ?: "", ciR.sourceWidth, ciR.sourceHeight,
                       [ciR statusText].UTF8String);
            } else {
                printf("  !! 读不到日志文件 %s\n", path.UTF8String);
                gFail++;
            }
        }

        printf("\n结果: %d 通过, %d 失败\n", gPass, gFail);
        return gFail ? 1 : 0;
    }
}
