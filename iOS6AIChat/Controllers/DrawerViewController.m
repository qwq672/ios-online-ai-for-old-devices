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
    kMenuRowChatCount = 1,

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

    // Full-screen sheet (slides from above the screen).
    UIView      *_sheetView;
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

// v261201-3: iPad 横屏时菜单 sheet 限宽靠左（QQ2010 iPad 风格：左侧列表 +
// 右侧内容），不再粗暴拉伸到全屏宽。iPhone / iPad 竖屏沿用全宽下拉。
// 用 bounds 宽高比判断横屏，避免 statusBarOrientation 在旋转回调里的时序问题。
// v261205-REVEAL（笔记13.1/12.5）：菜单=底层厚板（地基，常驻左侧），
// 界面=上层薄板（可平移）。打开菜单=把薄板右移露出厚板，不是把厚板下拉盖住内容。
// iPhone 留 60pt peek 给右侧薄板（可点击返回）；iPad 横屏沿用限宽分栏。
- (CGFloat)_sheetWidthForBounds:(CGRect)bounds
{
    BOOL landscape = bounds.size.width > bounds.size.height;
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad && landscape) {
        return MIN(bounds.size.width, 420.0f);
    }
    return bounds.size.width - 60.0f;
}

// 主内容薄板右移后的 x 原点：菜单宽 - 12pt 重叠（压住厚板，非并排两扇门）。
- (CGFloat)_revealXForBounds:(CGRect)bounds
{
    return [self _sheetWidthForBounds:bounds] - 12.0f;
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
    // v261201-7: iPad 旋转后完整重排 sheet —— 宽度收回限宽、高度/关闭态原点
    // 按新 bounds 重算、shadowPath 重建（否则限宽栏的阴影错位/残影）。
    if (_sheetView) {
        CGRect vb = self.view.bounds;
        CGFloat W = [self _sheetWidthForBounds:vb];
        CGFloat H = vb.size.height;
        // v261205-REVEAL: 厚板常驻左侧；薄板按开关态决定 x。
        _sheetView.frame = CGRectMake(0, 0, W, H);
        CGFloat mx = _open ? [self _revealXForBounds:vb] : 0.0f;
        _mainNav.view.frame = CGRectMake(mx, 0, vb.size.width, H);
        if (!IsIOS7OrLater()) {
            CGPathRef mainShadow = CGPathCreateWithRect(
                CGRectMake(-2.0f, 0.0f, vb.size.width + 4.0f, H), NULL);
            _mainNav.view.layer.shadowPath = mainShadow;
            CGPathRelease(mainShadow);
        }
        // v261206-BIG: 旋转后重排把手/遮罩（peek 与点外部关闭跟随新 bounds）。
        [self _layoutPeekAndMask];
        [self bringPeekToFront];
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

    _sheetView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, H)];
    // v261201-7: 移除 FlexibleWidth —— 它会把 iPad 横屏限宽（420pt）在旋转
    // layout 时又拉回屏幕全宽。宽度完全由 _sheetWidthForBounds + didRotate 控制；
    // 高度仍弹性，跟随横竖屏高度变化。
    _sheetView.autoresizingMask = UIViewAutoresizingFlexibleHeight;
    _sheetView.backgroundColor = [iOS6Theme pinstripeBackground];
    // v261205-REVEAL: 厚板不投影（投影由上层薄板右缘产生）。厚板常驻可见。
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
        initWithTitle:nil] autorelease];
    // Left: native Done bar button (system-drawn, classic iOS 6 blue).
    item.leftBarButtonItem = [[[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self
                             action:@selector(_doneTapped)] autorelease];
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

    // --- Interface thin plate (上层薄板，默认盖满，可右移露出厚板) ------
    // v261205-REVEAL: 主内容后加=视觉在上层。默认 origin.x=0 盖住菜单；
    // 打开时右移到 revealX → 露出左侧厚板。菜单内容逻辑完全不动。
    [self addChildViewController:_mainNav];
    _mainNav.view.frame = self.view.bounds;
    _mainNav.view.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                      UIViewAutoresizingFlexibleHeight);
    if (!IsIOS7OrLater()) {
        // 薄板左缘投影到厚板上（"压住感"），静态 shadowPath 只算一次，3GS 安全。
        _mainNav.view.layer.shadowColor = [UIColor blackColor].CGColor;
        _mainNav.view.layer.shadowOpacity = 0.45f;
        _mainNav.view.layer.shadowRadius = 6.0f;
        _mainNav.view.layer.shadowOffset = CGSizeMake(-3.0f, 0.0f);
        CGRect mb = self.view.bounds;
        CGPathRef mainShadow = CGPathCreateWithRect(
            CGRectMake(-2.0f, 0.0f, mb.size.width + 4.0f, mb.size.height), NULL);
        _mainNav.view.layer.shadowPath = mainShadow;
        CGPathRelease(mainShadow);
    }
    [self.view addSubview:_mainNav.view];
    [_mainNav didMoveToParentViewController:self];

    // v261206-BIG: 展开态透明遮罩 —— 盖在薄板上，点它关闭菜单（点外部关闭）。
    // 放最上层、默认 hidden。frame 在 open/rotate 时按 revealX 更新。
    _outsideMask = [[UIControl alloc] initWithFrame:CGRectZero];
    _outsideMask.backgroundColor = [UIColor clearColor];
    [_outsideMask addTarget:self
                     action:@selector(_doneTapped)
           forControlEvents:UIControlEventTouchUpInside];
    _outsideMask.hidden = YES;
    [self.view addSubview:_outsideMask];

    // v261206-BIG: 折叠态 peek 把手 —— 仅 iPad。屏幕左缘一条有厚度的金属
    // 竖条（渐变+高光+凹槽），点它展开菜单。iPhone 不加（空间宝贵）。
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        _peekHandle = [[UIButton alloc] initWithFrame:CGRectZero];
        [_peekHandle addTarget:self
                        action:@selector(_peekTapped)
              forControlEvents:UIControlEventTouchUpInside];
        _peekHandle.adjustsImageWhenHighlighted = NO;
        [self.view addSubview:_peekHandle];
    }
    [self bringPeekToFront];

    [self _styleSheet];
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

