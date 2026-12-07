// 完全自绘的播放控制模块（v0.2.0）
// 设计目标：不碰系统 MRUNowPlayingView 的任何子控件，所有 UI 自己画、自己布局。
// 系统 layout 再怎么重排也影响不到这里，从根上消除“改了又被改回去”的卡顿和闪烁。
#import "CCVideoNPModule.h"
#import "CCVideoPrefs.h"
#import <AVFoundation/AVFoundation.h>
#import <dlfcn.h>
#import <math.h>

#define NP_MODULE_INDEX 9

// MediaRemote 弱依赖：SB 进程里系统已经加载，这里只取函数指针。
static void (*npMRGetPlaying)(dispatch_queue_t, void (^)(BOOL)) = NULL;
static void (*npMRGetInfo)(dispatch_queue_t, void (^)(CFDictionaryRef)) = NULL;
static bool (*npMRSendCommand)(int, NSDictionary *) = NULL;
static void (*npMRSetElapsed)(double) = NULL;

static void npLoadMediaRemote(void) {
    if (npMRGetPlaying && npMRSendCommand) return;
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    if (!h) h = dlopen("MediaRemote", RTLD_LAZY);
    if (!h) return;
    if (!npMRGetPlaying)
        npMRGetPlaying = (void (*)(dispatch_queue_t, void (^)(BOOL)))dlsym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
    if (!npMRGetInfo)
        npMRGetInfo = (void (*)(dispatch_queue_t, void (^)(CFDictionaryRef)))dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
    if (!npMRSendCommand)
        npMRSendCommand = (bool (*)(int, NSDictionary *))dlsym(h, "MRMediaRemoteSendCommand");
    if (!npMRSetElapsed)
        npMRSetElapsed = (void (*)(double))dlsym(h, "MRMediaRemoteSetElapsedTime");
}

// 命令枚举（MediaRemote.h）：Play=0 Pause=1 TogglePlayPause=2 NextTrack=4 PreviousTrack=5
enum { kNPCommandTogglePlay = 2, kNPCommandNext = 4, kNPCommandPrevious = 5 };

static double npPrefDouble(NSString *key, double def) {
    id v = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                           (__bridge CFStringRef)CCVBundleID);
    return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : def;
}

static NSString *npPrefString(NSString *key, NSString *def) {
    id v = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                           (__bridge CFStringRef)CCVBundleID);
    return [v isKindOfClass:[NSString class]] ? v : def;
}

static UIColor *npColorFromHex(NSString *hex) {
    if (hex.length < 7 || [hex characterAtIndex:0] != '#') return nil;
    unsigned int rgb = 0;
    if (![[NSScanner scannerWithString:[hex substringWithRange:NSMakeRange(1, 6)]] scanHexInt:&rgb]) return nil;
    CGFloat a = 1.0;
    if (hex.length >= 9) {
        unsigned int av = 0;
        if ([[NSScanner scannerWithString:[hex substringFromIndex:7]] scanHexInt:&av]) a = av / 255.0;
    }
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:a];
}

