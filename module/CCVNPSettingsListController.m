#import "CCVNPSettingsListController.h"
#import "CCVideoPrefs.h"
#import "CCVideoLibraryViewController.h"

// ---------- 开关行 cell：标题 + UISwitch ----------
// 跟 CCVDisplayModeCell/CCVRowCell 同一套做法：自己保存 specifier，不依赖基类复用刷新
@interface CCVSwitchRowCell : PSTableCell
@property (nonatomic, strong) UILabel *rowTitle;
@property (nonatomic, strong) UISwitch *toggle;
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
        _rowTitle.font = [UIFont systemFontOfSize:17];
        _rowTitle.textColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
            return t.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor whiteColor] : [UIColor colorWithWhite:0.1 alpha:1.0];
        }];
        _rowTitle.userInteractionEnabled = NO;
        [self.contentView addSubview:_rowTitle];

        _toggle = [[UISwitch alloc] init];
        _toggle.tag = [[specifier propertyForKey:@"npTag"] integerValue];
        NSString *key = [specifier propertyForKey:@"npKey"];
        id v = key.length ? [CCVPrefs() objectForKey:key] : nil;
        BOOL def = [[specifier propertyForKey:@"npDefault"] boolValue];
        _toggle.on = (v == nil) ? def : [v boolValue];
        if (specifier.target) {
            [_toggle addTarget:specifier.target action:@selector(npSwitchChanged:)
              forControlEvents:UIControlEventValueChanged];
        }
        [self.contentView addSubview:_toggle];
        _rowTitle.text = specifier.name ?: @"";
    }
    return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    _rowTitle.text = specifier.name ?: @"";
    NSString *key = [specifier propertyForKey:@"npKey"];
    id v = key.length ? [CCVPrefs() objectForKey:key] : nil;
    BOOL def = [[specifier propertyForKey:@"npDefault"] boolValue];
    _toggle.on = (v == nil) ? def : [v boolValue];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    _rowTitle.frame = CGRectMake(20, (h - 20) / 2, w - 90, 20);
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

// ---------- 主控制器 ----------
@implementation CCVNPSettingsListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"播放控制";
}

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specs = [NSMutableArray array];

        // 素材库入口（与模块 1~8 共用同一份素材）
        PSSpecifier *gLib = [PSSpecifier preferenceSpecifierNamed:@"素材库"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gLib setProperty:@"播放控制的背景视频与视频模块 1~8 共用同一份素材，只存一份。进入后可导入/删除视频，并在导航栏选择播放模式（固定/随机/顺序）。" forKey:@"footerText"];
        [specs addObject:gLib];
        PSSpecifier *lib = [PSSpecifier preferenceSpecifierNamed:@"素材库"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        lib.buttonAction = @selector(openLibrary:);
        [specs addObject:lib];

        // 控件显示
        PSSpecifier *gShow = [PSSpecifier preferenceSpecifierNamed:@"控件显示"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gShow setProperty:@"控制播放控制模块上各控件的显示。隐藏后视频背景仍然显示。" forKey:@"footerText"];
        [specs addObject:gShow];
        NSArray<NSString *> *names = @[@"歌名标题", @"播放/切歌按钮", @"进度时间", @"音量条", @"专辑封面"];
        NSArray<NSString *> *keys = @[@"NPShowHeader", @"NPShowTransport", @"NPShowTime", @"NPShowVolume", @"NPShowArtwork"];
        for (NSUInteger i = 0; i < names.count; i++) {
            PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:names[i]
                    target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
            [row setProperty:keys[i] forKey:@"npKey"];
            [row setProperty:@(i) forKey:@"npTag"];
            [row setProperty:@YES forKey:@"npDefault"];
            [row setProperty:[CCVSwitchRowCell class] forKey:@"cellClass"];
            row.buttonAction = nil; // 行本身不可点，只有开关
            [specs addObject:row];
        }

        // 显隐行为
        PSSpecifier *gBeh = [PSSpecifier preferenceSpecifierNamed:@"显隐行为"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gBeh setProperty:@"跟播放显隐：有歌在播时显示控件，暂停/停止后自动隐藏，点击模块可临时显示 3 秒。\n始终显示：不自动隐藏（隐藏了上面开关的控件仍然不显示）。" forKey:@"footerText"];
        [specs addObject:gBeh];
        PSSpecifier *beh = [PSSpecifier preferenceSpecifierNamed:@"显隐行为"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [beh setProperty:[CCVBehaviorCell class] forKey:@"cellClass"];
        [specs addObject:beh];

        // 歌词显示
        PSSpecifier *gLy = [PSSpecifier preferenceSpecifierNamed:@"歌词显示"
                target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [gLy setProperty:@"在视频背景上逐行显示当前播放歌曲的歌词。歌词文件导入与样式设置将在后续版本提供。" forKey:@"footerText"];
        [specs addObject:gLy];
        PSSpecifier *ly = [PSSpecifier preferenceSpecifierNamed:@"开启歌词"
                target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
        [ly setProperty:@"NPLyricsEnabled" forKey:@"npKey"];
        [ly setProperty:@(5) forKey:@"npTag"];
        [ly setProperty:@NO forKey:@"npDefault"];
        [ly setProperty:[CCVSwitchRowCell class] forKey:@"cellClass"];
        [specs addObject:ly];

        _specifiers = specs;
    }
    return _specifiers;
}

// 开关统一回调（switch.tag 区分行）
- (void)npSwitchChanged:(UISwitch *)sw {
    NSArray<NSString *> *keys = @[@"NPShowHeader", @"NPShowTransport", @"NPShowTime",
                                  @"NPShowVolume", @"NPShowArtwork", @"NPLyricsEnabled"];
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
