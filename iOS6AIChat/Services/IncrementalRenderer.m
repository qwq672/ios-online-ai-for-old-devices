//
//  IncrementalRenderer.m
//  iOS6AIChat
//
//  v261205: 增量 Markdown 渲染（详见 .h）
//

#import "IncrementalRenderer.h"
#import "MarkdownParser.h"
#import "iOS6Theme.h"

#pragma mark - 增量状态对象（MRC）

@interface IRState : NSObject
{
@public
    NSString *_content;          // 上次已渲染的 content 全文（用于前缀比对）
    NSAttributedString *_attr;   // 对应的渲染结果
    CGFloat _width;
    NSUInteger _stableCharCount; // 已稳定、可复用的字符数（截到最后一个 \n）
    NSAttributedString *_stableAttr; // 稳定前缀的渲染结果
    BOOL _hasBlockStructure;     // 内容里出现过跨行块级结构 → 该消息禁用增量
}
@end

@implementation IRState
- (void)dealloc
{
    [_content release];
    [_attr release];
    [_stableAttr release];
    [super dealloc];
}
@end

#pragma mark - 全局缓存

static NSCache *gIRStateCache = nil;

@implementation IncrementalRenderer

+ (void)_init
{
    @synchronized(self) {
        if (!gIRStateCache) {
            gIRStateCache = [[NSCache alloc] init];
            [gIRStateCache setCountLimit:64];
            // 32MB 上限：长对话多消息并行流式时不至于撑爆老设备内存。
            [gIRStateCache setTotalCostLimit:32 * 1024 * 1024];
        }
    }
}

// 判断内容是否含跨行块级结构 —— 有则增量不安全（块可能跨 chunk 边界）。
+ (BOOL)_hasCrossLineStructure:(NSString *)content
{
    if (!content || content.length == 0) return NO;
    // 代码块围栏
    if ([content rangeOfString:@"```"].location != NSNotFound) return YES;
    // 工具/思考围栏
    if ([content rangeOfString:@":::"].location != NSNotFound) return YES;
    // 表格分隔行 |---|
    if ([content rangeOfString:@"|---"].location != NSNotFound ||
        [content rangeOfString:@"| ---"].location != NSNotFound) return YES;
    return NO;
}

// 返回 content 中最后一个换行符之后的位置（即稳定前缀长度）。
// 若无换行返回 0（整行都还没稳定）。
+ (NSUInteger)_stablePrefixLength:(NSString *)content
{
    NSUInteger len = content.length;
    if (len == 0) return 0;
    NSRange r = [content rangeOfString:@"\n"
                               options:NSBackwardsSearch
                                 range:NSMakeRange(0, len)];
    if (r.location == NSNotFound) return 0;
    return r.location + 1;  // 包含这个换行符
}

// 全文精确解析（完成态 / 含块结构 / 增量不可用时的兜底）。
+ (NSAttributedString *)_fullRender:(NSString *)content
                            baseFont:(UIFont *)baseFont
                               width:(CGFloat)width
{
    NSAttributedString *attr = nil;
    if (content.length == 0) {
        return [[[NSAttributedString alloc] initWithString:@""] autorelease];
    }
    // 流式完成后的长文本仍走 MarkdownParser（fast=NO 完整格式）。
    // superLong 阈值沿用 12000：极长纯文本用纯文本渲染兜底，避免 Manager 卡死。
    if (content.length > 12000) {
        attr = [[[NSAttributedString alloc] initWithString:content
                                                attributes:@{
            NSFontAttributeName: baseFont,
            NSForegroundColorAttributeName: [iOS6Theme textColor]
        }] autorelease];
    } else {
        attr = [MarkdownParser attributedStringFromMarkdown:content
                                                    baseFont:baseFont
                                                       width:width
                                                        fast:NO];
    }
    if (!attr) {
        attr = [[[NSAttributedString alloc] initWithString:(content ?: @"")
                                                attributes:@{
            NSFontAttributeName: baseFont,
            NSForegroundColorAttributeName: [iOS6Theme textColor]
        }] autorelease];
    }
    return attr;
}