// 与 v0.1.87 一致：artist 里混进的制作名单/版权声明/歌手名不是歌词。
static BOOL npIsNoiseLyricLine(NSString *line, NSString *title) {
    NSString *s = [line stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!s.length) return YES;
    static NSArray *keywords = nil;
    if (!keywords) {
        keywords = @[@"编曲", @"和声", @"混音", @"作词", @"作曲", @"制作人", @"监制",
                     @"录音", @"母带", @"出品", @"发行", @"原唱", @"演唱：", @"翻唱",
                     @"未经著作权人许可", @"不得翻唱", @"翻录", @"版权", @"此版本为",
                     @"OP：", @"SP："];
    }
    for (NSString *kw in keywords) {
        if ([s rangeOfString:kw].location != NSNotFound) return YES;
    }
    if ([s hasPrefix:@"（"] && [s hasSuffix:@"）"]) return YES;
    if (title.length) {
        NSArray *seps = @[@" — ", @" – ", @" - ", @"_"];
        for (NSString *sep in seps) {
            NSRange r = [title rangeOfString:sep options:NSBackwardsSearch];
            if (r.location != NSNotFound) {
                NSString *tail = [[title substringFromIndex:NSMaxRange(r)]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                if (tail.length && [tail isEqualToString:s]) return YES;
            }
        }
    }
    return NO;
}

static NSString *npSafeFileName(NSString *name) {
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\n\r"];
    NSString *s = [[name componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    return s.length > 80 ? [s substringToIndex:80] : s;
}

// 兜底 lrc（用户手动导入的歌词文件）
static NSArray *npParseLRCForTitle(NSString *title) {
    if (!title.length) return nil;
    NSString *path = [CCVLyricsDir stringByAppendingPathComponent:
                      [npSafeFileName(title) stringByAppendingPathExtension:@"lrc"]];
    NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!s.length) return nil;
    NSMutableArray *arr = [NSMutableArray array];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"\\[(\\d+):(\\d+)(?:[.:](\\d+))?\\]" options:0 error:nil];
    for (NSString *line in [s componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSArray *ms = [re matchesInString:line options:0 range:NSMakeRange(0, line.length)];
        if (!ms.count) continue;
        NSTextCheckingResult *last = ms.lastObject;
        NSString *text = [[line substringFromIndex:last.range.location + last.range.length]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!text.length) continue;
        for (NSTextCheckingResult *m in ms) {
            double t = [[line substringWithRange:[m rangeAtIndex:1]] doubleValue] * 60;
            t += [[line substringWithRange:[m rangeAtIndex:2]] doubleValue];
            if (m.numberOfRanges > 3 && [m rangeAtIndex:3].location != NSNotFound) {
                double v = [[line substringWithRange:[m rangeAtIndex:3]] doubleValue];
                while (v > 1) v /= 10;
                t += v;
            }
            [arr addObject:@[@(t), text]];
        }
    }
    [arr sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [a[0] compare:b[0]];
    }];
    return arr;
}

// 采集到的歌词落盘，下次同一首歌可直接命中（后台线程，不卡 UI）
static void npSaveAutoLyrics(NSString *title, NSArray *lines, NSString *artist, double artistTime) {
    if (!title.length) return;
    NSString *path = [CCVLyricsDir stringByAppendingPathComponent:
                      [npSafeFileName(title) stringByAppendingPathExtension:@"lrc"]];
    NSMutableString *lrc = [NSMutableString stringWithFormat:@"[ti:%@]\n", title];
    for (NSArray *pair in lines) {
        if (npIsNoiseLyricLine(pair[1], title)) continue;
        int mm = (int)([pair[0] doubleValue] / 60);
        double ss = [pair[0] doubleValue] - mm * 60;
        [lrc appendFormat:@"[%02d:%05.2f]%@\n", mm, ss, pair[1]];
    }
    if (!npIsNoiseLyricLine(artist, title)) {
        int mm = (int)(artistTime / 60);
        double ss = artistTime - mm * 60;
        [lrc appendFormat:@"[%02d:%05.2f]%@\n", mm, ss, artist ?: @""];
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:CCVLyricsDir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    [lrc writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void npSettingsCallback(CFNotificationCenterRef center, void *observer,
                               CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)name; (void)object; (void)userInfo;
    CCVideoNPContentView *vc = (__bridge CCVideoNPContentView *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{ [vc refreshConfig]; });
}

@interface CCVideoNPContentView ()
- (void)refreshConfig;
- (void)updateLyrics;
- (void)ccvStartWork;
- (void)ccvStopWork;
- (void)startVideo;
- (void)pauseVideo;
- (void)tickUIImpl;
@end

@implementation CCVideoNPContentView {
    UIView *_videoContainer;
    UIVisualEffectView *_blur;
    UILabel *_titleLabel;
    UILabel *_lyricLabel;
    UIView *_trackView;
    UIView *_fillView;
    UIView *_thumbView;
    UIView *_progressHit;
    UILabel *_elapsedLabel;
    UILabel *_remainingLabel;
    UIButton *_prevButton;
    UIButton *_playButton;
    UIButton *_nextButton;

    NSTimer *_uiTimer;
    NSTimer *_mediaTimer;
    BOOL _ccvActive;       // v0.2.3: CC 可见/活跃时才让定时器与视频跑，收起即全停
    BOOL _ccvEverOnWindow; // 曾上过窗才启用"离窗自停"兜底，避免初始未上窗误判

    BOOL _playing;
    NSString *_title;
    NSString *_artist;
    double _elapsed;
    double _duration;
    double _rate;
    NSTimeInterval _elapsedAt;

    NSString *_autoTitle;
    NSString *_autoArtist;
    double _autoArtistTime;
    NSInteger _autoChanges;
    NSMutableArray *_autoLines;
    NSInteger _lastLyricIdx;
    NSTimeInterval _lastSaveAt;

    BOOL _cfgLyricOn;
    BOOL _compactLyric; // 模块太矮时只显示当前一句歌词
    double _cfgLyricSize;
    double _cfgLyricY;
    double _cfgTimeW;
    double _cfgTimeH;
    UIColor *_cfgPlayColor;
    UIColor *_cfgRestColor;

    AVQueuePlayer *_videoPlayer;
    AVPlayerLooper *_videoLooper;
    AVPlayerLayer *_videoLayer;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    _title = @"";
    _artist = @"";
    _autoLines = [NSMutableArray array];
    _lastLyricIdx = -999;
    [self refreshConfig];

    _videoContainer = [[UIView alloc] initWithFrame:self.view.bounds];
    _videoContainer.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    _videoContainer.clipsToBounds = YES;
    [self.view addSubview:_videoContainer];

    _blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
    _blur.alpha = 0.45;
    _blur.userInteractionEnabled = NO;
    [self.view addSubview:_blur];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.font = [UIFont boldSystemFontOfSize:12];
    _titleLabel.textColor = [UIColor whiteColor];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.lineBreakMode = (NSLineBreakMode)5; // NSLineBreakByMiddleTruncation
    _titleLabel.text = @"正在播放";
    [self.view addSubview:_titleLabel];

    _lyricLabel = [[UILabel alloc] init];
    _lyricLabel.numberOfLines = 3;
    _lyricLabel.textAlignment = NSTextAlignmentCenter;
    _lyricLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.view addSubview:_lyricLabel];

    _trackView = [[UIView alloc] init];
    _trackView.layer.cornerRadius = 1.5;
    _trackView.clipsToBounds = YES;
    [self.view addSubview:_trackView];

    _fillView = [[UIView alloc] init];
    _fillView.backgroundColor = [UIColor whiteColor];
    [_trackView addSubview:_fillView];

    _thumbView = [[UIView alloc] init];
    _thumbView.backgroundColor = [UIColor whiteColor];
    _thumbView.layer.cornerRadius = 2;
    [self.view addSubview:_thumbView];

    _elapsedLabel = [[UILabel alloc] init];
    _elapsedLabel.font = [UIFont systemFontOfSize:9];
    _elapsedLabel.textColor = [UIColor colorWithWhite:0.8 alpha:1];
    _elapsedLabel.text = @"0:00";
    [self.view addSubview:_elapsedLabel];

    _remainingLabel = [[UILabel alloc] init];
    _remainingLabel.font = [UIFont systemFontOfSize:9];
    _remainingLabel.textColor = [UIColor colorWithWhite:0.8 alpha:1];
    _remainingLabel.textAlignment = NSTextAlignmentRight;
    _remainingLabel.text = @"-0:00";
    [self.view addSubview:_remainingLabel];

    _progressHit = [[UIView alloc] init];
    _progressHit.backgroundColor = [UIColor clearColor];
    [self.view addSubview:_progressHit];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleSeek:)];
    [_progressHit addGestureRecognizer:pan];

    _prevButton = [self makeButtonWithTitle:@"◀︎"];
    [_prevButton addTarget:self action:@selector(prevTapped) forControlEvents:UIControlEventTouchUpInside];
    _playButton = [self makeButtonWithTitle:@"▶"];
    [_playButton addTarget:self action:@selector(playTapped) forControlEvents:UIControlEventTouchUpInside];
    _nextButton = [self makeButtonWithTitle:@"▶︎"];
    [_nextButton addTarget:self action:@selector(nextTapped) forControlEvents:UIControlEventTouchUpInside];
    [self updatePlayButton];

    npLoadMediaRemote();
    // v0.2.2: 自绘模块是独立 bundle，不能直接调 CCVideo.bundle 的 CCVNPSetSelfDrawnActive
    // （符号不属于本二进制）。改走偏好键 + Darwin 通知，跨 bundle 让旧 MRU hook 停播。
    [CCVPrefs() setBool:YES forKey:@"NPSelfDrawnActive"];
    [CCVPrefs() synchronize];
    CCVPostDarwin(CCVDarwinSelfDrawnChanged);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)self,
                                    npSettingsCallback,
                                    (__bridge CFStringRef)CCVDarwinSettingsChanged,
                                    NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    [self loadVideoBackground];
    [self pollMedia];
    // v0.2.3: 默认拉起一次（兜底：万一 CC 生命周期钩子不转发，功能也不会全废）。
    // 之后由 controlCenterWillPresent/DidDismiss、willBecomeActive/ResignActive 接管启停。
    [self ccvStartWork];
    CCVLog(@"NP自绘: viewDidLoad 模块%d 歌词=%d 进度条=%.0fx%.0f", NP_MODULE_INDEX, _cfgLyricOn, _cfgTimeW, _cfgTimeH);
}

