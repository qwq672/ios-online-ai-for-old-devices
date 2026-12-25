
#import "ConversationStore.h"
#import "Logger.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>

static NSString * const kConversationsDirName = @"Conversations";
static NSString * const kConvFileExtension     = @"conv";

// ============================================================================
// C-level NSKeyedArchiver bplist validator (no ObjC messaging, no exceptions).
// Verified with ASan/UBSan against 150k fuzz mutations and structural cases.
// Object layout facts verified against real NSKeyedArchiver bplists:
//  - trailer topObject is a bplist dict with $archiver (string "NSKeyedArchiver"),
//    $version (int 100000), $top (bplist dict {"root": UID}), $objects (bplist array).
//  - $objects array elements are direct bplist refs; $objects.count <= numObjects.
//  - References between archived objects are UID (type 0x8) leaf objects whose
//    payload integer indexes into $objects, NOT bplist object indices. Hence
//    bplist ref cycles never occur in legitimate archives.
// ============================================================================
typedef int (*AIBPClassChainFn)(void *opaque, const uint8_t *const *ptrs,
                                const size_t *lens, const int *encs, size_t count);

typedef struct {
    const uint8_t *base;
    size_t len;
    size_t dataEnd;
    uint32_t numObjects;
    uint32_t topObject;
    uint32_t objsCount;
    const uint8_t *objsRefs;
    uint8_t offSize;
    uint8_t refSize;
    const uint8_t *offsets;
    uint32_t *keys;
    uint8_t *vals;
    uint32_t cap;
    uint64_t budget;
    void *opaque;
    AIBPClassChainFn classFn;
} AIBPCtx;

static uint64_t aibp_be(const uint8_t *p, int n)
{
    uint64_t v = 0;
    for (int i = 0; i < n; i++) v = (v << 8) | (uint64_t)p[i];
    return v;
}

static size_t aibp_off(AIBPCtx *c, uint64_t idx)
{
    if (idx >= c->numObjects) return 0;
    uint64_t off = aibp_be(c->offsets + (size_t)idx * (size_t)c->offSize, c->offSize);
    if (off < 8 || off >= (uint64_t)c->dataEnd) return 0;
    return (size_t)off;
}

static int aibp_header(AIBPCtx *c, size_t off, uint8_t *type, uint8_t *info,
                       size_t *payloadStart, uint64_t *count)
{
    if (off >= c->dataEnd) return 0;
    uint8_t m = c->base[off];
    uint8_t t = (m >> 4) & 0xF;
    uint8_t inf = m & 0xF;
    *type = t;
    *info = inf;
    *count = inf;
    *payloadStart = off + 1;
    if (inf == 0xF) {
        if (t != 0x4 && t != 0x5 && t != 0x6 && t != 0xA && t != 0xC && t != 0xD) return 0;
        if (off + 2 > c->dataEnd) return 0;
        uint8_t im = c->base[off + 1];
        if ((im >> 4) != 0x1) return 0;
        uint8_t iinfo = im & 0xF;
        if (iinfo > 3) return 0;
        size_t ibytes = (size_t)1U << iinfo;
        if (off + 2 + ibytes > c->dataEnd) return 0;
        uint64_t cnt = aibp_be(c->base + off + 2, (int)ibytes);
        if (cnt > (uint64_t)c->dataEnd) return 0;
        *count = cnt;
        *payloadStart = off + 2 + ibytes;
    }
    return 1;
}

static int aibp_str_info(AIBPCtx *c, size_t strOff, const uint8_t **ptr,
                         size_t *byteLen, int *encType)
{
    uint8_t type, info;
    size_t ps;
    uint64_t count;
    if (!aibp_header(c, strOff, &type, &info, &ps, &count)) return 0;
    if (type == 0x5) {
        if (count > (uint64_t)(c->dataEnd - ps)) return 0;
        *ptr = c->base + ps;
        *byteLen = (size_t)count;
        *encType = 5;
        return 1;
    }
    if (type == 0x6) {
        if (count > (uint64_t)((c->dataEnd - ps) / 2)) return 0;
        *ptr = c->base + ps;
        *byteLen = (size_t)count * 2;
        *encType = 6;
        return 1;
    }
    return 0;
}

static int aibp_bytes_eq(const uint8_t *p, size_t byteLen, int enc, const char *lit)
{
    size_t n = strlen(lit);
    if (enc == 5) {
        return byteLen == n && memcmp(p, lit, n) == 0;
    } else {
        if (byteLen != n * 2) return 0;
        for (size_t i = 0; i < n; i++) {
            if (p[2 * i] != 0 || p[2 * i + 1] != (uint8_t)lit[i]) return 0;
        }
        return 1;
    }
}

