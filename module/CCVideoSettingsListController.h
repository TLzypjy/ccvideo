#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>

NS_ASSUME_NONNULL_BEGIN

// 统一行 cell（主页模块行/创建行 + 播放控制子页素材库行共用，黑字+箭头/蓝字）
// iOS16 上无 detail 的 PSLinkCell 渲染成灰字不可点——行必须用这个类 + 兜底手势
@interface CCVRowCell : PSTableCell
@property (nonatomic, strong) PSSpecifier *ccvSpec;  // 自己保存（不依赖基类只读 specifier）
@property (nonatomic, weak) id ccvController;        // 弱引用列表控制器
- (void)applySpecifierStyle;
@end

// 主页：视频模块1~N 列表（黑字）+ 创建模块（蓝字，最多 8 个）
@interface CCVideoSettingsListController : PSListController
@end

// 子页：单个模块的设置（素材库 / 模块尺寸 / 播放），键带模块编号
@interface CCVideoModuleListController : PSListController
@property (nonatomic, assign) NSUInteger moduleIndex; // 默认 1
@end

NS_ASSUME_NONNULL_END
