#import "CCVideoSettingsListController.h"
#import "CCVideoPrefs.h"
#import "CCVideoLibraryViewController.h"
#import "CCVNPSettingsListController.h"

// ---------- 自定义卡片 cell：显示模式（卡片内只有分段按钮，标题/说明由组头/组脚显示在卡片外） ----------
@interface CCVDisplayModeCell : PSTableCell
@property (nonatomic, strong) UISegmentedControl *segment;
+ (CGFloat)preferredHeight;
@end

@implementation CCVDisplayModeCell

+ (CGFloat)preferredHeight {
    return 56; // 与滑杆行相近的卡片高度
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier specifier:(PSSpecifier *)specifier {
    if (self = [super initWithStyle:style reuseIdentifier:reuseIdentifier specifier:specifier]) {
        self.backgroundColor = [UIColor clearColor];
        self.backgroundView = nil;
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        // 确保触摸链畅通（基类可能对某些 cell 类型关闭 contentView 交互）
        self.userInteractionEnabled = YES;
        self.contentView.userInteractionEnabled = YES;

        // 卡片背景（跟随深浅色）
        UIView *card = [[UIView alloc] init];
        card.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
            return t.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor colorWithWhite:0.11 alpha:1.0]
                : [UIColor whiteColor];
        }];
        card.layer.cornerRadius = 22;
        self.backgroundView = card;

        _segment = [[UISegmentedControl alloc] initWithItems:@[@"裁切填满", @"完整适应", @"拉伸填满"]];
        _segment.selectedSegmentIndex = CCVDisplayMode();
        _segment.enabled = YES;
        if (specifier.target) {
            [_segment addTarget:specifier.target action:@selector(displayModeChanged:) forControlEvents:UIControlEventValueChanged];
        }
        [self.contentView addSubview:_segment];

        // 隐藏基类按 specifier name 画的行标题（否则"显示模式"会叠在分段按钮上）
        self.textLabel.text = @"";
        self.textLabel.hidden = YES;
        if (self.detailTextLabel) self.detailTextLabel.hidden = YES;
    }
    return self;
}

// 强制把分段区域的触摸交给 UISegmentedControl（防止基类/表格截走导致点不了）
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    CGPoint local = [self convertPoint:point toView:self.segment];
    if (self.segment && ![self.segment isHidden] && [self.segment pointInside:local withEvent:event]) {
        return self.segment;
    }
    return [super hitTest:point withEvent:event];
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    if (_segment) _segment.selectedSegmentIndex = CCVDisplayMode();
    self.textLabel.text = @"";
    self.textLabel.hidden = YES;
    if (self.detailTextLabel) self.detailTextLabel.hidden = YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    self.segment.frame = CGRectMake(20, (h - 32) / 2, w - 40, 32);
}

@end

// ---------- 统一行 cell：模块行（黑字+箭头）与创建模块（蓝字）共用一个类 ----------
// 类声明在头文件（播放控制子页共用）。为什么统一：PSListController 复用 cell 时
// (1) 基类的 specifier 属性不保证刷新，(2) 不同 cellClass 可能共用复用池导致类串位。
// 统一类 + 自己保存 specifier（ccvSpec）。
// 左滑删除用系统原生的 trailingSwipeActions（滑动检测/动画/状态全由表格管理），
// 不再在 cell 里放自定义 pan 手势——实测 reloadSpecifiers 后自定义手势会失灵。
@interface CCVRowCell ()
@property (nonatomic, strong) UILabel *rowTitle;
@property (nonatomic, strong) UILabel *chevron;
@property (nonatomic, strong) UIControl *tapZone;
@end

@implementation CCVRowCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier specifier:(PSSpecifier *)specifier {
    if (self = [super initWithStyle:style reuseIdentifier:reuseIdentifier specifier:specifier]) {
        self.ccvSpec = specifier;
        // 注意：不要设 backgroundColor=clear！那会干掉分组背景（v0.1.20 整组没白底的根因）。
        // 背景交给系统默认分组样式/PS 的 cellForRow 机制：同组多行自动连成一张卡。
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.userInteractionEnabled = YES;
        self.contentView.userInteractionEnabled = YES;

        // 隐藏基类按 specifier name 画的行标题（否则与我们的标题叠成大字）
        self.textLabel.text = @"";
        self.textLabel.hidden = YES;
        if (self.detailTextLabel) self.detailTextLabel.hidden = YES;

        // 背景不接管：用系统默认分组样式——同一分组的多行自动连成一张背景卡
        // （首尾行自动圆角），与"显示模式/模块尺寸"等其他分类一致（用户要求）

        [self ccvSetupSubviews];
        [self applySpecifierStyle];
    }
    return self;
}

