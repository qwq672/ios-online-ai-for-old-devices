//
//  HistoryViewController.m
//  iOS6AIChat
//
//  v261217: 2011 概念稿 —— 历史记录 = 木架 + 象牙纸索引卡。
//  保留原有数据逻辑：搜索过滤、滑动/编辑删除、新建对话、管理入口。
//

#import "HistoryViewController.h"
#import "ConversationStore.h"
#import "iOS6Theme.h"
#import "ChatViewController.h"
#import "ManagementViewController.h"
#import "Logger.h"
#import <QuartzCore/QuartzCore.h>

static NSString *const kCellReuseID = @"HistoryCell";

// v261219-UI: 摘要预处理 —— 去掉 Markdown 语法，只留纯文本。
// 摘要场景只需要「这聊了什么」的可读预览，不需要格式标记。
// 手动逐字符处理，避免 NSRegularExpression 在 iOS 5 上的开销与兼容问题。
static NSString *HistoryStripMarkdown(NSString *raw)
{
    if (raw.length == 0) return raw;
    NSMutableString *s = [NSMutableString stringWithString:raw];
    // 图片 ![](alt) 整体移除；链接 [text](url) 保留 text
    NSRange r;
    while ((r = [s rangeOfString:@"!["]).location != NSNotFound) {
        NSRange close = [s rangeOfString:@")" options:0
                                   range:NSMakeRange(r.location, s.length - r.location)];
        if (close.location == NSNotFound) break;
        [s replaceCharactersInRange:NSMakeRange(r.location,
             close.location + 1 - r.location) withString:@""];
    }
    while ((r = [s rangeOfString:@"]("]).location != NSNotFound) {
        // 找到对应 '['，把 [text](url) 换成 text
        NSRange open = [s rangeOfString:@"[" options:NSBackwardsSearch
                                  range:NSMakeRange(0, r.location)];
        NSRange close = [s rangeOfString:@")" options:0
                                   range:NSMakeRange(r.location, s.length - r.location)];
        if (open.location == NSNotFound || close.location == NSNotFound) break;
        NSString *text = [s substringWithRange:
            NSMakeRange(open.location + 1, r.location - open.location - 1)];
        [s replaceCharactersInRange:NSMakeRange(open.location,
             close.location + 1 - open.location) withString:text];
    }
    // 行首标记：# 标题、-/* 列表、> 引用
    NSArray *lines = [s componentsSeparatedByString:@"\n"];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:lines.count];
    for (NSString *line in lines) {
        NSString *t = [line stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceCharacterSet]];
        while (t.length > 0 &&
               ([t hasPrefix:@"#"] || [t hasPrefix:@">"])) {
            t = [[t substringFromIndex:1] stringByTrimmingCharactersInSet:
                 [NSCharacterSet whitespaceCharacterSet]];
        }
        if (t.length > 1 &&
            ([t hasPrefix:@"- "] || [t hasPrefix:@"* "] || [t hasPrefix:@"+ "])) {
            t = [t substringFromIndex:2];
        }
        if (t.length > 0) [out addObject:t];
    }
    s = [NSMutableString stringWithString:[out componentsJoinedByString:@" "]];
    // 行内标记：**粗体** *斜体* `代码` ~~删除线~~ → 直接删符号
    [s replaceOccurrencesOfString:@"**" withString:@"" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"~~" withString:@"" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"`"  withString:@"" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"*"  withString:@"" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\n" withString:@" " options:0 range:NSMakeRange(0, s.length)];
    return [s stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - Classic shelf palette

static UIColor *HistoryInkColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.227f green:0.200f blue:0.157f alpha:1.0f]; // #3A3328
    return c;
}
static UIColor *HistorySubInkColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.420f green:0.384f blue:0.322f alpha:1.0f]; // #6B6252
    return c;
}
static UIColor *HistoryDateColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.580f green:0.533f blue:0.435f alpha:1.0f]; // #94886F
    return c;
}
static UIColor *HistoryCardBorderColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.788f green:0.741f blue:0.627f alpha:1.0f]; // #C9BDA0
    return c;
}
static UIColor *HistoryPaperColorA(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:1.0f green:0.996f blue:0.965f alpha:1.0f]; // #FFFEF6
    return c;
}
static UIColor *HistoryPaperColorB(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.945f green:0.918f blue:0.847f alpha:1.0f]; // #F1EAD8
    return c;
}
static UIColor *HistoryFieldBorderColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.659f green:0.580f blue:0.447f alpha:1.0f]; // #A89472
    return c;
}
static UIColor *HistoryPlankColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.353f green:0.235f blue:0.133f alpha:1.0f];
    return c;
}
// v261217：书架语义色 —— 红封蜡书签=置顶，蓝玻璃竖边=当前对话。
static UIColor *HistorySealRedColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.690f green:0.227f blue:0.180f alpha:1.0f]; // #B03A2E
    return c;
}
static UIColor *HistoryBlueEdgeColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.247f green:0.561f blue:0.878f alpha:1.0f]; // #3F8FE0
    return c;
}
static UIColor *HistoryCurrentPaperColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:1.0f green:0.996f blue:0.965f alpha:1.0f]; // #FFFEF6
    return c;
}

