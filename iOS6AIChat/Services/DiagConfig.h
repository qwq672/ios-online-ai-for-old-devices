//
//  DiagConfig.h
//  iOS6AIChat
//
//  诊断包专用开关（v261213-diag）——仅用于定位"每个用户气泡滚到就卡一下"。
//  所有开关默认 OFF，正式行为零变化；定位完成后从正式版移除本文件与所有引用。
//  纯头文件，不加入 Makefile 源文件列表。
//

#import <Foundation/Foundation.h>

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

static inline BOOL DiagOn(NSString *key)
{
    return [[NSUserDefaults standardUserDefaults] boolForKey:key];
}
