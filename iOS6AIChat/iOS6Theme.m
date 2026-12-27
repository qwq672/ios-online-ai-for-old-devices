//
//  iOS6Theme.m
//  iOS6AIChat
//
//  Dynamic theme with:
//    - Light palette: warm parchment + aged-leather bronze
//    - Dark palette:  deep charcoal + warm amber gold
//    - Font size scaling persisted across launches
//
//  The palette deliberately avoids the original "iOS 6 vivid blue" —
//  the user requested a more premium (高级) look. The bronze + parchment
//  combo evokes old leather-bound books and aged metal, which suits the
//  skeuomorphic intent.
//

#import "iOS6Theme.h"

// UserDefaults keys.
static NSString * const kUDKeyDarkMode  = @"theme.darkMode";
static NSString * const kUDKeyFontSize = @"theme.fontSize";
static NSString * const kUDKeyAccentColor = @"theme.accentColor";  // v261116-5

// v261204-2-PERF: isDarkMode/fontSize 静态缓存 —— 这俩在滚动每一帧的
// 颜色/字号 getter 里被调用几十次，老设备 NSUserDefaults(带锁+plist 懒加载)
// 是实打实的主线程热点。首次读取后缓存，setter 里同步更新。
static BOOL sDarkModeCached = NO;
static BOOL sDarkModeInitialized = NO;
static iOS6ThemeFontSize sFontSizeCached = iOS6ThemeFontSizeMedium;
static BOOL sFontSizeInitialized = NO;

// v261116-5: 6 预设主题色 — 亮色 / 暗色提亮
// 默认蓝沿用原 kHexLightTint/kHexDarkTint 值，其他 5 色为新加
static NSString * const kAccentLight[] = {
    @"#4A6FA5",  // blue (默认，沿用原哑光蓝)
    @"#10B981",  // green
    @"#F97316",  // orange
    @"#EC4899",  // pink
    @"#8B5CF6",  // purple
    @"#14B8A6"   // teal
};
static NSString * const kAccentDark[] = {
    @"#7A9AC8",  // blue (沿用原亮哑光蓝)
    @"#34D399",  // green
    @"#FB923C",  // orange
    @"#F472B6",  // pink
    @"#A78BFA",  // purple
    @"#2DD4BF"   // teal
};
static NSString * const kAccentColorNames[] = {
    @"蓝色", @"绿色", @"橙色", @"粉色", @"紫色", @"青色"
};

// Font size multipliers.
static CGFloat const kFontScale[] = { 0.85f, 1.0f, 1.15f, 1.3f, 1.5f };

// Light palette — iOS standard blue accent on cool off-white.
// Reverted from v261018-10's monochrome (white tint) — user said
// "浅色配色仍用之前的蓝色" (light color scheme still uses previous blue).
static NSString * const kHexLightTint           = @"#4A6FA5";  // v261103-39: 哑光蓝（was #007AFF 高饱和网页蓝，DS 批评违和）
static NSString * const kHexLightNavbarTop      = @"#FFFFFF";
static NSString * const kHexLightNavbarBottom   = @"#E8E8E8";
static NSString * const kHexLightTabbarTop      = @"#FFFFFF";
static NSString * const kHexLightTabbarBottom   = @"#D0D0D0";
static NSString * const kHexLightPinstripe      = @"#F7F7F7";  // near-white  // muted   // very pale cool
static NSString * const kHexLightPinstripeBG    = @"#EFEFEF";  // light grey bg  // muted cool grey   // soft cool grey
static NSString * const kHexLightBubbleUser     = @"#8CBBAC";  // v261129-UI: 青瓷绿（was 浅灰）
static NSString * const kHexLightBubbleUserB    = @"#C8C8CE";  // 灰色 border
static NSString * const kHexLightBubbleAI       = @"#FFFFFF";  // white
static NSString * const kHexLightBubbleAIB      = @"#D0D0D0";  // grey border
static NSString * const kHexLightText           = @"#000000";  // black  // darker for contrast   // deep navy-charcoal
static NSString * const kHexLightTextSecondary  = @"#666666";  // grey  // darker secondary   // cool grey
static NSString * const kHexLightCodeBG         = @"#ECECEE";  // v261216-B99: 中性灰（去青绿底色）
static NSString * const kHexLightInlineCodeBG   = @"#E4E4E7";  // v261216-B99: 中性灰行内代码 chip
static NSString * const kHexLightCodeBorder     = @"#D0D0D0";

// Dark palette — v261103-39: 大修
// DS 批评'纯黑底配深灰框几乎隐形' — 原来一堆 #050505/#070705/#000000
// 近黑糊成一团，层级分不清。改为深灰层级体系：
//   主背景 #1C1C1E → 气泡 #2C2C2E → 控件 #2C2C2E → 边框 #3A3A3C
// 每层差 ~10-15% 亮度，肉眼能分出层级。
// tint 也降饱和：#1E3A8A → #7A9AC8（亮哑光蓝，不再刺眼）
static NSString * const kHexDarkTint            = @"#7A9AC8";  // v261103-39: 亮哑光蓝（was #1E3A8A 深海军蓝）
static NSString * const kHexDarkNavbarTop       = @"#1C1C1E";  // v261103-39: 深灰（was #050505 近黑）
static NSString * const kHexDarkNavbarBottom    = @"#1A1A1C";  // v261103-39（was #000000 纯黑）
static NSString * const kHexDarkTabbarTop        = @"#1C1C1E";  // v261103-39（was #050505）
static NSString * const kHexDarkTabbarBottom     = @"#1A1A1C";  // v261103-39（was #000000）
static NSString * const kHexDarkPinstripe        = @"#2C2C2E";  // v261103-39（was #151515）
static NSString * const kHexDarkPinstripeBG     = @"#1C1C1E";  // v261103-39: 主背景深灰（was #070707 近黑）
static NSString * const kHexDarkBubbleUser      = @"#315349";  // v261129-UI: 青瓷绿深色（was 深灰）
static NSString * const kHexDarkBubbleUserB     = @"#4A4A4C";  // 深灰 border
static NSString * const kHexDarkBubbleAI        = @"#2C2C2E";  // v261103-39: 比背景亮一点区分气泡（was #1A1A1E）
static NSString * const kHexDarkBubbleAIB       = @"#3A3A3C";  // v261103-39（was #2A2A2E）
static NSString * const kHexDarkText            = @"#ECECF0";  // v261103-39: 提亮
static NSString * const kHexDarkTextSecondary   = @"#B0B0BC";  // v261113: 再提亮（was #9A9AA8）DS 批评灰字对比度不足
static NSString * const kHexDarkCodeBG          = @"#24262B";  // v261216-B99: 中性深灰（去青绿底色）
static NSString * const kHexDarkInlineCodeBG    = @"#33353B";  // v261216-B99: 中性深灰行内代码 chip
static NSString * const kHexDarkCodeBorder      = @"#3C3D43";  // v261216-B99: 中性边框

// Additional dark/light form-control colors for dark mode UI fix.
// Light: standard iOS form controls (white bg / light grey)
// Dark:  visible dark fill so text and controls aren't washed out.
static NSString * const kHexLightInputBG         = @"#FFFFFF";
static NSString * const kHexLightInputBorder     = @"#C8C8C8";
static NSString * const kHexLightInputText       = @"#000000";
static NSString * const kHexLightPlaceholder      = @"#999999";
static NSString * const kHexLightControlBG       = @"#EFEFEF";
static NSString * const kHexLightControlSel      = @"#FFFFFF";
static NSString * const kHexLightControlNorm     = @"#E0E0E0";
static NSString * const kHexLightHairline        = @"#D0D0D0";
static NSString * const kHexLightButtonBG        = @"#FFFFFF";
static NSString * const kHexLightButtonSel       = @"#D0D0D0";
static NSString * const kHexLightThinkingBG      = @"#F4EFE1";  // v261205-TRACE（笔记13.7）: 硫酸纸便签——暖米黄、半透感
static NSString * const kHexLightThinkingBorder  = @"#D8CCAE";  // 暖色描边（非蓝灰，避开磨砂玻璃容器色）

static NSString * const kHexDarkInputBG          = @"#2C2C2E";   // v261103-39（was #111111）
static NSString * const kHexDarkInputBorder      = @"#3A3A3C";   // v261103-39（was #252525）
static NSString * const kHexDarkInputText        = @"#ECECF0";   // v261103-39: 提亮（was #D8D8E0）
static NSString * const kHexDarkPlaceholder       = @"#8A8A98";   // v261113: 提亮（was #6A6A78）placeholder 太暗看不清
static NSString * const kHexDarkControlBG        = @"#2C2C2E";   // v261103-39（was #050505）
static NSString * const kHexDarkControlSel        = @"#3A5A8A";   // v261103-39: 哑光蓝选中（was #1E3A8A）
static NSString * const kHexDarkControlNorm      = @"#2C2C2E";   // v261103-39（was #151515）
static NSString * const kHexDarkHairline         = @"#3A3A3C";   // v261103-39（was #252525）
static NSString * const kHexDarkButtonBG         = @"#2C2C2E";   // v261103-39（was #151515）
static NSString * const kHexDarkButtonSel        = @"#3A5A8A";   // v261103-39: 哑光蓝选中（was #1E3A8A）
static NSString * const kHexDarkThinkingBG       = @"#37312A";   // v261205-TRACE（笔记13.7）: 硫酸纸便签——暖褐半透
static NSString * const kHexDarkThinkingBorder   = @"#5A4E3C";   // 暖色描边（重新打光，非反色）

// v261202: 语义 design token —— 概念稿色板对齐（深浅两套）
// 纸卡 / 聊天面板
static NSString * const kTokPaperTopLight   = @"#FFFEFB";
static NSString * const kTokPaperBotLight   = @"#F4F1EA";
static NSString * const kTokPaperTopDark    = @"#333A45";  // v261204-2-UI: 深色重新打光 —— 纸卡抬亮，从背景里浮起来
static NSString * const kTokPaperBotDark    = @"#282F39";
static NSString * const kTokPaperBorderLight = @"#C4B9A0";  // rgba(120,110,90,.22) over paper
static NSString * const kTokPaperBorderDark  = @"#495655";
static NSString * const kTokChatBGLight     = @"#ECE8E0";
static NSString * const kTokChatBGDark      = @"#20252C";  // v261204-2-UI: 近黑→炭灰，重新打光而非纯黑（概念稿）
static NSString * const kTokChatTextLight   = @"#2E3238";
static NSString * const kTokChatTextDark    = @"#D7DDE4";
static NSString * const kTokChatSubLight    = @"#6B7178";
static NSString * const kTokChatSubDark     = @"#8D97A3";
// v261203-7: 引用块正文专用 —— 比 sub 亮一档，解决截图 IMG_0819 引用文字偏暗。
static NSString * const kTokQuoteTextLight  = @"#4A5058";
static NSString * const kTokQuoteTextDark   = @"#A8B2BF";

// 深色终端代码块（概念稿：无论深浅主题，代码窗都深底浅字）
static NSString * const kTokCodeBGLight     = @"#20242B";
static NSString * const kTokCodeBGDark      = @"#0E1116";
static NSString * const kTokCodeHeadLight   = @"#2C313A";
static NSString * const kTokCodeHeadDark    = @"#171B22";
static NSString * const kTokCodeTextLight   = @"#D6DEE8";
static NSString * const kTokCodeTextDark    = @"#C8D3DF";
static NSString * const kTokCodeBorderLight = @"#12151A";
static NSString * const kTokCodeBorderDark  = @"#05070A";
static NSString * const kTokCodeGutterLight = @"#5A6572";
static NSString * const kTokCodeGutterDark  = @"#5A6572";

// 语法高亮（深浅同色）
static NSString * const kTokSynKey    = @"#C792EA";
static NSString * const kTokSynStr    = @"#C3E88D";
static NSString * const kTokSynCom    = @"#7F8B9C";
static NSString * const kTokSynNum    = @"#F78C6C";
static NSString * const kTokSynType   = @"#82AAFF";

// 窗口三色灯
static NSString * const kTokWinRed    = @"#FF5F57";
static NSString * const kTokWinYellow = @"#FEBC2E";
static NSString * const kTokWinGreen  = @"#28C840";

// 引用 / 金属 / 工具卡
static NSString * const kTokQuoteBGLight   = @"#F0F0F2";  // v261216-B99: 中性灰引用底
static NSString * const kTokQuoteBGDark    = @"#2A2C31";  // v261216-B99: 中性深灰引用底
static NSString * const kTokMetalTopLight  = @"#FBFCFD";
static NSString * const kTokMetalBotLight  = @"#C8CED5";
static NSString * const kTokMetalBorderL   = @"#9AA2AB";
static NSString * const kTokMetalTopDark   = @"#3A414B";
static NSString * const kTokMetalBotDark   = @"#22272E";
static NSString * const kTokMetalBorderD   = @"#12161B";
// v261205-READOUT（笔记13.8）：工具调用 = 仪器读数窗，不是纸卡/回执。
// 深凹槽底 + 发光状态：调用中=主题色光带，完成=青瓷定格绿（非反色、色相保持）。
static NSString * const kTokToolBGLight    = @"#E5E3DC";  // 浅色凹槽（比纸卡深，嵌入台面）
static NSString * const kTokToolBGDark     = @"#1C1D21";  // v261216-B99: 中性深灰凹槽（去绿）
static NSString * const kTokToolBorderL    = @"#C0BEB6";
static NSString * const kTokToolBorderD    = @"#383A40";
static NSString * const kTokReadoutLiveL   = @"#3A6FA5";  // 调用中光带（浅）
static NSString * const kTokReadoutLiveD   = @"#7FB8E8";  // 调用中光带（深）
static NSString * const kTokReadoutDoneL   = @"#2E7D5B";  // 完成定格（浅）
static NSString * const kTokReadoutDoneD   = @"#5FD3A0";  // 完成定格（深）

// v261204: 结构层 token —— 标题栏 / 侧栏 / 头像 / 铝材（概念稿三栏）
static NSString * const kTokTitleTopLight  = @"#5B6068";
static NSString * const kTokTitleTopDark   = @"#3A3F47";
static NSString * const kTokTitleBotLight  = @"#383C43";
static NSString * const kTokTitleBotDark   = @"#1D2026";
static NSString * const kTokTitleTextLight = @"#E9ECEF";
static NSString * const kTokTitleTextDark  = @"#D8DDE3";
static NSString * const kTokTitleBorderL   = @"#26292F";
static NSString * const kTokTitleBorderD   = @"#0E1014";
static NSString * const kTokSideTopLight   = @"#34383F";
static NSString * const kTokSideTopDark    = @"#242830";
static NSString * const kTokSideBotLight   = @"#26292F";
static NSString * const kTokSideBotDark    = @"#171A20";
static NSString * const kTokSideTextLight  = @"#D6DADE";
static NSString * const kTokSideTextDark   = @"#CDD3DA";
static NSString * const kTokSideSubLight   = @"#8B9199";
static NSString * const kTokSideSubDark    = @"#79818C";
static NSString * const kTokSideLineLight  = @"#464B53";
static NSString * const kTokSideLineDark   = @"#2E333B";
// 头像固定语义色（不随 accent）：AI 青瓷、用户暖橙，深浅各一套保证对比
static NSString * const kTokAvatarAITopL    = @"#7FD9BA";
static NSString * const kTokAvatarAITopD    = @"#3C8F77";
static NSString * const kTokAvatarAIBotL    = @"#2F8F72";
static NSString * const kTokAvatarAIBotD    = @"#266B56";
static NSString * const kTokAvatarAITextL   = @"#083327";
static NSString * const kTokAvatarAITextD   = @"#EAFAF4";
static NSString * const kTokAvatarUsrTopL   = @"#F0C9A0";
static NSString * const kTokAvatarUsrTopD   = @"#C98C5E";
static NSString * const kTokAvatarUsrBotL   = @"#C98C5E";
static NSString * const kTokAvatarUsrBotD   = @"#8A5A34";
static NSString * const kTokAvatarUsrTextL  = @"#4A2B12";
static NSString * const kTokAvatarUsrTextD  = @"#FFF3E6";
// 阳极氧化铝（拉丝银 / 深空灰）—— 材质，与 accent 主题色无关
static NSString * const kTokAluTopLight     = @"#FBFCFD";
static NSString * const kTokAluTopDark      = @"#3A414B";
static NSString * const kTokAluBotLight     = @"#C8CED5";
static NSString * const kTokAluBotDark      = @"#22272E";
static NSString * const kTokAluBorderLight  = @"#9AA2AB";
static NSString * const kTokAluBorderDark   = @"#12161B";