// 木架背景：竖向深木渐变 + 细木纹 + 固定竖板缝。
@interface HistoryWoodBackgroundView : UIView
@end
@implementation HistoryWoodBackgroundView
- (BOOL)opaque { return YES; }
- (void)drawRect:(CGRect)rect
{
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGRect b = self.bounds;
    [iOS6Theme drawLinearGradientInRect:b
                                context:ctx
                               topColor:[iOS6Theme colorWithHex:@"#6B4A2F"]
                            bottomColor:[iOS6Theme colorWithHex:@"#3C2716"]];
    // 细木纹
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:0.0f alpha:0.08f].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    for (CGFloat x = 4.0f; x < b.size.width; x += 10.0f) {
        CGContextMoveToPoint(ctx, x, 0.0f);
        CGContextAddLineToPoint(ctx, x, b.size.height);
    }
    CGContextStrokePath(ctx);
    // 板缝
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:0.0f alpha:0.22f].CGColor);
    for (CGFloat x = 42.0f; x < b.size.width; x += 44.0f) {
        CGContextMoveToPoint(ctx, x, 0.0f);
        CGContextAddLineToPoint(ctx, x, b.size.height);
    }
    CGContextStrokePath(ctx);
}
@end

@interface HistoryViewController () {
    NSString *_searchText;
    UITextField *_searchField;
    UIView *_woodBg;
    NSArray *_displayedCache;   // v261217-PERF: 搜索过滤结果缓存
}
- (void)_pinTapped:(UIButton *)sender;
- (void)_invalidateDisplayedCache;
@end

// v261217-PERF: 静态日期格式化器（NSDateFormatter 初始化很贵，原实现每行 new 一个）。
static NSDateFormatter *HistoryDateFormatter(void)
{
    static NSDateFormatter *df = nil;
    if (!df) {
        df = [[NSDateFormatter alloc] init];
        [df setDateFormat:@"yyyy-MM-dd HH:mm"];
    }
    return df;
}

@implementation HistoryViewController

@synthesize tableView=_tableView, editButton=_editButton;

- (id)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil
{
    if (self = [super initWithNibName:nibNameOrNil bundle:nibBundleOrNil]) {
        self.title = NSLocalizedString(@"历史记录", nil);
    }
    return self;
}