- (UIButton *)makeButtonWithTitle:(NSString *)title {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = [UIColor clearColor];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15];
    [b setTitle:title forState:UIControlStateNormal];
    [self.view addSubview:b];
    return b;
}

- (void)dealloc {
    [CCVPrefs() setBool:NO forKey:@"NPSelfDrawnActive"];
    [CCVPrefs() synchronize];
    CCVPostDarwin(CCVDarwinSelfDrawnChanged);
    // dealloc 里只做裸停机，不调 ccvStopWork（它会 CCVLog / 访问可能已清理的 self.view）
    if (_uiTimer) { [_uiTimer invalidate]; _uiTimer = nil; }
    if (_mediaTimer) { [_mediaTimer invalidate]; _mediaTimer = nil; }
    if (_videoPlayer) [_videoPlayer pause];
    _ccvActive = NO;
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self);
}

#pragma mark - v0.2.3 生命周期启停：CC 收起全停、展开全启（幂等）

- (void)ccvStartWork {
    if (_ccvActive) return;
    _ccvActive = YES;
    if (!_uiTimer) {
        _uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self selector:@selector(tickUI) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_uiTimer forMode:UITrackingRunLoopMode];
    }
    if (!_mediaTimer) {
        _mediaTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(pollMedia) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_mediaTimer forMode:UITrackingRunLoopMode];
    }
    [self startVideo];
    CCVLog(@"NP自绘: 激活(定时器+视频开)");
}

