#import "CCVideoLibraryViewController.h"
#import "CCVideoPrefs.h"
#import <objc/runtime.h>

// 素材库 UI 完整照搬 lddgifbg 1.9.x 的 LDDMaterialPickerController：
// 双行导航标题 / 3 列零间距网格 / tag 911 白色卡片 / 编辑态 CABasicAnimation 抖动 /
// 行内改名 / 红钮删除 / 圆形选中点。数据层换成 CCVideo 的单个视频文件。

static NSString * const CCVCellID = @"m";
static const char kCCVDelKey = 0;
static const char kCCVNameKey = 0;

@interface CCVideoLibraryViewController () <UICollectionViewDataSource, UICollectionViewDelegate,
    UICollectionViewDelegateFlowLayout, PHPickerViewControllerDelegate, UITextFieldDelegate>
{
    UICollectionView *_cv;
    NSArray<NSString *> *_videos;
    BOOL _editMode;
    UILongPressGestureRecognizer *_editLP;
    UITextField *_activeField;
    NSString *_activeName;
    UICollectionViewCell *_activeCell;
    UILabel *_activeLabel;
    NSIndexPath *_activeIp;
    CGFloat _preKbdOY;
    UIControl *_modeMenu; // 播放模式自定义下拉浮层（含遮罩）
    UISlider *_sizeX, *_sizeY;   // 素材库头部模块尺寸滑杆（X=宽 Y=高，1~4）
    UILabel *_sizeXVal, *_sizeYVal;
    UIView *_ticksX, *_ticksY;   // 挡位刻度容器（滑块所在挡位的刻度隐藏）
    NSInteger _lastTickX, _lastTickY; // 挡位触感反馈去重
}
@end

@implementation CCVideoLibraryViewController

// ---------- 双行导航标题（上行"素材库 (N)"，下行用法小字） ----------
- (void)buildBarTitleView {
    UIView *tv = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 280, 38)];
    UILabel *l1 = [[UILabel alloc] initWithFrame:CGRectMake(0, 1, 280, 19)];
    [l1 setTag:990];
    [l1 setText:[self curBarTitle]];
    [l1 setTextAlignment:NSTextAlignmentCenter];
    [l1 setFont:[UIFont systemFontOfSize:16.0]];
    [l1 setTextColor:[UIColor colorWithWhite:0.0 alpha:1.0]];
    [tv addSubview:l1];
    UILabel *l2 = [[UILabel alloc] initWithFrame:CGRectMake(0, 21, 280, 13)];
    [l2 setText:@"长按进入编辑状态 支持改名/删除"];
    [l2 setTextAlignment:NSTextAlignmentCenter];
    [l2 setFont:[UIFont systemFontOfSize:10.0]];
    [l2 setTextColor:[UIColor colorWithWhite:0.45 alpha:1.0]];
    [tv addSubview:l2];
    [[self navigationItem] setTitleView:tv];
}

- (void)setBarTitle:(NSString *)t {
    UIView *tv = [[self navigationItem] titleView];
    if (tv) {
        UILabel *l = (UILabel *)[tv viewWithTag:990];
        if (l) { [l setText:t]; return; }
    }
    [self setTitle:t];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    CCVLog(@"Library viewDidLoad v0.1.30；模块%lu 当前模式%ld 随机列表%lu 顺序列表%lu",
           (unsigned long)[self prefIndex], (long)CCVPlayModeForModule([self prefIndex]),
           (unsigned long)[CCVSelectedListForModule([self prefIndex], 1) count],
           (unsigned long)[CCVSelectedListForModule([self prefIndex], 2) count]);
    [self buildBarTitleView];
    [self.navigationItem setLeftBarButtonItem:[[UIBarButtonItem alloc] initWithTitle:@"关闭"
        style:UIBarButtonItemStylePlain target:self action:@selector(closeTapped)]];
    [self setupRightButtons];
    [self.view setBackgroundColor:[UIColor colorWithWhite:0.94 alpha:1.0]];

    UICollectionViewFlowLayout *flow = [[UICollectionViewFlowLayout alloc] init];
    [flow setMinimumInteritemSpacing:0];
    [flow setMinimumLineSpacing:0];
    [flow setSectionInset:UIEdgeInsetsMake(14, 16, 70, 16)];
    CGFloat iw = ([UIScreen mainScreen].bounds.size.width - 32.0) / 3.0;
    [flow setItemSize:CGSizeMake(iw, (iw - 12.0) + 56.0)];
    // 模块尺寸控件放视频上方（collection header，随内容滚动）
    [flow setHeaderReferenceSize:CGSizeMake([UIScreen mainScreen].bounds.size.width, self.nowPlaying ? 0 : 114)];

    _cv = [[UICollectionView alloc] initWithFrame:[self.view bounds] collectionViewLayout:flow];
    [_cv setAutoresizingMask:UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight];
    [_cv setBackgroundColor:[UIColor clearColor]];
    [_cv setDataSource:self];
    [_cv setDelegate:self];
    [_cv registerClass:[UICollectionViewCell class] forCellWithReuseIdentifier:CCVCellID];
    // header 注册必须在 _cv 创建之后（对 nil 注册是空操作，出队时会抛异常闪退）
    [_cv registerClass:[UICollectionReusableView class] forSupplementaryViewOfKind:UICollectionElementKindSectionHeader withReuseIdentifier:@"sz"];
    _editLP = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressTapped:)];
    [_editLP setMinimumPressDuration:0.4];
    [_cv addGestureRecognizer:_editLP];
    [self.view addSubview:_cv];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(kbdWillShow:)
        name:UIKeyboardWillShowNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(kbdDidShow:)
        name:UIKeyboardDidShowNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(kbdWillHide:)
        name:UIKeyboardWillHideNotification object:nil];

    CCVEnsureDirs();
    [self reloadVideos];
}

