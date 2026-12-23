//
//  ComposerView.m
//  iOS6AIChat
//
//  v261025-10: simplified layout — only [+] [─── input ───] [➤Send].
//  See the .h file for the layout rationale and the menu-based toggle UX.
//

#import "ComposerView.h"
#import "iOS6Theme.h"
#import "IconDrawing.h"
#import "NSDataBase64.h"
#import "Logger.h"
// v261025-11: SettingsKeyImageGenFeatureEnabled (global image-gen switch).
#import "SettingsViewController.h"
#import "ImageViewerViewController.h"
#import <QuartzCore/QuartzCore.h>

NSString *const ComposerViewSendMessageNotification = @"ComposerViewSendMessageNotification";
NSString *const ComposerViewSendMessageTextKey           = @"ComposerViewSendMessageTextKey";
NSString *const ComposerViewSendMessageDeepThinkingKey = @"ComposerViewSendMessageDeepThinkingKey";
NSString *const ComposerViewSendMessageWebSearchKey     = @"ComposerViewSendMessageWebSearchKey";
NSString *const ComposerViewSendMessageImagesKey         = @"ComposerViewSendMessageImagesKey";

static NSString * const kUDKeyDeepThinking = @"composer.deepThinking";
static NSString * const kUDKeySegmentedReasoning = @"composer.segmentedReasoning";  // v261103-7
static NSString * const kUDKeyWebSearch   = @"composer.webSearch";
static NSString * const kUDKeyImageGen    = @"composer.imageGen";   // v261025-8

// v261202-4: "+" 图标缓存按主题分两份 —— 旧代码用单个 static，首次以
// secondaryTextColor 绘制后永久缓存，切主题后浅灰"+"留在深/浅底上不可见。
static UIImage *sCachedPlusLight = nil;
static UIImage *sCachedPlusDark  = nil;

// v261129-7: 待发送图片缩略图条高度（layoutSubviews/textViewDidChange 都会用到）
#define kThumbStripH 52.0f

// v261217-COMPOSER: 输入栏布局常量（测量与排版共用同一份公式）。
// 之前 textViewDidChange 与 layoutSubviews 各写一套宽度公式/取整基准，
// 且 frame 高度用四舍五入会小于真实内容高度（UITextView 自动滚动把文字顶高），
// 造成按钮/输入框错位与奇偶行文字偏高。现在统一由 ComposerLayout 计算。
static const CGFloat kComposerPadX      = 4.0f;
static const CGFloat kComposerPadY      = 4.0f;
static const CGFloat kComposerGap       = 4.0f;
static const CGFloat kComposerBtnH      = 30.0f;
static const CGFloat kComposerPlusSide  = 30.0f;
static const CGFloat kComposerSendW     = 40.0f;
static const CGFloat kComposerMaxFieldH = 100.0f;
static const CGFloat kComposerInsetTop  = 5.0f;
static const CGFloat kComposerInsetLeft = 9.0f;

typedef struct {
    CGFloat barHeight;
    CGFloat thumbStripH;
    CGFloat tvW;
    CGFloat tvH;
    CGRect  plusFrame;
    CGRect  badgeFrame;
    CGRect  sendFrame;
    CGRect  fieldFrame;
    CGRect  textFrame;
    CGRect  placeholderFrame;
    BOOL    singleLine;
    BOOL    textNeedsScroll;
} ComposerLayout;

@interface ComposerView () {
    NSMutableArray *_pendingImages;
    // v261129-7: 待发送图片缩略图预览条（与 _pendingImages 同 index）
    UIScrollView *_thumbStrip;
    NSMutableArray *_pendingThumbs;
    NSUInteger _imageLoadToken;  // v261129-7: 防止在途压缩回调产生"幽灵图"
    // v261217-COMPOSER: 视觉输入框（背景/边框/圆角）与 UITextView 分离：
    // 单行时输入框最小 30pt，而文本自身高度可能只有 26~28pt，UITextView
    // 可以垂直居中放进输入框，不再依赖各系统不同的内部 padding。
    UIView *_fieldView;
    // v261217-COMPOSER: 用于测量"单行高度"的隐藏 UITextView（与真实
    // 输入框同字体、同 inset），保证 iOS5/6/7+ 上单行判定一致。
    UITextView *_measureTextView;
    BOOL _inRelayout;
    UIColor *_fieldBorderUIColor;
    // v261025-10: image-gen-mode background tint (light blue). Retained
    // for the same reason as the border color ivar — bare UIColor* from
    // a class method is autoreleased, and we need to keep the CGColor
    // alive across the runloop.
    UIColor *_imageGenBgUIColor;
    // v261103-4: image-gen-mode border color. Same retain-for-CGColor
    // pattern — prevents the dangling CGColorRef crash that was happening
    // when imageGen toggled ON and the layer redraw its border.
    UIColor *_imageGenBorderUIColor;
    // v261202-4: badge 拟物边框/阴影的宿主 UIColor。iOS5/6 上 CALayer 只
    // 保留 CGColorRef 不 retain UIColor，autoreleased UIColor 出池后 CGColor
    // 悬空 → teardown 时 QuartzCore CFRelease 崩溃。与 _fieldBorderUIColor
    // 同源，必须显式 retain 并在 dealloc 中于 badge 之后释放。
    UIColor *_badgeBorderUIColor;
    UIColor *_badgeShadowUIColor;
    // v261202-4: iPad 上 UIImagePickerController(PhotoLibrary) 必须以 popover
    // 呈现，否则模态呈现会抛异常崩溃。iOS5/6 用 UIPopoverController。
    UIPopoverController *_imagePopover;
    // v261203-9: 输入框 placeholder（UITextView 无原生 placeholder）——
    // 空文本时显示"发消息…"，有文本/生图模式时隐藏。
    UILabel *_placeholderLabel;
    // v261206-BIG: 输入框高度单一可信源。原来 didChange 与 layoutSubviews
    // 各测一次 sizeThatFits、各做一次 +0.5 取整，基准不一致 → 奇偶行取整
    // 误差方向相反，偶数行文字整体上移贴顶（LightTouch.zip 1/2/3/4 行实测）。
    // 现在只测一次存这里，layoutSubviews 直接读，垂直定位固定不再二次居中。
    CGFloat _measuredTextH;      // 取整后的文本框内容高度
    CGFloat _measuredForWidth;   // 测量时的 tvW，宽度变了（旋转）需重测
    BOOL _inLayoutPass;          // 正在 layoutSubviews 回调内（禁止同步改 frame/通知）
    BOOL _pendingWidthRelayout;  // 已排队一次延迟重排，避免重复 dispatch
}
@end

@implementation ComposerView

@synthesize textView=_textView, sendButton=_sendButton, isStreaming=_isStreaming,
            delegate=_delegate, plusButton=_plusButton, plusBadge=_plusBadge,
            fieldBorderUIColor=_fieldBorderUIColor;