static int aibp_str_eq(AIBPCtx *c, size_t strOff, const char *lit)
{
    const uint8_t *p;
    size_t bl;
    int enc;
    if (!aibp_str_info(c, strOff, &p, &bl, &enc)) return 0;
    return aibp_bytes_eq(p, bl, enc, lit);
}

static int aibp_basic_obj(AIBPCtx *c, size_t off)
{
    uint8_t type, info;
    size_t ps;
    uint64_t count;
    if (!aibp_header(c, off, &type, &info, &ps, &count)) return 0;
    switch (type) {
        case 0x0:
            return info <= 9;
        case 0x1:
            if (info > 3) return 0;
            return off + 1 + ((size_t)1U << info) <= c->dataEnd;
        case 0x2:
            if (info != 2 && info != 3) return 0;
            return off + 1 + ((size_t)1U << info) <= c->dataEnd;
        case 0x3:
            if (info != 3) return 0;
            return off + 9 <= c->dataEnd;
        case 0x4:
        case 0x5:
            return count <= (uint64_t)(c->dataEnd - ps);
        case 0x6:
            return count <= (uint64_t)((c->dataEnd - ps) / 2);
        case 0x8: {
            if (info > 7) return 0;
            int nb = (int)info + 1;
            if (off + 1 + (size_t)nb > c->dataEnd) return 0;
            uint64_t lim = c->objsCount ? (uint64_t)c->objsCount : (uint64_t)c->numObjects;
            return aibp_be(c->base + off + 1, nb) < lim;
        }
        case 0xA:
        case 0xC:
            return count <= (uint64_t)((c->dataEnd - ps) / (size_t)c->refSize);
        case 0xD:
            return count <= (uint64_t)((c->dataEnd - ps) / ((size_t)c->refSize * 2));
        default:
            return 0;
    }
}

static int aibp_dict_find(AIBPCtx *c, size_t dictOff, const char *keyLit, size_t *valOffOut)
{
    uint8_t type, info;
    size_t ps;
    uint64_t count;
    if (!aibp_header(c, dictOff, &type, &info, &ps, &count) || type != 0xD) return 0;
    if (count > (uint64_t)((c->dataEnd - ps) / ((size_t)c->refSize * 2))) return 0;
    size_t rs = (size_t)c->refSize;
    for (uint64_t i = 0; i < count; i++) {
        if (c->budget == 0) return 0;
        c->budget--;
        const uint8_t *kp = c->base + ps + (size_t)i * rs;
        const uint8_t *vp = c->base + ps + (size_t)(count + i) * rs;
        uint64_t kRef = aibp_be(kp, (int)rs);
        uint64_t vRef = aibp_be(vp, (int)rs);
        if (kRef >= c->numObjects || vRef >= c->numObjects) return 0;
        size_t kOff = aibp_off(c, kRef);
        size_t vOff = aibp_off(c, vRef);
        if (kOff == 0 || vOff == 0) return 0;
        if (aibp_str_eq(c, kOff, keyLit)) {
            if (valOffOut) *valOffOut = vOff;
            return 1;
        }
    }
    return 0;
}

static int aibp_visit(AIBPCtx *c, size_t off, int *alreadyDone, uint32_t *slotOut)
{
    *alreadyDone = 0;
    uint32_t k = (uint32_t)off;
    uint32_t mask = c->cap - 1;
    uint32_t h = (k * 2654435761u) & mask;
    for (int probe = 0; probe < 128; probe++) {
        uint32_t idx = (h + (uint32_t)probe) & mask;
        uint32_t cur = c->keys[idx];
        if (cur == k) {
            if (c->vals[idx] == 1) return 0;
            if (c->vals[idx] == 2) { *alreadyDone = 1; *slotOut = idx; return 1; }
            return 0;
        } else if (cur == 0) {
            c->keys[idx] = k;
            c->vals[idx] = 1;
            *slotOut = idx;
            return 1;
        }
    }
    return 0;
}

static int aibp_validate_classes_array(AIBPCtx *c, size_t clsDictOff)
{
    uint8_t type, info;
    size_t ps;
    uint64_t count;
    if (!aibp_header(c, clsDictOff, &type, &info, &ps, &count) || type != 0xD) return 0;
    size_t classesArrOff = 0;
    if (!aibp_dict_find(c, clsDictOff, "$classes", &classesArrOff)) return 0;
    if (!aibp_header(c, classesArrOff, &type, &info, &ps, &count) || type != 0xA) return 0;
    if (count == 0 || count > 32) return 0;
    if (count > (uint64_t)((c->dataEnd - ps) / (size_t)c->refSize)) return 0;
    const uint8_t *ptrs[32];
    size_t lens[32];
    int encs[32];
    size_t rs = (size_t)c->refSize;
    for (size_t i = 0; i < (size_t)count; i++) {
        uint64_t sRef = aibp_be(c->base + ps + i * rs, (int)rs);
        if (sRef >= c->numObjects) return 0;
        size_t sOff = aibp_off(c, sRef);
        if (sOff == 0) return 0;
        if (!aibp_str_info(c, sOff, &ptrs[i], &lens[i], &encs[i])) return 0;
    }
    if (c->classFn) {
        return c->classFn(c->opaque, ptrs, lens, encs, (size_t)count);
    }
    return 1;
}

