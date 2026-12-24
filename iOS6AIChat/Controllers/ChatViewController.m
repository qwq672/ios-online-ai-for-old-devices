//
//  ChatViewController.m
//  iOS6AIChat
//
//  Primary chat screen. Owns:
//     - A UITableView listing all messages in the current Conversation
//     - A ComposerView for typing & sending
//     - A NetworkService driving the streaming chat completion
//
//  Keyboard handling:
//     - On iOS 6/7, listen to UIKeyboardWillShowNotification / WillHide
//     - Manually animate the bottom inset to keep the composer above keyboard
//     - Auto-scroll the table to the latest message
//
//  v261018 optimizations:
//     - Performance: use reloadRowsAtIndexPaths on just the streaming row
//       instead of reloadData during streaming. Throttle to 250ms.
//     - Deep thinking: capture reasoning_content via the new delegate
//       method and attach it to the assistant Message's `thinking` field.
//     - Web search: don't show search results AS the assistant message —
//       instead show a small status indicator above the input bar and
//       inject results as a system message that the AI sees (user can't).
//       This keeps the assistant placeholder clean ("…") and prevents
//       the search-results dump from being saved as the AI's answer.
//

#import "ChatViewController.h"
#import "iOS6Theme.h"
#import "IconDrawing.h"
#import "ChatMessageCell.h"
#import "ConversationStore.h"
#import "SettingsViewController.h"
#import "HistoryViewController.h"
#import "CharacterManagementViewController.h"
// v261025-3: needed for [ModelManagementViewController savedModelList]
// in the send guard (model list empty check).
#import "ModelManagementViewController.h"
#import "DrawerViewController.h"
#import "ImageViewerViewController.h"
#import "ChatImageSupport.h"
#import "Logger.h"
#import "DiagConfig.h"      // v261213-DIAG: 诊断开关（默认全关）
// v261025-8: base64 decode of the image-generation result.
#import "NSDataBase64.h"
// v261025-8: ComposerView imageGenEnabled + Message.isImageGenResult are
// used in the send path; Message.h comes via ChatMessageCell.h.

NSString *const ChatViewControllerDidLoadConversationNotification = @"ChatViewControllerDidLoadConversation";
NSString *const ChatViewControllerConversationIDKey               = @"conversationID";
// v261217: 当前对话 ID（抽屉「当前对话」/ 书架蓝边高亮共用）。
NSString *const ChatViewControllerCurrentConversationIDKey        = @"chat.currentConversationID";
NSString *const ChatViewControllerConversationListDidChangeNotification =
    @"ChatViewControllerConversationListDidChange";

static NSString *const kCellReuseID = @"ChatMessageCell";

// v261204: 搜索状态横幅高度常量。v261203 及更早版本在 _adjustForComposerHeight
// 里隐藏横幅时把 frame.size.height 写成 0，下次显示 _showSearchStatus 读到 0 →
// 横幅塌成 0 高、label 溢出盖住 composer 加号徽标（真机截图 0823/0824
// "正在执行搜索"被红色角标遮挡）。改为恒定高度，只切 hidden 与 origin.y。
static CGFloat const kSearchStatusHeight = 24.0f;

#pragma mark - ChatViewController

@interface ChatViewController ()
@property (nonatomic, retain) ComposerView *composer;
@property (nonatomic, assign) CGFloat lastKeyboardHeight;
@property (nonatomic, retain) UIView *searchStatusView;
@property (nonatomic, retain) UILabel *searchStatusLabel;
// v261025-1: instance-level refresh throttle. It used to be a `static`
// inside the method — one variable SHARED by every ChatVC instance
// (root + pushed), so two visible chats starved each other's streaming
// refreshes.
@property (nonatomic, assign) NSTimeInterval lastRowReloadTime;
// v261207-B82: 上一次末行刷新的实测耗时，用于动态节流（快则匀速出字，慢才退让）。
@property (nonatomic, assign) NSTimeInterval lastRefreshCost;
// v261211（反馈 2026.12.10 22:55「稍长回复卡死」）：流式看门狗。90s 内没有
// 任何 chunk / 思考 / 工具状态 → 判定流已僵死，强制解锁输入框、把末条消息
// 标记完成并提示重试。旧版"解卡死"只有 didFail 一条路，而僵死的连接往往
// 既不回调 error 也不再送数据，输入框永久锁死。
@property (nonatomic, retain) NSTimer *streamWatchdog;
// v261025-5: empty-state placeholder shown when the conversation has no
// messages (screenshot IMG_0452 showed the chat as a blank dark void
// with no clue what to do — fix is a centered hint label).
@property (nonatomic, retain) UIView *emptyPlaceholderView;
@property (nonatomic, retain) UILabel *emptyTitleLabel;
@property (nonatomic, retain) UILabel *emptyHintLabel;
// v261204-2-FIX2: 键盘弹起时隐藏空态引导（品牌锚点/欢迎语/chip），
// 否则输入时残影从输入框与键盘之间透出（用户截图 IMG_0843/0844）。
@property (nonatomic, assign) BOOL keyboardVisible;
// v261103-1: welcome message (2-line time-based greeting) + suggestion
// chips strip. Shown ONLY on new (empty) conversations, not on history
// or in-progress conversations.
@property (nonatomic, retain) UILabel *greetingLine1Label;
@property (nonatomic, retain) UILabel *greetingLine2Label;
@property (nonatomic, retain) UIScrollView *suggestionScrollView;
// v261205: 空态品牌锚点（CoreGraphics 矢量，非字符）
@property (nonatomic, retain) UIImageView *brandAnchorView;
// v261025-6: pending user-message-edit alert state. The alert (tag 600)
// asks the user to edit their original message; on save, the conv is
// truncated from this message onward and the (possibly edited) text is
// re-sent as a new user message + fresh AI placeholder.
@property (nonatomic, retain) NSString *pendingEditMessageID;
@property (nonatomic, retain) NSString *pendingEditOriginalText;
// v261025-8: image-generation in-flight state. The generate call is a
// synchronous NSURLConnection on a GCD background queue — unlike the chat
// stream it has no delegate, so completion is handled inside the block:
// success → write PNG to Documents/genimg + set message.generatedImagePath;
// failure → error text in the placeholder message. The assistant message
// is retained here because the user may switch conversations while the
// (up to 120s) request is running.
@property (nonatomic, assign) BOOL imageGenInProgress;
@property (nonatomic, assign) BOOL imageGenCancelled;
@property (nonatomic, retain) Message *imageGenAssistantMessage;
// v261025-10: plus-button slide-up menu (lazy-initialized on first show;
// reused thereafter).
@property (nonatomic, retain) ComposerPlusMenuView *plusMenu;
// v261208-b85: 流式期间手势保护 —— 用户正在拖拽/惯性滚动时，禁止
// _refreshLastRowForce 里的 setContentOffset 与 beginUpdates 打断手势。
@property (nonatomic, assign) BOOL tableViewUserDragging;
// v261208-b85: 自动跟随开关 —— 用户主动上滑离开底部后置 NO（不再被拽回）；
// 发送新消息/主动滚回底部时恢复 YES。
@property (nonatomic, assign) BOOL autoFollowStream;
// v261216-B97: 流式/完成态末行高度变化在用户拖拽期间被推迟时置 YES，
// 手势结束后补一次 beginUpdates/endUpdates，防止表格 contentSize 停留在
// 流式旧行高导致"回复完划不动"，直到下次 reloadData 才恢复。
@property (nonatomic, assign) BOOL pendingRowHeightFlush;
// v261216-B98: 上翻历史时显示的「回到底部」悬浮按钮。
@property (nonatomic, retain) UIButton *scrollToBottomButton;
// v261217-PERF: 流式增量文本先暂存，跟随 UI 刷新节拍再写回 Message（避免
// 每 50ms 被 copy 属性整段复制一次）。
@property (nonatomic, retain) NSString *pendingChunkText;
@property (nonatomic, retain) NSString *pendingThinkingText;
- (void)_rememberCurrentConversation;
@end

@implementation ChatViewController

@synthesize tableView=_tableView, conversation=_conversation,
            networkService=_networkService, composer=_composer,
            lastKeyboardHeight=_lastKeyboardHeight,
            searchStatusView=_searchStatusView, searchStatusLabel=_searchStatusLabel,
            lastRowReloadTime=_lastRowReloadTime, lastRefreshCost=_lastRefreshCost,
            emptyPlaceholderView=_emptyPlaceholderView,
            emptyTitleLabel=_emptyTitleLabel,
            emptyHintLabel=_emptyHintLabel,
            keyboardVisible=_keyboardVisible,
            greetingLine1Label=_greetingLine1Label,
            greetingLine2Label=_greetingLine2Label,
            suggestionScrollView=_suggestionScrollView,
            brandAnchorView=_brandAnchorView,
            pendingEditMessageID=_pendingEditMessageID,
            pendingEditOriginalText=_pendingEditOriginalText,
            autoFollowStream=_autoFollowStream,
            pendingRowHeightFlush=_pendingRowHeightFlush,
            scrollToBottomButton=_scrollToBottomButton,
            pendingChunkText=_pendingChunkText,
            pendingThinkingText=_pendingThinkingText,
            imageGenInProgress=_imageGenInProgress,
            imageGenCancelled=_imageGenCancelled,
            imageGenAssistantMessage=_imageGenAssistantMessage,
            plusMenu=_plusMenu;

- (id)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil
{
    if (self = [super initWithNibName:nibNameOrNil bundle:nibBundleOrNil]) {
        // v261025-5: title was hard-coded English "Chat" — screenshot
        // IMG_0457 showed the jarring mixed-language UI (English title
        // over Chinese content). Switch to the localized Chinese title
        // (matches the menu drawer title and the HistoryVC title style).
        self.title = NSLocalizedString(@"聊天", nil);
        _networkService = [[NetworkService alloc] init];
        _networkService.delegate = self;

        // Listen for "switch conversation" events from HistoryViewController.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_onLoadConversation:)
                                                     name:ChatViewControllerDidLoadConversationNotification
                                                   object:nil];
    }
    return self;
}

- (void)didReceiveMemoryWarning
{
    [super didReceiveMemoryWarning];
    // v261025-1: iOS 6 devices have very little RAM. Drop the render/
    // height caches (they rebuild lazily) instead of getting jetsammed.
    [ChatMessageCell flushCaches];
    [[Logger sharedLogger] warn:@"ChatVC didReceiveMemoryWarning — caches flushed"];
}

- (void)dealloc
{
    // Cancel any in-flight stream + nil the NetworkService's delegate
    // before release. Otherwise the NSURLConnection inside NetworkService
    // retains NetworkService across its lifetime, and its `_delegate`
    // assign-ivar would dangle after this VC is freed — leading to
    // EXC_BAD_ACCESS when the next SSE chunk arrives. (Audit #2, #3.)
    [_networkService cancel];
    _networkService.delegate = nil;
    // v261207-FIX (P0 野指针)：ComposerView 的图片压缩 block 会 retain
    // composer 本身，但它的 assign delegate 指向本 VC 不会被 retain。VC
    // 释放后压缩回调执行到 textViewDidChange → [_delegate composerDidChangeHeight:]
    // 打到野指针。先清空两个 assign delegate 再 release。
    _composer.delegate = nil;
    _plusMenu.delegate = nil;

    [[NSNotificationCenter defaultCenter] removeObserver:self];
    // v261211: 看门狗是 target=self 的 NSTimer，必须先失效再让 VC 释放，
    // 否则 timer 会持有已释放的 self（iOS 6 无弱引用）→ 野指针崩溃。
    [_streamWatchdog invalidate];
    _streamWatchdog = nil;
    [_tableView release];
    [_conversation release];
    [_networkService release];
    [_composer release];
    [_searchStatusView release];
    [_searchStatusLabel release];
    [_scrollToBottomButton release];
    // v261025-5: empty-state placeholder ivars.
    [_emptyTitleLabel release];
    [_emptyHintLabel release];
    [_emptyPlaceholderView release];
    // v261103-1: welcome message + suggestion chips.
    [_greetingLine1Label release];
    [_greetingLine2Label release];
    [_suggestionScrollView release];
    [_brandAnchorView release];  // v261205
    // v261025-6: pending edit alert state.
    [_pendingEditMessageID release];
    [_pendingEditOriginalText release];
    [_pendingChunkText release];
    [_pendingThinkingText release];
    // v261025-8: image-gen in-flight state (the block holds its own
    // retain on the message, so releasing here can't dangle it).
    [_imageGenAssistantMessage release];
    // v261025-10: plus-button slide-up menu (lazy-init, retained).
    [_plusMenu release];
    [super dealloc];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    // v261025-31: iOS 7 layout defaults are correct (edgesForExtendedLayout
    // = All, automaticallyAdjustsScrollViewInsets = YES). These are iOS 7+
    // SDK APIs not in our iOS 6 SDK, but the system defaults are what we
    // want — no need to set them explicitly.
    // v261025-4: Messages-style paper backdrop (dove-blue pinstriped
    // paper in light mode, charcoal grain in dark) — replaces the flat
    // pinstripe so the chat reads as a skeuomorphic "page".
    self.view.backgroundColor = [iOS6Theme chatBackgroundPatternColor];

    CGFloat composerInitH = 44.0f;  // single-row composer
    // v261103-21: 修复底部消息被遮挡/只看一半的 bug。
    // 原来用硬编码 48，跟 composer 实际高度 44 不匹配（4pt 偏差）。
    // 改用 composerInitH，并在 tableView 底部加 12pt contentInset，
    // 确保最后一条消息完全可见（scrollToBottom 后不被边缘切掉）。
    CGRect tableFrame = CGRectMake(0, 0,
                                    self.view.bounds.size.width,
                                    self.view.bounds.size.height - composerInitH);
    _tableView = [[UITableView alloc] initWithFrame:tableFrame style:UITableViewStylePlain];
    _tableView.dataSource = self;
    _tableView.delegate = self;
    // v261208-b85: 默认开启流式自动跟随；用户上滑看历史时关闭，发新消息恢复。
    self.autoFollowStream = YES;
    self.tableViewUserDragging = NO;
    _tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    _tableView.backgroundColor = [UIColor clearColor];
    _tableView.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                    UIViewAutoresizingFlexibleHeight);
    _tableView.allowsSelectionDuringEditing = NO;
    // v261202-4: 底部 inset 44→16。tableView.frame 已按 composerH 收缩，
    // 44pt inset 重复留白 → 多行输入/带图发送后最后一条消息上方明显空隙。
    // 16pt 保留防圆角遮挡余量，且与 scrollIndicatorInsets(12) 协调。
    _tableView.contentInset = UIEdgeInsetsMake(0, 0, 16, 0);
    // 顶部也加一点，让第一条消息不紧贴顶部
    _tableView.scrollIndicatorInsets = UIEdgeInsetsMake(0, 0, 12, 0);
    // estimatedRowHeight is iOS 7+; on iOS 6 we just rely on the explicit
    // height-for-row delegate method.
    // v261113: setEstimatedRowHeight: takes a CGFloat struct — passing an
    // NSNumber via performSelector:withObject: fed garbage into the ABI.
    // Route it through NSInvocation so iOS 7+ gets a sane 80pt estimate.
    SEL estSel = @selector(setEstimatedRowHeight:);
    if ([_tableView respondsToSelector:estSel]) {
        NSMethodSignature *sig = [_tableView methodSignatureForSelector:estSel];
        if (sig) {
            CGFloat estimated = 80.0f;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:_tableView];
            [inv setSelector:estSel];
            [inv setArgument:&estimated atIndex:2];
            [inv invoke];
        }
    }
    // Set a sensible rowHeight hint for the table — reduces the number of
    // height-for-row calls during fast scrolling.
    _tableView.rowHeight = 80;
    [self.view addSubview:_tableView];

    // v261103-21: composerInitH 已在 L239 定义（tableView frame 复用）。
    _composer = [[ComposerView alloc] initWithFrame:CGRectMake(0,
                                                                 self.view.bounds.size.height - composerInitH,
                                                                 self.view.bounds.size.width,
                                                                 composerInitH)];
    _composer.delegate = self;
    _composer.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                    UIViewAutoresizingFlexibleTopMargin);
    [self.view addSubview:_composer];
    // v261206-BIG2(笔记13.25(8)): 首帧就走稳态测量，消除"启动矮且偏上、
    // 一输入文字才正常"——原来创建写死 44、稳态算 38，二者打架。
    if ([_composer respondsToSelector:@selector(ensureInitialLayout)]) {
        [_composer ensureInitialLayout];
    }

    // Search status view — small banner above composer, hidden by default.
    CGFloat statusH = 24.0f;
    _searchStatusView = [[UIView alloc] initWithFrame:CGRectMake(0,
                                                                  self.view.bounds.size.height - composerInitH - statusH,
                                                                  self.view.bounds.size.width, statusH)];
    _searchStatusView.backgroundColor = [iOS6Theme thinkingBackgroundColor];
    _searchStatusView.hidden = YES;
    _searchStatusView.autoresizingMask = (UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin);
    [self.view addSubview:_searchStatusView];

    _searchStatusLabel = [[UILabel alloc] initWithFrame:CGRectMake(8, 0,
                                                                    self.view.bounds.size.width - 16, statusH)];
    _searchStatusLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
    _searchStatusLabel.textColor = [iOS6Theme secondaryTextColor];
    _searchStatusLabel.backgroundColor = [UIColor clearColor];
    _searchStatusLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_searchStatusView addSubview:_searchStatusLabel];

    // v261216-B98: 回到底部悬浮按钮（上翻历史时出现）。
    _scrollToBottomButton = [[UIButton buttonWithType:UIButtonTypeCustom] retain];
    _scrollToBottomButton.hidden = YES;
    _scrollToBottomButton.autoresizingMask = (UIViewAutoresizingFlexibleLeftMargin |
                                              UIViewAutoresizingFlexibleTopMargin);
    [_scrollToBottomButton addTarget:self
                              action:@selector(_scrollToBottomButtonTapped)
                    forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_scrollToBottomButton];
    [self _styleScrollToBottomButton];
    [self _layoutScrollToBottomButton];

    // v261025-5: empty-state placeholder — centered title + hint label,
    // shown when the conversation has no messages. Hidden by default;
    // _reload toggles its visibility based on _conversation.messages count.
    [self _buildEmptyPlaceholder];

    // New session if none set.
    if (!_conversation) {
        Conversation *c = [[ConversationStore sharedStore] createNewConversation];
        self.conversation = c;
    }
    [self _rememberCurrentConversation];
    [self _reload];

    // v261025-32: tap ANYWHERE to dismiss keyboard (not just table view).
    // Previous code only added the gesture to _tableView — tapping on
    // the navbar or composer background didn't dismiss. Now on self.view.
    UITapGestureRecognizer *tap = [[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(_dismissKeyboard)] autorelease];
    tap.cancelsTouchesInView = NO; // don't block cell taps / button taps
    [self.view addGestureRecognizer:tap];