// 子视图统一创建（init 和 refresh 都调——防某些创建路径没走 init-with-specifier 导致 tapZone 缺失）
- (void)ccvSetupSubviews {
    if (_tapZone) return; // 已建过（复用 cell）就不重复建
    _rowTitle = [[UILabel alloc] init];
    _rowTitle.font = [UIFont systemFontOfSize:12];
    _rowTitle.userInteractionEnabled = NO;
    [self.contentView addSubview:_rowTitle];

    _chevron = [[UILabel alloc] init];
    _chevron.text = @"›";
    _chevron.font = [UIFont boldSystemFontOfSize:14];
    _chevron.textAlignment = NSTextAlignmentCenter;
    _chevron.textColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
        return t.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:0.5 alpha:1.0]
            : [UIColor colorWithWhite:0.75 alpha:1.0];
    }];
    _chevron.userInteractionEnabled = NO;
    [self.contentView addSubview:_chevron];

    // 全尺寸透明触摸区（hitTest 空白区落到这里，负责"点击进素材库/创建"）
    _tapZone = [[UIControl alloc] init];
    _tapZone.backgroundColor = [UIColor clearColor];
    [_tapZone addTarget:self action:@selector(rowTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:_tapZone];
}

// 按 specifier 属性套样式（创建行蓝字无箭头；模块行黑字带箭头）
- (void)applySpecifierStyle {
    PSSpecifier *spec = self.ccvSpec;
    BOOL isCreate = [[spec propertyForKey:@"isCreate"] boolValue];
    self.rowTitle.text = spec.name;
    if (isCreate) {
        self.rowTitle.textColor = [UIColor colorWithRed:0.0 green:0.48 blue:1.0 alpha:1.0];
        self.chevron.hidden = YES;
    } else {
        self.rowTitle.textColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
            return t.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor whiteColor] : [UIColor colorWithWhite:0.1 alpha:1.0];
        }];
        self.chevron.hidden = NO;
    }
}

- (void)rowTapped {
    PSSpecifier *spec = self.ccvSpec;
    CCVLog(@"rowTapped: spec=%@ isCreate=%d moduleIndex=%@ target=%@",
           spec.name ?: @"nil",
           [[spec propertyForKey:@"isCreate"] boolValue] ? 1 : 0,
           [spec propertyForKey:@"moduleIndex"] ?: @"无",
           [spec target] ?: @"nil");
    id target = [spec target];
    if ([[spec propertyForKey:@"isCreate"] boolValue]) {
        if ([target respondsToSelector:@selector(createModule:)]) {
            [target performSelector:@selector(createModule:) withObject:spec];
        } else {
            CCVLog(@"rowTapped: target 不响应 createModule:，忽略");
        }
    } else if ([[spec propertyForKey:@"isNowPlaying"] boolValue]) {
        if ([target respondsToSelector:@selector(openNowPlaying:)]) {
            [target performSelector:@selector(openNowPlaying:) withObject:spec];
        } else {
            CCVLog(@"rowTapped: target 不响应 openNowPlaying:，忽略");
        }
    } else if ([[spec propertyForKey:@"isLibrary"] boolValue]) {
        if ([target respondsToSelector:@selector(openLibrary:)]) {
            [target performSelector:@selector(openLibrary:) withObject:spec];
        } else {
            CCVLog(@"rowTapped: target 不响应 openLibrary:，忽略");
        }
    } else if ([[spec propertyForKey:@"isLayoutCtrl"] boolValue]) {
        if ([target respondsToSelector:@selector(openLayoutEditor:)]) {
            [target performSelector:@selector(openLayoutEditor:) withObject:spec];
        } else {
            CCVLog(@"rowTapped: target 不响应 openLayoutEditor:，忽略");
        }
    } else if ([[spec propertyForKey:@"isLyricsImport"] boolValue]) {
        if ([target respondsToSelector:@selector(openLyricsImport:)]) {
            [target performSelector:@selector(openLyricsImport:) withObject:spec];
        } else {
            CCVLog(@"rowTapped: target 不响应 openLyricsImport:，忽略");
        }
    } else if ([spec propertyForKey:@"moduleIndex"]) {
        if ([target respondsToSelector:@selector(openModule:)]) {
            [target performSelector:@selector(openModule:) withObject:spec];
        } else {
            CCVLog(@"rowTapped: target 不响应 openModule:，忽略");
        }
    } else {
        CCVLog(@"rowTapped: spec 无 isCreate/moduleIndex（疑似复用串位），忽略");
    }
}

// 触摸分发：先走 super 的正常遍历（这样系统滑出的"删除"按钮等叠在上层的子视图
// 才能被正常命中——之前强制返回 tapZone 把点删除的触摸也劫持了，导致左滑后点删除没反应）。
// 只有命中 cell 自身/contentView 空白区时才落到 tapZone（保证"点击进素材库"仍可用）。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.contentView) return self.tapZone;
    return hit;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    self.ccvSpec = specifier; // 关键：复用时自己刷新 specifier，不信基类
    [self ccvSetupSubviews];  // 若 cell 走了没带 specifier 的创建路径，这里把 tapZone 等补齐
    [self applySpecifierStyle];
    self.textLabel.text = @"";
    self.textLabel.hidden = YES;
    if (self.detailTextLabel) self.detailTextLabel.hidden = YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    self.rowTitle.frame = CGRectMake(20, (h - 16) / 2, w - 60, 16);
    self.chevron.frame = CGRectMake(w - 34, (h - 18) / 2, 24, 18);
    self.tapZone.frame = self.contentView.bounds;
}