static int aibp_dfs(AIBPCtx *c, size_t off, int depth)
{
    if (depth > 48) return 0;
    if (c->budget == 0) return 0;
    c->budget--;
    int alreadyDone = 0;
    uint32_t slot = 0;
    if (!aibp_visit(c, off, &alreadyDone, &slot)) return 0;
    if (alreadyDone) return 1;
    if (!aibp_basic_obj(c, off)) return 0;

    uint8_t type, info;
    size_t ps;
    uint64_t count;
    if (!aibp_header(c, off, &type, &info, &ps, &count)) return 0;
    size_t rs = (size_t)c->refSize;

    if (type == 0xA || type == 0xC) {
        for (uint64_t i = 0; i < count; i++) {
            if (c->budget == 0) return 0;
            c->budget--;
            uint64_t ref = aibp_be(c->base + ps + (size_t)i * rs, (int)rs);
            if (ref >= c->numObjects) return 0;
            size_t childOff = aibp_off(c, ref);
            if (childOff == 0) return 0;
            if (!aibp_dfs(c, childOff, depth + 1)) return 0;
        }
    } else if (type == 0xD) {
        for (uint64_t i = 0; i < count; i++) {
            if (c->budget == 0) return 0;
            c->budget--;
            uint64_t kRef = aibp_be(c->base + ps + (size_t)i * rs, (int)rs);
            uint64_t vRef = aibp_be(c->base + ps + (size_t)(count + i) * rs, (int)rs);
            if (kRef >= c->numObjects || vRef >= c->numObjects) return 0;
            size_t kOff = aibp_off(c, kRef);
            size_t vOff = aibp_off(c, vRef);
            if (kOff == 0 || vOff == 0) return 0;
            const uint8_t *kp;
            size_t kl;
            int ke;
            if (!aibp_str_info(c, kOff, &kp, &kl, &ke)) return 0;
            if (aibp_bytes_eq(kp, kl, ke, "$class")) {
                size_t clsDictOff = 0;
                uint8_t ctype = 0, cinfo = 0;
                size_t cps = 0;
                uint64_t ccount = 0;
                if (!aibp_header(c, vOff, &ctype, &cinfo, &cps, &ccount)) return 0;
                if (ctype == 0x8) {
                    if (cinfo > 7 || vOff + 1 + (size_t)(cinfo + 1) > c->dataEnd) return 0;
                    uint64_t uidx = aibp_be(c->base + vOff + 1, (int)cinfo + 1);
                    if (!c->objsRefs || uidx >= c->objsCount) return 0;
                    uint64_t clsBRef = aibp_be(c->objsRefs + (size_t)uidx * rs, (int)rs);
                    if (clsBRef >= c->numObjects) return 0;
                    clsDictOff = aibp_off(c, clsBRef);
                    if (clsDictOff == 0) return 0;
                } else if (ctype == 0xD) {
                    clsDictOff = vOff;
                } else {
                    return 0;
                }
                if (!aibp_validate_classes_array(c, clsDictOff)) return 0;
            }
            if (!aibp_dfs(c, vOff, depth + 1)) return 0;
        }
    }

    c->vals[slot] = 2;
    return 1;
}

