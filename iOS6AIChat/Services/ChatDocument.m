//
//  ChatDocument.m
//  iOS6AIChat
//
//  见 .h 顶部说明。MRC，iOS 5 安全。
//

#import "ChatDocument.h"
#import "ChatTextView.h"
#import "MarkdownParser.h"
#import "iOS6Theme.h"

static NSString * const kChatScrollCardAttributeName = @"ScrollCard";
static NSString * const kChatThinkStartTag = @"\x00THINK\x00";
static NSString * const kChatThinkEndTag   = @"\x00END\x00";
static NSString * const kChatThinkSep      = @"\x01";
static NSString * const kChatThinkingSegmentSeparator = @"\n\n──────────\n\n";
static CGFloat const kChatScrollCardRowHeight = 18.0f;

#pragma mark - ChatBlock

@implementation ChatBlock

@synthesize type=_type, ctText=_ctText, title=_title, stateKey=_stateKey,
            index=_index, inlineThinking=_inlineThinking, liveSegment=_liveSegment,
            charCount=_charCount, cardType=_cardType, cardRows=_cardRows,
            displayLines=_displayLines, cardContentWidth=_cardContentWidth,
            cardTextHeight=_cardTextHeight;

- (void)dealloc
{
    [_ctText release];
    [_title release];
    [_stateKey release];
    [_cardType release];
    [_cardRows release];
    [_displayLines release];
    [super dealloc];
}

@end

#pragma mark - ChatDocument

@implementation ChatDocument

@synthesize messageID=_messageID, blocks=_blocks, isUser=_isUser, isError=_isError,
            thinkingLive=_thinkingLive, displayedContent=_displayedContent;

- (void)dealloc
{
    [_messageID release];
    [_blocks release];
    [_displayedContent release];
    [super dealloc];
}

#pragma mark - Helpers

static NSCharacterSet *ChatWhitespaceSet(void)
{
    static NSCharacterSet *set = nil;
    if (!set) {
        set = [[NSCharacterSet whitespaceAndNewlineCharacterSet] retain];
    }
    return set;
}

// 裁掉块首尾的换行/回车，并丢弃仅含空白字符的块。
static NSRange ChatTrimBlockRange(NSAttributedString *attr, NSRange r)
{
    if (!attr || r.length == 0) return NSMakeRange(0, 0);
    NSString *s = [attr string];
    NSUInteger len = s.length;
    if (r.location >= len) return NSMakeRange(0, 0);
    if (r.location + r.length > len) r.length = len - r.location;

    NSUInteger start = r.location;
    NSUInteger end = r.location + r.length;
    while (start < end) {
        unichar c = [s characterAtIndex:start];
        if (c == '\n' || c == '\r') start++;
        else break;
    }
    while (end > start) {
        unichar c = [s characterAtIndex:end - 1];
        if (c == '\n' || c == '\r') end--;
        else break;
    }
    if (end <= start) return NSMakeRange(0, 0);

    NSCharacterSet *ws = ChatWhitespaceSet();
    BOOL onlyWhitespace = YES;
    for (NSUInteger i = start; i < end; i++) {
        unichar c = [s characterAtIndex:i];
        if (![ws characterIsMember:c]) {
            onlyWhitespace = NO;
            break;
        }
    }
    if (onlyWhitespace) return NSMakeRange(0, 0);
    return NSMakeRange(start, end - start);
}

static void ChatAddTextBlock(NSMutableArray *blocks, NSAttributedString *attr, NSRange range)
{
    NSRange r = ChatTrimBlockRange(attr, range);
    if (r.length == 0) return;
    NSAttributedString *slice = [attr attributedSubstringFromRange:r];
    if (!slice || slice.length == 0) return;

    ChatBlock *b = [[ChatBlock alloc] init];
    b.type = ChatBlockTypeText;
    b.ctText = [[[ChatCTText alloc] initWithAttributedString:slice] autorelease];
    [blocks addObject:b];
    [b release];
}

