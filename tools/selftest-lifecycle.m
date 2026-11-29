/*  AirMirror —— 引擎生命周期策略的自测程序(真跑, 有断言, 失败退出码非 0)
    编译: clang -fobjc-arc -framework Foundation -I. lifecycle.m tools/selftest-lifecycle.m -o /tmp/am-lifecycle
    运行: /tmp/am-lifecycle

    每个缺陷都写成 A/B: 同一个场景、同一组参数, 一边跑 v1.4.2 的旧实现(Legacy*),
    一边跑修好的实现, 两边结果并排打出来。
    「旧实现」那一侧的断言是有意为之的复现断言: 它们必须成立,
    否则说明这个测试根本没在复现原来的缺陷, 结论就不可信。 */
#import <Foundation/Foundation.h>
#import "lifecycle.h"
#import <dispatch/dispatch.h>
#include <math.h>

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

static const char *YN(BOOL b) { return b ? "是" : "否"; }
static const char *YNN(BOOL b) { return b ? "YES" : "NO"; }

/* ====================== v1.4.2 的旧实现(仅用于 A/B 对照) ====================== */

/* 旧的重启策略:
   · 「服务应该运行」标志只在成功启动时置位, 用户点「停止」时从不清除;
   · 重启计数在每次(重)启动时无条件清零 —— 自动拉起也走同一条 StartEngine 路径。 */
@interface LegacyRestartPolicy : NSObject
@property (nonatomic) int restartCount;
@property (nonatomic) BOOL serviceShouldRun;
- (void)noteStart;                                  /* 每次(重)启动都调用, 包括自动拉起 */
- (BOOL)shouldRestartAfterExitCode:(int)code;
@end

@implementation LegacyRestartPolicy
- (void)noteStart { self.serviceShouldRun = YES; self.restartCount = 0; }
- (BOOL)shouldRestartAfterExitCode:(int)code {
    if (!self.serviceShouldRun) return NO;
    if (code == 0) return NO;
    self.restartCount++;
    return self.restartCount <= 5;
}
@end

/* 旧的引擎进程归属: 退出回调无条件 self.task = nil */
@interface LegacyEngineHandle : NSObject
@property (nonatomic, strong) NSTask *task;
- (BOOL)handleExitOfTask:(NSTask *)task status:(int)status;
@end

@implementation LegacyEngineHandle
- (BOOL)handleExitOfTask:(NSTask *)task status:(int)status {
    self.task = nil;      /* v1.4.2: 不管退出的是哪个进程, 一律清空 */
    return YES;
}
@end

/* 旧的停引擎: 延迟任务读的是「当前那个 task」(可变引用) */
static NSTask *gLegacyCurrentTask = nil;
static void LegacyRequestStop(NSTask *task) {
    [task interrupt];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        NSTask *cur = gLegacyCurrentTask;      /* ← v1.4.2 的 bug: 读的是可变引用 */
        if (cur && cur.isRunning) [cur terminate];
    });
}

/* ============================ 进程级测试辅助 ============================ */

/* 起一个忽略 SIGINT 的进程: trap '' INT 之后 exec, SIG_IGN 会跨 exec 保留,
   所以 interrupt 打不死它, 只能靠 SIGTERM —— 这样才能观察「延迟任务打到了谁」。 */
static NSTask *LaunchIgnoringINT(void) {
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = @"/bin/sh";
    t.arguments = @[@"-c", @"trap '' INT; exec sleep 30"];
    @try { [t launch]; } @catch (NSException *e) { return nil; }
    return t;
}
static NSTask *LaunchPlainSleep(void) {
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = @"/bin/sh";
    t.arguments = @[@"-c", @"exec sleep 30"];
    @try { [t launch]; } @catch (NSException *e) { return nil; }
    return t;
}
static void KillTask(NSTask *t) { if (t && t.isRunning) [t terminate]; }

/* 转主线程 run loop, 让 dispatch_after 的延迟任务真的跑到。
   注意: [[NSRunLoop runMode:beforeDate:] 处理到任一 source 就会提前返回,
   早退时 3 秒后的延迟任务还没到点就被丢掉了 —— 这里切成小片轮询到截止时间。 */