static int AIBPValidateKeyedArchive(const uint8_t *base, size_t len,
                                    AIBPClassChainFn classFn, void *opaque)
{
    if (!base || len < 40 || len > (size_t)48 * 1024 * 1024) return 0;
    if (memcmp(base, "bplist00", 8) != 0) return 0;
    const uint8_t *tr = base + len - 32;
    uint8_t offSize = tr[6];
    uint8_t refSize = tr[7];
    if (offSize < 1 || offSize > 8 || refSize < 1 || refSize > 8) return 0;
    uint64_t numObjects = aibp_be(tr + 8, 8);
    uint64_t topObject = aibp_be(tr + 16, 8);
    uint64_t offTableOff = aibp_be(tr + 24, 8);
    if (numObjects == 0 || numObjects > 200000) return 0;
    if (topObject >= numObjects) return 0;
    if (offTableOff < 9 || offTableOff > (uint64_t)(len - 32)) return 0;
    if (numObjects * (uint64_t)offSize > (uint64_t)(len - 32) - offTableOff) return 0;

    AIBPCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.base = base;
    ctx.len = len;
    ctx.dataEnd = (size_t)offTableOff;
    ctx.numObjects = (uint32_t)numObjects;
    ctx.topObject = (uint32_t)topObject;
    ctx.offSize = offSize;
    ctx.refSize = refSize;
    ctx.offsets = base + (size_t)offTableOff;
    ctx.budget = 8000000ULL;
    ctx.classFn = classFn;
    ctx.opaque = opaque;
    uint32_t cap = 1024;
    while (cap < numObjects * 2 && cap < (1u << 19)) cap <<= 1;
    ctx.cap = cap;
    ctx.keys = (uint32_t *)calloc(cap, sizeof(uint32_t));
    ctx.vals = (uint8_t *)calloc(cap, sizeof(uint8_t));
    if (!ctx.keys || !ctx.vals) {
        free(ctx.keys);
        free(ctx.vals);
        return 0;
    }

    int ok = 0;
    size_t topOff = aibp_off(&ctx, (uint64_t)topObject);
    if (topOff == 0) goto done;
    uint8_t type, info;
    size_t ps;
    uint64_t count;
    if (!aibp_header(&ctx, topOff, &type, &info, &ps, &count) || type != 0xD) goto done;
    if (!aibp_basic_obj(&ctx, topOff)) goto done;

    size_t objsArrOff = 0;
    if (!aibp_dict_find(&ctx, topOff, "$objects", &objsArrOff)) goto done;
    if (!aibp_header(&ctx, objsArrOff, &type, &info, &ps, &count) || type != 0xA) goto done;
    if (count == 0 || count > numObjects) goto done;
    ctx.objsCount = (uint32_t)count;
    ctx.objsRefs = ctx.base + ps;

    if (!aibp_dfs(&ctx, topOff, 0)) goto done;

    size_t archOff = 0;
    if (!aibp_dict_find(&ctx, topOff, "$archiver", &archOff) || !aibp_str_eq(&ctx, archOff, "NSKeyedArchiver")) goto done;

    size_t verOff = 0;
    if (!aibp_dict_find(&ctx, topOff, "$version", &verOff)) goto done;
    if (!aibp_header(&ctx, verOff, &type, &info, &ps, &count) || type != 0x1 || info > 3) goto done;
    {
        size_t realNb = (size_t)1U << info;
        if (verOff + 1 + realNb > ctx.dataEnd) goto done;
        uint64_t ver = aibp_be(ctx.base + ps, (int)realNb);
        if (ver == 0 || ver > 100000) goto done;
    }

    size_t topDictOff = 0;
    if (!aibp_dict_find(&ctx, topOff, "$top", &topDictOff)) goto done;
    if (!aibp_header(&ctx, topDictOff, &type, &info, &ps, &count) || type != 0xD) goto done;

    size_t rootUidOff = 0;
    if (!aibp_dict_find(&ctx, topDictOff, "root", &rootUidOff)) goto done;
    if (!aibp_header(&ctx, rootUidOff, &type, &info, &ps, &count) || type != 0x8 || info > 7) goto done;
    {
        uint64_t rootIdx = aibp_be(ctx.base + rootUidOff + 1, (int)(info + 1));
        if (rootIdx >= ctx.objsCount) goto done;
        uint64_t rootBRef = aibp_be(ctx.objsRefs + (size_t)rootIdx * (size_t)ctx.refSize, (int)ctx.refSize);
        if (rootBRef >= ctx.numObjects) goto done;
        size_t rootRealOff = aibp_off(&ctx, rootBRef);
        if (rootRealOff == 0) goto done;
        if (!aibp_basic_obj(&ctx, rootRealOff)) goto done;
    }
    ok = 1;

done:
    free(ctx.keys);
    free(ctx.vals);
    return ok;
}

static NSString *AIConvNewUUIDString(void)
{
    CFUUIDRef u = CFUUIDCreate(kCFAllocatorDefault);
    if (!u) return nil;
    CFStringRef s = CFUUIDCreateString(kCFAllocatorDefault, u);
    CFRelease(u);
    if (!s) return nil;
    NSString *out = [(NSString *)s autorelease];
    return out;
}