// "模块尺寸"标题对齐顶部导航标题的实际中心（titleView 被左右按钮挤偏，不在屏幕正中）
- (void)alignSizeTitle {
    UILabel *st = (UILabel *)[_cv viewWithTag:801];
    UIView *nav = [[self navigationItem] titleView];
    if (!st || !nav || ![nav window] || ![st window]) return;
    UIView *host = [st superview];
    CGRect nr = [nav convertRect:nav.bounds toView:host];
    if (nr.size.width < 2.0) return;
    CGRect f = [st frame];
    CGFloat wantX = nr.origin.x + nr.size.width / 2.0 - f.size.width / 2.0;
    if (fabs(f.origin.x - wantX) > 0.5) {
        f.origin.x = wantX;
        [st setFrame:f];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 导航栏布局晚于首次视图布局，延迟重试确保拿到 titleView 最终位置
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self alignSizeTitle];
    });
}

// 布局完成后强制 3 列（任何宽度下 item 精确 = 行宽/3）
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!_cv) return;
    UICollectionViewFlowLayout *fl = (UICollectionViewFlowLayout *)[_cv collectionViewLayout];
    CGFloat want = ([_cv bounds].size.width - 32.0) / 3.0;
    if (want > 1.0 && fabs([fl itemSize].width - want) > 1.0) {
        [fl setItemSize:CGSizeMake(want, (want - 12.0) + 56.0)];
        [fl setMinimumInteritemSpacing:0];
        [fl setSectionInset:UIEdgeInsetsMake(14, 16, 70, 16)];
        [fl invalidateLayout];
    }
    CGSize hs = [fl headerReferenceSize];
    CGFloat hw = [_cv bounds].size.width;
    if (!self.nowPlaying && hw > 1.0 && fabs(hs.width - hw) > 1.0) {
        [fl setHeaderReferenceSize:CGSizeMake(hw, 114)];
        [fl invalidateLayout];
    }
    [self alignSizeTitle];
}

// ---------- 素材库头部：模块尺寸（X/Y 滑杆，与设置页同一套键） ----------
// ---------- 播放控制素材库（nowPlaying=YES）上下文 ----------
// 键：用模块索引 9（模块只有 1~8，不冲突），复用整套播放模式/选中列表接口
// 目录：/var/mobile/Library/CCVideo/{NPVideo,NPThumb}，与普通模块素材分开
- (NSUInteger)prefIndex {
    return self.nowPlaying ? 9 : [self index];
}
- (NSString *)curVideoDir {
    return self.nowPlaying ? CCVNPVideoDir : CCVVideoDir;
}
- (NSString *)curThumbDir {
    return self.nowPlaying ? CCVNPThumbDir : CCVThumbDir;
}
- (NSArray<NSString *> *)curVideoNames {
    return self.nowPlaying ? CCVVideoFileNamesInDir([self curVideoDir]) : CCVVideoFileNames();
}
- (NSString *)videoPathFor:(NSString *)name {
    return [[self curVideoDir] stringByAppendingPathComponent:name];
}
- (NSString *)thumbPathFor:(NSString *)name {
    return [[[self curThumbDir] stringByAppendingPathComponent:name.stringByDeletingPathExtension] stringByAppendingPathExtension:@"png"];
}
- (NSString *)curBarTitle {
    return self.nowPlaying ? @"播放控制" : [NSString stringWithFormat:@"视频模块%lu", (unsigned long)[self index]];
}

- (NSInteger)sizeValueForKey:(NSString *)key {
    NSInteger v = [CCVPrefs() integerForKey:key];
    if (v <= 0) v = 2;
    return MIN(MAX(v, (NSInteger)1), (NSInteger)4);
}

- (UISlider *)sizeSliderWithTag:(NSInteger)tag frame:(CGRect)f {
    UISlider *s = [[UISlider alloc] initWithFrame:f];
    [s setMinimumValue:1.0];
    [s setMaximumValue:4.0];
    [s setContinuous:YES]; // 拖动过程实时吸附挡位（与设置页分段滑杆一致）
    [s setTag:tag];
    // 与设置页分段滑杆同款：整条浅灰轨道 + 白色大圆滑块
    [s setMinimumTrackTintColor:[UIColor colorWithWhite:0.76 alpha:1.0]];
    [s setMaximumTrackTintColor:[UIColor colorWithWhite:0.76 alpha:1.0]];
    [s addTarget:self action:@selector(sizeSliderChanged:) forControlEvents:UIControlEventValueChanged];
    return s;
}

// 4 个挡位刻度（叠在轨道正中的深灰小竖点，首尾两点精确压在轨道线的两端点上）
- (UIView *)sizeTicksForSlider:(UISlider *)s frame:(CGRect)f {
    UIView *v = [[UIView alloc] initWithFrame:f];
    [v setUserInteractionEnabled:NO];
    // 用系统返回的轨道真实区域定位（轨道线不是全宽，两端有 cap 内缩）
    CGRect tr = [s trackRectForBounds:[s bounds]];
    CGFloat tmin = tr.origin.x, tmax = tr.origin.x + tr.size.width;
    CGFloat cy = f.size.height / 2.0;
    for (NSInteger i = 0; i < 4; i++) {
        CGFloat cx = tmin + (tmax - tmin) * i / 3.0; // 首点中心=轨道左端点，尾点中心=轨道右端点
        UIView *d = [[UIView alloc] initWithFrame:CGRectMake(cx - 1.5, cy - 4.0, 3, 8)];
        [[d layer] setCornerRadius:1.25];
        [d setBackgroundColor:[UIColor colorWithWhite:0.62 alpha:1.0]];
        [d setTag:100 + (NSInteger)i]; // 100..103，用于隐藏滑块所在挡位的刻度
        [v addSubview:d];
    }
    return v;
}

// 隐藏滑块所在挡位的刻度（避免从白色圆滑块下露出来）
- (void)updateTicksHidden:(UIView *)tv forValue:(NSInteger)v {
    for (UIView *d in [tv subviews]) {
        if ([d tag] >= 100 && [d tag] <= 103) {
            [d setHidden:([d tag] == 100 + v - 1)];
        }
    }
}

- (UILabel *)sizeValLabelWithFrame:(CGRect)f {
    UILabel *l = [[UILabel alloc] initWithFrame:f];
    [l setFont:[UIFont systemFontOfSize:15.0]];
    [l setTextAlignment:NSTextAlignmentRight];
    [l setTextColor:[UIColor colorWithWhite:0.75 alpha:1.0]];
    return l;
}

