//
//  MarkdownParser.m
//  iOS6AIChat
//
//  Comprehensive Markdown → NSAttributedString renderer for iOS 6+.
//  Supports:
//
//  Block-level:
//    # / ## / ### / #### / ##### / ######   headings (6 levels)
//    ```...```                              fenced code blocks
//    > ...                                  blockquotes
//    - / * / +                              unordered lists (nested)
//    1. / 2. / ...                           ordered lists
//    | a | b |                              tables
//    |---|---|
//    $$...$$                                 math display blocks
//    --- / *** / ___                         horizontal rules
//    (blank line)                           paragraph break
//
//  Inline:
//    **bold**  __bold__
//    *italic*  _italic_   (but _xxx_ conflicts with underline — we use <u> tag)
//    ***bold italic***
//    `inline code`
//    ~~strikethrough~~
//    <u>underline</u>
//    [label](url)
//    $inline math$
//    \X                                      escape next char
//
//  iOS 6 NSAttributedString attributes used:
//    NSFontAttributeName (bold / italic / mono / heading sizes)
//    NSForegroundColorAttributeName
//    NSBackgroundColorAttributeName (code blocks)
//    NSUnderlineStyleAttributeName
//    NSStrikethroughStyleAttributeName (iOS 6+ — verified in UIKit headers)
//    NSLinkAttributeName (iOS 7+ — falls back to underline + tint on iOS 6)
//

#import "MarkdownParser.h"
#import "iOS6Theme.h"
#import "NSDataBase64.h"   // v261103-42: markdown 图片 base64 解码
#include <string.h>        // v261202: 语法高亮关键字查表

// v261202-2 性能优化：base64 内联图片解码缓存。
// 流式消息每个 chunk 都会全量重解析 Markdown（renderedAttr 缓存因 content
// 长度变化必定 MISS），同一张 data:image 图会被反复 base64 解码 + UIImage
// 解码（同步、主线程、昂贵）。按 base64 串做 key 缓存解码后的 UIImage，
// 命中即跳过解码，显著改善含图长消息的流式流畅度。
static NSCache *gMarkdownImageCache = nil;
static void MDImageCacheInit(void) {
    if (gMarkdownImageCache) return;
    gMarkdownImageCache = [[NSCache alloc] init];
    [gMarkdownImageCache setCountLimit:32];
    [gMarkdownImageCache setTotalCostLimit:8 * 1024 * 1024];  // 8MB cap
}

// Helper macro: append a string with given attributes.
static void AppendAttrString(NSMutableAttributedString *out,
                              NSString *text,
                              UIFont *font,
                              UIColor *fg,
                              UIColor *bg,
                              NSInteger underline,
                              NSInteger strikethrough)
{
    if (!text || text.length == 0) return;
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    if (font) [attrs setObject:font forKey:NSFontAttributeName];
    if (fg) [attrs setObject:fg forKey:NSForegroundColorAttributeName];
    if (bg) [attrs setObject:bg forKey:NSBackgroundColorAttributeName];
    if (underline > 0) [attrs setObject:@(underline) forKey:NSUnderlineStyleAttributeName];
    if (strikethrough > 0) {
        // NSStrikethroughStyleAttributeName is iOS 7+ — NOT declared in the
        // iOS 6 SDK headers. Instead, we prepend U+0336 (combining long
        // stroke overlay) before each character. This produces a visible
        // strikethrough that works on iOS 6 as well as iOS 7+.
        NSMutableString *st = [NSMutableString string];
        for (NSUInteger k = 0; k < text.length; k++) {
            unichar ch = [text characterAtIndex:k];
            // Skip combining chars / whitespace (don't strike through them).
            if (ch == ' ' || ch == '\t' || ch == '\n') {
                [st appendFormat:@"%C", ch];
            } else {
                [st appendFormat:@"%@%C", [NSString stringWithCharacters:(const unichar[]){0x0336} length:1], ch];
            }
        }
        text = st;
    }
    [out appendAttributedString:[[[NSAttributedString alloc]
                                    initWithString:text attributes:attrs] autorelease]];
}

// v261207-B82：轻量 LaTeX 子集 → 可读数学显示串（笔记：数学符号衬线体渲染）。
// iOS5/6 没有 MathML/CoreText 公式排版，这里用 Unicode 数学符号 + 上下标字符
// 做低成本近似，全部落在衬线体（Times New Roman）字形覆盖内；衬线体缺字时由
// 系统 fallback 到 Helvetica。只做纯字符串替换，不增行、不改行数 —— 渲染串与
// boundingRect 测量串同源，流式到完成不会因公式跳高。
// 支持：希腊字母、常见运算符/关系符、\frac{a}{b}→a/b、\sqrt{}→√、^{上标}/_{下标}。
static NSString *_MDMathDisplay(NSString *src)
{
    if (!src || src.length == 0) return src ?: @"";
    NSMutableString *s = [NSMutableString stringWithString:src];

    // 1) 命令 → Unicode（长命令在前，避免前缀误替换）
    struct { const char *cmd; const char *sym; } kRep[] = {
        {"\\times","×"},{"\\cdot","·"},{"\\div","÷"},{"\\pm","±"},{"\\mp","∓"},
        {"\\leq","≤"},{"\\geq","≥"},{"\\ge","≥"},{"\\le","≤"},{"\\neq","≠"},{"\\ne","≠"},
        {"\\approx","≈"},{"\\equiv","≡"},{"\\sim","∼"},{"\\propto","∝"},
        {"\\infty","∞"},{"\\sum","∑"},{"\\prod","∏"},{"\\int","∫"},{"\\oint","∮"},
        {"\\partial","∂"},{"\\nabla","∇"},{"\\sqrt","√"},{"\\rightarrow","→"},
        {"\\to","→"},{"\\leftarrow","←"},{"\\Rightarrow","⇒"},{"\\Leftarrow","⇐"},
        {"\\leftrightarrow","↔"},{"\\ldots","…"},{"\\cdots","⋯"},{"\\cdot","·"},
        {"\\alpha","α"},{"\\beta","β"},{"\\gamma","γ"},{"\\delta","δ"},
        {"\\epsilon","ε"},{"\\varepsilon","ε"},{"\\zeta","ζ"},{"\\eta","η"},
        {"\\theta","θ"},{"\\vartheta","ϑ"},{"\\iota","ι"},{"\\kappa","κ"},
        {"\\lambda","λ"},{"\\mu","μ"},{"\\nu","ν"},{"\\xi","ξ"},
        {"\\pi","π"},{"\\rho","ρ"},{"\\sigma","σ"},{"\\tau","τ"},
        {"\\upsilon","υ"},{"\\phi","φ"},{"\\varphi","ϕ"},{"\\chi","χ"},
        {"\\psi","ψ"},{"\\omega","ω"},
        {"\\Gamma","Γ"},{"\\Delta","Δ"},{"\\Theta","Θ"},{"\\Lambda","Λ"},
        {"\\Xi","Ξ"},{"\\Pi","Π"},{"\\Sigma","Σ"},{"\\Phi","Φ"},{"\\Psi","Ψ"},{"\\Omega","Ω"},
    };
    for (NSUInteger k = 0; k < sizeof(kRep)/sizeof(kRep[0]); k++) {
        NSString *cmd = [NSString stringWithUTF8String:kRep[k].cmd];
        NSString *sym = [NSString stringWithUTF8String:kRep[k].sym];
        [s replaceOccurrencesOfString:cmd withString:sym
                              options:0 range:NSMakeRange(0, s.length)];
    }

    // 2) \frac{a}{b} → (a)/(b)：非递归、限深的简单括号配平扫描
    for (NSUInteger pass = 0; pass < 3; pass++) {
        NSRange fr = [s rangeOfString:@"\\frac"];
        if (fr.location == NSNotFound) break;
        NSUInteger p = fr.location + fr.length;
        while (p < s.length && [s characterAtIndex:p] == ' ') p++;
        if (p >= s.length || [s characterAtIndex:p] != '{') break;
        NSUInteger a0 = p + 1, a = a0, depth = 1;
        while (a < s.length && depth > 0) {
            unichar ch = [s characterAtIndex:a];
            if (ch == '{') depth++;
            else if (ch == '}') depth--;
            a++;
        }
        if (depth != 0) break;
        NSString *num = [s substringWithRange:NSMakeRange(a0, (a - 1) - a0)];
        NSUInteger b = a;
        while (b < s.length && [s characterAtIndex:b] == ' ') b++;
        if (b >= s.length || [s characterAtIndex:b] != '{') break;
        NSUInteger b0 = b + 1, q = b0; depth = 1;
        while (q < s.length && depth > 0) {
            unichar ch = [s characterAtIndex:q];
            if (ch == '{') depth++;
            else if (ch == '}') depth--;
            q++;
        }
        if (depth != 0) break;
        NSString *den = [s substringWithRange:NSMakeRange(b0, (q - 1) - b0)];
        NSString *repl = [NSString stringWithFormat:@"(%@)/(%@)",
                          _MDMathDisplay(num) ?: num, _MDMathDisplay(den) ?: den];
        [s replaceCharactersInRange:NSMakeRange(fr.location, q - fr.location)
                         withString:repl];
    }

    // 3) 上标 ^{..}/^x、下标 _{..}/_x → Unicode 上下标字符
    //    数字与常见拉丁/符号有现成字形；映射不到的保留原字符（退化为同级显示，仍可读）。
    const unichar supNum[] = {0x2070,0x00B9,0x00B2,0x00B3,0x2074,0x2075,0x2076,0x2077,0x2078,0x2079};
    const unichar subNum[] = {0x2080,0x2081,0x2082,0x2083,0x2084,0x2085,0x2086,0x2087,0x2088,0x2089};
    NSUInteger i = 0;
    while (i < s.length) {
        unichar ch = [s characterAtIndex:i];
        if (ch == '^' || ch == '_') {
            BOOL sup = (ch == '^');
            NSUInteger j = i + 1;
            NSString *body = nil; NSUInteger consumed = 0;
            if (j < s.length && [s characterAtIndex:j] == '{') {
                NSUInteger k = j + 1, d = 1;
                while (k < s.length && d > 0) {
                    unichar t = [s characterAtIndex:k];
                    if (t == '{') d++; else if (t == '}') d--;
                    k++;
                }
                if (d == 0) { body = [s substringWithRange:NSMakeRange(j + 1, k - 1 - (j + 1))]; consumed = k - i; }
            } else if (j < s.length) {
                NSUInteger k = j;
                while (k < s.length && [s characterAtIndex:k] > 0x20 &&
                       [s characterAtIndex:k] != '^' && [s characterAtIndex:k] != '_' &&
                       [s characterAtIndex:k] != ' ') k++;
                body = [s substringWithRange:NSMakeRange(j, k - j)]; consumed = k - i;
            }
            if (body && consumed > 0) {
                NSMutableString *cv = [NSMutableString stringWithCapacity:body.length];
                for (NSUInteger m = 0; m < body.length; m++) {
                    unichar c = [body characterAtIndex:m];
                    if (c >= '0' && c <= '9') {
                        unichar digitGlyph = sup ? supNum[c-'0'] : subNum[c-'0'];
                        [cv appendFormat:@"%C", digitGlyph];
                    }
                    else if (c == '+') [cv appendString:sup ? @"⁺" : @"₊"];
                    else if (c == '-') [cv appendString:sup ? @"⁻" : @"₋"];
                    else if (c == '=') [cv appendString:sup ? @"⁼" : @"₌"];
                    else if (sup && c == 'n') [cv appendString:@"ⁿ"];
                    else [cv appendFormat:@"%C", c];
                }
                [s replaceCharactersInRange:NSMakeRange(i, consumed) withString:cv];
                i += cv.length;
                continue;
            }
        }
        i++;
    }

    // 4) 去掉残留花括号与反斜杠转义空格
    [s replaceOccurrencesOfString:@"{" withString:@"" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"}" withString:@"" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\\ " withString:@" " options:0 range:NSMakeRange(0, s.length)];
    return s;
}

// 数学衬线字体：Times New Roman（数学排版正统选择），缺字回退 Georgia→baseFont。
static UIFont *_MDMathFont(UIFont *baseFont)
{
    UIFont *f = [UIFont fontWithName:@"Times New Roman" size:baseFont.pointSize + 1];
    if (!f) f = [UIFont fontWithName:@"Georgia" size:baseFont.pointSize + 1];
    return f ?: baseFont;
}

// v261202: 轻量语法高亮 tokenizer —— 纯字符扫描，iOS5 兼容（不用 NSRegularExpression
// 的 API 名称更少的坑）。只按 token 段上色，不改变字符内容与长度，因此
// attributed string 的行数/高度与无高亮时完全一致 —— 测量路径与渲染路径天然同步。
// 支持：行注释 // #、块注释 /* */、字符串 " ' `、数字、关键字、类型。
static const char *kSynKeywords[] = {
    "if","else","for","while","do","switch","case","default","break","continue",
    "return","function","var","let","const","class","def","import","from","new",
    "try","catch","throw","finally","async","await","yield","in","of","typeof",
    "instanceof","public","private","protected","static","void","this","self",
    "super","true","false","null","nil","None","True","False","pass","lambda",
    "package","include","using","namespace","struct","enum","interface","extends",
    "implements","export","super","int","float","double","bool","boolean"
};
static const char *kSynTypes[] = {
    "NSString","NSArray","NSDictionary","NSNumber","NSInteger","CGFloat","UIView",
    "UIButton","UILabel","UIImage","String","Int","Bool","Double","Float","Array",
    "List","Dict","Map","Set","Object","char","long","short","unsigned","signed",
    "size_t","id","instancetype"
};

static BOOL _MDSynInList(NSString *token, const char *const *list, NSUInteger count)
{
    const char *s = [token UTF8String];
    if (!s) return NO;
    for (NSUInteger k = 0; k < count; k++) {
        if (strcmp(s, list[k]) == 0) return YES;
    }
    return NO;
}

static BOOL _MDSynIsWordChar(unichar c)
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '_' || c == '$';
}

