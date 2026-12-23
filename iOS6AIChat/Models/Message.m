//
//  Message.m
//  iOS6AIChat
//

#import "Message.h"

@implementation Message

@synthesize role=_role, content=_content, contentHTML=_contentHTML,
            createdAt=_createdAt, messageID=_messageID,
            variants=_variants, currentVariantIndex=_currentVariantIndex,
            generatedImagePath=_generatedImagePath,
            generatedImagePaths=_generatedImagePaths;

+ (Message *)messageWithRole:(MessageRole)role content:(NSString *)content
{
    Message *m = [[[Message alloc] init] autorelease];
    m.role = role;
    m.content = content;
    m.createdAt = [NSDate date];
    // v261204: NSUUID 是 iOS6+ 类，iOS5 验证版首次发消息即崩溃。CFUUIDCreate 全版本可用。
    CFUUIDRef _uuid = CFUUIDCreate(kCFAllocatorDefault);
    CFStringRef _uuidStr = CFUUIDCreateString(kCFAllocatorDefault, _uuid);
    if (_uuid) CFRelease(_uuid);
    if (_uuidStr) {
        m.messageID = (NSString *)_uuidStr;
        CFRelease(_uuidStr);
    }
    // v261025-6: default — no variants, live (currentVariantIndex = -1).
    m.variants = @[];
    m.currentVariantIndex = -1;
    return m;
}

- (BOOL)isUser      { return _role == MessageRoleUser; }
- (BOOL)isAssistant { return _role == MessageRoleAssistant; }

// v261025-8: image-gen result message?
- (BOOL)isImageGenResult
{
    return ([_generatedImagePath isKindOfClass:[NSString class]]
            && _generatedImagePath.length > 0)
           || [_generatedImagePaths count] > 0;
}

- (NSArray *)allGeneratedImageFileNames
{
    NSMutableArray *out = [NSMutableArray array];
    if ([_generatedImagePaths isKindOfClass:[NSArray class]]) {
        for (id obj in _generatedImagePaths) {
            if ([obj isKindOfClass:[NSString class]] && [(NSString *)obj length] > 0
                && ![out containsObject:obj]) {
                [out addObject:obj];
            }
        }
    }
    if ([_generatedImagePath isKindOfClass:[NSString class]]
        && _generatedImagePath.length > 0
        && ![out containsObject:_generatedImagePath]) {
        [out addObject:_generatedImagePath];
    }
    return out;
}

// v261025-8: sandbox-stable absolute path for a generated image file.
// The stored value is a bare file name under Documents/genimg/.
+ (NSString *)absolutePathForGeneratedImage:(NSString *)fileName
{
    if (![fileName isKindOfClass:[NSString class]] || fileName.length == 0) return nil;
    // Defensive: strip any path separators someone may have baked in.
    NSString *name = [fileName lastPathComponent];
    if (name.length == 0) return nil;
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                        NSUserDomainMask, YES);
    if ([dirs count] == 0) return nil;
    NSString *docDir = [dirs objectAtIndex:0];
    return [[docDir stringByAppendingPathComponent:@"genimg"]
            stringByAppendingPathComponent:name];
}

#pragma mark - NSCoding

