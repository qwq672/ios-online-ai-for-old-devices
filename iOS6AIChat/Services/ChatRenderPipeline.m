//
//  ChatRenderPipeline.m
//  iOS6AIChat
//
//  见 .h 顶部说明。MRC，iOS 5 安全。
//

#ifdef AICHAT_CHAT_V2

#import "ChatRenderPipeline.h"
#import "ChatDocument.h"
#import "ChatLayoutEngine.h"
#import "Message.h"
#import "iOS6Theme.h"
#import "IncrementalRenderer.h"

static NSCache *gDocumentCache = nil;
static NSMutableSet *gStreamingMessageIDs = nil;

// v261216-B98: 流式单条文档缓存。一次刷新内 cell applyMessage 与表格
// heightForRow 会多次取同一消息文档；旧做法每次重跑全文切块 + CoreText 转换。
// 这里按 (messageID,width,variant,内容指针,思考指针) 复用最近一份流式文档，
// 内容一变（下一 chunk）自然失效；完成态仍走 gDocumentCache。
static ChatDocument *gLastStreamDoc = nil;
static NSString *gLastStreamMessageID = nil;
static NSString *gLastStreamContent = nil;
static NSString *gLastStreamThinking = nil;
static CGFloat gLastStreamWidth = 0;
static NSInteger gLastStreamVariant = -1;

static void ChatClearLastStreamDoc(void)
{
    [gLastStreamDoc release]; gLastStreamDoc = nil;
    [gLastStreamMessageID release]; gLastStreamMessageID = nil;
    [gLastStreamContent release]; gLastStreamContent = nil;
    [gLastStreamThinking release]; gLastStreamThinking = nil;
    gLastStreamWidth = 0;
    gLastStreamVariant = -1;
}

@implementation ChatRenderPipeline

+ (void)_ensureStatics
{
    if (gDocumentCache && gStreamingMessageIDs) return;
    @synchronized(self) {
        if (!gDocumentCache) {
            gDocumentCache = [[NSCache alloc] init];
            [gDocumentCache setCountLimit:80];
            // 文档里同时持有渲染 attr 与逐块转换后的 CT 文本，给 6MB 硬顶，
            // 避免 256MB 老设备上缓存长回答把 jetsam 顶爆。
            [gDocumentCache setTotalCostLimit:6 * 1024 * 1024];
        }
        if (!gStreamingMessageIDs) {
            gStreamingMessageIDs = [[NSMutableSet alloc] init];
        }
    }
}

#pragma mark - Streaming markers

+ (void)markMessageStreaming:(NSString *)messageID
{
    if (!messageID) return;
    [self _ensureStatics];
    @synchronized(gStreamingMessageIDs) {
        [gStreamingMessageIDs addObject:messageID];
    }
}

+ (void)markMessageDone:(NSString *)messageID
{
    if (!messageID) return;
    [self _ensureStatics];
    @synchronized(gStreamingMessageIDs) {
        [gStreamingMessageIDs removeObject:messageID];
    }
    BOOL clearStreamDoc = NO;
    @synchronized(self) {
        if (gLastStreamMessageID &&
            [gLastStreamMessageID isEqualToString:messageID]) {
            clearStreamDoc = YES;
        }
    }
    if (clearStreamDoc) {
        @synchronized(self) {
            ChatClearLastStreamDoc();
        }
    }
}

+ (BOOL)isMessageStreaming:(NSString *)messageID
{
    if (!messageID) return NO;
    [self _ensureStatics];
    @synchronized(gStreamingMessageIDs) {
        return [gStreamingMessageIDs containsObject:messageID];
    }
}

#pragma mark - Document

