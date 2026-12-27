//
//  ChatMessageCellV2.m
//  iOS6AIChat
//
//  聊天系统 v2 的 cell 实现（AICHAT_CHAT_V2 验证变体）。
//  与旧 ChatMessageCell.m 二选一编译：默认构建仍走旧实现，FLAT_REFACTOR=1
//  时改由本文件提供 ChatMessageCell。
//
//  设计：
//    · applyMessage: 只做三件事：取 ChatLayout → 按 item 配置块视图 →
//      把 item.frame 直接赋给子视图。不再自己算任何高度。
//    · heightForMessage:width: 直接返回 ChatLayoutEngine 的行高。
//    · 文本/思考正文/横滑卡内容全部由 ChatTextView（CoreText）绘制，
//      测量与绘制共用 ChatCTText 的同一个 CTFramesetter。
//    · 子视图按类型池化复用（文字视图 / 思考卡 / 横滑卡），流式刷新只更新
//      内容与 frame，不重建 button/label/scrollview。
//

#ifdef AICHAT_CHAT_V2

#import "ChatMessageCell.h"
#import "iOS6Theme.h"
#import <QuartzCore/QuartzCore.h>
#import "NSDataBase64.h"
#import "IconDrawing.h"
#import "ChatRenderPipeline.h"
#import "ChatLayoutEngine.h"
#import "ChatDocument.h"
#import "ChatTextView.h"
#import "Logger.h"
#import "DiagConfig.h"
#import "ChatImageSupport.h"
#include <math.h>

#pragma mark - Image caches

static NSCache *gImageCache = nil;
static NSCache *gThumbCache = nil;
static NSDateFormatter *gTimeFormatter = nil;

#pragma mark - Thinking card view

@interface ChatThinkingCardView : UIView
{
    UIButton *_toggle;
    ChatTextView *_body;
    UIView *_sep;
    UIColor *_bgUIColor;
    UIColor *_borderUIColor;
    UIColor *_sepUIColor;
    BOOL _expanded;
    id _actionTarget;
    SEL _actionSel;
}
- (void)configureWithTitle:(NSString *)title
                      body:(ChatCTText *)body
                    target:(id)target
                    action:(SEL)action
                       tag:(NSInteger)tag
                  expanded:(BOOL)expanded;
- (void)applyToggleFrame:(CGRect)toggleFrame
               bodyFrame:(CGRect)bodyFrame
          separatorFrame:(CGRect)sepFrame;
- (void)clearContent;
@end

@implementation ChatThinkingCardView

- (id)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = YES;
        self.layer.cornerRadius = 10.0f;
        self.layer.borderWidth = 1.0f;

        _toggle = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _toggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        _toggle.contentEdgeInsets = UIEdgeInsetsMake(0, 6, 0, 6);
        [self addSubview:_toggle];

        _body = [[ChatTextView alloc] initWithFrame:CGRectZero];
        _body.hidden = YES;
        [self addSubview:_body];

        _sep = [[UIView alloc] initWithFrame:CGRectZero];
        _sep.hidden = YES;
        [self addSubview:_sep];
    }
    return self;
}

- (void)dealloc
{
    // 先断开 layer 对 CGColor 的持有，再释放宿主 UIColor。
    self.layer.borderColor = NULL;
    if (_actionTarget && _actionSel) {
        [_toggle removeTarget:_actionTarget action:_actionSel
            forControlEvents:UIControlEventTouchUpInside];
    }
    [_toggle release]; _toggle = nil;
    [_body release]; _body = nil;
    [_sep release]; _sep = nil;
    [_bgUIColor release]; _bgUIColor = nil;
    [_borderUIColor release]; _borderUIColor = nil;
    [_sepUIColor release]; _sepUIColor = nil;
    [super dealloc];
}

- (void)configureWithTitle:(NSString *)title
                      body:(ChatCTText *)body
                    target:(id)target
                    action:(SEL)action
                       tag:(NSInteger)tag
                  expanded:(BOOL)expanded
{
    [_bgUIColor release];
    _bgUIColor = [[iOS6Theme thinkingBackgroundColor] retain];
    self.backgroundColor = _bgUIColor;

    [_borderUIColor release];
    _borderUIColor = [[iOS6Theme thinkingBorderColor] retain];
    self.layer.borderColor = [_borderUIColor CGColor];

    [_sepUIColor release];
    _sepUIColor = [[iOS6Theme hairlineColor] retain];
    _sep.backgroundColor = _sepUIColor;

    _toggle.titleLabel.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
    [_toggle setTitleColor:[iOS6Theme tintColor] forState:UIControlStateNormal];
    [_toggle setTitle:(title ?: @"") forState:UIControlStateNormal];
    _toggle.tag = tag;

    if (_actionTarget != target || _actionSel != action) {
        if (_actionTarget && _actionSel) {
            [_toggle removeTarget:_actionTarget action:_actionSel
                forControlEvents:UIControlEventTouchUpInside];
        }
        _actionTarget = target;
        _actionSel = action;
        if (target && action) {
            [_toggle addTarget:target action:action
              forControlEvents:UIControlEventTouchUpInside];
        }
    }

    _expanded = expanded;
    _body.ctText = body;
    _body.delegate = nil;
    _body.hidden = !expanded;
    _sep.hidden = !expanded;
}

- (void)applyToggleFrame:(CGRect)toggleFrame
               bodyFrame:(CGRect)bodyFrame
          separatorFrame:(CGRect)sepFrame
{
    _toggle.frame = toggleFrame;
    _body.frame = bodyFrame;
    _sep.frame = sepFrame;
}