- (id)initWithFrame:(CGRect)frame
{
    if (self = [super initWithFrame:frame]) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.clipsToBounds = YES;

        _pendingImages = [[NSMutableArray alloc] init];

        // v261129-7: 待发送图片缩略图条 — 默认隐藏，有图时显示在输入框上方
        _pendingThumbs = [[NSMutableArray alloc] init];
        _thumbStrip = [[UIScrollView alloc] initWithFrame:CGRectZero];
        _thumbStrip.showsHorizontalScrollIndicator = NO;
        _thumbStrip.scrollsToTop = NO;
        _thumbStrip.hidden = YES;
        _thumbStrip.backgroundColor = [UIColor clearColor];
        [self addSubview:_thumbStrip];

        // v261217-COMPOSER: 视觉输入框单独一层，承载背景/边框/圆角。
        // UITextView 改为透明并按测量高度垂直居中放在里面，这样单行
        // （输入框 30pt、文字 26~28pt）在 iOS5/6/7+ 上都能居中，
        // 不再出现"奇数行/偶数行偏高一点"和按钮错位。
        _fieldView = [[UIView alloc] initWithFrame:CGRectZero];
        _fieldView.backgroundColor = [iOS6Theme composerFieldBackgroundColor];
        _fieldView.userInteractionEnabled = NO;
        _fieldView.layer.cornerRadius = 8.0f;
        _fieldView.layer.borderWidth = 1.0f;
        _fieldBorderUIColor = [[iOS6Theme composerFieldBorderColor] retain];
        _fieldView.layer.borderColor = [_fieldBorderUIColor CGColor];
        [self addSubview:_fieldView];

        // Text view (main input) — transparent, drawn on top of _fieldView.
        _textView = [[UITextView alloc] initWithFrame:CGRectZero];
        _textView.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
        _textView.delegate = self;
        _textView.backgroundColor = [UIColor clearColor];
        _textView.editable = YES;
        _textView.userInteractionEnabled = YES;
        _textView.returnKeyType = UIReturnKeyDefault;
        _textView.textColor = [iOS6Theme inputFieldTextColor];
        // 不自滚动：高度由 ComposerLayout 统一算好（超过上限时才打开滚动）。
        _textView.scrollEnabled = NO;
        _textView.showsVerticalScrollIndicator = NO;
        _textView.contentInset = UIEdgeInsetsZero;
        _textView.contentOffset = CGPointZero;
        // v261113: struct-safe inset setter (performSelector:withObject:
        // was passing NSValue bits as a UIEdgeInsets struct on ARM).
        [iOS6Theme applyTextContainerInset:UIEdgeInsetsMake(kComposerInsetTop, kComposerInsetLeft,
                                                            kComposerInsetTop, kComposerInsetLeft)
                               toTextView:_textView];
        // v261025-32: removed keyboard "Done" accessory button.
        // ChatVC already has tap-to-dismiss on the table view background.
        // The Done button wasted 44pt of vertical space above the keyboard.
        // (Drawer's search field keeps its own Done — only chat removed.)
        // Dark-mode keyboard appearance.
        if ([iOS6Theme isDarkMode] && [_textView respondsToSelector:@selector(setKeyboardAppearance:)]) {
            [_textView setKeyboardAppearance:UIKeyboardAppearanceAlert];
        }
        [self addSubview:_textView];

        // v261203-9: placeholder label（截图 0822 建议"输入框加 placeholder 发消息…"）
        _placeholderLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _placeholderLabel.text = @"发消息…";
        _placeholderLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
        _placeholderLabel.textColor = [iOS6Theme isDarkMode]
            ? [UIColor colorWithWhite:0.55f alpha:1.0f]
            : [UIColor colorWithWhite:0.65f alpha:1.0f];
        _placeholderLabel.backgroundColor = [UIColor clearColor];
        _placeholderLabel.userInteractionEnabled = NO;  // 不拦截点击，透传给 textView
        [self addSubview:_placeholderLabel];

        // v261025-10: plus button (replaces 4 old toggle buttons).
        // buttonWithType: returns autorelease(+0); retain per ivar — the
        // v261025-7 root-cause writeup (over-release crash) applies here.
        _plusButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _plusButton.layer.cornerRadius = 5.0f;
        _plusButton.layer.masksToBounds = YES;
        [_plusButton addTarget:self action:@selector(_plusTapped)
                  forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_plusButton];

        // v261025-10: badge — small red circle on top-right of plus button
        // showing the count of active toggles. Hidden when count = 0.
        // v261112-3: 改成拟物小红球（DS 建议）
        // v261112-5: iOS 7+ 扁平化（无阴影/边框/高光）
        _plusBadge = [[UILabel alloc] initWithFrame:CGRectZero];
        _plusBadge.font = [UIFont boldSystemFontOfSize:10];
        _plusBadge.textColor = [UIColor whiteColor];
        _plusBadge.backgroundColor = [iOS6Theme badgeColor];  // v261203-9: 深红→橙
        _plusBadge.textAlignment = NSTextAlignmentCenter;
        _plusBadge.layer.cornerRadius = 9.0f;
        _plusBadge.layer.masksToBounds = YES;
        if (!IsIOS7OrLater()) {
            // iOS 6: 拟物（边框 + 高光阴影）
            _plusBadge.layer.borderWidth = 1.0f;
            // v261202-4: retain 宿主 UIColor 后再取 CGColor，防止出池悬空崩溃。
            _badgeBorderUIColor = [[UIColor alloc] initWithRed:0.6f green:0.1f blue:0.1f alpha:1.0f];
            _plusBadge.layer.borderColor = [_badgeBorderUIColor CGColor];
            _badgeShadowUIColor = [[UIColor alloc] initWithWhite:1.0f alpha:1.0f];
            _plusBadge.layer.shadowColor = [_badgeShadowUIColor CGColor];
            _plusBadge.layer.shadowOffset = CGSizeMake(0, -1);
            _plusBadge.layer.shadowRadius = 1.5f;
            _plusBadge.layer.shadowOpacity = 0.5f;
        }
        // iOS 7+: 扁平（纯色 + masksToBounds，无额外效果）
        _plusBadge.hidden = YES;
        [self addSubview:_plusBadge];

        // Send button.
        _sendButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _sendButton.layer.cornerRadius = 5.0f;
        _sendButton.layer.masksToBounds = YES;
        [_sendButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [_sendButton addTarget:self action:@selector(_sendTapped)
                forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_sendButton];

        // v261025-11 BUG FIX ("进入app后发送按钮不见了"): the old code did
        // `_isStreaming = NO;` as a BARE ivar write — bypassing the
        // setIsStreaming: setter where the send button's icon + green-glass
        // background are applied. The v261025-10 rewrite also dropped the
        // _refreshToggleVisuals fallback that used to re-apply the send
        // button's visuals, so the button had NO image and NO background
        // → completely invisible. Route through the setter instead.
        [self setIsStreaming:NO];

        // v261025-10: image-gen background tint color (light blue).
        // Retained for the same reason as the border ivar.
        _imageGenBgUIColor = [[UIColor colorWithRed:0.85f green:0.92f
                                               blue:1.0f alpha:1.0f] retain];

        [self refreshPlusButtonVisuals];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_themeChanged)
                                                     name:@"iOS6ThemeDidChangeNotification"
                                                   object:nil];
    }
    return self;
}

// iOS 6 metal input-toolbar: 1px top highlight → 1px bevel line → vertical
// gradient body → 1px bottom shadow. (Identical to v261025-8.)
// v261103-4: iOS 7 — flat solid background (no gradient, no border lines).
// The old gradient bar looked like a "border/mask" around the buttons on
// the new flat solid chat background. Flat matches iOS 7 aesthetic.
- (void)drawRect:(CGRect)rect
{
    if (IsIOS7OrLater()) {
        // iOS 7: flat fill, single hairline at top.
        [[iOS6Theme composerBarBottomColor] setFill];
        UIRectFill(rect);
        // Thin separator line at the very top.
        CGFloat scale = [[UIScreen mainScreen] scale];
        if (scale < 1) scale = 1;
        CGFloat lineH = 0.5f / scale;
        [[UIColor colorWithWhite:0.0f alpha:0.12f] setFill];
        UIRectFill(CGRectMake(0, 0, rect.size.width, lineH));
        return;
    }
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGFloat scale = [[UIScreen mainScreen] scale];
    if (scale < 1) scale = 1;
    CGFloat lineH = 1.0f / scale;
    CGFloat w = rect.size.width, h = rect.size.height;

    [iOS6Theme drawLinearGradientInRect:rect
                                context:ctx
                               topColor:[iOS6Theme composerBarTopColor]
                            bottomColor:[iOS6Theme composerBarBottomColor]];

    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:1.0f alpha:([iOS6Theme isDarkMode] ? 0.55f : 0.85f)].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, 0, w, lineH));
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:([iOS6Theme isDarkMode] ? 0.8f : 0.12f)].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, lineH, w, lineH));

    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:([iOS6Theme isDarkMode] ? 0.9f : 0.3f)].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, h - lineH, w, lineH));
}

