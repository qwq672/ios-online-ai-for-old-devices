//
//  ChatLayoutEngine.m
//  iOS6AIChat
//
//  见 .h 顶部说明。MRC，iOS 5 安全。
//

#import "ChatLayoutEngine.h"
#import "ChatRenderPipeline.h"
#import "ChatTextView.h"
#import "Message.h"
#import "iOS6Theme.h"
#import "ChatImageSupport.h"

static CGFloat const kChatOuterPad        = 8.0f;   // 屏幕边距（气泡）
static CGFloat const kChatVerticalPad     = 3.0f;   // cell 上下留白
static CGFloat const kChatContentInset    = 12.0f;  // 气泡内左右留白（文本/卡片）
static CGFloat const kChatContentTopPad   = 10.0f;  // 气泡内顶部留白（用户/错误）
static CGFloat const kChatContentBottomPad= 8.0f;   // 气泡内底部留白
static CGFloat const kChatBlockGap        = 6.0f;   // 块间距
static CGFloat const kChatHeaderH         = 34.0f;  // AI 面板铭牌 header
static CGFloat const kChatToggleH         = 22.0f;  // 思考卡标题行高
static CGFloat const kChatScrollCardPad   = 8.0f;   // 横滑卡内边距
static CGFloat const kChatButtonAreaH     = 26.0f;  // 气泡下操作按钮区
static CGFloat const kChatTailH           = 11.0f;  // 用户气泡尾巴预留

#pragma mark - Layout objects

@implementation ChatLayoutItem

@synthesize type=_type, blockIndex=_blockIndex, frame=_frame, block=_block,
            textRange=_textRange,
            toggleFrame=_toggleFrame, bodyFrame=_bodyFrame,
            separatorFrame=_separatorFrame, expanded=_expanded,
            headerTitle=_headerTitle, contentWidth=_contentWidth,
            contentHeight=_contentHeight, thumbRects=_thumbRects;

- (void)dealloc
{
    [_block release];
    [_headerTitle release];
    [_thumbRects release];
    [super dealloc];
}

@end

@implementation ChatLayout

@synthesize bubbleFrame=_bubbleFrame, rowHeight=_rowHeight,
            bubbleWidth=_bubbleWidth, bubbleHeight=_bubbleHeight,
            headerH=_headerH, outerWidth=_outerWidth, showAvatar=_showAvatar,
            useBubble=_useBubble, isErrorBubble=_isErrorBubble,
            isGenImage=_isGenImage, items=_items, document=_document;

- (void)dealloc
{
    [_items release];
    [_document release];
    [super dealloc];
}

@end

#pragma mark - Engine

// 思考卡展开状态（messageID 派生 key -> @"1"）
static NSMutableDictionary *gExpandedThinking = nil;
static void ChatEnsureExpandedStore(void)
{
    if (gExpandedThinking) return;
    @synchronized([ChatLayoutEngine class]) {
        if (!gExpandedThinking) {
            gExpandedThinking = [[NSMutableDictionary alloc] init];
        }
    }
}

// 单一缓存：完成态布局（流式不缓存，由单条 memo 兜住同 chunk 的重复查询）
static NSCache *gLayoutCache = nil;
static void ChatEnsureLayoutCache(void)
{
    if (gLayoutCache) return;
    @synchronized([ChatLayoutEngine class]) {
        if (!gLayoutCache) {
            gLayoutCache = [[NSCache alloc] init];
            [gLayoutCache setCountLimit:128];
            [gLayoutCache setTotalCostLimit:3 * 1024 * 1024];
        }
    }
}

// 最近一次布局 memo（cell apply → heightForRow 同一时刻复用，流式每 chunk 只算一次）
static Message *gMemoMessage = nil;
static NSString *gMemoContent = nil;
static NSString *gMemoThinking = nil;
static NSArray *gMemoImages = nil;
static NSString *gMemoGenPath = nil;
static NSArray *gMemoGenPaths = nil;
static NSArray *gMemoVariants = nil;
static NSInteger gMemoVariantIdx = -1;
static CGFloat gMemoOuterWidth = 0;
static BOOL gMemoStreaming = NO;
static ChatLayout *gMemoLayout = nil;

