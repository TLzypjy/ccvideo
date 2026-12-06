#import "CCVNPSettingsListController.h"
#import "CCVideoPrefs.h"
#import "CCVideoLibraryViewController.h"
#import "CCVideoSettingsListController.h" // CCVRowCell（主页验证过的统一行 cell）
#include <math.h>
#import <objc/runtime.h>

// v0.1.74: 时间条颜色名映射（定义在后面，这里前置声明供 specifiers 使用）
static NSString *CVTimeColorName(NSString *hex);
// v0.1.75: 系统颜色选择器（运行时调用，兼容老 SDK）
static const char kCCVColorPickerKey;
// v0.1.76: 颜色行 cell 用的 hex→UIColor（定义在后面，前置声明）
static UIColor *CVColorFromHex(NSString *hex);

// ---------- 颜色行 cell：左侧文字 + 右侧灰边圆形色块（v0.1.76）----------
@interface CCVColorRowCell : PSTableCell
@property (nonatomic, strong) UILabel *rowTitle;
@property (nonatomic, strong) UIView *swatch;
@property (nonatomic, strong) PSSpecifier *ccvSpec;
- (void)applyColorSpecifier:(PSSpecifier *)spec;
@end

@implementation CCVColorRowCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier specifier:(PSSpecifier *)specifier {
    if (self = [super initWithStyle:style reuseIdentifier:reuseIdentifier specifier:specifier]) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.textLabel.text = @"";
        self.textLabel.hidden = YES;
        if (self.detailTextLabel) self.detailTextLabel.hidden = YES;

        _rowTitle = [[UILabel alloc] init];
        _rowTitle.font = [UIFont systemFontOfSize:12];
        [self.contentView addSubview:_rowTitle];

        // 右侧圆形色块：灰色圆环 + 内部填充当前选中的颜色（未设置=白色）
        _swatch = [[UIView alloc] init];
        _swatch.layer.cornerRadius = 13;
        _swatch.layer.borderWidth = 3;
        _swatch.layer.borderColor = [UIColor colorWithWhite:0.55 alpha:1.0].CGColor;
        _swatch.backgroundColor = [UIColor whiteColor];
        _swatch.userInteractionEnabled = NO;
        [self.contentView addSubview:_swatch];

        [self applyColorSpecifier:specifier];
    }
    return self;
}

- (void)applyColorSpecifier:(PSSpecifier *)spec {
    self.ccvSpec = spec;
    self.rowTitle.text = spec.name;
    self.rowTitle.textColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
        return t.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor whiteColor] : [UIColor colorWithWhite:0.1 alpha:1.0];
    }];
    NSString *key = [spec propertyForKey:@"npKey"];
    NSString *hex = [CCVPrefs() objectForKey:key];
    UIColor *c = [hex isKindOfClass:[NSString class]] ? CVColorFromHex(hex) : nil;
    self.swatch.backgroundColor = c ?: [UIColor whiteColor];
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    [self applyColorSpecifier:specifier];
    self.textLabel.text = @"";
    self.textLabel.hidden = YES;
    if (self.detailTextLabel) self.detailTextLabel.hidden = YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    _rowTitle.frame = CGRectMake(20, (h - 16) / 2, w - 90, 16);
    _swatch.frame = CGRectMake(w - 48, (h - 26) / 2, 26, 26);
}

@end

// iOS16 SDK 删除了 initWithUTIs:inMode: 的声明，运行时实现仍在——
// 手动声明让编译通过（ObjC 走 objc_msgSend 运行时解析），mode 0 = Import
@interface UIDocumentPickerViewController (CCVLegacy)
- (instancetype)initWithUTIs:(NSArray<NSString *> *)utis inMode:(NSInteger)mode;
@end

// ---------- 开关行 cell：标题 + UISwitch ----------
// 跟 CCVDisplayModeCell/CCVRowCell 同一套做法：自己保存 specifier，不依赖基类复用刷新
@interface CCVSwitchRowCell : PSTableCell
@property (nonatomic, strong) UILabel *rowTitle;
@property (nonatomic, strong) UISwitch *toggle;
@property (nonatomic, strong) PSSpecifier *ccvSpec;
- (void)applySwitchSpecifier:(PSSpecifier *)specifier;
@end

@implementation CCVSwitchRowCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier specifier:(PSSpecifier *)specifier {
    if (self = [super initWithStyle:style reuseIdentifier:reuseIdentifier specifier:specifier]) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.userInteractionEnabled = YES;
        self.contentView.userInteractionEnabled = YES;
        self.textLabel.text = @"";
        self.textLabel.hidden = YES;
        if (self.detailTextLabel) self.detailTextLabel.hidden = YES;

        _rowTitle = [[UILabel alloc] init];
        _rowTitle.font = [UIFont systemFontOfSize:12]; // 与主页行标题同大小（用户要求）
        _rowTitle.textColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
            return t.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor whiteColor] : [UIColor colorWithWhite:0.1 alpha:1.0];
        }];
        _rowTitle.userInteractionEnabled = NO;
        [self.contentView addSubview:_rowTitle];

        _toggle = [[UISwitch alloc] init];
        // v0.1.71：开关不再依赖 cell 内触摸（iOS16 下 UISwitch/hitTest/tap 全部试过无效）。
        // cell 只负责显示；切换由控制器的根视图兜底手势统一处理（主页模块行验证过可靠）。
        _toggle.userInteractionEnabled = NO;
        [self.contentView addSubview:_toggle];

        [self applySwitchSpecifier:specifier];
    }
    return self;
}

// 按 specifier 刷新标题/开关状态/target（复用时 tag 也会变，必须一起更新）
- (void)applySwitchSpecifier:(PSSpecifier *)specifier {
    self.ccvSpec = specifier;
    _rowTitle.text = specifier.name ?: @"";
    _toggle.tag = [[specifier propertyForKey:@"npTag"] integerValue];
    [_toggle removeTarget:nil action:NULL forControlEvents:UIControlEventValueChanged];
    if (specifier.target) {
        [_toggle addTarget:specifier.target action:@selector(npSwitchChanged:)
          forControlEvents:UIControlEventValueChanged];
    }
    NSString *key = [specifier propertyForKey:@"npKey"];
    id v = key.length ? [CCVPrefs() objectForKey:key] : nil;
    BOOL def = [[specifier propertyForKey:@"npDefault"] boolValue];
    _toggle.on = (v == nil) ? def : [v boolValue];
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    [self applySwitchSpecifier:specifier];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    _rowTitle.frame = CGRectMake(20, (h - 16) / 2, w - 90, 16);
    _toggle.frame = CGRectMake(w - 66, (h - 31) / 2, 51, 31);
}