// Navigation items — hamburger (drawer) on the left, "+" new chat on the right.
    self.navigationItem.rightBarButtonItem = [[[UIBarButtonItem alloc]
                                                 initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                 target:self
                                                 action:@selector(startNewConversation)] autorelease];
    [self _installDrawerButton];

    // Keyboard observers.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_keyboardWillShow:)
                                                 name:UIKeyboardWillShowNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_keyboardWillHide:)
                                                 name:UIKeyboardWillHideNotification
                                               object:nil];

    // Theme change observer.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_themeChanged)
                                                 name:@"iOS6ThemeDidChangeNotification"
                                                   object:nil];
    // v261201-1: iPad 旋转后 UIApplicationDidChangeStatusBarOrientationNotification
    // 触发，重算所有 cell 高度（气泡宽度上限 iPad/iPhone 分支不同）并 reload，
    // 避免横竖屏切换后气泡宽度沿用旧值导致的错乱/留白。iPhone 锁竖屏不会触发。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(_orientationChanged)
                                                 name:UIApplicationDidChangeStatusBarOrientationNotification
                                                   object:nil];
}

// v261201-1: iOS 5/6 方向授权 —— nav 的方向由 topViewController 决定，
// ChatVC 是 nav 的 root，必须在这里放行 iPad 四向，否则 iPad 横屏内容竖排。
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)toInterfaceOrientation
{
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) return YES;
    return (toInterfaceOrientation == UIInterfaceOrientationPortrait);
}

// v261201-1: 屏幕方向变化后重建行高缓存并重绘。
- (void)_orientationChanged
{
    // [ChatMessageCell invalidateHeightCache] 若存在则清缓存；这里用 reloadData
    // 让 heightForRowAtIndexPath 按新 bounds 重新计算（iPad 600pt 居中逻辑）。
    [_tableView reloadData];
    // v261202-4: 旋转后重排空态欢迎语与建议 chip（iPad 横竖屏切换）。
    [self _relayoutEmptyPlaceholder];
    // v261206-ROT: 转屏后重排加号菜单（模式面板）/蒙层——原来只在 showInView
    // 算一次 frame，转屏后停在旧尺寸、要手动关掉重开才恢复（笔记13.20）。
    [_plusMenu relayoutIfVisible];
    [self _scrollToBottomAnimated:NO];
    [self _layoutScrollToBottomButton];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self _applyTheme];
    // v261025-10: refresh the plus-button badge + image-gen blue tint
    // (the old _refreshToggleVisuals was renamed and now also handles
    // the badge count + the input field's image-gen tint).
    if ([_composer respondsToSelector:@selector(refreshPlusButtonVisuals)]) {
        [_composer refreshPlusButtonVisuals];
    }
    [self _reload];
}

- (void)_applyTheme
{
    // v261025-4: paper-texture chat backdrop (cached pattern tile).
    self.view.backgroundColor = [iOS6Theme chatBackgroundPatternColor];
    _tableView.backgroundColor = [UIColor clearColor];
    // Composer draws its own metal-bar chrome in drawRect — leave its
    // backgroundColor clear or the bar gradient would be hidden.
    _composer.backgroundColor = [UIColor clearColor];
    _searchStatusView.backgroundColor = [iOS6Theme thinkingBackgroundColor];
    _searchStatusLabel.textColor = [iOS6Theme secondaryTextColor];
    [self _styleScrollToBottomButton];
    [self _layoutScrollToBottomButton];
    // v261025-5: refresh the empty-state placeholder colors so they match
    // the new theme (light/dark). Nil-guarded: _themeChanged can fire
    // before viewDidLoad on certain launch orderings, in which case
    // _emptyTitleLabel is still nil.
    if (_emptyTitleLabel) {
        _emptyTitleLabel.textColor = [iOS6Theme secondaryTextColor];
        if (!IsIOS7OrLater()) {
            _emptyTitleLabel.shadowColor = [iOS6Theme isDarkMode]
                ? [UIColor colorWithWhite:0.0f alpha:0.4f]
                : [UIColor colorWithWhite:1.0f alpha:0.7f];
        } else {
            _emptyTitleLabel.shadowColor = nil;
        }
    }
    if (_emptyHintLabel) {
        _emptyHintLabel.textColor = [iOS6Theme secondaryTextColor];
    }
    // v261202-4: 字号/主题改变后重建空态 chip（字体与拟物背景随主题），
    // 并重设欢迎语字体 —— 旧代码只改颜色，字号设置里调大后空态仍是旧字号。
    [self _relayoutEmptyPlaceholder];
}

- (void)_themeChanged
{
    // Flush render caches FIRST — cached attributed strings bake in the
    // old theme's colors (user-reported: toggle dark mode → text stays
    // black because cache still returns light-theme-colored strings).
    [ChatMessageCell flushCaches];
    [self _applyTheme];
    [self _installDrawerButton];   // re-tint hamburger with new bar tint
    [_tableView reloadData];
}

#pragma mark - Drawer (hamburger) button

- (void)_installDrawerButton
{
    // v261217: iPad 使用常驻侧栏（横屏 280pt / 竖屏 244pt），菜单始终可见，
    // 不再需要左上角「菜单」按钮。iPhone 保留帘子式覆盖抽屉入口。
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        self.navigationItem.leftBarButtonItem = nil;
        return;
    }
    // v261025-11 (#12): the hand-drawn hamburger icon looked off (user
    // report "菜单按钮的图标太奇怪"). A plain TEXT bar button is the most
    // native iOS 6 idiom — pre-iOS-7 Apple apps used titled bordered
    // buttons, not hamburger glyphs. Matches the drawer navbar's
    // "+ 新对话" bordered style.
    UIBarButtonItem *menuBtn =
        [[[UIBarButtonItem alloc] initWithTitle:NSLocalizedString(@"菜单", nil)
                                         style:UIBarButtonItemStyleBordered
                                        target:self
                                        action:@selector(_toggleDrawer)] autorelease];
    self.navigationItem.leftBarButtonItem = menuBtn;
}

- (void)_toggleDrawer
{
    // Don't slide the drawer under an open keyboard.
    [self _dismissKeyboard];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:DrawerViewControllerToggleNotification object:nil];
}

#pragma mark - Conversation management

- (void)loadConversation:(Conversation *)conversation
{
    // v261025-1: switching conversations must tear down any in-flight
    // stream FIRST. The old code left the stream running with the OLD
    // conversationID; its didFinish was then filtered out by the ID
    // guard in the delegate callbacks — so `_composer.isStreaming = NO`
    // never ran and the send button stayed disabled FOREVER (the
    // "composer dead after browsing history" bug).
    if (_conversation != conversation) {
        [self _teardownActiveStream];
    }
    self.conversation = conversation;
    [self _rememberCurrentConversation];
    [self _reload];
    // v261208-b85: 切换会话 → 恢复自动跟随（新会话从底部看起）。
    self.autoFollowStream = YES;
    [self _scrollToBottomAnimated:NO];
}

// Cancel the in-flight stream (if any) and put the composer back into
// the interactive state. Safe to call any time.
- (void)_teardownActiveStream
{
    self.pendingChunkText = nil;
    self.pendingThinkingText = nil;
    if (_networkService) {
        [_networkService cancelStream];
    }
    // v261103-1: clear the streaming render flag on the abandoned
    // assistant message (if any) so subsequent renders use the FULL
    // path. Without this, a half-streamed message would stay flagged
    // as "streaming" forever and never get the full markdown render.
    if ([_conversation.messages count] > 0) {
        Message *last = [_conversation.messages objectAtIndex:[_conversation.messages count] - 1];
        if ([last isAssistant]) {
            [ChatMessageCell markMessageDone:last.messageID];
        }
    }
    // v261204-2-FIX7: 切会话/销毁时的生图处理。
    // 旧代码置 _imageGenCancelled=YES → 完成回调(:1236)走"用户点停止"分支
    // 直接丢弃结果，旧消息的「正在生成图片…」占位永久停留（违背 :1230-1235
    // "切会话仍写入旧会话、切回可见"的承诺）。
    // 正解：_imageGenCancelled 只表示"用户主动点停止"，切会话不设它；
    // 只清指针 → 回调发现 imageGenAssistantMessage != capturedMsg →
    // superseded=YES → 结果写进旧会话并保存，且不碰当前 UI 的 isStreaming。
    if (_imageGenInProgress) {
        _imageGenInProgress = NO;
        self.imageGenAssistantMessage = nil;
    }
    _composer.isStreaming = NO;
    [self _hideSearchStatus];
}

- (void)_rememberCurrentConversation
{
    NSString *cid = _conversation.conversationID;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (cid.length > 0) {
        [d setObject:cid forKey:ChatViewControllerCurrentConversationIDKey];
    } else {
        [d removeObjectForKey:ChatViewControllerCurrentConversationIDKey];
    }
    [[NSNotificationCenter defaultCenter]
        postNotificationName:ChatViewControllerConversationListDidChangeNotification
                      object:nil];
}

- (void)startNewConversation
{
    // Plan 1 (v261024-18): ChatVC IS the nav root — a "new chat" simply
    // swaps the conversation in place.
    // v261025-1: also tear down any active stream — otherwise the old
    // stream's didFinish gets filtered by the conversationID guard and
    // the composer stays stuck in the disabled/streaming state.
    [[Logger sharedLogger] info:@"ChatVC startNewConversation (in-place)"];
    [self _teardownActiveStream];
    if ([_conversation.messages count] > 0) {
        self.conversation = [[ConversationStore sharedStore] createNewConversation];
        [self _reload];
    }
    [self _rememberCurrentConversation];
}

- (void)_onLoadConversation:(NSNotification *)note
{
    NSString *cid = [[note userInfo] objectForKey:ChatViewControllerConversationIDKey];
    if (!cid) return;
    Conversation *c = [[ConversationStore sharedStore] conversationWithID:cid];
    if (c) [self loadConversation:c];
}

- (void)_reload
{
    // v261216-B97: 整表重载后高度全部重算，丢弃任何挂起的末行高度补刷。
    self.pendingRowHeightFlush = NO;
    [_tableView reloadData];
    // v261208-b85: 整表重载总是落在最新位置 → 恢复自动跟随。
    self.autoFollowStream = YES;
    [self _scrollToBottomAnimated:NO];
    [self _updateEmptyPlaceholder];
    [self _updateScrollToBottomButton];
}

// v261025-5: empty-state placeholder. The chat view used to show a blank
// dark void when there were no messages (screenshot IMG_0452). Now it
// shows a centered title + hint label so the user knows what to do.
// v261103-1: redesigned — now shows a 2-line time-based welcome message
// + a horizontally-scrollable suggestion-chip strip below it. Suggestion
// chips are gated by the "showSuggestions" user default (default ON).
- (void)_buildEmptyPlaceholder
{
    if (_emptyPlaceholderView) return;   // already built
    CGRect frame = self.view.bounds;
    _emptyPlaceholderView = [[UIView alloc] initWithFrame:frame];
    _emptyPlaceholderView.backgroundColor = [UIColor clearColor];
    _emptyPlaceholderView.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                              UIViewAutoresizingFlexibleHeight);
    _emptyPlaceholderView.hidden = YES;
    [self.view addSubview:_emptyPlaceholderView];

    // v261103-1: 2-line welcome message — time-based prefix on line 1,
    // greeting phrase on line 2. Centered in the upper-middle of the chat.
    // v261203-8: 空态问候下移到视觉中心区 —— 截图 IMG_0821 与 AI 建议
    // （"补上中部留白…把问候整体下移到视觉中心约 40% 高度，让空态更像
    // 呈现、不像缺失"）。旧 0.22 太靠上、下方大片空白像加载失败。
    CGFloat labelW = frame.size.width - 32;
    CGFloat baseY = frame.size.height * 0.34;

    // v261205: 品牌锚点 —— 问候语上方的 CoreGraphics 矢量星光图形（非字符）。
    // 位置随问候语同源：中心 x，底部距 baseY 约 22pt。图标走 IconDrawing 缓存。
    CGFloat anchorSide = 56.0f;
    _brandAnchorView = [[UIImageView alloc] initWithFrame:
        CGRectMake((frame.size.width - anchorSide) / 2.0f,
                   baseY - anchorSide - 16.0f, anchorSide, anchorSide)];
    _brandAnchorView.contentMode = UIViewContentModeScaleAspectFit;
    _brandAnchorView.backgroundColor = [UIColor clearColor];
    UIColor *anchorColor = [iOS6Theme isDarkMode]
        ? [iOS6Theme accentDeepColor] : [iOS6Theme tintColor];
    _brandAnchorView.image = [IconDrawing imageForType:IconTypeSparkle
                                                   size:CGSizeMake(anchorSide, anchorSide)
                                                  color:anchorColor];
    _brandAnchorView.autoresizingMask = (UIViewAutoresizingFlexibleLeftMargin |
                                         UIViewAutoresizingFlexibleRightMargin |
                                         UIViewAutoresizingFlexibleBottomMargin);
    [_emptyPlaceholderView addSubview:_brandAnchorView];

    _greetingLine1Label = [[UILabel alloc] initWithFrame:CGRectMake(16, baseY, labelW, 38)];
    // v261204: 问候语 22→26pt（截图 IMG_0822 AI 建议"放大问候语…让空态更像呈现"），
    // 高度 32→38 容得下大字；_relayoutEmptyPlaceholder 同步同源。
    _greetingLine1Label.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:26]];
    _greetingLine1Label.textColor = [iOS6Theme textColor];
    _greetingLine1Label.textAlignment = NSTextAlignmentCenter;
    _greetingLine1Label.backgroundColor = [UIColor clearColor];
    if (!IsIOS7OrLater()) {
        _greetingLine1Label.shadowColor = [iOS6Theme isDarkMode]
            ? [UIColor colorWithWhite:0.0f alpha:0.4f]
            : [UIColor colorWithWhite:1.0f alpha:0.7f];
        _greetingLine1Label.shadowOffset = CGSizeMake(0, 1);
    }
    _greetingLine1Label.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                            UIViewAutoresizingFlexibleTopMargin |
                                            UIViewAutoresizingFlexibleBottomMargin);
    [_emptyPlaceholderView addSubview:_greetingLine1Label];

    _greetingLine2Label = [[UILabel alloc] initWithFrame:CGRectMake(16, baseY + 44, labelW, 26)];
    _greetingLine2Label.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    _greetingLine2Label.textColor = [iOS6Theme secondaryTextColor];
    _greetingLine2Label.textAlignment = NSTextAlignmentCenter;
    _greetingLine2Label.backgroundColor = [UIColor clearColor];
    _greetingLine2Label.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                            UIViewAutoresizingFlexibleTopMargin |
                                            UIViewAutoresizingFlexibleBottomMargin);
    [_emptyPlaceholderView addSubview:_greetingLine2Label];

    // v261103-1: suggestion chips — horizontal scroll view below the
    // welcome message. Each chip is a rounded-rect button with a preset
    // suggestion text. Tapping a chip fills the composer input with the
    // preset text (doesn't auto-send — user can edit before sending).
    BOOL showSuggestions = YES;
    if ([[NSUserDefaults standardUserDefaults] objectForKey:@"showSuggestions"]) {
        showSuggestions = [[NSUserDefaults standardUserDefaults] boolForKey:@"showSuggestions"];
    }
    if (showSuggestions) {
        CGFloat chipsY = baseY + 92;  // v261204: 问候语放大后同步下移（与 relayout 同源）
        CGFloat chipsH = 44;
        // The scroll view is full-width but chips are laid out side-by-side.
        // visible chips count = 3 (per user spec). Each chip is
        // (scrollW - 2*gap) / 3 wide; total content width is
        // chipCount * (chipW + gap) + gap.
        _suggestionScrollView = [[UIScrollView alloc] initWithFrame:CGRectMake(0, chipsY, frame.size.width, chipsH)];
        _suggestionScrollView.showsHorizontalScrollIndicator = NO;
        _suggestionScrollView.showsVerticalScrollIndicator = NO;
        _suggestionScrollView.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                                  UIViewAutoresizingFlexibleTopMargin |
                                                  UIViewAutoresizingFlexibleBottomMargin);
        _suggestionScrollView.backgroundColor = [UIColor clearColor];
        [_emptyPlaceholderView addSubview:_suggestionScrollView];
        [self _populateSuggestionChips];
    }

    // v261103-1: hidden legacy labels (keep the old title/hint ivars so
    // existing references don't crash, but they're not displayed). The
    // new welcome message replaces them.
    _emptyTitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _emptyTitleLabel.hidden = YES;
    [_emptyPlaceholderView addSubview:_emptyTitleLabel];
    _emptyHintLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _emptyHintLabel.hidden = YES;
    [_emptyPlaceholderView addSubview:_emptyHintLabel];

    // Apply the current time-based greeting text.
    [self _updateGreetingText];
}

// v261103-1: 12+ preset suggestions. Tapping a chip fills the composer
// with the text (doesn't auto-send — user can edit). User spec says at
// least 12 presets; we have 14.
+ (NSArray *)_suggestionPresets
{
    static NSArray *presets = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // v261130 P0: MRC 下 @[...] 是 autoreleased，dispatch_once 只执行一次，
        // 出了 @autoreleasepool 后 presets 变野指针 → 点击时 [presets count]
        // 落到已释放对象（日志：-[__NSCFString count]）。必须 retain。
        presets = [@[
            @"最近发生了什么事？",
            @"目前哪家 AI 综合能力最强？",
            @"写一首关于春天的诗",
            @"帮我写一个 Python 快速排序",
            @"解释一下量子纠缠",
            @"iPhone 3GS 当年有什么亮点？",
            @"推荐一本好书",
            @"今天该吃什么？",
            @"讲个笑话听听",
            @"如何高效学习编程？",
            @"为什么天空是蓝色的？",
            @"介绍一下你自己",
            @"翻译：Hello, World!",
            @"现在几点了？"
        ] retain];
    });
    return presets;
}