- (void)ccvStopWork {
    if (!_ccvActive && !_uiTimer && !_mediaTimer) return;
    _ccvActive = NO;
    if (_uiTimer) { [_uiTimer invalidate]; _uiTimer = nil; }
    if (_mediaTimer) { [_mediaTimer invalidate]; _mediaTimer = nil; }
    [self pauseVideo]; // 暂停保留末帧当静态背景，不走 release 避免重建开销
    CCVLog(@"NP自绘: 休眠(定时器+视频停)");
}

#pragma mark - 配置

- (void)refreshConfig {
    _cfgLyricOn = npPrefDouble(@"NPLyricsEnabled", 1) > 0.5;
    _cfgLyricSize = npPrefDouble(@"NPLyricsFontSize", 13);
    _cfgLyricY = npPrefDouble(@"NPLyricsOffset", 0);
    _cfgTimeW = npPrefDouble(@"NPTimeWidth", 111.7);
    _cfgTimeH = npPrefDouble(@"NPTimeHeight", 3);
    _cfgPlayColor = npColorFromHex(npPrefString(@"NPTimePlayColor", nil)) ?: [UIColor whiteColor];
    _cfgRestColor = npColorFromHex(npPrefString(@"NPTimeRestColor", nil)) ?:
        [UIColor colorWithWhite:1.0 alpha:0.28];
    _fillView.backgroundColor = _cfgPlayColor;
    _trackView.backgroundColor = _cfgRestColor;
    _thumbView.backgroundColor = _cfgPlayColor;
    [self.view setNeedsLayout];
}

