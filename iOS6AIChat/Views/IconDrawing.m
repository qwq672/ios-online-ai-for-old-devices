//
//  IconDrawing.m
//  iOS6AIChat
//
//  Each icon is drawn at the centre of the requested size box. Stroke
//  weights and proportions are tuned for ~28pt button icons.
//

#import "IconDrawing.h"
#import "iOS6Theme.h"   // v261204: 头像铭牌/品牌锚点取主题 token

@interface IconDrawing ()
// v261206-BIG: 图标立体浮雕（前向声明，老 armv7 编译器要求先声明后调用）
+ (UIImage *)_embossIcon:(UIImage *)icon size:(CGSize)size;
@end

@implementation IconDrawing

+ (UIImage *)imageForType:(IconType)type
                     size:(CGSize)size
                    color:(UIColor *)color
{
    if (!color) color = [UIColor blackColor];

    // For icons that have PNG assets (from user-provided SVGs), load the
    // PNG and tint it with the requested color. This gives nicer-looking
    // icons than the hand-drawn CoreGraphics versions.
    NSString *pngName = nil;
    switch (type) {
        case IconTypeLightbulb:   pngName = @"lightbulb";   break;
        case IconTypeCamera:      pngName = @"camera";      break;
        case IconTypeSendArrow:   pngName = @"send";        break;
        default: break;  // other types use CoreGraphics below
    }
    if (pngName) {
        UIImage *base = [UIImage imageNamed:pngName];
        if (base) {
            return [self _tintImage:base withColor:color size:size];
        }
        // Fall through to CoreGraphics if PNG not found.
    }

    // CoreGraphics fallback for all icons.
    UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSetFillColorWithColor(ctx, color.CGColor);
    CGContextSetStrokeColorWithColor(ctx, color.CGColor);

    CGFloat w = size.width, h = size.height;
    CGFloat cx = w * 0.5f, cy = h * 0.5f;
    // v261113: 统一线宽（DS 批评"粗细不一"）
    // 所有图标用同一公式，视觉粗细一致
    CGFloat stdLineW = MAX(1.5f, w * 0.10f);
    CGContextSetLineWidth(ctx, stdLineW);

    switch (type) {
        case IconTypeLightbulb:   [self _drawLightbulb:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeGlobe:        [self _drawGlobe:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeCamera:       [self _drawCamera:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeSendArrow:    [self _drawSendArrow:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeGear:         [self _drawGear:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeChatBubble:   [self _drawChatBubble:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeClock:        [self _drawClock:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeRefresh:      [self _drawRefresh:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeCopy:         [self _drawCopy:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeHamburger:    [self _drawHamburger:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeLayers:       [self _drawLayers:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypePerson:       [self _drawPerson:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeDoc:          [self _drawDoc:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeExport:       [self _drawExport:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeImageGen:      [self _drawImageGen:ctx cx:cx cy:cy w:w h:h]; break;
        case IconTypeSparkle:       [self _drawSparkle:ctx cx:cx cy:cy w:w h:h]; break;
    }

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    // v261206-BIG(笔记13.22(2)): 图标原来全是单色剪影、无任何高光/阴影，
    // 不在任何一套拟物语言里。往立体走：给 CoreGraphics 图标叠一层"顶部高光+
    // 底部暗边"的浮雕（只做 alpha 形状上的明暗，不改色相/不削平）。iOS7+ 扁平
    // 分支跳过，保持系统扁平观感。
    if (img && !IsIOS7OrLater()) {
        img = [self _embossIcon:img size:size];
    }
    return img;
}

// v261206-BIG: 给单色图标叠立体浮雕 —— 用 SourceAtop 在已有 alpha 形状内
// 画一道上亮下暗的渐变 + 顶部 1px 高光 + 底部内阴影，让图标像"压印的金属片"
// 而不是纯色纸片。只动明暗，不动原始颜色，符合"往立体走、不削平"。
+ (UIImage *)_embossIcon:(UIImage *)icon size:(CGSize)size
{
    if (!icon) return nil;
    CGFloat scale = [icon scale];
    if (scale <= 0) scale = 1;
    UIGraphicsBeginImageContextWithOptions(size, NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return icon;
    }
    CGRect area = CGRectMake(0, 0, size.width, size.height);
    [icon drawInRect:area];
    // SourceAtop: 只在图标自身 alpha 区域内叠加，边缘不溢出。
    CGContextSetBlendMode(ctx, kCGBlendModeSourceAtop);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat locs[3] = { 0.0f, 0.45f, 1.0f };
    CGFloat comps[12] = {
        1.0f, 1.0f, 1.0f, 0.45f,   // 顶部白高光
        1.0f, 1.0f, 1.0f, 0.0f,    // 中部透明
        0.0f, 0.0f, 0.0f, 0.30f    // 底部暗边
    };
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, locs, 3);
    CGContextDrawLinearGradient(ctx, grad,
                                CGPointMake(0, 0),
                                CGPointMake(0, size.height), 0);
    CGGradientRelease(grad);
    CGColorSpaceRelease(cs);
    CGContextSetBlendMode(ctx, kCGBlendModeNormal);
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out ?: icon;
}

// Tint a PNG image (with alpha) with a solid color, scaled to the
// requested size. Uses drawInRect: + kCGBlendModeSourceIn for correct
// orientation (drawInRect handles UIKit coordinate system, unlike
// CGContextClipToMask which uses CGImage's bottom-left origin and
// flips the image).
+ (UIImage *)_tintImage:(UIImage *)image withColor:(UIColor *)color size:(CGSize)size
{
    UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGRect area = CGRectMake(0, 0, size.width, size.height);

    // Step 1: Draw the image scaled to target size. drawInRect: handles
    // the UIKit coordinate system (top-left origin) correctly — no flip.
    [image drawInRect:area];

    // Step 2: Use SourceIn blend mode to replace the image's RGB with
    // the fill color, keeping the alpha channel. This effectively tints
    // the image with the desired color.
    CGContextSetBlendMode(ctx, kCGBlendModeSourceIn);
    CGContextSetFillColorWithColor(ctx, color.CGColor);
    CGContextFillRect(ctx, area);

    UIImage *tinted = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return tinted;
}

#pragma mark - Image generation (v261025-8)

// A classic "photo" glyph: rounded-rect frame + small sun (top-left) +
// mountain silhouette (two overlapping triangles). Reads instantly as
// "picture / 生图" next to the DT/Web toggles in the composer.
+ (void)_drawImageGen:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    CGFloat m = MIN(w, h);
    // Photo frame — rounded rect inset ~15%.
    CGFloat fw = w * 0.78f, fh = h * 0.66f;
    CGRect frame = CGRectMake(cx - fw / 2, cy - fh / 2, fw, fh);
    CGFloat r = m * 0.09f;
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, frame.origin.x + r, frame.origin.y);
    CGContextAddArcToPoint(ctx, frame.origin.x + fw, frame.origin.y,
                            frame.origin.x + fw, frame.origin.y + fh, r);
    CGContextAddArcToPoint(ctx, frame.origin.x + fw, frame.origin.y + fh,
                            frame.origin.x, frame.origin.y + fh, r);
    CGContextAddArcToPoint(ctx, frame.origin.x, frame.origin.y + fh,
                            frame.origin.x, frame.origin.y, r);
    CGContextAddArcToPoint(ctx, frame.origin.x, frame.origin.y,
                            frame.origin.x + fw, frame.origin.y, r);
    CGContextClosePath(ctx);
    // Hollow frame: stroke the border instead of filling the whole rect.
    CGContextSetLineWidth(ctx, m * 0.09f);
    CGContextStrokePath(ctx);

    // Sun — small filled circle in the top-left third of the frame.
    CGFloat sunR = m * 0.075f;
    CGRect sunRect = CGRectMake(frame.origin.x + fw * 0.22f - sunR,
                                frame.origin.y + fh * 0.30f - sunR,
                                sunR * 2, sunR * 2);
    CGContextFillEllipseInRect(ctx, sunRect);

    // Mountain — big + small triangle rising from the frame's bottom edge.
    CGFloat base = frame.origin.y + fh - m * 0.04f;   // sit just inside
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, frame.origin.x + fw * 0.10f, base);
    CGContextAddLineToPoint(ctx, frame.origin.x + fw * 0.40f,
                            frame.origin.y + fh * 0.48f);
    CGContextAddLineToPoint(ctx, frame.origin.x + fw * 0.58f, base);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);

    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, frame.origin.x + fw * 0.48f, base);
    CGContextAddLineToPoint(ctx, frame.origin.x + fw * 0.68f,
                             frame.origin.y + fh * 0.62f);
    CGContextAddLineToPoint(ctx, frame.origin.x + fw * 0.90f, base);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
}

#pragma mark - Lightbulb

+ (void)_drawLightbulb:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    // Bulb: circle at upper-middle.
    CGFloat bulbR = MIN(w, h) * 0.32f;
    CGRect bulbRect = CGRectMake(cx - bulbR, cy - bulbR * 1.05f, bulbR * 2, bulbR * 2);
    CGContextFillEllipseInRect(ctx, bulbRect);

    // Base: trapezoid below the bulb.
    CGFloat baseTopW = bulbR * 1.2f;
    CGFloat baseBotW = bulbR * 0.9f;
    CGFloat baseH = bulbR * 0.6f;
    CGFloat baseTop = cy + bulbR * 0.85f;
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, cx - baseTopW/2, baseTop);
    CGContextAddLineToPoint(ctx, cx + baseTopW/2, baseTop);
    CGContextAddLineToPoint(ctx, cx + baseBotW/2, baseTop + baseH);
    CGContextAddLineToPoint(ctx, cx - baseBotW/2, baseTop + baseH);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);

    // Two thin base rings.
    CGFloat ringH = MAX(1.0f, bulbR * 0.12f);
    for (NSInteger i = 0; i < 2; i++) {
        CGFloat ry = baseTop + baseH * 0.35f + ringH * 2.0f * i;
        CGRect rrect = CGRectMake(cx - baseBotW * 0.55f, ry, baseBotW * 1.1f, ringH);
        CGContextFillRect(ctx, rrect);
    }

    // Filament hint: a small "M" shape inside the bulb (in cutout style).
    // For simplicity, we just leave the bulb solid — silhouette icons
    // typically don't show interior detail at this size.
}

+ (void)_drawGlobe:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    CGFloat r = MIN(w, h) * 0.42f;
    CGRect circle = CGRectMake(cx - r, cy - r, r * 2, r * 2);

    // Outline (ring).
    CGContextSetLineWidth(ctx, MAX(1.5f, r * 0.12f));
    CGContextStrokeEllipseInRect(ctx, circle);

    // Vertical ellipse (prime meridian).
    CGRect merid = CGRectMake(cx - r * 0.45f, cy - r, r * 0.9f, r * 2);
    CGContextStrokeEllipseInRect(ctx, merid);

    // Horizontal lines (equator + 2 tropics).
    CGContextSetLineWidth(ctx, MAX(1.0f, r * 0.08f));
    // Equator (straight line through middle).
    CGContextMoveToPoint(ctx, cx - r, cy);
    CGContextAddLineToPoint(ctx, cx + r, cy);
    CGContextStrokePath(ctx);

    // Upper tropic (slight curve).
    CGRect tropicUp = CGRectMake(cx - r, cy - r * 0.55f, r * 2, r * 0.5f);
    CGContextStrokeEllipseInRect(ctx, tropicUp);
    // Clip the upper half by re-stroking a small arc only:
    // Simpler: just draw two horizontal chords to simulate tropics.
    // Already have the equator; the upper tropic arc appears as the
    // top half of the small ellipse — the bottom half overlaps the
    // globe body, so visually it looks fine.

    // Lower tropic.
    CGRect tropicDn = CGRectMake(cx - r, cy + r * 0.05f, r * 2, r * 0.5f);
    CGContextStrokeEllipseInRect(ctx, tropicDn);
}

#pragma mark - Camera

+ (void)_drawCamera:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    CGFloat bodyW = w * 0.7f;
    CGFloat bodyH = h * 0.5f;
    CGFloat cornerR = bodyH * 0.18f;
    CGRect body = CGRectMake(cx - bodyW/2, cy - bodyH/2 + bodyH*0.1f, bodyW, bodyH);

    // Body: rounded rectangle.
    UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:body cornerRadius:cornerR];
    CGContextAddPath(ctx, [bp CGPath]);
    CGContextFillPath(ctx);

    // Lens: circle in the body.
    CGFloat lensR = bodyH * 0.4f;
    CGRect lens = CGRectMake(cx - lensR, cy + bodyH*0.1f - lensR, lensR * 2, lensR * 2);
    // Cut out a hole by using EO-fill (draw body again + lens, even-odd).
    CGContextAddEllipseInRect(ctx, lens);
    CGContextAddPath(ctx, [bp CGPath]);
    CGContextEOFillPath(ctx);

    // Flash hump on top.
    CGFloat humpW = bodyW * 0.35f;
    CGFloat humpH = bodyH * 0.35f;
    CGRect hump = CGRectMake(cx - humpW/2, body.origin.y - humpH, humpW, humpH);
    CGContextAddRect(ctx, hump);
    CGContextFillRect(ctx, hump);

    // Outer lens ring (thin outline).
    CGFloat ringInset = lensR * 0.25f;
    CGRect ring = CGRectInset(lens, ringInset, ringInset);
    CGContextSetLineWidth(ctx, MAX(1.0f, lensR * 0.18f));
    CGContextStrokeEllipseInRect(ctx, ring);
}

#pragma mark - Send Arrow

+ (void)_drawSendArrow:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    // Paper-plane style arrow pointing right.
    CGFloat arrowW = w * 0.55f;
    CGFloat arrowH = h * 0.55f;
    CGFloat tipX = cx + arrowW * 0.5f;
    CGFloat tailX = cx - arrowW * 0.5f;
    CGFloat topY = cy - arrowH * 0.5f;
    CGFloat botY = cy + arrowH * 0.5f;
    CGFloat midY = cy;

    // Triangle body.
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, tipX, midY);
    CGContextAddLineToPoint(ctx, tailX, topY);
    CGContextAddLineToPoint(ctx, tailX, botY);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);

    // Fold line (white cut through middle — visually splits the paper plane).
    CGContextSetBlendMode(ctx, kCGBlendModeDestinationOut);
    CGContextSetLineWidth(ctx, MAX(1.0f, arrowH * 0.15f));
    CGContextMoveToPoint(ctx, tipX, midY);
    CGContextAddLineToPoint(ctx, tailX, midY);
    CGContextStrokePath(ctx);
    CGContextSetBlendMode(ctx, kCGBlendModeNormal);
}