// v261202: 私有方法前置声明（iOS5 SDK 编译器要求 self 调用先声明）
@interface iOS6Theme (V261202Private)
+ (UIColor *)accentColorForDeep:(BOOL)deep;
@end

@implementation iOS6Theme

#pragma mark - Mode toggles

+ (BOOL)isDarkMode
{
    // v261204-2-PERF: 缓存命中零 NSUserDefaults 读（滚动热路径）。
    if (!sDarkModeInitialized) {
        sDarkModeCached = [[NSUserDefaults standardUserDefaults] boolForKey:kUDKeyDarkMode];
        sDarkModeInitialized = YES;
    }
    return sDarkModeCached;
}

+ (BOOL)isFlatUI
{
    // v261217-SKEUO: 回到硬规则「iOS5/6 全拟物、iOS7+ 全扁平」——聊天系统
    // 不再在 FLAT_REFACTOR 构建里强制扁平（真机 iOS6 上也能看到拟物气泡 /
    // AI 回复纸卡）。FLAT_REFACTOR 仅决定聊天 V2 渲染管线是否启用。
    return IsIOS7OrLater();
}

+ (UIStatusBarStyle)statusBarStyleForTheme
{
    if (IsIOS7OrLater()) {
        // UIStatusBarStyleLightContent is iOS 7-only; the raw value (1)
        // keeps this compiling against the iOS 6 SDK.
        return [self isDarkMode] ? (UIStatusBarStyle)1 : UIStatusBarStyleDefault;
    }
    return [self isDarkMode] ? UIStatusBarStyleBlackOpaque : UIStatusBarStyleDefault;
}

+ (void)applyTextContainerInset:(UIEdgeInsets)insets
                     toTextView:(UITextView *)textView
{
    if (!textView) return;
    SEL sel = @selector(setTextContainerInset:);
    if (![textView respondsToSelector:sel]) return;   // iOS 6: no such API
    NSMethodSignature *sig = [textView methodSignatureForSelector:sel];
    if (!sig) return;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:textView];
    [inv setSelector:sel];
    [inv setArgument:&insets atIndex:2];
    [inv invoke];
}

+ (void)setDarkMode:(BOOL)enabled
{
    // v261204-2-PERF: 同步更新缓存，避免下次读回旧值。
    sDarkModeCached = enabled;
    sDarkModeInitialized = YES;
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kUDKeyDarkMode];
    [[NSUserDefaults standardUserDefaults] synchronize];
    // v261025-4: drop every cached texture FIRST — pattern colors and
    // stretchable images bake in the palette that was active when they
    // were drawn. Without this flush the menu sheet / bubbles / chat
    // backdrop would keep the pre-flip colors until relaunch.
    [self flushThemeImageCache];
    // Notify all subscribers (AppDelegate, all VCs) so they can re-style
    // navbar / tabbar / table views with the new palette.
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"iOS6ThemeDidChangeNotification"
                        object:nil];
}

+ (iOS6ThemeFontSize)fontSize
{
    // v261204-2-PERF: 缓存命中零 NSUserDefaults 读。
    if (!sFontSizeInitialized) {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        if (![d objectForKey:kUDKeyFontSize]) {
            sFontSizeCached = iOS6ThemeFontSizeMedium;
        } else {
            NSInteger v = [d integerForKey:kUDKeyFontSize];
            sFontSizeCached = (v < 0 || v > 4) ? iOS6ThemeFontSizeMedium : (iOS6ThemeFontSize)v;
        }
        sFontSizeInitialized = YES;
    }
    return sFontSizeCached;
}

+ (void)setFontSize:(iOS6ThemeFontSize)size
{
    // v261204-2-PERF: 同步更新缓存。
    sFontSizeCached = size;
    sFontSizeInitialized = YES;
    [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)size forKey:kUDKeyFontSize];
    [[NSUserDefaults standardUserDefaults] synchronize];
    // Same notification — fontSize change should refresh all visible views.
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"iOS6ThemeDidChangeNotification"
                        object:nil];
}

// v261116-5: 6 预设主题色 — 实现
+ (iOS6ThemeAccentColor)accentColorIndex
{
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:kUDKeyAccentColor];
    if (v < 0 || v > iOS6ThemeColorTeal) return iOS6ThemeColorBlue;
    return (iOS6ThemeAccentColor)v;
}

+ (void)setAccentColorIndex:(iOS6ThemeAccentColor)idx
{
    if (idx < 0 || idx > iOS6ThemeColorTeal) idx = iOS6ThemeColorBlue;
    [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)idx forKey:kUDKeyAccentColor];
    [[NSUserDefaults standardUserDefaults] synchronize];
    // 通知所有 view 刷新（tintColor 变了，所有依赖它的 view 都要重绘）
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"iOS6ThemeDidChangeNotification"
                        object:nil];
}

+ (NSArray *)accentColorNames
{
    return [NSArray arrayWithObjects:kAccentColorNames[0], kAccentColorNames[1],
                                            kAccentColorNames[2], kAccentColorNames[3],
                                            kAccentColorNames[4], kAccentColorNames[5], nil];
}

+ (NSString *)accentColorName:(iOS6ThemeAccentColor)idx
{
    if (idx < 0 || idx > iOS6ThemeColorTeal) return kAccentColorNames[0];
    return kAccentColorNames[idx];
}

+ (CGFloat)fontPointSizeForBase:(CGFloat)base
{
    iOS6ThemeFontSize fs = [self fontSize];
    CGFloat scale = kFontScale[(NSInteger)fs];
    CGFloat pt = base * scale;
    // Round to nearest 0.5pt for crisp rendering.
    return (CGFloat)((int)(pt * 2.0f + 0.5f)) / 2.0f;
}

#pragma mark - Palette resolver

// Pick light or dark hex based on current mode.
+ (UIColor *)_colorLight:(NSString *)lightHex dark:(NSString *)darkHex
{
    return [self isDarkMode]
            ? [self colorWithHex:darkHex]
            : [self colorWithHex:lightHex];
}

+ (UIColor *)tintColor {
    // v261116-5: 根据 accentColorIndex 返回对应预设色
    iOS6ThemeAccentColor idx = [self accentColorIndex];
    if (idx < 0 || idx > iOS6ThemeColorTeal) idx = iOS6ThemeColorBlue;
    return [self _colorLight:kAccentLight[idx] dark:kAccentDark[idx]];
}
+ (UIColor *)navbarTopColor        { return [self _colorLight:kHexLightNavbarTop      dark:kHexDarkNavbarTop]; }
+ (UIColor *)navbarBottomColor     { return [self _colorLight:kHexLightNavbarBottom   dark:kHexDarkNavbarBottom]; }
+ (UIColor *)tabbarTopColor        { return [self _colorLight:kHexLightTabbarTop      dark:kHexDarkTabbarTop]; }
+ (UIColor *)tabbarBottomColor     { return [self _colorLight:kHexLightTabbarBottom   dark:kHexDarkTabbarBottom]; }
+ (UIColor *)pinstripeColor        { return [self _colorLight:kHexLightPinstripe      dark:kHexDarkPinstripe]; }
+ (UIColor *)pinstripeBackground    { return [self _colorLight:kHexLightPinstripeBG   dark:kHexDarkPinstripeBG]; }
+ (UIColor *)bubbleUserColor
{
    // iOS 7+: flat grey bubble one step darker than the chat backdrop,
    // so it reads without the iOS 6 gradient/gloss/border.
    if (IsIOS7OrLater()) return [self _colorLight:@"#D1D1D6" dark:@"#3A3A3C"];
    // v261129-UI: iOS6 青瓷绿（与 stretchableBubbleImageForUser 一致）
    return [self _colorLight:@"#8CBBAC" dark:@"#315349"];
}
+ (UIColor *)bubbleUserBorderColor
{
    if (IsIOS7OrLater()) return [self _colorLight:kHexLightBubbleUserB dark:kHexDarkBubbleUserB];
    return [self _colorLight:@"#618E7F" dark:@"#497266"];
}
+ (UIColor *)bubbleAssistantColor  { return [self _colorLight:kHexLightBubbleAI       dark:kHexDarkBubbleAI]; }
+ (UIColor *)bubbleAssistantBorderColor
{
    // iOS 7+: hairline only — flat panels have no bevel edge.
    if (IsIOS7OrLater()) return [self _colorLight:@"#E5E5EA" dark:@"#3A3A3C"];
    return [self _colorLight:kHexLightBubbleAIB dark:kHexDarkBubbleAIB];
}
+ (UIColor *)assistantPanelColor
{
    if (!IsIOS7OrLater()) return [self bubbleAssistantColor];
    // v261202-4: 深色面板改用 paperTop token (#282E37)，与聊天背景 (#1C2027)
    // 有可辨明度差。旧值 #1C1C1E 与背景 #1C2027 色差 <10/255，深色 iOS7 上
    // AI 回答像"没有卡片"。浅色白卡 (#FFFFFF) 与暖灰背景 (#ECE8E0) 对比足够。
    return [self _colorLight:@"#FFFFFF" dark:kTokPaperTopDark];
}
+ (UIColor *)textColor             { return [self _colorLight:kHexLightText           dark:kHexDarkText]; }
+ (UIColor *)secondaryTextColor    { return [self _colorLight:kHexLightTextSecondary   dark:kHexDarkTextSecondary]; }
+ (UIColor *)codeBackgroundColor   { return [self _colorLight:kHexLightCodeBG          dark:kHexDarkCodeBG]; }
+ (UIColor *)inlineCodeBackgroundColor { return [self _colorLight:kHexLightInlineCodeBG dark:kHexDarkInlineCodeBG]; }
+ (UIColor *)codeBorderColor       { return [self _colorLight:kHexLightCodeBorder     dark:kHexDarkCodeBorder]; }

#pragma mark - v261202 Semantic design tokens (概念稿对齐)

+ (UIColor *)paperTopColor      { return [self _colorLight:kTokPaperTopLight   dark:kTokPaperTopDark]; }
+ (UIColor *)paperBottomColor   { return [self _colorLight:kTokPaperBotLight   dark:kTokPaperBotDark]; }
+ (UIColor *)paperBorderColor   { return [self _colorLight:kTokPaperBorderLight dark:kTokPaperBorderDark]; }
+ (UIColor *)chatBackgroundColor{ return [self _colorLight:kTokChatBGLight     dark:kTokChatBGDark]; }
+ (UIColor *)chatTextColor      { return [self _colorLight:kTokChatTextLight   dark:kTokChatTextDark]; }
+ (UIColor *)chatTextSubColor   { return [self _colorLight:kTokChatSubLight    dark:kTokChatSubDark]; }
+ (UIColor *)quoteTextColor     { return [self _colorLight:kTokQuoteTextLight  dark:kTokQuoteTextDark]; }
// v261203-9: 角标固定橙 —— 截图 0822 建议"红色角标改橙色/去掉，色彩限制 2 个"。
+ (UIColor *)badgeColor         { return [self _colorLight:@"#E8862A" dark:@"#FF9A3C"]; }

// 深色终端代码块：iOS6 拟物 + iOS7+ 扁平都用深底（概念稿两种主题都是深色代码窗）
+ (UIColor *)codeTerminalBgColor     { return [self _colorLight:kTokCodeBGLight     dark:kTokCodeBGDark]; }
+ (UIColor *)codeTerminalHeadColor   { return [self _colorLight:kTokCodeHeadLight   dark:kTokCodeHeadDark]; }
+ (UIColor *)codeTerminalTextColor   { return [self _colorLight:kTokCodeTextLight   dark:kTokCodeTextDark]; }
+ (UIColor *)codeTerminalBorderColor { return [self _colorLight:kTokCodeBorderLight dark:kTokCodeBorderDark]; }
+ (UIColor *)codeTerminalGutterColor { return [self _colorLight:kTokCodeGutterLight dark:kTokCodeGutterDark]; }

+ (UIColor *)codeWindowRedColor    { return [self colorWithHex:kTokWinRed]; }
+ (UIColor *)codeWindowYellowColor { return [self colorWithHex:kTokWinYellow]; }
+ (UIColor *)codeWindowGreenColor  { return [self colorWithHex:kTokWinGreen]; }

// 语法高亮（深浅同色）
+ (UIColor *)syntaxKeyColor     { return [self colorWithHex:kTokSynKey]; }
+ (UIColor *)syntaxStringColor  { return [self colorWithHex:kTokSynStr]; }
+ (UIColor *)syntaxCommentColor { return [self colorWithHex:kTokSynCom]; }
+ (UIColor *)syntaxNumberColor  { return [self colorWithHex:kTokSynNum]; }
+ (UIColor *)syntaxTypeColor    { return [self colorWithHex:kTokSynType]; }

+ (UIColor *)quoteBackgroundColor { return [self _colorLight:kTokQuoteBGLight dark:kTokQuoteBGDark]; }
+ (UIColor *)quoteBarColor        { return [self accentColorForDeep:NO]; }
+ (UIColor *)metalTopColor        { return [self _colorLight:kTokMetalTopLight  dark:kTokMetalTopDark]; }
+ (UIColor *)metalBottomColor     { return [self _colorLight:kTokMetalBotLight  dark:kTokMetalBotDark]; }
+ (UIColor *)metalBorderColor     { return [self _colorLight:kTokMetalBorderL   dark:kTokMetalBorderD]; }
+ (UIColor *)toolCardBgColor      { return [self _colorLight:kTokToolBGLight    dark:kTokToolBGDark]; }
+ (UIColor *)toolCardBorderColor  { return [self _colorLight:kTokToolBorderL    dark:kTokToolBorderD]; }
// v261205-READOUT（笔记13.8）：仪器读数发光色——调用中光带 / 完成定格
+ (UIColor *)readoutLiveColor     { return [self _colorLight:kTokReadoutLiveL   dark:kTokReadoutLiveD]; }
+ (UIColor *)readoutDoneColor     { return [self _colorLight:kTokReadoutDoneL   dark:kTokReadoutDoneD]; }