- (void)sizeSliderChanged:(UISlider *)s {
    NSInteger v = (NSInteger)(s.value + 0.5);
    v = MIN(MAX(v, (NSInteger)1), (NSInteger)4);
    [s setValue:(float)v animated:NO]; // 吸附到整数挡位
    NSInteger *last = (s.tag == 1) ? &_lastTickX : &_lastTickY;
    if (*last != 0 && *last != v) { // 挡位变化触感（与系统分段滑杆一致）
        UISelectionFeedbackGenerator *g = [[UISelectionFeedbackGenerator alloc] init];
        [g selectionChanged];
    }
    *last = v;
    [self updateTicksHidden:(s.tag == 1 ? _ticksX : _ticksY) forValue:v];
    NSUInteger idx = [self index];
    NSString *key, *other;
    if (s.tag == 1) {
        key = CCVKeyForModule(CCVKeyPortraitW, idx);
        other = CCVKeyForModule(CCVKeyLandscapeW, idx);
        if (_sizeXVal) [_sizeXVal setText:[NSString stringWithFormat:@"%.2f", (double)v]];
    } else {
        key = CCVKeyForModule(CCVKeyPortraitH, idx);
        other = CCVKeyForModule(CCVKeyLandscapeH, idx);
        if (_sizeYVal) [_sizeYVal setText:[NSString stringWithFormat:@"%.2f", (double)v]];
    }
    [CCVPrefs() setInteger:v forKey:key];
    [CCVPrefs() setInteger:v forKey:other];
    [CCVPrefs() synchronize];
    CCVPostSizeChange();
    CCVLog(@"size: 模块%lu %@=%ld", (unsigned long)idx, s.tag == 1 ? @"X" : @"Y", (long)v);
}

- (UICollectionReusableView *)collectionView:(UICollectionView *)cv viewForSupplementaryElementOfKind:(NSString *)kind atIndexPath:(NSIndexPath *)ip {
    UICollectionReusableView *h = [cv dequeueReusableSupplementaryViewOfKind:kind withReuseIdentifier:@"sz" forIndexPath:ip];
    if (self.nowPlaying) {
        // 播放控制素材库：无模块尺寸卡片，空 header（高度 0）
        for (UIView *sub in [h subviews]) [sub removeFromSuperview];
        return h;
    }
    if (![h viewWithTag:800]) {
        [h setBackgroundColor:[UIColor clearColor]];
        // 组标题在白卡片外面，居中（与顶部导航标题对齐）
        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(0, 2, h.bounds.size.width, 22)];
        [title setTag:801];
        [title setTextAlignment:NSTextAlignmentCenter];
        [title setText:@"模块尺寸"];
        [title setFont:[UIFont boldSystemFontOfSize:15.0]];
        [title setTextColor:[UIColor colorWithWhite:0.25 alpha:1.0]];
        title.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [h addSubview:title];

        UIView *card = [[UIView alloc] initWithFrame:CGRectMake(16, 24, h.bounds.size.width - 32, 84)];
        [card setTag:800];
        [card setBackgroundColor:[UIColor whiteColor]];
        [[card layer] setCornerRadius:14.0];
        card.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [h addSubview:card];

        CGFloat sw = card.bounds.size.width - 104;
        UILabel *xl = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, 18, 28)];
        [xl setText:@"X"]; [xl setFont:[UIFont boldSystemFontOfSize:14]]; [xl setTextColor:[UIColor colorWithWhite:0.3 alpha:1.0]];
        [card addSubview:xl];
        _sizeX = [self sizeSliderWithTag:1 frame:CGRectMake(40, 10, sw, 31)];
        _sizeX.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:_sizeX];
        UIView *tx = [self sizeTicksForSlider:_sizeX frame:CGRectMake(40, 10, sw, 31)];
        tx.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:tx];
        _ticksX = tx;
        _sizeXVal = [self sizeValLabelWithFrame:CGRectMake(card.bounds.size.width - 56, 8, 44, 28)];
        _sizeXVal.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [card addSubview:_sizeXVal];

        UILabel *yl = [[UILabel alloc] initWithFrame:CGRectMake(14, 44, 18, 28)];
        [yl setText:@"Y"]; [yl setFont:[UIFont boldSystemFontOfSize:14]]; [yl setTextColor:[UIColor colorWithWhite:0.3 alpha:1.0]];
        [card addSubview:yl];
        _sizeY = [self sizeSliderWithTag:2 frame:CGRectMake(40, 46, sw, 31)];
        _sizeY.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:_sizeY];
        UIView *ty = [self sizeTicksForSlider:_sizeY frame:CGRectMake(40, 46, sw, 31)];
        ty.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:ty];
        _ticksY = ty;
        _sizeYVal = [self sizeValLabelWithFrame:CGRectMake(card.bounds.size.width - 56, 44, 44, 28)];
        _sizeYVal.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [card addSubview:_sizeYVal];
    }
    // 复用/旋转后按当前模块同步值
    NSUInteger idx = [self index];
    NSInteger x = [self sizeValueForKey:CCVKeyForModule(CCVKeyPortraitW, idx)];
    NSInteger y = [self sizeValueForKey:CCVKeyForModule(CCVKeyPortraitH, idx)];
    [_sizeX setValue:(float)x animated:NO];
    [_sizeY setValue:(float)y animated:NO];
    _lastTickX = x; _lastTickY = y;
    [self updateTicksHidden:_ticksX forValue:x];
    [self updateTicksHidden:_ticksY forValue:y];
    [_sizeXVal setText:[NSString stringWithFormat:@"%.2f", (double)x]];
    [_sizeYVal setText:[NSString stringWithFormat:@"%.2f", (double)y]];
    return h;
}

- (void)reloadVideos {
    _videos = [self curVideoNames];
    NSArray *raw = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[self curVideoDir] error:nil];
    CCVLog(@"library: reloadVideos 显示=%lu 目录原始=%lu (%@) nowPlaying=%d",
           (unsigned long)[_videos count], (unsigned long)[raw count], raw, self.nowPlaying ? 1 : 0);
    [self setBarTitle:[self curBarTitle]];
    [_cv reloadData];
}

