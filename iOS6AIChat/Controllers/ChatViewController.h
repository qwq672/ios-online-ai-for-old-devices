//
//  ChatViewController.h
//  iOS6AIChat
//

#import <UIKit/UIKit.h>
#import "Conversation.h"
#import "NetworkService.h"
#import "ComposerView.h"
#import "ComposerPlusMenuView.h"
#import "ChatMessageCell.h"

extern NSString *const ChatViewControllerDidLoadConversationNotification;
extern NSString *const ChatViewControllerConversationIDKey;
extern NSString *const ChatViewControllerCurrentConversationIDKey;
// v261217: 当前会话/会话列表变化通知（抽屉侧栏刷新「当前对话」标题与最近对话）。
extern NSString *const ChatViewControllerConversationListDidChangeNotification;

@interface ChatViewController : UIViewController
                              <UITableViewDataSource,
                               UITableViewDelegate,
                               NetworkServiceDelegate,
                               ComposerViewDelegate,
                               ComposerPlusMenuDelegate,
                               ChatMessageCellDelegate,
                               UIAlertViewDelegate>

@property (nonatomic, retain) UITableView *tableView;
@property (nonatomic, retain) Conversation *conversation;
@property (nonatomic, retain) NetworkService *networkService;

- (void)loadConversation:(Conversation *)conversation;
- (void)startNewConversation;

@end
