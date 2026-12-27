//
//  DiagConfig.h
//  iOS6AIChat
//
//  诊断包专用开关（v261213-diag）——仅用于定位"每个用户气泡滚到就卡一下"。
//  所有开关默认 OFF，正式行为零变化；定位完成后从正式版移除本文件与所有引用。
//  纯头文件，不加入 Makefile 源文件列表。
//

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

// 打点：打开后在"日志"页记录各阶段耗时（只对用户消息记录，避免刷屏）
#define kDiagTiming          @"diag.timing"
// 屏蔽富文本装载：用户气泡改用纯文本 text= 路径（跳过 NSAttributedString/HTML 生成）
#define kDiagNoRichText      @"diag.noRichText"
// 屏蔽 AI panel 渐变：_drawDocumentPanelInRect 只画纯色（测相邻 AI 面板重绘）
#define kDiagNoPanelGradient @"diag.noPanelGradient"
// 屏蔽 THINK 标记双循环扫描
#define kDiagNoThinkScan     @"diag.noThinkScan"
// 屏蔽 contentMode=Redraw（改为默认 ScaleToFill，测 bounds 变化重绘）
#define kDiagNoRedraw        @"diag.noRedraw"

// v261227-1: 1 秒快照缓存。原实现每次 heightForRow / applyMessage / drawRect 都同步查
// NSUserDefaults（涉及 plist 锁与键哈希），滚动时调用极密集。快照 1s 内复用，5 个诊断开关
// 默认全 OFF 的行为完全不变，开关切换后最多 1s 生效。MRC 手动 retain/release。
static inline BOOL DiagOn(NSString *key)
{
    static NSObject *lock = nil;
    static NSDictionary *snap = nil;
    static NSTimeInterval snapAt = 0;
    static dispatch_once_t onceToken = 0;
    dispatch_once(&onceToken, ^{
        lock = [[NSObject alloc] init];
    });
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    @synchronized(lock) {
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (!snap || now - snapAt >= 1.0) {
            NSDictionary *fresh = [NSDictionary dictionaryWithObjectsAndKeys:
                [NSNumber numberWithBool:[d boolForKey:kDiagTiming]], kDiagTiming,
                [NSNumber numberWithBool:[d boolForKey:kDiagNoRichText]], kDiagNoRichText,
                [NSNumber numberWithBool:[d boolForKey:kDiagNoPanelGradient]], kDiagNoPanelGradient,
                [NSNumber numberWithBool:[d boolForKey:kDiagNoThinkScan]], kDiagNoThinkScan,
                [NSNumber numberWithBool:[d boolForKey:kDiagNoRedraw]], kDiagNoRedraw,
                nil];
            [snap release];
            snap = [fresh retain];
            snapAt = now;
        }
        NSNumber *v = [snap objectForKey:key];
        if (v) return [v boolValue];
    }
    return [d boolForKey:key];
}
