//
//  ConversationStore.m
//  iOS6AIChat
//

#import "ConversationStore.h"
#include <stdio.h>   // v261125-3: rename() for atomic archive write

static NSString * const kConversationsDirName = @"Conversations";
static NSString * const kConvFileExtension     = @"conv";

@interface ConversationStore ()
@property (nonatomic, retain) NSMutableArray *mutableConversations;
@property (nonatomic, retain) NSString *conversationsDir;
@end

@implementation ConversationStore

@synthesize mutableConversations=_mutableConversations, conversationsDir=_conversationsDir;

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
        // CRITICAL: MRC retain — [NSMutableArray array] is autoreleased.
        // Assigning directly to the ivar without retain means the array
        // gets deallocated at the next runloop drain, and any subsequent
        // access (e.g. saveConversation:) hits a dangling pointer → crash.
        _mutableConversations = [[NSMutableArray array] retain];
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                NSUserDomainMask,
                                                                YES) lastObject];
        _conversationsDir = [[docs stringByAppendingPathComponent:kConversationsDirName] retain];
        // v261205: 检查目录创建结果 —— 失败时归档会静默失败导致重启后全丢，
        // 至少记录日志便于诊断（不阻断启动）。
        NSError *dirErr = nil;
        BOOL dirOK = [[NSFileManager defaultManager] createDirectoryAtPath:_conversationsDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&dirErr];
        if (!dirOK) {
            NSLog(@"[ConversationStore] WARN create dir failed: %@ — conversations may not persist",
                  dirErr.localizedDescription ?: @"unknown");
        }
        // v261116-3: serial queue 异步落盘，保序避免并发写同一文件竞态
        self.saveQueue = dispatch_queue_create("com.aianywhere.convsave", DISPATCH_QUEUE_SERIAL);
        [self _loadAll];
    }
    return self;
}

- (NSArray *)conversations
{
    return [NSArray arrayWithArray:_mutableConversations];
}

- (Conversation *)conversationWithID:(NSString *)conversationID
{
    if (!conversationID) return nil;
    for (Conversation *c in _mutableConversations) {
        if ([c.conversationID isEqualToString:conversationID]) return c;
    }
    // Lazy-load from disk if missing.
    NSString *path = [_conversationsDir stringByAppendingPathComponent:
                      [conversationID stringByAppendingPathExtension:kConvFileExtension]];
    Conversation *loaded = [NSKeyedUnarchiver unarchiveObjectWithFile:path];
    if (loaded) {
        [_mutableConversations addObject:loaded];
        [self _sortByUpdated];
    }
    return loaded;
}

- (void)saveConversation:(Conversation *)conversation
{
    if (!conversation) return;
    NSString *path = [_conversationsDir stringByAppendingPathComponent:
                      [conversation.conversationID stringByAppendingPathExtension:kConvFileExtension]];
    // v261129-fix: path 是 autoreleased，MRC 下 block 捕获不会 retain；
    // dispatch_async 到后台时 path 可能已被释放 → 野指针崩溃。copy 后在
    // block 末尾 release 配平。
    NSString *capturedPath = [path copy];

    // v261116-3: 异步落盘 — 旧实现 [NSKeyedArchiver archiveRootObject:toFile:] 同步
    // 在主线程执行，长对话（>200 条消息）落盘 200-500ms 卡 UI
    // 用 serial queue 保序，避免并发写同一文件产生竞态
    // v261122-2: 深拷贝快照（Conversation copyWithZone 会逐条 copy Message），
    // 彻底隔离主线程流式写入与后台归档，避免竞态崩溃。
    // v261125-3 (bug2 fix): 用临时文件 + rename() 原子替换，杜绝"写一半被
    // 强杀/jetsam → .conv 文件被截断 → 下次启动 unarchive 崩溃 → 黑屏闪退"。
    // rename() 在同一文件系统内是原子的：要么旧文件完整保留，要么被完整替换，
    // 绝不会留下半截文件。这正是"卡死后重进黑屏闪退"的根因修复。
    Conversation *convCopy = [conversation copy];
    dispatch_async(self.saveQueue, ^{
        NSString *tmpPath = [capturedPath stringByAppendingString:@".tmp"];
        // v261202-4: 去掉残留 @try —— cctools-port armv7 的异常表会在函数入口
        // SIGSEGV（全项目 v261024-19 已 STRIPPED，此处是遗漏）。archiveRootObject
        // 本身返回 BOOL，直接看返回值即可，无需异常。
        BOOL wrote = [NSKeyedArchiver archiveRootObject:convCopy toFile:tmpPath];
        if (!wrote) NSLog(@"ConversationStore save failed (archiveRootObject returned NO)");
        if (wrote) {
            if (rename([tmpPath fileSystemRepresentation],
                       [capturedPath fileSystemRepresentation]) != 0) {
                NSLog(@"ConversationStore rename failed, keeping old file");
                [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:NULL];
            }
        }
        [convCopy release];     // 配平上面的 copy —— 修掉每次保存泄漏一份会话
        [capturedPath release]; // 配平 block 外 copy，避免野指针
    });

    // Refresh in-memory copy.
    NSUInteger idx = NSNotFound;
    for (NSUInteger i = 0; i < [_mutableConversations count]; i++) {
        if ([[[_mutableConversations objectAtIndex:i] conversationID]
                isEqualToString:conversation.conversationID]) {
            idx = i; break;
        }
    }
    if (idx != NSNotFound) {
        [_mutableConversations replaceObjectAtIndex:idx withObject:conversation];
    } else {
        [_mutableConversations addObject:conversation];
    }
    [self _sortByUpdated];
}

