//
//  ChatMessageCell.m
//  iOS6AIChat
//
//  旧版 cell 实现：默认构建继续使用；定义 AICHAT_CHAT_V2 时由
//  ChatMessageCellV2.m 提供同名实现（本文件整体跳过）。
#ifndef AICHAT_CHAT_V2
//
//  Major rewrite for v261018:
//    1. Cached message heights (NSMutableDictionary keyed by messageID +
//       width) so we don't recompute Markdown on every height query —
//       this fixes the "messages 一多就卡死" issue.
//    2. Async image decoding using a global NSCache so images decoded
//       once stay decoded; the cell shows a placeholder until the
//       decode finishes, and never crashes on malformed base64.
//    3. Deep thinking UI: a collapsible block at the top of the bubble
//       showing the assistant's reasoning content (separate from the
//       answer). Tapping the header toggles collapse/expand.
//    4. Dark mode: textview + thinking block now use theme colors.
//

#import "ChatMessageCell.h"
#import "iOS6Theme.h"
#import <QuartzCore/QuartzCore.h>
#import "NSDataBase64.h"
#import "MarkdownParser.h"
#import "IconDrawing.h"
#import "IncrementalRenderer.h"
#import "Logger.h"          // v261213-DIAG: 分层耗时打点写入 App 内日志
#import "DiagConfig.h"      // v261213-DIAG: 诊断开关（默认全关）
#import "ChatImageSupport.h"
#ifdef AICHAT_FLAT_REFACTOR
#import "ChatRenderPipeline.h"  // 扁平重构测试版：渲染/测高/缓存单一产物入口
#endif

// ---- Global image cache (one per app, shared across cells) --------------
// NSCache auto-evicts under memory pressure so we don't blow up.
static NSCache *gImageCache = nil;
// v261208-b85: 缩略图"烘焙后"缓存（圆角+描边已合成进位图）。
// gImageCache 只存原始解码图，导致每个带图用户气泡每次滚入可视区都要在
// 主线程重跑 roundedImage（BeginImageContext + clip + drawInRect + stroke）。
// 这里缓存最终成图，命中后主线程直接赋值，零离屏绘制。key 用 messageID_i。
static NSCache *gThumbCache = nil;
static NSCache *gHeightCache = nil;   // messageID@width -> NSNumber height
static NSCache *gRenderedAttrCache = nil;  // messageID+contentLen -> NSAttributedString
                                          // shared between cell render + height calc
                                          // so we don't run MarkdownParser twice.
static NSMutableDictionary *gExpandedThinking = nil;  // messageID -> @"1"
// v261103-1: set of messageIDs currently being streamed. The render cache
// uses a FAST path (no emoji-font / color-remap / table / math passes) for
// streaming messages to keep streaming smooth on long content; the FULL
// path runs once on completion.
static NSMutableSet *gStreamingMessageIDs = nil;
// One-pass memo: a streaming refresh asks for the same render/height more
// than once (applyMessage → delegate height → table update). Reuse that
// result instead of rebuilding the whole attributed string each time.
static NSAttributedString *gLastRenderAttr = nil;
static NSString *gLastRenderMessageID = nil;
static NSString *gLastRenderContent = nil;
static CGFloat gLastRenderWidth = 0;
static BOOL gLastRenderStreaming = NO;
static Message *gLastHeightMessage = nil;
static NSString *gLastHeightContent = nil;
static NSString *gLastHeightThinking = nil;
static CGFloat gLastHeightWidth = 0;
static CGFloat gLastHeightValue = 0;
static CGFloat gLastHeightTextHeight = -1;
static BOOL gLastHeightTextReusable = NO;
static NSUInteger gLastHeightImages = 0;
static NSInteger gLastHeightVariant = 0;
static NSUInteger gLastHeightGenPathLen = 0;
static NSUInteger gLastHeightGenCount = 0;
static NSUInteger gLastHeightGenFirstHash = 0;

// v261204/261205: AI 面板顶部铭牌头像 header 高度（用户气泡/错误气泡为 0）。
// 必须在文件顶部定义 —— measurement(_heightForMessageInternal) 与
// 布局(_layoutInternal) 都引用它，且 layout 出现在旧定义位置之前。
static CGFloat const kAvatarHeaderH = 34.0f;
// v261205: 时间格式化器（单例，NSDateFormatter 创建昂贵）
static NSDateFormatter *gTimeFormatter = nil;

// v261208-UI: 横滑卡片 —— 与 MarkdownParser 里 kScrollCardAttribute 同名字符串。
// 属性值是 {type:"T"|"C", lines:NSArray} 的 NSDictionary。
static NSString * const kScrollCardAttr = @"ScrollCard";
static CGFloat const kScrollCardRowH = 18.0f;   // 每行高度（Courier 13pt + leading）
static CGFloat const kScrollCardPad = 8.0f;     // 卡片左右内边距

@interface ChatMessageCell () <UITextViewDelegate> {
    BOOL _thinkingCollapsed;
    NSMutableArray *_imageViews;
    NSString *_currentMessageKey;
    UIImageView *_generatedImageView;
    UIColor *_thinkingBorderUIColor;
    UIColor *_thinkingBgUIColor;
    UIColor *_thinkingSepUIColor;
    // v261202-4: 缩略图边框宿主 UIColor —— retain 住 CGColor，防止出池后
    // QuartzCore 对悬空 CGColorRef CFRelease 触发 teardown SIGSEGV。
    UIColor *_thumbHairlineUIColor;
    UIView *_accentLine;
    UIColor *_accentLineColor;
    // v261205: AI 面板顶部铭牌头像（用户消息不加）
    UIImageView *_avatarPlate;
    UILabel *_avatarNameLabel;
    UILabel *_timeLabel;  // v261205: 消息时间 meta（AI 放 header 右，用户放按钮行）
    // v261103-33: 穿插思考卡片 — 从 content 解析出的 section 数组
    // 每个 section = NSMutableDictionary: {type, title, content, toggle, label, sep, collapsed, height}
    // type: "thinking" / "text" / "tool"
    NSMutableArray *_inlineSections;
    // v261208-PERF: 时间 meta 的字符串缓存（messageID → "HH:mm"）。
    // _layoutInternal 每次布局都调 NSDateFormatter 重新格式化同一个日期，
    // 而 cell 复用后时间字符串绝大多数情况下不会变 —— 按 messageID 记忆即可。
    NSString *_timeTextCacheID;
    NSString *_timeTextCacheValue;
    // v261208-PERF: 上一次真正赋给 _textView 的 attributed string（身份比较用）。
    // 同一个 attr 再赋一次，iOS 5/6 的 WebKit UITextView 仍会整篇重新装载，
    // 而增量流式刷新 / 键盘弹出 / 主题切换都会用同一份 attr 重复 apply。
    NSAttributedString *_appliedAttrRef;
}
@property (nonatomic, retain) UIView *thinkingBlock;
@property (nonatomic, retain) UIButton *thinkingToggle;
@property (nonatomic, retain) UILabel *thinkingLabel;
@property (nonatomic, retain) UIView *thinkingSep;
@property (nonatomic, retain) NSMutableArray *thinkingSegments;
@property (nonatomic, retain) NSMutableArray *inlineSections;  // v261103-33
@property (nonatomic, retain) UIView *sectionsContainer;  // v261103-33: 容器 view
@property (nonatomic, retain) UIImageView *generatedImageView;
@end

@implementation ChatMessageCell

@synthesize textView=_textView, bubble=_bubble, message=_message, renderedAttr=_renderedAttr;
@synthesize thinkingBlock=_thinkingBlock, thinkingToggle=_thinkingToggle,
            thinkingLabel=_thinkingLabel, thinkingSep=_thinkingSep,
            thinkingSegments=_thinkingSegments,
            inlineSections=_inlineSections, sectionsContainer=_sectionsContainer,
            generatedImageView=_generatedImageView,
            delegate=_delegate,
            regenerateButton=_regenerateButton, clipboardButton=_clipboardButton,
            editButton=_editButton,
            variantPrevButton=_variantPrevButton,
            variantNextButton=_variantNextButton,
            variantIndexLabel=_variantIndexLabel;

#pragma mark - 时间 meta

+ (NSString *)_timeStringForMessage:(Message *)message
{
    NSDate *d = message ? message.createdAt : nil;
    if (!d) return @"";
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gTimeFormatter = [[NSDateFormatter alloc] init];
        [gTimeFormatter setDateFormat:@"HH:mm"];
    });
    return [gTimeFormatter stringFromDate:d] ?: @"";
}

#pragma mark - Cache management (class methods)

+ (void)_initializeCaches
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gImageCache = [[NSCache alloc] init];
        [gImageCache setCountLimit:64];           // up to 64 decoded images
        [gImageCache setTotalCostLimit:16 * 1024 * 1024];  // 16 MB cap for 256MB devices
        // v261208-b85: 烘焙后缩略图 90x90 RGBA≈32KB，128 张≈4MB，上限 8MB 足够。
        gThumbCache = [[NSCache alloc] init];
        [gThumbCache setCountLimit:128];
        [gThumbCache setTotalCostLimit:4 * 1024 * 1024];   // 4 MB cap
        gHeightCache = [[NSCache alloc] init];
        // v261208-PERF: 512 → 2048。高度缓存每条只有一个 float（key 字符串
        // 约 60 字节），2048 条也就几百 KB，对 4s 的 256MB 内存无压力。
        // 而 512 条对长对话是不够的：往上翻历史时旧行会被挤掉，每挤掉一条，
        // 该行再次进入屏幕时 heightForRow 就要重新测量——带 :::thinking 的
        // 回答更是要按段重跑 MarkdownParser，于是"划到某条消息就卡一下"。
        // 提高上限让历史行的高度长期命中，是本轮针对该现象的低风险改动。
        [gHeightCache setCountLimit:2048];
        gRenderedAttrCache = [[NSCache alloc] init];
        [gRenderedAttrCache setCountLimit:256];   // up to 256 rendered attrs
        // v261125-5 (bug1 fix): 给 attr 缓存加总内存上限。
        // 流式时每个 chunk 的 content.length 都不同 → 每个 token 生成一个
        // 新 key → markMessageDone 又不再全清（v261122-2）→ 长回答的缓存
        // 条目线性膨胀。countLimit=256 只限条数不限字节；一条 8000 字的
        // attr 可能几百 KB，256 条就是几十 MB，在 256MB 的 iPhone4s 上
        // 足以触发 jetsam（卡死/闪退）。设 6MB 硬上限，超出 NSCache 自动淘汰。
        [gRenderedAttrCache setTotalCostLimit:4 * 1024 * 1024];
        gExpandedThinking = [[NSMutableDictionary alloc] init];
        gStreamingMessageIDs = [[NSMutableSet alloc] init];
    });
}

// v261103-1: streaming-mode signaling. ChatViewController marks the
// assistant message as "streaming" when chunks start arriving, and
// "done" when didFinish fires. The render cache uses a FAST path
// during streaming to avoid the lag from full MarkdownParser +
// emoji-font + color-remap passes on every chunk.
+ (void)markMessageStreaming:(NSString *)messageID
{
    if (!messageID) return;
    [self _initializeCaches];
    @synchronized(gStreamingMessageIDs) {
        [gStreamingMessageIDs addObject:messageID];
    }
    // Invalidate any existing cached render for this message — the next
    // render will use the fast path and produce a new (lighter) attr.
    // (NSCache doesn't support prefix eviction, so we just bump the cost
    // limit; the entry will be evicted naturally. For correctness, the
    // cache key includes contentLength so a stale fast-path entry would
    // be overwritten anyway.)
}

+ (void)markMessageDone:(NSString *)messageID
{
    if (!messageID) return;
    [self _initializeCaches];
    @synchronized(gStreamingMessageIDs) {
        [gStreamingMessageIDs removeObject:messageID];
    }
    // v261122-2: 不再全清全局缓存 —— 这是"大量消息时卡死"的主因。
    // 每次一条消息完成就 removeAllObjects，会让所有历史消息的渲染/高度缓存
    // 同时失效，滚动时全部重跑 MarkdownParser + emoji + 高度计算。
    // 实际上缓存 key 已包含 contentLength 与 fast(F)/完成(S) 标志，流式条目
    // 与完成条目 key 天然不同，不会误命中，因此无需清空任何缓存。
}

+ (BOOL)isMessageStreaming:(NSString *)messageID
{
    if (!messageID) return NO;
    [self _initializeCaches];
    @synchronized(gStreamingMessageIDs) {
        return [gStreamingMessageIDs containsObject:messageID];
    }
}

// Flush ALL render caches. Call when theme (dark/light) or font size
// changes — cached attributed strings bake in colors from the theme
// that was active when they were rendered, so switching themes without
// flushing leaves stale-colored text (user-reported: toggle dark mode
// → text stays black).
+ (void)flushCaches
{
    [self _initializeCaches];
    [gRenderedAttrCache removeAllObjects];
    [gHeightCache removeAllObjects];
    @synchronized(self) {
        [gLastRenderAttr release]; gLastRenderAttr = nil;
        [gLastRenderMessageID release]; gLastRenderMessageID = nil;
        [gLastRenderContent release]; gLastRenderContent = nil;
        [gLastHeightMessage release]; gLastHeightMessage = nil;
        [gLastHeightContent release]; gLastHeightContent = nil;
        [gLastHeightThinking release]; gLastHeightThinking = nil;
        gLastHeightTextHeight = -1;
        gLastHeightTextReusable = NO;
    }
    // v261205: 增量渲染缓存里的 attr 也烘焙了主题色，主题/字号切换必须清。
    [IncrementalRenderer flushAllCaches];
#ifdef AICHAT_FLAT_REFACTOR
    // 扁平重构测试版：管线缓存同样烘焙了主题色，必须一并清空，
    // 否则切换深/浅色后仍显示旧颜色。
    [ChatRenderPipeline flushCaches];
#endif
    // Don't flush image cache — decoded images are theme-independent.
    @synchronized(gExpandedThinking) {
        // Keep expanded-state (user intent), it's theme-independent too.
    }
}

// v261025-8: drop only the height cache (see header). One-shot cost —
// the next heightForRow pass repopulates lazily.
+ (void)invalidateHeightCache
{
    [self _initializeCaches];
    [gHeightCache removeAllObjects];
}

// v261024-16 fix (text overflowing bubble bottom):
// The text-measurement width, the height-calc width and the ACTUAL
// UITextView layout width used to be THREE DIFFERENT numbers
// (boundsWidth-44 vs maxBubbleWidth-28 vs bubbleWidth-38), so the
// rendered attributed string wrapped at a wider width than the text
// container actually offers → real line count > computed line count →
// bottom lines drawn outside the bubble. This single helper is now the
// ONE source of truth used by applyMessage (render), layoutSubviews
// (bubble sizing) AND heightForMessage (row height), so all three wrap
// identically. It models the real iOS 6 text container: bubble inner
// frame inset 4pt per side, textContainerInset 10pt per side, plus
// lineFragmentPadding 5pt per side (NOT settable pre-iOS 7).
// v261129-UI: 屏宽自适应内容宽度上限。
//   iPhone：不额外限制（沿用原有窄气泡 / 通栏 AI 逻辑）
//   iPad：整块内容限制在 600pt 内居中，气泡不再被拉成超宽长条
+ (CGFloat)contentMaxWidthForOuterWidth:(CGFloat)outerWidth
{
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        return MIN(outerWidth, 600.0f);
    }
    return outerWidth;
}

// 用户气泡宽度上限：iPhone 280pt，iPad 放宽到 480pt（仍窄于 AI 通栏）
+ (CGFloat)userBubbleMaxWidthForOuterWidth:(CGFloat)outerWidth
{
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        return MIN(outerWidth - 16.0f, 480.0f);
    }
    return 280.0f;
}

+ (CGFloat)unifiedTextWidthForOuterWidth:(CGFloat)outerWidth
{
    // user messages keep bubble padding. iPad 放宽气泡上限。
    CGFloat pad = 8.0f;
    CGFloat maxBubbleWidth = outerWidth - 2 * pad;
    maxBubbleWidth = MIN(maxBubbleWidth, [self userBubbleMaxWidthForOuterWidth:outerWidth]);
    CGFloat w = maxBubbleWidth - 2 * 4 - 2 * 10 - 2 * 5;  // = maxBubbleWidth - 38
    if (w < 60) w = 60;
    return w;
}

// v261202-4: 生图结果的显示宽度 —— 测量端(_layoutInternal / heightForMessage)
// 与实际渲染(_generatedImageView.frame)必须同源。旧代码三处各算各的
// (472 / 592 / 272)，iPad 上图片框与行高严重错配、图片下方 300pt 空白。
// 统一：内容区内、上限 272pt（与既有渲染值一致），窄屏自适应。
// 缩略图条可用宽度：只依赖 outerWidth 与 useBubble（不依赖气泡收缩宽度），
// 保证 heightForMessage 与 _layoutInternal 算出的缩略图边长/条高/条宽完全一致。
+ (CGFloat)_stripAvailWidthForOuterWidth:(CGFloat)outerWidth useBubble:(BOOL)useBubble
{
    CGFloat w = 0;
    if (useBubble) {
        CGFloat maxBW = MIN(outerWidth - 16.0f, [self userBubbleMaxWidthForOuterWidth:outerWidth]);
        w = maxBW - 16.0f;
    } else {
        w = [self contentMaxWidthForOuterWidth:outerWidth] - 16.0f;
    }
    if (w < 120.0f) w = 120.0f;
    return w;
}

+ (CGFloat)genImageDisplayWidthForOuterWidth:(CGFloat)outerWidth
{
    CGFloat contentW = [self contentMaxWidthForOuterWidth:outerWidth];
    CGFloat w = MIN(contentW - 12.0f, 272.0f);
    if (w < 120) w = MAX(120, outerWidth - 40);
    return w;
}

// AI 文字宽度 —— iPad 上限 600 居中，iPhone 通栏
+ (CGFloat)aiTextWidthForOuterWidth:(CGFloat)outerWidth
{
    CGFloat contentW = [self contentMaxWidthForOuterWidth:outerWidth];
    // v261203-4: 旧公式 contentW-30 比 UITextView 真实可用宽度宽 12pt。
    // 真实链路：bubbleWidth=contentMaxWidth → contentW_框=bubbleWidth-12；
    // 框内文字可用 = 框宽 - textContainerInset左右(10+10) - lineFragmentPadding(5+5)
    //             = contentMaxWidth - 12 - 20 - 10 = contentMaxWidth - 42。
    // 测量按 -30 换行（行数偏少），渲染按 -42（行数偏多）→ 多出的行画出框外
    // 压到下方按钮/下一条。改为 -42 与渲染严格同源。
    CGFloat w = contentW - 12.0f - 20.0f - 10.0f;  // = contentW - 42
    if (w < 60) w = 60;
    return w;
}

// Look up or compute the rendered attributed string for a message.
// Shared by both the cell render and the height calc — saves one
// MarkdownParser run per streaming chunk (which was the perf killer
// for long AI replies).
// v261103-1: FAST vs FULL render path. When the message is currently
// streaming (gStreamingMessageIDs contains its ID), use the FAST path:
//   - MarkdownParser with fast=YES (skips table, math, emoji-font pass)
//   - Skip the user-message color remap (enumerateAttribute)
// This cuts the per-chunk render cost from ~200ms to ~50ms on a 5K-char
// message, eliminating the lag/crash on long streaming replies.
+ (NSAttributedString *)_renderedAttrForMessage:(Message *)message
                                        width:(CGFloat)width
{
    [self _initializeCaches];
    if (!message) return nil;
#ifdef AICHAT_FLAT_REFACTOR
    // 扁平重构测试版：渲染唯一入口。渲染、测高、缓存全部走 ChatRenderPipeline
    // 的同一份 ChatRenderedContent（attr + 同宽度实测 textHeight），
    // 消除历史上 gRenderedAttrCache / gHeightCache / gLastRender* 三处状态漂移。
    BOOL crpStreaming = [ChatMessageCell isMessageStreaming:message.messageID];
    return [ChatRenderPipeline attributedStringForMessage:message
                                                    width:width
                                                streaming:crpStreaming];
#else
    NSString *content = message.content ?: @"";
    if (!message.isUser && [content isEqualToString:@"…"]) content = @"正在思考…";
    BOOL streaming = [ChatMessageCell isMessageStreaming:message.messageID];
    @synchronized(self) {
        if (gLastRenderAttr && streaming == gLastRenderStreaming &&
            width == gLastRenderWidth && content == gLastRenderContent &&
            ((message.messageID && [message.messageID isEqualToString:gLastRenderMessageID]) ||
             (!message.messageID && !gLastRenderMessageID))) {
            return gLastRenderAttr;
        }
    }
    NSAttributedString *attr = [self _renderedAttrUncachedForMessage:message width:width];
    if (attr) {
        @synchronized(self) {
            [gLastRenderAttr release];
            [gLastRenderMessageID release];
            [gLastRenderContent release];
            gLastRenderAttr = [attr retain];
            gLastRenderMessageID = [message.messageID copy];
            gLastRenderContent = [content retain];
            gLastRenderWidth = width;
            gLastRenderStreaming = streaming;
        }
    }
    return attr;
#endif
}

