//
//  DrawerViewController.m
//  iOS6AIChat
//
//  v261025-4 — REMINDERS-STYLE FULL-SCREEN MENU (user decision "选 A",
//  reference screenshots IMG_0442 / IMG_0443).
//
//    The old Path-style left drawer is REPLACED by a full-screen sheet
//    that slides DOWN from the top edge (从上到下全屏). Structure:
//
//      ┌──────────────────────────────┐
//      │ leather top bar  (64pt)      │  ✚ 完成      菜单      新对话 ✚
//      ├──────────────────────────────┤
//      │  recessed search slot        │  搜索对话 (filters the list)
//      │  ┌────────────────────────┐  │
//      │  │ white card rows        │  │  聊天: 新对话 / 历史记录
//      │  │ (grouped, glossy)      │  │  管理: 模型 / 角色 / 日志 / 设置
//      │  └────────────────────────┘  │
//      │  recessed strip + chips      │  最近对话 horizontal scroller
//      └──────────────────────────────┘
//
//    All textures (leather bar, card, slot, chips) are PRE-RENDERED
//    stretchable images cached inside iOS6Theme — no per-frame CG work,
//    which is how this stays smooth on an iPhone 3GS (600 MHz/256 MB).
//
//  Memory model: MRC (matches the rest of the codebase).
//

#import "DrawerViewController.h"
#import "iOS6Theme.h"
#import "IconDrawing.h"
#import "Logger.h"
#import "ConversationStore.h"
#import "ChatViewController.h"
#import "HistoryViewController.h"
#import "SettingsViewController.h"
#import "ModelManagementViewController.h"
#import "CharacterManagementViewController.h"
#import "LogViewController.h"
#import <QuartzCore/QuartzCore.h>

NSString *const DrawerViewControllerToggleNotification = @"DrawerViewControllerToggle";

#pragma mark - v261217 Classic 2011 drawer palette / backdrop

// 皮革抽屉配色固定（不随深浅模式反色）：2011 概念稿里菜单始终是深色皮革 +
// 象牙纸索引卡；返回的 UIColor 需在 CALayer/CGColor 上跨 runloop 存活，
// 因此 static retain。
static UIColor *DrawerInkColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.235f green:0.200f blue:0.153f alpha:1.0f]; // #3C3327
    return c;
}
static UIColor *DrawerSubInkColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.478f green:0.420f blue:0.322f alpha:1.0f]; // #7A6B52
    return c;
}
static UIColor *DrawerBrassColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.702f green:0.608f blue:0.463f alpha:1.0f]; // #B39B76
    return c;
}
static UIColor *DrawerCardBorderColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.722f green:0.651f blue:0.510f alpha:1.0f]; // #B8A682
    return c;
}
static UIColor *DrawerPaperColorA(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.984f green:0.965f blue:0.914f alpha:1.0f]; // #FBF6E9
    return c;
}
static UIColor *DrawerPaperColorB(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.965f green:0.933f blue:0.863f alpha:1.0f]; // #F6EEDC
    return c;
}
static UIColor *DrawerPaperCurrentColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:1.0f green:0.996f blue:0.973f alpha:1.0f]; // #FFFFF8
    return c;
}
static UIColor *DrawerBlueEdgeColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.247f green:0.561f blue:0.878f alpha:1.0f]; // #3F8FE0
    return c;
}

// 2011 皮革抽屉背景：竖向深棕渐变 + 细纹 + 虚线缝线内框。
// 只在菜单展开/旋转时绘制一次，不参与滚动，3GS/iPod touch 4 可接受。
@interface DrawerLeatherBackgroundView : UIView
@end

@implementation DrawerLeatherBackgroundView

- (BOOL)opaque { return YES; }

- (void)drawRect:(CGRect)rect
{
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGRect b = self.bounds;
    // v261219-UI: 浅色模式用「受光的浅植鞣革」——暖奶咖渐变 +
    // 顶部环境光，缝线用深棕而不是白色（浅底上白缝线会隐形）。
    // 深色保持原有深棕革。
    BOOL dark = [iOS6Theme isDarkMode];
    if (dark) {
        [iOS6Theme drawLinearGradientInRect:b
                                    context:ctx
                                   topColor:[iOS6Theme colorWithHex:@"#3D2C20"]
                                bottomColor:[iOS6Theme colorWithHex:@"#1C120C"]];
    } else {
        // 顶部受光 → 底部自然落影（光从上方打在皮面上）
        [iOS6Theme drawLinearGradientInRect:b
                                    context:ctx
                                   topColor:[iOS6Theme colorWithHex:@"#A8845F"]
                                bottomColor:[iOS6Theme colorWithHex:@"#7A5B3F"]];
    }
    // 细竖纹（皮革/木纹感，低对比度）
    CGContextSetStrokeColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:(dark ? 0.06f : 0.09f)].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    for (CGFloat x = 6.0f; x < b.size.width; x += 9.0f) {
        CGContextMoveToPoint(ctx, x, 0.0f);
        CGContextAddLineToPoint(ctx, x, b.size.height);
    }
    CGContextStrokePath(ctx);

    // v261219-2-UI: 皮革毛孔噪点 —— 等距竖纹单独存在时读作「木板」，
    // 不规则明暗颗粒才是皮革。算术散点（无表、确定性），明暗成对。
    {
        CGFloat darkA  = dark ? 0.10f : 0.12f;
        CGFloat lightA = dark ? 0.035f : 0.09f;
        for (NSInteger i = 0; i < 90; i++) {
            CGFloat px = (CGFloat)((i * 37 + 11) % 251) / 251.0f * b.size.width;
            CGFloat py = (CGFloat)((i * 53 + 7)  % 241) / 241.0f * b.size.height;
            CGContextSetFillColorWithColor(ctx,
                [UIColor colorWithWhite:(i % 2 == 0 ? 0.0f : 1.0f)
                                  alpha:(i % 2 == 0 ? darkA : lightA)].CGColor);
            CGContextFillRect(ctx, CGRectMake(px, py, 1.0f, 1.0f));
        }
    }

    // 虚线缝线内框
    CGRect sr = CGRectInset(b, 5.0f, 5.0f);
    if (sr.size.width > 12.0f && sr.size.height > 12.0f) {
        UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:sr cornerRadius:8.0f];
        CGFloat dash[2] = { 4.0f, 3.0f };
        [p setLineDash:dash count:2 phase:0.0f];
        if (dark) {
            [[UIColor colorWithWhite:1.0f alpha:0.15f] setStroke];
        } else {
            // 浅革配深棕缝线（真实皮具的撞色车线）
            [[iOS6Theme colorWithHex:@"#4A3423"] setStroke];
            CGContextSetAlpha(ctx, 0.55f);
        }
        [p setLineWidth:1.0f];
        [p stroke];
        CGContextSetAlpha(ctx, 1.0f);
    }
}

@end

// v261206-BIG(笔记13.22(3)③): 全局"当前页"标识（菜单高亮与页面共用同一来源）。
// 0=聊天, 1=模型管理, 2=角色管理, 3=日志, 4=设置；5=导出(动作,不算页)。
NSString *const DrawerCurrentPageDidChangeNotification = @"DrawerCurrentPageDidChange";
static NSString *const kCurrentPageKey = @"drawer.currentPage";
static NSInteger const kCurrentPageChat = 0;

static NSString *const kMenuCellID = @"MenuSheetCardCell";
static NSString *const kConvCellID  = @"MenuSheetConvCell";

static CGFloat const kSheetAnimDuration = 0.28f;

// Sheet layout (pt).
// v261025-6: kSheetBarH 64 → 50（用户反馈「太宽」）。50 = 状态栏 20 +
// 可见皮革区 30pt，正好放下 30pt 高的按钮 + 标题，不再像 64 时下面留 14pt
// 空白。kSearchY / kTableY 相应上移 14pt，菜单列表多出 14pt 显示内容。
static CGFloat const kSheetBarH     = 50.0f;   // status 20 + nav 30 (compact)
static CGFloat const kSearchY       = 60.0f;   // 50 + 10pt gap
static CGFloat const kSearchH       = 34.0f;
static CGFloat const kTableY        = 102.0f;   // 60 + 34 + 8pt gap
static CGFloat const kRowH          = 42.0f;
// v261025-5: removed kStripH — the bottom chips strip is gone (user said
// "这也太丑了" + chip text truncated to "你…"); recent conversations
// now live as proper list rows in section 1 of the table.

// Menu model — three sections (search box empty).
// v261025-6: 用户要求把「管理」段放在「最近对话」段前面 — 这样消息多时
// 进设置/模型管理不需要翻过一长串历史。重排后:
//   section 0 = chat (新对话, 1 行)
//   section 1 = manage (模型/角色/日志/设置, 4 行)
//   section 2 = recent (最近对话, 最多 6 行)
enum {
    kMenuSectionChat = 0,        // 新对话
    kMenuSectionManage,          // 模型管理 / 角色管理 / 日志 / 设置
    kMenuSectionRecent,         // 最近对话 — up to kMaxRecent rows of recent convs
    kMenuSectionCount,
    kMenuSectionConv = 0        // search mode: conversation results
};

enum {
    kMenuRowNewChat = 0,
    kMenuRowCurrentChat = 1, // v261217: 当前对话（与「新对话」独立的返回动作）
    kMenuRowHistory = 2,     // v261217: 历史记录（木架索引卡页）
    kMenuRowChatCount = 3,

    kMenuRowModels = 0,
    kMenuRowCharacters = 1,
    kMenuRowLogs = 2,
    kMenuRowSettings = 3,
    kMenuRowExport = 4,         // v261025-6: 导出对话到 JSON
    kMenuRowManageCount = 5     // was 4, now 5 with 导出
};

// v261025-5: cap on recent-conv rows shown in the menu — keeps the
// menu scroll length sane on the iPhone 3GS (320x480 screen).
static NSInteger const kMaxRecent = 6;

@interface DrawerViewController () <UITableViewDataSource, UITableViewDelegate,
                                     UITextFieldDelegate,
                                     UIActionSheetDelegate, UIAlertViewDelegate> {
    UINavigationController *_mainNav;

    // 2011 概念稿：左侧皮革抽屉（iPhone 帘子式覆盖；iPad 常驻侧栏）。
    UIView      *_sheetView;
    UIView      *_sheetBgView;
    // v261025-11 (#12): the hand-rolled leather bar (UIImageView + custom
    // glass buttons + embossed title label) replaced with a NATIVE iOS 6
    // UINavigationBar — system-drawn gradient/bevel in both themes, native
    // bar-button-item styling, zero custom chrome to maintain.
    UINavigationBar *_navBar;
    BOOL _recentExpanded;          // v261025-11 (#5): 显示更多… toggle
    NSInteger _recentTotalCount;   // v261025-11 (#5): total usable convs

    // Search.
    UITextField *_searchField;
    UIImageView *_searchSlot;

    // Menu list.
    UITableView *_menuTable;
    NSArray     *_menuIcons;      // re-built on theme change

    // v261025-5: recent conversations displayed as list rows in
    // section kMenuSectionRecent (replaces the bottom chip strip — the
    // user said the chips looked unfinished and the truncated "你…" text
    // was ugly). Snapshot-once-per-open, like the old chip list.
    NSArray     *_recentConversations;

    // v261025-8: long-press-to-delete state — the conversation id pending
    // confirmation (ActionSheet tag 750 → Alert tag 751 chain).
    NSString    *_pendingDeleteConversationID;

    // Search state.
    NSString    *_searchQuery;    // nil/empty → menu mode
    NSArray     *_searchResults;  // filtered conversations

    UIViewController *_pendingPushVC;  // deferred menu push (v261025-1)
    BOOL         _open;
    UIStatusBarStyle _savedStatusBarStyle;

    // v261206-BIG(笔记13.22(3)①): 折叠态可点 peek 把手（iPad only）——
    // 屏幕左缘一条有厚度的金属竖条，点它展开菜单；展开态隐藏。
    UIButton     *_peekHandle;
    // 展开态盖在薄板上的透明遮罩，点击关闭菜单（QQ 式点外部关闭）。
    UIControl    *_outsideMask;
    // v261206-BIG2(笔记13.25(5)b): 展开态暂存聊天页左上"菜单"按钮，
    // 隐藏它（薄板右移后会露到右上、与"完成/+新对话"重复）；关闭时还原。
    UIBarButtonItem *_savedChatMenuButton;
}
// v261206-BIG: peek 把手 / 点外部关闭 —— 前向声明（老 armv7 编译器要求先声明后调用）
- (void)bringPeekToFront;
- (void)_peekTapped;
- (UIImage *)_peekHandleImageOfSize:(CGSize)size;
- (void)_layoutPeekAndMask;
- (void)_functionalPageMenuTapped;
- (void)_hideChatMenuButtonForOpen;
- (void)_restoreChatMenuButtonForClose;
- (NSInteger)_pageForFlatIndex:(NSInteger)flat;
- (void)_currentChatTapped;
- (void)_currentChatAfterClose;
@end