#pragma mark - Gear

+ (void)_drawGear:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    // N teeth around a circle. iOS 6 tab bar icons are 30x30pt — make
    // the gear ~22pt diameter to leave 4pt padding on each side.
    CGFloat r = MIN(w, h) * 0.42f;
    CGFloat toothLen = r * 0.22f;
    NSInteger nTeeth = 8;
    CGFloat toothHalfAngle = M_PI / (nTeeth * 2.6f);

    CGContextBeginPath(ctx);
    for (NSInteger i = 0; i < nTeeth; i++) {
        CGFloat a = (CGFloat)i * 2.0f * M_PI / (CGFloat)nTeeth;
        // Tooth corners: tip1, tip2 (outside), valley1, valley2 (inside).
        CGFloat aTip1 = a - toothHalfAngle;
        CGFloat aTip2 = a + toothHalfAngle;
        CGFloat aValley1 = a + toothHalfAngle;
        CGFloat aValley2 = a + (2.0f * M_PI / nTeeth) - toothHalfAngle;

        CGFloat rOuter = r + toothLen;
        CGFloat rInner = r;

        // Outer arc point 1
        CGFloat x1 = cx + rOuter * cosf(aTip1);
        CGFloat y1 = cy + rOuter * sinf(aTip1);
        // Outer arc point 2
        CGFloat x2 = cx + rOuter * cosf(aTip2);
        CGFloat y2 = cy + rOuter * sinf(aTip2);
        // Inner arc point 1 (end of tooth 1, start of valley)
        CGFloat x3 = cx + rInner * cosf(aValley1);
        CGFloat y3 = cy + rInner * sinf(aValley1);
        // Inner arc point 2 (end of valley, start of tooth 2)
        CGFloat x4 = cx + rInner * cosf(aValley2);
        CGFloat y4 = cy + rInner * sinf(aValley2);

        if (i == 0) CGContextMoveToPoint(ctx, x1, y1);
        else CGContextAddLineToPoint(ctx, x1, y1);
        CGContextAddLineToPoint(ctx, x2, y2);
        CGContextAddLineToPoint(ctx, x3, y3);
        // Valley arc (small inner arc to next tooth start).
        CGContextAddArc(ctx, cx, cy, rInner, aValley1, aValley2, 0);
        (void)x4; (void)y4;
    }
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);

    // Centre hole (cut out).
    CGFloat holeR = r * 0.4f;
    CGRect hole = CGRectMake(cx - holeR, cy - holeR, holeR * 2, holeR * 2);
    CGContextSetBlendMode(ctx, kCGBlendModeDestinationOut);
    CGContextFillEllipseInRect(ctx, hole);
    CGContextSetBlendMode(ctx, kCGBlendModeNormal);
}

