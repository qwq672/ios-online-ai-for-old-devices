//
//  ChatBubbleView.m
//  iOS6AIChat
//

#import "ChatBubbleView.h"
#import "iOS6Theme.h"
#import "DiagConfig.h"      // v261213-DIAG: 诊断开关（默认全关）
#import <QuartzCore/QuartzCore.h>

// v261216-B98: 背景绘制拆层。
// 旧实现在 ChatBubbleView 自身 drawRect 里按整条消息高度画气泡/AI 面板，
// 长回复时会在 cell 进入视口前分配整高 backing store（几千 pt × 2x）并做
// 整块光栅化，造成滚动到用户气泡/AI 卡片边界时卡一下。
// 现在：
//   · AI 文档面板走 CALayer（backgroundColor + cornerRadius + 细 rail /
//     顶部 1px 内阴影子视图），不再有整高 drawRect；
//   · 用户/错误气泡的矢量/模板绘制挪到小尺寸 art 子视图（高度只有气泡本身）；
//   · ChatBubbleView 自身不再实现 drawRect，不会为面板分配位图。
@interface ChatBubbleArtView : UIView
@property (nonatomic, assign) ChatBubbleView *owner;
@end

// v261217-SKEUO: 2011 拟物纸卡的高光/压暗小层。只画顶部/底部一条
// 渐层（高度 ~20-28pt），不生成整块面板大小的位图；圆角裁切与卡片一致。
@interface ChatPanelSheenView : UIView
{
    BOOL _bottom;
    CGFloat _cornerRadius;
}
@property (nonatomic, assign) BOOL bottom;
@property (nonatomic, assign) CGFloat cornerRadius;
@end

@implementation ChatPanelSheenView

@synthesize bottom=_bottom, cornerRadius=_cornerRadius;

- (id)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        // v261227-1: 拟物高光/压暗渐层内容与外观完全不变；气泡流式撑高时底部压暗条
        // 仅 origin.y 下移，TopLeft 模式直接复用 backing store 不再重画渐变，
        // 尺寸变化由 setFrame:/setBounds: 显式触发重绘。
        self.contentMode = UIViewContentModeTopLeft;
    }
    return self;
}

- (void)setFrame:(CGRect)frame
{
    CGSize oldSize = self.bounds.size;
    [super setFrame:frame];
    if (!CGSizeEqualToSize(oldSize, self.bounds.size)) {
        [self setNeedsDisplay];
    }
}

- (void)setBounds:(CGRect)bounds
{
    CGSize oldSize = self.bounds.size;
    [super setBounds:bounds];
    if (!CGSizeEqualToSize(oldSize, bounds.size)) {
        [self setNeedsDisplay];
    }
}

- (void)setBottom:(BOOL)bottom
{
    if (_bottom == bottom) return;
    _bottom = bottom;
    [self setNeedsDisplay];
}

- (void)setCornerRadius:(CGFloat)cornerRadius
{
    if (fabsf(_cornerRadius - cornerRadius) < 0.1f) return;
    _cornerRadius = cornerRadius;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect
{
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGRect b = self.bounds;
    if (b.size.width < 2.0f || b.size.height < 2.0f) return;

    CGFloat r = _cornerRadius;
    CGFloat maxR = MIN(b.size.width, b.size.height) / 2.0f;
    if (r > maxR) r = maxR;
    if (r < 0.0f) r = 0.0f;

    UIBezierPath *path = nil;
    if ([UIBezierPath respondsToSelector:
            @selector(bezierPathWithRoundedRect:byRoundingCorners:cornerRadii:)]) {
        path = _bottom
            ? [UIBezierPath bezierPathWithRoundedRect:b
                                    byRoundingCorners:(UIRectCornerBottomLeft | UIRectCornerBottomRight)
                                          cornerRadii:CGSizeMake(r, r)]
            : [UIBezierPath bezierPathWithRoundedRect:b
                                    byRoundingCorners:(UIRectCornerTopLeft | UIRectCornerTopRight)
                                          cornerRadii:CGSizeMake(r, r)];
    } else {
        path = [UIBezierPath bezierPathWithRect:b];
    }

    BOOL dark = [iOS6Theme isDarkMode];
    CGContextSaveGState(ctx);
    [path addClip];

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (cs) {
        UIColor *c0 = nil, *c1 = nil;
        if (_bottom) {
            c0 = [UIColor colorWithWhite:0.0f alpha:0.0f];
            c1 = [UIColor colorWithWhite:0.0f alpha:(dark ? 0.30f : 0.09f)];
        } else {
            // 顶部玻璃高光：上亮下透明
            c0 = [UIColor colorWithWhite:1.0f alpha:(dark ? 0.10f : 0.62f)];
            c1 = [UIColor colorWithWhite:1.0f alpha:0.0f];
        }
        CGColorRef g0 = CGColorRetain(c0.CGColor);
        CGColorRef g1 = CGColorRetain(c1.CGColor);
        if (g0 && g1) {
            const void *vals[] = { g0, g1 };
            CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 2,
                                              &kCFTypeArrayCallBacks);
            if (colors) {
                CGFloat locs[] = { 0.0f, 1.0f };
                CGGradientRef grad = CGGradientCreateWithColors(cs, colors, locs);
                if (grad) {
                    CGContextDrawLinearGradient(ctx, grad,
                        CGPointMake(CGRectGetMidX(b), CGRectGetMinY(b)),
                        CGPointMake(CGRectGetMidX(b), CGRectGetMaxY(b)), 0);
                    CGGradientRelease(grad);
                }
                CFRelease(colors);
            }
        }
        if (g1) CGColorRelease(g1);
        if (g0) CGColorRelease(g0);
        CGColorSpaceRelease(cs);
    }

    // 顶部 1px 内高光线（模拟玻璃/纸张厚度）
    if (!_bottom && r > 0.0f && b.size.width > 2.0f * r + 2.0f) {
        CGContextSetStrokeColorWithColor(ctx,
            [UIColor colorWithWhite:1.0f alpha:(dark ? 0.16f : 0.80f)].CGColor);
        CGContextSetLineWidth(ctx, 1.0f);
        CGContextMoveToPoint(ctx, r, 1.0f);
        CGContextAddLineToPoint(ctx, b.size.width - r, 1.0f);
        CGContextStrokePath(ctx);
    }
    CGContextRestoreGState(ctx);
}

