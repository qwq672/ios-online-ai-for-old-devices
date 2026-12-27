//
//  NSDataBase64.m
//  iOS6AIChat
//
//  Simple base64 encoder/decoder — no dependency on iOS 7+ APIs.
//  Uses a lookup table for decoding and manual encoding.
//

#import "NSDataBase64.h"

static const char base64Chars[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

@implementation NSData (Base64)

+ (NSData *)dataFromBase64String:(NSString *)string {
    if (![string isKindOfClass:[NSString class]] || string.length == 0) return nil;
    
static const signed char kB64DecodeTable[256] = {
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  62,  -1,  -1,  -1,  63,
     52,  53,  54,  55,  56,  57,  58,  59,  60,  61,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,   0,   1,   2,   3,   4,   5,   6,   7,   8,   9,  10,  11,  12,  13,  14,
     15,  16,  17,  18,  19,  20,  21,  22,  23,  24,  25,  -1,  -1,  -1,  -1,  -1,
     -1,  26,  27,  28,  29,  30,  31,  32,  33,  34,  35,  36,  37,  38,  39,  40,
     41,  42,  43,  44,  45,  46,  47,  48,  49,  50,  51,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,
     -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1,  -1
};
    const signed char *decodeTable = kB64DecodeTable;
    const char *src = [string UTF8String];
    if (!src) return nil;
    NSUInteger srcLen = strlen(src);
    
    // Strip non-base64 characters (whitespace, newlines, etc).
    // v261205: 多留 4 字节余量，供 unpadded base64 补 '=' 用
    if (srcLen > (NSUInteger)-1 - 8) return nil;
    char *clean = (char *)malloc(srcLen + 5);
    if (!clean) return nil;
    NSUInteger cleanLen = 0;
    for (NSUInteger i = 0; i < srcLen; i++) {
        unsigned char c = src[i];
        if (decodeTable[c] >= 0 || c == '=') {
            clean[cleanLen++] = c;
        }
    }
    clean[cleanLen] = 0;
    
    // v261205 崩溃修复：合法 base64 的 cleanLen 必须是 4 的倍数。
    // 非 4 倍数（如 AI 截断的 data URI / 导入的 "A=="）会导致下面 padding
    // 减法把 NSUInteger 减成巨大值 → malloc(NULL) → dataWithBytes 空指针崩溃。
    // 兼容策略：余数 2/3 是标准 unpadded base64，补 '=' 到 4 的倍数再解；
    // 余数 1 是非法长度，直接拒绝。补完还要保证有至少一组完整 4 字符。
    NSUInteger remainder = cleanLen % 4;
    if (cleanLen == 0 || remainder == 1) {
        free(clean);
        return nil;
    }
    if (remainder != 0) {
        NSUInteger need = 4 - remainder;
        for (NSUInteger k = 0; k < need; k++) clean[cleanLen++] = '=';
        clean[cleanLen] = 0;
    }
    // Calculate output length（先算满值，再按 padding 个数减，不会下溢：
    // 4 字符一组最少产出 1 字节，最多 2 个 '=' padding）。
    NSUInteger outLen = (cleanLen / 4) * 3;
    NSUInteger padding = 0;
    if (clean[cleanLen-1] == '=') padding++;
    if (clean[cleanLen-2] == '=') padding++;
    if (padding >= outLen) {  // 防御：如 "====" 这类畸形串
        free(clean);
        return nil;
    }
    outLen -= padding;
    
    if (outLen == 0) {
        free(clean);
        return nil;
    }
    
    unsigned char *out = (unsigned char *)malloc(outLen);
    if (!out) {  // v261205: malloc 失败守卫
        free(clean);
        return nil;
    }
    NSUInteger outIdx = 0;
    
    NSUInteger i = 0;
    // v261116-19: 修复边界 bug — while (i + 3 < cleanLen) 应为 while (i + 4 <= cleanLen)
    // 旧条件当 cleanLen % 4 != 0（unpadded base64）时静默丢弃尾部 1-3 字符
    while (i + 4 <= cleanLen) {
        int v0 = decodeTable[(unsigned char)clean[i]];
        int v1 = decodeTable[(unsigned char)clean[i+1]];
        int v2 = (clean[i+2] == '=') ? 0 : decodeTable[(unsigned char)clean[i+2]];
        int v3 = (clean[i+3] == '=') ? 0 : decodeTable[(unsigned char)clean[i+3]];
        
        if (v0 < 0 || v1 < 0) { free(clean); free(out); return nil; }
        
        unsigned int triple = (v0 << 18) | (v1 << 12) | (v2 << 6) | v3;
        
        if (outIdx < outLen) out[outIdx++] = (triple >> 16) & 0xFF;
        if (outIdx < outLen) out[outIdx++] = (triple >> 8) & 0xFF;
        if (outIdx < outLen) out[outIdx++] = triple & 0xFF;
        
        i += 4;
    }
    
    free(clean);
    
    NSData *result = [NSData dataWithBytes:out length:outLen];
    free(out);
    // v261025-1: return +0 (autoreleased), matching the convenience-
    // constructor naming convention. The old `[result retain]` returned +1
    // with a "caller owns" comment, but the ONLY caller (ChatMessageCell's
    // bg decode block) never released it → multi-MB leak per decoded image.
    return result;
}

- (NSString *)base64String {
    const unsigned char *bytes = [self bytes];
    NSUInteger srcLen = [self length];
    
    if (srcLen == 0) return @"";
    
    if (srcLen > ((NSUInteger)0x3FFFFFFFu * 3u)) return nil;  // 防 (srcLen+2)/3*4+1 溢出与超大分配
    NSUInteger outLen = ((srcLen + 2) / 3) * 4;
    char *out = (char *)malloc(outLen + 1);
    if (!out) return nil;
    NSUInteger outIdx = 0;
    
    for (NSUInteger i = 0; i < srcLen; i += 3) {
        unsigned int triple = bytes[i] << 16;
        if (i + 1 < srcLen) triple |= bytes[i+1] << 8;
        if (i + 2 < srcLen) triple |= bytes[i+2];
        
        out[outIdx++] = base64Chars[(triple >> 18) & 0x3F];
        out[outIdx++] = base64Chars[(triple >> 12) & 0x3F];
        out[outIdx++] = (i + 1 < srcLen) ? base64Chars[(triple >> 6) & 0x3F] : '=';
        out[outIdx++] = (i + 2 < srcLen) ? base64Chars[triple & 0x3F] : '=';
    }
    out[outIdx] = 0;
    
    NSString *result = [NSString stringWithCString:out encoding:NSASCIIStringEncoding];
    free(out);
    return result;
}

@end