// v0.2.1：模块尺寸 1~4 格可调，布局按实际 bounds 自适应（不写死 4x2）。
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = CGRectGetWidth(self.view.bounds), h = CGRectGetHeight(self.view.bounds);
    if (w < 10 || h < 10) return;
    _videoContainer.frame = self.view.bounds;
    _blur.frame = self.view.bounds;
    if (_videoLayer) _videoLayer.frame = _videoContainer.bounds;

    CGFloat inset = MIN(8, w * 0.06);
    // 标题：小模块按比例缩小，避免挤占歌词区
    CGFloat titleH = MIN(16, MAX(10, h * 0.18));
    _titleLabel.font = [UIFont boldSystemFontOfSize:MAX(9, titleH - 2)];
    _titleLabel.frame = CGRectMake(inset, 2, w - 2 * inset, titleH);

    // 按钮固定在底部，宽度按模块宽收缩
    CGFloat btnH = MIN(26, MAX(16, h * 0.24));
    CGFloat btnW = MIN(28, (w - 2 * inset) / 3);
    CGFloat gap = MIN(4, btnW * 0.15);
    CGFloat cx = w / 2;
    _prevButton.frame = CGRectMake(cx - 1.5 * btnW - gap, h - btnH - 2, btnW, btnH);
    _playButton.frame = CGRectMake(cx - 0.5 * btnW, h - btnH - 2, btnW, btnH);
    _nextButton.frame = CGRectMake(cx + 0.5 * btnW + gap, h - btnH - 2, btnW, btnH);

    // 时间数字：模块太矮时隐藏，给进度条/歌词让位
    BOOL showTimes = h >= 68;
    _elapsedLabel.hidden = !showTimes;
    _remainingLabel.hidden = !showTimes;
    CGFloat barH = MIN(MAX(1, _cfgTimeH), 10);
    CGFloat reserve = btnH + 2 + (showTimes ? 15 : 0);
    CGFloat barY = MAX(titleH + 4, h - reserve - barH - 2);
    CGFloat barW = MIN(MAX(20, _cfgTimeW), w - 2 * inset);
    _trackView.frame = CGRectMake((w - barW) / 2, barY, barW, barH);
    _fillView.frame = CGRectMake(0, 0, barW, barH);
    _thumbView.frame = CGRectMake((w - barW) / 2 - 2, barY - 1, 4, barH + 2);
    _progressHit.frame = CGRectMake(inset, barY - 9, w - 2 * inset, barH + 18);
    if (showTimes) {
        _elapsedLabel.font = [UIFont systemFontOfSize:9];
        _remainingLabel.font = [UIFont systemFontOfSize:9];
        _elapsedLabel.frame = CGRectMake(inset, barY + barH + 2, 42, 13);
        _remainingLabel.frame = CGRectMake(w - inset - 42, barY + barH + 2, 42, 13);
    }

    // 歌词区：标题底到进度条顶；三行放不下时退化为单行（只显示当前句）
    CGFloat lyricTop = MIN(MAX(titleH + 4 + _cfgLyricY, titleH + 2), barY - 12);
    CGFloat availH = barY - 4 - lyricTop;
    CGFloat lineH = _cfgLyricSize + 4;
    _compactLyric = (availH < 3 * lineH);
    if (_compactLyric) {
        CGFloat oneH = MIN(MAX(lineH, 14), availH);
        _lyricLabel.frame = CGRectMake(inset, lyricTop + (availH - oneH) / 2, w - 2 * inset, oneH);
    } else {
        _lyricLabel.frame = CGRectMake(inset, lyricTop, w - 2 * inset, availH);
    }
    _lyricLabel.numberOfLines = _compactLyric ? 1 : 3;
    _lyricLabel.hidden = (availH < 12);
    [self updateLyrics]; // 行数变化时立刻重排富文本
}

#pragma mark - 媒体状态