static void AppendHighlightedCodeLine(NSMutableAttributedString *out,
                                       NSString *line,
                                       UIFont *font,
                                       UIColor *baseColor,
                                       UIColor *bg)
{
    // v261206-FIX (笔记13.28): 全部追加必须带同一个 bg —— 原签名无 bg 参数，
    // 内部 7 处 AppendAttrString 全传 nil → 代码正文没有背景色，为深色终端
    // 设计的浅色字直接落在浅色 cell 上 → 浅字浅底几乎看不清。行号/换行却带
    // codeBG，于是形成"深色斑马条与浅色正文割裂"。这里统一补上 bg。
    if (!line) return;
    NSUInteger len = [line length];
    NSUInteger i = 0;
    NSMutableString *plain = [NSMutableString string];
    UIColor *plainColor = baseColor;

    #define FLUSH_PLAIN() do { \
        if ([plain length] > 0) { \
            AppendAttrString(out, plain, font, plainColor, bg, 0, 0); \
            [plain setString:@""]; \
        } \
    } while (0)

    while (i < len) {
        unichar c = [line characterAtIndex:i];

        // 行注释 // 或 #（# 仅当行首/空白后）
        if (c == '/' && i + 1 < len && [line characterAtIndex:i+1] == '/') {
            FLUSH_PLAIN();
            AppendAttrString(out, [line substringFromIndex:i], font,
                             [iOS6Theme syntaxCommentColor], bg, 0, 0);
            break;
        }
        if (c == '#' && (i == 0 || [line characterAtIndex:i-1] == ' ')) {
            FLUSH_PLAIN();
            AppendAttrString(out, [line substringFromIndex:i], font,
                             [iOS6Theme syntaxCommentColor], bg, 0, 0);
            break;
        }
        // 块注释 /* ... */
        if (c == '/' && i + 1 < len && [line characterAtIndex:i+1] == '*') {
            FLUSH_PLAIN();
            NSRange end = [line rangeOfString:@"*/"
                                      options:0
                                        range:NSMakeRange(i + 2, len - (i + 2))];
            NSUInteger stop = (end.location != NSNotFound) ? end.location + 2 : len;
            AppendAttrString(out, [line substringWithRange:NSMakeRange(i, stop - i)],
                             font, [iOS6Theme syntaxCommentColor], bg, 0, 0);
            i = stop;
            continue;
        }
        // 字符串 " ' `
        if (c == '"' || c == '\'' || c == '`') {
            FLUSH_PLAIN();
            NSUInteger start = i;
            unichar quote = c;
            i++;
            while (i < len) {
                unichar d = [line characterAtIndex:i];
                if (d == '\\' && i + 1 < len) { i += 2; continue; }
                i++;
                if (d == quote) break;
            }
            AppendAttrString(out, [line substringWithRange:NSMakeRange(start, i - start)],
                             font, [iOS6Theme syntaxStringColor], bg, 0, 0);
            continue;
        }
        // 数字
        if (c >= '0' && c <= '9') {
            FLUSH_PLAIN();
            NSUInteger start = i;
            while (i < len) {
                unichar d = [line characterAtIndex:i];
                if ((d >= '0' && d <= '9') || d == '.' || d == 'x' || d == 'X' ||
                    (d >= 'a' && d <= 'f') || (d >= 'A' && d <= 'F')) i++;
                else break;
            }
            AppendAttrString(out, [line substringWithRange:NSMakeRange(start, i - start)],
                             font, [iOS6Theme syntaxNumberColor], bg, 0, 0);
            continue;
        }
        // 标识符（关键字 / 类型）
        if (_MDSynIsWordChar(c) && !(c >= '0' && c <= '9')) {
            NSUInteger start = i;
            while (i < len && _MDSynIsWordChar([line characterAtIndex:i])) i++;
            NSString *word = [line substringWithRange:NSMakeRange(start, i - start)];
            UIColor *wordColor = nil;
            if (_MDSynInList(word, kSynKeywords,
                             sizeof(kSynKeywords)/sizeof(kSynKeywords[0]))) {
                wordColor = [iOS6Theme syntaxKeyColor];
            } else if (_MDSynInList(word, kSynTypes,
                                    sizeof(kSynTypes)/sizeof(kSynTypes[0]))) {
                wordColor = [iOS6Theme syntaxTypeColor];
            }
            if (wordColor) {
                FLUSH_PLAIN();
                AppendAttrString(out, word, font, wordColor, bg, 0, 0);
            } else {
                [plain appendString:word];
            }
            continue;
        }
        // 普通字符累积
        [plain appendFormat:@"%C", c];
        i++;
    }
    FLUSH_PLAIN();
    #undef FLUSH_PLAIN
}

@implementation MarkdownParser

+ (NSAttributedString *)attributedStringFromMarkdown:(NSString *)markdown
                                          baseFont:(UIFont *)baseFont
                                             width:(CGFloat)width
{
    // Backwards-compat entry point — calls the fast-path variant with
    // fast=NO (full features). Existing callers (height calc, test code)
    // keep the slow path; only the streaming render path passes fast=YES.
    return [self attributedStringFromMarkdown:markdown
                                      baseFont:baseFont
                                         width:width
                                         fast:NO];
}