@end

// ---------- 主页：模块列表 + 创建模块 ----------
@interface CCVideoSettingsListController () <UIGestureRecognizerDelegate>
@property (nonatomic, assign) NSTimeInterval ccvLastRowActionAt;   // 行动作互斥防抖（cell 点击与兜底手势可能双触发）
@property (nonatomic, strong) NSIndexPath *ccvSwipeOpenIndexPath;  // 左滑编辑态的行（此时点击=关闭滑动/点删除，不能当行点击）
@end

@implementation CCVideoSettingsListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"视频模块";
    CCVLog(@"viewDidLoad: self.view=%@ (class=%@)", self.view, NSStringFromClass([self.view class]));

    // 兜底点击手势：实测连续多次 reloadSpecifiers 后，cell 内的点击区可能收不到触摸
    // （表现为"连续创建 3 个后第 4 次点创建没反应"，滚动一下才恢复）。手势挂在根视图上，
    // 根视图内任何后代（cell、页脚、游离视图）收到的触摸它都能感知，绕开 cell 触摸链。
    // cancelsTouchesInView=NO 不影响滑杆/开关/分段按钮；模块行/创建行可能与 cell 点击
    // 双触发——openModule 有去重，createModule 有防抖。
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(fallbackTap:)];
    tap.cancelsTouchesInView = NO;
    tap.delegate = self;
    [self.view addGestureRecognizer:tap];
}

// 递归找真正的 UITableView（iOS16 的 PSListController.view 未必是 UITableView，
// 直接强转再调 indexPathForRowAtPoint: 会 doesNotRecognizeSelector 闪退——v0.1.19 实测）
static UITableView *CCVFindTableView(UIView *root) {
    if (!root) return nil;
    if ([root isKindOfClass:[UITableView class]]) return (UITableView *)root;
    for (UIView *sub in root.subviews) {
        UITableView *t = CCVFindTableView(sub);
        if (t) return t;
    }
    return nil;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES; // 允许与 PS 内部手势同时识别，保证兜底始终能触发
}

