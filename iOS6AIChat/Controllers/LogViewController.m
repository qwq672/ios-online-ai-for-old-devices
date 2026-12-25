//
//  LogViewController.m
//  iOS6AIChat
//
//  v261024-15: scrollable in-app log viewer + on/off toggle + clear button.
//    Listens for iOS6LoggerDidWriteNotification so the view live-updates
//    as new log lines come in (this is the most useful when reproducing
//    a crash — watch the last few lines just before the app died).
//

#import "LogViewController.h"
#import "iOS6Theme.h"
#import "Logger.h"
#import "DiagConfig.h"      // v261213-DIAG: 诊断开关（默认全关）

@interface LogViewController ()
@property (nonatomic, retain) UITextView *logView;
@end

@implementation LogViewController

@synthesize tableView=_tableView, logView=_logView;

- (id)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil
{
    if (self = [super initWithNibName:nibNameOrNil bundle:nibBundleOrNil]) {
        self.title = NSLocalizedString(@"日志", nil);
    }
    return self;
}

- (void)dealloc
{
    // v261206-FIX (13.32 崩溃根治)：_logDidWrite 用 performSelector:afterDelay:
    // 调度 _reloadLog，而 afterDelay 不 retain target。VC 被 pop 释放后，runloop
    // 里仍挂着指向已释放 self 的延迟调用 → 0.4s 后触发野指针 → SIGSEGV（真机
    // 崩溃栈：-[LogViewController _logDidWrite] + 148）。dealloc 里必须撤销
    // 挂起的延迟调用，光 removeObserver 不够 —— 通知可能已在分发队列里。
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                            selector:@selector(_reloadLog)
                                              object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_tableView release];
    [_logView release];
    [super dealloc];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    CGRect frame = self.view.bounds;
    _tableView = [[UITableView alloc] initWithFrame:frame style:UITableViewStyleGrouped];
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.autoresizingMask = (UIViewAutoresizingFlexibleWidth |
                                    UIViewAutoresizingFlexibleHeight);
    _tableView.backgroundColor = [UIColor clearColor];
    _tableView.backgroundView = nil;
    _tableView.opaque = NO;
    [self.view addSubview:_tableView];
    [self _applyPageBackground];

    // Live-refresh on new log writes.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_logDidWrite)
                                                 name:iOS6LoggerDidWriteNotification
                                                   object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_themeChanged)
                                                 name:@"iOS6ThemeDidChangeNotification"
                                                   object:nil];
}

- (void)_applyPageBackground
{
    if ([iOS6Theme isClassic2011UI]) {
        self.view.backgroundColor = [iOS6Theme classicLeatherBackgroundColor];
        _tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
        _tableView.separatorColor = [UIColor clearColor];
    } else {
        self.view.backgroundColor = [iOS6Theme pinstripeBackground];
        _tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    }
    _tableView.backgroundColor = [UIColor clearColor];
    _tableView.backgroundView = nil;
    _tableView.opaque = NO;
    if (_logView) {
        BOOL classic = [iOS6Theme isClassic2011UI];
        _logView.backgroundColor = classic ? [iOS6Theme codeTerminalBgColor]
                                           : [iOS6Theme codeBackgroundColor];
        _logView.textColor = classic ? [iOS6Theme codeTerminalTextColor]
                                     : [iOS6Theme textColor];
    }
}

- (void)_themeChanged
{
    [self _applyPageBackground];
    [_tableView reloadData];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self _applyPageBackground];
    [_tableView reloadData];
}

- (void)_logDidWrite
{
    // v261206-FIX (13.32 双保险)：VC 已不在视图层级（被 pop / 释放中）时不再
    // 调度刷新，配合 dealloc 里的 cancelPreviousPerformRequests 彻底消除
    // afterDelay 打到野指针 self 的窗口。
    if (!self.isViewLoaded || self.view.window == nil) return;
    // Reload — but throttle to avoid spamming the main thread during
    // heavy logging bursts (e.g. SSE streaming chunks fire many writes).
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                            selector:@selector(_reloadLog)
                                              object:nil];
    [self performSelector:@selector(_reloadLog) withObject:nil afterDelay:0.4];
}