// ---------- 顶栏 ----------
- (void)closeTapped {
    UINavigationController *nc = [self navigationController];
    if (nc && [[nc viewControllers] count] > 1) {
        [nc popViewControllerAnimated:YES];
    } else {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

// ---------- 长按进编辑态 + 抖动 ----------
- (void)longPressTapped:(id)lp {
    if ([lp state] != UIGestureRecognizerStateBegan) return;
    CGPoint p = [lp locationInView:_cv];
    NSIndexPath *ip = [_cv indexPathForItemAtPoint:p];
    if (!ip) return;
    [self enterEditing];
}

- (void)enterEditing {
    if (_editMode) return;
    _editMode = YES;
    [self setBarTitle:@"长按完成退出"];
    [self.navigationItem setRightBarButtonItems:@[[[UIBarButtonItem alloc] initWithTitle:@"完成"
        style:UIBarButtonItemStylePlain target:self action:@selector(exitEditing)]]];
    [_cv reloadData];
    [_editLP setEnabled:NO]; // 防长按抢占删除钮点击
    [self startJiggling];
}

- (void)exitEditing {
    if (!_editMode) return;
    if (_activeField) [_activeField resignFirstResponder];
    [self stopJiggling];
    _editMode = NO;
    [_editLP setEnabled:YES];
    [self setupRightButtons];
    [self setBarTitle:[self curBarTitle]];
    [_cv reloadData];
}

// 抖动动画挂在卡片(tag 911) layer 上，删除钮是卡片子视图 -> 随卡片一起抖
- (void)jiggleCard:(UIView *)card {
    CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"transform.rotation"];
    [anim setFromValue:[NSNumber numberWithDouble:-0.03]];
    [anim setToValue:[NSNumber numberWithDouble:0.03]];
    [anim setDuration:0.12];
    [anim setAutoreverses:YES];
    [anim setRepeatCount:100000];
    [[card layer] addAnimation:anim forKey:@"lddJiggle"];
}

- (void)startJiggling {
    for (UICollectionViewCell *c in [_cv visibleCells]) {
        UIView *card = [c viewWithTag:911];
        if (card) [self jiggleCard:card];
    }
}

- (void)stopJiggling {
    for (UICollectionViewCell *c in [_cv visibleCells]) {
        UIView *card = [c viewWithTag:911];
        if (card) [[card layer] removeAnimationForKey:@"lddJiggle"];
    }
}

// ---------- 数据 ----------
- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)[_videos count];
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    NSInteger row = [ip row];
    UICollectionViewCell *cell = [cv dequeueReusableCellWithReuseIdentifier:CCVCellID forIndexPath:ip];
    for (UIView *v in [[[cell contentView] subviews] copy]) [v removeFromSuperview];
    if (!_videos || row >= (NSInteger)[_videos count]) return cell;

    NSString *name = [_videos objectAtIndex:(NSUInteger)row];
    NSString *base = [name stringByDeletingPathExtension];
    double w = ([UIScreen mainScreen].bounds.size.width - 32.0) / 3.0;
    double cardW = w - 12.0;
    double imgH = cardW;

    // 白色圆角卡片（不裁切，让删除钮伸出右上角；图片圆角由 iv 自己裁切）
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(6, 0, cardW, imgH)];
    [card setBackgroundColor:[UIColor whiteColor]];
    [card setTag:911];
    [[card layer] setCornerRadius:14.0];

    UIImage *thumb = nil;
    NSString *thumbPath = [self thumbPathFor:name];
    if ([[NSFileManager defaultManager] fileExistsAtPath:thumbPath]) {
        thumb = [UIImage imageWithContentsOfFile:thumbPath];
    } else {
        [self generateThumbnailFor:name]; // 异步生成后 reload
    }
    UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, cardW, imgH)];
    [iv setImage:thumb];
    [iv setContentMode:UIViewContentModeScaleAspectFill];
    [iv setBackgroundColor:[UIColor colorWithWhite:0.85 alpha:1.0]];
    [[iv layer] setCornerRadius:14.0];
    [[iv layer] setMasksToBounds:YES];
    [card addSubview:iv];

    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(6, 6, 34, 16)];
    [badge setText:@"视频"];
    [badge setFont:[UIFont systemFontOfSize:9.0]];
    [badge setTextAlignment:NSTextAlignmentCenter];
    [badge setBackgroundColor:[UIColor colorWithWhite:0.0 alpha:0.55]];
    [badge setTextColor:[UIColor whiteColor]];
    [[badge layer] setCornerRadius:8.0];
    [[badge layer] setMasksToBounds:YES];
    [card addSubview:badge];

    // 左下角播放标志
    UIView *vb = [[UIView alloc] initWithFrame:CGRectMake(6, imgH - 30, 24, 24)];
    [vb setBackgroundColor:[UIColor colorWithWhite:0.0 alpha:0.45]];
    [[vb layer] setCornerRadius:12.0];
    [[vb layer] setMasksToBounds:YES];
    UILabel *pl = [[UILabel alloc] initWithFrame:CGRectMake(0, -1, 24, 24)];
    [pl setText:@"▶"];
    [pl setFont:[UIFont systemFontOfSize:11.0]];
    [pl setTextAlignment:NSTextAlignmentCenter];
    [pl setTextColor:[UIColor whiteColor]];
    [vb addSubview:pl];
    [card addSubview:vb];

    // 编辑态红色删除钮（随卡片抖动）
    if (_editMode) {
        UIButton *delv = [[UIButton alloc] initWithFrame:CGRectMake(cardW - 14, -12, 26, 26)];
        [delv setBackgroundColor:[UIColor redColor]];
        [[delv layer] setCornerRadius:13.0];
        [[delv layer] setMasksToBounds:YES];
        [delv setTitle:@"-" forState:UIControlStateNormal];
        [delv setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [delv.titleLabel setFont:[UIFont boldSystemFontOfSize:19.0]];
        [delv addTarget:self action:@selector(delBtnTapped:) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:delv];
        objc_setAssociatedObject(delv, &kCCVDelKey, name, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [[cell contentView] addSubview:card];

    // 名字胶囊
    UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(10, imgH + 7, cardW - 8, 22)];
    [pill setBackgroundColor:[UIColor colorWithWhite:0.62 alpha:0.85]];
    [[pill layer] setCornerRadius:11.0];
    [[pill layer] setMasksToBounds:YES];
    UILabel *plb = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, cardW - 8, 22)];
    [plb setText:base];
    [plb setFont:[UIFont systemFontOfSize:11.0]];
    [plb setTextAlignment:NSTextAlignmentCenter];
    [plb setTextColor:[UIColor whiteColor]];
    [plb setLineBreakMode:(NSLineBreakMode)5]; // NSLineBreakByTruncatingMiddle
    [plb setTag:922];
    [pill addSubview:plb];
    [[cell contentView] addSubview:pill];
    UITapGestureRecognizer *ng = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(nameTapped:)];
    [pill addGestureRecognizer:ng];
    objc_setAssociatedObject(ng, &kCCVNameKey, name, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // 选中圆点（编辑态隐藏）：固定模式=蓝点单选，随机/顺序=绿点多选（再点一次取消）
    if (!_editMode) {
        NSInteger mode = CCVPlayModeForModule([self prefIndex]);
        BOOL on = (mode == 0) ? [CCVSelectedVideoNameForModule([self prefIndex]) isEqualToString:name]
                              : CCVListContainsVideo(name, [self prefIndex], mode);
        UIColor *onColor = (mode == 0) ? [UIColor systemBlueColor] : [UIColor systemGreenColor];
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(6 + cardW / 2 - 9, imgH + 33, 18, 18)];
        [[dot layer] setCornerRadius:9.0];
        [[dot layer] setMasksToBounds:YES];
        [dot setBackgroundColor:on ? onColor : [UIColor colorWithWhite:0.80 alpha:1.0]];
        [[cell contentView] addSubview:dot];
    }

    // 编辑态创建即抖（不依赖 reloadData 后 visibleCells 时机）
    if (_editMode) [self jiggleCard:card];
    return cell;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip {
    if (_editMode) return;
    NSInteger row = [ip row];
    if (!_videos || row >= (NSInteger)[_videos count]) return;
    [self selectVideoNamed:[_videos objectAtIndex:(NSUInteger)row]];
}