@implementation DrawerViewController

#pragma mark - v261206-BIG 全局当前页状态（class 级，菜单与页面共用）
+ (NSInteger)currentPage
{
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:kCurrentPageKey];
    return v ? [v integerValue] : kCurrentPageChat;
}

+ (void)setCurrentPage:(NSInteger)page
{
    NSInteger old = [self currentPage];
    if (old == page) {
        [[NSNotificationCenter defaultCenter]
            postNotificationName:DrawerCurrentPageDidChangeNotification object:nil];
        return;
    }
    [[NSUserDefaults standardUserDefaults]
        setInteger:page forKey:kCurrentPageKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:DrawerCurrentPageDidChangeNotification object:nil];
}

- (UINavigationController *)mainNavigationController
{
    return _mainNav;
}

#pragma mark - Lifecycle

- (id)initWithMainViewController:(UINavigationController *)mainNav
{
    if (self = [super initWithNibName:nil bundle:nil]) {
        _mainNav = [mainNav retain];

        // The menu toggles itself when ChatViewController posts the
        // toggle notification (hamburger button) — no direct coupling.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_onToggleRequest)
                                                     name:DrawerViewControllerToggleNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    // Cancel the deferred push if the menu is being torn down mid-delay.
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [_pendingPushVC release];
    [_mainNav release];
    [_sheetBgView release];
    [_sheetView release];
    [_navBar release];   // v261025-11: replaces sheetBar/doneButton/newChatButton/sheetTitle
    [_searchField release];
    [_searchSlot release];
    [_menuTable release];
    [_menuIcons release];
    // v261025-5: removed _stripSlot / _stripScroll releases (the chip
    // strip is gone).
    [_recentConversations release];
    // v261025-8: long-press delete state.
    [_pendingDeleteConversationID release];
    [_searchQuery release];
    [_searchResults release];
    [_peekHandle release];    // v261206-BIG
    [_outsideMask release];
    [_savedChatMenuButton release];  // v261206-BIG2
    [super dealloc];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    // v261025-31: iOS 7 layout defaults handle navbar extension + insets.
    // No explicit edgesForExtendedLayout needed (iOS 7+ SDK API not in
    // our iOS 6 SDK, but system defaults are correct).

    // v261024-19: STRIPPED @try — no exception tables on cctools-port
    // armv7. _buildViewHierarchy does its own nil-checks. If anything
    // inside it returns early with a partial setup, the fallback below
    // adds the main chat view so the app stays usable.
    [self _buildViewHierarchy];
    if (!_mainNav.view.superview) {
        [self addChildViewController:_mainNav];
        _mainNav.view.frame = self.view.bounds;
        [self.view addSubview:_mainNav.view];
        [_mainNav didMoveToParentViewController:self];
    }
}

// v261217 Classic 2011：iPhone = 帘子式覆盖抽屉（菜单层滑出/滑回，主界面
// 不动）；iPad = 常驻侧栏（横屏 280pt / 竖屏 244pt）。
- (BOOL)_isPadPersistentSidebar
{
    return UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad;
}

- (BOOL)_usesClassicDrawerStyle
{
    // 2011 皮革+纸卡样式只用于 iOS5/6 拟物分支；iOS7+ 保持系统扁平。
    return !IsIOS7OrLater();
}

- (CGFloat)_sheetWidthForBounds:(CGRect)bounds
{
    if ([self _isPadPersistentSidebar]) {
        BOOL landscape = bounds.size.width > bounds.size.height;
        CGFloat w = landscape ? 280.0f : 244.0f;
        CGFloat cap = floorf(bounds.size.width * 0.42f);
        if (cap > 0.0f && w > cap) w = cap;
        return w;
    }
    CGFloat w = 252.0f;
    if (w > bounds.size.width - 68.0f) w = bounds.size.width - 68.0f;
    if (w < 180.0f) w = MAX(180.0f, bounds.size.width - 40.0f);
    return w;
}

- (void)_updateSheetShadowPath
{
    if (!_sheetView) return;
    if (!IsIOS7OrLater()) {
        _sheetView.layer.shadowColor = [UIColor blackColor].CGColor;
        _sheetView.layer.shadowOpacity = 0.55f;
        _sheetView.layer.shadowRadius = 8.0f;
        _sheetView.layer.shadowOffset = CGSizeMake(3.0f, 0.0f);
        CGPathRef p = CGPathCreateWithRect(_sheetView.bounds, NULL);
        _sheetView.layer.shadowPath = p;
        if (p) CGPathRelease(p);
    } else {
        _sheetView.layer.shadowOpacity = 0.0f;
        _sheetView.layer.shadowPath = NULL;
    }
}

// 布局主界面与菜单的最终 frame（iPhone 帘子式 / iPad 常驻侧栏统一入口）。
- (void)_layoutMainAndSheet
{
    if (!_sheetView) return;
    CGRect vb = self.view.bounds;
    CGFloat W = [self _sheetWidthForBounds:vb];
    CGFloat H = vb.size.height;
    BOOL pad = [self _isPadPersistentSidebar];
    if (pad) {
        _sheetView.hidden = NO;
        _sheetView.frame = CGRectMake(0.0f, 0.0f, W, H);
        _mainNav.view.frame = CGRectMake(W, 0.0f, MAX(1.0f, vb.size.width - W), H);
    } else {
        _sheetView.frame = CGRectMake(_open ? 0.0f : -W, 0.0f, W, H);
        _sheetView.hidden = !_open;
        _mainNav.view.frame = vb;
    }
    [self _updateSheetShadowPath];
    [self _layoutPeekAndMask];
}

// v261201-1: iOS 5/6 方向授权（iOS 7+ 由 AppDelegate 的
// application:supportedInterfaceOrientationsForWindow: 接管）。
// 没有它，iPad 上 plist 声明四向但 VC 默认只认竖屏 → 横屏时内容被旋转塞进
// 横屏，文字竖排（用户 iPad 截图的直接症状）。
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)toInterfaceOrientation
{
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) return YES;
    return (toInterfaceOrientation == UIInterfaceOrientationPortrait);
}

- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)fromInterfaceOrientation
{
    [super didRotateFromInterfaceOrientation:fromInterfaceOrientation];
    if (!_sheetView) return;
    [self _layoutMainAndSheet];
    if ([self _isPadPersistentSidebar]) {
        // iPad 常驻侧栏宽度变化（横 280 / 竖 244）→ 主界面可用宽度变了，
        // 通知 ChatVC 重新计算行高/输入栏（异步等布局稳定后再发）。
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:UIApplicationDidChangeStatusBarOrientationNotification
                              object:nil];
        });
    }
}