+ (NSAttributedString *)_renderedAttrUncachedForMessage:(Message *)message
                                                 width:(CGFloat)width
{
    [self _initializeCaches];
    if (!message) return nil;
    NSString *content = message.content ?: @"";
    // v261204-2-FIX3: 流式占位消息内容是「…」，渲染成近乎不可见的字形 →
    // 屏幕上只剩一个空灰大面板（用户截图 IMG_0846 实锤）。在唯一的渲染 choke
    // point 把它换成可见的「正在思考…」提示；cell 与 height 都走这里，天然同源。
    // 只改渲染用字符串，不动 message.content（流式前缀比对仍以「…」为基准）。
    BOOL placeholderHint = (!message.isUser && [content isEqualToString:@"…"]);
    if (placeholderHint) {
        content = @"正在思考…";
    }
    BOOL streaming = [ChatMessageCell isMessageStreaming:message.messageID];

    // v261205 性能重构：流式内容走增量渲染器 —— 只对新增的稳定行做解析，
    // 不再每个 chunk 对全文跑 MarkdownParser + 全文 hash。这是根治长回答
    // 卡死的关键（旧节流只是抬高间隔，换汤不换药）。
    // 完成态仍走原有 gRenderedAttrCache（全文解析一次后长期命中，零成本）。
    if (streaming) {
        UIFont *base = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
        return [IncrementalRenderer renderedAttributedStringForContent:content
                                                             messageID:message.messageID
                                                              baseFont:base
                                                                 width:width
                                                            streaming:YES];
    }

    // ---- 完成态：全文精确解析 + gRenderedAttrCache 长期缓存 ----
    // v261207-FIX (P1)：key 原只含 length，编辑/等长改文会命中旧渲染。
    // 加 content hash 与高度缓存同源（完成态只算一次，命中后零成本）。
    NSUInteger contentHash = [content hash];
    NSString *cacheKey = [NSString stringWithFormat:@"%@_%.0f_%lu_%lu_%@",
                          message.messageID, (double)width,
                          (unsigned long)content.length,
                          (unsigned long)contentHash, @"S"];
    NSAttributedString *cached = [gRenderedAttrCache objectForKey:cacheKey];
    if (cached) return cached;
    UIFont *base = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    NSAttributedString *attr = nil;
    // v261210: 去掉 12000 字纯文本兜底 —— 超长回复里的表格/代码块整段降级是
    // "完成态表格/代码块不渲染"主因。改走 IncrementalRenderer 的分段渲染，
    // 长文本按行边界切段各自跑 MarkdownParser，保留渲染且单次负载有上界。
    attr = [IncrementalRenderer renderedAttributedStringForContent:content
                                                         messageID:message.messageID
                                                          baseFont:base
                                                             width:width
                                                         streaming:NO];
    if (!attr) {
        attr = [[[NSAttributedString alloc] initWithString:content
                                                attributes:@{NSFontAttributeName: base,
                                                              NSForegroundColorAttributeName: [iOS6Theme textColor]}] autorelease];
    }
    if (attr) {
        [gRenderedAttrCache setObject:attr forKey:cacheKey
                              cost:(NSInteger)content.length * 96];
        // 流式增量状态作废，交还全文缓存。
        [IncrementalRenderer markStreamingDoneForMessageID:message.messageID];
    }
    return attr;
}

+ (void)_markThinkingExpanded:(NSString *)mid expanded:(BOOL)e
{
    // v261103-42: nil key 防御 — removeObjectForKey:nil / setObject:forKey:nil
    // 会 NSInvalidArgumentException 闪退（日志定位）
    if (!mid) return;
    [self _initializeCaches];
    @synchronized(gExpandedThinking) {
        if (e) [gExpandedThinking setObject:@"1" forKey:mid];
        else [gExpandedThinking removeObjectForKey:mid];
        [gHeightCache removeAllObjects];
    }
}

+ (BOOL)_isThinkingExpanded:(NSString *)mid
{
    [self _initializeCaches];
    @synchronized(gExpandedThinking) {
        return [gExpandedThinking objectForKey:mid] != nil;
    }
}

// "Thinking live" — the AI is STILL reasoning: reasoning_content is
// streaming in but the final answer hasn't started yet (content is empty
// or still the "…" placeholder). While live, the thinking block
// auto-expands so the user can watch the reasoning stream in (user-
// reported: bubble stayed "three dots" tall and hid the thinking).
// Once real content arrives the block auto-collapses back to the header,
// unless the user manually expanded it for this message.
+ (BOOL)_isThinkingLive:(Message *)message
{
    if (!message || message.isUser) return NO;
    if (message.thinking.length == 0) return NO;
    NSString *c = message.content;
    if (c.length == 0 || [c isEqualToString:@"…"]) return YES;
    return NO;
}

// Run base64 decode + UIImage creation on a background queue, then call
// back on main. Uses messageID+imageIndex as cache key.
// v261208-b85: 缩略图已改走 bakedThumbnailForDataURL:key:borderColor:callback:
// （后台烘焙圆角并缓存成图）。本方法保留仅供 decodeImageWithFile: 注释参照，
// 缩略图路径不要再调用它 —— 它只缓存原图，会让主线程重做圆角烘焙。
+ (void)decodeImageWithDataURL:(NSString *)dataURL
                          key:(NSString *)key
                       callback:(void (^)(UIImage *))callback
{
    [self _initializeCaches];
    // Cache hit — synchronous, no decode needed.
    UIImage *cached = [gImageCache objectForKey:key];
    if (cached) {
        dispatch_async(dispatch_get_main_queue(), ^{ callback(cached); });
        return;
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // v261025-1: @autoreleasepool — GCD worker threads have NO pool;
        // the autoreleased NSData/UIImage below leaked per decode.
        @autoreleasepool {
            // Strip the data: URL prefix safely. Support multiple formats:
            //   data:image/jpeg;base64,XXXX
            //   data:image/png;base64,XXXX
            //   data:image/webp;base64,XXXX
            NSString *base64 = dataURL;
            NSRange comma = [dataURL rangeOfString:@","];
            if (comma.location != NSNotFound) {
                base64 = [dataURL substringFromIndex:comma.location + comma.length];
            }
            NSData *imgData = [NSData dataFromBase64String:base64];
            if (!imgData || [imgData length] == 0) {
                dispatch_async(dispatch_get_main_queue(), ^{ callback(nil); });
                return;
            }
            UIImage *img = [UIImage imageWithData:imgData];
            if (img) {
                NSUInteger cost = [imgData length];
                [gImageCache setObject:img forKey:key cost:cost];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                callback(img);
            });
        }
    });
}

// v261208-b85: 缩略图专用 —— 后台解码 + 圆角/描边烘焙一步到位，成图缓存进
// gThumbCache；主线程拿到的是现成 UIImage，直接赋值，零离屏绘制。
// 这是"每个用户气泡滚到都卡一下"的根治：旧代码在 main_queue 回调里跑
// roundedImage（BeginImageContext + clip + drawInRect + stroke），且
// gImageCache 只存原图 → 每滚到一次重烘焙一次。命中缓存时同步回调
// （applyMessage 调用方本就在主线程，无需再 dispatch）。
+ (void)bakedThumbnailForDataURL:(NSString *)dataURL
                             key:(NSString *)key
                      borderColor:(UIColor *)borderColor
                        callback:(void (^)(UIImage *))callback
{
    [self _initializeCaches];
    UIImage *baked = [gThumbCache objectForKey:key];
    if (baked) {
        if (callback) callback(baked);
        return;
    }
    // MRC: block 捕获对象不自动 retain，手动 retain/copy 并在末尾配平。
    UIColor *border = [borderColor retain];
    NSString *urlCopy = [dataURL copy];
    NSString *keyCopy = [key copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            NSString *base64 = urlCopy;
            NSRange comma = [urlCopy rangeOfString:@","];
            if (comma.location != NSNotFound) {
                base64 = [urlCopy substringFromIndex:comma.location + comma.length];
            }
            NSData *imgData = [NSData dataFromBase64String:base64];
            UIImage *out = nil;
            if (imgData && [imgData length] > 0) {
                UIImage *img = [UIImage imageWithData:imgData];
                if (img) {
                    out = [IconDrawing roundedImage:img
                                         targetSize:CGSizeMake(90, 90)
                                             radius:10.0f
                                        borderColor:border
                                        borderWidth:1.0f];
                    if (!out) out = img;
                    // 存入 NSCache = retain，保证主线程 callback 时 out 仍有效。
                    [gThumbCache setObject:out forKey:keyCopy cost:90 * 90 * 4];
                }
            }
            // out 非 nil 时已被 cache 持有；nil 时回调 nil 无生命周期问题。
            UIImage *result = out;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (callback) callback(result);
            });
            [border release];
            [urlCopy release];
            [keyCopy release];
        }
    });
}

// v261025-8: decode a generated-image FILE (Documents/genimg/<uuid>.png)
// off the main thread, caching by messageID. Mirrors
// decodeImageWithDataURL:key:callback: but reads from disk.
+ (void)decodeImageWithFile:(NSString *)path
                        key:(NSString *)key
                   callback:(void (^)(UIImage *))callback
{
    [self _initializeCaches];
    if (!path || path.length == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ callback(nil); });
        return;
    }
    UIImage *cached = [gImageCache objectForKey:key];
    if (cached) {
        dispatch_async(dispatch_get_main_queue(), ^{ callback(cached); });
        return;
    }
    NSString *pathCopy = [path copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            UIImage *img = [UIImage imageWithContentsOfFile:pathCopy];
            if (img) {
                // cost ~ file size; estimate from pixel dims (4 bytes/px).
                NSUInteger cost = (NSUInteger)(img.size.width * img.size.height * 4);
                if (cost > 0) {
                    [gImageCache setObject:img forKey:key cost:cost];
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                callback(img);
            });
        }
        [pathCopy release];
    });
}

#pragma mark - Init / lifecycle

- (id)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    if (self = [super initWithStyle:style reuseIdentifier:reuseIdentifier]) {
        [self.class _initializeCaches];
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.contentView.backgroundColor = [UIColor clearColor];
        // v261129-9: iOS7 深色模式下消息气泡/面板背后出现白色块。
        // 根因：只设了 contentView 透明，cell 自身（plain tableView 默认白色
        // backgroundView）和 cell.backgroundView 仍是白色，透过 contentView
        // 显示在气泡后面。把 cell 本身与 backgroundView 一并设为透明/清空。
        self.backgroundColor = [UIColor clearColor];
        self.backgroundView = nil;

        _bubble = [[ChatBubbleView alloc] initWithFrame:CGRectZero];
        [self.contentView addSubview:_bubble];

        // v261025-32: accent line for AI messages (left edge, 2pt wide).
        _accentLine = [[UIView alloc] initWithFrame:CGRectZero];
        _accentLine.backgroundColor = [UIColor clearColor];
        _accentLine.hidden = YES;
        [self.contentView addSubview:_accentLine];

        // v261205: AI 面板铭牌头像（青瓷绿矢量底 + 角色名）。用户消息不用。
        // 加在 _bubble 内，位于文字上方 header 区。
        _avatarPlate = [[UIImageView alloc] initWithFrame:CGRectZero];
        _avatarPlate.contentMode = UIViewContentModeScaleAspectFit;
        _avatarPlate.hidden = YES;
        [_bubble addSubview:_avatarPlate];
        _avatarNameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _avatarNameLabel.backgroundColor = [UIColor clearColor];
        _avatarNameLabel.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
        _avatarNameLabel.textColor = [iOS6Theme secondaryTextColor];
        _avatarNameLabel.text = @"AI";
        _avatarNameLabel.hidden = YES;
        [_bubble addSubview:_avatarNameLabel];

        // v261205: 消息时间 meta（弱显示，AI header 右侧 / 用户气泡按钮行）
        _timeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _timeLabel.backgroundColor = [UIColor clearColor];
        _timeLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:10]];
        _timeLabel.textColor = [iOS6Theme secondaryTextColor];
        _timeLabel.textAlignment = NSTextAlignmentRight;
        _timeLabel.hidden = YES;
        [_bubble addSubview:_timeLabel];

        _textView = [[UITextView alloc] initWithFrame:CGRectZero];
        _textView.backgroundColor = [UIColor clearColor];
        _textView.editable = NO;
        _textView.scrollEnabled = NO;
        if ([_textView respondsToSelector:@selector(setTextContainerInset:)]) {
            [iOS6Theme applyTextContainerInset:UIEdgeInsetsMake(7, 10, 7, 10)
                                   toTextView:_textView];
        }
        _textView.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
        _textView.textColor = [iOS6Theme textColor];
        _textView.dataDetectorTypes = UIDataDetectorTypeLink;
        _textView.userInteractionEnabled = YES;
        _textView.delegate = self;
        [_bubble addSubview:_textView];

        // v261103-33: sectionsContainer — 穿插思考卡片的容器
        _sectionsContainer = [[UIView alloc] initWithFrame:CGRectZero];
        _sectionsContainer.backgroundColor = [UIColor clearColor];
        _sectionsContainer.hidden = YES;  // 默认隐藏，有思考块时显示
        [_bubble addSubview:_sectionsContainer];

        // Thinking block — collapsible reasoning display.
        _thinkingBlock = [[UIView alloc] initWithFrame:CGRectZero];
        // v261025-5: retain the theme colors in ivars so the layer's
        // borderColor / the view's backgroundColor hold a strong reference
        // to a UIColor that lives for the lifetime of the cell. The
        // previous pattern (`layer.borderColor = [autoreleased CGColor]`)
        // left a dangling CGColorRef once the pool popped — the user's
        // v261025-4 SIGSEGV crash family was this exact bug.
        _thinkingBgUIColor = [[iOS6Theme thinkingBackgroundColor] retain];
        _thinkingBlock.backgroundColor = _thinkingBgUIColor;
        _thinkingBlock.layer.cornerRadius = 10.0f;   // v261025-11: 6->10, harmonized with outer bubble R14
        _thinkingBlock.layer.borderWidth = 1.0f;
        _thinkingBorderUIColor = [[iOS6Theme thinkingBorderColor] retain];
        _thinkingBlock.layer.borderColor = [_thinkingBorderUIColor CGColor];
        _thinkingBlock.clipsToBounds = YES;
        _thinkingBlock.hidden = YES;
        [_bubble addSubview:_thinkingBlock];

        _thinkingToggle = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        // v261025-7 CRITICAL: +[UIButton buttonWithType:] returns an
        // AUTORELEASED (+0) object. The OLD code assigned it directly to
        // the ivar — bypassing the synthesized (retain) setter — so NO
        // retain happened, yet dealloc released it → over-release by 1.
        // The button then dealloc'd WHILE STILL A SUBVIEW, and the later
        // view-hierarchy teardown released the freed object again →
        // use-after-free SIGSEGV. THIS is the root cause of the
        // "两轮对话必闪退" crash family (v261025-4 logs: ChatMessageCell
        // dealloc / ChatBubbleView dealloc / _CFAutoreleasePoolPop).
        // Every buttonWithType: assignment in this file now retains.
        _thinkingToggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        _thinkingToggle.contentEdgeInsets = UIEdgeInsetsMake(0, 6, 0, 6);
        _thinkingToggle.titleLabel.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
        // v261202: 概念稿思考标题用强调色（.think-head / .tool-name 同族）
        [_thinkingToggle setTitleColor:[iOS6Theme accentDeepColor] forState:UIControlStateNormal];
        [_thinkingToggle addTarget:self action:@selector(_toggleThinking)
                  forControlEvents:UIControlEventTouchUpInside];
        [_thinkingBlock addSubview:_thinkingToggle];

        _thinkingLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _thinkingLabel.numberOfLines = 0;
        _thinkingLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
        _thinkingLabel.textColor = [iOS6Theme secondaryTextColor];
        _thinkingLabel.backgroundColor = [UIColor clearColor];
        _thinkingLabel.hidden = YES;  // hidden by default (collapsed)
        [_thinkingBlock addSubview:_thinkingLabel];
        _thinkingSep = [[UIView alloc] initWithFrame:CGRectZero];
        // v261202: 概念稿思考卡 rail 色（强调色淡化）
        _thinkingSepUIColor = [[[iOS6Theme quoteBarColor] colorWithAlphaComponent:0.5f] retain];
        _thinkingSep.backgroundColor = _thinkingSepUIColor;
        _thinkingSep.hidden = YES;
        [_thinkingBlock addSubview:_thinkingSep];

        _imageViews = [[NSMutableArray alloc] init];

        // v261025-8: 生图 result view — big rounded image in the bubble.
        // Retained via the synthesized (retain) property setter below.
        _generatedImageView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _generatedImageView.contentMode = UIViewContentModeScaleAspectFit;
        _generatedImageView.clipsToBounds = YES;
        // v261103-53: 圆角统一 — 生图 8→10（和缩略图一致）
        _generatedImageView.layer.cornerRadius = 10.0f;
        _generatedImageView.backgroundColor = [iOS6Theme codeBackgroundColor];
        _generatedImageView.hidden = YES;
        // v261025-8: tap → full-screen viewer (delegate hook).
        _generatedImageView.userInteractionEnabled = YES;
        UITapGestureRecognizer *genTap = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(_genImageTapped)];
        genTap.numberOfTapsRequired = 1;
        [_generatedImageView addGestureRecognizer:genTap];
        [genTap release];
        [_bubble addSubview:_generatedImageView];

        // Regenerate + Copy buttons (only shown for AI assistant messages).
        _regenerateButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _regenerateButton.frame = CGRectMake(0, 0, 36, 24);
        [_regenerateButton setImage:[IconDrawing imageForType:IconTypeRefresh
                                                           size:CGSizeMake(16, 16)
                                                          color:[iOS6Theme secondaryTextColor]]
                          forState:UIControlStateNormal];
        [_regenerateButton addTarget:self action:@selector(_regenerateTapped)
                     forControlEvents:UIControlEventTouchUpInside];
        _regenerateButton.hidden = YES;
        [self.contentView addSubview:_regenerateButton];

        _clipboardButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _clipboardButton.frame = CGRectMake(0, 0, 36, 24);
        [_clipboardButton setImage:[IconDrawing imageForType:IconTypeCopy
                                                    size:CGSizeMake(16, 16)
                                                   color:[iOS6Theme secondaryTextColor]]
                   forState:UIControlStateNormal];
        [_clipboardButton addTarget:self action:@selector(_copyTapped)
                      forControlEvents:UIControlEventTouchUpInside];
        _clipboardButton.hidden = YES;
        [self.contentView addSubview:_clipboardButton];

        // v261025-6: user-message edit button — pencil icon, only shown on
        // user cells. Tap fires didTapEditUserMessage: on the delegate,
        // which pops an alert pre-filled with the user's original text.
        _editButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _editButton.frame = CGRectMake(0, 0, 36, 24);
        [_editButton setImage:[IconDrawing imageForType:IconTypeRefresh
                                                    size:CGSizeMake(16, 16)
                                                   color:[iOS6Theme secondaryTextColor]]
                  forState:UIControlStateNormal];
        // Pencil icon isn't in IconDrawing — reuse the copy icon shape
        // but tint it differently so it reads as "edit" not "copy".
        // TODO: add a proper pencil icon type if needed.
        [_editButton setImage:[IconDrawing imageForType:IconTypeCopy
                                                    size:CGSizeMake(16, 16)
                                                   color:[iOS6Theme tintColor]]
                  forState:UIControlStateNormal];
        [_editButton addTarget:self action:@selector(_editTapped)
                  forControlEvents:UIControlEventTouchUpInside];
        _editButton.hidden = YES;
        [self.contentView addSubview:_editButton];

        // v261025-6: variant pager — "‹ 1/N ›" UI + prev/next arrows.
        // Hidden by default; only shown on AI cells where variants.count
        // >= 1 (i.e. the user has regenerated at least once).
        _variantPrevButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _variantPrevButton.frame = CGRectMake(0, 0, 28, 24);
        _variantPrevButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        // v261025-7: plain ASCII "<" — U+2039 ‹ may lack a glyph in iOS 6
        // Helvetica (never gamble on exotic codepoints there).
        [_variantPrevButton setTitle:@"<" forState:UIControlStateNormal];
        [_variantPrevButton setTitleColor:[iOS6Theme tintColor]
                               forState:UIControlStateNormal];
        [_variantPrevButton addTarget:self action:@selector(_variantPrevTapped)
                       forControlEvents:UIControlEventTouchUpInside];
        _variantPrevButton.hidden = YES;
        [self.contentView addSubview:_variantPrevButton];

        _variantNextButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _variantNextButton.frame = CGRectMake(0, 0, 28, 24);
        _variantNextButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        // v261025-7: plain ASCII ">" (same glyph-safety reason).
        [_variantNextButton setTitle:@">" forState:UIControlStateNormal];
        [_variantNextButton setTitleColor:[iOS6Theme tintColor]
                               forState:UIControlStateNormal];
        [_variantNextButton addTarget:self action:@selector(_variantNextTapped)
                       forControlEvents:UIControlEventTouchUpInside];
        _variantNextButton.hidden = YES;
        [self.contentView addSubview:_variantNextButton];

        _variantIndexLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 50, 24)];
        _variantIndexLabel.font = [UIFont systemFontOfSize:12];
        _variantIndexLabel.textColor = [iOS6Theme secondaryTextColor];
        _variantIndexLabel.backgroundColor = [UIColor clearColor];
        _variantIndexLabel.textAlignment = NSTextAlignmentCenter;
        _variantIndexLabel.text = @"";
        _variantIndexLabel.hidden = YES;
        [self.contentView addSubview:_variantIndexLabel];

        // Listen for theme changes.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_themeChanged)
                                                     name:@"iOS6ThemeDidChangeNotification"
                                                   object:nil];

        _thinkingCollapsed = YES;
    }
    return self;
}