// v261204: 结构层 token
+ (UIColor *)titlebarTopColor    { return [self _colorLight:kTokTitleTopLight  dark:kTokTitleTopDark]; }
+ (UIColor *)titlebarBottomColor { return [self _colorLight:kTokTitleBotLight  dark:kTokTitleBotDark]; }
+ (UIColor *)titlebarTextColor   { return [self _colorLight:kTokTitleTextLight dark:kTokTitleTextDark]; }
+ (UIColor *)titlebarBorderColor { return [self _colorLight:kTokTitleBorderL   dark:kTokTitleBorderD]; }
+ (UIColor *)sidebarTopColor     { return [self _colorLight:kTokSideTopLight   dark:kTokSideTopDark]; }
+ (UIColor *)sidebarBottomColor  { return [self _colorLight:kTokSideBotLight   dark:kTokSideBotDark]; }
+ (UIColor *)sidebarTextColor    { return [self _colorLight:kTokSideTextLight  dark:kTokSideTextDark]; }
+ (UIColor *)sidebarSubColor     { return [self _colorLight:kTokSideSubLight   dark:kTokSideSubDark]; }
+ (UIColor *)sidebarLineColor    { return [self _colorLight:kTokSideLineLight  dark:kTokSideLineDark]; }
+ (UIColor *)avatarAITopColor    { return [self _colorLight:kTokAvatarAITopL   dark:kTokAvatarAITopD]; }
+ (UIColor *)avatarAIBottomColor { return [self _colorLight:kTokAvatarAIBotL   dark:kTokAvatarAIBotD]; }
+ (UIColor *)avatarAITextColor   { return [self _colorLight:kTokAvatarAITextL  dark:kTokAvatarAITextD]; }
+ (UIColor *)avatarUserTopColor  { return [self _colorLight:kTokAvatarUsrTopL  dark:kTokAvatarUsrTopD]; }
+ (UIColor *)avatarUserBottomColor { return [self _colorLight:kTokAvatarUsrBotL dark:kTokAvatarUsrBotD]; }
+ (UIColor *)avatarUserTextColor { return [self _colorLight:kTokAvatarUsrTextL dark:kTokAvatarUsrTextD]; }
+ (UIColor *)aluminumTopColor    { return [self _colorLight:kTokAluTopLight    dark:kTokAluTopDark]; }
+ (UIColor *)aluminumBottomColor { return [self _colorLight:kTokAluBotLight    dark:kTokAluBotDark]; }
+ (UIColor *)aluminumBorderColor { return [self _colorLight:kTokAluBorderLight dark:kTokAluBorderDark]; }

// accent 当前主题的「深一档」——用于工具名/强调文字，在浅底上更清晰。
// 深色模式下概念稿用更亮的那一档（accentDeep=#7fd9ba），故切换取值方向。
+ (UIColor *)accentDeepColor
{
    return [self accentColorForDeep:YES];
}

// 内部：从当前 accent 主题取色，deep=YES 时深浅模式取对应提亮/加深档。
+ (UIColor *)accentColorForDeep:(BOOL)deep
{
    iOS6ThemeAccentColor idx = [self accentColorIndex];
    if (idx < 0 || idx > iOS6ThemeColorTeal) idx = iOS6ThemeColorBlue;
    BOOL dark = [self isDarkMode];
    NSString *hex = dark ? kAccentDark[idx] : kAccentLight[idx];
    UIColor *base = [self colorWithHex:hex];
    if (!deep) return base; // quoteBar / 普通强调色
    // v261202-4: 旧代码 deep=YES 与非 deep 返回完全相同的色 → 思考标题、
    // 工具名、强调文字与引用 rail 毫无层次。深一档：浅色模式按 0.72 加深、
    // 深色模式按 1.15 提亮（clamp 到 1.0），与 base 形成可辨的明度差。
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if ([base respondsToSelector:@selector(getRed:green:blue:alpha:)]) {
        [base getRed:&r green:&g blue:&b alpha:&a];
    } else {
        return base; // iOS5 上 getRed:... 不可用，退化为 base（仍可用）
    }
    CGFloat k = dark ? 1.15f : 0.72f;
    r = MIN(1.0f, r * k); g = MIN(1.0f, g * k); b = MIN(1.0f, b * k);
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}

// Type scale —— 概念稿 h1 21 / h2 16 / h3 14 / body 13.5 / caption 10.5 / mono 12
+ (CGFloat)typeH1      { return [self fontPointSizeForBase:21.0f]; }
+ (CGFloat)typeH2      { return [self fontPointSizeForBase:16.0f]; }
+ (CGFloat)typeH3      { return [self fontPointSizeForBase:14.0f]; }
+ (CGFloat)typeBody    { return [self fontPointSizeForBase:13.5f]; }
+ (CGFloat)typeCaption { return [self fontPointSizeForBase:10.5f]; }
+ (CGFloat)typeMono    { return [self fontPointSizeForBase:12.0f]; }

// Spacing 基准
+ (CGFloat)space1 { return 4.0f; }
+ (CGFloat)space2 { return 8.0f; }
+ (CGFloat)space3 { return 12.0f; }
+ (CGFloat)space4 { return 16.0f; }
+ (CGFloat)space6 { return 22.0f; }

#pragma mark - Form control colors

+ (UIColor *)inputFieldBackgroundColor  { return [self _colorLight:kHexLightInputBG       dark:kHexDarkInputBG]; }
+ (UIColor *)inputFieldBorderColor      { return [self _colorLight:kHexLightInputBorder  dark:kHexDarkInputBorder]; }
+ (UIColor *)inputFieldTextColor        { return [self _colorLight:kHexLightInputText    dark:kHexDarkInputText]; }
+ (UIColor *)inputFieldPlaceholderColor { return [self _colorLight:kHexLightPlaceholder   dark:kHexDarkPlaceholder]; }
+ (UIColor *)controlBackgroundColor      { return [self _colorLight:kHexLightControlBG   dark:kHexDarkControlBG]; }
+ (UIColor *)controlSelectedBackgroundColor { return [self _colorLight:kHexLightControlSel dark:kHexDarkControlSel]; }
+ (UIColor *)controlNormalBackgroundColor  { return [self _colorLight:kHexLightControlNorm dark:kHexDarkControlNorm]; }
+ (UIColor *)hairlineColor              { return [self _colorLight:kHexLightHairline     dark:kHexDarkHairline]; }
+ (UIColor *)buttonBackgroundColor      { return [self _colorLight:kHexLightButtonBG     dark:kHexDarkButtonBG]; }
+ (UIColor *)buttonSelectedBackgroundColor { return [self _colorLight:kHexLightButtonSel dark:kHexDarkButtonSel]; }
+ (UIColor *)thinkingBackgroundColor    { return [self _colorLight:kHexLightThinkingBG   dark:kHexDarkThinkingBG]; }
+ (UIColor *)thinkingBorderColor        { return [self _colorLight:kHexLightThinkingBorder dark:kHexDarkThinkingBorder]; }

#pragma mark - Hex / colour helpers

+ (UIColor *)colorWithHex:(NSString *)hex
{
    if (!hex || hex.length == 0) return [UIColor blackColor];

    // Cached so callers can safely keep the CGColor (e.g. layer.borderColor):
    // previously each call returned a new autoreleased UIColor and its
    // CGColor dangled as soon as the autorelease pool drained.
    // v261207-FIX (P1 线程安全)：colorWithHex 被多个绘制路径跨线程调用，
    // 旧的无锁懒初始化会双重创建字典、并发 setObject 破坏哈希表。用
    // dispatch_once 初始化 + @synchronized 保护读写。
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSMutableDictionary alloc] init];
    });

    // v261227-1: 先用原始 hex 查缓存命中即返回，避免每次绘制调用都为 "#RRGGBB"
    // 常量分配 substringFromIndex:1 新字符串；miss 后再按原规则 trim/去 # 解析。
    @synchronized(cache) {
        UIColor *rawCached = [cache objectForKey:hex];
        if (rawCached) return rawCached;
    }

    NSString *s = [hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    if (s.length != 6) return [UIColor blackColor];

    @synchronized(cache) {
        UIColor *cached = [cache objectForKey:s];
        if (cached) {
            if (cache.count < 512) [cache setObject:cached forKey:hex];
            return cached;
        }
    }

    unsigned rgb = 0;
    NSScanner *sc = [NSScanner scannerWithString:s];
    [sc scanHexInt:&rgb];

    CGFloat r = ((rgb >> 16) & 0xFF) / 255.0f;
    CGFloat g = ((rgb >> 8)  & 0xFF) / 255.0f;
    CGFloat b = ( rgb        & 0xFF) / 255.0f;
    UIColor *color = [UIColor colorWithRed:r green:g blue:b alpha:1.0f];
    if (color) {
        @synchronized(cache) {
            [cache setObject:color forKey:s];
            if (cache.count < 512) [cache setObject:color forKey:hex];
        }
    }
    return color;
}

+ (NSString *)hexFromColor:(UIColor *)color
{
    if (!color) return @"#000000";
    CGFloat r, g, b, a;
    [color getRed:&r green:&g blue:&b alpha:&a];
    return [NSString stringWithFormat:@"#%02X%02X%02X",
            (unsigned)(r * 255.0f + 0.5f),
            (unsigned)(g * 255.0f + 0.5f),
            (unsigned)(b * 255.0f + 0.5f)];
}

+ (UIColor *)darkerColor:(UIColor *)color by:(CGFloat)amount
{
    if (!color) return nil;
    CGFloat h, s, b, a;
    [color getHue:&h saturation:&s brightness:&b alpha:&a];
    b = MAX(0.0f, b - amount);
    return [UIColor colorWithHue:h saturation:s brightness:b alpha:a];
}

+ (UIColor *)_darker:(UIColor *)color by:(CGFloat)amount { return [self darkerColor:color by:amount]; }

#pragma mark - Gradients & strokes

+ (void)drawLinearGradientInRect:(CGRect)rect
                          context:(CGContextRef)ctx
                          topColor:(UIColor *)top
                       bottomColor:(UIColor *)bottom
{
    if (!ctx) return;
    CGColorSpaceRef colorspace = CGColorSpaceCreateDeviceRGB();
    // v261025-1: CFArrayCreate + explicit CFRetain — never cast CGColorRef
    // through (id) into NSArray (matches the hardened pattern used by
    // barBackgroundImageWithHeight; on the cctools-port/iOS6 runtime the
    // (id)-cast array is a known fragility).
    CGColorRef c0 = CGColorRetain(top.CGColor);
    CGColorRef c1 = CGColorRetain(bottom.CGColor);
    const void *vals[] = { c0, c1 };
    CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 2,
                                     &kCFTypeArrayCallBacks);
    CGFloat locations[] = { 0.0f, 1.0f };
    CGGradientRef gradient = CGGradientCreateWithColors(colorspace,
                                                       colors,
                                                       locations);
    CGPoint startPoint = CGPointMake(CGRectGetMidX(rect), CGRectGetMinY(rect));
    CGPoint endPoint   = CGPointMake(CGRectGetMidX(rect), CGRectGetMaxY(rect));

    CGContextSaveGState(ctx);
    CGContextAddRect(ctx, rect);
    CGContextClip(ctx);
    CGContextDrawLinearGradient(ctx, gradient, startPoint, endPoint, 0);
    CGContextRestoreGState(ctx);

    if (gradient) CGGradientRelease(gradient);
    if (colors) CFRelease(colors);
    if (c1) CGColorRelease(c1);
    if (c0) CGColorRelease(c0);
    if (colorspace) CGColorSpaceRelease(colorspace);
}

+ (void)drawGlossInRect:(CGRect)rect context:(CGContextRef)ctx
{
    if (!ctx) return;
    CGRect glossRect = CGRectMake(rect.origin.x, rect.origin.y,
                                 rect.size.width, rect.size.height * 0.5f);
    CGColorSpaceRef colorspace = CGColorSpaceCreateDeviceRGB();
    // v261025-1: CFArrayCreate pattern — no (id)CGColor casts.
    CGColorRef c0 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:0.45f].CGColor);
    CGColorRef c1 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:0.0f].CGColor);
    const void *vals[] = { c0, c1 };
    CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 2,
                                     &kCFTypeArrayCallBacks);
    CGFloat locations[] = { 0.0f, 1.0f };
    CGGradientRef gradient = CGGradientCreateWithColors(colorspace,
                                                       colors,
                                                       locations);
    CGPoint start = CGPointMake(CGRectGetMidX(glossRect), CGRectGetMinY(glossRect));
    CGPoint end   = CGPointMake(CGRectGetMidX(glossRect), CGRectGetMaxY(glossRect));
    CGContextSaveGState(ctx);
    CGContextAddRect(ctx, glossRect);
    CGContextClip(ctx);
    CGContextDrawLinearGradient(ctx, gradient, start, end, 0);
    CGContextRestoreGState(ctx);
    if (gradient) CGGradientRelease(gradient);
    if (colors) CFRelease(colors);
    if (c1) CGColorRelease(c1);
    if (c0) CGColorRelease(c0);
    if (colorspace) CGColorSpaceRelease(colorspace);
}

+ (void)drawInnerHighlightInRect:(CGRect)rect context:(CGContextRef)ctx
{
    if (!ctx) return;
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0f alpha:0.55f].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextMoveToPoint(ctx, rect.origin.x + 1.5f, rect.origin.y + 1.5f);
    CGContextAddLineToPoint(ctx, rect.origin.x + rect.size.width - 1.5f, rect.origin.y + 1.5f);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

+ (void)drawOuterHairlineInRect:(CGRect)rect context:(CGContextRef)ctx color:(UIColor *)color
{
    if (!ctx || !color) return;
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, color.CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGRect strokeRect = CGRectInset(rect, 0.5f, 0.5f);
    CGContextAddRect(ctx, strokeRect);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

+ (void)fillRoundedButtonBackgroundInRect:(CGRect)rect
                                   context:(CGContextRef)ctx
                                  tintColor:(UIColor *)tint
                                 highlighted:(BOOL)highlighted
{
    if (!ctx || !tint) return;
    CGFloat radius = 8.0f;
    CGContextSaveGState(ctx);
    UIBezierPath *roundedPath = [UIBezierPath bezierPathWithRoundedRect:rect
                                                            cornerRadius:radius];
    CGContextAddPath(ctx, [roundedPath CGPath]);
    CGContextClip(ctx);

    UIColor *top = tint;
    UIColor *bottom = [self darkerColor:tint by:0.25f];

    [self drawLinearGradientInRect:rect context:ctx
                          topColor:top bottomColor:bottom];
    [self drawGlossInRect:rect context:ctx];

    if (highlighted) {
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0.0f alpha:0.15f].CGColor);
        CGContextFillRect(ctx, rect);
    }
    CGContextRestoreGState(ctx);
    [self drawOuterHairlineInRect:rect context:ctx color:[self darkerColor:tint by:0.45f]];
}

#pragma mark - v261025-7 Transparent grouped section header / footer

