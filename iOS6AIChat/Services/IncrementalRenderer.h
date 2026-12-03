//
//  IncrementalRenderer.h
//  iOS6AIChat
//
//  v261205: 增量 Markdown 渲染器 —— 流式输出时避免对每个 chunk 全文重解析。
//
//  背景：旧实现每个 chunk 都对末行全文跑 MarkdownParser + boundingRect，
//  A4 上单次成本随回答长度线性增长，主线程回调堆积 → 长回答卡死。
//  抬高节流间隔只是"换汤不换药"（成本没降，只是少做几次）。
//
//  本渲染器维护 per-message 的"已稳定前缀"解析结果：
//    - 流式 chunk 纯追加时，只解析新增的稳定行，拼到缓存 attr 后；
//    - 只剩最后一个未闭合行需要重解析（O(单行)）；
//    - 一旦内容含跨行块级结构（``` / ::: / |表格），安全退回全文解析；
//    - 完成态（markDone）全文精确解析一次，恢复所有格式。
//
//  测量与渲染共用同一个 NSAttributedString —— heightForMessage 与 cell
//  渲染都走 renderedAttributedStringForContent:，杜绝二次解析。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface IncrementalRenderer : NSObject

// 取一份"当前可见"的渲染结果。streaming=YES 时走增量快路径，
// streaming=NO 时走全文精确路径（结果缓存，同内容重复调用免费）。
+ (NSAttributedString *)renderedAttributedStringForContent:(NSString *)content
                                                 messageID:(NSString *)messageID
                                                  baseFont:(UIFont *)baseFont
                                                     width:(CGFloat)width
                                                streaming:(BOOL)streaming;

// 流结束时调用：丢弃增量状态，下一次渲染走全文精确路径。
+ (void)markStreamingDoneForMessageID:(NSString *)messageID;

// 主题/字号切换时清空全部缓存。
+ (void)flushAllCaches;

@end