- (void)_themeChanged
{
    [self setNeedsDisplay];
    // v261217-COMPOSER: 字号缩放也会触发主题通知 —— 字体必须同步更新并重测，
    // 否则输入框高度仍按旧字号计算。
    UIFont *font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    _textView.font = font;
    _placeholderLabel.font = font;
    _fieldView.backgroundColor = [iOS6Theme composerFieldBackgroundColor];
    _textView.textColor = [iOS6Theme inputFieldTextColor];
    [_fieldBorderUIColor release];
    _fieldBorderUIColor = [[iOS6Theme composerFieldBorderColor] retain];
    _fieldView.layer.borderColor = [_fieldBorderUIColor CGColor];
    if ([iOS6Theme isDarkMode] && [_textView respondsToSelector:@selector(setKeyboardAppearance:)]) {
        [_textView setKeyboardAppearance:UIKeyboardAppearanceAlert];
    } else if ([_textView respondsToSelector:@selector(setKeyboardAppearance:)]) {
        [_textView setKeyboardAppearance:UIKeyboardAppearanceDefault];
    }
    [self refreshPlusButtonVisuals];
    // Rebuild the send button chrome too — its flat fill / glass image is
    // baked per theme and would otherwise keep the previous palette.
    [self setIsStreaming:_isStreaming];
    [self _relayoutAndSyncHeight:YES];
    [self setNeedsLayout];
}

