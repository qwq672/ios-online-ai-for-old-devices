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
    m.content = [content isKindOfClass:[NSString class]] ? content : @"";
    m.createdAt = [NSDate date];
    // v261204: NSUUID 是 iOS6+ 类，iOS5 验证版首次发消息即崩溃。CFUUIDCreate 全版本可用。
    CFUUIDRef _uuid = CFUUIDCreate(kCFAllocatorDefault);
    CFStringRef _uuidStr = _uuid ? CFUUIDCreateString(kCFAllocatorDefault, _uuid) : NULL;
    if (_uuid) CFRelease(_uuid);
    if (_uuidStr) {
        m.messageID = (NSString *)_uuidStr;
        CFRelease(_uuidStr);
    } else {
        m.messageID = [[NSProcessInfo processInfo] globallyUniqueString];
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
        // Never use decodeIntegerForKey:/decodeBoolForKey: on unvalidated archive
        // values: NSKeyedUnarchiver raises NSInvalidArgumentException if the
        // stored object is not an NSNumber, and this target cannot use @try.
        // decodeObjectForKey: + explicit class checks never raise on type mismatch.
        id rawRole = [coder decodeObjectForKey:@"role"];
        _role = [rawRole isKindOfClass:[NSNumber class]] ? (MessageRole)[rawRole integerValue] : MessageRoleAssistant;
        if (_role < MessageRoleUser || _role > MessageRoleSystem) _role = MessageRoleAssistant;

        id v = [coder decodeObjectForKey:@"content"];
        _content = [v isKindOfClass:[NSString class]] ? [v copy] : nil;
        v = [coder decodeObjectForKey:@"contentHTML"];
        _contentHTML = [v isKindOfClass:[NSString class]] ? [v copy] : nil;
        v = [coder decodeObjectForKey:@"createdAt"];
        _createdAt = [v isKindOfClass:[NSDate class]] ? [v copy] : nil;
        v = [coder decodeObjectForKey:@"messageID"];
        _messageID = [v isKindOfClass:[NSString class]] ? [v copy] : nil;
        v = [coder decodeObjectForKey:@"thinking"];
        _thinking = [v isKindOfClass:[NSString class]] ? [v copy] : nil;
        v = [coder decodeObjectForKey:@"images"];
        _images = [v isKindOfClass:[NSArray class]] ? [v retain] : nil;
        v = [coder decodeObjectForKey:@"generatedImagePath"];
        _generatedImagePath = [v isKindOfClass:[NSString class]] ? [v copy] : nil;
        v = [coder decodeObjectForKey:@"generatedImagePaths"];
        _generatedImagePaths = [v isKindOfClass:[NSArray class]] ? [v retain] : nil;

        NSArray *decodedVariants = [coder decodeObjectForKey:@"variants"];
        _variants = [decodedVariants isKindOfClass:[NSArray class]]
                    ? [decodedVariants retain]
                    : [@[] retain];
        id rawIdx = [coder decodeObjectForKey:@"currentVariantIndex"];
        if ([rawIdx isKindOfClass:[NSNumber class]]) {
            _currentVariantIndex = [rawIdx integerValue];
        } else {
            _currentVariantIndex = -1;
        }
        if (_currentVariantIndex < -1 || _currentVariantIndex >= (NSInteger)[_variants count]) {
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
    NSString *body = [content isKindOfClass:[NSString class]] ? content : @"";
    NSString *think = [thinking isKindOfClass:[NSString class]] ? thinking : @"";
    NSDictionary *snapshot = @{
        @"content":  body,
        @"thinking": think
    };
    NSArray *base = [existingVariants isKindOfClass:[NSArray class]] ? existingVariants : @[];
    NSMutableArray *out = [NSMutableArray arrayWithArray:base];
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
        return [message.content isKindOfClass:[NSString class]] ? message.content : @"";
    }
    id v = [message.variants objectAtIndex:message.currentVariantIndex];
    if (![v isKindOfClass:[NSDictionary class]]) {
        return [message.content isKindOfClass:[NSString class]] ? message.content : @"";
    }
    id c = [(NSDictionary *)v objectForKey:@"content"];
    return [c isKindOfClass:[NSString class]] ? c : @"";
}

+ (NSString *)displayedThinkingForMessage:(Message *)message
{
    if (!message) return nil;
    if (message.currentVariantIndex < 0 ||
        ![message.variants isKindOfClass:[NSArray class]] ||
        message.currentVariantIndex >= (NSInteger)[message.variants count]) {
        return [message.thinking isKindOfClass:[NSString class]] ? message.thinking : nil;
    }
    id v = [message.variants objectAtIndex:message.currentVariantIndex];
    if (![v isKindOfClass:[NSDictionary class]]) {
        return [message.thinking isKindOfClass:[NSString class]] ? message.thinking : nil;
    }
    id t = [(NSDictionary *)v objectForKey:@"thinking"];
    return [t isKindOfClass:[NSString class]] ? t : @"";
}

@end