- (void)_themeChanged
{
    // Flush caches — the cached attributed strings have the OLD theme's
    // colors baked in.
    [ChatMessageCell flushCaches];
    _textView.textColor = [iOS6Theme textColor];
    _textView.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    // v261025-5: refresh the retained UIColor ivars too so the layer
    // borderColor keeps pointing at a live UIColor (and a live CGColor)
    // after the theme flip.
    [_thinkingBgUIColor release];
    _thinkingBgUIColor = [[iOS6Theme thinkingBackgroundColor] retain];
    _thinkingBlock.backgroundColor = _thinkingBgUIColor;
    [_thinkingBorderUIColor release];
    _thinkingBorderUIColor = [[iOS6Theme thinkingBorderColor] retain];
    _thinkingBlock.layer.borderColor = [_thinkingBorderUIColor CGColor];
    [_thinkingSepUIColor release];
    // v261202: 概念稿思考卡 rail 色
    _thinkingSepUIColor = [[[iOS6Theme quoteBarColor] colorWithAlphaComponent:0.5f] retain];
    _thinkingSep.backgroundColor = _thinkingSepUIColor;
    _thinkingLabel.textColor = [iOS6Theme secondaryTextColor];
    _thinkingLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
    _thinkingToggle.titleLabel.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
    // v261202: 概念稿思考标题强调色
    [_thinkingToggle setTitleColor:[iOS6Theme accentDeepColor] forState:UIControlStateNormal];
    if (_message) [self applyMessage:_message];
}

- (void)prepareForReuse
{
    [super prepareForReuse];
    // Cancel any pending image loads for the previous message — the async
    // callback checks _currentMessageKey and ignores stale callbacks.
    [_currentMessageKey release];
    _currentMessageKey = nil;
    for (UIView *v in _imageViews) {
        [v removeFromSuperview];
    }
    [_imageViews removeAllObjects];
    _thinkingBlock.hidden = YES;
    _thinkingLabel.text = @"";
    _thinkingLabel.hidden = YES;
    _thinkingSep.hidden = YES;
    _thinkingCollapsed = YES;
    self.renderedAttr = nil;
    // v261208-PERF: 复用后必须清掉"已赋给文本视图的 attr"记录，
    // 否则下一条消息若恰好复用到同一份 attr 对象会被误判为"已装载"。
    [_appliedAttrRef release];
    _appliedAttrRef = nil;
    // v261208-PERF（笔记 13.30/13.40）：删掉 `_textView.attributedText = nil`。
    // cell 被复用后必然在 cellForRow 里走 applyMessage 重设 attributedText，
    // 这次多余的 nil 赋值在 iOS 5/6 的 WebKit 版 UITextView 上等于【多做一次
    // 整篇文档装载】（生成 HTML + WebKit 重排），是"每划到一条消息卡一下"里
    // 单笔最贵的重复开销之一，等于每条消息都要装载两次文本。
    // 复用中的 cell 不在屏幕上，不清空不会露出上一条消息的文字。
    _regenerateButton.hidden = YES;
    _clipboardButton.hidden = YES;
    // v261025-6: hide the new edit + pager buttons on reuse.
    _editButton.hidden = YES;
    _variantPrevButton.hidden = YES;
    _variantNextButton.hidden = YES;
    _variantIndexLabel.hidden = YES;
    // v261025-8: reset the 生图 result view.
    _generatedImageView.hidden = YES;
    _generatedImageView.image = nil;
    // v261116-3: 重置 _message 和 _bubble.role/documentPanel
    // 旧实现 prepareForReuse 没清这两个，快速滚动 + cellForRow 应用 nil 消息时
    // 旧 role/panel 残留导致浅色文字画在深色气泡上（或反之）
    self.message = nil;
    _bubble.role = BubbleRoleAssistant;
    _bubble.documentPanel = NO;
}

- (void)_setCurrentMessageKey:(NSString *)key
{
    if (_currentMessageKey != key) {
        [_currentMessageKey release];
        _currentMessageKey = [key copy];
    }
}

- (void)_regenerateTapped
{
    if ([self.delegate respondsToSelector:@selector(chatCell:didTapRegenerate:)]) {
        [self.delegate chatCell:self didTapRegenerate:_message];
    }
}

- (void)_copyTapped
{
    if ([self.delegate respondsToSelector:@selector(chatCell:didTapCopy:)]) {
        [self.delegate chatCell:self didTapCopy:_message];
    }
}

// v261025-6: user-message edit — fires the edit delegate, which shows an
// alert pre-filled with the user's text and on save truncates from this
// message onward and re-sends (possibly edited).
- (void)_editTapped
{
    if ([self.delegate respondsToSelector:@selector(chatCell:didTapEditUserMessage:)]) {
        [self.delegate chatCell:self didTapEditUserMessage:_message];
    }
}

// v261025-6: variant pager — prev / next arrows.
- (void)_variantPrevTapped
{
    if ([self.delegate respondsToSelector:@selector(chatCell:didTapVariantArrow:direction:)]) {
        [self.delegate chatCell:self didTapVariantArrow:_message direction:-1];
    }
}

- (void)_variantNextTapped
{
    if ([self.delegate respondsToSelector:@selector(chatCell:didTapVariantArrow:direction:)]) {
        [self.delegate chatCell:self didTapVariantArrow:_message direction:+1];
    }
}

- (void)_toggleThinking
{
    _thinkingCollapsed = !_thinkingCollapsed;
    _thinkingLabel.hidden = _thinkingCollapsed;
    _thinkingSep.hidden = _thinkingCollapsed;
    [self.class _markThinkingExpanded:_currentMessageKey expanded:!_thinkingCollapsed];
    [self setNeedsLayout];
    // Tell the table view to re-query row heights — the expanded state
    // changes the cell's required height. Walk up the view tree to find
    // the parent UITableView.
    UIView *v = self.superview;
    while (v && ![v isKindOfClass:[UITableView class]]) v = v.superview;
    if ([v isKindOfClass:[UITableView class]]) {
        UITableView *tv = (UITableView *)v;
        [tv beginUpdates];
        [tv endUpdates];
    }
}

// v261208-UI: 横滑卡片 —— 遍历渲染串的 ScrollCard 属性，把带属性的区间
// 建成独立可横滑 UIScrollView（内容不折行、横向滑动看全），其余区间做文字段。
// 与 THINK 路径互斥：只在"含 ScrollCard 属性且不含 THINK 标记"时调用。
// 高度同源：卡片高度存入 sec[@"height"]，布局端与 heightForMessage 都用同一算法。
// v261210: 从 ScrollCard 属性字典构建一个横滑 section 并加入 _inlineSections。
// 抽成独立方法，供纯 ScrollCard 路径与 THINK+ScrollCard 混合路径共用，
// 消除"两者互斥时表格/代码块内容消失"的根因。
- (void)_addScrollSectionForCard:(NSDictionary *)card
                        monoFont:(UIFont *)mono
                      availWidth:(CGFloat)availTextWidth
{
    if (!card) return;
    NSString *type = [card objectForKey:@"type"];
    NSArray *lines = [card objectForKey:@"lines"];
    NSArray *safeLines = [lines isKindOfClass:[NSArray class]] ? lines : [NSArray array];

    // v261211: 卡片内容不再当纯文本塞进深色 UILabel（表格丢表头/斑马纹且带
    // "|"，代码块丢高亮/行号 —— 用户："表格像借了隔壁代码块的渲染，代码块
    // 本身又不渲染了"）。改由 MarkdownParser 按类型生成带样式的 attributed
    // 内容；显示行数与高度都取自同一个 scrollCardDisplayLinesForType:，
    // 与行高测量严格同源。
    NSArray *displayLines = [MarkdownParser scrollCardDisplayLinesForType:type rows:safeLines];
    if ([displayLines count] == 0) return;

    if (!mono) mono = [UIFont fontWithName:@"Courier"
                                     size:[iOS6Theme fontPointSizeForBase:12]];
    if (!mono) mono = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];

    // 先生成实际渲染用的 attributed string —— 宽度必须从它量，才能与渲染同源。
    NSAttributedString *cardAttr = [MarkdownParser scrollCardAttributedStringForType:type
                                                                               rows:safeLines
                                                                           baseFont:mono
                                                                          rowHeight:kScrollCardRowH];

    // v261214: 宽度与渲染同源。此前用 displayLines（代码块是纯代码行、无行号
    // gutter）量宽，但 cardAttr 代码块每行带"行号+2空格"前缀，实际比 displayLines
    // 宽约 4 字符；content.frame 偏窄 + numberOfLines=0/Clipping → 右侧代码被裁掉，
    // 用户看到的就是"代码块还是不渲染 / 表格显示不全"。改为从最终渲染串逐行量宽，
    // 代码块/表格都按真正画出来的内容定宽，横滑即可看全，且不影响高度（行数同源）。
    NSString *renderedText = cardAttr ? [cardAttr string]
                                      : [displayLines componentsJoinedByString:@"\n"];
    CGFloat maxW = 0;
    for (NSString *ln in [renderedText componentsSeparatedByString:@"\n"]) {
        CGFloat w = [ln sizeWithFont:mono].width;
        if (w > maxW) maxW = w;
    }
    NSUInteger rowCount = [displayLines count];
    CGFloat textH = rowCount * kScrollCardRowH;
    CGFloat cardH = textH + kScrollCardPad * 2;
    CGFloat contentW = maxW + 2.0f;   // 右侧留 2pt，避免最后一个字贴边

    UIScrollView *scroll = [[[UIScrollView alloc] initWithFrame:CGRectZero] autorelease];
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.bounces = YES;
    // 表格用纸面色（单元格自带表头/斑马纹底色，纸面色只在右/下留白处露出），
    // 代码块沿用深色终端底。
    scroll.backgroundColor = [type isEqualToString:@"T"]
        ? [iOS6Theme codeBackgroundColor]
        : [iOS6Theme codeTerminalBgColor];
    scroll.layer.cornerRadius = 6.0f;
    scroll.clipsToBounds = YES;
    UILabel *content = [[[UILabel alloc] initWithFrame:CGRectZero] autorelease];
    if (cardAttr) {
        content.attributedText = cardAttr;
    } else {
        // 兜底（理论上不会走到）：纯文本，仍保证行数/高度同源。
        content.text = [displayLines componentsJoinedByString:@"\n"];
        content.font = mono;
        content.textColor = [iOS6Theme codeTerminalTextColor];
    }
    content.backgroundColor = [UIColor clearColor];
    content.numberOfLines = 0;
    content.lineBreakMode = NSLineBreakByClipping;
    content.frame = CGRectMake(kScrollCardPad, kScrollCardPad, contentW, textH);
    [scroll addSubview:content];
    scroll.contentSize = CGSizeMake(contentW + kScrollCardPad * 2, cardH);
    [_sectionsContainer addSubview:scroll];

    NSMutableDictionary *sec = [NSMutableDictionary dictionaryWithObjectsAndKeys:
        @"scroll", @"type",
        scroll, @"view",
        [NSNumber numberWithFloat:cardH], @"height",
        nil];
    [_inlineSections addObject:sec];
}

- (void)_parseScrollCardSections:(NSAttributedString *)rendered
                         message:(Message *)message
                      availWidth:(CGFloat)availTextWidth
{
    // 清理旧 sections
    if (_inlineSections) {
        for (UIView *sub in [_sectionsContainer subviews]) [sub removeFromSuperview];
        [_inlineSections removeAllObjects];
    } else {
        self.inlineSections = [NSMutableArray array];
    }

    if (!rendered || [rendered length] == 0) {
        _textView.hidden = NO;
        return;
    }

    UIFont *baseFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    UIFont *mono = [UIFont fontWithName:@"Courier" size:[iOS6Theme fontPointSizeForBase:12]] ?: baseFont;
    NSAttributedString *attr = rendered;
    NSUInteger len = [attr length];

    // 逐字符扫描，聚合同类型的连续区间。
    NSUInteger pos = 0;
    while (pos < len) {
        NSDictionary *cardAtPos = [attr attribute:kScrollCardAttr atIndex:pos effectiveRange:NULL];
        NSUInteger runEnd = pos;
        if (cardAtPos) {
            // 连续同属性对象视为一个卡片区间（占位符一般只有 1 个 \n）。
            NSRange eff;
            [attr attribute:kScrollCardAttr atIndex:pos effectiveRange:&eff];
            runEnd = NSMaxRange(eff);
            [self _addScrollSectionForCard:cardAtPos monoFont:mono availWidth:availTextWidth];
            pos = runEnd;
        } else {
            // 普通文字段：收集到下一个卡片起点。
            NSUInteger next = pos;
            BOOL found = NO;
            while (next < len) {
                NSDictionary *a = [attr attribute:kScrollCardAttr atIndex:next effectiveRange:NULL];
                if (a) { found = YES; break; }
                next++;
            }
            NSRange segRange = NSMakeRange(pos, next - pos);
            NSAttributedString *segAttr = [attr attributedSubstringFromRange:segRange];
            if (segAttr.length > 0) {
                UILabel *textLabel = [[[UILabel alloc] initWithFrame:CGRectZero] autorelease];
                textLabel.numberOfLines = 0;
                textLabel.attributedText = segAttr;
                textLabel.lineBreakMode = NSLineBreakByWordWrapping;
                textLabel.backgroundColor = [UIColor clearColor];
                [_sectionsContainer addSubview:textLabel];
                [_inlineSections addObject:[NSMutableDictionary dictionaryWithObjectsAndKeys:
                    @"text", @"type", textLabel, @"label", nil]];
            }
            pos = found ? next : len;
        }
    }

    _textView.hidden = YES;
    _sectionsContainer.hidden = NO;
}