- (void)deleteConversationWithID:(NSString *)conversationID
{
    if (!conversationID) return;
    NSString *path = [_conversationsDir stringByAppendingPathComponent:
                      [conversationID stringByAppendingPathExtension:kConvFileExtension]];
    // v261207-FIX (P1 会话复活)：旧代码主线程同步删文件，但 saveQueue 里
    // 可能有在途异步保存（saveConversation 的 block 尚未执行）随后把同一
    // 路径写回 → 删除的会话重启后"复活"。改为：内存数组仍同步移除（主线程
    // UI 依赖），文件删除派发到同一个 serial saveQueue，保证排在在途保存
    // 之后执行。capturedPath copy 防 block 异步时 autorelease 野指针。
    NSString *capturedPath = [path copy];
    dispatch_async(self.saveQueue, ^{
        [[NSFileManager defaultManager] removeItemAtPath:capturedPath error:NULL];
        [capturedPath release];
    });
    NSUInteger idx = NSNotFound;
    for (NSUInteger i = 0; i < [_mutableConversations count]; i++) {
        if ([[[_mutableConversations objectAtIndex:i] conversationID]
                isEqualToString:conversationID]) {
            idx = i; break;
        }
    }
    if (idx != NSNotFound) [_mutableConversations removeObjectAtIndex:idx];
}

- (Conversation *)createNewConversation
{
    Conversation *c = [Conversation newConversation];
    [self saveConversation:c];
    return c;
}

- (NSInteger)numberOfConversations
{
    return (NSInteger)[_mutableConversations count];
}

#pragma mark - Private

- (void)_loadAll
{
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:_conversationsDir
                                                                          error:NULL];
    NSMutableArray *loaded = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *fname in files) {
        if (![fname hasSuffix:kConvFileExtension]) continue;
        NSString *path = [_conversationsDir stringByAppendingPathComponent:fname];

        // v261125-4 (bug2 fix): 加载前的轻量完整性护卫。
        // 虽然归档已改为原子写，仍要防历史遗留的截断文件（老版本写坏的）。
        // 用纯数据检查（不用 @try —— 该 Theos 工具链在 armv7 上 @try 会
        // SIGSEGV，见 AppDelegate 头部注释）：文件必须非空、>=32 字节，
        // 且头部必须是 NSKeyedArchiver 的二进制 plist magic "bplist00"。
        // 不满足就把该文件改名隔离（.bad）后跳过，避免它每次启动都触发
        // unarchive 崩溃（黑屏 → 闪退）。原子写 + 这个护卫 = 双保险。
        NSData *blob = [NSData dataWithContentsOfFile:path];
        BOOL looksValid = (blob != nil && [blob length] >= 32);
        if (looksValid) {
            const unsigned char *bytes = [blob bytes];
            static const char plistMagic[] = "bplist00";
            for (NSUInteger i = 0; i < 8; i++) {
                if (bytes[i] != (unsigned char)plistMagic[i]) { looksValid = NO; break; }
            }
        }
        if (!looksValid) {
            NSLog(@"ConversationStore: quarantining corrupt file %@", fname);
            NSString *badPath = [path stringByAppendingString:@".bad"];
            [fm removeItemAtPath:badPath error:NULL];
            [fm moveItemAtPath:path toPath:badPath error:NULL];
            continue;
        }
        Conversation *c = [NSKeyedUnarchiver unarchiveObjectWithFile:path];
        if (c) [loaded addObject:c];
        else {
            // 头合法但解档仍失败（更深的损坏）——同样隔离，不让坏文件反复崩溃。
            NSString *badPath = [path stringByAppendingString:@".bad"];
            [fm removeItemAtPath:badPath error:NULL];
            [fm moveItemAtPath:path toPath:badPath error:NULL];
        }
    }
    // CRITICAL: MRC retain — `loaded` is autoreleased. Without retain,
    // the next runloop drain frees it and _mutableConversations becomes
    // a dangling pointer. (This was the second-launch crash cause.)
    [_mutableConversations release];
    _mutableConversations = [loaded retain];
    [self _sortByUpdated];
}

- (void)_sortByUpdated
{
    [_mutableConversations sortUsingComparator:^NSComparisonResult(Conversation *a, Conversation *b) {
        // v261217: 置顶（红封蜡书签）优先，其余按更新时间倒序。
        if (a.pinned != b.pinned) return a.pinned ? NSOrderedAscending : NSOrderedDescending;
        return [b.updatedAt compare:a.updatedAt];
    }];
}

- (void)dealloc
{
    [_mutableConversations release];
    [_conversationsDir release];
    // v261130-ios5: iOS5 下 saveQueue 是 assign 的 C 类型，需显式 dispatch_release；
    // deployment>=6.0 走原 retain 语义，字节不变。
#if __IPHONE_OS_VERSION_MIN_REQUIRED < 60000
    if (_saveQueue) dispatch_release(_saveQueue);
#else
    // v261116-3: 释放 saveQueue（MRC retain property）
    [_saveQueue release];
#endif
    [super dealloc];
}

@end