- (void)setIsStreaming:(BOOL)isStreaming
{
    _isStreaming = isStreaming;
    _sendButton.enabled = YES;
    [_sendButton setAlpha:1.0f];
    if (isStreaming) {
        UIImage *stopIcon = [self _stopIconImage];
        [_sendButton setImage:stopIcon forState:UIControlStateNormal];
        // v261206-BIG: 胶囊底图（背景图本身画成胶囊，不再设 cornerRadius）
        UIImage *stopBg = [iOS6Theme pillButtonImageOfSize:CGSizeMake(40, 30)
                                                    round:NO accent:NO green:NO];
        if (stopBg) {
            [_sendButton setBackgroundImage:stopBg forState:UIControlStateNormal];
        } else {
            // iOS 7 flat: gray solid background for stop button.
            UIGraphicsBeginImageContextWithOptions(CGSizeMake(1, 1), NO, 1);
            [[UIColor grayColor] setFill];
            UIRectFill(CGRectMake(0, 0, 1, 1));
            UIImage *flatStop = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
            [_sendButton setBackgroundImage:flatStop forState:UIControlStateNormal];
        }
        [_sendButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    } else {
        UIImage *arrow = [IconDrawing imageForType:IconTypeSendArrow
                                              size:CGSizeMake(18, 18)
                                              color:[UIColor whiteColor]];
        [_sendButton setImage:arrow forState:UIControlStateNormal];
        // v261206-BIG: 发送键=绿色胶囊（底图本身胶囊化）
        UIImage *greenS = [iOS6Theme pillButtonImageOfSize:CGSizeMake(40, 30)
                                                    round:NO accent:NO green:YES];
        if (greenS) {
            [_sendButton setBackgroundImage:greenS forState:UIControlStateNormal];
        } else {
            // iOS 7: flat solid tint background.
            UIImage *accentS = [iOS6Theme glassButtonImageOfSize:CGSizeMake(40, 30)
                                                            accent:YES];
            if (accentS) {
                [_sendButton setBackgroundImage:accentS forState:UIControlStateNormal];
            } else {
                // iOS 7 flat: solid color stretchable image.
                UIGraphicsBeginImageContextWithOptions(CGSizeMake(1, 1), NO, 1);
                [[iOS6Theme tintColor] setFill];
                UIRectFill(CGRectMake(0, 0, 1, 1));
                UIImage *flatBg = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
                [_sendButton setBackgroundImage:flatBg forState:UIControlStateNormal];
            }
        }
        [_sendButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    }
    // v261205: 按下态物理反馈 —— 由当前 normal 底图生成"下沉"highlighted 图。
    // 用户强调"不能只是变暗"，这里用预渲染的压暗+顶部内阴影+底部反光模拟按键沉入。
    UIImage *normalBg = [_sendButton backgroundImageForState:UIControlStateNormal];
    UIImage *pressedBg = [iOS6Theme pressedImageFromNormalImage:normalBg
                                                           size:CGSizeMake(40, 30)
                                                         accent:NO];
    if (pressedBg) {
        [_sendButton setBackgroundImage:pressedBg forState:UIControlStateHighlighted];
    }
}

// v261025-3: draw an inline stop icon. Cached as a static (identical to
// the v261025-8 implementation).
- (UIImage *)_stopIconImage
{
    static UIImage *cachedStopIcon = nil;
    if (cachedStopIcon) return cachedStopIcon;
    CGFloat sz = 14.0f;
    CGFloat scale = [[UIScreen mainScreen] scale];
    if (scale < 1) scale = 1;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(sz, sz), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (ctx) {
        CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
        CGFloat r = 2.0f;
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, r, 0);
        CGContextAddArcToPoint(ctx, sz, 0, sz, r, r);
        CGContextAddArcToPoint(ctx, sz, sz, sz - r, sz, r);
        CGContextAddArcToPoint(ctx, 0, sz, 0, sz - r, r);
        CGContextAddArcToPoint(ctx, 0, 0, r, 0, r);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (img) {
        cachedStopIcon = [img retain];
        return cachedStopIcon;
    }
    return nil;
}

#pragma mark - Layout (v261217 单一测量/布局源)

// 用隐藏的测量视图得到“单行高度”（与真实输入框同字体、同 inset）。
// iOS6 的 UITextView 自带内部 padding、iOS7 用 textContainerInset，
// 直接算单行基准可让两套系统走同一套布局判断。
- (CGFloat)_singleLineHeightForFont:(UIFont *)font width:(CGFloat)width
{
    if (!font) font = [UIFont systemFontOfSize:15.0f];
    if (!_measureTextView) {
        _measureTextView = [[UITextView alloc] initWithFrame:CGRectZero];
        _measureTextView.scrollEnabled = NO;
        _measureTextView.editable = NO;
        _measureTextView.text = @"测";
    }
    _measureTextView.font = font;
    [iOS6Theme applyTextContainerInset:UIEdgeInsetsMake(kComposerInsetTop, kComposerInsetLeft,
                                                       kComposerInsetTop, kComposerInsetLeft)
                           toTextView:_measureTextView];
    CGSize fit = [_measureTextView sizeThatFits:CGSizeMake(MAX(width, 120.0f), CGFLOAT_MAX)];
    CGFloat h = ceilf(fit.height);
    CGFloat minH = ceilf(font.lineHeight);
    if (h < minH) h = minH;
    return h;
}

- (ComposerLayout)_computeLayoutForWidth:(CGFloat)barW
{
    ComposerLayout L;
    memset(&L, 0, sizeof(L));
    if (barW < 1.0f) barW = 320.0f;

    CGFloat thumbH = _thumbStrip.hidden ? 0.0f : kThumbStripH;
    CGFloat sendX = barW - kComposerSendW - kComposerPadX;
    CGFloat plusX = kComposerPadX;
    CGFloat tvX = plusX + kComposerPlusSide + kComposerGap + kComposerGap;
    CGFloat tvW = sendX - kComposerGap - tvX;
    if (tvW < 60.0f) tvW = 60.0f;

    UIFont *font = _textView.font ?: [UIFont systemFontOfSize:15.0f];
    CGFloat lineH = ceilf(font.lineHeight);
    if (lineH < 1.0f) lineH = 18.0f;

    // 测量当前文本：sizeThatFits 已包含各系统的内部上下留白。
    // 向上取整（ceil）而不是四舍五入 —— 保证 frame 高度永远 >= 内容高度，
    // 否则 UITextView 会自动滚动以露出光标，把整段文字顶高（奇偶行跳变根因）。
    CGSize fit = [_textView sizeThatFits:CGSizeMake(tvW, CGFLOAT_MAX)];
    CGFloat measuredH = ceilf(fit.height);
    CGFloat singleLineH = [self _singleLineHeightForFont:font width:tvW];
    if (_textView.text.length == 0) {
        measuredH = singleLineH;
    }
    if (measuredH < singleLineH) measuredH = singleLineH;

    BOOL singleLine = (measuredH <= singleLineH + 0.5f);
    BOOL needsScroll = (measuredH > kComposerMaxFieldH + 0.5f);
    CGFloat visibleH = needsScroll ? kComposerMaxFieldH : measuredH;
    CGFloat tvH = MAX(kComposerBtnH, visibleH);

    // 单行内部留白（iOS6 默认 padding / iOS7 textContainerInset）
    CGFloat innerPad = MAX(0.0f, singleLineH - lineH);
    CGFloat innerTop = floorf(innerPad * 0.5f);

    CGFloat fieldY = thumbH + kComposerPadY;
    CGFloat btnY;
    if (singleLine) {
        // 单行：加号/输入框/发送共享同一垂直中心线
        // （tvH == 30 时三者严格同高同 y；字号放大时按钮居中而不是沉底）
        btnY = fieldY + floorf((tvH - kComposerBtnH) * 0.5f);
    } else {
        // 多行：仅输入框向上长，按钮固定高度沉底（iMessage 式）
        btnY = fieldY + tvH - kComposerBtnH;
    }

    CGRect fieldFrame = CGRectMake(tvX, fieldY, tvW, tvH);
    CGRect textFrame;
    if (needsScroll) {
        textFrame = fieldFrame;
    } else {
        // UITextView 按实测高度放进输入框并垂直居中：不依赖系统内部
        // padding 在 5/6/7 上各自不同，肉眼看到的文字始终居中。
        textFrame = CGRectMake(tvX, fieldY + floorf((tvH - measuredH) * 0.5f), tvW, measuredH);
    }

    CGRect placeholderFrame = CGRectMake(tvX + kComposerInsetLeft,
                                         textFrame.origin.y + innerTop,
                                         tvW - 2.0f * kComposerInsetLeft,
                                         lineH);

    L.barHeight = thumbH + tvH + 2.0f * kComposerPadY;
    L.thumbStripH = thumbH;
    L.tvW = tvW;
    L.tvH = tvH;
    L.plusFrame = CGRectMake(plusX, btnY, kComposerPlusSide, kComposerPlusSide);
    // 角标收回按钮内右上角（右缘不越出按钮，避免压到输入栏首字）
    L.badgeFrame = CGRectMake(plusX + kComposerPlusSide - 14.0f, btnY - 3.0f, 14.0f, 14.0f);
    L.sendFrame = CGRectMake(sendX, btnY, kComposerSendW, kComposerBtnH);
    L.fieldFrame = fieldFrame;
    L.textFrame = textFrame;
    L.placeholderFrame = placeholderFrame;
    L.singleLine = singleLine;
    L.textNeedsScroll = needsScroll;
    return L;
}

- (void)_applyLayout:(ComposerLayout)L
{
    CGFloat w = self.bounds.size.width;
    if (!_thumbStrip.hidden && L.thumbStripH > 0.0f) {
        _thumbStrip.frame = CGRectMake(0, 0, w, L.thumbStripH);
    }
    _plusButton.frame = L.plusFrame;
    _plusBadge.frame = L.badgeFrame;
    _sendButton.frame = L.sendFrame;
    _fieldView.frame = L.fieldFrame;

    // 形状完全交给背景图（圆/胶囊），绝不设 cornerRadius+masksToBounds——
    // 那会裁掉图的圆角与外阴影（v261129-4 历史 bug）。仅 iOS7 无背景图时给小圆角。
    if (IsIOS7OrLater()) {
        _plusButton.layer.cornerRadius = 5.0f;
        _plusButton.layer.masksToBounds = YES;
        _sendButton.layer.cornerRadius = 5.0f;
        _sendButton.layer.masksToBounds = YES;
    } else {
        _plusButton.layer.cornerRadius = 0.0f;
        _plusButton.layer.masksToBounds = NO;
        _sendButton.layer.cornerRadius = 0.0f;
        _sendButton.layer.masksToBounds = NO;
    }

    // v261126-2: 单行保持胶囊（两端半圆）；多行固定圆角避免长胶囊。
    CGFloat fieldRadius = L.tvH / 2.0f;
    if (L.tvH > 44.0f) fieldRadius = 11.0f;
    _fieldView.layer.cornerRadius = fieldRadius;

    _textView.frame = L.textFrame;
    if (_textView.scrollEnabled != L.textNeedsScroll) {
        _textView.scrollEnabled = L.textNeedsScroll;
    }
    _textView.showsVerticalScrollIndicator = L.textNeedsScroll;
    if (!L.textNeedsScroll) {
        // 非溢出模式：清零内部滚动偏移，杜绝"删字后文字卡在偏上位置"
        CGPoint off = _textView.contentOffset;
        if (off.x != 0.0f || off.y != 0.0f) {
            _textView.contentOffset = CGPointZero;
        }
    }
    if (_placeholderLabel) {
        _placeholderLabel.frame = L.placeholderFrame;
    }
}

// 唯一的高度同步入口：测量 → 应用 frame → 若总高变化则改自身 frame 并通知 delegate
- (void)_relayoutAndSyncHeight:(BOOL)notify
{
    if (_inRelayout) return;
    _inRelayout = YES;
    ComposerLayout L = [self _computeLayoutForWidth:self.bounds.size.width];
    [self _applyLayout:L];
    _measuredForWidth = L.tvW;
    _measuredTextH = L.tvH;
    BOOL heightChanged = (fabsf(self.bounds.size.height - L.barHeight) >= 0.5f);
    if (heightChanged) {
        CGRect f = self.frame;
        f.size.height = L.barHeight;
        self.frame = f;
    }
    _inRelayout = NO;
    if (heightChanged) {
        // v261217-CRASH: 不再在布局回调里同步 [self layoutIfNeeded] ——
        // CA 的 layoutSublayers 进行中再次 layout_if_needed 会重入 UIKit 布局，
        // 真机日志出现过 CA::Layer::layout_if_needed → UITableView 布局的 SIGSEGV。
        [self setNeedsLayout];
        if (notify && !_inLayoutPass &&
            [_delegate respondsToSelector:@selector(composerDidChangeHeight:)]) {
            [_delegate composerDidChangeHeight:self];
        }
    }
}

// 宽度变化 / 布局期高度不一致时，延迟到下一次 runloop 重测与同步高度。
// 绝不在 layoutSubviews 回调栈内同步改自身/父视图 frame 或启动动画。
- (void)_scheduleDeferredRelayout
{
    if (_pendingWidthRelayout) return;
    _pendingWidthRelayout = YES;
    ComposerView *selfRef = [self retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        selfRef->_pendingWidthRelayout = NO;
        if (selfRef.superview != nil || selfRef.window != nil) {
            [selfRef _relayoutAndSyncHeight:YES];
        }
        [selfRef release];
    });
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    if (_inRelayout) return;
    CGFloat w = self.bounds.size.width;
    if (w <= 0.5f) return;

    _inLayoutPass = YES;
    // 宽度变化（iPad 旋转 / 常驻侧栏宽度变化）：按新宽度重测文本高度。
    // 旧实现在这里同步调 _relayoutAndSyncHeight:YES（改 frame + layoutIfNeeded +
    // delegate 动画改 table frame），在 CA 布局回调里重入布局 → 真机 SIGSEGV。
    // 改为延迟到下一 runloop 执行，布局回调本身只推迟、不做任何 frame 变更。
    if (_measuredForWidth > 0.5f) {
        ComposerLayout probe = [self _computeLayoutForWidth:w];
        if (fabsf(probe.tvW - _measuredForWidth) > 0.5f) {
            [self _scheduleDeferredRelayout];
            _inLayoutPass = NO;
            return;
        }
    }

    ComposerLayout L = [self _computeLayoutForWidth:w];
    [self _applyLayout:L];
    _measuredForWidth = L.tvW;
    _measuredTextH = L.tvH;
    if (fabsf(self.bounds.size.height - L.barHeight) >= 0.5f) {
        // 外部改过 frame 高度（如首次布局）：同样延迟到布局回调外同步高度，
        // 避免在 layoutSublayers 栈里改自己的 frame。
        [self _scheduleDeferredRelayout];
        _inLayoutPass = NO;
        return;
    }
    _inLayoutPass = NO;
}

#pragma mark - Toggles (class accessors — same keys as v261025-8)

+ (BOOL)deepThinkingEnabled { NSNumber *n = [[NSUserDefaults standardUserDefaults] objectForKey:kUDKeyDeepThinking]; return n ? [n boolValue] : YES; }
+ (void)setDeepThinkingEnabled:(BOOL)e { [[NSUserDefaults standardUserDefaults] setBool:e forKey:kUDKeyDeepThinking]; [[NSUserDefaults standardUserDefaults] synchronize]; }
// v261103-7: 分段推理 (default ON — was always-on before making it a toggle)
+ (BOOL)segmentedReasoningEnabled { NSNumber *n = [[NSUserDefaults standardUserDefaults] objectForKey:kUDKeySegmentedReasoning]; return n ? [n boolValue] : YES; }
+ (void)setSegmentedReasoningEnabled:(BOOL)e { [[NSUserDefaults standardUserDefaults] setBool:e forKey:kUDKeySegmentedReasoning]; [[NSUserDefaults standardUserDefaults] synchronize]; }
+ (BOOL)webSearchEnabled { NSNumber *n = [[NSUserDefaults standardUserDefaults] objectForKey:kUDKeyWebSearch]; return n ? [n boolValue] : NO; }
+ (void)setWebSearchEnabled:(BOOL)e { [[NSUserDefaults standardUserDefaults] setBool:e forKey:kUDKeyWebSearch]; [[NSUserDefaults standardUserDefaults] synchronize]; }
+ (BOOL)imageGenEnabled {
    // v261025-11: the global image-gen FEATURE switch (Settings #7, default
    // ON) gates the per-conversation toggle — when the feature is OFF the
    // composer toggle, the menu row, the badge count and the send path all
    // read OFF automatically from this single point.
    NSNumber *feat = [[NSUserDefaults standardUserDefaults] objectForKey:SettingsKeyImageGenFeatureEnabled];
    if (feat && ![feat boolValue]) return NO;
    NSNumber *n = [[NSUserDefaults standardUserDefaults] objectForKey:kUDKeyImageGen];
    return n ? [n boolValue] : NO;
}
+ (void)setImageGenEnabled:(BOOL)e {
    // Silently no-op when the feature switch is OFF — nothing can turn the
    // toggle back on until the user re-enables the feature in Settings.
    NSNumber *feat = [[NSUserDefaults standardUserDefaults] objectForKey:SettingsKeyImageGenFeatureEnabled];
    if (feat && ![feat boolValue]) return;
    [[NSUserDefaults standardUserDefaults] setBool:e forKey:kUDKeyImageGen];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

// v261025-10: how many toggles are currently ON.
+ (NSInteger)activeToggleCount
{
    NSInteger n = 0;
    if ([self deepThinkingEnabled]) n++;
    if ([self webSearchEnabled]) n++;
    if ([self imageGenEnabled]) n++;
    return n;
}

- (void)_keyboardDone { [_textView resignFirstResponder]; }

// v261025-10: refresh the plus button badge + the input field's image-gen
// blue tint. Called from initWithFrame:, _themeChanged, and after any
// toggle change fired via ComposerPlusMenuView.
- (void)refreshPlusButtonVisuals
{
    // v261129-7: 有待发送图片时 badge 优先显示图片数（与缩略图条一致）
    NSInteger imgCount = (NSInteger)[_pendingImages count];
    NSInteger count = imgCount > 0 ? imgCount : [[self class] activeToggleCount];
    if (count > 0) {
        _plusBadge.hidden = NO;
        _plusBadge.text = [NSString stringWithFormat:@"%d", (int)count];
    } else {
        _plusBadge.hidden = YES;
    }
    // v261206-BIG(笔记13.22(3)④): 加号=圆形金属键帽（背景图本身就是圆，
    // 不再设 cornerRadius）。用正方形 30x30，配 34x34 的方形热区。
    CGSize plusSize = CGSizeMake(30, 30);
    UIImage *plusBg = [iOS6Theme pillButtonImageOfSize:plusSize
                                                 round:YES accent:NO green:NO];
    if (plusBg) {
        [_plusButton setBackgroundImage:plusBg forState:UIControlStateNormal];
        // v261205: 按下态物理下沉（非单纯变暗）
        UIImage *plusPressed = [iOS6Theme pressedImageFromNormalImage:plusBg
                                                                 size:plusSize
                                                               accent:NO];
        if (plusPressed) {
            [_plusButton setBackgroundImage:plusPressed forState:UIControlStateHighlighted];
        }
    } else {
        // iOS 7: flat — no background image, light tint.
        [_plusButton setBackgroundImage:nil forState:UIControlStateNormal];
        [_plusButton setBackgroundImage:nil forState:UIControlStateHighlighted];
        _plusButton.backgroundColor = [UIColor clearColor];
    }
    // Draw a "+" glyph directly (avoids Helvetica glyph gaps at small sizes).
    UIImage *plusIcon = [self _plusIconImage];
    [_plusButton setImage:plusIcon forState:UIControlStateNormal];

    // v261025-10: when image-gen is ON, the text-view background turns
    // light blue + placeholder reads "输入生图提示". When OFF, restore.
    BOOL ig = [[self class] imageGenEnabled];
    if (ig) {
        // v261202-4: 生图背景/边框按主题重建。旧代码背景在 init 里固定浅蓝，
        // 深色模式下 inputFieldTextColor 是近白 → 白字浅蓝底对比度 ~1.3:1。
        [_imageGenBgUIColor release];
        if ([iOS6Theme isDarkMode]) {
            _imageGenBgUIColor = [[UIColor alloc] initWithRed:0.13f green:0.18f
                                                        blue:0.28f alpha:1.0f];
        } else {
            _imageGenBgUIColor = [[UIColor alloc] initWithRed:0.85f green:0.92f
                                                        blue:1.0f alpha:1.0f];
        }
        _fieldView.backgroundColor = _imageGenBgUIColor;
        // v261103-4: 保留 borderColor 宿主 UIColor（防 CGColor 悬空），深色收敛亮度。
        [_imageGenBorderUIColor release];
        _imageGenBorderUIColor = [[UIColor alloc] initWithRed:([iOS6Theme isDarkMode] ? 0.35f : 0.4f)
                                                        green:([iOS6Theme isDarkMode] ? 0.50f : 0.6f)
                                                         blue:([iOS6Theme isDarkMode] ? 0.80f : 0.95f)
                                                        alpha:1.0f];
        _fieldView.layer.borderColor = [_imageGenBorderUIColor CGColor];
        if (_textView.text.length == 0) {
            _textView.text = @"";
        }
    } else {
        _fieldView.backgroundColor = [iOS6Theme composerFieldBackgroundColor];
        _fieldView.layer.borderColor = [_fieldBorderUIColor CGColor];
    }
    // v261203-9: placeholder 文案随生图模式切换、颜色随主题、显隐随文本。
    if (_placeholderLabel) {
        _placeholderLabel.text = ig ? @"输入生图提示…" : @"发消息…";
        _placeholderLabel.textColor = [iOS6Theme isDarkMode]
            ? [UIColor colorWithWhite:0.55f alpha:1.0f]
            : [UIColor colorWithWhite:0.65f alpha:1.0f];
        _placeholderLabel.hidden = (_textView.text.length > 0) || ig;
    }
}

// v261025-10: draw a "+" icon inline (cached). The glyph uses Helvetica
// "+"; if Helvetica is missing the glyph at the size we want, we fall
// back to two rectangles (vertical + horizontal) drawn with CG.
- (UIImage *)_plusIconImage
{
    // v261202-4: 按主题选缓存，深浅各一份，切换后各自正确。
    BOOL dark = [iOS6Theme isDarkMode];
    UIImage *cachedPlus = dark ? sCachedPlusDark : sCachedPlusLight;
    if (cachedPlus) return cachedPlus;
    CGFloat sz = 16.0f;
    CGFloat scale = [[UIScreen mainScreen] scale];
    if (scale < 1) scale = 1;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(sz, sz), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (ctx) {
        CGContextSetFillColorWithColor(ctx, [iOS6Theme secondaryTextColor].CGColor);
        CGFloat barW = 2.0f;
        CGFloat barL = 4.0f;
        // Horizontal bar.
        CGContextFillRect(ctx, CGRectMake(barL, (sz - barW) / 2.0f, sz - 2 * barL, barW));
        // Vertical bar.
        CGContextFillRect(ctx, CGRectMake((sz - barW) / 2.0f, barL, barW, sz - 2 * barL));
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (img) {
        if (dark) sCachedPlusDark = [img retain];
        else sCachedPlusLight = [img retain];
        return img;
    }
    return nil;
}

// v261025-10: the plus button was tapped — let the delegate show the menu.
- (void)_plusTapped
{
    if ([_delegate respondsToSelector:@selector(composerDidTapPlusButton:)]) {
        [_delegate composerDidTapPlusButton:self];
    }
}

#pragma mark - Image picker (action delegated to ChatViewController)

// v261025-10: image-upload now happens via the plus menu's action row,
// but the actual UIImagePickerController is still presented by the
// ComposerView itself (it owns the _pendingImages array + the picker
// delegate). Exposed as a public-ish method so ChatViewController can
// trigger it from the plus-menu callback.
- (void)presentImagePickerFromViewController:(UIViewController *)vc
{
    UIImagePickerController *picker = [[[UIImagePickerController alloc] init] autorelease];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.allowsEditing = NO;
    picker.delegate = self;
    // v261202-4: iPad 上从 PhotoLibrary 取图必须用 popover 呈现。iOS5/6 上
    // 直接 presentViewController(modal) 会抛 NSInvalidArgumentException 崩溃。
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        [_imagePopover release];
        _imagePopover = [[UIPopoverController alloc] initWithContentViewController:picker];
        _imagePopover.delegate = self;
        _imagePopover.popoverContentSize = CGSizeMake(320, 480);
        // 从加号按钮弹出（若尚未布局则退化为从输入的中心）。
        UIView *anchor = _plusButton ? _plusButton : self;
        [_imagePopover presentPopoverFromRect:anchor.bounds inView:anchor
                      permittedArrowDirections:UIPopoverArrowDirectionAny animated:YES];
    } else {
        if (vc) [vc presentViewController:picker animated:YES completion:nil];
    }
}

// v261202-4: popover 被用户点外部关闭时，选择器 delegate 不会触发，
// 这里负责释放 popover，避免其成为僵尸。
- (void)popoverControllerDidDismissPopover:(UIPopoverController *)popoverController
{
    if (popoverController == _imagePopover) {
        [_imagePopover release];
        _imagePopover = nil;
    }
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary *)info
{
    UIImage *image = [info objectForKey:UIImagePickerControllerOriginalImage];
    // v261202-4: iPad popover 路径关闭 popover（释放交给 delegate）；iPhone
    // 仍是模态，沿用原 dismiss。
    if (_imagePopover) {
        [_imagePopover dismissPopoverAnimated:YES];
    } else {
        [picker dismissViewControllerAnimated:YES completion:nil];
    }
    if (!image || image.size.width <= 0 || image.size.height <= 0) return;

    // v261103-16: fix 原图选项无效的 bug。
    // 旧代码 `if (maxDim <= 0) maxDim = 768` 把"原图"(0)当"未设置"强制 768。
    // integerForKey 返回 0 有两种情况:① key 不存在(真未设置) ② key=0(用户选了原图)。
    // 用 objectForKey 区分:nil=未设置(默认 1024), 0=原图(不 resize)。
    id rawMaxDim = [[NSUserDefaults standardUserDefaults] objectForKey:@"imageMaxDim"];
    NSInteger maxDim;
    BOOL isOriginal = NO;
    if (rawMaxDim == nil) {
        maxDim = 1024;  // 未设置 → 默认 1024
    } else {
        maxDim = [rawMaxDim integerValue];  // 用户显式设置（含 0=原图）
        if (maxDim <= 0) isOriginal = YES;  // 0 = 原图模式
    }
    if (maxDim > 0) {
        CGFloat w = image.size.width, h = image.size.height;
        if (w > maxDim || h > maxDim) {
            CGFloat scale = (CGFloat)maxDim / MAX(w, h);
            w = (NSInteger)(w * scale);
            h = (NSInteger)(h * scale);
            if (w < 1) w = 1;
            if (h < 1) h = 1;
            UIGraphicsBeginImageContextWithOptions(CGSizeMake(w, h), NO, 0.0);
            [image drawInRect:CGRectMake(0, 0, w, h)];
            UIImage *resized = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
            if (resized) image = resized;
        }
    }
    UIImage *capturedImage = [image retain];
    // v261129-7: 捕获 token —— 若在压缩期间 clearText/发送，token 会变化，
    // 回主线程时据此丢弃这次在途结果，避免"幽灵图"混进下一次发送。
    NSUInteger capturedToken = _imageLoadToken;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            UIImage *workImg = [capturedImage retain];
            NSInteger curMaxDim = maxDim;
            NSData *jpegData = nil;
            NSString *base64 = nil;
            if (isOriginal) {
                // v261103-16: 原图模式 — 不 resize、不自适应重压，
                // 直接 JPEG 0.5 编码。用户明确选了原图，尊重选择。
                // 注意:原图 base64 可能很大(相机照片 500KB+),
                // 大概率超 130KB 阈值导致 -1200。真正的解决方案
                // 是 CF Worker 中转(绕过 iOS 6 TLS body 大小限制)。
                NSData *d = UIImageJPEGRepresentation(workImg, 0.5f);
                if (d) {
                    jpegData = [d retain];
                    NSString *b64 = [d base64String];
                    base64 = [b64 retain];
                }
            } else {
                // v261103-15: adaptive re-compression to avoid iOS 6's
                // NSURLConnection "death zone". Strategy: at the
                // current dimension, try 0.5 → 0.35 → 0.25 → 0.15 quality;
                // if still over 180KB and dim > 384, halve the dimensions
                // and restart the quality ladder.
                const CGFloat kQualities[] = {0.5f, 0.35f, 0.25f, 0.15f};
                const NSInteger kNumQualities = 4;
                NSInteger qIdx = 0;
                while (YES) {
                    if (qIdx < kNumQualities) {
                        NSData *d = UIImageJPEGRepresentation(workImg, kQualities[qIdx]);
                        if (d) {
                            NSString *b64 = [d base64String];
                            if (b64.length <= 180000 || qIdx == kNumQualities - 1) {
                                jpegData = [d retain];
                                base64 = [b64 retain];
                                break;
                            }
                        }
                        qIdx++;
                    } else {
                        if (curMaxDim <= 384) {
                            NSData *d = UIImageJPEGRepresentation(workImg, 0.15f);
                            if (d) {
                                jpegData = [d retain];
                                NSString *b64 = [d base64String];
                                base64 = [b64 retain];
                            }
                            break;
                        }
                        curMaxDim /= 2;
                        CGFloat w = workImg.size.width, h = workImg.size.height;
                        CGFloat sc = (CGFloat)curMaxDim / MAX(w, h);
                        if (sc < 1.0f) {
                            NSInteger nw = (NSInteger)(w * sc);
                            NSInteger nh = (NSInteger)(h * sc);
                            if (nw < 1) nw = 1;
                            if (nh < 1) nh = 1;
                            UIGraphicsBeginImageContextWithOptions(CGSizeMake(nw, nh), NO, 0.0);
                            [workImg drawInRect:CGRectMake(0, 0, nw, nh)];
                            UIImage *smaller = UIGraphicsGetImageFromCurrentImageContext();
                            UIGraphicsEndImageContext();
                            if (smaller) {
                                [workImg release];
                                workImg = [smaller retain];
                            }
                        }
                        qIdx = 0;
                    }
                }
            }
            NSInteger finalBase64Len = base64.length;
            NSInteger finalJpegLen = [jpegData length];
            NSInteger finalW = (NSInteger)workImg.size.width;
            NSInteger finalH = (NSInteger)workImg.size.height;
            [[Logger sharedLogger] info:[NSString stringWithFormat:
                @"IMG-COMPRESS final %ldx%ld jpeg=%ldB base64=%ldB (maxDim=%ld origMaxDim=%ld)",
                (long)finalW, (long)finalH, (long)finalJpegLen,
                (long)finalBase64Len, (long)curMaxDim, (long)maxDim]];
            NSString *finalDataUrl = nil;
            if (base64 && base64.length > 0) {
                finalDataUrl = [NSString stringWithFormat:@"data:image/jpeg;base64,%@", base64];
            }
            [workImg release];
            [jpegData release];
            [base64 release];
            NSString *capturedDataUrl = [finalDataUrl retain];
            // v261129-7: 生成 44pt 缩略图（后台线程），供发送前预览/删除。
            UIImage *capturedThumb = nil;
            if (capturedImage) {
                CGFloat tw = 44.0f, th = 44.0f;
                CGFloat iw = capturedImage.size.width, ih = capturedImage.size.height;
                if (iw > 0 && ih > 0) {
                    CGFloat sc = MIN(tw / iw, th / ih);
                    CGSize ts = CGSizeMake((NSInteger)(iw * sc), (NSInteger)(ih * sc));
                    if (ts.width < 1) ts.width = 1;
                    if (ts.height < 1) ts.height = 1;
                    UIGraphicsBeginImageContextWithOptions(ts, NO, 0.0);
                    [capturedImage drawInRect:CGRectMake(0, 0, ts.width, ts.height)];
                    UIImage *t = UIGraphicsGetImageFromCurrentImageContext();
                    UIGraphicsEndImageContext();
                    capturedThumb = [t retain];
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [capturedImage release];
                // v261129-7: token 变化 = 用户已发送/清空，丢弃在途结果防幽灵图
                if (capturedToken != _imageLoadToken) {
                    [capturedDataUrl release];
                    [capturedThumb release];
                    return;
                }
                if (!capturedDataUrl || capturedDataUrl.length == 0) {
                    [capturedDataUrl release];
                    [capturedThumb release];
                    return;
                }
                // v261207-B82: 与发送端一致的 12 张上限 —— 超出的静默丢弃，
                // 避免用户累积几十张后发送端才拒绝、界面与行为不一致。
                // 每张 base64 ≤180KB，12 张封顶也防止缩略图条本身吃尽 3GS 内存。
                static const NSUInteger kMaxPendingImages = 12;
                if ([_pendingImages count] >= kMaxPendingImages) {
                    [capturedDataUrl release];
                    [capturedThumb release];
                    UIAlertView *av = [[[UIAlertView alloc]
                        initWithTitle:NSLocalizedString(@"图片数量已达上限", nil)
                              message:[NSString stringWithFormat:
                                  NSLocalizedString(@"一次最多 %lu 张。请先发送或删除部分图片。", nil),
                                  (unsigned long)kMaxPendingImages]
                             delegate:nil
                    cancelButtonTitle:NSLocalizedString(@"好", nil)
                    otherButtonTitles:nil] autorelease];
                    [av show];
                    return;
                }
                [_pendingImages addObject:capturedDataUrl];
                [capturedDataUrl release];
                // v261129-7: 缩略图与 dataURL 同 index
                if (capturedThumb) {
                    [_pendingThumbs addObject:capturedThumb];
                } else {
                    [_pendingThumbs addObject:[NSNull null]];
                }
                [capturedThumb release];
                [self _rebuildThumbStrip];
                // v261129-7: 缩略图条改变了所需高度，必须触发高度重算，
                // 否则 composer 仍按无图高度(44)布局 → contentH 为负、控件越界。
                [self textViewDidChange:_textView];
                // Refresh badge count on the plus button (image-upload
                // is one of the things the badge tracks; we now show
                // pending image count as a temporary override).
                NSInteger imgCount = (NSInteger)[_pendingImages count];
                if (imgCount > 0) {
                    _plusBadge.hidden = NO;
                    _plusBadge.text = [NSString stringWithFormat:@"%d", (int)imgCount];
                    // v261203-9: 与初始化徽标色一致（主题橙），旧代码深红-
                    // 纯红混用，截图 0822 建议统一到橙色主操作色。
                    _plusBadge.backgroundColor = [iOS6Theme badgeColor];
                }
            });
        }
    });
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker
{
    // v261202-4: iPad popover 路径关闭 popover（释放交给 delegate）。
    if (_imagePopover) {
        [_imagePopover dismissPopoverAnimated:YES];
    } else {
        [picker dismissViewControllerAnimated:YES completion:nil];
    }
}

