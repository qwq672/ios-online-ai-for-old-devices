//
//  NetworkService.m
//  iOS6AIChat
//
//  SSE streaming over NSURLConnection.
//
//  Endpoint construction:
//     useTransit=YES : endpoint = {transitURL}/v1/chat/completions
//     useTransit=NO  : endpoint = {baseURL}/v1/chat/completions
//
//  Headers (transit mode):
//     Authorization: Bearer {apiKey}
//     X-Provider:    {provider}      (e.g. "zhipu", "openai", "ollama")
//     X-Model:       {model}          (informational; also in body)
//  Headers (direct mode):
//     Authorization: Bearer {apiKey}
//
//  v261018 tool_calls support:
//    When `enableWebSearchTools:YES`, the request body includes a `tools`
//    array defining a `tavily_search` function. The AI can choose to
//    call it (or not), possibly multiple times. When the AI emits
//    `tool_calls`, this class:
//      1) Suspends the current connection.
//      2) Calls Tavily with the AI's specified args (sync, on bg queue).
//      3) Appends the tool result as a `tool` role message.
//      4) Re-triggers the stream with the augmented messages.
//    Multi-turn is supported: the AI can call the tool again in the
//    next turn. The loop ends when the AI emits no more tool_calls.
//

#import "NetworkService.h"
#import "SettingsViewController.h"
#import "NSDataBase64.h"
#import "Logger.h"
#import "MbedTLSHTTPClient.h"   // v261103-25: mbedTLS 自带 TLS 栈
#import "LocationService.h"     // v261223-1: CoreLocation GPS + IP fallback
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>       // v261223-2: 缩略图流式解码，避免大图全尺寸解码爆内存
#import <sys/sysctl.h>
#import <CFNetwork/CFNetwork.h>   // v261103-20: CFReadStreamCreateForStreamedHTTPRequest
#import <dlfcn.h>                  // v261103-20: dlsym 动态加载 CFHTTPMessageSetHeaderField (iOS 6 SDK stub)

// v261204-2-FIX4: 安全解析 JSON 对象 —— AI 工具参数/上游响应可能是 NSArray/
// NSNull/字符串，直接强转 NSDictionary 再 objectForKey 会抛异常崩后台线程。
// 统一走这里：非字典一律返回 nil，调用方按 nil 处理（argsDict[@"x"] 等价 nil）。
static NSDictionary *_JSONObjectOrNil(NSData *data) {
    if (!data || data.length == 0) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

#pragma mark - v261223-1 Image / HTML helpers (MRC, iOS 5+ safe)

static void AIMimeAndExtForImageData(NSData *data, NSString **mimeOut, NSString **extOut) {
    NSString *mime = @"image/png";
    NSString *ext = @"png";
    if (data && [data length] >= 3) {
        const unsigned char *b = (const unsigned char *)[data bytes];
        NSUInteger n = [data length];
        if (n >= 8 && b[0]==0x89 && b[1]==0x50 && b[2]==0x4E && b[3]==0x47) {
            mime = @"image/png"; ext = @"png";
        } else if (b[0]==0xFF && b[1]==0xD8 && b[2]==0xFF) {
            mime = @"image/jpeg"; ext = @"jpg";
        } else if (n >= 6 && b[0]==0x47 && b[1]==0x49 && b[2]==0x46) {
            mime = @"image/gif"; ext = @"gif";
        } else if (n >= 12 && b[0]=='R' && b[1]=='I' && b[2]=='F' && b[3]=='F'
                   && b[8]=='W' && b[9]=='E' && b[10]=='B' && b[11]=='P') {
            mime = @"image/webp"; ext = @"webp";
        }
    }
    if (mimeOut) *mimeOut = mime;
    if (extOut) *extOut = ext;
}

static NSData *AIDecodeDataURLString(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return nil;
    if (![s hasPrefix:@"data:"]) return nil;
    NSRange comma = [s rangeOfString:@","];
    if (comma.location == NSNotFound || comma.location + 1 >= s.length) return nil;
    NSRange metaRange = NSMakeRange(0, comma.location);
    if ([[s substringWithRange:metaRange] rangeOfString:@"base64" options:NSCaseInsensitiveSearch].location == NSNotFound) {
        return nil;
    }
    NSString *b64 = [s substringFromIndex:comma.location + 1];
    return [NSData dataFromBase64String:b64];
}

// Escape spaces / non-ASCII characters (e.g. Chinese URL paths) while leaving
// already-percent-escaped sequences (%20) and URL delimiters (:/?&=) intact.
static NSString *AIURLEscapedString(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return nil;
    NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (t.length == 0) return nil;
    NSString *esc = [t stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    return esc ?: t;
}

// Heap box shared between the tool worker thread and LocationService's
// main-thread completion block. Blocks retain captured Objective-C objects
// under MRC, so the box stays alive even if the worker times out and exits
// first — unlike a stack dispatch_semaphore_t, where a late signal after
// dispatch_release is a use-after-free. finished is guarded by cond so the
// callback and timeout path never race.
@interface AILocationWaitBox : NSObject
@property (nonatomic, retain) NSCondition *cond;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, retain) NSDictionary *info;
@property (nonatomic, retain) NSError *error;
@end

@implementation AILocationWaitBox
@synthesize cond = _cond, finished = _finished, info = _info, error = _error;
- (id)init {
    self = [super init];
    if (self) {
        _cond = [[NSCondition alloc] init];
        _finished = NO;
    }
    return self;
}
- (void)dealloc {
    [_cond release];
    [_info release];
    [_error release];
    [super dealloc];
}
@end

// Decode raw image bytes, downscale so the longest edge <= 1024px (keeps
// request bodies small & fast on old devices) and return a JPEG data URL.
static NSString *AIVisionJPEGDataURLForImageData(NSData *imgData) {
    if (!imgData || [imgData length] == 0) return nil;
    NSData *outData = nil;
    // v261223-2: ImageIO thumbnail decoding downsamples DURING decode instead
    // of materializing a full-resolution bitmap first (a 12MP photo would be
    // ~48MB decoded — OOM on 512MB iOS 5/6 devices). FromImageAlways avoids
    // picking a tiny embedded EXIF thumbnail; WithTransform applies EXIF
    // orientation so imageWithCGImage: (orientation Up) renders upright.
    CGImageSourceRef src = CGImageSourceCreateWithData((CFDataRef)imgData, NULL);
    if (src) {
        NSDictionary *thumbOpts = @{
            (id)kCGImageSourceThumbnailMaxPixelSize: [NSNumber numberWithFloat:1024.0f],
            (id)kCGImageSourceCreateThumbnailFromImageAlways: (id)kCFBooleanTrue,
            (id)kCGImageSourceCreateThumbnailWithTransform: (id)kCFBooleanTrue,
            (id)kCGImageSourceShouldCache: (id)kCFBooleanFalse
        };
        CGImageRef cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, (CFDictionaryRef)thumbOpts);
        CFRelease(src);
        if (cgThumb) {
            UIImage *thumbImg = [UIImage imageWithCGImage:cgThumb];
            CGImageRelease(cgThumb);
            if (thumbImg) {
                outData = UIImageJPEGRepresentation(thumbImg, 0.78);
            }
        }
    }
    if (!outData || outData.length == 0) {
        // Fallback for formats the ImageIO thumbnailer skips.
        UIImage *img = [UIImage imageWithData:imgData];
        if (!img) return nil;
        CGFloat w = img.size.width;
        CGFloat h = img.size.height;
        if (w <= 0 || h <= 0) return nil;
        CGFloat maxDim = MAX(w, h);
        if (maxDim > 1024.0f) {
            CGFloat scale = 1024.0f / maxDim;
            CGSize target = CGSizeMake(floorf(w * scale), floorf(h * scale));
            if (target.width < 1.0f) target.width = 1.0f;
            if (target.height < 1.0f) target.height = 1.0f;
            UIGraphicsBeginImageContextWithOptions(target, YES, 1.0);
            CGContextRef ctx = UIGraphicsGetCurrentContext();
            if (ctx) {
                CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
                CGContextFillRect(ctx, CGRectMake(0, 0, target.width, target.height));
            }
            [img drawInRect:CGRectMake(0, 0, target.width, target.height)];
            UIImage *resized = UIGraphicsGetImageFromCurrentImageContext();
            if (resized) outData = UIImageJPEGRepresentation(resized, 0.78);
            UIGraphicsEndImageContext();
        } else {
            outData = UIImageJPEGRepresentation(img, 0.78);
            if (!outData && [imgData length] < 600 * 1024) {
                NSString *mime = nil;
                AIMimeAndExtForImageData(imgData, &mime, NULL);
                NSString *b64orig = [imgData base64String];
                return b64orig.length > 0 ? [NSString stringWithFormat:@"data:%@;base64,%@", mime, b64orig] : nil;
            }
        }
    }
    if (!outData || outData.length == 0) return nil;
    NSString *b64 = [outData base64String];
    if (b64.length == 0) return nil;
    return [NSString stringWithFormat:@"data:image/jpeg;base64,%@", b64];
}

static NSDictionary *AIAnthropicImageBlockFromDataURL(NSString *dataUrl) {
    if (![dataUrl isKindOfClass:[NSString class]]) return nil;
    NSRange semi = [dataUrl rangeOfString:@";base64,"];
    if (semi.location == NSNotFound || ![dataUrl hasPrefix:@"data:image/"]) return nil;
    NSString *mediaType = [dataUrl substringWithRange:NSMakeRange(5, semi.location - 5)];
    NSString *b64 = [dataUrl substringFromIndex:semi.location + semi.length];
    if (b64.length == 0 || mediaType.length == 0) return nil;
    return @{
        @"type": @"image",
        @"source": @{
            @"type": @"base64",
            @"media_type": mediaType,
            @"data": b64
        }
    };
}

static NSString *AIHTMLEntitiesDecoded(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return @"";
    NSMutableString *m = [NSMutableString stringWithString:s];
    NSArray *pairs = @[
        @[@"&nbsp;", @" "], @[@"&quot;", @"\""], @[@"&#39;", @"'"],
        @[@"&apos;", @"'"], @[@"&lt;", @"<"], @[@"&gt;", @">"],
        @[@"&mdash;", @"—"], @[@"&ndash;", @"–"], @[@"&hellip;", @"…"],
        @[@"&amp;", @"&"]
    ];
    for (NSArray *p in pairs) {
        [m replaceOccurrencesOfString:[p objectAtIndex:0] withString:[p objectAtIndex:1]
                              options:0 range:NSMakeRange(0, m.length)];
    }
    return m;
}

static NSString *AIExtractAttrFromTag(NSString *tag, NSString *attr) {
    if (!tag || !attr) return nil;
    NSString *lowerTag = [tag lowercaseString];
    NSString *lowerAttr = [attr lowercaseString];
    NSUInteger tlen = [lowerTag length];
    NSUInteger alen = [lowerAttr length];
    NSUInteger pos = 0;
    while (pos < tlen) {
        NSRange r = [lowerTag rangeOfString:lowerAttr options:0
                                     range:NSMakeRange(pos, tlen - pos)];
        if (r.location == NSNotFound) return nil;
        // Check preceding char is whitespace (so "data-src" doesn't match "src")
        // and following char after spaces is '='.
        unichar before = (r.location > 0) ? [lowerTag characterAtIndex:r.location - 1] : ' ';
        if (before == ' ' || before == '\t' || before == '\n' || before == '\r') {
            NSUInteger afterIdx = r.location + r.length;
            while (afterIdx < tlen) {
                unichar c = [lowerTag characterAtIndex:afterIdx];
                if (c == ' ' || c == '\t' || c == '\n' || c == '\r') afterIdx++;
                else break;
            }
            if (afterIdx < tlen && [lowerTag characterAtIndex:afterIdx] == '=') {
                afterIdx++;
                while (afterIdx < tlen) {
                    unichar c = [tag characterAtIndex:afterIdx];
                    if (c == ' ' || c == '\t' || c == '\n' || c == '\r') afterIdx++;
                    else break;
                }
                if (afterIdx >= tlen) return nil;
                unichar q = [tag characterAtIndex:afterIdx];
                if (q == '"' || q == '\'') {
                    NSUInteger end = afterIdx + 1;
                    while (end < tlen && [tag characterAtIndex:end] != q) end++;
                    if (end <= tlen) {
                        return [tag substringWithRange:NSMakeRange(afterIdx + 1, end - (afterIdx + 1))];
                    }
                    return nil;
                } else {
                    NSUInteger end = afterIdx;
                    while (end < tlen) {
                        unichar c = [tag characterAtIndex:end];
                        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '>') break;
                        end++;
                    }
                    return [tag substringWithRange:NSMakeRange(afterIdx, end - afterIdx)];
                }
            }
        }
        pos = r.location + r.length;
    }
    return nil;
}

static NSUInteger AIFindTagEnd(NSString *html, NSUInteger tagStart) {
    NSUInteger n = [html length];
    unichar quote = 0;
    for (NSUInteger i = tagStart; i < n; i++) {
        unichar c = [html characterAtIndex:i];
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' || c == '\'') {
            quote = c;
        } else if (c == '>') {
            return i;
        }
    }
    return n;
}

static NSString *AILocalFetchURLText(NSString *urlStr, NSError **errOut) {
    if (![urlStr isKindOfClass:[NSString class]] || urlStr.length == 0) {
        if (errOut) *errOut = [NSError errorWithDomain:@"iOS6AIChat" code:400 userInfo:@{NSLocalizedDescriptionKey:@"URL 为空"}];
        return nil;
    }
    NSString *clean = AIURLEscapedString(urlStr);
    NSString *cleanLower = [clean lowercaseString];
    if (![cleanLower hasPrefix:@"http://"] && ![cleanLower hasPrefix:@"https://"]) {
        if (errOut) *errOut = [NSError errorWithDomain:@"iOS6AIChat" code:400 userInfo:@{NSLocalizedDescriptionKey:@"仅支持 http/https 链接"}];
        return nil;
    }
    NSURL *baseURL = [NSURL URLWithString:clean];
    if (!baseURL) {
        if (errOut) *errOut = [NSError errorWithDomain:@"iOS6AIChat" code:400 userInfo:@{NSLocalizedDescriptionKey:@"无效的 URL"}];
        return nil;
    }
    NSDictionary *hdrs = @{
        @"User-Agent": @"Mozilla/5.0 (iPhone; CPU iPhone OS 6_1 like Mac OS X) AppleWebKit/536.26 (KHTML, like Gecko) Version/6.0 Mobile/10B143 Safari/8536.25",
        @"Accept": @"text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        @"Accept-Language": @"zh-CN,zh;q=0.9,en;q=0.8"
    };
    NSInteger status = 0;
    NSError *dlErr = nil;
    NSData *htmlData = [MbedTLSHTTPClient syncDataWithURL:baseURL
                                                  method:@"GET"
                                                 headers:hdrs
                                                    body:nil
                                                 timeout:20.0
                                                maxBytes:3 * 1024 * 1024
                                         responseHeaders:nil
                                              statusCode:&status
                                                   error:&dlErr];
    if (!htmlData || htmlData.length == 0 || status < 200 || status >= 300) {
        if (errOut) {
            if (dlErr) {
                *errOut = dlErr;
            } else {
                *errOut = [NSError errorWithDomain:@"iOS6AIChat" code:status userInfo:@{
                    NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)status]}];
            }
        }
        return nil;
    }
    NSString *html = [[[NSString alloc] initWithData:htmlData encoding:NSUTF8StringEncoding] autorelease];
    if (!html) html = [[[NSString alloc] initWithData:htmlData encoding:NSISOLatin1StringEncoding] autorelease];
    if (!html) return nil;

    // 1. Title
    NSString *title = @"";
    NSRange tStart = [html rangeOfString:@"<title" options:NSCaseInsensitiveSearch];
    if (tStart.location != NSNotFound) {
        NSUInteger gt = [html rangeOfString:@">" options:0 range:NSMakeRange(tStart.location, MIN((NSUInteger)200, html.length - tStart.location))].location;
        if (gt != NSNotFound && gt + 1 < html.length) {
            NSRange tEnd = [html rangeOfString:@"</title>" options:NSCaseInsensitiveSearch range:NSMakeRange(gt + 1, html.length - (gt + 1))];
            if (tEnd.location != NSNotFound) {
                NSString *rawTitle = [html substringWithRange:NSMakeRange(gt + 1, tEnd.location - (gt + 1))];
                title = [AIHTMLEntitiesDecoded(rawTitle) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            }
        }
    }

    // 2. Image URLs (og:image, twitter:image, <img src/data-src>)
    NSMutableArray *imgURLs = [NSMutableArray array];
    NSMutableSet *imgSeen = [NSMutableSet set];
    NSCharacterSet *wsSet = [NSCharacterSet whitespaceAndNewlineCharacterSet];

    // Helper block unavailable for sharing mutable state cleanly under MRC? Blocks are fine.
    // Collect <meta> tags
    NSUInteger scan = 0;
    while (imgURLs.count < 12) {
        NSRange mStart = [html rangeOfString:@"<meta" options:NSCaseInsensitiveSearch range:NSMakeRange(scan, html.length - scan)];
        if (mStart.location == NSNotFound) break;
        NSUInteger mEnd = AIFindTagEnd(html, mStart.location);
        if (mEnd >= html.length) break;
        NSString *tag = [html substringWithRange:NSMakeRange(mStart.location, mEnd - mStart.location + 1)];
        scan = mEnd + 1;
        NSString *prop = AIExtractAttrFromTag(tag, @"property");
        if (!prop) prop = AIExtractAttrFromTag(tag, @"name");
        if ([prop isKindOfClass:[NSString class]]) {
            NSString *pl = [prop lowercaseString];
            if ([pl isEqualToString:@"og:image"] || [pl isEqualToString:@"og:image:url"] ||
                [pl isEqualToString:@"twitter:image"] || [pl isEqualToString:@"twitter:image:src"]) {
                NSString *content = AIExtractAttrFromTag(tag, @"content");
                if (content.length > 0 && [imgURLs count] < 12) {
                    content = AIHTMLEntitiesDecoded(content);
                    content = AIURLEscapedString(content);
                    if (!content) continue;
                    NSString *abs = content;
                    if ([content hasPrefix:@"//"]) abs = [NSString stringWithFormat:@"%@:%@", baseURL.scheme ?: @"https", content];
                    else abs = [[NSURL URLWithString:content relativeToURL:baseURL] absoluteString] ?: content;
                    if (([abs hasPrefix:@"http://"] || [abs hasPrefix:@"https://"]) && ![imgSeen containsObject:abs]) {
                        [imgSeen addObject:abs];
                        [imgURLs addObject:abs];
                    }
                }
            }
        }
    }

    scan = 0;
    while (imgURLs.count < 12) {
        NSRange iStart = [html rangeOfString:@"<img" options:NSCaseInsensitiveSearch range:NSMakeRange(scan, html.length - scan)];
        if (iStart.location == NSNotFound) break;
        NSUInteger afterName = iStart.location + 4;
        if (afterName < html.length) {
            unichar c = [html characterAtIndex:afterName];
            if (c != ' ' && c != '\t' && c != '\n' && c != '\r' && c != '>' && c != '/') {
                scan = afterName;
                continue;
            }
        }
        NSUInteger iEnd = AIFindTagEnd(html, iStart.location);
        if (iEnd >= html.length) break;
        NSString *tag = [html substringWithRange:NSMakeRange(iStart.location, iEnd - iStart.location + 1)];
        scan = iEnd + 1;
        NSString *src = AIExtractAttrFromTag(tag, @"data-src");
        if (src.length == 0) src = AIExtractAttrFromTag(tag, @"data-original");
        if (src.length == 0) src = AIExtractAttrFromTag(tag, @"data-lazy-src");
        // Lazy-loaders often leave a 1x1 placeholder data: URI in src and the
        // real URL in data-* (or vice versa). Prefer a non-data: candidate.
        NSString *plainSrc = AIExtractAttrFromTag(tag, @"src");
        if (src.length == 0 || [src hasPrefix:@"data:"]) {
            if (plainSrc.length > 0 && ![plainSrc hasPrefix:@"data:"]) src = plainSrc;
        }
        if (src.length == 0) continue;
        src = AIHTMLEntitiesDecoded(src);
        src = AIURLEscapedString(src);
        if (src.length == 0) continue;
        if ([src hasPrefix:@"data:"] || [src hasPrefix:@"javascript:"]) continue;
        NSString *abs = src;
        if ([src hasPrefix:@"//"]) abs = [NSString stringWithFormat:@"%@:%@", baseURL.scheme ?: @"https", src];
        else abs = [[NSURL URLWithString:src relativeToURL:baseURL] absoluteString] ?: src;
        if (([abs hasPrefix:@"http://"] || [abs hasPrefix:@"https://"]) && ![imgSeen containsObject:abs]) {
            [imgSeen addObject:abs];
            [imgURLs addObject:abs];
        }
    }

    // 3. Strip script/style/noscript/svg blocks + comments, then tags
    NSMutableString *body = [NSMutableString stringWithString:html];
    NSArray *blockTags = @[@"script", @"style", @"noscript", @"svg"];
    for (NSString *bt in blockTags) {
        NSString *openPat = [NSString stringWithFormat:@"<%@", bt];
        NSString *closePat = [NSString stringWithFormat:@"</%@", bt];
        NSUInteger guard = 0;
        while (guard++ < 200) {
            NSRange o = [body rangeOfString:openPat options:NSCaseInsensitiveSearch];
            if (o.location == NSNotFound) break;
            NSRange c = [body rangeOfString:closePat options:NSCaseInsensitiveSearch
                                    range:NSMakeRange(o.location, body.length - o.location)];
            if (c.location == NSNotFound) {
                [body deleteCharactersInRange:NSMakeRange(o.location, body.length - o.location)];
                break;
            }
            NSUInteger cEnd = AIFindTagEnd(body, c.location);
            NSUInteger endIdx = MIN(body.length, cEnd + 1);
            [body deleteCharactersInRange:NSMakeRange(o.location, endIdx - o.location)];
        }
    }
    NSUInteger commentGuard = 0;
    while (commentGuard++ < 500) {
        NSRange cs = [body rangeOfString:@"<!--"];
        if (cs.location == NSNotFound) break;
        NSRange ce = [body rangeOfString:@"-->" options:0 range:NSMakeRange(cs.location, body.length - cs.location)];
        if (ce.location == NSNotFound) {
            [body deleteCharactersInRange:NSMakeRange(cs.location, body.length - cs.location)];
            break;
        }
        [body deleteCharactersInRange:NSMakeRange(cs.location, (ce.location + ce.length) - cs.location)];
    }

    // Strip remaining tags into plain text with line breaks for block elements
    NSMutableString *plain = [NSMutableString stringWithCapacity:MIN(body.length, 40000)];
    NSUInteger i = 0;
    NSUInteger blen = [body length];
    while (i < blen) {
        unichar ch = [body characterAtIndex:i];
        if (ch == '<') {
            NSUInteger endTag = AIFindTagEnd(body, i);
            NSString *lowChunk = nil;
            if (endTag < blen && endTag - i < 64) {
                lowChunk = [[body substringWithRange:NSMakeRange(i, endTag - i + 1)] lowercaseString];
                if ([lowChunk hasPrefix:@"<br"] || [lowChunk hasPrefix:@"</p"] || [lowChunk hasPrefix:@"</div"] ||
                    [lowChunk hasPrefix:@"</li"] || [lowChunk hasPrefix:@"</h"] || [lowChunk hasPrefix:@"</tr"]) {
                    [plain appendString:@"\n"];
                }
            }
            i = (endTag >= blen) ? blen : (endTag + 1);
        } else {
            [plain appendFormat:@"%C", ch];
            i++;
        }
        if (plain.length > 120000) break;  // bound memory on huge pages
    }
    NSString *decodedPlain = AIHTMLEntitiesDecoded(plain);
    NSArray *lines = [decodedPlain componentsSeparatedByString:@"\n"];
    NSMutableString *cleanBody = [NSMutableString string];
    for (NSString *ln in lines) {
        NSString *t = [ln stringByTrimmingCharactersInSet:wsSet];
        if (t.length == 0) continue;
        // Collapse internal runs of spaces/tabs
        NSString *s = t;
        while ([s rangeOfString:@"  "].location != NSNotFound) {
            s = [s stringByReplacingOccurrencesOfString:@"  " withString:@" "];
        }
        while ([s rangeOfString:@"\t"].location != NSNotFound) {
            s = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
        }
        if (cleanBody.length > 0) [cleanBody appendString:@"\n"];
        [cleanBody appendString:s];
        if (cleanBody.length > 9000) break;
    }
    NSString *bodyOut = cleanBody;
    if (bodyOut.length > 8000) bodyOut = [NSString stringWithFormat:@"%@…", [bodyOut substringToIndex:8000]];

    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"Title: %@\nURL: %@\n\n", title.length > 0 ? title : @"(untitled)", clean];
    [out appendString:bodyOut.length > 0 ? bodyOut : @"(page has no readable text — it may contain images or require JavaScript)"];
    if (imgURLs.count > 0) {
        [out appendString:@"\n\nPage images (call get_image with url to view an image):\n"];
        for (NSUInteger k = 0; k < imgURLs.count; k++) {
            [out appendFormat:@"%lu. %@\n", (unsigned long)(k + 1), [imgURLs objectAtIndex:k]];
        }
    }
    return out;
}

// v261103-20: iOS 6 SDK 的 CFNetwork.framework 可能是 stub，CFHTTPMessageSetHeaderField
// 符号链接时找不到。用 dlsym 动态加载，运行时从系统 dylib 解析。
typedef void (*CFHTTPMessageSetHeaderFieldFunc)(CFHTTPMessageRef, CFStringRef, CFStringRef);
static CFHTTPMessageSetHeaderFieldFunc _pCFHTTPMessageSetHeaderField = NULL;
static CFHTTPMessageSetHeaderFieldFunc _getCFHTTPMessageSetHeaderField(void) {
    if (!_pCFHTTPMessageSetHeaderField) {
        // v261103-24: RTLD_DEFAULT 找不到 → 用 dlopen 显式加载系统 CFNetwork 库
        void *handle = dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", RTLD_LAZY);
        if (handle) {
            _pCFHTTPMessageSetHeaderField = (CFHTTPMessageSetHeaderFieldFunc)dlsym(handle, "CFHTTPMessageSetHeaderField");
        }
        if (!_pCFHTTPMessageSetHeaderField) {
            // 也试 CoreFoundation（某些 iOS 版本 CFHTTPMessage 在 CoreFoundation 里）
            void *cfHandle = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_LAZY);
            if (cfHandle) {
                _pCFHTTPMessageSetHeaderField = (CFHTTPMessageSetHeaderFieldFunc)dlsym(cfHandle, "CFHTTPMessageSetHeaderField");
            }
        }
    }
    return _pCFHTTPMessageSetHeaderField;
}

@interface NetworkService () <NSURLSessionDelegate, NSURLSessionTaskDelegate, NSURLSessionDataDelegate, MbedTLSHTTPDelegate>
- (void)_abortStreamWithError:(NSError *)error;
@property (nonatomic, retain) NSURLConnection *connection;
// v261103-25: mbedTLS HTTP 客户端（自带 TLS 1.2 栈，绕过 iOS 6 SecureTransport）
@property (nonatomic, retain) MbedTLSHTTPClient *mbedtlsClient;
// v261103-19: NSURLSession (iOS 7+) 用于突破 NSURLConnection 的 ~130KB body 限制。
// SDK 7.1 有定义，deployment target 6.0 — 编译 OK，运行时用 NSClassFromString 检测。
@property (nonatomic, retain) NSURLSession *urlSession;
@property (nonatomic, retain) NSURLSessionDataTask *dataTask;
// v261103-20: CFNetwork read stream (iOS 6) — 突破 NSURLConnection 130KB body 限制
// CFReadStreamCreateForStreamedHTTPRequest 专为超大 body 设计，流式发送不预分配缓冲
@property (nonatomic, assign) CFReadStreamRef cfReadStream;
@property (nonatomic, retain) NSInputStream *cfBodyStream;  // body 的 NSInputStream
@property (nonatomic, retain) NSMutableData   *rawBuffer;
@property (nonatomic, retain) NSMutableString *accumulated;
@property (nonatomic, retain) NSMutableString *thinkingAccumulated;
@property (nonatomic, copy)   NSString         *conversationID;
@property (nonatomic, retain) NSError          *lastError;

// HTTP status of the streaming response (0 = unknown / non-HTTP).
// Previously non-200 replies (transit 404/502, upstream auth errors) were
// silently swallowed: no SSE "data:" lines parse → empty accumulated →
// the user saw an EMPTY reply instead of the actual error. Capturing the
// status lets us surface the real cause.
@property (nonatomic, assign) NSInteger httpStatus;

// Tool-call state (for multi-turn web search).
@property (nonatomic, retain) NSMutableArray *toolCallAccumulators;  // array of NSMutableDictionary
@property (nonatomic, retain) NSMutableArray *pendingToolMessages;  // array of NSDictionary (tool role)
@property (nonatomic, assign) BOOL toolCallPending;  // YES = we need to run a tool call