- (void)_buildViewHierarchy
{
    self.view.backgroundColor = [UIColor blackColor];

    // --- Menu thick plate (地基，常驻左侧底层，不动) -------------------
    // v261205-REVEAL：先把菜单厚板加到底层；界面薄板后加、盖在上面。
    CGFloat W = [self _sheetWidthForBounds:self.view.bounds];
    CGFloat H = self.view.bounds.size.height;
    if (H < 200) H = [[UIScreen mainScreen] bounds].size.height;  // bounds-zero guard

    BOOL padPersistent = [self _isPadPersistentSidebar];
    BOOL classicDrawer = [self _usesClassicDrawerStyle];
    _sheetView = [[UIView alloc] initWithFrame:CGRectMake(padPersistent ? 0.0f : -W, 0, W, H)];
    // v261201-7: 移除 FlexibleWidth —— 宽度完全由 _sheetWidthForBounds + didRotate 控制；
    // 高度仍弹性，跟随横竖屏高度变化。
    _sheetView.autoresizingMask = UIViewAutoresizingFlexibleHeight;
    _sheetView.backgroundColor = classicDrawer
        ? [iOS6Theme colorWithHex:@"#2B1D14"]
        : [iOS6Theme pinstripeBackground];
    _sheetView.clipsToBounds = NO;
    if (classicDrawer) {
        _sheetBgView = [[DrawerLeatherBackgroundView alloc] initWithFrame:_sheetView.bounds];
        _sheetBgView.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                         UIViewAutoresizingFlexibleHeight);
        _sheetBgView.userInteractionEnabled = NO;
        [_sheetView addSubview:_sheetBgView];
    }
    [self.view addSubview:_sheetView];

    // --- v261025-11 (#12): NATIVE iOS 6 UINavigationBar --------------------
    // Replaces the hand-rolled leather UIImageView + custom glass buttons
    // + embossed title (4 hand-maintained views → 1 system bar). The system
    // draws the gradient/bevel correctly in BOTH themes; bar buttons get
    // native Done / Bordered styling for free.
    // v261025-31: iOS 7 — navbar extends to y=0 (height 64 = 20 status +
    // 44 content). Translucent bar lets the sheet's white/dark background
    // show through → flat appearance. iOS 6 stays at (0, 20, 44) opaque.
    if (IsIOS7OrLater()) {
        _navBar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 0, W, 64.0f)];
    } else {
        // v261025-32: navbar at y=0 (not y=20) — the navbar's own
        // gradient fills the status bar area. No gap, no filler.
        _navBar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 0, W, 44.0f)];
    }
    _navBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    // v261025-32: barStyle set in _styleSheet (handles dark/light for both iOS 6+7).
    [_sheetView addSubview:_navBar];

    // v261206-BIG(笔记13.22): 去掉中间"菜单"标题——聊天页左上已有"菜单"
    // 按钮，两处并存重复。标题留空，保留 Done / +新对话 两个操作按钮。
    UINavigationItem *item = [[[UINavigationItem alloc]
        initWithTitle:(padPersistent ? NSLocalizedString(@"AI Chat", nil) : nil)] autorelease];
    // Left: native Done bar button (iPhone 帘子式关闭用；iPad 常驻侧栏不需要)。
    if (!padPersistent) {
        item.leftBarButtonItem = [[[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                 target:self
                                 action:@selector(_doneTapped)] autorelease];
    }
    // Right: bordered bar button (native style, not custom-drawn).
    item.rightBarButtonItem = [[[UIBarButtonItem alloc]
        initWithTitle:NSLocalizedString(@"+ 新对话", nil)
                style:UIBarButtonItemStyleBordered
               target:self
               action:@selector(_newChatTapped)] autorelease];
    [_navBar pushNavigationItem:item animated:NO];

    // --- Search slot -------------------------------------------------------
    // iOS 7 nav bar is 64pt tall (status 20 + 44 content); the old fixed
    // kSearchY=60 tucked the search field under the bar. Shift it below.
    CGFloat searchY = IsIOS7OrLater() ? 74.0f : kSearchY;
    CGFloat tableY = searchY + kSearchH + 8.0f;
    _searchSlot = [[UIImageView alloc] initWithFrame:CGRectMake(10, searchY, W - 20, kSearchH)];
    _searchSlot.image = [iOS6Theme stretchableRecessedSlotImage];
    _searchSlot.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_sheetView addSubview:_searchSlot];

    _searchField = [[UITextField alloc] initWithFrame:CGRectMake(14, searchY + 4, W - 28, kSearchH - 8)];
    _searchField.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _searchField.backgroundColor = [UIColor clearColor];
    _searchField.font = [UIFont systemFontOfSize:15];
    _searchField.placeholder = NSLocalizedString(@"搜索对话…", nil);
    _searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _searchField.returnKeyType = UIReturnKeySearch;
    _searchField.autocorrectionType = UITextAutocorrectionTypeNo;
    _searchField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _searchField.delegate = self;
    [_sheetView addSubview:_searchField];

    // --- Menu table (white cards on pinstripe) -----------------------------
    // v261025-5: table now fills ALL the space below the search slot down
    // to the sheet bottom — the bottom chips strip is gone, so there's no
    // reserved strip zone anymore.
    CGFloat tableH = H - tableY;
    if (tableH < 120) tableH = 120;   // tiny-screen guard
    // v261206-BIG2 (笔记13.25(4)(10)): Grouped→Plain。
    // Grouped 让 iOS6 给每个 section 画圆角卡片：浅色露白圆角块、
    // 长按高亮被裁在圆角里、左右漏底——全源于此。Plain 通栏 + 自绘
    // 满幅分组头（iFile 风格）彻底根除。
    _menuTable = [[UITableView alloc] initWithFrame:CGRectMake(0, tableY, W, tableH)
                                             style:UITableViewStylePlain];
    _menuTable.dataSource = self;
    _menuTable.delegate = self;
    _menuTable.backgroundColor = [iOS6Theme pinstripeBackground];
    _menuTable.backgroundView = nil;
    _menuTable.opaque = NO;
    // 所有行自己画满幅底色 + 1px 分隔线（_applyCardBackgroundOnCell），
    // 系统分隔线关掉，避免与自绘的重叠、避免 Plain 的默认 inset。
    _menuTable.separatorStyle = UITableViewCellSeparatorStyleNone;
    _menuTable.separatorColor = [iOS6Theme hairlineColor];
    _menuTable.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                   UIViewAutoresizingFlexibleHeight);
    [_sheetView addSubview:_menuTable];

    // Theme-dependent colors + icons.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_themeChanged)
                                                 name:@"iOS6ThemeDidChangeNotification"
                                               object:nil];
    // v261217: 切换对话后刷新「当前对话」行标题。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_conversationDidChange)
                                                 name:ChatViewControllerDidLoadConversationNotification
                                               object:nil];
    // v261217: 会话列表变化（新发消息/切会话）→ 重建最近对话并刷新「当前对话」标题。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_conversationListDidChange)
                                                 name:ChatViewControllerConversationListDidChangeNotification
                                               object:nil];

    // --- Main interface -------------------------------------------------
    // 2011 概念稿：iPhone 上主界面保持静止，只有菜单层滑出/滑回；
    // iPad 上侧栏常驻，主界面固定在侧栏右侧。
    [self addChildViewController:_mainNav];
    CGRect vb = self.view.bounds;
    if (padPersistent) {
        _mainNav.view.frame = CGRectMake(W, 0.0f, MAX(1.0f, vb.size.width - W), vb.size.height);
    } else {
        _mainNav.view.frame = vb;
    }
    _mainNav.view.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                      UIViewAutoresizingFlexibleHeight);
    [self.view addSubview:_mainNav.view];
    [_mainNav didMoveToParentViewController:self];

    // 遮罩（iPhone 帘子式）：位于主界面之上、菜单之下，点它关闭菜单。
    _outsideMask = [[UIControl alloc] initWithFrame:vb];
    _outsideMask.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.46f];
    _outsideMask.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                     UIViewAutoresizingFlexibleHeight);
    [_outsideMask addTarget:self
                     action:@selector(_doneTapped)
           forControlEvents:UIControlEventTouchUpInside];
    _outsideMask.hidden = YES;
    [self.view addSubview:_outsideMask];

    // 菜单层必须盖在主界面/遮罩之上（帘子式覆盖）。
    [self.view bringSubviewToFront:_outsideMask];
    [self.view bringSubviewToFront:_sheetView];

    _open = padPersistent;   // iPad 常驻侧栏始终处于展开态
    [self _styleSheet];
    [self _layoutMainAndSheet];
    if (padPersistent) {
        // 首帧主界面宽度与 ChatVC 创建时不同（侧栏占位），布局稳定后
        // 通知 ChatVC 重算行高/空态/输入栏。
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:UIApplicationDidChangeStatusBarOrientationNotification
                              object:nil];
        });
    }
}

// v261206-BIG: 把手始终是屏幕最左缘的可点入口，确保在最上层。
- (void)bringPeekToFront
{
    if (_peekHandle) [self.view bringSubviewToFront:_peekHandle];
}

- (void)_peekTapped
{
    [self openSidebar];
}

// v261206-BIG: 画有厚度的 peek 把手（代码绘制，缓存成图，避免每帧 CG）。
- (UIImage *)_peekHandleImageOfSize:(CGSize)size
{
    if (size.width < 1 || size.height < 1) return nil;
    CGFloat scale = [[UIScreen mainScreen] scale];
    if (scale < 1) scale = 1;
    UIGraphicsBeginImageContextWithOptions(size, NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) { UIGraphicsEndImageContext(); return nil; }
    CGRect r = CGRectMake(0, 0, size.width, size.height);
    // 金属底渐变（左暗右亮，做出圆柱厚度感）
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    UIColor *c0 = [iOS6Theme isDarkMode]
        ? [iOS6Theme colorWithHex:@"#3A4046"] : [iOS6Theme colorWithHex:@"#B8BEC4"];
    UIColor *c1 = [iOS6Theme isDarkMode]
        ? [iOS6Theme colorWithHex:@"#20262B"] : [iOS6Theme colorWithHex:@"#8A9096"];
    const void *cols[] = { [c0 CGColor], [c1 CGColor] };
    CFArrayRef arr = CFArrayCreate(kCFAllocatorDefault, cols, 2,
                                   &kCFTypeArrayCallBacks);
    CGFloat locs[2] = { 0.0f, 1.0f };
    CGGradientRef g = CGGradientCreateWithColors(cs, arr, locs);
    CGContextFillRect(ctx, r);
    CGContextDrawLinearGradient(ctx, g,
                                CGPointMake(0, 0),
                                CGPointMake(size.width, 0), 0);
    CGGradientRelease(g);
    CFRelease(arr);
    CGColorSpaceRelease(cs);
    // 右侧 1px 高光（圆柱反光边）
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:1.0f alpha:0.5f].CGColor);
    CGContextFillRect(ctx, CGRectMake(size.width - 2, 0, 1, size.height));
    // 左缘 1px 暗边（咬合到屏幕边）
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:0.4f].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, 0, 1, size.height));
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

// v261217: 帘子式覆盖 / iPad 常驻侧栏 —— 不再使用左缘 peek 把手。
- (void)_layoutPeekAndMask
{
    CGRect vb = self.view.bounds;
    if (_peekHandle) _peekHandle.hidden = YES;
    if (_outsideMask) {
        _outsideMask.frame = vb;
        _outsideMask.hidden = [self _isPadPersistentSidebar] ? YES : !_open;
    }
}


