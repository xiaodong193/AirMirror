/*  AirMirror —— 投屏连接信息解析(实现) */
#import "clientinfo.h"

NSString *const AMStatusWaiting = @"服务已启动，等待投屏…";

/* 正则只在第一次用到时编译一次 */
static NSRegularExpression *AMCompile(NSString *pattern) {
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSRegularExpression *re = cache[pattern];
    if (!re) {
        re = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
        if (re) cache[pattern] = re;
    }
    return re;
}

static NSString *AMCapture(NSRegularExpression *re, NSString *line, NSUInteger idx) {
    NSTextCheckingResult *m = [re firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
    if (!m || m.numberOfRanges <= idx) return nil;
    NSRange r = [m rangeAtIndex:idx];
    if (r.location == NSNotFound) return nil;
    NSString *s = [line substringWithRange:r];
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : nil;
}

@implementation AMClientInfo {
    NSMutableString *_lineBuffer;   /* 跨 chunk 的半行缓冲 */
}

- (instancetype)init {
    if ((self = [super init])) {
        _lineBuffer = [NSMutableString string];
        [self reset];
    }
    return self;
}

- (void)reset {
    [self resetClientFields];
    _lineBuffer.string = @"";
}

- (BOOL)isActive { return self.state == AMClientStateActive; }

- (void)feedLogChunk:(NSString *)chunk {
    if (!chunk.length) return;
    [_lineBuffer appendString:chunk];
    NSArray<NSString *> *parts = [_lineBuffer componentsSeparatedByString:@"\n"];
    _lineBuffer.string = parts.lastObject ?: @"";
    for (NSUInteger i = 0; i + 1 < parts.count; i++) {
        NSString *line = [parts[i] stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length) [self handleLine:line];
    }
    /* 防御: 引擎若一直不输出换行, 缓冲不能无限长 */
    if (_lineBuffer.length > 8192) {
        [_lineBuffer deleteCharactersInRange:NSMakeRange(0, _lineBuffer.length - 4096)];
    }
}

- (void)handleLine:(NSString *)line {
    /* 1) 设备身份: connection request from <名字> (<型号>) with deviceID = <id> */
    NSRegularExpression *reDev = AMCompile(@"^connection request from (.*) [(](.*)[)] with deviceID = (.*)$");
    NSString *name = AMCapture(reDev, line, 1);
    if (name) {
        self.deviceName = name;
        self.deviceModel = AMCapture(reDev, line, 2);
        self.deviceID = AMCapture(reDev, line, 3);
        if (self.state == AMClientStateNone) {
            self.state = AMClientStatePending;
            self.pendingSince = [NSDate date];
        }
        return;
    }

    /* 2) 客户端 IP: Remote: <ip>
          注意: 每次 TCP 连接都会打一行, 所以它只用来更新 IP,
          不能单独当作「已连上」的判据 */
    NSRegularExpression *reIP = AMCompile(@"^Remote: (.+)$");
    NSString *ip = AMCapture(reIP, line, 1);
    if (ip) { self.clientIP = ip; return; }

    /* 3) 编码与源分辨率: *** codec is h264: geometry is (w,h)=(1170,2532) (source); ... */
    NSRegularExpression *reGeo = AMCompile(@"^[*][*][*] codec is (h264|h265): geometry is [(]w,h[)]=[(]([0-9]+),([0-9]+)[)]");
    NSString *codec = AMCapture(reGeo, line, 1);
    if (codec) {
        self.codec = codec;
        NSString *w = AMCapture(reGeo, line, 2);
        NSString *h = AMCapture(reGeo, line, 3);
        self.sourceWidth = w ? w.intValue : 0;
        self.sourceHeight = h ? h.intValue : 0;
        return;
    }

    /* 4) 投屏开始 / 结束 */
    if ([line containsString:@"raop_rtp_mirror starting mirroring"]) {
        if (self.state != AMClientStateActive) self.activeSince = [NSDate date];
        self.state = AMClientStateActive;
        return;
    }
    /* 断开判定: 引擎里镜像线程只要退出, 一定会打出下面三类日志之一
         - "raop_rtp_mirror tcp socket was closed by client (recv returned 0)"  客户端主动断开
         - "raop_rtp_mirror->running is no longer true"                         收到 TEARDOWN 后停线程
         - "raop_rtp_mirror error in select/accept/header recv ..."            socket 出错(含被 close)
       第三类引擎里有两种写法(select 是单空格, header recv 是双空格), 所以统一用"含 error"兜底。 */
    if ([line containsString:@"raop_rtp_mirror"] &&
        ([line containsString:@"closed by client"] ||
         [line containsString:@"no longer true"] ||
         [line containsString:@"error"])) {
        [self resetClientFields];
        return;
    }
}

- (void)resetClientFields {
    self.state = AMClientStateNone;
    self.deviceName = nil;
    self.deviceModel = nil;
    self.deviceID = nil;
    self.clientIP = nil;
    self.codec = nil;
    self.sourceWidth = 0;
    self.sourceHeight = 0;
    self.activeSince = nil;
    self.pendingSince = nil;
}

- (BOOL)expirePendingIfOlderThan:(NSTimeInterval)seconds {
    if (self.state != AMClientStatePending || !self.pendingSince) return NO;
    if ([[NSDate date] timeIntervalSinceDate:self.pendingSince] <= seconds) return NO;
    [self resetClientFields];
    return YES;
}

- (NSString *)deviceDisplay {
    NSString *n = self.deviceName.length ? self.deviceName : nil;
    NSString *m = self.deviceModel.length ? self.deviceModel : nil;
    if (n && m) return [NSString stringWithFormat:@"%@（%@）", n, m];
    return n ?: m;
}

- (NSString *)resolutionText {
    if (self.sourceWidth <= 0 || self.sourceHeight <= 0) return nil;
    return [NSString stringWithFormat:@"%d × %d", self.sourceWidth, self.sourceHeight];
}

- (NSString *)durationText {
    if (self.state != AMClientStateActive || !self.activeSince) return nil;
    NSTimeInterval d = [[NSDate date] timeIntervalSinceDate:self.activeSince];
    if (d < 0) d = 0;
    NSInteger s = (NSInteger)d;
    NSInteger h = s / 3600, m = (s % 3600) / 60, sec = s % 60;
    if (h > 0) return [NSString stringWithFormat:@"%02ld:%02ld:%02ld", (long)h, (long)m, (long)sec];
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)m, (long)sec];
}

- (NSString *)statusText {
    switch (self.state) {
        case AMClientStatePending: {
            NSString *d = [self deviceDisplay] ?: @"未知设备";
            return [NSString stringWithFormat:@"已连接：%@，正在建立投屏…", d];
        }
        case AMClientStateActive: {
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            NSString *d = [self deviceDisplay];
            if (d.length) [parts addObject:d];
            if (self.clientIP.length) [parts addObject:self.clientIP];
            NSString *res = [self resolutionText];
            if (res.length) [parts addObject:res];
            if (!parts.count) return @"投屏中";
            return [NSString stringWithFormat:@"投屏中：%@", [parts componentsJoinedByString:@" · "]];
        }
        default:
            return AMStatusWaiting;
    }
}

@end