#pragma mark - Chat bubble

+ (void)_drawChatBubble:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    CGFloat bw = w * 0.7f;
    CGFloat bh = h * 0.55f;
    CGFloat cornerR = bh * 0.2f;
    CGRect body = CGRectMake(cx - bw/2, cy - bh/2 - h*0.05f, bw, bh);

    // Bubble body (rounded rectangle).
    UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:body cornerRadius:cornerR];
    CGContextAddPath(ctx, [bp CGPath]);
    CGContextFillPath(ctx);

    // Tail (triangle at bottom-left).
    CGFloat tailW = bw * 0.18f;
    CGFloat tailH = bh * 0.4f;
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, body.origin.x + bw * 0.18f, body.origin.y + body.size.height);
    CGContextAddLineToPoint(ctx, body.origin.x + bw * 0.18f + tailW, body.origin.y + body.size.height);
    CGContextAddLineToPoint(ctx, body.origin.x + bw * 0.18f + tailW * 0.4f, body.origin.y + body.size.height + tailH);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);

    // Three dots inside the bubble (white cutouts).
    CGFloat dotR = bh * 0.08f;
    CGFloat dotY = body.origin.y + body.size.height * 0.5f;
    CGFloat dotSpacing = bw * 0.18f;
    CGContextSetBlendMode(ctx, kCGBlendModeDestinationOut);
    for (NSInteger i = -1; i <= 1; i++) {
        CGRect dot = CGRectMake(cx + i * dotSpacing - dotR, dotY - dotR, dotR * 2, dotR * 2);
        CGContextFillEllipseInRect(ctx, dot);
    }
    CGContextSetBlendMode(ctx, kCGBlendModeNormal);
}

