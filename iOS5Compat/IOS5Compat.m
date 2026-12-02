//
//  IOS5Compat.m
//  iOS5Compat — selector-level polyfills. See IOS5Compat.h for the design.
//
//  MRC (manual reference counting) throughout — matches the main app.
//  NO ARC, NO modern runtime features, NO blocks captured across autorelease.
//

#import "IOS5Compat.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// v261202-4: self-calling swizzle 的正确转发守卫。
// 旧代码用 IOS5_IsIOS5OrEarlier()(<6.0) 决定是否把 ios5_ selector 转回原生，
// 但 boundingRect/attributedStringWithAttachment 是 iOS7 API —— 在 iOS6 上
// 原生方法不存在(orig==NULL)，install 走 class_addMethod，ios5_ 仍指向
// polyfill 自身；而 iOS6 上 IsIOS5OrEarlier()=NO → 触发自调用 → 无限递归栈溢出。
// 改为依据「是否与原生实现 exchange 成功」：exchange 成功时 ios5_ 指向原生，
// 转发安全；仅 addMethod 时 ios5_ 指向自身，必须走 fallback。
static BOOL gNSStringBoundingRectSwapped   = NO; // NSString  boundingRect:options:attributes:context:
static BOOL gNSAttributedRectSwapped       = NO; // NSAttributedString boundingRect:options:context:
static BOOL gNSAttributedAttachmentSwapped = NO; // NSAttributedString +attributedStringWithAttachment:

// ===========================================================================
// (1) Hard-symbol definitions.
//     Provide the iOS6/7 attribute-name constants ourselves. On iOS 5 the
//     system dylib does not export them; without these definitions dyld
//     fails to bind and the app will not launch. Two-level namespace makes
//     these in-executable definitions win on every OS version; values are
//     byte-identical to Apple's, so behaviour is unchanged on iOS 6/7+.
// ===========================================================================
NSString * const NSFontAttributeName               = @"NSFont";
NSString * const NSForegroundColorAttributeName    = @"NSColor";
NSString * const NSBackgroundColorAttributeName    = @"NSBackgroundColor";
NSString * const NSUnderlineStyleAttributeName     = @"NSUnderline";
NSString * const NSStrikethroughStyleAttributeName = @"NSStrikethrough";
NSString * const NSLinkAttributeName               = @"NSLink";

// ===========================================================================
// NSString / NSAttributedString boundingRectWithSize (iOS 7 -> iOS 5 fallback)
// ===========================================================================
//
// Swizzle strategy (classic "self-calling" pattern):
//   In +load we exchange the real selector with our ios5_ selector.
//   After exchange:
//     - calling -boundingRectWithSize:... hits OUR impl
//     - inside OUR impl on iOS6+ we call the ios5_ selector, which now
//       points at the ORIGINAL implementation -> exact original behaviour.
//     - on iOS5 we run the fallback and never call through.
//   Result: iOS6+/iOS7+ flat path is byte-for-byte identical.
//

@implementation NSString (IOS5Compat)

- (CGRect)ios5_boundingRectWithSize:(CGSize)size
                            options:(NSStringDrawingOptions)options
                         attributes:(NSDictionary *)attributes
                            context:(NSStringDrawingContext *)context
{
    if (gNSStringBoundingRectSwapped) {
        // Exchange 成功 —— ios5_ selector 指向原生实现，转发安全。
        return [self ios5_boundingRectWithSize:size
                                       options:options
                                    attributes:attributes
                                       context:context];
    }
    // 未 exchange（iOS5/6 原生无此方法）—— ios5_ 指向本 fallback，禁止自调用。

    // ---- iOS 5 fallback -------------------------------------------------
    // Reconstruct a UIFont + line-break mode from the attribute dictionary.
    UIFont *font = nil;
    id fontObj = [attributes objectForKey:@"NSFont"];
    if ([fontObj isKindOfClass:[UIFont class]]) font = (UIFont *)fontObj;
    if (!font) font = [UIFont systemFontOfSize:17.0f];

    // sizeWithFont:...lineBreakMode: takes NSLineBreakMode in SDK 7.1.
    // NSLineBreakByWordWrapping == 0 (same value as legacy UILineBreakModeWordWrap).
    // Chat body text is always word-wrapped.
    NSLineBreakMode lbm = NSLineBreakByWordWrapping;

    CGSize fitted = CGSizeZero;
    if (size.width <= 0 || size.height <= 0) {
        // iOS 7 returns a valid rect even for unbounded size; iOS 5's
        // sizeWithFont needs a concrete constraint. Use a generous width.
        CGFloat w = size.width > 0 ? size.width : 10000.0f;
        fitted = [self sizeWithFont:font
                  constrainedToSize:CGSizeMake(w, size.height > 0 ? size.height : 10000.0f)
                      lineBreakMode:lbm];
    } else {
        fitted = [self sizeWithFont:font
                  constrainedToSize:size
                      lineBreakMode:lbm];
    }
    // +2pt vertical slack mirrors the app's safety margin and avoids the
    // last-line-clipped symptom seen with boundingRectWithSize underestimation.
    return CGRectMake(0, 0, ceilf(fitted.width), ceilf(fitted.height) + 2.0f);
}