- (double)currentElapsed {
    double t = _elapsed;
    if (_playing && _rate > 0.1) {
        t += ([NSDate date].timeIntervalSince1970 - _elapsedAt) * _rate;
    }
    if (_duration > 0 && t > _duration) t = _duration;
    return MAX(0, t);
}

- (void)pollMedia {
    npLoadMediaRemote();
    if (!npMRGetPlaying) return;
    npMRGetPlaying(dispatch_get_main_queue(), ^(BOOL playing) {
        if (playing != _playing) {
            _playing = playing;
            [self updatePlayButton];
        }
    });
    if (!npMRGetInfo) return;
    npMRGetInfo(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
        NSDictionary *d = (__bridge NSDictionary *)info;
        if (![d isKindOfClass:[NSDictionary class]]) return;
        NSString *title = d[@"kMRMediaRemoteNowPlayingInfoTitle"] ?: @"";
        NSString *artist = d[@"kMRMediaRemoteNowPlayingInfoArtist"] ?: @"";
        double elapsed = [d[@"kMRMediaRemoteNowPlayingInfoElapsedTime"] doubleValue];
        double duration = [d[@"kMRMediaRemoteNowPlayingInfoDuration"] doubleValue];
        double rate = [d[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"] doubleValue];
        if (![title isEqualToString:_title]) {
            _title = [title copy];
            _artist = [artist copy];
            _titleLabel.text = title.length ? title : @"正在播放";
            CCVLog(@"NP自绘: 切歌 %@ / %@", _title, _artist);
        } else {
            _artist = [artist copy];
        }
        _elapsed = elapsed;
        _duration = duration;
        _rate = rate;
        _elapsedAt = [NSDate date].timeIntervalSince1970;
        [self feedAutoLyricWithTitle:title artist:artist elapsed:elapsed];
        [self updateLyrics];
    });
}

- (void)feedAutoLyricWithTitle:(NSString *)title artist:(NSString *)artist elapsed:(double)elapsed {
    if (!title.length) return;
    NSString *a = artist ?: @"";
    if (![title isEqualToString:_autoTitle]) {
        _autoTitle = [title copy];
        _autoArtist = [a copy];
        _autoArtistTime = elapsed;
        _autoChanges = 0;
        _autoLines = [NSMutableArray array];
        _lastLyricIdx = -999;
        return;
    }
    if ([a isEqualToString:_autoArtist]) return;
    _autoChanges++;
    if (_autoArtist.length && !npIsNoiseLyricLine(_autoArtist, _autoTitle)) {
        [_autoLines addObject:@[@(_autoArtistTime), _autoArtist]];
        while (_autoLines.count > 500) [_autoLines removeObjectAtIndex:0];
    }
    _autoArtist = [a copy];
    _autoArtistTime = elapsed;
    NSTimeInterval nowT = [NSDate date].timeIntervalSince1970;
    if (_autoChanges >= 2 && nowT - _lastSaveAt > 3.0) {
        _lastSaveAt = nowT;
        NSString *tc = [_autoTitle copy];
        NSString *ac = [_autoArtist copy];
        NSArray *lc = [_autoLines copy];
        double at = _autoArtistTime;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            npSaveAutoLyrics(tc, lc, ac, at);
        });
    }
}

#pragma mark - UI 刷新

- (void)updatePlayButton {
    UIImage *img = [UIImage systemImageNamed:_playing ? @"pause.fill" : @"play.fill"];
    if (img) [_playButton setImage:img forState:UIControlStateNormal];
    else [_playButton setTitle:_playing ? @"❚❚" : @"▶" forState:UIControlStateNormal];
}

// v0.2.3: 原 tickUI 实现改名为 tickUIImpl，外层 tickUI 负责离窗自停判定。
- (void)tickUIImpl {
    double t = [self currentElapsed];
    double ratio = (_duration > 0) ? MAX(0, MIN(1, t / _duration)) : 0;
    CGRect track = _trackView.frame;
    _fillView.frame = CGRectMake(0, 0, track.size.width * ratio, track.size.height);
    CGRect th = _thumbView.frame;
    th.origin.x = track.origin.x - 2 + track.size.width * ratio;
    _thumbView.frame = th;
    _elapsedLabel.text = [self formatTime:t];
    _remainingLabel.text = _duration > 0 ?
        [NSString stringWithFormat:@"-%@", [self formatTime:MAX(0, _duration - t)]] : @"-0:00";
    [self updateLyrics];
}