#pragma mark - Clock

+ (void)_drawClock:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    CGFloat r = MIN(w, h) * 0.42f;
    CGRect circle = CGRectMake(cx - r, cy - r, r * 2, r * 2);
    CGContextSetLineWidth(ctx, MAX(2.0f, r * 0.18f));
    CGContextStrokeEllipseInRect(ctx, circle);

    // Hour hand (short, up).
    CGContextSetLineWidth(ctx, MAX(1.5f, r * 0.14f));
    CGContextMoveToPoint(ctx, cx, cy);
    CGContextAddLineToPoint(ctx, cx, cy - r * 0.5f);
    CGContextStrokePath(ctx);

    // Minute hand (longer, right).
    CGContextMoveToPoint(ctx, cx, cy);
    CGContextAddLineToPoint(ctx, cx + r * 0.75f, cy);
    CGContextStrokePath(ctx);

    // Centre dot.
    CGFloat dotR = r * 0.1f;
    CGRect dot = CGRectMake(cx - dotR, cy - dotR, dotR * 2, dotR * 2);
    CGContextFillEllipseInRect(ctx, dot);
}

+ (void)_drawRefresh:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    // Circular arrow (regenerate icon).
    CGFloat r = MIN(w, h) * 0.38f;
    CGFloat startAngle = -M_PI * 0.25f;   // start from upper right
    CGFloat endAngle   = -M_PI * 0.25f + M_PI * 1.5f;  // 3/4 circle, clockwise

    CGContextSetLineWidth(ctx, MAX(1.5f, r * 0.15f));
    CGContextSetLineCap(ctx, kCGLineCapRound);

    // Draw 3/4 arc.
    CGContextAddArc(ctx, cx, cy, r, startAngle, endAngle, 0);  // 0 = clockwise
    CGContextStrokePath(ctx);

    // Arrowhead at end of arc.
    CGFloat arrowAngle = endAngle;
    CGFloat arrowX = cx + r * cos(arrowAngle);
    CGFloat arrowY = cy + r * sin(arrowAngle);
    CGFloat aSize = r * 0.35f;
    // Draw a filled triangle as the arrowhead, pointing in the direction
    // of the arc's tangent at the end point.
    CGFloat tangentAngle = arrowAngle + M_PI_2;  // tangent is perpendicular to radius, clockwise
    CGFloat p1x = arrowX + aSize * cos(tangentAngle);
    CGFloat p1y = arrowY + aSize * sin(tangentAngle);
    CGFloat p2x = arrowX - aSize * cos(tangentAngle);
    CGFloat p2y = arrowY - aSize * sin(tangentAngle);
    CGFloat p3x = arrowX + aSize * cos(arrowAngle);
    CGFloat p3y = arrowY + aSize * sin(arrowAngle);
    CGContextMoveToPoint(ctx, p1x, p1y);
    CGContextAddLineToPoint(ctx, p2x, p2y);
    CGContextAddLineToPoint(ctx, p3x, p3y);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
}