+ (NSAttributedString *)attributedStringFromMarkdown:(NSString *)markdown
                                          baseFont:(UIFont *)baseFont
                                             width:(CGFloat)width
                                             fast:(BOOL)fast
{
    if (!markdown || markdown.length == 0) {
        return [[[NSAttributedString alloc] initWithString:@""] autorelease];
    }
    // v261025-30: strip all invisible/format Unicode characters that iOS 6
    // renders as □ (tofu). These are modern Unicode modifiers that AI models
    // emit alongside emoji and special symbols. Using NSCharacterSet with
    // explicit unichar values (not \u escapes) for compiler reliability.
    const unichar tofuChars[] = {
        0x00AD,  // SOFT HYPHEN
        0x200B,  // ZERO WIDTH SPACE
        0x200C,  // ZERO WIDTH NON-JOINER
        0x200D,  // ZERO WIDTH JOINER (compound emoji)
        0x2060,  // WORD JOINER
        0xFE0E,  // VARIATION SELECTOR-15 (text presentation)
        0xFE0F,  // VARIATION SELECTOR-16 (emoji presentation) — MOST COMMON
        0xFEFF,  // BOM / ZERO WIDTH NO-BREAK SPACE
    };
    NSString *tofuStr = [NSString stringWithCharacters:tofuChars
                                                length:sizeof(tofuChars)/sizeof(tofuChars[0])];
    NSCharacterSet *tofuSet = [NSCharacterSet characterSetWithCharactersInString:tofuStr];
    markdown = [[markdown componentsSeparatedByCharactersInSet:tofuSet]
                 componentsJoinedByString:@""];
    // v261025-30: surrogate pair handling in the default case (below)
    // prevents the main crash cause. Defensive coding: nil-guards, range
    // bounds checks, and surrogate pair detection.
    NSMutableAttributedString *out = [NSMutableAttributedString new];
    NSMutableArray *lines = [[markdown componentsSeparatedByString:@"\n"] mutableCopy];

    // Pass 1: detect + render block-level structures.
    NSUInteger i = 0;
    BOOL inFence = NO;
    BOOL inMathBlock = NO;
    BOOL inToolBlock = NO;  // v261102-1: :::tool ... ::: gray status box
    NSMutableArray *fencedLines = [NSMutableArray array];
    NSMutableArray *mathLines = [NSMutableArray array];
    NSMutableArray *toolLines = [NSMutableArray array];
    BOOL prevWasBlank = NO;
    BOOL inParagraph = NO;
    NSMutableArray *tableBuffer = [NSMutableArray array];
    BOOL inTable = NO;

    while (i < [lines count]) {
        NSString *rawLine = [lines objectAtIndex:i];
        NSString *line = [rawLine stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];

        // === Tool status fence (:::tool ... :::) =========================
        // v261102-1: gray status box for tool-call process / done markers.
        // v261103-8: also handle :::thinking blocks (segmented reasoning).
        if ([line isEqualToString:@":::tool"] || [line isEqualToString:@":::thinking"]) {
            NSString *blockType = line;  // remember which type
            if (!inToolBlock) {
                inToolBlock = YES;
                [toolLines removeAllObjects];
                // Store the block type for rendering
                [toolLines addObject:blockType];
            } else {
                // Close current block, start new one (shouldn't happen)
                [self _appendToolStatus:toolLines to:out baseFont:baseFont width:width];
                inToolBlock = NO;
                [toolLines removeAllObjects];
                [toolLines addObject:blockType];
                inToolBlock = YES;
            }
            i++;
            continue;
        }
        if (inToolBlock && [line isEqualToString:@":::"]) {
            [self _appendToolStatus:toolLines to:out baseFont:baseFont width:width];
            inToolBlock = NO;
            [toolLines removeAllObjects];
            i++;
            continue;
        }
        if (inToolBlock) {
            [toolLines addObject:line];
            i++;
            continue;
        }

        // === Code fence toggle ============================================
        if ([line hasPrefix:@"```"]) {
            if (!inFence) {
                inFence = YES;
                [fencedLines removeAllObjects];
            } else {
                // v261103-7: before rendering as code block, check if the
                // fenced content is actually a TABLE (AI sometimes wraps
                // tables in ``` fences). If we detect a table separator row
                // (|---|---|), render as table instead of code block.
                BOOL isTable = NO;
                for (NSString *fl in fencedLines) {
                    // A table separator row looks like |---|---| or | --- | --- |
                    if ([fl hasPrefix:@"|"] && [fl hasSuffix:@"|"] &&
                        [fl rangeOfString:@"---"].location != NSNotFound) {
                        isTable = YES;
                        break;
                    }
                }
                if (isTable) {
                    [self _appendTable:fencedLines to:out baseFont:baseFont width:width];
                } else {
                    [self _appendFencedCode:fencedLines to:out baseFont:baseFont width:width];
                }
                inFence = NO;
                [fencedLines removeAllObjects];
                [out appendAttributedString:[[[NSAttributedString alloc]
                                                initWithString:@"\n"] autorelease]];
            }
            i++;
            continue;
        }
        if (inFence) {
            [fencedLines addObject:rawLine];
            i++;
            continue;
        }

        // === Math block toggle ($$...$$) =================================
        // v261207-FIX (节点C 生成完成跳变)：旧代码 fast 模式跳过 math block，
        // 流式显示纯 $$ 文本、完成时突然变数学卡片 → 高度突变跳一下。改为
        // fast 也跑 math block（数学块罕见、解析开销极小），与完成态同源。
        // 未闭合 $$ 仍在 end-of-input flush，流式片段逐段追加数学行即可。
        if ([line hasPrefix:@"$$"]) {
            if (!inMathBlock) {
                inMathBlock = YES;
                [mathLines removeAllObjects];
                // If the line has content after $$, it's the start of math.
                NSString *rest = [line substringFromIndex:2];
                rest = [rest stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceCharacterSet]];
                if (rest.length > 0 && ![rest hasSuffix:@"$$"]) {
                    [mathLines addObject:rest];
                } else if ([rest hasSuffix:@"$$"]) {
                    // Single-line $$...$$.
                    NSString *inside = [rest substringToIndex:rest.length - 2];
                    [mathLines addObject:inside];
                    [self _appendMathBlock:mathLines to:out baseFont:baseFont];
                    inMathBlock = NO;
                    [mathLines removeAllObjects];
                }
            } else {
                [self _appendMathBlock:mathLines to:out baseFont:baseFont];
                inMathBlock = NO;
                [mathLines removeAllObjects];
            }
            i++;
            continue;
        }
        if (inMathBlock) {
            [mathLines addObject:line];
            i++;
            continue;
        }

        // === Table detection =============================================
        // A table row starts with | and ends with |.
        // v261103-11: enable table parsing in fast mode too (user reports
        // tables not rendering during streaming). Tables are common enough
        // that skipping them causes visible "raw markdown" during streaming.
        // The table parser is O(n) where n = number of columns, so it's fast.
        if ([line hasPrefix:@"|"] && [line hasSuffix:@"|"]) {
            if (!inTable) {
                inTable = YES;
                [tableBuffer removeAllObjects];
            }
            [tableBuffer addObject:line];
            i++;
            continue;
        } else if (inTable) {
            // End of table — flush.
            [self _appendTable:tableBuffer to:out baseFont:baseFont width:width];
            inTable = NO;
            [tableBuffer removeAllObjects];
            // Don't advance i — let the current line be processed.
            continue;
        }

        // === Blank line ==================================================
        if (line.length == 0) {
            if (inParagraph) {
                [out appendAttributedString:[[[NSAttributedString alloc]
                                                initWithString:@"\n"] autorelease]];
                inParagraph = NO;
            }
            prevWasBlank = YES;
            i++;
            continue;
        }

        // === Headings (1-6 #) =============================================
        NSInteger headingLevel = 0;
        for (NSInteger lvl = 6; lvl >= 1; lvl--) {
            NSString *prefix = [@"" stringByPaddingToLength:lvl withString:@"#" startingAtIndex:0];
            prefix = [prefix stringByAppendingString:@" "];
            if ([line hasPrefix:prefix]) {
                headingLevel = lvl;
                break;
            }
            // Also accept `#` without trailing space.
            NSString *barePrefix = [@"" stringByPaddingToLength:lvl withString:@"#" startingAtIndex:0];
            if ([line hasPrefix:barePrefix] && ![line hasPrefix:[barePrefix stringByAppendingString:@"#"]]) {
                headingLevel = lvl;
                break;
            }
        }
        if (headingLevel > 0) {
            NSString *prefix = [@"" stringByPaddingToLength:headingLevel withString:@"#" startingAtIndex:0];
            NSString *title = line;
            if ([title hasPrefix:[prefix stringByAppendingString:@" "]]) {
                title = [title substringFromIndex:headingLevel + 1];
            } else {
                title = [title substringFromIndex:headingLevel];
            }
            [self _appendHeading:title level:headingLevel to:out baseFont:baseFont];
            i++;
            continue;
        }

        // === Horizontal rule =============================================
        if ([line isEqualToString:@"---"]
            || [line isEqualToString:@"***"]
            || [line isEqualToString:@"___"]
            || [line hasPrefix:@"---"]
            || [line hasPrefix:@"***"]
            || [line hasPrefix:@"___"]) {
            // Verify the line is composed only of the same char.
            unichar firstChar = [line characterAtIndex:0];
            BOOL allSame = YES;
            for (NSUInteger c = 0; c < line.length; c++) {
                if ([line characterAtIndex:c] != firstChar) { allSame = NO; break; }
            }
            if (allSame && line.length >= 3) {
                [self _appendHorizontalRuleTo:out baseFont:baseFont];
                i++;
                continue;
            }
        }

        // === Blockquote ==================================================
        // v261103-7: proper blockquote UI — colored left bar + gray text
        // + indentation. Replaces the old `| ` prefix approach which the
        // user said "不要干啥都用代码块代替" — this is now visually distinct
        // from code blocks.
        if ([line hasPrefix:@">"]) {
            NSString *body = [line substringFromIndex:1];
            if (body.length > 0 && [body characterAtIndex:0] == ' ') {
                body = [body substringFromIndex:1];
            }
            // v261203-7: 概念稿引用 —— 强调色竖条 + 淡底色块 + 内联标记解析。
            // 旧代码用 plain AppendAttrString 直接输出 body → **粗体** 等标记不解析
            // （真机 IMG_0819 星号裸露），且文字色偏暗。改走 _appendInlineMarkup
            // 并传 quoteColor，让 **bold**/`code`/*italic* 在引用块内正常工作。
            UIColor *barColor = [iOS6Theme quoteBarColor];
            UIColor *quoteColor = [iOS6Theme quoteTextColor];
            UIColor *quoteBG = [iOS6Theme quoteBackgroundColor];
            AppendAttrString(out, @"▎ ", baseFont, barColor, quoteBG, 0, 0);
            NSUInteger quoteStart = [out length];
            [self _appendInlineMarkup:body
                                   to:out
                             baseFont:baseFont
                                prefix:nil
                           quoteColor:quoteColor];
            // 内联解析出的文字默认无底色 —— 给整行补引用底色，保持色块连续。
            if ([out length] > quoteStart) {
                [out addAttribute:NSBackgroundColorAttributeName
                            value:quoteBG
                            range:NSMakeRange(quoteStart, [out length] - quoteStart)];
            }
            AppendAttrString(out, @"\n", baseFont, quoteColor, quoteBG, 0, 0);
            i++;
            continue;
        }

        // === Unordered list item =========================================
        // v261103-1: 列表渲染 bug 修复 — 之前用 `line` (已 trim) 检查 prefix,
        // 导致 `  - item` 这种带缩进的列表项被 trim 成 `- item` 后才匹配,
        // 看似没问题, 但实际连带导致后续 `inParagraph` 状态错乱 + 缩进嵌套
        // 列表无法识别。现在用 rawLine 检测, 同时支持多种 bullet 字符。
        // 支持的 bullet:
        //   - * +  → 标准 markdown
        //   • ◦ ○ ● ◇ ◆ → AI 常用的 unicode bullet (DeepSeek/GLM 经常用)
        BOOL isUnorderedListItem = NO;
        NSString *unorderedBody = nil;
        NSString *unorderedPrefix = nil;
        // 标准 markdown bullet (允许 0-3 个前导空格, 不能是 4+ 否则变成 code block)
        NSArray *unorderedBullets = @[@"- ", @"* ", @"+ "];
        for (NSString *b in unorderedBullets) {
            if ([rawLine hasPrefix:b]) {
                // 排除 4+ 空格缩进 (那是 indented code block, 不是 list)
                NSRange leadingWS = [rawLine rangeOfString:@"^ {0,3}"
                    options:NSRegularExpressionSearch];
                (void)leadingWS;
                if ([rawLine length] >= 4 && [[rawLine substringToIndex:4]
                    isEqualToString:@"    "]) {
                    // 4-space indent → not a list (let it fall through)
                } else {
                    isUnorderedListItem = YES;
                    NSUInteger prefixLen = 0;
                    while (prefixLen < [rawLine length] && [rawLine characterAtIndex:prefixLen] == ' ') prefixLen++;
                    unorderedBody = [rawLine substringFromIndex:prefixLen + 2];
                    NSString *indent = [rawLine substringToIndex:prefixLen];
                    unorderedPrefix = [NSString stringWithFormat:@"%@•  ", indent];
                }
                break;
            }
        }
        // Unicode bullet (• ◦ ○ ● ◇ ◆ 等) — 整行 trim 后以这些字符开头
        if (!isUnorderedListItem) {
            unichar firstChar = (line.length > 0) ? [line characterAtIndex:0] : 0;
            if (firstChar == 0x2022 /* • */ || firstChar == 0x25CB /* ○ */ ||
                firstChar == 0x25CF /* ● */ || firstChar == 0x25C6 /* ◆ */ ||
                firstChar == 0x25C7 /* ◇ */ || firstChar == 0x25E6 /* ◦ */ ||
                firstChar == 0x2023 /* ‣ */) {
                // 后面跟空格或直接是文字
                if (line.length > 1) {
                    unichar nextC = [line characterAtIndex:1];
                    if (nextC == ' ' || nextC == '\t') {
                        isUnorderedListItem = YES;
                        unorderedBody = [line substringFromIndex:2];
                        // strip trailing whitespace
                        unorderedBody = [unorderedBody stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceCharacterSet]];
                        unorderedPrefix = @"•  ";
                    } else {
                        // 紧贴文字也接受 (•item)
                        isUnorderedListItem = YES;
                        unorderedBody = [line substringFromIndex:1];
                        unorderedPrefix = @"•  ";
                    }
                }
            }
        }
        if (isUnorderedListItem) {
            // 段落 → 列表转换时插入空行, 让前面段落的换行符生效。
            if (inParagraph) {
                [out appendAttributedString:[[[NSAttributedString alloc]
                                                initWithString:@"\n"] autorelease]];
                inParagraph = NO;
            }
            [self _appendInlineMarkup:unorderedBody
                                   to:out
                             baseFont:baseFont
                              prefix:unorderedPrefix
                          quoteColor:nil];
            // v261025-13: list items need explicit trailing newline.
            [out appendAttributedString:[[[NSAttributedString alloc]
                                            initWithString:@"\n"] autorelease]];
            i++;
            continue;
        }

        // === Ordered list item (1. / 2. / 1、 / 1) / 1） etc) ============
        // v261103-1: 扩展 ordered list 支持, 兼容 AI 输出的多种枚举格式:
        //   1. xxx   → 标准 markdown (digit + period + space)
        //   1、 xxx  → 中文风格 (digit + ideographic comma)
        //   1) xxx   → 西文括号
        //   1） xxx  → 中文全角括号
        //   ① ② ③ → 圆圈数字 (单字符前缀, 后跟空格或紧贴)
        BOOL isOrderedListItem = NO;
        NSString *orderedBody = nil;
        NSString *orderedPrefix = nil;
        NSRegularExpression *orderedRegex = [NSRegularExpression
            regularExpressionWithPattern:@"^(\\d+)\\.(\\s|、)"
                                  options:0 error:NULL];
        NSTextCheckingResult *ordMatch = [orderedRegex firstMatchInString:line
                                                                    options:0
                                                                      range:NSMakeRange(0, line.length)];
        if (ordMatch) {
            NSString *numStr = [line substringWithRange:[ordMatch rangeAtIndex:1]];
            NSUInteger bodyStart = ordMatch.range.location + ordMatch.range.length;
            orderedBody = [line substringFromIndex:bodyStart];
            orderedPrefix = [NSString stringWithFormat:@"%@.  ", numStr];
            isOrderedListItem = YES;
        }
        if (!isOrderedListItem) {
            // 1) / 1） style
            NSRegularExpression *parenRegex = [NSRegularExpression
                regularExpressionWithPattern:@"^(\\d+)[)）](\\s*)"
                                      options:0 error:NULL];
            NSTextCheckingResult *parenMatch = [parenRegex firstMatchInString:line
                                                                        options:0
                                                                          range:NSMakeRange(0, line.length)];
            if (parenMatch) {
                NSString *numStr = [line substringWithRange:[parenMatch rangeAtIndex:1]];
                NSUInteger bodyStart = parenMatch.range.location + parenMatch.range.length;
                orderedBody = [line substringFromIndex:bodyStart];
                orderedPrefix = [NSString stringWithFormat:@"%@)  ", numStr];
                isOrderedListItem = YES;
            }
        }
        if (!isOrderedListItem) {
            // ① ② ③ circled digits (U+2460..U+2473 = 1-20)
            unichar firstC = (line.length > 0) ? [line characterAtIndex:0] : 0;
            if (firstC >= 0x2460 && firstC <= 0x2473) {
                int num = (int)(firstC - 0x2460) + 1;
                if (line.length > 1) {
                    unichar nextC = [line characterAtIndex:1];
                    NSUInteger bodyStart = (nextC == ' ' || nextC == '\t') ? 2 : 1;
                    orderedBody = [line substringFromIndex:bodyStart];
                    orderedPrefix = [NSString stringWithFormat:@"%d.  ", num];
                    isOrderedListItem = YES;
                }
            }
        }
        if (isOrderedListItem) {
            if (inParagraph) {
                [out appendAttributedString:[[[NSAttributedString alloc]
                                                initWithString:@"\n"] autorelease]];
                inParagraph = NO;
            }
            [self _appendInlineMarkup:orderedBody
                                   to:out
                             baseFont:baseFont
                              prefix:orderedPrefix
                          quoteColor:nil];
            [out appendAttributedString:[[[NSAttributedString alloc]
                                            initWithString:@"\n"] autorelease]];
            i++;
            continue;
        }

        // === Default: paragraph line ====================================
        [self _appendInlineMarkup:line
                               to:out
                         baseFont:baseFont
                          prefix:nil
                       quoteColor:nil];
        [out appendAttributedString:[[[NSAttributedString alloc]
                                        initWithString:@"\n"] autorelease]];
        inParagraph = YES;
        prevWasBlank = NO;
        i++;
    }

    // Flush any open blocks.
    if (inFence) {
        [self _appendFencedCode:fencedLines to:out baseFont:baseFont width:width];
    }
    if (inMathBlock) {
        [self _appendMathBlock:mathLines to:out baseFont:baseFont];
    }
    if (inTable) {
        [self _appendTable:tableBuffer to:out baseFont:baseFont width:width];
    }
    // v261126-5: flush 未闭合的 :::tool / :::thinking 块。流式输出被
    // stopGenerating / 流中断 / agent 多轮切换打断时，结尾的 ::: 可能
    // 还没到达，inToolBlock 仍为 YES，toolLines 里的内容此前会被丢弃
    // → agent 形态下思考卡片"回退成纯文字"甚至整段消失。这里按已收集
    // 的内容补渲染（thinking 生成 THINK 标记→卡片，tool 生成灰色旁白）。
    if (inToolBlock) {
        [self _appendToolStatus:toolLines to:out baseFont:baseFont width:width];
    }

    [lines release];
    // v261025-30: apply AppleColorEmoji font to emoji character ranges.
    // iOS 6 doesn't auto-fallback to the emoji font for emoji in
    // NSAttributedString — the base font (Helvetica) has no emoji glyphs
    // → renders as □ (tofu). Explicit font override fixes this.
    // v261103-36: 字重叠根因 C2 — 取消 fast 模式跳过。原来流式时跳过
    // emoji-font pass 想省 O(n) 开销，但代价是：流式中 emoji 显示成 □（Helvetica
    // metrics），完成时切到 AppleColorEmoji + 零宽空格（不同 metrics），切换
    // 瞬间行高突变 → 文字溢出/重叠。emoji-font pass 本身 O(n) 不算贵
    // （5K 字消息 ~5ms），保持流式也跑，行高全程一致。
    [self _applyEmojiFont:out baseFont:baseFont];
    return [out autorelease];
}