- (NSUInteger)index {
    return self.moduleIndex == 0 ? 1 : self.moduleIndex;
}

- (void)selectVideoNamed:(NSString *)name {
    if (!name || _editMode) return;
    NSUInteger idx = [self prefIndex];
    NSInteger mode = CCVPlayModeForModule(idx);
    if (mode == 0) {
        // 固定：单选，覆盖旧值
        CCVSetSelectedVideo(name, idx);
    } else {
        // 随机/顺序：多选，加/删（按当前模式写入各自独立的列表）
        CCVToggleVideoInList(name, idx, mode);
    }
    CCVPostDarwin(CCVDarwinSettingsChanged);
    [_cv reloadData];
}

// ---------- 点名字：非编辑态=选中，编辑态=行内改名 ----------
- (void)nameTapped:(UITapGestureRecognizer *)g {
    NSString *name = objc_getAssociatedObject(g, &kCCVNameKey);
    if (!name) return;
    UIView *pill = [g view];
    UIView *contentV = [pill superview];
    UICollectionViewCell *cell = (UICollectionViewCell *)[contentV superview];
    if (!cell) return;
    if (!_editMode) { [self selectVideoNamed:name]; return; }
    [self beginRename:name inCell:cell atPill:pill];
}

- (void)beginRename:(NSString *)name inCell:(UICollectionViewCell *)cell atPill:(UIView *)pill {
    if (_activeField) [_activeField resignFirstResponder];
    UILabel *lab = (UILabel *)[pill viewWithTag:922];
    CGRect lf = [pill frame];
    if (lab) [lab setHidden:YES];
    _activeIp = [_cv indexPathForCell:cell];
    _preKbdOY = [_cv contentOffset].y;

    UITextField *tf = [[UITextField alloc] initWithFrame:lf];
    [tf setText:name];
    [tf setFont:[UIFont systemFontOfSize:11.0]];
    [tf setTextAlignment:NSTextAlignmentCenter];
    [tf setBorderStyle:UITextBorderStyleRoundedRect];
    [tf setReturnKeyType:UIReturnKeyDone];
    [tf setClearButtonMode:UITextFieldViewModeWhileEditing];
    [tf setAutocapitalizationType:UITextAutocapitalizationTypeNone];
    [tf setAutocorrectionType:UITextAutocorrectionTypeNo];
    [tf setDelegate:self];
    [tf setTag:955];
    [[cell contentView] addSubview:tf];
    _activeField = tf;
    _activeName = name;
    _activeCell = cell;
    _activeLabel = lab;
    [tf becomeFirstResponder];
}

// ---------- 键盘遮挡处理（照搬） ----------
- (CGFloat)kbdTargetOffsetForCell:(UIView *)cell kbH:(CGFloat)kbH {
    CGRect fr = [cell frame];
    CGRect cvb = [_cv bounds];
    UIEdgeInsets ins = [_cv contentInset];
    CGFloat want = fr.origin.y + fr.size.height + 46.0 - (cvb.size.height - kbH);
    CGFloat st = [_cv safeAreaInsets].top;
    if (want < -st) want = -st;
    CGFloat maxOff = [_cv contentSize].height + ins.bottom - cvb.size.height;
    if (maxOff < 0) maxOff = 0;
    if (want > maxOff) want = maxOff;
    return want;
}

- (CGFloat)clampOffsetY:(CGFloat)y {
    CGFloat minOff = -[_cv safeAreaInsets].top;
    CGFloat maxOff = [_cv contentSize].height - [_cv bounds].size.height;
    if (maxOff < minOff) maxOff = minOff;
    if (y < minOff) y = minOff;
    if (y > maxOff) y = maxOff;
    return y;
}

- (void)kbdWillShow:(NSNotification *)n {
    if (!_activeIp) return;
    CGFloat kbH = [[n.userInfo objectForKey:UIKeyboardFrameEndUserInfoKey] CGRectValue].size.height;
    if (kbH <= 0 || !_activeCell) return;
    UIEdgeInsets ins = [_cv contentInset];
    ins.bottom = kbH + 8.0;
    [_cv setContentInset:ins];
    CGPoint pt = [_cv contentOffset];
    pt.y = [self kbdTargetOffsetForCell:(UIView *)_activeCell kbH:kbH];
    [_cv setContentOffset:pt animated:YES];
}

