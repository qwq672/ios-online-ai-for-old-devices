//
//  MarkdownParser.h
//  iOS6AIChat
//
//  Lightweight Markdown → NSAttributedString renderer.
//  Supports:
//     **bold**, *italic*, `inline code`
//     ``` fenced code blocks (with monospace + tinted background) ```
//     # / ## / ### headings
//     - bullet lists (single level)
//     > blockquotes
//     [label](url) — labelled links
//     paragraphs separated by blank lines
//
//  Returns an attributed string suitable for direct display in a UILabel
//  or UITextView. The caller is responsible for sizing.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface MarkdownParser : NSObject

+ (NSAttributedString *)attributedStringFromMarkdown:(NSString *)markdown
                                       baseFont:(UIFont *)baseFont
                                          width:(CGFloat)width;

// v261103-1: fast-path variant for streaming. When fast=YES, skips the
// expensive passes that aren't visually critical during streaming:
//   - table parsing (rare, complex)
//   - math block parsing (rare)
//   - emoji-font attribute application (O(n) per render)
// The full path runs once on completion to restore all formatting.
+ (NSAttributedString *)attributedStringFromMarkdown:(NSString *)markdown
                                       baseFont:(UIFont *)baseFont
                                          width:(CGFloat)width
                                          fast:(BOOL)fast;

// v261211: 完成态横滑卡片（表格 / 代码块）的样式化内容。
// 旧实现把卡片内容统一当纯文本塞进深色等宽 UILabel —— 表格丢表头/斑马纹、
// 还带原始 "|"，代码块丢语法高亮/行号（用户："表格像借了隔壁代码块的渲染，
// 代码块本身又不渲染了"）。这两个方法把「显示行」与「带样式渲染」拆开：
//   · scrollCardDisplayLinesForType:rows: —— 唯一的行数来源。表格把每行
//     格式化成定宽列（无 "|"、不折行），代码块展开 tab 并保留空行。
//     高度 = 行数 × rowHeight + 上下 padding，渲染/布局/测量都数这个数组。
//   · scrollCardAttributedStringForType:rows:baseFont:rowHeight: —— 用与
//     文档内表格/代码块完全一致的样式（Courier、表头 headerBg、斑马纹、
//     行号 gutter、语法高亮）生成 attributed 串，行高锁死 rowHeight。
+ (NSArray *)scrollCardDisplayLinesForType:(NSString *)type rows:(NSArray *)rows;

+ (NSAttributedString *)scrollCardAttributedStringForType:(NSString *)type
                                                    rows:(NSArray *)rows
                                                baseFont:(UIFont *)baseFont
                                               rowHeight:(CGFloat)rowHeight;

@end