// Request context (saved so we can re-trigger stream for multi-turn).
@property (nonatomic, assign) BOOL useTransit;
@property (nonatomic, copy)   NSString *transitURL;
@property (nonatomic, copy)   NSString *baseURL;
@property (nonatomic, copy)   NSString *provider;
@property (nonatomic, copy)   NSString *apiKey;
@property (nonatomic, copy)   NSString *model;
@property (nonatomic, assign) CGFloat temperature;
@property (nonatomic, retain) NSMutableArray *baseMessages;  // immutable base (system + user + assistant)
@property (nonatomic, assign) BOOL enableWebSearchTools;
@property (nonatomic, copy)   NSString *tavilyKey;
@property (nonatomic, assign) NSInteger tavilyMaxResults;
@property (nonatomic, assign) NSInteger toolCallTurn;  // counts how many tool turns we've done
@property (nonatomic, assign) NSInteger maxToolTurns;  // hard cap (avoid infinite loops)
@property (nonatomic, retain) NSArray *lastTavilyImageURLs; // v261223-1: image URLs returned by latest Tavily call
// v261025-1: stream launch timestamp — for duration logging at finish.
@property (nonatomic, assign) NSTimeInterval streamStartTs;
// v261025-3: set once the current stream already attempted the https→http
// transit fallback (guards against a fallback relaunch loop).
@property (nonatomic, assign) BOOL httpFallbackTried;
// v261126-3: 流式节流 —— 每个 SSE event 都把 _accumulated / _thinkingAccumulated
// 做全文 O(n) 拷贝再回调delegate，长回答时是 O(n²) 主线程开销，而下游本身
// 已有 300ms 刷新节流，大部分回调被丢弃。这里按时间节流拷贝+回调，
// didFinish 一定发送最终全文，保证最终一致性。
@property (nonatomic, assign) NSTimeInterval lastChunkEmitTs;
@property (nonatomic, assign) NSTimeInterval lastThinkEmitTs;
// v261227-1: [DONE] / message_stop 到达即完成（不再苦等服务端关 keep-alive 连接），
// 并用三个标志保证完成/失败回调严格只投递一次。
@property (nonatomic, assign) BOOL finishCallbackDelivered;
@property (nonatomic, assign) BOOL completingStreamNow;
@property (nonatomic, assign) BOOL streamSawTerminalMarker;
// v261025-13: segmented thinking — when YES, _launchStreamWithMessages
// preserves _accumulated (pre-tool-call text + markers) instead of
// clearing it. Set by _runPendingToolCalls before the re-launch.
@property (nonatomic, assign) BOOL toolCallRelaunch;
// v261102-1: per-provider autonomous capability switches are declared in
// the public header (NetworkService.h). Do NOT redeclare them in this
// class extension — clang rejects redeclaration when the primary property
// is already readwrite (only readonly → readwrite promotion is allowed).
// The @synthesize lines below pull in the ivars directly.
// v261025-3: https→http URL rewrite for the iOS 6 TLS transit fallback
// (see the implementation comment for the full rationale).
+ (NSString *)_httpFallbackForURLString:(NSString *)s;
// v261025-3: map provider → real upstream base URL for image generation
// (the image-gen entry point doesn't receive baseURL, so we map provider
// to a known base URL — used only to construct X-Target-URL).
+ (NSString *)_imageAPIBaseURLForProvider:(NSString *)provider;
@end

@implementation NetworkService

@synthesize connection=_connection, rawBuffer=_rawBuffer,
            accumulated=_accumulated, conversationID=_conversationID,
            lastError=_lastError, delegate=_delegate,
            thinkingAccumulated=_thinkingAccumulated,
            httpStatus=_httpStatus,
            toolCallAccumulators=_toolCallAccumulators,
            pendingToolMessages=_pendingToolMessages,
            toolCallPending=_toolCallPending,
            useTransit=_useTransit, transitURL=_transitURL,
            baseURL=_baseURL, provider=_provider, apiKey=_apiKey,
            model=_model, temperature=_temperature,
            baseMessages=_baseMessages, enableWebSearchTools=_enableWebSearchTools,
            tavilyKey=_tavilyKey, tavilyMaxResults=_tavilyMaxResults,
            toolCallTurn=_toolCallTurn, maxToolTurns=_maxToolTurns,
            lastTavilyImageURLs=_lastTavilyImageURLs,
            contextGeneratedImagePaths=_contextGeneratedImagePaths,
            contextRecentUserImages=_contextRecentUserImages,
            streamStartTs=_streamStartTs, httpFallbackTried=_httpFallbackTried,
            lastChunkEmitTs=_lastChunkEmitTs, lastThinkEmitTs=_lastThinkEmitTs,
            finishCallbackDelivered=_finishCallbackDelivered,
            completingStreamNow=_completingStreamNow,
            streamSawTerminalMarker=_streamSawTerminalMarker,
            toolCallRelaunch=_toolCallRelaunch,
            autonomousWebSearch=_autonomousWebSearch,
            autonomousURLRead=_autonomousURLRead,
            autonomousSearchURL=_autonomousSearchURL,
            autonomousSearchKey=_autonomousSearchKey,
            autonomousFetchURL=_autonomousFetchURL,
            autonomousFetchKey=_autonomousFetchKey;
@dynamic accumulatedThinking;

// v261122-1: 深度思考总闸 _requestThinkingAllowed 定义在头文件 ivar block
// （见 NetworkService.h）。在构造请求体时按 thinkingEnabled 计算并固化，
// SSE/Anthropic/非流式三处解析统一据此决定是否采纳 reasoning。这样即使
// provider / 中转无视请求里的 thinking 参数仍回吐 reasoning_content，
// 关闭开关后也不会再显示"深度思考中"。工具多轮复用同一 service 时保持不变。

- (NSUInteger)streamGeneration { return _streamGeneration; }

- (id)init
{
    if (self = [super init]) {
        _rawBuffer   = [[NSMutableData alloc] init];
        _accumulated = [[NSMutableString alloc] init];
        _thinkingAccumulated = [[NSMutableString alloc] init];
        _toolCallAccumulators = [[NSMutableArray alloc] init];
        _pendingToolMessages = [[NSMutableArray alloc] init];
        _maxToolTurns = 8;  // hard cap — don't let AI loop forever
        _requestThinkingAllowed = YES;  // v261122-1
    }
    return self;
}

- (BOOL)streamChatWithUseTransit:(BOOL)useTransit
                       transitURL:(NSString *)transitURL
                         baseURL:(NSString *)baseURL
                         provider:(NSString *)provider
                          apiKey:(NSString *)apiKey
                           model:(NSString *)model
                     temperature:(CGFloat)temperature
                        messages:(NSArray *)messages
                  conversationID:(NSString *)conversationID
{
    // Backwards-compatible entry point. Web-search tools disabled
    // (legacy callers don't expect tool_calls).
    return [self streamChatWithUseTransit:useTransit
                               transitURL:transitURL
                                 baseURL:baseURL
                                 provider:provider
                                  apiKey:apiKey
                                   model:model
                             temperature:temperature
                                messages:messages
                          conversationID:conversationID
                            enableWebSearchTools:NO
                                  tavilyKey:@""
                            tavilyMaxResults:0];
}

// New entry point — when enableWebSearchTools=YES, the request body
// includes the `tools` array and tool_choice="auto". AI can decide
// to call tavily_search any number of times.
- (BOOL)streamChatWithUseTransit:(BOOL)useTransit
                       transitURL:(NSString *)transitURL
                         baseURL:(NSString *)baseURL
                         provider:(NSString *)provider
                          apiKey:(NSString *)apiKey
                           model:(NSString *)model
                     temperature:(CGFloat)temperature
                        messages:(NSArray *)messages
                  conversationID:(NSString *)conversationID
            enableWebSearchTools:(BOOL)enableTools
                      tavilyKey:(NSString *)tavilyKey
                tavilyMaxResults:(NSInteger)tavilyMaxResults
{
    // v261122-3: 新用户消息 —— 递增流代次，作废旧流的所有后台工具回调。
    _streamGeneration++;
    // v261205: 记录在途连接代次，供终止回调比对（防旧流迟到回调串台）。
    _connectionGeneration = _streamGeneration;

    // Save context for multi-turn tool use.
    self.useTransit = useTransit;
    self.transitURL = transitURL;
    // v261025-3: normalize — an empty transit URL means the default relay;
    // materialize it so the TLS fallback in didFailWithError: can reason
    // about the scheme (and flip it to http when iOS 6 can't handshake).
    if (!self.transitURL || self.transitURL.length == 0) {
        self.transitURL = @"https://ai-transit.awa.lat";
    }
    self.baseURL = baseURL;
    self.provider = provider;
    self.apiKey = apiKey;
    self.model = model;
    self.temperature = temperature;
    self.enableWebSearchTools = enableTools;
    self.tavilyKey = tavilyKey;
    self.tavilyMaxResults = tavilyMaxResults;
    self.lastTavilyImageURLs = nil;
    // baseMessages is the immutable starting point — we'll append tool
    // role messages as we go.
    self.baseMessages = [NSMutableArray arrayWithArray:messages];

    // Reset per-stream state.
    self.conversationID = conversationID;
    // v261025-3: each NEW user message gets a fresh TLS-fallback attempt
    // (the flag only guards against a loop WITHIN one stream).
    self.httpFallbackTried = NO;
    // v261025-13 bugfix: toolCallRelaunch must also be reset here —
    // if a previous tool-call relaunch failed early (e.g. invalid URL
    // returned NO before reaching the reset at line 386), the flag
    // would stay YES and the next user message would skip the
    // _accumulated clear → stale text from previous turn carried over.
    self.toolCallRelaunch = NO;
    // v261102-1: the autonomous flags + URLs are set externally by
    // ChatViewController right before calling streamChat... — DO NOT
    // reset them here (would clobber the per-provider config the caller
    // just installed). They survive across the multi-turn tool-call loop
    // within one user message, which is what we want.
    [_accumulated setString:@""];
    [_thinkingAccumulated setString:@""];
    [_toolCallAccumulators removeAllObjects];
    [_pendingToolMessages removeAllObjects];
    self.toolCallPending = NO;
    self.toolCallTurn = 0;

    return [self _launchStreamWithMessages:self.baseMessages];
}

- (BOOL)_launchStreamWithMessages:(NSArray *)messages
{
    // v261025-8: provider → API format. Anthropic speaks its own
    // /v1/messages protocol (different endpoint, different auth headers,
    // different SSE event shapes); every other provider (智谱 / DeepSeek /
    // Kimi / OpenAI / Ollama / custom OpenAI-compat endpoints) uses the
    // OpenAI /v1/chat/completions format below.
    BOOL anthropic = [SettingsViewController providerUsesAnthropicFormat:self.provider];

    // v261103-2: chat ALWAYS goes direct to the provider's baseURL.
    // The transit server is no longer used for chat (user testing showed
    // iOS 6 TLS reaches providers directly, and transit caused more errors
    // than it solved). The transitURL property is kept only for image gen
    // (which may use it as an optional geo-proxy).
    NSString *base = self.baseURL;
    if (!base || base.length == 0) {
        base = anthropic ? @"https://api.anthropic.com" : @"https://api.openai.com";
    }
    NSString *endpoint = [base stringByTrimmingCharactersInSet:
                          [NSCharacterSet characterSetWithCharactersInString:@"/"]];
    if (anthropic) {
        // Anthropic Messages API: {base}/v1/messages (or {base}/messages
        // when the user's baseURL already ends with /v1).
        if ([endpoint hasSuffix:@"/v1"] || [endpoint hasSuffix:@"/v1/"]) {
            endpoint = [endpoint stringByAppendingPathComponent:@"messages"];
        } else {
            endpoint = [endpoint stringByAppendingPathComponent:@"v1/messages"];
        }
    } else {
        if ([endpoint hasSuffix:@"/v1"] || [endpoint hasSuffix:@"/v1/"]) {
            endpoint = [endpoint stringByAppendingPathComponent:@"chat/completions"];
        } else {
            endpoint = [endpoint stringByAppendingPathComponent:@"v1/chat/completions"];
        }
    }

    NSURL *url = [NSURL URLWithString:endpoint];
    if (!url) {
        if ([_delegate respondsToSelector:@selector(networkService:didFailForConversationID:error:)]) {
            NSError *err = [NSError errorWithDomain:@"iOS6AIChat"
                                              code:400
                                          userInfo:@{NSLocalizedDescriptionKey: @"无效的 BaseURL"}];
            [_delegate networkService:self didFailForConversationID:_conversationID error:err];
        }
        return NO;
    }

    // Read the streaming preference ONCE (shared by both formats).
    BOOL doStream = YES;
    if ([[NSUserDefaults standardUserDefaults] objectForKey:@"streamingOutput"]) {
        doStream = [[NSUserDefaults standardUserDefaults] boolForKey:@"streamingOutput"];
    }
    // v261025-8: stream:false would leave the OpenAI parser with nothing
    // (it only understands SSE "data:" lines) and Anthropic returns plain
    // JSON too — connectionDidFinishLoading now has a non-stream JSON
    // fallback for both shapes. Anthropic additionally REQUIRES stream:true
    // for our SSE path, but the fallback covers stream:false as well.

    NSData *bodyData = nil;
    if (anthropic) {
        bodyData = [self _buildAnthropicRequestBody:messages stream:doStream];
    } else {
        bodyData = [self _buildOpenAIRequestBody:messages stream:doStream];
    }
    if (!bodyData) {
        if ([_delegate respondsToSelector:@selector(networkService:didFailForConversationID:error:)]) {
            NSError *err = [NSError errorWithDomain:@"iOS6AIChat"
                                              code:500
                                          userInfo:@{NSLocalizedDescriptionKey: @"请求体序列化失败"}];
            [_delegate networkService:self didFailForConversationID:_conversationID error:err];
        }
        return NO;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                          cachePolicy:NSURLRequestReloadIgnoringCacheData
                                                      timeoutInterval:240.0];
    [req setHTTPMethod:@"POST"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"text/event-stream" forHTTPHeaderField:@"Accept"];
    // v261103-18: revert Connection: close. v261103-15 加的 Connection: close
    // 基于 DeepSeek "死连接" 假说，但该假说未被证实。更糟的是: iOS 6 无视
    // Connection: close (DeepSeek 自己说的)，加了可能让每次请求后关闭连接，
    // 下次请求要新建 TLS 握手。大请求新建 TLS 时更容易失败 — 这可能就是
    // 大请求失败率高的部分原因。revert 后连接复用，小请求建立的 TLS
    // 连接可能被大请求复用，绕过新建握手的失败。
    // v261103-15: timeout bumped 120s→240s. iOS 6 changed the default
    // timeout for HTTPBody-bearing requests from 240s (pre-iOS6) to 60s.
    // 120s was sometimes too short for large image uploads combined
    // with slow mobile networks; 240s restores the historical behavior
    // and gives the adaptive re-compression + retry path time to work.
    if (self.apiKey.length > 0) {
        [req setValue:[NSString stringWithFormat:@"Bearer %@", self.apiKey]
        forHTTPHeaderField:@"Authorization"];
    }
    if (anthropic) {
        // Anthropic auth headers. x-api-key is the canonical one; the
        // Bearer Authorization above is ALSO accepted by Anthropic and is
        // the only one the current transit forwards — send both.
        // (Transit ≥ v261025-8 additionally forwards x-api-key +
        // anthropic-version; until it is redeployed, some strict
        // deployments may require the update.)
        if (self.apiKey.length > 0) {
            [req setValue:self.apiKey forHTTPHeaderField:@"x-api-key"];
        }
        [req setValue:@"2023-06-01" forHTTPHeaderField:@"anthropic-version"];
    }
    // v261103-2: removed X-Target-URL header — chat no longer goes through
    // a transit proxy. The request goes directly to the provider's endpoint.
    // v261103-19: revert setHTTPBodyStream → setHTTPBody。setHTTPBodyStream
    // 在 iOS 6 上是"假流式"(先读全到内存)，没突破 130KB 限制，反而引入 -1021
    // (stream 耗尽后无法重试)。用 setHTTPBody (NSData 可重放)。
    // iOS 7+ 改用 NSURLSession (无 body 限制)，iOS 6 fallback 到这里。
    [req setHTTPBody:bodyData];

    // Reset accumulators for this turn.
    // v261025-13: segmented thinking — when re-launching after a tool
    // call (toolCallRelaunch=YES), DON'T clear _accumulated (it holds
    // the pre-tool-call text + tool markers that should stay visible).
    // Only clear tool call accumulators (new turn may emit new calls).
    if (!self.toolCallRelaunch) {
        [_accumulated setString:@""];
    }
    [_toolCallAccumulators removeAllObjects];
    self.toolCallPending = NO;
    self.toolCallRelaunch = NO;

    // Cancel any in-flight connection before starting a new one — otherwise
    // both connections will dispatch into the same accumulators / delegate,
    // corrupting state. This was audit finding #8.
    [_connection cancel];
    // v261103-19: 也取消 NSURLSession task (iOS 7+)
    if (_dataTask) { [_dataTask cancel]; }
    // v261103-20: 取消 CFNetwork stream (iOS 6)
    [self _cleanupCFStream];

    self.streamStartTs = [NSDate timeIntervalSinceReferenceDate];
    // v261126-3: 新请求重置流式回调节流时间戳。
    self.lastChunkEmitTs = 0;
    self.lastThinkEmitTs = 0;
    self.finishCallbackDelivered = NO;
    self.completingStreamNow = NO;
    self.streamSawTerminalMarker = NO;
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"NET → POST %@ | provider=%@ model=%@ stream=%d format=%@ msgs=%lu bytes=%lu",
        url.absoluteString ?: @"?",
        self.useTransit ? (self.provider ?: @"?") : @"(direct)",
        (self.model ?: @"(server-default)"),
        (int)doStream,
        anthropic ? @"anthropic" : @"openai",
        (unsigned long)[messages count], (unsigned long)[bodyData length]]];

    // v261103-25: mbedTLS 作为首选传输（自带 TLS 1.2 栈，绕过 iOS 6 SecureTransport）。
    // CFNetwork 的 CFHTTPMessageSetHeaderField dlsym 失败（dlopen 也找不到），
    // NSURLSession 创建失败，NSURLConnection 有 130KB body bug。
    // mbedTLS 自带 TLS 栈，不依赖系统，无 body 限制，全版本可用。
    NSDictionary *allHeaders = [req allHTTPHeaderFields];
    NSString *httpMethod = [req HTTPMethod] ?: @"POST";
    // v261122-3: 建新 client 前先取消旧的 —— 旧代码只 cancel _connection/
    // _dataTask/CFStream，漏掉 mbedTLS。旧 client 因 NSThread↔self 强引用环
    // 存活到自身请求结束，socket/线程泄漏，且 stop 再也触达不到它。
    if (_mbedtlsClient) {
        _mbedtlsClient.delegate = nil;
        [_mbedtlsClient cancel];
        self.mbedtlsClient = nil;
    }
    [_rawBuffer setData:nil];
    self.mbedtlsClient = [[[MbedTLSHTTPClient alloc] init] autorelease];
    self.mbedtlsClient.delegate = self;
    [self.mbedtlsClient startRequest:url method:httpMethod headers:allHeaders body:bodyData];
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"NET → (mbedTLS) body=%luB", (unsigned long)[bodyData length]]];
    return YES;
}

#pragma mark - Request body builders (v261025-8)

// OpenAI-compatible body: {model, messages, stream, temperature,
// [thinking], [tools]}. Message content uses the array form when images
// are attached (multi-modal vision).

- (NSData *)_buildOpenAIRequestBody:(NSArray *)messages stream:(BOOL)doStream
{
    // Build the messages payload in OpenAI format.
    // messages array may contain Message objects (user/system/assistant)
    // OR NSDictionary objects (raw tool_calls assistant message and
    // tool role results from multi-turn tool use). We must handle both
    // — blindly calling isUser on an NSDictionary crashes (unrecognized
    // selector). This was bug1: search crashed during "正在执行搜索".
    NSMutableArray *msgs = [NSMutableArray arrayWithCapacity:[messages count]];
    for (id obj in messages) {
        if ([obj isKindOfClass:[Message class]]) {
            Message *m = (Message *)obj;
            NSString *role = m.isUser      ? @"user" :
                             m.isAssistant ? @"assistant" :
                                             @"system";
            // Multi-modal: if message has images, send array content format.
            if (m.images && [m.images count] > 0) {
                NSMutableArray *content = [NSMutableArray array];
                if (m.content && m.content.length > 0) {
                    [content addObject:@{@"type": @"text", @"text": m.content}];
                }
                for (NSString *dataUrl in m.images) {
                    [content addObject:@{@"type": @"image_url", @"image_url": @{@"url": dataUrl}}];
                }
                [msgs addObject:@{@"role": role, @"content": content}];
            } else {
                [msgs addObject:@{@"role": role, @"content": m.content ?: @""}];
            }
        } else if ([obj isKindOfClass:[NSDictionary class]]) {
            // Raw JSON message (assistant tool_calls or tool role).
            // Pass through unchanged.
            [msgs addObject:obj];
        }
    }

    // v261103-20: 历史瘦身已移除 — CFNetwork (iOS 6) 和 NSURLSession (iOS 7+)
    // 都无 body 限制，不需要瘦身。恢复无代价（图片原样发 + 历史完整保留）。
    // 如果 CFNetwork 创建失败 fallback 到 NSURLConnection，现有 -1200 剥离图片
    // 重试兜底（极少触发）。

    // v261122-1: 深度思考开关是唯一真源 —— 直接等于用户开关状态。
    // 旧逻辑额外叠加 "modelSupportsThinking"（默认 ON），但那个 key 根本没有
    // 设置页入口，而不同页面又用 boolForKey 默认 NO 显示，导致行为与 UI 不一致。
    // 仅当显式写成 NO 时才作为"该模型不支持思考"的强制关闭覆盖。
    BOOL doThink = self.thinkingEnabled;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (doThink && [ud objectForKey:@"modelSupportsThinking"] &&
        ![ud boolForKey:@"modelSupportsThinking"]) {
        doThink = NO;
    }
    // 固化到总闸，供 SSE/Anthropic/非流式三处解析统一判定。
    _requestThinkingAllowed = doThink;

    // "Use transit server's model" feature: when ON, omit the `model`
    // field from the request body — the transit server substitutes its
    // own configured default. When OFF (default), send the user-selected
    // model field. Only meaningful when useTransit=YES.
    BOOL useServerModel = NO;
    if (self.useTransit && [[NSUserDefaults standardUserDefaults] objectForKey:@"useServerModel"]) {
        useServerModel = [[NSUserDefaults standardUserDefaults] boolForKey:@"useServerModel"];
    }

    NSMutableDictionary *body = [NSMutableDictionary dictionaryWithDictionary:@{
        @"messages":    msgs,
        @"stream":      @(doStream),
        @"temperature": [NSNumber numberWithFloat:(float)self.temperature]
    }];
    if (!useServerModel) {
        // Send the user-selected model.
        [body setObject:self.model ?: @"gpt-3.5-turbo" forKey:@"model"];
    }
    // useServerModel=YES → omit `model`; transit server will fill it in.
    // v261102-1: 思考挡位重写。用户报告"思考开关关闭仍被强制思考"。
    // 根因：旧逻辑只在 doThink=YES 且 provider=zhipu 时挂 thinking 参数，
    // 其他情况一律不发——但 DeepSeek-Reasoner / GPT-5 / GLM-5.x 等
    // 默认开启思考的模型，没有显式 "disabled" 时仍会输出 reasoning_content。
    // 修复：按各供应商规范显式开关思考。
    //   - zhipu / deepseek (openai-compat): 顶层 "thinking":{"type":"enabled"|"disabled"}
    //       (deepseek-flash 支持 thinking.type; deepseek-reasoner 不支持 disabled
    //        但仍接受 enabled 字段)
    //   - openai (gpt-5+ reasoning models): 顶层 "reasoning_effort":"low"|"medium"|"high"
    //       (gpt-5 系列才接受此字段; gpt-3.5/gpt-4o 会忽略，无副作用)
    //   - 其他 (kimi/ollama/custom): 不发 (无原生控制; 关闭时只能靠模型本身默认)
    // 参考:
    //   https://api-docs.deepseek.com/zh-cn/guides/thinking_mode
    //   https://docs.bigmodel.cn/cn/guide/capabilities/thinking
    //   https://platform.openai.com/docs/guides/reasoning
    if (doThink) {
        if ([self.provider isEqualToString:ProviderIDZhipu] ||
            [self.provider isEqualToString:ProviderIDDeepSeek] ||
            [self.provider isEqualToString:ProviderIDKimi]) {
            [body setObject:@{@"type": @"enabled"} forKey:@"thinking"];
        } else if ([self.provider isEqualToString:ProviderIDOpenAI]) {
            [body setObject:@"high" forKey:@"reasoning_effort"];
        }
    } else {
        // v261122-1: 关闭思考时必须"显式禁用"，不能只靠省略字段 ——
        // DeepSeek-Reasoner / GLM-4.5+ / Kimi 等默认开思考的模型，省略字段
        // 仍会输出 reasoning_content。按各供应商规范发 disabled。
        if ([self.provider isEqualToString:ProviderIDZhipu] ||
            [self.provider isEqualToString:ProviderIDDeepSeek] ||
            [self.provider isEqualToString:ProviderIDKimi]) {
            [body setObject:@{@"type": @"disabled"} forKey:@"thinking"];
        }
        // v261122-1: OpenAI 分支不再发送 reasoning_effort:"minimal" —— minimal
        // 只是"最低推理量"而非关闭，gpt-5/o 系列照样思考。彻底省略该字段；
        // 真正的兜底在解析层（_requestThinkingAllowed），即使服务端仍回吐
        // reasoning 也不会显示。
        // 注：非推理模型(gpt-4o 等)本就不产生 reasoning，省略字段无副作用。
    }

    // Tools array — shared with Anthropic via -_buildToolsArray.
    // v261223-2: omit tool declarations once the tool-turn budget is used up
    // so the follow-up request can only produce a text answer (prevents the
    // classic "reached max tool turns → model still emits tool_calls → empty
    // reply / unanswered tool_calls 400" bug).
    if ([self _shouldDeclareToolsForCurrentRequest]) {
        NSArray *toolsArray = [self _buildToolsArray];
        if ([toolsArray count] > 0) {
            [body setObject:toolsArray forKey:@"tools"];
            [body setObject:@"auto" forKey:@"tool_choice"];
        }
    }

    NSError *jsonErr = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body
                                                       options:0
                                                         error:&jsonErr];
    if (jsonErr || !bodyData) return nil;
    return bodyData;
}

// v261223-2: 「分段推理」不再作为工具总闸，而是工具循环轮次上限：
//   ON  = 多轮 agent（最多 _maxToolTurns，默认 8 轮）
//   OFF = 单轮工具模式（仍允许已开启的 GPS/看图/搜索等工具执行 1 轮，随后直接作答）
// 未显式设置时与 ComposerView 一致默认 YES。
- (NSInteger)_effectiveMaxToolTurns
{
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    BOOL seg = [ud objectForKey:@"composer.segmentedReasoning"]
        ? [ud boolForKey:@"composer.segmentedReasoning"] : YES;
    if (!seg) return 1;
    return _maxToolTurns > 0 ? _maxToolTurns : 8;
}

- (BOOL)_shouldDeclareToolsForCurrentRequest
{
    return _toolCallTurn < [self _effectiveMaxToolTurns];
}