#pragma mark - Send

- (void)_sendTapped
{
    if (_isStreaming) {
        if ([_delegate respondsToSelector:@selector(composerDidTapStop:)]) {
            [_delegate composerDidTapStop:self];
        }
        return;
    }

    // v261129-fix: _textView.text 可能为 nil，trim 结果也是 nil；纯图片发送时
    // 会把 nil 传给 delegate。用空串兜底。
    NSString *rawText = _textView.text ?: @"";
    NSString *text = [rawText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0 && [_pendingImages count] == 0) return;
    [_textView resignFirstResponder];

    BOOL dt = [[self class] deepThinkingEnabled];
    BOOL ws = [[self class] webSearchEnabled];
    BOOL ig = [[self class] imageGenEnabled];
    NSArray *imgs = [_pendingImages count] > 0 ? [NSArray arrayWithArray:_pendingImages] : nil;

    if ([_delegate respondsToSelector:@selector(composer:didSendText:images:deepThinking:webSearch:imageGen:)]) {
        [_delegate composer:self didSendText:text images:imgs deepThinking:dt webSearch:ws imageGen:ig];
    }

    [self clearText];
}

#pragma mark - Pending-image thumbnail strip (v261129-7)

- (void)_rebuildThumbStrip
{
    // 清旧视图 —— v261129-7: 必须遍历副本，边枚举边 remove 会跳过元素，
    // 导致旧 cell 残留、其删除按钮 tag 是旧索引 → 点按删错图。
    NSArray *oldSubviews = [[_thumbStrip subviews] copy];
    for (UIView *v in oldSubviews) [v removeFromSuperview];
    [oldSubviews release];
    NSUInteger count = [_pendingThumbs count];
    _thumbStrip.hidden = (count == 0);
    if (count == 0) return;

    CGFloat y = 4.0f, side = 44.0f, gap = 8.0f, x = 4.0f;
    for (NSUInteger i = 0; i < count; i++) {
        id obj = [_pendingThumbs objectAtIndex:i];
        UIView *cell = [[[UIView alloc] initWithFrame:CGRectMake(x, y, side, side)] autorelease];
        cell.backgroundColor = [UIColor clearColor];
        if ([obj isKindOfClass:[UIImage class]]) {
            UIImageView *iv = [[[UIImageView alloc] initWithImage:(UIImage *)obj] autorelease];
            iv.frame = CGRectMake(0, 0, side, side);
            iv.contentMode = UIViewContentModeScaleAspectFill;
            iv.clipsToBounds = YES;
            iv.layer.cornerRadius = 5.0f;
            [cell addSubview:iv];
        } else {
            cell.backgroundColor = [UIColor darkGrayColor];
            cell.layer.cornerRadius = 5.0f;
        }
        // 透明预览按钮垫在缩略图上方、删除按钮下方（后添加的 del 在更上层，
        // 点右上角 X 不会误触预览）。
        UIButton *previewBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        previewBtn.frame = CGRectMake(0, 0, side, side);
        previewBtn.tag = (NSInteger)i;
        previewBtn.backgroundColor = [UIColor clearColor];
        [previewBtn addTarget:self action:@selector(_previewThumbTapped:)
              forControlEvents:UIControlEventTouchUpInside];
        [cell addSubview:previewBtn];

        // 删除按钮（右上角 X）
        UIButton *del = [UIButton buttonWithType:UIButtonTypeCustom];
        del.frame = CGRectMake(side - 18, -2, 20, 20);
        del.tag = (NSInteger)i;
        [del setTitle:@"✕" forState:UIControlStateNormal];
        del.titleLabel.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
        [del setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        del.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.65f];
        del.layer.cornerRadius = 10.0f;
        del.layer.masksToBounds = YES;
        [del addTarget:self action:@selector(_removeThumbTapped:)
              forControlEvents:UIControlEventTouchUpInside];
        [cell addSubview:del];
        [_thumbStrip addSubview:cell];
        x += side + gap;
    }
    [_thumbStrip setContentSize:CGSizeMake(x, kThumbStripH)];
    [self setNeedsLayout];
}