// 增量渲染核心。
+ (NSAttributedString *)renderedAttributedStringForContent:(NSString *)content
                                                 messageID:(NSString *)messageID
                                                  baseFont:(UIFont *)baseFont
                                                     width:(CGFloat)width
                                                streaming:(BOOL)streaming
{
    [self _init];
    if (!content) content = @"";
    NSString *mid = messageID ?: @"__nil__";

    // 完成态 / 无 messageID：全文解析，清掉该消息增量状态。
    if (!streaming) {
        NSAttributedString *full = [self _fullRender:content baseFont:baseFont width:width];
        @synchronized(self) {
            IRState *st = [gIRStateCache objectForKey:mid];
            if (st) {
                // 完成态：重新以全文作为基准，清空稳定前缀（下次流式从这里前缀比对）。
                NSString *oldContent = st->_content;
                st->_content = [content copy];
                [oldContent release];
                st->_stableCharCount = 0;
                [st->_stableAttr release]; st->_stableAttr = nil;
                NSAttributedString *oldAttr = st->_attr;
                st->_attr = [full retain];
                [oldAttr release];
                st->_width = width;
            } else {
                IRState *st = [[IRState alloc] init];
                st->_content = [content copy];
                st->_attr = [full retain];
                st->_width = width;
                [gIRStateCache setObject:st forKey:mid cost:content.length * 2];
                [st release];
            }
        }
        return full;
    }

    // 流式态：判断能否增量。含跨行块结构 → 全文快解析（fast=YES）。
    if ([self _hasCrossLineStructure:content]) {
        NSAttributedString *fast = nil;
        if (content.length > 12000) {
            fast = [[[NSAttributedString alloc] initWithString:content
                                                     attributes:@{
                NSFontAttributeName: baseFont,
                NSForegroundColorAttributeName: [iOS6Theme textColor]
            }] autorelease];
        } else {
            fast = [MarkdownParser attributedStringFromMarkdown:content
                                                        baseFont:baseFont
                                                           width:width
                                                            fast:YES];
        }
        return fast ?: [[[NSAttributedString alloc] initWithString:content] autorelease];
    }

    // v261205 线程安全修复：NSCache 会自动驱逐（countLimit/costLimit/内存压力），
    // 且完成回调与流式回调可能在同 mid 重叠。把 st 的取出、ivar 读写、state
    // 更新全部放进同一把 @synchronized 锁，并在锁内 retain 住 st，杜绝 UAF。
    // 解析本身（MarkdownParser/boundingRect）放锁外执行以避免长时间持锁。
    IRState *st = nil;
    BOOL canIncremental = NO;
    @synchronized(self) {
        st = [[gIRStateCache objectForKey:mid] retain];  // 锁内 retain，防驱逐
        if (st && st->_stableAttr && st->_width == width) {
            if (content.length > st->_stableCharCount &&
                st->_stableCharCount > 0 &&
                [content hasPrefix:[st->_content substringToIndex:st->_stableCharCount]]) {
                canIncremental = YES;
            }
        }
    }

    if (!canIncremental) {
        // 无法增量（首帧 / 内容被改写 / 宽度变化）→ 全文快解析并建立稳定前缀。
        NSAttributedString *full = nil;
        if (content.length > 12000) {
            full = [[[NSAttributedString alloc] initWithString:content
                                                     attributes:@{
                NSFontAttributeName: baseFont,
                NSForegroundColorAttributeName: [iOS6Theme textColor]
            }] autorelease];
        } else {
            full = [MarkdownParser attributedStringFromMarkdown:content
                                                        baseFont:baseFont
                                                           width:width
                                                            fast:YES];
        }
        if (!full) full = [[[NSAttributedString alloc] initWithString:content] autorelease];

        NSUInteger stableLen = [self _stablePrefixLength:content];
        NSAttributedString *stableAttr = nil;
        if (stableLen > 0 && stableLen <= content.length) {
            NSString *stableText = [content substringToIndex:stableLen];
            stableAttr = [MarkdownParser attributedStringFromMarkdown:stableText
                                                              baseFont:baseFont
                                                                 width:width
                                                                  fast:YES];
            if (!stableAttr) stableAttr = [[[NSAttributedString alloc] initWithString:stableText] autorelease];
        }

        IRState *newState = [[IRState alloc] init];
        newState->_content = [content copy];
        newState->_attr = [full retain];
        newState->_width = width;
        newState->_stableCharCount = stableLen;
        newState->_stableAttr = [stableAttr retain];
        @synchronized(self) {
            [gIRStateCache setObject:newState forKey:mid cost:content.length * 2];
        }
        [newState release];
        [st release];  // v261205: 释放锁内 retain
        return full;
    }

    // ============ 增量快路径 ============
    // 先读取旧稳定前缀的快照（锁内，st 已被 retain 住，安全）。
    NSUInteger oldStableCount = 0;
    NSAttributedString *stableSnapshot = nil;
    @synchronized(self) {
        oldStableCount = st->_stableCharCount;
        stableSnapshot = [st->_stableAttr retain];  // 快照 retain，锁外解析用
    }

    NSUInteger newStableLen = [self _stablePrefixLength:content];
    NSMutableAttributedString *result = nil;

    if (newStableLen > oldStableCount) {
        // 有新的完整行稳定下来了：只解析这段增量，追加到 stableSnapshot。
        NSString *incrementalText = [content substringWithRange:
                                     NSMakeRange(oldStableCount, newStableLen - oldStableCount)];
        NSAttributedString *incAttr = [MarkdownParser attributedStringFromMarkdown:incrementalText
                                                                           baseFont:baseFont
                                                                              width:width
                                                                               fast:YES];
        if (!incAttr) incAttr = [[[NSAttributedString alloc] initWithString:incrementalText] autorelease];

        result = [[[NSMutableAttributedString alloc] initWithAttributedString:stableSnapshot] autorelease];
        [result appendAttributedString:incAttr];
    } else {
        result = [[[NSMutableAttributedString alloc] initWithAttributedString:stableSnapshot] autorelease];
    }
    [stableSnapshot release];

    // v261205 FIX（文字重复）：result 现在只含稳定前缀（到 newStableLen）。
    // 先把这份"纯前缀"快照存为新的 _stableAttr —— 绝不能含尾部未闭合行，
    // 否则下一 chunk 的 stableSnapshot 带着旧尾部，incAttr 又从 oldStableCount
    // 重解析同一段 → 尾部文字重复（如 "partialpartial"）高频出现。
    NSAttributedString *stableOnlySnapshot = [result copy];

    // 追加尾部未闭合行到"返回值"（不入缓存），每次重解析，通常只有一行 O(单行)。
    if (newStableLen < content.length) {
        NSString *tailText = [content substringFromIndex:newStableLen];
        NSAttributedString *tailAttr = [MarkdownParser attributedStringFromMarkdown:tailText
                                                                            baseFont:baseFont
                                                                               width:width
                                                                                fast:YES];
        if (!tailAttr) tailAttr = [[[NSAttributedString alloc] initWithString:tailText] autorelease];
        [result appendAttributedString:tailAttr];
    }

    // 更新 state（锁内，st 仍被 retain 住）。重新校验前缀仍匹配 —— 期间若完成
    // 回调改过 st，则放弃本次增量写回，仅返回结果，避免覆盖完成态。
    @synchronized(self) {
        if (st->_stableAttr && st->_stableCharCount == oldStableCount &&
            st->_width == width) {
            NSString *newStableText = [content substringToIndex:newStableLen];
            NSString *oldContent = st->_content;
            st->_content = [newStableText copy];
            [oldContent release];
            NSAttributedString *oldStable = st->_stableAttr;
            st->_stableAttr = [stableOnlySnapshot retain];  // 只存前缀，不含尾部（st +1）
            [oldStable release];
            st->_stableCharCount = newStableLen;
            NSAttributedString *oldAttr = st->_attr;
            st->_attr = [result copy];  // _attr 存完整结果（含尾部）供同内容命中
            [oldAttr release];
        }
    }
    [stableOnlySnapshot release];  // 平衡 line 263 的 copy（st 接收时已额外 retain）
    [st release];  // v261205: 释放锁内 retain
    return result;
}

+ (void)markStreamingDoneForMessageID:(NSString *)messageID
{
    if (!messageID) return;
    [self _init];
    @synchronized(self) {
        IRState *st = [gIRStateCache objectForKey:messageID];
        if (st) {
            st->_stableCharCount = 0;
            [st->_stableAttr release]; st->_stableAttr = nil;
        }
    }
}

+ (void)flushAllCaches
{
    @synchronized(self) {
        [gIRStateCache removeAllObjects];
    }
}

@end
