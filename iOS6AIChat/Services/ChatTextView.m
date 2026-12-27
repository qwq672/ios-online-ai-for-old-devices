//
//  ChatTextView.m
//  iOS6AIChat
//
//  见 .h 顶部说明。MRC，iOS 5 安全（仅使用 CoreText 3.2+ / UIKit 4+ API）。
//

#import "ChatTextView.h"
#import "iOS6Theme.h"
#import <CoreText/CoreText.h>

static NSString * const kChatBackgroundAttrName = @"ChatBackgroundColor";
static NSString * const kChatLinkAttrName       = @"ChatLink";
static NSString * const kChatAttachmentAttrName = @"NSAttachment";
// v261227-1: 固定 CTFrame path 高度（2^17 = 131072pt，float32 ulp≈0.0078pt，
// 可容纳约七千行），使 CTFrame 缓存只随 (range, width) 变化而命中，不随高度抖动。
static CGFloat const kChatCTFramePathHeight = 131072.0f;

#pragma mark - Paragraph style conversion

// NSParagraphStyle -> CTParagraphStyle。iOS 5 上部分属性不存在，逐个用
// respondsToSelector 守卫；value 指针必须活到 CTParagraphStyleCreate 返回，
// 所以所有局部变量都声明在函数作用域顶部。
static CTParagraphStyleRef ChatCreateCTParagraphStyle(NSParagraphStyle *ps)
{
    if (!ps) return NULL;

    CTParagraphStyleSetting settings[12];
    int n = 0;

    CTTextAlignment align = kCTLeftTextAlignment;
    if ([ps respondsToSelector:@selector(alignment)]) {
        switch ([ps alignment]) {
            case NSTextAlignmentCenter:    align = kCTCenterTextAlignment; break;
            case NSTextAlignmentRight:     align = kCTRightTextAlignment; break;
            case NSTextAlignmentJustified: align = kCTJustifiedTextAlignment; break;
            default:                       align = kCTLeftTextAlignment; break;
        }
    }
    settings[n].spec = kCTParagraphStyleSpecifierAlignment;
    settings[n].valueSize = sizeof(CTTextAlignment);
    settings[n].value = &align;
    n++;

    CTLineBreakMode lbm = kCTLineBreakByWordWrapping;
    if ([ps respondsToSelector:@selector(lineBreakMode)]) {
        switch ([ps lineBreakMode]) {
            case NSLineBreakByCharWrapping:     lbm = kCTLineBreakByCharWrapping; break;
            case NSLineBreakByClipping:         lbm = kCTLineBreakByClipping; break;
            case NSLineBreakByTruncatingHead:   lbm = kCTLineBreakByTruncatingHead; break;
            case NSLineBreakByTruncatingTail:   lbm = kCTLineBreakByTruncatingTail; break;
            case NSLineBreakByTruncatingMiddle: lbm = kCTLineBreakByTruncatingMiddle; break;
            default:                            lbm = kCTLineBreakByWordWrapping; break;
        }
    }
    settings[n].spec = kCTParagraphStyleSpecifierLineBreakMode;
    settings[n].valueSize = sizeof(CTLineBreakMode);
    settings[n].value = &lbm;
    n++;

    CGFloat lineSpacing = 0, paraSpacing = 0, paraSpacingBefore = 0;
    CGFloat headIndent = 0, tailIndent = 0, firstLineHeadIndent = 0;
    CGFloat minLineHeight = 0, maxLineHeight = 0, lineHeightMultiple = 0;

    if ([ps respondsToSelector:@selector(lineSpacing)]) {
        lineSpacing = [ps lineSpacing];
        settings[n].spec = kCTParagraphStyleSpecifierLineSpacing;
        settings[n].valueSize = sizeof(CGFloat);
        settings[n].value = &lineSpacing;
        n++;
    }
    if ([ps respondsToSelector:@selector(paragraphSpacing)]) {
        paraSpacing = [ps paragraphSpacing];
        settings[n].spec = kCTParagraphStyleSpecifierParagraphSpacing;
        settings[n].valueSize = sizeof(CGFloat);
        settings[n].value = &paraSpacing;
        n++;
    }
    if ([ps respondsToSelector:@selector(paragraphSpacingBefore)]) {
        paraSpacingBefore = [ps paragraphSpacingBefore];
        settings[n].spec = kCTParagraphStyleSpecifierParagraphSpacingBefore;
        settings[n].valueSize = sizeof(CGFloat);
        settings[n].value = &paraSpacingBefore;
        n++;
    }
    if ([ps respondsToSelector:@selector(headIndent)]) {
        headIndent = [ps headIndent];
        settings[n].spec = kCTParagraphStyleSpecifierHeadIndent;
        settings[n].valueSize = sizeof(CGFloat);
        settings[n].value = &headIndent;
        n++;
    }
    if ([ps respondsToSelector:@selector(tailIndent)]) {
        tailIndent = [ps tailIndent];
        settings[n].spec = kCTParagraphStyleSpecifierTailIndent;
        settings[n].valueSize = sizeof(CGFloat);
        settings[n].value = &tailIndent;
        n++;
    }
    if ([ps respondsToSelector:@selector(firstLineHeadIndent)]) {
        firstLineHeadIndent = [ps firstLineHeadIndent];
        settings[n].spec = kCTParagraphStyleSpecifierFirstLineHeadIndent;
        settings[n].valueSize = sizeof(CGFloat);
        settings[n].value = &firstLineHeadIndent;
        n++;
    }
    if ([ps respondsToSelector:@selector(minimumLineHeight)]) {
        minLineHeight = [ps minimumLineHeight];
        settings[n].spec = kCTParagraphStyleSpecifierMinimumLineHeight;
        settings[n].valueSize = sizeof(CGFloat);
        settings[n].value = &minLineHeight;
        n++;
    }
    if ([ps respondsToSelector:@selector(maximumLineHeight)]) {
        maxLineHeight = [ps maximumLineHeight];
        settings[n].spec = kCTParagraphStyleSpecifierMaximumLineHeight;
        settings[n].valueSize = sizeof(CGFloat);
        settings[n].value = &maxLineHeight;
        n++;
    }
    if ([ps respondsToSelector:@selector(lineHeightMultiple)]) {
        lineHeightMultiple = [ps lineHeightMultiple];
        if (lineHeightMultiple > 0.0f) {
            settings[n].spec = kCTParagraphStyleSpecifierLineHeightMultiple;
            settings[n].valueSize = sizeof(CGFloat);
            settings[n].value = &lineHeightMultiple;
            n++;
        }
    }

    return CTParagraphStyleCreate(settings, n);
}