#pragma mark - Inline markup

+ (void)_appendInlineMarkup:(NSString *)line
                         to:(NSMutableAttributedString *)out
                   baseFont:(UIFont *)baseFont
                    prefix:(NSString *)prefix
                 quoteColor:(UIColor *)quoteColor
{
    // v261203-7: quoteColor 非 nil 时（引用块）普通文字用它，否则用主题正文色。
    // 解决引用块内容走 plain 分支、粗体星号不解析的问题（真机 IMG_0819）。
    UIColor *baseText = quoteColor ? quoteColor : [iOS6Theme textColor];
    if (prefix) {
        AppendAttrString(out, prefix, baseFont, baseText, nil, 0, 0);
    }
    if (!line || line.length == 0) {
        AppendAttrString(out, @"\n", baseFont, baseText, nil, 0, 0);
        return;
    }

    UIFont *bold      = [UIFont boldSystemFontOfSize:baseFont.pointSize];
    UIFont *italic    = [UIFont italicSystemFontOfSize:baseFont.pointSize];
    // For bold-italic, look up the named font directly. HelveticaNeue-BoldItalic
    // is available on iOS 6+. Fall back to bold if unavailable.
    UIFont *boldItalic = [UIFont fontWithName:@"HelveticaNeue-BoldItalic"
                                         size:baseFont.pointSize]
                        ?: bold;
    UIFont *mono      = [UIFont fontWithName:@"Courier" size:baseFont.pointSize - 1] ?: baseFont;
    UIFont *underlineFont = [UIFont systemFontOfSize:baseFont.pointSize];

    NSUInteger i = 0;
    NSUInteger len = line.length;
    NSMutableString *buf = [NSMutableString string];

    while (i < len) {
        unichar c = [line characterAtIndex:i];

        // === Escape sequence =============================================
        if (c == '\\' && i + 1 < len) {
            unichar next = [line characterAtIndex:i + 1];
            [buf appendString:[NSString stringWithCharacters:&next length:1]];
            i += 2;
            continue;
        }

        // === Bold italic ***text*** ======================================
        if (i + 2 < len && c == '*' && [line characterAtIndex:i + 1] == '*'
            && [line characterAtIndex:i + 2] == '*') {
            NSRange search = NSMakeRange(i + 3, len - (i + 3));
            NSRange close = [line rangeOfString:@"***" options:0 range:search];
            if (close.location != NSNotFound) {
                NSString *content = [line substringWithRange:
                                     NSMakeRange(i + 3, close.location - (i + 3))];
                if (buf.length > 0) {
                    AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                    [buf setString:@""];
                }
                AppendAttrString(out, content, boldItalic, baseText, nil, 0, 0);
                i = close.location + 3;
                continue;
            }
        }

        // === Bold **text** ===============================================
        if (i + 1 < len && c == '*' && [line characterAtIndex:i + 1] == '*') {
            NSRange search = NSMakeRange(i + 2, len - (i + 2));
            NSRange close = [line rangeOfString:@"**" options:0 range:search];
            if (close.location != NSNotFound) {
                NSString *content = [line substringWithRange:
                                     NSMakeRange(i + 2, close.location - (i + 2))];
                if (buf.length > 0) {
                    AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                    [buf setString:@""];
                }
                // v261202: 概念稿 .md strong 用 accent-deep
                AppendAttrString(out, content, bold, [iOS6Theme accentDeepColor], nil, 0, 0);
                i = close.location + 2;
                continue;
            }
        }

        // === Highlight ==text== =========================================
        if (i + 1 < len && c == '=' && [line characterAtIndex:i + 1] == '=') {
            NSRange search = NSMakeRange(i + 2, len - (i + 2));
            NSRange close = [line rangeOfString:@"==" options:0 range:search];
            if (close.location != NSNotFound && close.location > i + 2) {
                NSString *content = [line substringWithRange:
                                     NSMakeRange(i + 2, close.location - (i + 2))];
                if (buf.length > 0) {
                    AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                    [buf setString:@""];
                }
                AppendAttrString(out, content, baseFont, baseText,
                                 [UIColor colorWithRed:1.0f green:0.92f blue:0.55f alpha:0.45f],
                                 0, 0);
                i = close.location + 2;
                continue;
            }
        }

        // === Bold __text__ (underscore bold) =============================
        // v261103-5: was missing — only ** was parsed, not __.
        if (i + 1 < len && c == '_' && [line characterAtIndex:i + 1] == '_') {
            NSRange search = NSMakeRange(i + 2, len - (i + 2));
            NSRange close = [line rangeOfString:@"__" options:0 range:search];
            if (close.location != NSNotFound && close.location > i + 2) {
                NSString *content = [line substringWithRange:
                                     NSMakeRange(i + 2, close.location - (i + 2))];
                if (buf.length > 0) {
                    AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                    [buf setString:@""];
                }
                // v261202: 概念稿 .md strong 用 accent-deep
                AppendAttrString(out, content, bold, [iOS6Theme accentDeepColor], nil, 0, 0);
                i = close.location + 2;
                continue;
            }
        }

        // === Italic _text_ (single underscore) ===========================
        // v261103-5: was missing. Must check AFTER __ to avoid false match.
        // Only match if the underscore is preceded by whitespace or start
        // of line (avoids matching snake_case_words).
        if (c == '_' && i + 1 < len) {
            BOOL prevIsSpace = (i == 0) ||
                ([line characterAtIndex:i - 1] == ' ' ||
                 [line characterAtIndex:i - 1] == '\t' ||
                 [line characterAtIndex:i - 1] == '(' ||
                 [line characterAtIndex:i - 1] == '[');
            if (prevIsSpace) {
                NSRange search = NSMakeRange(i + 1, len - (i + 1));
                NSRange close = [line rangeOfString:@"_" options:0 range:search];
                if (close.location != NSNotFound && close.location > i + 1) {
                    NSString *content = [line substringWithRange:
                                         NSMakeRange(i + 1, close.location - (i + 1))];
                    // Don't match if content contains underscore (snake_case)
                    if ([content rangeOfString:@"_"].location == NSNotFound) {
                        if (buf.length > 0) {
                            AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                            [buf setString:@""];
                        }
                        AppendAttrString(out, content, italic, baseText, nil, 0, 0);
                        i = close.location + 1;
                        continue;
                    }
                }
            }
        }

        // === Strikethrough ~~text~~ ======================================
        if (i + 1 < len && c == '~' && [line characterAtIndex:i + 1] == '~') {
            NSRange search = NSMakeRange(i + 2, len - (i + 2));
            NSRange close = [line rangeOfString:@"~~" options:0 range:search];
            if (close.location != NSNotFound) {
                NSString *content = [line substringWithRange:
                                     NSMakeRange(i + 2, close.location - (i + 2))];
                if (buf.length > 0) {
                    AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                    [buf setString:@""];
                }
                AppendAttrString(out, content, baseFont, baseText, nil, 0, 2);
                i = close.location + 2;
                continue;
            }
        }

        // === Inline math $...$  (render as mono with subtle bg) ===========
        if (c == '$') {
            NSRange search = NSMakeRange(i + 1, len - (i + 1));
            NSRange close = [line rangeOfString:@"$" options:0 range:search];
            if (close.location != NSNotFound) {
                NSString *content = [line substringWithRange:
                                     NSMakeRange(i + 1, close.location - (i + 1))];
                if (buf.length > 0) {
                    AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                    [buf setString:@""];
                }
                // v261207-B82：行内公式衬线体 + LaTeX 子集转换，与块级同源。
                UIFont *mathFont = _MDMathFont(baseFont);
                NSString *display = _MDMathDisplay(content);
                AppendAttrString(out, display, mathFont,
                                 [iOS6Theme secondaryTextColor],
                                 [iOS6Theme inlineCodeBackgroundColor], 0, 0);
                i = close.location + 1;
                continue;
            }
        }

        // === Inline code `text` ==========================================
        if (c == '`') {
            NSRange search = NSMakeRange(i + 1, len - (i + 1));
            NSRange close = [line rangeOfString:@"`" options:0 range:search];
            if (close.location != NSNotFound) {
                NSString *content = [line substringWithRange:
                                     NSMakeRange(i + 1, close.location - (i + 1))];
                if (buf.length > 0) {
                    AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                    [buf setString:@""];
                }
                // v261202: 行内代码 chip —— accent 色，概念稿 .inline-code
                AppendAttrString(out, content, mono,
                                 [iOS6Theme accentDeepColor],
                                 [iOS6Theme inlineCodeBackgroundColor], 0, 0);
                i = close.location + 1;
                continue;
            }
        }

        // === Italic *text* ===============================================
        if (c == '*') {
            NSRange search = NSMakeRange(i + 1, len - (i + 1));
            NSRange close = [line rangeOfString:@"*" options:0 range:search];
            if (close.location != NSNotFound) {
                NSString *content = [line substringWithRange:
                                     NSMakeRange(i + 1, close.location - (i + 1))];
                if (buf.length > 0) {
                    AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                    [buf setString:@""];
                }
                AppendAttrString(out, content, italic, baseText, nil, 0, 0);
                i = close.location + 1;
                continue;
            }
        }

        // === Underline <u>text</u> =======================================
        if (i + 3 <= len && [[line substringWithRange:NSMakeRange(i, 3)] isEqualToString:@"<u>"]) {
            NSRange search = NSMakeRange(i + 3, len - (i + 3));
            NSRange close = [line rangeOfString:@"</u>" options:0 range:search];
            if (close.location != NSNotFound) {
                NSString *content = [line substringWithRange:
                                     NSMakeRange(i + 3, close.location - (i + 3))];
                if (buf.length > 0) {
                    AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                    [buf setString:@""];
                }
                AppendAttrString(out, content, underlineFont, baseText, nil, 1, 0);
                i = close.location + 4;
                continue;
            }
        }

        // === Image ![alt](url) ===========================================
        // v261103-42: 支持 markdown 图片语法
        // data:image/...;base64,xxx → 同步解码成 UIImage，NSTextAttachment 插入
        // http(s):// → 渲染成 [alt](url) 链接（可点击）
        if (c == '!' && i + 1 < len && [line characterAtIndex:i+1] == '[') {
            NSRange search = NSMakeRange(i + 2, len - (i + 2));
            NSRange close = [line rangeOfString:@"](" options:0 range:search];
            if (close.location != NSNotFound) {
                NSRange endParen = [line rangeOfString:@")"
                                                options:0
                                                  range:NSMakeRange(close.location + 2,
                                                                       len - (close.location + 2))];
                if (endParen.location != NSNotFound) {
                    NSString *alt = [line substringWithRange:
                                     NSMakeRange(i + 2, close.location - (i + 2))];
                    NSString *url = [line substringWithRange:
                                     NSMakeRange(close.location + 2,
                                                   endParen.location - (close.location + 2))];
                    if (buf.length > 0) {
                        AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                        [buf setString:@""];
                    }
                    // data: URL → 同步解码
                    if ([url hasPrefix:@"data:image"]) {
                        NSRange comma = [url rangeOfString:@","];
                        if (comma.location != NSNotFound) {
                            NSString *base64 = [url substringFromIndex:comma.location + 1];
                            // v261202-2: 先查缓存，命中跳过 base64 + UIImage 解码。
                            MDImageCacheInit();
                            UIImage *img = [gMarkdownImageCache objectForKey:base64];
                            if (!img) {
                                NSData *imgData = [NSData dataFromBase64String:base64];
                                if (imgData) {
                                    img = [UIImage imageWithData:imgData];
                                    if (img) {
                                        [gMarkdownImageCache setObject:img forKey:base64
                                                               cost:[imgData length]];
                                    }
                                }
                            }
                            if (img && img.size.width > 0) {
                                    // v261201-6: NSTextAttachment 是 iOS 7 类。
                                    // iOS 5/6 上直接走 [图] 占位（与 IOS5Compat 的
                                    // +attributedStringWithAttachment: 降级一致），
                                    // 不在 iOS5 上构造不存在的类，避免任何运行时风险。
                                    Class attClass = NSClassFromString(@"NSTextAttachment");
                                    if (attClass) {
                                        NSTextAttachment *attachment = [[[NSTextAttachment alloc] init] autorelease];
                                        attachment.image = img;
                                        // 限制图片大小（最大 200x200）
                                        CGFloat maxW = 200, maxH = 200;
                                        CGFloat scale = MIN(maxW / img.size.width, maxH / img.size.height);
                                        if (scale > 1.0) scale = 1.0;
                                        attachment.bounds = CGRectMake(0, 0,
                                            img.size.width * scale, img.size.height * scale);
                                        NSAttributedString *imgAttr = [NSAttributedString attributedStringWithAttachment:attachment];
                                        if (imgAttr) [out appendAttributedString:imgAttr];
                                    } else {
                                        // iOS 5/6: 用纯文本占位，复制仍干净。
                                        AppendAttrString(out, [NSString stringWithFormat:@"[图:%@]", alt.length > 0 ? alt : @"图片"],
                                                         baseFont, [iOS6Theme tintColor], nil, 0, 0);
                                    }
                                    i = endParen.location + 1;
                                    continue;
                            }
                        }
                    }
                    // HTTP URL 或解码失败 → 渲染成链接
                    NSMutableAttributedString *linkAttr = [[NSMutableAttributedString alloc]
                                                            initWithString:alt.length > 0 ? alt : @"图片"];
                    [linkAttr addAttribute:NSUnderlineStyleAttributeName value:@(1)
                                      range:NSMakeRange(0, linkAttr.length)];
                    [linkAttr addAttribute:NSForegroundColorAttributeName
                                       value:[iOS6Theme tintColor]
                                       range:NSMakeRange(0, linkAttr.length)];
                    [linkAttr addAttribute:NSLinkAttributeName
                                       value:url
                                       range:NSMakeRange(0, linkAttr.length)];
                    [out appendAttributedString:linkAttr];
                    [linkAttr release];
                    i = endParen.location + 1;
                    continue;
                }
            }
        }

        // === Link [label](url) ===========================================
        if (c == '[') {
            NSRange search = NSMakeRange(i + 1, len - (i + 1));
            NSRange close = [line rangeOfString:@"](" options:0 range:search];
            if (close.location != NSNotFound) {
                NSRange endParen = [line rangeOfString:@")"
                                                options:0
                                                  range:NSMakeRange(close.location + 2,
                                                                       len - (close.location + 2))];
                if (endParen.location != NSNotFound) {
                    NSString *label = [line substringWithRange:
                                       NSMakeRange(i + 1, close.location - (i + 1))];
                    NSString *url = [line substringWithRange:
                                      NSMakeRange(close.location + 2,
                                                    endParen.location - (close.location + 2))];
                    if (buf.length > 0) {
                        AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
                        [buf setString:@""];
                    }
                    NSMutableAttributedString *linkAttr = [[NSMutableAttributedString alloc]
                                                            initWithString:label];
                    [linkAttr addAttribute:NSUnderlineStyleAttributeName value:@(1)
                                      range:NSMakeRange(0, label.length)];
                    [linkAttr addAttribute:NSForegroundColorAttributeName
                                       value:[iOS6Theme tintColor]
                                       range:NSMakeRange(0, label.length)];
                    // v261103-1: attach the URL so UITextView can open it
                    // when the user taps the link. NSLinkAttributeName is
                    // iOS 7+ on UITextView, but on iOS 6 the value is still
                    // stored and ChatMessageCell's textView delegate can
                    // intercept via textView:shouldInteractWithURL:.
                    // (iOS 6 UITextView calls the delegate even without
                    //  the attribute being officially "supported".)
                    [linkAttr addAttribute:NSLinkAttributeName
                                       value:url
                                       range:NSMakeRange(0, label.length)];
                    [out appendAttributedString:linkAttr];
                    [linkAttr release];
                    i = endParen.location + 1;
                    continue;
                }
            }
        }

        // === Default: append char =======================================
        // v261025-30: handle UTF-16 surrogate pairs (emoji, rare CJK).
        // [stringWithCharacters:length:1] on a high surrogate creates an
        // invalid string → NSAttributedString rendering crash.
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < len) {
            unichar pair[2] = { c, [line characterAtIndex:i + 1] };
            [buf appendString:[NSString stringWithCharacters:pair length:2]];
            i += 2;
        } else {
            [buf appendString:[NSString stringWithCharacters:&c length:1]];
            i++;
        }
    }

    if (buf.length > 0) {
        AppendAttrString(out, buf, baseFont, baseText, nil, 0, 0);
    }
    [buf setString:@""];
}