- (void)_styleSheet
{
    if (!_sheetView || !_menuTable || !_searchField || !_navBar) {
        NSLog(@"[MenuSheet] _styleSheet: missing subview — skip");
        return;
    }
    // v261025-30: sheet background matches navbar style (not pinstripe).
    // The pinstripe moved to the table itself (_menuTable.backgroundColor).
    // This eliminates the status-bar-area gap at the root: the area behind
    // the status bar is now the same color family as the navbar, not
    // pinstripe. No filler view needed.
    // v261025-31: iOS 7 — sheet background is solid white/dark (not the
    // iOS 6 blue-gray). The translucent navbar shows this through → clean
    // flat appearance, no blue status bar.
    BOOL classic = [self _usesClassicDrawerStyle];
    if (_sheetBgView) _sheetBgView.hidden = !classic;
    if (classic) {
        // 2011 概念稿：皮革抽屉背景（DrawerLeatherBackgroundView 负责绘制）。
        // v261219-UI: 浅色模式用浅植鞣革兜底色（与 drawRect 的浅革渐变同族）。
        _sheetView.backgroundColor = [iOS6Theme colorWithHex:
            ([iOS6Theme isDarkMode] ? @"#2B1D14" : @"#8A6B4F")];
        _navBar.barStyle = UIBarStyleBlack;
        _menuTable.backgroundColor = [UIColor clearColor];
        _menuTable.backgroundView = nil;
    } else {
        if ([iOS6Theme isDarkMode]) {
            _sheetView.backgroundColor = IsIOS7OrLater()
                ? [UIColor colorWithRed:0.11f green:0.11f blue:0.11f alpha:1.0f]
                : [iOS6Theme navbarBottomColor];
        } else {
            _sheetView.backgroundColor = IsIOS7OrLater()
                ? [UIColor whiteColor]
                : [iOS6Theme navbarBottomColor];
        }
        _navBar.barStyle = [iOS6Theme isDarkMode] ? UIBarStyleBlack : UIBarStyleDefault;
        if (!IsIOS7OrLater()) {
            UIColor *alu = [iOS6Theme brushedAluminumPatternColor];
            if (alu) _menuTable.backgroundColor = alu;
            else _menuTable.backgroundColor = [iOS6Theme pinstripeBackground];
        } else {
            _menuTable.backgroundColor = [iOS6Theme pinstripeBackground];
        }
    }
    _menuTable.separatorColor = classic ? [UIColor clearColor] : [iOS6Theme hairlineColor];
    _menuTable.separatorStyle = IsIOS7OrLater()
        ? UITableViewCellSeparatorStyleSingleLine
        : UITableViewCellSeparatorStyleNone;
    if (IsIOS7OrLater()) {
        // iOS 7 search field: flat rounded grey capsule (the iOS 6 recessed
        // slot image returns nil here, which previously left the field
        // floating with no visible container at all).
        _searchSlot.image = nil;
        _searchSlot.backgroundColor = [iOS6Theme isDarkMode]
            ? [iOS6Theme colorWithHex:@"#2C2C2E"]
            : [iOS6Theme colorWithHex:@"#E9E9EB"];
        _searchSlot.layer.cornerRadius = 10.0f;
        _searchSlot.layer.masksToBounds = YES;
    } else if (classic) {
        // 2011：纸面索引槽（象牙纸 + 细边），与下方纸卡/木架同一套材质，
        // 不再用深色塑料凹槽（截图里和皮革/纸卡割裂）。
        _searchSlot.image = nil;
        _searchSlot.backgroundColor = DrawerPaperColorB();
        _searchSlot.layer.cornerRadius = 7.0f;
        _searchSlot.layer.masksToBounds = YES;
        _searchSlot.layer.borderWidth = 1.0f;
        _searchSlot.layer.borderColor = [DrawerCardBorderColor() CGColor];
    } else {
        _searchSlot.backgroundColor = [UIColor clearColor];
        _searchSlot.layer.cornerRadius = 0.0f;
        _searchSlot.image = [iOS6Theme stretchableRecessedSlotImage];
    }
    // v261025-5: _stripSlot removed (chips strip gone).

    _searchField.textColor = classic ? DrawerInkColor() : [iOS6Theme textColor];
    // v261217-FIX(iOS5): attributedPlaceholder 是 iOS 6+ API，iOS 5 上调用会
    // unrecognized selector 启动即崩。先探 respondsToSelector，不支持则回退普通 placeholder。
    BOOL canAttrPH = [_searchField respondsToSelector:@selector(setAttributedPlaceholder:)];
    if (classic && canAttrPH) {
        NSDictionary *phAttrs = [NSDictionary dictionaryWithObjectsAndKeys:
            [UIFont systemFontOfSize:15], NSFontAttributeName,
            DrawerSubInkColor(), NSForegroundColorAttributeName, nil];
        _searchField.attributedPlaceholder =
            [[[NSAttributedString alloc] initWithString:NSLocalizedString(@"搜索对话…", nil)
                                             attributes:phAttrs] autorelease];
    } else {
        if (canAttrPH) _searchField.attributedPlaceholder = nil;
        _searchField.placeholder = NSLocalizedString(@"搜索对话…", nil);
    }
    if (classic && [_searchField respondsToSelector:@selector(setKeyboardAppearance:)]) {
        [_searchField setKeyboardAppearance:UIKeyboardAppearanceAlert];
    }

    // Menu icons tinted with the saturated selected-blue.
    UIColor *iconColor = classic ? DrawerInkColor() : [iOS6Theme tabBarSelectedTintColor];
    // Flat icon order matches the new flat title index (see
    // _titleForFlatIndex: 0=新对话, 1=模型管理, 2=角色管理, 3=日志, 4=设置, 5=导出).
    NSArray *types = [NSArray arrayWithObjects:
                      [NSNumber numberWithInt:IconTypeSparkle],      // 0 新对话
                      [NSNumber numberWithInt:IconTypeChatBubble],   // 1 当前对话
                      [NSNumber numberWithInt:IconTypeClock],        // 2 历史记录
                      [NSNumber numberWithInt:IconTypeLayers],       // 3 模型管理
                      [NSNumber numberWithInt:IconTypePerson],       // 4 角色管理
                      [NSNumber numberWithInt:IconTypeDoc],          // 5 日志
                      [NSNumber numberWithInt:IconTypeGear],         // 6 设置
                      [NSNumber numberWithInt:IconTypeExport],       // 7 导出
                      nil];
    NSMutableArray *imgs = [NSMutableArray arrayWithCapacity:[types count]];
    for (NSNumber *tn in types) {
        UIImage *img = [IconDrawing imageForType:(IconType)[tn intValue]
                                            size:CGSizeMake(26, 26)
                                           color:iconColor];
        if (img) [imgs addObject:img];
    }
    [_menuIcons release];
    _menuIcons = [imgs retain];

    [_menuTable reloadData];
    [self _rebuildRecentList];
    // v261206-BIG: 首帧/主题切换后刷新 peek 把手（跟着主题重绘金属色）。
    [self _layoutPeekAndMask];
    [self bringPeekToFront];
}

#pragma mark - Theme / toggle notifications

- (void)_conversationDidChange
{
    [self _rebuildRecentList];
    if (_menuTable) [_menuTable reloadData];
}

- (void)_conversationListDidChange
{
    [self _rebuildRecentList];
    if (_menuTable) [_menuTable reloadData];
}

- (void)_themeChanged
{
    [self _styleSheet];
    // v261219-UI: 皮革背景已分深浅模式，主题切换必须触发重绘。
    [_sheetBgView setNeedsDisplay];
    [self _layoutMainAndSheet];
    if (_open && ![self _isPadPersistentSidebar]) {
        UIStatusBarStyle menuStyle = [self _usesClassicDrawerStyle]
            ? (IsIOS7OrLater() ? (UIStatusBarStyle)1 : UIStatusBarStyleBlackOpaque)
            : [iOS6Theme statusBarStyleForTheme];
        [[UIApplication sharedApplication] setStatusBarStyle:menuStyle animated:NO];
    }
}

- (void)_onToggleRequest
{
    [self toggleSidebar];
}

#pragma mark - Open / close (slide DOWN from the top edge)

- (void)toggleSidebar
{
    if ([self _isPadPersistentSidebar]) return;   // 常驻侧栏无需开关
    if (_open) {
        [self closeSidebarAnimated:YES];
    } else {
        [self openSidebar];
    }
}

// v261206-BIG2(笔记13.25(3)): 功能页左上"菜单"按钮 —— 从任何功能页
// 呼出菜单切页。当前页已在 didSelect 标记，这里只负责展开抽屉。
- (void)_functionalPageMenuTapped
{
    if ([self _isPadPersistentSidebar]) return;
    if (_open) {
        [self closeSidebarAnimated:YES];
    } else {
        [self openSidebar];
    }
}

// v261206-BIG2(笔记13.25(5)b): 展开时隐藏栈底聊天页左上"菜单"按钮——
// 薄板右移到 revealX 后，它会出现在右上、与抽屉的"完成/+新对话"重复且无意义。
- (void)_hideChatMenuButtonForOpen
{
    // 只处理栈底 ChatVC；功能页的菜单按钮要保留（那才是切页入口）。
    UIViewController *root = nil;
    if ([_mainNav.viewControllers count] > 0) {
        root = [_mainNav.viewControllers objectAtIndex:0];
    }
    if (!root || ![root isKindOfClass:[ChatViewController class]]) return;
    UIBarButtonItem *btn = root.navigationItem.leftBarButtonItem;
    if (btn) {
        [_savedChatMenuButton release];
        _savedChatMenuButton = [btn retain];
        root.navigationItem.leftBarButtonItem = nil;
    }
}

// 折叠时还原聊天页菜单按钮。
- (void)_restoreChatMenuButtonForClose
{
    UIViewController *root = nil;
    if ([_mainNav.viewControllers count] > 0) {
        root = [_mainNav.viewControllers objectAtIndex:0];
    }
    if (!root || ![root isKindOfClass:[ChatViewController class]]) return;
    if (_savedChatMenuButton) {
        root.navigationItem.leftBarButtonItem = _savedChatMenuButton;
        [_savedChatMenuButton release];
        _savedChatMenuButton = nil;
    }
}

- (void)openSidebar
{
    if ([self _isPadPersistentSidebar]) return;   // 常驻侧栏一直展开
    if (_open) return;
    _open = YES;
    [self _rebuildRecentList];
    [_menuTable reloadData];
    _savedStatusBarStyle = [UIApplication sharedApplication].statusBarStyle;
    UIStatusBarStyle menuStyle = [self _usesClassicDrawerStyle]
        ? (IsIOS7OrLater() ? (UIStatusBarStyle)1 : UIStatusBarStyleBlackOpaque)
        : [iOS6Theme statusBarStyleForTheme];
    [[UIApplication sharedApplication] setStatusBarStyle:menuStyle animated:NO];
    CGRect vb = self.view.bounds;
    CGFloat W = [self _sheetWidthForBounds:vb];
    _sheetView.hidden = NO;
    _sheetView.frame = CGRectMake(-W, 0.0f, W, vb.size.height);
    if (_outsideMask) _outsideMask.hidden = NO;
    [UIView animateWithDuration:kSheetAnimDuration
                          delay:0.0f
                        options:(UIViewAnimationOptionCurveEaseInOut |
                                 UIViewAnimationOptionBeginFromCurrentState)
                     animations:^{
        // 帘子式：只把菜单层从左侧滑出，主界面原地不动。
        _sheetView.frame = CGRectMake(0.0f, 0.0f, W, vb.size.height);
    }
                     completion:nil];
}

- (void)closeSidebarAnimated:(BOOL)animated
{
    if ([self _isPadPersistentSidebar]) {
        // 常驻侧栏不收起（push 等动作的延迟逻辑仍照常生效）。
        [_searchField resignFirstResponder];
        return;
    }
    if (!_open) return;
    _open = NO;
    [[UIApplication sharedApplication] setStatusBarStyle:_savedStatusBarStyle
                                                animated:NO];
    [_searchField resignFirstResponder];
    CGRect vb = self.view.bounds;
    CGFloat W = [self _sheetWidthForBounds:vb];
    void (^finish)(BOOL) = ^(BOOL finished) {
        (void)finished;
        _sheetView.hidden = YES;
        if (_outsideMask) _outsideMask.hidden = YES;
    };
    if (animated) {
        [UIView animateWithDuration:kSheetAnimDuration
                              delay:0.0f
                            options:(UIViewAnimationOptionCurveEaseInOut |
                                     UIViewAnimationOptionBeginFromCurrentState)
                         animations:^{
            // 帘子式：菜单层滑回屏幕外，主界面保持原样。
            _sheetView.frame = CGRectMake(-W, 0.0f, W, vb.size.height);
        }
                         completion:finish];
    } else {
        _sheetView.frame = CGRectMake(-W, 0.0f, W, vb.size.height);
        finish(YES);
    }
}

- (void)_doneTapped
{
    [self closeSidebarAnimated:YES];
}

- (void)_newChatTapped
{
    // v261206-BIG: 回聊天页 → 当前页归位到聊天（高亮同源）。
    [[self class] setCurrentPage:kCurrentPageChat];
    [self closeSidebarAnimated:YES];
    [self performSelector:@selector(_newChatAfterClose)
               withObject:nil
               afterDelay:kSheetAnimDuration + 0.03];
}

#pragma mark - Deferred push (v261025-1 navigation fix, preserved)

- (void)pushViewControllerAfterClose:(UIViewController *)vc
{
    // v261206-BIG(笔记13.22(3)③): 功能页平级化——无系统返回按钮，全靠菜单切页。
    // v261206-BIG2(笔记13.25(3)): 但必须给功能页补一个"菜单"入口，否则
    // 返回按钮藏了、菜单按钮又没有 → iOS6 无边缘右滑 → 困死在功能页。
    // 用本 Drawer 作 target，发同一个 toggle 通知，与聊天页菜单按钮同源。
    vc.navigationItem.hidesBackButton = YES;
    if ([self _isPadPersistentSidebar]) {
        // iPad 常驻侧栏：不需要「菜单」入口，直接 push。
        vc.navigationItem.leftBarButtonItem = nil;
        [self _pushNow:vc];
        return;
    }
    UIBarButtonItem *menuBtn =
        [[[UIBarButtonItem alloc] initWithTitle:NSLocalizedString(@"菜单", nil)
                                          style:UIBarButtonItemStyleBordered
                                         target:self
                                         action:@selector(_functionalPageMenuTapped)] autorelease];
    vc.navigationItem.leftBarButtonItem = menuBtn;
    [self closeSidebarAnimated:YES];
    // Push once the sheet has slid back up — concurrent push + slide
    // animations look chaotic.
    [self performSelector:@selector(_pushNow:) withObject:vc
               afterDelay:kSheetAnimDuration + 0.03];
}