@end

@interface ChatBubbleView () {
    // v261206: 记录上次 _applyRoleColors 时的主题，供 setRole 等值守卫判断
    // 主题是否已变（主题切换时 role 不变但颜色必须重算）。
    BOOL _colorsDarkMode;
    ChatBubbleArtView *_artView;
    UIView *_panelRail;
    UIView *_panelTopLine;
    ChatPanelSheenView *_panelGloss;
    ChatPanelSheenView *_panelBottomShade;
    CGFloat _lastShadowW, _lastShadowH, _lastShadowR;
    BOOL _layerPanelMode;
}
@property (nonatomic, retain) UIColor *fillColor;
@property (nonatomic, retain) UIColor *borderColor;
@property (nonatomic, retain) UIColor *shadowColor;
- (void)_drawArtInRect:(CGRect)rect;
@end

@implementation ChatBubbleArtView

@synthesize owner=_owner;

- (void)drawRect:(CGRect)rect
{
    if (_owner) [_owner _drawArtInRect:rect];
}

@end

@implementation ChatBubbleView

@synthesize role=_role, cornerRadius=_cornerRadius;
@synthesize tailSize=_tailSize, drawBackground=_drawBackground;
@synthesize documentPanel=_documentPanel;
@synthesize fillColor=_fillColor, borderColor=_borderColor, shadowColor=_shadowColor;

- (id)initWithFrame:(CGRect)frame
{
    if (self = [super initWithFrame:frame]) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;

        _artView = [[ChatBubbleArtView alloc] initWithFrame:self.bounds];
        _artView.owner = self;
        _artView.backgroundColor = [UIColor clearColor];
        _artView.opaque = NO;
        _artView.userInteractionEnabled = NO;
        _artView.contentMode = UIViewContentModeRedraw;
        _artView.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                     UIViewAutoresizingFlexibleHeight);
        [self addSubview:_artView];

        _panelRail = [[UIView alloc] initWithFrame:CGRectZero];
        _panelRail.backgroundColor = [UIColor clearColor];
        _panelRail.hidden = YES;
        _panelRail.userInteractionEnabled = NO;
        [self addSubview:_panelRail];

        _panelTopLine = [[UIView alloc] initWithFrame:CGRectZero];
        _panelTopLine.backgroundColor = [UIColor clearColor];
        _panelTopLine.hidden = YES;
        _panelTopLine.userInteractionEnabled = NO;
        [self addSubview:_panelTopLine];

        // v261217-SKEUO: 经典模式顶部高光/底部压暗渐层
        _panelGloss = [[ChatPanelSheenView alloc] initWithFrame:CGRectZero];
        _panelGloss.bottom = NO;
        _panelGloss.hidden = YES;
        [self addSubview:_panelGloss];

        _panelBottomShade = [[ChatPanelSheenView alloc] initWithFrame:CGRectZero];
        _panelBottomShade.bottom = YES;
        _panelBottomShade.hidden = YES;
        [self addSubview:_panelBottomShade];

        // v261129-UI: 与 iOS6Theme 气泡模板几何一致（r20 / 尾巴 11pt）
        _cornerRadius = 20.0f;
        _tailSize = CGSizeMake(14.0f, 11.0f);
        _role = BubbleRoleUser;
        _drawBackground = YES; // default: draw bubble background
        _documentPanel = NO;
        [self _applyRoleColors];
    }
    return self;
}

- (void)setNeedsDisplay
{
    [_artView setNeedsDisplay];
}

- (void)setNeedsDisplayInRect:(CGRect)rect
{
    [_artView setNeedsDisplayInRect:rect];
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    _artView.frame = self.bounds;
    if (_layerPanelMode) {
        CGFloat w = self.bounds.size.width;
        CGFloat h = self.bounds.size.height;
        CGFloat r = self.layer.cornerRadius;
        if (_panelRail && !_panelRail.hidden) {
            CGFloat railY = 1.0f + r + 2.0f;
            CGFloat railH = (h - 2.0f) - 2.0f * (r + 2.0f);
            if (railH < 0.0f) railH = 0.0f;
            _panelRail.frame = CGRectMake(4.0f, railY, 2.0f, railH);
        }
        if (_panelTopLine && !_panelTopLine.hidden) {
            CGFloat tw = w - 2.0f * r;
            if (tw < 0.0f) tw = 0.0f;
            _panelTopLine.frame = CGRectMake(r, 1.0f, tw, 1.0f);
        }
        if (_panelGloss && !_panelGloss.hidden) {
            CGFloat gh = MIN(28.0f, h);
            _panelGloss.frame = CGRectMake(0.0f, 0.0f, w, gh);
            _panelGloss.cornerRadius = r;
        }
        if (_panelBottomShade && !_panelBottomShade.hidden) {
            CGFloat sh = MIN(18.0f, h);
            _panelBottomShade.frame = CGRectMake(0.0f, h - sh, w, sh);
            _panelBottomShade.cornerRadius = r;
        }
        if (self.layer.shadowOpacity > 0.0f && w > 1.0f && h > 1.0f) {
            // v261227-1: 尺寸/圆角未变时复用已有 shadowPath，避免流式每次 layout 都
            // 分配 UIBezierPath + CGPath 并触发 layer 阴影重栅格化；形状参数完全不变。
            if (fabsf(w - _lastShadowW) > 0.01f || fabsf(h - _lastShadowH) > 0.01f ||
                fabsf(r - _lastShadowR) > 0.01f || self.layer.shadowPath == NULL) {
                UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:self.bounds
                                                                  cornerRadius:r];
                self.layer.shadowPath = bp.CGPath;
                _lastShadowW = w;
                _lastShadowH = h;
                _lastShadowR = r;
            }
        }
    }
}