- (void)clearContent
{
    _body.ctText = nil;
    self.hidden = YES;
}

@end

#pragma mark - Scroll card view

@interface ChatScrollCardView : UIScrollView
{
    ChatTextView *_contentView;
}
- (void)configureWithType:(NSString *)type
                      att:(ChatCTText *)ct
             viewportSize:(CGSize)viewportSize
               contentSize:(CGSize)contentSize
                 textFrame:(CGRect)textFrame
                 delegate:(id<ChatTextViewDelegate>)delegate;
- (void)clearContent;
@end

@implementation ChatScrollCardView

- (id)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        self.showsHorizontalScrollIndicator = NO;
        self.showsVerticalScrollIndicator = NO;
        self.bounces = YES;
        self.alwaysBounceVertical = NO;
        self.directionalLockEnabled = YES;
        self.scrollsToTop = NO;
        self.clipsToBounds = YES;
        self.layer.cornerRadius = 6.0f;
        self.backgroundColor = [UIColor clearColor];

        _contentView = [[ChatTextView alloc] initWithFrame:CGRectZero];
        [self addSubview:_contentView];
    }
    return self;
}

- (void)dealloc
{
    [_contentView release];
    _contentView = nil;
    [super dealloc];
}

- (void)configureWithType:(NSString *)type
                      att:(ChatCTText *)ct
             viewportSize:(CGSize)viewportSize
              contentSize:(CGSize)contentSize
                textFrame:(CGRect)textFrame
                 delegate:(id<ChatTextViewDelegate>)delegate
{
    self.backgroundColor = [type isEqualToString:@"T"]
        ? [iOS6Theme codeBackgroundColor]
        : [iOS6Theme codeTerminalBgColor];
    self.frame = CGRectMake(self.frame.origin.x, self.frame.origin.y,
                            viewportSize.width, viewportSize.height);
    // v261227-1: 流式代码块每轮 chunk 会重建 ChatBlock/ctText，原实现据此把 contentOffset
    // 归零导致用户横滑看代码时不断被拽回最左。改为始终保留并 clamp 偏移；
    // 真正清空（复用/切消息）由 clearContent 归零，切消息 key 变化由 _setCurrentMessageKey: 归零。
    _contentView.frame = textFrame;
    _contentView.ctText = ct;
    _contentView.delegate = delegate;
    self.contentSize = contentSize;
    CGPoint co = self.contentOffset;
    CGFloat maxX = MAX(0.0f, contentSize.width - self.bounds.size.width);
    CGFloat maxY = MAX(0.0f, contentSize.height - self.bounds.size.height);
    if (co.x < 0) co.x = 0; else if (co.x > maxX) co.x = maxX;
    if (co.y < 0) co.y = 0; else if (co.y > maxY) co.y = maxY;
    if (!CGPointEqualToPoint(co, self.contentOffset)) self.contentOffset = co;
}

- (void)clearContent
{
    _contentView.ctText = nil;
    _contentView.delegate = nil;
    self.contentOffset = CGPointZero;
    self.hidden = YES;
}

// 纵向滑动手势交还给外层 UITableView：横滑卡片只消费横向拖动，
// 否则回复完成后手指落在代码块/表格上会"划不动"聊天列表。
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer
{
    if (gestureRecognizer == self.panGestureRecognizer) {
        CGPoint v = [self.panGestureRecognizer velocityInView:self];
        if (fabs((double)v.y) > fabs((double)v.x)) {
            return NO;
        }
    }
    // v261217-FIX(iOS5): gestureRecognizerShouldBegin: 是 iOS 6+ 的 UIView 方法。
    // 注意不能用 [super respondsToSelector:] —— NSObject 的 respondsToSelector:
    // 查的是 self 实际类，子类自己实现了该方法会返回 YES，接着 [super ...]
    // 在 iOS5 上找不到父类实现 → unrecognized selector 崩。改为查父类
    // (UIScrollView) 的实例方法表。
    SEL sel = @selector(gestureRecognizerShouldBegin:);
    Class superCls = [self superclass];
    if (superCls && [superCls instancesRespondToSelector:sel]) {
        return [super gestureRecognizerShouldBegin:gestureRecognizer];
    }
    return YES;
}

@end

#pragma mark - ChatMessageCell (v2)

@interface ChatMessageCell () <ChatTextViewDelegate>
{
    ChatLayout *_layout;
    CGFloat _layoutOuterWidth;
    NSMutableArray *_textViewPool;
    NSMutableArray *_thinkingPool;
    NSMutableArray *_scrollPool;
    NSMutableArray *_imageViews;
    NSString *_currentMessageKey;
    NSString *_timeTextCacheID;
    NSString *_timeTextCacheValue;
    BOOL _pendingWidthRelayout;
    UIColor *_thumbHairlineUIColor;
    UIImageView *_generatedImageView;
    UIImageView *_avatarPlate;
    UILabel *_avatarNameLabel;
    UILabel *_timeLabel;
    NSString *_thumbSignature;
    NSMutableDictionary *_thumbToken;
    NSString *_loadedBigImagePath;
    NSMutableDictionary *_bigImageToken;
}
@end

@implementation ChatMessageCell

@synthesize delegate=_delegate, textView=_textView, bubble=_bubble,
            message=_message, renderedAttr=_renderedAttr,
            regenerateButton=_regenerateButton, clipboardButton=_clipboardButton,
            editButton=_editButton, variantPrevButton=_variantPrevButton,
            variantNextButton=_variantNextButton, variantIndexLabel=_variantIndexLabel;

#pragma mark - Caches

