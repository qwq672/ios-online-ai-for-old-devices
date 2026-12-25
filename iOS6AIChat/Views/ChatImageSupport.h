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
#import <ImageIO/ImageIO.h>
#import "Message.h"
#import "NSDataBase64.h"
#import "IconDrawing.h"

static inline NSUInteger AIImageBitmapCost(UIImage *img)
{
    CGImageRef cg = img ? img.CGImage : NULL;
    if (!cg) return 0;
    return (NSUInteger)(CGImageGetWidth(cg) * CGImageGetHeight(cg)) * 4u;
}

// Decode via ImageIO with max pixel bound and render once into a raw RGBA bitmap
// context so the returned UIImage is already fully decompressed (main-thread
// draw/imshow never triggers lazy 40MB+ PNG/JPEG inflate on the UI thread).
static inline UIImage *AIImageIODownsampledFromSource(CGImageSourceRef src, CGFloat maxPixel)
{
    if (!src) return nil;
    CGFloat cap = maxPixel > 0 ? maxPixel : 640.0f;
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: (id)kCFBooleanTrue,
        (id)kCGImageSourceCreateThumbnailWithTransform: (id)kCFBooleanTrue,
        (id)kCGImageSourceThumbnailMaxPixelSize: [NSNumber numberWithFloat:(float)cap]
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (CFDictionaryRef)opts);
    if (!cg) return nil;

    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    if (w == 0 || h == 0 || w > 8192 || h > 8192) {
        CGImageRelease(cg);
        return nil;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = cs ? CGBitmapContextCreate(NULL, w, h, 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast) : NULL;
    if (cs) CGColorSpaceRelease(cs);
    if (!ctx) {
        UIImage *fallback = [UIImage imageWithCGImage:cg];
        CGImageRelease(cg);
        return fallback;
    }
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cg);
    CGImageRef decoded = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CGImageRelease(cg);
    if (!decoded) return nil;
    UIImage *out = [UIImage imageWithCGImage:decoded];
    CGImageRelease(decoded);
    return out;
}

static inline UIImage *AIImageIODownsampledFromPath(NSString *path, CGFloat maxPixel)
{
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return nil;
    NSURL *u = [NSURL fileURLWithPath:path];
    if (!u) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithURL((CFURLRef)u, NULL);
    if (!src) return nil;
    UIImage *img = AIImageIODownsampledFromSource(src, maxPixel);
    CFRelease(src);
    return img;
}

static inline UIImage *AIImageIODownsampledFromData(NSData *data, CGFloat maxPixel)
{
    if (![data isKindOfClass:[NSData class]] || data.length == 0) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithData((CFDataRef)data, NULL);
    if (!src) return nil;
    UIImage *img = AIImageIODownsampledFromSource(src, maxPixel);
    CFRelease(src);
    return img;
}

static inline NSData *AIImageDataFromDataURL(NSString *dataURL, NSUInteger maxEncodedLen)
{
    if (![dataURL isKindOfClass:[NSString class]] || dataURL.length == 0) return nil;
    if (maxEncodedLen > 0 && dataURL.length > maxEncodedLen) return nil;
    NSString *base64 = dataURL;
    NSRange comma = [dataURL rangeOfString:@","];
    if (comma.location != NSNotFound) {
        base64 = [dataURL substringFromIndex:comma.location + comma.length];
    }
    if (base64.length == 0) return nil;
    return [NSData dataFromBase64String:base64];
}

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

static dispatch_queue_t AIImageDecodeSerialQueue(void)
{
    static dispatch_queue_t q = NULL;
    static dispatch_once_t once = 0;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("awa.aichat.imgdecode", DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(q, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0));
    });
    return q;
}

