//
//  iOS6Theme.h
//  iOS6AIChat
//
//  Centralised visual primitives that recreate the iOS 6 "skeuomorphic"
//  look using only Core Graphics — no image assets required.
//
//  The theme is now DYNAMIC:
//    - Dark Mode toggle (persisted to NSUserDefaults)
//    - Font Size scaling (0.85x small / 1.0x default / 1.15x large /
//      1.3x x-large / 1.5x xx-large) for accessibility
//    - Premium palette: warm parchment + aged-leather bronze on light;
//      deep charcoal + warm amber on dark.
//

#import <UIKit/UIKit.h>

// v261025-31: runtime OS version check for dual-theme support.
// iOS 6 → skeuomorphic (gradients, textures, gloss).
// iOS 7+ → flat (solid colors, system defaults, no custom textures).
// Uses systemVersion (more reliable than NSFoundationVersionNumber which
// varies across iOS 7.x minor versions and may not match 1047.25 exactly).
static BOOL _iOS7OrLaterCache = NO;
static BOOL _iOS7CacheInit = NO;
static inline BOOL IsIOS7OrLater(void) {
    if (!_iOS7CacheInit) {
        _iOS7OrLaterCache = ([[[UIDevice currentDevice] systemVersion] floatValue] >= 7.0f);
        _iOS7CacheInit = YES;
        NSLog(@"[Theme] iOS version: %@, IsIOS7OrLater=%d",
              [[UIDevice currentDevice] systemVersion], _iOS7OrLaterCache);
    }
    return _iOS7OrLaterCache;
}

typedef enum {
    iOS6ThemeFontSizeSmall  = 0,  // 0.85x
    iOS6ThemeFontSizeMedium = 1,  // 1.0x
    iOS6ThemeFontSizeLarge  = 2,  // 1.15x
    iOS6ThemeFontSizeXLarge = 3,  // 1.3x
    iOS6ThemeFontSizeXXLarge = 4 // 1.5x
} iOS6ThemeFontSize;

@interface iOS6Theme : NSObject

// === Mode toggles (persisted to NSUserDefaults) =========================

// Dark mode — YES uses the dark palette, NO uses the light palette.
+ (BOOL)isDarkMode;
+ (void)setDarkMode:(BOOL)enabled;

// YES on iOS 7+ → flat design language (no gloss, gradients, textures or
// drop shadows). NO on iOS 6 → full skeuomorphic treatment.
+ (BOOL)isFlatUI;

// Status-bar glyph style that matches the current bar palette on the
// running OS (iOS 6 uses the legacy constants, iOS 7+ uses LightContent
// for dark mode and Default for light mode).
+ (UIStatusBarStyle)statusBarStyleForTheme;

// Safe wrapper for UITextView.textContainerInset (iOS 7+ API). Using
// performSelector:withObject: with an NSValue is an ABI mismatch on ARM
// (UIEdgeInsets is a struct) — this routes it through NSInvocation.
+ (void)applyTextContainerInset:(UIEdgeInsets)insets
                     toTextView:(UITextView *)textView;

// Font size scale (0.85x .. 1.5x). Persisted to NSUserDefaults.
+ (iOS6ThemeFontSize)fontSize;
+ (void)setFontSize:(iOS6ThemeFontSize)size;

// Convenience — returns base * scale, rounded to nearest 0.5pt.
+ (CGFloat)fontPointSizeForBase:(CGFloat)base;

// v261116-5: 6 预设主题色
typedef enum {
    iOS6ThemeColorBlue   = 0,  // 默认蓝
    iOS6ThemeColorGreen  = 1,  // 森林绿
    iOS6ThemeColorOrange = 2,  // 暖橙
    iOS6ThemeColorPink   = 3,  // 樱花粉
    iOS6ThemeColorPurple = 4,  // 优雅紫
    iOS6ThemeColorTeal   = 5   // 青绿
} iOS6ThemeAccentColor;

+ (iOS6ThemeAccentColor)accentColorIndex;
+ (void)setAccentColorIndex:(iOS6ThemeAccentColor)idx;
+ (NSArray *)accentColorNames;  // 6 个中文名
+ (NSString *)accentColorName:(iOS6ThemeAccentColor)idx;

// === Colours (auto-switches with dark mode) =============================