- (void)_previewThumbTapped:(UIButton *)sender
{
    NSUInteger idx = (NSUInteger)sender.tag;
    NSUInteger count = [_pendingImages count];
    if (count == 0) return;
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        id du = [_pendingImages objectAtIndex:i];
        if ([du isKindOfClass:[NSString class]]) {
            [items addObject:@{@"dataURL": du}];
        } else if (i < [_pendingThumbs count]) {
            id th = [_pendingThumbs objectAtIndex:i];
            if ([th isKindOfClass:[UIImage class]]) [items addObject:@{@"image": th}];
        }
    }
    if (items.count == 0) return;
    // Walk up responder chain to the presenting view controller.
    UIViewController *presenter = nil;
    UIResponder *r = [self nextResponder];
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) {
            presenter = (UIViewController *)r;
            break;
        }
        r = [r nextResponder];
    }
    if (!presenter) {
        for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
            if (w.rootViewController) { presenter = w.rootViewController; break; }
        }
    }
    if (!presenter) return;
    // Present on top of any currently presented VC so it covers keyboard chrome.
    UIViewController *top = presenter;
    while (top.presentedViewController) top = top.presentedViewController;
    NSInteger startIndex = (NSInteger)MIN(idx, (NSUInteger)(items.count - 1));
    [ImageViewerViewController presentFromViewController:top
                                                   items:items
                                            initialIndex:startIndex];
}