+ (void)_initializeCaches
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gImageCache = [[NSCache alloc] init];
        [gImageCache setCountLimit:12];
        [gImageCache setTotalCostLimit:8 * 1024 * 1024];
        gThumbCache = [[NSCache alloc] init];
        [gThumbCache setCountLimit:120];
        [gThumbCache setTotalCostLimit:2 * 1024 * 1024];
    });
}

- (void)_cancelImageTokens
{
    if (_thumbToken) [_thumbToken setObject:[NSNumber numberWithBool:YES] forKey:@"cancelled"];
    if (_bigImageToken) [_bigImageToken setObject:[NSNumber numberWithBool:YES] forKey:@"cancelled"];
}

- (void)dealloc
{
    [_thumbToken setObject:[NSNumber numberWithBool:YES] forKey:@"cancelled"];
    [_bigImageToken setObject:[NSNumber numberWithBool:YES] forKey:@"cancelled"];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_thumbSignature release]; _thumbSignature = nil;
    [_thumbToken release]; _thumbToken = nil;
    [_loadedBigImagePath release]; _loadedBigImagePath = nil;
    [_bigImageToken release]; _bigImageToken = nil;

    UIColor *thumbHair = _thumbHairlineUIColor;
    _thumbHairlineUIColor = nil;

    ChatLayout *layout = _layout; _layout = nil;
    ChatBubbleView *bubble = _bubble; _bubble = nil;
    UITextView *tv = _textView; _textView = nil;
    Message *msg = _message; _message = nil;
    NSAttributedString *attr = _renderedAttr; _renderedAttr = nil;
    NSMutableArray *textPool = _textViewPool; _textViewPool = nil;
    NSMutableArray *thinkPool = _thinkingPool; _thinkingPool = nil;
    NSMutableArray *scrollPool = _scrollPool; _scrollPool = nil;
    NSMutableArray *ivs = _imageViews; _imageViews = nil;
    NSString *cmk = _currentMessageKey; _currentMessageKey = nil;
    NSString *ttcID = _timeTextCacheID; _timeTextCacheID = nil;
    NSString *ttcVal = _timeTextCacheValue; _timeTextCacheValue = nil;
    UIImageView *giv = _generatedImageView; _generatedImageView = nil;
    UIImageView *avp = _avatarPlate; _avatarPlate = nil;
    UILabel *avn = _avatarNameLabel; _avatarNameLabel = nil;
    UILabel *timel = _timeLabel; _timeLabel = nil;
    UIButton *rb = _regenerateButton; _regenerateButton = nil;
    UIButton *cb = _clipboardButton; _clipboardButton = nil;
    UIButton *eb = _editButton; _editButton = nil;
    UIButton *vpb = _variantPrevButton; _variantPrevButton = nil;
    UIButton *vnb = _variantNextButton; _variantNextButton = nil;
    UILabel *vil = _variantIndexLabel; _variantIndexLabel = nil;

    [textPool release];
    [thinkPool release];
    [scrollPool release];
    [bubble release];
    [avp release];
    [avn release];
    [timel release];
    [giv release];
    [tv release];
    [msg release];
    [attr release];
    [layout release];
    [ivs release];
    [cmk release];
    [ttcID release];
    [ttcVal release];
    [rb release];
    [cb release];
    [eb release];
    [vpb release];
    [vnb release];
    [vil release];

    [thumbHair release];
    [super dealloc];
}

#pragma mark - Init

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

- (id)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        [ChatMessageCell _initializeCaches];
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.contentView.backgroundColor = [UIColor clearColor];
        self.backgroundColor = [UIColor clearColor];
        self.backgroundView = nil;

        _bubble = [[ChatBubbleView alloc] initWithFrame:CGRectZero];
        [self.contentView addSubview:_bubble];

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

        _timeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _timeLabel.backgroundColor = [UIColor clearColor];
        _timeLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:10]];
        _timeLabel.textColor = [iOS6Theme secondaryTextColor];
        _timeLabel.textAlignment = NSTextAlignmentRight;
        _timeLabel.hidden = YES;
        [_bubble addSubview:_timeLabel];

        _generatedImageView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _generatedImageView.contentMode = UIViewContentModeScaleAspectFit;
        _generatedImageView.clipsToBounds = YES;
        _generatedImageView.layer.cornerRadius = 10.0f;
        _generatedImageView.backgroundColor = [iOS6Theme codeBackgroundColor];
        _generatedImageView.hidden = YES;
        _generatedImageView.userInteractionEnabled = YES;
        UITapGestureRecognizer *genTap = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(_genImageTapped)];
        genTap.numberOfTapsRequired = 1;
        [_generatedImageView addGestureRecognizer:genTap];
        [genTap release];
        [_bubble addSubview:_generatedImageView];

        _textViewPool = [[NSMutableArray alloc] init];
        _thinkingPool = [[NSMutableArray alloc] init];
        _scrollPool = [[NSMutableArray alloc] init];
        _imageViews = [[NSMutableArray alloc] init];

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

        _editButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _editButton.frame = CGRectMake(0, 0, 36, 24);
        [_editButton setImage:[IconDrawing imageForType:IconTypeCopy
                                                   size:CGSizeMake(16, 16)
                                                  color:[iOS6Theme tintColor]]
                     forState:UIControlStateNormal];
        [_editButton addTarget:self action:@selector(_editTapped)
              forControlEvents:UIControlEventTouchUpInside];
        _editButton.hidden = YES;
        [self.contentView addSubview:_editButton];

        _variantPrevButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
        _variantPrevButton.frame = CGRectMake(0, 0, 28, 24);
        _variantPrevButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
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

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_themeChanged)
                                                     name:@"iOS6ThemeDidChangeNotification"
                                                   object:nil];
    }
    return self;
}

