//
//  ImageViewerViewController.m
//  iOS6AIChat
//

#import "ImageViewerViewController.h"
#import "MbedTLSHTTPClient.h"
#import "NSDataBase64.h"
#import "ChatImageSupport.h"
#import <QuartzCore/QuartzCore.h>
#include <objc/message.h>

@interface AIImageViewerPage : NSObject
@property (nonatomic, retain) UIView *container;
@property (nonatomic, retain) UIScrollView *zoomScroll;
@property (nonatomic, retain) UIImageView *imageView;
@property (nonatomic, retain) UIActivityIndicatorView *spinner;
@property (nonatomic, retain) UIImage *image;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) BOOL loadFailed;
@end

@implementation AIImageViewerPage
@synthesize container=_container, zoomScroll=_zoomScroll, imageView=_imageView,
            spinner=_spinner, image=_image, loading=_loading, loadFailed=_loadFailed;
- (void)dealloc
{
    [_container release];
    [_zoomScroll release];
    [_imageView release];
    [_spinner release];
    [_image release];
    [super dealloc];
}
@end

@interface ImageViewerViewController () <UIScrollViewDelegate>
@property (nonatomic, retain) NSArray *items;
@property (nonatomic, assign) NSInteger currentIndex;
@property (nonatomic, retain) UIScrollView *pager;
@property (nonatomic, retain) UIView *topBar;
@property (nonatomic, retain) UILabel *titleLabel;
@property (nonatomic, retain) UIButton *closeButton;
@property (nonatomic, retain) UIView *bottomBar;
@property (nonatomic, retain) UIButton *saveButton;
@property (nonatomic, retain) UIButton *shareButton;
@property (nonatomic, retain) UILabel *toastLabel;
@property (nonatomic, retain) NSMutableArray *pages;
@end

@implementation ImageViewerViewController

@synthesize items=_items, currentIndex=_currentIndex, pager=_pager,
            topBar=_topBar, titleLabel=_titleLabel, closeButton=_closeButton,
            bottomBar=_bottomBar, saveButton=_saveButton, shareButton=_shareButton,
            toastLabel=_toastLabel, pages=_pages;

- (id)initWithItems:(NSArray *)items initialIndex:(NSInteger)initialIndex
{
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _items = [items retain];
        NSInteger n = (NSInteger)[items count];
        if (initialIndex < 0) initialIndex = 0;
        if (n > 0 && initialIndex >= n) initialIndex = n - 1;
        _currentIndex = initialIndex;
    }
    return self;
}

+ (void)presentFromViewController:(UIViewController *)presenter
                            items:(NSArray *)items
                     initialIndex:(NSInteger)initialIndex
{
    if (!presenter || ![items isKindOfClass:[NSArray class]] || [items count] == 0) return;
    ImageViewerViewController *vc = [[ImageViewerViewController alloc] initWithItems:items initialIndex:initialIndex];
    if ([presenter respondsToSelector:@selector(presentViewController:animated:completion:)]) {
        [presenter presentViewController:vc animated:YES completion:nil];
    } else {
        [presenter presentModalViewController:vc animated:YES];
    }
    [vc release];
}