#pragma mark - Block-level renderers

+ (void)_appendHeading:(NSString *)title level:(NSInteger)level
                    to:(NSMutableAttributedString *)out baseFont:(UIFont *)baseFont
{
    // v261202: 接入 type scale + 语义色。概念稿 h1=21 带下划线、h2=16、
    // h3=14 accent 色。缩放由 typeH* 内部处理（跟随字体大小设置）。
    CGFloat pt;
    UIColor *color;
    NSInteger underline = 0;
    switch (level) {
        case 1: pt = [iOS6Theme typeH1]; color = [iOS6Theme chatTextColor]; underline = 1; break;
        case 2: pt = [iOS6Theme typeH2]; color = [iOS6Theme chatTextColor]; break;
        case 3: pt = [iOS6Theme typeH3]; color = [iOS6Theme accentDeepColor]; break;
        case 4: pt = [iOS6Theme typeBody] + 1; color = [iOS6Theme accentDeepColor]; break;
        case 5: pt = [iOS6Theme typeBody]; color = [iOS6Theme chatTextColor]; break;
        case 6: pt = [iOS6Theme typeBody] - 1; color = [iOS6Theme chatTextColor]; break;
        default: pt = [iOS6Theme typeBody]; color = [iOS6Theme chatTextColor]; break;
    }
    UIFont *hFont = [UIFont boldSystemFontOfSize:pt];
    // v261202: 不用字符画竖条（用户反对字符代替 UI）—— h2 直接用强调色表达层级
    if (level == 2) color = [iOS6Theme accentDeepColor];
    AppendAttrString(out, title, hFont, color, nil, underline, 0);
    AppendAttrString(out, @"\n", baseFont, color, nil, 0, 0);
}