// v261204: chip 短标签（平行数组，与 _suggestionPresets 一一对应）。
// 真机截图 IMG_0820 三个 chip 全部被截成"最近发生了什…""写一封关于春…"，
// 观感粗糙。chip 上只显示 ≤7 字的短标签，点击仍填入下方完整 prompt，
// 兼顾观感与功能（不改用户实际发送内容）。
+ (NSArray *)_suggestionShortLabels
{
    static NSArray *labels = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        labels = [@[
            @"最近新鲜事",
            @"哪家 AI 最强",
            @"写春天诗",
            @"快速排序",
            @"量子纠缠",
            @"3GS 亮点",
            @"推荐好书",
            @"今天吃啥",
            @"讲个笑话",
            @"学编程",
            @"天空为何蓝",
            @"介绍你自己",
            @"翻译示例",
            @"现在几点"
        ] retain];
    });
    return labels;
}

// v261202-4: iPad 旋转 / 字号改变后按当前 bounds 重排空态欢迎语与建议 chip。
// 旧代码只在 _buildEmptyPlaceholder 里算一次 frame，旋转后 autoresizing 改了
// 宽度但 y 仍按旧 heights*0.22、chip 宽度按旧 bounds → 位置比例错乱。
- (void)_relayoutEmptyPlaceholder
{
    if (!_emptyPlaceholderView) return;
    CGRect frame = self.view.bounds;
    CGFloat labelW = frame.size.width - 32;
    CGFloat baseY = frame.size.height * 0.34;  // v261203-8: 与 build 同源（原 0.22）
    // v261205: 品牌锚点与 build 同源，并随主题重建颜色
    if (_brandAnchorView) {
        CGFloat anchorSide = 56.0f;
        _brandAnchorView.frame = CGRectMake((frame.size.width - anchorSide) / 2.0f,
                                            baseY - anchorSide - 16.0f,
                                            anchorSide, anchorSide);
        UIColor *anchorColor = [iOS6Theme isDarkMode]
            ? [iOS6Theme accentDeepColor] : [iOS6Theme tintColor];
        _brandAnchorView.image = [IconDrawing imageForType:IconTypeSparkle
                                                      size:CGSizeMake(anchorSide, anchorSide)
                                                     color:anchorColor];
    }
    if (_greetingLine1Label) {
        // v261204: 与 _buildEmptyPlaceholder 同源（26pt 大字/38 高，见 build 处注释）。
        _greetingLine1Label.frame = CGRectMake(16, baseY, labelW, 38);
        _greetingLine1Label.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:26]];
    }
    if (_greetingLine2Label) {
        _greetingLine2Label.frame = CGRectMake(16, baseY + 44, labelW, 26);
        _greetingLine2Label.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    }
    if (_suggestionScrollView) {
        _suggestionScrollView.frame = CGRectMake(0, baseY + 92, frame.size.width, 44);
        [self _populateSuggestionChips];
    }
}

- (void)_populateSuggestionChips
{
    if (!_suggestionScrollView) return;
    // Remove any existing chip subviews (called on rebuild after theme change).
    for (UIView *v in [_suggestionScrollView.subviews copy]) {
        [v removeFromSuperview];
    }
    NSArray *presets = [ChatViewController _suggestionPresets];
    NSArray *shortLabels = [ChatViewController _suggestionShortLabels];
    CGFloat gap = 8.0f;
    CGFloat padX = 12.0f;
    // Visible chip width: 3 chips fit in the viewport. Compute as
    // (scrollW - 2*gap - 2*padX) / 3 so each chip is equal-width per
    // user spec ("每个按钮长度一样宽度一样并排").
    CGFloat viewportW = _suggestionScrollView.bounds.size.width;
    CGFloat chipW = (viewportW - 2 * padX - 2 * gap) / 3.0f;
    if (chipW < 80) chipW = 80;
    // v261201-4: iPad 横屏全宽 1024 时 3 等分会得到 ~330pt 的超宽胶囊，
    // 观感粗糙；限制上限 240pt，保持精致比例并可横向滚动查看其余建议。
    if (chipW > 240.0f) chipW = 240.0f;
    CGFloat chipH = _suggestionScrollView.bounds.size.height;
    // Lay out all chips horizontally.
    CGFloat x = padX;
    for (NSUInteger i = 0; i < [presets count]; i++) {
        // v261204: 显示短标签，避免长文案被截成"…"（IMG_0820）；点击填入仍用完整 prompt。
        NSString *text = (i < [shortLabels count])
            ? [shortLabels objectAtIndex:i]
            : [presets objectAtIndex:i];
        // v261103-8: FIX CRASH — was UIButtonTypeRoundedRect which has its
        // own internal background on iOS 6. Setting custom backgroundColor +
        // cornerRadius on top of it caused crashes when the button was tapped
        // (internal background drawing conflict). Use Custom type instead —
        // no default background, our custom styling works cleanly.
        UIButton *chip = [UIButton buttonWithType:UIButtonTypeCustom];
        chip.frame = CGRectMake(x, 0, chipW, chipH);
        chip.titleLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:14]];
        chip.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        chip.titleLabel.textAlignment = NSTextAlignmentCenter;
        [chip setTitle:text forState:UIControlStateNormal];
        [chip setTitleColor:[iOS6Theme textColor] forState:UIControlStateNormal];
        [chip setTitleColor:[iOS6Theme tintColor] forState:UIControlStateHighlighted];
        // v261201-4: 建议 chip 拟物化 —— iOS6 用主题缓存的玻璃 chip 模板
        // (stretchableGlassChipImage：渐变/gloss/hairline/投影，缓存后滚动零成本)，
        // 替换原来的纯色半透明胶囊（用户评价"半成品感"的主要来源之一）。
        // iOS7+ 该模板返回 nil → 沿用扁平纯色，全扁平 UI 不受影响。
        // 关键：不用 layer.borderColor 设置 autoreleased UIColor 的 CGColor
        // （历史上因此产生野指针 SIGSEGV）；质感全部烘焙在缓存 image 里。
        UIImage *chipBg = [iOS6Theme stretchableGlassChipImage];
        if (chipBg) {
            [chip setBackgroundImage:chipBg forState:UIControlStateNormal];
            // v261205: chip 按下态物理下沉（预渲染 highlighted 图）
            UIImage *chipPressed = [iOS6Theme pressedImageFromNormalImage:chipBg
                                                                     size:CGSizeMake(chipW, chipH)
                                                                   accent:NO];
            if (chipPressed) {
                [chip setBackgroundImage:chipPressed forState:UIControlStateHighlighted];
            }
            chip.backgroundColor = [UIColor clearColor];
        } else {
            chip.backgroundColor = [iOS6Theme isDarkMode]
                ? [UIColor colorWithWhite:1.0f alpha:0.06f]
                : [UIColor colorWithWhite:0.0f alpha:0.05f];
        }
        chip.layer.cornerRadius = chipH / 2.0f;
        chip.layer.borderWidth = 0;  // no border = no dangling CGColor
        chip.clipsToBounds = YES;
        chip.tag = 8000 + (NSInteger)i;
        [chip addTarget:self action:@selector(_suggestionChipTapped:)
          forControlEvents:UIControlEventTouchUpInside];
        [_suggestionScrollView addSubview:chip];
        x += chipW + gap;
    }
    _suggestionScrollView.contentSize = CGSizeMake(x, chipH);
}

- (void)_suggestionChipTapped:(UIButton *)chip
{
    if (!chip) return;
    NSUInteger idx = (NSUInteger)(chip.tag - 8000);
    NSArray *presets = [ChatViewController _suggestionPresets];
    if (idx >= [presets count]) return;
    NSString *text = [presets objectAtIndex:idx];
    // v261103-8: nil-guard — if composer or textView is nil (e.g. during
    // view transition), bail out instead of crashing.
    if (!_composer || !_composer.textView) return;
    _composer.textView.text = text;
    [_composer.textView becomeFirstResponder];
    [[NSNotificationCenter defaultCenter] postNotificationName:UITextViewTextDidChangeNotification
                                                        object:_composer.textView];
}

// v261103-1: time-based greeting. Picks a time word (早上好 / 中午好 /
// 下午好 / 晚上好 / 凌晨好 / 黎明好) and a greeting phrase from a small
// pool (with time-appropriate candidates). Random pick within each slot
// avoids repetition across multiple new-conversation opens in a day.
- (void)_updateGreetingText
{
    if (!_greetingLine1Label || !_greetingLine2Label) return;
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSUInteger hour = [[cal components:NSHourCalendarUnit fromDate:[NSDate date]] hour];
    NSString *timeWord;
    NSArray *greetingPool;
    if (hour >= 5 && hour < 9) {
        timeWord = @"早上好";
        greetingPool = @[@"今天打算做什么？", @"又是一天，准备好了吗？", @"吃早餐了吗？", @"早起的鸟儿有虫吃"];
    } else if (hour >= 9 && hour < 11) {
        timeWord = @"上午好";
        greetingPool = @[@"要我帮你干什么吗？", @"聊点什么呢？", @"今天顺利吗？"];
    } else if (hour >= 11 && hour < 13) {
        timeWord = @"中午好";
        greetingPool = @[@"该吃午饭了", @"饿了吗", @"午休一下？"];
    } else if (hour >= 13 && hour < 18) {
        timeWord = @"下午好";
        greetingPool = @[@"要我帮你干什么吗？", @"聊点什么呢？", @"喝杯茶？"];
    } else if (hour >= 18 && hour < 23) {
        timeWord = @"晚上好";
        greetingPool = @[@"今天过得怎么样？", @"聊点什么呢？", @"晚饭吃了吗？"];
    } else {
        timeWord = @"凌晨好";
        greetingPool = @[@"现在该睡了吧", @"别熬了", @"这么晚还在忙？"];
    }
    // Deterministic-ish pick: hash by day so the same greeting shows
    // throughout a session, but different across days.
    NSDateFormatter *dayFmt = [[[NSDateFormatter alloc] init] autorelease];
    [dayFmt setDateFormat:@"yyyy-MM-dd"];
    NSString *dayStr = [dayFmt stringFromDate:[NSDate date]];
    NSUInteger seed = 0;
    for (NSUInteger i = 0; i < dayStr.length; i++) {
        seed = seed * 31 + (NSUInteger)[dayStr characterAtIndex:i];
    }
    NSUInteger pick = seed % [greetingPool count];
    _greetingLine1Label.text = timeWord;
    _greetingLine2Label.text = [greetingPool objectAtIndex:pick];
}

- (void)_updateEmptyPlaceholder
{
    BOOL hasMessages = (_conversation && [_conversation.messages count] > 0);
    // v261204-2-FIX2: 键盘弹起时一并隐藏空态引导，避免残影透出。
    BOOL hide = hasMessages || _keyboardVisible;
    if (_emptyPlaceholderView) {
        _emptyPlaceholderView.hidden = hide;
    }
    // Bring the placeholder ABOVE the table view when shown (so it's
    // tappable for the hint area), but BELOW the composer + status bar.
    if (!hasMessages && _emptyPlaceholderView) {
        [self.view bringSubviewToFront:_emptyPlaceholderView];
        // Composer needs to stay above so the user can still type.
        if (_composer) [self.view bringSubviewToFront:_composer];
        if (_searchStatusView) [self.view bringSubviewToFront:_searchStatusView];
    }
}

- (void)_scrollToBottomAnimated:(BOOL)animated
{
    if ([_conversation.messages count] == 0) return;
    // v261103-29: 根除底部消息被截 bug
    // 旧代码用 scrollToRowAtIndexPath:atScrollPosition:Bottom
    // iOS 6 不正确处理 contentInset.bottom → 最后一行被截
    // 新代码直接计算 contentOffset，确保滚到最底部
    [self _scrollToBottomNowAnimated:animated];
}

- (void)_scrollToBottomNowAnimated:(BOOL)animated
{
    CGFloat contentH = _tableView.contentSize.height;
    CGFloat viewH = _tableView.bounds.size.height;
    CGFloat insetBottom = _tableView.contentInset.bottom;
    CGFloat insetTop = _tableView.contentInset.top;
    // 最大滚动偏移 = contentSize - viewH + insetBottom
    // 加额外 4pt 余量确保最后一条完全可见
    CGFloat maxOffset = contentH - viewH + insetBottom + 4;
    if (maxOffset < -insetTop) maxOffset = -insetTop;  // 不超过顶部
    if (contentH <= viewH) {
        // 内容不够填满 — 不滚动
        maxOffset = -insetTop;
    }
    [_tableView setContentOffset:CGPointMake(0, maxOffset) animated:animated];
    [self _updateScrollToBottomButton];
}

#pragma mark - Scroll-to-bottom button (v261216-B98)