// iOS 6 system-drawn grouped-table section headers (and footers) have an
// opaque LIGHT background strip. On a dark-mode table with a clear
// backgroundColor, those strips show up as bright white bars behind the
// v261208-UI: 抽屉菜单分组栏 —— iFile/QQ 满幅渐变条，theme-aware。
// iOS6 系统原生分组头是写死的浅色条，深色下成白条突兀；这里自绘一条
// 满幅渐变（复用 barBackground 的深浅色板）+ 上下 bevel + 左侧文字，
// 深浅主题都协调。iOS7+ 返回 nil 保持系统扁平。
+ (UIView *)menuSectionBarViewWithTitle:(NSString *)title
                                  width:(CGFloat)width
{
    if (IsIOS7OrLater()) return nil;
    if (width < 50) width = [UIScreen mainScreen].bounds.size.width;
    CGFloat h = 22.0f;
    UIView *bar = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, width, h)] autorelease];
    bar.opaque = YES;
    bar.backgroundColor = [UIColor clearColor];

    // 满幅渐变背景：1pt 宽可拉伸，色板与导航条同源（深灰/银灰）。
    UIImage *bg = [self barBackgroundImageWithHeight:h];
    if (bg) {
        UIImageView *bgv = [[[UIImageView alloc] initWithImage:bg] autorelease];
        bgv.frame = CGRectMake(0, 0, width, h);
        bgv.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [bar addSubview:bgv];
    } else {
        bar.backgroundColor = [self isDarkMode]
            ? [UIColor colorWithWhite:0.16f alpha:1.0f]
            : [UIColor colorWithWhite:0.87f alpha:1.0f];
    }

    if (title.length > 0) {
        UILabel *label = [[[UILabel alloc] initWithFrame:CGRectMake(16, 2, width - 32, h - 4)] autorelease];
        label.text = title;
        label.font = [UIFont boldSystemFontOfSize:[self fontPointSizeForBase:13]];
        label.textColor = [self isDarkMode]
            ? [UIColor colorWithWhite:0.86f alpha:1.0f]
            : [UIColor colorWithWhite:0.22f alpha:1.0f];
        label.backgroundColor = [UIColor clearColor];
        label.opaque = NO;
        label.shadowColor = [self isDarkMode]
            ? [UIColor colorWithWhite:0.0f alpha:0.7f]
            : [UIColor colorWithWhite:1.0f alpha:0.85f];
        label.shadowOffset = CGSizeMake(0, 1);
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [bar addSubview:label];
    }
    return bar;
}

// section text — the user reported exactly this ("每个文字都有白色背景，
// 深色模式特别突兀"). These helpers give every grouped table in the app a
// transparent, theme-aware replacement.
+ (UIView *)groupedSectionHeaderViewWithTitle:(NSString *)title
                                        width:(CGFloat)width
{
    if (width < 50) width = [UIScreen mainScreen].bounds.size.width;
    UIView *header = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 26)] autorelease];
    header.backgroundColor = [UIColor clearColor];
    header.opaque = NO;
    if (title.length > 0) {
        UILabel *label = [[[UILabel alloc] initWithFrame:CGRectMake(16, 4, width - 32, 20)] autorelease];
        label.text = title;
        label.font = [UIFont boldSystemFontOfSize:[self fontPointSizeForBase:13]];
        label.textColor = [self secondaryTextColor];
        // v261025-7: EXPLICIT clear background — some iOS 6 UILabel
        // configurations inside grouped cells draw a white plate behind
        // the glyphs otherwise.
        label.backgroundColor = [UIColor clearColor];
        label.opaque = NO;
        if (!IsIOS7OrLater()) {
            label.shadowColor = [self isDarkMode]
                ? [UIColor colorWithWhite:0.0f alpha:0.6f]
                : [UIColor colorWithWhite:1.0f alpha:0.8f];
            label.shadowOffset = CGSizeMake(0, 1);
        }
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [header addSubview:label];
    }
    return header;
}

+ (UIView *)groupedSectionFooterViewWithTitle:(NSString *)title
                                        width:(CGFloat)width
{
    CGFloat h = [self groupedSectionFooterHeightForTitle:title width:width];
    if (width < 50) width = [UIScreen mainScreen].bounds.size.width;
    UIView *footer = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, width, h)] autorelease];
    footer.backgroundColor = [UIColor clearColor];
    footer.opaque = NO;
    if (title.length > 0) {
        UILabel *label = [[[UILabel alloc] initWithFrame:CGRectMake(16, 4, width - 32, h - 8)] autorelease];
        label.text = title;
        label.font = [UIFont systemFontOfSize:[self fontPointSizeForBase:12]];
        label.textColor = [self secondaryTextColor];
        label.backgroundColor = [UIColor clearColor];
        label.opaque = NO;
        label.numberOfLines = 0;
        if (!IsIOS7OrLater()) {
            label.shadowColor = [self isDarkMode]
                ? [UIColor colorWithWhite:0.0f alpha:0.6f]
                : [UIColor colorWithWhite:1.0f alpha:0.8f];
            label.shadowOffset = CGSizeMake(0, 1);
        }
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [footer addSubview:label];
    }
    return footer;
}

+ (CGFloat)groupedSectionFooterHeightForTitle:(NSString *)title
                                        width:(CGFloat)width
{
    if (title.length == 0) return 8.0f;
    if (width < 50) width = [UIScreen mainScreen].bounds.size.width;
    CGFloat availW = width - 32;
    if (availW < 100) availW = 100;
    UIFont *font = [UIFont systemFontOfSize:[self fontPointSizeForBase:12]];
    NSAttributedString *attr = [[[NSAttributedString alloc]
        initWithString:title attributes:@{NSFontAttributeName: font}] autorelease];
    CGRect r = [attr boundingRectWithSize:CGSizeMake(availW, CGFLOAT_MAX)
                                   options:(NSStringDrawingUsesLineFragmentOrigin |
                                            NSStringDrawingUsesFontLeading)
                                   context:nil];
    return ceilf(r.size.height) + 10.0f;
}

#pragma mark - UIKit chrome styling

+ (void)styleNavigationController:(UINavigationController *)nav
                            title:(NSString *)title
                       systemIcon:(UITabBarSystemItem)systemIcon
{
    if (!nav) return;
    // v261025-31: iOS 7+ — don't touch the navbar at all. Let the system
    // render its native flat translucent bar. Only style on iOS 6.
    if (!IsIOS7OrLater()) {
        UIImage *navBg = [self barBackgroundImageWithHeight:44];
        if (navBg) {
            [nav.navigationBar setBackgroundImage:navBg forBarMetrics:UIBarMetricsDefault];
        }
        nav.navigationBar.barStyle = [self isDarkMode] ? UIBarStyleBlack : UIBarStyleDefault;
        nav.navigationBar.tintColor = [self barItemTintColor];
        nav.navigationBar.translucent = NO;
    }
    nav.tabBarItem = [[[UITabBarItem alloc] initWithTabBarSystemItem:systemIcon tag:0] autorelease];
    nav.tabBarItem.title = title;
    if (!IsIOS7OrLater()) nav.navigationBar.translucent = NO;
    // iOS 7: don't set anything — system defaults handle translucent + flat.
    nav.topViewController.title = title;
}

+ (void)styleTabBarController:(UITabBarController *)tbc
{
    if (!tbc) return;
    // iOS 7+: native flat tab bar — never install the skeuomorphic
    // gradient / bevel / selection-block images.
    if (IsIOS7OrLater()) {
        tbc.tabBar.barStyle = [self isDarkMode] ? UIBarStyleBlack : UIBarStyleDefault;
        tbc.tabBar.tintColor = [self tintColor];
        return;
    }
    // Rich bar background — matches the App Store tab bar pixel structure:
    //   content edge → 1px bright highlight → 1px near-black bevel line →
    //   3-stop gradient (#454545 → #2A2A2C → #131313 in dark mode).
    UIImage *bg = [self barBackgroundImageWithHeight:49];
    if (bg && [tbc.tabBar respondsToSelector:@selector(setBackgroundImage:)]) {
        [tbc.tabBar performSelector:@selector(setBackgroundImage:) withObject:bg];
    }

    // Kill the system's selected-item background highlight (the lighter
    // block behind the active tab). The App Store shows NO highlight —
    // selection is carried by the saturated blue icon + bright label only.
    // A fully transparent selectionIndicatorImage suppresses the default.
    if ([tbc.tabBar respondsToSelector:@selector(setSelectionIndicatorImage:)]) {
        UIImage *empty = [self _transparentImage1x1];
        if (empty) {
            [tbc.tabBar performSelector:@selector(setSelectionIndicatorImage:)
                              withObject:empty];
        }
    }

    // Also set barStyle via NSInvocation (pointer-arg safe on iOS 6).
    if ([tbc.tabBar respondsToSelector:@selector(setBarStyle:)]) {
        UIBarStyle style = [self isDarkMode] ? UIBarStyleBlack : UIBarStyleDefault;
        NSMethodSignature *sig = [tbc.tabBar methodSignatureForSelector:@selector(setBarStyle:)];
        if (sig) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:tbc.tabBar];
            [inv setSelector:@selector(setBarStyle:)];
            [inv setArgument:&style atIndex:2];
            [inv invoke];
        }
    }

    // Selected tab tint — saturated iOS blue (App Store samples ~#3FA8E8).
    // This is what the washed-out pale-blue selected icon was missing.
    tbc.tabBar.tintColor = [self tabBarSelectedTintColor];

    // Label colors per item (normal state; selected handled below).
    for (UINavigationController *nav in tbc.viewControllers) {
        [self styleTabBarItem:((UINavigationController *)nav).tabBarItem];
    }

    [tbc.tabBar setNeedsDisplay];
    [tbc.tabBar setNeedsLayout];
}

// Style a single tab item's label. Normal state: bright readable grey
// (App Store samples ~#C8C8C8 on the black bar — much brighter than the
// murky default). Selected state: white (dark) / blue (light); if iOS 6
// ignores the selected-state dictionary the label simply follows the tab
// bar tint, which is still authentic.
+ (void)styleTabBarItem:(UITabBarItem *)item
{
    // v261024-19: NO @try — respondToSelector guard instead.
    if (!item) return;
    if (![item respondsToSelector:@selector(setTitleTextAttributes:forState:)]) {
        // Unsupported on this OS — fall back to tint-colored labels.
        return;
    }
    NSDictionary *normal = @{
        NSForegroundColorAttributeName: [self tabBarNormalTitleColor]
    };
    [item setTitleTextAttributes:normal forState:UIControlStateNormal];
    NSDictionary *sel = @{
        NSForegroundColorAttributeName: [self tabBarSelectedTitleColor]
    };
    [item setTitleTextAttributes:sel forState:UIControlStateSelected];
}

#pragma mark - iOS 6 bar drawing (App Store / Music reference)

// Rich bar background image, replicating the pixel structure of the iOS 6
// App Store tab bar (measured from reference screenshots):
//
//   row 0     1px top highlight   ~#C4C4C4 (white @ 0.65 over dark) 
//   row 1     1px bevel line      ~#0E0E0E (near-black)
//   rows 2..H 3-stop gradient     #454545 → #2A2A2C(45%) → #131313
//   last row  1px bottom shadow   pure black
//
// Light mode mirrors the Music app's silver bar:
//   #FAFAFB → #DEDEE0(50%) → #B4B4B9 + white top line + #8E8E93 shadow.
//
// The image is 1pt wide (stretched horizontally by UIKit); height is exact
// so the 1px lines stay crisp at any device scale.
+ (UIImage *)barBackgroundImageWithHeight:(CGFloat)height
{
    if (IsIOS7OrLater()) return nil; // iOS 7: system default flat bar
    
    // v261024-19: NO @try — nil-guards + early returns. The whole point
    // of this function is to NEVER crash the launch path even if a CG
    // primitive fails. Each CG call is followed by an `if (x) ...` check
    // so a NULL return short-circuits the cleanup safely.
    if (height < 1) return nil;

    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;

    UIGraphicsBeginImageContextWithOptions(CGSizeMake(1, height), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }

    BOOL dark = [self isDarkMode];
    NSString *topHex    = dark ? @"#454545" : @"#FAFAFB";
    NSString *midHex    = dark ? @"#2A2A2C" : @"#DEDEE0";
    NSString *botHex    = dark ? @"#131313" : @"#B4B4B9";
    CGFloat midLocation = dark ? 0.45f : 0.50f;

    // 3-stop vertical gradient over the full height. Use a plain C
    // array of CGColorRef + CFArrayCreate (NOT NSArray) — on iOS 6 the
    // toll-free bridge cast to (id) sometimes tripped the runtime into
    // calling -retain on a non-NSObject (CGColor) under unusual memory
    // states. CFArrayCreate with kCFTypeArrayCallBacks sidesteps that.
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        CGColorRef c0 = CGColorRetain([self colorWithHex:topHex].CGColor);
        CGColorRef c1 = CGColorRetain([self colorWithHex:midHex].CGColor);
        CGColorRef c2 = CGColorRetain([self colorWithHex:botHex].CGColor);
        if (c0 && c1 && c2) {
            const void *colorValues[] = { c0, c1, c2 };
            CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault,
                                              colorValues, 3,
                                              &kCFTypeArrayCallBacks);
            if (colors) {
                CGFloat locations[] = { 0.0f, midLocation, 1.0f };
                CGGradientRef grad = CGGradientCreateWithColors(space,
                                                               colors,
                                                               locations);
                if (grad) {
                    CGContextDrawLinearGradient(ctx, grad,
                                                CGPointMake(0, 0),
                                                CGPointMake(0, height), 0);
                    CGGradientRelease(grad);
                }
                CFRelease(colors);
            }
        }
        if (c2) CGColorRelease(c2);
        if (c1) CGColorRelease(c1);
        if (c0) CGColorRelease(c0);
        CGColorSpaceRelease(space);
    }

    // --- 1px top highlight line ---
    CGFloat lineH = 1.0f / scale;
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:1.0f alpha:(dark ? 0.65f : 0.9f)].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, 0, 1, lineH));

    // --- 1px bevel line right below the highlight (App Store look) ---
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:(dark ? 0.85f : 0.12f)].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, lineH, 1, lineH));

    // --- 1px bottom shadow line ---
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:(dark ? 1.0f : 0.35f)].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, height - lineH, 1, lineH));

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;  // autoreleased
}

// Legacy alias — kept for call sites written before the rework.
+ (UIImage *)_barGradientImageWithHeight:(CGFloat)height
{
    return [self barBackgroundImageWithHeight:height];
}

// 1x1 fully transparent image — used to suppress the system's selected-tab
// background highlight without falling back to the default indicator.
+ (UIImage *)_transparentImage1x1
{
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(1, 1), NO, 1);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0.0f alpha:0.0f].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, 0, 1, 1));
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;  // autoreleased
}

// --- Composer (input toolbar) colors ------------------------------------
// Slightly darker/flatter than the tab bar so the two chrome bands read
// as distinct pieces (iOS 6 Messages-style input toolbar).
+ (UIColor *)composerBarTopColor    { return [self _colorLight:@"#E4E4E6" dark:@"#333335"]; }
+ (UIColor *)composerBarBottomColor { return [self _colorLight:@"#CDCDD1" dark:@"#202022"]; }

// Input field: "inset black glass" — clearly darker than its bar.
+ (UIColor *)composerFieldBackgroundColor { return [self _colorLight:@"#FCFCFD" dark:@"#262B33"]; }  // v261204-2-UI: 输入框深色近黑→炭灰, 与背景重新打光一致
+ (UIColor *)composerFieldBorderColor     { return [self _colorLight:@"#A8A8AD" dark:@"#454548"]; }

// --- Tab bar selection colors (App Store reference) --------------------
+ (UIColor *)tabBarSelectedTintColor { return [self _colorLight:@"#3E7FD0" dark:@"#3FA8E8"]; }
+ (UIColor *)tabBarNormalTitleColor   { return [self _colorLight:@"#77777C" dark:@"#C8C8CC"]; }
+ (UIColor *)tabBarSelectedTitleColor { return [self _colorLight:@"#3E7FD0" dark:@"#F1F1F1"]; }