@end

// ---------- 显隐行为分段 cell（同显示模式卡片样式） ----------
@interface CCVBehaviorCell : PSTableCell
@property (nonatomic, strong) UISegmentedControl *segment;
@end

@implementation CCVBehaviorCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier specifier:(PSSpecifier *)specifier {
    if (self = [super initWithStyle:style reuseIdentifier:reuseIdentifier specifier:specifier]) {
        self.backgroundColor = [UIColor clearColor];
        self.backgroundView = nil;
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.userInteractionEnabled = YES;
        self.contentView.userInteractionEnabled = YES;

        UIView *card = [[UIView alloc] init];
        card.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
            return t.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor colorWithWhite:0.11 alpha:1.0]
                : [UIColor whiteColor];
        }];
        card.layer.cornerRadius = 22;
        self.backgroundView = card;

        _segment = [[UISegmentedControl alloc] initWithItems:@[@"跟播放显隐", @"始终显示"]];
        _segment.selectedSegmentIndex = [[CCVPrefs() objectForKey:@"NPControlsBehavior"] integerValue];
        if (specifier.target) {
            [_segment addTarget:specifier.target action:@selector(npBehaviorChanged:)
              forControlEvents:UIControlEventValueChanged];
        }
        [self.contentView addSubview:_segment];

        self.textLabel.text = @"";
        self.textLabel.hidden = YES;
        if (self.detailTextLabel) self.detailTextLabel.hidden = YES;
    }
    return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    CGPoint local = [self convertPoint:point toView:self.segment];
    if (self.segment && ![self.segment isHidden] && [self.segment pointInside:local withEvent:event]) {
        return self.segment;
    }
    return [super hitTest:point withEvent:event];
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    _segment.selectedSegmentIndex = [[CCVPrefs() objectForKey:@"NPControlsBehavior"] integerValue];
    self.textLabel.text = @"";
    self.textLabel.hidden = YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    self.segment.frame = CGRectMake(20, (h - 32) / 2, w - 40, 32);
}

@end

// 小圆点 thumb：系统默认太大（几乎跟行高一样），画一个直径 14pt 的白色圆点
static UIImage *CCVSmallSliderThumb(void) {
    static UIImage *img = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGFloat d = 14, pad = 4, side = d + pad * 2;
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), NO, 0);
        CGContextRef ctx = UIGraphicsGetCurrentContext();
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1), 2,
                                    [UIColor colorWithWhite:0 alpha:0.25].CGColor);
        UIBezierPath *p = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(pad, pad, d, d)];
        [[UIColor whiteColor] setFill];
        [p fill];
        img = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    });
    return img;
}

// ---------- 滑杆行 cell：单行式（标题左 / 滑杆中 / 数值输入框右），控件布局/歌词设置用 ----------
// v0.1.64：滑条拖不动是 PSTableCell 基类吃掉触摸（分段按钮 cell 有 hitTest 所以能点），
// 这里显式把滑杆/输入框区域的触摸交给它们；数值改为可输入。
// v0.1.65：改回单行——标题在左、输入框在右、滑杆居中（用户要求，不要横跨整行）。
@interface CCVSliderRowCell : PSTableCell <UITextFieldDelegate>
@property (nonatomic, strong) UILabel *rowTitle;
@property (nonatomic, strong) UITextField *valueField;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) PSSpecifier *ccvSpec;
@property (nonatomic, copy) NSString *fmt;
+ (CGFloat)preferredHeight;
- (void)sliderValueChanged:(UISlider *)sl;
@end

@implementation CCVSliderRowCell

+ (CGFloat)preferredHeight {
    return 48;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier specifier:(PSSpecifier *)specifier {
    if (self = [super initWithStyle:style reuseIdentifier:reuseIdentifier specifier:specifier]) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.userInteractionEnabled = YES;
        self.contentView.userInteractionEnabled = YES;
        self.textLabel.text = @"";
        self.textLabel.hidden = YES;
        if (self.detailTextLabel) self.detailTextLabel.hidden = YES;

        NSString *key = [specifier propertyForKey:@"npKey"];
        double def = [[specifier propertyForKey:@"npDefault"] doubleValue];
        id v = key.length ? [CCVPrefs() objectForKey:key] : nil;
        double val = (v == nil) ? def : [v doubleValue];
        self.ccvSpec = specifier;
        self.fmt = [specifier propertyForKey:@"npFmt"] ?: @"%.2f";

        _rowTitle = [[UILabel alloc] init];
        _rowTitle.font = [UIFont systemFontOfSize:12];
        _rowTitle.text = specifier.name ?: @"";
        _rowTitle.textColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
            return t.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor whiteColor] : [UIColor colorWithWhite:0.1 alpha:1.0];
        }];
        _rowTitle.userInteractionEnabled = NO;
        [self.contentView addSubview:_rowTitle];

        // 数值可精确输入：浅灰圆角底，点击弹数字键盘（含负号），回车/离焦即保存
        _valueField = [[UITextField alloc] init];
        _valueField.font = [UIFont systemFontOfSize:12];
        _valueField.textAlignment = NSTextAlignmentCenter;
        _valueField.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        _valueField.returnKeyType = UIReturnKeyDone;
        _valueField.borderStyle = UITextBorderStyleRoundedRect;
        _valueField.autocorrectionType = UITextAutocorrectionTypeNo;
        _valueField.spellCheckingType = UITextSpellCheckingTypeNo;
        _valueField.delegate = self;
        [_valueField addTarget:self action:@selector(valueFieldDidEnd:) forControlEvents:UIControlEventEditingDidEnd];
        [self.contentView addSubview:_valueField];

        _slider = [[UISlider alloc] init];
        _slider.minimumValue = [[specifier propertyForKey:@"npMin"] floatValue];
        _slider.maximumValue = [[specifier propertyForKey:@"npMax"] floatValue];
        UIImage *thumb = CCVSmallSliderThumb();
        [_slider setThumbImage:thumb forState:UIControlStateNormal];
        [_slider setThumbImage:thumb forState:UIControlStateHighlighted];
        _slider.continuous = YES;
        _slider.value = (float)val;
        _slider.tag = [[specifier propertyForKey:@"npTag"] integerValue]; // 回调区分键
        if (specifier.target) {
            [_slider addTarget:specifier.target action:@selector(npSliderChanged:)
              forControlEvents:UIControlEventValueChanged];
        }
        [_slider addTarget:self action:@selector(sliderValueChanged:) forControlEvents:UIControlEventValueChanged];
        [self.contentView addSubview:_slider];
        [self sliderValueChanged:_slider];
    }
    return self;
}