@end

@implementation NSAttributedString (IOS5Compat)

- (CGRect)ios5_boundingRectWithSize:(CGSize)size
                            options:(NSStringDrawingOptions)options
                            context:(NSStringDrawingContext *)context
{
    if (gNSAttributedRectSwapped) {
        return [self ios5_boundingRectWithSize:size
                                       options:options
                                       context:context];
    }
    // 未 exchange（iOS5/6）—— ios5_ 指向本 fallback，禁止自调用。

    // v261201-6: 空串守卫 —— iOS 5 的 -attributesAtIndex:0 对 length==0 的串
    // 抛 NSRangeException；iOS 6+ 原生 boundingRect 对空串返回 CGRectZero。
    // 流式占位的空消息会走到这里，必须对齐行为。
    NSUInteger len = [self length];
    if (len == 0) return CGRectZero;

    // iOS 5 has no CoreText-backed boundingRect on NSAttributedString.
    // Measure the plain string with the first font attribute we can find,
    // falling back to the system font. This is what the pre-markdown iOS6
    // branch effectively did.
    NSString *plain = [self string];
    UIFont *font = nil;
    NSDictionary *attrs = [self attributesAtIndex:0 effectiveRange:NULL];
    id fontObj = [attrs objectForKey:@"NSFont"];
    if ([fontObj isKindOfClass:[UIFont class]]) font = (UIFont *)fontObj;
    if (!font) font = [UIFont systemFontOfSize:17.0f];

    NSLineBreakMode lbm = NSLineBreakByWordWrapping;

    CGFloat w = size.width > 0 ? size.width : 10000.0f;
    CGFloat h = size.height > 0 ? size.height : 10000.0f;
    CGSize fitted = [plain sizeWithFont:font
                      constrainedToSize:CGSizeMake(w, h)
                          lineBreakMode:lbm];
    return CGRectMake(0, 0, ceilf(fitted.width), ceilf(fitted.height) + 2.0f);
}

@end

// ===========================================================================
// +attributedStringWithAttachment: (iOS 7) -> iOS 5 fallback
// ===========================================================================
// On iOS 5 NSTextAttachment does not exist at all. The app calls it from
// MarkdownParser only for inline base64 images. We swizzle the class method
// so that on iOS 5 it returns a harmless placeholder run ("[图]") instead of
// crashing with unrecognized selector. Images in chat still arrive via the
// dedicated image-message path; only inline markdown images degrade.

@interface NSAttributedString (IOS5AttachmentCompat)
+ (NSAttributedString *)ios5_attributedStringWithAttachment:(id)attachment;
@end

@implementation NSAttributedString (IOS5AttachmentCompat)
+ (NSAttributedString *)ios5_attributedStringWithAttachment:(id)attachment
{
    if (gNSAttributedAttachmentSwapped) {
        return [self ios5_attributedStringWithAttachment:attachment];
    }
    // 未 exchange（iOS5/6 原生无此类方法）—— ios5_ 指向本 fallback，禁止自调用。
    UIFont *f = [UIFont systemFontOfSize:14.0f];
    NSDictionary *a = [NSDictionary dictionaryWithObject:f forKey:@"NSFont"];
    return [[[NSAttributedString alloc] initWithString:@"[图]" attributes:a] autorelease];
}
@end