- (id)initWithCoder:(NSCoder *)coder
{
    if (self = [super init]) {
        // decodeObjectForKey: returns autoreleased; assign-through-copy
        // for NSString/NSDate (the property is declared `copy`).
        _role        = (MessageRole)[coder decodeIntegerForKey:@"role"];
        _content     = [[coder decodeObjectForKey:@"content"] copy];
        _contentHTML = [[coder decodeObjectForKey:@"contentHTML"] copy];
        _createdAt   = [[coder decodeObjectForKey:@"createdAt"] copy];
        _messageID   = [[coder decodeObjectForKey:@"messageID"] copy];
        _thinking    = [[coder decodeObjectForKey:@"thinking"] copy];
        _images      = [[coder decodeObjectForKey:@"images"] retain];
        // v261025-8: generated image file name (back-compat: nil on old
        // conversation files — the message then renders as plain text).
        _generatedImagePath = [[coder decodeObjectForKey:@"generatedImagePath"] copy];
        _generatedImagePaths = [[coder decodeObjectForKey:@"generatedImagePaths"] retain];
        // v261025-6: variants + currentVariantIndex. Back-compat: if the
        // keys are missing (old conv file), default to empty + -1.
        NSArray *decodedVariants = [coder decodeObjectForKey:@"variants"];
        // v261025-6: ternary — if the decoded value is a real NSArray, retain
        // it; otherwise fall back to an empty immutable array. NOTE: only
        // ONE `[` at the start of the condition (the cond is itself a single
        // message-send `[decodedVariants isKindOfClass:...]`). The double-
        // bracket `[[cond]` was a v261025-6 typo that broke compilation.
        _variants = [decodedVariants isKindOfClass:[NSArray class]]
                    ? [decodedVariants retain]
                    : [@[] retain];
        if ([coder containsValueForKey:@"currentVariantIndex"]) {
            _currentVariantIndex = [coder decodeIntegerForKey:@"currentVariantIndex"];
        } else {
            _currentVariantIndex = -1;
        }
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder
{
    [coder encodeInteger:(NSInteger)_role           forKey:@"role"];
    [coder encodeObject:_content                     forKey:@"content"];
    [coder encodeObject:_contentHTML                 forKey:@"contentHTML"];
    [coder encodeObject:_createdAt                   forKey:@"createdAt"];
    [coder encodeObject:_messageID                   forKey:@"messageID"];
    [coder encodeObject:_thinking                    forKey:@"thinking"];
    [coder encodeObject:_images                     forKey:@"images"];
    // v261025-8: image-gen result file name.
    if (_generatedImagePath) {
        [coder encodeObject:_generatedImagePath    forKey:@"generatedImagePath"];
    }
    if (_generatedImagePaths) {
        [coder encodeObject:_generatedImagePaths   forKey:@"generatedImagePaths"];
    }
    // v261025-6: variants + currentVariantIndex.
    [coder encodeObject:_variants                    forKey:@"variants"];
    [coder encodeInteger:(NSInteger)_currentVariantIndex
                                                  forKey:@"currentVariantIndex"];
}

#pragma mark - NSCopying

- (id)copyWithZone:(NSZone *)zone
{
    Message *copy = [[[self class] allocWithZone:zone] init];
    copy.role        = _role;
    // v261204: copy 属性的 setter 自身会 copy 一次；此前 [_xxx copy] 再赋值会
    // 多产生一个 +1 且无人释放 —— ConversationStore 每次异步归档快照都泄漏。
    // retain 属性（images/variants）同理，setter 已 retain，不再额外 copy。
    copy.content     = _content;
    copy.contentHTML = _contentHTML;
    copy.createdAt   = _createdAt;
    copy.messageID   = _messageID;
    // v261122-2: 补齐 thinking / images —— 旧实现漏拷，任何"按值拷贝"
    // （尤其 ConversationStore 异步落盘的快照）都会静默丢失思考内容和图片，
    // 归档后重新加载会丢思考块与聊天图片。
    copy.thinking    = _thinking;
    copy.images      = _images;
    // v261025-6: copy variants + index too.
    copy.variants = _variants;
    copy.currentVariantIndex = _currentVariantIndex;
    copy.generatedImagePath = _generatedImagePath;
    copy.generatedImagePaths = _generatedImagePaths;
    return copy;
}

#pragma mark - NSObject

- (void)dealloc
{
    [_content     release];
    [_contentHTML release];
    [_createdAt   release];
    [_messageID   release];
    [_thinking    release];
    [_images      release];
    [_variants    release];
    [_generatedImagePath release];
    [_generatedImagePaths release];
    [super dealloc];
}

#pragma mark - v261025-6 Variant helpers

// Snapshot the current LIVE content+thinking into a variant dict, append to
// the existing variants array. Returns the new array (autoreleased).
+ (NSArray *)pushCurrentLiveSnapshotIntoVariants:(NSArray *)existingVariants
                                         content:(NSString *)content
                                        thinking:(NSString *)thinking
{
    NSDictionary *snapshot = @{
        @"content":  content  ?: @"",
        @"thinking": thinking ?: @""
    };
    NSMutableArray *out = [NSMutableArray arrayWithArray:existingVariants ?: @[]];
    [out addObject:snapshot];
    return out;
}

// Read the displayed content — if currentVariantIndex == -1 (LIVE), return
// the message's content property; otherwise return the indexed variant's
// content. This is a pure read, no mutation.
+ (NSString *)displayedContentForMessage:(Message *)message
{
    if (!message) return nil;
    if (message.currentVariantIndex < 0 ||
        ![message.variants isKindOfClass:[NSArray class]] ||
        message.currentVariantIndex >= (NSInteger)[message.variants count]) {
        return message.content ?: @"";
    }
    NSDictionary *v = [message.variants objectAtIndex:message.currentVariantIndex];
    NSString *c = [v objectForKey:@"content"];
    return [c isKindOfClass:[NSString class]] ? c : @"";
}

+ (NSString *)displayedThinkingForMessage:(Message *)message
{
    if (!message) return nil;
    if (message.currentVariantIndex < 0 ||
        ![message.variants isKindOfClass:[NSArray class]] ||
        message.currentVariantIndex >= (NSInteger)[message.variants count]) {
        return message.thinking ?: @"";
    }
    NSDictionary *v = [message.variants objectAtIndex:message.currentVariantIndex];
    NSString *t = [v objectForKey:@"thinking"];
    return [t isKindOfClass:[NSString class]] ? t : @"";
}

@end
