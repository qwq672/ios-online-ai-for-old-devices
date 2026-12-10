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

// v261206-FIX (笔记13.27 P0)：旧实现 _hasCrossLineStructure 对"整段内容只要
// 含 ``` / ::: / |---"就一刀切禁用增量、退化成全文重解析 —— 带代码块/表格/
// 工具调用的回答因此每 chunk 全额承担旧成本，这就是周期性卡顿的大头。
//
// 新策略：块级结构的渲染只依赖块自身的内容（MarkdownParser 逐行解析、块在
// 闭合时就完成渲染）。因此"已闭合的块"完全可纳入稳定前缀，只有"尾部尚未
// 闭合的块"需要从块起始处重新解析。本函数逐行追踪三类块开合：
//   - ``` 代码围栏
//   - :::tool / :::thinking / ::: 工具与思考围栏
//   - | 开头的表格行（表格在遇到非表格行时闭合）
// 返回最后一个"位于已闭合块之后"的换行位置；未闭合块从块起始行起不纳入前缀。
+ (NSUInteger)_blockSafePrefixLength:(NSString *)content
{
    return [self _blockSafePrefixLength:content fromIndex:0];
}

// v261210: 游标式前缀扫描 —— 从 fromIndex（上次已稳定位置）继续，而不是每
// chunk 都从行 0 重扫全文 O(n)。稳定前缀之前的块必然已闭合（否则不会成为
// 稳定前缀），因此从 fromIndex 起重新判定块状态是安全的。长回复每 chunk
// 只扫新增的几行 O(增量)，根治"越到后面越慢、最后卡死"。
+ (NSUInteger)_blockSafePrefixLength:(NSString *)content fromIndex:(NSUInteger)fromIndex
{
    NSUInteger len = content.length;
    if (len == 0) return 0;
    if (fromIndex > len) fromIndex = len;

    NSUInteger safeEnd = fromIndex;  // 从上次的稳定点继续
    BOOL inFence = NO;
    BOOL inTool = NO;
    BOOL inTable = NO;
    BOOL inMath = NO;   // v261207: $$ 数学块也需追踪，避免流式/完成态不同源

    // 从 fromIndex 所在行的行首开始（保证不腰斩该行）。
    NSUInteger lineStart = fromIndex;
    if (lineStart > 0) {
        NSRange prevNl = [content rangeOfString:@"\n"
                                        options:NSBackwardsSearch
                                          range:NSMakeRange(0, lineStart)];
        lineStart = (prevNl.location == NSNotFound) ? 0 : prevNl.location + 1;
    }
    while (lineStart <= len) {
        NSRange nl = [content rangeOfString:@"\n"
                                    options:0
                                      range:NSMakeRange(lineStart, len - lineStart)];
        NSUInteger lineEnd = (nl.location == NSNotFound) ? len : nl.location;
        BOOL hasNewline = (nl.location != NSNotFound);
        NSString *line = [content substringWithRange:NSMakeRange(lineStart, lineEnd - lineStart)];
        NSString *trim = [line stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceCharacterSet]];

        BOOL isFence = [trim hasPrefix:@"```"];
        BOOL isToolOpen = [trim hasPrefix:@":::tool"] || [trim hasPrefix:@":::thinking"];
        BOOL isToolClose = [trim isEqualToString:@":::"];
        BOOL isTableLine = [trim hasPrefix:@"|"];
        // 单行 $$...$$ 自身闭合，不进入块状态；多行 $$ 起止各占一行。
        BOOL isMathSingle = [trim hasPrefix:@"$$"] && [trim hasSuffix:@"$$"] && trim.length > 4;
        BOOL isMathToggle = [trim hasPrefix:@"$$"] && !isMathSingle;

        if (inFence) {
            if (isFence) inFence = NO;
        } else if (inTool) {
            if (isToolClose || isToolOpen) inTool = NO;
        } else if (inTable) {
            // 表格遇非表格行（含空行）闭合。
            if (!isTableLine) inTable = NO;
        } else if (inMath) {
            if (isMathToggle) inMath = NO;
        } else {
            // 块外：检测新块开始。
            if (isFence) inFence = YES;
            else if (isToolOpen) inTool = YES;
            else if (isTableLine) inTable = YES;
            else if (isMathToggle) inMath = YES;
        }

        // 只有"块外 + 本行有换行"才推进安全前缀。
        if (!inFence && !inTool && !inTable && !inMath && hasNewline) {
            safeEnd = lineEnd + 1;
        }

        if (!hasNewline) break;
        lineStart = lineEnd + 1;
    }
    return safeEnd;
}

// 返回 content 中最后一个换行符之后的位置（即稳定前缀长度）。
// 若无换行返回 0（整行都还没稳定）。
// v261206: 改走块安全版本 —— 未闭合块不纳入稳定前缀。
+ (NSUInteger)_stablePrefixLength:(NSString *)content
{
    return [self _blockSafePrefixLength:content];
}