#pragma mark - CTFont cache

// UIFont -> CTFont。MarkdownParser 一次解析内大量 run 复用同一批 UIFont 实例，
// 按 UIFont 指针身份缓存（持有 font，避免地址复用误命中），返回 +1 的 CTFontRef
// 由调用方 CFRelease。
typedef struct {
    UIFont *font;
    CTFontRef ctFont;
} ChatFontCacheEntry;

static ChatFontCacheEntry gChatFontCache[8];
static int gChatFontCacheNext = 0;

static CTFontRef ChatCreateCTFontForUIFont(UIFont *font)
{
    if (!font) return NULL;
    @synchronized([ChatCTText class]) {
        for (int i = 0; i < 8; i++) {
            if (gChatFontCache[i].font == font && gChatFontCache[i].ctFont) {
                return (CTFontRef)CFRetain(gChatFontCache[i].ctFont);
            }
        }
        CTFontRef ct = CTFontCreateWithName((CFStringRef)[font fontName],
                                            [font pointSize], NULL);
        if (!ct) return NULL;
        int slot = gChatFontCacheNext;
        gChatFontCacheNext = (gChatFontCacheNext + 1) % 8;
        if (gChatFontCache[slot].ctFont) {
            CFRelease(gChatFontCache[slot].ctFont);
        }
        if (gChatFontCache[slot].font) {
            [gChatFontCache[slot].font release];
        }
        gChatFontCache[slot].font = [font retain];
        gChatFontCache[slot].ctFont = ct;   // cache owns +1
        return (CTFontRef)CFRetain(ct);
    }
}

#pragma mark - Attachment fallback

