#import "lifecycle.h"
#include <math.h>
#import <dispatch/dispatch.h>

/* ============================ AMRestartPolicy ============================ */

@implementation AMRestartPolicy {
    int _maxRestarts;
    int _restartCount;
    BOOL _wantsRunning;
}

- (instancetype)init {
    if ((self = [super init])) {
        _maxRestarts = 5;
        _restartCount = 0;
        _wantsRunning = NO;
    }
    return self;
}

- (int)maxRestarts { return _maxRestarts; }
- (int)restartCount { return _restartCount; }
- (BOOL)wantsRunning { return _wantsRunning; }

- (void)noteUserStart {
    _wantsRunning = YES;
    _restartCount = 0;      /* 只有「用户主动启动」才清零 */
}

- (void)noteUserStop {
    _wantsRunning = NO;     /* 用户说不跑了, 之后一律不拉起 */
}

- (BOOL)shouldRestartAfterExitCode:(int)code {
    if (!_wantsRunning) return NO;
    if (code == 0) return NO;                  /* 正常退出不拉起 */
    if (_restartCount >= _maxRestarts) return NO;  /* 机会用完, 不再计数 */
    _restartCount++;                            /* 只记真正发生的自动拉起次数 */
    return YES;
}

@end

/* ============================ AMEngineHandle ============================ */

@implementation AMEngineHandle {
    NSTask *_currentTask;
}

- (NSTask *)currentTask { return _currentTask; }
- (BOOL)isRunning { return _currentTask != nil && _currentTask.isRunning; }

- (void)adoptTask:(NSTask *)task { _currentTask = task; }

- (BOOL)handleExitOfTask:(NSTask *)task status:(int)status {
    /* 退出的是「上一个」引擎进程: 当前引擎的引用不许被动 */
    if (_currentTask != task) return NO;
    _currentTask = nil;
    return YES;
}

@end

/* ============================ 音画同步参数换算 ============================ */

NSString *AMVsyncEngineArg(NSString *uiValue) {
    if (!uiValue.length) return nil;
    if ([uiValue isEqualToString:@"no"]) return @"no";
    double seconds = uiValue.doubleValue;
    long ms = lround(seconds * 1000.0);
    return [NSString stringWithFormat:@"%ld", ms];
}

/* ============================ 引擎 stdout 切行 ============================ */

@implementation AMEngineLogBuffer {
    NSMutableData *_buf;
}

- (instancetype)init {
    if ((self = [super init])) _buf = [NSMutableData data];
    return self;
}

- (NSUInteger)pendingBytes { return _buf.length; }

- (void)appendData:(NSData *)data {
    if (data.length) [_buf appendData:data];
}

- (NSString *)takeCompleteText { return AMEngineTakeCompleteText(_buf); }

@end


NSString *AMEngineTakeCompleteText(NSMutableData *buf) {
    if (!buf.length) return nil;
    const uint8_t *bytes = (const uint8_t *)buf.bytes;
    NSUInteger len = buf.length;
    NSUInteger cut = NSNotFound;
    /* 从后往前找最后一个换行: 它之后的都是半行, 留在 buf 里等下一块 */
    for (NSUInteger i = len; i > 0; i--) {
        if (bytes[i - 1] == '\n') { cut = i - 1; break; }
    }
    if (cut == NSNotFound) return nil;   /* 还没攒够一行 */
    NSData *complete = [buf subdataWithRange:NSMakeRange(0, cut + 1)];
    [buf replaceBytesInRange:NSMakeRange(0, cut + 1) withBytes:NULL length:0];
    NSString *text = [[NSString alloc] initWithData:complete encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:complete encoding:NSISOLatin1StringEncoding];
    return text;
}

/* ============================ 停引擎 ============================ */

void AMEngineRequestStop(NSTask *task) {
    if (!task) return;
    [task interrupt];
    /* 捕获「当初这一个进程」: 延迟期间用户可能已经启动了新引擎,
       旧任务不能去打死新引擎。 */
    NSTask *captured = task;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        if (captured.isRunning) [captured terminate];
    });
}
