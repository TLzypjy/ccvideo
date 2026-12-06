#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "CCVideo.h"

NS_ASSUME_NONNULL_BEGIN

// 完全自绘的播放控制模块：不依赖系统 MRUNowPlayingView 的任何子控件布局。
@interface CCVideoNPContentView : UIViewController <CCUIContentModuleContentViewController>
- (void)refreshConfig;
@end

// CCSupport 模块本体，尺寸 1~4 格可调、默认 4x2（控制中心里手动添加“播放控制(自绘)”）。
@interface CCVideoNPModule : NSObject <CCUIContentModule>
@end

NS_ASSUME_NONNULL_END