// v261103-22: 多段思考卡片的 toggle — sender.tag = segment index
// v261103-33: 解析 \x00THINK\x00 标记，创建穿插可折叠卡片
// 标记格式: \x00THINK\x00标题\x01内容\x00END\x00
// 解析后 _textView 只显示非标记文字，思考卡片在 sectionsContainer 里
- (void)_parseInlineThinkingSections:(NSString *)content message:(Message *)message rendered:(NSAttributedString *)rendered
{
    // 清理旧 sections
    // v261103-42: 修复文字上下重叠 — 原来只 remove "view" key（思考卡片 cardView），
    // 文字段的 UILabel（key="label"）直接加在 _sectionsContainer 上没 remove →
    // 流式刷新重新解析时新旧 UILabel 叠在一起 → 上下重叠。
    // 改成遍历 _sectionsContainer.subviews 全部 remove，最干净。
    if (_inlineSections) {
        for (UIView *sub in [_sectionsContainer subviews]) {
            [sub removeFromSuperview];
        }
        [_inlineSections removeAllObjects];
    } else {
        self.inlineSections = [NSMutableArray array];
    }

    // v261103-40: 穿插布局 — 文字段不再拼接进 cleanText，
    // 而是创建 UILabel 加入 _inlineSections（type=text），
    // 和思考卡片交替堆叠，实现真正的穿插。
    // v261103-44: 流式时文字段用 plain text（快速），完成后用 MarkdownParser（完整）
    NSInteger thinkIdx = 0;
    CGFloat boundsWidth = self.bounds.size.width;
    if (boundsWidth < 100) boundsWidth = [UIScreen mainScreen].bounds.size.width;
    CGFloat textWidth = [ChatMessageCell aiTextWidthForOuterWidth:boundsWidth];
    UIFont *baseFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    BOOL fast = [ChatMessageCell isMessageStreaming:message.messageID];

    NSUInteger searchStart = 0;
    NSString *thinkTag = @"\x00THINK\x00";
    NSString *endTag = @"\x00END\x00";
    NSString *sep = @"\x01";

    // helper: 创建文字段 UILabel 加入 _inlineSections
    // v261129-1: 直接按 range 从渲染好的 attributed string 切片，保留
    // MarkdownParser 已设好的属性 —— 关键：工具旁白的灰色斜体不再因
    // "取纯文本再重解析"而丢失（用户反馈工具调用和回答同色分不清）。
    void (^addTextSection)(NSRange) = ^(NSRange segRange) {
        if (segRange.location == NSNotFound || segRange.length == 0) return;
        if (NSMaxRange(segRange) > [content length]) return;
        // v261210: 混合块修复 —— 普通文字段里可能夹着 ScrollCard 占位符
        // （思考块 + 表格/代码块共存时旧代码把卡片丢了）。按 ScrollCard 属性
        // 把本段切成 [文字 | 横滑卡片 | 文字]，卡片复用统一构建方法。
        NSAttributedString *segRendered = nil;
        if (rendered && NSMaxRange(segRange) <= [rendered length]) {
            segRendered = [rendered attributedSubstringFromRange:segRange];
        }
        NSUInteger segLen = [segRendered length];
        NSUInteger subPos = 0;
        while (subPos < segLen) {
            id cardVal = segLen > 0
                ? [segRendered attribute:kScrollCardAttr atIndex:subPos effectiveRange:NULL]
                : nil;
            if (cardVal) {
                NSRange eff;
                [segRendered attribute:kScrollCardAttr atIndex:subPos effectiveRange:&eff];
                [self _addScrollSectionForCard:cardVal
                                      monoFont:[UIFont fontWithName:@"Courier"
                                                  size:[iOS6Theme fontPointSizeForBase:12]] ?: baseFont
                                    availWidth:textWidth];
                subPos = NSMaxRange(eff);
                continue;
            }
            // 收集到下一个卡片起点之间的纯文字。
            NSUInteger next = subPos;
            while (next < segLen) {
                if ([segRendered attribute:kScrollCardAttr atIndex:next effectiveRange:NULL]) break;
                next++;
            }
            NSRange textRange = NSMakeRange(subPos, next - subPos);
            if (textRange.length > 0) {
                NSAttributedString *textAttr = [segRendered attributedSubstringFromRange:textRange];
                NSString *textSeg = [content substringWithRange:
                                     NSMakeRange(segRange.location + subPos, textRange.length)];
                UILabel *textLabel = [[UILabel alloc] initWithFrame:CGRectZero];
                textLabel.numberOfLines = 0;
                textLabel.font = baseFont;
                textLabel.textColor = [iOS6Theme textColor];
                textLabel.backgroundColor = [UIColor clearColor];
                NSAttributedString *shown = (textAttr && textAttr.length > 0)
                    ? textAttr
                    : [MarkdownParser attributedStringFromMarkdown:textSeg
                                                          baseFont:baseFont
                                                             width:textWidth];
                textLabel.attributedText = shown;
                textLabel.lineBreakMode = NSLineBreakByWordWrapping;
                [_sectionsContainer addSubview:textLabel];
                NSMutableDictionary *textSec = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                    @"text", @"type",
                    textSeg, @"content",
                    textLabel, @"label",
                    nil];
                [_inlineSections addObject:textSec];
                [textLabel release];
            }
            subPos = next;
        }
    };

    while (searchStart < [content length]) {
        NSRange thinkRange = [content rangeOfString:thinkTag
                                            options:0
                                              range:NSMakeRange(searchStart, [content length] - searchStart)];
        if (thinkRange.location == NSNotFound) {
            // 剩余都是普通文字 — 创建 UILabel 加入 sections
            addTextSection(NSMakeRange(searchStart, [content length] - searchStart));
            break;
        }

        // thinkRange.location 之前的文字是普通段 — 创建 UILabel
        if (thinkRange.location > searchStart) {
            addTextSection(NSMakeRange(searchStart, thinkRange.location - searchStart));
        }

        // 找 \x00END\x00
        NSUInteger endSearchStart = thinkRange.location + thinkRange.length;
        NSRange endRange = [content rangeOfString:endTag
                                          options:0
                                            range:NSMakeRange(endSearchStart, [content length] - endSearchStart)];
        if (endRange.location == NSNotFound) {
            // v261129-2: 未闭合的 THINK 块 —— 标记前的正文已在 :813 输出；
            // 这里从 THINK 标记之后(endSearchStart)输出剩余（思考正文），
            // 既不重复前文、也不把 \x00THINK\x00 标记本身当正文显示。
            addTextSection(NSMakeRange(endSearchStart, [content length] - endSearchStart));
            break;
        }

        // 提取 title + content（用 \x01 分隔）
        NSString *thinkContent = [content substringWithRange:NSMakeRange(endSearchStart, endRange.location - endSearchStart)];
        NSRange sepRange = [thinkContent rangeOfString:sep];
        NSString *title = sepRange.location != NSNotFound ? [thinkContent substringToIndex:sepRange.location] : @"思考";
        NSString *thinkText = sepRange.location != NSNotFound ? [thinkContent substringFromIndex:sepRange.location + sepRange.length] : thinkContent;

        // 创建可折叠卡片 view
        UIView *cardView = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
        cardView.backgroundColor = [iOS6Theme thinkingBackgroundColor];
        // v261103-53: 圆角统一 — 卡片 8→10（和思考块/缩略图一致）
        cardView.layer.cornerRadius = 10.0f;
        cardView.layer.borderWidth = 1.0f;
        // v261202-4: 去掉多余的 retain —— borderColor 随即存入下方 sec 字典
        // （字典会 retain 一次），旧代码手动 retain +1 从未配平，每次流式解析
        // 泄漏一个 UIColor。layer.borderColor 自身 CFRetain CGColorRef，字典
        // 持有 UIColor 到 dealloc，足够保活，无需额外 retain。
        UIColor *borderColor = [iOS6Theme thinkingBorderColor];
        cardView.layer.borderColor = [borderColor CGColor];
        cardView.clipsToBounds = YES;

        // toggle 按钮
        UIButton *toggle = [UIButton buttonWithType:UIButtonTypeCustom];
        toggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        toggle.contentEdgeInsets = UIEdgeInsetsMake(0, 6, 0, 6);
        toggle.titleLabel.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
        [toggle setTitleColor:[iOS6Theme tintColor] forState:UIControlStateNormal];
        // v261103-42: toggle.tag 用 _inlineSections 实际 index（addObject 前），
        // 不用 thinkIdx — 穿插布局后 _inlineSections 含文字段，
        // thinkIdx（思考序号）和数组 index 不对应，点卡片取错 section → 崩溃
        toggle.tag = [_inlineSections count];
        [toggle addTarget:self action:@selector(_toggleInlineThinking:)
            forControlEvents:UIControlEventTouchUpInside];

        // 检查展开状态
        NSString *secKey = [NSString stringWithFormat:@"%@_inline_%ld", message.messageID, (long)thinkIdx];
        BOOL collapsed = ![ChatMessageCell _isThinkingExpanded:secKey];

        // v261103-41: 恢复旧版样式 — “点击展开/收起”文字（无箭头无 emoji）
        NSString *toggleTitle;
        if (collapsed) {
            toggleTitle = [NSString stringWithFormat:@"%@ · 点击展开", title];
        } else {
            toggleTitle = [NSString stringWithFormat:@"%@ · 点击收起", title];
        }
        [toggle setTitle:toggleTitle forState:UIControlStateNormal];
        [cardView addSubview:toggle];

        // 内容 label
        UILabel *contentLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        contentLabel.numberOfLines = 0;
        contentLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
        contentLabel.textColor = [iOS6Theme secondaryTextColor];
        contentLabel.backgroundColor = [UIColor clearColor];
        contentLabel.text = thinkText;
        contentLabel.hidden = collapsed;
        [cardView addSubview:contentLabel];
        [contentLabel release];

        // 分隔线
        UIView *sep2 = [[UIView alloc] initWithFrame:CGRectZero];
        sep2.backgroundColor = [iOS6Theme hairlineColor];
        sep2.hidden = collapsed;
        [cardView addSubview:sep2];
        [sep2 release];

        [_sectionsContainer addSubview:cardView];

        // 记录 section — v261103-40: 用 NSMutableDictionary（was NSDictionary）
        // _toggleInlineThinking 会 setObject:forKey:@"collapsed" 修改它，
        // immutable dict 调 setObject 会 NSInvalidArgumentException 闪退。
        NSMutableDictionary *sec = [NSMutableDictionary dictionaryWithObjectsAndKeys:
            @"thinking", @"type",
            title, @"title",
            thinkText, @"content",
            cardView, @"view",
            toggle, @"toggle",
            contentLabel, @"label",
            sep2, @"sep",
            [NSNumber numberWithBool:collapsed], @"collapsed",
            borderColor, @"borderColor",
            secKey, @"key",
            nil];
        [_inlineSections addObject:sec];
        thinkIdx++;

        searchStart = endRange.location + endRange.length;
    }

    // v261215-b94（反馈 #[AICHAT] 2026.12.14 23:34 图 IMG_1116）：
    // 本函数重建了 _inlineSections（含 addTextSection 里建的 ScrollCard 横滑
    // 卡片），但建出的 scroll 子视图 frame 仍是 CGRectZero，要靠 layoutSubviews
    // 撑开。b93 只在【纯 ScrollCard 快路径 :1602】补了 setNeedsLayout，漏了这条
    // "思考块 + 代码块/表格"共存路径 —— 完成态从流式切换时若行高未变、调用方
    // 不触发 table 布局，卡片就停在零尺寸 = 用户截图里"代码示例下面一个空灰块"。
    // 与 b93 同源修复：函数末尾显式请求布局，确保所有 section 子视图被撑开。
    [self setNeedsLayout];

    // v261103-40: 穿插布局 — 不再用 cleanText + _textView
    // 文字段已作为 UILabel 加入 _inlineSections，_textView 隐藏
    self.renderedAttr = nil;
    _textView.hidden = YES;
}

// v261103-33: 穿插思考卡片的 toggle
- (void)_toggleInlineThinking:(UIButton *)sender
{
    NSInteger idx = sender.tag;
    if (!_inlineSections || idx < 0 || idx >= (NSInteger)[_inlineSections count]) return;
    NSMutableDictionary *sec = [_inlineSections objectAtIndex:idx];
    // v261103-42: 防御性 — 确保是 thinking 类型（文字段 type=text 没有 toggle，
    // 但 tag 错位时可能取到文字段 → 没有 key/view/label 等字段 → 各种 nil 崩溃）
    NSString *type = [sec objectForKey:@"type"];
    if (![type isEqualToString:@"thinking"]) return;
    BOOL collapsed = [[sec objectForKey:@"collapsed"] boolValue];
    collapsed = !collapsed;
    [sec setObject:[NSNumber numberWithBool:collapsed] forKey:@"collapsed"];

    UILabel *label = [sec objectForKey:@"label"];
    UIView *sep = [sec objectForKey:@"sep"];
    label.hidden = collapsed;
    sep.hidden = collapsed;

    // v261103-41: 恢复旧版样式 — “点击展开/收起”文字（无箭头无 emoji）
    NSString *title = [sec objectForKey:@"title"];
    NSString *newTitle;
    if (collapsed) {
        newTitle = [NSString stringWithFormat:@"%@ · 点击展开", title];
    } else {
        newTitle = [NSString stringWithFormat:@"%@ · 点击收起", title];
    }
    [sender setTitle:newTitle forState:UIControlStateNormal];

    NSString *secKey = [sec objectForKey:@"key"];
    [self.class _markThinkingExpanded:secKey expanded:!collapsed];

    [self setNeedsLayout];
    UIView *v = self.superview;
    while (v && ![v isKindOfClass:[UITableView class]]) v = v.superview;
    if ([v isKindOfClass:[UITableView class]]) {
        UITableView *tv = (UITableView *)v;
        [tv beginUpdates];
        [tv endUpdates];
    }
}

- (void)_toggleThinkingSegment:(UIButton *)sender
{
    NSInteger idx = sender.tag;
    if (!_thinkingSegments || idx < 0 || idx >= (NSInteger)[_thinkingSegments count]) return;
    NSMutableDictionary *seg = [_thinkingSegments objectAtIndex:idx];
    BOOL collapsed = [[seg objectForKey:@"collapsed"] boolValue];
    collapsed = !collapsed;
    [seg setObject:[NSNumber numberWithBool:collapsed] forKey:@"collapsed"];
    UILabel *label = [seg objectForKey:@"label"];
    UIView *sep = [seg objectForKey:@"sep"];
    label.hidden = collapsed;
    sep.hidden = collapsed;
    // 更新标题
    NSString *text = [seg objectForKey:@"text"];
    NSString *title;
    if (collapsed) {
        title = [NSString stringWithFormat:@"思考 #%ld · 点击展开 — %lu 字",
                 (long)(idx + 1), (unsigned long)text.length];
    } else {
        title = [NSString stringWithFormat:@"思考 #%ld · 点击收起", (long)(idx + 1)];
    }
    [sender setTitle:title forState:UIControlStateNormal];
    // 记录展开状态（key = messageID_index）
    NSString *segKey = [NSString stringWithFormat:@"%@_%ld", _currentMessageKey, (long)idx];
    [self.class _markThinkingExpanded:segKey expanded:!collapsed];
    [self setNeedsLayout];
    UIView *v = self.superview;
    while (v && ![v isKindOfClass:[UITableView class]]) v = v.superview;
    if ([v isKindOfClass:[UITableView class]]) {
        UITableView *tv = (UITableView *)v;
        [tv beginUpdates];
        [tv endUpdates];
    }
}

- (void)applyMessage:(Message *)message
{
    // v261024-19: NO @try — caller-side nil-guard + the internal func
    // does its own checks. If something is malformed, the worst case is
    // a sparse bubble, not a crash.
    if (!message) {
        _textView.text = @"⚠️ 消息为空";
        _textView.textColor = [iOS6Theme textColor];
        _thinkingBlock.hidden = YES;
        return;
    }
    // v261213-DIAG: kDiagNoRedraw 打开时把气泡 contentMode 从 Redraw 改回
    // ScaleToFill，验证"bounds 变化即整块重绘"是否是滚入卡顿来源。默认全关
    // 时目标值就是 Redraw（与 init 一致），加等值守卫确保零行为变化。
    UIViewContentMode diagWantMode = DiagOn(kDiagNoRedraw)
        ? UIViewContentModeScaleToFill : UIViewContentModeRedraw;
    if (_bubble.contentMode != diagWantMode) _bubble.contentMode = diagWantMode;

    // v261213-DIAG: 只对用户气泡 + 打点开关计时（用户所报"每个用户气泡卡一下"）。
    BOOL diagTiming = DiagOn(kDiagTiming) && message.isUser;
    NSTimeInterval diagT0 = diagTiming ? [NSDate timeIntervalSinceReferenceDate] : 0;
    [self _applyMessageInternal:message];
    if (diagTiming) {
        NSTimeInterval cost = ([NSDate timeIntervalSinceReferenceDate] - diagT0) * 1000.0;
        [[Logger sharedLogger] warn:[NSString stringWithFormat:
            @"[DIAG] applyMessage user len=%lu total=%.1fms",
            (unsigned long)message.content.length, cost]];
    }
}

