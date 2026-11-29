/*  AirMirror —— 引擎生命周期策略(纯 Foundation, 不依赖 AppKit, 便于单测)

    这个文件只放「与引擎进程打交道的纯逻辑」, 不含任何界面代码:
      · AMRestartPolicy  —— 引擎异常退出后要不要自动拉起、拉起几次;
      · AMEngineHandle   —— 「当前那个引擎进程」是谁, 旧进程晚退出不许动新进程;
      · AMVsyncEngineArg —— 界面上的「音画同步」取值 -> 引擎 -vsync 参数;
      · AMEngineTakeCompleteText —— 引擎 stdout 的字节流切行(UTF-8 跨块安全);
      · AMEngineRequestStop —— 停引擎: 立刻 SIGINT, 3 秒后仍未退出才 SIGTERM。

    为什么要单独拆出来: v1.4.2 之前这段逻辑全部写在 main.m 的 AppKit 回调里,
    四个缺陷(停止后仍被自动拉起 / 重启计数每次归零 / 停旧进程误杀新进程 /
    旧进程晚退出清空新进程引用)都藏在界面回调中, 无法单独验证。
    拆成纯逻辑后可以被 tools/selftest-lifecycle.m 覆盖。
*/
#import <Foundation/Foundation.h>

/* 引擎异常退出后的自动拉起策略。
   计数语义(2026-11-29 修复):
     · 计数只在「用户主动启动」时清零 —— 之前每次自动拉起都会清零,
       导致「第 n/5 次」永远停在 1/5, 崩溃循环永不收敛;
     · 用户主动停止 / App 退出后一律不再拉起 —— 之前 StopEngine 没清标志,
       停止过程中引擎异常退出(退出码非 0)会把服务又拉起来。 */
@interface AMRestartPolicy : NSObject

/* 连续自动拉起的上限(超过就不再拉起) */
@property (nonatomic, readonly) int maxRestarts;
/* 已自动拉起过的次数 */
@property (nonatomic, readonly) int restartCount;
/* 用户是否希望服务保持运行 */
@property (nonatomic, readonly) BOOL wantsRunning;

- (instancetype)init;

/* 用户主动启动: 清零计数, 标记为「希望运行」。
   注意: 自动拉起走的不是这个方法 —— 自动拉起不能清零计数。 */
- (void)noteUserStart;
/* 用户主动停止或 App 退出: 之后不再自动拉起 */
- (void)noteUserStop;

/* 引擎以 code 退出后, 是否应该自动拉起。
   code == 0 视为正常退出(例如用户主动停止), 一律不拉起。
   调用一次算一次自动拉起机会(计数 +1)。 */
- (BOOL)shouldRestartAfterExitCode:(int)code;

@end

/* 「当前那个引擎进程」的所有权。
   2026-11-29 修复: v1.4.2 里 NSTask 的 terminationHandler 无条件执行
   self.task = nil, 于是「上一轮引擎进程晚退出」会把「当前引擎」的引用清空,
   外壳因此以为引擎没在跑 -> 触发自动拉起 -> 同时跑着两个引擎。 */
@interface AMEngineHandle : NSObject

/* 当前引擎进程(没有则为 nil) */
@property (nonatomic, strong, readonly) NSTask *currentTask;
/* 当前引擎进程是否还在跑 */
@property (nonatomic, readonly) BOOL isRunning;

/* 登记刚启动的引擎进程 */
- (void)adoptTask:(NSTask *)task;

/* 引擎进程退出回调。
   返回 YES  = 这就是当前那个引擎(界面要更新, 允许触发自动拉起);
   返回 NO   = 上一轮引擎的晚退出(与当前引擎无关, 界面不要动)。 */
- (BOOL)handleExitOfTask:(NSTask *)task status:(int)status;

@end

/* 界面上的「音画同步」取值 -> 引擎 -vsync 参数。
   引擎的 -vsync 数值单位是「毫秒」(上游 uxplay 帮助原文: "x is optional audio
   delay: millisecs, decimal, can be neg."; 运行期实测 -vsync 1000 被引擎以
   "requested delays must be smaller than +/- 1000 millisecs" 拒绝, 999 才通过)。
   界面按「秒」表述(0.1 秒 / 0.2 秒), 所以这里换算成毫秒再交给引擎。
   2026-11-29 修复: 之前直接把 0.1 / 0.2 交给引擎, 被当成毫秒,
   实际只偏移了 0.1 / 0.2 毫秒, 「偏稳 / 最稳」两档基本等于没生效。 */
NSString *AMVsyncEngineArg(NSString *uiValue);

/* 引擎 stdout 的切行缓冲: 每次启动引擎用一个独立实例,
   上一轮残留的半行不会粘到这一轮的第一行上(v1.4.2 用了共享缓冲, 会串扰)。 */
@interface AMEngineLogBuffer : NSObject
/* 还没凑成完整行的字节数 */
@property (nonatomic, readonly) NSUInteger pendingBytes;
- (void)appendData:(NSData *)data;
/* 取出一段以换行结尾的完整文本; 没有完整行时返回 nil(半行留在缓冲里) */
- (NSString *)takeCompleteText;
@end

/* 从引擎 stdout 的字节缓冲里取出一段以换行结尾的完整文本。
   没有完整行时返回 nil, buf 保持原样(半行留在 buf 里等下一块)。
   UTF-8 汉字被拆在两块之间时也不会乱码: 只在换行处切, 且按整段解码。 */
NSString *AMEngineTakeCompleteText(NSMutableData *buf);

/* 停引擎: 立刻发 SIGINT(引擎会优雅关闭), 3 秒后仍未退出才发 SIGTERM。
   关键: 3 秒后被处理的是「当初这一个进程」, 不是「当前那个 task」。
   2026-11-29 修复: 之前延迟任务读的是可变的 self.task, 用户在 3 秒内
   重新启动服务时, 旧任务的延迟 SIGTERM 会把新引擎打死。 */
void AMEngineRequestStop(NSTask *task);