- (void)_removeThumbTapped:(UIButton *)sender
{
    NSUInteger idx = (NSUInteger)sender.tag;
    if (idx >= [_pendingImages count]) return;
    [_pendingImages removeObjectAtIndex:idx];
    if (idx < [_pendingThumbs count]) [_pendingThumbs removeObjectAtIndex:idx];
    [self _rebuildThumbStrip];
    // 徽标数字同步
    NSInteger imgCount = (NSInteger)[_pendingImages count];
    if (imgCount > 0) {
        _plusBadge.hidden = NO;
        _plusBadge.text = [NSString stringWithFormat:@"%d", (int)imgCount];
    } else {
        _plusBadge.hidden = YES;
    }
    // 高度可能变化（最后一张图删除）→ 触发高度重算
    [self textViewDidChange:_textView];
}

- (void)clearText
{
    // v261129-7: 递增 token，使所有在途压缩回调失效（防幽灵图）
    _imageLoadToken++;
    _textView.text = @"";
    [_pendingImages removeAllObjects];
    [_pendingThumbs removeAllObjects];
    [self _rebuildThumbStrip];
    [self refreshPlusButtonVisuals];
    [self textViewDidChange:_textView];
}

// v261206-BIG2(笔记13.25(8)): 首帧稳态测量 —— 走唯一的测量入口，把 frame
// 高度从创建时的 composerInitH(44) 校正到稳态 needed(38)，并设好
// _measuredTextH，消除首帧矮且偏上。
- (void)ensureInitialLayout
{
    [self _relayoutAndSyncHeight:YES];
    [self setNeedsLayout];
}