- (UIImage *)_scrollToBottomArrowImage
{
    CGSize sz = CGSizeMake(18.0f, 18.0f);
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0.0f);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (ctx) {
        [[UIColor whiteColor] setStroke];
        CGContextSetLineWidth(ctx, 2.0f);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextMoveToPoint(ctx, 9.0f, 3.0f);
        CGContextAddLineToPoint(ctx, 9.0f, 14.0f);
        CGContextMoveToPoint(ctx, 4.5f, 10.0f);
        CGContextAddLineToPoint(ctx, 9.0f, 14.5f);
        CGContextAddLineToPoint(ctx, 13.5f, 10.0f);
        CGContextStrokePath(ctx);
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

- (void)_styleScrollToBottomButton
{
    if (!_scrollToBottomButton) return;
    // v261216-B98: 是否扁平以 iOS6Theme isFlatUI 为准（兼容 FLAT_REFACTOR
    // 在 iOS6 上强制扁平的测试变体），不能用 IsIOS7OrLater 单独判断。
    BOOL flat = [iOS6Theme isFlatUI];
    UIImage *bg = flat ? nil : [iOS6Theme pillButtonImageOfSize:CGSizeMake(40.0f, 40.0f)
                                                          round:YES
                                                         accent:YES
                                                          green:NO];
    if (bg) {
        [_scrollToBottomButton setBackgroundImage:bg forState:UIControlStateNormal];
        _scrollToBottomButton.backgroundColor = [UIColor clearColor];
        _scrollToBottomButton.layer.cornerRadius = 0.0f;
        _scrollToBottomButton.layer.masksToBounds = NO;
    } else {
        [_scrollToBottomButton setBackgroundImage:nil forState:UIControlStateNormal];
        _scrollToBottomButton.backgroundColor = [iOS6Theme tintColor];
        _scrollToBottomButton.layer.cornerRadius = 20.0f;
        _scrollToBottomButton.layer.masksToBounds = YES;
    }
    [_scrollToBottomButton setImage:[self _scrollToBottomArrowImage]
                           forState:UIControlStateNormal];
}

- (void)_layoutScrollToBottomButton
{
    if (!_scrollToBottomButton) return;
    CGFloat composerH = _composer ? _composer.frame.size.height : 44.0f;
    CGFloat statusH = (_searchStatusView && !_searchStatusView.hidden)
        ? kSearchStatusHeight : 0.0f;
    CGFloat kbH = self.lastKeyboardHeight;
    CGFloat w = 40.0f, h = 40.0f, margin = 12.0f;
    CGFloat bottomY = self.view.bounds.size.height - kbH - composerH - statusH;
    _scrollToBottomButton.frame = CGRectMake(self.view.bounds.size.width - w - margin,
                                            bottomY - h - 10.0f, w, h);
}

- (void)_updateScrollToBottomButton
{
    if (!_scrollToBottomButton) return;
    BOOL hasMessages = (_conversation && [_conversation.messages count] > 0);
    CGFloat contentH = _tableView.contentSize.height;
    CGFloat viewH = _tableView.bounds.size.height;
    CGFloat offsetY = _tableView.contentOffset.y;
    CGFloat insetBottom = _tableView.contentInset.bottom;
    CGFloat dist = contentH - viewH - offsetY + insetBottom;
    BOOL shouldShow = (hasMessages && dist > 120.0f);
    if (_scrollToBottomButton.hidden == shouldShow) {
        _scrollToBottomButton.hidden = !shouldShow;
        if (shouldShow) [self _layoutScrollToBottomButton];
    }
}

- (void)_scrollToBottomButtonTapped
{
    self.autoFollowStream = YES;
    [self _flushPendingRowHeightUpdate];
    [_tableView layoutIfNeeded];
    [self _scrollToBottomAnimated:YES];
    [self _updateScrollToBottomButton];
}

// 状态条显示/隐藏时的无动画 frame 同步：只改必要的 frame，不触发
// 多个 UIView 动画互相打架，也不再强制 animated 滚底。
- (void)_applyFramesForStatusChange
{
    CGFloat composerH = _composer ? _composer.frame.size.height : 44.0f;
    CGFloat statusH = (_searchStatusView && !_searchStatusView.hidden)
        ? kSearchStatusHeight : 0.0f;
    CGFloat kbH = self.lastKeyboardHeight;
    CGRect tableFrame = _tableView.frame;
    tableFrame.origin.y = 0;
    tableFrame.size.height = self.view.bounds.size.height - kbH - composerH - statusH;
    _tableView.frame = tableFrame;
    _composer.frame = CGRectMake(0,
                                 self.view.bounds.size.height - kbH - composerH,
                                 self.view.bounds.size.width, composerH);
    _searchStatusView.frame = CGRectMake(0,
                                         self.view.bounds.size.height - kbH - composerH - statusH,
                                         self.view.bounds.size.width, kSearchStatusHeight);
    [self _layoutScrollToBottomButton];
    if (self.autoFollowStream && !self.tableViewUserDragging) {
        [self _scrollToBottomAnimated:NO];
    }
}

- (void)_dismissKeyboard
{
    [_composer.textView resignFirstResponder];
}

#pragma mark - Composer delegate

- (void)composer:(ComposerView *)c didSendText:(NSString *)text
              images:(NSArray *)images
        deepThinking:(BOOL)deepThinking webSearch:(BOOL)webSearch
            imageGen:(BOOL)imageGen
{
    [self _sendUserMessage:text images:images deepThinking:deepThinking webSearch:webSearch imageGen:imageGen];
}

// v261025-3: send button morphed into stop button while streaming.
// Hand off to NetworkService.stopGenerating — it cancels the in-flight
// connection but PRESERVES the accumulated text, then fires the normal
// didFinish delegate path. The composer's isStreaming flag will be
// cleared when didFinish/didFail is dispatched.
- (void)composerDidTapStop:(ComposerView *)composer
{
    [[Logger sharedLogger] info:@"CHAT ⊘ user tapped stop — calling stopGenerating"];
    // v261025-8: image-gen stop — flag the cancel; the completion block
    // discards the result and resets the composer.
    if (_imageGenInProgress) {
        [[Logger sharedLogger] info:@"CHAT ⊘ image-gen cancelled by user"];
        _imageGenCancelled = YES;
        // v261205: 立即复位生图状态（不只是 isStreaming）。旧代码只置
        // cancelled + isStreaming=NO，_imageGenInProgress/_imageGenAssistantMessage
        // 残留；用户接着发文本或再生图时状态错乱，迟到回调的 cleanup 还会
        // 强行解锁新流。此处一次性清干净，过期回调仅释放资源不碰全局状态。
        _imageGenInProgress = NO;
        self.imageGenAssistantMessage = nil;
        // v261202-4: 立即复位发送按钮 —— 后台生图最长 240s 才回调 cleanup，
        // 旧逻辑点停止后"停止"形态会卡住数分钟且无法再发消息。幂等复位安全。
        _composer.isStreaming = NO;
        [_composer refreshPlusButtonVisuals];
        return;
    }
    if (!_networkService) {
        // Defensive: no service to stop. Make sure the composer is
        // visually reset (a desync would otherwise leave it stuck).
        _composer.isStreaming = NO;
        return;
    }
    // NetworkService.stopGenerating is synchronous (it does NOT
    // dispatch_async) — it will fire didFinish on this same (main)
    // thread before returning. That guarantees _composer.isStreaming
    // is cleared by the time this method returns.
    [_networkService stopGenerating];
}

- (void)composerDidChangeHeight:(ComposerView *)composer
{
    [self _adjustForComposerHeight];
}

#pragma mark - v261025-10 ComposerPlusMenuDelegate

// The plus button on the composer was tapped — lazily create the menu
// and show it as an overlay over the chat root view.
- (void)composerDidTapPlusButton:(ComposerView *)composer
{
    if (!_plusMenu) {
        _plusMenu = [[ComposerPlusMenuView alloc] initWithFrame:CGRectZero];
        _plusMenu.delegate = self;
    }
    // Refresh inline data + show.
    [_plusMenu refresh];
    [_plusMenu showInView:self.view];
}

// Toggle state changed from inside the menu — refresh the composer's
// plus-button badge + image-gen blue tint.
- (void)plusMenu:(ComposerPlusMenuView *)menu
  deepThinkingEnabledChanged:(BOOL)enabled
{
    (void)enabled;
    [_composer refreshPlusButtonVisuals];
}

#pragma mark - v261211 流式看门狗（解卡死）

- (void)_armStreamWatchdog
{
    [self _disarmStreamWatchdog];
    self.streamWatchdog = [NSTimer scheduledTimerWithTimeInterval:90.0
                                                           target:self
                                                         selector:@selector(_streamWatchdogFired:)
                                                         userInfo:nil
                                                          repeats:NO];
}

- (void)_disarmStreamWatchdog
{
    if (_streamWatchdog) {
        [_streamWatchdog invalidate];
        self.streamWatchdog = nil;
    }
}

- (void)_streamWatchdogFired:(NSTimer *)timer
{
    self.streamWatchdog = nil;
    if (!_composer.isStreaming) return;
    self.pendingChunkText = nil;
    self.pendingThinkingText = nil;
    [[Logger sharedLogger] error:@"WATCHDOG: 90s 无任何数据，判定流僵死，强制解锁"];
    [_networkService cancelStream];
    if ([_conversation.messages count] > 0) {
        Message *last = [_conversation.messages objectAtIndex:[_conversation.messages count] - 1];
        if ([last isAssistant]) {
            [ChatMessageCell markMessageDone:last.messageID];
            if (last.content.length == 0) {
                [_conversation updateLastAssistantMessageContent:
                    @"⚠️ 响应超时（长时间没有任何数据），已自动解除锁定。可点「重新生成」重试。"];
            }
            [[ConversationStore sharedStore] saveConversation:_conversation];
        }
    }
    [self _forceUnlockComposer];
    [self _refreshLastRowForce:YES];
}
- (void)plusMenu:(ComposerPlusMenuView *)menu
  webSearchEnabledChanged:(BOOL)enabled
{
    (void)enabled;
    [_composer refreshPlusButtonVisuals];
}
- (void)plusMenu:(ComposerPlusMenuView *)menu
  imageGenEnabledChanged:(BOOL)enabled
{
    (void)enabled;
    // Refresh the composer (badge count + input field blue tint).
    [_composer refreshPlusButtonVisuals];
    // Reload the toggles section of the menu itself so DT/Web grey out
    // when image-gen turns ON (and un-grey when it turns OFF).
    [menu refresh];
}

// Action callbacks — wire to existing ChatVC flows.
- (void)plusMenuDidTapImageUpload:(ComposerPlusMenuView *)menu
{
    // ComposerView owns the UIImagePickerController delegate + the
    // _pendingImages array; just hand the picker presentation over.
    [_composer presentImagePickerFromViewController:self];
}

- (void)plusMenuDidTapMoreModels:(ComposerPlusMenuView *)menu
{
    // Push the model management VC.
    ModelManagementViewController *vc = [[[ModelManagementViewController alloc] init] autorelease];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)plusMenuDidTapMoreCharacters:(ComposerPlusMenuView *)menu
{
    // Push the character management VC.
    CharacterManagementViewController *vc = [[[CharacterManagementViewController alloc] init] autorelease];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)plusMenu:(ComposerPlusMenuView *)menu
  didSelectChatModelID:(NSString *)modelID
{
    // Active model was already persisted by the menu; just log + refresh
    // the composer's empty placeholder (which may show the model name).
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"CHAT ⊕ switched chat model → %@", modelID]];
    [self _updateEmptyPlaceholder];
}

- (void)plusMenu:(ComposerPlusMenuView *)menu
  didSelectImageModelID:(NSString *)modelID
{
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"CHAT ⊕ switched image model → %@", modelID]];
}

- (void)plusMenu:(ComposerPlusMenuView *)menu
  didSelectCharacterName:(NSString *)name
{
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"CHAT ⊕ switched character → %@", name]];
    // Update the empty placeholder's subtitle to reflect the new character.
    [self _updateEmptyPlaceholder];
}

- (void)_adjustForComposerHeight
{
    CGFloat composerH = _composer.frame.size.height;
    // v261204: 用常量高度，绝不从可能被写 0 的 frame 读回（塌缩 bug 根因）。
    CGFloat statusH = _searchStatusView.hidden ? 0 : kSearchStatusHeight;
    // v261103-21 bug fix: 感知键盘高度。之前 _adjustForComposerHeight 漏减 kbH,
    // 导致多行输入时 tableView 延伸到键盘底下，最后一条消息被键盘盖住。
    CGFloat kbH = self.lastKeyboardHeight;
    CGRect tableFrame = _tableView.frame;
    tableFrame.origin.y = 0;
    tableFrame.size.height = self.view.bounds.size.height - kbH - composerH - statusH;
    [UIView animateWithDuration:0.2 animations:^{
        _tableView.frame = tableFrame;
        // v261103-21: composer + status 也要考虑 kbH（键盘弹出时在键盘上方）
        _composer.frame = CGRectMake(0,
                                      self.view.bounds.size.height - kbH - composerH,
                                      self.view.bounds.size.width,
                                      composerH);
        // v261204: 高度恒为 kSearchStatusHeight，隐藏时只把它移出布局计算，
        // 不写 0 —— 否则下次 _showSearchStatus 读到 0 高度导致横幅塌缩。
        _searchStatusView.frame = CGRectMake(0,
                                             self.view.bounds.size.height - kbH - composerH - statusH,
                                             self.view.bounds.size.width, kSearchStatusHeight);
    }];
    [self _scrollToBottomAnimated:YES];
    [self _layoutScrollToBottomButton];
}

#pragma mark - Sending

// v261025-8: image-generation send path. Mirrors _sendUserMessage: the
// prompt becomes the user message, an assistant placeholder shows
// "正在生成图片…", then a GCD block runs the synchronous generate call.
// Success → PNG written to Documents/genimg/<uuid>.png and the message's
// generatedImagePath is set (the cell then renders the image). Failure →
// the error text lands in the placeholder so the user sees why.
- (void)_generateImageWithPrompt:(NSString *)prompt
{
    if (!prompt || prompt.length == 0) return;

    if (!_conversation) {
        Conversation *c = [[ConversationStore sharedStore] createNewConversation];
        self.conversation = c;
    }
    [self _rememberCurrentConversation];

    Message *userMsg = [Message messageWithRole:MessageRoleUser content:prompt];
    [_conversation appendMessage:userMsg];
    Message *assistantMsg = [Message messageWithRole:MessageRoleAssistant
                                              content:NSLocalizedString(@"正在生成图片…", nil)];
    [_conversation appendMessage:assistantMsg];
    [[ConversationStore sharedStore] saveConversation:_conversation];
    [_tableView reloadData];
    // v261208-b85: 发新请求 → 恢复自动跟随。
    self.autoFollowStream = YES;
    [self _scrollToBottomAnimated:YES];
    [self _updateEmptyPlaceholder];

    _composer.isStreaming = YES;
    [self _armStreamWatchdog];
    _imageGenInProgress = YES;
    _imageGenCancelled = NO;
    self.imageGenAssistantMessage = assistantMsg;

    NSDictionary *iconn = [ModelManagementViewController resolvedConnectionForImageGen];
    NSDictionary *settings = [SettingsViewController loadSettings];
    NSString *transitURL = [settings objectForKey:SettingsKeyTransitURL];
    BOOL useTransit = [[settings objectForKey:SettingsKeyUseTransit] boolValue];
    NSString *imgModel = [iconn objectForKey:@"model"];
    NSString *provider = [iconn objectForKey:@"template"];
    NSString *baseURL  = [iconn objectForKey:@"baseURL"];
    NSString *apiKey   = [iconn objectForKey:@"apiKey"];

    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"imggen promptLen=%lu provider=%@ model=%@ transit=%d",
        (unsigned long)prompt.length, provider ?: @"?",
        imgModel ?: @"(unset)", (int)useTransit]];

    // v261025-2 lesson: capture everything the block needs as values —
    // never read self->_conversation at execution time.
    NSString *capturedPrompt = [prompt copy];
    NSString *capturedModel = [imgModel copy];
    NSString *capturedProvider = [provider copy];
    NSString *capturedBaseURL = [baseURL copy];
    NSString *capturedAPIKey = [apiKey copy];
    NSString *capturedTransitURL = [transitURL copy];
    BOOL capturedUseTransit = useTransit;
    // assistantMsg is owned by _conversation.messages; retain so a
    // conversation switch mid-request can't free it under the block.
    Message *capturedMsg = [assistantMsg retain];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // The synchronous generate call (120s timeout inside) — safe on a
        // background queue. NOTE: reading self->_networkService captures
        // self (retained by the block under MRC) — ChatVC is the nav root
        // and outlives the queue, same pattern as the Tavily pre-search.
        NSError *err = nil;
        NSString *dataURL = [self->_networkService
            generateImageWithPrompt:capturedPrompt
                              model:capturedModel
                               size:@"1024x1024"
                          useTransit:capturedUseTransit
                          transitURL:capturedTransitURL
                            baseURL:capturedBaseURL
                           provider:capturedProvider
                             apiKey:capturedAPIKey
                               error:&err];

        // Decode "data:image/png;base64,...." → NSData.
        NSData *pngData = nil;
        if ([dataURL isKindOfClass:[NSString class]] && dataURL.length > 0) {
            NSRange comma = [dataURL rangeOfString:@","];
            if (comma.location != NSNotFound && comma.location + 1 < dataURL.length) {
                NSString *b64 = [dataURL substringFromIndex:comma.location + 1];
                pngData = [NSData dataFromBase64String:b64];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            // v261205 FIX: 判断本回调是否仍属于"当前"生图请求。若期间用户
            // 点了停止（_imageGenCancelled）或切会话/被新请求取代
            // （imageGenAssistantMessage != capturedMsg），则这是过期回调：
            // 资源照常释放，但绝不复位 isStreaming/清空消息指针 —— 否则
            // 用户在生图A飞行中发的文本流会被迟到的 cleanup 强行解锁。
            BOOL stillCurrent = (!self->_imageGenCancelled &&
                                 self->_imageGenAssistantMessage == capturedMsg);
            // v261129-fix: 统一的 captured* 释放 + 进度复位块。所有早退
            // 路径（取消 / 非法格式 / 正常完成）都必须走这里，避免泄漏或
            // 卡在"正在生成图片…"永久转圈。用 __block bool 防重复执行。
            __block BOOL cleanedUp = NO;
            void (^cleanup)(void) = ^{
                if (cleanedUp) return;
                cleanedUp = YES;
                [capturedPrompt release];
                [capturedModel release];
                [capturedProvider release];
                [capturedBaseURL release];
                [capturedAPIKey release];
                [capturedTransitURL release];
                [capturedMsg release];
                // v261205: 仅"当前请求"才复位全局状态。过期回调（停止/切会话/
                // 被取代）不得触碰 isStreaming —— 用户可能已经开始了新的文本流。
                if (stillCurrent) {
                    self->_imageGenInProgress = NO;
                    self->_composer.isStreaming = NO;
                    // v261202-4: 清空生图消息指针，让下一次生图的 superseded
                    // 判断不因残留旧指针而错乱。
                    self.imageGenAssistantMessage = nil;
                }
            };
            // USER-CANCELLED (stop button) → discard the result entirely.
            // SUPERSEDED (user switched conversations / new chat while the
            // request was in flight) → still WRITE the result into the
            // message + save its owning conversation, just don't touch the
            // active UI. The user finds the image when they switch back
            // (the "正在生成图片…" placeholder becomes the image on reload)
            // instead of a forever-loading bubble.
            if (self->_imageGenCancelled) {
                cleanup();
                self->_imageGenCancelled = NO;
                return;
            }
            BOOL superseded = (self->_imageGenAssistantMessage != capturedMsg);

            if (pngData && pngData.length > 0) {
                // v261116-20: 写入前校验 magic bytes — 防止 HTML/JSON/WebP 等不被支持的数据
                const unsigned char *pb = [pngData bytes];
                NSUInteger pl = [pngData length];
                BOOL validPNG  = (pl >= 8 && pb[0]==0x89 && pb[1]==0x50 && pb[2]==0x4E && pb[3]==0x47);
                BOOL validJPEG = (pl >= 3 && pb[0]==0xFF && pb[1]==0xD8 && pb[2]==0xFF);
                BOOL validGIF  = (pl >= 6 && pb[0]==0x47 && pb[1]==0x49 && pb[2]==0x46);
                BOOL validWebP = (pl >= 12 && pb[0]==0x52 && pb[1]==0x49 && pb[2]==0x46 && pb[3]==0x46);  // RIFF
                BOOL validBMP  = (pl >= 2 && pb[0]==0x42 && pb[1]==0x4D);  // BM
                if (!validPNG && !validJPEG && !validGIF) {
                    // v261116-20: 记录前 16 字节 hex 帮助诊断格式
                    char hex[64] = {0};
                    NSUInteger dumpLen = (pl < 16) ? pl : 16;
                    for (NSUInteger i = 0; i < dumpLen; i++) {
                        sprintf(hex + i * 3, "%02X ", pb[i]);
                    }
                    NSString *hexStr = [NSString stringWithCString:hex encoding:NSASCIIStringEncoding];
                    NSString *msg = nil;
                    if (validWebP) {
                        msg = [NSString stringWithFormat:@"%@: WebP (iOS 6/7 不原生支持，请换模型或格式)",
                            NSLocalizedString(@"生图返回数据异常", nil)];
                    } else if (validBMP) {
                        msg = [NSString stringWithFormat:@"%@: BMP 格式不被支持",
                            NSLocalizedString(@"生图返回数据异常", nil)];
                    } else {
                        msg = [NSString stringWithFormat:@"%@: 未知格式 %lu bytes, hex: %@",
                            NSLocalizedString(@"生图返回数据异常", nil),
                            (unsigned long)pl, hexStr];
                    }
                    capturedMsg.content = msg;
                    [[Logger sharedLogger] warn:[NSString stringWithFormat:
                        @"imggen ✗ not image data (%luB, hex: %@, webp=%d bmp=%d)",
                        (unsigned long)pl, hexStr, (int)validWebP, (int)validBMP]];
                    // v261129-fix: 早退前保存所属会话 + 刷新 UI + 统一清理，
                    // 否则气泡永久停在"正在生成图片…"且 6 个 captured* 泄漏。
                    ConversationStore *errStore = [ConversationStore sharedStore];
                    for (Conversation *ec in [errStore conversations]) {
                        if ([ec.messages containsObject:capturedMsg]) { [errStore saveConversation:ec]; break; }
                    }
                    [ChatMessageCell invalidateHeightCache];
                    [self->_tableView reloadData];
                    [self _scrollToBottomAnimated:YES];
                    // v261204-2-FIX6: 与 :1357 正常成功分支同源 —— 过期回调
                    // (superseded) 不得清空"当前"请求的 imageGenAssistantMessage，
                    // 否则 A 被 B 取代后 A 返回畸形数据会把 B 的指针抹掉 → B
                    // 完成时 stillCurrent=NO → cleanup 不复位 isStreaming → 卡死。
                    if (!superseded) {
                        self.imageGenAssistantMessage = nil;
                    }
                    cleanup();
                    return;
                }
                // Write the PNG under Documents/genimg/<uuid>.png.
                NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                    NSUserDomainMask, YES);
                if ([dirs count] > 0) {
                    NSString *genDir = [[dirs objectAtIndex:0]
                        stringByAppendingPathComponent:@"genimg"];
                    // iOS 5+ API — 3GS on iOS 6 has it.
                    [[NSFileManager defaultManager]
                        createDirectoryAtPath:genDir
                        withIntermediateDirectories:YES
                         attributes:nil
                              error:NULL];
                    // v261204: NSUUID 是 iOS6+ 类，iOS5 验证版生图必崩。改用 CFUUIDCreate。
                    CFUUIDRef _genUuid = CFUUIDCreate(kCFAllocatorDefault);
                    CFStringRef _genUuidStr = CFUUIDCreateString(kCFAllocatorDefault, _genUuid);
                    CFRelease(_genUuid);
                    NSString *_genUid = [(NSString *)_genUuidStr autorelease];
                    NSString *ext = validPNG ? @"png" : (validJPEG ? @"jpg" : @"gif");
                    NSString *fileName = [NSString stringWithFormat:@"gen-%@.%@", _genUid, ext];
                    NSString *path = [genDir stringByAppendingPathComponent:fileName];
                    if ([pngData writeToFile:path atomically:YES]) {
                        capturedMsg.generatedImagePath = fileName;
                        capturedMsg.generatedImagePaths = [NSArray arrayWithObject:fileName];
                        // Keep the prompt as the bubble's caption.
                        capturedMsg.content = capturedPrompt;
                        [[Logger sharedLogger] info:[NSString stringWithFormat:
                            @"imggen ✓ wrote %@ (%lu bytes)",
                            fileName, (unsigned long)pngData.length]];
                        // v261116-18: 写入后立即验证文件存在 + 记录完整路径
                        NSFileManager *fm = [NSFileManager defaultManager];
                        BOOL exists = [fm fileExistsAtPath:path];
                        NSDictionary *attrs = exists ? [fm attributesOfItemAtPath:path error:NULL] : nil;
                        NSUInteger fileSize = [[attrs objectForKey:NSFileSize] unsignedLongValue];
                        [[Logger sharedLogger] info:[NSString stringWithFormat:
                            @"imggen verify: exists=%d size=%lu path=%@",
                            (int)exists, (unsigned long)fileSize, path]];
                        if (!exists || fileSize == 0) {
                            // v261116-18: 原子写入可能失败了 — 尝试非原子写入
                            [[Logger sharedLogger] warn:@"imggen ✗ atomic write verified missing, retry non-atomic"];
                            [pngData writeToFile:path atomically:NO];
                            exists = [fm fileExistsAtPath:path];
                            [[Logger sharedLogger] info:[NSString stringWithFormat:
                                @"imggen retry: exists=%d", (int)exists]];
                        }
                    } else {
                        capturedMsg.content = NSLocalizedString(@"图片保存失败（磁盘写入错误）", nil);
                        [[Logger sharedLogger] warn:@"imggen ✗ writeToFile failed"];
                    }
                } else {
                    capturedMsg.content = NSLocalizedString(@"图片保存失败（无法定位 Documents）", nil);
                }
            } else {
                NSString *reason = [err localizedDescription];
                capturedMsg.content = [NSString stringWithFormat:@"%@%@",
                    NSLocalizedString(@"生图失败", nil),
                    ([reason isKindOfClass:[NSString class]] && reason.length > 0)
                        ? [NSString stringWithFormat:@": %@", reason] : @"（未知错误）"];
                [[Logger sharedLogger] warn:[NSString stringWithFormat:
                    @"imggen ✗ %@", reason ?: @"(no error)"]];
            }

            // Persist + refresh. capturedMsg may no longer be in the ACTIVE
            // conversation (user switched) — find its owner and save that.
            ConversationStore *store = [ConversationStore sharedStore];
            Conversation *owner = nil;
            for (Conversation *c in [store conversations]) {
                if ([c.messages containsObject:capturedMsg]) { owner = c; break; }
            }
            if (owner) [store saveConversation:owner];

            if (!superseded) {
                // Still the active conversation → refresh the UI in place.
                [ChatMessageCell invalidateHeightCache];
                [self->_tableView reloadData];
                [self _scrollToBottomAnimated:YES];
                self.imageGenAssistantMessage = nil;
            } else {
                [[Logger sharedLogger] info:@"imggen ✓ result saved to background conversation (superseded)"];
            }
            cleanup();
        });
    });
}