+ (UIColor *)tintColor;              // accent / buttons / links
+ (UIColor *)navbarTopColor;
+ (UIColor *)navbarBottomColor;
+ (UIColor *)tabbarTopColor;
+ (UIColor *)tabbarBottomColor;
+ (UIColor *)pinstripeColor;
+ (UIColor *)pinstripeBackground;
+ (UIColor *)bubbleUserColor;
+ (UIColor *)bubbleUserBorderColor;
+ (UIColor *)bubbleAssistantColor;
+ (UIColor *)bubbleAssistantBorderColor;
// AI answer panel fill. On iOS 6 this is the same white glass card as
// bubbleAssistantColor; on iOS 7+ it is a flat card that stays visible on
// the grey/dark flat chat backdrop without a shadow.
+ (UIColor *)assistantPanelColor;
+ (UIColor *)textColor;
+ (UIColor *)secondaryTextColor;
+ (UIColor *)codeBackgroundColor;            // 代码块凹槽底（冷青灰）
+ (UIColor *)inlineCodeBackgroundColor;      // 行内代码玻璃 chip 底（淡青）
+ (UIColor *)codeBorderColor;

// === Form / control colors (dark mode-aware) ===========================
// These cover UISegmentedControl, UIStepper, UITextField, UIButton etc.
// Without explicit colors, iOS 6 system controls fall back to light grey
// even in dark mode — making them invisible against the dark background.

+ (UIColor *)inputFieldBackgroundColor;        // text field / text view fill
+ (UIColor *)inputFieldBorderColor;            // text field / text view border
+ (UIColor *)inputFieldTextColor;              // text in input fields
+ (UIColor *)inputFieldPlaceholderColor;       // placeholder grey
+ (UIColor *)controlBackgroundColor;           // segmented / stepper background
+ (UIColor *)controlSelectedBackgroundColor;   // selected segment fill
+ (UIColor *)controlNormalBackgroundColor;     // unselected segment fill
+ (UIColor *)hairlineColor;                    // thin separator line
+ (UIColor *)buttonBackgroundColor;            // custom rounded button bg
+ (UIColor *)buttonSelectedBackgroundColor;    // pressed/selected state
+ (UIColor *)thinkingBackgroundColor;          // reasoning block bg (subtle)
+ (UIColor *)thinkingBorderColor;              // reasoning block border

// === iOS 6 bar system (App Store / Music style) ========================

// Rich bar background image: 1px top highlight line + 1px bevel dark line
// + 3-stop vertical gradient + 1px bottom shadow line.
// Dark (App Store black metal): #454545 → #2A2A2C → #131313
// Light (Music silver):         #FAFAFB → #DEDEE0 → #B4B4B9
+ (UIImage *)barBackgroundImageWithHeight:(CGFloat)height;

// Composer (input toolbar) bar colors — slightly darker/flatter than the
// tab bar so the two bands read as distinct chrome pieces (iOS 6 Messages
// style). Dark: #333335 → #202022; light: #E4E4E6 → #CDCDD1.
+ (UIColor *)composerBarTopColor;
+ (UIColor *)composerBarBottomColor;

// Composer input field — "inset black glass" look (darker than the bar).
+ (UIColor *)composerFieldBackgroundColor;
+ (UIColor *)composerFieldBorderColor;

// Tab bar selection colors (App Store reference):
//   selected icon  = saturated iOS blue (#3FA8E8 dark / #3E7FD0 light)
//   selected label = white (dark) / blue (light)
//   normal  label  = bright readable grey (NOT the murky default)
+ (UIColor *)tabBarSelectedTintColor;
+ (UIColor *)tabBarNormalTitleColor;
+ (UIColor *)tabBarSelectedTitleColor;

// Style one tab item (label colors). Call after creating each UITabBarItem.
+ (void)styleTabBarItem:(UITabBarItem *)item;

// Glassy button images for the composer (drawn once, reused):
//   neutral = bar-colored bordered glass; accent = saturated blue glass.
+ (UIImage *)glassButtonImageOfSize:(CGSize)size accent:(BOOL)accent;

// v261206-BIG: 胶囊/圆形键帽玻璃按钮图。背景图本身就画成两端半圆（或圆），
// 调用方不要另设 layer.cornerRadius=masksToBounds——那会裁掉背景图的圆角与
// 外阴影、四角出透明缺口（v261129-4 砍胶囊的历史 bug）。
//   style: 0=胶囊(两端半圆), 1=圆形(正方形时即圆键帽)
//   accent=YES 用蓝玻璃，NO 用中性玻璃，green=YES 用发送绿玻璃。
+ (UIImage *)pillButtonImageOfSize:(CGSize)size
                             round:(BOOL)round
                            accent:(BOOL)accent
                             green:(BOOL)green;