// --- Glassy composer button images --------------------------------------
// Neutral: bar-colored bordered glass (inactive toggles, camera).
// Accent:  saturated blue glass (send button, active toggles).
// Drawn once at the button's exact size — no stretching needed.
+ (UIImage *)glassButtonImageOfSize:(CGSize)size accent:(BOOL)accent
{
    if (IsIOS7OrLater()) return nil; // iOS 7: system default buttons

    if (size.width < 2 || size.height < 2) return nil;
    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    // v261103-26: 加 2px 上下边距给外阴影空间
    CGSize renderSize = CGSizeMake(size.width, size.height + 2);
    UIGraphicsBeginImageContextWithOptions(renderSize, NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }

    BOOL dark = [self isDarkMode];
    CGFloat radius = 5.0f;
    CGRect rect = CGRectMake(0.5f, 0.5f, size.width - 1.0f, size.height - 1.0f);

    // v261103-26: 1. 外阴影（drop shadow）— 让按钮浮起来
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.5f), 1.5f,
        [UIColor colorWithWhite:0.0f alpha:0.25f].CGColor);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                     cornerRadius:radius];
    CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
    CGContextAddPath(ctx, path.CGPath);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    // v261103-26: 2. 主体（clip + 3 色标渐变 + gloss + 高光 + 内阴影）
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);

    // 3 色标渐变（亮 → 中 → 暗）— 比原来的 2 色标更细腻
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    NSString *topHex, *midHex, *botHex;
    if (accent) {
        topHex = @"#7BC4F5"; midHex = @"#3E8EE0"; botHex = @"#1E6AC8";  // 蓝色玻璃
    } else {
        topHex = dark ? @"#424248" : @"#FFFFFF";
        midHex = dark ? @"#333337" : @"#F0F0F2";
        botHex = dark ? @"#1E1E22" : @"#D0D0D6";
    }
    CGColorRef c0 = CGColorRetain([self colorWithHex:topHex].CGColor);
    CGColorRef c1 = CGColorRetain([self colorWithHex:midHex].CGColor);
    CGColorRef c2 = CGColorRetain([self colorWithHex:botHex].CGColor);
    const void *vals[] = { c0, c1, c2 };
    CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 3,
                                     &kCFTypeArrayCallBacks);
    CGFloat locations[] = { 0.0f, 0.48f, 1.0f };
    CGGradientRef grad = CGGradientCreateWithColors(space, colors, locations);
    CGContextDrawLinearGradient(ctx, grad,
                                CGPointMake(0, 0), CGPointMake(0, size.height), 0);
    if (grad) CGGradientRelease(grad);
    if (colors) CFRelease(colors);
    if (c0) CGColorRelease(c0);
    if (c1) CGColorRelease(c1);
    if (c2) CGColorRelease(c2);
    CGColorSpaceRelease(space);

    // Glossy top half (更亮的上半部高光)
    [self drawGlossInRect:CGRectMake(0, 0, size.width, size.height * 0.5f)
                  context:ctx];

    // 顶部内高光线 (1px)
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:1.0f alpha:(accent ? 0.8f : 0.5f)].CGColor);
    CGContextFillRect(ctx, CGRectMake(1, 1, size.width - 2, 1.0f));

    // v261103-26: 底部内阴影线 (1px) — 增加深度感
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:0.12f].CGColor);
    CGContextFillRect(ctx, CGRectMake(1, size.height - 2.5f, size.width - 2, 1.0f));

    CGContextRestoreGState(ctx);

    // v261103-26: 双层边框 — 外深 + 内亮
    UIColor *outerBorder = accent ? [self colorWithHex:@"#1755A0"]
                                  : (dark ? [self colorWithHex:@"#0A0A0E"]
                                          : [self colorWithHex:@"#98989E"]);
    CGContextSetStrokeColorWithColor(ctx, outerBorder.CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;  // autoreleased
}

// v261206-BIG: 胶囊/圆形键帽玻璃按钮图。画法和 glassButtonImageOfSize 同源
// （外阴影 + 3 色标渐变 + gloss + 顶部内高光 + 底部内阴影 + 双层边框），
// 唯一区别：圆角半径 = height/2（胶囊）或 min(w,h)/2（圆），让背景图本身就是
// 胶囊/圆形，避免调用方再设 cornerRadius 裁掉图的圆角与阴影。
+ (UIImage *)pillButtonImageOfSize:(CGSize)size
                             round:(BOOL)round
                            accent:(BOOL)accent
                             green:(BOOL)green
{
    if (IsIOS7OrLater()) return nil;  // iOS7 扁平走系统按钮
    if (size.width < 2 || size.height < 2) return nil;
    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    CGSize renderSize = CGSizeMake(size.width, size.height + 2);
    UIGraphicsBeginImageContextWithOptions(renderSize, NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) { UIGraphicsEndImageContext(); return nil; }

    BOOL dark = [self isDarkMode];
    // 胶囊=半高圆角；圆形=取短边一半（正方形时即正圆键帽）
    CGFloat radius = round ? (MIN(size.width, size.height) / 2.0f)
                           : (size.height / 2.0f);
    CGRect rect = CGRectMake(0.5f, 0.5f, size.width - 1.0f, size.height - 1.0f);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                     cornerRadius:radius];

    // 1) 外阴影
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.5f), 1.5f,
        [UIColor colorWithWhite:0.0f alpha:0.28f].CGColor);
    CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
    CGContextAddPath(ctx, path.CGPath);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    // 2) 主体：clip + 3 色标渐变 + gloss + 内高光 + 内阴影
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    NSString *topHex, *midHex, *botHex;
    if (green) {
        topHex = @"#9BE08A"; midHex = @"#5CB84A"; botHex = @"#2F8A2A";  // 发送绿玻璃
    } else if (accent) {
        topHex = @"#7BC4F5"; midHex = @"#3E8EE0"; botHex = @"#1E6AC8";  // 蓝玻璃
    } else {
        topHex = dark ? @"#424248" : @"#FFFFFF";
        midHex = dark ? @"#333337" : @"#F0F0F2";
        botHex = dark ? @"#1E1E22" : @"#D0D0D6";
    }
    CGColorRef c0 = CGColorRetain([self colorWithHex:topHex].CGColor);
    CGColorRef c1 = CGColorRetain([self colorWithHex:midHex].CGColor);
    CGColorRef c2 = CGColorRetain([self colorWithHex:botHex].CGColor);
    const void *vals[] = { c0, c1, c2 };
    CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 3,
                                     &kCFTypeArrayCallBacks);
    CGFloat locations[] = { 0.0f, 0.48f, 1.0f };
    CGGradientRef grad = CGGradientCreateWithColors(space, colors, locations);
    CGContextDrawLinearGradient(ctx, grad,
                                CGPointMake(0, 0),
                                CGPointMake(0, size.height), 0);
    if (grad) CGGradientRelease(grad);
    if (colors) CFRelease(colors);
    if (c0) CGColorRelease(c0);
    if (c1) CGColorRelease(c1);
    if (c2) CGColorRelease(c2);
    CGColorSpaceRelease(space);

    [self drawGlossInRect:CGRectMake(0, 0, size.width, size.height * 0.5f)
                  context:ctx];
    // 顶部内高光线
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:1.0f alpha:0.6f].CGColor);
    CGContextFillRect(ctx, CGRectMake(2, 1, size.width - 4, 1.0f));
    // 底部内阴影线
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:0.14f].CGColor);
    CGContextFillRect(ctx, CGRectMake(2, size.height - 2.5f, size.width - 4, 1.0f));
    CGContextRestoreGState(ctx);

    // 3) 双层边框
    UIColor *border = green ? [self colorWithHex:@"#256E20"]
                     : accent ? [self colorWithHex:@"#1755A0"]
                     : (dark ? [self colorWithHex:@"#0A0A0E"]
                             : [self colorWithHex:@"#98989E"]);
    CGContextSetStrokeColorWithColor(ctx, border.CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;  // autoreleased
}

// Tint color for bar ITEMS (navbar buttons).
// Light mode (Music app): steel blue #49627F — softer than iOS blue.
// Dark mode (App Store/iTunes): light grey #C8C8CC — no blue buttons
// on dark bars (user said blue navbar buttons look jarring).
+ (UIColor *)barItemTintColor
{
    return [self isDarkMode] ? [self colorWithHex:@"#C8C8CC"]
                              : [self colorWithHex:@"#49627F"];
}

#pragma mark - v261025-4 Skeuomorphic texture factories
// All textures are drawn ONCE and parked in gThemeImageCache. During
// scrolling the views just blit stretchable UIImages — no per-frame
// gradients, no per-frame shadows. That is the whole iPhone 3GS
// strategy (600 MHz / 256 MB): pay once at draw time, never during
// scroll or streaming.

// Static texture cache (never released — lives for the app lifetime,
// flushed on theme change). MRC: retain on create, no release needed.
static NSMutableDictionary *gThemeImageCache = nil;

+ (NSMutableDictionary *)_themeImageCache
{
    // v261207-FIX (P1 线程安全)：dispatch_once 防止并发首次调用双重初始化。
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gThemeImageCache = [[NSMutableDictionary alloc] init];
    });
    return gThemeImageCache;
}

+ (void)flushThemeImageCache
{
    // Also drop the pattern COLORS — they reference baked-in images.
    if (gThemeImageCache) {
        [gThemeImageCache removeAllObjects];
    }
}

// Deterministic noise offsets for texture tiles. Random per call would
// make the texture "jump" whenever the tile is re-drawn (theme flip);
// a fixed table keeps the grain pixel-stable across rebuilds.
static const uint8_t kNoiseCells[24] = {
     2,  5,   7,  2,   13, 9,  5, 14,
     9, 12,  3, 15,   6,  1, 11,  4,
    15,  8,  1, 10,   3, 13,  0,  7
};

#pragma mark - v261217 Classic 2011 page materials

static UIColor *ClassicPaperAColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.984f green:0.965f blue:0.914f alpha:1.0f]; // #FBF6E9
    return c;
}
static UIColor *ClassicPaperBColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.965f green:0.933f blue:0.863f alpha:1.0f]; // #F6EEDC
    return c;
}
static UIColor *ClassicInkCColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.235f green:0.200f blue:0.153f alpha:1.0f]; // #3C3327
    return c;
}
static UIColor *ClassicSubInkCColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.478f green:0.420f blue:0.322f alpha:1.0f]; // #7A6B52
    return c;
}
static UIColor *ClassicBrassCColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.702f green:0.608f blue:0.463f alpha:1.0f]; // #B39B76
    return c;
}
static UIColor *ClassicCardBorderCColor(void)
{
    static UIColor *c = nil;
    if (!c) c = [[UIColor alloc] initWithRed:0.722f green:0.651f blue:0.510f alpha:1.0f]; // #B8A682
    return c;
}

+ (BOOL)isClassic2011UI
{
    return !IsIOS7OrLater();
}

+ (UIColor *)classicLeatherBackgroundColor
{
    if (IsIOS7OrLater()) return [self pinstripeBackground];
    // v261219-UI: 浅色模式改用「浅色植鞣革」——暖调奶咖底 + 顶部受光 +
    // 更深的纹理勾线。皮革是本 App 的签名材质，深浅两版都是皮革，
    // 但浅色版必须是真实浅色皮具的质感（暖、受光、纹理可见），
    // 而不是深色版的反色。缓存 key 带模式后缀。
    BOOL dark = [self isDarkMode];
    NSString *key = dark ? @"classic_leather_pattern_dark"
                         : @"classic_leather_pattern_light";
    NSMutableDictionary *cache = [self _themeImageCache];
    UIColor *cached = [cache objectForKey:key];
    if (cached) return cached;

    const CGFloat W = 64.0f, H = 64.0f;
    CGFloat scale = [[UIScreen mainScreen] scale];
    if (scale < 1) scale = 1;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(W, H), YES, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return [self colorWithHex:(dark ? @"#33241A" : @"#8A6B4F")];
    }
    // 底色：深色 #34241A（深棕革）/ 浅色 #8A6B4F（奶咖植鞣革，暖调）
    CGContextSetFillColorWithColor(ctx,
        [[self colorWithHex:(dark ? @"#34241A" : @"#8A6B4F")] CGColor]);
    CGContextFillRect(ctx, CGRectMake(0, 0, W, H));

    if (!dark) {
        // 顶部受光：模拟环境光从上方照在皮面上（自上而下的白色渐隐）
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        if (space) {
            CGColorRef hi = CGColorRetain([UIColor colorWithWhite:1.0f alpha:0.14f].CGColor);
            CGColorRef lo = CGColorRetain([UIColor colorWithWhite:1.0f alpha:0.0f].CGColor);
            if (hi && lo) {
                const void *vals[] = { hi, lo };
                CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 2,
                                                  &kCFTypeArrayCallBacks);
                if (colors) {
                    CGFloat locs[] = { 0.0f, 1.0f };
                    CGGradientRef grad = CGGradientCreateWithColors(space, colors, locs);
                    if (grad) {
                        // 光只打在 tile 上半，平铺时形成柔和的呼吸感
                        CGContextDrawLinearGradient(ctx, grad,
                            CGPointMake(0, 0), CGPointMake(0, H * 0.6f), 0);
                        CGGradientRelease(grad);
                    }
                    CFRelease(colors);
                }
            }
            if (lo) CGColorRelease(lo);
            if (hi) CGColorRelease(hi);
            CGColorSpaceRelease(space);
        }
    }

    // 细竖纹（皮革颗粒感）：浅色皮革的纹理必须用更深的勾线，
    // 否则在浅底上会消失成纯色塑料。
    for (CGFloat x = 3.0f; x < W; x += 7.0f) {
        BOOL lighter = (((int)x) % 2 == 0);
        CGFloat alpha = dark ? (lighter ? 0.045f : 0.075f)
                             : (lighter ? 0.06f : 0.12f);
        CGContextSetStrokeColorWithColor(ctx,
            [UIColor colorWithWhite:(lighter ? 1.0f : 0.0f) alpha:alpha].CGColor);
        CGContextSetLineWidth(ctx, 1.0f);
        CGContextMoveToPoint(ctx, x, 0.0f);
        CGContextAddLineToPoint(ctx, x, H);
        CGContextStrokePath(ctx);
    }
    // 少量短横纹（随机但确定性，平铺时不出明显接缝）
    for (NSInteger k = 0; k < 10; k++) {
        CGFloat y = (CGFloat)((k * 17 + 5) % 61) + 1.0f;
        CGFloat x0 = (CGFloat)((k * 23 + 3) % 40);
        CGFloat len = 10.0f + (CGFloat)((k * 7) % 14);
        CGContextSetStrokeColorWithColor(ctx,
            [UIColor colorWithWhite:0.0f alpha:(dark ? 0.06f : 0.10f)].CGColor);
        CGContextSetLineWidth(ctx, 1.0f);
        CGContextMoveToPoint(ctx, x0, y);
        CGContextAddLineToPoint(ctx, x0 + len, y);
        CGContextStrokePath(ctx);
    }

    // v261219-2-UI: 皮革毛孔噪点。等距竖纹单独存在时读作「木板/纸板」
    // （真机截图反馈），补上不规则细颗粒才是皮革。用 kNoiseCells 确定性
    // 取点：每 4x4pt 格放一粒 1pt 明点 + 一粒 1pt 暗点，明暗成对、位置
    // 错开，平铺无接缝感。浅色皮革的颗粒 alpha 略高（浅底上必须可见）。
    {
        CGFloat dot = 1.0f;
        CGFloat cell = 4.0f;
        CGFloat darkA  = dark ? 0.10f : 0.13f;
        CGFloat lightA = dark ? 0.035f : 0.10f;
        for (NSUInteger i = 0; i < 24; i += 2) {
            CGFloat gx = (CGFloat)kNoiseCells[i];
            CGFloat gy = (CGFloat)kNoiseCells[i + 1];
            // 暗点
            CGContextSetFillColorWithColor(ctx,
                [UIColor colorWithWhite:0.0f alpha:darkA].CGColor);
            CGContextFillRect(ctx, CGRectMake(
                (CGFloat)((int)(gx * 3.7f + i) % (int)(W / cell)) * cell + 0.5f,
                (CGFloat)((int)(gy * 2.9f + i * 3) % (int)(H / cell)) * cell + 1.5f,
                dot, dot));
            // 明点（错半格，模拟皮面受光的毛孔高光）
            CGContextSetFillColorWithColor(ctx,
                [UIColor colorWithWhite:1.0f alpha:lightA].CGColor);
            CGContextFillRect(ctx, CGRectMake(
                (CGFloat)((int)(gx * 2.3f + i * 5) % (int)(W / cell)) * cell + 2.5f,
                (CGFloat)((int)(gy * 4.1f + i) % (int)(H / cell)) * cell + 0.5f,
                dot, dot));
        }
    }
    UIImage *tile = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    UIColor *pat = tile ? [UIColor colorWithPatternImage:tile]
                        : [self colorWithHex:(dark ? @"#34241A" : @"#8A6B4F")];
    if (pat) [cache setObject:pat forKey:key];
    return pat;
}