- (void)_sendUserMessage:(NSString *)text
{
    [self _sendUserMessage:text images:nil deepThinking:[ComposerView deepThinkingEnabled] webSearch:[ComposerView webSearchEnabled] imageGen:[ComposerView imageGenEnabled]];
}

- (void)_sendUserMessage:(NSString *)text images:(NSArray *)images deepThinking:(BOOL)deepThinking webSearch:(BOOL)webSearch imageGen:(BOOL)imageGen
{
    // ---- v261025-8: image-generation path ----
    // The 生图 toggle routes the text to the image API via the ACTIVE
    // kind="image" model entry. Vision attachments / deep thinking / web
    // search don't apply (the composer already disables their buttons).
    if (imageGen) {
        if (images && [images count] > 0) {
            UIAlertView *av = [[[UIAlertView alloc]
                initWithTitle:NSLocalizedString(@"生图模式不支持附带图片", nil)
                      message:NSLocalizedString(@"请先删除附图，或关闭生图开关。", nil)
                     delegate:nil
                cancelButtonTitle:NSLocalizedString(@"好", nil)
                otherButtonTitles:nil] autorelease];
            [av show];
            _composer.isStreaming = NO;
            return;
        }
        NSDictionary *iconn = [ModelManagementViewController resolvedConnectionForImageGen];
        NSString *imgModel = [iconn objectForKey:@"model"];
        if (![imgModel isKindOfClass:[NSString class]] || imgModel.length == 0) {
            UIAlertView *av = [[[UIAlertView alloc]
                initWithTitle:NSLocalizedString(@"未添加生图模型", nil)
                      message:NSLocalizedString(@"请到 模型管理 → 添加模型，把模型类型选为「生图模型」（如智谱 cogview-3plus）。", nil)
                     delegate:nil
                cancelButtonTitle:NSLocalizedString(@"好", nil)
                otherButtonTitles:nil] autorelease];
            [av show];
            _composer.isStreaming = NO;
            return;
        }
        [self _generateImageWithPrompt:text];
        return;
    }

    // v261025-3: send guard. If transit is ON but useServerModel is OFF
    // (i.e. user supplies their own model in the body), and the local
    // saved model list is empty AND SettingsKeyModel is unset, the
    // outgoing request would have no model field. Block this earlier
    // with a clear prompt instead of letting the upstream return 400.
    {
        NSDictionary *settings = [SettingsViewController loadSettings];
        BOOL useTransit = [[settings objectForKey:SettingsKeyUseTransit] boolValue];
        BOOL useServerModel = [[NSUserDefaults standardUserDefaults] boolForKey:@"useServerModel"];
        if (useTransit && !useServerModel) {
            NSArray *saved = [ModelManagementViewController savedModelList];
            NSString *cur = [settings objectForKey:SettingsKeyModel];
            BOOL hasModel = (cur && cur.length > 0) || [saved count] > 0;
            if (!hasModel) {
                UIAlertView *av = [[[UIAlertView alloc]
                    initWithTitle:NSLocalizedString(@"请先添加模型", nil)
                          message:NSLocalizedString(@"模型列表为空。请到 模型管理 添加至少一个模型，或开启\"中转自带模型\"开关。", nil)
                         delegate:nil
                cancelButtonTitle:NSLocalizedString(@"好", nil)
                otherButtonTitles:nil] autorelease];
                [av show];
                // Defensive: clear isStreaming — the send button should
                // not visually stay in the "stop" state when we never
                // actually started streaming.
                _composer.isStreaming = NO;
                return;
            }
        }
    }

    // v261207-B82：单条消息图片硬上限（防 3GS 上 body 体积爆 TLS/内存）。
    // 每张 base64 ≤180KB，20 张≈3.6MB 在 256MB 内存的 3GS 上属赌运气，
    // 且多数视觉模型单轮图片上限 10-20 张。超过上限明确提示并拒绝发送，
    // 而不是走到 mbedTLS write -80 / OOM 崩溃再靠剥图重试兜底。
    static const NSUInteger kMaxImagesPerMessage = 12;
    if (images && [images count] > kMaxImagesPerMessage) {
        UIAlertView *av = [[[UIAlertView alloc]
            initWithTitle:NSLocalizedString(@"图片数量过多", nil)
                  message:[NSString stringWithFormat:
                      NSLocalizedString(@"一次最多发送 %lu 张图片。请分批发送，避免老设备内存不足或发送失败。", nil),
                      (unsigned long)kMaxImagesPerMessage]
                 delegate:nil
        cancelButtonTitle:NSLocalizedString(@"好", nil)
        otherButtonTitles:nil] autorelease];
        [av show];
        _composer.isStreaming = NO;
        return;
    }

    if (!_conversation) {
        Conversation *c = [[ConversationStore sharedStore] createNewConversation];
        self.conversation = c;
    }
    [self _rememberCurrentConversation];

    Message *userMsg = [Message messageWithRole:MessageRoleUser content:text];
    if (images && [images count] > 0) {
        userMsg.images = images;
    }
    [_conversation appendMessage:userMsg];

    // Append an empty assistant placeholder — this cell will visibly
    // grow as chunks arrive.
    Message *assistantMsg = [Message messageWithRole:MessageRoleAssistant
                                              content:@"…"];
    [_conversation appendMessage:assistantMsg];
    // v261129-8: 持久化推迟到网络请求发出之后 —— saveConversation 内部在主线程
    // 深拷贝整会话 + 排序（长对话 200+ 条时 30-80ms），放在发请求前会直接叠加
    // 到首字延迟。移到 _launchAIStream 里 streamChat 调用之后，让深拷贝与网络
    // 往返重叠，降低用户感知的首字延迟。消息仍在发送当刻就进入数组，不丢。

    [_tableView reloadData];
    // v261208-b85: 发新消息 = 用户明确要看最新回复 → 恢复自动跟随，
    // 覆盖掉此前"上滑看历史"关闭的状态。否则新回复不会自动滚底。
    self.autoFollowStream = YES;
    // v261206-FIX (13.33 节点A)：发送时带动画滚底，会在第一个 chunk 到来时被
    // 流式刷新的 _scrollToBottomAnimated:NO 直接打断（setContentOffset 会取消
    // 在途动画并瞬移）→ 生成刚开始时"跳一下"。改成无动画立即就位，与后续
    // 流式刷新同策略，消除动画打架。
    [self _scrollToBottomAnimated:NO];
    // v261025-8 (bug #8 fix): hide the "开始新对话" placeholder NOW — the
    // user's first message + AI placeholder are already in the array, but
    // _updateEmptyPlaceholder was only called from _reload, so the big
    // title + hint label kept floating over the streaming reply.
    [self _updateEmptyPlaceholder];

    // Disable composer while streaming.
    _composer.isStreaming = YES;
    [self _armStreamWatchdog];
    // v261103-1: mark the assistant message as "streaming" so the cell
    // uses the FAST render path (no emoji-font / color-remap / table /
    // math passes). Cleared in didFinish/didFail/didGenerateImage.
    [ChatMessageCell markMessageStreaming:assistantMsg.messageID];
    // v261207-B82: 新一轮流式从最快节奏起步，不继承上一条回复的耗时/时间戳。
    self.lastRefreshCost = 0;
    self.lastRowReloadTime = 0;
    NSDictionary *settings = [SettingsViewController loadSettings];
    BOOL useTransit       = [[settings objectForKey:SettingsKeyUseTransit] boolValue];
    NSString *transitURL  = [settings objectForKey:SettingsKeyTransitURL];
    // v261025-7: provider / baseURL / apiKey / model now come from the
    // ACTIVE model entry (merged with global settings defaults) via
    // +resolvedConnectionForChat — this is what makes per-entry provider
    // profiles (the two-tier ModelManagement) actually drive the chat.
    NSDictionary *conn   = [ModelManagementViewController resolvedConnectionForChat];
    NSString *baseURL    = [conn objectForKey:@"baseURL"];
    NSString *provider   = [conn objectForKey:@"template"];
    NSString *apiKey     = [conn objectForKey:@"apiKey"];
    NSString *model      = [conn objectForKey:@"model"];
    CGFloat temperature  = [[settings objectForKey:SettingsKeyTemperature] floatValue];
    // v261102-1: per-provider autonomous capability flags + URL/key
    // overrides. Installed on _networkService before the stream launches
    // so the tools-array builder + the tool-call dispatcher both see them.
    _networkService.autonomousWebSearch  = [[conn objectForKey:@"autonomousWebSearch"] boolValue];
    _networkService.autonomousURLRead    = [[conn objectForKey:@"autonomousURLRead"] boolValue];
    _networkService.autonomousSearchURL  = [conn objectForKey:@"autonomousSearchURL"];
    _networkService.autonomousSearchKey  = [conn objectForKey:@"autonomousSearchKey"];
    _networkService.autonomousFetchURL   = [conn objectForKey:@"autonomousFetchURL"];
    _networkService.autonomousFetchKey   = [conn objectForKey:@"autonomousFetchKey"];

    // v261024-15: log the outgoing request for crash/error diagnosis.
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"send textLen=%lu imgs=%lu think=%d search=%d transit=%d provider=%@ model=%@",
        (unsigned long)text.length,
        images ? (unsigned long)[images count] : 0,
        (int)deepThinking, (int)webSearch,
        (int)useTransit, provider, model ?: @"(unset)"]];

    // v261024-15: compose effective system prompt (active character +
    // user identity + base prompt). If no character is active and
    // injectUserIdentity is off, this just returns `base` unchanged.
    NSString *basePrompt = [settings objectForKey:SettingsKeySystemPrompt]
                            ?: @"You are a helpful assistant.";
    NSString *systemPrompt = [CharacterManagementViewController effectiveSystemPromptWithBase:basePrompt];

    // v261103-1: 输出格式 hint — 避免模型把列表/解释用 ``` ``` 包起来。
    // 用户报告 markdown 列表"渲染成代码块" — 根因之一是 AI 把列表内容
    // 用 code fence 包裹 (尤其 DeepSeek/GLM 倾向如此)。这里加一段轻提示
    // 告诉模型: 列表、解释、说明文字直接用 markdown, 不要裹 code fence。
    // code fence 仅用于真正的代码片段。
    systemPrompt = [NSString stringWithFormat:
        @"%@\n\nOutput format: Use plain markdown for lists (- item, 1. item), tables (| col1 | col2 |), blockquotes (> text), and explanations. Do NOT wrap lists, tables, blockquotes, or normal prose in ``` code fences — code fences are for actual code only. Keep responses concise unless asked for detail.",
        systemPrompt];

    // If deep thinking is on, augment the system prompt with a chain-of-
    // thought instruction. The model's native reasoning_content field is
    // where thinking should go (we parse that separately).
    if (deepThinking) {
        systemPrompt = [NSString stringWithFormat:
            @"%@ Think step by step before answering. Reasoning goes in reasoning_content, not in the answer.",
            systemPrompt];
    }

    // v261025-11 (#9): model-autonomous capability hints REMOVED from
    // the global system prompt path. The 自主联网搜索 / 自主URL读取
    // toggles have moved to the per-provider edit page (v261102-1) —
    // they're provider-specific capabilities (each vendor has a different
    // search/fetch API), so they belong with the provider config, not as
    // a global system-prompt hint. The NetworkService now declares
    // `web_search` / `fetch_url` tools (function-calling) when the
    // active provider has these toggles ON, and routes the AI's tool
    // invocations through the provider's own native search/fetch API.

    // If web search is on, ALWAYS pre-search the user's last message and
    // inject results as a system message. This is reliable — even if the
    // AI model doesn't support tool_calls, it still sees the search results.
    // tool_calls is ALSO enabled so the AI can search more if it wants.
    // This is a fallback after the pure-tool_calls approach proved
    // unreliable across different models.
    NSString *tavilyKey = webSearch ? ([settings objectForKey:SettingsKeyTavilyAPIKey] ?: @"") : @"";
    NSInteger maxResults = 0;
    if (webSearch) {
        maxResults = [[settings objectForKey:SettingsKeyTavilyMaxResults] integerValue];
        if (maxResults < 1) maxResults = 1;
        if (maxResults > 8) maxResults = 8;
    }

    // v261125-1 (bug3 fix): 搜索开关不应被本地 Tavily key 绑死。
    // 若当前 provider 开启了「自主联网搜索」(autonomousWebSearch)，搜索能力由
    // provider 自己的 API 提供，根本不需要 Tavily key —— NetworkService 会声明
    // web_search 工具并走 provider 原生搜索（见 NetworkService.m:694）。
    // 旧逻辑无条件要求 tavilyKey，导致「provider 已开自主搜索、却因没填 Tavily
    // key 而整体禁用搜索」，开关形同虚设。这里改为：自主搜索开启时直接放行。
    BOOL providerHasAutonomousSearch = _networkService.autonomousWebSearch;
    if (webSearch && tavilyKey.length == 0 && !providerHasAutonomousSearch) {
        // No Tavily key AND no provider-native search — proceed without search.
        [self _showSearchStatus:@"未配置 Tavily API Key，且当前模型未启用自主搜索，搜索不可用"];
        [self _launchAIStreamWithMessages:nil
                              systemPrompt:systemPrompt
                                useTransit:useTransit
                                transitURL:transitURL
                                  baseURL:baseURL
                                  provider:provider
                                   apiKey:apiKey
                                    model:model
                              temperature:temperature
                          conversationID:_conversation.conversationID
                            assistantMsg:assistantMsg
                              webSearch:NO
                              tavilyKey:@""
                          tavilyMaxResults:0
                        deepThinking:deepThinking
                       preSearchResults:nil];
        return;
    }

    // v261025-33: removed pre-search (Tavily auto-search before AI reply).
    // Search is now entirely decided by the AI via tool_calls.
    // The tools array (tavily_search) is still attached to the request
    // so the AI can choose to search when it needs current information.
    [self _launchAIStreamWithMessages:nil
                          systemPrompt:systemPrompt
                            useTransit:useTransit
                            transitURL:transitURL
                              baseURL:baseURL
                              provider:provider
                               apiKey:apiKey
                                model:model
                          temperature:temperature
                      conversationID:_conversation.conversationID
                        assistantMsg:assistantMsg
                          webSearch:webSearch
                          tavilyKey:tavilyKey
                          tavilyMaxResults:maxResults
                        deepThinking:deepThinking
                       preSearchResults:nil];
}