static ChatBlock *ChatScrollCardBlock(NSDictionary *card)
{
    if (![card isKindOfClass:[NSDictionary class]]) return nil;

    NSString *type = [card objectForKey:@"type"];
    if (![type isKindOfClass:[NSString class]] || type.length == 0) type = @"T";
    NSArray *rows = [card objectForKey:@"lines"];
    if (![rows isKindOfClass:[NSArray class]] || [rows count] == 0) return nil;

    NSArray *displayLines = [MarkdownParser scrollCardDisplayLinesForType:type rows:rows];
    if (![displayLines isKindOfClass:[NSArray class]] || [displayLines count] == 0) return nil;

    UIFont *mono = [UIFont fontWithName:@"Courier"
                                   size:[iOS6Theme fontPointSizeForBase:12]];
    if (!mono) mono = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];

    NSAttributedString *cardAttr =
        [MarkdownParser scrollCardAttributedStringForType:type
                                                     rows:rows
                                                 baseFont:mono
                                                rowHeight:kChatScrollCardRowHeight];
    if (!cardAttr || cardAttr.length == 0) {
        NSString *plain = [displayLines componentsJoinedByString:@"\n"];
        NSDictionary *attrs = [NSDictionary dictionaryWithObjectsAndKeys:
            mono, NSFontAttributeName,
            [iOS6Theme textColor], NSForegroundColorAttributeName,
            nil];
        cardAttr = [[[NSAttributedString alloc] initWithString:(plain ?: @"")
                                                    attributes:attrs] autorelease];
    }
    if (!cardAttr || cardAttr.length == 0) return nil;

    ChatBlock *b = [[[ChatBlock alloc] init] autorelease];
    b.type = ChatBlockTypeScrollCard;
    b.cardType = type;
    b.cardRows = rows;
    b.displayLines = displayLines;
    b.ctText = [[[ChatCTText alloc] initWithAttributedString:cardAttr] autorelease];

    CGFloat maxW = [b.ctText maxLineWidth];
    CGSize natural = [b.ctText measureSizeForWidth:100000.0f];
    // +4pt 右侧安全边距（避免最后字形贴边/被裁）；高度 +1pt 防止末行
    // 因字体 descent 取整被卡片视口裁掉一部分（"代码块/表格显示不全"）。
    b.cardContentWidth = MAX(ceilf(maxW) + 4.0f, 20.0f);
    CGFloat h = ceilf(natural.height) + 1.0f;
    if (h < 1.0f) h = (CGFloat)[displayLines count] * kChatScrollCardRowHeight;
    b.cardTextHeight = h;
    return b;
}

// 按 ScrollCard 属性把 [range] 切成若干文字块 / 横滑卡片块。
static void ChatAddContentBlocks(NSMutableArray *blocks,
                                 NSAttributedString *attr,
                                 NSRange range)
{
    if (!attr || range.length == 0) return;
    NSUInteger len = attr.length;
    if (len == 0 || range.location >= len) return;
    NSUInteger end = NSMaxRange(range);
    if (end > len) end = len;
    NSUInteger p = range.location;

    while (p < end) {
        NSRange eff;
        NSDictionary *attrs = [attr attributesAtIndex:p
                                longestEffectiveRange:&eff
                                              inRange:NSMakeRange(p, end - p)];
        id card = [attrs objectForKey:kChatScrollCardAttributeName];
        if (card) {
            ChatBlock *cb = ChatScrollCardBlock(card);
            if (cb) [blocks addObject:cb];
            NSUInteger next = NSMaxRange(eff);
            if (next <= p) next = p + 1;
            p = MIN(next, end);
            continue;
        }
        // 合并连续的非卡片 run 成一个文字块，避免把行内样式拆成多块。
        NSUInteger q = NSMaxRange(eff);
        if (q <= p) q = p + 1;
        if (q > end) q = end;
        while (q < end) {
            NSRange eff2;
            NSDictionary *attrs2 = [attr attributesAtIndex:q
                                    longestEffectiveRange:&eff2
                                                  inRange:NSMakeRange(q, end - q)];
            if ([attrs2 objectForKey:kChatScrollCardAttributeName]) break;
            NSUInteger nq = NSMaxRange(eff2);
            if (nq <= q) nq = q + 1;
            if (nq > end) nq = end;
            q = nq;
        }
        ChatAddTextBlock(blocks, attr, NSMakeRange(p, q - p));
        p = q;
    }
}

static BOOL ChatAttrHasScrollCard(NSAttributedString *attr)
{
    if (!attr || attr.length == 0) return NO;
    NSUInteger len = attr.length;
    NSUInteger pos = 0;
    while (pos < len) {
        NSRange eff;
        NSDictionary *attrs = [attr attributesAtIndex:pos
                                longestEffectiveRange:&eff
                                              inRange:NSMakeRange(pos, len - pos)];
        if ([attrs objectForKey:kChatScrollCardAttributeName]) return YES;
        NSUInteger next = NSMaxRange(eff);
        if (next <= pos) break;
        pos = next;
    }
    return NO;
}