// v261223-1: Shared tool declarations (OpenAI function format). Anthropic
// converts each entry's {name, description, parameters} into input_schema.
// Individual tool switches (GPS / 自主视觉 / 时间 / 设备信息 / 生图 / 搜索)
// gate each declaration independently of 「分段推理」.
- (NSArray *)_buildToolsArray
{
    NSMutableArray *toolsArray = [NSMutableArray array];

    BOOL timeToolOn = YES;
    if ([[NSUserDefaults standardUserDefaults] objectForKey:SettingsKeyEnableTimeTool]) {
        timeToolOn = [[NSUserDefaults standardUserDefaults] boolForKey:SettingsKeyEnableTimeTool];
    }
    BOOL deviceInfoToolOn = YES;
    if ([[NSUserDefaults standardUserDefaults] objectForKey:SettingsKeyEnableDeviceInfoTool]) {
        deviceInfoToolOn = [[NSUserDefaults standardUserDefaults] boolForKey:SettingsKeyEnableDeviceInfoTool];
    }
    BOOL imageGenFeatureOn = YES;
    if ([[NSUserDefaults standardUserDefaults] objectForKey:SettingsKeyImageGenFeatureEnabled]) {
        imageGenFeatureOn = [[NSUserDefaults standardUserDefaults] boolForKey:SettingsKeyImageGenFeatureEnabled];
    }

    if (timeToolOn) {
        [toolsArray addObject:@{
            @"type": @"function",
            @"function": @{
                @"name": @"get_current_time",
                @"description": @"Get the current date, time, timezone, and day of week on the user's device. Use this when the user asks about the current time, today's date, what day it is, or any time-sensitive query.",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{},
                    @"required": @[]
                }
            }
        }];
    }

    if (deviceInfoToolOn) {
        [toolsArray addObject:@{
            @"type": @"function",
            @"function": @{
                @"name": @"get_device_info",
                @"description": @"Get information about the user's device: hardware model identifier (e.g. iPhone4,1), iOS version, battery level, screen size, language. Use this when the user asks about their device or for debugging.",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{},
                    @"required": @[]
                }
            }
        }];
    }

    if (imageGenFeatureOn) {
        [toolsArray addObject:@{
            @"type": @"function",
            @"function": @{
                @"name": @"generate_image",
                @"description": @"Generate an image based on a text description. Use this when the user asks to draw, paint, create, generate, or make an image/picture/illustration. The generated image is saved to disk and displayed in the chat automatically, and a copy is also given back to you so you can view it yourself.",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{
                        @"prompt": @{
                            @"type": @"string",
                            @"description": @"The image description. Be specific and descriptive for best results. English prompts usually work better."
                        },
                        @"size": @{
                            @"type": @"string",
                            @"description": @"Image size. Options: '256x256', '512x512', '1024x1024' (default). Some providers also support '1792x1024' or '1024x1792'.",
                            @"default": @"1024x1024"
                        }
                    },
                    @"required": @[@"prompt"]
                }
            }
        }];
    }

    if (self.autonomousWebSearch) {
        [toolsArray addObject:@{
            @"type": @"function",
            @"function": @{
                @"name": @"web_search",
                @"description": @"Search the web for current information using the model provider's built-in web search. Use this when the user asks about recent events, current prices, latest news, or anything you don't already know. Each call returns titles, URLs, and content snippets. Cite URLs in your answer.",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{
                        @"query": @{
                            @"type": @"string",
                            @"description": @"The search query (in English or Chinese as appropriate). Keep concise."
                        }
                    },
                    @"required": @[@"query"]
                }
            }
        }];
    }

    // v261223-1: fetch_url is ALWAYS declared in agent mode — it uses the
    // provider's native URL reader when autonomousURLRead is enabled and
    // falls back to a local HTTP fetch (title + text + page image URLs).
    [toolsArray addObject:@{
        @"type": @"function",
        @"function": @{
            @"name": @"fetch_url",
            @"description": @"Fetch a web page URL and return its title, main text content, and a list of image URLs found on the page. Use this when the user shares a link, asks about a specific web page, or wants images from a website (then call get_image with an image URL to view it).",
            @"parameters": @{
                @"type": @"object",
                @"properties": @{
                    @"url": @{
                        @"type": @"string",
                        @"description": @"The full URL to fetch (including http:// or https://)."
                    }
                },
                @"required": @[@"url"]
            }
        }
    }];

    if (self.enableWebSearchTools && !self.autonomousWebSearch
        && self.tavilyKey.length > 0) {
        [toolsArray addObject:@{
            @"type": @"function",
            @"function": @{
                @"name": @"tavily_search",
                @"description": @"Search the web for current information. Use this when the user asks about recent events, current prices, latest news, or anything you don't already know. Returns titles, URLs, content snippets, and related image URLs (viewable with get_image). Cite URLs in your answer.",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{
                        @"query": @{
                            @"type": @"string",
                            @"description": @"The search query (in English or Chinese as appropriate)."
                        }
                    },
                    @"required": @[@"query"]
                }
            }
        }];
    }

    // Tool 5 — get_location (默认关闭). GPS (CoreLocation) + IP fallback.
    BOOL locationToolOn = NO;
    if ([[NSUserDefaults standardUserDefaults] objectForKey:SettingsKeyEnableLocationTool]) {
        locationToolOn = [[NSUserDefaults standardUserDefaults] boolForKey:SettingsKeyEnableLocationTool];
    }
    if (locationToolOn) {
        [toolsArray addObject:@{
            @"type": @"function",
            @"function": @{
                @"name": @"get_location",
                @"description": @"Get the user's current geographic location: latitude, longitude, altitude (meters above sea level when GPS is available), horizontal/vertical accuracy, speed, and reverse-geocoded address (city, region, country, postal code). Falls back to city-level IP geolocation if GPS is unavailable. Use this for weather, nearby places, local info, or where-am-I questions.",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{
                        @"accuracy": @{
                            @"type": @"string",
                            @"description": @"'high' (default) tries GPS first with IP fallback; 'city' is accepted for compatibility.",
                            @"default": @"high"
                        }
                    },
                    @"required": @[]
                }
            }
        }];
    }

    // Tool 6 — get_image (自主视觉, default ON, user can turn off in Settings).
    BOOL visionToolOn = YES;
    if ([[NSUserDefaults standardUserDefaults] objectForKey:SettingsKeyEnableVisionTool]) {
        visionToolOn = [[NSUserDefaults standardUserDefaults] boolForKey:SettingsKeyEnableVisionTool];
    }
    if (visionToolOn) {
        [toolsArray addObject:@{
            @"type": @"function",
            @"function": @{
                @"name": @"get_image",
                @"description": @"See an image with your own vision capability. Provide ONE of: (1) 'url' — an http(s) image URL (e.g. from fetch_url's Page images list, tavily_search image URLs, or user text); (2) source='recent_generated' — an image generated earlier in this conversation (index 1 = newest, 2 = second newest, etc); (3) source='user_images' — an image the user sent earlier (index 1 = newest). The image is attached right after the tool results so you can actually see and analyze it.",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{
                        @"url": @{
                            @"type": @"string",
                            @"description": @"Full http:// or https:// URL of the image to view (or a data:image/... URL)."
                        },
                        @"source": @{
                            @"type": @"string",
                            @"enum": @[@"recent_generated", @"user_images"],
                            @"description": @"Use 'recent_generated' to view images generated in this chat, or 'user_images' to view images sent by the user. Omit when passing 'url'."
                        },
                        @"index": @{
                            @"type": @"integer",
                            @"description": @"1-based position when using 'source' (1 = most recent, default 1).",
                            @"default": @1
                        }
                    },
                    @"required": @[]
                }
            }
        }];
    }

    return toolsArray;
}

// v261025-8: Anthropic Messages API body.
// v261223-1: full tool-use support — declares tools (input_schema), converts
// assistant tool_calls → tool_use blocks, role:"tool" → user tool_result
// blocks, OpenAI image_url blocks → Anthropic base64 image blocks, and
// merges adjacent same-role messages (Anthropic requires alternating roles).
- (NSData *)_buildAnthropicRequestBody:(NSArray *)messages stream:(BOOL)doStream
{
    NSMutableString *systemText = [NSMutableString string];
    NSMutableArray *msgs = [NSMutableArray arrayWithCapacity:[messages count]];

    for (id obj in messages) {
        NSString *role = nil;
        NSMutableArray *content = [NSMutableArray array];

        if ([obj isKindOfClass:[Message class]]) {
            Message *m = (Message *)obj;
            if (m.role == MessageRoleSystem) {
                if (m.content.length > 0) {
                    if (systemText.length > 0) [systemText appendString:@"\n\n"];
                    [systemText appendString:m.content];
                }
                continue;
            }
            role = m.isUser ? @"user" : @"assistant";
            if (m.content && m.content.length > 0) {
                [content addObject:@{@"type": @"text", @"text": m.content}];
            }
            for (NSString *dataUrl in (m.images ?: @[])) {
                NSDictionary *ib = AIAnthropicImageBlockFromDataURL(dataUrl);
                if (ib) [content addObject:ib];
            }
        } else if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *d = (NSDictionary *)obj;
            id roleObj = [d objectForKey:@"role"];
            NSString *rawRole = [roleObj isKindOfClass:[NSString class]] ? roleObj : nil;
            if ([rawRole isEqualToString:@"system"]) {
                id sc = [d objectForKey:@"content"];
                if ([sc isKindOfClass:[NSString class]] && [(NSString *)sc length] > 0) {
                    if (systemText.length > 0) [systemText appendString:@"\n\n"];
                    [systemText appendString:sc];
                }
                continue;
            }

            if ([rawRole isEqualToString:@"tool"]) {
                id tid = [d objectForKey:@"tool_call_id"];
                NSString *toolUseId = [tid isKindOfClass:[NSString class]] ? tid : @"";
                id tc = [d objectForKey:@"content"];
                NSString *tcText = nil;
                if ([tc isKindOfClass:[NSString class]]) {
                    tcText = tc;
                } else if (tc && tc != [NSNull null]) {
                    NSData *cd = [NSJSONSerialization dataWithJSONObject:tc options:0 error:NULL];
                    if (cd) tcText = [[[NSString alloc] initWithData:cd encoding:NSUTF8StringEncoding] autorelease];
                }
                if (tcText.length == 0) tcText = @"(no content)";
                role = @"user";
                [content addObject:@{
                    @"type": @"tool_result",
                    @"tool_use_id": toolUseId,
                    @"content": tcText
                }];
            } else if ([rawRole isEqualToString:@"assistant"]) {
                role = @"assistant";
                id ac = [d objectForKey:@"content"];
                if ([ac isKindOfClass:[NSString class]] && [(NSString *)ac length] > 0) {
                    [content addObject:@{@"type": @"text", @"text": ac}];
                } else if ([ac isKindOfClass:[NSArray class]]) {
                    for (id blk in (NSArray *)ac) {
                        if ([blk isKindOfClass:[NSDictionary class]] &&
                            [[(NSDictionary *)blk objectForKey:@"type"] isKindOfClass:[NSString class]] &&
                            [[(NSDictionary *)blk objectForKey:@"type"] isEqualToString:@"text"]) {
                            id bt = [(NSDictionary *)blk objectForKey:@"text"];
                            if ([bt isKindOfClass:[NSString class]] && [(NSString *)bt length] > 0) {
                                [content addObject:@{@"type": @"text", @"text": bt}];
                            }
                        }
                    }
                }
                id tcs = [d objectForKey:@"tool_calls"];
                if ([tcs isKindOfClass:[NSArray class]]) {
                    for (id tcObj in (NSArray *)tcs) {
                        if (![tcObj isKindOfClass:[NSDictionary class]]) continue;
                        NSDictionary *tc = (NSDictionary *)tcObj;
                        id cid = [tc objectForKey:@"id"];
                        NSDictionary *fn = [tc objectForKey:@"function"];
                        if (![fn isKindOfClass:[NSDictionary class]]) continue;
                        id fnName = [(NSDictionary *)fn objectForKey:@"name"];
                        id fnArgs = [(NSDictionary *)fn objectForKey:@"arguments"];
                        if (![fnName isKindOfClass:[NSString class]]) continue;
                        NSDictionary *inputDict = @{};
                        if ([fnArgs isKindOfClass:[NSString class]] && [(NSString *)fnArgs length] > 0) {
                            NSData *ad = [(NSString *)fnArgs dataUsingEncoding:NSUTF8StringEncoding];
                            NSDictionary *parsed = _JSONObjectOrNil(ad);
                            if (parsed) inputDict = parsed;
                        }
                        NSString *callID = ([cid isKindOfClass:[NSString class]] && [(NSString *)cid length] > 0)
                            ? cid : [NSString stringWithFormat:@"toolu_%lu", (unsigned long)[content count]];
                        [content addObject:@{
                            @"type": @"tool_use",
                            @"id": callID,
                            @"name": fnName,
                            @"input": inputDict
                        }];
                    }
                }
            } else if ([rawRole isEqualToString:@"user"]) {
                role = @"user";
                id uc = [d objectForKey:@"content"];
                if ([uc isKindOfClass:[NSString class]]) {
                    if ([(NSString *)uc length] > 0) [content addObject:@{@"type": @"text", @"text": uc}];
                } else if ([uc isKindOfClass:[NSArray class]]) {
                    for (id blk in (NSArray *)uc) {
                        if (![blk isKindOfClass:[NSDictionary class]]) continue;
                        NSDictionary *b = (NSDictionary *)blk;
                        id bt = [b objectForKey:@"type"];
                        if ([bt isEqualToString:@"text"]) {
                            id t = [b objectForKey:@"text"];
                            if ([t isKindOfClass:[NSString class]] && [(NSString *)t length] > 0) {
                                [content addObject:@{@"type": @"text", @"text": t}];
                            }
                        } else if ([bt isEqualToString:@"image_url"]) {
                            id iu = [b objectForKey:@"image_url"];
                            NSString *urlStr = nil;
                            if ([iu isKindOfClass:[NSDictionary class]]) {
                                id u2 = [(NSDictionary *)iu objectForKey:@"url"];
                                if ([u2 isKindOfClass:[NSString class]]) urlStr = u2;
                            } else if ([iu isKindOfClass:[NSString class]]) {
                                urlStr = iu;
                            }
                            NSDictionary *ib = AIAnthropicImageBlockFromDataURL(urlStr);
                            if (ib) [content addObject:ib];
                        } else if ([bt isEqualToString:@"image"]) {
                            if ([[b objectForKey:@"source"] isKindOfClass:[NSDictionary class]]) {
                                [content addObject:b];
                            }
                        }
                    }
                }
            }
        }

        if ([content count] == 0 || role.length == 0) continue;

        // Merge adjacent same-role messages (Anthropic requires alternating roles).
        if ([msgs count] > 0) {
            NSDictionary *last = [msgs lastObject];
            if ([[last objectForKey:@"role"] isEqualToString:role]) {
                NSMutableArray *merged = [NSMutableArray arrayWithArray:[last objectForKey:@"content"]];
                [merged addObjectsFromArray:content];
                [msgs replaceObjectAtIndex:[msgs count] - 1
                                withObject:@{@"role": role, @"content": merged}];
                continue;
            }
        }
        [msgs addObject:@{@"role": role, @"content": content}];
    }
    if ([msgs count] == 0) return nil;

    NSMutableDictionary *body = [NSMutableDictionary dictionaryWithDictionary:@{
        @"model":      self.model ?: @"claude-3-5-haiku-20241022",
        @"max_tokens": @4096,
        @"stream":     @(doStream),
        @"messages":   msgs
    }];

    // Convert shared OpenAI tool declarations to Anthropic schema.
    NSArray *openAITools = [self _shouldDeclareToolsForCurrentRequest] ? [self _buildToolsArray] : nil;
    BOOL hasAnthTools = NO;
    if ([openAITools count] > 0) {
        NSMutableArray *anthTools = [NSMutableArray arrayWithCapacity:[openAITools count]];
        for (NSDictionary *t in openAITools) {
            if (![t isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *fn = [t objectForKey:@"function"];
            if (![fn isKindOfClass:[NSDictionary class]]) continue;
            id name = [fn objectForKey:@"name"];
            if (![name isKindOfClass:[NSString class]]) continue;
            NSMutableDictionary *at = [NSMutableDictionary dictionary];
            [at setObject:name forKey:@"name"];
            id desc = [fn objectForKey:@"description"];
            if ([desc isKindOfClass:[NSString class]]) [at setObject:desc forKey:@"description"];
            id params = [fn objectForKey:@"parameters"];
            if ([params isKindOfClass:[NSDictionary class]]) {
                [at setObject:params forKey:@"input_schema"];
            } else {
                [at setObject:@{@"type": @"object", @"properties": @{}} forKey:@"input_schema"];
            }
            [anthTools addObject:at];
        }
        if ([anthTools count] > 0) {
            [body setObject:anthTools forKey:@"tools"];
            [body setObject:@{@"type": @"auto"} forKey:@"tool_choice"];
            hasAnthTools = YES;
        }
    }

    BOOL doThinkAnthropic = self.thinkingEnabled;
    // Anthropic requires signed thinking blocks to be echoed on every tool
    // turn; we don't persist signatures, so disable extended thinking when
    // tools are declared OR when echoing tool history on follow-up turns to
    // avoid hard 400 errors on tool use.
    if (hasAnthTools || _toolCallTurn > 0) doThinkAnthropic = NO;
    NSUserDefaults *udA = [NSUserDefaults standardUserDefaults];
    if (doThinkAnthropic && [udA objectForKey:@"modelSupportsThinking"] &&
        ![udA boolForKey:@"modelSupportsThinking"]) {
        doThinkAnthropic = NO;
    }
    _requestThinkingAllowed = doThinkAnthropic;
    CGFloat t = self.temperature;
    if (doThinkAnthropic) {
        t = 1.0f;
        NSInteger budget = 4096;
        if ([udA objectForKey:@"anthropicThinkingBudget"]) {
            NSInteger b = [udA integerForKey:@"anthropicThinkingBudget"];
            if (b >= 1024) budget = b;
        }
        if (doThinkAnthropic) {
            [body setObject:[NSNumber numberWithInteger:MAX(4096, budget + 4096)] forKey:@"max_tokens"];
            [body setObject:@{@"type": @"enabled", @"budget_tokens": @(budget)}
                     forKey:@"thinking"];
        }
    }
    if (t > 1.0f) t = 1.0f;
    [body setObject:[NSNumber numberWithFloat:(float)t] forKey:@"temperature"];
    if (systemText.length > 0) {
        [body setObject:[NSString stringWithString:systemText] forKey:@"system"];
    }

    NSError *jsonErr = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body
                                                       options:0
                                                         error:&jsonErr];
    if (jsonErr || !bodyData) return nil;
    return bodyData;
}

- (void)cancel
{
    // Nil-out the delegate first so any in-flight callbacks from the
    // dying connection don't dispatch into a freed VC (audit #2, #3).
    _delegate = nil;
    _streamGeneration++;  // v261122-3: 作废旧流的后台工具回调
    [_connection cancel];
    // v261103-21 bug fix: 也取消 NSURLSession (iOS 7+) 和 CFNetwork (iOS 6)
    [self _cancelAllTransports];
}

// v261103-21 bug fix: 统一取消所有三种传输方式。
// 之前 cancel/cancelStream/stopGenerating 只取消 _connection (NSURLConnection),
// 不取消 _dataTask (NSURLSession) / _cfReadStream (CFNetwork) →
// iOS 7+ session task 继续跑最多 240s, iOS 6 CFReadStream 继续在 runloop 上跑。
- (void)_cancelAllTransports
{
    if (_mbedtlsClient) {
        _mbedtlsClient.delegate = nil;
        [_mbedtlsClient cancel];
        self.mbedtlsClient = nil;
    }
    [_connection cancel];
    self.connection = nil;
    if (_dataTask) { [_dataTask cancel]; self.dataTask = nil; }
    if (_urlSession) { [_urlSession invalidateAndCancel]; self.urlSession = nil; }
    [self _cleanupCFStream];
    [_rawBuffer setData:nil];
}

// Centralized terminal failure: stop all transports, invalidate late callbacks
// (generation mismatch + nil client), and notify the delegate exactly once on main.
- (void)_abortStreamWithError:(NSError *)error
{
    if (![NSThread isMainThread]) {
        NSError *errCopy = [error copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _abortStreamWithError:errCopy];
        });
        [errCopy release];
        return;
    }
    NSString *convID = [_conversationID copy];
    _connectionGeneration = _streamGeneration;
    _streamGeneration++;
    [self _cancelAllTransports];
    [_toolCallAccumulators removeAllObjects];
    self.toolCallPending = NO;
    self.toolCallRelaunch = NO;
    self.streamSawTerminalMarker = NO;
    self.completingStreamNow = NO;
    self.finishCallbackDelivered = YES;

    NSError *err = error ?: [NSError errorWithDomain:@"iOS6AIChat" code:-1
                                        userInfo:@{NSLocalizedDescriptionKey: @"请求失败"}];
    if (convID.length > 0 &&
        [_delegate respondsToSelector:@selector(networkService:didFailForConversationID:error:)]) {
        [_delegate networkService:self didFailForConversationID:convID error:err];
    }
    if ([_conversationID isEqualToString:convID]) {
        self.conversationID = nil;
    }
    [convID release];
}

// v261025-1: cancel the stream, keep the delegate. Also mark the service
// as not-streaming so the connection's (already-scheduled) final
// callbacks are ignored: NSURLConnection may still deliver a final
// didFail/didFinish to this runloop turn even after -cancel, and we
// don't want a cancelled stream to fire didFinish into the NEW
// conversation's UI.
- (void)cancelStream
{
    _streamGeneration++;  // v261122-3: 切换会话时作废正在跑的工具回调
    [_connection cancel];
    self.connection = nil;
    [self _cancelAllTransports];  // v261103-21 bug fix
    [_rawBuffer setData:nil];
    self.conversationID = nil;   // invalidates all late callbacks (ID guards)
    [_accumulated setString:@""];
    [_thinkingAccumulated setString:@""];
    [_toolCallAccumulators removeAllObjects];
    self.toolCallPending = NO;
    self.streamSawTerminalMarker = NO;
    self.completingStreamNow = NO;
    self.finishCallbackDelivered = YES;
}

// v261025-3: Stop the in-flight stream but PRESERVE the accumulated text.
// Unlike cancelStream (which is used when switching conversations and
// clears all state so the next send starts clean), stopGenerating is
// triggered by the user tapping the "Stop" button mid-stream. The text
// the AI has produced so far should be KEPT as the assistant message —
// the user explicitly asked to stop, not to discard.
//
// Implementation:
//   1. Nil the connection so no more chunks arrive.
//   2. Capture accumulated text + thinking + conversation ID into locals
//      (we're about to clear them, but we still need to deliver them).
//   3. Reset all stream state (same as cancelStream minus the conversationID).
//   4. Manually fire didFinishForConversationID with the captured text,
//      so the delegate (ChatViewController) sees the normal completion path
//      and saves the partial message to disk + clears isStreaming.
//
// NOTE: This method MUST be called on the main thread. The delegate is
// __unsafe_unretained, so we cannot dispatch_async — the delegate could
// be released before the async block runs. Synchronous delivery on the
// caller's (main) thread is the only safe path.
- (void)stopGenerating
{
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopGenerating];
        });
        return;
    }
    // v261122-3: 递增代次 —— 即使此刻工具正在后台执行（无在途 transport），
    // 其完成回调回到主线程时也会因代次不符而放弃重启流，停止真正生效。
    _streamGeneration++;
    // v261103-21 bug fix: 检查所有三种传输方式，不只 _connection。
    // 之前 iOS 7+ (NSURLSession) / iOS 6 (CFNetwork) 路径 _connection 为 nil,
    // 用户点停止直接 return → 不取消流、composer 卡在 streaming 状态。
    // v261103-35 fix #2: 加 _mbedtlsClient 检查 — mbedTLS 是首选传输
    NSString *capturedConvID = [_conversationID retain];
    NSString *capturedText = [_accumulated copy];
    NSString *capturedThinking = [_thinkingAccumulated copy];

    // v261204-2-FIX5: 工具执行窗口内四种 transport 都为空 —— 旧代码在这里直接
    // return，不发 didFinish；VC 侧 compositor 的 isStreaming 只能靠 didFinish
    // 复位，而工具回调又因代次已废放弃重启流 → 发送按钮永久卡在"停止"。
    // 正解：无在途 transport 时也要同步投递 didFinish（带上已累积的部分文本），
    // 让 VC 解锁；代次已递增，工具回调自然作废。
    if (!_connection && !_dataTask && !_cfReadStream && !_mbedtlsClient) {
        self.streamSawTerminalMarker = NO;
        self.completingStreamNow = NO;
        self.finishCallbackDelivered = YES;
        [[Logger sharedLogger] info:@"NET ⊘ stop during tool window — delivering partial to unlock composer"];
        if ([_delegate respondsToSelector:@selector(networkService:didFinishForConversationID:fullText:)]) {
            [_delegate networkService:self
                  didFinishForConversationID:capturedConvID
                                  fullText:capturedText ?: @""];
        }
        self.conversationID = nil;
        [capturedConvID release];
        [capturedText release];
        [capturedThinking release];
        return;
    }

    [_connection cancel];
    self.connection = nil;
    [self _cancelAllTransports];  // v261103-21 bug fix: 取消 NSURLSession + CFNetwork
    [_rawBuffer setData:nil];
    self.toolCallPending = NO;
    [_toolCallAccumulators removeAllObjects];
    // NOTE: do NOT nil out _conversationID here — we still need it for
    // the didFinish delegate callback. Clear it AFTER delivery.
    [_accumulated setString:@""];
    [_thinkingAccumulated setString:@""];
    self.streamSawTerminalMarker = NO;
    self.completingStreamNow = NO;
    self.finishCallbackDelivered = YES;

    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"NET ⊘ user stopped — delivering %lu chars of partial text",
        (unsigned long)(capturedText.length)]];

    // Synchronous delivery on the caller's thread. Delegate is assign,
    // so we must not defer this to a queue (the delegate could be freed
    // before the block runs — its owning VC could be torn down).
    if ([_delegate respondsToSelector:@selector(networkService:didReceiveThinkingForConversationID:thinkingText:)] &&
        capturedThinking.length > 0) {
        [_delegate networkService:self
            didReceiveThinkingForConversationID:capturedConvID
                              thinkingText:capturedThinking];
    }
    if ([_delegate respondsToSelector:@selector(networkService:didFinishForConversationID:fullText:)]) {
        [_delegate networkService:self
              didFinishForConversationID:capturedConvID
                              fullText:capturedText ?: @""];
    }
    self.conversationID = nil;
    [capturedConvID release];
    [capturedText release];
    [capturedThinking release];
}

#pragma mark - NSURLConnectionDataDelegate

- (void)connection:(NSURLConnection *)connection didReceiveResponse:(NSURLResponse *)response
{
    [_rawBuffer setData:nil];
    self.httpStatus = 0;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        self.httpStatus = [(NSHTTPURLResponse *)response statusCode];
    }
    // v261025-1: RESPONSE log — first thing the server said.
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"NET ← HTTP %ld", (long)self.httpStatus]];
}

- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data
{
    // v261024-19: NO @try — nil-guards.
    if (!data) return;
    if (self.finishCallbackDelivered || !_rawBuffer) return;
    [_rawBuffer appendData:data];
    [self _parseBufferedChunks];
}

- (void)connectionDidFinishLoading:(NSURLConnection *)connection
{
    // v261205: 代次校验 —— stopGenerating/cancel/切会话后，旧连接的迟到
    // didFinish 必须丢弃，否则会用新流的半截文本提前 markMessageDone + 落盘。
    // stopGenerating 已同步投递 capturedText，丢弃重复回调是正确行为。
    if (_connectionGeneration != _streamGeneration) {
        [[Logger sharedLogger] info:@"NET ⊘ didFinish 丢弃（流代次已变）"];
        return;
    }
    if (self.finishCallbackDelivered || self.completingStreamNow) return;
    self.completingStreamNow = YES;
    [self _runStreamCompletionBody];
}

// 私有收尾主体：调用方须已置 completingStreamNow=YES 并校验代次。
// 供连接 EOF（connectionDidFinishLoading）与 [DONE]/message_stop 即时完成共用。
- (void)_runStreamCompletionBody
{
    NSTimeInterval dur = [NSDate timeIntervalSinceReferenceDate] - self.streamStartTs;
    // Non-2xx HTTP status → surface the REAL error instead of an empty
    // reply. Extract the upstream error message from the JSON body when
    // possible so the user sees WHY (404 route, 401 key, 502 upstream…).
    if (self.httpStatus != 0 && (self.httpStatus < 200 || self.httpStatus >= 300)) {
        NSString *bodyText = [[[NSString alloc] initWithData:_rawBuffer
                                                    encoding:NSUTF8StringEncoding] autorelease];
        NSString *detail = [self _extractErrorMessageFromBody:bodyText];
        if (detail.length == 0 && bodyText.length > 0) {
            detail = ([bodyText length] > 200) ? [bodyText substringToIndex:200] : bodyText;
        }
        NSString *msg = [NSString stringWithFormat:@"HTTP %d: %@",
                         (int)self.httpStatus,
                         detail.length > 0 ? detail : @"请求失败（中转或上游返回错误）"];
        [[Logger sharedLogger] error:[NSString stringWithFormat:
            @"NET ✗ HTTP %ld after %.1fs — %@", (long)self.httpStatus, dur,
            detail.length > 0 ? detail : @"(no body detail)"]];
        NSError *err = [NSError errorWithDomain:@"iOS6AIChat"
                                           code:(NSInteger)self.httpStatus
                                       userInfo:@{NSLocalizedDescriptionKey: msg}];
        self.completingStreamNow = NO;
        [self _abortStreamWithError:err];
        return;
    }

    // v261223-1: _parseBufferedChunksForce:YES consumes/clears _rawBuffer.
    // Keep an immutable copy first so non-stream JSON fallback still has body.
    NSData *rawCopy = [[_rawBuffer copy] autorelease];
    self.streamSawTerminalMarker = NO;
    [self _parseBufferedChunksForce:YES];
    self.streamSawTerminalMarker = NO;
    if (_connectionGeneration != _streamGeneration || self.finishCallbackDelivered) {
        // force 解析内若遇 SSE error 事件，_abortStreamWithError 已递增代次并投递失败
        self.completingStreamNow = NO;
        return;
    }

    // v261025-8 BUG FIX: 流式输出关闭 (stream:false) 或响应被代理去掉 SSE 框架时，
    // 整个响应是一个纯 JSON body —— SSE 解析器只认 "data:" 行，什么都不 accumulate，
    // 用户就会看到 "⚠️ 服务器返回了空回复"。这里补上两种非流式 JSON 形状的解析。
    if (self.httpStatus >= 200 && self.httpStatus < 300 && [rawCopy length] > 0) {
        NSString *trimmed = [[[NSString alloc] initWithData:rawCopy
                                                   encoding:NSUTF8StringEncoding] autorelease];
        trimmed = [trimmed stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL looksJSON = [trimmed hasPrefix:@"{"] || [trimmed hasPrefix:@"\xEF\xBB\xBF{"];
        if (_accumulated.length == 0 || looksJSON) {
            [self _tryParseNonStreamJSONBody:rawCopy];
        }
    }

    // Check if AI emitted tool_calls → multi-turn tool use flow.
    NSInteger maxToolTurnsEff = [self _effectiveMaxToolTurns];
    if ([_toolCallAccumulators count] > 0 && _toolCallTurn < maxToolTurnsEff) {
        _toolCallTurn++;
        [[Logger sharedLogger] info:[NSString stringWithFormat:
            @"NET ⟳ tool-call turn %ld/%ld (%lu calls) — executing",
            (long)_toolCallTurn, (long)maxToolTurnsEff, (unsigned long)[_toolCallAccumulators count]]];
        self.finishCallbackDelivered = YES;
        self.completingStreamNow = NO;
        [self _runPendingToolCalls];
        return;
    } else if ([_toolCallAccumulators count] > 0) {
        // v261223-2: 工具轮次预算已用完（收尾请求已省略 tools 声明）。若个别上游
        // 仍强行回吐 tool_calls，丢弃残留累积器，避免悬空 tool_calls 进入下一条
        // 用户消息的上下文引发 400 或空回复。
        [[Logger sharedLogger] info:@"NET ⊘ tool-call budget exhausted — dropping leftover tool_calls"];
        [_toolCallAccumulators removeAllObjects];
    }

    // v261025-1: FINISH log — the full anatomy of the reply. When the
    // answer is EMPTY we also dump the head of the raw response body so
    // the user can SEE whether it was an SSE stream, a JSON body, or
    // something the parser didn't understand (this is the "空回复"
    // diagnostic the user asked for).
    if (_accumulated.length == 0) {
        NSString *bodyHead = [[[NSString alloc] initWithData:rawCopy
                                                    encoding:NSUTF8StringEncoding] autorelease];
        if (bodyHead.length > 200) bodyHead = [bodyHead substringToIndex:200];
        [[Logger sharedLogger] error:[NSString stringWithFormat:
            @"NET ✗ EMPTY reply after %.1fs — body head: %@",
            dur, bodyHead.length > 0 ? bodyHead : @"(zero bytes)"]];
    } else {
        [[Logger sharedLogger] info:[NSString stringWithFormat:
            @"NET ✓ done in %.1fs — %lu chars, %lu thinking-chars, %ld tool turns",
            dur,
            (unsigned long)_accumulated.length,
            (unsigned long)_thinkingAccumulated.length,
            (long)_toolCallTurn]];
    }

    // Normal completion.
    self.finishCallbackDelivered = YES;
    self.completingStreamNow = NO;
    if ([_delegate respondsToSelector:@selector(networkService:didFinishForConversationID:fullText:)]) {
        [_delegate networkService:self
             didFinishForConversationID:_conversationID
                             fullText:_accumulated];
    }
}

// 主动终止所有传输但保留已接收的 _rawBuffer / _accumulated / _conversationID，
// 供 [DONE] / message_stop 到达后立即收尾使用（取消后台 socket 读挂起与 idle 超时）。
- (void)_closeTransportsWithoutClearingBuffers
{
    if (_mbedtlsClient) {
        _mbedtlsClient.delegate = nil;
        [_mbedtlsClient cancel];
        self.mbedtlsClient = nil;
    }
    [_connection cancel];
    self.connection = nil;
    if (_dataTask) { [_dataTask cancel]; self.dataTask = nil; }
    if (_urlSession) { [_urlSession invalidateAndCancel]; self.urlSession = nil; }
    [self _cleanupCFStream];
}

- (void)_finishStreamOnTerminalMarker
{
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _finishStreamOnTerminalMarker];
        });
        return;
    }
    self.streamSawTerminalMarker = NO;
    if (self.finishCallbackDelivered || self.completingStreamNow) return;
    if (!_conversationID || _connectionGeneration != _streamGeneration) return;
    if (self.httpStatus != 0 && (self.httpStatus < 200 || self.httpStatus >= 300)) return;

    [[Logger sharedLogger] info:@"NET ✓ terminal marker received — closing transport & finishing now"];
    self.completingStreamNow = YES;
    [self _closeTransportsWithoutClearingBuffers];
    [self _runStreamCompletionBody];
}

- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error
{
    // v261205: 代次校验 —— 停止/切会话后旧连接的迟到失败回调不得再 surface
    // 到新会话（否则新流被误报错误）。
    if (_connectionGeneration != _streamGeneration) {
        [[Logger sharedLogger] info:@"NET ⊘ didFail 丢弃（流代次已变）"];
        return;
    }
    if (self.finishCallbackDelivered || self.completingStreamNow) return;
    // v261103-2: removed the transit TLS fallback (https → http retry).
    // Chat no longer goes through a transit proxy, so there's no transit
    // URL to downgrade. Direct connections stay https — if iOS 6 TLS
    // can't negotiate with a specific provider, the error surfaces as-is
    // and the user sees the real failure reason (not a masked retry).
    NSTimeInterval dur = [NSDate timeIntervalSinceReferenceDate] - self.streamStartTs;
    // v261025-1: FAIL log with duration + OS-level error.
    [[Logger sharedLogger] error:[NSString stringWithFormat:
        @"NET ✗ connection failed after %.1fs — code=%ld domain=%@ desc=%@",
        dur, (long)error.code, error.domain,
        error.localizedDescription ?: @"(no desc)"]];
    [self _abortStreamWithError:error];
}

#pragma mark - NSURLSession path (iOS 7+) — v261103-19
// NSURLSession 突破 NSURLConnection 的 ~130KB body 限制。
// iPhone 4S (iOS 7+) 走这条路。方法名跟 NSURLConnection delegate 不同，共存。
// 用 NSClassFromString + performSelector 动态调用，避免 iOS 6 运行时崩溃。

- (void)_launchStreamWithNSURLSession:(NSMutableURLRequest *)req bodyBytes:(NSUInteger)bodyBytes
{
    // 取消旧的 session/task
    if (_dataTask) { [_dataTask cancel]; }
    if (_urlSession) { [_urlSession invalidateAndCancel]; }

    NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
    config.timeoutIntervalForRequest = 240.0;
    config.timeoutIntervalForResource = 300.0;
    // 不让 session 在后台跑（避免 iOS 6 设备上的奇怪行为）
    config.HTTPShouldUsePipelining = YES;

    self.urlSession = [NSURLSession sessionWithConfiguration:config
                                                    delegate:self
                                               delegateQueue:nil];
    if (!self.urlSession) {
        [[Logger sharedLogger] error:@"NSURLSession 创建失败，fallback 到 NSURLConnection"];
        self.connection = [[[NSURLConnection alloc] initWithRequest:req delegate:self
                                                startImmediately:NO] autorelease];
        if (self.connection) {
            [self.connection scheduleInRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
            [self.connection start];
        }
        return;
    }

    self.dataTask = [self.urlSession dataTaskWithRequest:req];
    if (!self.dataTask) {
        [[Logger sharedLogger] error:@"NSURLSessionDataTask 创建失败，fallback"];
        [_urlSession invalidateAndCancel];
        self.urlSession = nil;
        self.connection = [[[NSURLConnection alloc] initWithRequest:req delegate:self
                                                startImmediately:NO] autorelease];
        if (self.connection) {
            [self.connection scheduleInRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
            [self.connection start];
        }
        return;
    }

    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"NET → (NSURLSession) body=%luB", (unsigned long)bodyBytes]];

    [self.dataTask resume];
}

#pragma mark - NSURLSessionDataDelegate (iOS 7+)
// 方法名跟 NSURLConnection delegate 不同，能共存。
// iOS 6 设备走 NSURLConnection 路径，这些方法不会被调用。

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveResponse:(NSURLResponse *)response
    completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler
{
    if (completionHandler) completionHandler(NSURLSessionResponseAllow);
    NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (dataTask != self.dataTask || session != self.urlSession) return;
        [_rawBuffer setData:nil];
        self.httpStatus = status;
        [[Logger sharedLogger] info:[NSString stringWithFormat:
            @"NET ← HTTP %ld (NSURLSession)", (long)status]];
    });
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data
{
    if (!data || data.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (dataTask != self.dataTask || session != self.urlSession || !_rawBuffer) return;
        [_rawBuffer appendData:data];
        [self _parseBufferedChunks];
    });
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (session != self.urlSession && self.urlSession != nil) return;
        if (error) {
            [self connection:nil didFailWithError:error];
        } else {
            [self connectionDidFinishLoading:nil];
        }
        if (session == self.urlSession) {
            [self.urlSession finishTasksAndInvalidate];
            self.urlSession = nil;
            self.dataTask = nil;
        }
    });
}

#pragma mark - CFNetwork path (iOS 6) — v261103-20
// CFReadStreamCreateForStreamedHTTPRequest 突破 NSURLConnection 的 ~130KB body 限制。
// 这是 Apple 官方推荐"body 太大放不进内存"时用的 API。
// 流式发送 body，不预分配整个缓冲，绕过 NSURLConnection 的 TLS 缓冲 bug。
// 无代价：图片原样发 + 历史完整保留。
// iOS 6 走这条路；iOS 7+ 走 NSURLSession（已实现）。

// C 回调函数 — CFReadStream 事件回调
// 必须是 C 函数（CFStreamClientCallBack 签名要求）
static void _cfReadStreamCallback(CFReadStreamRef stream, CFStreamEventType event, void *info) {
    NetworkService *svc = (__bridge NetworkService *)info;
    if (!svc) return;
    if (event == kCFStreamEventHasBytesAvailable) {
        // 读响应数据 chunk
        uint8_t buf[8192];
        CFIndex len;
        while ((len = CFReadStreamRead(stream, buf, sizeof(buf))) > 0) {
            NSData *data = [NSData dataWithBytes:buf length:len];
            [svc cfStreamReceivedData:data];
        }
    } else if (event == kCFStreamEventEndEncountered) {
        // 第一次 HasBytesAvailable 时拿响应头（HTTP status）
        // 但 EndEncountered 时也确认一下
        [svc cfStreamFinished];
    } else if (event == kCFStreamEventErrorOccurred) {
        CFStreamError serr = CFReadStreamGetError(stream);
        NSString *desc;
        if (serr.domain == kCFStreamErrorDomainPOSIX) {
            desc = [NSString stringWithFormat:@"CFNetwork POSIX error %d", (int)serr.error];
        } else if (serr.domain == kCFStreamErrorDomainSSL) {
            desc = [NSString stringWithFormat:@"CFNetwork SSL error %d", (int)serr.error];
        } else {
            desc = [NSString stringWithFormat:@"CFNetwork error domain=%d code=%d",
                    (int)serr.domain, (int)serr.error];
        }
        NSError *error = [NSError errorWithDomain:@"CFNetwork"
                                              code:(NSInteger)serr.error
                                          userInfo:@{NSLocalizedDescriptionKey: desc}];
        [svc cfStreamFailed:error];
    }
}

- (BOOL)_launchStreamWithCFNetwork:(NSMutableURLRequest *)req bodyData:(NSData *)bodyData
{
    // 取消旧的 CFReadStream — v261103-21 bug fix: 用 _cleanupCFStream
    // 替代内联清理（内联清理漏了 CFReadStreamUnscheduleFromRunLoop）
    [self _cleanupCFStream];

    NSURL *url = [req URL];
    if (!url) return NO;

    // 1. 创建 CFHTTPMessage（请求头，body 被忽略——body 从 stream 提供）
    CFHTTPMessageRef request = CFHTTPMessageCreateRequest(NULL, CFSTR("POST"),
                                                          (__bridge CFURLRef)url,
                                                          kCFHTTPVersion1_1);
    if (!request) return NO;

    // 设请求头 — 从 NSMutableURLRequest 复制所有 headers
    // v261103-20: CFHTTPMessageSetHeaderField 用 dlsym 动态加载（SDK stub 链接不到）
    CFHTTPMessageSetHeaderFieldFunc _setHeader = _getCFHTTPMessageSetHeaderField();
    // v261103-21 bug fix: dlsym 失败时 fallback 到 NSURLConnection，不静默发无头请求
    if (!_setHeader) {
        [[Logger sharedLogger] error:@"CFHTTPMessageSetHeaderField dlsym 失败，fallback 到 NSURLConnection"];
        CFRelease(request);
        return NO;
    }
    NSDictionary *headers = [req allHTTPHeaderFields];
    for (NSString *key in headers) {
        NSString *val = [headers objectForKey:key];
        if ([key isKindOfClass:[NSString class]] && [val isKindOfClass:[NSString class]]) {
            if (_setHeader) {
                _setHeader(request, (__bridge CFStringRef)key, (__bridge CFStringRef)val);
            }
        }
    }
    // 设 Content-Length（CFNetwork 用 Content-Length 模式，不用 chunked）
    NSString *contentLength = [NSString stringWithFormat:@"%lu", (unsigned long)[bodyData length]];
    if (_setHeader) {
        _setHeader(request, CFSTR("Content-Length"), (__bridge CFStringRef)contentLength);
    }

    // 2. 创建 body 的 NSInputStream
    // 注意: inputStreamWithData 是一次性 stream。AI API 用 Bearer token
    // 不会触发认证挑战，所以 stream 不会被重读，一次性 OK。
    NSInputStream *bodyStream = [NSInputStream inputStreamWithData:bodyData];
    if (!bodyStream) {
        CFRelease(request);
        return NO;
    }
    self.cfBodyStream = bodyStream;  // retain

    // 3. 创建 CFReadStream（流式 HTTP 请求）
    CFReadStreamRef readStream = CFReadStreamCreateForStreamedHTTPRequest(
        NULL, request, (__bridge CFReadStreamRef)bodyStream);
    CFRelease(request);  // readStream 持有了 request 的拷贝

    if (!readStream) {
        return NO;
    }
    self.cfReadStream = readStream;  // 保存到 property（assign，需手动管理）

    // 4. 注册 stream 事件回调
    CFStreamClientContext context = {0, (__bridge void *)self, NULL, NULL, NULL};
    CFOptionFlags events = kCFStreamEventHasBytesAvailable |
                           kCFStreamEventEndEncountered |
                           kCFStreamEventErrorOccurred;
    if (!CFReadStreamSetClient(readStream, events, _cfReadStreamCallback, &context)) {
        CFRelease(readStream);
        self.cfReadStream = NULL;
        self.cfBodyStream = nil;
        return NO;
    }

    // 5. schedule 到 main runloop (common modes — UI 滑动不打断)
    CFReadStreamScheduleWithRunLoop(readStream, CFRunLoopGetMain(), kCFRunLoopCommonModes);

    // 6. 打开 stream — 开始 TLS 握手 + 发送请求
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"NET → (CFNetwork) body=%luB", (unsigned long)[bodyData length]]];

    if (!CFReadStreamOpen(readStream)) {
        CFStreamError serr = CFReadStreamGetError(readStream);
        [[Logger sharedLogger] error:[NSString stringWithFormat:
            @"CFReadStreamOpen failed domain=%d code=%d", (int)serr.domain, (int)serr.error]];
        CFReadStreamUnscheduleFromRunLoop(readStream, CFRunLoopGetMain(), kCFRunLoopCommonModes);
        CFRelease(readStream);
        self.cfReadStream = NULL;
        self.cfBodyStream = nil;
        return NO;
    }

    return YES;
}

// CFNetwork stream 收到响应数据 chunk
- (void)cfStreamReceivedData:(NSData *)data
{
    if (!data) return;
    if (!_rawBuffer) return;
    [_rawBuffer appendData:data];
    // 第一次收到数据时拿 HTTP status
    if (self.httpStatus == 0 && _cfReadStream) {
        CFHTTPMessageRef response = (CFHTTPMessageRef)CFReadStreamCopyProperty(
            _cfReadStream, kCFStreamPropertyHTTPResponseHeader);
        if (response) {
            self.httpStatus = CFHTTPMessageGetResponseStatusCode(response);
            [[Logger sharedLogger] info:[NSString stringWithFormat:
                @"NET ← HTTP %ld (CFNetwork)", (long)self.httpStatus]];
            CFRelease(response);
        }
    }
    [self _parseBufferedChunks];
}

// CFNetwork stream 完成
- (void)cfStreamFinished
{
    NSTimeInterval dur = [NSDate timeIntervalSinceReferenceDate] - self.streamStartTs;
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"NET ✓ (CFNetwork) done in %.1fs", dur]];
    // 复用 NSURLConnection 的完成处理逻辑
    [self connectionDidFinishLoading:nil];
    // 清理 stream
    [self _cleanupCFStream];
}

// CFNetwork stream 失败
- (void)cfStreamFailed:(NSError *)error
{
    NSTimeInterval dur = [NSDate timeIntervalSinceReferenceDate] - self.streamStartTs;
    [[Logger sharedLogger] error:[NSString stringWithFormat:
        @"NET ✗ (CFNetwork) failed after %.1fs — code=%ld desc=%@",
        dur, (long)error.code, error.localizedDescription ?: @"(no desc)"]];
    // 复用 NSURLConnection 的失败处理逻辑
    [self connection:nil didFailWithError:error];
    // 清理 stream
    [self _cleanupCFStream];
}

// 清理 CFNetwork stream
- (void)_cleanupCFStream
{
    if (_cfReadStream) {
        CFReadStreamUnscheduleFromRunLoop(_cfReadStream, CFRunLoopGetMain(), kCFRunLoopCommonModes);
        CFReadStreamClose(_cfReadStream);
        CFRelease(_cfReadStream);
        self.cfReadStream = NULL;
    }
    if (_cfBodyStream) { [_cfBodyStream close]; self.cfBodyStream = nil; }
}

#pragma mark - MbedTLSHTTPDelegate (v261103-25)
// mbedTLS HTTP 客户端回调 — 复用现有 SSE 解析 + 错误处理

- (void)httpClient:(MbedTLSHTTPClient *)client didReceiveStatusCode:(NSInteger)statusCode
{
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self httpClient:client didReceiveStatusCode:statusCode];
        });
        return;
    }
    // v261103-31: 检查 client 身份 — 旧请求的残留回调不处理
    if (client != self.mbedtlsClient || _connectionGeneration != _streamGeneration) return;
    self.httpStatus = statusCode;
    // v261122-3: statusCode 是响应的第一个事件，在此清缓冲 —— 防止上一次
    // 请求失败残留的字节拼到本次数据前，导致首个 SSE 事件解析错乱。
    [_rawBuffer setData:nil];
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"NET ← HTTP %ld (mbedTLS)", (long)statusCode]];
}

- (void)httpClient:(MbedTLSHTTPClient *)client didReceiveData:(NSData *)data
{
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self httpClient:client didReceiveData:data];
        });
        return;
    }
    // v261103-31: 检查 client 身份 — 防止旧请求残留回调污染新请求
    if (client != self.mbedtlsClient || _connectionGeneration != _streamGeneration || self.finishCallbackDelivered) return;
    if (!data || !_rawBuffer) return;
    [_rawBuffer appendData:data];
    [self _parseBufferedChunks];
}

- (void)httpClientDidFinish:(MbedTLSHTTPClient *)client
{
    if (client != self.mbedtlsClient || !_conversationID || _connectionGeneration != _streamGeneration || self.finishCallbackDelivered) return;
    NSTimeInterval dur = [NSDate timeIntervalSinceReferenceDate] - self.streamStartTs;
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"NET ✓ (mbedTLS) done in %.1fs", dur]];
    [self connectionDidFinishLoading:nil];
    if (client == self.mbedtlsClient) {
        client.delegate = nil;
        self.mbedtlsClient = nil;
    }
}

- (void)httpClient:(MbedTLSHTTPClient *)client didFailWithError:(NSError *)error
{
    if (client != self.mbedtlsClient || !_conversationID || _connectionGeneration != _streamGeneration || self.finishCallbackDelivered) return;
    NSTimeInterval dur = [NSDate timeIntervalSinceReferenceDate] - self.streamStartTs;
    [[Logger sharedLogger] error:[NSString stringWithFormat:
        @"NET ✗ (mbedTLS) failed after %.1fs — %@",
        dur, error.localizedDescription ?: @"(no desc)"]];
    [self connection:nil didFailWithError:error];
}

#pragma mark - Tool call execution