- (NSString *)formatTime:(double)t {
    int total = MAX(0, (int)t);
    return [NSString stringWithFormat:@"%d:%02d", total / 60, total % 60];
}

- (void)updateLyrics {
    if (!_cfgLyricOn || !_title.length) {
        if (_lyricLabel.attributedText.length) _lyricLabel.attributedText = nil;
        return;
    }
    NSArray *lines = nil;
    NSInteger idx = -1;
    if (_autoArtist.length) {
        NSMutableArray *live = [NSMutableArray array];
        for (NSArray *pair in _autoLines) {
            if (!npIsNoiseLyricLine(pair[1], _title)) [live addObject:pair];
        }
        if (!npIsNoiseLyricLine(_autoArtist, _title)) {
            [live addObject:@[@(_autoArtistTime), _autoArtist ?: @""]];
        }
        lines = live.count ? live : nil;
        idx = (NSInteger)lines.count - 1;
    } else {
        lines = npParseLRCForTitle(_title);
        double t = [self currentElapsed];
        for (NSUInteger i = 0; i < lines.count; i++) {
            if ([lines[i][0] doubleValue] <= t + 0.2) idx = (NSInteger)i;
            else break;
        }
    }
    if (!lines.count || idx < 0) {
        if (_lyricLabel.attributedText.length) _lyricLabel.attributedText = nil;
        return;
    }

    CGFloat fs = (CGFloat)_cfgLyricSize;
    UIFont *normalFont = [UIFont systemFontOfSize:fs];
    UIFont *hiFont = [UIFont boldSystemFontOfSize:fs + 1];
    UIColor *dim = [UIColor colorWithWhite:1.0 alpha:0.45];
    UIColor *hi = [UIColor colorWithRed:1.0 green:0.84 blue:0.20 alpha:1.0];
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    ps.lineSpacing = 2;
    NSDictionary *dDim = @{NSFontAttributeName: normalFont,
                           NSForegroundColorAttributeName: dim,
                           NSParagraphStyleAttributeName: ps};
    NSDictionary *dHi = @{NSFontAttributeName: hiFont,
                          NSForegroundColorAttributeName: hi,
                          NSParagraphStyleAttributeName: ps};
    NSString *cur = lines[idx][1];
    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] init];
    if (_compactLyric) {
        // 小模块只有一行位置：只显示当前句（金黄高亮），不再强塞三行被裁掉
        [as appendAttributedString:[[NSAttributedString alloc] initWithString:cur attributes:dHi]];
        if (_lyricLabel.numberOfLines != 1) _lyricLabel.numberOfLines = 1;
    } else {
        NSString *prev = idx > 0 ? lines[idx - 1][1] : @"";
        NSString *next = idx + 1 < (NSInteger)lines.count ? lines[idx + 1][1] : @"";
        [as appendAttributedString:[[NSAttributedString alloc]
            initWithString:[prev stringByAppendingString:@"\n"] attributes:dDim]];
        [as appendAttributedString:[[NSAttributedString alloc]
            initWithString:[cur stringByAppendingString:@"\n"] attributes:dHi]];
        [as appendAttributedString:[[NSAttributedString alloc]
            initWithString:next attributes:dDim]];
        if (_lyricLabel.numberOfLines != 3) _lyricLabel.numberOfLines = 3;
    }

    if (![_lyricLabel.attributedText isEqualToAttributedString:as]) {
        BOOL lineChanged = (_lastLyricIdx != -999 && _lastLyricIdx != idx);
        if (lineChanged) {
            CATransition *tr = [CATransition animation];
            tr.type = kCATransitionPush;
            tr.subtype = kCATransitionFromBottom;
            tr.duration = 0.25;
            tr.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [_lyricLabel.layer addAnimation:tr forKey:@"npLyricScroll"];
        }
        _lyricLabel.attributedText = as;
    }
    _lastLyricIdx = idx;
}

