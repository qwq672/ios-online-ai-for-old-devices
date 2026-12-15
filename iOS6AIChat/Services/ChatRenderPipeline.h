//
//  ChatRenderPipeline.h
//  iOS6AIChat
//
//  扁平重构测试版（AICHAT_FLAT_REFACTOR）聊天系统新架构核心。
//
//  历史背景（见 UI设计与体验评估笔记.md 13.36~13.42）：聊天系统反复出现的
//  "流式到完成跳变 / 下方一大空 / 文字溢出截断 / 卡片变空" 根因，几乎都集中在
//  同一处：渲染 attributed string、测高(boundingRect)、缓存 三条路径各自维护
//  状态，任何一处漏同步就产生几何漂移。旧实现里这些状态散落在 ChatMessageCell
//  的 gRenderedAttrCache / gHeightCache / gLastRender* 单例备忘录与
//  IncrementalRenderer 的 gIRStateCache 之间。
//
//  本模块把三者收拢为【单一产物 + 单一缓存】：
//    · ChatRenderedContent —— 一次渲染的不可变结果，同时持有 attr 与其在给定
//      宽度下测得的 textHeight；cell 渲染与 heightForMessage 消费同一个对象。
//    · ChatRenderPipeline —— 唯一的渲染/测高/缓存入口，按
//      (messageID, 内容 hash, 宽度, 流式标志, 变体索引) 做键缓存上面的产物。
//
//  仅在定义 AICHAT_FLAT_REFACTOR 的测试变体中启用；正式版代码路径完全不变。
//  所有 API 均为 iOS 5 安全（NSCache / NSAttributedString boundingRect 均为
//  iOS 4+ 已有），不引入任何 iOS 6/7-only 调用。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class Message;

// 单一渲染产物：attr 与其在该宽度下的实测文本高度，成对产生、成对消费。
@interface ChatRenderedContent : NSObject

@property (nonatomic, retain, readonly) NSAttributedString *attr;
@property (nonatomic, assign, readonly) CGFloat textHeight;
@property (nonatomic, assign, readonly) BOOL streaming;

- (id)initWithAttr:(NSAttributedString *)attr
        textHeight:(CGFloat)textHeight
         streaming:(BOOL)streaming;

@end

@interface ChatRenderPipeline : NSObject

// 唯一入口：返回该消息在给定宽度下的规范渲染产物（渲染+测高+缓存同源）。
// streaming 由调用方传入（ChatMessageCell 的 isMessageStreaming），使管线本身
// 保持无状态、不依赖 cell 的流式信号实现细节。
+ (ChatRenderedContent *)contentForMessage:(Message *)message
                                     width:(CGFloat)width
                                 streaming:(BOOL)streaming;

// 便捷入口：只要 attributed string（cell 渲染侧）。等价于 contentForMessage.attr。
+ (NSAttributedString *)attributedStringForMessage:(Message *)message
                                             width:(CGFloat)width
                                         streaming:(BOOL)streaming;

// 主题/字号切换时清空整条管线的缓存（attr 烘焙了颜色）。
+ (void)flushCaches;

@end