// 同步 AI 文档面板的图层化外观（flat: 纯色 + 左 rail；iOS6 经典: 拟物玻璃
// 纸卡：细边 + 柔和投影 + 顶部高光渐层 + 底部压暗 + 顶部 1px 内阴影）。
// 用户/错误气泡走 artView（经典=预渲染光泽气泡图，扁平=纯色矢量）。
- (void)_syncLayerPanelAppearance
{
    BOOL panel = (_documentPanel && _drawBackground);
    if (panel) {
        BOOL wasPanel = _layerPanelMode;
        _layerPanelMode = YES;
        if (!wasPanel) {
            // 清掉旧气泡位图，避免复用后残留矢量绘制内容。
            self.layer.contents = nil;
            _artView.hidden = YES;
        }
        self.backgroundColor = [UIColor clearColor];
        CGFloat w = self.bounds.size.width;
        CGFloat h = self.bounds.size.height;
        CGFloat r = _cornerRadius;
        CGFloat maxR = MIN(w, h) / 2.0f;
        if (maxR > 0.0f && r > maxR) r = maxR;
        if (r < 0.0f) r = 0.0f;
        self.layer.cornerRadius = r;
        self.layer.backgroundColor = [_fillColor CGColor];
        self.layer.masksToBounds = NO;

        BOOL flat = [iOS6Theme isFlatUI];
        if (flat) {
            // iOS7+ 扁平：纯色 + 左 rail，无边框/阴影/高光
            self.layer.borderWidth = 0.0f;
            self.layer.borderColor = NULL;
            self.layer.shadowOpacity = 0.0f;
            self.layer.shadowPath = NULL;
            _panelRail.hidden = NO;
            _panelRail.backgroundColor = [[iOS6Theme secondaryTextColor]
                                          colorWithAlphaComponent:0.22f];
            _panelTopLine.hidden = YES;
            _panelGloss.hidden = YES;
            _panelBottomShade.hidden = YES;
        } else {
            // iOS5/6 经典拟物纸卡（v261217-SKEUO）
            self.layer.borderWidth = 1.0f;
            self.layer.borderColor = _borderColor ? [_borderColor CGColor] : NULL;
            self.layer.shadowColor = [UIColor blackColor].CGColor;
            self.layer.shadowOpacity = [iOS6Theme isDarkMode] ? 0.40f : 0.15f;
            self.layer.shadowRadius = 3.0f;
            self.layer.shadowOffset = CGSizeMake(0.0f, 1.5f);
            _panelRail.hidden = YES;
            _panelTopLine.hidden = NO;
            _panelTopLine.backgroundColor = [UIColor colorWithWhite:0.0f
                alpha:([iOS6Theme isDarkMode] ? 0.30f : 0.10f)];
            _panelGloss.hidden = NO;
            _panelBottomShade.hidden = NO;
            _panelGloss.cornerRadius = r;
            _panelBottomShade.cornerRadius = r;
            // TopLeft contentMode 下主题/深浅色切换仍主动刷新拟物渐层颜色
            [_panelGloss setNeedsDisplay];
            [_panelBottomShade setNeedsDisplay];
        }
        [self setNeedsLayout];
    } else {
        BOOL wasPanel = _layerPanelMode;
        _layerPanelMode = NO;
        self.layer.backgroundColor = NULL;
        self.layer.cornerRadius = 0.0f;
        self.layer.borderWidth = 0.0f;
        self.layer.borderColor = NULL;
        self.layer.shadowOpacity = 0.0f;
        self.layer.shadowPath = NULL;
        _panelRail.hidden = YES;
        _panelTopLine.hidden = YES;
        _panelGloss.hidden = YES;
        _panelBottomShade.hidden = YES;
        if (wasPanel) {
            _artView.hidden = NO;
            [_artView setNeedsDisplay];
        }
    }
}

- (void)_refreshAppearance
{
    [self _syncLayerPanelAppearance];
    if (!_layerPanelMode) {
        [_artView setNeedsDisplay];
    }
}

// v261207-FIX (笔记13.35/渲染审查 H3)：tailSize/drawBackground 原本是
// @synthesize 直写 ivar，不走 setNeedsDisplay。错误卡↔普通 AI 等只变 tail
// 的组合会留下旧形状。补等值守卫 setter，与 role/cornerRadius 一致。
- (void)setTailSize:(CGSize)tailSize
{
    if (CGSizeEqualToSize(_tailSize, tailSize)) return;
    _tailSize = tailSize;
    [self _refreshAppearance];
}

- (void)setDrawBackground:(BOOL)drawBackground
{
    if (_drawBackground == drawBackground) return;
    _drawBackground = drawBackground;
    [self _refreshAppearance];
}

- (void)setDocumentPanel:(BOOL)documentPanel
{
    if (_documentPanel == documentPanel) return;
    _documentPanel = documentPanel;
    [self _refreshAppearance];
}

- (void)setCornerRadius:(CGFloat)cornerRadius
{
    if (_cornerRadius == cornerRadius) return;
    _cornerRadius = cornerRadius;
    [self _refreshAppearance];
}

- (void)setRole:(BubbleRole)role
{
    // v261206-FIX (笔记13.30 滑动卡顿)：cell 复用时 applyMessage 每次都设
    // _bubble.role，旧实现无条件 _applyRoleColors（release/retain 3 个 UIColor）
    // + setNeedsDisplay → 每次滚入都重画整块 AI 面板 vector 渐变。绝大多数
    // 复用 role 且主题都不变，直接跳过，纯收益、不改变任何视觉。
    // 主题切换时 darkMode 变化 → 即使 role 相同也必须重算颜色，故一并比较。
    if (_role == role && _colorsDarkMode == [iOS6Theme isDarkMode]) return;
    _role = role;
    [self _applyRoleColors];
}