- (void)kbdDidShow:(NSNotification *)n {
    if (!_activeIp) return;
    CGFloat kbH = [[n.userInfo objectForKey:UIKeyboardFrameEndUserInfoKey] CGRectValue].size.height;
    if (kbH <= 0 || !_activeCell) return;
    UIEdgeInsets ins = [_cv contentInset];
    ins.bottom = kbH + 8.0;
    [_cv setContentInset:ins];
    CGPoint pt = [_cv contentOffset];
    pt.y = [self kbdTargetOffsetForCell:(UIView *)_activeCell kbH:kbH];
    [_cv setContentOffset:pt animated:YES];
}

- (void)kbdWillHide:(NSNotification *)n {
    UIEdgeInsets ins = [_cv contentInset];
    ins.bottom = 0;
    [_cv setContentInset:ins];
    CGPoint rp = [_cv contentOffset];
    rp.y = [self clampOffsetY:_preKbdOY];
    [_cv setContentOffset:rp animated:NO];
}

- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    [tf resignFirstResponder];
    return YES;
}

- (void)textFieldDidEndEditing:(UITextField *)tf {
    if (tf != _activeField) return;
    NSString *old = _activeName;
    NSString *nn = [tf text];
    [tf removeFromSuperview];
    CGPoint rp = [_cv contentOffset];
    rp.y = [self clampOffsetY:_preKbdOY];
    [_cv setContentOffset:rp animated:YES];
    _activeField = nil;
    _activeName = nil;
    _activeCell = nil;
    _activeIp = nil;
    if (_activeLabel) { [_activeLabel setHidden:NO]; _activeLabel = nil; }
    if (old && nn && [nn length] > 0) [self doRename:old to:nn];
}

