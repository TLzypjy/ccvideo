// 完全自绘的播放控制模块（v0.2.0）
// 设计目标：不碰系统 MRUNowPlayingView 的任何子控件，所有 UI 自己画、自己布局。
// 系统 layout 再怎么重排也影响不到这里，从根上消除“改了又被改回去”的卡顿和闪烁。
#import "CCVideoNPModule.h"
#import "CCVideoPrefs.h"
#import "CCVideoNPBridge.h"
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
    CCVNPSetSelfDrawnActive(YES);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)self,
                                    npSettingsCallback,
                                    (__bridge CFStringRef)CCVDarwinSettingsChanged,
                                    NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    _uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self selector:@selector(tickUI) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_uiTimer forMode:UITrackingRunLoopMode];
    _mediaTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(pollMedia) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_mediaTimer forMode:UITrackingRunLoopMode];

    [self loadVideoBackground];
    [self pollMedia];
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
    CCVNPSetSelfDrawnActive(NO);
    [_uiTimer invalidate];
    [_mediaTimer invalidate];
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self);
    if (_videoPlayer) [_videoPlayer pause];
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

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = CGRectGetWidth(self.view.bounds), h = CGRectGetHeight(self.view.bounds);
    if (w < 10 || h < 10) return;
    _videoContainer.frame = self.view.bounds;
    _blur.frame = self.view.bounds;
    if (_videoLayer) _videoLayer.frame = _videoContainer.bounds;

    CGFloat inset = 8;
    _titleLabel.frame = CGRectMake(inset, 4, w - 2 * inset, 16);

    CGFloat lyricTop = 22 + _cfgLyricY;
    CGFloat lyricH = MAX(28, h * 0.32);
    _lyricLabel.frame = CGRectMake(inset, lyricTop, w - 2 * inset, lyricH);

    CGFloat barW = MIN(MAX(20, _cfgTimeW), w - 2 * inset);
    CGFloat barH = MIN(MAX(1, _cfgTimeH), 10);
    CGFloat barY = MAX(lyricTop + lyricH, h - 40);
    _trackView.frame = CGRectMake((w - barW) / 2, barY, barW, barH);
    _fillView.frame = CGRectMake(0, 0, barW, barH);
    _thumbView.frame = CGRectMake((w - barW) / 2 - 2, barY - 1, 4, barH + 2);
    _progressHit.frame = CGRectMake(inset, barY - 9, w - 2 * inset, barH + 18);

    _elapsedLabel.frame = CGRectMake(inset, barY + barH + 2, 42, 13);
    _remainingLabel.frame = CGRectMake(w - inset - 42, barY + barH + 2, 42, 13);

    _prevButton.frame = CGRectMake(w / 2 - 46, h - 26, 28, 24);
    _playButton.frame = CGRectMake(w / 2 - 14, h - 28, 28, 26);
    _nextButton.frame = CGRectMake(w / 2 + 18, h - 26, 28, 24);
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

- (void)tickUI {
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
    NSString *prev = idx > 0 ? lines[idx - 1][1] : @"";
    NSString *cur = lines[idx][1];
    NSString *next = idx + 1 < (NSInteger)lines.count ? lines[idx + 1][1] : @"";
    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] init];
    [as appendAttributedString:[[NSAttributedString alloc]
        initWithString:[prev stringByAppendingString:@"\n"] attributes:dDim]];
    [as appendAttributedString:[[NSAttributedString alloc]
        initWithString:[cur stringByAppendingString:@"\n"] attributes:dHi]];
    [as appendAttributedString:[[NSAttributedString alloc]
        initWithString:next attributes:dDim]];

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

- (void)controlCenterWillPresent { [self startVideo]; }
- (void)controlCenterDidDismiss { [self pauseVideo]; }
- (void)willBecomeActive { [self startVideo]; }
- (void)willResignActive { [self pauseVideo]; }

#pragma mark - 协议

- (CGFloat)preferredExpandedContentHeight { return 0; }
- (CGFloat)preferredExpandedContentWidth { return 0; }
- (BOOL)providesOwnPlatter { return YES; } // 自己画毛玻璃底

@end