- (void)_applyRoleColors
{
    // v261025-5: snapshot-and-nil pattern — release old colors, set ivars
    // to nil BEFORE the new retain runs, so a mid-call failure (rare but
    // possible under memory pressure) leaves the ivars in a clean state
    // instead of holding a dangling pointer. The user-reported
    // -[ChatBubbleView dealloc +210] crash family was triggered by exactly
    // this: an early return between release and re-assign left _shadowColor
    // dangling, and the eventual dealloc tried to release it again.
    UIColor *oldFill = [_fillColor retain];
    UIColor *oldBorder = [_borderColor retain];
    UIColor *oldShadow = [_shadowColor retain];
    [_fillColor release];
    [_borderColor release];
    [_shadowColor release];
    _fillColor = nil;
    _borderColor = nil;
    _shadowColor = nil;
    if (_role == BubbleRoleUser) {
        _fillColor = [[iOS6Theme bubbleUserColor] retain];
        _borderColor = [[iOS6Theme bubbleUserBorderColor] retain];
    } else if (_role == BubbleRoleError) {
        // v261025-32: red-tinted error bubble — distinct from normal AI.
        // v261103-1: dark-mode aware — light mode keeps the warm pink tint,
        // dark mode uses a deep red on charcoal so the error reads as
        // "danger" without blowing out the eye in low-light.
        if ([iOS6Theme isDarkMode]) {
            _fillColor = [[UIColor colorWithRed:0.22f green:0.10f blue:0.10f alpha:1.0f] retain];
            _borderColor = [[UIColor colorWithRed:0.70f green:0.25f blue:0.25f alpha:0.85f] retain];
        } else {
            _fillColor = [[UIColor colorWithRed:0.96f green:0.92f blue:0.92f alpha:1.0f] retain];
            _borderColor = [[UIColor colorWithRed:0.85f green:0.30f blue:0.30f alpha:0.6f] retain];
        }
    } else {
        // iOS 6: white glass card; iOS 7+: flat grouped surface.
        _fillColor = [[iOS6Theme assistantPanelColor] retain];
        _borderColor = [[iOS6Theme bubbleAssistantBorderColor] retain];
    }
    _shadowColor = [[UIColor colorWithRed:0 green:0 blue:0 alpha:0.18f] retain];
    // v261206: 记录主题，供 setRole 等值守卫判断（主题切换需重算颜色）。
    _colorsDarkMode = [iOS6Theme isDarkMode];
    [oldFill release];
    [oldBorder release];
    [oldShadow release];
    [self _refreshAppearance];
}

// v261114: AI document panel.
// v261129-UI: iOS6 下 AI 也用「气泡」——复用 stretchableBubbleImageForUser:NO
// 的白色玻璃模板（渐变 + 晶莹 + 尖尾）。AI 消息高度计算含 safety=30 缓冲，
// 尾巴落在缓冲里不会盖字，因此完全不用改布局/宽度/思考卡片逻辑。iOS7+ 仍
// 走扁平纯色 panel（下面 flat 分支）。
- (void)_drawDocumentPanelInRect:(CGRect)rect
{
    if (CGRectGetWidth(rect) < 12.0f || CGRectGetHeight(rect) < 12.0f) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    // v261205 防回归：iOS5 上超高 rect（数千 pt）做渐变/裁剪时，CoreGraphics
    // 在 libRIP 光栅化阶段曾触发 SIGSEGV（真机日志 1201/1130 的
    // _drawDocumentPanelInRect + CGContextDrawImage）。当前已是纯 vector，
    // 但仍对异常超高做护栏：超过 8192pt 时只画纯色底，跳过渐变/gloss/rim，
    // 保证极端长回答不会因绘制复杂度崩在同一处。
    if (CGRectGetHeight(rect) > 8192.0f) {
        [[iOS6Theme chatBackgroundColor] setFill];
        CGContextFillRect(ctx, rect);
        return;
    }

    // v261213-DIAG: 开关 kDiagNoPanelGradient 打开时 AI 面板只画纯色，
    // 用于验证"划到用户气泡前必经的 AI 长面板 vector 重绘"是否是顿一下的来源。
    if (DiagOn(kDiagNoPanelGradient)) {
        [[iOS6Theme assistantPanelColor] setFill];
        CGContextFillRect(ctx, rect);
        return;
    }

    CGRect body = CGRectInset(rect, 1.0f, 1.0f);
    CGFloat r = _cornerRadius;
    CGFloat maxR = MIN(CGRectGetWidth(body), CGRectGetHeight(body)) / 2.0f;
    if (r > maxR) r = maxR;
    if (r < 0) r = 0;
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:body
                                                       cornerRadius:r];

    if ([iOS6Theme isFlatUI]) {
        // iOS 7+: 扁平纯色卡片 + 左侧中性 rail（tint 只留给交互元素）
        [_fillColor setFill];
        [path fill];
        CGContextSaveGState(ctx);
        [path addClip];
        UIColor *rail = [[iOS6Theme secondaryTextColor] colorWithAlphaComponent:0.22f];
        [rail setFill];
        CGFloat railX = CGRectGetMinX(body) + 3.0f;
        CGFloat railY = CGRectGetMinY(body) + r + 2.0f;
        CGFloat railH = CGRectGetHeight(body) - 2.0f * (r + 2.0f);
        if (railH > 0) CGContextFillRect(ctx, CGRectMake(railX, railY, 2.0f, railH));
        CGContextRestoreGState(ctx);
        return;
    }

    // v261130 P0: 不再把 stretchableBubbleImageForUser:NO blit 到本面板。
    // AI 文档面板高度随正文增长可达数千 pt，带 cap 的 stretchable image
    // 画到这种超高 rect 会在 CGContextDrawImage 里 SIGSEGV（见用户崩溃栈）。
    // 改为纯 vector 玻璃白卡：渐变/gloss/rim/hairline 对任意高度稳定，
    // 且面板无尖尾 —— 更像「装裱内容的卡片」而非放大的聊天气泡。
    UIColor *topC = _fillColor;
    UIColor *midC = [iOS6Theme darkerColor:topC by:0.03f];
    UIColor *botC = [iOS6Theme darkerColor:topC by:0.07f];

    // 投影
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0f, 1.5f), 3.0f,
                                [UIColor colorWithWhite:0.0f alpha:0.16f].CGColor);
    CGContextSetFillColorWithColor(ctx, [topC CGColor]);
    CGContextAddPath(ctx, path.CGPath);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (cs) {
        CGColorRef c0 = CGColorRetain(topC.CGColor);
        CGColorRef c1 = CGColorRetain(midC.CGColor);
        CGColorRef c2 = CGColorRetain(botC.CGColor);
        if (c0 && c1 && c2) {
            const void *vals[] = { c0, c1, c2 };
            CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 3,
                                              &kCFTypeArrayCallBacks);
            if (colors) {
                CGFloat locs[] = { 0.0f, 0.42f, 1.0f };
                CGGradientRef grad = CGGradientCreateWithColors(cs, colors, locs);
                if (grad) {
                    CGContextDrawLinearGradient(ctx, grad,
                        CGPointMake(CGRectGetMidX(body), CGRectGetMinY(body)),
                        CGPointMake(CGRectGetMidX(body), CGRectGetMaxY(body)), 0);
                    CGGradientRelease(grad);
                }
                CFRelease(colors);
            }
        }
        if (c2) CGColorRelease(c2);
        if (c1) CGColorRelease(c1);
        if (c0) CGColorRelease(c0);
        CGColorSpaceRelease(cs);
    }
    // 顶部玻璃 gloss（固定 18pt，不随面板高度拉伸）
    CGColorSpaceRef gs = CGColorSpaceCreateDeviceRGB();
    if (gs) {
        CGFloat ga = [iOS6Theme isDarkMode] ? 0.10f : 0.26f;
        CGColorRef g0 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:ga].CGColor);
        CGColorRef g1 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:0.0f].CGColor);
        if (g0 && g1) {
            const void *gv[] = { g0, g1 };
            CFArrayRef gc = CFArrayCreate(kCFAllocatorDefault, gv, 2,
                                          &kCFTypeArrayCallBacks);
            if (gc) {
                CGFloat gl[] = { 0.0f, 1.0f };
                CGGradientRef gg = CGGradientCreateWithColors(gs, gc, gl);
                if (gg) {
                    CGContextDrawLinearGradient(ctx, gg,
                        CGPointMake(0.0f, CGRectGetMinY(body)),
                        CGPointMake(0.0f, CGRectGetMinY(body) + 18.0f), 0);
                    CGGradientRelease(gg);
                }
                CFRelease(gc);
            }
        }
        if (g1) CGColorRelease(g1);
        if (g0) CGColorRelease(g0);
        CGColorSpaceRelease(gs);
    }
    // 内边缘 rim：被 clip 裁成内侧一圈，做出玻璃厚度
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0f
        alpha:([iOS6Theme isDarkMode] ? 0.14f : 0.30f)].CGColor);
    CGContextSetLineWidth(ctx, 4.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    // hairline 描边
    if (_borderColor) {
        CGContextSetStrokeColorWithColor(ctx, [_borderColor CGColor]);
        CGContextSetLineWidth(ctx, 1.0f);
        CGContextAddPath(ctx, path.CGPath);
        CGContextStrokePath(ctx);
    }
}

