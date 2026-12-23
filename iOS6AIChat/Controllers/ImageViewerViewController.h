//
//  ImageViewerViewController.h
//  iOS6AIChat
//
//  Full-screen image viewer for generated images, user message images,
//  pending composer images and remote web images.
//  iOS 5/6/7+ compatible (MRC, no exceptions).
//
//  Each item in `items` is an NSDictionary with ONE of these keys:
//    @"path"    : NSString — absolute local image file path
//    @"dataURL" : NSString — "data:image/...;base64,...."
//    @"url"     : NSString — remote http/https image URL
//    @"image"   : UIImage  — already in memory
//

#import <UIKit/UIKit.h>

@interface ImageViewerViewController : UIViewController

- (id)initWithItems:(NSArray *)items initialIndex:(NSInteger)initialIndex;

+ (void)presentFromViewController:(UIViewController *)presenter
                            items:(NSArray *)items
                     initialIndex:(NSInteger)initialIndex;

@end