- (void)_applyMessageInternal:(Message *)message
{
    self.message = message;
    [self _setCurrentMessageKey:message.messageID];

    // v261025-6: if this AI message has a currentVariantIndex pointing at
    // a saved snapshot (i.e. user navigated to an OLD variant), display
    // the snapshot's content + thinking instead of the live values. The
    // live values are preserved in the message's content/thinking for when
    // the user navigates back to the current variant.
    // For user messages or live AI responses, we use message.content/
    // thinking directly.
    NSString *displayedContent = [Message displayedContentForMessage:message];
    NSString *displayedThinking = [Message displayedThinkingForMessage:message];

    // v261025-32: detect error messages (start with ⚠️) → red error bubble.
    BOOL isError = !message.isUser && [displayedContent hasPrefix:@"⚠️"];
    BubbleRole role = message.isUser ? BubbleRoleUser
                      : (isError ? BubbleRoleError : BubbleRoleAssistant);
    _bubble.role = role;
    // v261114: AI normal = dedicated document panel (solid surface, no
    // tail, no gloss/shadow/outline). Error cards keep the error bubble.
    // This is a separate drawing path, not a bubble with tailSize=(0,0).
    _bubble.drawBackground = YES;
    _bubble.documentPanel = (role == BubbleRoleAssistant);
    _bubble.cornerRadius = (role == BubbleRoleAssistant)
        ? ([iOS6Theme isFlatUI] ? 8.0f : 12.0f) : 14.0f;
    if (isError) {
        _bubble.tailSize = CGSizeMake(0, 0);
    } else if (!message.isUser) {
        // v261112-3: AI panel 无 tail（panel 不是气泡，不需要尖角）
        _bubble.tailSize = CGSizeMake(0, 0);
    } else {
        _bubble.tailSize = CGSizeMake(12, 6);
    }
    if (!message.isUser) {
        // Tighter text container inset for AI (no bubble padding).
        if ([_textView respondsToSelector:@selector(setTextContainerInset:)]) {
            [iOS6Theme applyTextContainerInset:UIEdgeInsetsMake(4, 4, 4, 4)
                                   toTextView:_textView];
        }
    } else {
        // User: restore bubble-era text container inset.
        // v261103-52: 左右 padding 10→5（减少文字后面空白）
        if ([_textView respondsToSelector:@selector(setTextContainerInset:)]) {
            [iOS6Theme applyTextContainerInset:UIEdgeInsetsMake(7, 5, 7, 5)
                                   toTextView:_textView];
        }
    }

    // v261025-4: base text color follows the bubble — white on the
    // green user glass, theme color on the silver/charcoal AI glass.
    // (Only affects plain-text fallbacks; the attributed string above
    // is the real render path.)
    // v261103-45: 用户气泡改成灰色后，文字用 textColor（和 AI 一样），
    // 不再用白色（白色在浅灰背景上对比度不够）
    // v261208-PERF: 加等值守卫。iOS 5/6 的 UITextView 是 WebKit 实现，
    // 每次 setTextColor: 都会重新序列化整篇文档并触发重排；而这里绝大多数
    // 情况下颜色和 init / 主题切换时设的是同一个 token，赋值纯属白跑。
    UIColor *baseTextColor = [iOS6Theme textColor];
    if (!(_textView.textColor && [_textView.textColor isEqual:baseTextColor])) {
        _textView.textColor = baseTextColor;
    }

    // Compute text width — MUST use the same unified width as
    // heightForMessage and _layoutInternal so the Markdown re-wrap and
    // the height calc agree (see unifiedTextWidthForOuterWidth:).
    // self.bounds may be 0 on first apply (cell created but not laid out
    // yet) — fall back to screen width.
    CGFloat boundsWidth = self.bounds.size.width;
    if (boundsWidth < 100) {
        boundsWidth = [UIScreen mainScreen].bounds.size.width;
    }
    // v261125-6 (bug1 fix): 渲染宽度必须与布局(_layoutInternal:1353)和行高
    // (_heightForMessageInternal:1775)使用同一个宽度。此前这里无条件用
    // unifiedTextWidth(AI≈242pt)，而后两者对 AI 消息用 aiTextWidth(≈290pt)：
    // ① 同一个消息渲染 key 与高度 key 的 width 不同 → 共享缓存永远 miss →
    //    每个流式 chunk 渲染 2 份 attr（cell + height），是长回答卡死主因之一；
    // ② 渲染按 242 换行、textView 实际 290 宽、高度按 290 算 → 三者对不上，
    //    是历史"文字溢出/重叠"的来源。按 useBubble 分支统一到 aiTextWidth。
    // 注意：这只改渲染用的换行宽度使其匹配既有容器宽度，不改布局本身。
    BOOL useBubbleText = message.isUser || isError;
    CGFloat textWidth = useBubbleText
        ? [ChatMessageCell unifiedTextWidthForOuterWidth:boundsWidth]
        : [ChatMessageCell aiTextWidthForOuterWidth:boundsWidth];

    // Build the attributed string. Use the shared cache so we don't
    // run MarkdownParser twice per streaming chunk (cell render + height
    // calc). This was the perf killer for long AI replies.
    // v261025-6: when showing an OLD variant, we DON'T want to pull from
    // the cache (which would have the LIVE content keyed by messageID +
    // contentLen — different for the variant). Render fresh with the
    // displayed content as the source.
    if (message.currentVariantIndex < 0) {
        // LIVE — use the cached rendered attr (regular path).
        self.renderedAttr = [ChatMessageCell _renderedAttrForMessage:message
                                                                width:textWidth];
    } else {
        // OLD variant — render fresh from displayedContent.
        // Synthesize a temporary Message with the variant's content so
        // the cache key (messageID + contentLen) is unique to this variant.
        Message *tempMsg = [Message messageWithRole:message.role
                                              content:displayedContent ?: @""];
        tempMsg.messageID = [NSString stringWithFormat:@"%@_v%ld",
                             message.messageID, (long)message.currentVariantIndex];
        tempMsg.thinking = displayedThinking;
        self.renderedAttr = [ChatMessageCell _renderedAttrForMessage:tempMsg
                                                                width:textWidth];
    }

    // === Deep thinking block ===
    // v261103-33: 穿插思考卡片重构
    // 检查 _renderedAttr（MarkdownParser 渲染后的 attributed string）里是否有 \x00THINK\x00 标记
    // （标记由 MarkdownParser._appendToolStatus 插入，不在原始 content 里）
    NSString *renderedString = _renderedAttr ? [_renderedAttr string] : @"";
    BOOL hasInlineThinking = [renderedString rangeOfString:@"\x00THINK\x00"].location != NSNotFound;
    BOOL isStreaming = [ChatMessageCell isMessageStreaming:message.messageID];
    // v261208-UI: 检测渲染串是否带 ScrollCard 属性（完成态表格/代码块横滑卡片）。
    // 遍历属性区间，找到即停。流式态 emitScroll=NO 不产生该属性，自然走 else 文字路径。
    BOOL hasScrollCard = NO;
    if (_renderedAttr && [_renderedAttr length] > 0) {
        NSUInteger scanPos = 0;
        while (scanPos < [_renderedAttr length]) {
            NSRange eff;
            id v = [_renderedAttr attribute:kScrollCardAttr atIndex:scanPos effectiveRange:&eff];
            if (v) { hasScrollCard = YES; break; }
            if (eff.length == 0) break;
            scanPos = NSMaxRange(eff);
        }
    }
    // v261210: ScrollCard 与 THINK 不再互斥 —— 两者都是往 _inlineSections
    // 建卡片，可共存。旧门控 `hasScrollCard && !hasInlineThinking` 在"思考块
    // + 表格/代码块"同时出现时跳过横滑解析，而卡片占位符是透明 \n → 表格
    // 内容整块消失（用户报"表格/代码块仍不渲染"）。新策略：
    //   · 有 ScrollCard 无闭合思考 → 纯横滑解析（快路径，行为不变）
    //   · 有 ScrollCard 且有闭合思考 → 走 THINK 解析，其 addTextSection
    //     已能识别 ScrollCard 属性并建卡片（见上方 v261210 改动）
    //   · 有 ScrollCard 无闭合思考（完成态罕见）→ 纯横滑解析兜底
    // 仅有 ScrollCard、无 THINK → 纯横滑解析（快路径）。
    // ScrollCard + 闭合 THINK → 落到下方 THINK 解析，其 addTextSection
    // 已能识别 ScrollCard 并建卡片（两种卡片共存，内容不再消失）。
    if (hasScrollCard && !hasInlineThinking && !message.isUser) {
        [self _parseScrollCardSections:_renderedAttr message:message availWidth:textWidth];
        _thinkingBlock.hidden = YES;
        _sectionsContainer.hidden = NO;
        // v261215-b93（空卡片根治，反馈 #[AICHAT] 2026.12.14 23:29）：
        // 本分支提前 return，跳过了函数尾部 :1921 的 setNeedsLayout。而
        // _parseScrollCardSections 建出的 scroll 子视图 frame 是 CGRectZero，
        // 要等 layoutSubviews(:2277) 才撑开。完成态从流式态切换时若调用方
        // 恰因行高未变而没触发 beginUpdates，子视图就停在零尺寸 → 屏幕显示
        // 空面板，直到用户滑动触发布局才出现 —— 与"回复完卡片变空、滑一下
        // 才恢复"逐字对应。return 前显式请求布局即可根治，与其他路径同源。
        [self setNeedsLayout];
        return;
    }
    // v261129-2: 卡片门控不再依赖 isStreaming。
    // 根因：agent 工具调用多轮期间消息恒为 streaming，旧的 !isStreaming 门控
    // 让思考卡片永远建不出来，退化成 :1134 的 "[思考]" 纯文本 —— 用户所见
    // "开始工具调用时思考卡片又变纯文本"。改为：只要 THINK/END 标记完整闭合
    // 就建卡片（工具调用时思考是完整插入的，必然闭合）；未闭合（思考还在生成）
    // 仍走纯文本路径，避免中间态卡片闪烁。
    // 按标记出现次数配对判断，避免"多个块中某个未闭合"时误判
    // v261213-DIAG: 开关⑤ 打开时跳过这两遍全串扫描（对照用）。
    // 注意：即使纯文字用户气泡（hasInlineThinking=NO），这两遍 rangeOfString
    // 仍会各扫一遍全串找不存在的标记，是可疑的每消息固定开销。
    NSUInteger thinkTagCount = 0, endTagCount = 0;
    if (!DiagOn(kDiagNoThinkScan) && hasInlineThinking) {
        NSRange scan = NSMakeRange(0, [renderedString length]);
        NSRange f = [renderedString rangeOfString:@"\x00THINK\x00" options:0 range:scan];
        while (f.location != NSNotFound) {
            thinkTagCount++;
            scan = NSMakeRange(f.location + f.length, [renderedString length] - f.location - f.length);
            f = [renderedString rangeOfString:@"\x00THINK\x00" options:0 range:scan];
        }
        scan = NSMakeRange(0, [renderedString length]);
        NSRange e = [renderedString rangeOfString:@"\x00END\x00" options:0 range:scan];
        while (e.location != NSNotFound) {
            endTagCount++;
            scan = NSMakeRange(e.location + e.length, [renderedString length] - e.location - e.length);
            e = [renderedString rangeOfString:@"\x00END\x00" options:0 range:scan];
        }
    }
    BOOL hasClosedThinking = hasInlineThinking && thinkTagCount > 0 &&
        thinkTagCount == endTagCount;

    if (hasClosedThinking && !message.isUser) {
        // 思考标记完整闭合 — 创建穿插卡片，传 rendered 保留工具旁白灰色属性
        [self _parseInlineThinkingSections:renderedString message:message rendered:_renderedAttr];
        _thinkingBlock.hidden = YES;
        _sectionsContainer.hidden = NO;
    } else {
        // 流式时或无穿插思考 — 用 _textView 显示
        _sectionsContainer.hidden = YES;
        // v261103-40: 重置 _textView.hidden（cell 复用时上次消息可能有穿插思考
        // 设了 hidden=YES，这次普通消息不重置会导致文字不显示）
        _textView.hidden = NO;
        // v261103-47: 流式时如果有旧穿插 sections，清理掉
        // v261103-48: 总是清理（防止 cell 复用时旧 sections 内存泄漏）
        if (_inlineSections && [_inlineSections count] > 0) {
            for (UIView *sub in [_sectionsContainer subviews]) [sub removeFromSuperview];
            [_inlineSections removeAllObjects];
        }
        // v261103-49: 流式时把标记替换成可见的思考文字（不是删除）
        // v261103-47 删除标记导致思考过程不可见（缺陷）。
        // 改成替换成 "[思考] 标题\n内容"（斜体灰色），流式时能看到思考过程。
        // 完成后才创建穿插布局（卡片样式）。
        if (isStreaming && hasInlineThinking && _renderedAttr) {
            NSMutableAttributedString *cleanAttr = [_renderedAttr mutableCopy];
            if (cleanAttr) {
                UIFont *thinkFont = [UIFont italicSystemFontOfSize:[iOS6Theme fontPointSizeForBase:13]];
                UIColor *thinkColor = [iOS6Theme secondaryTextColor];
                NSString *str = cleanAttr.string;
                NSUInteger searchStart = 0;
                while (searchStart < [str length]) {
                    NSRange thinkStart = [str rangeOfString:@"\x00THINK\x00" options:0
                                                       range:NSMakeRange(searchStart, [str length] - searchStart)];
                    if (thinkStart.location == NSNotFound) break;
                    NSRange endTag = [str rangeOfString:@"\x00END\x00" options:0
                                                    range:NSMakeRange(thinkStart.location + thinkStart.length,
                                                                     [str length] - thinkStart.location - thinkStart.length)];
                    if (endTag.location == NSNotFound) break;
                    // 提取标题 + 内容（用 \x01 分隔）
                    NSUInteger contentStart = thinkStart.location + thinkStart.length;
                    NSUInteger contentLen = endTag.location - contentStart;
                    NSString *thinkContent = [str substringWithRange:NSMakeRange(contentStart, contentLen)];
                    NSRange sepRange = [thinkContent rangeOfString:@"\x01"];
                    NSString *title = sepRange.location != NSNotFound
                        ? [thinkContent substringToIndex:sepRange.location] : @"思考";
                    NSString *body = sepRange.location != NSNotFound
                        ? [thinkContent substringFromIndex:sepRange.location + 1] : thinkContent;
                    // 替换标记为可见文字
                    NSString *replacement = [NSString stringWithFormat:@"\n[思考] %@\n%@\n", title, body];
                    NSRange replaceRange = NSMakeRange(thinkStart.location,
                                                      endTag.location + endTag.length - thinkStart.location);
                    [cleanAttr replaceCharactersInRange:replaceRange withString:replacement];
                    // 给替换的文字加斜体灰色样式
                    NSRange newRange = NSMakeRange(thinkStart.location, replacement.length);
                    [cleanAttr addAttribute:NSFontAttributeName value:thinkFont range:newRange];
                    [cleanAttr addAttribute:NSForegroundColorAttributeName value:thinkColor range:newRange];
                    str = cleanAttr.string;
                    searchStart = thinkStart.location + replacement.length;
                }
                self.renderedAttr = [cleanAttr autorelease];
            }
        }

    BOOL hasInlineThinkingOld = [displayedContent rangeOfString:@":::thinking"].location != NSNotFound;
    if (displayedThinking.length > 0 && !message.isUser && !hasInlineThinkingOld) {
        _thinkingBlock.hidden = NO;
        BOOL thinkingLive = [ChatMessageCell _isThinkingLive:message];
        // v261103-22: 按 ────────── 分隔符拆分多段思考，每段独立卡片
        NSArray *segments = [displayedThinking componentsSeparatedByString:@"\n\n──────────\n\n"];
        // 清理旧 segment views
        if (_thinkingSegments) {
            for (NSDictionary *seg in _thinkingSegments) {
                UIView *toggle = [seg objectForKey:@"toggle"];
                UIView *label = [seg objectForKey:@"label"];
                UIView *sep = [seg objectForKey:@"sep"];
                [toggle removeFromSuperview]; [label removeFromSuperview]; [sep removeFromSuperview];
            }
            [_thinkingSegments removeAllObjects];
        } else {
            self.thinkingSegments = [NSMutableArray array];
        }
        // 为每段创建独立 toggle + label + sep
        NSInteger segIdx = 0;
        for (NSString *segText in segments) {
            NSString *trimmed = [segText stringByTrimmingCharactersInSet:
                                 [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length == 0) { segIdx++; continue; }
            BOOL segCollapsed = !thinkingLive;
            // 检查这个 segment 的展开状态（key = messageID_index）
            NSString *segKey = [NSString stringWithFormat:@"%@_%ld", message.messageID, (long)segIdx];
            if ([ChatMessageCell _isThinkingExpanded:segKey]) {
                segCollapsed = NO;
            }
            UIButton *segToggle = [UIButton buttonWithType:UIButtonTypeCustom];
            segToggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            segToggle.contentEdgeInsets = UIEdgeInsetsMake(0, 6, 0, 6);
            segToggle.titleLabel.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
            [segToggle setTitleColor:[iOS6Theme secondaryTextColor] forState:UIControlStateNormal];
            segToggle.tag = segIdx;
            [segToggle addTarget:self action:@selector(_toggleThinkingSegment:)
                forControlEvents:UIControlEventTouchUpInside];
            NSString *title;
            if (thinkingLive && segIdx == [segments count] - 1) {
                title = @"深度思考中…";
            } else if (segCollapsed) {
                title = [NSString stringWithFormat:@"思考 #%ld · 点击展开 — %lu 字",
                         (long)(segIdx + 1), (unsigned long)trimmed.length];
            } else {
                title = [NSString stringWithFormat:@"思考 #%ld · 点击收起", (long)(segIdx + 1)];
            }
            [segToggle setTitle:title forState:UIControlStateNormal];
            [_thinkingBlock addSubview:segToggle];

            UILabel *segLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            segLabel.numberOfLines = 0;
            segLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
            segLabel.textColor = [iOS6Theme secondaryTextColor];
            segLabel.backgroundColor = [UIColor clearColor];
            segLabel.text = trimmed;
            segLabel.hidden = segCollapsed;
            [_thinkingBlock addSubview:segLabel];
            [segLabel release];

            UIView *segSep = [[UIView alloc] initWithFrame:CGRectZero];
            segSep.backgroundColor = [iOS6Theme hairlineColor];
            segSep.hidden = segCollapsed;
            [_thinkingBlock addSubview:segSep];
            [segSep release];

            NSMutableDictionary *segDict = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                segToggle, @"toggle", segLabel, @"label", segSep, @"sep",
                [NSNumber numberWithBool:segCollapsed], @"collapsed",
                trimmed, @"text", nil];
            [_thinkingSegments addObject:segDict];
            segIdx++;
        }
        // 隐藏旧的单一 toggle/label/sep（v261103-22 之前创建的）
        _thinkingToggle.hidden = YES;
        _thinkingLabel.hidden = YES;
        _thinkingSep.hidden = YES;
    } else {
        // v261103-31: 清空 _thinkingSegments（思考在 content 流里，不需要 _thinkingBlock 卡片）
        if (_thinkingSegments) {
            for (NSDictionary *seg in _thinkingSegments) {
                [[seg objectForKey:@"toggle"] removeFromSuperview];
                [[seg objectForKey:@"label"] removeFromSuperview];
                [[seg objectForKey:@"sep"] removeFromSuperview];
            }
            [_thinkingSegments removeAllObjects];
        }
        _thinkingBlock.hidden = YES;
    }
    } // end else (旧逻辑)

    // === v261025-8: Generated image (生图 result) ===
    // The message carries a local file name; decode off-main and show a
    // big rounded image. content (the prompt) renders as the caption
    // BELOW the image; while the request is in flight content is the
    // "正在生成图片…" placeholder so the bubble reads as a loading state.
    if ([message isImageGenResult] && [[message allGeneratedImageFileNames] count] == 1) {
        NSArray *genFiles = [message allGeneratedImageFileNames];
        NSString *firstFile = [genFiles objectAtIndex:0];
        NSString *absPath = [Message absolutePathForGeneratedImage:firstFile];
        _generatedImageView.hidden = NO;
        _generatedImageView.image = nil;
        _generatedImageView.backgroundColor = [iOS6Theme codeBackgroundColor];
        NSString *loadKey = [NSString stringWithFormat:@"gen_%@_%@", message.messageID ?: @"", firstFile];
        NSString *msgKeyCopy = [NSString stringWithString:_currentMessageKey ?: @""];
        [ChatMessageCell decodeImageWithFile:absPath
                                          key:loadKey
                                      callback:^(UIImage *img) {
            NSString *currentKey = self->_currentMessageKey;
            if (![currentKey isEqualToString:msgKeyCopy] || self->_generatedImageView.hidden) return;
            if (img) {
                self->_generatedImageView.image = img;
                self->_generatedImageView.backgroundColor = [iOS6Theme codeBackgroundColor];
            } else {
                // File missing (e.g. conversation imported from another
                // device) — gray plate instead of a crash.
                self->_generatedImageView.backgroundColor = [iOS6Theme secondaryTextColor];
            }
            [self setNeedsLayout];
        }];
    } else {
        _generatedImageView.hidden = YES;
        _generatedImageView.image = nil;
    }

    // === Images (strip: generated files when >1, plus user images) ===
    for (UIView *v in _imageViews) {
        [v removeFromSuperview];
    }
    [_imageViews removeAllObjects];

    {
        NSArray *genFiles = [message allGeneratedImageFileNames];
        NSArray *userImages = [message.images isKindOfClass:[NSArray class]] ? message.images : nil;
        NSUInteger userImgCount = [userImages count];
        NSUInteger total = AIStripTotalCount(genFiles, userImgCount);
        if (total > 0) {
            [_thumbHairlineUIColor release];
            _thumbHairlineUIColor = [[iOS6Theme hairlineColor] retain];
            UIColor *borderForThumb = _thumbHairlineUIColor;
            NSUInteger borderHash = [borderForThumb hash];
            NSString *msgIDStr = message.messageID ?: @"";
            for (NSUInteger i = 0; i < total; i++) {
                NSUInteger itemIndex = 0;
                NSInteger src = AIStripItemSource(i, genFiles, &itemIndex);
                UIImageView *iv = [[[UIImageView alloc] initWithFrame:CGRectZero] autorelease];
                iv.contentMode = UIViewContentModeScaleAspectFill;
                iv.backgroundColor = [iOS6Theme codeBackgroundColor];
                iv.tag = 9000 + (NSInteger)i;
                iv.userInteractionEnabled = YES;
                UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
                    initWithTarget:self action:@selector(_thumbTapped:)];
                [iv addGestureRecognizer:tap];
                [tap release];
                [_bubble addSubview:iv];
                [_imageViews addObject:iv];

                NSString *srcStr = nil;
                NSString *cacheKey = nil;
                BOOL isFile = NO;
                if (src == 1 && itemIndex < [genFiles count]) {
                    NSString *fileName = [genFiles objectAtIndex:itemIndex];
                    srcStr = [Message absolutePathForGeneratedImage:fileName];
                    isFile = YES;
                    cacheKey = [NSString stringWithFormat:@"genthumb_%@_%lu", fileName, (unsigned long)borderHash];
                } else if (src == 0 && itemIndex < userImgCount) {
                    id raw = [userImages objectAtIndex:itemIndex];
                    if ([raw isKindOfClass:[NSString class]]) {
                        srcStr = (NSString *)raw;
                        isFile = NO;
                        cacheKey = [NSString stringWithFormat:@"%@_%lu_%lu_%lu",
                                    msgIDStr, (unsigned long)itemIndex,
                                    (unsigned long)[srcStr hash], (unsigned long)borderHash];
                    }
                }

                __block UIImageView *capturedIV = [iv retain];
                NSInteger expectedTag = iv.tag;
                __block NSString *capturedMsgID = [msgIDStr copy];
                AIRequestBakedThumbnail(gThumbCache, srcStr, isFile, cacheKey, borderForThumb, ^(UIImage *img) {
                    NSString *currentKey = self->_currentMessageKey;
                    BOOL stale = ![currentKey isEqualToString:capturedMsgID]
                              || capturedIV.tag != expectedTag;
                    if (stale) {
                        [capturedIV release];
                        [capturedMsgID release];
                        return;
                    }
                    if (img) {
                        capturedIV.image = img;
                        capturedIV.backgroundColor = [UIColor clearColor];
                    } else {
                        capturedIV.backgroundColor = [iOS6Theme secondaryTextColor];
                    }
                    [capturedIV release];
                    [capturedMsgID release];
                });
            }
        }
    }
    // v261208-PERF: 仅当这是【另一份】attr 时才真正赋给 UITextView。
    // 身份相同说明文本视图里已经是它了，再赋一次只会让 WebKit 重新装载整篇
    // 文档（主线程 + Web 线程各一次布局）。
    // v261213-DIAG: 这里正是头号嫌疑点 —— iOS5/6 的 attributedText= 会让
    // WebKit 重新装载整篇 HTML 文档。打点测它的耗时；开关 kDiagNoRichText
    // 打开时改用纯 text=（不走富文本），若卡顿消失即可锁定富文本装载为根因。
    BOOL diagTiming = DiagOn(kDiagTiming) && _message.isUser;
    BOOL diagSkipRich = DiagOn(kDiagNoRichText) && _message.isUser;
    NSTimeInterval diagRichT0 = diagTiming ? [NSDate timeIntervalSinceReferenceDate] : 0;
    if (diagSkipRich) {
        if (_renderedAttr) {
            NSString *plain = [_renderedAttr string];
            if (![_textView.text isEqualToString:plain]) _textView.text = plain;
        }
        [_appliedAttrRef release];
        _appliedAttrRef = nil;
    } else if (!(_appliedAttrRef != nil && _appliedAttrRef == _renderedAttr)) {
        [_appliedAttrRef release];
        _appliedAttrRef = [_renderedAttr retain];
        _textView.attributedText = _renderedAttr;
    }
    if (diagTiming) {
        NSTimeInterval cost = ([NSDate timeIntervalSinceReferenceDate] - diagRichT0) * 1000.0;
        [[Logger sharedLogger] warn:[NSString stringWithFormat:
            @"[DIAG]   attrLoad %@=%.1fms", diagSkipRich ? @"plain" : @"rich", cost]];
    }
    [self setNeedsLayout];
}

- (void)_genImageTapped
{
    // v261025-8: open the full-screen viewer via the delegate.
    if (_delegate && [_delegate respondsToSelector:
            @selector(chatCellDidTapGeneratedImage:message:)]) {
        [_delegate chatCellDidTapGeneratedImage:self message:_message];
    }
}

- (void)_thumbTapped:(UITapGestureRecognizer *)gr
{
    UIView *v = gr.view;
    if (!v || !_message) return;
    NSInteger tag = v.tag;
    if (tag < 9000) return;
    NSUInteger stripIndex = (NSUInteger)(tag - 9000);
    NSArray *genFiles = [_message allGeneratedImageFileNames];
    NSUInteger itemIndex = 0;
    NSInteger source = AIStripItemSource(stripIndex, genFiles, &itemIndex);
    if (_delegate && [_delegate respondsToSelector:
            @selector(chatCell:didTapImageAtIndex:source:)]) {
        [_delegate chatCell:self didTapImageAtIndex:itemIndex source:source];
    }
}

#pragma mark - UITextViewDelegate

- (BOOL)textView:(UITextView *)textView shouldInteractWithURL:(NSURL *)URL inRange:(NSRange)characterRange
{
    if (!URL) return NO;
    NSString *scheme = [[URL scheme] lowercaseString];
    if ([scheme isEqualToString:@"aichat-img"]) {
        NSString *imgURL = AIImageURLFromLink(URL);
        if (imgURL.length > 0 && _delegate && [_delegate respondsToSelector:
                @selector(chatCell:didTapRemoteImageURL:)]) {
            [_delegate chatCell:self didTapRemoteImageURL:imgURL];
        }
        return NO;
    }
    return YES;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    if (!_message) return;
    // v261024-19: NO @try — _layoutInternal does its own nil-guards.
    [self _layoutInternal];
}