+ (void)_appendToolStatus:(NSArray *)lines
                       to:(NSMutableAttributedString *)out
                 baseFont:(UIFont *)baseFont
                    width:(CGFloat)width
{
    if ([lines count] == 0) return;
    // v261103-8: first element is the block type (:::tool or :::thinking)
    NSString *blockType = [lines objectAtIndex:0];
    BOOL isThinking = [blockType isEqualToString:@":::thinking"];
    NSArray *contentLines = [lines subarrayWithRange:NSMakeRange(1, [lines count] - 1)];
    if ([contentLines count] == 0) return;

    if (isThinking) {
        // v261103-33: 思考块用特殊标记渲染，ChatMessageCell 会解析这些标记
        // 创建独立可折叠卡片 view（不再用 attributed string 渲染卡片样式）
        // 标记格式: \x00THINK_START\x00标题\x00内容\x00THINK_END\x00
        // ChatMessageCell 检测这些标记，创建独立的 UIButton + UILabel
        NSString *fullText = [contentLines componentsJoinedByString:@"\n"];
        NSInteger charCount = [fullText length];
        NSString *title = [NSString stringWithFormat:@"思考 (%ld 字)", (long)charCount];

        // 用不可见标记包围思考内容，ChatMessageCell 会解析
        AppendAttrString(out, @"\n", baseFont, [iOS6Theme textColor], nil, 0, 0);
        // 标记: THINK_START + title + \x01 + content + THINK_END
        NSString *marker = [NSString stringWithFormat:@"\x00THINK\x00%@\x01%@\x00END\x00", title, fullText];
        AppendAttrString(out, marker, baseFont, [UIColor clearColor], nil, 0, 0);
        AppendAttrString(out, @"\n", baseFont, [iOS6Theme textColor], nil, 0, 0);
    } else {
        // v261202: 概念稿「工具调用卡」重绘 —— accent 等宽工具名 + 卡片底色
        // + 状态文字标签(done/calling)。不用字符画图标/状态灯（用户反对 +
        // iOS5 豆腐块）。仍保持 attributed string 单行渲染（不改行数 → 高度同步）。
        // 内容行形如：web_search("...") / ✓ done / web_search · 调用中
        NSString *body = [contentLines componentsJoinedByString:@" · "];
        if (body.length == 0) return;
        UIFont *mono = [UIFont fontWithName:@"Courier" size:[iOS6Theme typeCaption]] ?: baseFont;
        UIFont *monoBold = [UIFont boldSystemFontOfSize:[iOS6Theme typeCaption]];
        UIColor *cardBG = [iOS6Theme toolCardBgColor];
        UIColor *accent = [iOS6Theme accentDeepColor];
        UIColor *sub = [iOS6Theme chatTextSubColor];
        // v261205-READOUT（笔记13.8）：完成态=青瓷定格绿（非语法高亮绿），
        // 调用中=主题色光带。发光色只用于读数状态，不改行数/结构。
        UIColor *okGreen = [iOS6Theme readoutDoneColor];
        UIColor *liveGlow = [iOS6Theme readoutLiveColor];

        // 拆出工具名（取 '(' 之前 / 首个空格之前）
        NSString *toolName = body;
        NSUInteger cut = [body rangeOfString:@"("].location;
        if (cut == NSNotFound) cut = [body rangeOfString:@" "].location;
        if (cut != NSNotFound && cut > 0) toolName = [body substringToIndex:cut];
        NSString *args = (cut != NSNotFound && cut < body.length)
            ? [body substringFromIndex:cut] : @"";

        // v261204-2-FIX1c: 工具状态判定 —— 只看状态行的「前缀」，不扫全文。
        // 教训链：①旧版只认 done/✓/完成，真实输出「已搜索…」全判 calling；
        // ②round1 改成全文扫「已/成功/错误」，但 body 拼接了用户查询原文
        // （正在搜索“已完成的项目”…）—— 查询词含"已"就被误标已完成。
        // 正解：状态词固定在行首 —— NetworkService 的 marker 格式是
        //   calling: 「正在搜索…」「获取时间中…」「正在读取…」「正在解析图片…」
        //   done:    「已搜索…」「已获取时间」「已读取…」「已完成工具调用…」
        // 只看开头最多 10 个字符（状态词在引号/URL 之前），查询/URL 原文不参与。
        NSString *statusHead = [body substringToIndex:MIN((NSUInteger)10, [body length])];
        BOOL done = ([statusHead hasPrefix:@"已"] ||
                     [statusHead hasPrefix:@"done"] ||
                     [statusHead hasPrefix:@"✓"] ||
                     [statusHead hasPrefix:@"完成"]);
        // v261205-READOUT：调用中用光带色（扫描中），完成用定格绿（已锁定）。
        // 状态文字前留一格给发光指示块（下方 statusLoc-1 处画），不动列数。
        UIColor *statusColor = done ? okGreen : liveGlow;
        NSString *statusText = done ? @"已完成" : @"扫描中";

        // v261203-6: 重绘为「整行卡片底 + 状态右对齐」。旧实现把 toolName/args/
        // status 分段 append，每段各自带底色 → 底色只铺在文字宽度上，且长参数
        // 让 UITextView 自动折行把 calling 挤到第二行（真机 IMG_0817/0818 碎片
        // chip）。改为：按等宽字体算出整行字符列数，先铺一整行带 cardBG 的空格，
        // 再用 replaceCharactersInRange 把工具名/参数/状态写进固定列位，状态
        // 落在行尾右对齐。全程纯字符 + attribute，iOS5 兼容、行数固定 → 高度同源。
        AppendAttrString(out, @"\n", mono, sub, nil, 0, 0);

        CGFloat charW = [@" " sizeWithFont:mono].width;
        if (charW <= 0) charW = 6.0f;
        // 卡片可用列数（留 2 列左右内边距），防御 width 未传(<=0)时给默认值。
        CGFloat availW = (width > 0 ? width : 280.0f) - 2.0f;
        NSUInteger cols = (NSUInteger)floorf(availW / charW);
        if (cols < 16) cols = 16;
        if (cols > 80) cols = 80;   // 防止异常 width 撑出超长行

        // 1) 铺整行底色空格
        NSMutableString *row = [NSMutableString string];
        for (NSUInteger k = 0; k < cols; k++) [row appendString:@" "];
        NSMutableAttributedString *cardLine = [[[NSMutableAttributedString alloc]
            initWithString:row
                attributes:[NSDictionary dictionaryWithObjectsAndKeys:
                    mono, NSFontAttributeName,
                    sub, NSForegroundColorAttributeName,
                    cardBG, NSBackgroundColorAttributeName, nil]] autorelease];

        // 2) 状态标签放最后（右对齐），截断过长状态。
        // v261204-2-FIX1b: 状态文字改成中文（已完成/调用中）后，中文是全角，
        // 在 Courier 等宽字体下每字约占 2 个 ASCII 列宽。若仍按字符数
        // (statusLen=3) 算 statusLoc，标签会右溢出卡片、与工具名/参数重叠。
        // 按「列宽」预留右侧空间，replace 仍用字符数（长度不变，range 安全）。
        NSUInteger statusLen = MIN([statusText length], cols);
        NSString *statusClipped = [statusText substringToIndex:statusLen];
        // 中文字符按 2 列估算，ASCII 按 1 列。
        NSUInteger statusColumns = 0;
        for (NSUInteger ci = 0; ci < [statusClipped length]; ci++) {
            unichar ch = [statusClipped characterAtIndex:ci];
            statusColumns += (ch > 0x7F) ? 2 : 1;
        }
        if (statusColumns >= cols) statusColumns = cols - 1;
        NSUInteger statusLoc = cols - statusColumns - 1;
        if (statusLoc < 1) statusLoc = 1;
        [cardLine replaceCharactersInRange:NSMakeRange(statusLoc, statusLen)
                                 withString:statusClipped];
        [cardLine addAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
            mono, NSFontAttributeName,
            statusColor, NSForegroundColorAttributeName,
            cardBG, NSBackgroundColorAttributeName, nil]
                          range:NSMakeRange(statusLoc, statusLen)];

        // v261206-FIX (笔记13.8/13.27): 注释一直说"状态前留一格给发光指示块"，
        // 但从未真正画 —— 这就是工具卡"半成品/贴片感"的来源。这里把 statusLoc-1
        // 那格空格染成发光实色块（done=定格绿、calling=光带蓝），做出仪器读数的
        // 刻度指示。用背景色空格而非几何字符（▰ 在 iOS5 是豆腐块）；等长替换、
        // 行数不变 → 高度同源，零结构风险。
        if (statusLoc > 0) {
            [cardLine addAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
                statusColor, NSBackgroundColorAttributeName, nil]
                              range:NSMakeRange(statusLoc - 1, 1)];
        }

        // 3) 工具名放最左（accent 加粗）
        NSUInteger nameLen = MIN([toolName length], (statusLoc - 2));
        NSString *nameClipped = [toolName substringToIndex:nameLen];
        [cardLine replaceCharactersInRange:NSMakeRange(1, nameLen)
                                 withString:nameClipped];
        [cardLine addAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
            monoBold, NSFontAttributeName,
            accent, NSForegroundColorAttributeName,
            cardBG, NSBackgroundColorAttributeName, nil]
                          range:NSMakeRange(1, nameLen)];

        // 4) 参数跟在工具名后（灰色），截断以避免覆盖状态列
        NSUInteger argsStart = 1 + nameLen + 1;
        NSUInteger argsCap = (argsStart < statusLoc - 1) ? (statusLoc - 1 - argsStart) : 0;
        if (args.length > 0 && argsCap > 0) {
            NSUInteger argsLen = MIN([args length], argsCap);
            NSString *argsClipped = [args substringToIndex:argsLen];
            [cardLine replaceCharactersInRange:NSMakeRange(argsStart, argsLen)
                                     withString:argsClipped];
            [cardLine addAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
                mono, NSFontAttributeName,
                sub, NSForegroundColorAttributeName,
                cardBG, NSBackgroundColorAttributeName, nil]
                              range:NSMakeRange(argsStart, argsLen)];
        }
        // replace 后长度不变（等长替换空格），cardLineLen 仍有效
        [out appendAttributedString:cardLine];
        [out appendAttributedString:[[[NSAttributedString alloc]
            initWithString:@"\n" attributes:[NSDictionary dictionaryWithObjectsAndKeys:
                mono, NSFontAttributeName, sub, NSForegroundColorAttributeName, nil]] autorelease]];
    }
}