// 关键：触摸必须直接落到滑杆/输入框，否则被 PSTableCell 基类吃掉（v0.1.64）
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    NSArray *ctrls = @[self.slider, self.valueField];
    for (UIView *v in ctrls) {
        if (!v || v.hidden) continue;
        CGPoint local = [self convertPoint:point toView:v];
        if ([v pointInside:local withEvent:event]) return v;
    }
    return [super hitTest:point withEvent:event];
}

// 数值标签跟手刷新（保存由 target 的 npSliderChanged 负责）
- (void)sliderValueChanged:(UISlider *)sl {
    if (!self.valueField.isEditing) {
        self.valueField.text = [NSString stringWithFormat:self.fmt ?: @"%.2f", sl.value];
    }
}

// 精确数值输入：钳制到范围后同步滑杆并触发保存（复用 npSliderChanged:，tag 保持键映射）
- (void)valueFieldDidEnd:(UITextField *)tf {
    double v = tf.text.length ? [tf.text doubleValue] : self.slider.value;
    double mn = self.slider.minimumValue, mx = self.slider.maximumValue;
    if (isnan(v)) v = self.slider.value;
    if (v < mn) v = mn;
    if (v > mx) v = mx;
    self.slider.value = (float)v;
    [self sliderValueChanged:self.slider];
    id target = [self.ccvSpec target];
    if (target && [target respondsToSelector:@selector(npSliderChanged:)]) {
        [target performSelector:@selector(npSliderChanged:) withObject:self.slider];
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    [tf resignFirstResponder];
    return NO;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    self.ccvSpec = specifier;
    self.fmt = [specifier propertyForKey:@"npFmt"] ?: @"%.2f";
    NSString *key = [specifier propertyForKey:@"npKey"];
    double def = [[specifier propertyForKey:@"npDefault"] doubleValue];
    id v = key.length ? [CCVPrefs() objectForKey:key] : nil;
    self.slider.value = (float)((v == nil) ? def : [v doubleValue]);
    self.slider.tag = [[specifier propertyForKey:@"npTag"] integerValue];
    [self sliderValueChanged:self.slider];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    // 单行：标题左 / 滑杆中 / 数值输入框右，三者垂直居中对齐
    _rowTitle.frame = CGRectMake(16, (h - 16) / 2, 64, 16);
    _valueField.frame = CGRectMake(w - 64, (h - 24) / 2, 56, 24);
    _slider.frame = CGRectMake(88, (h - 31) / 2, w - 160, 31);
}

@end

// ---------- 控件布局统一页（v0.1.63：所有控件的大小/X/Y 在一个页面调，不用来回换页） ----------
// tag 编码：组索引*3 + 滑杆索引（0=Scale 1=X 2=Y），npSliderChanged 反查
static NSString * const npLayoutCtrlKeys[6] = {@"Header", @"Transport", @"Time", @"Volume", @"Artwork", @"Route"};
@interface CCVCtrlLayoutListController : PSListController <UIGestureRecognizerDelegate>
@end

@implementation CCVCtrlLayoutListController

- (void)viewDidLoad {
    [super viewDidLoad];
    // iOS16 cell 触摸链不可靠，挂根视图兜底手势（与主控制器同款）
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(layoutFallbackTap:)];
    tap.cancelsTouchesInView = NO;
    tap.delegate = self;
    [self.view addGestureRecognizer:tap];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o {
    return YES;
}

static UITableView *CCVLayoutFindTableView(UIView *root) {
    if (!root) return nil;
    if ([root isKindOfClass:[UITableView class]]) return (UITableView *)root;
    for (UIView *sub in root.subviews) {
        UITableView *t = CCVLayoutFindTableView(sub);
        if (t) return t;
    }
    return nil;
}

- (void)layoutFallbackTap:(UITapGestureRecognizer *)g {
    @try {
        if (g.state != UIGestureRecognizerStateEnded) return;
        UITableView *tv = CCVLayoutFindTableView(self.view);
        if (!tv) return;
        NSIndexPath *ip = [tv indexPathForRowAtPoint:[g locationInView:tv]];
        if (!ip) return;
        PSSpecifier *spec = [self ccvLayoutSpecifierAtIndexPath:ip];
        if (spec && [[spec propertyForKey:@"isResetLayout"] boolValue]) [self resetLayout:spec];
    } @catch (NSException *e) {}
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    PSSpecifier *spec = [self ccvLayoutSpecifierAtIndexPath:ip];
    if (spec && [[spec propertyForKey:@"isResetLayout"] boolValue]) {
        [self resetLayout:spec];
        [tv deselectRowAtIndexPath:ip animated:YES];
        return;
    }
    [super tableView:tv didSelectRowAtIndexPath:ip];
}

- (void)resetLayout:(PSSpecifier *)spec {
    NSArray<NSString *> *suffixes = @[@"Scale", @"X", @"Y"];
    NSArray *defs = @[@1.0, @0, @0];
    for (NSUInteger g = 0; g < 6; g++) {
        for (NSUInteger j = 0; j < 3; j++) {
            NSString *key = [NSString stringWithFormat:@"NPLayout_%@_%@", npLayoutCtrlKeys[g], suffixes[j]];
            [CCVPrefs() setDouble:[defs[j] doubleValue] forKey:key];
        }
    }
    [CCVPrefs() synchronize];
    CCVPostDarwin(CCVDarwinSettingsChanged);
    [self reloadSpecifiers];
    CCVLog(@"np-layout: 恢复默认布局完成");
}

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specs = [NSMutableArray array];
        PSSpecifier *g0 = [PSSpecifier preferenceSpecifierNamed:@""
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [g0 setProperty:@"所有控件的大小与位置在这一页统一调整。大小为缩放倍数，位置为相对默认位置的偏移像素（上/左为负，下/右为正，范围 ±40）。修改即时生效。控件跑没了就点下面的恢复默认。" forKey:@"footerText"];
        [specs addObject:g0];

        // 恢复默认布局（一键清零所有控件的大小/位置偏移）
        PSSpecifier *resetRow = [PSSpecifier preferenceSpecifierNamed:@"恢复默认布局（控件不见了点这里）"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [resetRow setProperty:@YES forKey:@"isResetLayout"];
        [resetRow setProperty:[CCVRowCell class] forKey:@"cellClass"];
        resetRow.buttonAction = @selector(resetLayout:);
        [specs addObject:resetRow];

        NSArray<NSString *> *ctrlNames = @[@"歌名标题", @"播放/切歌按钮", @"进度时间", @"音量条", @"专辑封面", @"输出设备按钮"];
        NSArray<NSString *> *rowNames = @[@"控件大小", @"横向位置", @"纵向位置"];
        NSArray<NSString *> *suffixes = @[@"Scale", @"X", @"Y"];
        NSArray<NSString *> *fmts = @[@"%.2f", @"%.0f", @"%.0f"];
        // 大小范围 0~2.0：默认 1.00 正好在正中，与横向/纵向位置(默认 0 居中)一致
        // 位置范围 ±40：控制中心模块就这么大，超出会把控件推出可视区
        NSArray *mins = @[@0.0, @(-40), @(-40)];
        NSArray *maxs = @[@2.0, @40, @40];
        NSArray *defs = @[@1.0, @0, @0];
        for (NSUInteger g = 0; g < ctrlNames.count; g++) {
            PSSpecifier *gh = [PSSpecifier preferenceSpecifierNamed:ctrlNames[g]
                    target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
            [specs addObject:gh];
            for (NSUInteger j = 0; j < 3; j++) {
                PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:rowNames[j]
                        target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
                [row setProperty:[NSString stringWithFormat:@"NPLayout_%@_%@", npLayoutCtrlKeys[g], suffixes[j]] forKey:@"npKey"];
                [row setProperty:mins[j] forKey:@"npMin"];
                [row setProperty:maxs[j] forKey:@"npMax"];
                [row setProperty:defs[j] forKey:@"npDefault"];
                [row setProperty:fmts[j] forKey:@"npFmt"];
                [row setProperty:@(g * 3 + j) forKey:@"npTag"];
                [row setProperty:[CCVSliderRowCell class] forKey:@"cellClass"];
                [specs addObject:row];
            }
        }
        _specifiers = specs;
    }
    return _specifiers;
}

- (void)npSliderChanged:(UISlider *)sl {
    NSInteger ctrl = sl.tag / 3, field = sl.tag % 3;
    if (ctrl < 0 || ctrl >= 6) return;
    NSString *suffix = field == 0 ? @"Scale" : (field == 1 ? @"X" : @"Y");
    NSString *key = [NSString stringWithFormat:@"NPLayout_%@_%@", npLayoutCtrlKeys[ctrl], suffix];
    [CCVPrefs() setDouble:sl.value forKey:key];
    [CCVPrefs() synchronize];
    CCVPostDarwin(CCVDarwinSettingsChanged);
}

// 布局页 specifier 映射（组=节，其余=行），用于行高判断
- (PSSpecifier *)ccvLayoutSpecifierAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *specs = [self specifiers];
    NSInteger section = -1, row = 0;
    for (PSSpecifier *s in specs) {
        if (s.cellType == PSGroupCell) { section++; row = 0; continue; }
        if (section == indexPath.section && row == indexPath.row) return s;
        row++;
    }
    return nil;
}

// 滑杆行两行式需要更高行高（+preferredHeightForSpecifier: 在 iOS16 不可靠，直接 here）
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *s = [self ccvLayoutSpecifierAtIndexPath:indexPath];
    if (s && [s propertyForKey:@"cellClass"] == [CCVSliderRowCell class]) {
        return [CCVSliderRowCell preferredHeight];
    }
    return [super tableView:tableView heightForRowAtIndexPath:indexPath];
}

