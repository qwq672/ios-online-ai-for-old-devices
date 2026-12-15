//
//  ChatRenderPipeline.m
//  iOS6AIChat
//
//  扁平重构测试版聊天系统新架构核心实现。见 .h 顶部说明。
//

#import "ChatRenderPipeline.h"
#import "Message.h"
#import "iOS6Theme.h"
#import "IncrementalRenderer.h"

#pragma mark - ChatRenderedContent

@interface ChatRenderedContent ()
@property (nonatomic, retain, readwrite) NSAttributedString *attr;
@property (nonatomic, assign, readwrite) CGFloat textHeight;
@property (nonatomic, assign, readwrite) BOOL streaming;
@end

@implementation ChatRenderedContent

- (id)initWithAttr:(NSAttributedString *)a
        textHeight:(CGFloat)h
         streaming:(BOOL)s
{
    self = [super init];
    if (self) {
        _attr = [a retain];
        _textHeight = h;
        _streaming = s;
    }
    return self;
}

- (void)dealloc
{
    [_attr release];
    [super dealloc];
}

@end

#pragma mark - ChatRenderPipeline

// 单一缓存：key = messageID|streaming|width|contentLen|contentHash|variant，
// value = ChatRenderedContent（attr + 同宽度实测 textHeight）。
static NSCache *gPipelineCache = nil;

@implementation ChatRenderPipeline

+ (void)_ensureCache
{
    if (gPipelineCache) return;
    @synchronized([ChatRenderPipeline class]) {
        if (!gPipelineCache) {
            NSCache *c = [[NSCache alloc] init];
            [c setCountLimit:320];
            // 单条约 content.length*96 字节成本；8MB 硬上限防 iPhone4s jetsam。
            [c setTotalCostLimit:8 * 1024 * 1024];
            gPipelineCache = c;
        }
    }
}

// 渲染用字符串与 ChatMessageCell 完全同源：占位「…」→「正在思考…」。
// 只改渲染用字符串，不动 message.content（流式前缀比对仍以原文为基准）。
+ (NSString *)_renderContentForMessage:(Message *)message
{
    NSString *content = message.content ?: @"";
    if (!message.isUser && [content isEqualToString:@"…"]) {
        content = @"正在思考…";
    }
    return content;
}

+ (ChatRenderedContent *)contentForMessage:(Message *)message
                                     width:(CGFloat)width
                                 streaming:(BOOL)streaming
{
    [self _ensureCache];
    if (!message) return nil;

    NSString *content = [self _renderContentForMessage:message];
    NSUInteger contentHash = [content hash];
    NSString *key = [NSString stringWithFormat:@"%@_%@_%.0f_%lu_%lu_%ld",
                     message.messageID ?: @"nil",
                     streaming ? @"F" : @"S",
                     (double)width,
                     (unsigned long)content.length,
                     (unsigned long)contentHash,
                     (long)message.currentVariantIndex];

    ChatRenderedContent *cached = [gPipelineCache objectForKey:key];
    if (cached) return cached;

    UIFont *base = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    NSAttributedString *attr =
        [IncrementalRenderer renderedAttributedStringForContent:content
                                                      messageID:message.messageID
                                                       baseFont:base
                                                          width:width
                                                      streaming:streaming];
    if (!attr) {
        // 兜底纯文本（与正式版完成态兜底一致），保证永不返回 nil 导致测高崩溃。
        attr = [[[NSAttributedString alloc]
            initWithString:content
                attributes:@{NSFontAttributeName: base,
                             NSForegroundColorAttributeName: [iOS6Theme textColor]}] autorelease];
    }

    // 唯一的测高点：与正式版 _heightForMessageInternal 完全相同的 options。
    // 这里测出的 textHeight 会被 heightForMessage 直接复用，杜绝二次解析/二次测量。
    CGRect textRect = [attr boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                         options:(NSStringDrawingUsesLineFragmentOrigin |
                                                  NSStringDrawingUsesFontLeading)
                                         context:nil];
    ChatRenderedContent *result =
        [[[ChatRenderedContent alloc] initWithAttr:attr
                                        textHeight:textRect.size.height
                                         streaming:streaming] autorelease];

    [gPipelineCache setObject:result forKey:key cost:(NSInteger)content.length * 96];

    // 完成态渲染完成，交还增量状态（与正式版 _renderedAttrUncached 一致）。
    if (!streaming && message.messageID) {
        [IncrementalRenderer markStreamingDoneForMessageID:message.messageID];
    }
    return result;
}

+ (NSAttributedString *)attributedStringForMessage:(Message *)message
                                             width:(CGFloat)width
                                         streaming:(BOOL)streaming
{
    return [[self contentForMessage:message width:width streaming:streaming] attr];
}

+ (void)flushCaches
{
    [self _ensureCache];
    [gPipelineCache removeAllObjects];
    [IncrementalRenderer flushAllCaches];
}

@end