// 未闭合/流式中的 THINK 标记：转换成可见的斜体灰色「[思考] 标题\n正文」。
// 转换后仍残留的孤立标记直接删除，避免 \x00/\x01 控制字符被当正文绘制。
static NSAttributedString *ChatTransformThinkingMarkers(NSAttributedString *rendered)
{
    if (!rendered || rendered.length == 0) return rendered;
    NSMutableAttributedString *m = [[rendered mutableCopy] autorelease];
    if (!m) return rendered;

    UIFont *thinkFont = [UIFont italicSystemFontOfSize:[iOS6Theme fontPointSizeForBase:13]];
    UIColor *thinkColor = [iOS6Theme secondaryTextColor];
    NSUInteger searchStart = 0;

    while (searchStart < m.length) {
        NSString *str = m.string;
        if (searchStart >= str.length) break;
        NSRange thinkStart = [str rangeOfString:kChatThinkStartTag
                                        options:0
                                          range:NSMakeRange(searchStart, str.length - searchStart)];
        if (thinkStart.location == NSNotFound) break;
        NSUInteger contentStart = NSMaxRange(thinkStart);
        if (contentStart > str.length) break;
        NSRange endRange = [str rangeOfString:kChatThinkEndTag
                                      options:0
                                        range:NSMakeRange(contentStart, str.length - contentStart)];
        if (endRange.location == NSNotFound) break;

        NSString *thinkContent = [str substringWithRange:
            NSMakeRange(contentStart, endRange.location - contentStart)];
        NSRange sepRange = [thinkContent rangeOfString:kChatThinkSep];
        NSString *title = sepRange.location != NSNotFound
            ? [thinkContent substringToIndex:sepRange.location] : @"思考";
        NSString *body = sepRange.location != NSNotFound
            ? [thinkContent substringFromIndex:sepRange.location + sepRange.length] : thinkContent;
        NSString *replacement = [NSString stringWithFormat:@"\n[思考] %@\n%@\n", title, body];
        NSRange replaceRange = NSMakeRange(thinkStart.location,
            NSMaxRange(endRange) - thinkStart.location);
        if (NSMaxRange(replaceRange) > m.length) break;
        [m replaceCharactersInRange:replaceRange withString:replacement];
        NSRange newRange = NSMakeRange(thinkStart.location, replacement.length);
        [m addAttribute:NSFontAttributeName value:thinkFont range:newRange];
        [m addAttribute:NSForegroundColorAttributeName value:thinkColor range:newRange];
        searchStart = NSMaxRange(newRange);
    }

    // 删除残留的孤立标记 / 分隔符。
    NSString *removeTags[3] = { kChatThinkStartTag, kChatThinkEndTag, kChatThinkSep };
    for (int t = 0; t < 3; t++) {
        NSString *tag = removeTags[t];
        NSRange r = [m.string rangeOfString:tag];
        while (r.location != NSNotFound) {
            [m deleteCharactersInRange:r];
            r = [m.string rangeOfString:tag];
        }
    }
    return m;
}

#pragma mark - Builder