- (void)loadView
{
    CGRect bounds = [UIScreen mainScreen].bounds;
    UIView *root = [[UIView alloc] initWithFrame:bounds];
    root.backgroundColor = [UIColor blackColor];
    root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = root;
    [root release];

    CGRect b = self.view.bounds;

    _pager = [[UIScrollView alloc] initWithFrame:b];
    _pager.pagingEnabled = YES;
    _pager.bounces = NO;
    _pager.showsHorizontalScrollIndicator = NO;
    _pager.showsVerticalScrollIndicator = NO;
    _pager.delegate = self;
    _pager.backgroundColor = [UIColor blackColor];
    _pager.contentSize = CGSizeMake(b.size.width * [self.items count], b.size.height);
    [self.view addSubview:_pager];

    _pages = [[NSMutableArray alloc] init];
    for (NSUInteger i = 0; i < [self.items count]; i++) {
        AIImageViewerPage *page = [[AIImageViewerPage alloc] init];

        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(i * b.size.width, 0, b.size.width, b.size.height)];
        container.backgroundColor = [UIColor blackColor];

        UIScrollView *zs = [[UIScrollView alloc] initWithFrame:container.bounds];
        zs.minimumZoomScale = 1.0;
        zs.maximumZoomScale = 4.0;
        zs.delegate = self;
        zs.showsHorizontalScrollIndicator = NO;
        zs.showsVerticalScrollIndicator = NO;
        zs.backgroundColor = [UIColor clearColor];
        zs.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        UIImageView *iv = [[UIImageView alloc] initWithFrame:zs.bounds];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = YES;
        iv.backgroundColor = [UIColor clearColor];

        UITapGestureRecognizer *oneTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_toggleBars:)];
        oneTap.numberOfTapsRequired = 1;
        [iv addGestureRecognizer:oneTap];
        [oneTap release];

        UITapGestureRecognizer *twoTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_handleDoubleTap:)];
        twoTap.numberOfTapsRequired = 2;
        [iv addGestureRecognizer:twoTap];
        [twoTap release];

        [oneTap requireGestureRecognizerToFail:twoTap]; // note: single waits for double

        UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhiteLarge];
        sp.center = CGPointMake(container.bounds.size.width / 2.0, container.bounds.size.height / 2.0);
        sp.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                              UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;

        [zs addSubview:iv];
        [container addSubview:zs];
        [container addSubview:sp];
        [_pager addSubview:container];

        page.container = container;
        page.zoomScroll = zs;
        page.imageView = iv;
        page.spinner = sp;

        [container release];
        [zs release];
        [iv release];
        [sp release];

        [_pages addObject:page];
        [page release];
    }

    // Top bar
    _topBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, b.size.width, 44)];
    _topBar.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.82];
    _topBar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleBottomMargin;

    _closeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_closeButton setTitle:@"关闭" forState:UIControlStateNormal];
    [_closeButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _closeButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    _closeButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    _closeButton.layer.cornerRadius = 6.0;
    _closeButton.clipsToBounds = YES;
    _closeButton.frame = CGRectMake(10, 7, 64, 30);
    [_closeButton addTarget:self action:@selector(_closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [_topBar addSubview:_closeButton];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(80, 0, b.size.width - 160, 44)];
    _titleLabel.backgroundColor = [UIColor clearColor];
    _titleLabel.textColor = [UIColor whiteColor];
    _titleLabel.font = [UIFont boldSystemFontOfSize:15];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_topBar addSubview:_titleLabel];

    [self.view addSubview:_topBar];

    // Bottom bar
    CGFloat barH = 52.0;
    _bottomBar = [[UIView alloc] initWithFrame:CGRectMake(0, b.size.height - barH, b.size.width, barH)];
    _bottomBar.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.82];
    _bottomBar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;

    CGFloat bw = b.size.width;
    _saveButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_saveButton setTitle:@"保存到相册" forState:UIControlStateNormal];
    [_saveButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _saveButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    _saveButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    _saveButton.layer.cornerRadius = 6.0;
    _saveButton.clipsToBounds = YES;
    [_saveButton addTarget:self action:@selector(_saveTapped) forControlEvents:UIControlEventTouchUpInside];
    _saveButton.frame = CGRectMake(bw - 132, 10, 118, 32);
    [_bottomBar addSubview:_saveButton];

    Class activityCls = NSClassFromString(@"UIActivityViewController");
    if (activityCls != Nil) {
        _shareButton = [UIButton buttonWithType:UIButtonTypeCustom];
        [_shareButton setTitle:@"分享" forState:UIControlStateNormal];
        [_shareButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        _shareButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        _shareButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
        _shareButton.layer.cornerRadius = 6.0;
        _shareButton.clipsToBounds = YES;
        [_shareButton addTarget:self action:@selector(_shareTapped) forControlEvents:UIControlEventTouchUpInside];
        _shareButton.frame = CGRectMake(bw - 216, 10, 76, 32);
        [_bottomBar addSubview:_shareButton];
    }

    [self.view addSubview:_bottomBar];

    _toastLabel = [[UILabel alloc] initWithFrame:CGRectMake(40, b.size.height / 2.0 - 22, b.size.width - 80, 44)];
    _toastLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.78];
    _toastLabel.textColor = [UIColor whiteColor];
    _toastLabel.font = [UIFont systemFontOfSize:14];
    _toastLabel.textAlignment = NSTextAlignmentCenter;
    _toastLabel.numberOfLines = 0;
    _toastLabel.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                                   UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    _toastLabel.alpha = 0.0;
    _toastLabel.hidden = YES;
    [_toastLabel.layer setCornerRadius:8.0];
    _toastLabel.clipsToBounds = YES;
    [self.view addSubview:_toastLabel];

    [self _layoutPages];
    [self _updateTitle];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self _layoutPages];
    CGFloat w = self.view.bounds.size.width;
    if (w > 0 && self.pager) {
        self.pager.contentOffset = CGPointMake(_currentIndex * w, 0);
    }
    [self _loadImagesAroundCurrent];
}