// ---------- 改名 / 删除 ----------
- (void)doRename:(NSString *)old to:(NSString *)newName {
    NSString *trimmed = [newName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    trimmed = [[trimmed componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@""];
    if (trimmed.length == 0) return;

    NSString *ext = [old pathExtension];
    NSString *newNameFull = [NSString stringWithFormat:@"%@.%@", trimmed, ext];
    if ([newNameFull isEqualToString:old]) return;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *src = [self videoPathFor:old];
    NSString *dst = [[self curVideoDir] stringByAppendingPathComponent:newNameFull];
    if ([fm fileExistsAtPath:dst]) { [self showAlert:@"已存在同名素材" title:@"改名失败"]; return; }
    if (![fm moveItemAtPath:src toPath:dst error:nil]) { [self showAlert:@"文件移动失败" title:@"改名失败"]; return; }

    NSString *oldThumb = [self thumbPathFor:old];
    NSString *newThumb = [self thumbPathFor:newNameFull];
    if ([fm fileExistsAtPath:oldThumb]) [fm moveItemAtPath:oldThumb toPath:newThumb error:nil];
    if ([CCVSelectedVideoNameForModule([self prefIndex]) isEqualToString:old]) {
        CCVSetSelectedVideo(newNameFull, [self prefIndex]);
        [CCVPrefs() synchronize];
        CCVPostDarwin(CCVDarwinSettingsChanged);
    }
    [self reloadVideos];
}

- (void)delBtnTapped:(UIButton *)btn {
    NSString *name = objc_getAssociatedObject(btn, &kCCVDelKey);
    if (name) [self confirmDelete:name];
}

- (void)confirmDelete:(NSString *)name {
    NSString *base = [name stringByDeletingPathExtension];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:base
        message:@"删除该视频素材？" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:[self videoPathFor:name] error:nil];
        [fm removeItemAtPath:[self thumbPathFor:name] error:nil];
        if ([CCVSelectedVideoNameForModule([self prefIndex]) isEqualToString:name]) {
            CCVSetSelectedVideo(@"", [self prefIndex]);
            [CCVPrefs() synchronize];
            CCVPostDarwin(CCVDarwinSettingsChanged);
        }
        [self reloadVideos];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showAlert:(NSString *)msg title:(NSString *)title {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// ---------- 播放模式：固定（单选蓝点）/ 随机、顺序（多选绿点） ----------
- (void)setupRightButtons {
    if (_editMode) {
        [self.navigationItem setRightBarButtonItems:@[[[UIBarButtonItem alloc] initWithTitle:@"完成"
            style:UIBarButtonItemStylePlain target:self action:@selector(exitEditing)]]];
        return;
    }
    UIBarButtonItem *importItem = [[UIBarButtonItem alloc] initWithTitle:@"导入"
        style:UIBarButtonItemStylePlain target:self action:@selector(importTapped)];
    NSInteger mode = CCVPlayModeForModule([self prefIndex]);
    NSString *label = @[@"固定▾", @"随机▾", @"顺序▾"][mode];
    UIBarButtonItem *modeItem = [[UIBarButtonItem alloc] initWithTitle:label
        style:UIBarButtonItemStylePlain target:self action:@selector(modeButtonTapped:)];
    // 右侧从左到右显示顺序 = 数组从后到前；让"导入"在最右，"模式"挨着它左边
    [self.navigationItem setRightBarButtonItems:@[importItem, modeItem]];
}

// 自定义下拉浮层：圆角毛玻璃卡片 + 三行选项 + 选中打勾，盖在内容上方（非系统弹窗）
- (void)dismissModeMenu {
    if (!_modeMenu) return;
    [UIView animateWithDuration:0.12 animations:^{ [_modeMenu setAlpha:0.0]; }
        completion:^(BOOL finished) { [_modeMenu removeFromSuperview]; }];
    _modeMenu = nil;
}

- (void)modeRowTapped:(UIButton *)btn {
    NSInteger mode = btn.tag;
    [self dismissModeMenu];
    [self setPlayMode:mode];
}

- (void)modeButtonTapped:(UIBarButtonItem *)sender {
    if (_modeMenu) { [self dismissModeMenu]; return; }

    UIView *anchor = nil;
    @try { // 拿到按钮视图用于定位浮层（KVC 私有只读，取不到就走右侧兜底）
        id barView = [sender valueForKey:@"view"];
        if ([barView isKindOfClass:[UIView class]]) anchor = barView;
    } @catch (NSException *e) { anchor = nil; }

    NSInteger cur = CCVPlayModeForModule([self prefIndex]);

    // 挂到 window：坐标系即屏幕，不会被导航栏裁剪，也不会被 self.view 的偏移顶到状态栏
    UIView *hostView = [self view].window ?: [self view];
    UIControl *mask = [[UIControl alloc] initWithFrame:[hostView bounds]];
    [mask setBackgroundColor:[UIColor clearColor]];
    [mask addTarget:self action:@selector(dismissModeMenu) forControlEvents:UIControlEventTouchUpInside];

    CGFloat menuW = 112.0;
    CGFloat rowH  = 40.0;
    CGFloat menuH = rowH * 3;
    // 锚在"模式"按钮正下方、右边缘与按钮对齐；拿不到按钮就落在导航栏下方右侧
    CGFloat menuX = CGRectGetWidth([mask bounds]) - menuW - 12.0;
    CGFloat menuY = 104.0;
    if (anchor) {
        CGRect ar = [anchor convertRect:[anchor bounds] toView:hostView];
        if (ar.size.width > 0) {
            menuX = MIN(MAX(CGRectGetMaxX(ar) - menuW, 8.0), CGRectGetWidth([mask bounds]) - menuW - 8.0);
            menuY = CGRectGetMaxY(ar) + 8.0;
        }
    }
    CCVLog(@"modeMenu: 弹出 x=%.0f y=%.0f w=%.0f h=%.0f anchor=%@ host=%@",
           (double)menuX, (double)menuY, (double)menuW, (double)menuH,
           anchor ? @"有" : @"无", [self view].window ? @"window" : @"view");
    UIView *menu = [[UIView alloc] initWithFrame:CGRectMake(menuX, menuY, menuW, menuH)];
    [menu setBackgroundColor:[UIColor clearColor]];
    [[menu layer] setCornerRadius:12.0];
    [[menu layer] setShadowColor:[[UIColor blackColor] CGColor]];
    [[menu layer] setShadowOpacity:0.20];
    [[menu layer] setShadowRadius:14.0];
    [[menu layer] setShadowOffset:CGSizeMake(0, 4)];
    // 真·毛玻璃背景（先加，行按钮后加盖在其上）；圆角自裁，menu 本身不裁以免阴影被切
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    [blur setFrame:[menu bounds]];
    [[blur layer] setCornerRadius:12.0];
    [[blur layer] setMasksToBounds:YES];
    [blur setUserInteractionEnabled:NO];
    [menu addSubview:blur];

    // 行顺序按图：固定/顺序/随机；tag 用真实 mode（0固定 1随机 2顺序），别直接用行号
    NSArray *titles = @[@"固定显示", @"顺序显示", @"随机显示"];
    NSArray *rowModes = @[@0, @2, @1];
    for (NSInteger i = 0; i < 3; i++) {
        NSInteger rowMode = [rowModes[i] integerValue];
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        [row setFrame:CGRectMake(0, i * rowH, menuW, rowH)];
        [row setTag:rowMode];
        [row setBackgroundColor:[UIColor clearColor]];
        if (rowMode == cur) {
            // 勾号拼在文字末尾（紧跟文字），不再固定在浮层最右留一大块空白
            NSString *checkSuffix = @"  ✓";
            NSMutableAttributedString *title = [[NSMutableAttributedString alloc] initWithString:
                [NSString stringWithFormat:@"%@%@", titles[i], checkSuffix]];
            NSUInteger textLen = [titles[i] length];
            [title addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:15.0]
                          range:NSMakeRange(0, textLen)];
            [title addAttribute:NSForegroundColorAttributeName value:[UIColor colorWithWhite:0.12 alpha:1.0]
                          range:NSMakeRange(0, textLen)];
            [title addAttribute:NSFontAttributeName value:[UIFont boldSystemFontOfSize:15.0]
                          range:NSMakeRange(textLen, [checkSuffix length])];
            [title addAttribute:NSForegroundColorAttributeName value:[UIColor systemBlueColor]
                          range:NSMakeRange(textLen, [checkSuffix length])];
            [row setAttributedTitle:title forState:UIControlStateNormal];
        } else {
            [row setTitle:titles[i] forState:UIControlStateNormal];
            [row setTitleColor:[UIColor colorWithWhite:0.12 alpha:1.0] forState:UIControlStateNormal];
            [[row titleLabel] setFont:[UIFont systemFontOfSize:15.0]];
        }
        [row setContentHorizontalAlignment:UIControlContentHorizontalAlignmentLeft];
        [row setTitleEdgeInsets:UIEdgeInsetsMake(0, 16, 0, 0)];
        [row addTarget:self action:@selector(modeRowTapped:) forControlEvents:UIControlEventTouchUpInside];
        [menu addSubview:row];

        if (i < 2) {
            UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(14, (i + 1) * rowH - 0.5, menuW - 28, 0.5)];
            [sep setBackgroundColor:[UIColor colorWithWhite:0.0 alpha:0.10]];
            [sep setUserInteractionEnabled:NO];
            [menu addSubview:sep];
        }
    }

    [mask addSubview:menu];
    [hostView addSubview:mask];
    _modeMenu = mask;
    [menu setTransform:CGAffineTransformMakeScale(0.88, 0.88)];
    [menu setAlpha:0.0];
    [UIView animateWithDuration:0.16 animations:^{
        [menu setTransform:CGAffineTransformIdentity];
        [menu setAlpha:1.0];
    }];
}

- (void)setPlayMode:(NSInteger)mode {
    NSUInteger idx = [self prefIndex];
    NSInteger old = CCVPlayModeForModule(idx);
    if (old == mode) return;
    CCVLog(@"playmode: 模块%lu %ld -> %ld", (unsigned long)idx, (long)old, (long)mode);
    CCVSetPlayMode(mode, idx);
    // 三种模式的选中数据各自独立存储：切换时不做任何迁移，
    // 否则顺序里选的素材会被带到随机（反之亦然）。各模式进去看到的是自己的选择。
    CCVPostDarwin(CCVDarwinSettingsChanged);
    [self setupRightButtons];
    [self reloadVideos];
}

// ---------- 导入（PHPicker，免相册权限） ----------
- (void)importTapped {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.filter = [PHPickerFilter videosFilter];
    config.selectionLimit = 0;
    // 关键：默认 automatic/compatible 模式会让系统对视频实时转码（大视频要几十秒）。
    // current 模式直接用相册里的原始表示（HEVC 等），AVPlayer 可直接播放，导入快得多。
    if (@available(iOS 14.0, *)) {
        config.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    }
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    [picker setDelegate:self];
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    CCVLog(@"import: picker 完成，选中 %lu 个", (unsigned long)[results count]);
    [picker dismissViewControllerAnimated:YES completion:nil];
    if ([results count] == 0) return;
    // 系统可能要十几秒转码/回源，先给用户一个明确反馈，别以为卡死
    // （导入完成后 reloadVideos 会把标题恢复成"视频模块N"）
    [self setBarTitle:@"正在导入…"];

    // 关键：相册视频加载可能耗时十几秒（iCloud 回源/大文件），这期间用户很可能已经
    // 返回设置页甚至切换模块，素材库 VC 被 pop 释放。若这里用 weakSelf，回调时 self
    // 已变 nil，[nil save...] 静默返回 NO —— 视频明明加载成功却"导入失败"。
    // 因此 block 内强持有 self 直到导入完成，确保保存逻辑一定执行。
    typeof(self) mySelf = self;
    __block int imported = 0;
    int pending = 0;
    dispatch_group_t group = dispatch_group_create();
    for (PHPickerResult *result in results) {
        NSItemProvider *provider = result.itemProvider;
        CCVLog(@"import: types=%@ suggested=%@", provider.registeredTypeIdentifiers, provider.suggestedName ?: @"nil");
        // 找可加载的视频类型：优先 public.movie，否则在注册类型里兜底找 movie/mpeg-4/quicktime
        NSString *type = nil;
        if ([provider hasItemConformingToTypeIdentifier:@"public.movie"]) {
            type = @"public.movie";
        } else {
            for (NSString *t in provider.registeredTypeIdentifiers) {
                if ([t containsString:@"movie"] || [t containsString:@"mpeg-4"] || [t containsString:@"quicktime"]) { type = t; break; }
            }
        }
        if (!type) { CCVLog(@"import: 跳过（无视频类型）"); continue; }
        dispatch_group_enter(group);
        pending++;
        NSDate *loadStart = [NSDate date];
        [provider loadFileRepresentationForTypeIdentifier:type
            completionHandler:^(NSURL *url, NSError *error) {
            CCVLog(@"import: load 回调耗时%.1fs url=%@ err=%@", -[loadStart timeIntervalSinceNow], url.path ?: @"nil", error);
            if (url && [mySelf saveImportedVideoFromURL:url suggestedName:provider.suggestedName]) {
                imported++;
                // 每个视频保存成功就立刻回主线程刷新，用户不用等所有视频都转码完才看到
                dispatch_async(dispatch_get_main_queue(), ^{ [mySelf reloadVideos]; });
            } else {
                CCVLog(@"import: 保存失败");
            }
            dispatch_group_leave(group);
        }];
    }
    if (pending == 0) {
        CCVLog(@"import: 没有可加载的视频类型");
        [self showAlert:@"没有可导入的视频" title:@"导入完成"];
        return;
    }
    __block BOOL done = NO;
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        done = YES;
        [mySelf reloadVideos];
        CCVLog(@"import: 完成 imported=%d", imported);
        // 页面已被关掉时只提示到日志，避免往已销毁页面 present 弹窗
        if (mySelf.view.window && mySelf.navigationController) {
            [mySelf showAlert:(imported > 0 ? [NSString stringWithFormat:@"已导入 %d 个视频到素材库", imported] : @"没有可导入的视频")
                        title:@"导入完成"];
        } else {
            CCVLog(@"import: 页面已关闭，跳过弹窗提示");
        }
    });
    // 兜底：个别视频（iCloud 未下载等）load 回调可能迟迟不来，30 秒后强制刷新界面
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!done) {
            CCVLog(@"import: 30s 超时兜底 reload");
            [mySelf reloadVideos];
        }
    });
}