- (void)_runPendingToolCalls
{
    // v261024-19: NO @try — defensive nil-guards instead.
    NSMutableArray *newMessages = [NSMutableArray arrayWithArray:self.baseMessages];

    // v261223-2: sanitize tool-call accumulators BEFORE both echoing them in
    // assistant.tool_calls and executing them. Upstream models sometimes omit
    // `id`, emit duplicate ids, or stream invalid/empty `arguments`. Every
    // tool message's tool_call_id MUST match a unique preceding tool_call id
    // and `arguments` must be a JSON-object string — otherwise strict
    // endpoints (OpenAI / Zhipu / Ollama / vLLM) reject the relaunch with HTTP
    // 400 (user sees an empty reply after tools ran).
    NSMutableSet *seenCallIDs = [NSMutableSet set];
    NSUInteger cleanIdx = 0;
    for (id rawAcc in _toolCallAccumulators) {
        if (![rawAcc isKindOfClass:[NSMutableDictionary class]]) continue;
        NSMutableDictionary *acc = (NSMutableDictionary *)rawAcc;
        id rawId = [acc objectForKey:@"id"];
        NSString *cid = [rawId isKindOfClass:[NSString class]]
            ? [(NSString *)rawId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : nil;
        if (cid.length == 0 || [seenCallIDs containsObject:cid]) {
            NSUInteger seq = 0;
            do {
                cid = [NSString stringWithFormat:@"call_%ld_%lu_%lu",
                       (long)_toolCallTurn, (unsigned long)cleanIdx, (unsigned long)seq++];
            } while ([seenCallIDs containsObject:cid]);
        }
        [seenCallIDs addObject:cid];
        [acc setObject:cid forKey:@"id"];

        id rawName = [acc objectForKey:@"name"];
        if (![rawName isKindOfClass:[NSString class]] || [(NSString *)rawName length] == 0) {
            [acc setObject:@"unknown_tool" forKey:@"name"];
        }
        id rawArgs = [acc objectForKey:@"arguments"];
        NSString *argsStr = [rawArgs isKindOfClass:[NSString class]] ? (NSString *)rawArgs : nil;
        if (argsStr.length == 0 ||
            !_JSONObjectOrNil([argsStr dataUsingEncoding:NSUTF8StringEncoding])) {
            [acc setObject:@"{}" forKey:@"arguments"];
        }
        cleanIdx++;
    }

    // Append the assistant message that contains the tool_calls.
    // This is required so the API knows the assistant already emitted these calls.
    NSMutableArray *toolCallsArray = [NSMutableArray array];
    for (NSMutableDictionary *tc in _toolCallAccumulators) {
        NSString *callId = [tc objectForKey:@"id"] ?: @"";
        NSString *fnName = [tc objectForKey:@"name"] ?: @"unknown_tool";
        NSString *args   = [tc objectForKey:@"arguments"] ?: @"{}";
        [toolCallsArray addObject:@{
            @"id": callId,
            @"type": @"function",
            @"function": @{
                @"name": fnName,
                @"arguments": args
            }
        }];
    }
    // Bug fix: COPY _accumulated into the dict. The original code put
    // a reference to the NSMutableString directly into the dict — later,
    // when we do `[_accumulated setString:@""]` in the bg-queue's main
    // dispatch (before re-launching the stream), the dict's content would
    // silently become empty. This caused the assistant's pre-tool-call
    // text to be lost AND could lead to confusing state when the API
    // received an assistant message with empty content but tool_calls.
    NSString *contentForDict = [_accumulated copy];
    // v261223-2: use @"" instead of NSNull for empty content — Zhipu / Ollama /
    // vLLM / Qwen reject `"content": null` on assistant messages with 400.
    NSDictionary *assistantToolMsg = @{
        @"role": @"assistant",
        @"content": contentForDict ?: @"",
        @"tool_calls": toolCallsArray
    };
    [contentForDict release];
    [newMessages addObject:assistantToolMsg];

    // v261122-3: 捕获发起时的流代次 —— 后台工具执行期间用户若点停止/切会话，
    // 代次会变，主线程回调据此放弃重启流。
    NSUInteger capturedGeneration = _streamGeneration;

    // Save context for the bg-queue closure.
    NSMutableArray *toolCallAcc = [NSMutableArray arrayWithArray:_toolCallAccumulators];
    NSString *tavilyKey = [_tavilyKey copy];
    NSInteger tavilyMax = _tavilyMaxResults;
    BOOL useTransit = _useTransit;
    NSString *transitURL = [_transitURL copy];
    // v261024-16 fix: generate_image needs the AI PROVIDER key, not the
    // Tavily key. The old code passed `tavilyKey` (comment said "reuse
    // API key" but grabbed the wrong variable) → image generation always
    // got 401 from the upstream.
    NSString *providerKey = [self.apiKey copy];
    // Also copy provider — accessing self.provider inside the bg block
    // would return an autorelease object with no autorelease pool on the
    // GCD worker thread.
    NSString *providerName = [self.provider copy];
    // v261025-8: the chat's own baseURL — needed by the image-gen tool
    // call so the image API target matches the active entry's endpoint
    // (per-entry baseURL now drives everything).
    NSString *providerBaseURL = [self.baseURL copy];
    NSArray *genPathsSnap = [self.contextGeneratedImagePaths copy];
    NSArray *userImgsSnap = [self.contextRecentUserImages copy];
    BOOL autoWebSearchOn = self.autonomousWebSearch;
    BOOL enableTavilyToolsOn = self.enableWebSearchTools;

    // Notify delegate that we're executing the tool call.
    if ([_delegate respondsToSelector:@selector(networkService:didReceiveToolCallStartedForConversationID:)]) {
        [_delegate networkService:self
     didReceiveToolCallStartedForConversationID:_conversationID];
    }

    // v261025-13: agent-style segmented thinking — insert tool call
    // markers into _accumulated so the user sees what's happening inline.
    // This runs on the MAIN thread (we're in connectionDidFinishLoading).
    BOOL showToolCalls = YES;  // default ON
    if ([[NSUserDefaults standardUserDefaults] objectForKey:@"showToolCalls"]) {
        showToolCalls = [[NSUserDefaults standardUserDefaults] boolForKey:@"showToolCalls"];
    }
    // v261103-30: 思考卡片交错布局 — 把思考用 :::thinking 标记插回 _accumulated，
    // 在工具调用之前插入，让思考卡片在内容流中穿插（不堆在顶部）。
    // ChatMessageCell 解析 :::thinking 标记，在对应位置渲染可折叠卡片。
    // 同时保留 _thinkingAccumulated 给 message.thinking（兼容旧逻辑）。
    if (showToolCalls && _thinkingAccumulated.length > 0) {
        // v261216-B98: 避免先 stringWithString 整段复制再 stringWithFormat 再复制。
        // 直接拼到一条 NSMutableString 上再 append，减少工具调用边界的峰值拷贝。
        NSMutableString *thinkMarker = [NSMutableString stringWithCapacity:
                                        _thinkingAccumulated.length + 24];
        [thinkMarker appendString:@"\n:::thinking\n"];
        [thinkMarker appendString:_thinkingAccumulated];
        [thinkMarker appendString:@"\n:::\n"];
        [_accumulated appendString:thinkMarker];
        // 追加分隔符到 _thinkingAccumulated（兼容旧 message.thinking 逻辑）
        [_thinkingAccumulated appendString:@"\n\n──────────\n\n"];
    }
    if (showToolCalls) {
        for (NSDictionary *tc in toolCallAcc) {
            NSString *fnName = [tc objectForKey:@"name"] ?: @"";
            NSString *args = [tc objectForKey:@"arguments"] ?: @"{}";
            NSData *argsData = [args dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *argsDict = _JSONObjectOrNil(argsData) ?: @{};  // v261204-2-FIX4: 类型守卫
            // v261102-1: NEW marker syntax — wrapped in :::tool fences so
            // MarkdownParser renders them as a gray box. Per-tool status
            // text follows the user's spec:
            //   search    → 正在搜索"xxx"
            //   fetch_url → 正在读取 https://xxx.com/xx...
            //   get_current_time → 获取时间中...
            //   get_device_info   → 获取设备简单信息中...
            //   generate_image    → 正在生成图片...
            //   (other)           → 正在调用工具 fnName...
            // The matching "done" marker is appended after the tool
            // finishes (in the bg-queue closure's main-thread dispatch).
            NSString *marker = nil;
            if ([fnName isEqualToString:@"tavily_search"] ||
                [fnName isEqualToString:@"web_search"]) {
                id q = [argsDict objectForKey:@"query"];
                NSString *qs = [q isKindOfClass:[NSString class]] ? q : @"?";
                marker = [NSString stringWithFormat:@"\n\n:::tool\n正在搜索“%@”…\n:::\n\n", qs];
            } else if ([fnName isEqualToString:@"fetch_url"]) {
                id u = [argsDict objectForKey:@"url"];
                NSString *us = [u isKindOfClass:[NSString class]] ? u : @"?";
                // Truncate long URLs in the marker (full URL still goes
                // to the API). 60 chars + ellipsis matches the spec
                // "正在读取 https://xxx.com/xx...".
                NSString *displayURL = us.length > 60
                    ? [NSString stringWithFormat:@"%@…", [us substringToIndex:60]]
                    : us;
                marker = [NSString stringWithFormat:@"\n\n:::tool\n正在读取 %@…\n:::\n\n", displayURL];
            } else if ([fnName isEqualToString:@"get_current_time"]) {
                marker = @"\n\n:::tool\n获取时间中…\n:::\n\n";
            } else if ([fnName isEqualToString:@"get_device_info"]) {
                marker = @"\n\n:::tool\n获取设备简单信息中…\n:::\n\n";
            } else if ([fnName isEqualToString:@"get_location"]) {
                marker = @"\n\n:::tool\n获取位置中…\n:::\n\n";
            } else if ([fnName isEqualToString:@"get_image"]) {
                id u = [argsDict objectForKey:@"url"];
                NSString *us = [u isKindOfClass:[NSString class]] ? u : nil;
                if (us.length > 0) {
                    NSString *displayURL = us.length > 60 ? [NSString stringWithFormat:@"%@…", [us substringToIndex:60]] : us;
                    marker = [NSString stringWithFormat:@"\n\n:::tool\n正在查看图片 %@…\n:::\n\n", displayURL];
                } else {
                    id src = [argsDict objectForKey:@"source"];
                    NSString *srcLabel = ([src isKindOfClass:[NSString class]] && [src isEqualToString:@"user_images"]) ? @"用户图片" : @"生成的图片";
                    marker = [NSString stringWithFormat:@"\n\n:::tool\n正在查看%@…\n:::\n\n", srcLabel];
                }
            } else if ([fnName isEqualToString:@"generate_image"]) {
                id p = [argsDict objectForKey:@"prompt"];
                NSString *ps = [p isKindOfClass:[NSString class]] ? p : @"?";
                marker = [NSString stringWithFormat:@"\n\n:::tool\n正在生成图片“%@”…\n:::\n\n", ps];
            } else {
                marker = [NSString stringWithFormat:@"\n\n:::tool\n正在调用工具 %@…\n:::\n\n", fnName];
            }
            // v261215-b94（反馈 #[AICHAT] 2026.12.14 23:34 图 IMG_1121）：
            // agent 多轮里模型可能对同一 query 发起多次相同 tool call，跨轮
            // _accumulated 不清空 → 同一条"正在搜索…"灰框重复出现（截图里
            // 2×正在 + 2×已完成）。追加前查重，完全相同的 marker 只留一条。
            if (marker && [_accumulated rangeOfString:marker].location == NSNotFound) {
                [_accumulated appendString:marker];
            }
        }
        if ([_delegate respondsToSelector:@selector(networkService:didReceiveChunkForConversationID:fullText:)]) {
            [_delegate networkService:self
                didReceiveChunkForConversationID:_conversationID fullText:_accumulated];
        }
    }

    // Run Tavily searches on a background queue (avoid blocking main).
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // GCD worker threads have NO autorelease pool — wrap everything
        // so the `autorelease`d NetworkService/NSDateFormatter objects
        // below don't leak per tool-call round.
        @autoreleasepool {
        // Live list of generated-image absolute paths (newest first), so an
        // image created by generate_image in an earlier call of THIS same
        // tool round is immediately viewable via get_image(recent_generated).
        NSMutableArray *genPathsLive = [[genPathsSnap mutableCopy] autorelease];
        if (!genPathsLive) genPathsLive = [NSMutableArray array];
        // v261024-19: NO @try — per-step nil-guards. If anything goes
        // wrong mid-loop we still re-launch with whatever tool results
        // we have so the chat doesn't get stuck.
        NSMutableArray *toolResults = [NSMutableArray array];
        // v261223-1: images to feed back to the model in a user multimodal
        // message AFTER all tool results (tool content stays plain text so
        // Anthropic tool_result & OpenAI nudge concatenation both work).
        NSMutableArray *visionImages = [NSMutableArray array];
        for (NSDictionary *tc in toolCallAcc) {
            NSString *callId = [tc objectForKey:@"id"];
            NSString *args   = [tc objectForKey:@"arguments"];
            NSString *fnName = [tc objectForKey:@"name"];
            // Defensive: JSON null becomes NSNull singleton, which doesn't
            // respond to NSString methods. Coerce NSNull → nil/empty so
            // isEqualToString: doesn't crash. (User-reported crash:
            // -[NSNull isEqualToString:]: unrecognized selector)
            if (![callId isKindOfClass:[NSString class]]) callId = nil;
            if (![args isKindOfClass:[NSString class]])   args = @"{}";
            if (![fnName isKindOfClass:[NSString class]]) fnName = @"";

            // === get_current_time =========================================
            // v261103-1: 返回 PLAIN TEXT (不是 JSON) 给模型。原版返回 JSON,
            // 模型容易在回复里原样 echo, 用户看到一堆 JSON 混在对话里很乱。
            // 现在用自然语言格式, 模型 echo 也只是一句可读的话。
            if ([fnName isEqualToString:@"get_current_time"]) {
                NSUserDefaults *timeUD = [NSUserDefaults standardUserDefaults];
                BOOL timeAllowed = [timeUD objectForKey:SettingsKeyEnableTimeTool]
                    ? [timeUD boolForKey:SettingsKeyEnableTimeTool] : YES;
                if (!timeAllowed) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": @"Time tool (获取时间工具) is currently OFF in the app's Settings. Do NOT retry until the user enables it."
                        }];
                    }
                    continue;
                }
                NSDate *now = [NSDate date];
                NSDateFormatter *isoFmt = [[[NSDateFormatter alloc] init] autorelease];
                [isoFmt setDateFormat:@"yyyy-MM-dd HH:mm:ss"];
                NSString *iso = [isoFmt stringFromDate:now];
                NSDateFormatter *dowFmt = [[[NSDateFormatter alloc] init] autorelease];
                [dowFmt setDateFormat:@"EEEE"];
                NSString *dow = [dowFmt stringFromDate:now];
                NSTimeZone *tz = [NSTimeZone systemTimeZone];
                NSString *contentStr = [NSString stringWithFormat:
                    @"Current time: %@ (%@, UTC%@). Timezone: %@.",
                    iso, dow, [tz abbreviation] ?: @"?",
                    [tz name]];
                @synchronized(toolResults) {
                    [toolResults addObject:@{
                        @"role": @"tool",
                        @"tool_call_id": callId ?: @"",
                        @"content": contentStr
                    }];
                }
                continue;
            }

            // === get_device_info ==========================================
            // v261103-1: 同样改 PLAIN TEXT。
            if ([fnName isEqualToString:@"get_device_info"]) {
                NSUserDefaults *devUD = [NSUserDefaults standardUserDefaults];
                BOOL devAllowed = [devUD objectForKey:SettingsKeyEnableDeviceInfoTool]
                    ? [devUD boolForKey:SettingsKeyEnableDeviceInfoTool] : YES;
                if (!devAllowed) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": @"Device info tool (获取设备信息工具) is currently OFF in the app's Settings. Do NOT retry until the user enables it."
                        }];
                    }
                    continue;
                }
                UIDevice *device = [UIDevice currentDevice];
                [device setBatteryMonitoringEnabled:YES];
                float batteryLevel = [device batteryLevel];
                NSString *batteryStr;
                if (batteryLevel < 0) {
                    batteryStr = @"unknown";
                } else {
                    batteryStr = [NSString stringWithFormat:@"%.0f%%", batteryLevel * 100.0f];
                }
                UIDeviceBatteryState batteryState = [device batteryState];
                NSString *batteryStateStr;
                switch (batteryState) {
                    case UIDeviceBatteryStateUnplugged: batteryStateStr = @"unplugged"; break;
                    case UIDeviceBatteryStateCharging:  batteryStateStr = @"charging"; break;
                    case UIDeviceBatteryStateFull:      batteryStateStr = @"full"; break;
                    default:                             batteryStateStr = @"unknown"; break;
                }
                // Get hardware identifier (e.g. "iPhone4,1") via sysctl.
                NSString *hwMachine = @"unknown";
                size_t size = 0;
                sysctlbyname("hw.machine", NULL, &size, NULL, 0);
                if (size > 0) {
                    char *machine = (char *)malloc(size);
                    if (machine) {
                        sysctlbyname("hw.machine", machine, &size, NULL, 0);
                        NSString *s = [NSString stringWithCString:machine
                                                          encoding:NSUTF8StringEncoding];
                        if (s) hwMachine = s;
                        free(machine);
                    }
                }
                CGRect screen = [[UIScreen mainScreen] bounds];
                NSString *lang = [[NSLocale preferredLanguages] objectAtIndex:0] ?: @"unknown";
                NSLocale *locale = [NSLocale currentLocale];
                NSString *localeId = [locale localeIdentifier] ?: @"unknown";
                NSString *contentStr = [NSString stringWithFormat:
                    @"Device: %@ (hardware %@). System: %@ %@. Battery: %@ (%@). Screen: %.0fx%.0f @%.1fx. Language: %@. Locale: %@.",
                    [device model] ?: @"unknown",
                    hwMachine,
                    [device systemName] ?: @"iOS",
                    [device systemVersion] ?: @"unknown",
                    batteryStr, batteryStateStr,
                    screen.size.width, screen.size.height,
                    [[UIScreen mainScreen] scale],
                    lang, localeId];
                @synchronized(toolResults) {
                    [toolResults addObject:@{
                        @"role": @"tool",
                        @"tool_call_id": callId ?: @"",
                        @"content": contentStr
                    }];
                }
                continue;
            }

            // === get_location =============================================
            // v261223-1: CoreLocation GPS (altitude, coordinates, accuracy,
            // reverse-geocoded address) via LocationService, with automatic
            // IP geolocation fallback. v261223-2: replaced raw semaphore with
            // a heap NSCondition box (retained by the completion block) so a
            // late callback after timeout can never signal a freed semaphore.
            if ([fnName isEqualToString:@"get_location"]) {
                // Privacy gate: never touch CoreLocation when the user hasn't
                // enabled the GPS tool switch (also blocks prompt-injection
                // attempts from fetched web pages forging a get_location call).
                NSUserDefaults *locUD = [NSUserDefaults standardUserDefaults];
                BOOL locAllowed = [locUD objectForKey:SettingsKeyEnableLocationTool]
                    ? [locUD boolForKey:SettingsKeyEnableLocationTool] : NO;
                if (!locAllowed) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": @"Location tool (GPS 定位) is currently OFF in the app's Settings. Tell the user they can turn on 「GPS 定位」 in Settings if they want you to access their location; do NOT retry until they enable it."
                        }];
                    }
                    continue;
                }
                AILocationWaitBox *locBox = [[[AILocationWaitBox alloc] init] autorelease];
                [[LocationService sharedInstance] fetchCurrentLocationWithCompletion:^(NSDictionary *info, NSError *error) {
                    [locBox.cond lock];
                    if (!locBox.finished) {
                        locBox.info = info;
                        locBox.error = error;
                        locBox.finished = YES;
                        [locBox.cond broadcast];
                    }
                    [locBox.cond unlock];
                }];
                // LocationService budget: up to 12s GPS + up to ~12s IP fetch
                // (or 6s reverse-geocode safety timer) ≈ 24–30s. Wait up to 40s
                // so normal fallbacks finish instead of being cut off at 25s.
                NSDate *locDeadline = [NSDate dateWithTimeIntervalSinceNow:40.0];
                [locBox.cond lock];
                while (!locBox.finished) {
                    if (![locBox.cond waitUntilDate:locDeadline]) break;
                }
                NSDictionary *locInfo = [locBox.info retain];
                NSError *locErr = [locBox.error retain];
                BOOL locTimedOut = !locBox.finished;
                if (locTimedOut) {
                    // Any late callback sees finished==YES and becomes a no-op.
                    locBox.finished = YES;
                }
                [locBox.cond unlock];

                NSString *locStr = nil;
                if (!locTimedOut && locInfo && [locInfo isKindOfClass:[NSDictionary class]]) {
                    NSString *src = [locInfo objectForKey:@"source"];
                    BOOL isIP = [src isKindOfClass:[NSString class]] && [src isEqualToString:@"ip"];
                    NSMutableString *s = [NSMutableString string];
                    [s appendFormat:@"Location source: %@\n", isIP ? @"IP geolocation (city-level only)" : @"GPS / CoreLocation"];
                    id latObj = [locInfo objectForKey:@"latitude"];
                    id lonObj = [locInfo objectForKey:@"longitude"];
                    if ([latObj respondsToSelector:@selector(doubleValue)] && [lonObj respondsToSelector:@selector(doubleValue)]) {
                        [s appendFormat:@"Latitude: %.6f, Longitude: %.6f\n", [latObj doubleValue], [lonObj doubleValue]];
                    }
                    id altObj = [locInfo objectForKey:@"altitude"];
                    if ([altObj respondsToSelector:@selector(doubleValue)]) {
                        [s appendFormat:@"Altitude: %.1f meters (above sea level)\n", [altObj doubleValue]];
                    } else {
                        [s appendString:isIP ? @"Altitude: unavailable (IP geolocation cannot provide altitude)\n"
                                             : @"Altitude: unavailable (vertical accuracy not yet determined)\n"];
                    }
                    id hAcc = [locInfo objectForKey:@"horizontalAccuracy"];
                    if ([hAcc respondsToSelector:@selector(doubleValue)] && [hAcc doubleValue] >= 0) {
                        [s appendFormat:@"Horizontal accuracy: ±%.0f meters\n", [hAcc doubleValue]];
                    }
                    id vAcc = [locInfo objectForKey:@"verticalAccuracy"];
                    if ([vAcc respondsToSelector:@selector(doubleValue)] && [vAcc doubleValue] >= 0) {
                        [s appendFormat:@"Vertical accuracy: ±%.0f meters\n", [vAcc doubleValue]];
                    }
                    id spd = [locInfo objectForKey:@"speed"];
                    if ([spd respondsToSelector:@selector(doubleValue)] && [spd doubleValue] >= 0) {
                        [s appendFormat:@"Speed: %.2f m/s\n", [spd doubleValue]];
                    }
                    NSArray *strKeys = @[@"address", @"locality", @"region", @"country", @"postalCode", @"timezone", @"timestamp"];
                    NSArray *labels  = @[@"Address", @"City/Locality", @"Region", @"Country", @"Postal code", @"Timezone", @"Timestamp"];
                    for (NSUInteger ki = 0; ki < [strKeys count]; ki++) {
                        id v = [locInfo objectForKey:[strKeys objectAtIndex:ki]];
                        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) {
                            [s appendFormat:@"%@: %@\n", [labels objectAtIndex:ki], v];
                        }
                    }
                    if (isIP) {
                        [s appendString:@"Note: GPS was unavailable/denied; this is approximate city-level IP positioning (do NOT treat altitude or exact coordinates as precise)."];
                    }
                    locStr = [NSString stringWithString:s];
                } else {
                    locStr = [NSString stringWithFormat:
                        @"Location unavailable: %@",
                        locTimedOut ? @"location request timed out after 40s (please check GPS signal and Location permission in iOS Settings)"
                                    : (locErr.localizedDescription ?: @"unknown error")];
                }
                [locInfo release];
                [locErr release];
                @synchronized(toolResults) {
                    [toolResults addObject:@{
                        @"role": @"tool",
                        @"tool_call_id": callId ?: @"",
                        @"content": locStr ?: @"Location unavailable"
                    }];
                }
                continue;
            }

            // === get_image ================================================
            // v261223-1: AI 自主视觉工具 — supports remote URL, recently
            // generated images (source="recent_generated") and user-sent
            // images (source="user_images"). Image bytes are decoded,
            // downscaled to <=1024px JPEG and attached via a following user
            // multimodal message so vision models actually receive pixels.
            if ([fnName isEqualToString:@"get_image"]) {
                NSUserDefaults *visUD = [NSUserDefaults standardUserDefaults];
                BOOL visAllowed = [visUD objectForKey:SettingsKeyEnableVisionTool]
                    ? [visUD boolForKey:SettingsKeyEnableVisionTool] : YES;
                if (!visAllowed) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": @"Vision tool (自主视觉) is currently OFF in the app's Settings. Tell the user to enable 「自主视觉」 in Settings to let you view images."
                        }];
                    }
                    continue;
                }
                NSData *argsData = [args dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *argsDict = _JSONObjectOrNil(argsData) ?: @{};
                id urlObj = [argsDict objectForKey:@"url"];
                NSString *imgURL = [urlObj isKindOfClass:[NSString class]] ? [urlObj stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : nil;
                if (imgURL.length > 0) {
                    // Models sometimes copy markdown image syntax or angle
                    // brackets verbatim instead of a bare URL — unwrap them.
                    NSRange mdOpen = [imgURL rangeOfString:@"]("];
                    if ([imgURL hasPrefix:@"!"] && mdOpen.location != NSNotFound && [imgURL hasSuffix:@")"]) {
                        NSUInteger start = mdOpen.location + 2;
                        if (start < imgURL.length) {
                            imgURL = [imgURL substringWithRange:NSMakeRange(start, imgURL.length - start - 1)];
                        }
                    }
                    if ([imgURL hasPrefix:@"<"] && [imgURL hasSuffix:@">"] && imgURL.length > 2) {
                        imgURL = [imgURL substringWithRange:NSMakeRange(1, imgURL.length - 2)];
                    }
                    imgURL = [imgURL stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                }
                id srcObj = [argsDict objectForKey:@"source"];
                NSString *srcKind = [srcObj isKindOfClass:[NSString class]] ? srcObj : nil;
                if (srcKind) {
                    NSString *sl = [srcKind lowercaseString];
                    if ([sl isEqualToString:@"generated"] || [sl isEqualToString:@"generated_images"] ||
                        [sl isEqualToString:@"ai_generated"] || [sl isEqualToString:@"gen_images"]) {
                        srcKind = @"recent_generated";
                    } else if ([sl isEqualToString:@"user"] || [sl isEqualToString:@"uploaded"] ||
                               [sl isEqualToString:@"user_uploaded"] || [sl isEqualToString:@"my_images"]) {
                        srcKind = @"user_images";
                    }
                }
                NSInteger idx = 1;
                id idxObj = [argsDict objectForKey:@"index"];
                if ([idxObj respondsToSelector:@selector(integerValue)]) idx = [idxObj integerValue];
                if (idx < 1) idx = 1;

                NSData *rawImgData = nil;
                NSString *originDesc = nil;
                NSString *failReason = nil;

                if (imgURL.length > 0) {
                    if ([imgURL hasPrefix:@"data:image/"]) {
                        rawImgData = AIDecodeDataURLString(imgURL);
                        originDesc = @"inline data URL image";
                    } else {
                        NSString *imgLower = [imgURL lowercaseString];
                        if ([imgLower hasPrefix:@"//"]) imgURL = [NSString stringWithFormat:@"https:%@", imgURL];
                        else if (![imgLower hasPrefix:@"http://"] && ![imgLower hasPrefix:@"https://"]) {
                            imgURL = [NSString stringWithFormat:@"https://%@", imgURL];
                        }
                        NSString *escaped = AIURLEscapedString(imgURL);
                        NSURL *fetchURL = escaped ? [NSURL URLWithString:escaped] : nil;
                        if (fetchURL) {
                            NSInteger st = 0;
                            NSError *dlErr = nil;
                            NSDictionary *hdrs = @{
                                @"User-Agent": @"Mozilla/5.0 (iPhone; CPU iPhone OS 6_1 like Mac OS X) AppleWebKit/536.26 (KHTML, like Gecko) Version/6.0 Mobile/10B143 Safari/8536.25",
                                @"Accept": @"image/*,*/*;q=0.8"
                            };
                            rawImgData = [MbedTLSHTTPClient syncDataWithURL:fetchURL
                                                                    method:@"GET"
                                                                   headers:hdrs
                                                                      body:nil
                                                                   timeout:20.0
                                                                  maxBytes:16 * 1024 * 1024
                                                           responseHeaders:nil
                                                                statusCode:&st
                                                                     error:&dlErr];
                            originDesc = escaped;
                            if (st < 200 || st >= 300 || rawImgData.length == 0) {
                                // Fallback: transit /v1/fetch_image (server-side fetch avoids
                                // client TLS/anti-bot quirks on tricky image hosts).
                                NSString *viaTransit = transitURL.length > 0
                                    ? [self fetchImageURLViaTransit:escaped transitURL:transitURL error:nil]
                                    : nil;
                                NSData *transitBytes = viaTransit ? AIDecodeDataURLString(viaTransit) : nil;
                                if (transitBytes.length > 0) {
                                    rawImgData = transitBytes;
                                    originDesc = [escaped stringByAppendingString:@" (via transit)"];
                                } else if (st < 200 || st >= 300) {
                                    failReason = [NSString stringWithFormat:@"HTTP %ld fetching %@", (long)st, escaped];
                                    rawImgData = nil;
                                } else if (rawImgData.length == 0) {
                                    failReason = [NSString stringWithFormat:@"%@ (%@)",
                                        dlErr.localizedDescription ?: @"download failed", escaped];
                                }
                            }
                        } else {
                            failReason = [NSString stringWithFormat:@"Invalid URL: %@", imgURL];
                        }
                    }
                } else if ([srcKind isEqualToString:@"recent_generated"]) {
                    NSUInteger gc = [genPathsLive count];
                    if ((NSUInteger)idx <= gc) {
                        NSString *p = [genPathsLive objectAtIndex:(NSUInteger)(idx - 1)];
                        if ([p isKindOfClass:[NSString class]]) rawImgData = [NSData dataWithContentsOfFile:p];
                        originDesc = [NSString stringWithFormat:@"recent_generated image #%ld", (long)idx];
                    } else {
                        failReason = [NSString stringWithFormat:
                            @"No generated image at index %ld (there are %lu generated images in this chat; index 1 is newest).",
                            (long)idx, (unsigned long)gc];
                    }
                } else if ([srcKind isEqualToString:@"user_images"]) {
                    NSUInteger uc = [userImgsSnap count];
                    if ((NSUInteger)idx <= uc) {
                        id du = [userImgsSnap objectAtIndex:(NSUInteger)(idx - 1)];
                        if ([du isKindOfClass:[NSString class]]) rawImgData = AIDecodeDataURLString(du);
                        originDesc = [NSString stringWithFormat:@"user_images image #%ld", (long)idx];
                    } else {
                        failReason = [NSString stringWithFormat:
                            @"No user image at index %ld (user sent %lu images in this chat; index 1 is newest).",
                            (long)idx, (unsigned long)uc];
                    }
                } else {
                    failReason = [NSString stringWithFormat:
                        @"Missing target. Pass 'url' (http/https image URL), or source='recent_generated' (%lu available) or source='user_images' (%lu available), plus optional 'index' (1-based, 1=newest).",
                        (unsigned long)[genPathsLive count], (unsigned long)[userImgsSnap count]];
                }

                NSString *resultStr = nil;
                if (rawImgData.length > 0) {
                    NSString *vDataURL = AIVisionJPEGDataURLForImageData(rawImgData);
                    if (vDataURL) {
                        BOOL added = NO;
                        @synchronized(visionImages) {
                            if ([visionImages count] < 4) {
                                [visionImages addObject:vDataURL];
                                added = YES;
                            }
                        }
                        if (added) {
                            resultStr = [NSString stringWithFormat:
                                @"Image loaded successfully (%@). The image itself is attached in the image message immediately following these tool results — look at it directly with your vision capability and describe/analyze it for the user.",
                                originDesc ?: @"image"];
                        } else {
                            resultStr = @"Image fetched, but already attached 4 images in this turn (max 4 per turn). Call get_image again on your next turn to view this one.";
                        }
                    } else {
                        resultStr = @"Error: downloaded bytes are not a decodable image (could be an HTML error page, WebP unsupported on iOS 5/6, or corrupted). Try another image URL.";
                    }
                } else {
                    resultStr = failReason ?: @"Error: could not load image data";
                }
                @synchronized(toolResults) {
                    [toolResults addObject:@{
                        @"role": @"tool",
                        @"tool_call_id": callId ?: @"",
                        @"content": resultStr
                    }];
                }
                continue;
            }

            // === generate_image ===========================================
            // AI asks to generate an image. iOS calls the image gen API via
            // transit, gets back a base64 data URL, fires didGenerateImage
            // delegate so ChatViewController appends it to the assistant
            // message's images array (image displays in the chat).
            if ([fnName isEqualToString:@"generate_image"]) {
                // Execution-layer gate: never call a paid image API (or allow
                // prompt-injection image generation) when the global image
                // feature switch is OFF — even if a model forges a call.
                NSUserDefaults *igUD = [NSUserDefaults standardUserDefaults];
                BOOL igAllowed = [igUD objectForKey:SettingsKeyImageGenFeatureEnabled]
                    ? [igUD boolForKey:SettingsKeyImageGenFeatureEnabled] : YES;
                if (!igAllowed) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": @"Image generation is currently OFF in the app's Settings (设置 → 模型 → 生成图片). Tell the user to enable it if they want images generated; do NOT retry."
                        }];
                    }
                    continue;
                }
                NSData *argsData = [args dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *argsDict = _JSONObjectOrNil(argsData);  // v261204-2-FIX4: 类型守卫
                // Defensive: prompt/size might be NSNull.
                id promptRaw = [argsDict objectForKey:@"prompt"];
                NSString *prompt = [promptRaw isKindOfClass:[NSString class]] ? promptRaw : nil;
                id sizeRaw = [argsDict objectForKey:@"size"];
                NSString *size = [sizeRaw isKindOfClass:[NSString class]] ? sizeRaw : nil;
                if (!prompt || prompt.length == 0) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": @"Error: missing 'prompt' argument"
                        }];
                    }
                    continue;
                }
                // Default image gen model per provider.
                // v261025-8: prefer the user's configured 生图模型
                // (SettingsKeyImageGenModel — set by tapping a kind="image"
                // entry in ModelManagement); fall back to a provider default
                // (cogview for zhipu, gpt-image-1 for openai).
                NSString *imgModel = [[NSUserDefaults standardUserDefaults] stringForKey:SettingsKeyImageGenModel];
                if (!imgModel || imgModel.length == 0) {
                    if ([providerName isEqualToString:ProviderIDZhipu]) {
                        imgModel = @"cogview-3plus";
                    } else {
                        imgModel = @"gpt-image-1";
                    }
                }
                // v261024-19: NO @try — nil-check on dataURL instead.
                NetworkService *svc = [[[NetworkService alloc] init] autorelease];
                NSError *err = nil;
                NSString *dataURL = [svc generateImageWithPrompt:prompt
                                                            model:imgModel
                                                            size:size
                                                       useTransit:useTransit
                                                       transitURL:transitURL
                                                         baseURL:providerBaseURL
                                                         provider:providerName
                                                          apiKey:providerKey
                                                            error:&err];
                if (dataURL.length > 0) {
                    // v261223-1: persist to Documents/genimg/<uuid>.<ext> right
                    // here on background thread (no base64 in Message.images).
                    NSString *fileName = nil;
                    NSString *savedFullPath = nil;
                    NSData *imgData = AIDecodeDataURLString(dataURL);
                    if (imgData.length > 0) {
                        NSString *ext = @"png";
                        AIMimeAndExtForImageData(imgData, NULL, &ext);
                        NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
                        NSString *docDir = dirs.count > 0 ? [dirs objectAtIndex:0] : nil;
                        NSString *genDir = [docDir stringByAppendingPathComponent:@"genimg"];
                        [[NSFileManager defaultManager] createDirectoryAtPath:genDir
                                                    withIntermediateDirectories:YES
                                                                     attributes:nil
                                                                          error:nil];
                        CFUUIDRef uuid = CFUUIDCreate(kCFAllocatorDefault);
                        CFStringRef uuidStr = uuid ? CFUUIDCreateString(kCFAllocatorDefault, uuid) : NULL;
                        NSString *baseName = uuidStr ? [NSString stringWithFormat:@"%@.%@", (NSString *)uuidStr, ext]
                                                    : [NSString stringWithFormat:@"gen_%llu.%@", (unsigned long long)[[NSDate date] timeIntervalSince1970], ext];
                        if (uuidStr) CFRelease(uuidStr);
                        if (uuid) CFRelease(uuid);
                        NSString *fullPath = [genDir stringByAppendingPathComponent:baseName];
                        if ([imgData writeToFile:fullPath atomically:YES]) {
                            fileName = baseName;
                            savedFullPath = fullPath;
                            // Make it immediately visible to get_image(source='recent_generated')
                            // even within this same tool round (index 1 = newest).
                            @synchronized(genPathsLive) {
                                if (![genPathsLive containsObject:fullPath]) {
                                    [genPathsLive insertObject:fullPath atIndex:0];
                                    if ([genPathsLive count] > 16) {
                                        [genPathsLive removeObjectsInRange:NSMakeRange(16, [genPathsLive count] - 16)];
                                    }
                                }
                            }
                        }
                    }
                    NSString *vDataURL = imgData ? AIVisionJPEGDataURLForImageData(imgData) : nil;
                    if (vDataURL) {
                        @synchronized(visionImages) {
                            if ([visionImages count] < 4) [visionImages addObject:vDataURL];
                        }
                    }
                    NSString *promptCopy = prompt;
                    NSString *fileNameCopy = fileName;
                    NSString *fullPathCopy = savedFullPath;
                    NSString *dataURLCopy = dataURL;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        // Plain captured locals: block copy retains them and
                        // block disposal releases them automatically under MRC.
                        if (fullPathCopy.length > 0) {
                            NSMutableArray *curPaths = [NSMutableArray arrayWithArray:
                                [self.contextGeneratedImagePaths isKindOfClass:[NSArray class]] ? self.contextGeneratedImagePaths : @[]];
                            if (![curPaths containsObject:fullPathCopy]) {
                                [curPaths insertObject:fullPathCopy atIndex:0];
                                if ([curPaths count] > 16) {
                                    [curPaths removeObjectsInRange:NSMakeRange(16, [curPaths count] - 16)];
                                }
                                self.contextGeneratedImagePaths = curPaths;
                            }
                        }
                        if (capturedGeneration != _streamGeneration || !self->_conversationID) {
                            [[Logger sharedLogger] info:@"NET ⊘ generate_image 结果丢弃（停止/切会话后过期）"];
                            return;
                        }
                        if (fileNameCopy.length > 0 &&
                            [self->_delegate respondsToSelector:@selector(networkService:didGenerateImageForConversationID:imageDataURL:fileName:)]) {
                            [self->_delegate networkService:self
                       didGenerateImageForConversationID:self->_conversationID
                                            imageDataURL:dataURLCopy
                                                fileName:fileNameCopy];
                        } else if ([self->_delegate respondsToSelector:@selector(networkService:didGenerateImageForConversationID:imageDataURL:)]) {
                            [self->_delegate networkService:self
                      didGenerateImageForConversationID:self->_conversationID
                                          imageDataURL:dataURLCopy];
                        }
                    });
                    NSString *genResultText = fileName
                        ? [NSString stringWithFormat:@"Image generated and saved to local storage (file %@) and displayed in the chat.%@",
                            fileName, vDataURL ? @" A copy is attached right after these tool results so you can view it now with your vision capability." : @""]
                        : @"Image generated and displayed in the chat, but local file write failed.";
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": genResultText
                        }];
                    }
                } else {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": [NSString stringWithFormat:@"Image generation failed: %@", err.localizedDescription ?: @"unknown error"]
                        }];
                    }
                }
                continue;
            }

            // === web_search (provider's OWN native search API) ===========
            // v261102-1: when the active provider has autonomousWebSearch
            // enabled, the AI calls `web_search` instead of `tavily_search`.
            // We POST to the provider's autonomousSearchURL (or a URL
            // derived from the chat base URL when none is configured),
            // using autonomousSearchKey or the chat's own apiKey.
            if ([fnName isEqualToString:@"web_search"]) {
                if (!autoWebSearchOn) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": @"Provider web_search (自主联网搜索) is currently OFF for this model entry. Do NOT retry web_search."
                        }];
                    }
                    continue;
                }
                NSData *argsData = [args dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *argsDict = _JSONObjectOrNil(argsData);  // v261204-2-FIX4: 类型守卫
                id queryRaw = [argsDict objectForKey:@"query"];
                NSString *query = [queryRaw isKindOfClass:[NSString class]] ? queryRaw : nil;
                // Some models may emit "search_query" (Zhipu schema).
                if (!query) {
                    id q2 = [argsDict objectForKey:@"search_query"];
                    query = [q2 isKindOfClass:[NSString class]] ? q2 : nil;
                }
                if (!query || query.length == 0) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": @"Error: missing 'query' argument"
                        }];
                    }
                    continue;
                }
                NSError *err = nil;
                NSString *resultText = [self _autonomousWebSearchWithQuery:query
                                                                       error:&err];
                if (err || resultText.length == 0) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": [NSString stringWithFormat:@"Web search failed: %@", err.localizedDescription ?: @"empty"]
                        }];
                    }
                } else {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": resultText
                        }];
                    }
                }
                continue;
            }

            // === fetch_url (provider's OWN native URL reader API) ========
            // v261102-1: autonomousURLRead → AI calls `fetch_url` to read
            // a web page. POST to autonomousFetchURL (or derived from chat
            // base URL) with {"url": "..."} body.
            if ([fnName isEqualToString:@"fetch_url"]) {
                NSData *argsData = [args dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *argsDict = _JSONObjectOrNil(argsData);  // v261204-2-FIX4: 类型守卫
                id urlRaw = [argsDict objectForKey:@"url"];
                NSString *urlStr = [urlRaw isKindOfClass:[NSString class]] ? urlRaw : nil;
                if (!urlStr || urlStr.length == 0) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": @"Error: missing 'url' argument"
                        }];
                    }
                    continue;
                }
                NSError *err = nil;
                NSString *resultText = nil;
                if (self.autonomousURLRead) {
                    resultText = [self _autonomousFetchURLWithURL:urlStr error:&err];
                }
                if (resultText.length == 0) {
                    // v261223-1: local HTTP fetch via mbedTLS (works on iOS 5/6
                    // TLS, no native API needed) — returns title, text AND
                    // page image URLs for get_image.
                    err = nil;
                    resultText = AILocalFetchURLText(urlStr, &err);
                }
                if (resultText.length == 0) {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": [NSString stringWithFormat:@"URL fetch failed: %@", err.localizedDescription ?: @"empty"]
                        }];
                    }
                } else {
                    @synchronized(toolResults) {
                        [toolResults addObject:@{
                            @"role": @"tool",
                            @"tool_call_id": callId ?: @"",
                            @"content": resultText
                        }];
                    }
                }
                continue;
            }

            // === tavily_search ============================================
            // Existing handler — search the web via Tavily.
            if (![fnName isEqualToString:@"tavily_search"]) {
                @synchronized(toolResults) {
                    [toolResults addObject:@{
                        @"role": @"tool",
                        @"tool_call_id": callId ?: @"",
                        @"content": [NSString stringWithFormat:@"Error: unknown tool %@", fnName]
                    }];
                }
                continue;
            }
            if (!enableTavilyToolsOn || tavilyKey.length == 0) {
                @synchronized(toolResults) {
                    [toolResults addObject:@{
                        @"role": @"tool",
                        @"tool_call_id": callId ?: @"",
                        @"content": @"Tavily search (输入框「联网搜索」开关) is currently OFF or no Tavily Key is configured. Do NOT retry tavily_search."
                    }];
                }
                continue;
            }
            NSData *argsData = [args dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *argsDict = _JSONObjectOrNil(argsData);  // v261204-2-FIX4: 类型守卫
            // Defensive: query might be NSNull if AI emits "query": null.
            id queryRaw = [argsDict objectForKey:@"query"];
            NSString *query = [queryRaw isKindOfClass:[NSString class]] ? queryRaw : nil;
            if (!query || query.length == 0) {
                @synchronized(toolResults) {
                    [toolResults addObject:@{
                        @"role": @"tool",
                        @"tool_call_id": callId ?: @"",
                        @"content": @"Error: missing 'query' argument"
                    }];
                }
                continue;
            }
            // v261024-19: NO @try — nil-check on searchResults instead.
            NetworkService *svc = [[[NetworkService alloc] init] autorelease];
            NSError *err = nil;
            NSArray *searchResults = [svc tavilySearchWithQuery:query
                                                          apiKey:tavilyKey
                                                     maxResults:tavilyMax
                                                     useTransit:useTransit
                                                      transitURL:transitURL
                                                          error:&err];
            if (err || !searchResults || [searchResults count] == 0) {
                @synchronized(toolResults) {
                    [toolResults addObject:@{
                        @"role": @"tool",
                        @"tool_call_id": callId ?: @"",
                        @"content": [NSString stringWithFormat:@"Search returned no results: %@", err.localizedDescription ?: @"empty"]
                    }];
                }
            } else {
                NSMutableString *contentStr = [NSMutableString string];
                [contentStr appendFormat:@"Search results for \"%@\" (%d):\n", query, (int)[searchResults count]];
                NSInteger i = 1;
                for (NSDictionary *r in searchResults) {
                    if (![r isKindOfClass:[NSDictionary class]]) continue;
                    [contentStr appendFormat:@"%d. %@\n   URL: %@\n   %@\n\n",
                        (int)i++,
                        [r objectForKey:@"title"] ?: @"",
                        [r objectForKey:@"url"] ?: @"",
                        [r objectForKey:@"content"] ?: @""];
                }
                // v261223-1: Tavily include_images URLs — model can view them
                // with get_image(url:...).
                NSArray *tavImgs = svc.lastTavilyImageURLs;
                if ([tavImgs isKindOfClass:[NSArray class]] && tavImgs.count > 0) {
                    [contentStr appendString:@"Related image URLs (call get_image with url to view an image):\n"];
                    NSUInteger shown = MIN((NSUInteger)8, [tavImgs count]);
                    for (NSUInteger ti = 0; ti < shown; ti++) {
                        id u = [tavImgs objectAtIndex:ti];
                        if ([u isKindOfClass:[NSString class]]) {
                            [contentStr appendFormat:@"%lu. %@\n", (unsigned long)(ti + 1), u];
                        }
                    }
                }
                @synchronized(toolResults) {
                    [toolResults addObject:@{
                        @"role": @"tool",
                        @"tool_call_id": callId ?: @"",
                        @"content": contentStr
                    }];
                }
            }
        }
        // Append tool results to messages.
        // v261103-5: FIX "tool call stops answering" bug — append a nudge
        // to the LAST tool result's content (not as a separate user msg,
        // which some models interpret as a new question). The nudge tells
        // the AI to produce a final answer. Without this, DeepSeek and
        // some other models see the tool results and generate EMPTY content
        // (they "think" but don't answer), triggering the "空回复" error.
        NSInteger trCount = [toolResults count];
        for (NSInteger ti = 0; ti < trCount; ti++) {
            NSMutableDictionary *tr = [NSMutableDictionary dictionaryWithDictionary:[toolResults objectAtIndex:ti]];
            if (ti == trCount - 1) {
                // Last tool result — append the nudge to its content.
                id rawC = [tr objectForKey:@"content"];
                NSString *origContent = [rawC isKindOfClass:[NSString class]] ? rawC : @"";
                NSString *nudged = [NSString stringWithFormat:
                    @"%@\n\n---\nPlease now provide your final answer to the user based on the above tool results (and any attached images).",
                    origContent];
                [tr setObject:nudged forKey:@"content"];
            }
            [newMessages addObject:tr];
        }

        // v261223-1: attach images collected by get_image / generate_image in a
        // follow-up user multimodal message (standard OpenAI image_url shape;
        // _buildAnthropicRequestBody converts image_url → base64 image block).
        if ([visionImages count] > 0) {
            NSMutableArray *parts = [NSMutableArray array];
            [parts addObject:@{@"type": @"text", @"text":
                @"[Images attached from the tool results above — view them directly with your vision capability.]"}];
            for (NSString *vdu in visionImages) {
                if ([vdu isKindOfClass:[NSString class]] && vdu.length > 0) {
                    [parts addObject:@{@"type": @"image_url", @"image_url": @{@"url": vdu}}];
                }
            }
            if (parts.count > 1) {
                [newMessages addObject:@{@"role": @"user", @"content": parts}];
            }
        }
        // NOTE: self.baseMessages is updated on the MAIN thread inside the
        // relaunch block AFTER generation check — prevents stale tool output
        // from polluting baseMessages when the user pressed Stop / switched chat.

        // v261103-1: REMOVED inline result summary ("[结果] %@\n\n").
        // 原逻辑: 当 showSearchResults toggle ON 时, 把 tool result content
        // 截 300 字内联输出到 _accumulated — 用户看到 JSON / 搜索结果摘要
        // 直接混在对话里。即使 toggle OFF, 模型仍可能 echo 工具返回的 JSON
        // 内容到自己的回复里。彻底解决:
        //   1. get_current_time / get_device_info 已改返回 PLAIN TEXT
        //   2. web_search / fetch_url 的 result 只发给模型, 不再内联到 chat
        //   3. 用户看到的只有 :::tool 灰框 (已搜索 / 已读取 / 已获取时间)
        // 旧的 showSearchResults toggle 不再读取 (用户即使打开也不显示),
        // 设置页那个 toggle 行后续可以移除。

        // v261102-1: per-tool "done" markers — always show (gated by
        // showToolCalls, same as the pre-call markers). Per spec:
        //   search    → 已搜索"xxx"
        //   fetch_url → 已读取 https://xxx.com/xxx...
        //   get_current_time → 已获取时间
        //   get_device_info   → 已获取设备简单信息
        //   generate_image    → 已生成图片
        //   (other)           → 已完成工具调用 fnName
        // We use the callId → toolCallAcc mapping (preserved above as
        // toolCallAcc) to find each tool's name + args, then emit the
        // matching done marker in a :::tool gray box.
        NSMutableArray *doneMarkers = [NSMutableArray array];
        BOOL showToolCallsDone = YES;
        if ([[NSUserDefaults standardUserDefaults] objectForKey:@"showToolCalls"]) {
            showToolCallsDone = [[NSUserDefaults standardUserDefaults] boolForKey:@"showToolCalls"];
        }
        if (showToolCallsDone) {
            for (NSDictionary *tc in toolCallAcc) {
                NSString *fnName = [tc objectForKey:@"name"] ?: @"";
                NSString *args = [tc objectForKey:@"arguments"] ?: @"{}";
                NSData *argsData = [args dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *argsDict = _JSONObjectOrNil(argsData) ?: @{};  // v261204-2-FIX4: 类型守卫
                NSString *m = nil;
                if ([fnName isEqualToString:@"tavily_search"] ||
                    [fnName isEqualToString:@"web_search"]) {
                    id q = [argsDict objectForKey:@"query"];
                    if (!q) q = [argsDict objectForKey:@"search_query"];
                    NSString *qs = [q isKindOfClass:[NSString class]] ? q : @"?";
                    m = [NSString stringWithFormat:@"\n:::tool\n已搜索“%@”\n:::\n", qs];
                } else if ([fnName isEqualToString:@"fetch_url"]) {
                    id u = [argsDict objectForKey:@"url"];
                    NSString *us = [u isKindOfClass:[NSString class]] ? u : @"?";
                    NSString *displayURL = us.length > 60
                        ? [NSString stringWithFormat:@"%@…", [us substringToIndex:60]]
                        : us;
                    m = [NSString stringWithFormat:@"\n:::tool\n已读取 %@\n:::\n", displayURL];
                } else if ([fnName isEqualToString:@"get_current_time"]) {
                    m = @"\n:::tool\n已获取时间\n:::\n";
                } else if ([fnName isEqualToString:@"get_device_info"]) {
                    m = @"\n:::tool\n已获取设备简单信息\n:::\n";
                } else if ([fnName isEqualToString:@"get_location"]) {
                    m = @"\n:::tool\n已获取位置\n:::\n";
                } else if ([fnName isEqualToString:@"get_image"]) {
                    m = @"\n:::tool\n已查看图片\n:::\n";
                } else if ([fnName isEqualToString:@"generate_image"]) {
                    m = @"\n:::tool\n已生成图片\n:::\n";
                } else {
                    m = [NSString stringWithFormat:@"\n:::tool\n已完成工具调用 %@\n:::\n", fnName];
                }
                if (m) [doneMarkers addObject:m];
            }
        }
        // Re-launch stream on main — segmented thinking: preserve
        // _accumulated so pre-tool-call text + markers stay visible.
        dispatch_async(dispatch_get_main_queue(), ^{
            // v261122-3: 代次校验 —— 工具执行期间若用户点了停止/切换会话，
            // generation 已递增，此时必须放弃重启流（否则"停止无效"且会串台）。
            if (capturedGeneration != _streamGeneration) {
                [[Logger sharedLogger] info:@"NET ⊘ tool-call relaunch 被取消（流代次已变）"];
                return;
            }
            self.baseMessages = newMessages;
            // v261103-1: append per-tool "done" markers (gray :::tool box)
            // — the ONLY visible artifact of the tool call. Tool result
            // content (JSON or text) is fed back to the model in the
            // messages array but NEVER shown in the chat bubble.
            if ([doneMarkers count] > 0) {
                for (NSString *m in doneMarkers) {
                    // v261215-b94 去重：与 calling marker 同源，避免跨轮重复
                    // 的"已搜索…"灰框堆叠（图 IMG_1121）。
                    if ([self->_accumulated rangeOfString:m].location == NSNotFound) {
                        [self->_accumulated appendString:m];
                    }
                }
                if ([self->_delegate respondsToSelector:@selector(networkService:didReceiveChunkForConversationID:fullText:)]) {
                    [self->_delegate networkService:self
                        didReceiveChunkForConversationID:self->_conversationID
                                             fullText:self->_accumulated];
                }
            }
            // v261025-13: DON'T clear _accumulated — toolCallRelaunch flag
            // tells _launchStreamWithMessages to preserve it.
            if (self->_toolCallAccumulators) [self->_toolCallAccumulators removeAllObjects];
            self.toolCallPending = NO;
            self.toolCallRelaunch = YES;
            [self _launchStreamWithMessages:self.baseMessages];
        });
        } // @autoreleasepool
    });
    // v261025-8: balance the [x copy] captures above — the block retains
    // them for the duration of the GCD work; these releases drop the
    // caller-side +1 (they previously leaked per tool-call round).
    [tavilyKey release];
    [transitURL release];
    [providerKey release];
    [providerName release];
    [providerBaseURL release];
    [genPathsSnap release];
    [userImgsSnap release];
}