- (void)fallbackTap:(UITapGestureRecognizer *)g {
    @try {
        if (g.state != UIGestureRecognizerStateEnded) return;
        UITableView *tv = CCVFindTableView(self.view);
        if (!tv) { CCVLog(@"fallbackTap: 找不到 tableView，忽略"); return; }
        CGPoint pt = [g locationInView:tv];

        // 左滑编辑态：这次点击要么是"点删除按钮"（删除 handler 自己会跑），要么是"点别处关闭滑动"，
        // 都不能当成行点击（否则点删除会同时进素材库——v0.1.20 实测）。忽略并清除编辑标记防卡死。
        if (self.ccvSwipeOpenIndexPath) {
            CCVLog(@"fallbackTap: 滑动编辑态，忽略 (行 %@)", self.ccvSwipeOpenIndexPath);
            self.ccvSwipeOpenIndexPath = nil;
            return;
        }

        // 双保险：点在系统滑动删除按钮上（私有类名含 SwipeAction）也不当行点击
        UIView *hit = [tv hitTest:pt withEvent:nil];
        NSString *hitCls = NSStringFromClass([hit class]);
        if ([hitCls containsString:@"SwipeAction"] || [hitCls containsString:@"ContextualAction"]) {
            CCVLog(@"fallbackTap: 点在滑动按钮(%@)上，忽略", hitCls);
            return;
        }

        NSIndexPath *ip = [tv indexPathForRowAtPoint:pt];
        if (!ip) return;
        PSSpecifier *spec = [self ccvSpecifierAtIndexPath:ip];
        if (!spec) {
            CCVLog(@"fallbackTap: (%ld,%ld) 未映射到 specifier", (long)ip.section, (long)ip.row);
            return;
        }
        if ([[spec propertyForKey:@"isCreate"] boolValue]) {
            CCVLog(@"fallbackTap: 命中创建模块 (%ld,%ld)", (long)ip.section, (long)ip.row);
            [self createModule:spec];
        } else if ([[spec propertyForKey:@"isNowPlaying"] boolValue]) {
            CCVLog(@"fallbackTap: 命中播放控制 (%ld,%ld)", (long)ip.section, (long)ip.row);
            [self openNowPlaying:spec];
        } else if ([spec propertyForKey:@"moduleIndex"]) {
            CCVLog(@"fallbackTap: 命中 %@ (%ld,%ld)", spec.name ?: @"nil", (long)ip.section, (long)ip.row);
            [self openModule:spec];
        }
    } @catch (NSException *e) {
        CCVLog(@"fallbackTap 异常（忽略）: %@", e);
    }
}

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specs = [NSMutableArray array];
        NSUInteger n = CCVMaxModules();
        CFPreferencesAppSynchronize((__bridge CFStringRef)CCVBundleID); // 拿到 SpringBoard 侧写入的最新诊断

        // 小分类：模块行 + 创建模块紧挨着（同一个组）
        PSSpecifier *g0 = [PSSpecifier preferenceSpecifierNamed:@""
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        NSMutableString *footer = [NSMutableString stringWithFormat:
            @"点击模块名可选择素材，左滑模块行可删除该模块。已创建 %lu / 8 个，创建/删除的模块在下次注销后同步到控制中心。",
            (unsigned long)n];
        NSString *syncErr = [CCVPrefs() stringForKey:@"LastSyncError"];
        if (syncErr.length) [footer appendFormat:@"\n⚠️ 模块文件同步失败：%@", syncErr];
        NSString *sbsDiag = [CCVPrefs() stringForKey:@"SBSDiag"];
        NSString *sbsErr = [CCVPrefs() stringForKey:@"SBSError"];
        if (sbsErr.length) [footer appendFormat:@"\n⚠️ SpringBoard助手：%@", sbsErr];
        if (sbsDiag.length) [footer appendFormat:@"\n[SBS] %@", sbsDiag];
        [g0 setProperty:footer forKey:@"footerText"];
        [specs addObject:g0];

        for (NSUInteger i = 1; i <= n; i++) {
            PSSpecifier *mod = [PSSpecifier preferenceSpecifierNamed:[NSString stringWithFormat:@"视频模块%@", @(i)]
                    target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
            [mod setProperty:@(i) forKey:@"moduleIndex"];
            [mod setProperty:[CCVRowCell class] forKey:@"cellClass"]; // 统一行 cell（黑字+箭头+左滑删除）
            mod.buttonAction = @selector(openModule:);                // 兜底触发
            [specs addObject:mod];
        }

        if (n < CCV_MAX_MODULES) {
            PSSpecifier *create = [PSSpecifier preferenceSpecifierNamed:@"创建模块"
                    target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
            [create setProperty:@YES forKey:@"isCreate"];                  // 统一 cell 据此显示蓝字/禁滑动
            [create setProperty:[CCVRowCell class] forKey:@"cellClass"];   // 与模块行同一个类（复用不串位）
            create.buttonAction = @selector(createModule:);                // 兜底触发
            [specs addObject:create];
        }

        // 显示模式（全局）：标题作组头、说明作组脚，卡片内只有分段按钮
        PSSpecifier *gMode = [PSSpecifier preferenceSpecifierNamed:@"显示模式"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gMode setProperty:@"选择图片和视频的显示方式：\n· 裁切填满：保持比例、放大并裁剪超出部分\n· 完整适应：完整显示原图，空白区域用模糊背景补齐\n· 拉伸填满：忽略比例，直接铺满模块" forKey:@"footerText"];
        [specs addObject:gMode];
        PSSpecifier *dm = [PSSpecifier preferenceSpecifierNamed:@"显示模式"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [dm setProperty:[CCVDisplayModeCell class] forKey:@"cellClass"];
        [specs addObject:dm];

        // 系统模块：给系统自带控制中心模块加视频背景（v0.1.44）
        PSSpecifier *gSys = [PSSpecifier preferenceSpecifierNamed:@"系统模块"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gSys setProperty:@"给系统自带的控制中心模块设置视频背景。点击\"播放控制\"进入它的设置页（素材库/控件显示/显隐行为/歌词）。" forKey:@"footerText"];
        [specs addObject:gSys];
        PSSpecifier *np = [PSSpecifier preferenceSpecifierNamed:@"播放控制"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [np setProperty:@YES forKey:@"isNowPlaying"];
        [np setProperty:[CCVRowCell class] forKey:@"cellClass"];
        np.buttonAction = @selector(openNowPlaying:);
        [specs addObject:np];

        // 模块尺寸滑杆已移入各模块素材库页头部（v0.1.36），主页不再重复显示

        _specifiers = specs;
    }
    return _specifiers;
}

// iOS16 上 specifierAtIndexPath 可能返回 nil 的兜底：按"组=节、其余 specifier=行"重放映射。
// 之前直接 specs[row] 是错的（组头占 specs 下标但不占表格行）——那会把模块 3~N 映射到错误的
// specifier 上（包括创建行的 specifier → 点模块变成创建模块）。
- (PSSpecifier *)ccvSpecifierAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *specs = [self specifiers];
    if (!specs || indexPath.section < 0 || indexPath.row < 0) return nil;
    NSInteger section = -1, row = 0;
    for (PSSpecifier *s in specs) {
        if (s.cellType == PSGroupCell) {
            section++;
            row = 0;
            continue;
        }
        if (section == indexPath.section && row == indexPath.row) return s;
        row++;
    }
    return nil;
}

// 行 cell：走 super 让 PS 应用它的背景/复用机制（分组白底靠它，v0.1.20 整组没背景的根因
// 就是我们完全绕过了 super），返回后再按最新映射修正 ccvSpec/样式，杜绝复用串位。
// 点击失灵由根视图兜底手势负责（实测连创建 5 个全有反应）。
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    PSSpecifier *spec = [self ccvSpecifierAtIndexPath:indexPath];
    if (spec && [spec propertyForKey:@"cellClass"] == [CCVRowCell class] && [cell isKindOfClass:[CCVRowCell class]]) {
        CCVRowCell *row = (CCVRowCell *)cell;
        row.ccvSpec = spec;
        [row applySpecifierStyle];
    }
    return cell;
}

// 模块行（黑字）点击 -> 直接进入该模块的素材库选素材
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self ccvSpecifierAtIndexPath:indexPath];
    if (spec && [spec propertyForKey:@"moduleIndex"]) {
        [self openModule:spec];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        return;
    }
    if (spec && [[spec propertyForKey:@"isNowPlaying"] boolValue]) {
        [self openNowPlaying:spec];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        return;
    }
    [super tableView:tableView didSelectRowAtIndexPath:indexPath];
}