// === v261025-4 skeuomorphic texture factories ===========================
// All images below are DRAWN ONCE and cached statically (flushed on theme
// change via flushThemeImageCache). They are pre-rendered so no per-frame
// CoreGraphics work happens during scrolling — this is the iPhone 3GS
// performance strategy: pay the texture cost once, blit forever after.

// Flush every cached texture (called automatically on dark-mode toggle;
// also call manually if you change anything that affects baked colors).
+ (void)flushThemeImageCache;

// Messages-style chat backdrop — fine paper texture as a repeating
// pattern color (light: dove-blue paper; dark: charcoal grain).
+ (UIColor *)chatBackgroundPatternColor;

// Pre-rendered STRETCHABLE chat bubble (iOS 6 Messages reference):
// gradient body + fixed-height gloss band + 1px inner top highlight +
// 1px border + baked soft drop shadow + tail (user: bottom-right,
// assistant: bottom-left). Use drawInRect: with the full bubble frame.
+ (UIImage *)stretchableBubbleImageForUser:(BOOL)isUser;

// Stretchable white "card" background for menu rows (rounded corners,
// hairline border, inner top highlight — iOS 6 grouped-card look).
+ (UIImage *)stretchableCardBackgroundImage;

// v261206-MAT: 拉丝铝菜单底（笔记13.20 材质三层之"金属外壳"）。
// 代码画细横线 + 固定噪声模拟阳极氧化铝，预渲染成可平铺 pattern，深浅各一套：
//   深色 = 压暗（alpha 低、色深），浅色 = 降不透明度 + 提亮。
// 零外部图片依赖、零打包改动，主题切换时随 flushThemeImageCache 一起失效。
+ (UIColor *)brushedAluminumPatternColor;

// v261206-MAT: "亮起 / 熄灭"语义色（笔记13.20 仪表断电感）。
// 亮起 = 青瓷背光（分组标题块/当前项），熄灭 = 暗态（折叠时隐藏的历史区）。
+ (UIColor *)readoutLitColor;

// v261206-BIG2 (笔记13.25): 菜单"当前页"高亮色 —— 中性钢蓝灰，替代刺眼的青瓷绿。
+ (UIColor *)currentPageHighlightColor;
+ (UIColor *)readoutDimColor;

// v261206-MAT: QQ 式紧挨分组行背景（明暗交替，无卡片留缝）。
// 返回对应行的纯色 fill，奇偶行交替，配合 hairline 分隔。
+ (UIColor *)compactRowColorForIndex:(NSUInteger)index;

// Stretchable recessed slot (dark inner shadow top, light inner line
// bottom) — search field + bottom strip backdrop on the menu sheet.
+ (UIImage *)stretchableRecessedSlotImage;

// Stretchable glass chip for the horizontally scrolling recent-
// conversation strip (like the Reminders date strip).
+ (UIImage *)stretchableGlassChipImage;

// Full-width leather top bar for the menu sheet (status bar + 44pt bar),
// with vertical gradient + noise grain + stitched bottom hairline.
+ (UIImage *)menuLeatherBarImage;

// v261208-UI: 菜单项「按钮块」背景（中性银灰玻璃，无绿）+ 拟物按压态。
// 可拉伸 1pt-cap 图，普通态圆角+3色渐变+bevel，高亮态内凹压暗。
// iOS7+ 返回 nil（保持系统扁平）。
+ (UIImage *)menuCellButtonImage;
+ (UIImage *)menuCellButtonPressedImage;

// Messages-green glossy send button (drawn at exact size like the other
// glass buttons — green glass + gloss + darker green hairline).
+ (UIImage *)greenGlassButtonImageOfSize:(CGSize)size;

// Internal: create a grey gradient bar background image.
// Called by AppDelegate for navbar, iOS6Theme for tabbar.
+ (UIImage *)_barGradientImageWithHeight:(CGFloat)height;

// Tint for bar items (navbar buttons, selected tab icon).
// Light: steel blue (Music app). Dark: light grey (App Store/iTunes).
+ (UIColor *)barItemTintColor;

// === Drawing helpers ===================================================