// Expose the accumulated thinking text.
- (NSString *)accumulatedThinking { return [[_thinkingAccumulated copy] autorelease]; }

#pragma mark - SSE chunk parsing

- (void)_parseBufferedChunks
{
    [self _parseBufferedChunksForce:NO];
}

- (void)_parseBufferedChunksForce:(BOOL)force
{
    if (self.finishCallbackDelivered && !force) return;
    if ([_rawBuffer length] == 0) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _parseBufferedChunksForce:force];
        });
        return;
    }

    NSUInteger genAtStart = _streamGeneration;
    const uint8_t *bytes = (const uint8_t *)[_rawBuffer bytes];
    NSUInteger len = [_rawBuffer length];
    NSUInteger eventStart = 0;
    NSUInteger lineStart = 0;
    NSUInteger i = 0;

    // Strip UTF-8 BOM at stream head if present.
    if (len >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
        eventStart = lineStart = i = 3;
    }

    // Linear byte-space scan for SSE empty-line event boundaries. Only complete
    // event slices are decoded to NSString (never the whole pending buffer on
    // every chunk, which previously caused O(n^2) UTF-8 decode on slow streams).
    while (i < len) {
        uint8_t c = bytes[i];
        // Hold a trailing '\r' until the next byte arrives so a '\r'+'\n' pair
        // split across TCP packets is never misread as an empty line.
        if (c == '\r' && i + 1 >= len && !force) break;
        if (c == '\n' || c == '\r') {
            NSUInteger eolLen = (c == '\r' && i + 1 < len && bytes[i + 1] == '\n') ? 2 : 1;
            if (i == lineStart) {
                if (i > eventStart) {
                    NSData *evData = [NSData dataWithBytes:bytes + eventStart length:i - eventStart];
                    NSString *evStr = [[NSString alloc] initWithData:evData encoding:NSUTF8StringEncoding];
                    if (evStr) {
                        [self _processEventBlock:evStr];
                        [evStr release];
                    }
                }
                eventStart = lineStart = i + eolLen;
                if (_streamGeneration != genAtStart) {
                    // Aborted mid-parse (e.g. SSE error event): state already cleaned.
                    return;
                }
                if (self.streamSawTerminalMarker) {
                    // [DONE] / message_stop 所在事件已消费：先裁掉已解析字节（bytes/len 此后不再使用），
                    // 再立即关闭传输并完成，不继续扫描剩余字节，也不等服务端关 keep-alive 连接。
                    if (eventStart > 0) {
                        [_rawBuffer replaceBytesInRange:NSMakeRange(0, eventStart) withBytes:NULL length:0];
                    }
                    [self _finishStreamOnTerminalMarker];
                    return;
                }
            } else {
                lineStart = i + eolLen;
            }
            i += eolLen;
        } else {
            i++;
        }
    }

    if (force) {
        if (len > eventStart) {
            NSData *evData = [NSData dataWithBytes:bytes + eventStart length:len - eventStart];
            NSString *evStr = [[NSString alloc] initWithData:evData encoding:NSUTF8StringEncoding];
            if (evStr) {
                [self _processEventBlock:evStr];
                [evStr release];
            }
        }
        if (_streamGeneration == genAtStart) [_rawBuffer setLength:0];
        return;
    }

    if (eventStart > 0) {
        [_rawBuffer replaceBytesInRange:NSMakeRange(0, eventStart) withBytes:NULL length:0];
    }
    const NSUInteger kMaxPendingSSEBytes = 512 * 1024;
    if ([_rawBuffer length] > kMaxPendingSSEBytes) {
        NSError *parseError = [NSError errorWithDomain:@"iOS6AIChat"
            code:-1 userInfo:@{NSLocalizedDescriptionKey:
                @"响应格式异常或单个 SSE 事件过大，已停止解析"}];
        [self _abortStreamWithError:parseError];
    }
}

