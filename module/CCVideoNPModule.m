#import "CCVideoNPModule.h"
#import "CCVideoPrefs.h"

@implementation CCVideoNPModule {
    CCVideoNPContentView *_contentVC;
}

- (instancetype)init {
    if (self = [super init]) {
        _contentVC = [[CCVideoNPContentView alloc] init];
    }
    return self;
}

- (UIViewController<CCUIContentModuleContentViewController> *)contentViewController {
    return _contentVC;
}

- (UIViewController *)backgroundViewController {
    return nil;
}

// v0.2.1：模块大小可调（X/Y 各 1~4 格），横竖屏共用一组偏好；默认仍是 4x2。
- (CCUILayoutSize)moduleSizeForOrientation:(int)orientation {
    (void)orientation;
    NSInteger w = [CCVPrefs() integerForKey:CCVKeyNPSizeW];
    NSInteger h = [CCVPrefs() integerForKey:CCVKeyNPSizeH];
    if (w <= 0) w = 4;
    if (h <= 0) h = 2;
    w = MIN(MAX(w, (NSInteger)1), (NSInteger)4);
    h = MIN(MAX(h, (NSInteger)1), (NSInteger)4);
    CCUILayoutSize size;
    size.width = (NSUInteger)w;
    size.height = (NSUInteger)h;
    return size;
}

@end