#pragma mark - UITextViewDelegate

- (void)textViewDidChange:(UITextView *)textView
{
    // v261203-9: 空文本且非生图模式才显示 placeholder。
    if (_placeholderLabel) {
        BOOL imageGen = [[self class] imageGenEnabled];
        _placeholderLabel.hidden = (textView.text.length > 0) || imageGen;
    }
    // v261217-COMPOSER: 测量与排版统一交给 ComposerLayout 单一入口
    // （宽度公式、ceil 取整、输入框/按钮/placeholder 定位全部同源）。
    [self _relayoutAndSyncHeight:YES];
}

- (void)dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    // v261202-4: 先摘掉 popover 的 delegate 再释放，避免其回调用到已半销毁的 self。
    if (_imagePopover) {
        _imagePopover.delegate = nil;
        [_imagePopover release];
        _imagePopover = nil;
    }
    [_textView release];
    [_fieldView release];
    [_measureTextView release];
    [_placeholderLabel release];  // v261203-9
    [_sendButton release];
    [_plusButton release];
    [_plusBadge release];
    [_pendingImages release];
    [_pendingThumbs release];
    [_thumbStrip release];
    [_fieldBorderUIColor release];
    _fieldBorderUIColor = nil;
    [_imageGenBgUIColor release];
    _imageGenBgUIColor = nil;
    [_imageGenBorderUIColor release];
    _imageGenBorderUIColor = nil;
    // v261202-4: 先 view 后 color —— _plusBadge 已在上方 release，其 layer
    // dealloc 对 CGColor 做 CFRelease 时宿主 UIColor 仍然存活。
    [_badgeBorderUIColor release];
    _badgeBorderUIColor = nil;
    [_badgeShadowUIColor release];
    _badgeShadowUIColor = nil;
    [super dealloc];
}

@end