// iOS 7+ 的内联图片以 NSTextAttachment (U+FFFC) 形式存在，CoreText 无法直接
// 绘制 NSTextAttachment。这里将其降级为「[图]」文本占位，保证渲染/测量同源且
// 不出现豆腐块；iOS 5/6 的 MarkdownParser 本身已走「[图:alt]」占位，不受影响。
static NSAttributedString *ChatReplaceAttachments(NSAttributedString *attr)
{
    NSUInteger len = attr.length;
    if (len == 0) return attr;

    NSMutableArray *ranges = nil;
    NSUInteger pos = 0;
    while (pos < len) {
        NSRange eff;
        NSDictionary *attrs = [attr attributesAtIndex:pos
                                longestEffectiveRange:&eff
                                              inRange:NSMakeRange(pos, len - pos)];
        if ([attrs objectForKey:kChatAttachmentAttrName]) {
            if (!ranges) ranges = [NSMutableArray array];
            [ranges addObject:[NSValue valueWithRange:eff]];
        }
        NSUInteger next = NSMaxRange(eff);
        if (next <= pos) break;
        pos = next;
    }
    if (!ranges) return attr;

    NSMutableAttributedString *m = [[attr mutableCopy] autorelease];
    UIFont *fallbackFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    UIColor *fallbackColor = [iOS6Theme textColor];
    NSString *repl = @"[图]";
    NSUInteger replLen = repl.length;

    for (NSInteger i = (NSInteger)[ranges count] - 1; i >= 0; i--) {
        NSRange r = [[ranges objectAtIndex:(NSUInteger)i] rangeValue];
        if (r.location + r.length > m.length) continue;
        [m replaceCharactersInRange:r withString:repl];
        NSRange nr = NSMakeRange(r.location, replLen);
        if (nr.location + nr.length > m.length) continue;
        [m removeAttribute:kChatAttachmentAttrName range:nr];
        if ([m attribute:NSFontAttributeName atIndex:nr.location effectiveRange:NULL] == nil) {
            [m addAttribute:NSFontAttributeName value:fallbackFont range:nr];
        }
        if ([m attribute:NSForegroundColorAttributeName atIndex:nr.location effectiveRange:NULL] == nil) {
            [m addAttribute:NSForegroundColorAttributeName value:fallbackColor range:nr];
        }
    }
    return m;
}

#pragma mark - Background drawing

static void ChatDrawBackgrounds(CFAttributedStringRef attr,
                                CTFrameRef frame,
                                CGContextRef ctx,
                                CGRect bounds)
{
    CFArrayRef lines = CTFrameGetLines(frame);
    CFIndex lineCount = lines ? CFArrayGetCount(lines) : 0;
    if (lineCount <= 0) return;

    CGPoint *origins = (CGPoint *)malloc(sizeof(CGPoint) * (size_t)lineCount);
    if (!origins) return;
    CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), origins);

    CFIndex attrLen = CFAttributedStringGetLength(attr);
    if (attrLen <= 0) {
        free(origins);
        return;
    }

    for (CFIndex i = 0; i < lineCount; i++) {
        CTLineRef line = (CTLineRef)CFArrayGetValueAtIndex(lines, i);
        CFRange lineRange = CTLineGetStringRange(line);
        CFIndex lineStart = lineRange.location;
        CFIndex lineEnd = lineRange.location + lineRange.length;
        if (lineEnd > attrLen) lineEnd = attrLen;
        if (lineStart < 0) lineStart = 0;
        if (lineEnd <= lineStart) continue;

        CGFloat ascent = 0, descent = 0, leading = 0;
        CGFloat lineW = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
        (void)leading;

        // v261216-B99: 先判断整行是否全部带底色（代码块/表格行/引用块）。
        // 是则先用首个 run 的颜色铺满整行宽度，再叠加颜色不同的 run（例如
        // 工具卡的强调色刻度块）；这样不会再在最后一个字形后留白。
        CFIndex p = lineStart;
        BOOL allHaveBg = YES;
        CGColorRef firstBg = NULL;
        while (p < lineEnd) {
            CFRange eff;
            CGColorRef color = (CGColorRef)CFAttributedStringGetAttributeAndLongestEffectiveRange(
                attr, p, (CFStringRef)kChatBackgroundAttrName,
                CFRangeMake(0, attrLen), &eff);
            CFIndex runEnd = eff.location + eff.length;
            if (runEnd > lineEnd) runEnd = lineEnd;
            if (runEnd <= p) { allHaveBg = NO; break; }
            if (!color) { allHaveBg = NO; break; }
            if (p == lineStart) firstBg = color;
            p = runEnd;
        }

        if (allHaveBg && firstBg) {
            CGRect full = CGRectMake(0, origins[i].y - descent,
                                     bounds.size.width, ascent + descent);
            CGContextSetFillColorWithColor(ctx, firstBg);
            CGContextFillRect(ctx, full);

            // 叠加与整行底色不同的局部色块（保持原有位置）。
            p = lineStart;
            while (p < lineEnd) {
                CFRange eff;
                CGColorRef color = (CGColorRef)CFAttributedStringGetAttributeAndLongestEffectiveRange(
                    attr, p, (CFStringRef)kChatBackgroundAttrName,
                    CFRangeMake(0, attrLen), &eff);
                CFIndex runStart = eff.location;
                CFIndex runEnd = eff.location + eff.length;
                if (runStart < p) runStart = p;
                if (runEnd > lineEnd) runEnd = lineEnd;
                if (runEnd <= p) break;
                if (color && !CGColorEqualToColor(color, firstBg)) {
                    CGFloat x0 = CTLineGetOffsetForStringIndex(line, runStart, NULL);
                    CGFloat x1 = (runEnd >= lineEnd)
                        ? lineW
                        : CTLineGetOffsetForStringIndex(line, runEnd, NULL);
                    if (x1 < x0) x1 = x0;
                    if (x1 - x0 > 0.5f) {
                        CGRect hr = CGRectMake(origins[i].x + x0,
                                               origins[i].y - descent,
                                               x1 - x0, ascent + descent);
                        CGContextSetFillColorWithColor(ctx, color);
                        CGContextFillRect(ctx, hr);
                    }
                }
                p = runEnd;
            }
            continue;
        }

        // 非整行底色（行内代码 chip 等）：按 run 精确绘制。
        p = lineStart;
        while (p < lineEnd) {
            CFRange eff;
            CGColorRef color = (CGColorRef)CFAttributedStringGetAttributeAndLongestEffectiveRange(
                attr, p, (CFStringRef)kChatBackgroundAttrName,
                CFRangeMake(0, attrLen), &eff);
            CFIndex runStart = eff.location;
            CFIndex runEnd = eff.location + eff.length;
            if (runStart < p) runStart = p;
            if (runEnd > lineEnd) runEnd = lineEnd;
            if (runEnd <= p) break;

            if (color) {
                CGFloat x0 = CTLineGetOffsetForStringIndex(line, runStart, NULL);
                CGFloat x1 = (runEnd >= lineEnd)
                    ? lineW
                    : CTLineGetOffsetForStringIndex(line, runEnd, NULL);
                if (x1 < x0) x1 = x0;
                CGFloat w = x1 - x0;
                if (w > 0.5f) {
                    CGRect hr = CGRectMake(origins[i].x + x0,
                                           origins[i].y - descent,
                                           w, ascent + descent);
                    CGContextSetFillColorWithColor(ctx, color);
                    CGContextFillRect(ctx, hr);
                }
            }
            p = runEnd;
        }
    }

    free(origins);
}