- (void)_showSearchStatus:(NSString *)msg
{
    NSString *text = msg ?: @"";
    BOOL wasHidden = _searchStatusView.hidden;
    if (!wasHidden && _searchStatusLabel.text &&
        [_searchStatusLabel.text isEqualToString:text]) {
        return;
    }
    if (!(_searchStatusLabel.text && [_searchStatusLabel.text isEqualToString:text])) {
        _searchStatusLabel.text = text;
    }
    if (wasHidden) {
        _searchStatusView.hidden = NO;
        [self _applyFramesForStatusChange];
    }
}

- (void)_hideSearchStatus
{
    if (_searchStatusView.hidden) return;
    _searchStatusView.hidden = YES;
    [self _applyFramesForStatusChange];
}

// Refactored helper — kicks off the streaming API call.
// When `webSearch=YES`, the service attaches the `tools` array to the
// request body so the AI can autonomously call tavily_search any number
// of times. The service handles multi-turn internally — this method
// is called once per user message.
- (void)_launchAIStreamWithMessages:(NSArray *)msgsForAPI
                        systemPrompt:(NSString *)systemPrompt
                          useTransit:(BOOL)useTransit
                          transitURL:(NSString *)transitURL
                            baseURL:(NSString *)baseURL
                            provider:(NSString *)provider
                             apiKey:(NSString *)apiKey
                              model:(NSString *)model
                        temperature:(CGFloat)temperature
                      conversationID:(NSString *)conversationID
                        assistantMsg:(Message *)assistantMsg
                            webSearch:(BOOL)webSearch
                            tavilyKey:(NSString *)tavilyKey
                        tavilyMaxResults:(NSInteger)tavilyMaxResults
                          deepThinking:(BOOL)deepThinking
                         preSearchResults:(NSString *)preSearchResults
{
    // Build the messages array.
    NSMutableArray *messages = [NSMutableArray array];
    if (systemPrompt.length > 0) {
        [messages addObject:[Message messageWithRole:MessageRoleSystem content:systemPrompt]];
    }
    // Inject pre-search results as a separate system message (BEFORE the
    // user messages, so the AI sees search context first).
    if (preSearchResults.length > 0) {
        [messages addObject:[Message messageWithRole:MessageRoleSystem content:preSearchResults]];
    }
    // v261130: 历史图片瘦身 —— 多轮 tool-call 会把 messages 反复重发，
    // 历史图片 base64 若原样保留，body 会累积到 12MB，iOS6 的 mbedTLS
    // write -80 直接失败（旧日志 body=12496129B）。之前"移除瘦身"只考虑了
    // CFNetwork/NSURLSession 无 body 限制，漏了 mbedTLS 路径。
    // 策略：只保留最近一条带图的用户消息原样（当前轮视觉理解需要它），
    // 更早的历史图片替换为轻量占位文本；AI 回复文本一字不截。用 copy 出
    // 的临时对象改，绝不修改 _conversation.messages 本体。
    NSUInteger totalUserImages = 0;
    for (Message *m in _conversation.messages) {
        if (m == assistantMsg) continue;
        if (m.isUser && m.images && [m.images count] > 0) totalUserImages++;
    }
    NSUInteger seenUserImages = 0;
    for (Message *m in _conversation.messages) {
        if (m == assistantMsg) continue;
        BOOL isMostRecentImage = NO;
        if (m.isUser && m.images && [m.images count] > 0) {
            seenUserImages++;
            isMostRecentImage = (seenUserImages == totalUserImages);
        }
        if (m.isUser && m.images && [m.images count] > 0 && !isMostRecentImage) {
            Message *slim = [m copy];
            slim.images = nil;
            slim.content = [NSString stringWithFormat:@"[历史图片 — 可调用 get_image(source=user_images) 查看] %@", slim.content ?: @""];
            [messages addObject:slim];
            [slim release];
        } else {
            [messages addObject:m];
        }
    }

    // v261223-1: snapshot newest-first generated-image paths & user images for
    // get_image tool (自主视觉). Independent of composer webSearch toggle.
    // v261223-2: within one message files are appended oldest→newest, so walk
    // them backwards too — tool contract is strictly index 1 = newest.
    NSMutableArray *ctxGenPaths = [NSMutableArray array];
    NSMutableArray *ctxUserImgs = [NSMutableArray array];
    for (NSInteger i = (NSInteger)[_conversation.messages count] - 1; i >= 0; i--) {
        if ([ctxGenPaths count] >= 16 && [ctxUserImgs count] >= 12) break;
        Message *m = [_conversation.messages objectAtIndex:i];
        if (m == assistantMsg) continue;
        if (!m.isUser) {
            NSArray *files = [m allGeneratedImageFileNames];
            for (NSInteger fi = (NSInteger)[files count] - 1; fi >= 0; fi--) {
                if ([ctxGenPaths count] >= 16) break;
                NSString *absP = [Message absolutePathForGeneratedImage:[files objectAtIndex:(NSUInteger)fi]];
                if (absP && ![ctxGenPaths containsObject:absP]) {
                    [ctxGenPaths addObject:absP];
                }
            }
        } else if (m.isUser && [m.images isKindOfClass:[NSArray class]]) {
            NSArray *uimgs = m.images;
            for (NSInteger u = (NSInteger)[uimgs count] - 1; u >= 0; u--) {
                if ([ctxUserImgs count] >= 12) break;
                id du = [uimgs objectAtIndex:(NSUInteger)u];
                if ([du isKindOfClass:[NSString class]] && [(NSString *)du length] > 0) {
                    [ctxUserImgs addObject:du];
                }
            }
        }
    }
    _networkService.contextGeneratedImagePaths = ctxGenPaths;
    _networkService.contextRecentUserImages = ctxUserImgs;

    // Tie the `thinking` parameter to BOTH:
    // 1. Deep thinking button ON (user wants reasoning)
    // 2. AND modelSupportsThinking ON (model supports it)
    // Either OFF → don't send `thinking` parameter.
    _networkService.thinkingEnabled = deepThinking;
    if (webSearch) {
        [self _showSearchStatus:@"AI 可调用工具"];
        // New tool_calls entry point.
        [_networkService streamChatWithUseTransit:useTransit
                                        transitURL:transitURL
                                          baseURL:baseURL
                                          provider:provider
                                           apiKey:apiKey
                                            model:model
                                      temperature:temperature
                                         messages:messages
                                   conversationID:conversationID
                                   enableWebSearchTools:YES
                                       tavilyKey:tavilyKey
                                 tavilyMaxResults:tavilyMaxResults];
        // v261129-8: 请求已发出，此刻再做主线程深拷贝持久化（与网络往返重叠）
        [[ConversationStore sharedStore] saveConversation:_conversation];
        [[NSNotificationCenter defaultCenter]
            postNotificationName:ChatViewControllerConversationListDidChangeNotification
                          object:nil];
    } else {
        [_networkService streamChatWithUseTransit:useTransit
                                        transitURL:transitURL
                                          baseURL:baseURL
                                          provider:provider
                                           apiKey:apiKey
                                            model:model
                                      temperature:temperature
                                         messages:messages
                                   conversationID:conversationID];
        // v261129-8: 同上 —— 请求发出后再持久化，降低首字延迟
        [[ConversationStore sharedStore] saveConversation:_conversation];
        [[NSNotificationCenter defaultCenter]
            postNotificationName:ChatViewControllerConversationListDidChangeNotification
                          object:nil];
    }
}

#pragma mark - NetworkServiceDelegate

- (void)networkService:(NetworkService *)svc
didReceiveChunkForConversationID:(NSString *)conversationID
                   fullText:(NSString *)fullText
{
    [self _armStreamWatchdog];   // 有数据 → 重置看门狗
    if (![conversationID isEqualToString:_conversation.conversationID]) return;
    // v261217-PERF: 先暂存，等 _refreshLastRowForce 真正刷新时再写入
    // Message.content（copy 属性），避免每个 50ms chunk 都整段复制一次。
    self.pendingChunkText = fullText;
    // Don't save to disk on every chunk — only on finish/thinking-change.
    [self _refreshLastRow];
}

- (void)networkService:(NetworkService *)svc
didReceiveThinkingForConversationID:(NSString *)conversationID
                  thinkingText:(NSString *)thinkingText
{
    [self _armStreamWatchdog];
    if (![conversationID isEqualToString:_conversation.conversationID]) return;
    if ([_conversation.messages count] == 0) return;
    // v261217-PERF: 同上，思考文本也等刷新节拍再写入（thinking 也是 copy 属性）。
    self.pendingThinkingText = thinkingText;
    // Don't save to disk on every chunk — only on finish.
    [self _refreshLastRow];
}

- (void)networkService:(NetworkService *)svc
didReceiveToolCallForConversationID:(NSString *)conversationID
                          toolName:(NSString *)toolName
{
    if (![conversationID isEqualToString:_conversation.conversationID]) return;
    [self _armStreamWatchdog];
    // Show status banner indicating the AI is calling a search tool.
    NSString *status = [NSString stringWithFormat:@"调用工具: %@", toolName ?: @"unknown"];
    [self _showSearchStatus:status];
}

- (void)networkService:(NetworkService *)svc
didReceiveToolCallStartedForConversationID:(NSString *)conversationID
{
    if (![conversationID isEqualToString:_conversation.conversationID]) return;
    [self _armStreamWatchdog];
    [self _showSearchStatus:@"正在执行工具…"];
}

- (void)_appendGeneratedImageFileNameToCurrentAssistant:(NSString *)fileName
{
    if (![fileName isKindOfClass:[NSString class]] || fileName.length == 0) return;
    if ([_conversation.messages count] == 0) return;
    Message *lastMsg = [_conversation.messages objectAtIndex:[_conversation.messages count] - 1];
    if (![lastMsg isAssistant]) return;
    NSMutableArray *paths = [NSMutableArray array];
    if ([lastMsg.generatedImagePaths isKindOfClass:[NSArray class]]) {
        for (id obj in lastMsg.generatedImagePaths) {
            if ([obj isKindOfClass:[NSString class]] && [(NSString *)obj length] > 0
                && ![paths containsObject:obj]) {
                [paths addObject:obj];
            }
        }
    }
    if (![paths containsObject:fileName]) [paths addObject:fileName];
    lastMsg.generatedImagePaths = paths;
    lastMsg.generatedImagePath = [paths objectAtIndex:0];
    [[ConversationStore sharedStore] saveConversation:_conversation];
    [ChatMessageCell invalidateHeightCache];
    [self _refreshLastRowForce:YES];
}

// v261223-1: preferred callback — NetworkService already wrote Documents/genimg/<fileName>.
- (void)networkService:(NetworkService *)svc
didGenerateImageForConversationID:(NSString *)conversationID
            imageDataURL:(NSString *)imageDataURL
               fileName:(NSString *)fileName
{
    [self _armStreamWatchdog];
    if (![conversationID isEqualToString:_conversation.conversationID]) return;
    if ([fileName isKindOfClass:[NSString class]] && fileName.length > 0) {
        [self _appendGeneratedImageFileNameToCurrentAssistant:fileName];
        return;
    }
    // No fileName (unexpected) — fall back to decoding imageDataURL.
    if ([imageDataURL isKindOfClass:[NSString class]] && imageDataURL.length > 0) {
        [self networkService:svc didGenerateImageForConversationID:conversationID imageDataURL:imageDataURL];
    }
}