- (void)openModule:(PSSpecifier *)spec {
    // 行动作互斥：0.3s 内 cell 点击/兜底手势/编辑态残留可能重复触发，只认第一次
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - self.ccvLastRowActionAt < 0.3) {
        CCVLog(@"openModule: 0.3s 内已触发过行动作，忽略重复触发");
        return;
    }
    self.ccvLastRowActionAt = now;
    NSUInteger idx = [[spec propertyForKey:@"moduleIndex"] integerValue];
    CCVLog(@"openModule: spec=%@ idx=%lu", spec.name ?: @"nil", (unsigned long)idx);
    // 去重：素材库已经推到顶就不再推（tap 触摸区/didSelect/buttonAction 可能多路触发）
    if ([self.navigationController.topViewController isKindOfClass:[CCVideoLibraryViewController class]]) {
        CCVLog(@"openModule: 素材库已在栈顶，跳过");
        return;
    }
    if (idx == 0) idx = 1;
    CCVideoLibraryViewController *vc = [[CCVideoLibraryViewController alloc] init];
    vc.moduleIndex = idx;
    [self.navigationController pushViewController:vc animated:YES];
}

// 播放控制行点击 -> 进入播放控制设置子页（素材库/控件显示/显隐行为/歌词，v0.1.54）
- (void)openNowPlaying:(PSSpecifier *)spec {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - self.ccvLastRowActionAt < 0.3) {
        CCVLog(@"openNowPlaying: 0.3s 内已触发过行动作，忽略重复触发");
        return;
    }
    self.ccvLastRowActionAt = now;
    id top = self.navigationController.topViewController;
    if ([top isKindOfClass:[CCVNPSettingsListController class]] ||
        [top isKindOfClass:[CCVideoLibraryViewController class]]) {
        CCVLog(@"openNowPlaying: 子页/素材库已在栈顶，跳过");
        return;
    }
    CCVNPSettingsListController *vc = [[CCVNPSettingsListController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
    CCVLog(@"openNowPlaying: 已进入播放控制设置子页");
}

// ---------- 左滑删除（系统原生 trailingSwipeActions，状态由表格管理，reload 后不失效） ----------
- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self ccvSpecifierAtIndexPath:indexPath];
    BOOL editable = spec && [spec propertyForKey:@"moduleIndex"]; // 仅模块行可左滑，创建行不可
    if (!editable) CCVLog(@"canEdit: (%ld,%ld) -> NO（spec=%@）", (long)indexPath.section, (long)indexPath.row, spec.name ?: @"nil");
    return editable;
}

// 滑动编辑态跟踪：左滑露出删除按钮期间，任何点击都是"点删除"或"关闭滑动"，
// 兜底手势据此跳过（否则点删除会同时被当成行点击推进素材库——v0.1.20 实测）
- (void)tableView:(UITableView *)tableView willBeginEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    self.ccvSwipeOpenIndexPath = indexPath;
    CCVLog(@"willBeginEditing: (%ld,%ld)", (long)indexPath.section, (long)indexPath.row);
}

- (void)tableView:(UITableView *)tableView didEndEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    CCVLog(@"didEndEditing: (%ld,%ld)", (long)indexPath.section, (long)indexPath.row);
    self.ccvSwipeOpenIndexPath = nil;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        PSSpecifier *spec = [self ccvSpecifierAtIndexPath:indexPath];
        CCVLog(@"commitEditingStyle: (%ld,%ld) spec=%@", (long)indexPath.section, (long)indexPath.row, spec.name ?: @"nil");
        if (spec) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self deleteModule:spec]; });
        }
    }
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self ccvSpecifierAtIndexPath:indexPath];
    if (!spec || ![spec propertyForKey:@"moduleIndex"]) {
        CCVLog(@"trailingSwipe: (%ld,%ld) 无删除动作（spec=%@）", (long)indexPath.section, (long)indexPath.row, spec.name ?: @"nil");
        return nil;
    }
    CCVLog(@"trailingSwipe: (%ld,%ld) 提供删除按钮 spec=%@ idx=%ld", (long)indexPath.section, (long)indexPath.row,
           spec.name, (long)[[spec propertyForKey:@"moduleIndex"] integerValue]);
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                      title:@"删除"
                                                                    handler:^(UIContextualAction *action, UIView *view, void (^completion)(BOOL)) {
        CCVLog(@"swipe删除按钮点击: spec=%@ idx=%ld", spec.name, (long)[[spec propertyForKey:@"moduleIndex"] integerValue]);
        completion(YES); // 先让系统收起滑动动画（在动画中同步 reload 会吞掉刷新）
        dispatch_async(dispatch_get_main_queue(), ^{ [self deleteModule:spec]; });
    }];
    del.backgroundColor = [UIColor systemRedColor];
    UISwipeActionsConfiguration *cfg = [UISwipeActionsConfiguration configurationWithActions:@[del]];
    cfg.performsFirstActionWithFullSwipe = NO; // 整行滑满不触发，必须点删除按钮
    return cfg;
}