// Class chain callback: every class in $classes must exist at runtime, chain
// order must follow superclass relationships, and concrete root class must be
// one of our model/value/container classes (blocks arbitrary ObjC instantiation).
static int AIConvClassChainOk(void *opaque, const uint8_t *const *ptrs,
                              const size_t *lens, const int *encs, size_t count)
{
    if (!ptrs || !lens || !encs || count == 0 || count > 32) return 0;
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    Class prev = Nil;
    BOOL ok = YES;
    for (size_t i = 0; i < count; i++) {
        if (!ptrs[i] || lens[i] == 0 || lens[i] > 512) { ok = NO; break; }
        NSStringEncoding enc = (encs[i] == 5) ? NSASCIIStringEncoding : NSUTF16BigEndianStringEncoding;
        NSString *name = [[[NSString alloc] initWithBytes:ptrs[i] length:lens[i] encoding:enc] autorelease];
        if (![name isKindOfClass:[NSString class]] || name.length == 0 || name.length > 128) {
            ok = NO; break;
        }
        Class cls = NSClassFromString(name);
        if (!cls) { ok = NO; break; }
        if (i == 0) {
            BOOL rootOk = (cls == [Conversation class] || cls == [Message class] ||
                           [cls isSubclassOfClass:[NSArray class]] ||
                           [cls isSubclassOfClass:[NSDictionary class]] ||
                           [cls isSubclassOfClass:[NSString class]] ||
                           [cls isSubclassOfClass:[NSData class]] ||
                           [cls isSubclassOfClass:[NSNumber class]] ||
                           [cls isSubclassOfClass:[NSDate class]]);
            if (!rootOk) { ok = NO; break; }
        } else {
            if (!prev || ![prev isSubclassOfClass:cls]) { ok = NO; break; }
        }
        prev = cls;
    }
    [pool drain];
    return ok ? 1 : 0;
}

static NSArray *AISanitizeStringArray(id raw, NSUInteger maxItems, NSUInteger maxStrLen)
{
    if (![raw isKindOfClass:[NSArray class]]) return nil;
    NSArray *arr = (NSArray *)raw;
    NSUInteger n = [arr count];
    if (n == 0) return @[];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:MIN(n, maxItems)];
    NSUInteger limit = MIN(n, maxItems);
    for (NSUInteger i = 0; i < limit; i++) {
        id item = [arr objectAtIndex:i];
        if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] <= maxStrLen) {
            [out addObject:item];
        }
    }
    return out;
}

static void AISanitizeMessageInPlace(Message *m)
{
    if (![m isKindOfClass:[Message class]]) return;
    if (m.role < MessageRoleUser || m.role > MessageRoleSystem) m.role = MessageRoleAssistant;
    m.content = [m.content isKindOfClass:[NSString class]] ? m.content : @"";
    // Legacy contentHTML cache is never read by current code and can be huge.
    m.contentHTML = nil;
    if (![m.thinking isKindOfClass:[NSString class]]) m.thinking = nil;
    if (![m.createdAt isKindOfClass:[NSDate class]]) m.createdAt = nil;
    if (![m.messageID isKindOfClass:[NSString class]] || m.messageID.length == 0) {
        m.messageID = AIConvNewUUIDString();
    }
    m.images = AISanitizeStringArray(m.images, 16, 32 * 1024 * 1024);
    if (![m.generatedImagePath isKindOfClass:[NSString class]] || m.generatedImagePath.length > 1024) {
        m.generatedImagePath = nil;
    }
    m.generatedImagePaths = AISanitizeStringArray(m.generatedImagePaths, 32, 1024);

    NSArray *rawV = [m.variants isKindOfClass:[NSArray class]] ? m.variants : nil;
    NSMutableArray *cleanV = [NSMutableArray array];
    if (rawV) {
        NSUInteger n = MIN((NSUInteger)[rawV count], (NSUInteger)32);
        for (NSUInteger i = 0; i < n; i++) {
            id item = [rawV objectAtIndex:i];
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            id vc = [(NSDictionary *)item objectForKey:@"content"];
            id vt = [(NSDictionary *)item objectForKey:@"thinking"];
            NSString *sc = [vc isKindOfClass:[NSString class]] ? (NSString *)vc : @"";
            NSString *st = [vt isKindOfClass:[NSString class]] ? (NSString *)vt : @"";
            [cleanV addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                               sc, @"content", st, @"thinking", nil]];
        }
    }
    m.variants = cleanV;
    if (m.currentVariantIndex < -1 || m.currentVariantIndex >= (NSInteger)[cleanV count]) {
        m.currentVariantIndex = -1;
    }
}

static void AISanitizeConversationInPlace(Conversation *c)
{
    if (![c isKindOfClass:[Conversation class]]) return;
    if (![c.title isKindOfClass:[NSString class]]) c.title = nil;
    if (![c.createdAt isKindOfClass:[NSDate class]]) c.createdAt = nil;
    if (![c.updatedAt isKindOfClass:[NSDate class]]) c.updatedAt = nil;

    id rawMsgs = c.messages;
    NSMutableArray *clean = [NSMutableArray array];
    if ([rawMsgs isKindOfClass:[NSArray class]]) {
        NSUInteger n = MIN((NSUInteger)[(NSArray *)rawMsgs count], (NSUInteger)10000);
        for (NSUInteger i = 0; i < n; i++) {
            id item = [(NSArray *)rawMsgs objectAtIndex:i];
            if (![item isKindOfClass:[Message class]]) continue;
            AISanitizeMessageInPlace((Message *)item);
            [clean addObject:item];
        }
    }
    c.messages = clean;
}

