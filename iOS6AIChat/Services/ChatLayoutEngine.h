//
//  ChatLayoutEngine.h
//  iOS6AIChat
//
//  聊天系统 v2 的单一布局/测高引擎。
//
//  · 输入：Message + 外层宽度。
//  · 输出：ChatLayout —— 包含气泡 frame、总行高、以及每个块在气泡坐标系内的
//    frame（文字 / 思考卡 / 横滑卡 / 生图 / 图片条）。
//  · cell 的 applyMessage: 与 heightForRow 都只消费同一份 ChatLayout：
//    渲染、测量、行高三者同源，不再各自算一套。
//
//  状态：
//    · 思考卡展开状态存本类静态表（按 messageID 派生的 key），与旧
//      gExpandedThinking 等价；切换时清空布局缓存。
//    · 流式消息 ID 集合由 ChatRenderPipeline 维护。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "ChatDocument.h"

@class Message, ChatBlock;

typedef enum {
    ChatLayoutItemTypeText           = 0,
    ChatLayoutItemTypeThinkingCard   = 1,
    ChatLayoutItemTypeScrollCard     = 2,
    ChatLayoutItemTypeGeneratedImage = 3,
    ChatLayoutItemTypeImageStrip     = 4
} ChatLayoutItemType;

@interface ChatLayoutItem : NSObject
{
    ChatLayoutItemType _type;
    NSInteger _blockIndex;
    CGRect _frame;
    ChatBlock *_block;
    CGRect _toggleFrame;
    CGRect _bodyFrame;
    CGRect _separatorFrame;
    BOOL _expanded;
    NSString *_headerTitle;
    CGFloat _contentWidth;
    CGFloat _contentHeight;
    NSArray *_thumbRects;
    NSRange _textRange;
}

@property (nonatomic, assign) ChatLayoutItemType type;
@property (nonatomic, assign) NSInteger blockIndex;
@property (nonatomic, assign) CGRect frame;            // 相对气泡坐标
@property (nonatomic, retain) ChatBlock *block;
// 文本块 tile 化时，本条 item 对应的整段文本字符范围（默认全文）。
@property (nonatomic, assign) NSRange textRange;

// 思考卡
@property (nonatomic, assign) CGRect toggleFrame;
@property (nonatomic, assign) CGRect bodyFrame;
@property (nonatomic, assign) CGRect separatorFrame;
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, copy) NSString *headerTitle;

// 横滑卡
@property (nonatomic, assign) CGFloat contentWidth;
@property (nonatomic, assign) CGFloat contentHeight;

// 图片条（每张缩略图的 frame，NSValue 包 CGRect，相对气泡坐标）
@property (nonatomic, retain) NSArray *thumbRects;

@end

@interface ChatLayout : NSObject
{
    CGRect _bubbleFrame;          // 相对 cell 坐标
    CGFloat _rowHeight;
    CGFloat _bubbleWidth;
    CGFloat _bubbleHeight;
    CGFloat _headerH;
    CGFloat _outerWidth;
    BOOL _showAvatar;
    BOOL _useBubble;
    BOOL _isErrorBubble;
    BOOL _isGenImage;
    NSArray *_items;
    ChatDocument *_document;
}

@property (nonatomic, assign) CGRect bubbleFrame;
@property (nonatomic, assign) CGFloat rowHeight;
@property (nonatomic, assign) CGFloat bubbleWidth;
@property (nonatomic, assign) CGFloat bubbleHeight;
@property (nonatomic, assign) CGFloat headerH;
@property (nonatomic, assign) CGFloat outerWidth;
@property (nonatomic, assign) BOOL showAvatar;
@property (nonatomic, assign) BOOL useBubble;
@property (nonatomic, assign) BOOL isErrorBubble;
@property (nonatomic, assign) BOOL isGenImage;
@property (nonatomic, retain) NSArray *items;
@property (nonatomic, retain) ChatDocument *document;

@end

@interface ChatLayoutEngine : NSObject

// 唯一布局入口（cell 与 heightForRow 共用）。
+ (ChatLayout *)layoutForMessage:(Message *)message outerWidth:(CGFloat)outerWidth;

// 宽度/几何 helper（与布局严格同源）。
+ (CGFloat)contentMaxWidthForOuterWidth:(CGFloat)outerWidth;
+ (CGFloat)userBubbleMaxWidthForOuterWidth:(CGFloat)outerWidth;
+ (CGFloat)unifiedTextWidthForOuterWidth:(CGFloat)outerWidth;
+ (CGFloat)aiTextWidthForOuterWidth:(CGFloat)outerWidth;
+ (CGFloat)genImageDisplayWidthForOuterWidth:(CGFloat)outerWidth;

// 思考卡展开状态（内存态，不落盘）。
+ (BOOL)isThinkingExpanded:(NSString *)key;
+ (void)setThinkingExpanded:(BOOL)expanded forKey:(NSString *)key;

// 主题/字号切换或状态变化时清空布局缓存。
+ (void)flushLayoutCaches;

@end