// 删除模块：第 idx 个删掉，后面模块的键值整体前移，MaxModules 减一。
// SpringBoard 侧收到通知会把多出来的 CCVideoN.bundle 从控制中心目录移除（下次注销后控制中心同步减少）。
- (void)deleteModule:(PSSpecifier *)spec {
    NSUInteger idx = [[spec propertyForKey:@"moduleIndex"] integerValue];
    NSUInteger n = CCVMaxModules();
    CCVLog(@"deleteModule: 开始 idx=%lu max=%lu spec=%@", (unsigned long)idx, (unsigned long)n, spec.name ?: @"nil");
    if (idx < 1 || idx > n || n <= 1) {
        CCVLog(@"deleteModule: 拒绝（idx=%lu 越界或只剩 1 个）", (unsigned long)idx);
        return;
    }

    NSArray<NSString *> *keys = @[CCVKeySelectedVideo, CCVKeyPortraitW, CCVKeyPortraitH,
                                  CCVKeyLandscapeW, CCVKeyLandscapeH, CCVKeyAspectFill];
    NSUserDefaults *prefs = CCVPrefs();
    if (idx < n) {
        for (NSUInteger j = idx; j < n; j++) {
            for (NSString *base in keys) {
                id v = [prefs objectForKey:CCVKeyForModule(base, j + 1)];
                if (v == nil) {
                    [prefs removeObjectForKey:CCVKeyForModule(base, j)];
                } else {
                    [prefs setObject:v forKey:CCVKeyForModule(base, j)];
                }
            }
        }
        CCVLog(@"deleteModule: 键值已前移（%lu -> %lu）", (unsigned long)idx, (unsigned long)n);
    }
    for (NSString *base in keys) {
        [prefs removeObjectForKey:CCVKeyForModule(base, n)];
    }
    CCVSetMaxModules(n - 1);
    [prefs synchronize];
    CCVLog(@"deleteModule: MaxModules %lu -> %lu", (unsigned long)n, (unsigned long)n - 1);
    [self syncBundlesAndRecordDiag]; // 同步移除多余 bundle 文件
    CCVPostDarwin(CCVDarwinSettingsChanged);

    CCVLog(@"deleteModule: reloadSpecifiers 前");
    self.ccvSwipeOpenIndexPath = nil; // 删除后滑动编辑态已结束，防标记卡死导致兜底手势失效
    _specifiers = nil;
    [self reloadSpecifiers];
    CCVLog(@"deleteModule: reloadSpecifiers 后（应显示 %lu 个模块）", (unsigned long)n - 1);
}

// 创建模块：直接创建（无弹窗、不注销）。设置进程直接同步 bundle 文件（不走 SpringBoard 助手），
// 失败原因写进诊断键，页脚可见。
- (void)createModule:(PSSpecifier *)spec {
    // 行动作互斥：0.3s 内 cell 点击/兜底手势可能重复触发，只认第一次
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - self.ccvLastRowActionAt < 0.3) {
        CCVLog(@"createModule: 0.3s 内已触发过行动作，忽略重复触发");
        return;
    }
    self.ccvLastRowActionAt = now;
    NSUInteger n = CCVMaxModules();
    CCVLog(@"createModule: 当前 max=%lu", (unsigned long)n);
    if (n >= CCV_MAX_MODULES) {
        CCVLog(@"createModule: 已满 8 个，拒绝");
        return;
    }
    CCVSetMaxModules(n + 1);
    [self syncBundlesAndRecordDiag];
    CCVPostDarwin(CCVDarwinSettingsChanged);
    self.ccvSwipeOpenIndexPath = nil; // 防编辑态标记卡死
    _specifiers = nil;
    [self reloadSpecifiers];
    CCVLog(@"createModule: 完成 max=%lu", (unsigned long)n + 1);
}

// 用设置进程同步 PendingBundles -> ControlCenter/Bundles（与 SpringBoard 同为 mobile 用户，目录已 0777）
- (void)syncBundlesAndRecordDiag {
    NSError *err = nil;
    CCVSyncPendingBundles(&err);
    if (err) CCVLog(@"syncBundlesAndRecordDiag: 失败 %@", err);
    [CCVPrefs() setObject:(err ? err.localizedDescription : @"") forKey:@"LastSyncError"];
    [CCVPrefs() synchronize];
}