- (void)_pushNow:(UIViewController *)vc
{
    // v261025-1: iOS 6 UINavigationController BUG — popToRootViewControllerAnimated:
    // followed by pushViewController:animated: in the SAME runloop tick
    // corrupts the container's transition state ("nested pop animation"
    // / bar never appears / SIGSEGV inside UINavigationItem layout). The
    // old code did exactly that. Fix: pop without animation AND defer the
    // push to the next runloop turn so the container completes its layout
    // pass in between.
    if (!vc) return;
    if ([_mainNav.viewControllers count] > 1) {
        [_mainNav popToRootViewControllerAnimated:NO];
    }
    // Hold the VC ourselves; the afterDelay retains self, not the VC.
    if (_pendingPushVC != vc) {
        [_pendingPushVC release];
        _pendingPushVC = [vc retain];
    }
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                              selector:@selector(_deferredPushNow)
                                                object:nil];
    [self performSelector:@selector(_deferredPushNow)
               withObject:nil
               afterDelay:0.05];
}

- (void)_deferredPushNow
{
    UIViewController *vc = _pendingPushVC;
    if (!vc) return;
    // Defensive: the menu only ever pushes from the chat root. If the
    // stack somehow grew in between, collapse it first (no animation,
    // then push animated on THIS tick — never pop+push same tick).
    if ([_mainNav.viewControllers count] > 1) {
        [_mainNav popToRootViewControllerAnimated:NO];
    }
    [_mainNav pushViewController:vc animated:YES];
    [_pendingPushVC release];
    _pendingPushVC = nil;
}

- (void)_newChatAfterClose
{
    ChatViewController *chat = nil;
    if ([_mainNav.viewControllers count] > 0) {
        chat = [_mainNav.viewControllers objectAtIndex:0];
    }
    if (![chat isKindOfClass:[ChatViewController class]]) return;
    // v261217-FIX: 在其他功能页（历史/模型/角色/日志/设置）时按「新对话」
    // 之前只对栈底 ChatVC 调 startNewConversation，当前页面仍停留在功能页，
    // 看起来像"点了没反应"。先无动画 pop 回聊天根，再开新会话。
    if ([_mainNav.viewControllers count] > 1) {
        [_mainNav popToRootViewControllerAnimated:NO];
    }
    [chat startNewConversation];
    [[self class] setCurrentPage:kCurrentPageChat];
}

- (void)_currentChatTapped
{
    [[self class] setCurrentPage:kCurrentPageChat];
    [self closeSidebarAnimated:YES];
    [self performSelector:@selector(_currentChatAfterClose)
               withObject:nil
               afterDelay:kSheetAnimDuration + 0.05];
}

// 「当前对话」：回到栈底聊天页并定位到当前会话（不新建）。
- (void)_currentChatAfterClose
{
    NSString *cid = [[NSUserDefaults standardUserDefaults]
                     objectForKey:ChatViewControllerCurrentConversationIDKey];
    [[self class] setCurrentPage:kCurrentPageChat];
    if ([_mainNav.viewControllers count] > 1) {
        [_mainNav popToRootViewControllerAnimated:NO];
    }
    if (cid.length > 0) {
        [[NSNotificationCenter defaultCenter]
            postNotificationName:ChatViewControllerDidLoadConversationNotification
                          object:nil
                        userInfo:@{ChatViewControllerConversationIDKey: cid}];
    }
}

// v261025-8: attach the long-press delete gesture to a conversation-row
// cell. Idempotent — the shared kConvCellID pool means the same cell can
// pass through here in both search and recent modes, so check the
// existing recognizers first.
- (void)_installDeleteGestureOnCell:(UITableViewCell *)cell
{
    if (!cell) return;
    if ([cell.gestureRecognizers count] > 0) return;   // already installed
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(_conversationLongPressed:)];
    lp.minimumPressDuration = 0.6f;
    [cell addGestureRecognizer:lp];
    [lp release];
}

// v261025-8: long-press on a conversation row (search result or recent
// list) → ActionSheet → confirmation alert → delete from the store.
- (void)_conversationLongPressed:(UILongPressGestureRecognizer *)gesture
{
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UITableViewCell *cell = (UITableViewCell *)gesture.view;
    if (![cell isKindOfClass:[UITableViewCell class]]) return;
    NSIndexPath *ip = [_menuTable indexPathForCell:cell];
    if (!ip) return;
    Conversation *conv = nil;
    if (_searchQuery.length > 0) {
        if (ip.row >= 0 && ip.row < (NSInteger)[_searchResults count]) {
            conv = [_searchResults objectAtIndex:ip.row];
        }
    } else if (ip.section == kMenuSectionRecent) {
        if (ip.row >= 0 && ip.row < (NSInteger)[_recentConversations count]) {
            conv = [_recentConversations objectAtIndex:ip.row];
        }
    }
    if (!conv || !conv.conversationID) return;

    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"MenuSheet long-press delete → conversation %@", conv.conversationID]];
    if (_pendingDeleteConversationID != conv.conversationID) {
        [_pendingDeleteConversationID release];
        _pendingDeleteConversationID = [conv.conversationID retain];
    }
    UIActionSheet *sheet = [[[UIActionSheet alloc]
        initWithTitle:[NSString stringWithFormat:@"%@ \"%@\"",
                       NSLocalizedString(@"删除对话", nil),
                       conv.displayTitle ?: @"(无标题)"]
             delegate:self
    cancelButtonTitle:NSLocalizedString(@"取消", nil)
    destructiveButtonTitle:NSLocalizedString(@"删除对话", nil)
         otherButtonTitles:nil] autorelease];
    sheet.tag = 750;
    [sheet showInView:_sheetView];
}

// Rebuild the snapshot of recent conversations shown in section
// kMenuSectionRecent. Called once per sheet open + once on theme change.
// The list is bounded by kMaxRecent (6) to keep the menu scroll length
// sane on a 320x480 3GS screen.
- (void)_rebuildRecentList
{
    NSArray *convs = [[ConversationStore sharedStore] conversations];
    NSMutableArray *usable = [NSMutableArray arrayWithCapacity:[convs count]];
    for (Conversation *c in convs) {
        if ([c isKindOfClass:[Conversation class]] && [c.messages count] > 0) {
            [usable addObject:c];
        }
    }
    // v261025-11 (#5): track the TOTAL usable count so the menu knows
    // whether to render the "显示更多…" row; when expanded, show all.
    _recentTotalCount = (NSInteger)[usable count];
    if (!_recentExpanded && [usable count] > kMaxRecent) {
        usable = [[[usable subarrayWithRange:NSMakeRange(0, kMaxRecent)] copy] autorelease];
    }
    [_recentConversations release];
    _recentConversations = [usable retain];
}

- (NSString *)_relativeDateString:(NSDate *)date
{
    if (!date) return @"";
    NSTimeInterval delta = -[date timeIntervalSinceNow];
    if (delta < 60.0)         return @"刚刚";
    if (delta < 3600.0)       return [NSString stringWithFormat:@"%.0f分钟前", delta / 60.0];
    if (delta < 86400.0)      return [NSString stringWithFormat:@"%.0f小时前", delta / 3600.0];
    if (delta < 86400.0 * 7)  return [NSString stringWithFormat:@"%.0f天前", delta / 86400.0];
    NSDateFormatter *df = [[[NSDateFormatter alloc] init] autorelease];
    [df setDateFormat:@"MM-dd"];
    return [df stringFromDate:date];
}

// Tap on a recent-conv row → close the sheet, then load that conversation
// in the root ChatVC. Same deferred-open pattern as the old chip code.
- (void)_openRecentConvAfterClose:(NSNumber *)convIndex
{
    NSInteger idx = convIndex ? [convIndex integerValue] : -1;
    if (idx < 0 || idx >= (NSInteger)[_recentConversations count]) return;
    Conversation *conv = [_recentConversations objectAtIndex:idx];
    if (!conv) return;
    ChatViewController *chat = nil;
    if ([_mainNav.viewControllers count] > 0) {
        chat = [_mainNav.viewControllers objectAtIndex:0];
    }
    if ([chat isKindOfClass:[ChatViewController class]] && conv.conversationID) {
        [[Logger sharedLogger] info:[NSString stringWithFormat:@"MenuSheet recent → conversation %d", (int)idx]];
        // v261206-BIG: 平级切回聊天——回根 ChatVC 并归位当前页。
        [[self class] setCurrentPage:kCurrentPageChat];
        if ([_mainNav.viewControllers count] > 1) {
            [_mainNav popToRootViewControllerAnimated:NO];
        }
        [[NSNotificationCenter defaultCenter]
            postNotificationName:ChatViewControllerDidLoadConversationNotification
                          object:nil
                        userInfo:@{ChatViewControllerConversationIDKey: conv.conversationID}];
    }
}

#pragma mark - Search (filters conversations)

- (BOOL)textFieldShouldReturn:(UITextField *)textField
{
    [textField resignFirstResponder];
    return YES;
}

- (BOOL)textField:(UITextField *)textField
shouldChangeCharactersInRange:(NSRange)range
replacementString:(NSString *)string
{
    NSString *next = [textField.text stringByReplacingCharactersInRange:range
                                                             withString:string];
    [self _applySearchQuery:next];
    return YES;
}

- (void)textFieldDidEndEditing:(UITextField *)textField
{
    [self _applySearchQuery:textField.text];
}

- (void)_applySearchQuery:(NSString *)query
{
    NSString *trimmed = [query stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    BOOL changed = YES;
    if ([trimmed isEqualToString:(_searchQuery ?: @"")]) changed = NO;

    if (trimmed.length == 0) {
        if ([_searchQuery length] > 0 || _searchResults) {
            [_searchQuery release];
            _searchQuery = nil;
            [_searchResults release];
            _searchResults = nil;
            changed = YES;
        } else {
            changed = NO;
        }
    } else if (changed) {
        [_searchQuery release];
        _searchQuery = [trimmed retain];
        // Filter by title AND last message content (case-insensitive).
        NSArray *convs = [[ConversationStore sharedStore] conversations];
        NSMutableArray *hits = [NSMutableArray arrayWithCapacity:16];
        NSString *lower = [trimmed lowercaseString];
        for (Conversation *c in convs) {
            if (![c isKindOfClass:[Conversation class]]) continue;
            NSString *hay = [NSString stringWithFormat:@"%@ %@",
                             (c.displayTitle ?: @""),
                             ([[c lastMessage] content] ?: @"")];
            if ([hay.lowercaseString rangeOfString:lower].location != NSNotFound) {
                [hits addObject:c];
            }
            if ([hits count] >= 20) break;   // cap for 3GS
        }
        [_searchResults release];
        _searchResults = [hits retain];
        changed = YES;
    }
    if (changed) {
        [_menuTable reloadData];
        // v261025-6 BUG FIX: 当搜索结果为空时，section 0 的 numberOfRowsInSection
        // 返回 0。调用 scrollToRowAtIndexPath:atScrollPosition:animated: 指向一个
        // 不存在的 row 0 会让 iOS 6 内部抛 NSInternalInconsistencyException —
        // 这是 "两次对话必闪退" 类报告的一个隐藏来源（用户搜索后切换/返回
        // 触发）。先 bounds-check，无可滚动行就只滚到顶部偏移即可。
        NSInteger visibleRows = 0;
        if (_searchQuery.length > 0) {
            visibleRows = (NSInteger)[_searchResults count];
        } else {
            visibleRows = kMenuRowChatCount
                          + (NSInteger)[_recentConversations count]
                          + kMenuRowManageCount;
        }
        if (visibleRows > 0 &&
            [_menuTable respondsToSelector:@selector(scrollToRowAtIndexPath:atScrollPosition:animated:)]) {
            [_menuTable scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]
                            atScrollPosition:UITableViewScrollPositionTop
                                    animated:NO];
        } else {
            // 空结果 — 仅把 contentOffset 拉回顶部，不调用 row 路径。
            [_menuTable setContentOffset:CGPointMake(0, -_menuTable.contentInset.top)
                               animated:NO];
        }
    }
}