#pragma mark - Reuse / theme

- (void)_clearBlockViews
{
    for (ChatTextView *tv in _textViewPool) {
        tv.ctText = nil;
        tv.delegate = nil;
        tv.hidden = YES;
    }
    for (ChatThinkingCardView *cv in _thinkingPool) {
        [cv clearContent];
    }
    for (ChatScrollCardView *sv in _scrollPool) {
        [sv clearContent];
    }
}

- (void)prepareForReuse
{
    [super prepareForReuse];
    [_currentMessageKey release];
    _currentMessageKey = nil;
    [self _cancelImageTokens];
    [_thumbToken release]; _thumbToken = nil;
    [_bigImageToken release]; _bigImageToken = nil;
    [_thumbSignature release]; _thumbSignature = nil;
    [_loadedBigImagePath release]; _loadedBigImagePath = nil;

    for (UIView *v in _imageViews) {
        [v removeFromSuperview];
    }
    [_imageViews removeAllObjects];

    [self _clearBlockViews];
    [_layout release];
    _layout = nil;
    _layoutOuterWidth = 0;

    self.renderedAttr = nil;
    self.message = nil;
    // v261216-B98: 不再在复用时无条件重置气泡 role/documentPanel 并重绘 —
    // applyMessage: 会通过属性 setter 的等值守卫按需更新；AI 面板走图层
    // 后无需整高重绘，复用同一类消息时零光栅化。

    _regenerateButton.hidden = YES;
    _clipboardButton.hidden = YES;
    _editButton.hidden = YES;
    _variantPrevButton.hidden = YES;
    _variantNextButton.hidden = YES;
    _variantIndexLabel.hidden = YES;
    _generatedImageView.hidden = YES;
    _generatedImageView.image = nil;
    _avatarPlate.hidden = YES;
    _avatarNameLabel.hidden = YES;
    _timeLabel.hidden = YES;
}

- (void)_themeChanged
{
    [ChatMessageCell flushCaches];
    _avatarNameLabel.textColor = [iOS6Theme secondaryTextColor];
    _avatarNameLabel.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
    _timeLabel.textColor = [iOS6Theme secondaryTextColor];
    _timeLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:10]];
    if (_message) {
        [self applyMessage:_message];
    } else {
        [_bubble setNeedsDisplay];
    }
}

#pragma mark - Public class API

+ (CGFloat)heightForMessage:(Message *)message width:(CGFloat)width
{
    if (!message) return 60.0f;
    ChatLayout *layout = [ChatRenderPipeline layoutForMessage:message outerWidth:width];
    CGFloat h = layout ? layout.rowHeight : 80.0f;
    if (h <= 0.0f || h != h) h = 80.0f;
    return h;
}

+ (void)flushCaches
{
    [ChatRenderPipeline flushCaches];
}

+ (void)invalidateHeightCache
{
    [ChatRenderPipeline flushLayoutCaches];
}

+ (void)markMessageStreaming:(NSString *)messageID
{
    [ChatRenderPipeline markMessageStreaming:messageID];
}

+ (void)markMessageDone:(NSString *)messageID
{
    [ChatRenderPipeline markMessageDone:messageID];
}

+ (BOOL)isMessageStreaming:(NSString *)messageID
{
    return [ChatRenderPipeline isMessageStreaming:messageID];
}

#pragma mark - Pool accessors

- (ChatTextView *)_textViewAt:(NSUInteger)index
{
    while ([_textViewPool count] <= index) {
        ChatTextView *tv = [[ChatTextView alloc] initWithFrame:CGRectZero];
        tv.hidden = YES;
        [_bubble addSubview:tv];
        [_textViewPool addObject:tv];
        [tv release];
    }
    return [_textViewPool objectAtIndex:index];
}

- (ChatThinkingCardView *)_thinkingViewAt:(NSUInteger)index
{
    while ([_thinkingPool count] <= index) {
        ChatThinkingCardView *cv = [[ChatThinkingCardView alloc] initWithFrame:CGRectZero];
        cv.hidden = YES;
        [_bubble addSubview:cv];
        [_thinkingPool addObject:cv];
        [cv release];
    }
    return [_thinkingPool objectAtIndex:index];
}

- (ChatScrollCardView *)_scrollViewAt:(NSUInteger)index
{
    while ([_scrollPool count] <= index) {
        ChatScrollCardView *sv = [[ChatScrollCardView alloc] initWithFrame:CGRectZero];
        sv.hidden = YES;
        [_bubble addSubview:sv];
        [_scrollPool addObject:sv];
        [sv release];
    }
    return [_scrollPool objectAtIndex:index];
}

#pragma mark - Image helpers

+ (void)decodeImageWithDataURL:(NSString *)dataURL
                          key:(NSString *)key
                     callback:(void (^)(UIImage *))callback
{
    [self _initializeCaches];
    AIRequestDecodedImageDataURL(dataURL, key, gImageCache, callback);
}

+ (void)bakedThumbnailForDataURL:(NSString *)dataURL
                             key:(NSString *)key
                     borderColor:(UIColor *)borderColor
                        callback:(void (^)(UIImage *))callback
{
    [self _initializeCaches];
    AIRequestBakedThumbnail(gThumbCache, dataURL, NO, key, borderColor, callback);
}

+ (void)decodeImageWithFile:(NSString *)path
                        key:(NSString *)key
                   callback:(void (^)(UIImage *))callback
{
    [self _initializeCaches];
    AIRequestDecodedImageFile(path, key, gImageCache, callback);
}