- (void)_layoutInternal
{
    BOOL isAI = !_message.isUser;  // v261025-32: Option ②
    NSString *currentContent = [Message displayedContentForMessage:_message];
    BOOL isErrorBubble = isAI && [currentContent hasPrefix:@"⚠️"];
    BOOL useBubble = _message.isUser || isErrorBubble;  // v261025-33
    CGFloat pad = useBubble ? 8.0f : 0;               // bubble msgs have pad
    CGFloat bubbleInnerHPad = 10.0f;
    CGFloat bubbleInnerVPad = useBubble ? 5.0f : 4.0f;
    CGFloat verticalPad = 3.0f;
    CGFloat maxBubbleWidth = useBubble ? (self.bounds.size.width - 2 * pad)
                                       : self.bounds.size.width;
    // v261129-UI: 气泡上限按屏宽自适应（iPad 用户 480 / AI 600 居中）
    if (useBubble) {
        maxBubbleWidth = MIN(maxBubbleWidth,
            [ChatMessageCell userBubbleMaxWidthForOuterWidth:self.bounds.size.width]);
    } else {
        maxBubbleWidth = MIN(maxBubbleWidth,
            [ChatMessageCell contentMaxWidthForOuterWidth:self.bounds.size.width]);
    }
    // iPad 内容区居中偏移（用户靠右/AI 靠左都基于这个内容框）
    CGFloat contentOriginX = (self.bounds.size.width -
        [ChatMessageCell contentMaxWidthForOuterWidth:self.bounds.size.width]) / 2.0f;
    if (contentOriginX < 0) contentOriginX = 0;

    CGFloat availTextWidth = useBubble
        ? [ChatMessageCell unifiedTextWidthForOuterWidth:self.bounds.size.width]
        : [ChatMessageCell aiTextWidthForOuterWidth:self.bounds.size.width];
    if (availTextWidth < 60) availTextWidth = 60;

    // === Thinking block sizing ===
    CGFloat thinkingH = 0;
    if (!_thinkingBlock.hidden) {
        // v261103-22: 多段思考卡片垂直堆叠布局
        if (_thinkingSegments && [_thinkingSegments count] > 0) {
            CGFloat yPos = 3;
            CGFloat thinkingToggleH = 22;
            for (NSInteger i = 0; i < (NSInteger)[_thinkingSegments count]; i++) {
                NSDictionary *seg = [_thinkingSegments objectAtIndex:i];
                UIButton *toggle = [seg objectForKey:@"toggle"];
                UILabel *label = [seg objectForKey:@"label"];
                UIView *sep = [seg objectForKey:@"sep"];
                BOOL collapsed = [[seg objectForKey:@"collapsed"] boolValue];
                toggle.frame = CGRectMake(4, yPos, availTextWidth, thinkingToggleH);
                yPos += thinkingToggleH;
                CGFloat labelH = 0;
                if (!collapsed && label.text.length > 0) {
                    NSAttributedString *attr = [[[NSAttributedString alloc]
                        initWithString:label.text
                            attributes:@{NSFontAttributeName: label.font}] autorelease];
                    CGSize sz = [attr boundingRectWithSize:CGSizeMake(availTextWidth - 4, CGFLOAT_MAX)
                                                   options:(NSStringDrawingUsesLineFragmentOrigin |
                                                            NSStringDrawingUsesFontLeading)
                                                   context:nil].size;
                    labelH = ceilf(sz.height) + 6;
                }
                sep.frame = CGRectMake(6, yPos, availTextWidth - 12, 1);
                label.frame = CGRectMake(6, yPos + 2, availTextWidth - 4, labelH);
                yPos += labelH + 4;
            }
            thinkingH = yPos + 3;
        } else {
            // 旧逻辑（单卡片）— 兼容回退
            CGFloat thinkingToggleH = 22;
            CGFloat thinkingLabelH = 0;
            if (!_thinkingLabel.hidden && _thinkingLabel.text.length > 0) {
                NSAttributedString *thinkAttr = [[[NSAttributedString alloc]
                    initWithString:_thinkingLabel.text
                        attributes:@{NSFontAttributeName: _thinkingLabel.font}] autorelease];
                CGSize thinkSize = [thinkAttr
                    boundingRectWithSize:CGSizeMake(availTextWidth - 4, CGFLOAT_MAX)
                                  options:(NSStringDrawingUsesLineFragmentOrigin |
                                           NSStringDrawingUsesFontLeading)
                                  context:nil].size;
                thinkingLabelH = ceilf(thinkSize.height) + 6;
            }
            thinkingH = thinkingToggleH + thinkingLabelH + 6;
            _thinkingToggle.frame = CGRectMake(4, 3, availTextWidth, thinkingToggleH);
            _thinkingLabel.frame = CGRectMake(6, thinkingToggleH + 2, availTextWidth - 4, thinkingLabelH);
            _thinkingSep.frame = CGRectMake(6, thinkingToggleH, availTextWidth - 12, 1);
        }
    }

    // === Main text sizing ===
    // v261103-40: _textView 隐藏时（穿插布局），textRect 高度 0
    // v261202: 纯图片消息（无可见文字）textRect 保持 0 —— 与 heightForMessage
    // 的空 attr 行为一致，消除图片消息上方"文字坑"空白。
    CGRect textRect = CGRectZero;
    BOOL hasVisibleText = (_renderedAttr && !_textView.hidden && _renderedAttr.length > 0);
    if (hasVisibleText) {
        CGFloat measuredH = (!useBubble)
            ? [ChatMessageCell measuredTextHeightForMessage:_message width:availTextWidth] : -1;
        if (measuredH >= 0) {
            textRect.size.height = measuredH;
        } else {
            textRect = [_renderedAttr boundingRectWithSize:CGSizeMake(availTextWidth, CGFLOAT_MAX)
                                                    options:(NSStringDrawingUsesLineFragmentOrigin |
                                                             NSStringDrawingUsesFontLeading)
                                                    context:nil];
        }
    }
    // v261202: 只有真正有文字时才兜底最小行高；纯图片消息不兜底。
    if (hasVisibleText && textRect.size.height < 20) textRect.size.height = 20;

    // === Image strip sizing (if images present) ===
    CGFloat imagesH = 0;
    NSUInteger imgCount = [_imageViews count];
    CGFloat stripAvailW = [ChatMessageCell _stripAvailWidthForOuterWidth:self.bounds.size.width useBubble:useBubble];
    CGSize stripSize = AIStripSizeForCount(imgCount, stripAvailW);
    if (imgCount > 0) {
        imagesH = stripSize.height;
    }

    // === v261025-8: generated image sizing ===
    // Big square preview only when there is exactly ONE generated file;
    // multiple generated files render in the thumbnail strip instead.
    CGFloat genImgH = 0;
    NSArray *genFilesForLayout = [_message allGeneratedImageFileNames];
    BOOL isGenImage = ([genFilesForLayout count] == 1);
    if (isGenImage) {
        CGFloat gimgW = [ChatMessageCell genImageDisplayWidthForOuterWidth:self.bounds.size.width];
        genImgH = gimgW;
    }

    BOOL thinkingLive = [ChatMessageCell _isThinkingLive:_message];
    // v261129-UI: 尾巴 6→11pt，与 iOS6Theme 模板 + _coreBubbleHeight 同步。
    // error bubble 虽 useBubble=YES 但 tailSize=(0,0) 无尾，不算尾巴高度。
    CGFloat tailHeight = (useBubble && !isErrorBubble) ? 11.0f : 0;
    // v261102-1: AI safety 8→24. boundingRectWithSize regularly UNDERESTIMATES
    // the real UITextView layout by one line (~17pt for a 15pt font). The old
    // 8pt slack was entirely consumed by the (4,4,4,4) textContainerInset
    // → any underestimate clipped the last line. 24pt leaves 16pt of headroom
    // past the inset, comfortably absorbing a 1-line drift.
    // v261103-38: safety 20/24 → 32/36 — 用户报最后一行被遮，boundingRectWithSize
    // 低估超过 20pt 时仍遮。32/36 多吸收一行（~17pt）。
    // v261103-40: 32/36 太大导致生成后大空白，回退到 26/30（折中）
    // v261103-42: _textView.hidden（穿插布局）时 safety/insetV=0，避免大空白
    // v261112: bubbleHeight 用共享核心计算，但在 inlineSectionsH 之后（下方）
    CGFloat bubbleWidth;
    if (!useBubble) {
        // v261202-4: AI 面板宽度改用居中内容区宽度（iPad 600 / iPhone 全宽），
        // 旧代码用 self.bounds.size.width 全宽：iPad 上 bubbleX=contentOriginX
        // (竖84/横212) 加上全宽 → 右侧溢出屏幕被裁；同时 contentW=全宽-12 与
        // 按 availTextWidth(~570) 测量的文字不匹配 → 右侧半屏空隙（用户抱怨）。
        bubbleWidth = [ChatMessageCell contentMaxWidthForOuterWidth:self.bounds.size.width];
    } else if (isGenImage) {
        bubbleWidth = maxBubbleWidth;
    } else if (thinkingLive) {
        bubbleWidth = maxBubbleWidth;
    } else {
        // v261103-52: +38→+28（左右 padding 10→5，减少文字后面空白）
        bubbleWidth = MAX(textRect.size.width + 28, 60);
        // v261202: 图片消息——气泡宽度必须容纳横排缩略图，否则 90pt 图片
        // 溢出 60pt 气泡被屏幕裁切（用户图一病根）。图片条带宽 =
        // imgCount*90 + (imgCount-1)*6，加左右 padding。
        if (imgCount > 0) {
            CGFloat imgStripW = stripSize.width;
            bubbleWidth = MAX(bubbleWidth, imgStripW + 12.0f);
        }
        bubbleWidth = MIN(bubbleWidth, maxBubbleWidth);
    }
    // v261103-33: 如果有穿插思考卡片，加 sections 高度
    // v261103-46: inlineSectionsH 计算要区分 text/thinking 类型
    // 原来不区分 → 文字段被当思考卡片处理，多算 toggleH(22pt) +
    // 用 thinkFont(12pt) 算高度（实际用 baseFont 15pt）→ cell 高度
    // 比内容大 → 大空白
    CGFloat inlineSectionsH = 0;
    if (_inlineSections && [_inlineSections count] > 0) {
        CGFloat toggleH = 22;
        // v261211（"下面一大空"直接根因）：sections 里文字段/思考正文实际是
        // 按 contentW-4 / contentW-8 画的（contentW = bubbleWidth-12），这里
        // 却用 availTextWidth(=contentW-42) 量 —— 同一段文字在测量里窄 38pt、
        // 行数偏多，气泡被撑高，多出来的就是底部那一大块空白。统一到 contentW。
        CGFloat secW = bubbleWidth - (useBubble ? 8.0f : 12.0f);
        if (secW < 60.0f) secW = 60.0f;
        for (NSInteger i = 0; i < (NSInteger)[_inlineSections count]; i++) {
            NSDictionary *sec = [_inlineSections objectAtIndex:i];
            NSString *type = [sec objectForKey:@"type"];
            if ([type isEqualToString:@"text"]) {
                // 文字段 — 用 label.attributedText 算高度，不加 toggleH
                UILabel *textLabel = [sec objectForKey:@"label"];
                NSAttributedString *textAttr = textLabel.attributedText;
                if (textAttr && textAttr.length > 0) {
                    // 与堆叠循环同一个函数，保证「气泡里的段高」=「画出来的段高」
                    CGFloat th = [ChatMessageCell _textSectionHeightForAttr:textAttr
                                                                      width:secW - 4.0f];
                    inlineSectionsH += th + 4.0f;
                }
            } else if ([type isEqualToString:@"scroll"]) {
                // v261208-UI: 横滑卡片 — 高度建视图时已算好存入 sec，直接取（同源）。
                CGFloat ch = [[sec objectForKey:@"height"] floatValue];
                inlineSectionsH += ch + 4;
            } else {
                // thinking 卡片
                BOOL collapsed = [[sec objectForKey:@"collapsed"] boolValue];
                CGFloat cardH = toggleH + 4;
                if (!collapsed) {
                    NSString *thinkText = [sec objectForKey:@"content"];
                    if (thinkText.length > 0) {
                        UIFont *thinkFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
                        NSAttributedString *attr = [[[NSAttributedString alloc]
                            initWithString:thinkText
                                attributes:@{NSFontAttributeName: thinkFont}] autorelease];
                        CGSize sz = [attr boundingRectWithSize:CGSizeMake(secW - 8.0f, CGFLOAT_MAX)
                                                       options:(NSStringDrawingUsesLineFragmentOrigin |
                                                                NSStringDrawingUsesFontLeading)
                                                       context:nil].size;
                        cardH += ceilf(sz.height) + 6 + 4;
                    }
                }
                inlineSectionsH += cardH + 4;
            }
        }
    }
    // v261112: 用共享核心计算（消除重复代码，和 heightForMessage 一致）
    // v261202: 纯图片消息（无可见文字）也按 textHidden 处理，归零文字坑余量
    // v261204: AI 面板顶部头像铭牌高度计入测量（与 heightForMessage 同源）
    CGFloat headerH = (isAI && !useBubble) ? kAvatarHeaderH : 0;
    CGFloat bubbleHeight = [ChatMessageCell _coreBubbleHeightWithTextHeight:textRect.size.height
                                                               textHidden:(_textView.hidden || !hasVisibleText)
                                                                useBubble:useBubble
                                                                 headerH:headerH]
                          + thinkingH + imagesH + genImgH + inlineSectionsH;
    // bubbleHeight 已在上方用 _coreBubbleHeightWithTextHeight 算（v261112 重构）
    if (bubbleHeight < 40) bubbleHeight = 40;

    CGFloat bubbleX;
    if (!useBubble) {
        // v261129-UI: AI 气泡基于居中内容区（iPad 600 居中 / iPhone 0）
        bubbleX = contentOriginX;
    } else if (_message.isUser) {
        // 靠右基于内容区右边界
        CGFloat contentRight = contentOriginX +
            [ChatMessageCell contentMaxWidthForOuterWidth:self.bounds.size.width];
        bubbleX = contentRight - bubbleWidth - pad;
    } else if (isErrorBubble) {
        bubbleX = (self.bounds.size.width - bubbleWidth) / 2.0f;
        if (bubbleX < pad) bubbleX = pad;
    } else {
        bubbleX = contentOriginX + pad;
    }
    CGFloat bubbleY = verticalPad;
    CGRect bubbleRect = CGRectMake(bubbleX, bubbleY, bubbleWidth, bubbleHeight);
    _bubble.frame = bubbleRect;

    // v261025-33: content offset — bubble msgs start at x=4,
    // non-bubble AI starts at x=8 (left margin).
    CGFloat contentX = useBubble ? 4 : 8;
    CGFloat contentW = useBubble ? (bubbleWidth - 8) : (bubbleWidth - 12);

    // v261205: AI 面板顶部铭牌头像 —— 占据 headerH，文字内容整体下移。
    // 用户气泡/错误气泡不显示头像（headerH=0），yOffset 保持 4 不变。
    BOOL showAvatar = (isAI && !useBubble);
    _avatarPlate.hidden = !showAvatar;
    _avatarNameLabel.hidden = !showAvatar;
    if (!showAvatar) _timeLabel.hidden = YES;  // v261205: cell 复用时复位
    if (showAvatar) {
        CGFloat plateSide = headerH - 6.0f;  // 28pt 铭牌
        CGFloat plateX = contentX + 2.0f;
        CGFloat plateY = 5.0f;
        _avatarPlate.frame = CGRectMake(plateX, plateY, plateSide, plateSide);
        UIImage *plate = [IconDrawing avatarPlateImageForAI:YES
                                                       size:CGSizeMake(plateSide, plateSide)
                                                       flat:[iOS6Theme isFlatUI]];
        if (_avatarPlate.image != plate) _avatarPlate.image = plate;
        _avatarNameLabel.frame = CGRectMake(plateX + plateSide + 6.0f,
                                            plateY + (plateSide - 16.0f) / 2.0f,
                                            40.0f, 16.0f);
        // 时间放 header 右侧（弱显示）
        _timeLabel.hidden = NO;
        // v261208-PERF: 时间字符串按 messageID 记忆。_layoutInternal 每次
        // 布局都会跑到这里（cell 复用、流式长高、旋转、展开思考都会重排），
        // 旧代码每次都重新走一遍 NSDateFormatter（formatter 解析 + 分配字符串）。
        // 同一个消息的时间永远不变，命中缓存后只剩一次字符串比较。
        NSString *timeID = _message.messageID;
        BOOL timeCacheValid = (_timeTextCacheValue != nil) &&
            (timeID != nil) &&
            ((_timeTextCacheID == timeID) || [_timeTextCacheID isEqualToString:timeID]);
        if (!timeCacheValid) {
            // 先把新值 copy 出来再释放旧值 —— 避免 messageID 指针恰好相同时
            // 先 release 后 copy 造成悬空读取。
            NSString *newID = [timeID copy];
            NSString *newVal = [[ChatMessageCell _timeStringForMessage:_message] copy];
            [_timeTextCacheID release];
            _timeTextCacheID = newID;
            [_timeTextCacheValue release];
            _timeTextCacheValue = newVal;
        }
        if (_timeTextCacheValue &&
            !(_timeLabel.text && [_timeLabel.text isEqualToString:_timeTextCacheValue])) {
            _timeLabel.text = _timeTextCacheValue;
        }
        _timeLabel.frame = CGRectMake(plateX + contentW - 56.0f,
                                      plateY + (plateSide - 16.0f) / 2.0f,
                                      54.0f, 16.0f);
    }

    // Place thinking block at top of bubble.
    // v261205: AI 面板内容从头像 header 之下开始（同源：headerH 已计入 bubbleHeight）。
    CGFloat yOffset = 4.0f + (showAvatar ? headerH : 0.0f);
    if (!_sectionsContainer.hidden) {
        // v261103-40: 穿插布局 — 遍历 _inlineSections 按 type 堆叠
        // type=text: UILabel 文字段
        // type=thinking: 可折叠思考卡片
        CGFloat sectionY = 0;
        CGFloat toggleH = 22;
        for (NSInteger i = 0; i < (NSInteger)[_inlineSections count]; i++) {
            NSDictionary *sec = [_inlineSections objectAtIndex:i];
            NSString *type = [sec objectForKey:@"type"];
            
            if ([type isEqualToString:@"text"]) {
                // 文字段 UILabel
                UILabel *textLabel = [sec objectForKey:@"label"];
                NSAttributedString *textAttr = textLabel.attributedText;
                if (textAttr && textAttr.length > 0) {
                    // v261211: 与行高测量同一个函数（宽度 contentW-4），保证
                    // 「画出来的段高」= 「量出来的段高」。
                    CGFloat textH = [ChatMessageCell _textSectionHeightForAttr:textAttr
                                                                        width:contentW - 4];
                    textLabel.frame = CGRectMake(2, sectionY, contentW - 4, textH);
                    sectionY += textH + 4;
                }
            } else if ([type isEqualToString:@"scroll"]) {
                // v261208-UI: 横滑卡片 — 视口宽=内容宽，高度取建视图时的值。
                UIScrollView *scroll = [sec objectForKey:@"view"];
                CGFloat ch = [[sec objectForKey:@"height"] floatValue];
                scroll.frame = CGRectMake(2, sectionY, contentW - 4, ch);
                sectionY += ch + 4;
            } else {
                // thinking 卡片
                UIView *cardView = [sec objectForKey:@"view"];
                UIButton *toggle = [sec objectForKey:@"toggle"];
                UILabel *label = [sec objectForKey:@"label"];
                UIView *sepView = [sec objectForKey:@"sep"];
                BOOL collapsed = [[sec objectForKey:@"collapsed"] boolValue];

                toggle.frame = CGRectMake(2, 2, contentW - 4, toggleH);
                CGFloat cardH = toggleH + 4;

                if (!collapsed) {
                    NSString *thinkText = [sec objectForKey:@"content"];
                    if (thinkText.length > 0) {
                        NSAttributedString *attr = [[[NSAttributedString alloc]
                            initWithString:thinkText
                                attributes:@{NSFontAttributeName: label.font}] autorelease];
                        CGSize sz = [attr boundingRectWithSize:CGSizeMake(contentW - 8, CGFLOAT_MAX)
                                                       options:(NSStringDrawingUsesLineFragmentOrigin |
                                                                NSStringDrawingUsesFontLeading)
                                                       context:nil].size;
                        CGFloat labelH = ceilf(sz.height) + 6;
                        label.frame = CGRectMake(6, toggleH + 2, contentW - 8, labelH);
                        sepView.frame = CGRectMake(6, toggleH, contentW - 12, 1);
                        cardH += labelH + 4;
                    }
                }

                cardView.frame = CGRectMake(0, sectionY, contentW, cardH);
                sectionY += cardH + 4;
            }
        }

        CGFloat sectionsH = sectionY;
        _sectionsContainer.frame = CGRectMake(contentX, yOffset, contentW, sectionsH);
        yOffset += sectionsH + 4;
    } else if (!_thinkingBlock.hidden) {
        _thinkingBlock.frame = CGRectMake(contentX, yOffset, contentW, thinkingH);
        yOffset += thinkingH + 4;
    }
    // Text view below thinking block. Leave room for the tail at the bottom
    // (tailHeight + 4px safety) so text isn't clipped.
    // v261025-8: on 生图 messages the image sits at the top of the bubble
    // and the caption (prompt) flows below it.
    if (isGenImage) {
        // v261202-4: 渲染宽度与测量同源（genImageDisplayWidthForOuterWidth），
        // 旧代码 isAI 分支 MIN(contentW,272)=272 与测量 592 不符。
        CGFloat genImgW = [ChatMessageCell genImageDisplayWidthForOuterWidth:self.bounds.size.width];
        _generatedImageView.frame = CGRectMake(contentX, yOffset,
                                                genImgW, genImgH);
        yOffset += genImgH + 6;
    } else {
        _generatedImageView.hidden = YES;
    }
    // v261025-33: text height = bubbleHeight - consumed - bottom reserve.
    // insetV is already added to bubbleHeight (matches heightForMessage),
    // so the text frame now includes room for the textContainerInset.
    // v261103-42: _textView.hidden 时不占空间（textH=0）
    CGFloat bottomReserve = useBubble ? (tailHeight + 4) : 4;
    CGFloat textH = 0;
    // v261202: 纯图片消息不占文字高度，消除上方空白
    if (!_textView.hidden && hasVisibleText) {
        textH = bubbleHeight - yOffset - imagesH - bottomReserve;
        if (textH < 20) textH = 20;
    }
    // v261202-3 文字垂直定位修复：
    // 旧实现把 _textView.frame 高度设为"气泡剩余空间"(textH)，而 textH 因
    // safety(26/30)+insetV 预留比文字实际高 40+pt，文字贴 textView 顶部 →
    // 视觉"偏上"；有尾巴/图片时预留又变，位置飘忽"偏下"。
    // 修复：把 frame 贴合文字实际高度(naturalH)并把多余空间平分到上下 →
    // 文字在气泡内垂直居中。只改 frame.origin.y / frame.size.height，
    // 不改 textRect/高度测量（测量走独立 boundingRect），零测量风险。
    // naturalH = 文字实际高 + textContainerInset(上7下7) + 4pt 安全余量，
    // 确保不裁最后一行；slack<=0 时保持原 frame（宁可偏上也不裁字）。
    CGFloat textFrameY = yOffset;
    CGFloat textFrameH = textH;
    if (!_textView.hidden && hasVisibleText) {
        // v261207-B82（笔记13.37 待办A 根治）：旧代码把下移硬编码上限 3pt，
        // 而 AI 气泡 safety 预留 30pt —— 富余再多文字也贴顶（"偏上"）；富余
        // 随流式内容/块结构波动时 3pt 时有时无，位置飘忽（"偏下"），方向不定。
        // 这是"低级错误"：居中没有真正按富余空间算。
        // 修复：把富余 slack 平分到上下真正居中。绝不缩小 textFrameH（保留
        // safety，末行永不裁）——下移 slack/2 后底部仍有 7+slack/2 ≥ 7pt 余量，
        // 安全。设 16pt 上限防止带图消息位置飘移过大；slack<=0 保持 yOffset。
        // 注：textContainerInset 上下均为 7（与 useBubble 无关，见 init）。
        CGFloat minNeeded = textRect.size.height + 14.0f;
        CGFloat slack = textH - minNeeded;
        if (slack > 2.0f) {
            textFrameY = yOffset + MIN(16.0f, floorf(slack / 2.0f));
        }
    }
    _textView.frame = CGRectMake(contentX, textFrameY, contentW, textFrameH);

    // Images: multi-row 3-column strip right below the text (or above bottom edge).
    if (imgCount > 0) {
        CGFloat imgY = (hasVisibleText && !_textView.hidden)
            ? textFrameY + textRect.size.height + 14.0f + 6.0f
            : bubbleHeight - imagesH - 4.0f;
        if (imgY + imagesH > bubbleHeight - 4.0f) imgY = bubbleHeight - imagesH - 4.0f;
        CGFloat stripOriginX = contentX;
        for (NSUInteger i = 0; i < imgCount; i++) {
            UIView *iv = [_imageViews objectAtIndex:i];
            CGRect r = AIStripRectForIndex(i, imgCount, stripAvailW);
            iv.frame = CGRectMake(stripOriginX + r.origin.x, imgY + r.origin.y,
                                  r.size.width, r.size.height);
            iv.hidden = NO;
        }
    }

    // === Action buttons (regenerate + copy) — AI assistant only ===
    // v261025-6: layout now includes the variant pager (‹ 1/N ›) on the
    // right side, and the edit button on user cells.
    BOOL showAIButtons = !_message.isUser
                         && [Message displayedContentForMessage:_message].length > 0;
    BOOL showUserEditButton = _message.isUser
                              && _message.content.length > 0;
    BOOL showVariantPager = !_message.isUser
                            && [_message.variants isKindOfClass:[NSArray class]]
                            && [_message.variants count] > 0;
    _regenerateButton.hidden = !showAIButtons;
    _clipboardButton.hidden = !showAIButtons;
    _editButton.hidden = !showUserEditButton;
    _variantPrevButton.hidden = !showVariantPager;
    _variantNextButton.hidden = !showVariantPager;
    _variantIndexLabel.hidden = !showVariantPager;
    if (showVariantPager) {
        // "1/N" — currentVariantIndex = -1 means "the live (latest) variant",
        // displayed as N+1 out of N+1. Otherwise index+1 out of (variants.count + 1).
        NSInteger total = (NSInteger)[_message.variants count] + 1;
        NSInteger cur = (_message.currentVariantIndex < 0)
                        ? total
                        : (_message.currentVariantIndex + 1);
        _variantIndexLabel.text = [NSString stringWithFormat:@"%ld/%ld",
                                    (long)cur, (long)total];
    }
    if (showAIButtons) {
        CGFloat btnY = bubbleY + bubbleHeight + 2;
        CGFloat btnW = 36, btnH = 24, btnGap = 4;
        // Left-align buttons under the bubble.
        CGFloat regenX = bubbleX;
        _regenerateButton.frame = CGRectMake(regenX, btnY, btnW, btnH);
        _clipboardButton.frame = CGRectMake(regenX + btnW + btnGap, btnY, btnW, btnH);
        // v261025-6: variant pager to the right of clipboard button.
        if (showVariantPager) {
            CGFloat pagerX = regenX + 2 * (btnW + btnGap);
            CGFloat arrowW = 28, labelW = 50;
            _variantPrevButton.frame = CGRectMake(pagerX, btnY, arrowW, btnH);
            _variantIndexLabel.frame = CGRectMake(pagerX + arrowW + 2, btnY, labelW, btnH);
            _variantNextButton.frame = CGRectMake(pagerX + arrowW + labelW + 4, btnY, arrowW, btnH);
        }
    }
    if (showUserEditButton) {
        // v261025-6: edit button on the right side of the user bubble
        // (mirrors how iOS Messages shows a "..." on the user's bubble).
        CGFloat btnY = bubbleY + bubbleHeight + 2;
        CGFloat btnW = 36, btnH = 24;
        // For user messages, bubbleX is on the right; place edit button
        // under the bubble's left edge (so it doesn't run off-screen).
        CGFloat editX = bubbleX;
        _editButton.frame = CGRectMake(editX, btnY, btnW, btnH);
    }
}