// Decode + bake rounded 90x90 thumbnail off-main (serialized), cache in thumbCache.
// isFile=YES → source is a file path; isFile=NO → source is a data URL.
// All captured variables are plain locals: block copy retains them and block
// disposal releases them (no __block, no manual release inside blocks).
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
    dispatch_async(AIImageDecodeSerialQueue(), ^{
        @autoreleasepool {
            UIImage *img = nil;
            if (isFile) {
                img = AIImageIODownsampledFromPath(source, 200.0f);
            } else {
                NSData *imgData = AIImageDataFromDataURL(source, 32 * 1024 * 1024);
                if (imgData) img = AIImageIODownsampledFromData(imgData, 200.0f);
            }
            UIImage *out = nil;
            if (img) {
                out = [IconDrawing roundedImage:img
                                     targetSize:CGSizeMake(90, 90)
                                         radius:10.0f
                                    borderColor:borderColor
                                    borderWidth:1.0f];
                if (!out) out = img;
                [thumbCache setObject:out forKey:cacheKey cost:AIImageBitmapCost(out)];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (callback) callback(out);
            });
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

static inline void AIDispatchImageCallbackSyncOnMain(void (^callback)(UIImage *), UIImage *img)
{
    if (!callback) return;
    if ([NSThread isMainThread]) {
        callback(img);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (callback) callback(img);
        });
    }
}

static inline void AIRequestDecodedImageFile(NSString *path, NSString *key, NSCache *cache, void (^callback)(UIImage *))
{
    if (!cache || key.length == 0) {
        AIDispatchImageCallbackSyncOnMain(callback, nil);
        return;
    }
    UIImage *cached = [cache objectForKey:key];
    if (cached) {
        AIDispatchImageCallbackSyncOnMain(callback, cached);
        return;
    }
    if (path.length == 0) {
        AIDispatchImageCallbackSyncOnMain(callback, nil);
        return;
    }
    dispatch_async(AIImageDecodeSerialQueue(), ^{
        @autoreleasepool {
            UIImage *img = AIImageIODownsampledFromPath(path, 640.0f);
            if (img) {
                NSUInteger cost = AIImageBitmapCost(img);
                if (cost > 0) [cache setObject:img forKey:key cost:cost];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (callback) callback(img);
            });
        }
    });
}

static inline void AIRequestDecodedImageDataURL(NSString *dataURL, NSString *key, NSCache *cache, void (^callback)(UIImage *))
{
    if (!cache || key.length == 0) {
        AIDispatchImageCallbackSyncOnMain(callback, nil);
        return;
    }
    UIImage *cached = [cache objectForKey:key];
    if (cached) {
        AIDispatchImageCallbackSyncOnMain(callback, cached);
        return;
    }
    if (dataURL.length == 0 || dataURL.length > (NSUInteger)32 * 1024 * 1024) {
        AIDispatchImageCallbackSyncOnMain(callback, nil);
        return;
    }
    dispatch_async(AIImageDecodeSerialQueue(), ^{
        @autoreleasepool {
            NSData *d = AIImageDataFromDataURL(dataURL, (NSUInteger)32 * 1024 * 1024);
            UIImage *img = d ? AIImageIODownsampledFromData(d, 640.0f) : nil;
            if (img) {
                NSUInteger cost = AIImageBitmapCost(img);
                if (cost > 0) [cache setObject:img forKey:key cost:cost];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (callback) callback(img);
            });
        }
    });
}

static inline NSString *AIStripSignature(NSArray *genFiles, NSArray *userImages, NSUInteger borderHash)
{
    NSMutableString *sig = [NSMutableString stringWithFormat:@"b%lu|", (unsigned long)borderHash];
    NSUInteger gn = AIStripGenCountInStrip(genFiles);
    for (NSUInteger i = 0; i < gn; i++) {
        id f = [genFiles objectAtIndex:i];
        if ([f isKindOfClass:[NSString class]]) [sig appendFormat:@"g:%@;", (NSString *)f];
    }
    NSUInteger uTotal = [userImages isKindOfClass:[NSArray class]] ? [userImages count] : 0;
    NSUInteger uMax = (gn > 0) ? ((24 > gn) ? (24 - gn) : 0) : uTotal;
    if (uMax > uTotal) uMax = uTotal;
    for (NSUInteger i = 0; i < uMax; i++) {
        id raw = [userImages objectAtIndex:i];
        if ([raw isKindOfClass:[NSString class]]) {
            NSString *s = (NSString *)raw;
            [sig appendFormat:@"u:%lu:%lu;", (unsigned long)s.length, (unsigned long)[s hash]];
        }
    }
    return sig;
}

#endif
