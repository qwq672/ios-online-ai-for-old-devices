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
            // 16MB cap for 256MB devices. Attribute strings carry font,
            // color and layout objects, so costing only 2 bytes per UTF-16
            // unit severely understated the real footprint.
            [gIRStateCache setTotalCostLimit:16 * 1024 * 1024];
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

// v261213: 带扫描上限的块安全前缀 —— 分段渲染用它找"块闭合后的切点"。
// 与 GPT 补丁的 substringToIndex: 探测等价，但直接在原串上用 NSRange 扫描，
// 不产生整串拷贝（避免请回 7623291 刚去掉的每 chunk O(n) 复制）。
// 语义：在 [fromIndex, scanLimit) 内返回最后一个块外换行位置(含换行)；
// 若整段都在未闭合块内则返回 fromIndex（表示此处不可切）。
+ (NSUInteger)_blockSafePrefixLength:(NSString *)content
                           fromIndex:(NSUInteger)fromIndex
                           scanLimit:(NSUInteger)scanLimit
{
    NSUInteger len = content.length;
    if (len == 0) return 0;
    if (fromIndex > len) fromIndex = len;
    if (scanLimit > len) scanLimit = len;
    if (scanLimit <= fromIndex) return fromIndex;

    NSUInteger safeEnd = fromIndex;
    BOOL inFence = NO, inTool = NO, inTable = NO, inMath = NO;
    unichar fenceChar = 0;
    NSUInteger fenceLen = 0;
    NSUInteger lineStart = fromIndex;
    if (lineStart > 0) {
        NSRange prevNl = [content rangeOfString:@"\n"
                                        options:NSBackwardsSearch
                                          range:NSMakeRange(0, lineStart)];
        lineStart = (prevNl.location == NSNotFound) ? 0 : prevNl.location + 1;
    }
    while (lineStart < scanLimit) {
        NSRange scanRange = NSMakeRange(lineStart, scanLimit - lineStart);
        NSRange nl = [content rangeOfString:@"\n" options:0 range:scanRange];
        NSUInteger lineEnd = (nl.location == NSNotFound) ? scanLimit : nl.location;
        BOOL hasNewline = (nl.location != NSNotFound);
        if (!inFence && !inTool && !inTable && !inMath && lineEnd > lineStart) {
            NSUInteger fs = lineStart;
            while (fs < lineEnd) {
                unichar fc0 = [content characterAtIndex:fs];
                if (fc0 != ' ' && fc0 != '\t' && fc0 != '\r') break;
                fs++;
            }
            if (fs == lineEnd) {
                if (hasNewline) safeEnd = lineEnd + 1;
                lineStart = lineEnd + 1;
                continue;
            }
            unichar c0 = [content characterAtIndex:fs];
            if (c0 != '`' && c0 != '~' && c0 != ':' && c0 != '|' && c0 != '$') {
                if (hasNewline) safeEnd = lineEnd + 1;
                lineStart = lineEnd + 1;
                continue;
            }
        }
        NSString *line = [content substringWithRange:NSMakeRange(lineStart, lineEnd - lineStart)];
        NSString *trim = [line stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceCharacterSet]];
        unichar fc = 0;
        NSUInteger fl = 0;
        NSInteger fkind = MDClassifyFenceLine(trim, &fc, &fl, NULL);
        BOOL isToolOpen = [trim hasPrefix:@":::tool"] || [trim hasPrefix:@":::thinking"];
        BOOL isToolClose = [trim isEqualToString:@":::"];
        BOOL isTableLine = [trim hasPrefix:@"|"];
        BOOL isMathSingle = [trim hasPrefix:@"$$"] && [trim hasSuffix:@"$$"] && trim.length > 4;
        BOOL isMathToggle = [trim hasPrefix:@"$$"] && !isMathSingle;
        if (inFence) {
            if (fkind == 2 && fc == fenceChar && fl >= fenceLen) {
                inFence = NO;
                fenceChar = 0;
                fenceLen = 0;
            }
        } else if (inTool) {
            if (isToolClose || isToolOpen) inTool = NO;
        } else if (inTable) {
            if (!isTableLine) inTable = NO;
        } else if (inMath) {
            if (isMathToggle) inMath = NO;
        } else {
            if (fkind == 1 || fkind == 2) {
                inFence = YES;
                fenceChar = fc;
                fenceLen = fl;
            } else if (fkind == 3) {
                // 单行围栏 ```code```：自闭合，不进入块状态
            } else if (isToolOpen) inTool = YES;
            else if (isTableLine) inTable = YES;
            else if (isMathToggle) inMath = YES;
        }
        if (!inFence && !inTool && !inTable && !inMath && hasNewline) {
            safeEnd = lineEnd + 1;
        }
        if (!hasNewline) break;
        lineStart = lineEnd + 1;
    }
    return safeEnd;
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
    unichar fenceChar = 0;
    NSUInteger fenceLen = 0;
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
        if (!inFence && !inTool && !inTable && !inMath && lineEnd > lineStart) {
            NSUInteger fs = lineStart;
            while (fs < lineEnd) {
                unichar fc0 = [content characterAtIndex:fs];
                if (fc0 != ' ' && fc0 != '\t' && fc0 != '\r') break;
                fs++;
            }
            if (fs == lineEnd) {
                if (hasNewline) safeEnd = lineEnd + 1;
                if (!hasNewline) break;
                lineStart = lineEnd + 1;
                continue;
            }
            unichar c0 = [content characterAtIndex:fs];
            if (c0 != '`' && c0 != '~' && c0 != ':' && c0 != '|' && c0 != '$') {
                if (hasNewline) safeEnd = lineEnd + 1;
                if (!hasNewline) break;
                lineStart = lineEnd + 1;
                continue;
            }
        }
        NSString *line = [content substringWithRange:NSMakeRange(lineStart, lineEnd - lineStart)];
        NSString *trim = [line stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceCharacterSet]];

        unichar fc = 0;
        NSUInteger fl = 0;
        NSInteger fkind = MDClassifyFenceLine(trim, &fc, &fl, NULL);
        BOOL isToolOpen = [trim hasPrefix:@":::tool"] || [trim hasPrefix:@":::thinking"];
        BOOL isToolClose = [trim isEqualToString:@":::"];
        BOOL isTableLine = [trim hasPrefix:@"|"];
        // 单行 $$...$$ 自身闭合，不进入块状态；多行 $$ 起止各占一行。
        BOOL isMathSingle = [trim hasPrefix:@"$$"] && [trim hasSuffix:@"$$"] && trim.length > 4;
        BOOL isMathToggle = [trim hasPrefix:@"$$"] && !isMathSingle;

        if (inFence) {
            if (fkind == 2 && fc == fenceChar && fl >= fenceLen) {
                inFence = NO;
                fenceChar = 0;
                fenceLen = 0;
            }
        } else if (inTool) {
            if (isToolClose || isToolOpen) inTool = NO;
        } else if (inTable) {
            // 表格遇非表格行（含空行）闭合。
            if (!isTableLine) inTable = NO;
        } else if (inMath) {
            if (isMathToggle) inMath = NO;
        } else {
            // 块外：检测新块开始。
            if (fkind == 1 || fkind == 2) {
                inFence = YES;
                fenceChar = fc;
                fenceLen = fl;
            } else if (fkind == 3) {
                // 单行围栏 ```code```：自闭合，不进入块状态
            } else if (isToolOpen) inTool = YES;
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
// v261213: 切点只落在"块结构闭合后的行边界"——不再只找任意换行。GPT 补丁
// 指出旧逻辑会把跨切点的代码块/表格/数学块腰斩成两段、丢失块状态导致完成态
// 样式/高度跳变；这里用带上限的块安全扫描实现，且零整串拷贝。
+ (NSAttributedString *)_segmentedRender:(NSString *)content
                                baseFont:(UIFont *)baseFont
                                   width:(CGFloat)width
                                    fast:(BOOL)fast
                               streaming:(BOOL)streaming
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
    const NSUInteger kMaxChunk = 12000;
    while (pos < len) {
        NSUInteger end = MIN(pos + kChunk, len);
        if (end < len) {
            NSUInteger safeEnd = [self _blockSafePrefixLength:content
                                                    fromIndex:pos
                                                    scanLimit:end];
            if (safeEnd > pos) {
                end = safeEnd;
            } else if (streaming) {
                // 流式：单个未闭合块最多延伸到 kMaxChunk，到限硬切（优先最后换行），
                // 杜绝超长未闭合代码块每 chunk 全文扫描+全文解析卡死。
                NSUInteger hardEnd = MIN(pos + kMaxChunk, len);
                NSUInteger hardSafe = [self _blockSafePrefixLength:content
                                                        fromIndex:pos
                                                        scanLimit:hardEnd];
                if (hardSafe > pos) {
                    end = hardSafe;
                } else {
                    NSRange lastNl = [content rangeOfString:@"\n"
                                                    options:NSBackwardsSearch
                                                      range:NSMakeRange(pos, hardEnd - pos)];
                    if (lastNl.location != NSNotFound && lastNl.location + 1 > pos + 1000) {
                        end = lastNl.location + 1;
                    } else {
                        end = hardEnd;
                    }
                }
            } else {
                // 完成态：线性扫到该未闭合块闭合处一次切分（不倍增重复探测）。
                NSUInteger fullSafe = [self _blockSafePrefixLength:content
                                                        fromIndex:pos
                                                        scanLimit:len];
                end = (fullSafe > pos) ? fullSafe : len;
            }
        }
        NSString *seg = [content substringWithRange:NSMakeRange(pos, end - pos)];
        NSAttributedString *segAttr = nil;
        if (streaming && end - pos > kChunk && seg.length > 0) {
            // 流式超长块段：直接纯文本/等宽轻量构造，避免单次 MarkdownParser 重负。
            segAttr = [[[NSAttributedString alloc] initWithString:seg
                                                       attributes:@{
                NSFontAttributeName: baseFont,
                NSForegroundColorAttributeName: [iOS6Theme textColor]
            }] autorelease];
        } else {
            segAttr = [MarkdownParser attributedStringFromMarkdown:seg
                                                          baseFont:baseFont
                                                             width:width
                                                              fast:fast];
        }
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
    attr = [self _segmentedRender:content baseFont:baseFont width:width fast:NO streaming:NO];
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
                [gIRStateCache setObject:st forKey:mid cost:content.length * 96];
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
            // v261210: native prefix comparison avoids a per-character
            // Objective-C message loop over the whole stable prefix.
            BOOL prefixOK = (stable > 0 && stable <= content.length &&
                             stable <= st->_content.length);
            if (prefixOK && content.length > stable &&
                [content hasPrefix:st->_content]) canIncremental = YES;
        }
    }

    if (!canIncremental) {
        // 无法增量（首帧 / 内容被改写 / 宽度变化）→ 分段快解析并建立稳定前缀。
        // v261210: 去掉 12000 纯文本兜底，长回复首帧也保留 markdown 渲染。
        NSAttributedString *full = [self _segmentedRender:content
                                                 baseFont:baseFont
                                                    width:width
                                                     fast:YES
                                                streaming:YES];
        if (!full) full = [[[NSAttributedString alloc] initWithString:content] autorelease];

        // 稳定前缀渲染结果直接取 full 的子串，不再对 stableText 二次解析。
        NSUInteger stableLen = [self _stablePrefixLength:content];
        NSAttributedString *stableAttr = nil;
        if (stableLen > 0 && stableLen <= content.length && stableLen <= full.length) {
            stableAttr = [full attributedSubstringFromRange:NSMakeRange(0, stableLen)];
        }

        IRState *newState = [[IRState alloc] init];
        newState->_content = [content copy];
        newState->_attr = [full retain];
        newState->_width = width;
        newState->_stableCharCount = stableLen;
        newState->_stableAttr = [stableAttr retain];
        @synchronized(self) {
            [gIRStateCache setObject:newState forKey:mid cost:content.length * 96];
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
    NSUInteger newStableLen = [self _blockSafePrefixLength:content
                                                        fromIndex:oldStableCount
                                                        scanLimit:MIN(content.length, oldStableCount + 16000)];
    if (newStableLen < oldStableCount) newStableLen = oldStableCount;  // 单调不回退
    // Parse only newly stable text and the unclosed tail. The stable
    // attributed string is mutated in place at commit time, then copied
    // once for display. The previous implementation copied the entire
    // stable prefix twice on every chunk.
    NSAttributedString *incAttr = nil;
    if (newStableLen > oldStableCount) {
        NSString *incrementalText = [content substringWithRange:
                                     NSMakeRange(oldStableCount, newStableLen - oldStableCount)];
        incAttr = [MarkdownParser attributedStringFromMarkdown:incrementalText
                                                      baseFont:baseFont
                                                         width:width
                                                          fast:YES];
        if (!incAttr) incAttr = [[[NSAttributedString alloc] initWithString:incrementalText] autorelease];
    }

    NSMutableAttributedString *result = nil;
    @synchronized(self) {
        if (st->_stableAttr && st->_stableCharCount == oldStableCount &&
            st->_width == width) {
            NSMutableAttributedString *mutableStable = (id)st->_stableAttr;
            if (![mutableStable isKindOfClass:[NSMutableAttributedString class]]) {
                mutableStable = [[st->_stableAttr mutableCopy] autorelease];
                [st->_stableAttr release];
                st->_stableAttr = [mutableStable retain];
            }
            if (incAttr) [mutableStable appendAttributedString:incAttr];
            result = [mutableStable mutableCopy];
            NSString *newStableText = [content substringToIndex:newStableLen];
            NSString *oldContent = st->_content;
            st->_content = [newStableText copy];
            [oldContent release];
            st->_stableCharCount = newStableLen;
        }
    }
    if (!result) {
        result = [stableSnapshot mutableCopy];
        if (incAttr) [result appendAttributedString:incAttr];
    }
    [stableSnapshot release];

    // Append the unclosed tail only to the displayed result, never to the
    // stable cache, so the next chunk cannot duplicate old tail text.
    if (newStableLen < content.length) {
        NSString *tailText = [content substringFromIndex:newStableLen];
        NSAttributedString *tailAttr = nil;

        // 检测尾部是否处于未闭合代码围栏：流式期间用等宽字体+终端配色直接绘制，
        // 跳过每 chunk 的行号排版/折行/语法高亮（闭合后统一由 MarkdownParser 精排）。
        BOOL lightCode = NO;
        if (tailText.length > 0) {
            NSRange firstNl = [tailText rangeOfString:@"\n"];
            NSUInteger firstEnd = (firstNl.location == NSNotFound) ? tailText.length : firstNl.location;
            NSString *firstLine = [tailText substringToIndex:firstEnd];
            NSString *trimFirst = [firstLine stringByTrimmingCharactersInSet:
                                  [NSCharacterSet whitespaceCharacterSet]];
            NSInteger fk = MDClassifyFenceLine(trimFirst, NULL, NULL, NULL);
            if (fk == 1 || fk == 2) lightCode = YES;
        }

        if (lightCode) {
            NSString *codeBody = tailText;
            NSRange nl0 = [tailText rangeOfString:@"\n"];
            if (nl0.location != NSNotFound) codeBody = [tailText substringFromIndex:nl0.location + 1];
            UIFont *mono = [UIFont fontWithName:@"Courier" size:[iOS6Theme typeMono]] ?: baseFont;
            NSMutableDictionary *attrs = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                mono, NSFontAttributeName,
                [iOS6Theme codeTerminalTextColor], NSForegroundColorAttributeName,
                [iOS6Theme codeTerminalBgColor], NSBackgroundColorAttributeName,
                nil];
            tailAttr = [[[NSAttributedString alloc] initWithString:codeBody attributes:attrs] autorelease];
            NSMutableAttributedString *wrapped = [[NSMutableAttributedString alloc] initWithString:@"\n"];
            [wrapped appendAttributedString:tailAttr];
            tailAttr = [wrapped autorelease];
        } else if (tailText.length > 6000) {
            // 其它超长未闭合尾部（无换行长段/大表格/未闭合 ::: 块）：纯文本轻量显示。
            tailAttr = [[[NSAttributedString alloc] initWithString:tailText
                                                        attributes:@{
                NSFontAttributeName: baseFont,
                NSForegroundColorAttributeName: [iOS6Theme textColor]
            }] autorelease];
        } else {
            tailAttr = [MarkdownParser attributedStringFromMarkdown:tailText
                                                            baseFont:baseFont
                                                               width:width
                                                                fast:YES];
            if (!tailAttr) tailAttr = [[[NSAttributedString alloc] initWithString:tailText] autorelease];
        }
        [result appendAttributedString:tailAttr];
    }

    [st release];
    return [result autorelease];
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