- (void)_setCurrentMessageKey:(NSString *)key
{
    if (_currentMessageKey != key) {
        BOOL hadOldKey = (_currentMessageKey != nil);
        [_currentMessageKey release];
        _currentMessageKey = [key copy];
        if (hadOldKey) {
            for (ChatScrollCardView *sv in _scrollPool) {
                sv.contentOffset = CGPointZero;
            }
        }
    }
}

#pragma mark - Apply

- (void)applyMessage:(Message *)message
{
    if (!message) {
        self.message = nil;
        self.renderedAttr = nil;
        [_layout release];
        _layout = nil;
        _layoutOuterWidth = 0;
        [self _cancelImageTokens];
        [_thumbSignature release]; _thumbSignature = nil;
        [_loadedBigImagePath release]; _loadedBigImagePath = nil;
        [self _clearBlockViews];
        for (UIView *v in _imageViews) [v removeFromSuperview];
        [_imageViews removeAllObjects];
        _generatedImageView.hidden = YES;
        _generatedImageView.image = nil;
        _avatarPlate.hidden = YES;
        _avatarNameLabel.hidden = YES;
        _timeLabel.hidden = YES;
        _regenerateButton.hidden = YES;
        _clipboardButton.hidden = YES;
        _editButton.hidden = YES;
        _variantPrevButton.hidden = YES;
        _variantNextButton.hidden = YES;
        _variantIndexLabel.hidden = YES;
        return;
    }

    self.message = message;
    [self _setCurrentMessageKey:message.messageID];

    NSString *displayedContent = [Message displayedContentForMessage:message] ?: @"";
    BOOL isError = (!message.isUser && [displayedContent hasPrefix:@"⚠️"]);
    BubbleRole role = message.isUser ? BubbleRoleUser
                     : (isError ? BubbleRoleError : BubbleRoleAssistant);
    _bubble.role = role;
    _bubble.drawBackground = YES;
    _bubble.documentPanel = (role == BubbleRoleAssistant);
    _bubble.cornerRadius = (role == BubbleRoleAssistant)
        ? ([iOS6Theme isFlatUI] ? 8.0f : 12.0f) : 14.0f;
    if (isError || !message.isUser) {
        _bubble.tailSize = CGSizeZero;
    } else {
        _bubble.tailSize = CGSizeMake(12, 6);
    }
    // v261216-B98: 气泡属性 setter 已自带等值守卫并按需更新图层/artView，
    // 不再无条件 setNeedsDisplay（AI 面板走图层后无需整块重绘）。

    // ---- 图片缩略图（指纹不变则复用已有视图，避免每次流式刷新销毁重建）----
    NSArray *genFiles = [message allGeneratedImageFileNames];
    NSArray *userImages = [message.images isKindOfClass:[NSArray class]] ? message.images : nil;
    NSUInteger userImgCount = [userImages count];
    NSUInteger total = AIStripTotalCount(genFiles, userImgCount);
    NSUInteger borderHash = [[iOS6Theme hairlineColor] hash];
    NSString *thumbSig = AIStripSignature(genFiles, userImages, borderHash);
    BOOL thumbsUnchanged = (_thumbSignature != nil &&
                            [_thumbSignature isEqualToString:thumbSig] &&
                            [_imageViews count] == total);

    if (!thumbsUnchanged) {
        if (_thumbToken) [_thumbToken setObject:[NSNumber numberWithBool:YES] forKey:@"cancelled"];
        [_thumbToken release];
        _thumbToken = [[NSMutableDictionary alloc] init];
        NSDictionary *thumbTok = _thumbToken;

        for (UIView *v in _imageViews) {
            [v removeFromSuperview];
        }
        [_imageViews removeAllObjects];
        [_thumbSignature release];
        _thumbSignature = [thumbSig copy];

        if (total > 0) {
            [_thumbHairlineUIColor release];
            _thumbHairlineUIColor = [[iOS6Theme hairlineColor] retain];
            UIColor *borderForThumb = _thumbHairlineUIColor;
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

                // 全部普通局部变量捕获：Block_copy 自动 retain，dispose 自动 release，零手动释放。
                AIRequestBakedThumbnail(gThumbCache, srcStr, isFile, cacheKey, borderForThumb, ^(UIImage *img) {
                    if ([thumbTok objectForKey:@"cancelled"]) return;
                    NSString *currentKey = self->_currentMessageKey;
                    if (msgIDStr.length > 0 && ![currentKey isEqualToString:msgIDStr]) return;
                    // iv 由块自动 retain 持有；确认它仍在当前池内（位置 i 对应同 tag）
                    if (iv.tag != 9000 + (NSInteger)i || ![self->_imageViews containsObject:iv]) return;
                    if (img) {
                        iv.image = img;
                        iv.backgroundColor = [UIColor clearColor];
                    } else {
                        iv.backgroundColor = [iOS6Theme secondaryTextColor];
                    }
                });
            }
        }
    }

    // ---- 生图结果大图（仅 1 张生成图时显示；路径未变且已有图则不重复加载/清图） ----
    NSArray *genFilesForBig = [message allGeneratedImageFileNames];
    if ([genFilesForBig count] == 1) {
        NSString *firstFile = [genFilesForBig objectAtIndex:0];
        NSString *absPath = [Message absolutePathForGeneratedImage:firstFile];
        _generatedImageView.hidden = NO;
        if (!(_loadedBigImagePath && [absPath isEqualToString:_loadedBigImagePath] &&
              _generatedImageView.image != nil)) {
            if (_bigImageToken) [_bigImageToken setObject:[NSNumber numberWithBool:YES] forKey:@"cancelled"];
            [_bigImageToken release];
            _bigImageToken = [[NSMutableDictionary alloc] init];
            NSDictionary *bigTok = _bigImageToken;
            [_loadedBigImagePath release];
            _loadedBigImagePath = [absPath copy];

            if (_generatedImageView.image == nil) {
                _generatedImageView.backgroundColor = [iOS6Theme codeBackgroundColor];
            }
            NSString *loadKey = [NSString stringWithFormat:@"gen_%@_%@", message.messageID ?: @"", firstFile];
            NSString *msgKeyCopy = [NSString stringWithString:_currentMessageKey ?: @""];
            [ChatMessageCell decodeImageWithFile:absPath
                                             key:loadKey
                                        callback:^(UIImage *img) {
                if ([bigTok objectForKey:@"cancelled"]) return;
                NSString *currentKey = self->_currentMessageKey;
                if (![currentKey isEqualToString:msgKeyCopy] || self->_generatedImageView.hidden) return;
                if (img) {
                    self->_generatedImageView.image = img;
                    self->_generatedImageView.backgroundColor = [iOS6Theme codeBackgroundColor];
                } else {
                    self->_generatedImageView.backgroundColor = [iOS6Theme secondaryTextColor];
                }
            }];
        }
    } else {
        if (_bigImageToken) [_bigImageToken setObject:[NSNumber numberWithBool:YES] forKey:@"cancelled"];
        [_loadedBigImagePath release]; _loadedBigImagePath = nil;
        _generatedImageView.hidden = YES;
        _generatedImageView.image = nil;
    }

    // ---- 布局（唯一来源）----
    CGFloat outerW = self.bounds.size.width;
    if (outerW < 100.0f) outerW = [UIScreen mainScreen].bounds.size.width;
    if (outerW < 100.0f) outerW = 320.0f;

    ChatLayout *layout = [ChatRenderPipeline layoutForMessage:message outerWidth:outerW];
    [_layout release];
    _layout = [layout retain];
    _layoutOuterWidth = outerW;

    [self _reconcileBlockViews];
    [self _applyLayoutFrames];

    // v261217-DIAG: AI 消息异常超高（如"正在思考…"却撑满整屏）时记一条日志，
    // 输出块类型/数量/行高，便于下次定位（正常消息不刷屏）。
    if (DiagOn(kDiagTiming) && !message.isUser && layout.rowHeight > 700.0f) {
        NSMutableString *desc = [NSMutableString string];
        for (ChatLayoutItem *it in layout.items) {
            [desc appendFormat:@" t=%d h=%.0f", (int)it.type, it.frame.size.height];
        }
        [[Logger sharedLogger] warn:[NSString stringWithFormat:
            @"[DIAG] huge AI cell rowH=%.0f blocks=%lu items=%@ contentLen=%lu thinkingLen=%lu",
            layout.rowHeight, (unsigned long)[layout.document.blocks count], desc,
            (unsigned long)displayedContent.length,
            (unsigned long)(message.thinking ? message.thinking.length : 0)]];
    }
}