#pragma mark - Card cell background (white Reminders-style cards)

// One-off setup (cell creation): a CLEAR container as backgroundView
// with the card image inside, inset 1.5pt top/bottom so adjacent rows
// read as separate physical cards instead of butting rounded corners.
- (void)_installCardBackgroundOnCell:(UITableViewCell *)cell
{
    if (!cell) return;
    // iOS 7+: flat native grouped cells — no floating card texture.
    if (IsIOS7OrLater()) {
        cell.backgroundColor = [iOS6Theme bubbleAssistantColor];
        cell.backgroundView = nil;
        return;
    }
    // v261206-BIG(笔记13.22(2)): 删掉旧的圆角卡片 container（带 cardImg 留缝）——
    // 它是左右漏底的根因：颜色刷在 container 上，两侧留着圆角卡片边距，露出底下
    // 竖带。QQ 式紧挨要求颜色铺满整行，直接清掉 backgroundView，用 cell 自身底色。
    cell.backgroundView = nil;
    cell.selectedBackgroundView = nil;
}

// Per-configure refresh.
// v261206-MAT (笔记13.20 菜单选1=QQ式紧挨)：iOS 6 下不再用独立圆角卡片
// （原来 1.5pt inset 让每行读成一张卡），改为明暗交替的连续行 + 细分隔线，
// 整块菜单读作一块拉丝板上的紧挨列表。iOS 7+ 维持原生扁平行。
- (void)_applyCardBackgroundOnCell:(UITableViewCell *)cell
                         tableView:(UITableView *)tableView
                         indexPath:(NSIndexPath *)indexPath
{
    if (!cell) return;
    if (IsIOS7OrLater()) {
        cell.backgroundColor = [iOS6Theme bubbleAssistantColor];
        cell.contentView.backgroundColor = [UIColor clearColor];
        cell.backgroundView = nil;
        cell.selectedBackgroundView = nil;
        return;
    }

    // 行序号（含 section 偏移）决定明暗交替，保证跨 section 也连续。
    NSUInteger flatIndex = 0;
    if (indexPath) {
        for (NSInteger s = 0; s < indexPath.section; s++) {
            flatIndex += (NSUInteger)[tableView numberOfRowsInSection:s];
        }
        flatIndex += (NSUInteger)indexPath.row;
    }

    // v261217 Classic 2011：纸张索引卡（象牙纸 + 细边 + 圆角；当前页加蓝色
    // 玻璃左缘，在 cellForRow 中点亮）。
    if ([self _usesClassicDrawerStyle]) {
        cell.backgroundView = nil;
        cell.selectedBackgroundView = nil;
        cell.backgroundColor = [UIColor clearColor];
        cell.contentView.backgroundColor = [UIColor clearColor];
        UIView *oldSep = [cell.contentView viewWithTag:261206];
        if (oldSep) oldSep.hidden = YES;
        UIView *card = [cell.contentView viewWithTag:261209];
        if (!card) {
            card = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
            card.tag = 261209;
            card.layer.cornerRadius = 6.0f;
            card.layer.borderWidth = 1.0f;
            card.layer.borderColor = [DrawerCardBorderColor() CGColor];
            card.layer.masksToBounds = YES;
            card.userInteractionEnabled = NO;
            [cell.contentView insertSubview:card atIndex:0];
            UIView *edge = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
            edge.tag = 261210;
            edge.backgroundColor = DrawerBlueEdgeColor();
            edge.hidden = YES;
            [card addSubview:edge];
        }
        CGFloat cw = (cell.bounds.size.width > 1.0f) ? cell.bounds.size.width - 12.0f : 240.0f;
        if (cw < 10.0f) cw = 10.0f;
        card.frame = CGRectMake(6.0f, 2.0f, cw, kRowH - 4.0f);
        card.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        card.backgroundColor = (flatIndex % 2 == 0) ? DrawerPaperColorA() : DrawerPaperColorB();
        UIView *edge = [card viewWithTag:261210];
        edge.frame = CGRectMake(0.0f, 0.0f, 3.0f, card.bounds.size.height);
        edge.hidden = YES;
        UIView *hl = [cell.contentView viewWithTag:261207];
        if (hl) hl.hidden = YES;
        return;
    }

    UIColor *rowFill = [iOS6Theme compactRowColorForIndex:flatIndex];

    // v261206-BIG: 直接用 cell 底色铺满整行（backgroundView 容器已删除）。
    cell.backgroundView = nil;
    cell.backgroundColor = rowFill;
    cell.contentView.backgroundColor = [UIColor clearColor];
    // 底部 1px 细分隔线 = QQ 好友列表的明暗分割（紧挨但可辨）。
    // 用 UIView 而非 CALayer——项目未链接 QuartzCore，直接 [CALayer layer]
    // 会引入 _OBJC_CLASS_$_CALayer 未定义链接错误（iPhone3GS 老工程）。
    // 用 tag 标记，复用前先移除，避免重复添加。
    UIView *sep = [cell.contentView viewWithTag:261206];
    if (!sep) {
        sep = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
        sep.tag = 261206;
        sep.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [cell.contentView addSubview:sep];
    }
    sep.frame = CGRectMake(0, kRowH - 1.0f, cell.bounds.size.width > 0 ? cell.bounds.size.width : 300.0f, 1.0f);
    sep.backgroundColor = [iOS6Theme hairlineColor];
}

#pragma mark - Menu table (data source)

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return (_searchQuery.length > 0) ? 1 : kMenuSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    if (_searchQuery.length > 0) {
        return (NSInteger)[_searchResults count];
    }
    // v261025-6: section 顺序重排后:
    //   0 = chat (新对话, 1 行)
    //   1 = manage (模型/角色/日志/设置, 4 行)
    //   2 = recent (最近对话, 0..kMaxRecent 行)
    if (section == kMenuSectionChat)    return kMenuRowChatCount;
    if (section == kMenuSectionManage)  return kMenuRowManageCount;
    // v261025-11 (#5): +1 row for "显示更多…" when collapsed and there
    // are more conversations than kMaxRecent.
    {
        NSInteger rows = (NSInteger)[_recentConversations count];
        if (!_recentExpanded && _recentTotalCount > kMaxRecent) rows += 1;
        return rows;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (_searchQuery.length > 0) {
        return NSLocalizedString(@"对话搜索结果", nil);
    }
    if (section == kMenuSectionChat) {
        return NSLocalizedString(@"聊天", nil);
    }
    if (section == kMenuSectionManage) {
        return NSLocalizedString(@"管理", nil);
    }
    // kMenuSectionRecent — hide the section header entirely when there are
    // no recent convs (otherwise we'd get an orphan "最近对话" header floating
    // above the manage section on a fresh install).
    if ([_recentConversations count] == 0) return @"";
    return NSLocalizedString(@"最近对话", nil);
}