+ (void)drawLinearGradientInRect:(CGRect)rect
                          context:(CGContextRef)ctx
                          topColor:(UIColor *)top
                       bottomColor:(UIColor *)bottom;

+ (void)drawGlossInRect:(CGRect)rect context:(CGContextRef)ctx;
+ (void)drawInnerHighlightInRect:(CGRect)rect context:(CGContextRef)ctx;
+ (void)drawOuterHairlineInRect:(CGRect)rect context:(CGContextRef)ctx color:(UIColor *)color;

+ (void)fillRoundedButtonBackgroundInRect:(CGRect)rect
                                   context:(CGContextRef)ctx
                                  tintColor:(UIColor *)tint
                                 highlighted:(BOOL)highlighted;

// v261025-7: custom TRANSPARENT section header / footer views for grouped
// tables. iOS 6's system-drawn grouped headers/footers have an opaque
// LIGHT background strip — in dark mode these show up as jarring white
// bars behind the section titles (user-reported "每个文字都有白色背景").
// Every grouped table in the app now uses these instead of the plain
// titleForHeader/Footer strings.
+ (UIView *)groupedSectionHeaderViewWithTitle:(NSString *)title
                                        width:(CGFloat)width;
+ (UIView *)groupedSectionFooterViewWithTitle:(NSString *)title
                                        width:(CGFloat)width;
+ (CGFloat)groupedSectionFooterHeightForTitle:(NSString *)title
                                        width:(CGFloat)width;

// v261208-UI: 抽屉菜单分组栏（iFile/QQ 满幅渐变条）——theme-aware。
// iOS6 用深浅自绘渐变条替代系统原生浅色条（原生条在深色下是白条，突兀）；
// iOS7+ 返回 nil 走系统默认。传入 title 与整行宽度，高度内部固定 22pt。
+ (UIView *)menuSectionBarViewWithTitle:(NSString *)title
                                  width:(CGFloat)width;

// === UIKit chrome styling ==============================================

+ (void)styleNavigationController:(UINavigationController *)nav
                            title:(NSString *)title
                       systemIcon:(UITabBarSystemItem)systemIcon;

+ (void)styleTabBarController:(UITabBarController *)tbc;

// === Colour helpers ====================================================

+ (UIColor *)darkerColor:(UIColor *)color by:(CGFloat)amount;
+ (UIColor *)colorWithHex:(NSString *)hex;       // "#RRGGBB" / "RRGGBB"
+ (NSString *)hexFromColor:(UIColor *)color;

// === v261202: Semantic design tokens (概念稿对齐) ======================
// 用途：把散落在各文件的硬编码颜色/字号收拢到统一语义层。
// 全部自动跟随 深浅模式 + 6 套 accent 主题 + 字体缩放。
// 纯增量 API —— 不改任何既有方法的行为。

// 纸卡 / 聊天面板（AI 回答卡、工具卡底、引用底）
+ (UIColor *)paperTopColor;
+ (UIColor *)paperBottomColor;
+ (UIColor *)paperBorderColor;
+ (UIColor *)chatBackgroundColor;
+ (UIColor *)chatTextColor;
+ (UIColor *)chatTextSubColor;
+ (UIColor *)quoteTextColor;   // v261203-7: 引用块正文（比 sub 亮一档）
+ (UIColor *)badgeColor;       // v261203-9: 未读/待发角标（固定橙，不随 accent）

// 深色终端代码块（无论深浅主题，代码窗都是深底浅字，像概念稿）
+ (UIColor *)codeTerminalBgColor;
+ (UIColor *)codeTerminalHeadColor;
+ (UIColor *)codeTerminalTextColor;
+ (UIColor *)codeTerminalBorderColor;
+ (UIColor *)codeTerminalGutterColor;   // 行号列
+ (UIColor *)codeWindowRedColor;        // 窗口三色灯
+ (UIColor *)codeWindowYellowColor;
+ (UIColor *)codeWindowGreenColor;

// 语法高亮 token（深浅同色，跟随概念稿）
+ (UIColor *)syntaxKeyColor;
+ (UIColor *)syntaxStringColor;
+ (UIColor *)syntaxCommentColor;
+ (UIColor *)syntaxNumberColor;
+ (UIColor *)syntaxTypeColor;