- (void)_processEventBlock:(NSString *)eventBlock
{
    if (self.finishCallbackDelivered || self.streamSawTerminalMarker) return;
    if (!eventBlock || [eventBlock length] == 0) return;
    if ([eventBlock rangeOfString:@"\r"].location != NSNotFound) {
        eventBlock = [eventBlock stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
        eventBlock = [eventBlock stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    }
    NSUInteger genAtBlockStart = _streamGeneration;
    NSArray *lines = [eventBlock componentsSeparatedByString:@"\n"];
    for (NSString *rawLine in lines) {
        if (_streamGeneration != genAtBlockStart || self.streamSawTerminalMarker) return;
        NSString *line = [rawLine stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceCharacterSet]];
        if (![line hasPrefix:@"data:"]) continue;

        NSString *payload = [line substringFromIndex:5];
        payload = [payload stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceCharacterSet]];
        if ([payload isEqualToString:@"[DONE]"]) {
            self.streamSawTerminalMarker = YES;
            return;
        }
        if (payload.length == 0) continue;

        NSData *json = [payload dataUsingEncoding:NSUTF8StringEncoding];
        NSError *err = nil;
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:json
                                                            options:0
                                                              error:&err];
        if (err || ![obj isKindOfClass:[NSDictionary class]]) continue;

        // v261025-8: Anthropic SSE events carry a top-level "type" field
        // and NO "choices" array — handle them before the OpenAI branch
        // (they'd otherwise fall through untouched).
        NSString *evtType = [obj objectForKey:@"type"];
        if ([evtType isKindOfClass:[NSString class]] && evtType.length > 0) {
            [self _processAnthropicEventObject:obj];
            continue;
        }

        NSArray *choices = [obj objectForKey:@"choices"];
        if (![choices isKindOfClass:[NSArray class]] || [choices count] == 0) {
            // OpenAI-compatible mid-stream error object (rate limit / overload):
            // previously ignored silently, leaving UI spinning until watchdog.
            id errObj = [obj objectForKey:@"error"];
            if (errObj && errObj != (id)[NSNull null]) {
                NSString *emsg = nil;
                if ([errObj isKindOfClass:[NSDictionary class]]) {
                    id m = [errObj objectForKey:@"message"];
                    if ([m isKindOfClass:[NSString class]]) emsg = m;
                } else if ([errObj isKindOfClass:[NSString class]]) {
                    emsg = (NSString *)errObj;
                }
                [[Logger sharedLogger] error:[NSString stringWithFormat:@"NET ✗ SSE error event — %@", emsg ?: @""]];
                NSError *se = [NSError errorWithDomain:@"iOS6AIChat" code:502
                    userInfo:@{NSLocalizedDescriptionKey: emsg.length > 0 ? emsg : @"上游流式返回错误"}];
                [self _abortStreamWithError:se];
                return;
            }
            continue;
        }
        id choice0Obj = [choices objectAtIndex:0];
        if (![choice0Obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *choice0 = (NSDictionary *)choice0Obj;
        NSDictionary *delta    = [choice0 objectForKey:@"delta"];
        if (![delta isKindOfClass:[NSDictionary class]]) continue;

        // === Content (the actual answer) ===
        NSString *content = [delta objectForKey:@"content"];
        if ([content isKindOfClass:[NSString class]] && content.length > 0) {
            [_accumulated appendString:content];
        }

        // === Reasoning / thinking ===
        NSString *reasoning = [delta objectForKey:@"reasoning_content"];
        if (![reasoning isKindOfClass:[NSString class]] || reasoning.length == 0) {
            reasoning = [delta objectForKey:@"reasoning"];
        }
        if (![reasoning isKindOfClass:[NSString class]] || reasoning.length == 0) {
            reasoning = [delta objectForKey:@"thinking"];
        }
        if (![reasoning isKindOfClass:[NSString class]] || reasoning.length == 0) {
            reasoning = [delta objectForKey:@"thinking_content"];
        }
        // v261122-1: 深度思考总闸 —— 关闭开关时丢弃服务端仍回吐的 reasoning，
        // 避免"开关关了却一直显示深度思考中"。
        if (_requestThinkingAllowed &&
            [reasoning isKindOfClass:[NSString class]] && reasoning.length > 0) {
            [_thinkingAccumulated appendString:reasoning];
            // v261126-3 / b82: 节流 thinking 全文拷贝+回调（120ms，配合下游 ≥150ms 刷新节流）。完整思考
            // 由 didFinish 从 accumulatedThinking 读取并附上，最终一致。
            NSTimeInterval thinkNow = [NSDate timeIntervalSinceReferenceDate];
            if (thinkNow - self.lastThinkEmitTs >= 0.12) {
                self.lastThinkEmitTs = thinkNow;
                if ([_delegate respondsToSelector:@selector(networkService:didReceiveThinkingForConversationID:thinkingText:)]) {
                    NSString *thinkCopy = [NSString stringWithString:_thinkingAccumulated];
                    [_delegate networkService:self
         didReceiveThinkingForConversationID:_conversationID
                                   thinkingText:thinkCopy];
                }
            }
        }

        // === Tool calls (function calls emitted by AI) ===
        NSArray *deltaToolCalls = [delta objectForKey:@"tool_calls"];
        if ([deltaToolCalls isKindOfClass:[NSArray class]]) {
            for (NSUInteger i = 0; i < [deltaToolCalls count]; i++) {
                NSDictionary *tc = [deltaToolCalls objectAtIndex:i];
                if (![tc isKindOfClass:[NSDictionary class]]) continue;
                id idxRawObj = [tc objectForKey:@"index"];
                NSInteger idx = [idxRawObj isKindOfClass:[NSNumber class]] ? [idxRawObj integerValue] : (NSInteger)i;
                // Get or create accumulator for this index.
                NSMutableDictionary *acc = nil;
                for (NSMutableDictionary *d in _toolCallAccumulators) {
                    if ([[d objectForKey:@"__index"] integerValue] == idx) {
                        acc = d;
                        break;
                    }
                }
                if (!acc) {
                    acc = [NSMutableDictionary dictionary];
                    [acc setObject:[NSNumber numberWithInteger:idx] forKey:@"__index"];
                    [acc setObject:[NSMutableString string] forKey:@"arguments"];
                    [_toolCallAccumulators addObject:acc];
                }
                // Update id / function name (only present on first chunk for the call).
                // Defensive: JSON null becomes NSNull singleton — guard
                // against storing NSNull (which would later crash
                // isEqualToString: in the tool dispatch).
                NSString *tcId = [tc objectForKey:@"id"];
                if ([tcId isKindOfClass:[NSString class]]) {
                    [acc setObject:tcId forKey:@"id"];
                }
                NSDictionary *fn = [tc objectForKey:@"function"];
                if ([fn isKindOfClass:[NSDictionary class]]) {
                    NSString *name = [fn objectForKey:@"name"];
                    if ([name isKindOfClass:[NSString class]]) {
                        [acc setObject:name forKey:@"name"];
                    }
                    NSString *argsDelta = [fn objectForKey:@"arguments"];
                    if ([argsDelta isKindOfClass:[NSString class]]) {
                        [[acc objectForKey:@"arguments"] appendString:argsDelta];
                    }
                }
            }
            // Notify the delegate that a tool call has been received.
            if ([_delegate respondsToSelector:@selector(networkService:didReceiveToolCallForConversationID:toolName:)]) {
                NSString *toolName = nil;
                if ([_toolCallAccumulators count] > 0) {
                    toolName = [[_toolCallAccumulators lastObject] objectForKey:@"name"];
                }
                [_delegate networkService:self
       didReceiveToolCallForConversationID:_conversationID
                                toolName:toolName ?: @"tavily_search"];
            }
        }

        // Push incremental content update to delegate (v261126-3 / b82: 节流 120ms，对齐下游刷新节流)。
        // 每个 SSE event 都全量拷贝 _accumulated 是 O(n²) 主线程开销；下游
        // 已有 ≥150ms 刷新节流，更密的中间全文拷贝大部分被浪费。didFinish 会
        // 用 _accumulated 发送最终全文，故节流不影响最终内容。
        NSTimeInterval chunkNow = [NSDate timeIntervalSinceReferenceDate];
        if (chunkNow - self.lastChunkEmitTs >= 0.12) {
            self.lastChunkEmitTs = chunkNow;
            if ([_delegate respondsToSelector:@selector(networkService:didReceiveChunkForConversationID:fullText:)]) {
                NSString *copy = [NSString stringWithString:_accumulated];
                [_delegate networkService:self
       didReceiveChunkForConversationID:_conversationID
                                fullText:copy];
            }
        }
    }
}

- (void)dealloc
{
    // v261103-25: 清理 mbedTLS 客户端
    if (_mbedtlsClient) { _mbedtlsClient.delegate = nil; [_mbedtlsClient cancel]; [_mbedtlsClient release]; }
    // v261103-19: 清理 NSURLSession (iOS 7+)
    if (_urlSession) { [_urlSession invalidateAndCancel]; [_urlSession release]; }
    if (_dataTask) { [_dataTask release]; }
    // v261103-20: 清理 CFNetwork stream (iOS 6)
    [self _cleanupCFStream];
    [_connection release];
    [_rawBuffer release];
    [_accumulated release];
    [_thinkingAccumulated release];
    [_conversationID release];
    [_lastError release];
    [_toolCallAccumulators release];
    [_pendingToolMessages release];
    [_transitURL release];
    [_baseURL release];
    [_provider release];
    [_apiKey release];
    [_model release];
    [_baseMessages release];
    [_tavilyKey release];
    [_lastTavilyImageURLs release];
    [_contextGeneratedImagePaths release];
    [_contextRecentUserImages release];
    // v261102-1: autonomous-URL copy properties.
    [_autonomousSearchURL release];
    [_autonomousSearchKey release];
    [_autonomousFetchURL release];
    [_autonomousFetchKey release];
    [super dealloc];
}

#pragma mark - Anthropic SSE events (v261025-8)

// Anthropic streams typed events:
//   data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"…"}}
//   data: {"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"…"}}
//   data: {"type":"message_stop"}
//   data: {"type":"error","error":{"message":"…"}}
//   content_block_start (tool_use) / input_json_delta / content_block_stop
//   are handled below for Anthropic tool use.
- (NSMutableDictionary *)_anthropicAccumulatorAtIndex:(NSInteger)idx create:(BOOL)create
{
    for (NSMutableDictionary *d in _toolCallAccumulators) {
        if ([d isKindOfClass:[NSMutableDictionary class]] &&
            [[d objectForKey:@"__index"] integerValue] == idx) {
            return d;
        }
    }
    if (!create) return nil;
    NSMutableDictionary *acc = [NSMutableDictionary dictionary];
    [acc setObject:[NSNumber numberWithInteger:idx] forKey:@"__index"];
    [acc setObject:[NSMutableString string] forKey:@"arguments"];
    [_toolCallAccumulators addObject:acc];
    return acc;
}

- (void)_processAnthropicEventObject:(NSDictionary *)obj
{
    NSString *evtType = [obj objectForKey:@"type"];
    if (![evtType isKindOfClass:[NSString class]]) return;

    if ([evtType isEqualToString:@"content_block_start"]) {
        NSDictionary *block = [obj objectForKey:@"content_block"];
        if (![block isKindOfClass:[NSDictionary class]]) return;
        if ([[block objectForKey:@"type"] isKindOfClass:[NSString class]] &&
            [[block objectForKey:@"type"] isEqualToString:@"tool_use"]) {
            id idxObjA = [obj objectForKey:@"index"];
            NSInteger idx = [idxObjA isKindOfClass:[NSNumber class]] ? [idxObjA integerValue] : 0;
            NSMutableDictionary *acc = [self _anthropicAccumulatorAtIndex:idx create:YES];
            id bid = [block objectForKey:@"id"];
            id bname = [block objectForKey:@"name"];
            if ([bid isKindOfClass:[NSString class]]) [acc setObject:bid forKey:@"id"];
            if ([bname isKindOfClass:[NSString class]]) [acc setObject:bname forKey:@"name"];
            [acc setObject:[NSMutableString string] forKey:@"arguments"];
            if ([_delegate respondsToSelector:@selector(networkService:didReceiveToolCallForConversationID:toolName:)]) {
                [_delegate networkService:self
       didReceiveToolCallForConversationID:_conversationID
                                toolName:[bname isKindOfClass:[NSString class]] ? bname : @"tool"];
            }
        }
        return;
    }

    if ([evtType isEqualToString:@"content_block_stop"]) {
        id idxObjS = [obj objectForKey:@"index"];
        NSInteger idx = [idxObjS isKindOfClass:[NSNumber class]] ? [idxObjS integerValue] : 0;
        NSMutableDictionary *acc = [self _anthropicAccumulatorAtIndex:idx create:NO];
        if (acc && [acc objectForKey:@"name"]) {
            id args = [acc objectForKey:@"arguments"];
            if (![args isKindOfClass:[NSString class]] || [(NSString *)args length] == 0) {
                [acc setObject:@"{}" forKey:@"arguments"];
            }
        }
        return;
    }

    if ([evtType isEqualToString:@"content_block_delta"]) {
        NSDictionary *delta = [obj objectForKey:@"delta"];
        if (![delta isKindOfClass:[NSDictionary class]]) return;
        id deltaTypeObj = [delta objectForKey:@"type"];
        NSString *deltaType = [deltaTypeObj isKindOfClass:[NSString class]] ? (NSString *)deltaTypeObj : nil;
        if ([deltaType isEqualToString:@"text_delta"]) {
            NSString *text = [delta objectForKey:@"text"];
            if ([text isKindOfClass:[NSString class]] && text.length > 0) {
                [_accumulated appendString:text];
                // v261126-3: 节流（同 OpenAI 路径）——避免每 delta 全文 O(n) 拷贝。
                NSTimeInterval chunkNow = [NSDate timeIntervalSinceReferenceDate];
                if (chunkNow - self.lastChunkEmitTs >= 0.12) {
                    self.lastChunkEmitTs = chunkNow;
                    if ([_delegate respondsToSelector:@selector(networkService:didReceiveChunkForConversationID:fullText:)]) {
                        NSString *copy = [NSString stringWithString:_accumulated];
                        [_delegate networkService:self
           didReceiveChunkForConversationID:_conversationID
                                    fullText:copy];
                    }
                }
            }
        } else if ([deltaType isEqualToString:@"thinking_delta"]) {
            // v261122-1: 深度思考总闸
            if (!_requestThinkingAllowed) return;
            NSString *think = [delta objectForKey:@"thinking"];
            if ([think isKindOfClass:[NSString class]] && think.length > 0) {
                [_thinkingAccumulated appendString:think];
                // v261126-3: 节流 thinking 全文拷贝（finish 保证最终一致）。
                NSTimeInterval thinkNow = [NSDate timeIntervalSinceReferenceDate];
                if (thinkNow - self.lastThinkEmitTs >= 0.12) {
                    self.lastThinkEmitTs = thinkNow;
                    if ([_delegate respondsToSelector:@selector(networkService:didReceiveThinkingForConversationID:thinkingText:)]) {
                        NSString *thinkCopy = [NSString stringWithString:_thinkingAccumulated];
                        [_delegate networkService:self
            didReceiveThinkingForConversationID:_conversationID
                                     thinkingText:thinkCopy];
                    }
                }
            }
        } else if ([deltaType isEqualToString:@"input_json_delta"]) {
            id idxObjD = [obj objectForKey:@"index"];
            NSInteger idx = [idxObjD isKindOfClass:[NSNumber class]] ? [idxObjD integerValue] : 0;
            NSString *partial = [delta objectForKey:@"partial_json"];
            if ([partial isKindOfClass:[NSString class]] && partial.length > 0) {
                NSMutableDictionary *acc = [self _anthropicAccumulatorAtIndex:idx create:YES];
                id cur = [acc objectForKey:@"arguments"];
                if (![cur isKindOfClass:[NSMutableString class]]) {
                    cur = [NSMutableString string];
                    [acc setObject:cur forKey:@"arguments"];
                }
                [(NSMutableString *)cur appendString:partial];
            }
        }
        return;
    }

    if ([evtType isEqualToString:@"message_stop"]) {
        // Like [DONE] — 置终端标记，由 _parseBufferedChunksForce 主循环立即走完成路径，
        // 不再继续解析后续事件，也不等服务端关闭 keep-alive 连接。
        self.streamSawTerminalMarker = YES;
        return;
    }

    if ([evtType isEqualToString:@"error"]) {
        NSDictionary *errObj = [obj objectForKey:@"error"];
        NSString *msg = nil;
        if ([errObj isKindOfClass:[NSDictionary class]]) {
            msg = [errObj objectForKey:@"message"];
        }
        if (![msg isKindOfClass:[NSString class]] || msg.length == 0) {
            msg = @"Anthropic 流式错误";
        }
        [[Logger sharedLogger] error:[NSString stringWithFormat:@"NET ✗ anthropic stream error — %@", msg]];
        NSError *err = [NSError errorWithDomain:@"iOS6AIChat"
                                          code:500
                                      userInfo:@{NSLocalizedDescriptionKey: msg}];
        [self _abortStreamWithError:err];
        return;
    }
}

#pragma mark - Non-stream JSON body fallback (v261025-8)

// 🔴 BUG FIX — "流式输出"关闭后回复全变空。The SSE parser only understands
// "data:" lines; a plain-JSON response body (stream:false from OpenAI-
// compatible servers, or Anthropic non-stream) accumulated NOTHING and the
// user saw "⚠️ 服务器返回了空回复". Parse the two plain-JSON shapes here:
//   OpenAI:    {choices:[{message:{content, reasoning_content}}]}
//   Anthropic: {content:[{type:"text"|"thinking", text|thinking}]}
// v261223-1: Parse OpenAI message.tool_calls / function_call and Anthropic
// tool_use blocks from a non-streaming JSON body into _toolCallAccumulators
// (same NSMutableDictionary shape the SSE parser builds).
- (void)_appendNonStreamToolCallWithID:(NSString *)callID
                                  name:(NSString *)name
                             arguments:(NSString *)argsString
                                 index:(NSInteger)index
{
    if (![name isKindOfClass:[NSString class]] || name.length == 0) return;
    if (![callID isKindOfClass:[NSString class]] || callID.length == 0) {
        callID = [NSString stringWithFormat:@"call_%ld_%lu", (long)index, (unsigned long)[_toolCallAccumulators count]];
    }
    if (![argsString isKindOfClass:[NSString class]] || argsString.length == 0) {
        argsString = @"{}";
    }
    NSInteger idx = index;
    for (NSMutableDictionary *d in _toolCallAccumulators) {
        if ([[d objectForKey:@"__index"] integerValue] == idx) {
            // Already exists (shouldn't happen in non-stream) — append to unique index
            idx++;
            break;
        }
    }
    NSMutableDictionary *acc = [NSMutableDictionary dictionary];
    [acc setObject:[NSNumber numberWithInteger:idx] forKey:@"__index"];
    [acc setObject:callID forKey:@"id"];
    [acc setObject:name forKey:@"name"];
    [acc setObject:[NSMutableString stringWithString:argsString] forKey:@"arguments"];
    [_toolCallAccumulators addObject:acc];
    if ([_delegate respondsToSelector:@selector(networkService:didReceiveToolCallForConversationID:toolName:)]) {
        [_delegate networkService:self
 didReceiveToolCallForConversationID:_conversationID
                          toolName:name];
    }
}

- (void)_tryParseNonStreamJSONBody:(NSData *)rawData
{
    if ([rawData length] == 0) return;
    NSString *bodyText = [[[NSString alloc] initWithData:rawData
                                                encoding:NSUTF8StringEncoding] autorelease];
    if (bodyText.length == 0) return;
    NSUInteger brace = [bodyText rangeOfString:@"{"].location;
    if (brace == NSNotFound || brace >= bodyText.length) return;
    if (brace > 0) bodyText = [bodyText substringFromIndex:brace];
    NSData *jd = [bodyText dataUsingEncoding:NSUTF8StringEncoding];
    if (!jd) return;
    id obj = [NSJSONSerialization JSONObjectWithData:jd options:0 error:NULL];
    if (![obj isKindOfClass:[NSDictionary class]]) return;

    // OpenAI non-stream shape.
    NSArray *choices = [obj objectForKey:@"choices"];
    if ([choices isKindOfClass:[NSArray class]] && [choices count] > 0) {
        NSDictionary *c0 = [choices objectAtIndex:0];
        if ([c0 isKindOfClass:[NSDictionary class]]) {
            NSDictionary *message = [c0 objectForKey:@"message"];
            if ([message isKindOfClass:[NSDictionary class]]) {
                id rawContent = [message objectForKey:@"content"];
                if ([rawContent isKindOfClass:[NSString class]] && [(NSString *)rawContent length] > 0) {
                    [_accumulated appendString:rawContent];
                } else if ([rawContent isKindOfClass:[NSArray class]]) {
                    for (id part in (NSArray *)rawContent) {
                        if ([part isKindOfClass:[NSDictionary class]]) {
                            id t = [(NSDictionary *)part objectForKey:@"text"];
                            if ([t isKindOfClass:[NSString class]]) [_accumulated appendString:t];
                        }
                    }
                }
                // v261122-1: 深度思考总闸
                NSString *reasoning = _requestThinkingAllowed ? [message objectForKey:@"reasoning_content"] : nil;
                if (![reasoning isKindOfClass:[NSString class]]) {
                    reasoning = _requestThinkingAllowed ? [message objectForKey:@"reasoning"] : nil;
                }
                if ([reasoning isKindOfClass:[NSString class]] && reasoning.length > 0) {
                    [_thinkingAccumulated appendString:reasoning];
                }
                NSArray *tcs = [message objectForKey:@"tool_calls"];
                if ([tcs isKindOfClass:[NSArray class]]) {
                    for (NSUInteger i = 0; i < [tcs count]; i++) {
                        id tcObj = [tcs objectAtIndex:i];
                        if (![tcObj isKindOfClass:[NSDictionary class]]) continue;
                        NSDictionary *tc = (NSDictionary *)tcObj;
                        NSDictionary *fn = [tc objectForKey:@"function"];
                        NSString *callID = [tc objectForKey:@"id"];
                        if ([fn isKindOfClass:[NSDictionary class]]) {
                            [self _appendNonStreamToolCallWithID:callID
                                                            name:[fn objectForKey:@"name"]
                                                       arguments:[fn objectForKey:@"arguments"]
                                                           index:(NSInteger)i];
                        }
                    }
                }
                NSDictionary *legacyFC = [message objectForKey:@"function_call"];
                if ([legacyFC isKindOfClass:[NSDictionary class]]) {
                    [self _appendNonStreamToolCallWithID:nil
                                                    name:[legacyFC objectForKey:@"name"]
                                               arguments:[legacyFC objectForKey:@"arguments"]
                                                   index:0];
                }
                [[Logger sharedLogger] info:@"NET ✓ non-stream JSON parsed (openai shape)"];
            }
        }
        return;
    }

    // Anthropic non-stream shape.
    NSArray *contentArr = [obj objectForKey:@"content"];
    if ([contentArr isKindOfClass:[NSArray class]] && [contentArr count] > 0) {
        NSInteger toolIdx = 0;
        for (id blockObj in contentArr) {
            if (![blockObj isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *block = (NSDictionary *)blockObj;
            id typeObj = [block objectForKey:@"type"];
            NSString *type = [typeObj isKindOfClass:[NSString class]] ? (NSString *)typeObj : nil;
            if ([type isEqualToString:@"text"]) {
                NSString *t = [block objectForKey:@"text"];
                if ([t isKindOfClass:[NSString class]]) [_accumulated appendString:t];
            } else if ([type isEqualToString:@"thinking"]) {
                if (!_requestThinkingAllowed) continue;
                NSString *t = [block objectForKey:@"thinking"];
                if ([t isKindOfClass:[NSString class]]) [_thinkingAccumulated appendString:t];
            } else if ([type isEqualToString:@"tool_use"]) {
                id input = [block objectForKey:@"input"];
                NSString *argsStr = nil;
                if (input && input != [NSNull null]) {
                    NSData *inData = [NSJSONSerialization dataWithJSONObject:input options:0 error:NULL];
                    if (inData) argsStr = [[[NSString alloc] initWithData:inData encoding:NSUTF8StringEncoding] autorelease];
                }
                [self _appendNonStreamToolCallWithID:[block objectForKey:@"id"]
                                                name:[block objectForKey:@"name"]
                                           arguments:argsStr ?: @"{}"
                                               index:toolIdx++];
            }
        }
        [[Logger sharedLogger] info:@"NET ✓ non-stream JSON parsed (anthropic shape)"];
    }
}


#pragma mark - Error helpers

// Pull a human-readable message out of a JSON error body. Handles the
// common upstream shapes: {"error": "msg"}, {"error": {"message": "msg"}},
// {"message": "msg"}, {"detail": "msg"}.
- (NSString *)_extractErrorMessageFromBody:(NSString *)bodyText
{
    // v261024-19: NO @try — every access is isKindOfClass-guarded.
    if (bodyText.length == 0) return nil;
    NSData *jd = [bodyText dataUsingEncoding:NSUTF8StringEncoding];
    if (!jd) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:jd options:0 error:NULL];
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    id errObj = [obj objectForKey:@"error"];
    if ([errObj isKindOfClass:[NSString class]]) return errObj;
    if ([errObj isKindOfClass:[NSDictionary class]]) {
        id msg = [errObj objectForKey:@"message"];
        if ([msg isKindOfClass:[NSString class]]) return msg;
    }
    for (NSString *key in @[@"message", @"detail"]) {
        id v = [obj objectForKey:key];
        if ([v isKindOfClass:[NSString class]]) return v;
    }
    return nil;
}

// Shared status-code guard for the synchronous (non-streaming) calls:
// returns YES when the response is an HTTP error. When it is, *error is
// filled with the status + extracted upstream detail.
- (BOOL)_checkHTTPError:(NSURLResponse *)resp data:(NSData *)data error:(NSError **)error
{
    if (![resp isKindOfClass:[NSHTTPURLResponse class]]) return NO;
    NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
    if (code >= 200 && code < 300) return NO;
    NSString *bodyText = data ? [[[NSString alloc] initWithData:data
                                                       encoding:NSUTF8StringEncoding] autorelease] : nil;
    NSString *detail = [self _extractErrorMessageFromBody:bodyText];
    if (detail.length == 0 && bodyText.length > 0) {
        detail = ([bodyText length] > 160) ? [bodyText substringToIndex:160] : bodyText;
    }
    NSString *msg = [NSString stringWithFormat:@"HTTP %d: %@",
                     (int)code,
                     detail.length > 0 ? detail : @"请求失败"];
    if (error) {
        *error = [NSError errorWithDomain:@"iOS6AIChat"
                                      code:code
                                  userInfo:@{NSLocalizedDescriptionKey: msg}];
    }
    return YES;
}

// v261223-1: mbedTLS synchronous helper — pure current-thread socket/TLS,
// no main-runloop dependency (avoids iOS 6 -1012 / -1200 and runloop hangs).
- (NSData *)_mbedSyncURLString:(NSString *)urlStr
                         method:(NSString *)method
                        headers:(NSDictionary *)headers
                           body:(NSData *)body
                        timeout:(NSTimeInterval)timeout
                       maxBytes:(NSUInteger)maxBytes
                 responseHeaders:(NSDictionary **)hdrsOut
                         status:(NSInteger *)statusOut
                          error:(NSError **)error
{
    NSString *clean = [urlStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    clean = [clean stringByReplacingOccurrencesOfString:@" " withString:@"%20"];
    NSURL *u = [NSURL URLWithString:clean];
    if (!u) {
        if (error) *error = [NSError errorWithDomain:@"iOS6AIChat" code:400 userInfo:@{NSLocalizedDescriptionKey:@"无效 URL"}];
        return nil;
    }
    NSInteger st = 0;
    NSError *netErr = nil;
    NSData *data = [MbedTLSHTTPClient syncDataWithURL:u
                                               method:method ?: @"GET"
                                              headers:headers
                                                 body:body
                                              timeout:timeout
                                             maxBytes:maxBytes
                                      responseHeaders:hdrsOut
                                           statusCode:&st
                                                error:&netErr];
    if (statusOut) *statusOut = st;
    if (netErr) {
        if (error) *error = netErr;
        return nil;
    }
    if (st < 200 || st >= 300) {
        if (error) *error = [self _httpErrorForStatus:st bodyData:data];
        return data;
    }
    return data;
}

- (NSError *)_httpErrorForStatus:(NSInteger)code bodyData:(NSData *)data
{
    NSString *bodyText = data ? [[[NSString alloc] initWithData:data
                                                       encoding:NSUTF8StringEncoding] autorelease] : nil;
    NSString *detail = [self _extractErrorMessageFromBody:bodyText];
    if (detail.length == 0 && bodyText.length > 0) {
        detail = ([bodyText length] > 160) ? [bodyText substringToIndex:160] : bodyText;
    }
    NSString *msg = [NSString stringWithFormat:@"HTTP %d: %@",
                     (int)code, detail.length > 0 ? detail : @"请求失败"];
    return [NSError errorWithDomain:@"iOS6AIChat"
                                 code:code
                             userInfo:@{NSLocalizedDescriptionKey: msg}];
}

#pragma mark - Provider → image API base URL (v261025-8)

// The image generation entry point resolves its upstream base: the
// caller's per-entry baseURL wins; this map is the fallback for callers
// that only know the provider. Providers WITHOUT a hosted image API
// (DeepSeek / Kimi / Anthropic / Ollama) return nil — the caller surfaces
// a clear error instead of a cryptic upstream 404.
+ (NSString *)_imageAPIBaseURLForProvider:(NSString *)provider
{
    if ([provider isEqualToString:ProviderIDZhipu]) {
        return @"https://open.bigmodel.cn/api/paas/v4";
    }
    if ([provider isEqualToString:ProviderIDOpenAI]) {
        return @"https://api.openai.com/v1";
    }
    // deepseek / kimi / anthropic / ollama / unknown → no image API.
    return nil;
}

// v261025-8: append the images/generations path to an image-API base.
// Bases that already end with a version segment (/v1, /v3, /v4) take the
// path directly; bare hosts get /v1/ inserted (OpenAI-style).
+ (NSString *)_imageGenTargetForBase:(NSString *)base
{
    if (![base isKindOfClass:[NSString class]] || base.length == 0) return nil;
    // v261116-19: 修复 trim bug — 只 trim 结尾 "/"，不能 trim "https://" 中的 "/"
    NSString *trimmed = base;
    while (trimmed.length > 0 && [trimmed hasSuffix:@"/"]) {
        trimmed = [trimmed substringToIndex:trimmed.length - 1];
    }
    if (trimmed.length == 0) return nil;
    if ([trimmed hasSuffix:@"/v1"] || [trimmed hasSuffix:@"/v3"] ||
        [trimmed hasSuffix:@"/v4"]) {
        return [trimmed stringByAppendingPathComponent:@"images/generations"];
    }
    return [trimmed stringByAppendingPathComponent:@"v1/images/generations"];
}

#pragma mark - iOS 6 TLS transit fallback (v261025-3)

// iOS 6 SecureTransport cannot complete TLS against Cloudflare's modern
// edge (min TLS 1.2 + modern cipher list / ECDSA-first certificates):
// the handshake dies during certificate negotiation and NSURLConnection
// reports -1012 (NSURLErrorUserCancelledAuthentication). The transit
// worker ALSO serves plain HTTP, which works end-to-end (verified in the
// field: an http transit request reached the worker and came back with
// the upstream's response body). Since the transit is the user's OWN
// relay carrying the user's OWN key, retrying over HTTP on a -1012 is an
// acceptable trade. This ONLY ever applies to TRANSIT URLs — never to
// direct third-party endpoints (their keys must stay on TLS).
+ (NSString *)_httpFallbackForURLString:(NSString *)s
{
    // v261025-12: fix off-by-one. Original used substringFromIndex:5
    // which kept the ':' (index 5 of "https:" IS the colon), producing
    // "http:://host" (malformed, double colon) → NSURL parsed an empty
    // host → -1004. The http fallback NEVER worked until now.
    if ([s isKindOfClass:[NSString class]] && [s hasPrefix:@"https://"]) {
        return [s stringByReplacingOccurrencesOfString:@"https://"
                                             withString:@"http://"];
    }
    return nil;
}

#pragma mark - Tavily web search (sync)

- (NSArray *)tavilySearchWithQuery:(NSString *)query
                            apiKey:(NSString *)apiKey
                       maxResults:(NSInteger)maxResults
                       useTransit:(BOOL)useTransit
                        transitURL:(NSString *)transitURL
                            error:(NSError **)error
{
    if (!query || query.length == 0) return nil;
    // v261103-2: Tavily search ALWAYS goes direct to api.tavily.com.
    // The transitWebSearch toggle has been removed — user testing showed
    // api.tavily.com is directly reachable from iOS 6 (no Cloudflare).
    NSString *endpoint = @"https://api.tavily.com/search";

    if (maxResults < 1) maxResults = 1;
    if (maxResults > 8) maxResults = 8;

    NSDictionary *body = @{
        @"api_key":     apiKey ?: @"",
        @"query":       query,
        @"max_results": @(maxResults),
        @"include_images": @YES
    };
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    if (!bodyData) return nil;

    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"SEARCH → POST %@ | q=%@… max=%ld", endpoint,
        ([query length] > 40 ? [NSString stringWithFormat:@"%@…", [query substringToIndex:40]] : query),
        (long)maxResults]];

    NSDate *t0 = [NSDate date];
    NSDictionary *hdrs = @{@"Content-Type": @"application/json", @"Accept": @"application/json"};
    NSInteger st = 0;
    NSError *netErr = nil;
    NSData *data = [self _mbedSyncURLString:endpoint
                                     method:@"POST"
                                    headers:hdrs
                                       body:bodyData
                                    timeout:35.0
                                   maxBytes:10 * 1024 * 1024
                                     responseHeaders:nil
                                     status:&st
                                      error:&netErr];
    NSTimeInterval dur = -[t0 timeIntervalSinceNow];
    if (netErr || st < 200 || st >= 300 || !data || data.length == 0) {
        NSError *outErr = netErr;
        if (!outErr && st != 0 && (st < 200 || st >= 300)) outErr = [self _httpErrorForStatus:st bodyData:data];
        if (!outErr) outErr = [NSError errorWithDomain:@"iOS6AIChat" code:500 userInfo:@{NSLocalizedDescriptionKey:@"搜索返回空响应"}];
        [[Logger sharedLogger] error:[NSString stringWithFormat:@"SEARCH ✗ %.1fs — %@", dur, outErr.localizedDescription ?: @"error"]];
        if (error) *error = outErr;
        return nil;
    }

    id jsonRaw = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    // v261204-2-FIX4: 顶层类型守卫（异常响应可能是 NSArray/NSNull）。
    NSDictionary *json = [jsonRaw isKindOfClass:[NSDictionary class]] ? jsonRaw : nil;
    NSArray *results = [json objectForKey:@"results"];
    if (![results isKindOfClass:[NSArray class]]) {
        NSString *bodyHead = [[[NSString alloc] initWithData:data
                                                    encoding:NSUTF8StringEncoding] autorelease];
        if (bodyHead.length > 160) bodyHead = [bodyHead substringToIndex:160];
        [[Logger sharedLogger] error:[NSString stringWithFormat:
            @"SEARCH ✗ %.1fs — 200 OK but no 'results' array (body head: %@)",
            dur, bodyHead.length > 0 ? bodyHead : @"(empty)"]];
        return nil;
    }
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"SEARCH ✓ %.1fs — %lu results, %lu bytes", dur,
        (unsigned long)[results count], (unsigned long)[data length]]];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:[results count]];
    for (NSDictionary *r in results) {
        if (![r isKindOfClass:[NSDictionary class]]) continue;
        id c = [r objectForKey:@"content"];
        id t = [r objectForKey:@"title"];
        id u = [r objectForKey:@"url"];
        NSDictionary *clean = @{
            @"title":   [t isKindOfClass:[NSString class]] ? t : @"",
            @"url":     [u isKindOfClass:[NSString class]] ? u : @"",
            @"content": [c isKindOfClass:[NSString class]] ? c : @""
        };
        [out addObject:clean];
    }
    // v261223-1: capture include_images URLs for get_image.
    id rawImages = [json objectForKey:@"images"];
    NSMutableArray *imgList = [NSMutableArray array];
    if ([rawImages isKindOfClass:[NSArray class]]) {
        for (id im in (NSArray *)rawImages) {
            NSString *u = nil;
            if ([im isKindOfClass:[NSString class]]) u = im;
            else if ([im isKindOfClass:[NSDictionary class]]) {
                id u2 = [(NSDictionary *)im objectForKey:@"url"];
                if ([u2 isKindOfClass:[NSString class]]) u = u2;
            }
            if (u.length > 0 && ![imgList containsObject:u]) [imgList addObject:u];
        }
    }
    self.lastTavilyImageURLs = imgList.count > 0 ? imgList : nil;
    return out;
}

#pragma mark - Model list fetch (sync)

- (NSArray *)listModelsWithUseTransit:(BOOL)useTransit
                             transitURL:(NSString *)transitURL
                              baseURL:(NSString *)baseURL
                              provider:(NSString *)provider
                               apiKey:(NSString *)apiKey
                                 error:(NSError **)error
{
    // v261103-2: always go direct to the provider's baseURL. The useTransit
    // parameter is kept for signature compat but ignored.
    NSString *base = baseURL;
    if (!base || base.length == 0) {
        base = @"https://api.openai.com";
    }
    // v261116-19: 修复 URL trim bug — 不能 trim 整个 URL 的 "/"
    // 旧代码 stringByTrimmingCharactersInSet:@"/" 会把 https:// 的双斜杠 trim 成单斜杠
    // 正确做法：只 trim 结尾的 "/"
    while (base.length > 0 && [base hasSuffix:@"/"]) {
        base = [base substringToIndex:base.length - 1];
    }
    // 如果 baseURL 已以 /v1 结尾，不再追加 /v1（避免 /v1/v1/models）
    NSString *endpoint;
    if ([base hasSuffix:@"/v1"] || [base hasSuffix:@"/v3"] || [base hasSuffix:@"/v4"]) {
        endpoint = [base stringByAppendingPathComponent:@"models"];
    } else {
        endpoint = [base stringByAppendingPathComponent:@"v1/models"];
    }

    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"MODELS → GET %@", endpoint]];
    NSDate *t0 = [NSDate date];

    NSInteger st = 0;
    NSError *netErr = nil;
    NSMutableDictionary *mhdr = [NSMutableDictionary dictionaryWithDictionary:@{@"Accept": @"application/json"}];
    if (apiKey.length > 0) [mhdr setObject:[NSString stringWithFormat:@"Bearer %@", apiKey] forKey:@"Authorization"];
    NSData *data = [self _mbedSyncURLString:endpoint
                                     method:@"GET"
                                    headers:mhdr
                                       body:nil
                                    timeout:20.0
                                   maxBytes:8 * 1024 * 1024
                                     responseHeaders:nil
                                     status:&st
                                      error:&netErr];
    NSTimeInterval dur = -[t0 timeIntervalSinceNow];
    if (netErr || st < 200 || st >= 300 || !data || data.length == 0) {
        NSError *outErr = netErr;
        if (!outErr && st != 0 && (st < 200 || st >= 300)) outErr = [self _httpErrorForStatus:st bodyData:data];
        if (!outErr) outErr = [NSError errorWithDomain:@"iOS6AIChat" code:500 userInfo:@{NSLocalizedDescriptionKey:@"模型列表返回空响应"}];
        [[Logger sharedLogger] error:[NSString stringWithFormat:@"MODELS ✗ %.1fs — %@", dur, outErr.localizedDescription ?: @"error"]];
        if (error) *error = outErr;
        return nil;
    }
    id jsonRaw = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    // v261204-2-FIX4: 顶层类型守卫。
    NSDictionary *json = [jsonRaw isKindOfClass:[NSDictionary class]] ? jsonRaw : nil;
    NSArray *models = [json objectForKey:@"data"];
    if (![models isKindOfClass:[NSArray class]]) {
        [[Logger sharedLogger] error:@"MODELS ✗ 200 OK but no 'data' array"];
        return nil;
    }
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"MODELS ✓ %.1fs — %lu models", dur, (unsigned long)[models count]]];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:[models count]];
    for (NSDictionary *m in models) {
        if (![m isKindOfClass:[NSDictionary class]]) continue;
        NSString *mid = [m objectForKey:@"id"];
        if ([mid isKindOfClass:[NSString class]] && mid.length > 0) {
            [out addObject:mid];
        }
    }
    return out;
}

#pragma mark - Transit server's own model list (sync, v261025-3)