@end

// ---------- 主控制器 ----------
@interface CCVNPSettingsListController () <UIGestureRecognizerDelegate, UIDocumentPickerDelegate>
@property (nonatomic, assign) NSTimeInterval ccvLastRowActionAt;
- (void)openLibrary:(PSSpecifier *)spec;
- (void)openLayoutEditor:(PSSpecifier *)spec;
- (void)openLyricsImport:(PSSpecifier *)spec;
@end

@implementation CCVNPSettingsListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"播放控制";
    // 兜底点击手势：iOS16 上 cell 触摸链不可靠（主页实测教训），挂在根视图绕开
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(fallbackTap:)];
    tap.cancelsTouchesInView = NO;
    tap.delegate = self;
    [self.view addGestureRecognizer:tap];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

// 递归找真正的 UITableView（iOS16 的 PSListController.view 未必是 UITableView）
static UITableView *CCVNPGenericFindTableView(UIView *root) {
    if (!root) return nil;
    if ([root isKindOfClass:[UITableView class]]) return (UITableView *)root;
    for (UIView *sub in root.subviews) {
        UITableView *t = CCVNPGenericFindTableView(sub);
        if (t) return t;
    }
    return nil;
}

- (void)fallbackTap:(UITapGestureRecognizer *)g {
    @try {
        if (g.state != UIGestureRecognizerStateEnded) return;
        UITableView *tv = CCVNPGenericFindTableView(self.view);
        if (!tv) return;
        NSIndexPath *ip = [tv indexPathForRowAtPoint:[g locationInView:tv]];
        if (!ip) return;
        PSSpecifier *spec = [self ccvSpecifierAtIndexPath:ip];
        UITableViewCell *realCell = [tv cellForRowAtIndexPath:ip];
        CCVLog(@"np-tap: fallback key=%@ cellClass=%@ realCell=%@ pt=%@",
               [spec propertyForKey:@"npKey"] ?: @"(nil)",
               NSStringFromClass([spec propertyForKey:@"cellClass"]),
               NSStringFromClass([realCell class]),
               NSStringFromCGPoint([g locationInView:tv]));
        if (!spec) return;
        CGPoint ptInTv = [g locationInView:tv];
        if ([self handleSwitchSpecifier:spec indexPath:ip tableView:tv point:ptInTv]) return;
        if ([[spec propertyForKey:@"isLibrary"] boolValue]) {
            [self openLibrary:spec];
        } else if ([[spec propertyForKey:@"isLayoutCtrl"] boolValue]) {
            [self openLayoutEditor:spec];
        } else if ([[spec propertyForKey:@"isLyricsImport"] boolValue]) {
            [self openLyricsImport:spec];
        } else if ([[spec propertyForKey:@"isTimeColor"] boolValue]) {
            [self pickTimeColor:spec];
        }
    } @catch (NSException *e) {}
}