// v261206-BIG: 按当前 bounds 刷新把手/遮罩 frame。
- (void)_layoutPeekAndMask
{
    CGRect vb = self.view.bounds;
    CGFloat H = vb.size.height;
    if (_peekHandle) {
        CGFloat handleW = 14.0f;
        // 折叠态竖条贴屏幕左缘；从导航栏下方(y=64)起，避免盖住左上"菜单"按钮。
        _peekHandle.frame = CGRectMake(0, 64.0f, handleW, H - 64.0f);
        UIImage *himg = [self _peekHandleImageOfSize:CGSizeMake(handleW, 220.0f)];
        if (himg) {
            // 可拉伸：取中间 1pt 宽做拉伸模板，高度整段拉伸。
            UIImage *stretch = [himg stretchableImageWithLeftCapWidth:0
                                                         topCapHeight:100];
            [_peekHandle setBackgroundImage:stretch forState:UIControlStateNormal];
        }
        _peekHandle.hidden = _open;
    }
    if (_outsideMask) {
        // 遮罩覆盖薄板露出部分（revealX 到屏幕右缘）。
        CGFloat rx = [self _revealXForBounds:vb];
        _outsideMask.frame = CGRectMake(rx, 0, vb.size.width - rx, H);
        _outsideMask.hidden = !_open;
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
    // v261025-31: iOS 7 — sheet background is solid white/dark.
    if ([iOS6Theme isDarkMode]) {
        _sheetView.backgroundColor = IsIOS7OrLater()
            ? [UIColor colorWithRed:0.11f green:0.11f blue:0.11f alpha:1.0f]
            : [iOS6Theme navbarBottomColor];
    } else {
        _sheetView.backgroundColor = IsIOS7OrLater()
            ? [UIColor whiteColor]
            : [iOS6Theme navbarBottomColor];
    }
    // v261025-32: barStyle on BOTH iOS versions — iOS 6 gets the
    // skeuomorphic gradient; iOS 7 gets flat translucent (BarStyleBlack
    // = dark translucent, BarStyleDefault = light translucent).
    _navBar.barStyle = [iOS6Theme isDarkMode] ? UIBarStyleBlack : UIBarStyleDefault;
    // v261206-MAT: 菜单板改拉丝铝（笔记13.20 材质三层之金属外壳）。
    // 只在 iOS 6 拟物分支生效；iOS 7+ 保持系统扁平底色。
    if (!IsIOS7OrLater()) {
        UIColor *alu = [iOS6Theme brushedAluminumPatternColor];
        if (alu) _menuTable.backgroundColor = alu;
        else _menuTable.backgroundColor = [iOS6Theme pinstripeBackground];
    } else {
        _menuTable.backgroundColor = [iOS6Theme pinstripeBackground];
    }
    _menuTable.separatorColor = [iOS6Theme hairlineColor];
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
    } else {
        _searchSlot.backgroundColor = [UIColor clearColor];
        _searchSlot.layer.cornerRadius = 0.0f;
        _searchSlot.image = [iOS6Theme stretchableRecessedSlotImage];
    }
    // v261025-5: _stripSlot removed (chips strip gone).

    _searchField.textColor = [iOS6Theme textColor];
    _searchField.placeholder = NSLocalizedString(@"搜索对话…", nil);

    // Menu icons tinted with the saturated selected-blue.
    // v261025-5: removed the clock icon (历史记录 menu row is gone —
    // search + recent-conv list covers that use case). Re-added a
    // dedicated "recent" icon (clock — now used as the section header
    // icon for kMenuSectionRecent, NOT as a row icon) so the icon array
    // stays 1-indexed with the manage-section rows.
    // v261025-6: added IconTypeExport at flat 5 (导出对话).
    UIColor *iconColor = [iOS6Theme tabBarSelectedTintColor];
    // Flat icon order matches the new flat title index (see
    // _titleForFlatIndex: 0=新对话, 1=模型管理, 2=角色管理, 3=日志, 4=设置, 5=导出).
    NSArray *types = [NSArray arrayWithObjects:
                      [NSNumber numberWithInt:IconTypeChatBubble],   // 0 新对话
                      [NSNumber numberWithInt:IconTypeLayers],       // 1 模型管理
                      [NSNumber numberWithInt:IconTypePerson],       // 2 角色管理
                      [NSNumber numberWithInt:IconTypeDoc],          // 3 日志
                      [NSNumber numberWithInt:IconTypeGear],        // 4 设置
                      [NSNumber numberWithInt:IconTypeExport],      // 5 导出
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

- (void)_themeChanged
{
    [self _styleSheet];
    if (_open) {
        [[UIApplication sharedApplication] setStatusBarStyle:[iOS6Theme statusBarStyleForTheme]
                                                    animated:NO];
    }
}

- (void)_onToggleRequest
{
    [self toggleSidebar];
}

#pragma mark - Open / close (slide DOWN from the top edge)

- (void)toggleSidebar
{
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
    if (_open) return;
    _open = YES;
    // v261206-BIG2(笔记13.25(5)b): 展开时藏掉聊天页左上"菜单"按钮（右移后
    // 露到右上、与抽屉按钮重复），关闭时还原。
    [self _hideChatMenuButtonForOpen];
    // v261205-REVEAL: 厚板常驻可见，不再切 hidden；改为右移上层薄板。
    // v261025-5: refresh the recent-conv snapshot every open + reload the
    // table so the new snapshot shows up in section kMenuSectionRecent.
    [self _rebuildRecentList];
    [_menuTable reloadData];
    _savedStatusBarStyle = [UIApplication sharedApplication].statusBarStyle;
    [[UIApplication sharedApplication] setStatusBarStyle:[iOS6Theme statusBarStyleForTheme]
                                                animated:NO];
    // (CI fix: the 4-arg animateWithDuration:delay:options:animations:
    // variant does NOT exist — completion: is mandatory.)
    // v261206-BIG: 展开态——把手隐藏、遮罩显示可点关闭。
    [self _layoutPeekAndMask];
    [self bringPeekToFront];
    [UIView animateWithDuration:kSheetAnimDuration
                          delay:0.0f
                        options:(UIViewAnimationOptionCurveEaseInOut |
                                 UIViewAnimationOptionBeginFromCurrentState)
                     animations:^{
        // 薄板右移到 revealX → 露出左侧厚板，右侧留 peek 边。
        CGFloat rx = [self _revealXForBounds:self.view.bounds];
        CGRect mb = self.view.bounds;
        _mainNav.view.frame = CGRectMake(rx, 0, mb.size.width, mb.size.height);
    }
                     completion:nil];
}

- (void)closeSidebarAnimated:(BOOL)animated
{
    if (!_open) return;
    _open = NO;
    // Restore the status bar FIRST so it settles while the sheet slides
    // up over it.
    [[UIApplication sharedApplication] setStatusBarStyle:_savedStatusBarStyle
                                                animated:NO];
    // Drop the keyboard if the search field was focused.
    [_searchField resignFirstResponder];
    void (^slide)(void) = ^{
        // v261205-REVEAL: 薄板滑回 x=0 盖住厚板（不是把厚板推上去）。
        _mainNav.view.frame = self.view.bounds;
    };
    void (^finishRestore)(void) = ^{
        // v261206-BIG: 折叠态恢复——把手显示、遮罩隐藏。
        [self _layoutPeekAndMask];
        [self bringPeekToFront];
        // v261206-BIG2(笔记13.25(5)b): 还原聊天页菜单按钮。
        [self _restoreChatMenuButtonForClose];
    };
    void (^after)(BOOL) = ^(BOOL finished) {
        // 厚板常驻可见，无需隐藏。
        finishRestore();
    };
    if (animated) {
        [UIView animateWithDuration:kSheetAnimDuration
                              delay:0.0f
                            options:(UIViewAnimationOptionCurveEaseInOut |
                                     UIViewAnimationOptionBeginFromCurrentState)
                         animations:slide
                         completion:after];
    } else {
        slide();
        finishRestore();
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
    if ([chat isKindOfClass:[ChatViewController class]]) {
        [chat startNewConversation];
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
        cell.textLabel.textColor = [iOS6Theme textColor];
        cell.detailTextLabel.text = [conv.lastMessage content] ?: @"";
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.detailTextLabel.textColor = [iOS6Theme secondaryTextColor];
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
            moreCell.textLabel.textColor = [iOS6Theme tintColor];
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
        cell.textLabel.textColor = [iOS6Theme textColor];
        if (!IsIOS7OrLater()) {
            cell.textLabel.shadowColor = [iOS6Theme isDarkMode]
                ? [UIColor colorWithWhite:0.0f alpha:0.35f]
                : [UIColor colorWithWhite:1.0f alpha:0.9f];
            cell.textLabel.shadowOffset = CGSizeMake(0, 1);
        }
        cell.detailTextLabel.text = [self _relativeDateString:conv.updatedAt];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.detailTextLabel.textColor = [iOS6Theme secondaryTextColor];
        // Clock icon for recent rows — same tinted tone as the menu icons.
        // Drawn per-call but IconDrawing caches internally so it's cheap.
        cell.imageView.image = [IconDrawing imageForType:IconTypeClock
                                                    size:CGSizeMake(26, 26)
                                                   color:[iOS6Theme tabBarSelectedTintColor]];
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
    cell.textLabel.textColor = [iOS6Theme textColor];
    if (!IsIOS7OrLater()) {
        cell.textLabel.shadowColor = [iOS6Theme isDarkMode]
            ? [UIColor colorWithWhite:0.0f alpha:0.35f]
            : [UIColor colorWithWhite:1.0f alpha:0.9f];
        cell.textLabel.shadowOffset = CGSizeMake(0, 1);
    }

    // v261025-5: flat index — chat section row 0 → flat 0 (新对话);
    // manage section row N → flat N+1 (because chat section is just 1
    // row now, no historical "历史记录" row).
    NSInteger flat;
    if (indexPath.section == kMenuSectionChat) {
        flat = indexPath.row;            // 0 → 新对话
    } else {
        flat = indexPath.row + 1;        // 0 → 模型管理, 1 → 角色管理, …
    }
    cell.textLabel.text = [self _titleForFlatIndex:flat];
    cell.textLabel.font = [UIFont boldSystemFontOfSize:16];

    // v261206-BIG(笔记13.22(2)(3)): 当前页高亮 + 图标反白。
    // 高亮=当前在哪一页（不是"刚点了什么"），与全局 currentPage 共用来源。
    // flat 5=导出是动作不是页，不高亮。
    NSInteger curPage = [[self class] currentPage];
    BOOL isCurrent = (flat >= 0 && flat <= 4 && flat == curPage);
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
            // 与 _styleSheet types 数组同序：0=ChatBubble,1=Layers,2=Person,3=Doc,4=Gear
            static const IconType kFlatIconTypes[6] = {
                IconTypeChatBubble, IconTypeLayers, IconTypePerson,
                IconTypeDoc, IconTypeGear, IconTypeExport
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
        case 1:  return NSLocalizedString(@"模型管理", nil);
        case 2:  return NSLocalizedString(@"角色管理", nil);
        case 3:  return NSLocalizedString(@"日志", nil);
        case 4:  return NSLocalizedString(@"设置", nil);
        case 5:  return NSLocalizedString(@"导出对话", nil);
        default: return @"";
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
        flat = indexPath.row + 1;   // manage rows start at flat 1 now
    }
    [[Logger sharedLogger] info:[NSString stringWithFormat:@"MenuSheet → %@",
                                  [self _titleForFlatIndex:flat]]];
    if (indexPath.section == kMenuSectionChat) {
        if (indexPath.row == kMenuRowNewChat) {
            [self _newChatTapped];
        }
    } else {
        // v261206-BIG: 切页时更新全局当前页（菜单高亮同源）。
        switch (indexPath.row) {
            case kMenuRowModels: {
                [[self class] setCurrentPage:1];
                ModelManagementViewController *mm = [[[ModelManagementViewController alloc] init] autorelease];
                [self pushViewControllerAfterClose:mm];
                break;
            }
            case kMenuRowCharacters: {
                [[self class] setCurrentPage:2];
                CharacterManagementViewController *cm = [[[CharacterManagementViewController alloc] init] autorelease];
                [self pushViewControllerAfterClose:cm];
                break;
            }
            case kMenuRowLogs: {
                [[self class] setCurrentPage:3];
                LogViewController *lv = [[[LogViewController alloc] init] autorelease];
                [self pushViewControllerAfterClose:lv];
                break;
            }
            case kMenuRowSettings: {
                [[self class] setCurrentPage:4];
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