// 引用 / 金属按钮 / 工具卡
+ (UIColor *)quoteBackgroundColor;
+ (UIColor *)quoteBarColor;
+ (UIColor *)metalTopColor;
+ (UIColor *)metalBottomColor;
+ (UIColor *)metalBorderColor;
+ (UIColor *)toolCardBgColor;
+ (UIColor *)toolCardBorderColor;
// v261205-READOUT（笔记13.8）：仪器读数发光色
+ (UIColor *)readoutLiveColor;
+ (UIColor *)readoutDoneColor;

// accent 的深浅两档（工具名、状态灯、强调文字）
+ (UIColor *)accentDeepColor;

// === v261204: 结构层 token（概念稿三栏 / 头像 / 材质）====================
// 金属标题栏（iOS5/6 拟物；iOS7+ 走系统扁平，不用这组）
+ (UIColor *)titlebarTopColor;
+ (UIColor *)titlebarBottomColor;
+ (UIColor *)titlebarTextColor;
+ (UIColor *)titlebarBorderColor;
// 深色侧栏（会话列表 / 抽屉）
+ (UIColor *)sidebarTopColor;
+ (UIColor *)sidebarBottomColor;
+ (UIColor *)sidebarTextColor;
+ (UIColor *)sidebarSubColor;
+ (UIColor *)sidebarLineColor;
// 头像铭牌（AI 固定青瓷语义色，用户固定暖橙；均不随 accent）
+ (UIColor *)avatarAITopColor;
+ (UIColor *)avatarAIBottomColor;
+ (UIColor *)avatarAITextColor;
+ (UIColor *)avatarUserTopColor;
+ (UIColor *)avatarUserBottomColor;
+ (UIColor *)avatarUserTextColor;
// 阳极氧化铝结构件（区别于 accent 主题色 —— 换主题≠换材质）
+ (UIColor *)aluminumTopColor;
+ (UIColor *)aluminumBottomColor;
+ (UIColor *)aluminumBorderColor;

// v261205: 按下态物理反馈 —— 把 normal 图转成"下沉"的 highlighted 图。
// 预渲染一次并缓存（按 size+是否accent 分键）；iOS7+ 返回 nil（用系统扁平 alpha）。
// 效果：整体压暗 + 顶部内阴影（高光翻转）+ 底部微弱反光，模拟物理按下。
+ (UIImage *)pressedImageFromNormalImage:(UIImage *)normal
                                    size:(CGSize)size
                                  accent:(BOOL)accent;
// 把一个 view 的按下变换参数（内容下沉 1pt + 阴影收缩）应用到 layer；
// highlight=YES 按下，NO 复位。iOS5/6 拟物才生效，iOS7+ 空操作。
+ (void)applyPressedTransformToView:(UIView *)view highlighted:(BOOL)highlighted;

// Type scale（pt，已乘字体缩放）
+ (CGFloat)typeH1;
+ (CGFloat)typeH2;
+ (CGFloat)typeH3;
+ (CGFloat)typeBody;
+ (CGFloat)typeCaption;
+ (CGFloat)typeMono;

// Spacing 基准（pt）
+ (CGFloat)space1;  // 4
+ (CGFloat)space2;  // 8
+ (CGFloat)space3;  // 12
+ (CGFloat)space4;  // 16
+ (CGFloat)space6;  // 22

// === v261217: 2011 经典拟物页面材质（仅 iOS5/6；iOS7+ 自动降级）=========
+ (BOOL)isClassic2011UI;
+ (UIColor *)classicLeatherBackgroundColor;   // 平铺皮革 pattern（固定深棕）
+ (UIColor *)classicPaperColor;                // 象牙纸 A #FBF6E9
+ (UIColor *)classicPaperAltColor;             // 象牙纸 B #F6EEDC
+ (UIColor *)classicInkColor;                  // 纸面正文墨色 #3C3327
+ (UIColor *)classicSubInkColor;               // 纸面次要文字 #7A6B52
+ (UIColor *)classicBrassColor;                // 皮革上的黄铜标题 #B39B76
+ (UIColor *)classicCardBorderColor;           // 纸卡边框 #B8A682
+ (UIColor *)classicPageCellColor;             // 页面单元格纸色（暗色模式沿用暗卡）
+ (UIView *)classicSectionHeaderViewWithTitle:(NSString *)title width:(CGFloat)width;
+ (UIView *)classicSectionFooterViewWithTitle:(NSString *)title width:(CGFloat)width;

@end