- (void)viewDidLayoutSubviews
{
    if ([self respondsToSelector:@selector(setNeedsStatusBarAppearanceUpdate)]) {
        [self performSelector:NSSelectorFromString(@"setNeedsStatusBarAppearanceUpdate")];
    }
    [self _layoutPages];
}

- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)toInterfaceOrientation
{
    (void)toInterfaceOrientation;
    return YES;
}

- (BOOL)shouldAutorotate
{
    return YES;
}

- (NSUInteger)supportedInterfaceOrientations
{
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (UIStatusBarStyle)preferredStatusBarStyle
{
    return UIStatusBarStyleLightContent;
}

- (BOOL)prefersStatusBarHidden
{
    return _topBar.hidden && _bottomBar.hidden;
}

- (void)_layoutPages
{
    if (!self.pager || [_pages count] == 0) return;
    CGRect b = self.view.bounds;
    self.pager.frame = b;
    self.pager.contentSize = CGSizeMake(b.size.width * [_pages count], b.size.height);
    for (NSUInteger i = 0; i < [_pages count]; i++) {
        AIImageViewerPage *page = [_pages objectAtIndex:i];
        page.container.frame = CGRectMake(i * b.size.width, 0, b.size.width, b.size.height);
        page.zoomScroll.frame = page.container.bounds;
        [self _fitImageViewInPage:page];
        page.spinner.center = CGPointMake(b.size.width / 2.0, b.size.height / 2.0);
    }
    CGFloat w = b.size.width;
    if (w > 0) self.pager.contentOffset = CGPointMake(_currentIndex * w, 0);
    self.topBar.frame = CGRectMake(0, 0, b.size.width, 44);
    self.bottomBar.frame = CGRectMake(0, b.size.height - 52.0, b.size.width, 52.0);
    CGFloat bw = b.size.width;
    self.saveButton.frame = CGRectMake(bw - 132, 10, 118, 32);
    if (self.shareButton) self.shareButton.frame = CGRectMake(bw - 216, 10, 76, 32);
}

// PhotoScroller-style fit: keep imageView's untransformed bounds equal to the
// scroll view bounds (contentMode=ScaleAspectFit draws the image centered inside
// it) and position purely via center. Never assign imageView.frame while a zoom
// transform is applied — that corrupts bounds/center and causes pinch jitter.
- (void)_fitImageViewInPage:(AIImageViewerPage *)page
{
    CGSize boundsSize = page.zoomScroll.bounds.size;
    if (boundsSize.width <= 0 || boundsSize.height <= 0) return;
    if (page.zoomScroll.zoomScale != 1.0f) {
        page.zoomScroll.zoomScale = 1.0f;
    }
    page.imageView.transform = CGAffineTransformIdentity;
    page.imageView.bounds = CGRectMake(0, 0, boundsSize.width, boundsSize.height);
    page.imageView.center = CGPointMake(boundsSize.width * 0.5f, boundsSize.height * 0.5f);
    page.zoomScroll.contentSize = boundsSize;
    page.zoomScroll.contentOffset = CGPointZero;
}

- (void)_updateTitle
{
    if ([self.items count] <= 1) {
        self.titleLabel.text = [self.items count] == 1 ? @"图片预览" : @"图片";
    } else {
        self.titleLabel.text = [NSString stringWithFormat:@"%ld / %lu", (long)(_currentIndex + 1), (unsigned long)[self.items count]];
    }
}

- (void)_closeTapped
{
    if ([self respondsToSelector:@selector(presentingViewController)] && self.presentingViewController) {
        [self dismissViewControllerAnimated:YES completion:nil];
    } else {
        [self dismissModalViewControllerAnimated:YES];
    }
}

- (void)_toggleBars:(UITapGestureRecognizer *)gr
{
    // Tap on a failed image retries loading that page instead of toggling bars.
    for (NSUInteger i = 0; i < [_pages count]; i++) {
        AIImageViewerPage *p = [_pages objectAtIndex:i];
        if (p.imageView == gr.view && p.loadFailed && !p.loading && !p.image) {
            p.loadFailed = NO;
            [self _loadPageAtIndex:(NSInteger)i];
            return;
        }
    }
    BOOL hide = !self.topBar.hidden;
    self.topBar.hidden = hide;
    self.bottomBar.hidden = hide;
    if ([self respondsToSelector:@selector(setNeedsStatusBarAppearanceUpdate)]) {
        [self performSelector:NSSelectorFromString(@"setNeedsStatusBarAppearanceUpdate")];
    }
}

- (void)_handleDoubleTap:(UITapGestureRecognizer *)gr
{
    UIScrollView *zs = nil;
    for (AIImageViewerPage *page in self.pages) {
        if (page.imageView == gr.view) { zs = page.zoomScroll; break; }
    }
    if (!zs) return;
    CGPoint tap = [gr locationInView:zs];
    if (zs.zoomScale > zs.minimumZoomScale + 0.1) {
        [zs setZoomScale:zs.minimumZoomScale animated:YES];
    } else {
        CGFloat targetScale = MIN(2.5, zs.maximumZoomScale);
        CGFloat rw = zs.bounds.size.width / targetScale;
        CGFloat rh = zs.bounds.size.height / targetScale;
        CGFloat rx = tap.x - rw / 2.0;
        CGFloat ry = tap.y - rh / 2.0;
        [zs zoomToRect:CGRectMake(rx, ry, rw, rh) animated:YES];
    }
}

#pragma mark - Image loading

- (void)_loadImagesAroundCurrent
{
    NSInteger n = (NSInteger)[self.pages count];
    for (NSInteger i = MAX(0, _currentIndex - 1); i <= MIN(n - 1, _currentIndex + 1); i++) {
        [self _loadPageAtIndex:i];
    }
    // Bound decoded bitmap memory to current ±1 pages (256MB iPod touch 4).
    for (NSInteger i = 0; i < n; i++) {
        NSInteger diff = i - _currentIndex;
        if (diff < 0) diff = -diff;
        if (diff <= 1) continue;
        AIImageViewerPage *p = [self.pages objectAtIndex:i];
        if (!p.loading && p.image) {
            p.image = nil;
            p.imageView.image = nil;
        }
    }
}

- (NSData *)_decodeDataURLSync:(NSString *)dataURL
{
    if (![dataURL isKindOfClass:[NSString class]]) return nil;
    NSRange comma = [dataURL rangeOfString:@","];
    NSString *b64 = comma.location != NSNotFound ? [dataURL substringFromIndex:comma.location + 1] : dataURL;
    if ([b64 rangeOfString:@";base64" options:NSCaseInsensitiveSearch].location == NSNotFound && comma.location == NSNotFound) {
        // Might be raw base64 — try decoding anyway
    }
    return [NSData dataFromBase64String:b64];
}

- (void)_loadPageAtIndex:(NSInteger)idx
{
    if (idx < 0 || idx >= (NSInteger)[self.pages count]) return;
    AIImageViewerPage *page = [self.pages objectAtIndex:idx];
    if (page.image || page.loading) return;
    if (idx >= (NSInteger)[self.items count]) return;
    id itemObj = [self.items objectAtIndex:idx];
    if (![itemObj isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *item = (NSDictionary *)itemObj;

    page.loading = YES;
    [page.spinner startAnimating];

    UIImage *directImg = [item objectForKey:@"image"];
    if ([directImg isKindOfClass:[UIImage class]]) {
        [self _applyLoadedImage:directImg toPage:page];
        return;
    }

    NSString *path = [item objectForKey:@"path"];
    NSString *dataURL = [item objectForKey:@"dataURL"];
    NSString *urlStr = [item objectForKey:@"url"];

    // Plain captured locals: block copy retains them automatically under MRC,
    // and block disposal releases them — no __block indirection or manual releases.
    AIImageViewerPage *targetPage = page;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        @autoreleasepool {
            UIImage *img = nil;

            if ([path isKindOfClass:[NSString class]] && path.length > 0) {
                img = AIImageIODownsampledFromPath(path, 1200.0f);
            } else if ([dataURL isKindOfClass:[NSString class]] && dataURL.length > 0) {
                NSData *d = AIImageDataFromDataURL(dataURL, 48 * 1024 * 1024);
                if (d) img = AIImageIODownsampledFromData(d, 1200.0f);
            } else if ([urlStr isKindOfClass:[NSString class]] && urlStr.length > 0) {
                NSString *uStr = [urlStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if ([uStr hasPrefix:@"data:"]) {
                    NSData *d = AIImageDataFromDataURL(uStr, 48 * 1024 * 1024);
                    if (d) img = AIImageIODownsampledFromData(d, 1200.0f);
                } else {
                    NSString *uLower = [uStr lowercaseString];
                    if ([uLower hasPrefix:@"//"]) uStr = [NSString stringWithFormat:@"https:%@", uStr];
                    else if (![uLower hasPrefix:@"http://"] && ![uLower hasPrefix:@"https://"]) {
                        uStr = [NSString stringWithFormat:@"https://%@", uStr];
                    }
                    NSString *esc = [uStr stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
                    NSURL *u = esc ? [NSURL URLWithString:esc] : nil;
                    if (u) {
                        NSDictionary *hdrs = @{@"Accept": @"image/*,*/*;q=0.8", @"User-Agent": @"Mozilla/5.0 (iPhone)"};
                        NSError *err = nil;
                        NSInteger code = 0;
                        NSData *dl = [MbedTLSHTTPClient syncDataWithURL:u
                                                                method:@"GET"
                                                               headers:hdrs
                                                                  body:nil
                                                               timeout:25.0
                                                              maxBytes:12 * 1024 * 1024
                                                       responseHeaders:nil
                                                            statusCode:&code
                                                                 error:&err];
                        if (dl && code >= 200 && code < 300) {
                            img = AIImageIODownsampledFromData(dl, 1200.0f);
                        }
                    }
                }
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                if (img) {
                    [self _applyLoadedImage:img toPage:targetPage];
                    NSInteger diff = idx - self->_currentIndex;
                    if (diff < 0) diff = -diff;
                    if (diff > 1) {
                        targetPage.image = nil;
                        targetPage.imageView.image = nil;
                    }
                } else {
                    targetPage.loading = NO;
                    targetPage.loadFailed = YES;
                    [targetPage.spinner stopAnimating];
                    [self _showToast:@"图片加载失败，点按图片可重试"];
                }
            });
        }
    });
}

- (void)_applyLoadedImage:(UIImage *)img toPage:(AIImageViewerPage *)page
{
    page.loading = NO;
    page.loadFailed = NO;
    page.image = img;
    page.imageView.image = img;
    [page.spinner stopAnimating];
    [self _fitImageViewInPage:page];
}

#pragma mark - Save & Share & Toast

- (AIImageViewerPage *)_currentPage
{
    if (_currentIndex < 0 || _currentIndex >= (NSInteger)[self.pages count]) return nil;
    return [self.pages objectAtIndex:_currentIndex];
}

- (void)_saveTapped
{
    AIImageViewerPage *page = [self _currentPage];
    if (page.loading) {
        [self _showToast:@"图片加载中，请稍候"];
        return;
    }
    UIImage *img = page.image;
    if (!img) {
        [self _loadPageAtIndex:_currentIndex];
        [self _showToast:@"正在加载图片，请稍后重试保存"];
        return;
    }
    UIImageWriteToSavedPhotosAlbum(img, self, @selector(image:didFinishSavingWithError:contextInfo:), NULL);
    [self _showToast:@"正在保存…"];
}

- (void)image:(UIImage *)image didFinishSavingWithError:(NSError *)error contextInfo:(void *)contextInfo
{
    (void)image; (void)contextInfo;
    if (error) {
        NSString *msg = error.localizedDescription;
        if ([msg rangeOfString:@"deny" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [msg rangeOfString:@"authoriz" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            msg = @"保存失败：请在系统设置中允许访问照片";
        }
        [self _showToast:[NSString stringWithFormat:@"保存失败：%@", msg ?: @"未知错误"]];
    } else {
        [self _showToast:@"已保存到相册"];
    }
}

- (void)_shareTapped
{
    AIImageViewerPage *page = [self _currentPage];
    UIImage *img = page.image;
    if (!img) {
        [self _showToast:page.loading ? @"图片加载中，请稍候" : @"图片尚未加载"];
        return;
    }
    Class cls = NSClassFromString(@"UIActivityViewController");
    if (cls == Nil) return;
    SEL allocSel = @selector(alloc);
    SEL initSel = NSSelectorFromString(@"initWithActivityItems:applicationActivities:");
    id obj = [cls performSelector:allocSel];
    if (![obj respondsToSelector:initSel]) {
        [obj release];
        return;
    }
    obj = ((id (*)(id, SEL, id, id))objc_msgSend)(obj, initSel, [NSArray arrayWithObject:img], nil);
    UIViewController *vc = (UIViewController *)obj;

    // iOS 8+ iPad popover anchor via KVC — MUST check respondsToSelector first,
    // otherwise KVC valueForKey: throws NSUnknownKeyException on iOS 6/7.
    if ([vc respondsToSelector:NSSelectorFromString(@"popoverPresentationController")]) {
        id popover = [vc valueForKey:@"popoverPresentationController"];
        if (popover) {
            [popover setValue:self.view forKey:@"sourceView"];
            [popover setValue:[NSValue valueWithCGRect:CGRectMake(self.view.bounds.size.width - 220, self.view.bounds.size.height - 52, 200, 52)] forKey:@"sourceRect"];
        }
    }
    [self presentViewController:vc animated:YES completion:nil];
    [vc release];
}

- (void)_showToast:(NSString *)text
{
    self.toastLabel.text = text;
    self.toastLabel.hidden = NO;
    self.toastLabel.alpha = 1.0;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_hideToast) object:nil];
    [self performSelector:@selector(_hideToast) withObject:nil afterDelay:2.2];
}

- (void)_hideToast
{
    self.toastLabel.hidden = YES;
    self.toastLabel.alpha = 0.0;
}

#pragma mark - UIScrollViewDelegate

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView
{
    if (scrollView != self.pager) return;
    CGFloat w = self.pager.bounds.size.width;
    if (w <= 0) return;
    NSInteger idx = (NSInteger)floor((self.pager.contentOffset.x / w) + 0.5);
    if (idx >= 0 && idx < (NSInteger)[self.items count]) {
        _currentIndex = idx;
        [self _updateTitle];
        [self _loadImagesAroundCurrent];
    }
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView
{
    if (scrollView == self.pager) return nil;
    for (AIImageViewerPage *page in self.pages) {
        if (page.zoomScroll == scrollView) return page.imageView;
    }
    return nil;
}

- (void)scrollViewDidZoom:(UIScrollView *)scrollView
{
    if (scrollView == self.pager) return;
    for (AIImageViewerPage *page in self.pages) {
        if (page.zoomScroll == scrollView) {
            // Adjust ONLY center (never frame — frame is undefined under a
            // non-identity transform and causes zoom jumps/drift).
            CGSize bw = scrollView.bounds.size;
            CGSize cs = scrollView.contentSize;
            CGFloat offsetX = MAX((bw.width - cs.width) * 0.5f, 0.0f);
            CGFloat offsetY = MAX((bw.height - cs.height) * 0.5f, 0.0f);
            page.imageView.center = CGPointMake(cs.width * 0.5f + offsetX,
                                                cs.height * 0.5f + offsetY);
            break;
        }
    }
}

- (void)dealloc
{
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [_items release];
    [_pager release];
    [_topBar release];
    [_titleLabel release];
    [_closeButton release];
    [_bottomBar release];
    [_saveButton release];
    [_shareButton release];
    [_toastLabel release];
    [_pages release];
    [super dealloc];
}

@end