+ (void)_appendFencedCode:(NSArray *)lines
                       to:(NSMutableAttributedString *)out
                 baseFont:(UIFont *)baseFont
                    width:(CGFloat)width
{
    // v261202: 概念稿「深色终端」重绘 —— 深底浅字 + 行号 gutter + 语法高亮。
    // 刻意不用字符画窗口栏/三色灯/分隔线：用户明确反对"用字符代替 UI，会污染"，
    // 且几何 Unicode 在 iOS5 会渲染成豆腐块。
    // v261206-FIX (笔记13.28)：①语法高亮正文统一带 codeBG（修浅字浅底真 bug）；
    //   ②行号列宽随总行数自适应，超 99 行不错位；③长行按可用宽度折行，续行留
    //   同等宽度的空白 gutter 对齐，不再冲出屏幕被裁。所有折行只是往 attributed
    //   string 里多塞 \n 与空格，heightForMessage 的 boundingRect 天然同源。
    UIFont *mono = [UIFont fontWithName:@"Courier" size:[iOS6Theme typeMono]] ?: baseFont;
    UIColor *codeBG  = [iOS6Theme codeTerminalBgColor];
    UIColor *codeFG  = [iOS6Theme codeTerminalTextColor];
    UIColor *gutter  = [iOS6Theme codeTerminalGutterColor];

    // 上方分隔（不带上色，避免深色块和正文黏在一起）
    AppendAttrString(out, @"\n", mono, codeFG, nil, 0, 0);

    // 行号列宽：位数随总行数变化（至少 2 位），后跟 2 空格。
    NSUInteger totalLines = [lines count] > 0 ? [lines count] : 1;
    NSString *cntStr = [NSString stringWithFormat:@"%lu", (unsigned long)totalLines];
    NSUInteger digits = [cntStr length];
    if (digits < 2) digits = 2;
    NSMutableString *gutterBlank = [NSMutableString string];  // 续行占位（与行号等宽）
    for (NSUInteger d = 0; d < digits + 2; d++) [gutterBlank appendString:@" "];

    // 正文可用列数（等宽字体，按空格实宽）；width<=0 时不折行，向后兼容。
    CGFloat charW = [@" " sizeWithFont:mono].width;
    NSUInteger bodyCols = 0;
    if (charW > 0.0f && width > 0.0f) {
        CGFloat gutterW = (CGFloat)(digits + 2) * charW;
        CGFloat avail = width - gutterW - 4.0f;  // 4pt 右侧安全边距
        if (avail > charW) bodyCols = (NSUInteger)floorf(avail / charW);
    }

    // ── 代码体：行号 gutter + 语法高亮 + 长行折行 ────────────────
    NSUInteger lineNo = 1;
    for (NSString *line in lines) {
        // 把当前逻辑行按 bodyCols 切成若干视觉段（空行保留一段）。
        NSMutableArray *segs = [NSMutableArray array];
        NSUInteger lineLen = [line length];
        if (bodyCols > 8 && lineLen > bodyCols) {
            NSUInteger pos = 0;
            while (pos < lineLen) {
                NSUInteger take = MIN(bodyCols, lineLen - pos);
                [segs addObject:[line substringWithRange:NSMakeRange(pos, take)]];
                pos += take;
            }
        } else {
            [segs addObject:(lineLen > 0 ? line : @" ")];
        }

        for (NSUInteger s = 0; s < [segs count]; s++) {
            NSString *seg = [segs objectAtIndex:s];
            if (s == 0) {
                // 首段带行号（位数自适应，右对齐补空格）。
                NSString *numStr = [NSString stringWithFormat:@"%lu", (unsigned long)lineNo++];
                NSMutableString *ln = [NSMutableString string];
                for (NSUInteger p = [numStr length]; p < digits; p++) [ln appendString:@" "];
                [ln appendString:numStr];
                [ln appendString:@"  "];
                AppendAttrString(out, ln, mono, gutter, codeBG, 0, 0);
            } else {
                // 折行续段：留空白 gutter 与正文对齐，不重复行号。
                AppendAttrString(out, gutterBlank, mono, gutter, codeBG, 0, 0);
            }
            AppendHighlightedCodeLine(out, seg, mono, codeFG, codeBG);
            AppendAttrString(out, @"\n", mono, codeFG, codeBG, 0, 0);
        }
    }

    // 下方分隔
    AppendAttrString(out, @"\n", mono, codeFG, nil, 0, 0);
}

+ (void)_appendMathBlock:(NSArray *)lines
                      to:(NSMutableAttributedString *)out
                baseFont:(UIFont *)baseFont
{
    // v261207-B82：数学块改用衬线体 + LaTeX 子集转换（笔记：衬线体渲染）。
    UIFont *mathFont = _MDMathFont(baseFont);
    UIColor *fg = [iOS6Theme secondaryTextColor];
    UIColor *bg = [iOS6Theme codeBackgroundColor];

    // v261025-13: same clean style as code blocks — no │ prefix, no borders.
    AppendAttrString(out, @"\n", mathFont, fg, nil, 0, 0);
    for (NSString *line in lines) {
        NSString *display = _MDMathDisplay(line);
        AppendAttrString(out, display.length > 0 ? display : @" ", mathFont, fg, bg, 0, 0);
        AppendAttrString(out, @"\n", mathFont, fg, bg, 0, 0);
    }
    AppendAttrString(out, @"\n", mathFont, fg, nil, 0, 0);
}

+ (void)_appendHorizontalRuleTo:(NSMutableAttributedString *)out
                         baseFont:(UIFont *)baseFont
{
    // v261202: 细分隔线 —— 用不透明实色的背景空格行。
    // ① 不用字符画线（用户反对字符代替 UI + iOS5 豆腐块风险）；
    // ② 旧版用半透明背景色，深色底上被 subpixel 抗锯齿染成彩色虚线（用户图四
    //    反馈）—— 改用 paperBorder 不透明实色，消除彩边。
    UIColor *lineColor = [iOS6Theme paperBorderColor];
    AppendAttrString(out, @"\n", baseFont, lineColor, nil, 0, 0);
    AppendAttrString(out, @"                    ", baseFont, lineColor, lineColor, 0, 0);
    AppendAttrString(out, @"\n", baseFont, lineColor, nil, 0, 0);
}

// 显示列宽：ASCII/半角=1，中文/全角=2 —— Courier 下中文 fallback 到系统
// 字体约占两个 ASCII 宽，按此算列宽才能让各行的列界落在同一位置。
static NSUInteger _MDTableColumns(NSString *s)
{
    NSUInteger w = 0;
    for (NSUInteger i = 0; i < [s length]; i++) {
        w += ([s characterAtIndex:i] > 0x7F) ? 2 : 1;
    }
    return w;
}

// v261207-B82 (笔记13.28 "第三条路")：按给定显示列宽把一个单元格折成多行。
// 旧版 _MDTableFit 超宽直接 break 截断 —— b81 "不歪"是用丢字换来的。
// 新做法：按列宽手动折行，中文按 2 列宽且不被切断（剩余不足时整体挪到下一行），
// 每行补齐到 cols 列宽。配合 _appendTable 中"同行各 cell 取最大行数、短补空行"，
// 做到【列对齐 + 字一个不丢】；表格变高是正确表现，不是 bug。
// 折行后的串就是最终渲染串，boundingRect 直接量它 —— 高度测量天然同源。
static NSArray *_MDTableWrapCell(NSString *s, NSUInteger cols)
{
    if (cols < 2) cols = 2;
    NSMutableArray *lines = [NSMutableArray arrayWithCapacity:2];
    NSMutableString *cur = [NSMutableString stringWithCapacity:cols];
    NSUInteger w = 0;
    NSUInteger i = 0;
    NSUInteger len = [s length];
    while (i < len) {
        unichar c = [s characterAtIndex:i];
        NSUInteger step = 1;
        NSUInteger cw = (c > 0x7F) ? 2 : 1;
        // 代理对（emoji/扩展字符）当整体处理，占 2 列宽，不被从中切断。
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < len) {
            unichar lo = [s characterAtIndex:i + 1];
            if (lo >= 0xDC00 && lo <= 0xDFFF) { step = 2; cw = 2; }
        }
        if (w + cw > cols && w > 0) {
            while (w < cols) { [cur appendString:@" "]; w++; }
            [lines addObject:[NSString stringWithString:cur]];
            [cur setString:@""];
            w = 0;
        }
        if (step == 2) [cur appendFormat:@"%C%C", c, [s characterAtIndex:i + 1]];
        else           [cur appendFormat:@"%C", c];
        w += cw;
        i += step;
    }
    while (w < cols) { [cur appendString:@" "]; w++; }
    [lines addObject:[NSString stringWithString:cur]];
    return lines;
}

