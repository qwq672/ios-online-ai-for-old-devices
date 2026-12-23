//
//  ChatImageSupport.h
//  iOS6AIChat
//
//  Shared inline helpers for message image strips (V1 cell, V2 cell,
//  ChatLayoutEngine). Pure C inline functions + one MRC-safe thumbnail
//  loader — header-only, no separate compilation unit needed.
//
//  Mapping rules:
//    - genFiles = [message allGeneratedImageFileNames]
//    - When genFiles.count > 1: strip holds generated files first
//      (source = 1, index into allGeneratedImageFileNames), followed by
//      message.images (source = 0, index into message.images), capped at 24.
//    - When genFiles.count <= 1: the single generated image (if any) is shown
//      by the big _generatedImageView, and the strip holds message.images only
//      (source = 0, up to 24).
//

#ifndef ChatImageSupport_h
#define ChatImageSupport_h

#import <UIKit/UIKit.h>
#import "Message.h"
#import "NSDataBase64.h"
#import "IconDrawing.h"

static inline NSUInteger AIStripGenCountInStrip(NSArray *genFiles)
{
    if (![genFiles isKindOfClass:[NSArray class]]) return 0;
    NSUInteger n = [genFiles count];
    if (n <= 1) return 0;
    return MIN(n, (NSUInteger)24);
}

static inline NSUInteger AIStripTotalCount(NSArray *genFiles, NSUInteger userImagesCount)
{
    NSUInteger gn = AIStripGenCountInStrip(genFiles);
    NSUInteger total = gn + userImagesCount;
    if (gn == 0) total = userImagesCount;
    return MIN(total, (NSUInteger)24);
}

// Returns 1 for generated file, 0 for message.images.
static inline NSInteger AIStripItemSource(NSUInteger stripIndex, NSArray *genFiles, NSUInteger *outItemIndex)
{
    NSUInteger gn = AIStripGenCountInStrip(genFiles);
    if (stripIndex < gn) {
        if (outItemIndex) *outItemIndex = stripIndex;
        return 1;
    }
    if (outItemIndex) *outItemIndex = stripIndex - gn;
    return 0;
}

static inline CGFloat AIStripThumbSideForWidth(CGFloat availW)
{
    CGFloat cap = MIN(availW, 300.0f);
    if (cap < 120.0f) cap = 120.0f;
    CGFloat t = floorf((cap - 12.0f) / 3.0f);
    if (t > 90.0f) t = 90.0f;
    if (t < 36.0f) t = 36.0f;
    return t;
}

static inline CGSize AIStripSizeForCount(NSUInteger total, CGFloat availW)
{
    if (total == 0) return CGSizeZero;
    NSUInteger cols = MIN(total, (NSUInteger)3);
    NSUInteger rows = (total + 2) / 3;
    CGFloat t = AIStripThumbSideForWidth(availW);
    CGFloat w = (CGFloat)cols * t + (CGFloat)(cols - 1) * 6.0f;
    CGFloat h = (CGFloat)rows * t + (CGFloat)(rows - 1) * 6.0f;
    return CGSizeMake(w, h);
}

static inline CGRect AIStripRectForIndex(NSUInteger stripIndex, NSUInteger total, CGFloat availW)
{
    CGFloat t = AIStripThumbSideForWidth(availW);
    NSUInteger col = stripIndex % 3;
    NSUInteger row = stripIndex / 3;
    return CGRectMake((CGFloat)col * (t + 6.0f), (CGFloat)row * (t + 6.0f), t, t);
}

// Decode + bake rounded 90x90 thumbnail off-main, cache in thumbCache.
// isFile=YES → source is a file path; isFile=NO → source is a data URL.
static inline void AIRequestBakedThumbnail(NSCache *thumbCache,
                                           NSString *source,
                                           BOOL isFile,
                                           NSString *cacheKey,
                                           UIColor *borderColor,
                                           void (^callback)(UIImage *))
{
    if (!thumbCache || !cacheKey || source.length == 0) {
        if (callback) callback(nil);
        return;
    }
    UIImage *baked = [thumbCache objectForKey:cacheKey];
    if (baked) {
        if (callback) callback(baked);
        return;
    }
    UIColor *border = [borderColor retain];
    NSString *srcCopy = [source copy];
    NSString *keyCopy = [cacheKey copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            UIImage *img = nil;
            if (isFile) {
                img = [UIImage imageWithContentsOfFile:srcCopy];
            } else {
                NSString *base64 = srcCopy;
                NSRange comma = [srcCopy rangeOfString:@","];
                if (comma.location != NSNotFound) {
                    base64 = [srcCopy substringFromIndex:comma.location + comma.length];
                }
                NSData *imgData = [NSData dataFromBase64String:base64];
                if (imgData.length > 0) img = [UIImage imageWithData:imgData];
            }
            UIImage *out = nil;
            if (img) {
                out = [IconDrawing roundedImage:img
                                     targetSize:CGSizeMake(90, 90)
                                         radius:10.0f
                                    borderColor:border
                                    borderWidth:1.0f];
                if (!out) out = img;
                [thumbCache setObject:out forKey:keyCopy cost:90 * 90 * 4];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (callback) callback(out);
            });
            [border release];
            [srcCopy release];
            [keyCopy release];
        }
    });
}

// Extract original image URL from an aichat-img://view?u=<encoded> link.
static inline NSString *AIImageURLFromLink(NSURL *url)
{
    if (!url) return nil;
    NSString *s = [url absoluteString];
    if (![s isKindOfClass:[NSString class]]) return nil;
    if (![[s lowercaseString] hasPrefix:@"aichat-img:"]) return nil;
    NSRange r = [s rangeOfString:@"u="];
    if (r.location == NSNotFound) return nil;
    NSString *enc = [s substringFromIndex:NSMaxRange(r)];
    NSString *decoded = [enc stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    return decoded ?: enc;
}

#endif
