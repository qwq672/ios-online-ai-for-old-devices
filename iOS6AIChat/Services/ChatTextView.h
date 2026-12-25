//
//  ChatTextView.h
//  iOS6AIChat
//
//  聊天系统 v2 的文本渲染底座（iOS 5 起可用）。
//
//  · ChatCTText    —— 把 MarkdownParser 产出的 UIKit 风格 NSAttributedString
//                     一次性转换成 CoreText 可直接测量/绘制的 CFAttributedString，
//                     并缓存 CTFramesetter。测量（height/宽度）与绘制
//                     （CTFrameDraw）使用同一个 framesetter / 同一宽度，天然同源。
//  · ChatTextView  —— 只负责按给定 frame 用 CoreText 画一份 ChatCTText 的 UIView，
//                     支持链接点击（手写 markdown 链接 + 文本里的裸 URL）。
//
//  为什么不用 UITextView/UILabel：
//    iOS 5/6 的 UITextView 是 WebKit 实现，每次 attributedText= 都重建整篇
//    HTML 文档；UILabel 的 sizeThatFits 与富文本绘制也常不同源。CoreText
//    自 iOS 3.2 起可用，测量与绘制共用一套排版结果，且没有 WebKit 装载开销。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>

@protocol ChatTextViewDelegate <NSObject>
@optional
- (void)chatTextView:(UIView *)textView didTapURL:(NSURL *)url;
@end

@interface ChatCTText : NSObject
{
@private
    CFAttributedStringRef _ctAttr;
    CTFramesetterRef _ctFramesetter;
    NSString *_plainString;
    NSUInteger _length;
    BOOL _hasBackground;

    CTFrameRef _frameCache[4];
    NSRange _frameRangeCache[4];
    CGFloat _frameWCache[4];
    CGFloat _frameHCache[4];
    NSUInteger _frameTickCache[4];
    NSUInteger _frameClock;

    BOOL _measureValid[8];
    NSRange _measureRangeCache[8];
    CGFloat _measureWCache[8];
    CGSize _measureSzCache[8];
    NSUInteger _measureNext;

    BOOL _maxLineWidthValid[4];
    CGFloat _maxLineWidthW[4];
    CGFloat _maxLineWidthVal[4];
    NSUInteger _maxLineWidthNext;

    CGFloat _tileWidthCache[2];
    CGFloat _tileMaxHCache[2];
    NSArray *_tileRangesCache[2];
    NSUInteger _tileCacheNext;
}

// 转换 NSAttributedString（UIKit 属性键：NSFont / NSForegroundColor /
// NSBackgroundColor / NSUnderline / NSParagraphStyle / NSLink）为 CoreText 属性。
- (id)initWithAttributedString:(NSAttributedString *)attr;

// 便捷构造：纯文本 + 字体 + 颜色（用于思考正文等）。
+ (ChatCTText *)textWithString:(NSString *)string
                          font:(UIFont *)font
                         color:(UIColor *)color;

// 在给定宽度约束下测量所需高度（宽度回包实际使用宽度）。
- (CGSize)measureSizeForWidth:(CGFloat)width;

// v261216-B99: 只测量/绘制全文中的某一段字符范围（长文本 tile 用）。
- (CGSize)measureSizeForRange:(NSRange)range width:(CGFloat)width;
- (void)drawRange:(NSRange)range inContext:(CGContextRef)ctx bounds:(CGRect)bounds;
- (NSString *)urlAtPoint:(CGPoint)point inBounds:(CGRect)bounds range:(NSRange)range;

// 不换行时最长一行的像素宽度（用于横滑卡片内容宽度）。
- (CGFloat)maxLineWidth;

// 在给定宽度约束下（按同样的换行规则）最长一行的像素宽度。
- (CGFloat)maxLineWidthForWidth:(CGFloat)width;

// v261216-B99: 按行边界把长文本切成多个有界高度的绘制块（每个不超过
// maxHeight），返回覆盖全文的 NSValue(NSRange) 数组。用于避免整条长回复
// 作为单个巨型 ChatTextView 分配大位图/一次性排版。
- (NSArray *)tileRangesForWidth:(CGFloat)width maxHeight:(CGFloat)maxHeight;

// 在 CGContext 中绘制（坐标原点左上、y 向下，与 UIView drawRect: 一致）。
- (void)drawInContext:(CGContextRef)ctx bounds:(CGRect)bounds;

// 点击位置命中的链接（NSLinkAttributeName 或裸 URL），无链接返回 nil。
- (NSString *)urlAtPoint:(CGPoint)point inBounds:(CGRect)bounds;

- (NSUInteger)length;

@end

@interface ChatTextView : UIView
{
@private
    ChatCTText *_ctText;
    NSRange _charRange;
    id<ChatTextViewDelegate> _delegate;
}

@property (nonatomic, retain) ChatCTText *ctText;
// 当前视图要绘制/命中检测的字符范围；默认全文。
@property (nonatomic, assign) NSRange charRange;
@property (nonatomic, assign) id<ChatTextViewDelegate> delegate;

- (void)setCtText:(ChatCTText *)ctText range:(NSRange)range;
- (void)setAttributedText:(NSAttributedString *)attr;

@end