// ---------- 每模块尺寸滑杆（与子页同一套 get/set） ----------
- (PSSpecifier *)sliderForModule:(NSUInteger)idx named:(NSString *)name selBase:(NSString *)selBase key:(NSString *)key other:(NSString *)other {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name
                                                    target:self
                                                      set:NSSelectorFromString([NSString stringWithFormat:@"set%@:forSpecifier:", selBase])
                                                       get:NSSelectorFromString([NSString stringWithFormat:@"get%@:", selBase])
                                                    detail:nil
                                                      cell:PSSliderCell
                                                       edit:nil];
    [s setProperty:key forKey:@"key"];
    [s setProperty:@1 forKey:@"min"];
    [s setProperty:@4 forKey:@"max"];
    [s setProperty:@2 forKey:@"defaultValue"];
    [s setProperty:@YES forKey:@"isSegmented"];
    [s setProperty:@3 forKey:@"segmentCount"];
    [s setProperty:@YES forKey:@"showValue"];
    [s setProperty:other forKey:@"otherKey"];
    // leftImage 必须是 UIImage 对象（传图片名字符串会让 UISlider setMinimumValueImage: 崩溃）
    NSString *dirIcon = [selBase isEqualToString:@"PortraitW"] ? @"X" : @"Y";
    UIImage *dirImg = nil;
    NSString *iconPath = [[NSBundle bundleForClass:[self class]] pathForResource:dirIcon ofType:@"png"];
    if (iconPath) dirImg = [UIImage imageWithContentsOfFile:iconPath];
    if (dirImg) [s setProperty:dirImg forKey:@"leftImage"];
    return s;
}

- (id)getPortraitW:(PSSpecifier *)spec  { return @([self sizeForSpecifier:spec]); }
- (id)getPortraitH:(PSSpecifier *)spec  { return @([self sizeForSpecifier:spec]); }

- (NSInteger)sizeForSpecifier:(PSSpecifier *)spec {
    NSString *key = [spec propertyForKey:@"key"] ?: CCVKeyPortraitW;
    NSInteger v = [CCVPrefs() integerForKey:key];
    if (v <= 0) v = 2;
    return MIN(MAX(v, (NSInteger)1), (NSInteger)4);
}

- (void)setPortraitW:(id)value forSpecifier:(PSSpecifier *)spec  { [self saveSize:value spec:spec]; }
- (void)setPortraitH:(id)value forSpecifier:(PSSpecifier *)spec  { [self saveSize:value spec:spec]; }

- (void)saveSize:(id)value spec:(PSSpecifier *)spec {
    NSInteger v = [(NSNumber *)value integerValue];
    v = MIN(MAX(v, (NSInteger)1), (NSInteger)4);
    NSString *key = [spec propertyForKey:@"key"] ?: CCVKeyPortraitW;
    NSString *other = [spec propertyForKey:@"otherKey"];
    [CCVPrefs() setInteger:v forKey:key];
    if (other.length) [CCVPrefs() setInteger:v forKey:other];
    CCVPostSizeChange();
}

// ---------- 全局显示模式（适用所有模块） ----------
- (void)displayModeChanged:(UISegmentedControl *)seg {
    [CCVPrefs() setInteger:seg.selectedSegmentIndex forKey:CCVKeyDisplayMode];
    [CCVPrefs() synchronize];
    CCVPostDarwin(CCVDarwinSettingsChanged);
}

// 自定义显示模式卡片/统一行：行高自己接管（PSListController 下 +preferredHeightForSpecifier: 不可靠）
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self ccvSpecifierAtIndexPath:indexPath];
    Class cls = [spec propertyForKey:@"cellClass"];
    if (cls == [CCVDisplayModeCell class]) {
        return [CCVDisplayModeCell preferredHeight];
    }
    if (cls == [CCVRowCell class]) {
        return 44; // 模块行与创建模块行统一高度
    }
    return [super tableView:tableView heightForRowAtIndexPath:indexPath];
}

@end

// ---------- 子页：单模块设置（素材库 / 尺寸 / 播放，键带编号） ----------
@implementation CCVideoModuleListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [NSString stringWithFormat:@"视频模块%@", @(self.moduleIndex == 0 ? 1 : self.moduleIndex)];
}