@implementation ChatLayoutEngine

#pragma mark Geometry helpers

+ (CGFloat)contentMaxWidthForOuterWidth:(CGFloat)outerWidth
{
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        return MIN(outerWidth, 600.0f);
    }
    return outerWidth;
}

+ (CGFloat)userBubbleMaxWidthForOuterWidth:(CGFloat)outerWidth
{
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        return MIN(outerWidth - 16.0f, 480.0f);
    }
    return 280.0f;
}

+ (CGFloat)unifiedTextWidthForOuterWidth:(CGFloat)outerWidth
{
    CGFloat maxBubbleWidth = outerWidth - 2 * kChatOuterPad;
    maxBubbleWidth = MIN(maxBubbleWidth, [self userBubbleMaxWidthForOuterWidth:outerWidth]);
    CGFloat w = maxBubbleWidth - 2 * kChatContentInset;
    if (w < 60.0f) w = 60.0f;
    return w;
}

+ (CGFloat)aiTextWidthForOuterWidth:(CGFloat)outerWidth
{
    CGFloat contentW = [self contentMaxWidthForOuterWidth:outerWidth];
    CGFloat w = contentW - 2 * kChatContentInset;
    if (w < 60.0f) w = 60.0f;
    return w;
}

+ (CGFloat)genImageDisplayWidthForOuterWidth:(CGFloat)outerWidth
{
    CGFloat contentW = [self contentMaxWidthForOuterWidth:outerWidth];
    CGFloat w = MIN(contentW - 2 * kChatContentInset, 272.0f);
    if (w < 60.0f) w = MAX(60.0f, outerWidth - 2 * kChatContentInset);
    return w;
}

#pragma mark Expanded state

+ (BOOL)isThinkingExpanded:(NSString *)key
{
    if (!key) return NO;
    ChatEnsureExpandedStore();
    @synchronized(gExpandedThinking) {
        return [gExpandedThinking objectForKey:key] != nil;
    }
}

+ (void)setThinkingExpanded:(BOOL)expanded forKey:(NSString *)key
{
    if (!key) return;
    ChatEnsureExpandedStore();
    @synchronized(gExpandedThinking) {
        if (expanded) [gExpandedThinking setObject:@"1" forKey:key];
        else [gExpandedThinking removeObjectForKey:key];
    }
    [self flushLayoutCaches];
}

#pragma mark Cache

+ (void)flushLayoutCaches
{
    if (gLayoutCache) [gLayoutCache removeAllObjects];
    @synchronized(self) {
        [gMemoMessage release]; gMemoMessage = nil;
        [gMemoContent release]; gMemoContent = nil;
        [gMemoThinking release]; gMemoThinking = nil;
        [gMemoImages release]; gMemoImages = nil;
        [gMemoGenPath release]; gMemoGenPath = nil;
        [gMemoGenPaths release]; gMemoGenPaths = nil;
        [gMemoVariants release]; gMemoVariants = nil;
        [gMemoLayout release]; gMemoLayout = nil;
        gMemoOuterWidth = 0;
        gMemoStreaming = NO;
        gMemoVariantIdx = -1;
    }
}

+ (ChatLayout *)_memoLayoutForMessage:(Message *)message
                           outerWidth:(CGFloat)outerWidth
                            streaming:(BOOL)streaming
{
    @synchronized(self) {
        if (!gMemoLayout) return nil;
        if (gMemoMessage != message) return nil;
        if (gMemoOuterWidth != outerWidth) return nil;
        if (gMemoStreaming != streaming) return nil;
        if (gMemoVariantIdx != message.currentVariantIndex) return nil;
        if (gMemoContent != message.content) return nil;
        if (gMemoThinking != message.thinking) return nil;
        if (gMemoImages != message.images) return nil;
        if (gMemoGenPath != message.generatedImagePath) return nil;
        if (gMemoGenPaths != message.generatedImagePaths) return nil;
        if (gMemoVariants != message.variants) return nil;
        return [[gMemoLayout retain] autorelease];
    }
}

