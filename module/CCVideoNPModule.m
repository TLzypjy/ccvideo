#import "CCVideoNPModule.h"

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

// 不用 CCSGetModuleSizeAtRuntime：播放控制是固定 4x2，避免动态尺寸带来的额外布局开销。
- (CCUILayoutSize)moduleSizeForOrientation:(int)orientation {
    (void)orientation;
    CCUILayoutSize size;
    size.width = 4;
    size.height = 2;
    return size;
}

@end
