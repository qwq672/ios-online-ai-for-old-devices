//
//  IconDrawing.h
//  iOS6AIChat
//
//  Pure CoreGraphics icon renderer — used for:
//    - Composer toggle buttons (DT / Web / Upload)
//    - Composer Send button (arrow)
//    - Tab bar custom icons (gear for Settings)
//
//  All icons are drawn as silhouettes in a single colour, so the caller
//  can reuse the same drawing for any tint by passing in the colour.
//

#import <UIKit/UIKit.h>

typedef enum {
    IconTypeLightbulb = 0,   // Deep Thinking
    IconTypeGlobe,            // Web Search
    IconTypeCamera,           // Image Upload
    IconTypeSendArrow,        // Send (paper plane / arrow)
    IconTypeGear,             // Settings
    IconTypeChatBubble,       // Chat
    IconTypeClock,            // History
    IconTypeRefresh,          // Regenerate reply (circular arrow)
    IconTypeCopy,             // Copy (two overlapping rectangles)
    IconTypeHamburger,        // Drawer menu (three horizontal lines)
    IconTypeLayers,           // Model management (stacked layers)
    IconTypePerson,           // Character management (person silhouette)
    IconTypeDoc,              // Log viewer (document with lines)
    IconTypeExport,           // v261025-6: Export conversations (downward arrow into tray)
    IconTypeImageGen,         // v261025-8: Image generation (photo frame + mountain + sun)
    IconTypeSparkle,          // v261204: Brand anchor / AI identity (four-point sparkle)
} IconType;

@interface IconDrawing : NSObject

// Render an icon at the given size, in the given colour. The icon is
// a flat silhouette; transparency outside the silhouette.
+ (UIImage *)imageForType:(IconType)type
                     size:(CGSize)size
                    color:(UIColor *)color;

// v261204: 头像铭牌（双色渐变 + 描边 + 内高光，iOS5/6 拟物；iOS7+ 传 flat=YES 走纯色）。
// glyph 用单字（AI 用 "✦" 概念，用户用首字）由调用方在中央绘制，此方法只出底板。
+ (UIImage *)avatarPlateImageForAI:(BOOL)isAI
                              size:(CGSize)size
                              flat:(BOOL)flat;

// v261204: 展开/收起 chevron（右指，展开时调用方旋转 90°）。
+ (UIImage *)chevronImageWithColor:(UIColor *)color size:(CGSize)size;

// v261204-2: 预渲染圆角图片（CoreGraphics 裁剪 + 描边，iOS5 兼容）。
// 用于聊天图片缩略图：把圆角烘焙进位图，滚动时不再layer.cornerRadius
// +clipsToBounds 触发离屏渲染（老设备滑动卡顿元凶）。返回新图，autorelease。
+ (UIImage *)roundedImage:(UIImage *)img
               targetSize:(CGSize)targetSize
                   radius:(CGFloat)radius
              borderColor:(UIColor *)borderColor
              borderWidth:(CGFloat)borderWidth;

@end
