//
//  ConversationStore.h
//  iOS6AIChat
//
//  Tiny disk store: every Conversation is archived to a single
//  .conv file in <Documents>/Conversations/. We keep an index of
//  conversation IDs sorted by updatedAt desc and reload on demand
//  so we don't have to keep everything in RAM.
//

#import <Foundation/Foundation.h>
#import "Conversation.h"

@interface ConversationStore : NSObject

+ (instancetype)sharedStore;

@property (nonatomic, readonly) NSArray *conversations;       // sorted by updatedAt desc
// v261130-ios5: With deployment < 6.0 the iOS7.1 SDK headers no longer treat
// dispatch_queue_t as an ObjC object, so `retain` is a compile error. On iOS5
// the correct MRC memory management is `assign` + explicit dispatch_release
// in dealloc (see .m). The deployment >= 6.0 branch is byte-identical to the
// production build.
#if __IPHONE_OS_VERSION_MIN_REQUIRED < 60000
@property (nonatomic, assign) dispatch_queue_t saveQueue;     // iOS5: C type
#else
@property (nonatomic, retain) dispatch_queue_t saveQueue;     // v261116-3: serial async 落盘 queue
#endif

- (Conversation *)conversationWithID:(NSString *)conversationID;
- (void)saveConversation:(Conversation *)conversation;
- (void)deleteConversationWithID:(NSString *)conversationID;
- (Conversation *)createNewConversation;
- (NSInteger)numberOfConversations;

// Safe unarchive for untrusted/corrupt data (no @try available under this toolchain).
// Validates bplist container graph, object bounds, UIDs, acyclic container refs and
// NSKeyedArchiver class whitelist BEFORE calling NSKeyedUnarchiver, then normalizes
// every decoded field's type. Returns autoreleased Conversation or nil on failure.
+ (Conversation *)conversationFromArchivedData:(NSData *)data;

@end
