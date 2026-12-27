//
//  Conversation.m
//  iOS6AIChat
//

#import "Conversation.h"

@implementation Conversation

@synthesize conversationID=_conversationID, title=_title, messages=_messages,
            createdAt=_createdAt, updatedAt=_updatedAt, pinned=_pinned;

+ (Conversation *)newConversation
{
    Conversation *c = [[[Conversation alloc] init] autorelease];
    // v261204: NSUUID 是 iOS6+ 类，iOS5 验证版首次建会话即 unrecognized selector 崩溃。
    // CFUUIDCreate 是 iOS2.0+ API，生成的字符串格式与 NSUUID.UUIDString 一致。
    CFUUIDRef _uuid = CFUUIDCreate(kCFAllocatorDefault);
    CFStringRef _uuidStr = _uuid ? CFUUIDCreateString(kCFAllocatorDefault, _uuid) : NULL;
    if (_uuid) CFRelease(_uuid);
    if (_uuidStr) {
        c.conversationID = [(NSString *)_uuidStr autorelease];
    } else {
        c.conversationID = [[NSProcessInfo processInfo] globallyUniqueString];
    }
    c.title = NSLocalizedString(@"New Chat", nil);
    c.messages = [NSMutableArray array];
    c.createdAt = [NSDate date];
    c.updatedAt = [NSDate date];
    return c;
}

- (void)appendMessage:(Message *)message
{
    if (!message || ![message isKindOfClass:[Message class]]) return;
    if (![_messages isKindOfClass:[NSMutableArray class]]) {
        self.messages = [NSMutableArray array];
    }
    [self.messages addObject:message];
    self.updatedAt = [NSDate date];

    // Derive title from the first user message (first ~20 chars).
    if (message.isUser && (_title == nil || [_title isEqualToString:NSLocalizedString(@"New Chat", nil)])) {
        NSString *raw = [message.content isKindOfClass:[NSString class]] ? message.content : nil;
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0 && [message.images count] > 0) {
            self.title = NSLocalizedString(@"[图片]", nil);
        } else {
            if ([raw length] > 20) raw = [[raw substringToIndex:20] stringByAppendingString:@"…"];
            self.title = raw.length > 0 ? raw : NSLocalizedString(@"New Chat", nil);
        }
    }
}

// v261103-10: remove the last message (used for -1200 retry without images).
- (void)removeLastMessage
{
    if ([self.messages count] > 0) {
        [self.messages removeLastObject];
        self.updatedAt = [NSDate date];
    }
}

- (void)updateLastAssistantMessageContent:(NSString *)content
{
    // For streaming — find the last assistant message and replace its content.
    if (![_messages isKindOfClass:[NSArray class]]) return;
    for (NSInteger i = (NSInteger)[_messages count] - 1; i >= 0; i--) {
        id obj = [_messages objectAtIndex:i];
        if (![obj isKindOfClass:[Message class]]) continue;
        Message *m = (Message *)obj;
        if (m.isAssistant) {
            m.content = [content isKindOfClass:[NSString class]] ? content : @"";
            self.updatedAt = [NSDate date];
            return;
        }
    }
}

- (Message *)lastMessage
{
    if (![_messages isKindOfClass:[NSArray class]] || [_messages count] == 0) return nil;
    id last = [_messages lastObject];
    return [last isKindOfClass:[Message class]] ? last : nil;
}

- (NSArray *)openAIMessages
{
    // OpenAI wants plain text content per message, drop HTML cache.
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:[_messages count]];
    for (id obj in _messages) {
        if (![obj isKindOfClass:[Message class]]) continue;
        Message *m = (Message *)obj;
        NSString *role = m.isUser      ? @"user" :
                         m.isAssistant ? @"assistant" : @"system";
        NSString *body = [m.content isKindOfClass:[NSString class]] ? m.content : @"";
        NSDictionary *dict = [NSDictionary dictionaryWithObjectsAndKeys:
                              role, @"role",
                              body, @"content",
                              nil];
        [arr addObject:dict];
    }
    return arr;
}

- (NSString *)displayTitle
{
    return (_title.length > 0) ? _title : NSLocalizedString(@"New Chat", nil);
}

#pragma mark - NSCoding

- (id)initWithCoder:(NSCoder *)coder
{
    if (self = [super init]) {
        id v = [coder decodeObjectForKey:@"conversationID"];
        _conversationID = [v isKindOfClass:[NSString class]] ? [v copy] : nil;
        v = [coder decodeObjectForKey:@"title"];
        _title = [v isKindOfClass:[NSString class]] ? [v copy] : nil;
        id decoded = [coder decodeObjectForKey:@"messages"];
        _messages = [[NSMutableArray alloc] init];
        if ([decoded isKindOfClass:[NSArray class]]) {
            for (id obj in (NSArray *)decoded) {
                if ([obj isKindOfClass:[Message class]]) [_messages addObject:obj];
            }
        }
        v = [coder decodeObjectForKey:@"createdAt"];
        _createdAt = [v isKindOfClass:[NSDate class]] ? [v copy] : nil;
        v = [coder decodeObjectForKey:@"updatedAt"];
        _updatedAt = [v isKindOfClass:[NSDate class]] ? [v copy] : nil;
        id rawPin = [coder decodeObjectForKey:@"pinned"];
        _pinned = [rawPin isKindOfClass:[NSNumber class]] ? [rawPin boolValue] : NO;
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder
{
    [coder encodeObject:_conversationID forKey:@"conversationID"];
    [coder encodeObject:_title           forKey:@"title"];
    [coder encodeObject:_messages        forKey:@"messages"];
    [coder encodeObject:_createdAt       forKey:@"createdAt"];
    [coder encodeObject:_updatedAt       forKey:@"updatedAt"];
    [coder encodeBool:_pinned            forKey:@"pinned"];
}

#pragma mark - NSCopying

- (id)copyWithZone:(NSZone *)zone
{
    Conversation *c = [[[self class] allocWithZone:zone] init];
    // v261204: copy 属性 setter 自身会 copy；此前 [_xxx copy] 再赋值多一次 +1 泄漏。
    c.conversationID = _conversationID;
    c.title           = _title;
    // v261122-2: 深拷贝每条 Message —— 旧实现 arrayWithArray 只拷数组壳，
    // Message 对象仍与原 conversation 共享。ConversationStore 把快照丢到
    // 后台 serial queue 用 NSKeyedArchiver 归档时，主线程正在 didReceiveChunk
    // 里改同一个 Message.content → 枚举/归档过程中对象被改 →
    // NSFastEnumerationMutation 崩溃或归档数据错乱。逐条 copy 后彻底隔离。
    NSMutableArray *msgCopies = [NSMutableArray arrayWithCapacity:[_messages count]];
    for (Message *m in _messages) {
        if (![m isKindOfClass:[Message class]]) continue;
        Message *mc = [m copy];
        if (mc) [msgCopies addObject:mc];
        [mc release];
    }
    c.messages        = msgCopies;
    c.createdAt       = _createdAt;
    c.updatedAt       = _updatedAt;
    c.pinned          = _pinned;
    return c;
}

#pragma mark - NSObject

- (void)dealloc
{
    [_conversationID release];
    [_title release];
    [_messages release];
    [_createdAt release];
    [_updatedAt release];
    [super dealloc];
}

@end