+ (void)_appendTable:(NSArray *)rows
                  to:(NSMutableAttributedString *)out
            baseFont:(UIFont *)baseFont
               width:(CGFloat)width
{
    // v261206-FIX (笔记13.28)：表格列错位的三个根因一次修掉——
    //   ① 列宽按 cell.length 字符数算，比例字体下中英文视觉宽度不同 → 改用
    //      Courier 等宽字体 + 显示列宽（中文=2列），各行列界落在同一位置；
    //   ② 去掉 " │ " 字符竖线（代码注释自己写着别用字符画 UI 却留了竖线，
    //      自相矛盾）→ 用列间空格 + 交替底色区分；
    //   ③ 长 cell 自动折行后第二列缩进丢失、列语义散架 → 按列宽截断为单行，
    //      结构上不再折行，列对齐稳定。
    // Parse rows into cells.
    NSMutableArray *table = [NSMutableArray arrayWithCapacity:[rows count]];
    NSUInteger maxCols = 0;
    for (NSString *row in rows) {
        NSString *body = row;
        if ([body hasPrefix:@"|"]) body = [body substringFromIndex:1];
        if ([body hasSuffix:@"|"]) body = [body substringToIndex:body.length - 1];
        NSArray *cells = [body componentsSeparatedByString:@"|"];
        NSMutableArray *trimmed = [NSMutableArray arrayWithCapacity:[cells count]];
        for (NSString *c in cells) {
            [trimmed addObject:[c stringByTrimmingCharactersInSet:
                                [NSCharacterSet whitespaceCharacterSet]]];
        }
        [table addObject:trimmed];
        if ([trimmed count] > maxCols) maxCols = [trimmed count];
    }
    if (maxCols == 0 || [table count] == 0) return;

    // 等宽字体（表头 Courier-Bold，正文 Courier）——列对齐的前提。
    UIFont *mono = [UIFont fontWithName:@"Courier" size:baseFont.pointSize] ?: baseFont;
    UIFont *monoBold = [UIFont fontWithName:@"Courier-Bold" size:baseFont.pointSize] ?: mono;
    CGFloat charW = [@" " sizeWithFont:mono].width;
    if (charW <= 0.0f) charW = 6.0f;

    // 理想列宽（显示列宽的最大值，跳过分隔行）。
    NSMutableArray *colWidths = [NSMutableArray arrayWithCapacity:maxCols];
    for (NSUInteger c = 0; c < maxCols; c++) [colWidths addObject:@(2)];  // 每列至少 2 列宽
    for (NSUInteger r = 0; r < [table count]; r++) {
        NSArray *row = [table objectAtIndex:r];
        BOOL isSeparator = YES;
        for (NSString *c in row) {
            if (![c hasPrefix:@"-"] && c.length > 0) { isSeparator = NO; break; }
        }
        if (isSeparator) continue;
        for (NSUInteger c = 0; c < [row count] && c < maxCols; c++) {
            NSUInteger w = _MDTableColumns([row objectAtIndex:c]);
            if (w > [[colWidths objectAtIndex:c] unsignedIntegerValue]) {
                [colWidths replaceObjectAtIndex:c withObject:@(w)];
            }
        }
    }

    // v261207-B82：折行方案下列宽策略随之调整 —— 不再无限压缩到"整行不折行"，
    // 而是给每列一个有界的宽度：太长的内容交给 _MDTableWrapCell 折行，太短的
    // 列保底。这样各列宽度稳定、对齐线固定，超长 cell 折成多行但字不丢。
    NSUInteger gapCols = (maxCols > 1) ? (maxCols - 1) * 2 : 0;  // 列间 2 空格
    NSUInteger idealTotal = gapCols;
    for (NSUInteger c = 0; c < maxCols; c++) idealTotal += [[colWidths objectAtIndex:c] unsignedIntegerValue];
    NSUInteger availCols = (width > 0.0f) ? (NSUInteger)floorf((width - 8.0f) / charW) : idealTotal;
    if (availCols < 10) availCols = 10;
    NSUInteger budget = (availCols > gapCols) ? (availCols - gapCols) : maxCols;
    // 每列上限：不超过可用预算的 60%，避免单行独占整表；下限 4 列宽（2 个中文）。
    NSUInteger upper = (budget > 0) ? (NSUInteger)lroundf((CGFloat)budget * 0.6f) : 20;
    if (upper < 6) upper = 6;
    for (NSUInteger c = 0; c < maxCols; c++) {
        NSUInteger w = [[colWidths objectAtIndex:c] unsignedIntegerValue];
        if (w > upper) w = upper;
        if (w < 4) w = 4;
        [colWidths replaceObjectAtIndex:c withObject:@(w)];
    }
    // 若各列上限之和仍超预算（列数多），再按比例收缩但不低于 4。
    NSUInteger cappedTotal = 0;
    for (NSUInteger c = 0; c < maxCols; c++) cappedTotal += [[colWidths objectAtIndex:c] unsignedIntegerValue];
    if (cappedTotal > budget && cappedTotal > 0) {
        for (NSUInteger c = 0; c < maxCols; c++) {
            NSUInteger w = [[colWidths objectAtIndex:c] unsignedIntegerValue];
            NSUInteger scaled = (NSUInteger)lroundf((CGFloat)w * budget / cappedTotal);
            if (scaled < 4) scaled = 4;
            [colWidths replaceObjectAtIndex:c withObject:@(scaled)];
        }
    }

    // Colors.
    UIColor *headerBg = [iOS6Theme isDarkMode]
        ? [UIColor colorWithRed:0.15f green:0.18f blue:0.25f alpha:1.0f]
        : [UIColor colorWithRed:0.90f green:0.93f blue:0.97f alpha:1.0f];
    UIColor *bodyBg1 = [iOS6Theme isDarkMode]
        ? [UIColor colorWithRed:0.10f green:0.10f blue:0.12f alpha:1.0f]
        : [UIColor colorWithRed:0.97f green:0.97f blue:0.97f alpha:1.0f];
    UIColor *bodyBg2 = [iOS6Theme codeBackgroundColor];
    UIColor *textColor = [iOS6Theme textColor];
    UIColor *headerColor = [iOS6Theme isDarkMode]
        ? [UIColor colorWithRed:0.85f green:0.88f blue:0.95f alpha:1.0f]
        : [UIColor colorWithRed:0.15f green:0.20f blue:0.35f alpha:1.0f];

    NSUInteger dataRowIdx = 0;
    for (NSUInteger r = 0; r < [table count]; r++) {
        NSArray *row = [table objectAtIndex:r];
        BOOL isSeparator = YES;
        for (NSString *c in row) {
            if (![c hasPrefix:@"-"] && c.length > 0) { isSeparator = NO; break; }
        }
        if (isSeparator) continue;

        BOOL isHeader = (dataRowIdx == 0);
        UIColor *rowBg = isHeader ? headerBg : (dataRowIdx % 2 == 1 ? bodyBg1 : bodyBg2);
        UIFont *rowFont = isHeader ? monoBold : mono;
        UIColor *rowColor = isHeader ? headerColor : textColor;

        // v261207-B82：每格按列宽折行，同行取最大折行数；短的格补空行对齐。
        NSUInteger maxLines = 1;
        NSMutableArray *wrappedCells = [NSMutableArray arrayWithCapacity:maxCols];
        for (NSUInteger c = 0; c < maxCols; c++) {
            NSString *cell = c < [row count] ? [row objectAtIndex:c] : @"";
            NSUInteger targetW = [[colWidths objectAtIndex:c] unsignedIntegerValue];
            NSArray *cellLines = _MDTableWrapCell(cell, targetW);
            [wrappedCells addObject:cellLines];
            if ([cellLines count] > maxLines) maxLines = [cellLines count];
        }
        for (NSUInteger ln = 0; ln < maxLines; ln++) {
            for (NSUInteger c = 0; c < maxCols; c++) {
                NSArray *cellLines = [wrappedCells objectAtIndex:c];
                NSUInteger targetW = [[colWidths objectAtIndex:c] unsignedIntegerValue];
                NSString *seg = ln < [cellLines count] ? [cellLines objectAtIndex:ln] : nil;
                if (!seg) {
                    NSMutableString *blank = [NSMutableString stringWithCapacity:targetW];
                    for (NSUInteger k = 0; k < targetW; k++) [blank appendString:@" "];
                    seg = blank;
                }
                if (c > 0) {
                    AppendAttrString(out, @"  ", rowFont, rowColor, rowBg, 0, 0);  // 列间空格，无字符竖线
                }
                AppendAttrString(out, seg, rowFont, rowColor, rowBg, 0, 0);
            }
            AppendAttrString(out, @"\n", rowFont, rowColor, rowBg, 0, 0);
        }
        dataRowIdx++;
    }
    AppendAttrString(out, @"\n", baseFont, textColor, nil, 0, 0);
}

// v261025-30: apply AppleColorEmoji font to emoji character ranges.
// iOS 6's NSAttributedString doesn't auto-fallback to the emoji font
// when the base font (Helvetica/Courier) lacks a glyph — the character
// renders as □ (tofu). This post-processing pass scans the final
// attributed string for emoji codepoints and overrides their font to
// AppleColorEmoji, which has color bitmap glyphs for Unicode 6.0 emoji.
// (Unicode 10+ emoji like 🧐🥳 still show □ — the iOS 6 emoji font
// simply doesn't have those glyphs; nothing we can do.)
+ (void)_applyEmojiFont:(NSMutableAttributedString *)out
              baseFont:(UIFont *)baseFont
{
    if (!out || out.length == 0) return;
    UIFont *emojiFont = [UIFont fontWithName:@"AppleColorEmoji"
                                        size:baseFont.pointSize];
    if (!emojiFont) return;

    NSString *str = out.string;
    NSUInteger len = str.length;
    NSUInteger i = 0;
    while (i < len) {
        unichar c = [str characterAtIndex:i];
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < len) {
            unichar low = [str characterAtIndex:i + 1];
            uint32_t cp = ((uint32_t)(c - 0xD800) << 10) + (low - 0xDC00) + 0x10000;
            if ((cp >= 0x1F300 && cp <= 0x1F9FF)) {
                [out addAttribute:NSFontAttributeName value:emojiFont
                           range:NSMakeRange(i, 2)];
                // v261103-55: 去掉零宽空格 U+200B — iOS 6 没有该 glyph 显示成方块
                // 原来插 U+200B 防 emoji 后字符重叠，但 U+200B 本身显示成 tofu 方块
            }
            i += 2;
        } else {
            if (c >= 0x2600 && c <= 0x27BF) {
                [out addAttribute:NSFontAttributeName value:emojiFont
                           range:NSMakeRange(i, 1)];
                // v261103-55: 去掉 BMP emoji 后的零宽空格（同上）
            }
            i++;
        }
    }
}

@end