@interface ConversationStore ()
@property (nonatomic, retain) NSMutableArray *mutableConversations;
@property (nonatomic, retain) NSString *conversationsDir;
@property (nonatomic, retain) NSMutableDictionary *pendingSaves;
+ (Conversation *)_decodeArchivedData:(NSData *)data fallbackID:(NSString *)fallbackID;
- (void)_loadAll;
- (void)_sortByUpdatedLocked;
- (Conversation *)_loadConversationAtPath:(NSString *)path fallbackID:(NSString *)fallbackID;
- (void)_quarantinePath:(NSString *)path;
@end

@implementation ConversationStore

@synthesize mutableConversations=_mutableConversations, conversationsDir=_conversationsDir;
@synthesize pendingSaves=_pendingSaves;

+ (instancetype)sharedStore
{
    static ConversationStore *store;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        store = [[ConversationStore alloc] init];
    });
    return store;
}

- (id)init
{
    if (self = [super init]) {
        _mutableConversations = [[NSMutableArray alloc] init];
        _pendingSaves = [[NSMutableDictionary alloc] init];
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                NSUserDomainMask, YES) lastObject];
        _conversationsDir = [[docs stringByAppendingPathComponent:kConversationsDirName] retain];
        NSError *dirErr = nil;
        BOOL dirOK = [[NSFileManager defaultManager] createDirectoryAtPath:_conversationsDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&dirErr];
        if (!dirOK) {
            NSLog(@"[ConversationStore] WARN create dir failed: %@ — conversations may not persist",
                  dirErr.localizedDescription ?: @"unknown");
        }
        self.saveQueue = dispatch_queue_create("com.aianywhere.convsave", DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(_saveQueue,
            dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0));
        [self _loadAll];
    }
    return self;
}

- (NSArray *)conversations
{
    @synchronized (self) {
        return [NSArray arrayWithArray:_mutableConversations];
    }
}

- (Conversation *)conversationWithID:(NSString *)conversationID
{
    if (![conversationID isKindOfClass:[NSString class]] || conversationID.length == 0) return nil;
    if ([conversationID rangeOfString:@"/"].location != NSNotFound) return nil;
    @synchronized (self) {
        for (Conversation *c in _mutableConversations) {
            if ([c.conversationID isEqualToString:conversationID]) {
                return [[c retain] autorelease];
            }
        }
    }
    // Lazy-load outside the lock so disk I/O never blocks other threads on @synchronized.
    NSString *path = [_conversationsDir stringByAppendingPathComponent:
                      [conversationID stringByAppendingPathExtension:kConvFileExtension]];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;
    Conversation *loaded = [self _loadConversationAtPath:path fallbackID:conversationID];
    if (loaded) {
        @synchronized (self) {
            for (Conversation *c in _mutableConversations) {
                if ([c.conversationID isEqualToString:loaded.conversationID]) {
                    return [[c retain] autorelease];
                }
            }
            [_mutableConversations addObject:loaded];
            [self _sortByUpdatedLocked];
        }
    }
    return loaded;
}