+ (void)_drawCopy:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    // Two overlapping rectangles (copy icon).
    CGFloat rectW = w * 0.35f;
    CGFloat rectH = h * 0.35f;
    CGFloat lineW = MAX(1.5f, rectW * 0.12f);
    CGContextSetLineWidth(ctx, lineW);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    // Back rectangle (offset upper-right).
    CGFloat backX = cx - rectW * 0.1f;
    CGFloat backY = cy - rectH * 0.6f;
    CGRect backRect = CGRectMake(backX, backY, rectW, rectH);
    CGContextStrokeRect(ctx, backRect);

    // Front rectangle (offset lower-left, filled with bg to mask back).
    CGFloat frontX = cx - rectW * 0.9f;
    CGFloat frontY = cy - rectH * 0.1f;
    CGRect frontRect = CGRectMake(frontX, frontY, rectW, rectH);
    // Fill front rect with current fill color (solid).
    CGContextFillRect(ctx, frontRect);
    // Then stroke it.
    CGContextStrokeRect(ctx, frontRect);
}

+ (void)_drawHamburger:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    // Three horizontal bars with round caps (drawer "hamburger" icon).
    // Tuned to read clearly at 22pt navbar size.
    CGFloat lineW = MAX(2.0f, h * 0.10f);
    CGFloat spanW = w * 0.74f;
    CGFloat gap   = h * 0.21f;
    CGContextSetLineWidth(ctx, lineW);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    CGFloat x0 = cx - spanW * 0.5f;
    CGFloat x1 = cx + spanW * 0.5f;
    for (NSInteger i = -1; i <= 1; i++) {
        CGFloat y = cy + gap * (CGFloat)i;
        CGContextMoveToPoint(ctx, x0, y);
        CGContextAddLineToPoint(ctx, x1, y);
    }
    CGContextStrokePath(ctx);
}

