//
//  ChatDocument.h
//  iOS6AIChat
//
//  聊天系统 v2 的「消息文档模型」。
//
//  旧 ChatMessageCell 把一条 AI 消息拆成三条互不统一的显示路径：
//  _textView（UITextView 富文本）/ _thinkingBlock（独立思考卡）/
//  _sectionsContainer+_inlineSections（穿插文字段/思考卡/横滑卡）。三条路径
//  各有各的显示条件、高度算法和缓存，任何一处漏同步就出现"卡片叠卡片 /
//  空卡片 / 下方一大空 / 流式到完成跳变"。
//
//  这里把一条消息统一解析为有序的 ChatBlock 列表：
//    ChatBlockTypeText        —— 一段富文本（ChatCTText）
//    ChatBlockTypeThinking    —— 可折叠思考卡（标题 + 正文）
//    ChatBlockTypeScrollCard  —— 表格/代码块横滑卡（定宽显示行 + 样式内容）
//
//  ChatBlock 只描述「要画什么」，不包含坐标；坐标由 ChatLayoutEngine 唯一
//  计算一次，cell 渲染与 heightForMessage 共用同一份布局结果。
//
//  当前解析输入仍是 MarkdownParser / IncrementalRenderer 产出的 attributed
//  string（含 \x00THINK\x00 标记与 ScrollCard 属性）；后续可把输入替换为
//  shared/markdown_ast 的中性 AST，而 block 模型与展示层无需再改。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class ChatCTText;

typedef enum {
    ChatBlockTypeText       = 0,
    ChatBlockTypeThinking   = 1,
    ChatBlockTypeScrollCard = 2
} ChatBlockType;

@interface ChatBlock : NSObject
{
    ChatBlockType _type;
    ChatCTText *_ctText;
    NSString *_title;
    NSString *_stateKey;
    NSInteger _index;
    BOOL _inlineThinking;
    BOOL _liveSegment;
    NSInteger _charCount;
    NSString *_cardType;
    NSArray *_cardRows;
    NSArray *_displayLines;
    CGFloat _cardContentWidth;
    CGFloat _cardTextHeight;
    NSAttributedString *_sourceSlice;
}

@property (nonatomic, assign) ChatBlockType type;

// 文本块 / 思考正文 / 横滑卡片内容（均已转换为 CoreText 可直接绘制的对象）
@property (nonatomic, retain) ChatCTText *ctText;

// 思考块
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *stateKey;
@property (nonatomic, assign) NSInteger index;
@property (nonatomic, assign) BOOL inlineThinking;
@property (nonatomic, assign) BOOL liveSegment;
@property (nonatomic, assign) NSInteger charCount;

// 横滑卡片
@property (nonatomic, copy) NSString *cardType;          // @"T" 表格 / @"C" 代码
@property (nonatomic, retain) NSArray *cardRows;
@property (nonatomic, retain) NSArray *displayLines;
@property (nonatomic, assign) CGFloat cardContentWidth;  // 最长行宽（+2pt 余量）
@property (nonatomic, assign) CGFloat cardTextHeight;    // 卡片正文高度（不含上下 padding）

// 增量复用标识：文本块的原始 attributed slice（或思考块纯文本包装）
@property (nonatomic, retain) NSAttributedString *sourceSlice;

@end

@interface ChatDocument : NSObject
{
    NSString *_messageID;
    NSArray *_blocks;
    BOOL _isUser;
    BOOL _isError;
    BOOL _thinkingLive;
    NSString *_displayedContent;
}

@property (nonatomic, copy) NSString *messageID;
@property (nonatomic, retain) NSArray *blocks;
@property (nonatomic, assign) BOOL isUser;
@property (nonatomic, assign) BOOL isError;
@property (nonatomic, assign) BOOL thinkingLive;
@property (nonatomic, copy) NSString *displayedContent;

// 从已渲染的 attributed string 解析出有序块列表（不含坐标/高度）。
+ (ChatDocument *)documentWithRenderedAttr:(NSAttributedString *)rendered
                          displayedContent:(NSString *)displayedContent
                         displayedThinking:(NSString *)displayedThinking
                                 messageID:(NSString *)messageID
                                    isUser:(BOOL)isUser
                                   isError:(BOOL)isError;

+ (ChatDocument *)documentWithRenderedAttr:(NSAttributedString *)rendered
                          displayedContent:(NSString *)displayedContent
                         displayedThinking:(NSString *)displayedThinking
                                 messageID:(NSString *)messageID
                                    isUser:(BOOL)isUser
                                   isError:(BOOL)isError
                          previousBlocks:(NSArray *)previousBlocks;

@end