+ (UIColor *)classicPaperColor { return ClassicPaperAColor(); }
+ (UIColor *)classicPaperAltColor { return ClassicPaperBColor(); }
+ (UIColor *)classicInkColor { return ClassicInkCColor(); }
+ (UIColor *)classicSubInkColor { return ClassicSubInkCColor(); }
+ (UIColor *)classicBrassColor { return ClassicBrassCColor(); }
+ (UIColor *)classicCardBorderColor { return ClassicCardBorderCColor(); }

+ (UIColor *)classicPageCellColor
{
    if (IsIOS7OrLater()) return [self bubbleAssistantColor];
    return [self isDarkMode] ? [self bubbleAssistantColor] : ClassicPaperAColor();
}

+ (UIView *)classicSectionHeaderViewWithTitle:(NSString *)title width:(CGFloat)width
{
    if (width < 50) width = [UIScreen mainScreen].bounds.size.width;
    UIView *header = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 26)] autorelease];
    header.backgroundColor = [UIColor clearColor];
    header.opaque = NO;
    if (title.length > 0) {
        UILabel *label = [[[UILabel alloc] initWithFrame:CGRectMake(16, 4, width - 32, 20)] autorelease];
        label.text = title;
        label.font = [UIFont boldSystemFontOfSize:[self fontPointSizeForBase:12]];
        label.textColor = ClassicBrassCColor();
        label.backgroundColor = [UIColor clearColor];
        label.opaque = NO;
        label.shadowColor = [UIColor colorWithWhite:0.0f alpha:0.55f];
        label.shadowOffset = CGSizeMake(0, -1);
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [header addSubview:label];
    }
    return header;
}

+ (UIView *)classicSectionFooterViewWithTitle:(NSString *)title width:(CGFloat)width
{
    CGFloat h = [self groupedSectionFooterHeightForTitle:title width:width];
    if (width < 50) width = [UIScreen mainScreen].bounds.size.width;
    UIView *footer = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, width, h)] autorelease];
    footer.backgroundColor = [UIColor clearColor];
    footer.opaque = NO;
    if (title.length > 0) {
        UILabel *label = [[[UILabel alloc] initWithFrame:CGRectMake(16, 4, width - 32, h - 8)] autorelease];
        label.text = title;
        label.font = [UIFont systemFontOfSize:[self fontPointSizeForBase:12]];
        label.textColor = [UIColor colorWithRed:0.80f green:0.74f blue:0.62f alpha:1.0f];
        label.backgroundColor = [UIColor clearColor];
        label.opaque = NO;
        label.numberOfLines = 0;
        label.shadowColor = [UIColor colorWithWhite:0.0f alpha:0.45f];
        label.shadowOffset = CGSizeMake(0, 1);
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [footer addSubview:label];
    }
    return footer;
}

// --- Messages-style chat backdrop ---------------------------------------
// v261103-1: chat background is now ALWAYS a flat solid color (was a
// pinstripe pattern on iOS 6). User feedback: the pinstripe texture
// clashes with solid-color AI text/bubble backgrounds — looks "突兀".
// Solid color matches the bubble aesthetic and reduces visual noise.
// Dark mode tone: deeper black-grey (#070707) — darker than the previous
// #0A0A0A for less eye strain at night.
+ (UIColor *)chatBackgroundPatternColor
{
    // v261202-2: 接入语义 token（聊天背景"台面化"）——
    // 旧实现硬编码 #070707（近黑）/#EDEDED，导致 v261202 新增的
    // chatBackgroundColor token（暖灰台面 #ECE8E0 / 哑光深台面 #1C2027）
    // 根本没被用上（token 覆盖了但没接线）。而且 #070707 过黑会放大
    // 气泡边框对比，让刚修的深色边框问题更明显。
    // 现在深浅都用语义台面色，iOS6/7 一致（纯色无纹理，符合扁平分支）。
    return [self chatBackgroundColor];
}

// --- Pre-rendered stretchable chat bubble -------------------------------
// Template geometry (MATCHES ChatBubbleView's legacy drawRect metrics so
// the layout math in ChatMessageCell does not change):
//
//   image 64 x 72 pt
//     2pt transparent margin on top/left/right
//     body  = (2, 2, 60, 62)   corner radius 14
//     tail  = 6pt tall, bottom zone y 64..71
//       user      → right side (x 38..58)
//       assistant → left  side (x 6..22)
//
//   stretch caps: left 30 / top 40
//     → horizontal stretch column at x=30 (1pt)
//     → vertical   stretch row    at y=40 (1pt)
//   The tail and all four corners live OUTSIDE the stretch zones, so
//   they stay pixel-crisp at every bubble size. The gloss band occupies
//   y 2..26 (inside the top cap) → fixed 24pt gloss on any height,
//   exactly like real iOS 6 bubbles.
+ (UIImage *)stretchableBubbleImageForUser:(BOOL)isUser
{
    NSString *key = [self isDarkMode]
        ? (isUser ? @"bubble_user_dark" : @"bubble_ai_dark")
        : (isUser ? @"bubble_user_light" : @"bubble_ai_light");
    NSMutableDictionary *cache = [self _themeImageCache];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;

    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    // v261129-UI: H 72→78 —— 11pt 尾巴需要更多底部空间（body bottom y=64
    // + tailH 11 = 75，需 H≥77）。topCap 仍 40，尾巴落在底部固定区不拉伸。
    const CGFloat W = 64.0f, H = 78.0f;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(W, H), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    BOOL dark = [self isDarkMode];

    // v261129-UI: 用户气泡改「青瓷绿」(方案 B) —— 低饱和偏蓝调的玻璃绿，
    // 避开被 pass 掉的高饱和信息绿。AI 保持白/灰 panel 以区分角色。
    // 三色渐变（顶亮 / 中段提亮 / 底稍暗）模拟玻璃"鼓起"的通透感。
    NSString *topHex, *midHex, *botHex, *borderHex;
    if (isUser) {
        // 青瓷绿：浅 #A6CFC3→#70A292，深 #3C6258→#27433B
        topHex    = dark ? @"#3C6258" : @"#A6CFC3";
        midHex    = dark ? @"#315349" : @"#8CBBAC";
        botHex    = dark ? @"#27433B" : @"#70A292";
        // v261202-2: 深色外边框降对比——#497266 比底色 #315349 亮太多，
        // 在深色下成第二条亮线。压到接近底色的 #3C5F55，退成若隐若现勾边。
        borderHex = dark ? @"#3C5F55" : @"#618E7F";
    } else {
        topHex    = dark ? @"#343437" : @"#FAFAFC";
        midHex    = dark ? @"#2D2D30" : @"#F1F1F5";
        botHex    = dark ? @"#232325" : @"#E6E6EB";
        // v261202-2: 同用户气泡，深色 AI 外边框 #3A3A3C→#333336 降对比。
        borderHex = dark ? @"#333336" : @"#D8D8DC";
    }

    // Build body+tail path (same construction as the legacy drawRect).
    // v261129-UI: r 14→20 (更圆润), tailH 6→11 且收成尖角（用户草图）。
    CGFloat r = 20.0f;
    CGRect body = CGRectMake(2.0f, 2.0f, 60.0f, 62.0f);
    CGFloat tailH = 11.0f;
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(body.origin.x + r, body.origin.y)];
    [path addLineToPoint:CGPointMake(body.origin.x + body.size.width - r,
                                     body.origin.y)];
    [path addArcWithCenter:CGPointMake(body.origin.x + body.size.width - r,
                                       body.origin.y + r)
                     radius:r startAngle:-M_PI_2 endAngle:0 clockwise:YES];
    [path addLineToPoint:CGPointMake(body.origin.x + body.size.width,
                                     body.origin.y + body.size.height - r)];
    [path addArcWithCenter:CGPointMake(body.origin.x + body.size.width - r,
                                       body.origin.y + body.size.height - r)
                     radius:r startAngle:0 endAngle:M_PI_2 clockwise:YES];
    if (isUser) {
        // v261129-UI: 用户尾巴底部偏右，收成更尖长的三角（base 38..54, tip x 60）。
        [path addLineToPoint:CGPointMake(body.origin.x + body.size.width - 8.0f,
                                         body.origin.y + body.size.height)];
        [path addLineToPoint:CGPointMake(body.origin.x + body.size.width - 2.0f,
                                         body.origin.y + body.size.height + tailH)];
        [path addLineToPoint:CGPointMake(body.origin.x + body.size.width - 24.0f,
                                         body.origin.y + body.size.height)];
    } else {
        // v261129-UI: AI 尾巴镜像到底部偏左，同样尖长（base 10..26, tip x 4）。
        [path addLineToPoint:CGPointMake(body.origin.x + 26.0f,
                                         body.origin.y + body.size.height)];
        [path addLineToPoint:CGPointMake(body.origin.x + 4.0f,
                                         body.origin.y + body.size.height + tailH)];
        [path addLineToPoint:CGPointMake(body.origin.x + 8.0f,
                                         body.origin.y + body.size.height)];
    }
    [path addLineToPoint:CGPointMake(body.origin.x + r,
                                     body.origin.y + body.size.height)];
    [path addArcWithCenter:CGPointMake(body.origin.x + r,
                                       body.origin.y + body.size.height - r)
                     radius:r startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
    [path addLineToPoint:CGPointMake(body.origin.x, body.origin.y + r)];
    [path addArcWithCenter:CGPointMake(body.origin.x + r, body.origin.y + r)
                     radius:r startAngle:M_PI endAngle:-M_PI_2 clockwise:YES];
    [path closePath];

    // 1) Baked soft drop shadow — add the path, then fill while the
    // shadow is set → the shadow lands around body AND tail in one pass.
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0f, 2.0f), 3.0f,
        [UIColor colorWithWhite:0.0f alpha:0.22f].CGColor);
    CGContextAddPath(ctx, path.CGPath);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    // 2) Real paint: gradient body + gloss band + inner highlight,
    //    all clipped to the same path.
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    {
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        if (space) {
            CGColorRef c0 = CGColorRetain([self colorWithHex:topHex].CGColor);
            CGColorRef c1 = CGColorRetain([self colorWithHex:midHex].CGColor);
            CGColorRef c2 = CGColorRetain([self colorWithHex:botHex].CGColor);
            if (c0 && c1 && c2) {
                const void *vals[] = { c0, c1, c2 };
                CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 3,
                                                  &kCFTypeArrayCallBacks);
                if (colors) {
                    // 中段锚点放在 0.42 —— 高光区偏上，下半部平缓过渡
                    CGFloat locs[] = { 0.0f, 0.42f, 1.0f };
                    CGGradientRef grad = CGGradientCreateWithColors(space, colors, locs);
                    if (grad) {
                        CGContextDrawLinearGradient(ctx, grad,
                            CGPointMake(W / 2.0f, 2.0f),
                            CGPointMake(W / 2.0f, 64.0f), 0);
                        CGGradientRelease(grad);
                    }
                    CFRelease(colors);
                }
            }
            if (c2) CGColorRelease(c2);
            if (c1) CGColorRelease(c1);
            if (c0) CGColorRelease(c0);
            CGColorSpaceRelease(space);
        }

        // === v261129-UI 晶莹C：三层玻璃光学效果（都在 clip 内）===
        // 这三层只在气泡图烘焙时绘制一次（缓存后滚动零成本），iPhone4s 可承受。
        // (a) 斜向高光 sheen：从左上到右下的对角白渐变，打破水平白条的呆板。
        {
            CGColorSpaceRef ss = CGColorSpaceCreateDeviceRGB();
            if (ss) {
                // v261201-5: 浅色 sheen 0.32→0.18 —— 三层白叠加在浅青瓷绿上
                // 过曝发白、显脏（半成品感来源）；收敛后玻璃更通透干净。
                CGFloat a0 = dark ? 0.16f : 0.18f;
                CGColorRef s0 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:a0].CGColor);
                CGColorRef s1 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:0.0f].CGColor);
                const void *sv[] = { s0, s1 };
                CFArrayRef sc = CFArrayCreate(kCFAllocatorDefault, sv, 2, &kCFTypeArrayCallBacks);
                if (sc) {
                    CGFloat sl[] = { 0.0f, 1.0f };
                    CGGradientRef sg = CGGradientCreateWithColors(ss, sc, sl);
                    if (sg) {
                        CGContextDrawLinearGradient(ctx, sg,
                            CGPointMake(0, 0), CGPointMake(W, H * 0.45f), 0);
                        CGGradientRelease(sg);
                    }
                    CFRelease(sc);
                }
                if (s1) CGColorRelease(s1);
                if (s0) CGColorRelease(s0);
                CGColorSpaceRelease(ss);
            }
        }
        // (b) 左上柔光斑 spot：radial 渐变，模拟光源打在玻璃上的亮点。
        {
            CGColorSpaceRef ps = CGColorSpaceCreateDeviceRGB();
            if (ps) {
                // v261201-5: 柔光斑浅色 0.28→0.16，与 sheen 同步收敛。
                CGFloat pa = dark ? 0.11f : 0.16f;
                CGColorRef p0 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:pa].CGColor);
                CGColorRef p1 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:0.0f].CGColor);
                const void *pv[] = { p0, p1 };
                CFArrayRef pc = CFArrayCreate(kCFAllocatorDefault, pv, 2, &kCFTypeArrayCallBacks);
                if (pc) {
                    CGFloat pl[] = { 0.0f, 1.0f };
                    CGGradientRef pg = CGGradientCreateWithColors(ps, pc, pl);
                    if (pg) {
                        CGContextDrawRadialGradient(ctx, pg,
                            CGPointMake(W * 0.28f, 14.0f), 1.0f,
                            CGPointMake(W * 0.28f, 14.0f), W * 0.62f,
                            kCGGradientDrawsAfterEndLocation);
                        CGGradientRelease(pg);
                    }
                    CFRelease(pc);
                }
                if (p1) CGColorRelease(p1);
                if (p0) CGColorRelease(p0);
                CGColorSpaceRelease(ps);
            }
        }
        // (c) 内边缘光环 rim：描边被 clip 裁成内侧一圈，做出玻璃厚度。
        // v261202-2: 深色模式不再用白色 rim —— 白光环叠在深底上对比爆表，
        // 看起来像一圈"粗且丑的浅色边框"（用户反馈）。深色改用与气泡同色系
        // 的冷色微光 + 更低 alpha + 更细线宽，模拟"深色玻璃的弱冷光"；
        // 浅色分支维持原白 rim 不变（浅底上白 rim 对比低，本就自然）。
        {
            if (dark) {
                UIColor *coolRim = isUser
                    ? [UIColor colorWithRed:0.62f green:0.82f blue:0.76f alpha:0.10f]
                    : [UIColor colorWithWhite:0.75f alpha:0.09f];
                CGContextSetStrokeColorWithColor(ctx, coolRim.CGColor);
                CGContextSetLineWidth(ctx, 2.0f);
            } else {
                CGContextSetStrokeColorWithColor(ctx,
                    [UIColor colorWithWhite:1.0f alpha:0.22f].CGColor);
                CGContextSetLineWidth(ctx, 3.0f);
            }
            CGContextAddPath(ctx, path.CGPath);
            CGContextStrokePath(ctx);
        }
        // 2) Fixed-height gloss band (y 2..20 — inside the top cap so it
        //    never stretches): white → 0.
        //    v261129-5 (晶莹感): 浅色 gloss 0.62→0.40 并收窄，减少"塑料白条"，
        //    配合三色中段高光形成更自然的玻璃通透感。深色维持柔和值。
        // v261201-5: 浅色 gloss 0.40→0.30，配合收敛的 sheen/spot 一起
        // 让顶部高光不再过曝发白。
        CGFloat glossA = dark ? (isUser ? 0.18f : 0.14f) : 0.30f;
        CGColorSpaceRef gs = CGColorSpaceCreateDeviceRGB();
        if (gs) {
            CGColorRef g0 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:glossA].CGColor);
            CGColorRef g1 = CGColorRetain([UIColor colorWithWhite:1.0f alpha:0.0f].CGColor);
            if (g0 && g1) {
                const void *vals[] = { g0, g1 };
                CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 2,
                                                  &kCFTypeArrayCallBacks);
                if (colors) {
                    CGFloat locs[] = { 0.0f, 1.0f };
                    CGGradientRef grad = CGGradientCreateWithColors(gs, colors, locs);
                    if (grad) {
                        CGContextDrawLinearGradient(ctx, grad,
                            CGPointMake(W / 2.0f, 2.0f),
                            CGPointMake(W / 2.0f, 20.0f), 0);
                        CGGradientRelease(grad);
                    }
                    CFRelease(colors);
                }
            }
            if (g1) CGColorRelease(g1);
            if (g0) CGColorRelease(g0);
            CGColorSpaceRelease(gs);
        }
        // 3) 1px inner top highlight.
        //    v261025-11: DARK MODE tuned — 0.85 white on dark assistant
        //    bubbles was a harsh bright line. Dark: 0.38 (user) / 0.30
        //    (assistant); light keeps 0.55 / 0.85.
        CGFloat hlA = dark ? (isUser ? 0.38f : 0.30f)
                           : (isUser ? 0.55f : 0.85f);
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0f
            alpha:hlA].CGColor);
        CGContextSetLineWidth(ctx, 1.0f);
        CGContextMoveToPoint(ctx, body.origin.x + 5.0f, body.origin.y + 1.5f);
        CGContextAddLineToPoint(ctx, body.origin.x + body.size.width - 5.0f,
                                 body.origin.y + 1.5f);
        CGContextStrokePath(ctx);
        // v261201-5: 底部冷色回光 —— 由原来 1.5pt 的硬横线改为渐变光带，
        // 消除"描边/半成品"观感。淡青蓝从下缘向上淡出，模拟玻璃背面透光。
        // 用户气泡用冷青色系，AI 保持中性白。仅在 clip 内绘制，边缘干净。
        {
            CGFloat footA = dark ? 0.10f : 0.22f;
            UIColor *footCol = isUser
                ? [UIColor colorWithRed:0.75f green:0.90f blue:0.96f alpha:footA]
                : [UIColor colorWithWhite:1.0f alpha:footA];
            CGColorSpaceRef fs = CGColorSpaceCreateDeviceRGB();
            if (fs) {
                CGColorRef f0 = CGColorRetain(footCol.CGColor);
                CGColorRef f1 = CGColorRetain([footCol colorWithAlphaComponent:0.0f].CGColor);
                if (f0 && f1) {
                    const void *fv[] = { f0, f1 };
                    CFArrayRef fc = CFArrayCreate(kCFAllocatorDefault, fv, 2, &kCFTypeArrayCallBacks);
                    if (fc) {
                        CGFloat fl[] = { 0.0f, 1.0f };
                        CGGradientRef fg = CGGradientCreateWithColors(fs, fc, fl);
                        if (fg) {
                            // 从下缘往上 12pt 淡出（自底向上：0=有光, 1=透明）
                            CGContextDrawLinearGradient(ctx, fg,
                                CGPointMake(W / 2.0f, body.origin.y + body.size.height),
                                CGPointMake(W / 2.0f, body.origin.y + body.size.height - 12.0f), 0);
                            CGGradientRelease(fg);
                        }
                        CFRelease(fc);
                    }
                }
                if (f1) CGColorRelease(f1);
                if (f0) CGColorRelease(f0);
                CGColorSpaceRelease(fs);
            }
        }
    }
    CGContextRestoreGState(ctx);

    // 4) Outer hairline border.
    CGContextSetStrokeColorWithColor(ctx, [self colorWithHex:borderHex].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!img) return nil;
    // Caps: tail + corners protected (see geometry comment above).
    UIImage *stretch = [img stretchableImageWithLeftCapWidth:30 topCapHeight:40];
    if (!stretch) stretch = img;
    [cache setObject:stretch forKey:key];
    return stretch;
}