+ (void)_drawLayers:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    // Model management: three stacked rounded "cards" (like a layer stack /
    // database symbol). Reads as "a list of models" at 26pt.
    CGFloat cardW = w * 0.62f;
    CGFloat cardH = h * 0.16f;
    CGFloat gap   = h * 0.085f;
    CGFloat lineW = MAX(1.6f, cardH * 0.30f);
    CGContextSetLineWidth(ctx, lineW);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineCap(ctx, kCGLineCapRound);

    // Top card: filled diamond-ish rounded rect (solid = "current default").
    // Middle + bottom cards: outlined.
    CGFloat totalH = cardH * 3 + gap * 2;
    CGFloat topY = cy - totalH * 0.5f;

    for (NSInteger i = 0; i < 3; i++) {
        CGFloat y = topY + (cardH + gap) * (CGFloat)i;
        CGRect card = CGRectMake(cx - cardW * 0.5f, y, cardW, cardH);
        if (i == 0) {
            // Filled top card with slightly rounded corners.
            CGFloat r = cardH * 0.35f;
            UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:card cornerRadius:r];
            CGContextAddPath(ctx, p.CGPath);
            CGContextFillPath(ctx);
        } else {
            CGFloat r = cardH * 0.35f;
            UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:card cornerRadius:r];
            CGContextAddPath(ctx, p.CGPath);
            CGContextStrokePath(ctx);
        }
    }
}

+ (void)_drawPerson:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    // Character management: head + shoulders silhouette ( Contacts-app
    // style person). Reads clearly at 26pt.
    CGFloat headR = MIN(w, h) * 0.155f;
    CGFloat headCY = cy - h * 0.16f;

    // Head (filled circle).
    CGRect head = CGRectMake(cx - headR, headCY - headR, headR * 2, headR * 2);
    CGContextFillEllipseInRect(ctx, head);

    // Shoulders (filled half-ellipse / dome).
    CGFloat domeW = w * 0.56f;
    CGFloat domeH = h * 0.30f;
    CGFloat domeTop = cy + h * 0.04f;
    // Draw the dome as an ellipse clipped to its upper half.
    CGRect dome = CGRectMake(cx - domeW * 0.5f, domeTop, domeW, domeH * 2.0f);
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(dome.origin.x, dome.origin.y,
                                         dome.size.width, dome.size.height));
    CGContextFillEllipseInRect(ctx, dome);
    CGContextRestoreGState(ctx);
}

+ (void)_drawDoc:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    // Log viewer: document sheet with text lines (Notes-app style).
    CGFloat docW = w * 0.52f;
    CGFloat docH = h * 0.62f;
    CGFloat lineW = MAX(1.4f, docW * 0.07f);
    CGContextSetLineWidth(ctx, lineW);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineCap(ctx, kCGLineCapRound);

    CGRect doc = CGRectMake(cx - docW * 0.5f, cy - docH * 0.5f, docW, docH);
    // Slightly rounded document corners.
    CGFloat r = MIN(docW, docH) * 0.12f;
    UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:doc cornerRadius:r];
    CGContextAddPath(ctx, bp.CGPath);
    CGContextStrokePath(ctx);

    // Three text lines inside; the middle one shorter (classic doc glyph).
    CGFloat insetX = docW * 0.20f;
    CGFloat lineGap = docH * 0.24f;
    CGFloat firstY  = doc.origin.y + docH * 0.26f;
    NSArray *fracs = [NSArray arrayWithObjects:
                      [NSNumber numberWithFloat:1.0f],
                      [NSNumber numberWithFloat:0.62f],
                      [NSNumber numberWithFloat:1.0f], nil];
    for (NSInteger i = 0; i < 3; i++) {
        CGFloat frac = [(NSNumber *)[fracs objectAtIndex:i] floatValue];
        CGFloat y = firstY + lineGap * (CGFloat)i;
        CGFloat x0 = doc.origin.x + insetX;
        // Shorten from the right for the middle line.
        CGFloat x1 = doc.origin.x + (docW - insetX * 2.0f) * frac + insetX;
        CGContextMoveToPoint(ctx, x0, y);
        CGContextAddLineToPoint(ctx, x1, y);
    }
    CGContextStrokePath(ctx);
}