// v261210: 分段渲染 —— 把超长文本按行边界切成 <=4000 字的段，每段独立跑
// MarkdownParser 后拼接。替代旧的"整段 >12000 降级纯文本"兜底：长回复里的
// 表格/代码块不再丢失，单次解析负载有上界，老设备不至于卡死。
// 切分优先落在空行（块边界），其次落在换行，保证块结构不被腰斩。
+ (NSAttributedString *)_segmentedRender:(NSString *)content
                                baseFont:(UIFont *)baseFont
                                   width:(CGFloat)width
                                    fast:(BOOL)fast
{
    NSUInteger len = content.length;
    if (len <= 4000) {
        NSAttributedString *one = [MarkdownParser attributedStringFromMarkdown:content
                                                                     baseFont:baseFont
                                                                        width:width
                                                                         fast:fast];
        return one ?: [[[NSAttributedString alloc] initWithString:content] autorelease];
    }
    NSMutableAttributedString *result = [NSMutableAttributedString new];
    NSUInteger pos = 0;
    const NSUInteger kChunk = 4000;
    while (pos < len) {
        NSUInteger end = MIN(pos + kChunk, len);
        if (end < len) {
            // 在 [pos+kChunk*0.6, end] 内找最后一个换行作为切点。
            NSUInteger searchFrom = pos + (NSUInteger)(kChunk * 0.6);
            NSRange window = NSMakeRange(searchFrom, end - searchFrom);
            NSRange nl = [content rangeOfString:@"\n" options:NSBackwardsSearch range:window];
            if (nl.location != NSNotFound && nl.location > pos) {
                end = nl.location + 1;  // 含换行，段边界干净
            }
        }
        NSString *seg = [content substringWithRange:NSMakeRange(pos, end - pos)];
        NSAttributedString *segAttr = [MarkdownParser attributedStringFromMarkdown:seg
                                                                          baseFont:baseFont
                                                                             width:width
                                                                              fast:fast];
        if (!segAttr) {
            segAttr = [[[NSAttributedString alloc] initWithString:seg
                                                        attributes:@{
                NSFontAttributeName: baseFont,
                NSForegroundColorAttributeName: [iOS6Theme textColor]
            }] autorelease];
        }
        [result appendAttributedString:segAttr];
        pos = end;
    }
    return [result autorelease];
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
    // v261210: 去掉 12000 字纯文本兜底 —— 超长回复里的表格/代码块被整段降级
    // 成纯文本，是"表格/代码块仍不渲染"的主因。改成分段解析：每段独立跑
    // MarkdownParser，既保留 markdown 渲染又不让单次解析撑爆老设备。
    attr = [self _segmentedRender:content baseFont:baseFont width:width fast:NO];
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

    // v261206-FIX (笔记13.27 P0)：删除"含 ``` / ::: / 表格 → 全文快解析"的
    // 一刀切降级。所有内容统一走下面的增量快路径，块结构由 _stablePrefixLength
    // （块安全版本）处理：已闭合块纳入稳定前缀，仅未闭合块尾部重解析。
    // 这是带代码块/表格/工具调用回答"每 chunk 全文重解析"卡顿的根治。

    // v261205 线程安全修复：NSCache 会自动驱逐（countLimit/costLimit/内存压力），
    // 且完成回调与流式回调可能在同 mid 重叠。把 st 的取出、ivar 读写、state
    // 更新全部放进同一把 @synchronized 锁，并在锁内 retain 住 st，杜绝 UAF。
    // 解析本身（MarkdownParser/boundingRect）放锁外执行以避免长时间持锁。
    IRState *st = nil;
    BOOL canIncremental = NO;
    @synchronized(self) {
        st = [[gIRStateCache objectForKey:mid] retain];  // 锁内 retain，防驱逐
        if (st && st->_stableAttr && st->_width == width) {
            NSUInteger stable = st->_stableCharCount;
            // v261210: 逐字符比对前缀，避免 substringToIndex 复制 O(n) 子串。
            // 流式内容是纯追加，通常只有尾部不同，逐字符比较命中即早退。
            BOOL prefixOK = (stable > 0 && stable <= content.length &&
                             stable <= st->_content.length);
            if (prefixOK) {
                for (NSUInteger k = 0; k < stable; k++) {
                    if ([content characterAtIndex:k] != [st->_content characterAtIndex:k]) {
                        prefixOK = NO;
                        break;
                    }
                }
            }
            if (prefixOK && content.length > stable) canIncremental = YES;
        }
    }

    if (!canIncremental) {
        // 无法增量（首帧 / 内容被改写 / 宽度变化）→ 分段快解析并建立稳定前缀。
        // v261210: 去掉 12000 纯文本兜底，长回复首帧也保留 markdown 渲染。
        NSAttributedString *full = [self _segmentedRender:content
                                                 baseFont:baseFont
                                                    width:width
                                                     fast:YES];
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

    // v261210: 从上次稳定位置继续扫描（游标式 O(增量)），不再每 chunk 从头
    // 扫全文。oldStableCount 之前的部分已确认稳定且块闭合，安全复用。
    NSUInteger newStableLen = [self _blockSafePrefixLength:content fromIndex:oldStableCount];
    if (newStableLen < oldStableCount) newStableLen = oldStableCount;  // 单调不回退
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
            // v261211（反馈 2026.12.10 22:55「稍长回复卡死」）：删掉
            //   st->_attr = [result copy];
            // _attr 在增量路径里只写不读，却是「每 chunk 整串深拷贝」——
            // 长回复 O(n²) 的拷贝量（n 到几十 KB 时每 chunk 几毫秒 × 数百
            // chunk），是老设备主线程卡死的直接来源。首帧/完成态建立的
            // _attr 也无任何读取方，不再维护。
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