+ (ChatDocument *)documentForMessage:(Message *)message width:(CGFloat)width
{
    if (!message) return nil;
    [self _ensureStatics];
    if (width < 1.0f) width = 1.0f;

    NSInteger variantIndex = message.currentVariantIndex;
    BOOL streaming = (variantIndex >= 0)
        ? NO
        : [self isMessageStreaming:message.messageID];

    NSString *origContent = [Message displayedContentForMessage:message] ?: @"";
    NSString *dispThinking = [Message displayedThinkingForMessage:message] ?: @"";

    // 渲染用字符串：占位「…」→「正在思考…」（只影响渲染，不改数据源）。
    NSString *renderContent = origContent;
    if (!message.isUser && [renderContent isEqualToString:@"…"]) {
        renderContent = @"正在思考…";
    }

    // 变体快照与实时消息使用独立的增量渲染状态 ID，互不污染。
    NSString *renderID = message.messageID ?: @"__nil__";
    if (variantIndex >= 0) {
        renderID = [NSString stringWithFormat:@"%@_v%ld", renderID, (long)variantIndex];
    }

    if (streaming) {
        @synchronized(self) {
            if (gLastStreamDoc && gLastStreamWidth == width &&
                gLastStreamVariant == variantIndex &&
                gLastStreamContent == origContent &&
                gLastStreamThinking == dispThinking &&
                gLastStreamMessageID &&
                ((gLastStreamMessageID == message.messageID) ||
                 [gLastStreamMessageID isEqualToString:(message.messageID ?: @"")])) {
                return [[gLastStreamDoc retain] autorelease];
            }
        }
    }

    NSString *cacheKey = nil;
    if (!streaming) {
        NSUInteger ch = [origContent hash];
        NSUInteger th = [dispThinking hash];
        cacheKey = [NSString stringWithFormat:@"%@_%.0f_%lu_%lu_%lu_%lu_%ld_S",
                    message.messageID ?: @"",
                    (double)width,
                    (unsigned long)origContent.length, (unsigned long)ch,
                    (unsigned long)dispThinking.length, (unsigned long)th,
                    (long)variantIndex];
        ChatDocument *cached = [gDocumentCache objectForKey:cacheKey];
        if (cached) return cached;
    }

    UIFont *baseFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    NSAttributedString *attr =
        [IncrementalRenderer renderedAttributedStringForContent:renderContent
                                                      messageID:renderID
                                                       baseFont:baseFont
                                                          width:width
                                                      streaming:streaming];
    if (!attr) {
        attr = [[[NSAttributedString alloc]
            initWithString:renderContent
                attributes:@{NSFontAttributeName: baseFont,
                             NSForegroundColorAttributeName: [iOS6Theme textColor]}]
            autorelease];
    }

    BOOL isUser = message.isUser;
    BOOL isError = (!isUser && [origContent hasPrefix:@"⚠️"]);
    NSArray *prevBlocks = nil;
    if (streaming) {
        @synchronized(self) {
            if (gLastStreamDoc && gLastStreamWidth == width &&
                gLastStreamVariant == variantIndex &&
                gLastStreamMessageID &&
                ((gLastStreamMessageID == message.messageID) ||
                 [gLastStreamMessageID isEqualToString:(message.messageID ?: @"")])) {
                prevBlocks = [gLastStreamDoc.blocks retain];
            }
        }
    }
    ChatDocument *doc = [ChatDocument documentWithRenderedAttr:attr
                                             displayedContent:origContent
                                            displayedThinking:dispThinking
                                                    messageID:message.messageID
                                                       isUser:isUser
                                                      isError:isError
                                               previousBlocks:prevBlocks];
    [prevBlocks release];

    if (!streaming && cacheKey && doc) {
        NSInteger cost = 1024 + (NSInteger)(origContent.length * 64 +
                                            dispThinking.length * 32);
        [gDocumentCache setObject:doc forKey:cacheKey cost:cost];
    } else if (streaming && doc) {
        @synchronized(self) {
            ChatClearLastStreamDoc();
            gLastStreamDoc = [doc retain];
            gLastStreamMessageID = [message.messageID copy];
            gLastStreamContent = [origContent retain];
            gLastStreamThinking = [dispThinking retain];
            gLastStreamWidth = width;
            gLastStreamVariant = variantIndex;
        }
    }
    return doc;
}

#pragma mark - Layout

+ (ChatLayout *)layoutForMessage:(Message *)message outerWidth:(CGFloat)outerWidth
{
    return [ChatLayoutEngine layoutForMessage:message outerWidth:outerWidth];
}

+ (void)flushLayoutCaches
{
    [ChatLayoutEngine flushLayoutCaches];
}

+ (void)flushCaches
{
    if (gDocumentCache) [gDocumentCache removeAllObjects];
    @synchronized(self) {
        ChatClearLastStreamDoc();
    }
    [IncrementalRenderer flushAllCaches];
    [ChatLayoutEngine flushLayoutCaches];
}

@end

#endif