#pragma mark - ChatCTText

@implementation ChatCTText

- (id)initWithAttributedString:(NSAttributedString *)attr
{
    self = [super init];
    if (!self) return nil;

    if (!attr) {
        attr = [[[NSAttributedString alloc] initWithString:@""] autorelease];
    }
    NSAttributedString *src = ChatReplaceAttachments(attr);
    NSString *str = [src string] ?: @"";

    CFMutableAttributedStringRef out = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0);
    if (!out) {
        [self release];
        return nil;
    }
    CFAttributedStringReplaceString(out, CFRangeMake(0, 0), (CFStringRef)str);

    UIFont *defaultFont = [UIFont systemFontOfSize:[iOS6Theme fontPointSizeForBase:15]];
    UIColor *defaultColor = [iOS6Theme textColor];

    NSUInteger len = src.length;
    NSUInteger pos = 0;
    BOOL hasBg = NO;
    while (pos < len) {
        NSRange eff;
        NSDictionary *attrs = [src attributesAtIndex:pos
                                longestEffectiveRange:&eff
                                              inRange:NSMakeRange(pos, len - pos)];
        if (eff.length == 0) break;
        CFRange r = CFRangeMake((CFIndex)eff.location, (CFIndex)eff.length);

        UIFont *font = [attrs objectForKey:NSFontAttributeName];
        if (![font isKindOfClass:[UIFont class]]) font = defaultFont;
        CTFontRef ctFont = ChatCreateCTFontForUIFont(font);
        if (ctFont) {
            CFAttributedStringSetAttribute(out, r, kCTFontAttributeName, ctFont);
            CFRelease(ctFont);
        }

        UIColor *fg = [attrs objectForKey:NSForegroundColorAttributeName];
        if (![fg isKindOfClass:[UIColor class]]) fg = defaultColor;
        CGColorRef fgCG = [fg CGColor];
        if (fgCG) {
            CFAttributedStringSetAttribute(out, r, kCTForegroundColorAttributeName, fgCG);
        }

        UIColor *bg = [attrs objectForKey:NSBackgroundColorAttributeName];
        if ([bg isKindOfClass:[UIColor class]]) {
            CGColorRef bgCG = [bg CGColor];
            if (bgCG) {
                CFAttributedStringSetAttribute(out, r,
                    (CFStringRef)kChatBackgroundAttrName, bgCG);
                hasBg = YES;
            }
        }

        id underline = [attrs objectForKey:NSUnderlineStyleAttributeName];
        if (underline) {
            CFAttributedStringSetAttribute(out, r, kCTUnderlineStyleAttributeName,
                                           (CFTypeRef)underline);
        }

        id psObj = [attrs objectForKey:@"NSParagraphStyle"];
        if (psObj && [psObj respondsToSelector:@selector(alignment)]) {
            CTParagraphStyleRef cps = ChatCreateCTParagraphStyle((NSParagraphStyle *)psObj);
            if (cps) {
                CFAttributedStringSetAttribute(out, r, kCTParagraphStyleAttributeName, cps);
                CFRelease(cps);
            }
        }

        id link = [attrs objectForKey:NSLinkAttributeName];
        if ([link isKindOfClass:[NSURL class]]) {
            link = [(NSURL *)link absoluteString];
        }
        if ([link isKindOfClass:[NSString class]] && [(NSString *)link length] > 0) {
            CFAttributedStringSetAttribute(out, r,
                (CFStringRef)kChatLinkAttrName, (CFTypeRef)link);
        }

        NSUInteger next = NSMaxRange(eff);
        if (next <= pos) break;
        pos = next;
    }

    _ctAttr = out;   // owns +1
    _ctFramesetter = CTFramesetterCreateWithAttributedString(out);
    _plainString = [str copy];
    _length = str.length;
    _hasBackground = hasBg;
    return self;
}