#pragma mark - 按钮与拖动

- (void)sendCommand:(int)cmd {
    npLoadMediaRemote();
    if (npMRSendCommand) npMRSendCommand(cmd, nil);
}

- (void)playTapped {
    _playing = !_playing;
    [self updatePlayButton];
    [self sendCommand:kNPCommandTogglePlay];
}

- (void)prevTapped { [self sendCommand:kNPCommandPrevious]; }
- (void)nextTapped { [self sendCommand:kNPCommandNext]; }

- (void)handleSeek:(UIPanGestureRecognizer *)g {
    if (_duration <= 0 || !npMRSetElapsed) return;
    CGPoint p = [g locationInView:_progressHit];
    double ratio = MAX(0, MIN(1, p.x / MAX(1, CGRectGetWidth(_progressHit.bounds))));
    double t = ratio * _duration;
    npMRSetElapsed(t);
    _elapsed = t;
    _elapsedAt = [NSDate date].timeIntervalSince1970;
}

#pragma mark - 视频背景（模块 9 偏好，单素材循环）

- (void)loadVideoBackground {
    @try {
        NSString *name = CCVSelectedVideoNameForModule(NP_MODULE_INDEX);
        if (!name.length) {
            NSInteger mode = CCVPlayModeForModule(NP_MODULE_INDEX);
            NSArray *list = CCVSelectedListForModule(NP_MODULE_INDEX, mode);
            name = list.firstObject;
        }
        if (!name.length) return;
        NSURL *url = [NSURL fileURLWithPath:CCVVideoPathForName(name)];
        AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
        _videoPlayer = [AVQueuePlayer queuePlayerWithItems:@[item]];
        _videoPlayer.actionAtItemEnd = AVPlayerActionAtItemEndNone;
        _videoPlayer.muted = YES;
        _videoPlayer.allowsExternalPlayback = NO;
        _videoLooper = [AVPlayerLooper playerLooperWithPlayer:_videoPlayer templateItem:item];
        _videoLayer = [AVPlayerLayer playerLayerWithPlayer:_videoPlayer];
        _videoLayer.videoGravity = CCVDisplayMode() == 1 ? AVLayerVideoGravityResizeAspect : AVLayerVideoGravityResizeAspectFill;
        _videoLayer.frame = _videoContainer.bounds;
        [_videoContainer.layer insertSublayer:_videoLayer atIndex:0];
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryAmbient
                                         withOptions:AVAudioSessionCategoryOptionMixWithOthers
                                               error:nil];
        [[AVAudioSession sharedInstance] setActive:NO error:nil];
        CCVLog(@"NP自绘: 视频背景已铺 %@", name);
    } @catch (NSException *e) {
        CCVLog(@"NP自绘: 视频背景失败 %@", e);
    }
}

- (void)startVideo {
    if (_videoPlayer && _videoPlayer.rate < 0.1) [_videoPlayer play];
}

- (void)pauseVideo {
    if (_videoPlayer) [_videoPlayer pause];
}

// v0.2.3: CC 协议钩子 + UIKit 视图生命周期双保险——任一路径都走同一套幂等启停。
- (void)controlCenterWillPresent { [self ccvStartWork]; }
- (void)controlCenterDidDismiss { [self ccvStopWork]; }
- (void)willBecomeActive { [self ccvStartWork]; }
- (void)willResignActive { [self ccvStopWork]; }

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self ccvStartWork];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self ccvStopWork];
}

// 最后兜底：即使所有钩子都没转发，定时器触发时若视图已离开窗口，立即自停。
- (void)tickUI {
    if (self.view.window) {
        _ccvEverOnWindow = YES;
    } else if (_ccvEverOnWindow) {
        [self ccvStopWork]; // 最后兜底：钩子没转发但视图已离窗
        return;
    }
    [self tickUIImpl];
}

#pragma mark - 协议

- (CGFloat)preferredExpandedContentHeight { return 0; }
- (CGFloat)preferredExpandedContentWidth { return 0; }
- (BOOL)providesOwnPlatter { return YES; } // 自己画毛玻璃底

@end