// ===========================================================================
// attributedText (iOS 6) on UILabel / UITextView -> iOS 5 fallback
// ===========================================================================
// iOS 5 UIKit has no -setAttributedText:/-attributedText. The app sets
// attributedText on both classes. On iOS 5 we store the NSAttributedString
// in an associated object and mirror the plain string into .text so layout
// still works; on iOS 6+ the swizzle passes through to the real methods.

static char IOS5_AttributedTextKey;

@interface UILabel (IOS5AttributedText)
- (void)ios5_setAttributedText:(NSAttributedString *)attr;
- (NSAttributedString *)ios5_attributedText;
@end
@interface UITextView (IOS5AttributedText)
- (void)ios5_setAttributedText:(NSAttributedString *)attr;
- (NSAttributedString *)ios5_attributedText;
@end

#define IOS5_ATTRTEXT_IMPL(CLASS) \
- (void)ios5_setAttributedText:(NSAttributedString *)attr { \
    if (!IOS5_IsIOS5OrEarlier()) { [self ios5_setAttributedText:attr]; return; } \
    objc_setAssociatedObject(self, &IOS5_AttributedTextKey, attr, OBJC_ASSOCIATION_RETAIN_NONATOMIC); \
    [self setText:[attr string]]; \
} \
- (NSAttributedString *)ios5_attributedText { \
    if (!IOS5_IsIOS5OrEarlier()) return [self ios5_attributedText]; \
    return objc_getAssociatedObject(self, &IOS5_AttributedTextKey); \
}

@implementation UILabel (IOS5AttributedText)
IOS5_ATTRTEXT_IMPL(UILabel)
@end
@implementation UITextView (IOS5AttributedText)
IOS5_ATTRTEXT_IMPL(UITextView)
@end

#undef IOS5_ATTRTEXT_IMPL

// ===========================================================================
// v261201-1: iOS 6 selector polyfills surfaced by the iPad crash logs.
//   -[UILabel setMinimumScaleFactor:]               (iOS 6.0)
//   -[UITableView registerClass:forCellReuseIdentifier:] (iOS 6.0)
// Both are no-ops on iOS 5:
//   * minimumScaleFactor only caps auto-shrink; adjustsFontSizeToFitWidth
//     still works, so labels just shrink without a floor (no truncation
//     crash, worst case a very long label clips — acceptable on iOS 5).
//   * registerClass:forCellReuseIdentifier: is a reuse optimisation. Every
//     call site in the app has an `if (!cell) { alloc/init }` fallback in
//     cellForRowAtIndexPath:, so no-op is completely safe.
// These methods DO exist on iOS 6+, so we only ADD them on iOS 5 (never
// exchange) — the flat path is untouched.
// ===========================================================================

static void IOS5_NoOpSetMinimumScaleFactor(id self, SEL _cmd, CGFloat factor) { (void)self; (void)_cmd; (void)factor; }
static void IOS5_NoOpRegisterClassForReuse(id self, SEL _cmd, Class cls, NSString *identifier)
{ (void)self; (void)_cmd; (void)cls; (void)identifier; }

// ===========================================================================
// Installer
// ===========================================================================
@implementation IOS5CompatInstaller