+ (ChatCTText *)textWithString:(NSString *)string font:(UIFont *)font color:(UIColor *)color
{
    NSString *s = string ?: @"";
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    if (font) [attrs setObject:font forKey:NSFontAttributeName];
    if (color) [attrs setObject:color forKey:NSForegroundColorAttributeName];
    NSAttributedString *a = [[[NSAttributedString alloc] initWithString:s
                                                             attributes:attrs] autorelease];
    return [[[ChatCTText alloc] initWithAttributedString:a] autorelease];
}

- (void)dealloc
{
    @synchronized(self) {
        for (int i = 0; i < 4; i++) {
            if (_frameCache[i]) { CFRelease(_frameCache[i]); _frameCache[i] = NULL; }
        }
        for (int i = 0; i < 2; i++) {
            [_tileRangesCache[i] release]; _tileRangesCache[i] = nil;
        }
    }
    if (_ctFramesetter) { CFRelease(_ctFramesetter); _ctFramesetter = NULL; }
    if (_ctAttr) { CFRelease(_ctAttr); _ctAttr = NULL; }
    [_plainString release];
    _plainString = nil;
    [super dealloc];
}

// Returns +1 CTFrameRef owned by caller (cache keeps its own +1).
- (CTFrameRef)_retainFrameForRange:(NSRange)range width:(CGFloat)w height:(CGFloat)h
{
    if (!_ctFramesetter || !(w > 0.0f) || !(h > 0.0f)) return NULL;
    if (_length == 0 || range.length == 0 || range.location >= _length) return NULL;
    if (range.location + range.length > _length || range.location + range.length < range.location) {
        range.length = _length - range.location;
    }
    @synchronized(self) {
        NSUInteger slot = 0;
        NSUInteger oldestTick = 0xFFFFFFFFu;
        for (NSUInteger i = 0; i < 4; i++) {
            if (_frameCache[i]) {
                if (NSEqualRanges(_frameRangeCache[i], range) &&
                    _frameWCache[i] == w && _frameHCache[i] == h) {
                    return (CTFrameRef)CFRetain(_frameCache[i]);
                }
                if (_frameTickCache[i] < oldestTick) {
                    oldestTick = _frameTickCache[i];
                    slot = i;
                }
            } else {
                slot = i;
                break;
            }
        }
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathAddRect(path, NULL, CGRectMake(0, 0, w, h));
        CTFrameRef f = CTFramesetterCreateFrame(_ctFramesetter,
            CFRangeMake((CFIndex)range.location, (CFIndex)range.length), path, NULL);
        CGPathRelease(path);
        if (!f) return NULL;
        if (_frameCache[slot]) CFRelease(_frameCache[slot]);
        _frameCache[slot] = (CTFrameRef)CFRetain(f);
        _frameRangeCache[slot] = range;
        _frameWCache[slot] = w;
        _frameHCache[slot] = h;
        _frameClock++;
        _frameTickCache[slot] = _frameClock;
        return f;
    }
}

- (NSUInteger)length
{
    return _length;
}

- (CGSize)measureSizeForWidth:(CGFloat)width
{
    return [self measureSizeForRange:NSMakeRange(0, _length) width:width];
}