// v0.1.72：开关只在"点在开关本身"时切换（用户要求，不要点整行）。
// 判断方式：取可见 cell 的 toggle.frame，转换到 tableView 坐标系，点击点必须落在这个框内（略微放宽）。
- (BOOL)handleSwitchSpecifier:(PSSpecifier *)spec indexPath:(NSIndexPath *)ip tableView:(UITableView *)tv point:(CGPoint)ptInTv {
    NSString *key = [spec propertyForKey:@"npKey"];
    static NSArray *switchKeys = nil;
    if (!switchKeys) switchKeys = @[@"NPShowHeader", @"NPShowTransport", @"NPShowTime",
                                    @"NPShowVolume", @"NPShowArtwork", @"NPShowRoute", @"NPLyricsEnabled"];
    if (key.length == 0 || ![switchKeys containsObject:key]) return NO;

    // 命中检测：点击必须落在开关 frame 内（左右各放宽 6pt 容错）
    CCVSwitchRowCell *sc = (CCVSwitchRowCell *)[tv cellForRowAtIndexPath:ip];
    if (![sc isKindOfClass:[CCVSwitchRowCell class]]) return NO;
    CGRect swFrame = [sc.toggle convertRect:sc.toggle.bounds toView:tv];
    swFrame = CGRectInset(swFrame, -6, -4);
    if (!CGRectContainsPoint(swFrame, ptInTv)) {
        CCVLog(@"np-tap: 点在非开关区域，忽略 (pt=%@ switchFrame=%@)", NSStringFromCGPoint(ptInTv), NSStringFromCGRect(swFrame));
        return NO;
    }

    // 防抖：fallbackTap 和 didSelect 可能同时触发同一次点击
    NSTimeInterval now = [[NSDate date] timeIntervalSinceReferenceDate];
    if (now - self.ccvLastRowActionAt < 0.25) return YES;
    self.ccvLastRowActionAt = now;

    id v = [CCVPrefs() objectForKey:key];
    BOOL def = [[spec propertyForKey:@"npDefault"] boolValue];
    BOOL on = (v == nil) ? def : [v boolValue];
    [CCVPrefs() setBool:!on forKey:key];
    [CCVPrefs() synchronize];
    CCVLog(@"np-switch: %@ -> %@", key, !on ? @"ON" : @"OFF");
    CCVPostDarwin(CCVDarwinSettingsChanged);
    [sc applySwitchSpecifier:spec]; // 直接改可见 cell 的开关显示
    return YES;
}

// iOS16 specifierAtIndexPath 兜底：按"组=节、其余 specifier=行"重放映射（主页同款）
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

// 歌词字号/位置是两行式滑杆，需要更高行高
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self ccvSpecifierAtIndexPath:indexPath];
    if (spec && [spec propertyForKey:@"cellClass"] == [CCVSliderRowCell class]) {
        return [CCVSliderRowCell preferredHeight];
    }
    return [super tableView:tableView heightForRowAtIndexPath:indexPath];
}