- (void)_reconcileBlockViews
{
    if (!_layout) return;
    NSArray *items = _layout.items;
    NSUInteger textIdx = 0, thinkIdx = 0, scrollIdx = 0;

    for (NSUInteger i = 0; i < [items count]; i++) {
        ChatLayoutItem *item = [items objectAtIndex:i];
        if (item.type == ChatLayoutItemTypeText) {
            ChatTextView *tv = [self _textViewAt:textIdx++];
            [tv setCtText:item.block.ctText range:item.textRange];
            tv.delegate = self;
            tv.hidden = NO;
        } else if (item.type == ChatLayoutItemTypeThinkingCard) {
            ChatThinkingCardView *cv = [self _thinkingViewAt:thinkIdx++];
            [cv configureWithTitle:item.headerTitle
                              body:item.block.ctText
                            target:self
                            action:@selector(_thinkingToggleTapped:)
                               tag:item.blockIndex
                          expanded:item.expanded];
            cv.hidden = NO;
        } else if (item.type == ChatLayoutItemTypeScrollCard) {
            ChatScrollCardView *sv = [self _scrollViewAt:scrollIdx++];
            CGSize contentSize = CGSizeMake(item.contentWidth + 16.0f,
                                            item.frame.size.height);
            [sv configureWithType:item.block.cardType
                              att:item.block.ctText
                     viewportSize:item.frame.size
                      contentSize:contentSize
                        textFrame:CGRectMake(8.0f, 8.0f,
                                             item.contentWidth, item.contentHeight)
                         delegate:self];
            sv.hidden = NO;
        }
    }

    // 隐藏并释放多余池化视图
    for (NSUInteger i = textIdx; i < [_textViewPool count]; i++) {
        ChatTextView *tv = [_textViewPool objectAtIndex:i];
        tv.ctText = nil;
        tv.hidden = YES;
    }
    for (NSUInteger i = thinkIdx; i < [_thinkingPool count]; i++) {
        [(ChatThinkingCardView *)[_thinkingPool objectAtIndex:i] clearContent];
    }
    for (NSUInteger i = scrollIdx; i < [_scrollPool count]; i++) {
        // 仅隐藏闲置池槽、保留其 ctText 与 contentOffset：避免池槽暂时闲置后再显示时丢横向滚动位置
        [(ChatScrollCardView *)[_scrollPool objectAtIndex:i] setHidden:YES];
    }

    // 收缩闲置池：保留少量余量，超出硬顶/冗余部分移出 superview 并释放，
    // 避免长对话滚过后每个 cell 常驻大量隐藏 ChatTextView/CTFrame 缓存。
    NSUInteger keepText = MAX(textIdx + 6, MIN((NSUInteger)16, [_textViewPool count]));
    while ([_textViewPool count] > keepText && [_textViewPool count] > textIdx) {
        ChatTextView *tv = [[_textViewPool lastObject] retain];
        tv.ctText = nil;
        tv.delegate = nil;
        [tv removeFromSuperview];
        [_textViewPool removeLastObject];
        [tv release];
    }
    NSUInteger keepThink = MAX(thinkIdx + 3, MIN((NSUInteger)8, [_thinkingPool count]));
    while ([_thinkingPool count] > keepThink && [_thinkingPool count] > thinkIdx) {
        ChatThinkingCardView *cv = [[_thinkingPool lastObject] retain];
        [cv clearContent];
        [cv removeFromSuperview];
        [_thinkingPool removeLastObject];
        [cv release];
    }
    NSUInteger keepScroll = MAX(scrollIdx + 3, MIN((NSUInteger)8, [_scrollPool count]));
    while ([_scrollPool count] > keepScroll && [_scrollPool count] > scrollIdx) {
        ChatScrollCardView *sv = [[_scrollPool lastObject] retain];
        [sv clearContent];
        [sv removeFromSuperview];
        [_scrollPool removeLastObject];
        [sv release];
    }
}