// v261025-6: Export icon — downward-pointing arrow above a tray (the
// classic "save to file" glyph). Reads as "export conversations" at 26pt.
+ (void)_drawExport:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    CGFloat arrowW = w * 0.22f;
    CGFloat arrowH = h * 0.36f;
    CGFloat shaftW = w * 0.10f;
    // Shaft (vertical rectangle above the arrowhead).
    CGFloat shaftTop = cy - h * 0.30f;
    CGFloat shaftBot = cy + h * 0.06f;  // arrowhead base sits here
    CGFloat shaftLeft = cx - shaftW * 0.5f;
    CGContextSetLineWidth(ctx, MAX(1.5f, shaftW * 0.30f));
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, shaftLeft, shaftBot);
    CGContextAddLineToPoint(ctx, shaftLeft, shaftTop);
    CGContextAddLineToPoint(ctx, shaftLeft + shaftW, shaftTop);
    CGContextAddLineToPoint(ctx, shaftLeft + shaftW, shaftBot);
    // Continue into arrowhead.
    CGFloat arrowTipY = shaftBot + arrowH * 0.5f;
    CGContextAddLineToPoint(ctx, cx + arrowW * 0.5f, shaftBot + arrowH * 0.15f);
    CGContextAddLineToPoint(ctx, cx, arrowTipY);
    CGContextAddLineToPoint(ctx, cx - arrowW * 0.5f, shaftBot + arrowH * 0.15f);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);

    // Tray (open-top box below the arrowhead) — two short verticals + a
    // horizontal base. Drawn as an outlined open box.
    CGFloat trayW = w * 0.50f;
    CGFloat trayH = h * 0.14f;
    CGFloat trayTop = arrowTipY + h * 0.04f;
    CGFloat trayBot = trayTop + trayH;
    CGFloat trayLeft = cx - trayW * 0.5f;
    CGFloat trayRight = cx + trayW * 0.5f;
    CGFloat trayLineW = MAX(1.5f, trayW * 0.10f);
    CGContextSetLineWidth(ctx, trayLineW);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    // Left vertical (short, just the corner).
    CGContextMoveToPoint(ctx, trayLeft, trayTop);
    CGContextAddLineToPoint(ctx, trayLeft, trayBot);
    // Base.
    CGContextAddLineToPoint(ctx, trayRight, trayBot);
    // Right vertical.
    CGContextAddLineToPoint(ctx, trayRight, trayTop);
    CGContextStrokePath(ctx);
}

#pragma mark - v261204: brand sparkle / avatar plate / chevron

// 四角星光（品牌锚点 / AI 身份符）。用两条收腰的四角星叠加，纯剪影填充。
+ (void)_drawSparkle:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy w:(CGFloat)w h:(CGFloat)h
{
    CGFloat R = MIN(w, h) * 0.46f;   // 长轴半径
    CGFloat r = R * 0.16f;           // 收腰半径
    // 四角：上/右/下/左 尖；中间收腰形成星形。用 8 点路径。
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, cx, cy - R);          // 上尖
    CGContextAddCurveToPoint(ctx, cx + r, cy - r, cx + R - r, cy - r, cx + R, cy); // 到右尖
    CGContextAddCurveToPoint(ctx, cx + R - r, cy + r, cx + r, cy + r, cx, cy + R); // 到下尖
    CGContextAddCurveToPoint(ctx, cx - r, cy + r, cx - (R - r), cy + r, cx - R, cy); // 到左尖
    CGContextAddCurveToPoint(ctx, cx - (R - r), cy - r, cx - r, cy - r, cx, cy - R); // 回上尖
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
    // 中心小菱形挖空一点质感（同色半透明点，靠 alpha 层叠，不用异色）
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0f alpha:0.35f].CGColor);
    CGFloat s = R * 0.20f;
    CGContextFillEllipseInRect(ctx, CGRectMake(cx - s * 0.5f, cy - s * 0.5f, s, s));
}

// 头像铭牌底板：圆角方 + 上下渐变 + 描边 + 顶部内高光（拟物）；flat 时纯色。
// 中央 glyph 由调用方用 UIImage+文字合成（此处只出板）。
+ (UIImage *)avatarPlateImageForAI:(BOOL)isAI size:(CGSize)size flat:(BOOL)flat
{
    if (size.width <= 0 || size.height <= 0) return nil;
    // v261208-PERF（笔记 13.30 卡顿链）：铭牌底板是纯几何渐变，一旦
    // 「是否 AI + 尺寸 + 扁平 + 深浅色」确定就永远长一样，但
    // ChatMessageCell._layoutInternal 每次布局都会调本方法 —— 于是每条 AI
    // 消息每次出现在屏幕上，都要在主线程新建一遍 bitmap 上下文、画渐变和
    // 描边、再把图从上下文读回来（UIGraphicsBeginImageContextWithOptions 是
    // 老设备上的重活）。按这四个维度缓存，滚动复用直接命中。
    // 深色标志进 key → 切主题天然得到新图，无需跨文件清缓存。
    static NSMutableDictionary *sPlateCache = nil;
    static dispatch_once_t sPlateOnce;
    dispatch_once(&sPlateOnce, ^{
        sPlateCache = [[NSMutableDictionary alloc] init];
    });
    NSString *cacheKey = [NSString stringWithFormat:@"%d_%.1f_%.1f_%d_%d",
                          (int)isAI, (double)size.width, (double)size.height,
                          (int)flat, (int)[iOS6Theme isDarkMode]];
    UIImage *cachedPlate = [sPlateCache objectForKey:cacheKey];
    if (cachedPlate) return cachedPlate;

    UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGRect r = CGRectMake(0.5f, 0.5f, size.width - 1.0f, size.height - 1.0f);
    CGFloat radius = size.width * 0.24f;

    UIColor *top, *bot, *border;
    if (isAI) {
        top = [iOS6Theme avatarAITopColor];
        bot = [iOS6Theme avatarAIBottomColor];
        border = [iOS6Theme avatarAIBottomColor];
    } else {
        top = [iOS6Theme avatarUserTopColor];
        bot = [iOS6Theme avatarUserBottomColor];
        border = [iOS6Theme avatarUserBottomColor];
    }

    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:radius];
    CGContextSaveGState(ctx);
    [path addClip];

    if (flat) {
        // iOS7+ 全扁平：纯色填充，无渐变无高光
        CGContextSetFillColorWithColor(ctx, top.CGColor);
        CGContextFillRect(ctx, r);
    } else {
        // iOS5/6 拟物：上下渐变 + 顶部内高光
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat locs[2] = {0.0f, 1.0f};
        CGFloat comps[8];
        [top getRed:&comps[0] green:&comps[1] blue:&comps[2] alpha:&comps[3]];
        [bot getRed:&comps[4] green:&comps[5] blue:&comps[6] alpha:&comps[7]];
        CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
        CGContextDrawLinearGradient(ctx, grad,
                                    CGPointMake(0, r.origin.y),
                                    CGPointMake(0, CGRectGetMaxY(r)), 0);
        CGGradientRelease(grad);
        CGColorSpaceRelease(cs);
        // 顶部内高光（上半部一道白光）
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0f alpha:0.28f].CGColor);
        CGContextFillRect(ctx, CGRectMake(r.origin.x, r.origin.y, r.size.width, r.size.height * 0.42f));
    }
    CGContextRestoreGState(ctx);

    // 描边（描边色是 retained token UIColor，CGColor 在上下文生命周期内有效）
    CGContextSetStrokeColorWithColor(ctx, border.CGColor);
    CGContextSetLineWidth(ctx, 1.0f);
    [path stroke];

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    // 上限 24 条（实际只有 2 主题 × 少数几种尺寸），防止异常调用把字典撑大。
    if (img && [sPlateCache count] < 24) {
        [sPlateCache setObject:img forKey:cacheKey];
    }
    return img;
}