// 复用修正：按最新映射刷新 cell 的 specifier/样式（防 PS 复用池串位）
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    PSSpecifier *spec = [self ccvSpecifierAtIndexPath:indexPath];
    if (spec && [spec propertyForKey:@"cellClass"] == [CCVRowCell class] && [cell isKindOfClass:[CCVRowCell class]]) {
        ((CCVRowCell *)cell).ccvSpec = spec;
        [((CCVRowCell *)cell) applySpecifierStyle];
    }
    if (spec && [spec propertyForKey:@"cellClass"] == [CCVColorRowCell class] && [cell isKindOfClass:[CCVColorRowCell class]]) {
        [((CCVColorRowCell *)cell) applyColorSpecifier:spec]; // 选色后色块刷新
    }
    if (spec && [spec propertyForKey:@"cellClass"] == [CCVSwitchRowCell class] && [cell isKindOfClass:[CCVSwitchRowCell class]]) {
        [((CCVSwitchRowCell *)cell) applySwitchSpecifier:spec]; // 复用时 tag/state 刷新
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self ccvSpecifierAtIndexPath:indexPath];
    CCVLog(@"np-tap: didSelect key=%@ cell=%@", [spec propertyForKey:@"npKey"] ?: @"(nil)", NSStringFromClass([spec propertyForKey:@"cellClass"]));
    // v0.1.72：开关不在这里处理（didSelect 无点击坐标，会导致点整行也切换）；
    // 开关只走 fallbackTap 的"点在开关 frame 内"判断。
    if (spec && [[spec propertyForKey:@"isLibrary"] boolValue]) {
        [self openLibrary:spec];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        return;
    }
    if (spec && [[spec propertyForKey:@"isLayoutCtrl"] boolValue]) {
        [self openLayoutEditor:spec];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        return;
    }
    if (spec && [[spec propertyForKey:@"isLyricsImport"] boolValue]) {
        [self openLyricsImport:spec];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        return;
    }
    if (spec && [[spec propertyForKey:@"isTimeColor"] boolValue]) {
        [self pickTimeColor:spec];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        return;
    }
    [super tableView:tableView didSelectRowAtIndexPath:indexPath];
}

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specs = [NSMutableArray array];

        // 素材库入口（与模块 1~8 共用同一份素材）
        PSSpecifier *gLib = [PSSpecifier preferenceSpecifierNamed:@"素材库"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gLib setProperty:@"v0.2.0 起播放控制改为完全自绘：请在控制中心编辑页添加「播放控制(自绘)」模块，旧的「正在播放」模块会被自动让位。自绘模块不使用系统 MRU 控件，歌词/进度不再被系统布局反复改回去。背景视频与视频模块 1~8 共用同一份素材，只存一份。" forKey:@"footerText"];
        [specs addObject:gLib];
        PSSpecifier *lib = [PSSpecifier preferenceSpecifierNamed:@"素材库"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [lib setProperty:@YES forKey:@"isLibrary"];
        [lib setProperty:[CCVRowCell class] forKey:@"cellClass"]; // 裸 PSLinkCell 在 iOS16 灰字不可点
        lib.buttonAction = @selector(openLibrary:);
        [specs addObject:lib];

        // v0.2.1：自绘模块尺寸（X=宽 Y=高，1~4 格，默认 4x2）
        PSSpecifier *gSize = [PSSpecifier preferenceSpecifierNamed:@"模块尺寸"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gSize setProperty:@"控制中心里「播放控制(自绘)」模块的宽高，X=横向格数、Y=纵向格数，各 1~4 格（默认 4x2）。改完控制中心会自动重新排版，不用注销；内容会跟着新尺寸自适应。" forKey:@"footerText"];
        [specs addObject:gSize];
        PSSpecifier *npW = [PSSpecifier preferenceSpecifierNamed:@"宽度 X"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [npW setProperty:CCVKeyNPSizeW forKey:@"npKey"];
        [npW setProperty:@(7) forKey:@"npTag"];
        [npW setProperty:@1 forKey:@"npMin"];
        [npW setProperty:@4 forKey:@"npMax"];
        [npW setProperty:@4 forKey:@"npDefault"];
        [npW setProperty:@"%.0f" forKey:@"npFmt"];
        [npW setProperty:[CCVSliderRowCell class] forKey:@"cellClass"];
        [specs addObject:npW];
        PSSpecifier *npH = [PSSpecifier preferenceSpecifierNamed:@"高度 Y"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [npH setProperty:CCVKeyNPSizeH forKey:@"npKey"];
        [npH setProperty:@(8) forKey:@"npTag"];
        [npH setProperty:@1 forKey:@"npMin"];
        [npH setProperty:@4 forKey:@"npMax"];
        [npH setProperty:@2 forKey:@"npDefault"];
        [npH setProperty:@"%.0f" forKey:@"npFmt"];
        [npH setProperty:[CCVSliderRowCell class] forKey:@"cellClass"];
        [specs addObject:npH];

        // 控件显示
        PSSpecifier *gShow = [PSSpecifier preferenceSpecifierNamed:@"控件显示"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gShow setProperty:@"控制播放控制模块上各控件的显示。隐藏后视频背景仍然显示。" forKey:@"footerText"];
        [specs addObject:gShow];
        // v0.1.75: "进度时间"移到下面"时间进度条"分组，tag 保持 2 与 npSwitchChanged 映射一致
        NSArray<NSString *> *names = @[@"歌名标题", @"播放/切歌按钮", @"音量条", @"专辑封面", @"输出设备按钮"];
        NSArray<NSString *> *keys = @[@"NPShowHeader", @"NPShowTransport", @"NPShowVolume", @"NPShowArtwork", @"NPShowRoute"];
        NSArray *tags = @[@0, @1, @3, @4, @5];
        for (NSUInteger i = 0; i < names.count; i++) {
            PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:names[i]
                    target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
            [row setProperty:keys[i] forKey:@"npKey"];
            [row setProperty:tags[i] forKey:@"npTag"];
            [row setProperty:@YES forKey:@"npDefault"];
            [row setProperty:[CCVSwitchRowCell class] forKey:@"cellClass"];
            row.buttonAction = nil; // 行本身不可点，只有开关
            [specs addObject:row];
        }

        // 控件布局（v0.1.63：统一子页，一个页面调所有控件的大小/位置）
        PSSpecifier *gLayout = [PSSpecifier preferenceSpecifierNamed:@"控件布局"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gLayout setProperty:@"在一个页面统一调整所有控件的大小和位置，点击进入。" forKey:@"footerText"];
        [specs addObject:gLayout];
        PSSpecifier *layoutRow = [PSSpecifier preferenceSpecifierNamed:@"调整控件大小与位置"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [layoutRow setProperty:@YES forKey:@"isLayoutCtrl"];
        [layoutRow setProperty:[CCVRowCell class] forKey:@"cellClass"];
        layoutRow.buttonAction = @selector(openLayoutEditor:);
        [specs addObject:layoutRow];

        // 显隐行为
        PSSpecifier *gBeh = [PSSpecifier preferenceSpecifierNamed:@"显隐行为"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gBeh setProperty:@"跟播放显隐：有歌播放时控件一直显示；没歌播放时控件自动隐藏，点一下模块显示、再点立刻收起，点了不理会 3 秒后自动收起。\n始终显示：控件一直显示（上面开关关掉的控件仍不显示）。" forKey:@"footerText"];
        [specs addObject:gBeh];
        PSSpecifier *beh = [PSSpecifier preferenceSpecifierNamed:@"显隐行为"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [beh setProperty:[CCVBehaviorCell class] forKey:@"cellClass"];
        [specs addObject:beh];

        // 歌词显示
        PSSpecifier *gLy = [PSSpecifier preferenceSpecifierNamed:@"歌词显示"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gLy setProperty:@"在视频背景底部逐行显示当前播放歌曲的歌词，三行滚动高亮。默认自动识别：若音乐 App 在系统播放信息里推送歌词，会自动抓取并缓存，无需导入。若 App 不推送，才需要手动导入 .lrc（文件名含歌名，如\"歌名 - 歌手.lrc\"）。" forKey:@"footerText"];
        [specs addObject:gLy];
        PSSpecifier *ly = [PSSpecifier preferenceSpecifierNamed:@"开启歌词"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [ly setProperty:@"NPLyricsEnabled" forKey:@"npKey"];
        [ly setProperty:@(6) forKey:@"npTag"];
        [ly setProperty:@NO forKey:@"npDefault"];
        [ly setProperty:[CCVSwitchRowCell class] forKey:@"cellClass"];
        [specs addObject:ly];
        PSSpecifier *lySize = [PSSpecifier preferenceSpecifierNamed:@"歌词字号"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [lySize setProperty:@"NPLyricsFontSize" forKey:@"npKey"];
        [lySize setProperty:@(3) forKey:@"npTag"];
        [lySize setProperty:@9 forKey:@"npMin"];
        [lySize setProperty:@20 forKey:@"npMax"];
        [lySize setProperty:@13 forKey:@"npDefault"];
        [lySize setProperty:@"%.0f" forKey:@"npFmt"];
        [lySize setProperty:[CCVSliderRowCell class] forKey:@"cellClass"];
        [specs addObject:lySize];
        PSSpecifier *lyPos = [PSSpecifier preferenceSpecifierNamed:@"歌词位置"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [lyPos setProperty:@"NPLyricsOffset" forKey:@"npKey"];
        [lyPos setProperty:@(4) forKey:@"npTag"];
        [lyPos setProperty:@(-80) forKey:@"npMin"];
        [lyPos setProperty:@40 forKey:@"npMax"];
        [lyPos setProperty:@0 forKey:@"npDefault"];
        [lyPos setProperty:@"%.0f" forKey:@"npFmt"];
        [lyPos setProperty:[CCVSliderRowCell class] forKey:@"cellClass"];
        [specs addObject:lyPos];
        PSSpecifier *lyImport = [PSSpecifier preferenceSpecifierNamed:@"导入歌词文件（.lrc）"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [lyImport setProperty:@YES forKey:@"isLyricsImport"];
        [lyImport setProperty:[CCVRowCell class] forKey:@"cellClass"];
        lyImport.buttonAction = @selector(openLyricsImport:);
        [specs addObject:lyImport];

        // 时间进度条样式（v0.1.74）
        PSSpecifier *gTime = [PSSpecifier preferenceSpecifierNamed:@"时间进度条"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gTime setProperty:@"调整进度条的显示、长度、粗细和颜色。宽度=横向长度，高度=粗细；颜色即时生效。" forKey:@"footerText"];
        [specs addObject:gTime];
        // v0.1.75: "进度时间"开关从"控件显示"挪到这里（tag 保持 2）
        PSSpecifier *tsw = [PSSpecifier preferenceSpecifierNamed:@"进度时间"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [tsw setProperty:@"NPShowTime" forKey:@"npKey"];
        [tsw setProperty:@2 forKey:@"npTag"];
        [tsw setProperty:@YES forKey:@"npDefault"];
        [tsw setProperty:[CCVSwitchRowCell class] forKey:@"cellClass"];
        tsw.buttonAction = nil;
        [specs addObject:tsw];
        PSSpecifier *tw = [PSSpecifier preferenceSpecifierNamed:@"进度条长度"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [tw setProperty:@"NPTimeWidth" forKey:@"npKey"];
        [tw setProperty:@(5) forKey:@"npTag"];
        [tw setProperty:@40 forKey:@"npMin"];
        [tw setProperty:@170 forKey:@"npMax"];
        [tw setProperty:@111.7 forKey:@"npDefault"];
        [tw setProperty:@"%.0f" forKey:@"npFmt"];
        [tw setProperty:[CCVSliderRowCell class] forKey:@"cellClass"];
        [specs addObject:tw];
        PSSpecifier *th = [PSSpecifier preferenceSpecifierNamed:@"进度条粗细"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [th setProperty:@"NPTimeHeight" forKey:@"npKey"];
        [th setProperty:@(6) forKey:@"npTag"];
        [th setProperty:@3 forKey:@"npMin"];
        [th setProperty:@20 forKey:@"npMax"];
        [th setProperty:@7 forKey:@"npDefault"];
        [th setProperty:@"%.0f" forKey:@"npFmt"];
        [th setProperty:[CCVSliderRowCell class] forKey:@"cellClass"];
        [specs addObject:th];
        // v0.1.76: 左侧固定文字 + 右侧圆形色块（顺序：背景色在前、填充色在后）
        PSSpecifier *rc = [PSSpecifier preferenceSpecifierNamed:@"进度条背景色"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [rc setProperty:@YES forKey:@"isTimeColor"];
        [rc setProperty:@"NPTimeRestColor" forKey:@"npKey"];
        [rc setProperty:[CCVColorRowCell class] forKey:@"cellClass"];
        rc.buttonAction = @selector(pickTimeColor:);
        [specs addObject:rc];
        PSSpecifier *pc = [PSSpecifier preferenceSpecifierNamed:@"进度条填充色"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [pc setProperty:@YES forKey:@"isTimeColor"];
        [pc setProperty:@"NPTimePlayColor" forKey:@"npKey"];
        [pc setProperty:[CCVColorRowCell class] forKey:@"cellClass"];
        pc.buttonAction = @selector(pickTimeColor:);
        [specs addObject:pc];

        _specifiers = specs;
    }
    return _specifiers;
}

// 开关统一回调（switch.tag 区分行）
- (void)npSwitchChanged:(UISwitch *)sw {
    NSArray<NSString *> *keys = @[@"NPShowHeader", @"NPShowTransport", @"NPShowTime",
                                  @"NPShowVolume", @"NPShowArtwork", @"NPShowRoute", @"NPLyricsEnabled"];
    if (sw.tag >= keys.count) return;
    [CCVPrefs() setBool:sw.isOn forKey:keys[sw.tag]];
    [CCVPrefs() synchronize];
    CCVLog(@"np-settings: %@ -> %@", keys[sw.tag], sw.isOn ? @"ON" : @"OFF");
    CCVPostDarwin(CCVDarwinSettingsChanged);
}

// 显隐行为分段回调
- (void)npBehaviorChanged:(UISegmentedControl *)seg {
    [CCVPrefs() setInteger:seg.selectedSegmentIndex forKey:@"NPControlsBehavior"];
    [CCVPrefs() synchronize];
    CCVLog(@"np-settings: NPControlsBehavior -> %ld", (long)seg.selectedSegmentIndex);
    CCVPostDarwin(CCVDarwinSettingsChanged);
}

// 歌词字号/位置滑杆回调（tag 3=字号 4=位置 5=进度条长度 6=进度条粗细；7=宽度 8=高度；0~2 属于布局编辑页）
- (void)npSliderChanged:(UISlider *)sl {
    NSString *key = nil;
    if (sl.tag == 3) key = @"NPLyricsFontSize";
    else if (sl.tag == 4) key = @"NPLyricsOffset";
    else if (sl.tag == 5) key = @"NPTimeWidth";
    else if (sl.tag == 6) key = @"NPTimeHeight";
    else if (sl.tag == 7) key = CCVKeyNPSizeW;
    else if (sl.tag == 8) key = CCVKeyNPSizeH;
    else return;
    NSInteger v = (NSInteger)lround(sl.value);
    if (sl.tag >= 7) {
        v = MIN(MAX(v, (NSInteger)1), (NSInteger)4);
        [CCVPrefs() setInteger:v forKey:key];
    } else {
        [CCVPrefs() setDouble:sl.value forKey:key];
    }
    [CCVPrefs() synchronize];
    CCVLog(@"np-settings: %@ -> %ld", key, (long)v);
    CCVPostDarwin(CCVDarwinSettingsChanged);
    if (sl.tag >= 7) CCVPostSizeChange(); // CCSupport 重新读取 dynamic size，控制中心即时改尺寸
}

// v0.1.75: 颜色名（支持 #RRGGBB / #RRGGBBAA，8 位带透明度）
static NSString *CVTimeColorName(NSString *hex) {
    if (![hex isKindOfClass:[NSString class]] || hex.length < 7) return @"系统默认";
    NSDictionary *m = @{@"#FFFFFF":@"白色", @"#FF3B30":@"红色", @"#FF9500":@"橙色", @"#FFCC00":@"黄色",
                        @"#34C759":@"绿色", @"#00C7BE":@"青色", @"#007AFF":@"蓝色", @"#5856D6":@"紫色",
                        @"#AF52DE":@"粉紫", @"#FF2D55":@"玫红", @"#8E8E93":@"灰色", @"#000000":@"黑色"};
    NSString *base = [[hex substringToIndex:7] uppercaseString];
    NSString *n = m[base];
    if (hex.length >= 9) {
        unsigned int a = 0;
        [[NSScanner scannerWithString:[hex substringFromIndex:7]] scanHexInt:&a];
        if (a < 255) return [NSString stringWithFormat:@"%@ · %d%%", n ?: @"自定义", (int)(a * 100 / 255)];
    }
    return n ?: [NSString stringWithFormat:@"自定义 %@", base];
}
static NSString *CVHexFromColor(UIColor *color) {
    if (!color) return nil;
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat w = 0;
        if (![color getWhite:&w alpha:&a]) return nil;
        r = g = b = w;
    }
    return [NSString stringWithFormat:@"#%02X%02X%02X%02X",
            (unsigned)(r * 255 + 0.5), (unsigned)(g * 255 + 0.5),
            (unsigned)(b * 255 + 0.5), (unsigned)(a * 255 + 0.5)];
}
static UIColor *CVColorFromHex(NSString *hex) {
    if (![hex isKindOfClass:[NSString class]] || hex.length < 7) return nil;
    unsigned int rgb = 0;
    if (![[NSScanner scannerWithString:[hex substringWithRange:NSMakeRange(1, 6)]] scanHexInt:&rgb]) return nil;
    CGFloat a = 1.0;
    if (hex.length >= 9) {
        unsigned int av = 0;
        if ([[NSScanner scannerWithString:[hex substringFromIndex:7]] scanHexInt:&av]) a = av / 255.0;
    }
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0 alpha:a];
}
- (NSString *)timeColorNameForKey:(NSString *)key {
    NSString *hex = [CCVPrefs() objectForKey:key];
    return [NSString stringWithFormat:@"%@：%@", [key isEqualToString:@"NPTimePlayColor"] ? @"已播放颜色" : @"未播放轨道颜色",
            [hex isKindOfClass:[NSString class]] ? CVTimeColorName(hex) : @"系统默认"];
}

// v0.1.75: 系统原生颜色选择器（网格/光谱/滑块 + 不透明度 + 预设色）。
// 运行时调用 UIColorPickerViewController，兼容老 SDK；delegate 用关联对象记住正在编辑的键。
- (void)pickTimeColor:(PSSpecifier *)spec {
    NSString *key = [spec propertyForKey:@"npKey"];
    if (!key.length) return;
    Class cls = NSClassFromString(@"UIColorPickerViewController");
    if (!cls) {
        CCVLog(@"np-settings: UIColorPickerViewController 不可用，忽略");
        return;
    }
    UIViewController *picker = [[cls alloc] init];
    picker.title = [key isEqualToString:@"NPTimePlayColor"] ? @"进度条填充色" : @"进度条背景色";
    UIColor *cur = CVColorFromHex([CCVPrefs() objectForKey:key]);
    if (cur) [picker setValue:cur forKey:@"selectedColor"];
    [picker setValue:@YES forKey:@"supportsAlpha"];
    [picker setValue:self forKey:@"delegate"];
    objc_setAssociatedObject(picker, &kCCVColorPickerKey, key, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [self presentViewController:(UIViewController *)picker animated:YES completion:nil];
}

// UIColorPickerViewControllerDelegate（运行时回调，老 SDK 无协议声明）
- (void)colorPickerViewControllerDidSelectColor:(id)controller {
    NSString *key = objc_getAssociatedObject(controller, &kCCVColorPickerKey);
    if (!key.length) return;
    UIColor *c = [controller valueForKey:@"selectedColor"];
    NSString *hex = CVHexFromColor(c);
    if (!hex) return;
    [CCVPrefs() setObject:hex forKey:key];
    [CCVPrefs() synchronize];
    CCVLog(@"np-settings: %@ -> %@", key, hex);
    CCVPostDarwin(CCVDarwinSettingsChanged);
}
- (void)colorPickerViewControllerDidFinish:(id)controller {
    _specifiers = nil;
    [self reloadSpecifiers];
}

// 控件布局统一页入口
- (void)openLayoutEditor:(PSSpecifier *)spec {
    static NSTimeInterval last = 0;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - last < 0.3) return;
    last = now;
    if ([self.navigationController.topViewController isKindOfClass:[CCVCtrlLayoutListController class]]) return;
    CCVCtrlLayoutListController *vc = [[CCVCtrlLayoutListController alloc] init];
    vc.title = @"控件布局";
    [self.navigationController pushViewController:vc animated:YES];
    CCVLog(@"np-settings: 进入控件布局统一页");
}

// 歌词文件导入（文档选择器，复制到 Lyrics 目录）
- (void)openLyricsImport:(PSSpecifier *)spec {
    static NSTimeInterval last = 0;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - last < 0.5) return;
    last = now;
    @try {
        UIDocumentPickerViewController *dp = [[UIDocumentPickerViewController alloc]
            initWithUTIs:@[@"public.data", @"public.plain-text", @"public.text"]
                  inMode:0];
        dp.delegate = self;
        dp.allowsMultipleSelection = YES;
        [self presentViewController:dp animated:YES completion:nil];
        CCVLog(@"np-settings: 打开歌词导入选择器");
    } @catch (NSException *e) {
        CCVLog(@"np-settings: 文档选择器创建失败 %@", e);
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSInteger ok = 0, fail = 0;
    for (NSURL *u in urls) {
        @try {
            NSString *name = u.lastPathComponent ?: @"";
            if (!name.length) continue;
            NSString *dst = [CCVLyricsDir stringByAppendingPathComponent:name];
            BOOL acc = [u startAccessingSecurityScopedResource];
            [fm removeItemAtPath:dst error:nil];
            NSError *err = nil;
            if ([fm copyItemAtPath:u.path toPath:dst error:&err]) ok++;
            else { fail++; CCVLog(@"np-settings: 歌词导入失败 %@ %@", name, err); }
            if (acc) [u stopAccessingSecurityScopedResource];
        } @catch (NSException *e) {
            fail++;
        }
    }
    CCVLog(@"np-settings: 歌词导入完成 成功%ld 失败%ld", (long)ok, (long)fail);
}

// 素材库入口（防抖 + 栈顶去重，与主页 openNowPlaying 同一套）
- (void)openLibrary:(PSSpecifier *)spec {
    static NSTimeInterval last = 0;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - last < 0.3) return;
    last = now;
    if ([self.navigationController.topViewController isKindOfClass:[CCVideoLibraryViewController class]]) return;
    CCVideoLibraryViewController *vc = [[CCVideoLibraryViewController alloc] init];
    vc.moduleIndex = 0;
    vc.nowPlaying = YES;
    [self.navigationController pushViewController:vc animated:YES];
    CCVLog(@"np-settings: 进入播放控制素材库");
}

@end