+ (void)_storeMemoLayout:(ChatLayout *)layout
              forMessage:(Message *)message
              outerWidth:(CGFloat)outerWidth
               streaming:(BOOL)streaming
{
    @synchronized(self) {
        [gMemoMessage release];
        gMemoMessage = [message retain];
        [gMemoContent release];
        gMemoContent = [message.content retain];
        [gMemoThinking release];
        gMemoThinking = [message.thinking retain];
        [gMemoImages release];
        gMemoImages = [message.images retain];
        [gMemoGenPath release];
        gMemoGenPath = [message.generatedImagePath retain];
        [gMemoGenPaths release];
        gMemoGenPaths = [message.generatedImagePaths retain];
        [gMemoVariants release];
        gMemoVariants = [message.variants retain];
        gMemoVariantIdx = message.currentVariantIndex;
        gMemoOuterWidth = outerWidth;
        gMemoStreaming = streaming;
        [gMemoLayout release];
        gMemoLayout = [layout retain];
    }
}

#pragma mark Layout

+ (ChatLayout *)layoutForMessage:(Message *)message outerWidth:(CGFloat)outerWidth
{
    if (!message || outerWidth <= 0.0f) return nil;
    ChatEnsureLayoutCache();

    BOOL streaming = (message.currentVariantIndex >= 0)
        ? NO
        : [ChatRenderPipeline isMessageStreaming:message.messageID];

    // 1) 单条 memo：cell apply 后紧接的 heightForRow 直接复用。
    ChatLayout *memo = [self _memoLayoutForMessage:message
                                        outerWidth:outerWidth
                                         streaming:streaming];
    if (memo) return memo;

    NSString *dispContent = [Message displayedContentForMessage:message] ?: @"";
    NSString *dispThinking = [Message displayedThinkingForMessage:message] ?: @"";

    // 2) 完成态 NSCache。
    NSString *cacheKey = nil;
    if (!streaming) {
        NSUInteger ch = [dispContent hash];
        NSUInteger th = [dispThinking hash];
        NSUInteger imagesCount = [message.images isKindOfClass:[NSArray class]]
            ? [message.images count] : 0;
        NSArray *genFilesForKey = [message allGeneratedImageFileNames];
        NSUInteger genCount = [genFilesForKey count];
        NSUInteger genFirstHash = genCount > 0 ? [[genFilesForKey objectAtIndex:0] hash] : 0;
        NSUInteger imgFirstHash = imagesCount > 0 ? [[message.images objectAtIndex:0] hash] : 0;
        cacheKey = [NSString stringWithFormat:@"%@_%.0f_%lu_%lu_%lu_%lu_%ld_%lu_%lu_%lu_%lu_S",
                    message.messageID ?: @"",
                    (double)outerWidth,
                    (unsigned long)dispContent.length, (unsigned long)ch,
                    (unsigned long)dispThinking.length, (unsigned long)th,
                    (long)message.currentVariantIndex,
                    (unsigned long)imagesCount,
                    (unsigned long)message.generatedImagePath.length,
                    (unsigned long)genCount,
                    (unsigned long)(genFirstHash ^ imgFirstHash)];
        ChatLayout *cached = [gLayoutCache objectForKey:cacheKey];
        if (cached) {
            [self _storeMemoLayout:cached forMessage:message
                       outerWidth:outerWidth streaming:NO];
            return cached;
        }
    }

    BOOL isUser = message.isUser;
    BOOL isError = (!isUser && [dispContent hasPrefix:@"⚠️"]);
    BOOL useBubble = (isUser || isError);
    BOOL isGenImage = [message isImageGenResult];

    CGFloat contentMaxW = [self contentMaxWidthForOuterWidth:outerWidth];
    CGFloat contentOriginX = (outerWidth - contentMaxW) / 2.0f;
    if (contentOriginX < 0.0f) contentOriginX = 0.0f;

    CGFloat maxBubbleW;
    if (useBubble) {
        maxBubbleW = MIN(outerWidth - 2 * kChatOuterPad,
                         [self userBubbleMaxWidthForOuterWidth:outerWidth]);
    } else {
        maxBubbleW = MIN(outerWidth, contentMaxW);
    }
    if (maxBubbleW < 60.0f) maxBubbleW = 60.0f;

    CGFloat textWidth = useBubble
        ? [self unifiedTextWidthForOuterWidth:outerWidth]
        : [self aiTextWidthForOuterWidth:outerWidth];
    if (textWidth < 60.0f) textWidth = 60.0f;

    ChatDocument *doc = [ChatRenderPipeline documentForMessage:message width:textWidth];
    if (!doc) {
        doc = [[[ChatDocument alloc] init] autorelease];
        doc.messageID = message.messageID ?: @"";
        doc.isUser = isUser;
        doc.isError = isError;
        doc.displayedContent = dispContent;
    }

    BOOL showAvatar = (!isUser && !useBubble);
    CGFloat headerH = showAvatar ? kChatHeaderH : 0.0f;
    CGFloat startY = showAvatar ? (headerH + 4.0f) : kChatContentTopPad;

    NSMutableArray *items = [NSMutableArray array];
    CGFloat y = startY;
    BOOL contentStarted = NO;
    CGFloat maxContentW = 0.0f;

    // 3) 生图结果大图（仅恰好 1 张生成图时放大图；多张走下方缩略图条）
    NSArray *genFiles = [message allGeneratedImageFileNames];
    if ([genFiles count] == 1) {
        CGFloat genW = [self genImageDisplayWidthForOuterWidth:outerWidth];
        ChatLayoutItem *it = [[[ChatLayoutItem alloc] init] autorelease];
        it.type = ChatLayoutItemTypeGeneratedImage;
        it.frame = CGRectMake(kChatContentInset, y, genW, genW);
        [items addObject:it];
        y += genW;
        contentStarted = YES;
        maxContentW = MAX(maxContentW, genW);
    }

    // 4) 文档块依次堆叠
    NSArray *blocks = doc.blocks ?: [NSArray array];
    for (NSUInteger i = 0; i < [blocks count]; i++) {
        ChatBlock *block = [blocks objectAtIndex:i];
        if (!block) continue;

        if (block.type == ChatBlockTypeText) {
            ChatCTText *ct = block.ctText;
            if (!ct || [ct length] == 0) continue;
            // AI 面板宽度固定为 contentMaxWidth，不需要按内容收缩；
            // 省掉一次 CTTypesetter 全量排版（流式每 chunk × 文本块的成本）。
            CGFloat lineW = 0.0f;
            if (useBubble) {
                lineW = [ct maxLineWidthForWidth:textWidth];
            }
            // v261216-B99: 长文本在布局层按行边界切成 ≤480pt 的 tile，
            // 每个 tile 仍是同一份 ChatCTText 的字符范围，不重复转换/拷贝。
            NSArray *tileRanges = nil;
            if ([ct length] > 1000) {
                tileRanges = [ct tileRangesForWidth:textWidth maxHeight:480.0f];
            }
            if (!tileRanges || [tileRanges count] == 0) {
                tileRanges = [NSArray arrayWithObject:
                    [NSValue valueWithRange:NSMakeRange(0, [ct length])]];
            }
            BOOL firstTile = YES;
            for (NSValue *rv in tileRanges) {
                NSRange tr = [rv rangeValue];
                if (tr.length == 0) continue;
                CGSize sz = [ct measureSizeForRange:tr width:textWidth];
                CGFloat h = sz.height;
                if (h < 1.0f) continue;
                if (firstTile) {
                    if (contentStarted) y += kChatBlockGap;
                }
                ChatLayoutItem *it = [[[ChatLayoutItem alloc] init] autorelease];
                it.type = ChatLayoutItemTypeText;
                it.blockIndex = (NSInteger)i;
                it.block = block;
                it.textRange = tr;
                it.frame = CGRectMake(kChatContentInset, y, textWidth, h);
                [items addObject:it];
                y += h;
                contentStarted = YES;
                firstTile = NO;
            }
            if (lineW > maxContentW) maxContentW = lineW;

        } else if (block.type == ChatBlockTypeThinking) {
            BOOL expanded = block.inlineThinking
                ? [self isThinkingExpanded:block.stateKey]
                : (doc.thinkingLive || [self isThinkingExpanded:block.stateKey]);

            NSString *headerTitle = nil;
            if (block.inlineThinking) {
                NSString *t = (block.title.length > 0) ? block.title : @"思考";
                headerTitle = expanded
                    ? [NSString stringWithFormat:@"%@ · 点击收起", t]
                    : [NSString stringWithFormat:@"%@ · 点击展开", t];
            } else {
                if (block.liveSegment) {
                    headerTitle = @"深度思考中…";
                } else if (expanded) {
                    headerTitle = [NSString stringWithFormat:@"思考 #%ld · 点击收起",
                                   (long)(block.index + 1)];
                } else {
                    headerTitle = [NSString stringWithFormat:
                                   @"思考 #%ld · 点击展开 — %ld 字",
                                   (long)(block.index + 1), (long)block.charCount];
                }
            }

            CGFloat cardW = textWidth;
            CGFloat bodyW = MAX(cardW - 2 * 6.0f, 20.0f);
            CGFloat bodyH = 0.0f;
            if (expanded && block.ctText && [block.ctText length] > 0) {
                bodyH = [block.ctText measureSizeForWidth:bodyW].height;
            }
            CGFloat cardH = 26.0f;
            if (expanded) cardH = 25.0f + bodyH + 6.0f;

            if (contentStarted) y += kChatBlockGap;
            ChatLayoutItem *it = [[[ChatLayoutItem alloc] init] autorelease];
            it.type = ChatLayoutItemTypeThinkingCard;
            it.blockIndex = (NSInteger)i;
            it.block = block;
            it.expanded = expanded;
            it.headerTitle = headerTitle;
            it.frame = CGRectMake(kChatContentInset, y, cardW, cardH);
            it.toggleFrame = CGRectMake(0.0f, 0.0f, cardW, kChatToggleH);
            it.separatorFrame = expanded
                ? CGRectMake(5.0f, kChatToggleH, cardW - 10.0f, 1.0f)
                : CGRectZero;
            it.bodyFrame = expanded
                ? CGRectMake(6.0f, 25.0f, bodyW, bodyH)
                : CGRectZero;
            [items addObject:it];
            y += cardH;
            contentStarted = YES;

        } else if (block.type == ChatBlockTypeScrollCard) {
            CGFloat cardH = block.cardTextHeight + 2 * kChatScrollCardPad;
            if (cardH < 1.0f) continue;
            if (contentStarted) y += kChatBlockGap;
            ChatLayoutItem *it = [[[ChatLayoutItem alloc] init] autorelease];
            it.type = ChatLayoutItemTypeScrollCard;
            it.blockIndex = (NSInteger)i;
            it.block = block;
            it.frame = CGRectMake(kChatContentInset, y, textWidth, cardH);
            it.contentWidth = block.cardContentWidth;
            it.contentHeight = block.cardTextHeight;
            [items addObject:it];
            y += cardH;
            contentStarted = YES;
        }
    }

    // 5) 图片缩略图条（3 列多行：多张生成图 + 用户图片，同源 ChatImageSupport）
    NSUInteger userImgCount = [message.images isKindOfClass:[NSArray class]]
        ? [message.images count] : 0;
    NSUInteger stripTotal = AIStripTotalCount(genFiles, userImgCount);
    if (stripTotal > 0) {
        if (contentStarted) y += kChatBlockGap;
        CGFloat avail = textWidth;
        CGSize stripSz = AIStripSizeForCount(stripTotal, avail);
        NSMutableArray *thumbs = [NSMutableArray arrayWithCapacity:stripTotal];
        for (NSUInteger i = 0; i < stripTotal; i++) {
            CGRect r = AIStripRectForIndex(i, stripTotal, avail);
            [thumbs addObject:[NSValue valueWithCGRect:
                CGRectMake(kChatContentInset + r.origin.x, y + r.origin.y,
                           r.size.width, r.size.height)]];
        }
        ChatLayoutItem *it = [[[ChatLayoutItem alloc] init] autorelease];
        it.type = ChatLayoutItemTypeImageStrip;
        it.frame = CGRectMake(kChatContentInset, y, stripSz.width, stripSz.height);
        it.thumbRects = thumbs;
        [items addObject:it];
        y += stripSz.height;
        contentStarted = YES;
        if (stripSz.width > maxContentW) maxContentW = stripSz.width;
    }

    // 6) 气泡尺寸
    CGFloat tailH = (useBubble && !isError) ? kChatTailH : 0.0f;
    CGFloat bubbleHeight = y + kChatContentBottomPad + tailH;
    if (bubbleHeight < 40.0f) bubbleHeight = 40.0f;

    CGFloat bubbleWidth;
    if (useBubble) {
        CGFloat naturalW = ceilf(maxContentW) + 2 * kChatContentInset;
        bubbleWidth = MAX(60.0f, naturalW);
        if (bubbleWidth > maxBubbleW) bubbleWidth = maxBubbleW;
    } else {
        bubbleWidth = maxBubbleW;
    }

    CGFloat bubbleX;
    if (!useBubble) {
        bubbleX = contentOriginX;
    } else if (isUser) {
        CGFloat contentRight = contentOriginX + contentMaxW;
        bubbleX = contentRight - bubbleWidth - kChatOuterPad;
        if (bubbleX < kChatOuterPad) bubbleX = kChatOuterPad;
    } else {
        bubbleX = (outerWidth - bubbleWidth) / 2.0f;
        if (bubbleX < kChatOuterPad) bubbleX = kChatOuterPad;
    }
    CGFloat bubbleY = kChatVerticalPad;

    // 7) 行高（气泡 + 上下 pad + 操作按钮区）
    CGFloat buttonH = (dispContent.length > 0) ? kChatButtonAreaH : 0.0f;
    CGFloat rowHeight = bubbleHeight + 2 * kChatVerticalPad + buttonH;
    if (rowHeight < 50.0f) rowHeight = 50.0f;

    ChatLayout *layout = [[[ChatLayout alloc] init] autorelease];
    layout.bubbleFrame = CGRectMake(bubbleX, bubbleY, bubbleWidth, bubbleHeight);
    layout.bubbleWidth = bubbleWidth;
    layout.bubbleHeight = bubbleHeight;
    layout.rowHeight = rowHeight;
    layout.headerH = headerH;
    layout.outerWidth = outerWidth;
    layout.showAvatar = showAvatar;
    layout.useBubble = useBubble;
    layout.isErrorBubble = isError;
    layout.isGenImage = isGenImage;
    layout.items = items;
    layout.document = doc;

    if (cacheKey) {
        NSInteger cost = 1024 + (NSInteger)(dispContent.length * 4 +
                                           dispThinking.length * 2);
        [gLayoutCache setObject:layout forKey:cacheKey cost:cost];
    }
    [self _storeMemoLayout:layout forMessage:message
                outerWidth:outerWidth streaming:streaming];
    return layout;
}

@end
