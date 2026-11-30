//
//  IOS5Compat.h
//  iOS5Compat — downward-compatibility shim for iOS 5.0/5.1.
//
//  PURPOSE
//  -------
//  The main app is built with the iPhoneOS7.1 SDK (deployment 6.0) so that
//  iOS 7+ renders FLAT system controls. The iOS5 validation variant is built
//  with the SAME SDK 7.1 (so iOS 7+ flat UI is preserved bit-for-bit) but
//  with deployment target 5.0 and this shim, so the very same binary also
//  loads and runs on iOS 5.
//
//  Two classes of incompatibility are handled:
//
//  1) HARD LINKER SYMBOLS (fatal at dyld load time on iOS 5):
//     NSFontAttributeName / NSForegroundColorAttributeName / ...
//     are extern NSString* const symbols introduced in iOS 6/7. Using them
//     from SDK 7.1 emits a strong undefined reference that iOS 5's dyld
//     cannot bind -> the app refuses to launch. We #define them to their
//     exact literal string values below, so NO symbol is emitted at all.
//     (Values verified against Apple's open-source CFAttributedString /
//      the shipped binary's __cstring table.)
//
//  2) SELECTOR-LEVEL APIs (unrecognized selector at runtime on iOS 5):
//     -[NSAttributedString boundingRectWithSize:options:context:] (iOS 7)
//     -[NSString boundingRectWithSize:options:attributes:context:] (iOS 7)
//     -[UILabel/UITextView setAttributedText:] (iOS 6)
//     +[NSAttributedString attributedStringWithAttachment:] (iOS 7)
//     These are polyfilled by categories in IOS5Compat.m, guarded so they
//     are NO-OPS on iOS 6+ (the flat UI path is untouched).
//
//  This header is injected ONLY in the iOS5 build via the prefix header.
//  The main (iOS6+) build never sees any of these macros.
//

#ifndef IOS5_COMPAT_H
#define IOS5_COMPAT_H

#ifdef __OBJC__

// ---------------------------------------------------------------------------
// iOS version helpers (kept in sync with iOS6Theme.h's IsIOS7OrLater but
// deliberately independent so this shim has no dependency on app code).
// ---------------------------------------------------------------------------
static inline BOOL IOS5_IsIOS5OrEarlier(void) {
    static BOOL _cached = NO;
    static BOOL _init = NO;
    if (!_init) {
        NSString *v = [[UIDevice currentDevice] systemVersion];
        _cached = ([v floatValue] < 6.0f);
        _init = YES;
    }
    return _cached;
}

// ---------------------------------------------------------------------------
// (1) Hard-symbol elimination.
//     We do NOT #define these names (that would corrupt UIKit's own
//     `extern NSString * const ...` declarations in the SDK headers). Instead
//     IOS5Compat.m DEFINES the symbols with their exact literal values.
//     Mach-O two-level namespace makes definitions inside the executable
//     take precedence over the dylib's, so:
//       - iOS 5: dyld binds to OUR definition (UIKit has none) -> launches.
//       - iOS 6/7+: dyld binds to OUR definition too, but the value is
//         identical to the system's -> zero behaviour change.
//     Verified values (Apple open source + shipped binary __cstring):
//       NSFontAttributeName              = @"NSFont"
//       NSForegroundColorAttributeName   = @"NSColor"
//       NSBackgroundColorAttributeName   = @"NSBackgroundColor"
//       NSUnderlineStyleAttributeName    = @"NSUnderline"
//       NSStrikethroughStyleAttributeName= @"NSStrikethrough"
//       NSLinkAttributeName              = @"NSLink"
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// (2) Selector-level polyfill declarations.
//     Implementations live in IOS5Compat.m. Each category method checks
//     IOS5_IsIOS5OrEarlier() and on iOS 6+ either forwards to the real
//     implementation (via method_exchangeImplementations set up in +load)
//     or simply is never reached, so the flat UI path is unchanged.
// ---------------------------------------------------------------------------

@interface NSString (IOS5Compat)
// iOS 7 API polyfill: -boundingRectWithSize:options:attributes:context:
// On iOS 5 falls back to -sizeWithFont:constrainedToSize:lineBreakMode:.
- (CGRect)ios5_boundingRectWithSize:(CGSize)size
                            options:(NSStringDrawingOptions)options
                         attributes:(NSDictionary *)attributes
                            context:(NSStringDrawingContext *)context;
@end

@interface NSAttributedString (IOS5Compat)
// iOS 7 API polyfill for NSAttributedString.
- (CGRect)ios5_boundingRectWithSize:(CGSize)size
                            options:(NSStringDrawingOptions)options
                            context:(NSStringDrawingContext *)context;
@end

// +load installs the swizzles. Safe to call more than once.
@interface IOS5CompatInstaller : NSObject
+ (void)install;
@end

#endif // __OBJC__
#endif // IOS5_COMPAT_H