- (CGSize)measureSizeForRange:(NSRange)range width:(CGFloat)width
{
    if (!_ctFramesetter || _length == 0 || !(width > 0.0f) || range.length == 0) {
        return CGSizeZero;
    }
    if (range.location >= _length) return CGSizeZero;
    if (range.location + range.length > _length || range.location + range.length < range.location) {
        range.length = _length - range.location;
    }
    @synchronized(self) {
        for (int i = 0; i < 8; i++) {
            if (_measureValid[i] && _measureWCache[i] == width &&
                NSEqualRanges(_measureRangeCache[i], range)) {
                return _measureSzCache[i];
            }
        }
    }
    CGSize constraint = CGSizeMake(width, CGFLOAT_MAX);
    CFRange fitRange = CFRangeMake(0, 0);
    CGSize sz;
    @synchronized(self) {
        if (!_ctFramesetter) return CGSizeZero;
        sz = CTFramesetterSuggestFrameSizeWithConstraints(
            _ctFramesetter, CFRangeMake((CFIndex)range.location, (CFIndex)range.length),
            NULL, constraint, &fitRange);
    }
    sz.width = ceilf(sz.width);
    sz.height = ceilf(sz.height);
    if (sz.height < 0) sz.height = 0;
    @synchronized(self) {
        NSUInteger slot = _measureNext % 8;
        _measureNext++;
        _measureValid[slot] = YES;
        _measureWCache[slot] = width;
        _measureRangeCache[slot] = range;
        _measureSzCache[slot] = sz;
    }
    return sz;
}

- (CGFloat)maxLineWidth
{
    return [self maxLineWidthForWidth:1000000.0f];
}

- (CGFloat)_maxLineWidthUncachedForWidth:(CGFloat)width
{
    if (!_ctAttr || _length == 0 || !(width > 0.0f)) return 0.0f;
    CTTypesetterRef ts = CTTypesetterCreateWithAttributedString(_ctAttr);
    if (!ts) return 0.0f;
    CFIndex start = 0;
    CFIndex len = (CFIndex)_length;
    CGFloat maxW = 0.0f;
    while (start < len) {
        CFIndex count = CTTypesetterSuggestLineBreak(ts, start, (double)width);
        if (count <= 0) count = 1;
        if (start + count > len) count = len - start;
        CTLineRef line = CTTypesetterCreateLine(ts, CFRangeMake(start, count));
        if (line) {
            CGFloat w = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
            if (w > maxW) maxW = w;
            CFRelease(line);
        }
        start += count;
    }
    CFRelease(ts);
    return ceilf(maxW);
}

- (CGFloat)maxLineWidthForWidth:(CGFloat)width
{
    if (!_ctAttr || _length == 0 || !(width > 0.0f)) return 0.0f;
    @synchronized(self) {
        for (int i = 0; i < 4; i++) {
            if (_maxLineWidthValid[i] && _maxLineWidthW[i] == width) {
                return _maxLineWidthVal[i];
            }
        }
    }
    CGFloat val = [self _maxLineWidthUncachedForWidth:width];
    @synchronized(self) {
        NSUInteger slot = _maxLineWidthNext % 4;
        _maxLineWidthNext++;
        _maxLineWidthValid[slot] = YES;
        _maxLineWidthW[slot] = width;
        _maxLineWidthVal[slot] = val;
    }
    return val;
}

- (NSArray *)tileRangesForWidth:(CGFloat)width maxHeight:(CGFloat)maxHeight
{
    if (!_ctAttr || _length == 0) return [NSArray array];
    if (!(width > 0.0f)) width = 320.0f;
    if (!(maxHeight >= 120.0f)) maxHeight = 480.0f;
    @synchronized(self) {
        for (int i = 0; i < 2; i++) {
            if (_tileRangesCache[i] && _tileWidthCache[i] == width &&
                _tileMaxHCache[i] == maxHeight) {
                return [[_tileRangesCache[i] retain] autorelease];
            }
        }
    }
    CTTypesetterRef ts = CTTypesetterCreateWithAttributedString(_ctAttr);
    if (!ts) {
        return [NSArray arrayWithObject:[NSValue valueWithRange:NSMakeRange(0, _length)]];
    }
    NSMutableArray *ranges = [NSMutableArray array];
    CFIndex start = 0;
    CFIndex len = (CFIndex)_length;
    NSUInteger tileStart = 0;
    CGFloat tileH = 0.0f;
    while (start < len) {
        CFIndex count = CTTypesetterSuggestLineBreak(ts, start, (double)width);
        if (count <= 0) count = 1;
        if (start + count > len) count = len - start;
        CTLineRef line = CTTypesetterCreateLine(ts, CFRangeMake(start, count));
        CGFloat ascent = 0, descent = 0, leading = 0;
        if (line) {
            CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
            CFRelease(line);
        }
        CGFloat lineH = ascent + descent + leading;
        if (lineH <= 0.0f) lineH = 18.0f;
        if (tileH > 0.0f && tileH + lineH > maxHeight) {
            NSUInteger end = (NSUInteger)start;
            if (end > tileStart) {
                [ranges addObject:[NSValue valueWithRange:
                                   NSMakeRange(tileStart, end - tileStart)]];
            }
            tileStart = end;
            tileH = 0.0f;
        }
        tileH += lineH;
        start += count;
    }
    if (tileStart < _length) {
        [ranges addObject:[NSValue valueWithRange:
                           NSMakeRange(tileStart, _length - tileStart)]];
    }
    CFRelease(ts);
    if ([ranges count] == 0) {
        [ranges addObject:[NSValue valueWithRange:NSMakeRange(0, _length)]];
    }
    @synchronized(self) {
        NSUInteger slot = _tileCacheNext % 2;
        _tileCacheNext++;
        [_tileRangesCache[slot] release];
        _tileRangesCache[slot] = [ranges copy];
        _tileWidthCache[slot] = width;
        _tileMaxHCache[slot] = maxHeight;
    }
    return ranges;
}