- (BOOL)_usesClassicShelfStyle
{
    return !IsIOS7OrLater();
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    [[Logger sharedLogger] info:@"HistoryViewController viewDidLoad"];
    BOOL classic = [self _usesClassicShelfStyle];

    CGRect frame = self.view.bounds;
    if (frame.size.width < 100 || frame.size.height < 100) {
        frame = [[UIScreen mainScreen] bounds];
    }

    if (classic) {
        self.view.backgroundColor = [iOS6Theme colorWithHex:@"#3C2716"];
        _woodBg = [[HistoryWoodBackgroundView alloc] initWithFrame:frame];
        _woodBg.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                    UIViewAutoresizingFlexibleHeight);
        _woodBg.userInteractionEnabled = NO;
        _woodBg.contentMode = UIViewContentModeRedraw;
        [self.view addSubview:_woodBg];
    } else {
        self.view.backgroundColor = [iOS6Theme pinstripeBackground];
    }

    _tableView = [[UITableView alloc] initWithFrame:frame
                                             style:(classic ? UITableViewStylePlain
                                                            : UITableViewStyleGrouped)];
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                   UIViewAutoresizingFlexibleHeight);
    _tableView.backgroundColor = [UIColor clearColor];
    _tableView.backgroundView = nil;
    _tableView.opaque = NO;
    if (classic) {
        _tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
        _tableView.rowHeight = 96.0f;
    }
    [self.view addSubview:_tableView];

    if (classic) {
        // 纸面搜索槽（替代系统 UISearchBar，和木架/索引卡同一套材质）
        CGFloat w = frame.size.width;
        if (w < 100.0f) w = 320.0f;
        UIView *wrap = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 48.0f)] autorelease];
        wrap.backgroundColor = [UIColor clearColor];
        _searchField = [[UITextField alloc] initWithFrame:CGRectMake(10, 8, w - 20, 32)];
        _searchField.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        _searchField.backgroundColor = [UIColor colorWithRed:0.965f green:0.941f blue:0.894f alpha:1.0f];
        _searchField.borderStyle = UITextBorderStyleNone;
        _searchField.layer.cornerRadius = 8.0f;
        _searchField.layer.borderWidth = 1.0f;
        _searchField.layer.borderColor = [HistoryFieldBorderColor() CGColor];
        _searchField.layer.masksToBounds = YES;
        _searchField.font = [UIFont systemFontOfSize:13.0f];
        _searchField.textColor = HistoryInkColor();
        _searchField.placeholder = NSLocalizedString(@"搜索索引卡…", nil);
        _searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
        _searchField.returnKeyType = UIReturnKeySearch;
        _searchField.autocorrectionType = UITextAutocorrectionTypeNo;
        _searchField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        _searchField.leftView = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 32)] autorelease];
        _searchField.leftViewMode = UITextFieldViewModeAlways;
        [_searchField addTarget:self
                         action:@selector(_searchEditingChanged:)
               forControlEvents:UIControlEventEditingChanged];
        [_searchField addTarget:self
                         action:@selector(_searchReturn:)
               forControlEvents:UIControlEventEditingDidEndOnExit];
        [wrap addSubview:_searchField];
        _tableView.tableHeaderView = wrap;
    } else {
        UISearchBar *searchBar = [[[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 44)] autorelease];
        searchBar.placeholder = NSLocalizedString(@"搜索对话", nil);
        searchBar.delegate = self;
        if ([iOS6Theme isDarkMode]) {
            searchBar.barStyle = UIBarStyleBlack;
            searchBar.tintColor = [iOS6Theme tintColor];
        } else {
            searchBar.barStyle = UIBarStyleDefault;
            searchBar.tintColor = [iOS6Theme tintColor];
        }
        _tableView.tableHeaderView = searchBar;
    }

    // 左上角保持 Drawer 注入的「菜单」按钮；只有没注入时才给 Edit。
    if (!self.navigationItem.leftBarButtonItem && !classic) {
        self.navigationItem.leftBarButtonItem = self.editButtonItem;
    }
    self.navigationItem.rightBarButtonItem = [[[UIBarButtonItem alloc]
                                                 initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                 target:self
                                                 action:@selector(startNewConversation)] autorelease];

    [self _installManagementFooter];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_themeChanged)
                                                 name:@"iOS6ThemeDidChangeNotification"
                                                   object:nil];
}