+ (CGFloat)heightForMessage:(Message *)message width:(CGFloat)width
{
    // v261024-19: NO @try — internal func does its own checks.
    if (!message) return 60;
    BOOL streaming = [ChatMessageCell isMessageStreaming:message.messageID];
    NSUInteger imagesCount = message.images ? [message.images count] : 0;
    NSArray *genFiles = [message allGeneratedImageFileNames];
    NSUInteger genCount = [genFiles count];
    NSUInteger genFirstHash = genCount > 0 ? [[genFiles objectAtIndex:0] hash] : 0;
    if (streaming) {
        @synchronized(self) {
            if (gLastHeightMessage == message && width == gLastHeightWidth &&
                message.content == gLastHeightContent &&
                message.thinking == gLastHeightThinking &&
                imagesCount == gLastHeightImages &&
                message.currentVariantIndex == gLastHeightVariant &&
                message.generatedImagePath.length == gLastHeightGenPathLen &&
                genCount == gLastHeightGenCount &&
                genFirstHash == gLastHeightGenFirstHash) {
                return gLastHeightValue;
            }
        }
    }
    CGFloat height = [self _heightForMessageInternal:message width:width];
    if (streaming) {
        @synchronized(self) {
            [gLastHeightMessage release];
            [gLastHeightContent release];
            [gLastHeightThinking release];
            gLastHeightMessage = [message retain];
            gLastHeightContent = [message.content retain];
            gLastHeightThinking = [message.thinking retain];
            gLastHeightWidth = width;
            gLastHeightValue = height;
            gLastHeightImages = imagesCount;
            gLastHeightVariant = message.currentVariantIndex;
            gLastHeightGenPathLen = message.generatedImagePath.length;
            gLastHeightGenCount = genCount;
            gLastHeightGenFirstHash = genFirstHash;
        }
    }
    return height;
}

// Reuse the text measurement from the row-height pass during layout.
// Returns -1 when no matching streaming measurement is available.
+ (CGFloat)measuredTextHeightForMessage:(Message *)message width:(CGFloat)width
{
    if (!message) return -1;
    @synchronized(self) {
        if (gLastHeightMessage == message && width == gLastHeightWidth &&
            message.content == gLastHeightContent &&
            message.thinking == gLastHeightThinking &&
            [ChatMessageCell isMessageStreaming:message.messageID] &&
            gLastHeightTextReusable) {
            return gLastHeightTextHeight;
        }
    }
    return -1;
}

/**
 * v261112: 共享 bubbleHeight 核心计算 — 消除 heightForMessage 和
 * _layoutInternal 的重复代码（屎山根因：改一处忘改另一处 → 高度不一致）。
 * 只算 textHeight + insetV + vPad*2 + tailH + safety。
 * 各调用方自己加 thinkingH/imagesH/inlineThinkH 等额外高度。
 *
 * 改 safety/insetV/vPad/tailH 只改这里一处，两处自动同步。
 */
// v261204: AI 面板顶部铭牌头像 header 高度 —— 定义已上移至文件顶部。

+ (CGFloat)_coreBubbleHeightWithTextHeight:(CGFloat)textHeight
                                textHidden:(BOOL)hidden
                                 useBubble:(BOOL)useBubble
                                  headerH:(CGFloat)headerH
{
    CGFloat insetV = hidden ? 0 : (useBubble ? 14 : 8);
    // v261129-UI: tailH 6→11 —— 与渲染模板 + _layoutInternal 同步，防尾巴裁切
    CGFloat tailH = useBubble ? 11 : 0;
    CGFloat vPad = useBubble ? 5 : 4;
    // v261205 FIX: 用户气泡（useBubble=YES = 用户消息/错误卡）是纯文本，
    // boundingRectWithSize 测量准确，不需要 AI 富文本那套 26pt 防裁切预留。
    // 旧值 26pt 让用户气泡底部白留约一行（insetV14+tail11+vPad10+safety26），
    // 真机可见"用户气泡下面多出约一行空白"。降到 8pt，配合 textContainerInset
    // 上下各 7pt 仍有 15pt 缓冲，不裁末行。AI 面板(useBubble=NO)保持 30pt
    // 防御值不动（复杂 markdown/emoji 需要）。两处共用本函数，天然同源。
    CGFloat safety = hidden ? 0 : (useBubble ? 8 : 30);
    return textHeight + insetV + 2 * vPad + tailH + safety + headerH;
}

// v261211（反馈 2026.12.10 22:55 第 2/3 条：AI 回复下面一大空 + 截断）：
// sections 布局高度必须与 _layoutInternal 的堆叠循环逐段同源。
// 旧实现有三个不同源点：
//   ① 文字段按 aiTextWidth(contentW-42) 量，布局按 contentW-4 画 —— 测量窄
//      38pt → 行数偏多 → 气泡比实际内容高出一大截（"下面一大空"）；
//   ② 文字段用 MarkdownParser 重新解析原文量高，布局却用已渲染 attributed
//      串切片 —— 同一段 markdown 重解析行数可能不同；
//   ③ 横滑卡片只加卡片高、漏掉布局每段 +4 的间隙。
// 现在统一走「切已渲染串 → 同一宽度量 → 每段 +4」，且卡片行数取自
// MarkdownParser scrollCardDisplayLinesForType:（与 cell 建视图同一来源）。
+ (CGFloat)_textSectionHeightForAttr:(NSAttributedString *)a width:(CGFloat)w
{
    if (!a || a.length == 0) return 0;
    if (w < 20.0f) w = 20.0f;
    CGSize sz = [a boundingRectWithSize:CGSizeMake(w, CGFLOAT_MAX)
                                options:(NSStringDrawingUsesLineFragmentOrigin |
                                         NSStringDrawingUsesFontLeading)
                                context:nil].size;
    return ceilf(sz.height) + 4.0f;
}

+ (CGFloat)_scrollCardHeightForCard:(NSDictionary *)card
{
    if (!card) return 0;
    NSArray *disp = [MarkdownParser scrollCardDisplayLinesForType:[card objectForKey:@"type"]
                                                             rows:[card objectForKey:@"lines"]];
    NSUInteger rows = [disp count];
    if (rows < 1) return 0;
    return rows * kScrollCardRowH + kScrollCardPad * 2;
}

+ (BOOL)hasClosedThinkingMarkers:(NSString *)s
{
    if (!s) return NO;
    NSString *tag = @"\x00THINK\x00";
    NSString *endTag = @"\x00END\x00";
    if ([s rangeOfString:tag].location == NSNotFound) return NO;
    NSUInteger tl = [tag length], el = [endTag length];
    NSUInteger pos = 0, thinkCount = 0, endCount = 0, len = [s length];
    while (pos < len) {
        NSRange r = [s rangeOfString:tag options:0 range:NSMakeRange(pos, len - pos)];
        if (r.location == NSNotFound) break;
        thinkCount++;
        pos = NSMaxRange(r);
    }
    pos = 0;
    while (pos < len) {
        NSRange r = [s rangeOfString:endTag options:0 range:NSMakeRange(pos, len - pos)];
        if (r.location == NSNotFound) break;
        endCount++;
        pos = NSMaxRange(r);
    }
    (void)tl; (void)el;
    return (thinkCount > 0 && thinkCount == endCount);
}

// 返回 NO 表示该消息不使用 sections 布局（调用方按 _textView 路径算高）。
+ (BOOL)_sectionsHeight:(CGFloat *)outH
                   attr:(NSAttributedString *)attr
               contentW:(CGFloat)contentW
              messageID:(NSString *)mid
{
    if (outH) *outH = 0;
    if (!attr || attr.length == 0) return NO;
    NSString *s = [attr string];
    NSUInteger len = s.length;
    if (len == 0) return NO;

    CGFloat textW = contentW - 4.0f;
    if (textW < 40.0f) textW = 40.0f;
    CGFloat total = 0;

    BOOL hasThink = ([s rangeOfString:@"\x00THINK\x00"].location != NSNotFound);
    if (hasThink && ![ChatMessageCell hasClosedThinkingMarkers:s]) return NO;

    // 文字段范围（THINK 段本身不进文字流，单独按卡片算）
    NSMutableArray *textRanges = [NSMutableArray array];
    NSMutableArray *thinkBodies = [NSMutableArray array];
    if (!hasThink) {
        [textRanges addObject:[NSValue valueWithRange:NSMakeRange(0, len)]];
    } else {
        NSUInteger pos = 0;
        while (pos < len) {
            NSRange tr = [s rangeOfString:@"\x00THINK\x00"
                                  options:0
                                    range:NSMakeRange(pos, len - pos)];
            if (tr.location == NSNotFound) {
                if (len > pos) [textRanges addObject:[NSValue valueWithRange:NSMakeRange(pos, len - pos)]];
                break;
            }
            if (tr.location > pos) {
                [textRanges addObject:[NSValue valueWithRange:NSMakeRange(pos, tr.location - pos)]];
            }
            NSRange er = [s rangeOfString:@"\x00END\x00"
                                  options:0
                                    range:NSMakeRange(NSMaxRange(tr), len - NSMaxRange(tr))];
            if (er.location == NSNotFound) return NO;  // 理论上不会（已判闭合）
            [thinkBodies addObject:[s substringWithRange:
                NSMakeRange(NSMaxRange(tr), er.location - NSMaxRange(tr))]];
            pos = NSMaxRange(er);
        }
    }

    // 1) 思考卡片：toggle 22 + 4；展开时再加正文高 + 6 + 4（与布局同式）
    UIFont *thinkFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
    for (NSUInteger i = 0; i < [thinkBodies count]; i++) {
        NSString *body = [thinkBodies objectAtIndex:i];
        NSRange sep = [body rangeOfString:@"\x01"];
        NSString *thinkText = (sep.location != NSNotFound)
            ? [body substringFromIndex:NSMaxRange(sep)] : body;
        NSString *secKey = [NSString stringWithFormat:@"%@_inline_%ld", mid ?: @"", (long)i];
        BOOL collapsed = ![ChatMessageCell _isThinkingExpanded:secKey];
        CGFloat cardH = 22.0f + 4.0f;
        if (!collapsed && thinkText.length > 0) {
            NSAttributedString *ta = [[[NSAttributedString alloc]
                initWithString:thinkText
                    attributes:@{NSFontAttributeName: thinkFont}] autorelease];
            CGSize sz = [ta boundingRectWithSize:CGSizeMake(contentW - 8.0f, CGFLOAT_MAX)
                                         options:(NSStringDrawingUsesLineFragmentOrigin |
                                                  NSStringDrawingUsesFontLeading)
                                         context:nil].size;
            cardH += ceilf(sz.height) + 6.0f + 4.0f;
        }
        total += cardH + 4.0f;
    }

    // 2) 文字段：按 ScrollCard 属性切段（与 cell 的 addTextSection 同源）
    for (NSValue *v in textRanges) {
        NSRange r = [v rangeValue];
        NSUInteger end = NSMaxRange(r);
        NSUInteger p = r.location;
        if (r.length == 0) continue;
        while (p < end) {
            NSRange eff;
            id card = [attr attribute:kScrollCardAttr atIndex:p effectiveRange:&eff];
            if (eff.length == 0) break;
            NSUInteger segEnd = MIN(NSMaxRange(eff), end);
            if (card) {
                CGFloat ch = [self _scrollCardHeightForCard:card];
                if (ch > 0) total += ch + 4.0f;
                p = segEnd;
                continue;
            }
            // 合并后续所有非卡片 run（文字段整体放一个 UILabel 里测量）
            NSUInteger q = segEnd;
            while (q < end) {
                NSRange e2;
                id c2 = [attr attribute:kScrollCardAttr atIndex:q effectiveRange:&e2];
                if (c2) break;
                if (e2.length == 0) { q = end; break; }
                q = MIN(NSMaxRange(e2), end);
            }
            if (q > p) {
                NSAttributedString *slice = [attr attributedSubstringFromRange:NSMakeRange(p, q - p)];
                CGFloat th = [self _textSectionHeightForAttr:slice width:textW];
                if (th > 0) total += th + 4.0f;
            }
            p = q;
        }
    }

    if (outH) *outH = total;
    return YES;
}