+ (void)install
{
    // v261201-1: add iOS 6 selectors only when missing (iOS 5).
    if (!class_getInstanceMethod([UILabel class], @selector(setMinimumScaleFactor:))) {
        // armv7: CGFloat is float -> 'f'
        class_addMethod([UILabel class], @selector(setMinimumScaleFactor:),
                        (IMP)IOS5_NoOpSetMinimumScaleFactor, "v@:f");
    }
    if (!class_getInstanceMethod([UITableView class], @selector(registerClass:forCellReuseIdentifier:))) {
        // armv7: Class='#', NSString*='@'
        class_addMethod([UITableView class], @selector(registerClass:forCellReuseIdentifier:),
                        (IMP)IOS5_NoOpRegisterClassForReuse, "v@:#@");
    }
    // On iOS 5 these methods DO NOT EXIST -> orig is NULL. We must ADD them
    // (pointing at our fallback IMP) rather than exchange. On iOS 6/7+ we
    // exchange so the original implementation is preserved for the flat path.
    // NSString boundingRectWithSize:options:attributes:context:
    {
        Method orig = class_getInstanceMethod(
            [NSString class], @selector(boundingRectWithSize:options:attributes:context:));
        Method repl = class_getInstanceMethod(
            [NSString class], @selector(ios5_boundingRectWithSize:options:attributes:context:));
        if (orig && repl) {
            method_exchangeImplementations(orig, repl);
            gNSStringBoundingRectSwapped = YES; // v261202-4
        } else if (!orig && repl) {
            // v261201-6: 修正类型编码 —— 原 "@@:{CGSize=ff}i@@" 把返回类型
            // 误标为 @ (id)、self 误标为 @（应为 :）。armv7 上 CGRect 是 4 个
            // float；直接消息发送虽走寄存器不影响，但 NSInvocation/KVO 反射会
            // 按错误签名编组。正确：{CGRect={CGPoint=ff}{CGSize=ff}}@:...
            // armv7: CGFloat=float(f), NSInteger=int(i).
            class_addMethod([NSString class],
                            @selector(boundingRectWithSize:options:attributes:context:),
                            method_getImplementation(repl),
                            "{CGRect={CGPoint=ff}{CGSize=ff}}@:{CGSize=ff}i@@");
        }
    }
    // NSAttributedString boundingRectWithSize:options:context:
    {
        Method orig = class_getInstanceMethod(
            [NSAttributedString class], @selector(boundingRectWithSize:options:context:));
        Method repl = class_getInstanceMethod(
            [NSAttributedString class], @selector(ios5_boundingRectWithSize:options:context:));
        if (orig && repl) {
            method_exchangeImplementations(orig, repl);
            gNSAttributedRectSwapped = YES; // v261202-4
        } else if (!orig && repl) {
            // v261201-6: 同上，修正返回类型/self 编码。
            class_addMethod([NSAttributedString class],
                            @selector(boundingRectWithSize:options:context:),
                            method_getImplementation(repl),
                            "{CGRect={CGPoint=ff}{CGSize=ff}}@:{CGSize=ff}i@");
        }
    }
    // NSAttributedString +attributedStringWithAttachment:
    // iOS 5 has NO such method at all -> class_getClassMethod returns NULL
    // and exchange would be a no-op. On iOS 5 we ADD the method to the
    // metaclass (pointing at our fallback); on iOS 6+ we exchange normally.
    {
        Class meta = object_getClass([NSAttributedString class]);
        Method orig = class_getClassMethod(
            [NSAttributedString class], @selector(attributedStringWithAttachment:));
        Method repl = class_getClassMethod(
            [NSAttributedString class], @selector(ios5_attributedStringWithAttachment:));
        if (orig && repl) {
            method_exchangeImplementations(orig, repl);
            gNSAttributedAttachmentSwapped = YES; // v261202-4
        } else if (!orig && repl) {
            IMP fallback = method_getImplementation(repl);
            class_addMethod(meta,
                            @selector(attributedStringWithAttachment:),
                            fallback, "@@:@");
        }
    }

    // attributedText setter/getter on UILabel & UITextView (iOS 6 API).
    // iOS 5: ADD our fallback methods; iOS 6+: exchange to preserve originals.
    {
        Class classes[2] = { [UILabel class], [UITextView class] };
        for (int i = 0; i < 2; i++) {
            Class c = classes[i];
            // setter
            Method oSet = class_getInstanceMethod(c, @selector(setAttributedText:));
            Method rSet = class_getInstanceMethod(c, @selector(ios5_setAttributedText:));
            if (oSet && rSet) method_exchangeImplementations(oSet, rSet);
            else if (!oSet && rSet)
                class_addMethod(c, @selector(setAttributedText:),
                                method_getImplementation(rSet), "v@:@");
            // getter
            Method oGet = class_getInstanceMethod(c, @selector(attributedText));
            Method rGet = class_getInstanceMethod(c, @selector(ios5_attributedText));
            if (oGet && rGet) method_exchangeImplementations(oGet, rGet);
            else if (!oGet && rGet)
                class_addMethod(c, @selector(attributedText),
                                method_getImplementation(rGet), "@@:");
        }
    }
}

@end

// +load runs on every version; swizzles are installed unconditionally but
// every polyfill body is a no-op pass-through on iOS 6+, so the flat UI path
// is unaffected. This is deliberate: it means the SAME binary can later be
// promoted to the main build without recompilation.
__attribute__((constructor)) static void IOS5CompatBootstrap(void) {
    [IOS5CompatInstaller install];
}