- (void)_installManagementFooter
{
    if (!_tableView) return;
    BOOL classic = [self _usesClassicShelfStyle];
    CGFloat footerH = 56.0f;
    UIView *footer = [[[UIView alloc] initWithFrame:CGRectMake(0, 0,
                                                                self.view.bounds.size.width,
                                                                footerH)] autorelease];
    footer.backgroundColor = [UIColor clearColor];

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectMake(12, 6, self.view.bounds.size.width - 24, footerH - 12);
    btn.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    if (classic) {
        btn.backgroundColor = [UIColor colorWithRed:0.965f green:0.941f blue:0.894f alpha:1.0f];
        btn.layer.cornerRadius = 7.0f;
        btn.layer.borderWidth = 1.0f;
        btn.layer.borderColor = [HistoryCardBorderColor() CGColor];
        btn.layer.masksToBounds = YES;
        [btn setTitleColor:HistoryInkColor() forState:UIControlStateNormal];
    } else {
        btn.backgroundColor = [iOS6Theme bubbleAssistantColor];
        btn.layer.cornerRadius = 8.0f;
        btn.layer.masksToBounds = YES;
        [btn setTitleColor:[iOS6Theme textColor] forState:UIControlStateNormal];
    }
    [btn setTitle:NSLocalizedString(@"管理", nil)
         forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    [btn addTarget:self action:@selector(_openManagement)
      forControlEvents:UIControlEventTouchUpInside];
    [footer addSubview:btn];
    _tableView.tableFooterView = footer;
}

- (void)_openManagement
{
    ManagementViewController *mvc = [[[ManagementViewController alloc] initWithNibName:nil bundle:nil] autorelease];
    [self.navigationController pushViewController:mvc animated:YES];
}

- (void)_invalidateDisplayedCache
{
    [_displayedCache release];
    _displayedCache = nil;
}

- (NSArray *)_displayedConversations
{
    NSArray *all = [ConversationStore sharedStore].conversations;
    if (!(_searchText && _searchText.length > 0)) return all;
    if (_displayedCache) return _displayedCache;
    NSMutableArray *filtered = [NSMutableArray array];
    for (Conversation *conv in all) {
        if ([conv.displayTitle rangeOfString:_searchText options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [filtered addObject:conv];
        }
    }
    _displayedCache = [filtered copy];
    return _displayedCache;
}

- (void)_themeChanged
{
    [self _invalidateDisplayedCache];
    BOOL classic = [self _usesClassicShelfStyle];
    if (classic) {
        _tableView.backgroundColor = [UIColor clearColor];
        _tableView.backgroundView = nil;
        [_tableView reloadData];
        [self _installManagementFooter];
        return;
    }
    self.view.backgroundColor = [iOS6Theme pinstripeBackground];
    _tableView.backgroundColor = [UIColor clearColor];
    _tableView.backgroundView = nil;
    [_tableView reloadData];
    [self _installManagementFooter];
    UISearchBar *sb = (UISearchBar *)_tableView.tableHeaderView;
    if ([sb isKindOfClass:[UISearchBar class]]) {
        if ([iOS6Theme isDarkMode]) {
            sb.barStyle = UIBarStyleBlack;
        } else {
            sb.barStyle = UIBarStyleDefault;
        }
        sb.tintColor = [iOS6Theme tintColor];
    }
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self _invalidateDisplayedCache];
    [[Logger sharedLogger] info:@"HistoryVC viewWillAppear"];
    if (![self _usesClassicShelfStyle]) {
        self.view.backgroundColor = [iOS6Theme pinstripeBackground];
    }
    if (_tableView) {
        _tableView.backgroundColor = [UIColor clearColor];
        _tableView.backgroundView = nil;
        [self _installManagementFooter];
        [_tableView reloadData];
    }
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    NSUInteger n = [[ConversationStore sharedStore].conversations count];
    [[Logger sharedLogger] info:[NSString stringWithFormat:@"HistoryVC viewDidAppear — %lu conversations", (unsigned long)n]];
}

#pragma mark - New chat

- (void)startNewConversation
{
    [[Logger sharedLogger] info:@"HistoryVC startNewConversation → pop to chat root"];
    UINavigationController *nav = self.navigationController;
    if (!nav || [nav.viewControllers count] == 0) return;
    UIViewController *root = [nav.viewControllers objectAtIndex:0];
    [nav popToRootViewControllerAnimated:YES];
    if ([root isKindOfClass:[ChatViewController class]]) {
        [(ChatViewController *)root startNewConversation];
    }
}

#pragma mark - Search

- (void)_searchEditingChanged:(UITextField *)tf
{
    [_searchText release];
    _searchText = [tf.text copy];
    [self _invalidateDisplayedCache];
    [_tableView reloadData];
}

- (void)_searchReturn:(UITextField *)tf
{
    [tf resignFirstResponder];
}

// v261217: 书架红封蜡书签 —— 点击切换置顶（置顶会话排到书架最前）。
- (void)_pinTapped:(UIButton *)sender
{
    NSInteger row = sender.tag - 1000;
    Conversation *c = [self _conversationAtRow:row];
    if (!c) return;
    c.pinned = !c.pinned;
    [[ConversationStore sharedStore] saveConversation:c];
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"HistoryVC %@ conversation %@", c.pinned ? @"pin" : @"unpin",
        c.conversationID ?: @"?"]];
    [self _invalidateDisplayedCache];
    [_tableView reloadData];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText
{
    [_searchText release];
    _searchText = [searchText copy];
    [self _invalidateDisplayedCache];
    [_tableView reloadData];
}