// GET {transitURL}/v1/transit/models
//   Returns: {"enabled": true/false, "models": ["glm-4-flash", ...]}
//
// The transit server exposes its OWN model list (configured via
// TRANSIT_MODELS_ENABLED + TRANSIT_MODELS env vars on the server side).
// This is independent from the upstream's /v1/models — the user opens
// "transit default model" in settings, this method is called to fetch
// the server-bundled models, which then get added to the app's local
// Model management under source="transit".
//
// Returns NSDictionary with keys:
//   enabled (NSNumber bool) — whether the transit server has any bundled models
//   models  (NSArray of NSString) — the model id list (empty if disabled)
// Returns nil + *error on network/HTTP/parse failure.
- (NSDictionary *)transitModelsAtTransitURL:(NSString *)transitURL
                                      error:(NSError **)error
{
    NSString *base = transitURL;
    if (!base || base.length == 0) {
        base = @"https://ai-transit.awa.lat";
    }
    NSString *endpoint = [base stringByTrimmingCharactersInSet:
                          [NSCharacterSet characterSetWithCharactersInString:@"/"]];
    endpoint = [endpoint stringByAppendingPathComponent:@"v1/transit/models"];

    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"TRANSIT-MODELS → GET %@", endpoint]];
    NSDate *t0 = [NSDate date];

    NSInteger st = 0;
    NSError *netErr = nil;
    NSData *data = [self _mbedSyncURLString:endpoint
                                     method:@"GET"
                                    headers:@{@"Accept": @"application/json"}
                                       body:nil
                                    timeout:20.0
                                   maxBytes:4 * 1024 * 1024
                                     responseHeaders:nil
                                     status:&st
                                      error:&netErr];
    NSTimeInterval dur = -[t0 timeIntervalSinceNow];
    if (netErr || st < 200 || st >= 300 || !data || data.length == 0) {
        NSError *outErr = netErr;
        if (!outErr && st != 0 && (st < 200 || st >= 300)) outErr = [self _httpErrorForStatus:st bodyData:data];
        if (!outErr) outErr = [NSError errorWithDomain:@"iOS6AIChat" code:500 userInfo:@{NSLocalizedDescriptionKey:@"中转模型列表返回空响应"}];
        [[Logger sharedLogger] error:[NSString stringWithFormat:@"TRANSIT-MODELS ✗ %.1fs — %@", dur, outErr.localizedDescription ?: @"error"]];
        if (error) *error = outErr;
        return nil;
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:[NSDictionary class]]) {
        [[Logger sharedLogger] error:@"TRANSIT-MODELS ✗ 200 OK but not a JSON object"];
        return nil;
    }
    id enabledObj = [json objectForKey:@"enabled"];
    BOOL enabled = [enabledObj respondsToSelector:@selector(boolValue)] ? [enabledObj boolValue] : NO;
    NSArray *rawModels = [json objectForKey:@"models"];
    if (![rawModels isKindOfClass:[NSArray class]]) rawModels = @[];
    NSMutableArray *models = [NSMutableArray arrayWithCapacity:[rawModels count]];
    for (id m in rawModels) {
        if ([m isKindOfClass:[NSString class]] && [(NSString *)m length] > 0) {
            [models addObject:m];
        }
    }
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"TRANSIT-MODELS ✓ %.1fs — enabled=%d count=%lu",
        dur, (int)enabled, (unsigned long)[models count]]];
    return [NSDictionary dictionaryWithObjectsAndKeys:
            [NSNumber numberWithBool:enabled], @"enabled",
            models, @"models",
            nil];
}

#pragma mark - Image generation (sync)

// Legacy entry point — delegates to the full-control variant without a
// per-entry baseURL (falls back to the provider map).
- (NSString *)generateImageWithPrompt:(NSString *)prompt
                                 model:(NSString *)model
                                 size:(NSString *)size
                            useTransit:(BOOL)useTransit
                            transitURL:(NSString *)transitURL
                              provider:(NSString *)provider
                               apiKey:(NSString *)apiKey
                                 error:(NSError **)error
{
    return [self generateImageWithPrompt:prompt
                                   model:model
                                   size:size
                              useTransit:useTransit
                              transitURL:transitURL
                                baseURL:nil
                              provider:provider
                               apiKey:apiKey
                                 error:error];
}

// v261025-8: full-control variant. `baseURL` is the image model entry's own
// endpoint (from ModelManagement); nil/empty falls back to the provider
// map. Image gen ALWAYS routes through the transit — iOS 6 TLS can't
// reach api.openai.com / open.bigmodel.cn directly.
- (NSString *)generateImageWithPrompt:(NSString *)prompt
                                 model:(NSString *)model
                                 size:(NSString *)size
                            useTransit:(BOOL)useTransit
                            transitURL:(NSString *)transitURL
                              baseURL:(NSString *)baseURL
                              provider:(NSString *)provider
                               apiKey:(NSString *)apiKey
                                 error:(NSError **)error
{
    if (!prompt || prompt.length == 0) return nil;
    if (!size || size.length == 0) size = @"1024x1024";
    if (!model || model.length == 0) {
        // Default per provider.
        if ([provider isEqualToString:ProviderIDZhipu]) {
            model = @"cogview-3plus";
        } else {
            model = @"gpt-image-1";
        }
    }

    // Resolve the upstream image API base: explicit per-entry baseURL
    // wins; otherwise the provider map. Providers without an image API
    // fail fast with a clear message.
    NSString *imageBase = nil;
    if ([baseURL isKindOfClass:[NSString class]] && baseURL.length > 0) {
        imageBase = baseURL;
    } else {
        imageBase = [NetworkService _imageAPIBaseURLForProvider:provider];
    }
    if (!imageBase) {
        if (error) {
            *error = [NSError errorWithDomain:@"iOS6AIChat"
                                          code:400
                                      userInfo:@{NSLocalizedDescriptionKey:
                  @"该提供商没有生图 API（建议用智谱 CogView 或 OpenAI）"}];
        }
        return nil;
    }
    NSString *imageTarget = [NetworkService _imageGenTargetForBase:imageBase];
    if (!imageTarget) {
        if (error) {
            *error = [NSError errorWithDomain:@"iOS6AIChat"
                                          code:400
                                      userInfo:@{NSLocalizedDescriptionKey: @"无效的生图 BaseURL"}];
        }
        return nil;
    }

    // v261103-3: image gen ALWAYS goes direct to the provider's image API.
    // The proxy URL option was removed from settings — user testing showed
    // transit/proxy doesn't help (OpenAI geo-blocks regardless of proxy
    // location, and the default transit server was in a blocked region).
    // Direct connection lets providers like Zhipu (cogview) work fine;
    // OpenAI image gen may fail with geo-block, which is a provider-side
    // issue the user solves by choosing a non-blocking provider.
    NSString *endpoint = imageTarget;

    // Build body — per model family:
    //   dall-e-*:  {model, prompt, n, size, response_format=b64_json}
    //   gpt-image-*: {model, prompt, n, size}  (b64 by default; rejects
    //               response_format)
    //   cogview-*: {model, prompt}             (zhipu accepts only these;
    //               size unsupported on cogview-3plus)
    BOOL isDallE = [model hasPrefix:@"dall-e"];
    BOOL isGptImage = [model hasPrefix:@"gpt-image"];
    BOOL isOpenAIModel = isDallE || isGptImage;
    NSMutableDictionary *body = [NSMutableDictionary dictionaryWithDictionary:@{
        @"model":    model,
        @"prompt":   prompt
    }];
    if (isOpenAIModel) {
        [body setObject:@(1) forKey:@"n"];
        [body setObject:size forKey:@"size"];
        if (isDallE) {
            [body setObject:@"b64_json" forKey:@"response_format"];
        }
    }

    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    if (!bodyData) return nil;

    NSMutableDictionary *mhdr = [NSMutableDictionary dictionaryWithDictionary:@{
        @"Content-Type": @"application/json",
        @"Accept": @"application/json"
    }];
    if (apiKey.length > 0) {
        [mhdr setObject:[NSString stringWithFormat:@"Bearer %@", apiKey] forKey:@"Authorization"];
    }
    NSInteger st = 0;
    NSError *netErr = nil;
    NSData *data = [self _mbedSyncURLString:endpoint
                                     method:@"POST"
                                    headers:mhdr
                                       body:bodyData
                                    timeout:120.0
                                   maxBytes:24 * 1024 * 1024
                                     responseHeaders:nil
                                     status:&st
                                      error:&netErr];
    if (netErr) {
        if (error) *error = netErr;
        return nil;
    }
    if (st < 200 || st >= 300) {
        if (error) *error = [self _httpErrorForStatus:st bodyData:data];
        return nil;
    }
    if (!data || data.length == 0) {
        if (error) *error = [NSError errorWithDomain:@"iOS6AIChat" code:500 userInfo:@{NSLocalizedDescriptionKey:@"生图接口返回空响应"}];
        return nil;
    }

    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:[NSDictionary class]]) {
        if (error) *error = [NSError errorWithDomain:@"iOS6AIChat" code:500 userInfo:@{NSLocalizedDescriptionKey:@"生图响应不是有效 JSON"}];
        return nil;
    }
    NSArray *dataArr = [json objectForKey:@"data"];
    if (![dataArr isKindOfClass:[NSArray class]] || [dataArr count] == 0) {
        NSDictionary *errDict = [json objectForKey:@"error"];
        NSString *errMsg = nil;
        if ([errDict isKindOfClass:[NSDictionary class]]) {
            id m = [errDict objectForKey:@"message"];
            if ([m isKindOfClass:[NSString class]]) errMsg = m;
        } else if ([errDict isKindOfClass:[NSString class]]) {
            errMsg = (NSString *)errDict;
        }
        if (error) {
            *error = [NSError errorWithDomain:@"iOS6AIChat" code:500
                                    userInfo:@{NSLocalizedDescriptionKey: errMsg ?: @"生图响应缺少 data 数据"}];
        }
        return nil;
    }
    NSDictionary *firstResult = [dataArr objectAtIndex:0];
    if (![firstResult isKindOfClass:[NSDictionary class]]) return nil;
    NSString *b64 = [firstResult objectForKey:@"b64_json"];
    if ([b64 isKindOfClass:[NSString class]] && b64.length > 0) {
        NSData *rawImg = [NSData dataFromBase64String:b64];
        NSString *mime = @"image/png";
        if (rawImg.length > 0) AIMimeAndExtForImageData(rawImg, &mime, NULL);
        return [NSString stringWithFormat:@"data:%@;base64,%@", mime, b64];
    }
    // URL result: try direct download via mbedTLS first (works on iOS 5/6 TLS
    // and avoids relying on the public transit server).
    NSString *imgURL = [firstResult objectForKey:@"url"];
    if (![imgURL isKindOfClass:[NSString class]] || imgURL.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"iOS6AIChat"
                                          code:500
                                      userInfo:@{NSLocalizedDescriptionKey: @"Image gen response missing both b64_json and url"}];
        }
        return nil;
    }
    NSInteger imgStatus = 0;
    NSError *directErr = nil;
    NSData *directData = [self _mbedSyncURLString:imgURL
                                           method:@"GET"
                                          headers:@{@"User-Agent": @"Mozilla/5.0", @"Accept": @"image/*,*/*;q=0.8"}
                                             body:nil
                                          timeout:40.0
                                         maxBytes:24 * 1024 * 1024
                                           responseHeaders:nil
                                           status:&imgStatus
                                            error:&directErr];
    if (directData.length > 0 && !directErr && imgStatus >= 200 && imgStatus < 300) {
        NSString *mime = nil;
        AIMimeAndExtForImageData(directData, &mime, NULL);
        NSString *b64Direct = [directData base64String];
        if (b64Direct.length > 0) {
            return [NSString stringWithFormat:@"data:%@;base64,%@", mime, b64Direct];
        }
    }
    return [self fetchImageURLViaTransit:imgURL transitURL:transitURL error:error];
}

- (NSString *)fetchImageURLViaTransit:(NSString *)imageURL
                            transitURL:(NSString *)transitURL
                                error:(NSError **)error
{
    if (!imageURL || imageURL.length == 0) return nil;
    NSString *base = transitURL;
    if (!base || base.length == 0) {
        base = @"https://ai-transit.awa.lat";
    }
    base = [base stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"/"]];
    // URL-encode the image URL as a query param (escape ?, &, =, +, # so the
    // target URL's own query string is not split into separate params).
    CFStringRef escRef = CFURLCreateStringByAddingPercentEscapes(kCFAllocatorDefault,
                                                                 (CFStringRef)imageURL,
                                                                 NULL,
                                                                 CFSTR("?&=+#"),
                                                                 kCFStringEncodingUTF8);
    NSString *encodedURL = escRef ? [(NSString *)escRef autorelease] : imageURL;
    if (!escRef) encodedURL = [imageURL stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    NSString *endpoint = [NSString stringWithFormat:@"%@/v1/fetch_image?url=%@", base, encodedURL];

    NSInteger st = 0;
    NSError *netErr = nil;
    NSDictionary *respHdrs = nil;
    NSData *data = [self _mbedSyncURLString:endpoint
                                     method:@"GET"
                                    headers:@{@"Accept": @"image/*,*/*;q=0.8"}
                                       body:nil
                                    timeout:40.0
                                   maxBytes:24 * 1024 * 1024
                                     responseHeaders:&respHdrs
                                     status:&st
                                      error:&netErr];
    if (netErr) {
        if (error) *error = netErr;
        return nil;
    }
    if (!data || data.length == 0) return nil;
    // v261116-19: 嗅探 magic bytes — transit 可能返回 HTML 错误页被当作 PNG
    const unsigned char *imgBytes = [data bytes];
    NSUInteger imgLen = [data length];
    BOOL isPNG  = (imgLen >= 8 && imgBytes[0]==0x89 && imgBytes[1]==0x50 && imgBytes[2]==0x4E && imgBytes[3]==0x47);
    BOOL isJPEG = (imgLen >= 3 && imgBytes[0]==0xFF && imgBytes[1]==0xD8 && imgBytes[2]==0xFF);
    BOOL isGIF  = (imgLen >= 6 && imgBytes[0]==0x47 && imgBytes[1]==0x49 && imgBytes[2]==0x46);
    if (!isPNG && !isJPEG && !isGIF) {
        NSString *prev = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease] ?: @"<binary>";
        if (prev.length > 200) prev = [prev substringToIndex:200];
        [[Logger sharedLogger] warn:[NSString stringWithFormat:@"imggen transit ✗ not image (%luB, starts: %@)", (unsigned long)imgLen, prev]];
        if (error) *error = [NSError errorWithDomain:@"iOS6AIChat" code:500 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"生图服务返回非图片数据: %@", prev]}];
        return nil;
    }
    NSString *b64 = [data base64String];
    if (!b64 || b64.length == 0) return nil;
    // v261116-19: 根据 magic bytes 确定 MIME（不再盲目默认 image/png）
    NSString *mimeType = isJPEG ? @"image/jpeg" : (isGIF ? @"image/gif" : @"image/png");
    NSString *ct = [respHdrs objectForKey:@"Content-Type"] ?: [respHdrs objectForKey:@"content-type"];
    if ([ct isKindOfClass:[NSString class]] && [ct hasPrefix:@"image/"]) {
        NSRange semi = [ct rangeOfString:@";"];
        mimeType = (semi.location != NSNotFound) ? [ct substringToIndex:semi.location] : ct;
    }
    return [NSString stringWithFormat:@"data:%@;base64,%@", mimeType, b64];
}

// v261025-12: Synchronous request via ASYNC transport (delegate +
// semaphore). Replaces +[NSURLConnection sendSynchronousRequest:]
// which fails with -1012 on iOS 6 from GCD background threads (TLS
// handshake / cert-chain evaluation needs a running runloop; bare GCD
// threads don't pump one, so CFNetwork cancels → -1012). This helper
// schedules the connection on the MAIN runloop (same one the streaming
// chat path uses, proven to work), then either pumps the main runloop
// (if called ON main) or blocks on a semaphore (if called from a
// background queue). Callers keep their existing synchronous call-site
// semantics. The -1012 → http fallback loop in each caller is preserved
// unchanged — only the inner transport call is replaced.
+ (NSData *)_syncSendRequest:(NSURLRequest *)req
                    response:(NSURLResponse **)outResp
                       error:(NSError **)outErr {
    if (outResp) *outResp = nil;
    if (outErr) *outErr = nil;
    if (!req || !req.URL) {
        if (outErr) *outErr = [NSError errorWithDomain:@"iOS6AIChat" code:400
                                          userInfo:@{NSLocalizedDescriptionKey: @"无效请求"}];
        return nil;
    }
    NSTimeInterval to = req.timeoutInterval > 0 ? MIN(req.timeoutInterval, 120.0) : 60.0;
    NSInteger status = 0;
    NSDictionary *hdrs = nil;
    NSError *err = nil;
    // Pure current-thread socket+TLS transport: no main-runloop or semaphore
    // dependency, so it can never deadlock regardless of calling thread.
    NSData *body = [MbedTLSHTTPClient syncDataWithURL:req.URL
                                               method:req.HTTPMethod ?: @"GET"
                                              headers:req.allHTTPHeaderFields
                                                 body:req.HTTPBody
                                              timeout:to
                                             maxBytes:32 * 1024 * 1024
                                      responseHeaders:&hdrs
                                           statusCode:&status
                                                error:&err];
    if (outResp) {
        *outResp = [[[NSHTTPURLResponse alloc] initWithURL:req.URL
                                               statusCode:status
                                              HTTPVersion:@"HTTP/1.1"
                                             headerFields:hdrs] autorelease];
    }
    if (err && outErr) *outErr = err;
    return body;
}

// v261102-1: Autonomous web search (provider's OWN native search API).
// POSTs to autonomousSearchURL when set; otherwise derives the endpoint
// from the chat's own baseURL by stripping `/chat/completions` (or
// `/v1/chat/completions`) and appending `/web_search` (智谱-style) — the
// caller can override the URL in provider-edit if their vendor uses a
// different path (e.g. DeepSeek's `/tools/search`).
// The body is a UNION of Zhipu + DeepSeek schemas so a single call works
// against either:
//   { query, search_query, search_engine:"search_std",
//     search_intent:false, count:5, need_content:true }
// Both APIs ignore unknown fields, so this is safe.
// Auth: autonomousSearchKey when set; otherwise the chat's own apiKey.
// Returns the assembled text fed back to the model as the tool result
// (titles + URLs + snippets, truncated to ~6000 chars to keep token
// cost reasonable). Returns nil + *error on failure.
- (NSString *)_autonomousWebSearchWithQuery:(NSString *)query error:(NSError **)error
{
    if (!query || query.length == 0) return nil;
    NSString *endpoint = self.autonomousSearchURL;
    if (![endpoint isKindOfClass:[NSString class]] || endpoint.length == 0) {
        // Derive from the chat baseURL + provider template:
        //   zhipu:    strip /chat/completions → append /web_search
        //   deepseek: strip /chat/completions → append /tools/search
        //   others:   strip /chat/completions → append /web_search (default OpenAI-compat)
        NSString *base = self.baseURL;
        if (![base isKindOfClass:[NSString class]] || base.length == 0) {
            if (error) *error = [NSError errorWithDomain:@"iOS6AIChat" code:400
                userInfo:@{NSLocalizedDescriptionKey: @"自主搜索未配置 URL 且无 baseURL 可推导"}];
            return nil;
        }
        NSString *trimmed = [base stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"/"]];
        // Strip trailing /chat/completions or /v1/chat/completions.
        if ([trimmed hasSuffix:@"/chat/completions"]) {
            trimmed = [trimmed substringToIndex:trimmed.length - @"/chat/completions".length];
        } else if ([trimmed hasSuffix:@"/v1/chat/completions"]) {
            trimmed = [trimmed substringToIndex:trimmed.length - @"/v1/chat/completions".length];
        }
        // Provider-specific path suffix (DeepSeek's API uses /tools/search
        // instead of /web_search; Kimi also uses /tools/search).
        // v261103-10: Kimi (api.moonshot.cn) uses /v1/tools/search and
        // /v1/tools/fetch — same pattern as DeepSeek.
        NSString *suffix = ([self.provider isEqualToString:ProviderIDDeepSeek] ||
                           [self.provider isEqualToString:ProviderIDKimi])
            ? @"tools/search"
            : @"web_search";
        endpoint = [trimmed stringByAppendingPathComponent:suffix];
    }
    NSString *apiKey = self.autonomousSearchKey;
    if (![apiKey isKindOfClass:[NSString class]] || apiKey.length == 0) {
        apiKey = self.apiKey;
    }
    // Body: union of Zhipu + DeepSeek + Kimi schemas (each API ignores
    // unknown fields).
    //   Zhipu:    { search_query, search_engine, search_intent, count, content_size }
    //   DeepSeek: { query, count, need_content }
    //   Kimi:     { text_query, limit, include_content, timeout_seconds }
    NSDictionary *body = @{
        @"query":           query,
        @"search_query":    query,
        @"text_query":      query,
        @"search_engine":   @"search_std",
        @"search_intent":   @(NO),
        @"count":           @(5),
        @"limit":           @(5),
        @"need_content":    @(YES),
        @"include_content": @(YES),
        @"timeout_seconds": @(30)
    };
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    if (!bodyData) return nil;
    NSURL *url = [NSURL URLWithString:endpoint];
    if (!url) {
        if (error) *error = [NSError errorWithDomain:@"iOS6AIChat" code:400
            userInfo:@{NSLocalizedDescriptionKey: @"自主搜索 URL 无效"}];
        return nil;
    }
    NSMutableDictionary *shdr = [NSMutableDictionary dictionaryWithDictionary:@{@"Content-Type": @"application/json"}];
    if (apiKey.length > 0) [shdr setObject:[NSString stringWithFormat:@"Bearer %@", apiKey] forKey:@"Authorization"];
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"AUTO-SEARCH → POST %@ | q=%@…", endpoint,
        ([query length] > 40 ? [NSString stringWithFormat:@"%@…", [query substringToIndex:40]] : query)]];
    NSInteger st = 0;
    NSError *netErr = nil;
    NSData *data = [self _mbedSyncURLString:endpoint
                                     method:@"POST"
                                    headers:shdr
                                       body:bodyData
                                    timeout:30.0
                                   maxBytes:10 * 1024 * 1024
                                     responseHeaders:nil
                                     status:&st
                                      error:&netErr];
    if (netErr) { if (error) *error = netErr; return nil; }
    if (st < 200 || st >= 300) { if (error) *error = [self _httpErrorForStatus:st bodyData:data]; return nil; }
    if (!data || data.length == 0) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    // Response shape varies by vendor:
    //   Zhipu:   { search_result: [{title, content, link, media, ...}] }
    //   DeepSeek:{ results: [{title, url, snippet, summary, content, ...}] }
    // Build a unified text feed for the model.
    // v261103-10: also check Kimi's response format: { search_results: [...] }
    NSArray *results = [json objectForKey:@"search_result"];
    if (![results isKindOfClass:[NSArray class]]) {
        results = [json objectForKey:@"search_results"];
    }
    if (![results isKindOfClass:[NSArray class]]) {
        results = [json objectForKey:@"results"];
    }
    if (![results isKindOfClass:[NSArray class]]) {
        // Single-object fallback: just dump the JSON.
        NSString *dump = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
        if (dump.length > 6000) dump = [NSString stringWithFormat:@"%@…", [dump substringToIndex:6000]];
        return dump ?: @"(search returned non-standard response)";
    }
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"Search results for \"%@\" (%lu):\n", query, (unsigned long)[results count]];
    NSInteger i = 1;
    for (NSDictionary *r in results) {
        if (![r isKindOfClass:[NSDictionary class]]) continue;
        id titleObj = [r objectForKey:@"title"];
        id linkObj = [r objectForKey:@"link"];
        id urlObj = [r objectForKey:@"url"];
        id snippetObj = [r objectForKey:@"snippet"];
        id contentObj = [r objectForKey:@"content"];
        NSString *title = [titleObj isKindOfClass:[NSString class]] ? (NSString *)titleObj : @"";
        NSString *link  = [linkObj isKindOfClass:[NSString class]] ? (NSString *)linkObj : @"";
        if (link.length == 0 && [urlObj isKindOfClass:[NSString class]]) link = (NSString *)urlObj;
        // v261103-10: Kimi uses 'snippet' for summary, 'chunks' for content
        NSString *snippet = [snippetObj isKindOfClass:[NSString class]] ? (NSString *)snippetObj : @"";
        if (snippet.length == 0 && [contentObj isKindOfClass:[NSString class]]) snippet = (NSString *)contentObj;
        // Also check Kimi's chunks array for content fragments
        if (snippet.length == 0) {
            NSArray *chunks = [r objectForKey:@"chunks"];
            if ([chunks isKindOfClass:[NSArray class]] && [chunks count] > 0) {
                id firstChunk = [chunks objectAtIndex:0];
                if ([firstChunk isKindOfClass:[NSDictionary class]]) {
                    id txt = [(NSDictionary *)firstChunk objectForKey:@"text"];
                    if ([txt isKindOfClass:[NSString class]]) snippet = (NSString *)txt;
                }
            }
        }
        if (snippet.length > 300) snippet = [NSString stringWithFormat:@"%@…", [snippet substringToIndex:300]];
        [out appendFormat:@"%ld. %@\n   URL: %@\n   %@\n\n",
            (long)i++, title, link, snippet];
        if (i > 8) break;  // cap at 8 results
    }
    if (out.length > 6000) out = [NSMutableString stringWithFormat:@"%@…", [out substringToIndex:6000]];
    return out;
}

// v261102-1: Autonomous URL fetch (provider's OWN native URL reader API).
// POSTs to autonomousFetchURL with {"url": "..."} body. URL derivation
// when not configured: strip /chat/completions from baseURL, append
// /fetch_url. Auth: autonomousFetchKey or chat apiKey.
// Returns the page's title + content (truncated to ~8000 chars).
- (NSString *)_autonomousFetchURLWithURL:(NSString *)urlStr error:(NSError **)error
{
    if (!urlStr || urlStr.length == 0) return nil;
    NSString *endpoint = self.autonomousFetchURL;
    if (![endpoint isKindOfClass:[NSString class]] || endpoint.length == 0) {
        // Derive from baseURL + provider template:
        //   zhipu:    strip /chat/completions → append /fetch_url
        //   deepseek: strip /chat/completions → append /tools/fetch
        //   others:   strip /chat/completions → append /fetch_url (default)
        NSString *base = self.baseURL;
        if (![base isKindOfClass:[NSString class]] || base.length == 0) {
            if (error) *error = [NSError errorWithDomain:@"iOS6AIChat" code:400
                userInfo:@{NSLocalizedDescriptionKey: @"自主读取 URL 未配置且无 baseURL 可推导"}];
            return nil;
        }
        NSString *trimmed = [base stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"/"]];
        if ([trimmed hasSuffix:@"/chat/completions"]) {
            trimmed = [trimmed substringToIndex:trimmed.length - @"/chat/completions".length];
        } else if ([trimmed hasSuffix:@"/v1/chat/completions"]) {
            trimmed = [trimmed substringToIndex:trimmed.length - @"/v1/chat/completions".length];
        }
        // Provider-specific path suffix (DeepSeek + Kimi use /tools/fetch).
        NSString *suffix = ([self.provider isEqualToString:ProviderIDDeepSeek] ||
                           [self.provider isEqualToString:ProviderIDKimi])
            ? @"tools/fetch"
            : @"fetch_url";
        endpoint = [trimmed stringByAppendingPathComponent:suffix];
    }
    NSString *apiKey = self.autonomousFetchKey;
    if (![apiKey isKindOfClass:[NSString class]] || apiKey.length == 0) {
        apiKey = self.apiKey;
    }
    NSDictionary *body = @{ @"url": urlStr };
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    if (!bodyData) return nil;
    NSURL *url = [NSURL URLWithString:endpoint];
    if (!url) {
        if (error) *error = [NSError errorWithDomain:@"iOS6AIChat" code:400
            userInfo:@{NSLocalizedDescriptionKey: @"自主读取 URL 端点无效"}];
        return nil;
    }
    NSMutableDictionary *fhdr = [NSMutableDictionary dictionaryWithDictionary:@{@"Content-Type": @"application/json"}];
    if (apiKey.length > 0) [fhdr setObject:[NSString stringWithFormat:@"Bearer %@", apiKey] forKey:@"Authorization"];
    [[Logger sharedLogger] info:[NSString stringWithFormat:
        @"AUTO-FETCH → POST %@ | url=%@…", endpoint,
        ([urlStr length] > 60 ? [NSString stringWithFormat:@"%@…", [urlStr substringToIndex:60]] : urlStr)]];
    NSInteger st = 0;
    NSError *netErr = nil;
    NSData *data = [self _mbedSyncURLString:endpoint
                                     method:@"POST"
                                    headers:fhdr
                                       body:bodyData
                                    timeout:30.0
                                   maxBytes:5 * 1024 * 1024
                                     responseHeaders:nil
                                     status:&st
                                      error:&netErr];
    if (netErr) { if (error) *error = netErr; return nil; }
    if (st < 200 || st >= 300) { if (error) *error = [self _httpErrorForStatus:st bodyData:data]; return nil; }
    if (!data || data.length == 0) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:[NSDictionary class]]) {
        // Some readers return raw text body — accept that too.
        NSString *raw = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
        if (raw.length > 8000) raw = [NSString stringWithFormat:@"%@…", [raw substringToIndex:8000]];
        return raw ?: @"(fetch returned non-JSON)";
    }
    id titleObj = [json objectForKey:@"title"];
    id contentObj = [json objectForKey:@"content"];
    id mdObj = [json objectForKey:@"markdown"];
    id textObj = [json objectForKey:@"text"];
    NSString *title = [titleObj isKindOfClass:[NSString class]] ? (NSString *)titleObj : @"";
    NSString *content = [contentObj isKindOfClass:[NSString class]] ? (NSString *)contentObj : @"";
    if (content.length == 0 && [mdObj isKindOfClass:[NSString class]]) content = (NSString *)mdObj;
    if (content.length == 0 && [textObj isKindOfClass:[NSString class]]) content = (NSString *)textObj;
    if (content.length > 8000) content = [NSString stringWithFormat:@"%@…", [content substringToIndex:8000]];
    NSMutableString *out = [NSMutableString string];
    if (title.length > 0) [out appendFormat:@"Title: %@\n\n", title];
    [out appendString:content];
    return out.length > 0 ? out : @"(empty page)";
}

@end