// v261217-IOS6MSG: 经典用户气泡重绘 —— 按 iOS 6 自带「信息」气泡的样子
// 用矢量直接画：圆角气泡 + 右下小尾巴（单行/多行同一形状，不会被模板裁切）
// + 三段玻璃渐变 + 顶部光泽带 + 顶部内高光 + 细描边 + 柔和投影。
// 不依赖固定 78pt 高的拉伸模板图（短气泡会被上下 cap 挤坏/裁掉）。
- (void)_drawClassicUserBubbleInRect:(CGRect)rect
{
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGRect b = self.bounds;
    if (b.size.width < 10.0f || b.size.height < 10.0f) return;

    BOOL dark = [iOS6Theme isDarkMode];
    const CGFloat margin = 2.0f;   // 投影与描边留白
    CGFloat tailH = (_tailSize.width > 0 && _tailSize.height > 0)
        ? _tailSize.height : 0.0f;
    if (tailH > 0.0f && tailH < 6.0f) tailH = 6.0f;

    CGRect body = CGRectMake(margin, margin,
                             b.size.width - 2 * margin,
                             b.size.height - 2 * margin - tailH);
    if (body.size.height < 8.0f) body.size.height = 8.0f;
    CGFloat r = self.cornerRadius;
    CGFloat maxR = MIN(body.size.width, body.size.height) / 2.0f;
    if (r > maxR) r = maxR;
    if (r < 0.0f) r = 0.0f;

    CGFloat bodyL = body.origin.x, bodyT = body.origin.y;
    CGFloat bodyR = body.origin.x + body.size.width;
    CGFloat bodyB = body.origin.y + body.size.height;

    // ---- 单一路径：圆角主体 + 右下尾巴（避免叠路径描边出现接缝）----
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(bodyL + r, bodyT)];
    [path addLineToPoint:CGPointMake(bodyR - r, bodyT)];
    [path addArcWithCenter:CGPointMake(bodyR - r, bodyT + r) radius:r
                 startAngle:-M_PI_2 endAngle:0 clockwise:YES];
    if (tailH > 0.0f) {
        // 右缘下行到尾巴上方 → 向右下弯出尖角 → 收回底边
        [path addLineToPoint:CGPointMake(bodyR, bodyB - MIN(r, body.size.height * 0.45f))];
        [path addQuadCurveToPoint:CGPointMake(bodyR - 1.0f, bodyB + tailH)
                      controlPoint:CGPointMake(bodyR, bodyB + tailH * 0.45f)];
        [path addQuadCurveToPoint:CGPointMake(bodyR - 16.0f, bodyB)
                      controlPoint:CGPointMake(bodyR - 4.0f, bodyB + tailH * 0.20f)];
    } else {
        [path addLineToPoint:CGPointMake(bodyR, bodyB - r)];
        [path addArcWithCenter:CGPointMake(bodyR - r, bodyB - r) radius:r
                     startAngle:0 endAngle:M_PI_2 clockwise:YES];
    }
    [path addLineToPoint:CGPointMake(bodyL + r, bodyB)];
    [path addArcWithCenter:CGPointMake(bodyL + r, bodyB - r) radius:r
                 startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
    [path addLineToPoint:CGPointMake(bodyL, bodyT + r)];
    [path addArcWithCenter:CGPointMake(bodyL + r, bodyT + r) radius:r
                 startAngle:M_PI endAngle:-M_PI_2 clockwise:YES];
    [path closePath];

    // 青瓷绿三段渐变（固定色，不随 accent 主题漂移；暗色降亮度）
    UIColor *topC = [iOS6Theme colorWithHex:(dark ? @"#3C6258" : @"#A6CFC3")];
    UIColor *midC = [iOS6Theme colorWithHex:(dark ? @"#315349" : @"#8CBBAC")];
    UIColor *botC = [iOS6Theme colorWithHex:(dark ? @"#27433B" : @"#70A292")];
    UIColor *borderC = [iOS6Theme colorWithHex:(dark ? @"#3C5F55" : @"#618E7F")];

    // 1) 投影
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0f, 1.5f), 2.5f,
        [UIColor colorWithWhite:0.0f alpha:(dark ? 0.40f : 0.22f)].CGColor);
    CGContextSetFillColorWithColor(ctx, [midC CGColor]);
    CGContextAddPath(ctx, path.CGPath);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    // 2) 渐变 + 顶光（整体裁切到气泡路径内）
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        if (cs) {
            CGColorRef c0 = CGColorRetain(topC.CGColor);
            CGColorRef c1 = CGColorRetain(midC.CGColor);
            CGColorRef c2 = CGColorRetain(botC.CGColor);
            if (c0 && c1 && c2) {
                const void *vals[] = { c0, c1, c2 };
                CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 3,
                                                  &kCFTypeArrayCallBacks);
                if (colors) {
                    CGFloat locs[] = { 0.0f, 0.45f, 1.0f };
                    CGGradientRef grad = CGGradientCreateWithColors(cs, colors, locs);
                    if (grad) {
                        CGContextDrawLinearGradient(ctx, grad,
                            CGPointMake(CGRectGetMidX(body), bodyT),
                            CGPointMake(CGRectGetMidX(body), bodyB), 0);
                        CGGradientRelease(grad);
                    }
                    CFRelease(colors);
                }
            }
            if (c2) CGColorRelease(c2);
            if (c1) CGColorRelease(c1);
            if (c0) CGColorRelease(c0);
            CGColorSpaceRelease(cs);
        }
        // 顶部光泽带（iOS6 Messages 风格：短气泡覆盖大半、长气泡固定约一行高）
        CGFloat glossH = MIN(body.size.height * 0.55f, 22.0f);
        CGRect gloss = CGRectMake(bodyL + 0.5f, bodyT + 0.5f,
                                  body.size.width - 1.0f, glossH);
        if (gloss.size.height > 2.0f) {
            UIBezierPath *gp = [UIBezierPath bezierPathWithRoundedRect:gloss
                                                          cornerRadius:MAX(r - 1.0f, 2.0f)];
            [gp addClip];
            CGColorSpaceRef gs = CGColorSpaceCreateDeviceRGB();
            if (gs) {
                CGColorRef g0 = CGColorRetain([UIColor colorWithWhite:1.0f
                    alpha:(dark ? 0.16f : 0.58f)].CGColor);
                CGColorRef g1 = CGColorRetain([UIColor colorWithWhite:1.0f
                    alpha:(dark ? 0.03f : 0.16f)].CGColor);
                if (g0 && g1) {
                    const void *gv[] = { g0, g1 };
                    CFArrayRef gc = CFArrayCreate(kCFAllocatorDefault, gv, 2,
                                                  &kCFTypeArrayCallBacks);
                    if (gc) {
                        CGFloat gl[] = { 0.0f, 1.0f };
                        CGGradientRef gg = CGGradientCreateWithColors(gs, gc, gl);
                        if (gg) {
                            CGContextDrawLinearGradient(ctx, gg,
                                CGPointMake(CGRectGetMidX(gloss), CGRectGetMinY(gloss)),
                                CGPointMake(CGRectGetMidX(gloss), CGRectGetMaxY(gloss)), 0);
                            CGGradientRelease(gg);
                        }
                        CFRelease(gc);
                    }
                }
                if (g1) CGColorRelease(g1);
                if (g0) CGColorRelease(g0);
                CGColorSpaceRelease(gs);
            }
        }
        // 顶部 1px 内高光
        if (body.size.width > 2.0f * r + 2.0f) {
            [[UIColor colorWithWhite:1.0f alpha:(dark ? 0.14f : 0.75f)] setStroke];
            UIBezierPath *hl = [UIBezierPath bezierPath];
            [hl moveToPoint:CGPointMake(bodyL + r, bodyT + 1.0f)];
            [hl addLineToPoint:CGPointMake(bodyR - r, bodyT + 1.0f)];
            [hl setLineWidth:1.0f];
            [hl stroke];
        }
    }
    CGContextRestoreGState(ctx);

    // 3) 细描边
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, [borderC CGColor]);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