- (void)searchBarSearchBarButtonClicked:(UISearchBar *)searchBar
{
    [searchBar resignFirstResponder];
}

#pragma mark - Classic card geometry (v261217: 空摘要紧凑 / 日期右对齐 / 限宽)

static CGFloat const kHistoryRowPadTop    = 3.0f;
static CGFloat const kHistoryCardGap      = 6.0f;
static CGFloat const kHistoryPlankH       = 8.0f;
static CGFloat const kHistoryCardHCompact = 46.0f;   // 无摘要
static CGFloat const kHistoryCardHFull    = 78.0f;   // 有摘要（2 行）

- (BOOL)_hasSnippetForConversation:(Conversation *)c
{
    if (!c || !c.lastMessage) return NO;
    NSString *raw = c.lastMessage.content ?: @"";
    // 只看是否存在非空白内容，避免在 heightForRow 里做整串替换。
    return [raw stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]].length > 0;
}

- (CGFloat)_cardWidthForTableWidth:(CGFloat)tableW
{
    CGFloat w = tableW - 20.0f;
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad && w > 640.0f) {
        w = 640.0f;   // iPad 横屏：索引卡限宽居中，避免全宽大空卡
    }
    if (w < 40.0f) w = 40.0f;
    return w;
}

#pragma mark - Table data source

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)[[self _displayedConversations] count];
}