- (void)_reloadLog
{
    NSString *text = [[Logger sharedLogger] readAllLog];
    // Cap at last 20KB so UITextView layout stays cheap on single-core A4.
    if (text.length > 20000) {
        text = [NSString stringWithFormat:@"%@…\n(truncated — full log: %@)",
                [text substringFromIndex:text.length - 20000],
                [[Logger sharedLogger] logFilePath]];
    }
    if (![_logView.text isEqualToString:text]) {
        _logView.text = text;
        if (text.length > 0 && [self.logView respondsToSelector:@selector(scrollRangeToVisible:)]) {
            NSRange rng = NSMakeRange(text.length - 1, 1);
            [self.logView scrollRangeToVisible:rng];
        }
    }
}

#pragma mark - Table

// v261213-DIAG: section 1 = 诊断开关（5 项），日志内容移到 section 2。
#define kDiagSectionCount 3
#define kDiagToggleCount  5

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return kDiagSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    if (section == 0) return 3;          // toggle, clear, path
    if (section == 1) return kDiagToggleCount;  // 诊断开关
    return 1;                            // log content
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (section == 0) return NSLocalizedString(@"控制", nil);
    if (section == 1) return NSLocalizedString(@"卡顿诊断开关（默认全关）", nil);
    return NSLocalizedString(@"日志内容", nil);
}