- (void)_drawArtInRect:(CGRect)rect
{
    // 面板由 CALayer 绘制；art 视图只画用户/错误气泡与旧矢量兜底。
    if (!_drawBackground || _documentPanel) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    // v261217-IOS6MSG: 经典用户气泡改为按尺寸矢量绘制（iOS6 信息气泡样式），
    // 不再用固定 78pt 高的拉伸模板（短气泡会被 cap 挤坏/裁切）。
    BOOL flatUI = [iOS6Theme isFlatUI];
    if (!flatUI && self.role == BubbleRoleUser) {
        [self _drawClassicUserBubbleInRect:rect];
        return;
    }

    // v261025-4: PRE-RENDERED stretchable bubble. The gradient body,
    // fixed-height gloss band, inner highlight, hairline border, baked
    // drop shadow AND the tail all live in ONE cached template image
    // (built once per role per theme in iOS6Theme, caps 30/40 so the
    // tail and corners never stretch). drawRect is now a single blit —
    // the old code re-ran gradient + live shadow CoreGraphics on EVERY
    // frame of every bubble, which was the biggest scrolling cost on
    // iPhone 3GS.
    // iOS 7+: never build/blit the iOS 6 glossy template (gradient + gloss
    // + baked shadow). Flat design uses the vector path below.
    UIImage *tmpl = nil;
    if (!flatUI) {
        tmpl = [iOS6Theme stretchableBubbleImageForUser:
                    (self.role == BubbleRoleUser)];
    }
    // v261025-32: error role skips template — uses vector fallback with
    // red fill/border colors set in _applyRoleColors.
    if (self.role == BubbleRoleError) tmpl = nil;
    // v261113: AI panel 不用 stretchable image（image 里有 tail，
    // 设 tailSize=(0,0) 不会去掉 image 里 baked 的 tail）
    // AI panel 走 iOS 7+ 扁平路径 或 iOS 6 vector fallback（都不画 tail）
    if (self.role == BubbleRoleAssistant && _tailSize.width == 0) tmpl = nil;
    if (tmpl) {
        [tmpl drawInRect:self.bounds];
        return;
    }

    // v261112-5 / v261113: iOS 7+ 扁平渲染 — solid fill + rounded body,
    // optional flat (non-glossy) tail, no gradient/shadow/highlight.
    if (flatUI) {
        CGRect body = CGRectInset(self.bounds, 1.0f, 1.0f);
        CGFloat tailH = (_tailSize.width > 0 && _tailSize.height > 0)
            ? _tailSize.height : 0.0f;
        body.size.height -= tailH;
        if (body.size.height < 8.0f) body.size.height = 8.0f;
        CGFloat r = _cornerRadius;
        if (r > body.size.height / 2.0f) r = body.size.height / 2.0f;

        if (tailH > 0) {
            // Union of the rounded body and a flat tail triangle.
            UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:body
                                                               cornerRadius:r];
            UIBezierPath *tail = [UIBezierPath bezierPath];
            if (self.role == BubbleRoleUser) {
                [tail moveToPoint:CGPointMake(CGRectGetMaxX(body) - 22.0f,
                                              CGRectGetMaxY(body))];
                [tail addLineToPoint:CGPointMake(CGRectGetMaxX(body) - 4.0f,
                                                 CGRectGetMaxY(body) + tailH)];
                [tail addLineToPoint:CGPointMake(CGRectGetMaxX(body) - 12.0f,
                                                 CGRectGetMaxY(body))];
            } else {
                [tail moveToPoint:CGPointMake(CGRectGetMinX(body) + 22.0f,
                                              CGRectGetMaxY(body))];
                [tail addLineToPoint:CGPointMake(CGRectGetMinX(body) + 4.0f,
                                                 CGRectGetMaxY(body) + tailH)];
                [tail addLineToPoint:CGPointMake(CGRectGetMinX(body) + 12.0f,
                                                 CGRectGetMaxY(body))];
            }
            [tail closePath];
            [path appendPath:tail];
            [_fillColor setFill];
            [path fill];
            // v261202-4: 扁平用户气泡也加 0.5pt hairline —— 旧代码只 fill
            // 不 stroke，浅色 iOS7 下 #D1D1D6 气泡贴 #ECE8E0 背景边界很弱。
            // 与无尾 AI 卡片的描边规则一致。
            if (_borderColor) {
                [_borderColor setStroke];
                [path setLineWidth:0.5f];
                [path stroke];
            }
        } else {
            // AI panel / error card: borderless-looking flat rounded card
            // with a single hairline for edge definition on light surfaces.
            UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:body
                                                               cornerRadius:r];
            [_fillColor setFill];
            [path fill];
            if (_borderColor) {
                [_borderColor setStroke];
                [path setLineWidth:0.5f];
                [path stroke];
            }
        }
        return;
    }

    // ---- Fallback (template draw failed): legacy vector drawing -------
    BubbleRole role = _role;
    BOOL isUser = (role == BubbleRoleUser);

    // Inset for the rounded body so there's room for the tail + shadow.
    CGFloat tailH = _tailSize.height;
    CGRect body = CGRectInset(rect, 2.0f, 2.0f);
    body.size.height -= tailH;
    if (body.size.height < 8) body.size.height = 8;

    // --- Drop shadow ---
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0f, 1.5f), 3.0f, [_shadowColor CGColor]);

    // Build a path that combines the body rect and the tail triangle.
    UIBezierPath *path = [UIBezierPath bezierPath];
    CGFloat r = _cornerRadius;
    CGRect inset = CGRectInset(body, r, r);

    // Start at top-left after corner
    CGPoint topLeft = CGPointMake(body.origin.x + r, body.origin.y);
    [path moveToPoint:topLeft];

    // Top edge to top-right before corner
    [path addLineToPoint:CGPointMake(body.origin.x + body.size.width - r, body.origin.y)];

    // Top-right corner
    [path addArcWithCenter:CGPointMake(body.origin.x + body.size.width - r,
                                       body.origin.y + r)
                      radius:r
                  startAngle:-M_PI_2
                    endAngle:0
                   clockwise:YES];

    // Right edge down to tail start
    CGFloat tailBaseX = isUser ? (body.origin.x + body.size.width - 22.0f)
                               : (body.origin.x + 22.0f);
    if (isUser) {
        // Tail on bottom-right
        [path addLineToPoint:CGPointMake(body.origin.x + body.size.width,
                                          body.origin.y + body.size.height - r)];
        // Bottom-right corner
        [path addArcWithCenter:CGPointMake(body.origin.x + body.size.width - r,
                                            body.origin.y + body.size.height - r)
                          radius:r
                      startAngle:0
                        endAngle:M_PI_2
                       clockwise:YES];
        // Tail base X (closer to right side)
        [path addLineToPoint:CGPointMake(body.origin.x + body.size.width - 14.0f,
                                          body.origin.y + body.size.height)];
        // Tail tip
        [path addLineToPoint:CGPointMake(body.origin.x + body.size.width - 4.0f,
                                          body.origin.y + body.size.height + tailH)];
        // Back to left of tail
        [path addLineToPoint:CGPointMake(body.origin.x + body.size.width - 22.0f,
                                          body.origin.y + body.size.height)];
        // Bottom-left edge to corner
        [path addLineToPoint:CGPointMake(body.origin.x + r,
                                          body.origin.y + body.size.height)];
        // Bottom-left corner
        [path addArcWithCenter:CGPointMake(body.origin.x + r,
                                            body.origin.y + body.size.height - r)
                          radius:r
                      startAngle:M_PI_2
                        endAngle:M_PI
                       clockwise:YES];
    } else {
        // Tail on bottom-left (v261113: skip tail if tailSize.width==0)
        [path addLineToPoint:CGPointMake(body.origin.x + body.size.width,
                                          body.origin.y + body.size.height - r)];
        // Bottom-right corner
        [path addArcWithCenter:CGPointMake(body.origin.x + body.size.width - r,
                                            body.origin.y + body.size.height - r)
                          radius:r
                      startAngle:0
                        endAngle:M_PI_2
                       clockwise:YES];
        if (_tailSize.width > 0) {
            // Tail nub on the left
            [path addLineToPoint:CGPointMake(body.origin.x + 22.0f,
                                              body.origin.y + body.size.height)];
            [path addLineToPoint:CGPointMake(body.origin.x + 4.0f,
                                              body.origin.y + body.size.height + tailH)];
            [path addLineToPoint:CGPointMake(body.origin.x + 14.0f,
                                              body.origin.y + body.size.height)];
        }
        [path addLineToPoint:CGPointMake(body.origin.x + r,
                                          body.origin.y + body.size.height)];
        // Bottom-left corner
        [path addArcWithCenter:CGPointMake(body.origin.x + r,
                                            body.origin.y + body.size.height - r)
                          radius:r
                      startAngle:M_PI_2
                        endAngle:M_PI
                       clockwise:YES];
    }

    // Left edge up to start
    [path addLineToPoint:CGPointMake(body.origin.x,
                                      body.origin.y + r)];
    // Top-left corner
    [path addArcWithCenter:CGPointMake(body.origin.x + r,
                                        body.origin.y + r)
                      radius:r
                  startAngle:M_PI
                    endAngle:-M_PI_2
                   clockwise:YES];

    [path closePath];

    // Fill: a subtle vertical gradient (lighter top, slightly darker bottom)
    CGContextSaveGState(ctx);
    [path addClip];

    UIColor *topCol = _fillColor;
    UIColor *botCol = [iOS6Theme darkerColor:_fillColor by:0.06f];
    CGRect gradRect = body;
    // v261025-1: CFArrayCreate pattern — no (id)CGColor casts into NSArray
    // (same hardening as the rest of the theme code).
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGColorRef gc0 = CGColorRetain(topCol.CGColor);
    CGColorRef gc1 = CGColorRetain(botCol.CGColor);
    const void *gvals[] = { gc0, gc1 };
    CFArrayRef cols = CFArrayCreate(kCFAllocatorDefault, gvals, 2,
                                    &kCFTypeArrayCallBacks);
    CGFloat locs[] = {0.0f, 1.0f};
    CGGradientRef grad = CGGradientCreateWithColors(cs, cols, locs);
    CGContextDrawLinearGradient(ctx, grad,
                                CGPointMake(CGRectGetMidX(gradRect), CGRectGetMinY(gradRect)),
                                CGPointMake(CGRectGetMidX(gradRect), CGRectGetMaxY(gradRect)),
                                0);
    if (grad) CGGradientRelease(grad);
    if (cols) CFRelease(cols);
    if (gc1) CGColorRelease(gc1);
    if (gc0) CGColorRelease(gc0);
    if (cs) CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);

    // Inner top highlight (1px white line)
    CGContextSaveGState(ctx);
    [path addClip];
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0f alpha:0.5f].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextMoveToPoint(ctx, body.origin.x + 4.0f, body.origin.y + 1.5f);
    CGContextAddLineToPoint(ctx, body.origin.x + body.size.width - 4.0f,
                              body.origin.y + 1.5f);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    CGContextRestoreGState(ctx); // shadow

    // Outer hairline
    CGContextSetStrokeColorWithColor(ctx, [_borderColor CGColor]);
    CGContextSetLineWidth(ctx, 1.0f);
    [path stroke];
}