// v261025-7: custom TRANSPARENT section header views. iOS 6's system-drawn
// grouped headers have an opaque LIGHT strip — in dark mode that's the
// jarring "white background behind every text" the user reported.
// viewForHeaderInSection: takes precedence over titleForHeaderInSection:.
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section
{
    // v261206-BIG2 (笔记13.25): 分组栏 = 满幅渐变条（iFile/QQ 同款）。
    // v261208-UI: iOS6 下系统原生的分组头写死浅色，深色主题里成白条突兀。
    // 改用 theme-aware 的自绘渐变条（复用导航条深浅色板），深色也协调；
    // iOS7+ 仍走系统扁平默认。仍坚持"系统组件观感"——自绘只还原原生条的
    // 满幅渐变形态，不引入字符画/绿色。
    NSString *title = [self tableView:tableView titleForHeaderInSection:section];
    if (title.length == 0) return nil;
    if (!IsIOS7OrLater()) {
        if ([self _usesClassicDrawerStyle]) {
            // Classic 2011：黄铜色小标题直接压在皮革上（没有金属条）。
            UIView *hv = [[[UIView alloc] initWithFrame:CGRectMake(0, 0,
                                tableView.bounds.size.width, 22.0f)] autorelease];
            hv.backgroundColor = [UIColor clearColor];
            UILabel *lbl = [[[UILabel alloc] initWithFrame:
                CGRectMake(16.0f, 0.0f, MAX(40.0f, tableView.bounds.size.width - 32.0f), 22.0f)] autorelease];
            lbl.backgroundColor = [UIColor clearColor];
            lbl.text = title;
            lbl.font = [UIFont boldSystemFontOfSize:11.5f];
            lbl.textColor = DrawerBrassColor();
            lbl.shadowColor = [UIColor colorWithWhite:0.0f alpha:0.55f];
            lbl.shadowOffset = CGSizeMake(0, -1);
            [hv addSubview:lbl];
            return hv;
        }
        return [iOS6Theme menuSectionBarViewWithTitle:title
                                                width:tableView.bounds.size.width];
    }
    return [iOS6Theme groupedSectionHeaderViewWithTitle:title
                                                  width:tableView.bounds.size.width];
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section
{
    NSString *title = [self tableView:tableView titleForHeaderInSection:section];
    if (title.length == 0) return 8.0f;
    // v261208-UI: iOS6 自绘分组条内部高 22pt，与 menuSectionBarViewWithTitle 同源。
    return IsIOS7OrLater() ? 26.0f : 22.0f;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
          cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    BOOL classic = [self _usesClassicDrawerStyle];
    // Search mode → conversation rows (subtitle cell: title + last message).
    if (_searchQuery.length > 0) {
        Conversation *conv = nil;
        if (indexPath.row < (NSInteger)[_searchResults count]) {
            conv = [_searchResults objectAtIndex:indexPath.row];
        }
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kConvCellID];
        if (!cell) {
            cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                       reuseIdentifier:kConvCellID] autorelease];
            [self _installCardBackgroundOnCell:cell];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleBlue;
            [self _installDeleteGestureOnCell:cell];   // v261025-8
        }
        [self _applyCardBackgroundOnCell:cell tableView:tableView indexPath:indexPath];
        // v261025-7: explicit CLEAR label backgrounds — iOS 6 sometimes
        // draws a white plate behind textLabel/detailTextLabel glyphs in
        // grouped cells (very visible in dark mode).
        cell.textLabel.backgroundColor = [UIColor clearColor];
        cell.textLabel.opaque = NO;
        cell.detailTextLabel.backgroundColor = [UIColor clearColor];
        cell.detailTextLabel.opaque = NO;
        cell.textLabel.text = conv.displayTitle ?: @"(无标题)";
        cell.textLabel.font = [UIFont boldSystemFontOfSize:15];
        cell.textLabel.textColor = classic ? DrawerInkColor() : [iOS6Theme textColor];
        cell.textLabel.shadowColor = nil;
        cell.detailTextLabel.text = [conv.lastMessage content] ?: @"";
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.detailTextLabel.textColor = classic ? DrawerSubInkColor() : [iOS6Theme secondaryTextColor];
        return cell;
    }

    // v261025-5: section kMenuSectionRecent — recent conversation row
    // (also subtitle cell: title + relative date).
    if (indexPath.section == kMenuSectionRecent) {
        // v261025-11 (#5): the trailing "显示更多…" row (rendered when
        // collapsed + more conversations exist).
        if (indexPath.row >= (NSInteger)[_recentConversations count]) {
            UITableViewCell *moreCell = [tableView dequeueReusableCellWithIdentifier:kMenuCellID];
            if (!moreCell) {
                moreCell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                              reuseIdentifier:kMenuCellID] autorelease];
                moreCell.selectionStyle = UITableViewCellSelectionStyleBlue;
            }
            [self _applyCardBackgroundOnCell:moreCell tableView:tableView indexPath:indexPath];
            moreCell.textLabel.backgroundColor = [UIColor clearColor];
            moreCell.textLabel.opaque = NO;
            moreCell.accessoryType = UITableViewCellAccessoryNone;
            moreCell.textLabel.text = [NSString stringWithFormat:
                NSLocalizedString(@"显示更多…（还有 %d 个对话）", nil),
                (int)(_recentTotalCount - kMaxRecent)];
            moreCell.textLabel.font = [UIFont boldSystemFontOfSize:15];
            moreCell.textLabel.textColor = classic ? DrawerInkColor() : [iOS6Theme tintColor];
            moreCell.textLabel.textAlignment = NSTextAlignmentCenter;
            moreCell.imageView.image = nil;
            return moreCell;
        }
        Conversation *conv = nil;
        if (indexPath.row < (NSInteger)[_recentConversations count]) {
            conv = [_recentConversations objectAtIndex:indexPath.row];
        }
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kConvCellID];
        if (!cell) {
            cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                       reuseIdentifier:kConvCellID] autorelease];
            [self _installCardBackgroundOnCell:cell];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleBlue;
            [self _installDeleteGestureOnCell:cell];   // v261025-8
        }
        [self _applyCardBackgroundOnCell:cell tableView:tableView indexPath:indexPath];
        // v261025-7: explicit CLEAR label backgrounds (dark-mode white
        // plate fix — same as the search-result rows above).
        cell.textLabel.backgroundColor = [UIColor clearColor];
        cell.textLabel.opaque = NO;
        cell.detailTextLabel.backgroundColor = [UIColor clearColor];
        cell.detailTextLabel.opaque = NO;
        cell.textLabel.text = conv.displayTitle ?: @"(无标题)";
        cell.textLabel.font = [UIFont boldSystemFontOfSize:15];
        cell.textLabel.textColor = classic ? DrawerInkColor() : [iOS6Theme textColor];
        if (!IsIOS7OrLater() && !classic) {
            cell.textLabel.shadowColor = [iOS6Theme isDarkMode]
                ? [UIColor colorWithWhite:0.0f alpha:0.35f]
                : [UIColor colorWithWhite:1.0f alpha:0.9f];
            cell.textLabel.shadowOffset = CGSizeMake(0, 1);
        } else {
            cell.textLabel.shadowColor = nil;
        }
        cell.detailTextLabel.text = [self _relativeDateString:conv.updatedAt];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.detailTextLabel.textColor = classic ? DrawerSubInkColor() : [iOS6Theme secondaryTextColor];
        // Clock icon for recent rows — same tinted tone as the menu icons.
        cell.imageView.image = [IconDrawing imageForType:IconTypeClock
                                                    size:CGSizeMake(26, 26)
                                                   color:(classic ? DrawerInkColor()
                                                                  : [iOS6Theme tabBarSelectedTintColor])];
        return cell;
    }

    // Normal menu mode (chat section + manage section).
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kMenuCellID];
    if (!cell) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                       reuseIdentifier:kMenuCellID] autorelease];
        [self _installCardBackgroundOnCell:cell];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleBlue;
    }
    [self _applyCardBackgroundOnCell:cell tableView:tableView indexPath:indexPath];
    // v261025-7: explicit CLEAR label background (dark-mode white plate fix).
    cell.textLabel.backgroundColor = [UIColor clearColor];
    cell.textLabel.opaque = NO;
    cell.textLabel.textColor = classic ? DrawerInkColor() : [iOS6Theme textColor];
    if (!IsIOS7OrLater() && !classic) {
        cell.textLabel.shadowColor = [iOS6Theme isDarkMode]
            ? [UIColor colorWithWhite:0.0f alpha:0.35f]
            : [UIColor colorWithWhite:1.0f alpha:0.9f];
        cell.textLabel.shadowOffset = CGSizeMake(0, 1);
    } else {
        cell.textLabel.shadowColor = nil;
    }

    // v261025-5: flat index — chat section row 0 → flat 0 (新对话);
    // manage section row N → flat N+1 (because chat section is just 1
    // row now, no historical "历史记录" row).
    NSInteger flat;
    if (indexPath.section == kMenuSectionChat) {
        flat = indexPath.row;            // 0 新对话, 1 当前对话, 2 历史记录
    } else {
        flat = indexPath.row + 3;        // 3 模型管理, 4 角色管理, 5 日志, 6 设置, 7 导出
    }
    cell.textLabel.text = [self _titleForFlatIndex:flat];
    if (flat == 1) {
        // 当前对话：标题后附当前会话名，和「新对话」一眼区分
        NSString *cid = [[NSUserDefaults standardUserDefaults]
                         objectForKey:ChatViewControllerCurrentConversationIDKey];
        Conversation *cur = cid.length > 0
            ? [[ConversationStore sharedStore] conversationWithID:cid] : nil;
        if (cur) {
            cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@",
                                   NSLocalizedString(@"当前对话", nil), [cur displayTitle]];
        }
    }
    cell.textLabel.font = [UIFont boldSystemFontOfSize:16];

    // v261206-BIG(笔记13.22(2)(3)): 当前页高亮 + 图标反白。
    // 高亮=当前在哪一页（不是"刚点了什么"），与全局 currentPage 共用来源。
    // flat 0/7 是动作不是页，不高亮；其它按 flat → 页 映射判断。
    NSInteger curPage = [[self class] currentPage];
    BOOL isCurrent = ([self _pageForFlatIndex:flat] == curPage && flat >= 1 && flat <= 6);
    if (classic) {
        // Classic 2011：整卡蓝色高亮改为「纸卡提亮 + 左侧蓝玻璃竖边」，
        // 不整块涂蓝，避免和图标文字冲突。
        UIView *card = [cell.contentView viewWithTag:261209];
        if (card) {
            card.backgroundColor = isCurrent ? DrawerPaperCurrentColor()
                : ((indexPath.row % 2 == 0) ? DrawerPaperColorA() : DrawerPaperColorB());
            UIView *edge = [card viewWithTag:261210];
            edge.hidden = !isCurrent;
        }
        cell.textLabel.textColor = isCurrent ? [UIColor colorWithRed:0.14f green:0.11f blue:0.07f alpha:1.0f]
                                             : DrawerInkColor();
        cell.textLabel.shadowColor = nil;
        if (flat >= 0 && flat < (NSInteger)[_menuIcons count]) {
            cell.imageView.image = [_menuIcons objectAtIndex:flat];
        }
        UIView *hlOld = [cell.contentView viewWithTag:261207];
        if (hlOld) hlOld.hidden = YES;
        return cell;
    }
    // 高亮底色（持久 view，tag 复用，避免叠加）
    UIView *hl = [cell.contentView viewWithTag:261207];
    if (isCurrent) {
        if (!hl) {
            hl = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
            hl.tag = 261207;
            hl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [cell.contentView insertSubview:hl atIndex:0];
        }
        hl.frame = CGRectMake(0, 0, cell.bounds.size.width > 0 ? cell.bounds.size.width : 300,
                              cell.bounds.size.height > 0 ? cell.bounds.size.height : kRowH);
        // v261206-BIG2(笔记13.25(1)): 不再用青瓷绿——用户嫌深绿难看。
        // 改中性钢蓝灰"当前页"高亮，与拉丝铝协调、不刺眼。
        hl.backgroundColor = [iOS6Theme currentPageHighlightColor];
        hl.hidden = NO;
        cell.textLabel.textColor = [UIColor whiteColor];
        cell.textLabel.shadowColor = [UIColor colorWithWhite:0.0f alpha:0.4f];
    } else {
        if (hl) hl.hidden = YES;
        cell.textLabel.textColor = [iOS6Theme textColor];
    }
    // 普通行图标=蓝色；当前页行图标=反白（用户指出"图标融进背景"）。
    if (flat >= 0 && flat < (NSInteger)[_menuIcons count]) {
        if (isCurrent) {
            // 与 _styleSheet types 数组同序：0=Sparkle,1=ChatBubble,2=Clock,3=Layers,4=Person,5=Doc,6=Gear,7=Export
            static const IconType kFlatIconTypes[8] = {
                IconTypeSparkle, IconTypeChatBubble, IconTypeClock, IconTypeLayers,
                IconTypePerson, IconTypeDoc, IconTypeGear, IconTypeExport
            };
            cell.imageView.image = [IconDrawing imageForType:kFlatIconTypes[flat]
                                                        size:CGSizeMake(26, 26)
                                                       color:[UIColor whiteColor]];
        } else {
            cell.imageView.image = [_menuIcons objectAtIndex:flat];
        }
    }
    return cell;
}

- (CGFloat)tableView:(UITableView *)tableView
heightForRowAtIndexPath:(NSIndexPath *)indexPath
{
    // iOS 7 flat rows follow the native 44pt grouped-table rhythm.
    return IsIOS7OrLater() ? 44.0f : kRowH;
}

- (NSString *)_titleForFlatIndex:(NSInteger)flat
{
    // v261025-6: renumbered — 历史记录 menu row is gone (search covers it).
    // 0=新对话, 1=模型管理, 2=角色管理, 3=日志, 4=设置, 5=导出对话
    switch (flat) {
        case 0:  return NSLocalizedString(@"新对话", nil);
        case 1:  return NSLocalizedString(@"当前对话", nil);
        case 2:  return NSLocalizedString(@"历史记录", nil);
        case 3:  return NSLocalizedString(@"模型管理", nil);
        case 4:  return NSLocalizedString(@"角色管理", nil);
        case 5:  return NSLocalizedString(@"日志", nil);
        case 6:  return NSLocalizedString(@"设置", nil);
        case 7:  return NSLocalizedString(@"导出对话", nil);
        default: return @"";
    }
}

// flat 索引 → 全局当前页（0 聊天 / 1 历史 / 2 模型 / 3 角色 / 4 日志 / 5 设置）。
// flat 0（新对话）和 flat 7（导出）是动作，返回 -1 不高亮。
- (NSInteger)_pageForFlatIndex:(NSInteger)flat
{
    switch (flat) {
        case 1: return 0;
        case 2: return 1;
        case 3: return 2;
        case 4: return 3;
        case 5: return 4;
        case 6: return 5;
        default: return -1;
    }
}

#pragma mark - v261025-8 ActionSheet / Alert delegates (delete conversation)