// Legacy 3-arg callback fallback: decode base64 → persist to Documents/genimg/<uuid>.<ext>
// so generated images are NEVER stuffed into persisted Message.images as base64.
- (void)networkService:(NetworkService *)svc
didGenerateImageForConversationID:(NSString *)conversationID
            imageDataURL:(NSString *)imageDataURL
{
    [self _armStreamWatchdog];
    if (![conversationID isEqualToString:_conversation.conversationID]) return;
    if (![imageDataURL isKindOfClass:[NSString class]] || imageDataURL.length == 0) return;
    if ([_conversation.messages count] == 0) return;

    NSRange comma = [imageDataURL rangeOfString:@","];
    if (comma.location == NSNotFound) return;
    NSString *header = [imageDataURL substringToIndex:comma.location];
    NSString *b64 = [imageDataURL substringFromIndex:comma.location + 1];
    NSData *imgData = [NSData dataFromBase64String:b64];
    if (imgData.length == 0) return;
    NSString *ext = ([header rangeOfString:@"jpeg" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                     [header rangeOfString:@"jpg" options:NSCaseInsensitiveSearch].location != NSNotFound)
                    ? @"jpg" : (([header rangeOfString:@"gif" options:NSCaseInsensitiveSearch].location != NSNotFound) ? @"gif" : @"png");
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if ([dirs count] == 0) return;
    NSString *genDir = [[dirs objectAtIndex:0] stringByAppendingPathComponent:@"genimg"];
    [[NSFileManager defaultManager] createDirectoryAtPath:genDir
                             withIntermediateDirectories:YES
                                                attributes:nil
                                                     error:nil];
    CFUUIDRef uuid = CFUUIDCreate(kCFAllocatorDefault);
    CFStringRef uuidStr = uuid ? CFUUIDCreateString(kCFAllocatorDefault, uuid) : NULL;
    NSString *fileName = uuidStr ? [NSString stringWithFormat:@"gen-%@.%@", (NSString *)uuidStr, ext] : nil;
    if (uuidStr) CFRelease(uuidStr);
    if (uuid) CFRelease(uuid);
    if (fileName.length == 0) return;
    NSString *fullPath = [genDir stringByAppendingPathComponent:fileName];
    if ([imgData writeToFile:fullPath atomically:YES]) {
        [self _appendGeneratedImageFileNameToCurrentAssistant:fileName];
    }
}

- (void)networkService:(NetworkService *)svc
didFinishForConversationID:(NSString *)conversationID
                fullText:(NSString *)fullText
{
    if (![conversationID isEqualToString:_conversation.conversationID]) return;
    // v261025-1: EMPTY-REPLY guard — a 200 OK with zero content chars is
    // NOT a usable answer. Surface it clearly in the bubble (NetworkService
    // already logged the raw body head for diagnosis) instead of silently
    // showing a blank/“…” bubble.
    if (fullText.length == 0) {
        // v261103-5: if the AI produced thinking content but no answer
        // (common after tool calls — the AI "thought" but didn't respond),
        // show the thinking content instead of the generic "空回复" error.
        NSString *thinking = [svc accumulatedThinking];
        if (thinking && thinking.length > 0) {
            fullText = [NSString stringWithFormat:@"（AI 完成了推理但未生成回复。推理内容：）\n\n%@", thinking];
        } else {
            fullText = NSLocalizedString(@"⚠️ 服务器返回了空回复（详见日志——可能为上游异常）", nil);
        }
    }
    // v261217-PERF: 最终全文直接落消息，丢弃暂存的中间态。
    self.pendingChunkText = nil;
    self.pendingThinkingText = nil;
    [_conversation updateLastAssistantMessageContent:fullText ?: @""];
    // Attach accumulated thinking text to the message — preserves it
    // across launches / conversation switches.
    if ([_conversation.messages count] > 0) {
        Message *last = [_conversation.messages objectAtIndex:[_conversation.messages count] - 1];
        if ([last isAssistant]) {
            // v261126-6: 只在 accumulatedThinking 非空时覆盖。用户点"停止"
            // 时 NetworkService 已清空 _thinkingAccumulated 并同步送达
            // capturedThinking（last.thinking 已被设置）；此处若无条件覆盖
            // 会用空串抹掉思考内容 → 停止后思考卡片变空。
            NSString *finalThinking = [svc accumulatedThinking];
            if (finalThinking.length > 0) {
                last.thinking = finalThinking;
            }
        }
    }
    [[ConversationStore sharedStore] saveConversation:_conversation];
    // v261103-1: streaming finished → clear the fast-path flag. The next
    // render uses the FULL MarkdownParser path (restores emoji font,
    // color remap, tables, math blocks).
    if ([_conversation.messages count] > 0) {
        Message *last = [_conversation.messages objectAtIndex:[_conversation.messages count] - 1];
        if ([last isAssistant]) {
            [ChatMessageCell markMessageDone:last.messageID];
            // v261103-1: fire a local notification when the app is in the
            // background so the user is alerted that the AI reply finished.
            // iOS 6: UILocalNotification (deprecated in iOS 10 but the only
            // option for our deployment target 6.0). The notification body
            // is the first ~80 chars of the reply (enough for the user to
            // decide whether to switch back to the app).
            UIApplicationState appState = [[UIApplication sharedApplication] applicationState];
            if (appState != UIApplicationStateActive) {
                NSString *preview = fullText ?: @"";
                // Strip markdown markers + newlines for a cleaner preview.
                preview = [preview stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
                preview = [preview stringByReplacingOccurrencesOfString:@"**" withString:@""];
                preview = [preview stringByReplacingOccurrencesOfString:@"`" withString:@""];
                preview = [preview stringByReplacingOccurrencesOfString:@":::tool" withString:@""];
                preview = [preview stringByReplacingOccurrencesOfString:@":::" withString:@""];
                if (preview.length > 80) {
                    preview = [NSString stringWithFormat:@"%@…", [preview substringToIndex:80]];
                }
                UILocalNotification *notif = [[[UILocalNotification alloc] init] autorelease];
                if (notif) {
                    notif.fireDate = [NSDate date];
                    notif.timeZone = [NSTimeZone defaultTimeZone];
                    notif.alertBody = preview.length > 0 ? preview : @"AI 回复完成";
                    notif.alertAction = NSLocalizedString(@"查看", nil);
                    notif.applicationIconBadgeNumber = 1;
                    [[UIApplication sharedApplication] scheduleLocalNotification:notif];
                }
            }
        }
    }
    [self _disarmStreamWatchdog];
    [self _refreshLastRowForce:YES];
    // v261215-b94（反馈"回复完到了用户气泡顶就划不动"）：这类滚动死锁无法
    // 静态确定是 contentSize 不足、autoFollow 卡 NO、还是 dragging 标志未复位；
    // 贸然强制回底会打断用户看历史（违反本项目"尊重用户滚动位置"的一贯设计）。
    // 改为完成时记一条诊断日志，记录真实状态，下一轮据真机日志定点修，不猜。
    if (DiagOn(kDiagTiming)) {
        CGFloat cH = _tableView.contentSize.height;
        CGFloat vH = _tableView.bounds.size.height;
        CGFloat offY = _tableView.contentOffset.y;
        NSUInteger rows = [_conversation.messages count];
        CGFloat lastH = rows > 0
            ? [self tableView:_tableView heightForRowAtIndexPath:[NSIndexPath indexPathForRow:rows-1 inSection:0]]
            : -1;
        [[Logger sharedLogger] warn:[NSString stringWithFormat:
            @"[DIAG] finishScroll cH=%.0f vH=%.0f off=%.0f distBottom=%.0f rows=%lu lastH=%.0f follow=%d drag=%d",
            cH, vH, offY, (cH - vH - offY), (unsigned long)rows, lastH,
            self.autoFollowStream ? 1 : 0, self.tableViewUserDragging ? 1 : 0]];
    }
    _composer.isStreaming = NO;
    [self _hideSearchStatus];
}

- (void)networkService:(NetworkService *)svc
didFailForConversationID:(NSString *)conversationID
                error:(NSError *)error
{
    // Only the stream belonging to the visible conversation may change
    // the composer. A late failure from an abandoned conversation must
    // not unlock a newer stream that happens to be running now.
    if (![conversationID isEqualToString:_conversation.conversationID]) return;
    NSUInteger failedGeneration = svc.streamGeneration;
    // v261213-b91 (MRC 野指针修复): 本工程 MRC，block 捕获的 ObjC 对象不会自动
    // retain。didFail 可能从后台网络线程回调（NetworkService 连接失败路径），此时
    // 走 dispatch_async 把 block 拷到堆，方法随即返回。conversationID 是 autoreleased
    // 参数、svc/self 也无强引用保证 —— block 在主队列执行时它们可能已释放 →
    // bad memory access (iOS5 实测崩溃)。显式 copy/retain 捕获对象，block 末尾释放。
    NSString *cid = [conversationID copy];
    NetworkService *svcRef = [svc retain];   // 即 self.networkService
    ChatViewController *selfRef = [self retain];
    void (^unlockIfCurrent)(void) = ^{
        BOOL stillCurrent = (svcRef.streamGeneration == failedGeneration &&
                             [cid isEqualToString:selfRef.conversation.conversationID]);
        if (stillCurrent) {
            [selfRef _forceUnlockComposer];
        }
        [cid release];
        [svcRef release];
        [selfRef release];
    };
    if ([NSThread isMainThread]) {
        unlockIfCurrent();
    } else {
        dispatch_async(dispatch_get_main_queue(), unlockIfCurrent);
    }
    NSString *errText = [NSString stringWithFormat:@"⚠️ %@",
                         error.localizedDescription ?: @"网络错误"];
    [[Logger sharedLogger] error:[NSString stringWithFormat:
        @"networkService didFail conv=%@ code=%ld desc=%@",
        conversationID, (long)error.code,
        error.localizedDescription ?: @"(no desc)"]];
    // v261223-1: NEVER strip user images from history on failure — doing so
    // silently destroyed the user's uploaded photos on transient TLS/network
    // errors (and -1200 strip-retry discarded the user's image message).
    // Keep images intact so the user can retry / regenerate / edit with them.
    if (error.code == -1200 || error.code == -1012) {
        errText = [errText stringByAppendingString:
            NSLocalizedString(@"\n（图片已保留在消息中，可稍后重试、重新生成或编辑重发）", nil)];
    }
    self.pendingChunkText = nil;
    self.pendingThinkingText = nil;
    [_conversation updateLastAssistantMessageContent:errText];
    [[ConversationStore sharedStore] saveConversation:_conversation];
    // v261103-1: clear streaming flag on failure too — the message is
    // now stable (error text), so render it through the FULL path.
    if ([_conversation.messages count] > 0) {
        Message *last = [_conversation.messages objectAtIndex:[_conversation.messages count] - 1];
        if ([last isAssistant]) {
            [ChatMessageCell markMessageDone:last.messageID];
        }
    }
    [self _refreshLastRowForce:YES];
    _composer.isStreaming = NO;
    [self _hideSearchStatus];
}

// v261201-2: 失败兜底 —— 只做最小、幂等的交互解锁，不碰会话内容。
// 通过 performSelectorOnMainThread 到达，保证 UI 状态在主线程更新。
- (void)_forceUnlockComposer
{
    [self _disarmStreamWatchdog];
    _composer.isStreaming = NO;
    [self _hideSearchStatus];
    // v261202-4: 旧代码用 respondsToSelector:@selector(refreshToggleVisuals)，
    // 但该方法早已改名为 refreshPlusButtonVisuals → selector 永远返回 NO，
    // 输入框的生图蓝底/badge 从不刷新。改为直接调用公开方法。
    [_composer refreshPlusButtonVisuals];
}

- (void)_refreshLastRow
{
    [self _refreshLastRowForce:NO];
}

- (void)_refreshLastRowForce:(BOOL)force
{
    if ([_conversation.messages count] == 0) return;
    // v261209-FIX (反馈 #[AICHAT] 2026.12.09 22:31)：范围放宽到 10-1000ms，
    // 允许用户输入 10ms 高频刷新。流式 OFF 时不用 throttle（非流式一次性返回）。
    NSTimeInterval throttleInterval = 0.3;
    BOOL userSetInterval = [[NSUserDefaults standardUserDefaults] objectForKey:@"streamingInterval"] != nil;
    if (userSetInterval) {
        NSInteger ms = [[NSUserDefaults standardUserDefaults] integerForKey:@"streamingInterval"];
        if (ms < 10) ms = 10;
        if (ms > 1000) ms = 1000;
        throttleInterval = (NSTimeInterval)ms / 1000.0;
    }
    // v261215-b93: 用户设定freq的成本兜底。
    // b87 为了让用户能设 10ms，在 userSetInterval 时【完全关闭】了动态退让 ——
    // 但 12.14 的 DIAG 日志证明这是漏洞：10ms 档单次刷新均 398ms / 峰值 1014ms，
    // 设定值形同虚设，主线程被连续刷新占满（用户所见"一段一段 + 卡"）。
    // 恢复成本兜底，但加两道保护，避免退回 b82"越出越慢"老病：
    //   · 只在实测成本显著超过设定间隔（>1.5x）时才退让 —— 快设备上成本远低于
    //     设定值，行为与 b87 完全一致（设 10ms 就真跑 10ms）；
    //   · 硬顶 400ms —— 慢设备最多退到 400ms，不随内容变长无限撑大。
    // 这样既不堆积，也不会"越输出越慢"，且用户的中等档位（≥400ms）不受影响。
    // force（完成/失败）仍跳过节流。
    const NSTimeInterval kStreamCostCap = 0.4;
    if (!force && self.lastRefreshCost > 0 && throttleInterval < kStreamCostCap) {
        NSTimeInterval need = self.lastRefreshCost * 1.2;
        if (need > throttleInterval * 1.5) {
            throttleInterval = MIN(need, kStreamCostCap);
        }
    }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (!force && now - self.lastRowReloadTime < throttleInterval) return;

    // v261217-PERF: 把暂存的流式文本/思考写回消息（每个刷新节拍最多一次 copy）。
    if (self.pendingChunkText) {
        [_conversation updateLastAssistantMessageContent:self.pendingChunkText];
        self.pendingChunkText = nil;
    }
    if (self.pendingThinkingText) {
        if ([_conversation.messages count] > 0) {
            Message *lastMsg = [_conversation.messages objectAtIndex:[_conversation.messages count] - 1];
            if ([lastMsg isAssistant]) lastMsg.thinking = self.pendingThinkingText;
        }
        self.pendingThinkingText = nil;
    }

    // Measure from the start, but publish the timestamp only after the
    // refresh completes. Publishing it before the work let a slow refresh
    // (e.g. 500ms on an iPod touch 4) immediately admit the next queued
    // chunk, creating an unbounded main-thread backlog.
    NSTimeInterval refreshStart = [NSDate timeIntervalSinceReferenceDate];

    // v261122-2 + v261208-b85: 记录刷新前用户是否停在底部附近 —— 只有
    // "本来就在底部"且未主动上滑、未在拖拽时才跟随。三重条件缺一不可：
    //   ① wasNearBottom: 位置判断（刷新前，避免 applyMessage 改变 contentSize 后误判）
    //   ② autoFollowStream: 用户主动上滑看历史后关闭，发新消息/手动回底恢复
    //   ③ !tableViewUserDragging: 手指正拖拽/惯性滚动时绝不碰 contentOffset
    CGFloat contentH0 = _tableView.contentSize.height;
    CGFloat viewH0 = _tableView.bounds.size.height;
    CGFloat offsetY0 = _tableView.contentOffset.y;
    CGFloat insetBottom0 = _tableView.contentInset.bottom;
    // 距底部 80pt 内视为"在底部"
    BOOL wasNearBottom = (contentH0 - viewH0 - offsetY0 + insetBottom0) < 80.0f;
    BOOL shouldFollow = wasNearBottom && self.autoFollowStream && !self.tableViewUserDragging;

    NSIndexPath *lastIdx = [NSIndexPath indexPathForRow:[_conversation.messages count] - 1
                                              inSection:0];
    if (!lastIdx || lastIdx.row < 0 ||
        lastIdx.row >= (NSInteger)[_tableView numberOfRowsInSection:0]) {
        self.pendingRowHeightFlush = NO;
        [_tableView reloadData];
    } else {
        // v261103-36: 直接 applyMessage 不走 reloadRows（避免 cross-fade 重叠）
        ChatMessageCell *cell = (ChatMessageCell *)[_tableView cellForRowAtIndexPath:lastIdx];
        Message *m = [_conversation.messages objectAtIndex:lastIdx.row];
        if (cell && m) {
            // v261206-FIX (13.33 生成时跳一下根治)：旧代码每个 chunk 都无条件
            // 调 beginUpdates/endUpdates —— 它会让 tableView 重算【所有可见行】
            // 高度并可能微调 contentOffset。绝大多数 chunk 只是往末行追加几个
            // 字符、行数没变（高度没变），这次全表重排纯属多余 → 视觉上按生成
            // 频率周期性抖一下。改为：先取 tableView 当前认的末行高度，apply
            // 后重新查高度，只有高度【真正变化超过 0.5pt】才触发 beginUpdates；
            // 高度没变就完全不碰 table 布局，流式增量刷新从此零抖动。
            CGFloat oldRowH = [_tableView rectForRowAtIndexPath:lastIdx].size.height;
            [cell applyMessage:m];
            CGFloat newRowH = [self tableView:_tableView heightForRowAtIndexPath:lastIdx];
            BOOL heightChanged = (newRowH - oldRowH > 0.5f || oldRowH - newRowH > 0.5f);
            // v261216-B97: 完成/失败(force)时无论高度差是否超过 0.5pt，都强制
            // 同步一次表格行高与 contentSize —— 流式→完成态（fast=NO）会从纯
            // 文字变成横滑卡片，若这里漏同步，表格会沿用流式旧 contentSize，
            // 表现为"首次回复完毕时划不动"，直到下次 reloadData 才恢复。
            if (heightChanged || force) {
                // v261208-b85: 用户正在拖拽/惯性滚动时，beginUpdates/endUpdates
                // 会让 tableView 重排可见行 + 微调 contentOffset，直接打断手势
                // （"流式划不到底"根因）。拖拽中只布局 cell 自身、不碰 table；
                // 记下待刷新，手势结束后在 scrollView 代理里补做。
                if (!self.tableViewUserDragging) {
                    self.pendingRowHeightFlush = NO;
                    [_tableView beginUpdates];
                    [_tableView endUpdates];
                    // begin/endUpdates 后表格的 contentSize 可能要到下一次布局
                    // 才更新；先 layoutIfNeeded，确保随后的 _scrollToBottom 读到
                    // 的是新 contentSize。
                    [_tableView layoutIfNeeded];
                } else {
                    self.pendingRowHeightFlush = YES;
                }
                // cell.frame 更新后强制立即布局（消除新文字短暂溢出被盖住）。
                [cell layoutIfNeeded];
            }
        } else if (!self.tableViewUserDragging) {
            // v261122-2: 末行 cell 不在可视区（用户上滑看历史）时，旧代码
            // 走整表 reloadData —— 每 300ms 全量重载所有可见 cell 的 Markdown
            // 渲染，既卡顿又无必要。改为只重载这一行。
            // v261208-b85: 拖拽中连这一行也跳过 —— reloadRows 会触发 table
            // 内部 update，破坏手势连续性；末行本就不可见，停手后下个 chunk
            // 会补上；v261216-B97: 用 pending 标志保证停手后一定补上。
            [_tableView reloadRowsAtIndexPaths:[NSArray arrayWithObject:lastIdx]
                              withRowAnimation:UITableViewRowAnimationNone];
            self.pendingRowHeightFlush = NO;
        } else {
            self.pendingRowHeightFlush = YES;
        }
    }
    // v261122-2 + v261208-b85: 仅当"在底部 + 未主动上滑 + 未拖拽"才跟随。
    // setContentOffset:animated:NO 会立即取消在途手势且不恢复 —— 必须在
    // 拖拽期间彻底跳过，这是"流式输出时划不动"的直接修复。
    if (shouldFollow) {
        [self _scrollToBottomAnimated:NO];
    }
    // v261207-B82：记录实测刷新耗时（平滑上一值，避免单帧抖动误导调度）。
    NSTimeInterval cost = [NSDate timeIntervalSinceReferenceDate] - refreshStart;
    self.lastRefreshCost = (self.lastRefreshCost > 0)
        ? (self.lastRefreshCost * 0.6 + cost * 0.4) : cost;
    if (cost > 0.2) {
        Message *last = [_conversation lastMessage];
        [[Logger sharedLogger] warn:[NSString stringWithFormat:
            @"PERF slow stream refresh %.0fms chars=%lu",
            cost * 1000.0, (unsigned long)last.content.length]];
    }
    self.lastRowReloadTime = [NSDate timeIntervalSinceReferenceDate];
    [self _updateScrollToBottomButton];
}

#pragma mark - Scroll gesture tracking (v261208-b85)

- (void)scrollViewDidScroll:(UIScrollView *)scrollView
{
    if (scrollView == _tableView) {
        [self _updateScrollToBottomButton];
    }
}

// 用户手指按下开始拖动 —— 立刻标记，流式刷新见到此标志就跳过
// setContentOffset / beginUpdates，手势不再被打断。
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView
{
    self.tableViewUserDragging = YES;
}

// v261216-B97: 拖拽期间被推迟的末行高度同步，在停手后补做。
- (void)_flushPendingRowHeightUpdate
{
    if (!self.pendingRowHeightFlush || self.tableViewUserDragging) return;
    self.pendingRowHeightFlush = NO;
    if (!_conversation || [_conversation.messages count] == 0) return;
    NSInteger rows = (NSInteger)[_conversation.messages count];
    NSInteger tableRows = (NSInteger)[_tableView numberOfRowsInSection:0];
    if (rows <= 0 || tableRows <= 0) return;
    NSIndexPath *lastIdx = [NSIndexPath indexPathForRow:rows - 1 inSection:0];
    if (lastIdx.row >= tableRows) return;
    [_tableView beginUpdates];
    [_tableView endUpdates];
    [_tableView layoutIfNeeded];
    ChatMessageCell *cell =
        (ChatMessageCell *)[_tableView cellForRowAtIndexPath:lastIdx];
    if (cell) [cell layoutIfNeeded];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate
{
    // 松手后还会惯性滚动一段，仍算"用户在动"，等 didEndDecelerating 才解除。
    if (!decelerate) {
        self.tableViewUserDragging = NO;
        [self _flushPendingRowHeightUpdate];
        [self _updateAutoFollowAfterUserScroll];
        if (self.autoFollowStream) {
            [self _scrollToBottomAnimated:NO];
        }
    }
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView
{
    self.tableViewUserDragging = NO;
    [self _flushPendingRowHeightUpdate];
    [self _updateAutoFollowAfterUserScroll];
    if (self.autoFollowStream) {
        [self _scrollToBottomAnimated:NO];
    }
}

// 用户滚动停下后，按当前位置决定是否恢复自动跟随：
// 停在底部附近 → 恢复跟随（用户想继续看新输出）；
// 停在中上部看历史 → 保持关闭，不被后续 chunk 拽回底部。
- (void)_updateAutoFollowAfterUserScroll
{
    CGFloat contentH = _tableView.contentSize.height;
    CGFloat viewH = _tableView.bounds.size.height;
    CGFloat offsetY = _tableView.contentOffset.y;
    CGFloat insetBottom = _tableView.contentInset.bottom;
    CGFloat distToBottom = contentH - viewH - offsetY + insetBottom;
    self.autoFollowStream = (distToBottom < 80.0f);
}

#pragma mark - Table data source

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)[_conversation.messages count];
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath
{
    // v261024-19: NO @try — bounds-check instead.
    if (indexPath.row < 0 ||
        indexPath.row >= (NSInteger)[_conversation.messages count]) {
        return 80;  // safe default
    }
    Message *m = [_conversation.messages objectAtIndex:indexPath.row];
    if (!m) return 80;
    // v261213-DIAG: 测用户气泡高度计算耗时（另一条主线程热点）。
    BOOL diagH = DiagOn(kDiagTiming) && m.isUser;
    NSTimeInterval diagHT0 = diagH ? [NSDate timeIntervalSinceReferenceDate] : 0;
    CGFloat h = [ChatMessageCell heightForMessage:m width:_tableView.bounds.size.width];
    if (diagH) {
        NSTimeInterval cost = ([NSDate timeIntervalSinceReferenceDate] - diagHT0) * 1000.0;
        [[Logger sharedLogger] warn:[NSString stringWithFormat:
            @"[DIAG] heightForRow user len=%lu =%.1fms h=%.0f",
            (unsigned long)m.content.length, cost, h]];
    }
    // v261025-33: guard against negative/zero/NaN — iOS 6 crashes with
    // 'row height must not be negative' if boundingRectWithSize returns
    // -0.0 or NaN for edge-case strings.
    if (h <= 0 || h != h) h = 80;  // NaN check: h != h
    return h;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
              cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    ChatMessageCell *cell = (ChatMessageCell *)[tableView dequeueReusableCellWithIdentifier:kCellReuseID];
    if (!cell) {
        cell = [[[ChatMessageCell alloc] initWithStyle:UITableViewCellStyleDefault
                                        reuseIdentifier:kCellReuseID] autorelease];
    }
    cell.delegate = self;
    // v261024-19: NO @try — bounds-check + nil-guards.
    if (indexPath.row < 0 ||
        indexPath.row >= (NSInteger)[_conversation.messages count]) {
        cell.textLabel.text = @"⚠️ 消息索引越界";
        return cell;
    }
    Message *m = [_conversation.messages objectAtIndex:indexPath.row];
    if (!m) {
        cell.textLabel.text = @"⚠️ 消息为空";
        return cell;
    }
    [cell applyMessage:m];
    return cell;
}

#pragma mark - ChatMessageCellDelegate

- (void)chatCell:(ChatMessageCell *)cell didTapRegenerate:(Message *)message
{
    if (!message || !message.isAssistant) return;
    // v261025-1: regenerating on top of a running stream would launch a
    // second connection and mutate the message list under the first
    // stream's feet. Ignore while streaming.
    if (_composer.isStreaming) {
        [[Logger sharedLogger] warn:@"ChatVC regenerate ignored — still streaming"];
        return;
    }
    // v261025-6: before truncating the message, snapshot the current AI
    // response (content + thinking) into the message's variants array. This
    // lets the user navigate back to this response via the ‹ 1/N › pager
    // after the new response streams in.
    // Only snapshot if there's actual content (skip the "..." placeholder
    // case where the user is regenerating an empty/failed response).
    NSString *currentContent = message.content;
    if (currentContent.length > 0 && ![currentContent isEqualToString:@"…"]) {
        NSArray *newVariants = [Message pushCurrentLiveSnapshotIntoVariants:message.variants
                                                                      content:currentContent
                                                                     thinking:message.thinking];
        message.variants = newVariants;
    }
    // Find the user message that preceded this AI reply.
    NSInteger idx = [_conversation.messages indexOfObject:message];
    if (idx == NSNotFound || idx == 0) return;
    Message *userMsg = [_conversation.messages objectAtIndex:idx - 1];
    if (!userMsg.isUser) return;
    // Remove the current AI reply + everything after it.
    BOOL wasImageGenReply = [message isImageGenResult];
    NSMutableArray *msgs = [NSMutableArray arrayWithArray:_conversation.messages];
    [_conversation.messages removeAllObjects];
    for (NSInteger i = 0; i < idx; i++) {
        [_conversation.messages addObject:[msgs objectAtIndex:i]];
    }
    // Re-send the user message — only use image-gen mode if the reply being
    // regenerated was itself an image-gen result (not whatever the composer
    // toggle happens to be right now).
    [self _sendUserMessage:userMsg.content ?: @""
                    images:userMsg.images
              deepThinking:[ComposerView deepThinkingEnabled]
                webSearch:[ComposerView webSearchEnabled]
                  imageGen:wasImageGenReply];
}

// v261025-8 / v261223-1: tap generated image → full-screen ImageViewerViewController
// (async load, pinch/double-tap zoom, swipe paging, save to album, share).
- (void)chatCellDidTapGeneratedImage:(ChatMessageCell *)cell message:(Message *)message
{
    NSArray *files = [message allGeneratedImageFileNames];
    if ([files count] == 0) return;
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:[files count]];
    for (NSString *fn in files) {
        NSString *absPath = [Message absolutePathForGeneratedImage:fn];
        if (absPath) [items addObject:@{@"path": absPath}];
    }
    if ([items count] == 0) return;
    [ImageViewerViewController presentFromViewController:self
                                                   items:items
                                            initialIndex:0];
}

// v261223-1: tap a strip thumbnail. Rebuilds items in exact strip order so the
// tapped thumbnail maps 1:1 to initialIndex and swiping browses all strip images.
- (void)chatCell:(ChatMessageCell *)cell
didTapImageAtIndex:(NSUInteger)index
          source:(NSInteger)source
{
    Message *message = cell.message;
    if (!message && cell) {
        NSIndexPath *ip = [_tableView indexPathForCell:cell];
        if (ip && ip.row >= 0 && ip.row < (NSInteger)[_conversation.messages count]) {
            message = [_conversation.messages objectAtIndex:ip.row];
        }
    }
    if (!message) return;

    NSArray *genFiles = [message allGeneratedImageFileNames];
    NSArray *userImages = [message.images isKindOfClass:[NSArray class]] ? message.images : nil;
    NSUInteger total = AIStripTotalCount(genFiles, [userImages count]);
    if (total == 0) return;

    NSMutableArray *items = [NSMutableArray arrayWithCapacity:total];
    NSInteger targetPos = -1;
    for (NSUInteger s = 0; s < total; s++) {
        NSUInteger itemIdx = 0;
        NSInteger src = AIStripItemSource(s, genFiles, &itemIdx);
        if (src == 1) {
            if (itemIdx >= [genFiles count]) continue;
            NSString *absPath = [Message absolutePathForGeneratedImage:[genFiles objectAtIndex:itemIdx]];
            if (!absPath) continue;
            if (source == 1 && itemIdx == index) targetPos = (NSInteger)[items count];
            [items addObject:@{@"path": absPath}];
        } else {
            if (itemIdx >= [userImages count]) continue;
            id du = [userImages objectAtIndex:itemIdx];
            if (![du isKindOfClass:[NSString class]]) continue;
            if (source == 0 && itemIdx == index) targetPos = (NSInteger)[items count];
            [items addObject:@{@"dataURL": du}];
        }
    }
    if ([items count] == 0) return;
    if (targetPos < 0 || targetPos >= (NSInteger)[items count]) targetPos = 0;
    [ImageViewerViewController presentFromViewController:self
                                                   items:items
                                            initialIndex:targetPos];
}

// v261223-1: tap markdown image link ([图片: ...] or image link) → view full-screen.
- (void)chatCell:(ChatMessageCell *)cell didTapRemoteImageURL:(NSString *)imageURL
{
    (void)cell;
    if (![imageURL isKindOfClass:[NSString class]] || imageURL.length == 0) return;
    NSArray *items = @[@{@"url": imageURL}];
    [ImageViewerViewController presentFromViewController:self
                                                   items:items
                                            initialIndex:0];
}

// v261025-6: user-message edit — pops an alert pre-filled with the user's
// text. On save, truncates the conversation from this message onward and
// re-sends (possibly edited) text. The conversation's messages array gets
// shortened, and a fresh AI placeholder is appended as part of _sendUserMessage.
- (void)chatCell:(ChatMessageCell *)cell didTapEditUserMessage:(Message *)message
{
    if (!message || !message.isUser) return;
    if (_composer.isStreaming) {
        [[Logger sharedLogger] warn:@"ChatVC edit-user ignored — still streaming"];
        return;
    }
    // Stash the message being edited + the conversation so the alert handler
    // can find them. We use a tag to distinguish edit alerts from others.
    UIAlertView *av = [[[UIAlertView alloc]
        initWithTitle:NSLocalizedString(@"编辑消息", nil)
              message:NSLocalizedString(@"修改后将以新消息发送（旧消息会被覆盖）。", nil)
             delegate:self
    cancelButtonTitle:NSLocalizedString(@"取消", nil)
    otherButtonTitles:NSLocalizedString(@"发送", nil), nil] autorelease];
    if ([av respondsToSelector:@selector(setAlertViewStyle:)]) {
        [av setAlertViewStyle:UIAlertViewStylePlainTextInput];
    }
    // Pre-fill the text field with the user's original text.
    if ([av respondsToSelector:@selector(textFieldAtIndex:)]) {
        // Note: textFieldAtIndex: is only valid AFTER the alert view has
        // been added to a window (i.e. after -show). Setting .text here is
        // a no-op; we use the delegate method didPresentAlertView: below
        // to pre-fill once the text field is actually available.
    }
    [av setTag:600];
    // Stash the message ID + original text via the synthesized setters
    // (which release the previous values). The alert handler resolves the
    // message by ID from the conversation's messages array.
    self.pendingEditMessageID = message.messageID;
    self.pendingEditOriginalText = message.content;
    [av show];
}

// v261025-6: variant pager — navigate to prev/next variant. The delegate
// (ChatViewController) updates the message's currentVariantIndex and tells
// the table to reload the affected row.
- (void)chatCell:(ChatMessageCell *)cell
   didTapVariantArrow:(Message *)message
              direction:(NSInteger)direction
{
    if (!message || !message.isAssistant) return;
    if (![message.variants isKindOfClass:[NSArray class]] ||
        [message.variants count] == 0) {
        return;
    }
    // total = variants.count + 1 (the +1 is the LIVE/current).
    // index: -1 = LIVE (the rightmost); 0..N-1 = saved variants.
    NSInteger total = (NSInteger)[message.variants count] + 1;
    // Current displayed position (0-based from left, LIVE = total-1).
    NSInteger currentPos = (message.currentVariantIndex < 0)
                            ? (total - 1)
                            : message.currentVariantIndex;
    NSInteger newPos = currentPos + direction;
    if (newPos < 0) newPos = 0;       // clamp at first variant
    if (newPos >= total) newPos = total - 1;  // clamp at last (live)
    // Convert back to currentVariantIndex: -1 = LIVE, else newPos.
    message.currentVariantIndex = (newPos == total - 1) ? -1 : newPos;
    // Invalidate the height cache for this message so the row re-sizes
    // (different variant might have different content length).
    [ChatMessageCell flushCaches];
    // Reload the affected row.
    NSInteger rowIdx = (NSInteger)[_conversation.messages indexOfObject:message];
    if (rowIdx != NSNotFound && rowIdx < (NSInteger)[_tableView numberOfRowsInSection:0]) {
        [_tableView beginUpdates];
        [_tableView reloadRowsAtIndexPaths:[NSArray arrayWithObject:
                                            [NSIndexPath indexPathForRow:rowIdx inSection:0]]
                        withRowAnimation:UITableViewRowAnimationNone];
        [_tableView endUpdates];
    }
    // Save the variant-index change to disk so it persists.
    [[ConversationStore sharedStore] saveConversation:_conversation];
}

- (void)chatCell:(ChatMessageCell *)cell didTapCopy:(Message *)message
{
    if (!message) return;
    // v261025-6: copy the DISPLAYED content (which may be a variant snapshot,
    // not the live content).
    NSString *toCopy = [Message displayedContentForMessage:message] ?: @"";
    [[UIPasteboard generalPasteboard] setString:toCopy];
}

#pragma mark - UIAlertViewDelegate (v261025-6 user-message edit)

// Pre-fill the alert's text field with the user's original message text
// once the alert has been presented (the text field is only accessible
// after -show lands the alert on screen).
- (void)didPresentAlertView:(UIAlertView *)alertView
{
    if (alertView.tag == 600 && _pendingEditOriginalText) {
        if ([alertView respondsToSelector:@selector(textFieldAtIndex:)]) {
            UITextField *tf = [alertView textFieldAtIndex:0];
            if ([tf isKindOfClass:[UITextField class]]) {
                tf.text = _pendingEditOriginalText;
            }
        }
    }
}

- (void)alertView:(UIAlertView *)alertView
clickedButtonAtIndex:(NSInteger)buttonIndex
{
    if (alertView.tag != 600) return;
    // buttonIndex 0 = 取消, 1 = 发送.
    if (buttonIndex != 1) {
        // Cancel — clear pending state.
        self.pendingEditMessageID = nil;
        self.pendingEditOriginalText = nil;
        return;
    }
    // Send — read the text field, find the message, truncate from it, re-send.
    NSString *editedText = nil;
    if ([alertView respondsToSelector:@selector(textFieldAtIndex:)]) {
        UITextField *tf = [alertView textFieldAtIndex:0];
        if ([tf isKindOfClass:[UITextField class]]) {
            editedText = [tf.text stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
    }
    if (!editedText || editedText.length == 0) {
        // Empty edit — treat as cancel.
        self.pendingEditMessageID = nil;
        self.pendingEditOriginalText = nil;
        return;
    }
    // Find the message by ID.
    Message *targetMsg = nil;
    NSInteger targetIdx = NSNotFound;
    for (NSInteger i = 0; i < (NSInteger)[_conversation.messages count]; i++) {
        Message *m = [_conversation.messages objectAtIndex:i];
        if ([m isKindOfClass:[Message class]] &&
            [m.messageID isEqualToString:_pendingEditMessageID]) {
            targetMsg = m;
            targetIdx = i;
            break;
        }
    }
    if (!targetMsg || targetIdx == NSNotFound) {
        // Message no longer exists — clear state and bail.
        self.pendingEditMessageID = nil;
        self.pendingEditOriginalText = nil;
        return;
    }
    // v261204: 截断前先拷出 images —— 下方 removeAllObjects 会释放 targetMsg
    // （若其仅被 messages 数组持有），之后读 targetMsg.images 就是 use-after-free，
    // 靠可见 cell 偶然 retain 才没崩。copy 一份 autorelease 快照，安全。
    NSArray *editImages = targetMsg.images ? [[targetMsg.images copy] autorelease] : nil;
    // Preserve image-gen mode ONLY if the reply after this user message was a
    // generated image (capture before removeAllObjects releases targetMsg/next).
    BOOL editWasImageGen = NO;
    if (targetIdx + 1 < (NSInteger)[_conversation.messages count]) {
        Message *nextMsg = [_conversation.messages objectAtIndex:(NSUInteger)(targetIdx + 1)];
        editWasImageGen = [nextMsg isImageGenResult];
    }
    NSString *safeEditedText = [editedText copy];
    // Truncate the conversation from targetIdx onward (drop the user msg + AI
    // reply + everything after).
    NSMutableArray *kept = [NSMutableArray array];
    for (NSInteger i = 0; i < targetIdx; i++) {
        [kept addObject:[_conversation.messages objectAtIndex:i]];
    }
    // Replace the messages array.
    [_conversation.messages removeAllObjects];
    for (Message *m in kept) {
        [_conversation.messages addObject:m];
    }
    // Save the truncated state to disk so the old AI reply isn't resurrected
    // on next launch.
    [[ConversationStore sharedStore] saveConversation:_conversation];
    // Re-send the edited text as a fresh user message + AI placeholder.
    [self _sendUserMessage:safeEditedText
                   images:editImages
             deepThinking:[ComposerView deepThinkingEnabled]
               webSearch:[ComposerView webSearchEnabled]
                 imageGen:editWasImageGen];
    [safeEditedText release];
    // Clear pending state.
    self.pendingEditMessageID = nil;
    self.pendingEditOriginalText = nil;
}

#pragma mark - Keyboard

- (void)_keyboardWillShow:(NSNotification *)note
{
    NSValue *frameVal = [[note userInfo] objectForKey:UIKeyboardFrameEndUserInfoKey];
    CGRect kbRect = [frameVal CGRectValue];
    kbRect = [self.view convertRect:kbRect fromView:nil];
    CGFloat kbH = kbRect.size.height;
    self.lastKeyboardHeight = kbH;
    // v261204-2-FIX2: 键盘弹起 → 隐藏空态引导，杜绝残影透出。
    self.keyboardVisible = YES;
    [self _updateEmptyPlaceholder];
    // v261025-1: account for the search-status banner — with the banner
    // visible the old math dropped it behind the keyboard.
    // v261204: 用常量高度，绝不从可能被写 0 的 frame 读回（塌缩 bug 根因）。
    CGFloat statusH = _searchStatusView.hidden ? 0 : kSearchStatusHeight;

    [UIView animateWithDuration:0.25 animations:^{
        _composer.frame = CGRectMake(0,
                                     self.view.bounds.size.height - kbH - _composer.bounds.size.height,
                                     self.view.bounds.size.width,
                                     _composer.bounds.size.height);
        CGRect f = _tableView.frame;
        f.size.height = self.view.bounds.size.height - kbH - _composer.bounds.size.height - statusH;
        _tableView.frame = f;
        CGRect sf = _searchStatusView.frame;
        sf.origin.y = self.view.bounds.size.height - kbH - _composer.bounds.size.height - statusH;
        _searchStatusView.frame = sf;
        [self _layoutScrollToBottomButton];
    }];
    [self _scrollToBottomAnimated:YES];
}

- (void)_keyboardWillHide:(NSNotification *)note
{
    // v261103-21 bug fix: 重置 lastKeyboardHeight，否则下次 _adjustForComposerHeight
    // 会用旧值（键盘已收起但 kbH 还是之前的高度）。
    self.lastKeyboardHeight = 0;
    // v261204-2-FIX2: 键盘收起 → 空态时恢复引导。
    self.keyboardVisible = NO;
    [self _updateEmptyPlaceholder];
    // v261025-1: keep the status banner above the composer on hide too.
    // v261204: 用常量高度，绝不从可能被写 0 的 frame 读回（塌缩 bug 根因）。
    CGFloat statusH = _searchStatusView.hidden ? 0 : kSearchStatusHeight;
    [UIView animateWithDuration:0.25 animations:^{
        _composer.frame = CGRectMake(0,
                                     self.view.bounds.size.height - _composer.bounds.size.height,
                                     self.view.bounds.size.width,
                                     _composer.bounds.size.height);
        CGRect f = _tableView.frame;
        f.size.height = self.view.bounds.size.height - _composer.bounds.size.height - statusH;
        _tableView.frame = f;
        CGRect sf = _searchStatusView.frame;
        sf.origin.y = self.view.bounds.size.height - _composer.bounds.size.height - statusH;
        _searchStatusView.frame = sf;
        [self _layoutScrollToBottomButton];
    }];
}

@end