- (void)drawInContext:(CGContextRef)ctx bounds:(CGRect)bounds
{
    [self drawRange:NSMakeRange(0, _length) inContext:ctx bounds:bounds];
}

- (void)drawRange:(NSRange)range inContext:(CGContextRef)ctx bounds:(CGRect)bounds
{
    if (!_ctFramesetter || !ctx || !(bounds.size.width > 0.0f) || !(bounds.size.height > 0.0f)) {
        return;
    }
    if (_length == 0 || range.length == 0 || range.location >= _length) return;
    if (range.location + range.length > _length || range.location + range.length < range.location) {
        range.length = _length - range.location;
    }
    CGContextSaveGState(ctx);
    CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
    // UIKit 坐标（y 向下）→ CoreText 坐标（y 向上）。
    // 平移距离与 path 高度同为 kChatCTFramePathHeight 时，CT 原点偏移恰好抵消：
    // 每行在视图内的屏幕坐标与按 bounds.size.height 建立 frame 完全一致。
    CGContextTranslateCTM(ctx, 0, kChatCTFramePathHeight);
    CGContextScaleCTM(ctx, 1, -1);

    CTFrameRef frame = [self _retainFrameForRange:range
                                           width:bounds.size.width
                                          height:kChatCTFramePathHeight];
    if (frame) {
        if (_hasBackground) {
            ChatDrawBackgrounds(_ctAttr, frame, ctx, bounds);
        }
        CTFrameDraw(frame, ctx);
        CFRelease(frame);
    }
    CGContextRestoreGState(ctx);
}

- (NSString *)urlAtPoint:(CGPoint)point inBounds:(CGRect)bounds
{
    return [self urlAtPoint:point inBounds:bounds range:NSMakeRange(0, _length)];
}