- (void)_applyLayoutFrames
{
    if (!_layout || !_message) return;

    CGRect bf = _layout.bubbleFrame;
    _bubble.frame = bf;

    // ---- AI 铭牌 header ----
    if (_layout.showAvatar) {
        CGFloat side = _layout.headerH - 6.0f;
        CGFloat plateX = 10.0f;
        CGFloat plateY = 5.0f;
        _avatarPlate.hidden = NO;
        _avatarNameLabel.hidden = NO;
        _timeLabel.hidden = NO;
        _avatarPlate.frame = CGRectMake(plateX, plateY, side, side);
        UIImage *plate = [IconDrawing avatarPlateImageForAI:YES
                                                       size:CGSizeMake(side, side)
                                                       flat:[iOS6Theme isFlatUI]];
        if (_avatarPlate.image != plate) _avatarPlate.image = plate;
        _avatarNameLabel.frame = CGRectMake(plateX + side + 6.0f,
                                            plateY + (side - 16.0f) / 2.0f,
                                            40.0f, 16.0f);
        [self _updateTimeLabel];
        _timeLabel.frame = CGRectMake(_layout.bubbleWidth - 10.0f - 54.0f,
                                      plateY + (side - 16.0f) / 2.0f,
                                      54.0f, 16.0f);
    } else {
        _avatarPlate.hidden = YES;
        _avatarNameLabel.hidden = YES;
        _timeLabel.hidden = YES;
    }

    // ---- 块 frame ----
    NSArray *items = _layout.items;
    NSUInteger textIdx = 0, thinkIdx = 0, scrollIdx = 0;
    _generatedImageView.hidden = YES;
    for (NSUInteger i = 0; i < [items count]; i++) {
        ChatLayoutItem *item = [items objectAtIndex:i];
        if (item.type == ChatLayoutItemTypeText) {
            ChatTextView *tv = [self _textViewAt:textIdx++];
            tv.frame = item.frame;
        } else if (item.type == ChatLayoutItemTypeThinkingCard) {
            ChatThinkingCardView *cv = [self _thinkingViewAt:thinkIdx++];
            cv.frame = item.frame;
            [cv applyToggleFrame:item.toggleFrame
                       bodyFrame:item.bodyFrame
                  separatorFrame:item.separatorFrame];
        } else if (item.type == ChatLayoutItemTypeScrollCard) {
            ChatScrollCardView *sv = [self _scrollViewAt:scrollIdx++];
            sv.frame = item.frame;
        } else if (item.type == ChatLayoutItemTypeGeneratedImage) {
            _generatedImageView.frame = item.frame;
            _generatedImageView.hidden = NO;
        } else if (item.type == ChatLayoutItemTypeImageStrip) {
            NSArray *rects = item.thumbRects;
            NSUInteger n = MIN([rects count], [_imageViews count]);
            for (NSUInteger k = 0; k < [_imageViews count]; k++) {
                UIView *iv = [_imageViews objectAtIndex:k];
                if (k < n) {
                    iv.hidden = NO;
                    iv.frame = [[rects objectAtIndex:k] CGRectValue];
                } else {
                    iv.hidden = YES;
                }
            }
        }
    }

    // ---- 操作按钮 ----
    NSString *dispContent = [Message displayedContentForMessage:_message] ?: @"";
    BOOL showAIButtons = (!_message.isUser && dispContent.length > 0);
    BOOL showUserEditButton = (_message.isUser && _message.content.length > 0);
    BOOL showVariantPager = (!_message.isUser &&
                             [_message.variants isKindOfClass:[NSArray class]] &&
                             [_message.variants count] > 0);
    _regenerateButton.hidden = !showAIButtons;
    _clipboardButton.hidden = !showAIButtons;
    _editButton.hidden = !showUserEditButton;
    _variantPrevButton.hidden = !showVariantPager;
    _variantNextButton.hidden = !showVariantPager;
    _variantIndexLabel.hidden = !showVariantPager;

    if (showVariantPager) {
        NSInteger total = (NSInteger)[_message.variants count] + 1;
        NSInteger cur = (_message.currentVariantIndex < 0)
            ? total : (_message.currentVariantIndex + 1);
        NSString *txt = [NSString stringWithFormat:@"%ld/%ld", (long)cur, (long)total];
        if (![_variantIndexLabel.text isEqualToString:txt]) {
            _variantIndexLabel.text = txt;
        }
    }

    CGFloat btnY = bf.origin.y + bf.size.height + 2.0f;
    if (showAIButtons) {
        CGFloat btnW = 36.0f, btnH = 24.0f, btnGap = 4.0f;
        CGFloat regenX = bf.origin.x;
        _regenerateButton.frame = CGRectMake(regenX, btnY, btnW, btnH);
        _clipboardButton.frame = CGRectMake(regenX + btnW + btnGap, btnY, btnW, btnH);
        if (showVariantPager) {
            CGFloat pagerX = regenX + 2 * (btnW + btnGap);
            CGFloat arrowW = 28.0f, labelW = 50.0f;
            _variantPrevButton.frame = CGRectMake(pagerX, btnY, arrowW, btnH);
            _variantIndexLabel.frame = CGRectMake(pagerX + arrowW + 2.0f, btnY,
                                                  labelW, btnH);
            _variantNextButton.frame = CGRectMake(pagerX + arrowW + labelW + 4.0f,
                                                  btnY, arrowW, btnH);
        }
    }
    if (showUserEditButton) {
        _editButton.frame = CGRectMake(bf.origin.x, btnY, 36.0f, 24.0f);
    }
}