- (Conversation *)_conversationAtRow:(NSInteger)row
{
    NSArray *list = [self _displayedConversations];
    if (row < 0 || row >= (NSInteger)[list count]) return nil;
    return [list objectAtIndex:row];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
              cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    BOOL classic = [self _usesClassicShelfStyle];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellReuseID];
    if (!cell) {
        cell = [[[UITableViewCell alloc] initWithStyle:(classic ? UITableViewCellStyleDefault
                                                                 : UITableViewCellStyleSubtitle)
                                       reuseIdentifier:kCellReuseID] autorelease];
        if (!classic) cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }

    Conversation *c = [self _conversationAtRow:indexPath.row];
    NSString *dateStr = c ? [HistoryDateFormatter() stringFromDate:c.updatedAt] : @"";

    if (classic) {
        cell.backgroundColor = [UIColor clearColor];
        cell.contentView.backgroundColor = [UIColor clearColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.hidden = YES;
        cell.detailTextLabel.hidden = YES;

        CGFloat cellW = tableView.bounds.size.width;
        if (cellW < 100.0f) cellW = self.view.bounds.size.width;
        if (cellW < 100.0f) cellW = 320.0f;
        CGFloat cardW = [self _cardWidthForTableWidth:cellW];
        CGFloat cardX = floorf((cellW - cardW) / 2.0f);
        BOOL hasSnip = [self _hasSnippetForConversation:c];
        CGFloat cardH = hasSnip ? kHistoryCardHFull : kHistoryCardHCompact;

        UIView *card = [cell.contentView viewWithTag:9201];
        if (!card) {
            card = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
            card.tag = 9201;
            card.layer.cornerRadius = 5.0f;
            card.layer.borderWidth = 1.0f;
            card.layer.borderColor = [HistoryCardBorderColor() CGColor];
            card.layer.masksToBounds = YES;
            [cell.contentView addSubview:card];

            UILabel *title = [[[UILabel alloc] initWithFrame:CGRectZero] autorelease];
            title.tag = 9202;
            title.backgroundColor = [UIColor clearColor];
            title.font = [UIFont boldSystemFontOfSize:14.0f];
            title.textColor = HistoryInkColor();
            title.lineBreakMode = NSLineBreakByTruncatingTail;
            [card addSubview:title];

            UILabel *snip = [[[UILabel alloc] initWithFrame:CGRectZero] autorelease];
            snip.tag = 9203;
            snip.backgroundColor = [UIColor clearColor];
            snip.font = [UIFont systemFontOfSize:10.5f];
            snip.textColor = HistorySubInkColor();
            snip.numberOfLines = 2;
            [card addSubview:snip];

            UILabel *date = [[[UILabel alloc] initWithFrame:CGRectZero] autorelease];
            date.tag = 9204;
            date.backgroundColor = [UIColor clearColor];
            date.font = [UIFont systemFontOfSize:9.5f];
            date.textColor = HistoryDateColor();
            date.textAlignment = NSTextAlignmentRight;
            [card addSubview:date];

            UIView *plank = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
            plank.tag = 9206;
            plank.backgroundColor = HistoryPlankColor();
            [cell.contentView addSubview:plank];

            // 木架上的卡槽阴影线（搁板顶缘一条浅色高光）
            UIView *plankHi = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
            plankHi.tag = 9207;
            plankHi.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.14f];
            [cell.contentView addSubview:plankHi];

            // 蓝玻璃竖边（当前对话）—— 放在 card 内，随圆角裁切
            UIView *blueEdge = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
            blueEdge.tag = 9209;
            blueEdge.backgroundColor = HistoryBlueEdgeColor();
            blueEdge.hidden = YES;
            [card addSubview:blueEdge];

            // 红封蜡书签（置顶）
            UIView *bookmark = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
            bookmark.tag = 9208;
            bookmark.backgroundColor = [UIColor clearColor];
            bookmark.layer.cornerRadius = 3.0f;
            bookmark.layer.borderWidth = 1.0f;
            bookmark.layer.borderColor = [HistorySealRedColor() CGColor];
            bookmark.userInteractionEnabled = NO;
            [cell.contentView addSubview:bookmark];
            UIView *sealDot = [[[UIView alloc] initWithFrame:CGRectZero] autorelease];
            sealDot.tag = 9209;
            sealDot.backgroundColor = HistorySealRedColor();
            sealDot.layer.cornerRadius = 3.5f;
            [bookmark addSubview:sealDot];

            // 书签点击区（置顶/取消置顶）
            UIButton *pinBtn = [UIButton buttonWithType:UIButtonTypeCustom];
            pinBtn.tag = 9210;
            pinBtn.backgroundColor = [UIColor clearColor];
            pinBtn.frame = CGRectZero;
            [pinBtn addTarget:self action:@selector(_pinTapped:)
             forControlEvents:UIControlEventTouchUpInside];
            [cell.contentView addSubview:pinBtn];
        }
        UIView *oldPlank = [cell.contentView viewWithTag:9205];
        if (oldPlank) [oldPlank removeFromSuperview];

        NSString *curID = [[NSUserDefaults standardUserDefaults]
                           objectForKey:ChatViewControllerCurrentConversationIDKey];
        BOOL isCurrent = (c && c.conversationID && curID.length > 0 &&
                          [c.conversationID isEqualToString:curID]);
        BOOL pinned = c ? c.pinned : NO;

        // 当前对话：卡片"抽出"一点（上移 + 变宽 + 阴影 + 蓝玻璃竖边）
        CGFloat drawX = cardX, drawY = kHistoryRowPadTop, drawW = cardW;
        if (isCurrent) {
            drawX = MAX(4.0f, cardX - 2.0f);
            drawY = MAX(1.0f, kHistoryRowPadTop - 2.0f);
            drawW = cardW + 4.0f;
        }
        card.frame = CGRectMake(drawX, drawY, drawW, cardH);
        card.backgroundColor = isCurrent ? HistoryCurrentPaperColor()
            : ((indexPath.row % 2 == 0) ? HistoryPaperColorA() : HistoryPaperColorB());
        if (isCurrent) {
            card.layer.shadowColor = [UIColor blackColor].CGColor;
            card.layer.shadowOpacity = 0.35f;
            card.layer.shadowRadius = 3.0f;
            card.layer.shadowOffset = CGSizeMake(0.0f, 2.0f);
            card.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:card.bounds
                                                               cornerRadius:5.0f].CGPath;
        } else {
            card.layer.shadowOpacity = 0.0f;
            card.layer.shadowPath = NULL;
        }
        UILabel *title = (UILabel *)[card viewWithTag:9202];
        UILabel *snip = (UILabel *)[card viewWithTag:9203];
        UILabel *date = (UILabel *)[card viewWithTag:9204];
        UIView *blueEdge = [card viewWithTag:9209];
        UIView *plank = [cell.contentView viewWithTag:9206];
        UIView *plankHi = [cell.contentView viewWithTag:9207];
        UIView *bookmark = [cell.contentView viewWithTag:9208];
        UIButton *pinBtn = (UIButton *)[cell.contentView viewWithTag:9210];
        CGFloat dateW = 86.0f;
        title.frame = CGRectMake(14.0f, 8.0f, MAX(40.0f, drawW - 14.0f - 10.0f - dateW - 28.0f), 18.0f);
        date.frame = CGRectMake(drawW - 10.0f - dateW - 22.0f, 9.0f, dateW, 14.0f);
        if (hasSnip) {
            snip.hidden = NO;
            snip.frame = CGRectMake(14.0f, 28.0f, drawW - 24.0f, 34.0f);
        } else {
            snip.hidden = YES;
            snip.frame = CGRectZero;
        }
        blueEdge.hidden = !isCurrent;
        blueEdge.frame = CGRectMake(0.0f, 0.0f, 4.0f, cardH);

        // 书签：置顶时实心红封蜡 + 顶部圆点；未置顶时仅显示淡描边提示可点
        CGFloat bmX = drawX + drawW - 10.0f - 16.0f;
        bookmark.hidden = NO;
        bookmark.frame = CGRectMake(bmX, drawY + 7.0f, 16.0f, 20.0f);
        bookmark.backgroundColor = pinned ? HistorySealRedColor() : [UIColor clearColor];
        bookmark.layer.borderColor = [HistorySealRedColor() CGColor];
        bookmark.layer.borderWidth = pinned ? 0.0f : 1.0f;
        bookmark.alpha = pinned ? 1.0f : 0.35f;
        UIView *sealDot = [bookmark viewWithTag:9209];
        sealDot.hidden = !pinned;
        sealDot.frame = CGRectMake(4.0f, 3.0f, 8.0f, 8.0f);
        pinBtn.frame = CGRectMake(bmX - 6.0f, drawY + 2.0f, 32.0f, 32.0f);
        pinBtn.tag = 1000 + indexPath.row;

        CGFloat plankY = drawY + cardH + kHistoryCardGap;
        plank.frame = CGRectMake(drawX, plankY, drawW, kHistoryPlankH);
        plankHi.frame = CGRectMake(drawX, plankY, drawW, 1.0f);

        title.text = c ? [c displayTitle] : @"";
        // v261219-UI: 摘要去 Markdown 语法（曾经直接把 **粗体** 等原始
        // 标记带进列表预览）。HistoryStripMarkdown 内部已做换行归并。
        NSString *rawSnip = c.lastMessage ? [c.lastMessage content] : @"";
        rawSnip = HistoryStripMarkdown(rawSnip);
        snip.text = hasSnip ? rawSnip : @"";
        date.text = dateStr;
        return cell;
    }

    // iOS7+ flat list
    cell.backgroundColor = [iOS6Theme bubbleAssistantColor];
    cell.textLabel.hidden = NO;
    cell.detailTextLabel.hidden = NO;
    cell.textLabel.textColor = [iOS6Theme textColor];
    cell.textLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:16]];
    cell.detailTextLabel.textColor = [iOS6Theme secondaryTextColor];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:12]];
    if (!c) return cell;
    cell.textLabel.text = [c displayTitle];
    cell.detailTextLabel.text = dateStr;
    return cell;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (![self _usesClassicShelfStyle]) return 44.0f;
    Conversation *c = [self _conversationAtRow:indexPath.row];
    CGFloat cardH = [self _hasSnippetForConversation:c]
        ? kHistoryCardHFull : kHistoryCardHCompact;
    return kHistoryRowPadTop + cardH + kHistoryCardGap + kHistoryPlankH + 6.0f;
}

- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section
{
    if ([self _usesClassicShelfStyle]) return nil;
    NSInteger n = [[ConversationStore sharedStore].conversations count];
    if (n == 0) return NSLocalizedString(@"暂无历史会话", nil);
    return [NSString stringWithFormat:NSLocalizedString(@"共 %d 个会话", nil), (int)n];
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section
{
    if ([self _usesClassicShelfStyle]) return nil;
    NSString *title = [self tableView:tableView titleForHeaderInSection:section];
    if (!title || title.length == 0) return nil;
    UIView *header = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 30)] autorelease];
    header.backgroundColor = [UIColor clearColor];
    UILabel *label = [[[UILabel alloc] initWithFrame:CGRectMake(16, 8, tableView.bounds.size.width - 32, 20)] autorelease];
    label.text = title;
    label.font = [UIFont boldSystemFontOfSize:[iOS6Theme fontPointSizeForBase:13]];
    label.textColor = [iOS6Theme secondaryTextColor];
    label.backgroundColor = [UIColor clearColor];
    [header addSubview:label];
    return header;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section
{
    if ([self _usesClassicShelfStyle]) return 0.01f;
    return 30.0f;
}

#pragma mark - Table delegate

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    Conversation *c = [self _conversationAtRow:indexPath.row];
    if (!c) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        return;
    }
    [[Logger sharedLogger] info:[NSString stringWithFormat:@"HistoryVC didSelect row=%ld conv=%@",
                                  (long)indexPath.row, c.conversationID ?: @"?"]];
    ChatViewController *chat = [[[ChatViewController alloc] initWithNibName:nil bundle:nil] autorelease];
    UINavigationController *nav = self.navigationController;
    if (!chat || !nav) {
        [[Logger sharedLogger] error:@"HistoryVC didSelect — chat or nav nil"];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        return;
    }
    [nav pushViewController:chat animated:YES];
    [chat loadConversation:c];
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [[Logger sharedLogger] info:@"HistoryVC didSelect — push+load OK"];
}

- (void)tableView:(UITableView *)tableView
commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
forRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        Conversation *c = [self _conversationAtRow:indexPath.row];
        if (!c) return;
        [[ConversationStore sharedStore] deleteConversationWithID:c.conversationID];
        [self _invalidateDisplayedCache];
        [_tableView reloadData];
        [[Logger sharedLogger] info:[NSString stringWithFormat:@"Deleted conversation %@", c.conversationID]];
    }
}

- (void)dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_tableView release];
    [_editButton release];
    [_searchText release];
    [_searchField release];
    [_woodBg release];
    [_displayedCache release];
    [super dealloc];
}

@end