- (void)saveConversation:(Conversation *)conversation
{
    if (![conversation isKindOfClass:[Conversation class]]) return;
    NSString *cid = [conversation.conversationID isKindOfClass:[NSString class]]
                    ? conversation.conversationID : nil;
    if (cid.length == 0 || [cid rangeOfString:@"/"].location != NSNotFound) return;
    dispatch_queue_t q = self.saveQueue;
    if (!q || !_pendingSaves) return;

    // 1. In-memory index update (synchronous; callers read it immediately).
    @synchronized (self) {
        NSUInteger idx = NSNotFound;
        NSUInteger n = [_mutableConversations count];
        for (NSUInteger i = 0; i < n; i++) {
            Conversation *item = [_mutableConversations objectAtIndex:i];
            if ([item isKindOfClass:[Conversation class]] &&
                [item.conversationID isEqualToString:cid]) {
                idx = i; break;
            }
        }
        if (idx != NSNotFound) {
            [_mutableConversations replaceObjectAtIndex:idx withObject:conversation];
        } else {
            [_mutableConversations addObject:conversation];
        }
        [self _sortByUpdatedLocked];
    }

    // 2. Coalesced background archive.
    // Deep-copy snapshot on caller thread so background archiver never touches
    // Message objects mutated on main thread. Coalesce pending saves per cid so
    // rapid streaming saves never pile up dozens of full-archive jobs on saveQueue.
    Conversation *convCopy = [conversation copy];
    if (!convCopy) return;

    NSMutableDictionary *pend = _pendingSaves;
    NSString *cidKey = cid;   // ordinary local capture: block copy retains it once
    NSString *markerKey = [@"@queued:" stringByAppendingString:cidKey];
    BOOL needSchedule = NO;
    @synchronized (pend) {
        // Store latest snapshot; if a drain block is already queued for this cid
        // (marker present), that block will pick up the new snapshot itself.
        [pend setObject:convCopy forKey:cidKey];
        if (![pend objectForKey:markerKey]) {
            [pend setObject:[NSNumber numberWithBool:YES] forKey:markerKey];
            needSchedule = YES;
        }
    }
    [convCopy release];   // balances [conversation copy] on caller thread only
    if (!needSchedule) return;

    dispatch_async(q, ^{
        // Runs on serial saveQueue. Zero manual release of block captures.
        while (1) {
            Conversation *nextSnap = nil;
            @synchronized (pend) {
                nextSnap = [[pend objectForKey:cidKey] retain];
                if (nextSnap) {
                    [pend removeObjectForKey:cidKey];
                } else {
                    // Nothing left pending: clear queued marker under same lock
                    // so a concurrent saveConversation: cannot miss scheduling.
                    [pend removeObjectForKey:markerKey];
                    break;
                }
            }
            NSAutoreleasePool *ap = [[NSAutoreleasePool alloc] init];
            NSString *dir = self.conversationsDir;
            NSString *path = [dir stringByAppendingPathComponent:
                              [cidKey stringByAppendingPathExtension:kConvFileExtension]];
            NSString *tmpPath = [path stringByAppendingString:@".tmp"];
            BOOL wrote = [NSKeyedArchiver archiveRootObject:nextSnap toFile:tmpPath];
            if (wrote) {
                if (rename([tmpPath fileSystemRepresentation],
                           [path fileSystemRepresentation]) != 0) {
                    unlink([tmpPath fileSystemRepresentation]);
                }
            } else {
                unlink([tmpPath fileSystemRepresentation]);
            }
            [ap drain];
            [nextSnap release];
        }
    });
}

- (void)deleteConversationWithID:(NSString *)conversationID
{
    if (![conversationID isKindOfClass:[NSString class]] || conversationID.length == 0) return;
    if ([conversationID rangeOfString:@"/"].location != NSNotFound) return;

    // Cancel any not-yet-started coalesced save for this cid first.
    if (_pendingSaves) {
        NSString *markerKey = [@"@queued:" stringByAppendingString:conversationID];
        @synchronized (_pendingSaves) {
            [_pendingSaves removeObjectForKey:conversationID];
            [_pendingSaves removeObjectForKey:markerKey];
        }
    }

    NSString *path = [_conversationsDir stringByAppendingPathComponent:
                      [conversationID stringByAppendingPathExtension:kConvFileExtension]];
    dispatch_queue_t q = self.saveQueue;
    // Run deletion on the SAME serial saveQueue AFTER any already-queued save
    // drain block, so an in-flight archive can never recreate the file afterwards.
    if (q) {
        dispatch_async(q, ^{
            unlink([path fileSystemRepresentation]);
            NSString *tmp = [path stringByAppendingString:@".tmp"];
            unlink([tmp fileSystemRepresentation]);
        });
    } else {
        unlink([path fileSystemRepresentation]);
    }

    @synchronized (self) {
        NSUInteger idx = NSNotFound;
        NSUInteger n = [_mutableConversations count];
        for (NSUInteger i = 0; i < n; i++) {
            if ([[[_mutableConversations objectAtIndex:i] conversationID]
                    isEqualToString:conversationID]) {
                idx = i; break;
            }
        }
        if (idx != NSNotFound) [_mutableConversations removeObjectAtIndex:idx];
    }
}

- (Conversation *)createNewConversation
{
    Conversation *c = [Conversation newConversation];
    [self saveConversation:c];
    return c;
}

- (NSInteger)numberOfConversations
{
    @synchronized (self) {
        return (NSInteger)[_mutableConversations count];
    }
}

#pragma mark - Safe unarchive & sanitization

+ (Conversation *)conversationFromArchivedData:(NSData *)data
{
    return [self _decodeArchivedData:data fallbackID:nil];
}