- (void)_updateTimeLabel
{
    if (!_message) return;
    NSString *timeID = _message.messageID;
    BOOL valid = (_timeTextCacheValue != nil) && (timeID != nil) &&
                 ((_timeTextCacheID == timeID) || [_timeTextCacheID isEqualToString:timeID]);
    if (!valid) {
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
}

- (void)_syncLayoutForCurrentWidth
{
    if (!_message) return;
    CGFloat w = self.bounds.size.width;
    if (w < 1.0f) return;
    if (fabs(w - _layoutOuterWidth) <= 0.5f) return;
    ChatLayout *layout = [ChatRenderPipeline layoutForMessage:_message outerWidth:w];
    if (!layout) return;
    [_layout release];
    _layout = [layout retain];
    _layoutOuterWidth = w;
    [self _reconcileBlockViews];
    [self _applyLayoutFrames];
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    if (!_message) return;
    CGFloat w = self.bounds.size.width;
    if (w < 1.0f) return;
    if (fabs(w - _layoutOuterWidth) > 0.5f) {
        // v261217-CRASH: 宽度变化（iPad 旋转 / 侧栏宽度变化）时不在此处同步重跑
        // Markdown 解析、重建块视图并改 subview frame —— 这段发生在 UITableView
        // 的 _updateVisibleCellsNow: 布局栈内，会重入 CA 布局（真机 SIGSEGV）。
        // 延迟到下一 runloop 再重排，期间保持旧布局一帧。
        if (_pendingWidthRelayout) return;
        _pendingWidthRelayout = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_pendingWidthRelayout = NO;
            if (self.superview != nil) [self _syncLayoutForCurrentWidth];
        });
    }
}

#pragma mark - Text view delegate

- (void)chatTextView:(UIView *)textView didTapURL:(NSURL *)url
{
    if (!url) return;
    NSString *scheme = [[url scheme] lowercaseString];
    if (scheme.length == 0) return;
    if ([scheme isEqualToString:@"aichat-img"]) {
        NSString *imgURL = AIImageURLFromLink(url);
        if (imgURL.length > 0 && [_delegate respondsToSelector:
                @selector(chatCell:didTapRemoteImageURL:)]) {
            [_delegate chatCell:self didTapRemoteImageURL:imgURL];
        }
        return;
    }
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] ||
        [scheme isEqualToString:@"mailto"]) {
        [[UIApplication sharedApplication] openURL:url];
    }
}

#pragma mark - Actions

- (void)_thinkingToggleTapped:(UIButton *)sender
{
    if (!_layout || !_layout.document) return;
    NSInteger idx = sender.tag;
    NSArray *blocks = _layout.document.blocks;
    if (idx < 0 || idx >= (NSInteger)[blocks count]) return;
    ChatBlock *block = [blocks objectAtIndex:(NSUInteger)idx];
    if (!block || block.type != ChatBlockTypeThinking || !block.stateKey) return;
    if (!block.inlineThinking && _layout.document.thinkingLive) {
        // 思考仍在流式输出时保持展开（与旧版行为一致）。
        return;
    }
    BOOL expanded = [ChatLayoutEngine isThinkingExpanded:block.stateKey];
    [ChatLayoutEngine setThinkingExpanded:!expanded forKey:block.stateKey];

    [self applyMessage:_message];

    UIView *v = self.superview;
    while (v && ![v isKindOfClass:[UITableView class]]) v = v.superview;
    if ([v isKindOfClass:[UITableView class]]) {
        UITableView *tv = (UITableView *)v;
        [tv beginUpdates];
        [tv endUpdates];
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

- (void)_editTapped
{
    if ([self.delegate respondsToSelector:@selector(chatCell:didTapEditUserMessage:)]) {
        [self.delegate chatCell:self didTapEditUserMessage:_message];
    }
}

- (void)_variantPrevTapped
{
    if ([self.delegate respondsToSelector:@selector(chatCell:didTapVariantArrow:direction:)]) {
        [self.delegate chatCell:self didTapVariantArrow:_message direction:-1];
    }
}

- (void)_variantNextTapped
{
    if ([self.delegate respondsToSelector:@selector(chatCell:didTapVariantArrow:direction:)]) {
        [self.delegate chatCell:self didTapVariantArrow:_message direction:1];
    }
}

- (void)_genImageTapped
{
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

@end

#endif