- (NSString *)urlAtPoint:(CGPoint)point inBounds:(CGRect)bounds range:(NSRange)range
{
    if (!_ctFramesetter || _length == 0 || range.length == 0 ||
        !(bounds.size.width > 0.0f) || !(bounds.size.height > 0.0f)) {
        return nil;
    }
    if (range.location >= _length) return nil;
    if (range.location + range.length > _length || range.location + range.length < range.location) {
        range.length = _length - range.location;
    }
    // UIKit point (origin top-left) -> CoreText point (origin bottom-left).
    CGPoint p = CGPointMake(point.x, kChatCTFramePathHeight - point.y);

    CTFrameRef frame = [self _retainFrameForRange:range
                                           width:bounds.size.width
                                          height:kChatCTFramePathHeight];
    if (!frame) return nil;

    NSString *result = nil;
    CFArrayRef lines = CTFrameGetLines(frame);
    CFIndex lineCount = lines ? CFArrayGetCount(lines) : 0;
    CGPoint *origins = NULL;
    if (lineCount > 0) {
        origins = (CGPoint *)malloc(sizeof(CGPoint) * (size_t)lineCount);
        if (origins) CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), origins);
    }

    for (CFIndex i = 0; i < lineCount && origins && !result; i++) {
        CTLineRef line = (CTLineRef)CFArrayGetValueAtIndex(lines, i);
        CGFloat ascent = 0, descent = 0, leading = 0;
        CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
        (void)leading;
        CGFloat top = origins[i].y + ascent + 4.0f;
        CGFloat bottom = origins[i].y - descent - 4.0f;
        if (p.y > top || p.y < bottom) continue;

        CGPoint linePoint = CGPointMake(p.x - origins[i].x, p.y - origins[i].y);
        CFIndex idx = CTLineGetStringIndexForPosition(line, linePoint);
        if (idx == kCFNotFound) continue;
        if (idx >= (CFIndex)_length) idx = (CFIndex)_length - 1;
        if (idx < 0) continue;

        // 1) 显式链接属性（markdown [label](url) / ![alt](url)）
        for (CFIndex off = 0; off < 2 && !result; off++) {
            CFIndex ci = idx - off;
            if (ci < 0 || ci >= (CFIndex)_length) continue;
            CFTypeRef link = CFAttributedStringGetAttribute(_ctAttr, ci,
                (CFStringRef)kChatLinkAttrName, NULL);
            if (link) {
                result = [(NSString *)link copy];
                break;
            }
        }
        if (result) break;

        // 2) 裸 URL：只对命中的这一行跑 NSDataDetector（成本可控）。
        CFRange lr = CTLineGetStringRange(line);
        if (lr.location < 0) continue;
        NSUInteger loc = (NSUInteger)lr.location;
        if (loc >= _length) continue;
        NSUInteger lLen = (NSUInteger)lr.length;
        if (loc + lLen > _length) lLen = _length - loc;
        if (lLen == 0) continue;
        NSUInteger uidx = (NSUInteger)idx;
        if (uidx < loc || uidx >= loc + lLen) continue;
        // 只在点击位置前后有限窗口内跑 detector，避免超长行/大段代码全量正则扫描。
        NSUInteger wStart = uidx, wEnd = uidx;
        NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
        while (wStart > loc && uidx - wStart < 1024 &&
               ![ws characterIsMember:[_plainString characterAtIndex:wStart - 1]]) {
            wStart--;
        }
        while (wEnd < loc + lLen && wEnd - uidx < 2048 &&
               ![ws characterIsMember:[_plainString characterAtIndex:wEnd]]) {
            wEnd++;
        }
        if (wEnd <= wStart) continue;
        NSString *lineStr = [_plainString substringWithRange:NSMakeRange(wStart, wEnd - wStart)];
        static NSDataDetector *detector = nil;
        @synchronized([ChatCTText class]) {
            if (!detector) {
                detector = [[NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink
                                                            error:NULL] retain];
            }
        }
        if (!detector) continue;
        NSArray *matches = nil;
        @synchronized(detector) {
            matches = [[detector matchesInString:lineStr
                                         options:0
                                           range:NSMakeRange(0, lineStr.length)] retain];
        }
        for (NSTextCheckingResult *m in matches) {
            if (m.resultType != NSTextCheckingTypeLink || !m.URL) continue;
            NSUInteger matchStart = wStart + m.range.location;
            NSUInteger matchEnd = matchStart + m.range.length;
            if (uidx >= matchStart && uidx < matchEnd) {
                result = [[m.URL absoluteString] copy];
                break;
            }
        }
        [matches release];
    }

    if (origins) free(origins);
    CFRelease(frame);
    return result ? [result autorelease] : nil;
}

@end

#pragma mark - ChatTextView

@implementation ChatTextView

@synthesize ctText = _ctText, charRange = _charRange, delegate = _delegate;

- (id)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        // v261227-1: TopLeft + 尺寸变化显式重绘：纯 origin 移动不重画，尺寸变化命中 CTFrame 缓存。
        self.contentMode = UIViewContentModeTopLeft;
        self.userInteractionEnabled = YES;
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(_handleTap:)];
        tap.numberOfTapsRequired = 1;
        tap.cancelsTouchesInView = NO;
        [self addGestureRecognizer:tap];
        [tap release];
    }
    return self;
}

- (void)dealloc
{
    [_ctText release];
    _ctText = nil;
    _delegate = nil;
    [super dealloc];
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

- (void)setCtText:(ChatCTText *)ctText
{
    [self setCtText:ctText range:NSMakeRange(0, [ctText length])];
}

- (void)setCtText:(ChatCTText *)ctText range:(NSRange)range
{
    if (_ctText == ctText && NSEqualRanges(_charRange, range)) return;
    [_ctText release];
    _ctText = [ctText retain];
    _charRange = range;
    [self setNeedsDisplay];
}

- (void)setCharRange:(NSRange)range
{
    if (NSEqualRanges(_charRange, range)) return;
    _charRange = range;
    [self setNeedsDisplay];
}

- (void)setAttributedText:(NSAttributedString *)attr
{
    ChatCTText *t = attr ? [[[ChatCTText alloc] initWithAttributedString:attr] autorelease] : nil;
    self.ctText = t;
}

- (void)drawRect:(CGRect)rect
{
    if (!_ctText) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    [_ctText drawRange:_charRange inContext:ctx bounds:self.bounds];
}

- (void)_handleTap:(UITapGestureRecognizer *)gr
{
    if (!_ctText || !_delegate) return;
    if (![_delegate respondsToSelector:@selector(chatTextView:didTapURL:)]) return;
    CGPoint pt = [gr locationInView:self];
    NSString *urlStr = [_ctText urlAtPoint:pt inBounds:self.bounds range:_charRange];
    if (!urlStr || urlStr.length == 0) return;
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;
    [_delegate chatTextView:self didTapURL:url];
}

@end