// --- Stretchable white card (menu rows / grouped cards) ------------------
// 48x48 template, radius 10, hairline border + inner top highlight.
// Caps 20/20 → corners fixed, middle stretches.
+ (UIImage *)stretchableCardBackgroundImage
{
    if (IsIOS7OrLater()) return nil; // iOS 7: plain rows, no cards
    
    NSString *key = [self isDarkMode] ? @"card_dark" : @"card_light";
    NSMutableDictionary *cache = [self _themeImageCache];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;

    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    CGFloat S = 48.0f;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(S, S), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    BOOL dark = [self isDarkMode];
    CGFloat r = 10.0f;

    // Baked drop shadow — thin so the 1px stretch streaks stay invisible.
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0f, 1.5f), 2.0f,
        [UIColor colorWithWhite:0.0f alpha:(dark ? 0.35f : 0.18f)].CGColor);
    CGContextSetFillColorWithColor(ctx, [self colorWithHex:
        (dark ? @"#2A2A2E" : @"#FFFFFF")].CGColor);
    UIBezierPath *shadowPath = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(1, 1, S - 2, S - 2) cornerRadius:r];
    CGContextAddPath(ctx, shadowPath.CGPath);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    // Body gradient (very subtle vertical shade).
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(1, 1, S - 2, S - 2) cornerRadius:r];
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    [self drawLinearGradientInRect:CGRectMake(1, 1, S - 2, S - 2) context:ctx
        topColor:[self colorWithHex:(dark ? @"#33333A" : @"#FFFFFF")]
        bottomColor:[self colorWithHex:(dark ? @"#232328" : @"#E9E9EC")]];
    // Inner top highlight.
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0f
        alpha:(dark ? 0.18f : 0.9f)].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextMoveToPoint(ctx, 6, 2.5f);
    CGContextAddLineToPoint(ctx, S - 6, 2.5f);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    // Hairline border.
    CGContextSetStrokeColorWithColor(ctx, [self colorWithHex:
        (dark ? @"#3C3C42" : @"#C9C9CF")].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!img) return nil;
    UIImage *stretch = [img stretchableImageWithLeftCapWidth:20 topCapHeight:20];
    if (!stretch) stretch = img;
    [cache setObject:stretch forKey:key];
    return stretch;
}

#pragma mark - v261206-MAT 材质三层（笔记13.20）

// 拉丝铝 tile：代码画细横线 + 固定噪声，预渲染成可平铺 pattern color。
// 深色压暗、浅色降不透明度提亮；主题切换时随 flushThemeImageCache 失效。
// 注意：iOS 7 扁平分支不动（保持系统原生外观），只给 iOS 6 拟物设备用。
+ (UIColor *)brushedAluminumPatternColor
{
    NSString *key = [self isDarkMode] ? @"aluPattern_dark" : @"aluPattern_light";
    NSMutableDictionary *cache = [self _themeImageCache];
    UIColor *cached = [cache objectForKey:key];
    if (cached) return cached;

    BOOL dark = [self isDarkMode];
    CGFloat S = 64.0f;   // 小 tile，平铺密度高（用户要"拉丝更细密"）
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(S, S), NO, 1.0f);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) { UIGraphicsEndImageContext(); return nil; }

    // v261208-UI: 去青灰泛绿 —— 原深色 #20292E / 浅色 #D9DFDA 的 G 通道
    // 比 R 高 6~9，暗底上读作"发青发绿"。压成中性银灰（R=G，微蓝收尾），
    // 保留拉丝纹理与明暗层级，只去色相偏斜。
    UIColor *base = dark ? [self colorWithHex:@"#2A2A2D"]
                         : [self colorWithHex:@"#DBDBDB"];
    [base setFill];
    CGContextFillRect(ctx, CGRectMake(0, 0, S, S));

    // 拉丝线：横向细线，沿垂直方向密排（密度×3 观感 → 每 1px 一条）。
    // 深色只给很低的白线 alpha（压暗），浅色给稍高 alpha 但整体底色已提亮。
    CGFloat lineAlpha = dark ? 0.045f : 0.10f;
    for (int y = 0; y < (int)S; y++) {
        // 固定噪声决定这条线的明暗，避免主题切换时纹理跳变
        uint8_t n = kNoiseCells[y % 24];
        CGFloat a = lineAlpha * (0.5f + (CGFloat)n / 24.0f);
        CGContextSetStrokeColorWithColor(ctx,
            [[UIColor colorWithWhite:(dark ? 0.75f : 1.0f) alpha:a] CGColor]);
        CGContextSetLineWidth(ctx, 0.5f);
        CGContextMoveToPoint(ctx, 0, y + 0.25f);
        CGContextAddLineToPoint(ctx, S, y + 0.25f);
        CGContextStrokePath(ctx);
    }
    // 顶部一层薄渐变：给平铺块一点方向光，避免死板
    [self drawLinearGradientInRect:CGRectMake(0, 0, S, S) context:ctx
        topColor:[UIColor colorWithWhite:1.0f alpha:(dark ? 0.04f : 0.12f)]
        bottomColor:[UIColor colorWithWhite:0.0f alpha:(dark ? 0.10f : 0.05f)]];

    UIImage *tile = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!tile) return nil;

    UIColor *pattern = [UIColor colorWithPatternImage:tile];
    if (pattern) [cache setObject:pattern forKey:key];
    return pattern;
}

// 亮起/熄灭语义色（仪表断电感）：亮起=青瓷背光，熄灭=暗态。
+ (UIColor *)readoutLitColor
{
    return [self _colorLight:@"#3E7868" dark:@"#4F8879"];
}

// v261206-BIG2 (笔记13.25): 菜单当前页高亮 —— 中性钢蓝灰，不刺眼。
+ (UIColor *)currentPageHighlightColor
{
    return [self _colorLight:@"#5A7086" dark:@"#3D5770"];
}
+ (UIColor *)readoutDimColor
{
    return [self _colorLight:@"#AAB6AF" dark:@"#39464A"];
}

// QQ 式紧挨分组行背景：奇偶交替的明暗，读作紧挨的一块板而非独立卡片。
+ (UIColor *)compactRowColorForIndex:(NSUInteger)index
{
    // v261208-UI: 去青灰泛绿 —— 原 #F7F8F5 / #20292D / #242E32 的 G 比 R 高
    // 9~10，暗底上发青。压成中性灰，只去色相偏斜，明暗层级不变。
    BOOL odd = (index % 2) == 1;
    return [self _colorLight:(odd ? @"#F7F7F7" : @"#FFFFFF")
                        dark:(odd ? @"#2A2A2C" : @"#2E2E31")];
}

// --- Stretchable recessed slot -------------------------------------------
// 32x32 template, radius 8: darker fill, inner TOP shadow line + inner
// BOTTOM light line → reads as a slot carved into the surface.
+ (UIImage *)stretchableRecessedSlotImage
{
    if (IsIOS7OrLater()) return nil; // iOS 7: system default UITextField
    
    NSString *key = [self isDarkMode] ? @"slot_dark" : @"slot_light";
    NSMutableDictionary *cache = [self _themeImageCache];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;

    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    CGFloat S = 32.0f;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(S, S), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    BOOL dark = [self isDarkMode];
    CGFloat r = 8.0f;
    CGRect rect = CGRectMake(1, 1, S - 2, S - 2);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                     cornerRadius:r];

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    [self drawLinearGradientInRect:rect context:ctx
        topColor:[self colorWithHex:(dark ? @"#101013" : @"#DCDCDF")]
        bottomColor:[self colorWithHex:(dark ? @"#1A1A1E" : @"#ECECEF")]];
    // Inner top shadow — the "depth" of the slot.
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:0.0f
        alpha:(dark ? 0.8f : 0.30f)].CGColor);
    CGContextSetLineWidth(ctx, 2.0f);
    CGContextMoveToPoint(ctx, 4, 2.0f);
    CGContextAddLineToPoint(ctx, S - 4, 2.0f);
    CGContextStrokePath(ctx);
    // Inner bottom light line.
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0f
        alpha:(dark ? 0.10f : 0.75f)].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextMoveToPoint(ctx, 4, S - 2.5f);
    CGContextAddLineToPoint(ctx, S - 4, S - 2.5f);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    // Outer hairline.
    CGContextSetStrokeColorWithColor(ctx, [self colorWithHex:
        (dark ? @"#000000" : @"#A8A8AE")].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!img) return nil;
    UIImage *stretch = [img stretchableImageWithLeftCapWidth:16 topCapHeight:16];
    if (!stretch) stretch = img;
    [cache setObject:stretch forKey:key];
    return stretch;
}

// --- Stretchable glass chip (recent-conversation strip) ------------------
// 56x34 template, radius 9, glass gradient + gloss + hairline. Caps 24/16.
+ (UIImage *)stretchableGlassChipImage
{
    if (IsIOS7OrLater()) return nil; // iOS 7: no chips
    
    NSString *key = [self isDarkMode] ? @"chip_dark" : @"chip_light";
    NSMutableDictionary *cache = [self _themeImageCache];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;

    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    CGFloat W = 56.0f, H = 34.0f;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(W, H), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    BOOL dark = [self isDarkMode];
    CGFloat r = 9.0f;
    CGRect rect = CGRectMake(1, 1, W - 2, H - 2);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                     cornerRadius:r];

    // Baked mini shadow.
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0f, 1.0f), 1.5f,
        [UIColor colorWithWhite:0.0f alpha:0.20f].CGColor);
    CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
    CGContextAddPath(ctx, path.CGPath);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    // Glass gradient body.
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    [self drawLinearGradientInRect:rect context:ctx
        topColor:[self colorWithHex:(dark ? @"#4A4A52" : @"#FFFFFF")]
        bottomColor:[self colorWithHex:(dark ? @"#26262C" : @"#D3D3D9")]];
    // Gloss top half.
    [self drawGlossInRect:CGRectMake(rect.origin.x, rect.origin.y,
                                     rect.size.width, rect.size.height * 0.5f)
                  context:ctx];
    CGContextRestoreGState(ctx);

    // Hairline border.
    CGContextSetStrokeColorWithColor(ctx, [self colorWithHex:
        (dark ? @"#55555C" : @"#AAAAB0")].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!img) return nil;
    UIImage *stretch = [img stretchableImageWithLeftCapWidth:24 topCapHeight:16];
    if (!stretch) stretch = img;
    [cache setObject:stretch forKey:key];
    return stretch;
}