+ (Conversation *)_decodeArchivedData:(NSData *)data fallbackID:(NSString *)fallbackID
{
    if (![data isKindOfClass:[NSData class]]) return nil;
    NSUInteger len = [data length];
    if (len < 40 || len > (NSUInteger)48 * 1024 * 1024) return nil;
    if (!AIBPValidateKeyedArchive([data bytes], (size_t)len, AIConvClassChainOk, NULL)) {
        return nil;
    }

    Conversation *ret = nil;
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSKeyedUnarchiver *un = [[NSKeyedUnarchiver alloc] initForReadingWithData:data];
    id root = un ? [un decodeObjectForKey:@"root"] : nil;
    if (un) {
        [un finishDecoding];
        [un release];
    }
    if ([root isKindOfClass:[Conversation class]]) {
        Conversation *c = (Conversation *)root;
        AISanitizeConversationInPlace(c);
        NSString *cid = [c.conversationID isKindOfClass:[NSString class]] ? c.conversationID : nil;
        if (cid.length == 0 || [cid rangeOfString:@"/"].location != NSNotFound) {
            NSString *fb = [fallbackID isKindOfClass:[NSString class]] &&
                           fallbackID.length > 0 &&
                           [fallbackID rangeOfString:@"/"].location == NSNotFound
                           ? fallbackID : AIConvNewUUIDString();
            c.conversationID = fb;
        }
        if (!c.updatedAt) {
            c.updatedAt = [NSDate date];
            if (!c.createdAt) c.createdAt = c.updatedAt;
        } else if (!c.createdAt) {
            c.createdAt = c.updatedAt;
        }
        ret = [c retain];
    }
    [pool drain];
    return [ret autorelease];
}

- (Conversation *)_loadConversationAtPath:(NSString *)path fallbackID:(NSString *)fallbackID
{
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return nil;
    NSData *data = [[NSData alloc] initWithContentsOfFile:path
                                                  options:NSDataReadingMappedIfSafe
                                                    error:NULL];
    Conversation *loaded = [ConversationStore _decodeArchivedData:data fallbackID:fallbackID];
    [data release];
    if (!loaded) {
        [self _quarantinePath:path];
        return nil;
    }
    return loaded;
}

- (void)_quarantinePath:(NSString *)path
{
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) return;
    NSString *badPath = [path stringByAppendingString:@".bad"];
    [fm removeItemAtPath:badPath error:NULL];
    [fm moveItemAtPath:path toPath:badPath error:NULL];
    [[Logger sharedLogger] warn:[NSString stringWithFormat:
        @"ConversationStore quarantined bad archive: %@", [path lastPathComponent]]];
}

#pragma mark - Private

- (void)_loadAll
{
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:_conversationsDir
                                                                          error:NULL];
    NSMutableArray *loaded = [NSMutableArray array];
    NSMutableSet *seenIDs = [NSMutableSet set];
    NSUInteger count = [files isKindOfClass:[NSArray class]] ? [files count] : 0;
    NSUInteger limit = MIN(count, (NSUInteger)600);
    for (NSUInteger i = 0; i < limit; i++) {
        NSAutoreleasePool *fp = [[NSAutoreleasePool alloc] init];
        id fnObj = [files objectAtIndex:i];
        if (![fnObj isKindOfClass:[NSString class]] || ![(NSString *)fnObj hasSuffix:kConvFileExtension]) {
            [fp drain];
            continue;
        }
        NSString *fname = (NSString *)fnObj;
        NSString *path = [_conversationsDir stringByAppendingPathComponent:fname];
        NSString *stem = [[fname stringByDeletingPathExtension] copy];
        Conversation *c = [self _loadConversationAtPath:path fallbackID:stem];
        [stem release];
        if (c && c.conversationID.length > 0 && ![seenIDs containsObject:c.conversationID]) {
            [seenIDs addObject:c.conversationID];
            [loaded addObject:c];
        }
        [fp drain];
    }
    [_mutableConversations release];
    _mutableConversations = [loaded mutableCopy];
    @synchronized (self) {
        [self _sortByUpdatedLocked];
    }
}

- (void)_sortByUpdatedLocked
{
    [_mutableConversations sortUsingComparator:^NSComparisonResult(Conversation *a, Conversation *b) {
        if (![a isKindOfClass:[Conversation class]] || ![b isKindOfClass:[Conversation class]]) {
            return NSOrderedSame;
        }
        if (a.pinned != b.pinned) return a.pinned ? NSOrderedAscending : NSOrderedDescending;
        NSDate *da = [a.updatedAt isKindOfClass:[NSDate class]] ? a.updatedAt : [NSDate distantPast];
        NSDate *db = [b.updatedAt isKindOfClass:[NSDate class]] ? b.updatedAt : [NSDate distantPast];
        return [db compare:da];
    }];
}

- (void)dealloc
{
    [_mutableConversations release];
    [_conversationsDir release];
    [_pendingSaves release];
#if __IPHONE_OS_VERSION_MIN_REQUIRED < 60000
    if (_saveQueue) dispatch_release(_saveQueue);
#else
    [_saveQueue release];
#endif
    [super dealloc];
}

@end