- (NSUInteger)index {
    return self.moduleIndex == 0 ? 1 : self.moduleIndex;
}

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specs = [NSMutableArray array];
        NSUInteger idx = [self index];

        PSSpecifier *g1 = [PSSpecifier preferenceSpecifierNamed:@"视频素材" target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [g1 setProperty:@"视频会静音循环播放。进入素材库可从相册导入视频、点选或长按删除。" forKey:@"footerText"];
        [specs addObject:g1];

        PSSpecifier *lib = [PSSpecifier preferenceSpecifierNamed:@"素材库" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
        lib.buttonAction = @selector(openLibrary:);
        [specs addObject:lib];

        // 模块尺寸：原生分段滑杆（4 挡 + 数值显示）
        PSSpecifier *g2 = [PSSpecifier preferenceSpecifierNamed:@"模块尺寸" target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [g2 setProperty:@"X=横向 / Y=竖向，各 4 挡（1~4 格）。换挡即时生效，无需注销。" forKey:@"footerText"];
        [specs addObject:g2];
        [specs addObject:[self sliderNamed:@"X" key:CCVKeyForModule(CCVKeyPortraitW, idx) selBase:@"PortraitW" other:CCVKeyForModule(CCVKeyLandscapeW, idx)]];
        [specs addObject:[self sliderNamed:@"Y" key:CCVKeyForModule(CCVKeyPortraitH, idx) selBase:@"PortraitH" other:CCVKeyForModule(CCVKeyLandscapeH, idx)]];

        PSSpecifier *g4 = [PSSpecifier preferenceSpecifierNamed:@"播放" target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [g4 setProperty:@"画面填充：铺满模块（可能裁切）；关闭则完整显示（可能留黑边）。修改尺寸与选择视频即时生效，无需注销。" forKey:@"footerText"];
        [specs addObject:g4];

        PSSpecifier *fill = [PSSpecifier preferenceSpecifierNamed:@"画面填充" target:self set:@selector(setFill:forSpecifier:) get:@selector(getFill:) detail:nil cell:PSSwitchCell edit:nil];
        [specs addObject:fill];

        _specifiers = specs;
    }
    return _specifiers;
}

// 原生分段滑杆：get/set sel 名固定（键已带编号），otherKey 同步另一方向键
- (PSSpecifier *)sliderNamed:(NSString *)name key:(NSString *)key selBase:(NSString *)selBase other:(NSString *)other {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name
                                                    target:self
                                                      set:NSSelectorFromString([NSString stringWithFormat:@"set%@:forSpecifier:", selBase])
                                                       get:NSSelectorFromString([NSString stringWithFormat:@"get%@:", selBase])
                                                    detail:nil
                                                      cell:PSSliderCell
                                                       edit:nil];
    [s setProperty:key forKey:@"key"];
    [s setProperty:@1 forKey:@"min"];
    [s setProperty:@4 forKey:@"max"];
    [s setProperty:@2 forKey:@"defaultValue"];
    [s setProperty:@YES forKey:@"isSegmented"];
    [s setProperty:@3 forKey:@"segmentCount"];
    [s setProperty:@YES forKey:@"showValue"];
    [s setProperty:other forKey:@"otherKey"];
    // leftImage 必须是 UIImage 对象（传图片名字符串会让 UISlider setMinimumValueImage: 崩溃）
    NSString *dirIcon = [selBase isEqualToString:@"PortraitW"] ? @"X" : @"Y";
    UIImage *dirImg = nil;
    NSString *iconPath = [[NSBundle bundleForClass:[self class]] pathForResource:dirIcon ofType:@"png"];
    if (iconPath) dirImg = [UIImage imageWithContentsOfFile:iconPath];
    if (dirImg) [s setProperty:dirImg forKey:@"leftImage"];
    return s;
}

// ---------- 尺寸滑杆 ----------
- (id)getPortraitW:(PSSpecifier *)spec  { return @([self sizeForSpecifier:spec]); }
- (id)getPortraitH:(PSSpecifier *)spec  { return @([self sizeForSpecifier:spec]); }

- (NSInteger)sizeForSpecifier:(PSSpecifier *)spec {
    NSString *key = [spec propertyForKey:@"key"] ?: CCVKeyPortraitW;
    NSInteger v = [CCVPrefs() integerForKey:key];
    if (v <= 0) v = 2;
    return MIN(MAX(v, (NSInteger)1), (NSInteger)4);
}

- (void)setPortraitW:(id)value forSpecifier:(PSSpecifier *)spec  { [self saveSize:value spec:spec]; }
- (void)setPortraitH:(id)value forSpecifier:(PSSpecifier *)spec  { [self saveSize:value spec:spec]; }

- (void)saveSize:(id)value spec:(PSSpecifier *)spec {
    NSInteger v = [(NSNumber *)value integerValue];
    v = MIN(MAX(v, (NSInteger)1), (NSInteger)4);
    NSString *key = [spec propertyForKey:@"key"] ?: CCVKeyPortraitW;
    NSString *other = [spec propertyForKey:@"otherKey"];
    [CCVPrefs() setInteger:v forKey:key];
    if (other.length) [CCVPrefs() setInteger:v forKey:other];
    CCVPostSizeChange();
}

// ---------- 画面填充开关 ----------
- (id)getFill:(PSSpecifier *)spec {
    return @([CCVPrefs() boolForKey:CCVKeyForModule(CCVKeyAspectFill, [self index])]);
}

- (void)setFill:(id)value forSpecifier:(PSSpecifier *)spec {
    [CCVPrefs() setBool:[(NSNumber *)value boolValue] forKey:CCVKeyForModule(CCVKeyAspectFill, [self index])];
    CCVPostDarwin(CCVDarwinSettingsChanged);
}

// ---------- 素材库 ----------
- (void)openLibrary:(PSSpecifier *)spec {
    CCVideoLibraryViewController *vc = [[CCVideoLibraryViewController alloc] init];
    vc.moduleIndex = [self index];
    [self.navigationController pushViewController:vc animated:YES];
}

@end