- (void)actionSheet:(UIActionSheet *)actionSheet clickedButtonAtIndex:(NSInteger)buttonIndex
{
    if (actionSheet.tag != 750) return;
    // iOS 6 index rules: compare against destructiveButtonIndex /
    // cancelButtonIndex instead of hard-coding positions (the cancel
    // button's index varies with how the sheet was constructed).
    if (buttonIndex != actionSheet.destructiveButtonIndex) {
        [[Logger sharedLogger] info:@"MenuSheet delete conversation — cancelled (sheet)"];
        return;
    }
    NSString *cid = _pendingDeleteConversationID;
    if (!cid || cid.length == 0) return;
    Conversation *conv = [[ConversationStore sharedStore] conversationWithID:cid];
    NSString *title = conv.displayTitle ?: @"(无标题)";
    // Second confirmation (destructive, unrecoverable).
    UIAlertView *av = [[[UIAlertView alloc]
        initWithTitle:NSLocalizedString(@"确认删除对话?", nil)
              message:[NSString stringWithFormat:@"%@ \"%@\"",
                       NSLocalizedString(@"删除后无法恢复", nil), title]
             delegate:self
    cancelButtonTitle:NSLocalizedString(@"取消", nil)
    otherButtonTitles:NSLocalizedString(@"删除", nil), nil] autorelease];
    av.tag = 751;
    [av show];
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex
{
    if (alertView.tag != 751) return;
    if (buttonIndex != 1) {
        [[Logger sharedLogger] info:@"MenuSheet delete conversation — cancelled (alert)"];
        [_pendingDeleteConversationID release];
        _pendingDeleteConversationID = nil;
        return;
    }
    NSString *cid = _pendingDeleteConversationID;
    if (!cid || cid.length == 0) return;
    // v261025-8: if the user is deleting the conversation that is CURRENTLY
    // open in the root ChatVC, reset the chat FIRST — otherwise the ChatVC's
    // in-memory Conversation would re-save (resurrect) the deleted .conv
    // file on the next appendMessage.
    ChatViewController *chat = nil;
    if ([_mainNav.viewControllers count] > 0) {
        chat = [_mainNav.viewControllers objectAtIndex:0];
    }
    if ([chat isKindOfClass:[ChatViewController class]] &&
        [chat.conversation.conversationID isEqualToString:cid]) {
        [[Logger sharedLogger] info:@"MenuSheet deleting the ACTIVE conversation — resetting ChatVC"];
        [chat startNewConversation];
    }
    [[ConversationStore sharedStore] deleteConversationWithID:cid];
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"MenuSheet deleted conversation %@", cid]];
    // Refresh both lists + the table.
    [self _rebuildRecentList];
    if (_searchQuery.length > 0) {
        // Re-run the search so the deleted row disappears from results.
        [self _applySearchQuery:_searchQuery];
    }
    [_menuTable reloadData];
    [_pendingDeleteConversationID release];
    _pendingDeleteConversationID = nil;
}

#pragma mark - Menu table (delegate)

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    // Search mode → open that conversation.
    if (_searchQuery.length > 0) {
        Conversation *conv = nil;
        if (indexPath.row < (NSInteger)[_searchResults count]) {
            conv = [_searchResults objectAtIndex:indexPath.row];
        }
        if (conv.conversationID) {
            [[Logger sharedLogger] info:@"MenuSheet search result → conversation"];
            [self closeSidebarAnimated:YES];
            [self performSelector:@selector(_openConversationByIDAfterClose:)
                       withObject:conv.conversationID
                       afterDelay:kSheetAnimDuration + 0.05];
        }
        return;
    }

    // v261025-5: section kMenuSectionRecent → load that conversation in
    // the root ChatVC (no separate HistoryVC push — the menu IS the
    // history list now).
    if (indexPath.section == kMenuSectionRecent) {
        // v261025-11 (#5): the trailing row is "显示更多…" — expand instead
        // of opening a conversation.
        if (indexPath.row >= (NSInteger)[_recentConversations count]) {
            _recentExpanded = YES;
            [self _rebuildRecentList];
            [_menuTable reloadData];
            return;
        }
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)[_recentConversations count]) return;
        [[Logger sharedLogger] info:[NSString stringWithFormat:@"MenuSheet recent → row %d", (int)indexPath.row]];
        [self closeSidebarAnimated:YES];
        [self performSelector:@selector(_openRecentConvAfterClose:)
                   withObject:[NSNumber numberWithInteger:indexPath.row]
                   afterDelay:kSheetAnimDuration + 0.05];
        return;
    }

    // v261025-1: one log line per menu navigation — every jump traceable.
    NSInteger flat;
    if (indexPath.section == kMenuSectionChat) {
        flat = indexPath.row;
    } else {
        flat = indexPath.row + 3;   // manage rows start at flat 3 now
    }
    [[Logger sharedLogger] info:[NSString stringWithFormat:@"MenuSheet → %@",
                                  [self _titleForFlatIndex:flat]]];
    if (indexPath.section == kMenuSectionChat) {
        if (indexPath.row == kMenuRowNewChat) {
            [self _newChatTapped];
        } else if (indexPath.row == kMenuRowCurrentChat) {
            [self _currentChatTapped];
        } else if (indexPath.row == kMenuRowHistory) {
            [[self class] setCurrentPage:1];
            HistoryViewController *hv = [[[HistoryViewController alloc] initWithNibName:nil bundle:nil] autorelease];
            hv.title = NSLocalizedString(@"历史记录", nil);
            [self pushViewControllerAfterClose:hv];
        }
    } else {
        // v261206-BIG: 切页时更新全局当前页（菜单高亮同源）。
        switch (indexPath.row) {
            case kMenuRowModels: {
                [[self class] setCurrentPage:2];
                ModelManagementViewController *mm = [[[ModelManagementViewController alloc] init] autorelease];
                [self pushViewControllerAfterClose:mm];
                break;
            }
            case kMenuRowCharacters: {
                [[self class] setCurrentPage:3];
                CharacterManagementViewController *cm = [[[CharacterManagementViewController alloc] init] autorelease];
                [self pushViewControllerAfterClose:cm];
                break;
            }
            case kMenuRowLogs: {
                [[self class] setCurrentPage:4];
                LogViewController *lv = [[[LogViewController alloc] init] autorelease];
                [self pushViewControllerAfterClose:lv];
                break;
            }
            case kMenuRowSettings: {
                [[self class] setCurrentPage:5];
                SettingsViewController *settings = [[[SettingsViewController alloc] init] autorelease];
                settings.title = NSLocalizedString(@"设置", nil);
                [self pushViewControllerAfterClose:settings];
                break;
            }
            case kMenuRowExport: {
                // v261025-6: 导出全部对话到 Documents 目录的 JSON 文件。
                // UIFileSharingEnabled=true 在 Info.plist 里已开启，用户可通过
                // iTunes/Finder 文件共享访问。
                [self closeSidebarAnimated:YES];
                [self performSelector:@selector(_exportConversationsAfterClose)
                           withObject:nil
                           afterDelay:kSheetAnimDuration + 0.05];
                break;
            }
        }
    }
}

- (void)_openConversationByIDAfterClose:(NSString *)convID
{
    if (!convID) return;
    // v261206-BIG: 平级切回聊天——回根 ChatVC 并归位当前页。
    [[self class] setCurrentPage:kCurrentPageChat];
    if ([_mainNav.viewControllers count] > 1) {
        [_mainNav popToRootViewControllerAnimated:NO];
    }
    [[NSNotificationCenter defaultCenter]
        postNotificationName:ChatViewControllerDidLoadConversationNotification
                      object:nil
                    userInfo:@{ChatViewControllerConversationIDKey: convID}];
}

#pragma mark - v261025-6 Export conversations to JSON

// Serialize all conversations to a JSON file in the app's Documents directory.
// File name: iOS6AIChat-export-YYYY-MM-DD-HHmmss.json (timestamp to avoid
// overwriting previous exports).
// UIFileSharingEnabled=true (in Info.plist) lets the user grab this file
// via iTunes/Finder File Sharing panel and import on another device or
// inspect on a desktop.
- (void)_exportConversationsAfterClose
{
    NSArray *convs = [[ConversationStore sharedStore] conversations];
    NSMutableArray *outArr = [NSMutableArray arrayWithCapacity:[convs count]];
    for (Conversation *c in convs) {
        if (![c isKindOfClass:[Conversation class]]) continue;
        NSMutableArray *msgsArr = [NSMutableArray arrayWithCapacity:[c.messages count]];
        for (Message *m in c.messages) {
            if (![m isKindOfClass:[Message class]]) continue;
            // v261025-6: include variants if present.
            NSMutableArray *variantsArr = [NSMutableArray array];
            if ([m.variants isKindOfClass:[NSArray class]]) {
                for (NSDictionary *v in m.variants) {
                    if (![v isKindOfClass:[NSDictionary class]]) continue;
                    [variantsArr addObject:@{
                        @"content":  [v objectForKey:@"content"]  ?: @"",
                        @"thinking": [v objectForKey:@"thinking"] ?: @""
                    }];
                }
            }
            NSDictionary *msgDict = @{
                @"role":      [NSNumber numberWithInteger:(NSInteger)m.role],
                @"content":   m.content ?: @"",
                @"thinking":  m.thinking  ?: @"",
                @"createdAt": [m.createdAt description] ?: @"",
                @"messageID": m.messageID ?: @"",
                @"variants":  variantsArr,
                @"currentVariantIndex": [NSNumber numberWithInteger:(NSInteger)m.currentVariantIndex]
            };
            [msgsArr addObject:msgDict];
        }
        [outArr addObject:@{
            @"id":          c.conversationID ?: @"",
            @"title":       c.title ?: @"",
            @"createdAt":   [c.createdAt description] ?: @"",
            @"updatedAt":   [c.updatedAt description] ?: @"",
            @"messages":    msgsArr
        }];
    }
    NSError *jsonErr = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:outArr
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&jsonErr];
    if (jsonErr || !data) {
        UIAlertView *fail = [[[UIAlertView alloc]
            initWithTitle:NSLocalizedString(@"导出失败", nil)
                  message:[NSString stringWithFormat:@"JSON 序列化错误: %@", jsonErr.localizedDescription ?: @"unknown"]
                 delegate:nil
        cancelButtonTitle:NSLocalizedString(@"好", nil)
        otherButtonTitles:nil] autorelease];
        [fail show];
        return;
    }
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject];
    NSDateFormatter *tsFmt = [[[NSDateFormatter alloc] init] autorelease];
    [tsFmt setDateFormat:@"yyyy-MM-dd-HHmmss"];
    NSString *ts = [tsFmt stringFromDate:[NSDate date]];
    NSString *filename = [NSString stringWithFormat:@"iOS6AIChat-export-%@.json", ts];
    NSString *path = [docs stringByAppendingPathComponent:filename];
    NSError *writeErr = nil;
    BOOL ok = [data writeToFile:path options:NSDataWritingAtomic error:&writeErr];
    if (!ok) {
        UIAlertView *fail = [[[UIAlertView alloc]
            initWithTitle:NSLocalizedString(@"导出失败", nil)
                  message:[NSString stringWithFormat:@"写入文件错误: %@", writeErr.localizedDescription ?: @"unknown"]
                 delegate:nil
        cancelButtonTitle:NSLocalizedString(@"好", nil)
        otherButtonTitles:nil] autorelease];
        [fail show];
        return;
    }
    NSString *msg = [NSString stringWithFormat:
        NSLocalizedString(@"已导出 %d 个对话到\n%@\n\n通过 iTunes/Finder 文件共享可访问。", nil),
        (int)[outArr count], filename];
    UIAlertView *ok2 = [[[UIAlertView alloc]
        initWithTitle:NSLocalizedString(@"导出成功", nil)
              message:msg
             delegate:nil
    cancelButtonTitle:NSLocalizedString(@"好", nil)
    otherButtonTitles:nil] autorelease];
    [ok2 show];
    [[Logger sharedLogger] info:[NSString stringWithFormat:@"Exported %lu conversations to %@", (unsigned long)[outArr count], path]];
}

@end