- (BOOL)saveImportedVideoFromURL:(NSURL *)tmpURL suggestedName:(NSString *)suggestedName {
    NSFileManager *fm = [NSFileManager defaultManager];
    CCVEnsureDirs();
    NSString *ext = tmpURL.pathExtension.length ? tmpURL.pathExtension : @"mp4";
    NSString *base = suggestedName.length ? suggestedName : @"导入视频";
    NSCharacterSet *badChars = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    base = [[base componentsSeparatedByCharactersInSet:badChars] componentsJoinedByString:@""];

    NSString *dest = nil;
    for (int i = 0; i < 100; i++) {
        NSString *candidate = (i == 0) ? [NSString stringWithFormat:@"%@.%@", base, ext]
                                       : [NSString stringWithFormat:@"%@ (%d).%@", base, i, ext];
        if (![fm fileExistsAtPath:[[self curVideoDir] stringByAppendingPathComponent:candidate]]) {
            dest = [[self curVideoDir] stringByAppendingPathComponent:candidate];
            break;
        }
    }
    if (!dest) { CCVLog(@"import: 试了 100 个名字都重名，放弃"); return NO; }
    NSError *cpErr = nil;
    if (![fm copyItemAtPath:tmpURL.path toPath:dest error:&cpErr]) {
        CCVLog(@"import: 拷贝失败 %@ -> %@ err=%@", tmpURL.path, dest, cpErr);
        return NO;
    }
    CCVLog(@"import: 已保存到 %@", dest);

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:dest] options:nil];
    AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    [gen setAppliesPreferredTrackTransform:YES];
    [gen setMaximumSize:CGSizeMake(360, 360)];
    CGImageRef img = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(0.3, 600) actualTime:nil error:nil];
    if (img) {
        UIImage *thumb = [UIImage imageWithCGImage:img];
        CGImageRelease(img);
        [UIImagePNGRepresentation(thumb) writeToFile:[self thumbPathFor:dest.lastPathComponent] atomically:YES];
    }
    return YES;
}

- (void)generateThumbnailFor:(NSString *)name {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSString *path = [self videoPathFor:name];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        [gen setAppliesPreferredTrackTransform:YES];
        [gen setMaximumSize:CGSizeMake(360, 360)];
        CGImageRef img = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(0.3, 600) actualTime:nil error:nil];
        if (img) {
            UIImage *thumb = [UIImage imageWithCGImage:img];
            CGImageRelease(img);
            [UIImagePNGRepresentation(thumb) writeToFile:[self thumbPathFor:name] atomically:YES];
            dispatch_async(dispatch_get_main_queue(), ^{ [_cv reloadData]; });
        }
    });
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