static void SpinRunLoop(NSTimeInterval seconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([deadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        printf("=== AirMirror 引擎生命周期自测 ===\n");

        /* ---------- D1 用户点「停止」后引擎被杀, 不该被自动拉起 ---------- */
        printf("\n-- D1 用户点「停止」后引擎被杀(退出码 9 = SIGKILL) --\n");
        LegacyRestartPolicy *lg1 = [[LegacyRestartPolicy alloc] init];
        [lg1 noteStart];                                       /* 用户启动 */
        BOOL lgRestart = [lg1 shouldRestartAfterExitCode:9];    /* 停止后引擎被信号杀死 */
        AMRestartPolicy *fx1 = [[AMRestartPolicy alloc] init];
        [fx1 noteUserStart];
        [fx1 noteUserStop];                                    /* 用户点「停止」 */
        BOOL fxRestart = [fx1 shouldRestartAfterExitCode:9];
        printf("  旧实现: 还会拉起 = %s\n", YN(lgRestart));
        printf("  修复后: 还会拉起 = %s\n", YN(fxRestart));
        check(lgRestart == YES, @"D1 旧实现确实会在用户停止后把服务拉起来(A/B 复现)", @(lgRestart).stringValue);
        check(fxRestart == NO,  @"D1 修复后用户停止即不再自动拉起", @(fxRestart).stringValue);

        AMRestartPolicy *fx1b = [[AMRestartPolicy alloc] init];
        [fx1b noteUserStart];
        check([fx1b shouldRestartAfterExitCode:0] == NO, @"D1 正常退出(码 0)不自动拉起", nil);
        check(fx1b.maxRestarts == 5, @"D1 自动拉起上限仍是 5 次", nil);

        /* ---------- D2 引擎连续异常退出时的自动拉起次数 ---------- */
        printf("\n-- D2 引擎连续异常退出(码 1)时的自动拉起次数 --\n");
        LegacyRestartPolicy *lg2 = [[LegacyRestartPolicy alloc] init];
        int lgYes = 0;
        for (int i = 0; i < 8; i++) {
            [lg2 noteStart];                                    /* 旧实现: 自动拉起也走这里, 计数被清零 */
            if ([lg2 shouldRestartAfterExitCode:1]) lgYes++;
        }
        AMRestartPolicy *fx2 = [[AMRestartPolicy alloc] init];
        [fx2 noteUserStart];                                    /* 用户主动启动时清零一次 */
        int fxYes = 0;
        for (int i = 0; i < 8; i++) {
            if ([fx2 shouldRestartAfterExitCode:1]) fxYes++;     /* 自动拉起不再清零 */
        }
        printf("  旧实现: 8 次异常退出中被拉起 %d 次(永远停在第 1/5 次)\n", lgYes);
        printf("  修复后: 8 次异常退出中被拉起 %d 次(上限 %d, 计数停在 %d)\n",
               fxYes, fx2.maxRestarts, fx2.restartCount);
        check(lgYes == 8, @"D2 旧实现的崩溃循环永不收敛(A/B 复现)",
              [NSString stringWithFormat:@"%d 次", lgYes]);
        check(fxYes == 5, @"D2 修复后最多自动拉起 5 次",
              [NSString stringWithFormat:@"%d 次", fxYes]);
        check(fx2.restartCount == 5, @"D2 修复后计数停在 5",
              [NSString stringWithFormat:@"%d", fx2.restartCount]);
        [fx2 noteUserStart];
        check(fx2.restartCount == 0, @"D2 用户再次主动启动后计数清零",
              [NSString stringWithFormat:@"%d", fx2.restartCount]);

        /* ---------- D4 音画同步: 界面「秒」-> 引擎「毫秒」 ---------- */
        printf("\n-- D4 音画同步参数单位 --\n");
        NSString *legacyArg = @"0.1";                            /* v1.4.2: 界面值原样传给引擎 */
        NSString *fixedArg  = AMVsyncEngineArg(@"0.1");
        double legacyMs = legacyArg.doubleValue;                /* 引擎按毫秒解释 */
        double fixedMs  = fixedArg.doubleValue;
        printf("  旧实现: 界面 0.1 秒 -> 引擎 \"%s\" -> 实际偏移 %.4f 毫秒\n",
               legacyArg.UTF8String, legacyMs);
        printf("  修复后: 界面 0.1 秒 -> 引擎 \"%s\" -> 实际偏移 %.0f 毫秒\n",
               fixedArg.UTF8String, fixedMs);
        check([legacyArg isEqualToString:@"0.1"], @"D4 旧实现原样透传 0.1(A/B 复现)", legacyArg);
        check(fabs(legacyMs - 0.1) < 1e-9, @"D4 旧实现实际只偏移 0.1 毫秒(A/B 复现)",
              [NSString stringWithFormat:@"%.4f 毫秒", legacyMs]);
        check(fixedMs == 100.0, @"D4 修复后 0.1 秒 = 100 毫秒", fixedArg);
        checkEq(AMVsyncEngineArg(@"no"), @"no", @"D4 「最低延迟」档仍传 no");
        checkEq(AMVsyncEngineArg(@"0"), @"0", @"D4 「标准同步」档传 0");
        checkEq(AMVsyncEngineArg(@"0.2"), @"200", @"D4 「最稳」档 0.2 秒 = 200 毫秒");
        check(AMVsyncEngineArg(nil) == nil, @"D4 空值不产生参数", nil);
        check(AMVsyncEngineArg(@"") == nil, @"D4 空串不产生参数", nil);

        /* ---------- D5 引擎日志跨会话串扰 ---------- */
        printf("\n-- D5 引擎日志的跨会话串扰 --\n");
        NSData *half = [@"引擎崩溃" dataUsingEncoding:NSUTF8StringEncoding];
        NSMutableData *shared = [NSMutableData data];
        [shared appendData:half];                                /* 旧实现: 两轮共用一个缓冲 */
        [shared appendData:[@"了\n" dataUsingEncoding:NSUTF8StringEncoding]];
        NSString *legacyText = AMEngineTakeCompleteText(shared);

        AMEngineLogBuffer *b1 = [[AMEngineLogBuffer alloc] init];
        AMEngineLogBuffer *b2 = [[AMEngineLogBuffer alloc] init];
        [b1 appendData:half];                                   /* 修复后: 每轮一个独立缓冲 */
        [b2 appendData:[@"了\n" dataUsingEncoding:NSUTF8StringEncoding]];
        NSString *fixedRound2 = [b2 takeCompleteText];
        NSString *fixedRound1 = [b1 takeCompleteText];

        printf("  旧实现(共享缓冲): 第二轮读到 \"%s\"\n",
               [legacyText stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]].UTF8String);
        printf("  修复后(每轮独立): 第二轮读到 \"%s\"\n",
               [fixedRound2 stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]].UTF8String);
        check([legacyText containsString:@"引擎崩溃了"], @"D5 旧实现把上一轮的半行粘进这一轮(A/B 复现)", legacyText);
        checkEq(fixedRound2, @"了\n", @"D5 修复后第二轮只吐自己那一行");
        check(fixedRound1 == nil, @"D5 修复后上一轮的半行留在自己的缓冲里", fixedRound1);
        check(b1.pendingBytes == half.length, @"D5 修复后上一轮半行字节数不变",
              [NSString stringWithFormat:@"%lu / %lu", (unsigned long)b1.pendingBytes, (unsigned long)half.length]);

        /* ---------- D7 旧引擎进程晚退出, 不能动当前引擎 ---------- */
        printf("\n-- D7 旧引擎进程晚退出 --\n");
        NSTask *oldProc = LaunchPlainSleep();
        NSTask *newProc = LaunchPlainSleep();
        LegacyEngineHandle *lgH = [[LegacyEngineHandle alloc] init];
        lgH.task = newProc;
        BOOL lgIsCurrent = [lgH handleExitOfTask:oldProc status:9];
        AMEngineHandle *fxH = [[AMEngineHandle alloc] init];
        [fxH adoptTask:oldProc];
        [fxH adoptTask:newProc];
        BOOL fxIsCurrent = [fxH handleExitOfTask:oldProc status:9];
        printf("  旧实现: 旧进程退出 -> 算「当前引擎」=%s, 当前 task=%s\n",
               YN(lgIsCurrent), lgH.task ? "还在" : "被清空");
        printf("  修复后: 旧进程退出 -> 算「当前引擎」=%s, 当前 task=%s\n",
               YN(fxIsCurrent), fxH.currentTask ? "还在" : "被清空");
        check(lgIsCurrent == YES && lgH.task == nil,
              @"D7 旧实现会清空当前引擎引用并误判为当前引擎(A/B 复现)", lgH.task ? @"还在" : @"已清空");
        check(fxIsCurrent == NO, @"D7 修复后旧进程的退出不算当前引擎", @(fxIsCurrent).stringValue);
        check(fxH.currentTask == newProc, @"D7 修复后当前引擎的引用没被旧进程清掉",
              fxH.currentTask ? @"还在" : @"被清空");

        /* D7 补充: 进程已经死了、但退出回调还没轮到主线程执行时,
           引用必须仍然归它所有 —— 外壳不该抢过来清掉(否则界面不会被复位)。 */
        NSTask *deadProc = LaunchPlainSleep();
        AMEngineHandle *fxH2 = [[AMEngineHandle alloc] init];
        [fxH2 adoptTask:deadProc];
        [deadProc terminate];
        BOOL fxDeadIsCurrent = [fxH2 handleExitOfTask:deadProc status:0];
        check(fxDeadIsCurrent == YES, @"D7 已死进程的退出回调仍认领它自己的进程",
              @(fxDeadIsCurrent).stringValue);
        check(fxH2.currentTask == nil, @"D7 认领后当前引用被清空", fxH2.currentTask ? @"还在" : @"已清空");
        KillTask(oldProc); KillTask(newProc); KillTask(deadProc);

        /* ---------- D3 停旧引擎的延迟任务误杀新引擎 ---------- */
        printf("\n-- D3 停旧引擎的延迟任务打到了谁(进程级) --\n");
        NSTask *oldA = LaunchIgnoringINT();
        NSTask *newA = LaunchPlainSleep();
        gLegacyCurrentTask = oldA;
        LegacyRequestStop(oldA);
        gLegacyCurrentTask = newA;                              /* 用户在 3 秒内重启了服务 */
        SpinRunLoop(4.5);
        BOOL lgKilledNew = !newA.isRunning;
        printf("  旧实现: 3 秒后的延迟任务打到了 %s\n", lgKilledNew ? "新引擎(缺陷)" : "旧引擎");
        check(lgKilledNew == YES, @"D3 旧实现确实会把新引擎一起打死(A/B 复现)",
              lgKilledNew ? @"新引擎已死" : @"新引擎还活着");
        KillTask(oldA); KillTask(newA);

        NSTask *oldB = LaunchIgnoringINT();
        NSTask *newB = LaunchPlainSleep();
        AMEngineRequestStop(oldB);
        SpinRunLoop(4.5);
        BOOL fxNewAlive = newB.isRunning;
        BOOL fxOldDead  = !oldB.isRunning;
        printf("  修复后: 旧引擎=%s, 新引擎=%s\n", fxOldDead ? "已收掉" : "还在跑", fxNewAlive ? "还在跑" : "被杀");
        check(fxNewAlive == YES, @"D3 修复后新引擎不受旧延迟任务影响", fxNewAlive ? @"还活着" : @"被杀");
        check(fxOldDead == YES, @"D3 修复后旧引擎仍被 SIGTERM 正常收掉", fxOldDead ? @"已收掉" : @"还在跑");
        KillTask(oldB); KillTask(newB);

        printf("\n结果: %d 通过, %d 失败\n", gPass, gFail);
        return gFail ? 1 : 0;
    }
}