+ (ChatDocument *)documentWithRenderedAttr:(NSAttributedString *)rendered
                          displayedContent:(NSString *)displayedContent
                         displayedThinking:(NSString *)displayedThinking
                                 messageID:(NSString *)messageID
                                    isUser:(BOOL)isUser
                                   isError:(BOOL)isError
{
    ChatDocument *doc = [[[ChatDocument alloc] init] autorelease];
    doc.messageID = messageID ?: @"";
    doc.isUser = isUser;
    doc.isError = isError;
    doc.displayedContent = displayedContent ?: @"";

    NSMutableArray *blocks = [NSMutableArray array];
    UIFont *baseFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    (void)baseFont;
    UIFont *thinkFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
    UIColor *thinkColor = [iOS6Theme secondaryTextColor];

    NSString *content = displayedContent ?: @"";
    NSString *thinking = displayedThinking ?: @"";

    // 与旧 _isThinkingLive 完全一致：正文还没开始（空或「…」）而思考已有内容。
    BOOL thinkingLive = (!isUser && thinking.length > 0 &&
                         (content.length == 0 || [content isEqualToString:@"…"]));
    doc.thinkingLive = thinkingLive;

    // 1) reasoning_content 独立思考块（消息顶部）。有 :::thinking 内联块时隐藏，
    //    与旧逻辑保持一致。
    BOOL hasLegacyInlineThinking = [content rangeOfString:@":::thinking"].location != NSNotFound;
    if (!isUser && thinking.length > 0 && !hasLegacyInlineThinking) {
        NSArray *segments = [thinking componentsSeparatedByString:kChatThinkingSegmentSeparator];
        NSInteger segIdx = 0;
        for (NSString *segText in segments) {
            NSString *trimmed = [segText stringByTrimmingCharactersInSet:
                                 [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length == 0) {
                segIdx++;
                continue;
            }
            ChatBlock *b = [[[ChatBlock alloc] init] autorelease];
            b.type = ChatBlockTypeThinking;
            b.inlineThinking = NO;
            b.index = segIdx;
            b.stateKey = [NSString stringWithFormat:@"%@_%ld", doc.messageID, (long)segIdx];
            b.charCount = (NSInteger)trimmed.length;
            b.liveSegment = (thinkingLive && segIdx == (NSInteger)[segments count] - 1);
            b.ctText = [ChatCTText textWithString:trimmed font:thinkFont color:thinkColor];
            [blocks addObject:b];
            segIdx++;
        }
    }

    NSAttributedString *attr = rendered;
    if (!attr) attr = [[[NSAttributedString alloc] initWithString:@""] autorelease];

    if (isUser || isError) {
        ChatAddContentBlocks(blocks, attr, NSMakeRange(0, attr.length));
    } else {
        NSString *s = attr.string ?: @"";
        NSUInteger len = s.length;

        NSUInteger thinkCount = 0, endCount = 0;
        if (len > 0) {
            NSUInteger p = 0;
            while (p < len) {
                NSRange r = [s rangeOfString:kChatThinkStartTag
                                     options:0
                                       range:NSMakeRange(p, len - p)];
                if (r.location == NSNotFound) break;
                thinkCount++;
                NSUInteger np = NSMaxRange(r);
                if (np <= p) break;
                p = np;
            }
            p = 0;
            while (p < len) {
                NSRange r = [s rangeOfString:kChatThinkEndTag
                                     options:0
                                       range:NSMakeRange(p, len - p)];
                if (r.location == NSNotFound) break;
                endCount++;
                NSUInteger np = NSMaxRange(r);
                if (np <= p) break;
                p = np;
            }
        }

        BOOL hasThink = (thinkCount > 0);
        BOOL closedThink = (hasThink && thinkCount == endCount);
        BOOL hasScroll = ChatAttrHasScrollCard(attr);

        if (closedThink) {
            NSUInteger searchStart = 0;
            NSInteger thinkIdx = 0;
            while (searchStart < len) {
                NSRange tr = [s rangeOfString:kChatThinkStartTag
                                      options:0
                                        range:NSMakeRange(searchStart, len - searchStart)];
                if (tr.location == NSNotFound) {
                    ChatAddContentBlocks(blocks, attr,
                        NSMakeRange(searchStart, len - searchStart));
                    break;
                }
                if (tr.location > searchStart) {
                    ChatAddContentBlocks(blocks, attr,
                        NSMakeRange(searchStart, tr.location - searchStart));
                }
                NSUInteger contentStart = NSMaxRange(tr);
                NSRange er = [s rangeOfString:kChatThinkEndTag
                                      options:0
                                        range:NSMakeRange(contentStart, len - contentStart)];
                if (er.location == NSNotFound) {
                    // 防御：计数闭合但此处找不到，剩余按普通文字处理。
                    ChatAddContentBlocks(blocks, attr,
                        NSMakeRange(contentStart, len - contentStart));
                    break;
                }
                NSString *thinkContent = [s substringWithRange:
                    NSMakeRange(contentStart, er.location - contentStart)];
                NSRange sepRange = [thinkContent rangeOfString:kChatThinkSep];
                NSString *title = sepRange.location != NSNotFound
                    ? [thinkContent substringToIndex:sepRange.location] : @"思考";
                NSString *thinkText = sepRange.location != NSNotFound
                    ? [thinkContent substringFromIndex:sepRange.location + sepRange.length]
                    : thinkContent;
                if (title.length == 0) title = @"思考";

                ChatBlock *b = [[[ChatBlock alloc] init] autorelease];
                b.type = ChatBlockTypeThinking;
                b.inlineThinking = YES;
                b.index = thinkIdx;
                b.title = title;
                b.charCount = (NSInteger)thinkText.length;
                b.stateKey = [NSString stringWithFormat:@"%@_inline_%ld",
                              doc.messageID, (long)thinkIdx];
                if (thinkText.length > 0) {
                    b.ctText = [ChatCTText textWithString:thinkText
                                                     font:thinkFont
                                                    color:thinkColor];
                }
                [blocks addObject:b];
                thinkIdx++;
                searchStart = NSMaxRange(er);
            }
        } else if (hasThink) {
            // 流式中 / 被中断的未闭合思考标记：转成可见文本再按卡片切分。
            NSAttributedString *transformed = ChatTransformThinkingMarkers(attr);
            ChatAddContentBlocks(blocks, transformed,
                                 NSMakeRange(0, transformed.length));
        } else if (hasScroll) {
            ChatAddContentBlocks(blocks, attr, NSMakeRange(0, attr.length));
        } else {
            ChatAddContentBlocks(blocks, attr, NSMakeRange(0, attr.length));
        }
    }

    doc.blocks = blocks;
    return doc;
}

@end