+ (CGFloat)_heightForMessageInternal:(Message *)message width:(CGFloat)width
{
    [self _initializeCaches];

    // Cache key — message ID + width + content hash (cheap: just length).
    // Note: during streaming the content changes, so we must include a
    // content length component to invalidate the cache when chunks arrive.
    // v261025-6: include currentVariantIndex in the key so switching
    // variants re-queries the height (different content length per variant).
    // v261103-36: 字重叠根因 C — 加 fast 标志。流式时 fast=YES 跳过 emoji-font
    // pass，emoji 用 Helvetica 字体显示成 □（窄）；完成时 fast=NO 跑 emoji-font
    // + 插零宽空格，emoji 用 AppleColorEmoji（宽）+ 多一个隐形字符 → 同一行
    // 文字流式时和完成时占的宽度不一样，行数可能差 1。heightCache 不带 fast
    // 标志会返回流式版（□）的高度，但 cell 实际渲染是完成版（彩色 emoji）→
    // 高度 < 实际内容 → 文字溢出 cell frame → 重叠到下一行。
    BOOL fast = [ChatMessageCell isMessageStreaming:message.messageID];

    // v261206-FIX (笔记13.27 P0)：流式态内容每个 chunk 都变 → 高度缓存必然
    // miss，但仍白付 [content hash] 全串扫描 + key 拼接 + 两次 NSCache 操作，
    // 长回答 × 可见行 × 每 chunk 是可观主线程开销。既然必 miss，直接跳过缓存
    // 读写：cacheKey=nil 作哨兵（读取/两处写入点均判 nil）。渲染本身已由
    // IncrementalRenderer 增量缓存，高度重算只是一次 boundingRect，比构造
    // hash key 便宜。完成态才用缓存（内容固定，长期命中）。
    NSString *cacheKey = nil;
    if (!fast) {
        // v261122-2: key 加入 images.count + generatedImagePath 长度 —— 生图回调
        // 只往 message.images 追加图片，content/thinking 长度不变，旧 key 会命中
        // "无图"的缓存高度，但 cell 实际布局为图片多留 90pt → 图片被下一行覆盖。
        NSUInteger imagesCount = message.images ? [message.images count] : 0;
        NSArray *genFilesForKey = [message allGeneratedImageFileNames];
        NSUInteger genCount = [genFilesForKey count];
        NSUInteger genFirstHash = genCount > 0 ? [[genFilesForKey objectAtIndex:0] hash] : 0;
        NSUInteger imgFirstHash = imagesCount > 0 ? [[message.images objectAtIndex:0] hash] : 0;
        NSUInteger contentHash = message.content ? [message.content hash] : 0;
        cacheKey = [NSString stringWithFormat:@"%@_%.0f_%lu_%lu_%lu_%ld_%lu_%lu_%lu_%lu_%lu",
                    message.messageID, (double)width,
                    (unsigned long)message.content.length,
                    (unsigned long)contentHash,
                    (unsigned long)message.thinking.length,
                    (long)message.currentVariantIndex,
                    (unsigned long)imagesCount,
                    (unsigned long)message.generatedImagePath.length,
                    (unsigned long)genCount,
                    (unsigned long)genFirstHash ^ (unsigned long)imgFirstHash,
                    (unsigned long)genFirstHash];
        NSNumber *cached = [gHeightCache objectForKey:cacheKey];
        if (cached) {
            return [cached floatValue];
        }
    }

    CGFloat pad = 8.0f;               // v261025-11: 12->8 (sync with _layoutInternal)
    CGFloat bubbleInnerVPad = 5.0f;   // v261025-11: 7->5
    CGFloat verticalPad = 3.0f;       // v261025-11: 6->3
    // v261112-4: 提前定义 useBubble/buttonH（genImage 分支需要）
    // v261205 FIX: 与 _applyMessageInternal 同源 —— 用 displayedContentForMessage
    // 而非 message.content。变体消息查看旧快照时，displayedContent 可能是错误卡
    // (⚠️) 而 content 是正文，旧代码两处判断不一致 → useBubble 一边 YES 一边 NO
    // → headerH 一处 34 一处 0 → 34pt 空白/重叠。
    NSString *dispContentForMeasure = [Message displayedContentForMessage:message];
    BOOL useBubble = message.isUser || [dispContentForMeasure hasPrefix:@"⚠️"];
    BOOL hasActionButtons = (dispContentForMeasure.length > 0);
    CGFloat buttonH = hasActionButtons ? 26 : 0;
    // v261024-16: unified width — MUST match _applyMessageInternal and
    // _layoutInternal so the row height reflects the rendered wrap.
    CGFloat availTextWidth = (message.isUser || [dispContentForMeasure hasPrefix:@"⚠️"])
        ? [ChatMessageCell unifiedTextWidthForOuterWidth:width]
        : [ChatMessageCell aiTextWidthForOuterWidth:width];  // v261025-33
    if (availTextWidth < 60) availTextWidth = 60;

    // v261025-6: if we're showing an OLD variant, use a temp Message
    // built from the variant's content+thinking (mirroring what
    // _applyMessageInternal: does) so the rendered attr matches the
    // displayed bubble content — otherwise the row height would be
    // measured against the LIVE content while the cell shows a variant.
    Message *msgForRender = message;
    Message *tempMsg = nil;  // retained only for the variant case
    if (message.currentVariantIndex >= 0) {
        NSString *dispContent = [Message displayedContentForMessage:message];
        NSString *dispThinking = [Message displayedThinkingForMessage:message];
        tempMsg = [[Message messageWithRole:message.role
                                      content:dispContent ?: @""] retain];
        tempMsg.messageID = [NSString stringWithFormat:@"%@_v%ld",
                             message.messageID, (long)message.currentVariantIndex];
        tempMsg.thinking = dispThinking;
        msgForRender = tempMsg;
    }

    // Use the SHARED rendered-attr cache — saves a MarkdownParser run
    // per streaming chunk (which was the perf killer for long AI replies).
    // The cache invalidates automatically when content.length changes.
#ifdef AICHAT_FLAT_REFACTOR
    // 扁平重构测试版：测高与渲染消费同一份 ChatRenderedContent.textHeight ——
    // 该高度与 cell 渲染用的是同一个 attr、同一个宽度、同一次 boundingRect 的产物，
    // 彻底消除"流式→完成跳变"与历史高度漂移。缓存也集中在 pipeline 内，不再读写
    // 这里的 gHeightCache（下方 genImage/末尾两处写入在测试版下为无害冗余）。
    ChatRenderedContent *crp = [ChatRenderPipeline contentForMessage:msgForRender
                                                              width:availTextWidth
                                                          streaming:fast];
    NSAttributedString *attr = crp.attr;
    [tempMsg release];   // matched by the retain above (only in variant case)
    CGRect textRect = CGRectMake(0, 0, availTextWidth, crp.textHeight);
#else
    NSAttributedString *attr = [ChatMessageCell _renderedAttrForMessage:msgForRender
                                                                  width:availTextWidth];
    [tempMsg release];   // matched by the retain above (only in variant case)
    CGRect textRect = [attr boundingRectWithSize:CGSizeMake(availTextWidth, CGFLOAT_MAX)
                                         options:(NSStringDrawingUsesLineFragmentOrigin |
                                                  NSStringDrawingUsesFontLeading)
                                         context:nil];
#endif

    // Thinking block height. Default: collapsed (just the toggle header).
    // If the user has expanded this message, OR the AI is still actively
    // thinking (streaming reasoning, no final answer yet), compute the
    // FULL height so the bubble grows with the reasoning text.
    // v261025-6: use displayed thinking (variant-aware).
    NSString *dispThinkingForCalc = [Message displayedThinkingForMessage:message];
    // v261103-31: 如果 content 里有 :::thinking（交错布局），不计算 _thinkingBlock 高度
    // （思考已在 content 流里，_thinkingBlock 隐藏）
    NSString *dispContentForCalc = [Message displayedContentForMessage:message];
    // v261103-33: 检查渲染后的 attributed string 里是否有 \x00THINK\x00 标记
    // （标记由 MarkdownParser 插入，不在原始 content 里）
    // v261125-5 (bug1 fix): 直接复用上面 1800 行已算出的 attr —— 原代码这里
    // 用完全相同的 msgForRender + availTextWidth 再调一次 _renderedAttrForMessage，
    // 虽然命中缓存不重解析，但每次 heightForRow 都多一次字符串 key 构造 +
    // NSCache 查找 + 字符串拼接；长消息 + 每个流式 chunk × 所有可见行时是
    // 可观的主线程开销。attr 就是同一份渲染结果，复用零风险。
    NSString *renderedStrForCheck = attr ? [attr string] : @"";
    BOOL hasInlineThinkMarker = [renderedStrForCheck rangeOfString:@"\x00THINK\x00"].location != NSNotFound;
    BOOL hasInlineThinkingForCalc = [dispContentForCalc rangeOfString:@":::thinking"].location != NSNotFound || hasInlineThinkMarker;
    // v261208-UI: 横滑卡片布局检测（与 cell applyMessage 端同源）。
    BOOL hasScrollLayout = NO;
    if (attr && [attr length] > 0) {
        NSUInteger sp = 0;
        while (sp < [attr length]) {
            NSRange seff;
            id sv = [attr attribute:kScrollCardAttr atIndex:sp effectiveRange:&seff];
            if (sv) { hasScrollLayout = YES; break; }
            if (seff.length == 0) break;
            sp = NSMaxRange(seff);
        }
    }

    // v261211（反馈 2026.12.10 22:55 第 2/3 条「下面一大空 + 截断 + 划不到底」）：
    // sections 高度统一交给 _sectionsHeight: 计算 —— 与 _layoutInternal 的
    // 堆叠循环逐段同源。旧代码在这里另起一套算法：文字段按 aiTextWidth
    // (contentW-42) 量、布局按 contentW-4 画（窄 38pt → 行数偏多），文字段
    // 还重新解析 Markdown 而不是切已渲染串，横滑卡片又漏掉布局每段 +4 的
    // 间隙 —— 几项叠加让行高比实际内容高出一大截（"下面一大空"），且重进
    // 会话按错误的 contentSize 算底部，永远滑不到 AI 回复下面。
    CGFloat inlineThinkH = 0;      // 兼容旧字段（高度已并入 inlineScrollH）
    CGFloat inlineScrollH = 0;
    BOOL useSectionsForMeasure = NO;
    // 仅当确实存在卡片/思考标记时才走 sections 计算 —— 普通消息保持一次
    // boundingRect 的原有成本（流式每 chunk × 可见行，不能白付）。
    if (!message.isUser && (hasScrollLayout || hasInlineThinkMarker)) {
        CGFloat secContentW = [ChatMessageCell contentMaxWidthForOuterWidth:width] - 12.0f;
        CGFloat sectionTotal = 0;
        useSectionsForMeasure = [self _sectionsHeight:&sectionTotal
                                                 attr:attr
                                             contentW:secContentW
                                            messageID:message.messageID];
        if (useSectionsForMeasure) {
            inlineScrollH = sectionTotal;
            textRect.size.height = 0;   // 文字由 sections 承载，不再计入 textRect
        }
    }
    (void)hasScrollLayout;
    (void)hasInlineThinkMarker;
    (void)renderedStrForCheck;
    gLastHeightTextHeight = textRect.size.height;
    // Inline thinking can replace control markers with visible text in
    // the cell, so its displayed string differs from the measured one.
    gLastHeightTextReusable = !hasInlineThinkMarker;

    CGFloat thinkingH = 0;
    if (dispThinkingForCalc.length > 0 && !message.isUser && !hasInlineThinkingForCalc) {
        // v261103-28: 多段思考卡片高度计算 — 按分隔符拆分，每段独立计算
        BOOL thinkingLive = [self _isThinkingLive:message];
        NSArray *segments = [dispThinkingForCalc componentsSeparatedByString:@"\n\n──────────\n\n"];
        CGFloat thinkingToggleH = 22;
        CGFloat yPos = 3;
        UIFont *thinkFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
        CGFloat availW = availTextWidth - 4;
        if (availW < 50) availW = 50;

        NSInteger segIdx = 0;
        for (NSString *segText in segments) {
            NSString *trimmed = [segText stringByTrimmingCharactersInSet:
                                 [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length == 0) { segIdx++; continue; }
            // toggle 高度
            yPos += thinkingToggleH;
            // 检查这个 segment 是否展开
            NSString *segKey = [NSString stringWithFormat:@"%@_%ld", message.messageID, (long)segIdx];
            BOOL segExpanded = [self _isThinkingExpanded:segKey] || thinkingLive;
            if (segExpanded) {
                NSAttributedString *segAttr = [[[NSAttributedString alloc]
                    initWithString:trimmed
                        attributes:@{NSFontAttributeName: thinkFont}] autorelease];
                CGRect segRect = [segAttr boundingRectWithSize:CGSizeMake(availW, CGFLOAT_MAX)
                                                        options:(NSStringDrawingUsesLineFragmentOrigin |
                                                                 NSStringDrawingUsesFontLeading)
                                                        context:nil];
                yPos += ceilf(segRect.size.height) + 6 + 4;
            } else {
                yPos += 4;  // 折叠时空隙
            }
            segIdx++;
        }
        thinkingH = yPos + 3;
    }

    // Images section (multi-row strip; single gen file uses big view instead).
    NSArray *genFilesForMeasure = [message allGeneratedImageFileNames];
    NSUInteger userImgCountForMeasure = [message.images isKindOfClass:[NSArray class]]
        ? [message.images count] : 0;
    NSUInteger stripTotalForMeasure = AIStripTotalCount(genFilesForMeasure, userImgCountForMeasure);
    CGFloat stripAvailWForMeasure = [ChatMessageCell _stripAvailWidthForOuterWidth:width useBubble:useBubble];
    CGFloat imagesH = AIStripSizeForCount(stripTotalForMeasure, stripAvailWForMeasure).height;
    CGFloat genImgH = ([genFilesForMeasure count] == 1)
        ? [ChatMessageCell genImageDisplayWidthForOuterWidth:width] : 0.0f;

    // Match layoutSubviews: text + vpad + tail(6) + safety(12) + thinking + images.
    // Plus 2*verticalPad for cell padding.
    // Plus action buttons height (24+2=26) for AI assistant messages AND
    // user messages (both have buttons under the bubble now: AI has
    // regenerate/copy/variant-pager; user has edit).
    // v261025-6: user messages now have an edit button, so they need
    // the same 26pt action-button allowance as AI messages.
    // v261112-4: useBubble/buttonH/hasActionButtons 已在上方定义（提前给 genImage 分支用）
    // v261025-33: CRITICAL — the UITextView's textContainerInset adds
    // vertical space INSIDE the text view that boundingRectWithSize does
    // NOT measure. AI inset=(4,4,4,4) → +8pt; user inset=(7,10,7,10) → +14pt.
    // The old formula omitted this → text frame 8-14pt shorter than needed
    // → last line ALWAYS clipped. Now we add it to the height.
    // v261102-1: AI safety 8→24 (sync with _layoutInternal) — see comment there.
    // v261103-42: 有穿插思考时 _textView 隐藏，safety/insetV=0（同 _layoutInternal）
    // v261103-48: 流式时（fast）不走穿插布局（用 _textView 显示），
    // 所以 hasInlineLayout 要加 !fast 条件 — 否则 heightForMessage 算穿插
    // 布局高度（文字段拆分），但实际渲染用 _textView（整体文字），高度不一致 → 空白/溢出
    // v261211: sections 布局判定与 _applyMessageInternal 完全一致（不再加 !fast）——
    // 测量用的是与布局同一份 sections 高度，流式/完成切换不会留下过期行高。
    BOOL hasInlineLayout = useSectionsForMeasure;
    // v261202: 纯图片消息（无可见文字）归零文字坑 — 与 _layoutInternal 一致
    BOOL textIsEmpty = (!attr || attr.length == 0);
    // v261112: 用共享核心计算（消除重复代码）
    // v261204: 与 _layoutInternal 同源 —— AI 面板（非用户/非错误气泡）加头像 header
    CGFloat headerH = (!message.isUser && !useBubble) ? kAvatarHeaderH : 0;
    CGFloat coreH = [self _coreBubbleHeightWithTextHeight:textRect.size.height
                                              textHidden:(hasInlineLayout || textIsEmpty)
                                               useBubble:useBubble
                                                headerH:headerH];
    CGFloat bubbleHeight = coreH + thinkingH + imagesH + genImgH + inlineThinkH + inlineScrollH;
    CGFloat result = bubbleHeight + 2 * verticalPad + buttonH;
    if (result < 50) result = 50;

    if (cacheKey) [gHeightCache setObject:[NSNumber numberWithFloat:result] forKey:cacheKey];
    return result;
}

- (void)dealloc
{
    // v261025-5: snapshot-then-nil pattern across the WHOLE dealloc.
    // The user-reported -[ChatMessageCell dealloc +758] / -[ChatBubbleView
    // dealloc +210] SIGSEGV family was triggered by UIKit's subview
    // teardown (during super.dealloc) hitting a CGColor / UIColor that had
    // already been released earlier in this same dealloc pass — QuartzCore
    // then called CFRelease on a dangling pointer → crash inside
    // _CFAutoreleasePoolPop. Snapshotting to locals + clearing ivars first
    // guarantees no double-release, and means a subview-teardown callback
    // fired mid-dealloc reads nil ivars instead of dangling ones.
    [[NSNotificationCenter defaultCenter] removeObserver:self];

    // Snapshot all ivars to locals + clear ivars FIRST so any re-entrant
    // access (e.g. a subview's dealloc calling back into the cell) reads
    // nil ivars instead of dangling pointers.
    UIColor *tbBg = _thinkingBgUIColor;
    UIColor *tbBd = _thinkingBorderUIColor;
    UIColor *tbSp = _thinkingSepUIColor;
    UIColor *thumbHair = _thumbHairlineUIColor;
    _thinkingBgUIColor = nil;
    _thinkingBorderUIColor = nil;
    _thinkingSepUIColor = nil;
    _thumbHairlineUIColor = nil;

    UIView *bubble = _bubble;              _bubble = nil;
    UITextView *tv = _textView;             _textView = nil;
    tv.delegate = nil;
    Message *msg = _message;                _message = nil;
    NSAttributedString *attr = _renderedAttr; _renderedAttr = nil;
    UIView *tb = _thinkingBlock;            _thinkingBlock = nil;
    UIButton *tt = _thinkingToggle;         _thinkingToggle = nil;
    UILabel *tl = _thinkingLabel;           _thinkingLabel = nil;
    UIView *ts = _thinkingSep;              _thinkingSep = nil;
    // v261103-22: 清理多段思考卡片
    NSMutableArray *tsegs = _thinkingSegments; _thinkingSegments = nil;
    // v261103-33: 清理穿插思考卡片
    NSMutableArray *inlSecs = _inlineSections; _inlineSections = nil;
    UIView *secCont = _sectionsContainer; _sectionsContainer = nil;
    NSMutableArray *ivs = _imageViews;      _imageViews = nil;
    NSString *cmk = _currentMessageKey;     _currentMessageKey = nil;
    // v261208-PERF: 时间字符串缓存（纯内存字符串，无 CGColor 依赖 → 顺序无关）
    NSString *ttcID = _timeTextCacheID;     _timeTextCacheID = nil;
    NSString *ttcVal = _timeTextCacheValue; _timeTextCacheValue = nil;
    // v261208-PERF: 已装载 attr 的身份记录
    NSAttributedString *appliedAttr = _appliedAttrRef; _appliedAttrRef = nil;
    UIButton *rb = _regenerateButton;       _regenerateButton = nil;
    UIButton *cb = _clipboardButton;        _clipboardButton = nil;
    // v261025-6: new buttons + label.
    UIButton *eb = _editButton;             _editButton = nil;
    UIButton *vpb = _variantPrevButton;     _variantPrevButton = nil;
    UIButton *vnb = _variantNextButton;     _variantNextButton = nil;
    UILabel *vil = _variantIndexLabel;      _variantIndexLabel = nil;
    // v261025-8: 生图 result view.
    UIImageView *giv = _generatedImageView; _generatedImageView = nil;
    // v261205: AI 铭牌头像（bubble subview，snapshot 后先置 nil 防重入）
    UIImageView *avp = _avatarPlate;        _avatarPlate = nil;
    UILabel *avn = _avatarNameLabel;        _avatarNameLabel = nil;
    UILabel *timel = _timeLabel;            _timeLabel = nil;

    // Release the VIEWS first (so each view's layer.dealloc can do its
    // CGColorRelease cleanly), THEN release the retained UIColor ivars
    // that backed those CGColors. Order matters: dropping the UIColor
    // retain first would free the CGColor and leave the layer holding a
    // dangling ref → SIGSEGV in QuartzCore. The layer's CGColorRelease
    // brings RC 2→1 (we still hold one), then our release 1→0.
    [bubble release];
    [avp release];  // v261205: 铭牌头像（在 bubble 之后，视图层已 tear down）
    [avn release];
    [timel release];
    [tv release];
    [msg release];
    [attr release];
    [tb release];
    [tt release];
    [tl release];
    [ts release];
    [tsegs release];   // v261103-22: 多段思考卡片
    [inlSecs release]; // v261103-33: 穿插思考卡片
    [secCont release]; // v261103-33: sectionsContainer
    [ivs release];
    [cmk release];
    [ttcID release];
    [ttcVal release];
    [appliedAttr release];
    [rb release];
    [cb release];
    // v261025-6: new buttons + label.
    [eb release];
    [vpb release];
    [vnb release];
    [vil release];
    // v261025-8: 生图 result view (subview of bubble — released BEFORE
    // the UIColors, same ordering rule).
    [giv release];

    [tbBg release];
    [tbBd release];
    [tbSp release];
    [thumbHair release]; // v261202-4: 缩略图边框宿主色，在 ivs 之后释放
    // v261025-32: accent line + color.
    [_accentLine release]; _accentLine = nil;
    [_accentLineColor release]; _accentLineColor = nil;

    [super dealloc];
}

@end

#endif // !AICHAT_CHAT_V2