// v261025-7: custom TRANSPARENT header views (dark-mode white-bar fix).
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section
{
    NSString *title = [self tableView:tableView titleForHeaderInSection:section];
    if ([iOS6Theme isClassic2011UI]) {
        return [iOS6Theme classicSectionHeaderViewWithTitle:title
                                                      width:tableView.bounds.size.width];
    }
    return [iOS6Theme groupedSectionHeaderViewWithTitle:title
                                                  width:tableView.bounds.size.width];
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section
{
    NSString *title = [self tableView:tableView titleForHeaderInSection:section];
    return (title.length > 0) ? 26.0f : 8.0f;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (indexPath.section == 2) {
        // Log view cell — fill the rest of the screen.
        CGFloat totalH = self.view.bounds.size.height;
        // Subtract approx space: section 0 (3 rows) + section 1 (5 诊断开关) + headers.
        CGFloat used = (3 + kDiagToggleCount) * 44 + 120;
        CGFloat h = totalH - used;
        return h > 200 ? h : 300;
    }
    return 44;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    static NSString *kID = @"LogCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kID];
    if (!cell) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                       reuseIdentifier:kID] autorelease];
    }
    // v261025-2: snapshot subviews — see CharacterManagementVC for the
    // full root-cause writeup. Mutating subviews while iterating it is
    // SIGSEGV on cctools-port armv7.
    NSArray *oldSubviews = [cell.contentView.subviews copy];
    for (UIView *v in oldSubviews) [v removeFromSuperview];
    [oldSubviews release];
    BOOL classic = [iOS6Theme isClassic2011UI];
    UIColor *paperBG = classic ? [iOS6Theme classicPageCellColor]
                               : [iOS6Theme bubbleAssistantColor];
    UIColor *inkColor = classic ? [iOS6Theme classicInkColor] : [iOS6Theme textColor];
    cell.backgroundColor = paperBG;
    cell.contentView.backgroundColor = [UIColor clearColor];
    // v261025-7: explicit CLEAR label background (dark-mode white-plate fix).
    cell.textLabel.backgroundColor = [UIColor clearColor];
    cell.textLabel.opaque = NO;
    cell.textLabel.text = @"";
    cell.textLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    cell.textLabel.textColor = inkColor;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            // Toggle.
            UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, 200, 44)];
            l.text = NSLocalizedString(@"启用日志", nil);
            l.backgroundColor = [UIColor clearColor];
            l.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:16]];
            l.textColor = inkColor;
            [cell.contentView addSubview:l];
            [l release];
            UISwitch *sw = [[[UISwitch alloc] init] autorelease];
            [sw setOn:[[Logger sharedLogger] isEnabled] animated:NO];
            [sw addTarget:self action:@selector(_toggleLog:)
              forControlEvents:UIControlEventValueChanged];
            sw.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
            CGRect f = cell.contentView.bounds;
            sw.frame = CGRectMake(f.size.width - 79 - 12, (44 - 27) / 2, 79, 27);
            [cell.contentView addSubview:sw];
        } else if (indexPath.row == 1) {
            // Clear button.
            cell.textLabel.text = NSLocalizedString(@"清空日志", nil);
            cell.textLabel.textColor = [iOS6Theme tintColor];
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            cell.selectionStyle = UITableViewCellSelectionStyleBlue;
        } else if (indexPath.row == 2) {
            // Path display.
            cell.textLabel.text = [[Logger sharedLogger] logFilePath];
            cell.textLabel.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:11]];
            cell.textLabel.textColor = [iOS6Theme secondaryTextColor];
            cell.textLabel.numberOfLines = 2;
        }
    } else if (indexPath.section == 1) {
        // v261213-DIAG: 5 个诊断开关，默认全关（正式行为零变化）。
        NSArray *labels = [NSArray arrayWithObjects:
            @"① 打点：记录用户气泡各段耗时",
            @"② 跳过富文本装载(纯文本)",
            @"③ AI面板只画纯色",
            @"④ 关闭气泡Redraw",
            @"⑤ 跳过THINK标记扫描", nil];
        NSArray *keys = [NSArray arrayWithObjects:
            kDiagTiming, kDiagNoRichText, kDiagNoPanelGradient,
            kDiagNoRedraw, kDiagNoThinkScan, nil];
        NSUInteger r = (NSUInteger)indexPath.row;
        if (r >= [labels count]) return cell;
        NSString *label = [labels objectAtIndex:r];
        NSString *key = [keys objectAtIndex:r];
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, 235, 44)];
        l.text = NSLocalizedString(label, nil);
        l.backgroundColor = [UIColor clearColor];
        l.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:13]];
        l.textColor = inkColor;
        l.numberOfLines = 2;
        [cell.contentView addSubview:l];
        [l release];
        UISwitch *sw = [[[UISwitch alloc] init] autorelease];
        [sw setOn:[[NSUserDefaults standardUserDefaults] boolForKey:key] animated:NO];
        [sw addTarget:self action:@selector(_diagToggle:)
              forControlEvents:UIControlEventValueChanged];
        sw.tag = 100 + r;  // 用 tag 反查 key
        sw.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        CGRect f = cell.contentView.bounds;
        sw.frame = CGRectMake(f.size.width - 79 - 12, (44 - 27) / 2, 79, 27);
        [cell.contentView addSubview:sw];
    } else {
        // Log content cell — embed a UITextView for selection + scroll.
        if (!_logView) {
            _logView = [[UITextView alloc] initWithFrame:CGRectZero];
            _logView.editable = NO;
            _logView.font = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:11]];
            _logView.backgroundColor = classic ? [iOS6Theme codeTerminalBgColor]
                                               : [iOS6Theme codeBackgroundColor];
            _logView.textColor = classic ? [iOS6Theme codeTerminalTextColor]
                                         : [iOS6Theme textColor];
            _logView.alwaysBounceVertical = YES;
        }
        _logView.frame = cell.contentView.bounds;
        _logView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [cell.contentView addSubview:_logView];
        [self _reloadLog];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (indexPath.section == 0 && indexPath.row == 1) {
        // Clear.
        [[Logger sharedLogger] clearLog];
        [self _reloadLog];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
    }
}

- (IBAction)_toggleLog:(UISwitch *)sw
{
    [[Logger sharedLogger] setEnabled:sw.on];
    // If just turned ON, log it for visibility.
    if (sw.on) [[Logger sharedLogger] info:@"Logging enabled by user"];
}

// v261213-DIAG: 诊断开关切换（tag 100..104 对应 5 个 key）。
- (IBAction)_diagToggle:(UISwitch *)sw
{
    NSArray *keys = [NSArray arrayWithObjects:
        kDiagTiming, kDiagNoRichText, kDiagNoPanelGradient,
        kDiagNoRedraw, kDiagNoThinkScan, nil];
    NSUInteger idx = (NSUInteger)(sw.tag - 100);
    if (idx >= [keys count]) return;
    NSString *key = [keys objectAtIndex:idx];
    [[NSUserDefaults standardUserDefaults] setBool:sw.on forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"[DIAG] switch %@ = %@", key, sw.on ? @"ON" : @"OFF"]];
}

@end