// --- Leather top bar for the menu sheet -----------------------------------
// Full-width image (screen width x 64pt): 20pt status area + 44pt bar.
// Vertical graphite gradient + deterministic grain + double stitched
// hairline at the bottom edge. Drawn at REAL width (no horizontal
// stretch) so the grain doesn't smear.
+ (UIImage *)menuLeatherBarImage
{
    if (IsIOS7OrLater()) return nil; // iOS 7: no leather
    
    CGFloat W = [UIScreen mainScreen].bounds.size.width;
    if (W < 100) W = 320.0f;
    NSString *key = [NSString stringWithFormat:@"leatherbar_%.0f_%@",
                     W, [self isDarkMode] ? @"dark" : @"light"];
    NSMutableDictionary *cache = [self _themeImageCache];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;

    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    CGFloat H = 64.0f;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(W, H), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }

    // 3-stop graphite gradient (matches the app bar family, deeper).
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        CGColorRef c0 = CGColorRetain([self colorWithHex:@"#4A4A52"].CGColor);
        CGColorRef c1 = CGColorRetain([self colorWithHex:@"#2E2E34"].CGColor);
        CGColorRef c2 = CGColorRetain([self colorWithHex:@"#141418"].CGColor);
        if (c0 && c1 && c2) {
            const void *vals[] = { c0, c1, c2 };
            CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 3,
                                              &kCFTypeArrayCallBacks);
            if (colors) {
                CGFloat locs[] = { 0.0f, 0.5f, 1.0f };
                CGGradientRef grad = CGGradientCreateWithColors(space, colors, locs);
                if (grad) {
                    CGContextDrawLinearGradient(ctx, grad,
                        CGPointMake(0, 0), CGPointMake(0, H), 0);
                    CGGradientRelease(grad);
                }
                CFRelease(colors);
            }
        }
        if (c2) CGColorRelease(c2);
        if (c1) CGColorRelease(c1);
        if (c0) CGColorRelease(c0);
        CGColorSpaceRelease(space);
    }

    // Leather grain — deterministic noise dots, denser than paper.
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0f alpha:0.035f].CGColor);
    for (int i = 0; i < 24; i += 2) {
        CGFloat px = (CGFloat)kNoiseCells[i] * (W / 16.0f);
        CGFloat py = (CGFloat)kNoiseCells[i + 1] * (H / 16.0f);
        CGContextFillRect(ctx, CGRectMake(px, py, 2.0f, 2.0f));
    }
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0.0f alpha:0.16f].CGColor);
    for (int i = 0; i < 24; i += 2) {
        CGFloat px = (CGFloat)(kNoiseCells[i] + 1) * (W / 16.0f);
        CGFloat py = (CGFloat)(15 - kNoiseCells[i + 1]) * (H / 16.0f);
        CGContextFillRect(ctx, CGRectMake(px, py, 2.0f, 2.0f));
    }

    // Top 1px highlight + bottom stitched double hairline (light over
    // dark) — the classic bar edge treatment.
    CGFloat lineH = 1.0f / scale;
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:1.0f alpha:0.5f].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, 0, W, lineH));
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:0.85f].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, H - 2.0f * lineH, W, lineH));
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:1.0f alpha:0.22f].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, H - lineH, W, lineH));

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (img) [cache setObject:img forKey:key];
    return img;
}

// v261208-UI: 菜单项「按钮块」——中性银灰玻璃，无绿。普通态与按压态
// 都画成可拉伸模板（leftCap 小），深浅各一张缓存。只还原原生按钮块的
// 圆角/渐变/bevel 形态，不改布局。
static NSString * const kMenuCellBtnNormal = @"menuCellBtn_normal";
static NSString * const kMenuCellBtnPressed = @"menuCellBtn_pressed";

+ (UIImage *)_menuCellButtonImagePressed:(BOOL)pressed
{
    if (IsIOS7OrLater()) return nil;
    NSMutableDictionary *cache = [self _themeImageCache];
    NSString *key = pressed ? kMenuCellBtnPressed : kMenuCellBtnNormal;
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;

    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    CGFloat W = 40.0f, H = 42.0f;   // 拉伸中心区，左右各留 cap
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(W, H), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) { UIGraphicsEndImageContext(); return nil; }

    BOOL dark = [self isDarkMode];
    CGFloat r = 7.0f;
    CGRect rect = CGRectMake(0.5f, 1.0f, W - 1.0f, H - 2.0f);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:r];

    // 外阴影（按钮"浮起"）——按压态不画，读作沉下去。
    if (!pressed) {
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.0f), 1.2f,
            [UIColor colorWithWhite:0.0f alpha:(dark ? 0.45f : 0.20f)].CGColor);
        CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
        CGContextAddPath(ctx, path.CGPath);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);
    }

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    // 中性银灰 3 色标（R≈G≈B，无绿）；按压态整体压暗 + 上下翻转读作内凹。
    NSString *top = dark ? @"#46464B" : @"#FFFFFF";
    NSString *mid = dark ? @"#38383D" : @"#F1F1F3";
    NSString *bot = dark ? @"#2A2A2F" : @"#DEDEE2";
    if (pressed) {
        top = dark ? @"#26262A" : @"#D2D2D6";
        mid = dark ? @"#2E2E33" : @"#DDDDE1";
        bot = dark ? @"#3A3A3F" : @"#F0F0F2";
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        CGColorRef c0 = CGColorRetain([self colorWithHex:top].CGColor);
        CGColorRef c1 = CGColorRetain([self colorWithHex:mid].CGColor);
        CGColorRef c2 = CGColorRetain([self colorWithHex:bot].CGColor);
        if (c0 && c1 && c2) {
            const void *vals[] = { c0, c1, c2 };
            CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 3, &kCFTypeArrayCallBacks);
            if (colors) {
                CGFloat locs[] = { 0.0f, 0.48f, 1.0f };
                CGGradientRef grad = CGGradientCreateWithColors(space, colors, locs);
                if (grad) {
                    CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, rect.origin.y),
                                                CGPointMake(0, CGRectGetMaxY(rect)), 0);
                    CGGradientRelease(grad);
                }
                CFRelease(colors);
            }
        }
        if (c2) CGColorRelease(c2);
        if (c1) CGColorRelease(c1);
        if (c0) CGColorRelease(c0);
        CGColorSpaceRelease(space);
    }
    // 内高光 / 内阴影：按压态翻转。
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0f
        alpha:(pressed ? (dark ? 0.06f : 0.25f) : (dark ? 0.16f : 0.85f))].CGColor);
    CGContextFillRect(ctx, CGRectMake(4, rect.origin.y + 1, W - 8, 1));
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0.0f
        alpha:(pressed ? (dark ? 0.30f : 0.18f) : 0.12f)].CGColor);
    CGContextFillRect(ctx, CGRectMake(4, CGRectGetMaxY(rect) - 2, W - 8, 1));
    CGContextRestoreGState(ctx);

    // 描边：中性 hairline。
    CGContextSetStrokeColorWithColor(ctx, [self colorWithHex:
        (dark ? @"#1C1C20" : @"#B8B8BE")].CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    UIImage *stretch = [img stretchableImageWithLeftCapWidth:12 topCapHeight:12] ?: img;
    if (stretch) [cache setObject:stretch forKey:key];
    return stretch;
}

+ (UIImage *)menuCellButtonImage { return [self _menuCellButtonImagePressed:NO]; }
+ (UIImage *)menuCellButtonPressedImage { return [self _menuCellButtonImagePressed:YES]; }

// --- Messages-green glossy send button ------------------------------------
+ (UIImage *)greenGlassButtonImageOfSize:(CGSize)size
{
    if (IsIOS7OrLater()) return nil; // iOS 7: system default send button

    if (size.width < 2 || size.height < 2) return nil;
    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    // v261103-26: 加 2px 边距给外阴影
    CGSize renderSize = CGSizeMake(size.width, size.height + 2);
    UIGraphicsBeginImageContextWithOptions(renderSize, NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    CGFloat radius = 5.0f;
    CGRect rect = CGRectMake(0.5f, 0.5f, size.width - 1.0f, size.height - 1.0f);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                     cornerRadius:radius];

    // v261103-26: 1. 外阴影（drop shadow）
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.5f), 1.5f,
        [UIColor colorWithWhite:0.0f alpha:0.25f].CGColor);
    CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
    CGContextAddPath(ctx, path.CGPath);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    // v261103-26: 2. 主体（clip + 3 色标渐变 + gloss + 高光 + 内阴影）
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);

    // v261202-2: 拟物发送按钮接入 accent —— 用户反馈"扁平区换了主题色会变，
    // 拟物区发送按钮却固定蓝灰不动"。改为从当前 tintColor 派生亮/中/暗三档，
    // 保留原有玻璃结构（外阴影+gloss+内高光+内阴影），所以换主题时按钮
    // 从"蓝灰玻璃"变成"粉玻璃/绿玻璃"，质感不变、颜色跟主题走。
    // 派生用 HSB 提亮/压暗，避免固定 hex；iOS7+ 上方已 return，扁平分支不受影响。
    UIColor *baseTint = [self tintColor];
    UIColor *topTint = baseTint, *midTint = baseTint, *botTint = baseTint;
    CGFloat th = 0, ts = 0, tb = 0, ta = 0;
    if ([baseTint getHue:&th saturation:&ts brightness:&tb alpha:&ta]) {
        topTint = [UIColor colorWithHue:th saturation:ts
                             brightness:MIN(1.0f, tb + 0.12f) alpha:ta];
        botTint = [UIColor colorWithHue:th saturation:ts
                             brightness:MAX(0.0f, tb - 0.18f) alpha:ta];
    }
    midTint = baseTint;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        CGColorRef c0 = CGColorRetain(topTint.CGColor);
        CGColorRef c1 = CGColorRetain(midTint.CGColor);
        CGColorRef c2 = CGColorRetain(botTint.CGColor);
        if (c0 && c1 && c2) {
            const void *vals[] = { c0, c1, c2 };
            CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 3,
                                              &kCFTypeArrayCallBacks);
            if (colors) {
                CGFloat locs[] = { 0.0f, 0.48f, 1.0f };
                CGGradientRef grad = CGGradientCreateWithColors(space, colors, locs);
                if (grad) {
                    CGContextDrawLinearGradient(ctx, grad,
                        CGPointMake(0, 0), CGPointMake(0, size.height), 0);
                    CGGradientRelease(grad);
                }
                CFRelease(colors);
            }
        }
        if (c0) CGColorRelease(c0);
        if (c1) CGColorRelease(c1);
        if (c2) CGColorRelease(c2);
        CGColorSpaceRelease(space);
    }
    // Glossy top half.
    [self drawGlossInRect:CGRectMake(0, 0, size.width, size.height * 0.5f)
                  context:ctx];
    // Inner top highlight.
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:1.0f alpha:0.75f].CGColor);
    CGContextFillRect(ctx, CGRectMake(1, 1, size.width - 2, 1.0f));
    // v261103-26: 底部内阴影线
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0f alpha:0.12f].CGColor);
    CGContextFillRect(ctx, CGRectMake(1, size.height - 2.5f, size.width - 2, 1.0f));
    CGContextRestoreGState(ctx);

    // v261202-2: 描边与 accent 主体同源——从 tint 派生更暗一档，
    // 换主题时描边跟着变，保持"同色系玻璃"而非残留固定色。
    UIColor *edgeTint = [self darkerColor:baseTint by:0.32f];
    CGContextSetStrokeColorWithColor(ctx, edgeTint.CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;  // autoreleased
}

#pragma mark - v261205: 按下态物理反馈

+ (UIImage *)pressedImageFromNormalImage:(UIImage *)normal
                                    size:(CGSize)size
                                  accent:(BOOL)accent
{
    // iOS7+ 走系统扁平（alpha 变暗），不生成拟物按下图。
    if (IsIOS7OrLater()) return nil;
    if (!normal || size.width < 2 || size.height < 2) return nil;

    static NSCache *sPressedCache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sPressedCache = [[NSCache alloc] init];
        [sPressedCache setCountLimit:48];
    });
    NSString *key = [NSString stringWithFormat:@"%.0fx%.0f_%d",
                     size.width, size.height, accent ? 1 : 0];
    UIImage *cached = [sPressedCache objectForKey:key];
    if (cached) return cached;

    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale < 1) scale = 1;
    CGRect bounds = CGRectMake(0, 0, size.width, size.height);
    UIGraphicsBeginImageContextWithOptions(bounds.size, NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) { UIGraphicsEndImageContext(); return nil; }

    // 1) 画原图（normal 玻璃/铝质底）
    [normal drawInRect:bounds];

    // 2) 整体压暗一层（模拟按键沉入阴影）
    CGContextSetBlendMode(ctx, kCGBlendModeMultiply);
    [[UIColor colorWithWhite:0.72f alpha:1.0f] setFill];
    CGContextFillRect(ctx, bounds);

    // 3) 顶部内阴影（高光翻转：原来的顶部高光变成凹陷暗影）
    CGContextSetBlendMode(ctx, kCGBlendModeNormal);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (cs) {
        CGColorRef c0 = CGColorRetain([UIColor colorWithWhite:0.0f alpha:0.34f].CGColor);
        CGColorRef c1 = CGColorRetain([UIColor colorWithWhite:0.0f alpha:0.0f].CGColor);
        if (c0 && c1) {
            const void *vals[] = { c0, c1 };
            CFArrayRef colors = CFArrayCreate(kCFAllocatorDefault, vals, 2,
                                              &kCFTypeArrayCallBacks);
            if (colors) {
                CGFloat locs[] = { 0.0f, 1.0f };
                CGGradientRef grad = CGGradientCreateWithColors(cs, colors, locs);
                if (grad) {
                    // 只取顶部 12pt 的内阴影带
                    CGFloat bandH = MIN(12.0f, size.height * 0.5f);
                    CGContextSaveGState(ctx);
                    CGContextClipToRect(ctx, CGRectMake(0, 0, size.width, bandH));
                    CGContextDrawLinearGradient(ctx, grad,
                        CGPointMake(0, 0), CGPointMake(0, bandH), 0);
                    CGContextRestoreGState(ctx);
                    CGGradientRelease(grad);
                }
                CFRelease(colors);
            }
        }
        if (c1) CGColorRelease(c1);
        if (c0) CGColorRelease(c0);
        CGColorSpaceRelease(cs);
    }

    // 4) 底部一条微弱反光（凹陷下缘接光）
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:1.0f alpha:0.10f].CGColor);
    CGContextFillRect(ctx, CGRectMake(0, size.height - 1.0f, size.width, 1.0f));

    UIImage *pressed = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (pressed) [sPressedCache setObject:pressed forKey:key];
    return pressed;  // autoreleased
}

+ (void)applyPressedTransformToView:(UIView *)view highlighted:(BOOL)highlighted
{
    // iOS7+ 系统扁平：不做位移，交给调用方 alpha 处理。
    if (IsIOS7OrLater() || !view) return;
    // 内容下沉 1pt + 阴影收缩。用 transform 而非改 frame，避免影响布局。
    CGAffineTransform t = highlighted
        ? CGAffineTransformMakeTranslation(0.0f, 1.0f)
        : CGAffineTransformIdentity;
    if (!CGAffineTransformEqualToTransform(view.transform, t)) {
        view.transform = t;
    }
}

@end
