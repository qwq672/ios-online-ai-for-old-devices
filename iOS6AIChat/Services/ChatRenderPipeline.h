//
//  ChatRenderPipeline.h
//  iOS6AIChat
//
//  聊天系统 v2 统一入口（AICHAT_CHAT_V2 / FLAT_REFACTOR 验证变体）。
//
//  收拢旧实现里散落的四套状态：
//    · Markdown 渲染结果（IncrementalRenderer + gRenderedAttrCache）
//    · 高度缓存（gHeightCache）
//    · 流式消息标记（gStreamingMessageIDs）
//    · 单次 memo（gLastRender* / gLastHeight*）
//
//  新管线：
//    Message ──► ChatRenderPipeline(documentForMessage:) ──► ChatDocument（块模型）
//            └─► ChatLayoutEngine(layoutForMessage:) ──► ChatLayout（唯一坐标/高度）
//    cell 渲染与 heightForRow 只消费同一份 ChatLayout。
//
//  缓存：
//    · 文档缓存：完成态按 (messageID, width, 正文/思考 hash, 变体) 缓存。
//    · 流式文档不缓存（内容每 chunk 变化），由布局引擎的单条 memo 兜住同
//      chunk 内的重复查询，避免“每个 token 生成一个缓存条目”。
//    · 主题/字号切换调用 flushCaches 清空文档、增量渲染与布局缓存。
//

#ifdef AICHAT_CHAT_V2

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class Message, ChatDocument, ChatLayout;

@interface ChatRenderPipeline : NSObject

// 渲染 + 解析出消息文档（块模型）。
+ (ChatDocument *)documentForMessage:(Message *)message width:(CGFloat)width;

// 唯一布局入口：内部取文档并交给 ChatLayoutEngine 计算坐标/高度。
+ (ChatLayout *)layoutForMessage:(Message *)message outerWidth:(CGFloat)outerWidth;

// 流式消息标记（与旧 ChatMessageCell 的 markMessage* 语义一致）。
+ (void)markMessageStreaming:(NSString *)messageID;
+ (void)markMessageDone:(NSString *)messageID;
+ (BOOL)isMessageStreaming:(NSString *)messageID;

// 只清布局缓存（思考卡展开/收起、内容形状突变时）。
+ (void)flushLayoutCaches;

// 清全部渲染相关缓存（主题/字号切换）。
+ (void)flushCaches;

@end

#endif