- (void)dealloc
{
    // v261025-5: snapshot-then-nil pattern. The user-reported
    // -[ChatBubbleView dealloc +210] SIGSEGV (visible in the v261025-4
    // crash logs every time the user opened 设置/模型管理 after entering
    // a history conversation) was caused by UIKit teardown of the
    // ChatMessageCell calling ChatBubbleView.dealloc on a view whose
    // _shadowColor had been released by a previous _applyRoleColors pass
    // but the ivar still pointed at the freed instance. By snapshotting to
    // a local first and clearing the ivar, a subsequent _applyRoleColors
    // or dealloc call cannot double-release.
    UIColor *f = _fillColor;     UIColor *b = _borderColor;     UIColor *s = _shadowColor;
    _fillColor = nil;            _borderColor = nil;            _shadowColor = nil;
    ChatBubbleArtView *art = _artView; _artView = nil;
    art.owner = nil;
    UIView *rail = _panelRail; _panelRail = nil;
    UIView *topLine = _panelTopLine; _panelTopLine = nil;
    ChatPanelSheenView *gloss = _panelGloss; _panelGloss = nil;
    ChatPanelSheenView *shade = _panelBottomShade; _panelBottomShade = nil;
    self.layer.shadowPath = NULL;
    self.layer.borderColor = NULL;
    [f release];
    [b release];
    [s release];
    [art release];
    [rail release];
    [topLine release];
    [gloss release];
    [shade release];
    [super dealloc];
}

@end