// 右指 chevron（展开时调用方自行旋转 90°）。
+ (UIImage *)chevronImageWithColor:(UIColor *)color size:(CGSize)size
{
    if (!color) color = [UIColor grayColor];
    UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSetStrokeColorWithColor(ctx, color.CGColor);
    CGFloat lw = MAX(1.5f, size.width * 0.14f);
    CGContextSetLineWidth(ctx, lw);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGFloat x0 = size.width * 0.36f, x1 = size.width * 0.64f;
    CGFloat y0 = size.height * 0.24f, yc = size.height * 0.5f, y1 = size.height * 0.76f;
    CGContextMoveToPoint(ctx, x0, y0);
    CGContextAddLineToPoint(ctx, x1, yc);
    CGContextAddLineToPoint(ctx, x0, y1);
    CGContextStrokePath(ctx);
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

// v261204-2: 预渲染圆角图片 —— 滚动离屏渲染根治。
// 把圆角裁剪+描边烘焙进位图，调用方只需 UIImageView.image，
// 不再设 layer.cornerRadius/clipsToBounds（那会在每帧触发离屏渲染）。
+ (UIImage *)roundedImage:(UIImage *)img
               targetSize:(CGSize)targetSize
                   radius:(CGFloat)radius
              borderColor:(UIColor *)borderColor
              borderWidth:(CGFloat)borderWidth
{
    if (!img) return nil;
    CGSize src = img.size;
    if (src.width <= 0 || src.height <= 0) return img;
    if (targetSize.width <= 0 || targetSize.height <= 0) targetSize = src;
    if (radius > targetSize.width / 2.0f) radius = targetSize.width / 2.0f;
    if (radius > targetSize.height / 2.0f) radius = targetSize.height / 2.0f;

    UIGraphicsBeginImageContextWithOptions(targetSize, NO, [img scale]);
    CGRect rect = CGRectMake(0, 0, targetSize.width, targetSize.height);
    // 圆角路径裁剪
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSaveGState(ctx);
    [path addClip];
    // AspectFill 裁切到目标框（居中裁，不拉伸变形）
    CGFloat scale = MAX(targetSize.width / src.width, targetSize.height / src.height);
    CGFloat dw = src.width * scale, dh = src.height * scale;
    CGRect drawRect = CGRectMake((targetSize.width - dw) / 2.0f,
                                 (targetSize.height - dh) / 2.0f, dw, dh);
    [img drawInRect:drawRect];
    CGContextRestoreGState(ctx);
    // 描边（内缩半个线宽，避免越界被裁）
    if (borderColor && borderWidth > 0) {
        CGRect strokeRect = CGRectInset(rect, borderWidth / 2.0f, borderWidth / 2.0f);
        UIBezierPath *sp = [UIBezierPath bezierPathWithRoundedRect:strokeRect
                                                      cornerRadius:MAX(0, radius - borderWidth / 2.0f)];
        [borderColor setStroke];
        [sp setLineWidth:borderWidth];
        [sp stroke];
    }
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out ?: img;
}

@end
