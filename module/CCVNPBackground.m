// 播放控制模块视频背景（v0.1.52，bundle 内 SB 进程）：
// 视图结构实测（v0.1.51 探测）：
//   CCUIContentModuleContainerView
//     CCUIContentModuleBackgroundView（系统材质，alpha 0）
//     CCUIContentModuleContentContainerView
//       UIView
//         MTMaterialView（毛玻璃）
//         MRUNowPlayingView  ← 在它 layer 最底部插 AVPlayerLayer：
//                             视频盖住毛玻璃、歌名/播放控件浮在视频上
// 顶部紧凑条里的展开态（MRUNowPlayingCellContentView 356x108）也一并铺。
// 播放配置：模块索引 9 键（固定/随机/顺序 + 选中列表 + 断点），素材与模块 1~8 共用。
// 用户要求：不管播放中还是未播放，背景都常驻显示（模块视图挂窗就铺+播）。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import "CCVideoPrefs.h"
#import "CCVideoNPBridge.h"

#define NP_MODULE_INDEX 9 // 模块只有 1~8，9 不冲突（素材库 nowPlaying 同款）

// v0.2.0：自绘播放控制模块挂窗时，旧 MRU hook 完全让位，避免两套背景/两套轮询打架。
BOOL CCVSelfDrawnNPActive = NO;

static AVQueuePlayer *gNPPlayer = nil;
static AVPlayerLooper *gNPLooper = nil;
static NSHashTable *gNPViews = nil; // 已铺层的 MRUNowPlayingView（weak，不延长生命周期）
static NSHashTable *gNPStripViews = nil; // 紧凑条 MRUNowPlayingCellContentView（只做控件显隐）
static NSArray<NSString *> *gNPPlayNames = nil;
static BOOL gNPWantsPlaying = NO;  // 任一实例挂窗=YES，全部离窗=NO

void CCVNPSetSelfDrawnActive(BOOL active) {
    CCVSelfDrawnNPActive = active;
    if (active && gNPPlayer) {
        [gNPPlayer pause];
        gNPWantsPlaying = NO;
    }
}
static id gNPItemEndObserver = nil;
static id gNPFailObserver = nil;
static id gNPInterruptionObserver = nil;
static int gNPStallTicks = 0;              // 连续检测到的停滞秒数
static NSTimeInterval gNPLastRecoverAt = 0; // 上次自动恢复时刻（冷却）
static NSTimeInterval gNPLastAdvanceAt = 0; // 上次接播时刻（防重复）
static const char kNPLayerAddedKey;
static const char kNPLayerObjKey;
static const char kNPTapKey;
static const char kNPLyricKey;
static const char kNPLyricLastIdxKey; // v0.1.85: 上次歌词行索引，仅行切换时触发向上滚动动画

// ---------- v0.1.56 控件显隐/布局/歌词（配置缓存，轮询定时器每秒刷新） ----------
// 控件索引：0 歌名 / 1 播放键 / 2 进度 / 3 音量 / 4 封面 / 5 输出设备(AirPlay)按钮
static NSString * const npCtrlKeys[6] = {@"Header", @"Transport", @"Time", @"Volume", @"Artwork", @"Route"};
static NSString * const npShowKeys[6] = {@"NPShowHeader", @"NPShowTransport", @"NPShowTime",
                                         @"NPShowVolume", @"NPShowArtwork", @"NPShowRoute"};
static BOOL    cfgShow[6] = {YES, YES, YES, YES, YES, YES};
static double  cfgScale[6] = {1, 1, 1, 1, 1, 1};
static double  cfgX[6]     = {0, 0, 0, 0, 0, 0};
static double  cfgY[6]     = {0, 0, 0, 0, 0, 0};
static NSInteger cfgBehavior = 0;    // 0 跟播放显隐 / 1 始终显示
static BOOL    cfgLyricOn = NO;
static double  cfgLyricSize = 13;
static double  cfgLyricY = 0;
// v0.1.74: 时间进度条样式（宽度/高度/颜色）
static double  cfgTimeW = 111.7;   // 进度条宽度（像素，0=用系统默认）
static double  cfgTimeH = 7;       // 进度条高度/粗细
static NSString *cfgTimePlayColor = nil; // 已播放段颜色 hex（nil=系统默认）
static NSString *cfgTimeRestColor = nil; // 未播放轨道颜色 hex
static BOOL    gNPToggleShow = NO;    // v0.1.58: 没歌时点击临时显示控件
static NSTimeInterval gNPToggleShownAt = 0; // 点击显示的时刻（3 秒自动隐藏用，防旧定时器误伤）
static dispatch_source_t gNPPollTimer = nil;

// 媒体状态（MediaRemote 私有框架，dlsym 弱依赖，SB 进程里系统自己也在用）
static BOOL gNPPlaying = NO;
static NSString *gNPTitle = @"", *gNPArtist = @"";
static double gNPElapsed = 0, gNPRate = 0, gNPElapsedAt = 0;
static void (*npMRGetPlaying)(dispatch_queue_t, void (^)(BOOL)) = NULL;
static void (*npMRGetInfo)(dispatch_queue_t, void (^)(CFDictionaryRef)) = NULL;

// 歌词缓存
static NSString *gNPLyricPath = nil;
static NSArray *gNPLyricLines = nil; // @[ @[秒, 文本], ... ] 按时间升序

// v0.1.81: 自动识别歌词——部分音乐 App 把滚动歌词实时写进 MediaRemote 的 artist 字段
// （title 固定为歌名，artist 每 2~3 秒变成当前歌词行）。同一首歌内 artist 连续变化即判定为歌词流。
static NSString *gNPAutoTitle = nil;      // 当前采集对应的歌名（切歌时清空）
static NSString *gNPAutoArtist = nil;     // 上一个 artist 文本（歌词行）
static double  gNPAutoArtistTime = 0;     // 该行开始时刻（播放进度秒）
static NSInteger gNPAutoChanges = 0;      // 同歌内 artist 变化次数（>=2 判定滚动歌词）
static NSMutableArray *gNPAutoLines = nil; // @[ @[秒, 文本], ... ] 已采集的歌词行
static NSInteger gNPHiddenSysLyric = 0;   // v0.1.82: 已隐藏的系统原生歌词行数（诊断用）
// v0.1.85: 缓存已识别的系统原生歌词 label（weak），layout hook 里 O(1) 持续压制，
// 解决切歌/重建时系统把 hidden 改回 NO 导致那行歌词闪现的问题。
static NSHashTable *gNPSysLyricLabels = nil;

static NSString *npKey(NSString *base) { return CCVKeyForModule(base, NP_MODULE_INDEX); }

// 断点：与内容 VC 同键（索引 9）
static NSString *npResumeName(void) {
    id v = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)npKey(@"CCVResumeName"),
                                                           (__bridge CFStringRef)CCVBundleID);
    return [v isKindOfClass:[NSString class]] ? v : nil;
}
static double npResumeTime(void) {
    id v = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)npKey(@"CCVResumeTime"),
                                                           (__bridge CFStringRef)CCVBundleID);
    if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue];
    return 0;
}
static void npSaveResume(NSString *name, double t) {
    if (!name.length || !(t > 0.3) || !isfinite(t)) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)npKey(@"CCVResumeName"),
                             (__bridge CFTypeRef)name, (__bridge CFStringRef)CCVBundleID);
    CFPreferencesSetAppValue((__bridge CFStringRef)npKey(@"CCVResumeTime"),
                             (__bridge CFTypeRef)@(t), (__bridge CFStringRef)CCVBundleID);
    CFPreferencesAppSynchronize((__bridge CFStringRef)CCVBundleID);
    CCVLog(@"np-bg: 记录断点 %@ @%.1fs", name, t);
}

static AVLayerVideoGravity npGravity(void) {
    switch (CCVDisplayMode()) {
        case 2:  return AVLayerVideoGravityResize;
        case 1:  return AVLayerVideoGravityResizeAspect; // 完整适应：fit，毛玻璃透出补边
        default: return AVLayerVideoGravityResizeAspectFill;
    }
}

static void npUpdateGravity(void) {
    AVLayerVideoGravity g = npGravity();
    for (UIView *v in gNPViews) {
        AVPlayerLayer *l = objc_getAssociatedObject(v, &kNPLayerObjKey);
        if (![l isKindOfClass:[AVPlayerLayer class]]) continue;
        l.videoGravity = g;
        if (v.bounds.size.width > 0) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            l.frame = (CGRect){CGPointZero, v.bounds.size};
            [CATransaction commit];
        }
    }
}

// 播放列表（与内容 VC 同规则）
static NSArray<NSString *> *npCurrentVideoNames(void) {
    NSInteger mode = CCVPlayModeForModule(NP_MODULE_INDEX);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names;
    if (mode == 0) {
        NSString *n = CCVSelectedVideoNameForModule(NP_MODULE_INDEX);
        names = n.length ? @[n] : @[];
    } else {
        names = CCVSelectedListForModule(NP_MODULE_INDEX, mode);
        if (mode == 1) {
            NSMutableArray *shuffled = [names mutableCopy];
            for (NSInteger i = (NSInteger)shuffled.count - 1; i > 0; i--) {
                NSInteger j = arc4random_uniform((uint32_t)(i + 1));
                [shuffled exchangeObjectAtIndex:i withObjectAtIndex:j];
            }
            names = shuffled;
        }
    }
    NSMutableArray *valid = [NSMutableArray array];
    for (NSString *n in names) {
        if (n.length && [fm fileExistsAtPath:CCVVideoPathForName(n)]) [valid addObject:n];
    }
    return valid;
}

// item 是否已停在片尾（status 就绪且 currentTime ≥ duration-0.25s）——
// 停在片尾的 item 再 play 不会前进也不会触发接播通知，必须主动接下一条
static BOOL npItemAtEnd(AVPlayerItem *item) {
    if (!item || item.status != AVPlayerItemStatusReadyToPlay) return NO;
    double d = CMTimeGetSeconds(item.duration);
    if (!(d > 0) || !isfinite(d)) return NO;
    double t = CMTimeGetSeconds(item.currentTime);
    return isfinite(t) && t >= d - 0.25;
}

static void npPauseAndSave(void) {
    AVPlayerItem *cur = gNPPlayer.currentItem;
    if (cur && cur.status == AVPlayerItemStatusReadyToPlay) {
        if ([cur.asset isKindOfClass:[AVURLAsset class]]) {
            NSURL *url = ((AVURLAsset *)cur.asset).URL;
            double t = CMTimeGetSeconds(cur.currentTime);
            double d = CMTimeGetSeconds(cur.duration);
            // 收起 CC 瞬间视频刚好播完时 currentTime≈时长，存这种断点会导致
            // 下次挂载 seek 到片尾永久卡住（v0.1.53 修复）——直接丢弃
            BOOL atEnd = (d > 0 && isfinite(d) && isfinite(t) && t >= d - 0.5);
            if (url && !atEnd && t > 0.3 && isfinite(t)) {
                for (NSString *n in npCurrentVideoNames()) {
                    if ([[NSURL fileURLWithPath:CCVVideoPathForName(n)] isEqual:url]) {
                        npSaveResume(n, t);
                        break;
                    }
                }
            }
        }
    }
    [gNPPlayer pause];
}

// 多素材：播完手动接下一条（AVQueuePlayer 队列前进实测不可靠，与内容 VC 同方案）
static void npRebuildQueue(BOOL play) {
    if (CCVSelfDrawnNPActive) return; // v0.2.0: 自绘模块接管，旧背景停播
    NSInteger mode = CCVPlayModeForModule(NP_MODULE_INDEX);
    NSArray<NSString *> *names = npCurrentVideoNames();

    NSString *savedName = npResumeName();
    double savedTime = npResumeTime();
    BOOL canResume = savedName.length > 0 && savedTime > 0.3 && [names containsObject:savedName];
    // 断点若接近片尾（收起 CC 瞬间刚好播完会存到≈时长）→ 丢弃，从头播（v0.1.53）
    if (canResume) {
        AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:CCVVideoPathForName(savedName)] options:nil];
        double d = CMTimeGetSeconds(a.duration);
        if (d > 0 && isfinite(d) && savedTime >= d - 0.5) {
            CCVLog(@"np-bg: 断点%@已接近片尾(%.1f/%.1fs)，丢弃", savedName, savedTime, d);
            canResume = NO;
        }
    }

    if (gNPLooper) { [gNPLooper disableLooping]; gNPLooper = nil; }
    [gNPPlayer removeAllItems];

    if (names.count == 0) {
        CCVLog(@"np-bg: 无可用素材，背景保持无视频");
        return;
    }
    if (mode == 0 || names.count == 1) {
        // 固定（或唯一素材）：AVPlayerLooper 无缝循环
        gNPPlayer.actionAtItemEnd = AVPlayerActionAtItemEndNone;
        AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:CCVVideoPathForName(names[0])]];
        if (canResume && [names[0] isEqualToString:savedName]) {
            [item seekToTime:CMTimeMakeWithSeconds(savedTime, 600)
                       toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:nil];
        }
        gNPLooper = [AVPlayerLooper playerLooperWithPlayer:gNPPlayer templateItem:item];
    } else {
        // 多素材：手动逐条（只放当前一条，播完接下一条）
        gNPPlayer.actionAtItemEnd = AVPlayerActionAtItemEndNone;
        NSMutableArray *order = [NSMutableArray arrayWithArray:names];
        if (canResume) {
            NSUInteger idx = [order indexOfObject:savedName];
            if (idx != NSNotFound && idx > 0) {
                NSArray *head = [order subarrayWithRange:NSMakeRange(0, idx)];
                [order removeObjectsInRange:NSMakeRange(0, idx)];
                [order addObjectsFromArray:head];
            }
        }
        gNPPlayNames = order;
        AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:CCVVideoPathForName(order[0])]];
        if (canResume && [order[0] isEqualToString:savedName]) {
            [item seekToTime:CMTimeMakeWithSeconds(savedTime, 600)
                       toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:nil];
        }
        [gNPPlayer insertItem:item afterItem:nil];
    }
    if (play) [gNPPlayer play];
}

// 播放结束 → 接下一条（仅多素材模式；用 URL 匹配确认是当前 item 的结束）
static void npHandleItemEnd(NSNotification *n) {
    @try {
        if (CCVPlayModeForModule(NP_MODULE_INDEX) == 0) return;
        AVPlayerItem *ended = n.object;
        if (![ended isKindOfClass:[AVPlayerItem class]]) return;
        if (![ended.asset isKindOfClass:[AVURLAsset class]]) return;
        NSURL *url = ((AVURLAsset *)ended.asset).URL;
        NSArray<NSString *> *names = gNPPlayNames;
        if (names.count < 2) return;
        NSString *curName = nil;
        for (NSString *nm in names) {
            if ([[NSURL fileURLWithPath:CCVVideoPathForName(nm)] isEqual:url]) { curName = nm; break; }
        }
        if (!curName) return;
        // v0.1.57: 不再要求 currentItem == ended——AVQueuePlayer 播完发通知时
        // currentItem 可能已被清空/替换，旧判断会直接 return 导致永久卡住。
        // 只要结束的 item 属于我们的播放列表就接播（防抖防重复通知）。
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (now - gNPLastAdvanceAt < 0.4) return; // 同一条素材重复通知防抖
        gNPLastAdvanceAt = now;
        NSUInteger idx = [names indexOfObject:curName];
        if (idx == NSNotFound) return;
        NSUInteger next = idx + 1;
        if (next >= names.count) {
            next = 0;
            if (CCVPlayModeForModule(NP_MODULE_INDEX) == 1) {
                NSMutableArray *shuffled = [names mutableCopy];
                for (NSInteger i = (NSInteger)shuffled.count - 1; i > 0; i--) {
                    NSInteger j = arc4random_uniform((uint32_t)(i + 1));
                    [shuffled exchangeObjectAtIndex:i withObjectAtIndex:j];
                }
                names = shuffled;
                gNPPlayNames = names;
            }
        }
        AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:CCVVideoPathForName(names[next])]];
        [gNPPlayer removeAllItems];
        [gNPPlayer insertItem:item afterItem:nil];
        if (gNPWantsPlaying) [gNPPlayer play];
        CCVLog(@"np-bg: 接播 %@（%lu/%lu）", names[next], (unsigned long)(next + 1), (unsigned long)names.count);
    } @catch (NSException *e) {
        CCVLog(@"np-bg: itemEnd 异常 %@", e);
    }
}

static void npEnsurePlayer(void) {
    if (gNPPlayer) return;
    gNPPlayer = [[AVQueuePlayer alloc] init];
    gNPPlayer.muted = YES; // 固定静音
    gNPPlayer.allowsExternalPlayback = NO;
    // 混音模式：不打断音乐 app、不抢媒体面板（v0.1.48 验证的修复，同样适用于背景播放器）
    @try {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        [session setCategory:AVAudioSessionCategoryAmbient
                 withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
        [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
    } @catch (NSException *e) {
        CCVLog(@"np-bg: audio session 设置失败 %@", e);
    }
    gNPViews = [NSHashTable weakObjectsHashTable];
    gNPStripViews = [NSHashTable weakObjectsHashTable];
    // 只在多素材模式需要播完接播；固定模式 looper 接管。通知常驻注册（回调里自判模式）。
    __weak NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    gNPItemEndObserver = [nc addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                         object:nil
                                          queue:[NSOperationQueue mainQueue]
                                     usingBlock:^(NSNotification *note) { npHandleItemEnd(note); }];
    // v0.1.53: 播放失败（文件损坏/解码失败）也走接播逻辑跳下一条，避免卡死
    gNPFailObserver = [nc addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification
                                      object:nil
                                       queue:[NSOperationQueue mainQueue]
                                  usingBlock:^(NSNotification *note) {
        if (note.object == gNPPlayer.currentItem) {
            CCVLog(@"np-bg: 素材播放失败，跳下一条");
            npHandleItemEnd(note);
        }
    }];
    // v0.1.57: 音乐 app 等切换音频会话会打断播放器，中断结束后自动恢复
    gNPInterruptionObserver = [nc addObserverForName:AVAudioSessionInterruptionNotification
                                              object:[AVAudioSession sharedInstance]
                                               queue:[NSOperationQueue mainQueue]
                                          usingBlock:^(NSNotification *note) {
        NSNumber *type = note.userInfo[AVAudioSessionInterruptionTypeKey];
        if (type && type.integerValue == AVAudioSessionInterruptionTypeEnded) {
            CCVLog(@"np-bg: 音频中断结束，恢复播放");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (gNPWantsPlaying && gNPPlayer.rate < 0.1) [gNPPlayer play];
            });
        }
    }];
}

// ==================== v0.1.56 控件显隐/布局/歌词引擎 ====================

static double npPrefDouble(NSString *key, double def) {
    id v = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                           (__bridge CFStringRef)CCVBundleID);
    return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : def;
}

// 刷新配置缓存（轮询定时器每秒 + 设置变更时调用；布局回调只读缓存不碰 CFPreferences）
static void npRefreshCfg(void) {
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)CCVBundleID);
        for (int i = 0; i < 6; i++) {
            id show = (__bridge_transfer id)CFPreferencesCopyAppValue(
                (__bridge CFStringRef)npShowKeys[i], (__bridge CFStringRef)CCVBundleID);
            cfgShow[i] = (show == nil) ? YES : [show boolValue];
            cfgScale[i] = npPrefDouble([NSString stringWithFormat:@"NPLayout_%@_Scale", npCtrlKeys[i]], 1.0);
            cfgX[i]     = npPrefDouble([NSString stringWithFormat:@"NPLayout_%@_X", npCtrlKeys[i]], 0.0);
            cfgY[i]     = npPrefDouble([NSString stringWithFormat:@"NPLayout_%@_Y", npCtrlKeys[i]], 0.0);
        }
        cfgBehavior = (NSInteger)npPrefDouble(@"NPControlsBehavior", 0.0);
        cfgLyricOn = npPrefDouble(@"NPLyricsEnabled", 0.0) > 0;
        cfgLyricSize = npPrefDouble(@"NPLyricsFontSize", 13.0);
        cfgLyricY = npPrefDouble(@"NPLyricsOffset", 0.0);
        // v0.1.74: 时间条样式
        cfgTimeW = npPrefDouble(@"NPTimeWidth", 111.7);
        cfgTimeH = npPrefDouble(@"NPTimeHeight", 7);
        id pc = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)@"NPTimePlayColor", (__bridge CFStringRef)CCVBundleID);
        id rc = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)@"NPTimeRestColor", (__bridge CFStringRef)CCVBundleID);
        cfgTimePlayColor = [pc isKindOfClass:[NSString class]] ? pc : nil;
        cfgTimeRestColor = [rc isKindOfClass:[NSString class]] ? rc : nil;
    } @catch (NSException *e) {}
}

// MediaRemote 弱加载（SB 进程内系统已加载，dlopen 只是拿句柄）
static void npLoadMediaRemote(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (!h) h = dlopen("MediaRemote", RTLD_LAZY);
        if (h) {
            npMRGetPlaying = (void (*)(dispatch_queue_t, void (^)(BOOL)))dlsym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
            npMRGetInfo = (void (*)(dispatch_queue_t, void (^)(CFDictionaryRef)))dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
            CCVLog(@"np-bg: MediaRemote loaded playing=%d info=%d", npMRGetPlaying != NULL, npMRGetInfo != NULL);
        }
    });
}

// 看门狗：v0.1.57——任何原因导致视频背景停在 0 速率（接播早退/音频中断/
// 系统暂停等），连续 2 秒都检测到就自动恢复：片尾→接下一条，无 item/失败→
// 重建队列，其他→直接 play。只在 CC 展开（gNPWantsPlaying）时工作。
static void npWatchdog(void) {
    @try {
        if (!gNPWantsPlaying || !gNPPlayer) { gNPStallTicks = 0; return; }
        float rate = gNPPlayer.rate;
        if (rate > 0.1) { gNPStallTicks = 0; return; } // 正常播放中
        gNPStallTicks++;
        if (gNPStallTicks < 2) return;
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (now - gNPLastRecoverAt < 2.0) return; // 冷却，避免反复重建
        gNPLastRecoverAt = now;
        gNPStallTicks = 0;

        AVPlayerItem *cur = gNPPlayer.currentItem;
        NSArray<NSString *> *names = npCurrentVideoNames();
        if (!cur || cur.status == AVPlayerItemStatusFailed || names.count == 0) {
            CCVLog(@"np-bg: 看门狗→重建队列(无item/失败/无素材 items=%lu names=%lu)",
                   (unsigned long)gNPPlayer.items.count, (unsigned long)names.count);
            npRebuildQueue(YES);
            return;
        }
        if (npItemAtEnd(cur)) {
            CCVLog(@"np-bg: 看门狗→片尾接播");
            // 固定/单素材模式 looper 失效卡片尾时重建；多素材走接播
            if (CCVPlayModeForModule(NP_MODULE_INDEX) == 0 || names.count < 2) {
                npRebuildQueue(YES);
            } else {
                npHandleItemEnd([NSNotification notificationWithName:AVPlayerItemDidPlayToEndTimeNotification
                                                              object:cur]);
                if (gNPPlayer.rate < 0.1) [gNPPlayer play];
            }
            return;
        }
        CCVLog(@"np-bg: 看门狗→强制play (status=%ld t=%.1fs duration=%.1fs)",
               (long)cur.status, CMTimeGetSeconds(cur.currentTime), CMTimeGetSeconds(cur.duration));
        [gNPPlayer play];
    } @catch (NSException *e) {
        CCVLog(@"np-bg: 看门狗异常 %@", e);
    }
}

// 单次轮询：播放状态 + 正在播信息（标题/歌手/进度/速率）
static void npPollOnce(void);
static void npUpdateLyricsText(void);
static void npFeedAutoLyric(NSString *title, NSString *artist, double elapsed); // v0.1.81
static void npHideSystemLyricLine(UIView *v, int depth); // v0.1.83
static void npSuppressSysLyricLabels(void); // v0.1.85
static void npApplyAll(void);
static void npApplyControls(UIView *npView); // v0.1.60: 轮询里提前引用

static void npPollOnce(void) {
    if (CCVSelfDrawnNPActive) return; // v0.2.0: 自绘模块自己轮询，旧 hook 不干活
    @try {
        npLoadMediaRemote();
        if (npMRGetPlaying) {
            npMRGetPlaying(dispatch_get_main_queue(), ^(BOOL playing) {
                BOOL stateChanged = (playing != gNPPlaying);
                gNPPlaying = playing;
                if (playing) gNPToggleShow = NO; // 开始播歌：清掉没歌时的临时显示状态
                if (npMRGetInfo) {
                    npMRGetInfo(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
                        @try {
                            NSDictionary *d = (__bridge NSDictionary *)info;
                            NSString *title = [d isKindOfClass:[NSDictionary class]] ? (d[@"kMRMediaRemoteNowPlayingInfoTitle"] ?: @"") : @"";
                            NSString *artist = [d isKindOfClass:[NSDictionary class]] ? (d[@"kMRMediaRemoteNowPlayingInfoArtist"] ?: @"") : @"";
                            double elapsed = [d[@"kMRMediaRemoteNowPlayingInfoElapsedTime"] doubleValue];
                            double rate = [d[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"] doubleValue];
                            BOOL metaChanged = ![title isEqualToString:gNPTitle] || ![artist isEqualToString:gNPArtist];
                            gNPTitle = title ?: @"";
                            gNPArtist = artist ?: @"";
                            gNPElapsed = elapsed;
                            gNPElapsedAt = [NSDate date].timeIntervalSince1970;
                            gNPRate = rate;
                            // v0.1.86: 诊断——系统 MediaRemote 是否直接推送整首歌词。
                            // 竞品 CCPlayer 靠 kMRMediaRemoteNowPlayingInfoLyrics 字段拿到歌词。
                            // 只加日志、不改任何逻辑；把全部字段名一起打出来，防止歌词藏在别的键里。
                            // 内容相同时不重复打，3 秒节流避免刷屏。
                            {
                                NSDictionary *probeD = [d isKindOfClass:[NSDictionary class]] ? d : @{};
                                id lyObj = probeD[@"kMRMediaRemoteNowPlayingInfoLyrics"];
                                NSString *lyCls = lyObj ? NSStringFromClass([lyObj class]) : @"(无此字段)";
                                NSString *lyFull = lyObj ? [lyObj description] : @"";
                                NSString *lyPeek = lyFull.length > 200 ? [lyFull substringToIndex:200] : lyFull;
                                // v0.1.87: 上一版签名只含字段类型+长度，第一次空 info 之后
                                // 真正在放歌时签名不变，导致只打一条空 key 日志。签名必须带上
                                // 歌名和全部 key，才能确认有歌时系统到底给了什么字段。
                                NSArray *keysSorted = [[probeD allKeys] sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
                                    return [[a description] compare:[b description]];
                                }];
                                NSString *lySig = [NSString stringWithFormat:@"%@|%@|%lu|%@",
                                                   gNPTitle ?: @"", lyCls, (unsigned long)lyFull.length, keysSorted];
                                static NSTimeInterval lastLyricProbe = 0;
                                static NSString *lastLyricSig = nil;
                                NSTimeInterval probeNow = [NSDate date].timeIntervalSince1970;
                                if (probeNow - lastLyricProbe > 3 && ![lySig isEqualToString:lastLyricSig]) {
                                    lastLyricProbe = probeNow;
                                    lastLyricSig = lySig;
                                    CCVLog(@"np-bg: 歌词暗门探测 title=%@ artist=%@ 歌词字段类型=%@ 内容=%@ 全部key=%@",
                                           gNPTitle, gNPArtist, lyCls, lyPeek, keysSorted);
                                }
                            }
                            // v0.1.81: 自动采集滚动歌词（artist 字段每 2~3 秒换一句）
                            npFeedAutoLyric(gNPTitle, gNPArtist, elapsed);
                            if (stateChanged || metaChanged) {
                                npApplyAll();
                                CCVLog(@"np-bg: 媒体状态%@ %@-%@", playing ? @"播放中" : @"停止", gNPArtist, gNPTitle);
                            }
                            npUpdateLyricsText();
                        } @catch (NSException *e) {}
                    });
                } else if (stateChanged) {
                    npApplyAll();
                }
            });
        }
        npRefreshCfg(); // 每秒同步一次偏好（设置变更 Darwin 通知丢了也能自愈）
        npWatchdog();   // v0.1.57: 播放停滞自动恢复
        // v0.1.60: 每秒重扫一次控件显隐——输出设备按钮可能在系统布局后才出现，
        // 且系统可能在布局时把 hidden 改回去
        for (UIView *v in gNPViews) npApplyControls(v);
        for (UIView *v in gNPStripViews) npApplyControls(v);
        // v0.1.83: 隐藏系统原生歌词行——每秒一次低频执行，避免 layout hook 里递归扫描导致滚动卡顿
        if (cfgLyricOn) for (UIView *v in gNPViews) npHideSystemLyricLine(v, 0);
    } @catch (NSException *e) {}
}

static void npStartPoll(void) {
    if (gNPPollTimer) return;
    gNPPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gNPPollTimer, DISPATCH_TIME_NOW, 1.0 * NSEC_PER_SEC, 0.4 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(gNPPollTimer, ^{ npPollOnce(); });
    dispatch_resume(gNPPollTimer);
}

static void npStopPoll(void) {
    if (gNPPollTimer) {
        dispatch_source_cancel(gNPPollTimer);
        gNPPollTimer = nil;
        gNPPlaying = NO; // 离开 CC 后不再需要状态
    }
}

// ---------- 歌词 ----------

static void npSaveAutoLyricsWith(NSString *title, NSArray *lines, NSString *artist, double artistTime); // v0.1.83 前向声明

// v0.1.87: 日志实证——某些 App 把制作名单/版权声明/歌手名也塞进 artist 字段，
// 原逻辑会把它们当歌词采集并显示（"编曲：…" "不得翻唱，翻录或使用）" "于冬然"）。
// 这里统一过滤噪声行，保证滚动的是真正的歌词。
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
    // title 形如 "趁早 — 于冬然"，尾部是歌手名，不是歌词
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

// v0.1.81: 自动采集滚动歌词——部分音乐 App 把当前歌词行写进 MediaRemote 的 artist 字段，
// title 固定为歌名。同歌内 artist 连续变化 >=2 次即判定为歌词流，按播放进度记录成带时间戳的行。
static void npFeedAutoLyric(NSString *title, NSString *artist, double elapsed) {
    @try {
        if (!title.length) return;
        NSString *a = artist ?: @"";
        if (![title isEqualToString:gNPAutoTitle]) {
            // 切歌：重置采集状态
            gNPAutoTitle = [title copy];
            gNPAutoArtist = [a copy];
            gNPAutoArtistTime = elapsed;
            gNPAutoChanges = 0;
            gNPAutoLines = [NSMutableArray array];
            return;
        }
        if ([a isEqualToString:gNPAutoArtist]) return; // 没变（普通歌手名是稳定的）
        // artist 变化：上一条是刚播完的歌词，用它的起始时间入队
        gNPAutoChanges++;
        // v0.1.87: 制作名单/版权声明不当歌词入队
        if (gNPAutoArtist.length && !npIsNoiseLyricLine(gNPAutoArtist, gNPAutoTitle)) {
            [gNPAutoLines addObject:@[@(gNPAutoArtistTime), gNPAutoArtist]];
            while (gNPAutoLines.count > 500) [gNPAutoLines removeObjectAtIndex:0];
        }
        gNPAutoArtist = [a copy];
        gNPAutoArtistTime = elapsed;
        // v0.1.83: 写盘改后台异步+节流（原来每次变化在主线程同步写文件，歌词滚动时卡顿）
        static NSTimeInterval lastSave = 0;
        NSTimeInterval nowT = [NSDate date].timeIntervalSince1970;
        if (gNPAutoChanges >= 2 && nowT - lastSave > 3.0) {
            lastSave = nowT;
            NSString *titleCopy = [gNPAutoTitle copy];
            NSArray *linesCopy = [gNPAutoLines copy];
            NSString *artistCopy = [gNPAutoArtist copy];
            double timeCopy = gNPAutoArtistTime;
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                npSaveAutoLyricsWith(titleCopy, linesCopy, artistCopy, timeCopy);
            });
        }
    } @catch (NSException *e) {}
}

// v0.1.81: 把采集到的歌词存成 lrc，下次同一首歌可直接命中，字号/位置滑条也有内容可调
// v0.1.83: 改成接受快照参数，可在后台线程安全调用（不读全局可变状态，避免滚动卡顿）
static void npSaveAutoLyricsWith(NSString *title, NSArray *lines, NSString *artist, double artistTime) {
    @try {
        if (!title.length || !lines.count) return;
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:CCVLyricsDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *name = title;
        NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\n\r"];
        name = [[name componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
        if (name.length > 80) name = [name substringToIndex:80];
        NSString *path = [CCVLyricsDir stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"lrc"]];
        NSMutableString *lrc = [NSMutableString stringWithFormat:@"[ti:%@]\n", title];
        for (NSArray *pair in lines) {
            if (npIsNoiseLyricLine(pair[1], title)) continue; // v0.1.87
            double t = [pair[0] doubleValue];
            int mm = (int)(t / 60);
            double ss = t - mm * 60;
            [lrc appendFormat:@"[%02d:%05.2f]%@\n", mm, ss, pair[1]];
        }
        if (!npIsNoiseLyricLine(artist, title)) { // v0.1.87
            double t = artistTime;
            int mm = (int)(t / 60);
            double ss = t - mm * 60;
            [lrc appendFormat:@"[%02d:%05.2f]%@\n", mm, ss, artist ?: @""];
        }
        [lrc writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } @catch (NSException *e) {}
}

static NSString *npNorm(NSString *s) {
    return [[s.lowercaseString componentsSeparatedByCharactersInSet:
             [NSCharacterSet whitespaceCharacterSet]] componentsJoinedByString:@""];
}

static NSArray *npParseLyrics(NSString *path) {
    if (!path.length) return nil;
    if ([path isEqualToString:gNPLyricPath] && gNPLyricLines) return gNPLyricLines;
    gNPLyricPath = path;
    gNPLyricLines = nil;
    NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!s.length) return nil;
    NSMutableArray *arr = [NSMutableArray array];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"\\[(\\d+):(\\d+)(?:[.:](\\d+))?\\]" options:0 error:nil];
    for (NSString *line in [s componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSArray *ms = [re matchesInString:line options:0 range:NSMakeRange(0, line.length)];
        if (!ms.count) continue;
        NSTextCheckingResult *last = ms.lastObject;
        NSString *text = [line substringFromIndex:last.range.location + last.range.length];
        text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!text.length) continue;
        for (NSTextCheckingResult *m in ms) {
            // 老头文件没有 NSTextCheckingResult 的扩展分类——从原字符串取捕获组
            NSRange r1 = [m rangeAtIndex:1];
            NSRange r2 = [m rangeAtIndex:2];
            double t = r1.location != NSNotFound ? [[line substringWithRange:r1] doubleValue] * 60 : 0;
            t += r2.location != NSNotFound ? [[line substringWithRange:r2] doubleValue] : 0;
            NSRange r3 = m.numberOfRanges > 3 ? [m rangeAtIndex:3] : NSMakeRange(NSNotFound, 0);
            if (r3.location != NSNotFound) {
                NSString *frac = [line substringWithRange:r3];
                double v = frac.doubleValue;
                while (v > 1) v /= 10; // .123 / .12 / .1 都归一成小数秒
                t += v;
            }
            [arr addObject:@[@(t), text]];
        }
    }
    [arr sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [a[0] compare:b[0]];
    }];
    gNPLyricLines = arr.count ? arr : nil;
    CCVLog(@"np-bg: 歌词%@ 解析%lu 行", path.lastPathComponent, (unsigned long)gNPLyricLines.count);
    return gNPLyricLines;
}

// v0.1.74: 音乐 App 会把"正在滚动的歌词行"塞进 MediaRemote 的 title（每 2-3 秒变一次），
// 完整 title 永远匹配不到歌词文件名。改为把 title/artist 按分隔符拆成候选片段，
// 任一片段与歌词文件名互相包含即得分，取最高分。
static NSString *npFindLyricsPath(void) {
    if (!gNPTitle.length) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:CCVLyricsDir error:nil];
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    if (gNPTitle.length) [cands addObject:gNPTitle];
    if (gNPArtist.length) [cands addObject:gNPArtist];
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@"-—–_()（）[]【】|/·:：,，"];
    for (NSString *src in @[gNPTitle ?: @"", gNPArtist ?: @""]) {
        for (NSString *part in [src componentsSeparatedByCharactersInSet:seps]) {
            NSString *p = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (p.length >= 2) [cands addObject:p];
        }
    }
    NSString *best = nil;
    int bestScore = 0;
    NSUInteger lrcCount = 0;
    for (NSString *f in files) {
        if (![f.pathExtension.lowercaseString isEqualToString:@"lrc"]) continue;
        lrcCount++;
        NSString *n = npNorm([f stringByDeletingPathExtension]); // 去掉 .lrc 再比
        int score = 0;
        for (NSString *c in cands) {
            NSString *cc = npNorm(c);
            if (cc.length < 2) continue;
            if ([n containsString:cc]) score += 3;
            else if (n.length >= 2 && [cc containsString:n]) score += 3;
        }
        if (score > bestScore) { bestScore = score; best = f; }
    }
    // v0.1.78 诊断（10s 节流）：区分"目录里没 lrc 文件"和"有文件但匹配不上"
    static NSTimeInterval lastLyricDiag = 0;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - lastLyricDiag > 10) {
        lastLyricDiag = now;
        if (bestScore > 0) {
            CCVLog(@"np-bg: 歌词已匹配 %@ score=%d 目录lrc数=%lu", best, bestScore, (unsigned long)lrcCount);
        } else {
            NSUInteger n = MIN((NSUInteger)5, cands.count);
            NSArray *shown = [cands subarrayWithRange:NSMakeRange(0, n)];
            CCVLog(@"np-bg: 歌词未匹配 title=%@ artist=%@ 目录=%@ 目录lrc数=%lu 候选=%@",
                   gNPTitle, gNPArtist, CCVLyricsDir, (unsigned long)lrcCount,
                   [shown componentsJoinedByString:@"|"]);
        }
    }
    return best ? [CCVLyricsDir stringByAppendingPathComponent:best] : nil;
}

static double npCurrentElapsed(void) {
    if (gNPRate > 0) return gNPElapsed + gNPRate * ([NSDate date].timeIntervalSince1970 - gNPElapsedAt);
    return gNPElapsed;
}

// v0.1.73: 返回当前时间对应的歌词行索引（-1=无），供三行滚动显示用
static NSInteger npLyricIndexAt(NSArray *lines, double t) {
    NSInteger idx = -1;
    for (NSUInteger i = 0; i < lines.count; i++) {
        if ([lines[i][0] doubleValue] <= t + 0.2) idx = (NSInteger)i;
        else break;
    }
    return idx;
}

// 更新各实例歌词标签（v0.1.73：三行——上一行/当前行/下一行，当前行高亮，向上滚动）
static void npUpdateLyricsText(void) {
    @try {
        NSAttributedString *attr = nil;
        NSUInteger lineCount = 0;
        NSInteger curIdx = -1;
        if (cfgLyricOn && gNPPlaying && gNPTitle.length) {
            NSArray *lines = nil;
            // v0.1.81: 优先用自动采集的滚动歌词（artist 字段），不需要用户导入 lrc。
            // v0.1.83: 第一句 artist 到来就立即显示（原来等 gNPAutoLines.count>0 要等 4~6 秒才出现，
            // 这段时间系统副标题先显示，用户看到"先系统后滚动"）。当前行补进末尾组成完整列表。
            if (gNPAutoArtist.length) {
                // v0.1.87: 先滤掉噪声行（制作名单/版权声明/歌手名），当前行是噪声时
                // 继续显示最后一句真歌词，不再把"编曲：…"当当前句高亮。
                NSMutableArray *live = [NSMutableArray array];
                for (NSArray *pair in gNPAutoLines) {
                    if (!npIsNoiseLyricLine(pair[1], gNPTitle)) [live addObject:pair];
                }
                if (!npIsNoiseLyricLine(gNPAutoArtist, gNPTitle)) {
                    [live addObject:@[@(gNPAutoArtistTime), gNPAutoArtist ?: @""]];
                }
                lines = live.count ? live : nil;
            } else {
                lines = npParseLyrics(npFindLyricsPath()); // 兜底：用户手动导入的 lrc
            }
            lineCount = lines.count;
            curIdx = lines.count ? npLyricIndexAt(lines, npCurrentElapsed()) : -1;
            NSInteger idx = curIdx;
            // v0.1.81: 采集模式下最新行即当前行，确保高亮跟得上（播放进度可能略滞后于检测时刻）
            if (gNPAutoLines.count && idx < (NSInteger)lines.count - 1) idx = (NSInteger)lines.count - 1;
            if (idx >= 0) {
                CGFloat fs = (CGFloat)cfgLyricSize;
                UIFont *normalFont = [UIFont systemFontOfSize:fs];
                UIFont *hiFont = [UIFont boldSystemFontOfSize:fs + 1];
                UIColor *dim = [UIColor colorWithWhite:1.0 alpha:0.45];
                // v0.1.85: 当前句用金黄色高亮（与上下灰句区分更明显）
                UIColor *hi = [UIColor colorWithRed:1.0 green:0.84 blue:0.20 alpha:1.0];
                NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
                ps.alignment = NSTextAlignmentCenter;
                ps.lineSpacing = 4;
                NSDictionary *dDim = @{NSFontAttributeName: normalFont,
                                       NSForegroundColorAttributeName: dim,
                                       NSParagraphStyleAttributeName: ps};
                NSDictionary *dHi = @{NSFontAttributeName: hiFont,
                                      NSForegroundColorAttributeName: hi,
                                      NSParagraphStyleAttributeName: ps};
                NSMutableAttributedString *as = [[NSMutableAttributedString alloc] init];
                NSString *prev = (idx > 0) ? lines[idx - 1][1] : @"";
                NSString *cur  = lines[idx][1];
                NSString *next = (idx + 1 < (NSInteger)lines.count) ? lines[idx + 1][1] : @"";
                [as appendAttributedString:[[NSAttributedString alloc]
                    initWithString:[prev stringByAppendingString:@"\n"] attributes:dDim]];
                [as appendAttributedString:[[NSAttributedString alloc]
                    initWithString:[cur stringByAppendingString:@"\n"] attributes:dHi]];
                [as appendAttributedString:[[NSAttributedString alloc]
                    initWithString:next attributes:dDim]];
                attr = as;
            }
        }
        // v0.1.78 诊断（10s 节流）：开关/播放状态/行数/当前行，定位"歌词没效果"卡在哪一环
        static NSTimeInterval lastLyricState = 0;
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (now - lastLyricState > 10) {
            lastLyricState = now;
            CCVLog(@"np-bg: 歌词状态 on=%d playing=%d title=%@ lines=%lu idx=%ld size=%.1f y=%.1f t=%.1f 自动采集=%lu行/变化%ld次 当前=%@ 系统行隐藏=%ld",
                   cfgLyricOn, gNPPlaying, gNPTitle, (unsigned long)lineCount,
                   (long)curIdx, cfgLyricSize, cfgLyricY, npCurrentElapsed(),
                   (unsigned long)gNPAutoLines.count, (long)gNPAutoChanges, gNPAutoArtist ?: @"",
                   (long)gNPHiddenSysLyric);
        }
        for (UIView *v in gNPViews) {
            UILabel *lb = objc_getAssociatedObject(v, &kNPLyricKey);
            if (!lb) continue;
            // v0.1.84: 双保险——每次渲染强制恢复可见。隐藏系统行的递归扫描即使误伤了
            // 本 label（异步回调与轮询存在时序竞争），下一轮渲染也会立刻救回来。
            if (lb.hidden) lb.hidden = NO;
            if (attr && curIdx >= 0) {
                NSNumber *last = objc_getAssociatedObject(lb, &kNPLyricLastIdxKey);
                NSInteger lastIdx = last ? [last integerValue] : -999;
                // v0.1.85: 仅当"当前句行号真的变了"才做向上滚动动画。
                // 每秒轮询时 attr 文本相同（isEqualToAttributedString 为 YES）不重设，
                // 避免无谓动画造成闪烁。push from bottom = 新句从底部推入，整块上移。
                BOOL lineChanged = (lastIdx != -999 && lastIdx != curIdx);
                if (![lb.attributedText isEqualToAttributedString:attr]) {
                    if (lineChanged) {
                        CATransition *tr = [CATransition animation];
                        tr.type = kCATransitionPush;
                        tr.subtype = kCATransitionFromBottom;
                        tr.duration = 0.28;
                        tr.timingFunction = [CAMediaTimingFunction
                            functionWithName:kCAMediaTimingFunctionEaseOut];
                        [lb.layer addAnimation:tr forKey:@"npLyricScroll"];
                    }
                    lb.attributedText = attr;
                }
                objc_setAssociatedObject(lb, &kNPLyricLastIdxKey,
                                         @(curIdx), OBJC_ASSOCIATION_RETAIN);
            } else if (lb.text.length || lb.attributedText.length) {
                lb.text = @"";
                objc_setAssociatedObject(lb, &kNPLyricLastIdxKey, nil, OBJC_ASSOCIATION_RETAIN);
            }
        }
    } @catch (NSException *e) {}
}

// v0.1.75: hex 颜色串 "#RRGGBB" / "#RRGGBBAA" → UIColor（支持透明度）
static UIColor *npColorFromHex(NSString *hex) {
    if (!hex || hex.length < 7 || [hex characterAtIndex:0] != '#') return nil;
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

static NSTimeInterval gNPLastTimeDiag = 0; // v0.1.78: 时间条诊断日志节流
static int gNPTimeLayoutCount = 0;         // v0.1.78: 时间控件 layout hook 触发次数

// v0.1.85: 恢复时间条两端的时间数字 label（如 "0:35"）。
// 系统在 layout / 播放状态切换时会把这些 label 的 alpha 重设为 0，导致"两边时间有时消失"。
// 只认"文本含冒号"的 label（时间格式），且只在 alpha<0.5 时恢复，不动其它视图的状态语义。
static void npRestoreTimeLabels(UIView *v, int depth) {
    if (!v || depth > 4) return;
    for (UIView *sub in [v subviews]) {
        @try {
            if ([sub isKindOfClass:[UILabel class]] && sub.alpha < 0.5) {
                NSString *t = ((UILabel *)sub).text;
                if (t.length && [t rangeOfString:@":"].location != NSNotFound) {
                    sub.alpha = 1.0;
                }
            }
        } @catch (NSException *e) {}
        npRestoreTimeLabels(sub, depth + 1);
    }
}

// v0.1.74: 时间进度条样式——设置 MRUSlider 尺寸 + 内部轨道/填充颜色。
// v0.1.80: 日志实证 transform 缩放被 MRUSlider 的 Auto Layout 反向抵消——
//   系统把 bounds 改成"目标尺寸/scale"，bounds*scale 恒等于约 107x7，
//   所以调 cfgW/cfgH 完全没反应。改为直接写 frame，靠 layout hook 在系统布局后重应用。
// MRUSlider 结构（探测实测）：3 个 UIView 子层（轨底/填充/滑块），宽度随进度变化。
static void npApplyTimeStyle(UIView *timeView) {
    @try {
        // v0.1.85: 先恢复两端时间数字（系统 layout 会重设其 alpha）
        npRestoreTimeLabels(timeView, 0);
        for (UIView *sub in [timeView subviews]) {
            if (![NSStringFromClass([sub class]) containsString:@"MRUSlider"]) continue;
            // v0.1.80 诊断（10s 节流）：记录 hook 是否真把 frame 写成目标值
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            if (now - gNPLastTimeDiag > 10) {
                gNPLastTimeDiag = now;
                CCVLog(@"np-bg: 时间条诊断 cls=%@ cfgW=%.1f cfgH=%.1f frame=%@ scale=%.2f/%.2f kids=%lu",
                       NSStringFromClass([timeView class]), cfgTimeW, cfgTimeH,
                       NSStringFromCGRect(sub.frame), sub.transform.a, sub.transform.d,
                       (unsigned long)[sub subviews].count);
            }
            // 清掉旧版残留的 transform，避免与直接写 frame 叠加
            if (!CGAffineTransformIsIdentity(sub.transform)) sub.transform = CGAffineTransformIdentity;
            CGFloat w = cfgTimeW > 0 ? cfgTimeW : sub.bounds.size.width;
            CGFloat h = cfgTimeH > 0 ? cfgTimeH : sub.bounds.size.height;
            CGRect f = sub.frame;
            if (fabs(f.size.width - w) > 0.5 || fabs(f.size.height - h) > 0.5) {
                f.size = CGSizeMake(w, h);
                sub.frame = f;
            }
            // 颜色：遍历 MRUSlider 子层——区分轨底/填充。
            // 用宽度区分：填充层宽度随播放进度变（0~w），轨底通常是满宽。
            UIColor *play = npColorFromHex(cfgTimePlayColor);
            UIColor *rest = npColorFromHex(cfgTimeRestColor);
            if (play || rest) {
                NSArray *kids = [sub subviews];
                // 收集所有 UIView 子层（排除 UILabel）
                NSMutableArray *bars = [NSMutableArray array];
                for (UIView *k in kids) {
                    if ([k isKindOfClass:[UILabel class]]) continue;
                    if ([k isKindOfClass:[UIView class]]) [bars addObject:k];
                }
                // 按宽度排序：最宽的=轨底(rest)，其余=填充(play)
                NSArray *sorted = [bars sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
                    return [@(a.bounds.size.width) compare:@(b.bounds.size.width)];
                }];
                for (NSUInteger i = 0; i < sorted.count; i++) {
                    UIView *bar = sorted[i];
                    UIColor *c = (i == sorted.count - 1) ? rest : play; // 最宽=轨底
                    if (c && !CGColorEqualToColor(bar.backgroundColor.CGColor, c.CGColor)) {
                        bar.backgroundColor = c;
                    }
                }
            }
        }
    } @catch (NSException *e) {}
}

// ---------- 控件应用 ----------
// v0.1.79: 跟播放显隐模式下，"有歌"按媒体信息存在判断（gNPTitle），不再只看 gNPPlaying。
// 否则点播放键把歌暂停 → gNPPlaying=NO → 控件全收起，连恢复播放的按钮都没了。
// 暂停/切歌间隙标题还在 → 控件继续常显；真正没歌（无标题）才走点击临时显示。
static BOOL npWantVisible(void) {
    if (cfgBehavior != 0) return YES;      // 始终显示模式
    if (gNPTitle.length) return YES;        // 有歌（含暂停）：控件一直显示
    return gNPToggleShow;                   // 没歌：点击临时显示（3 秒后自动收起）
}

// v0.1.67: 位置偏移改走 center。原来把平移塞进 transform 的 translation，
// 但 MRU 控件的系统布局/动画会重设 frame&transform，平移被吃掉（缩放却保留），
// 表现就是"大小能调、位置没反应"。center 由我们主动写并在轮询里持续维持。
static const char kNPLastOffsetKey;
static const char kNPAppliedCenterKey;
static void npApplyOffsetToView(UIView *v, int idx) {
    // v0.1.68: 钳制偏移到 ±40——控制中心模块就这么大，之前测试存的 ±100 极值
    // 会把控件推出可视区（表现为"只有右上角没调过的按钮还在"）。
    CGFloat dx = (CGFloat)cfgX[idx], dy = (CGFloat)cfgY[idx];
    if (dx > 40) dx = 40; else if (dx < -40) dx = -40;
    if (dy > 40) dy = 40; else if (dy < -40) dy = -40;
    NSValue *lastV = objc_getAssociatedObject(v, &kNPLastOffsetKey);
    NSValue *appliedV = objc_getAssociatedObject(v, &kNPAppliedCenterKey);
    CGPoint last = lastV ? [lastV CGPointValue] : CGPointZero;
    CGPoint c = v.center;
    CGPoint base;
    if (appliedV && CGPointEqualToPoint(c, [appliedV CGPointValue])) {
        base = CGPointMake(c.x - last.x, c.y - last.y); // 我们上次设的值还在：反推原始中心
    } else {
        base = c; // 系统重设过：当前即新的原始中心
    }
    CGPoint target = CGPointMake(base.x + dx, base.y + dy);
    if (!CGPointEqualToPoint(c, target)) v.center = target;
    objc_setAssociatedObject(v, &kNPLastOffsetKey, [NSValue valueWithCGPoint:CGPointMake(dx, dy)], OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(v, &kNPAppliedCenterKey, [NSValue valueWithCGPoint:target], OBJC_ASSOCIATION_RETAIN);
}

static void npApplyControlToView(UIView *cv, int idx) {
    @try {
        BOOL want = cfgShow[idx] && npWantVisible();
        cv.hidden = !want;
        // v0.1.73: 系统用 alpha 控制时间条显隐（探测实测 TimeControlsView hidden=0 但 alpha=0.00），
        // 只改 hidden 无效。时间条该显示时强制把 alpha 恢复到 1。
        // 只处理 Time(idx=2)，不碰 Route——路由按钮的 alpha 承载蓝字/未播放文字状态，强改会误显。
        if (idx == 2 && want && cv.alpha < 0.5) cv.alpha = 1.0;
        double s = cfgScale[idx];
        if (s < 0.3) s = 0.3;
        if (s > 3.0) s = 3.0;
        // 缩放只用 scale（保留原行为）；平移交给 center
        CGAffineTransform t = CGAffineTransformMakeScale((CGFloat)s, (CGFloat)s);
        if (!CGAffineTransformEqualToTransform(cv.transform, t)) cv.transform = t;
        npApplyOffsetToView(cv, idx);
    } @catch (NSException *e) {}
}

// v0.1.62: 递归扫描模块容器里所有层级的"输出设备/AirPlay"按钮。
// 只管 hidden，不碰 alpha——系统用 alpha 控制白色图标/蓝色高亮/路由文字的状态切换，
// 强制点亮会把系统隐藏的状态指示（蓝色 AirPlay、"未在播放"文字）误显出来。
// 匹配到时把详情写日志（每视图一次），便于按真实类名精确调整。
static const char kNPRouteLoggedKey;

// v0.1.78: 播放/暂停/上一曲/下一曲与右上角 AirPlay 按钮同为 MRUTransportButton。
// 播放控制按钮全部位于 TransportControlsView 容器内；必须沿祖先链排除，
// 否则它们会按 cfgShow[5]（输出设备开关）被随机隐藏，还会套用路由按钮的偏移。
static BOOL npHasAncestor(UIView *v, NSString *fragment) {
    for (UIView *p = v.superview; p; p = p.superview) {
        if ([NSStringFromClass([p class]) containsString:fragment]) return YES;
    }
    return NO;
}

static void npScanRouteButtons(UIView *v, int depth) {
    if (!v || depth > 8) return;
    for (UIView *sub in [v subviews]) {
        NSString *c = NSStringFromClass([sub class]);
        BOOL isRouteBtn = [c containsString:@"ControlCenterButton"] ||
                          [c containsString:@"OutputDevice"] ||
                          [c containsString:@"RouteButton"] ||
                          [c containsString:@"RouteView"] ||
                          // v0.1.78: MRUTransportButton 只在"非播放控制容器"内才算路由按钮
                          ([c containsString:@"MRUTransportButton"] &&
                           !npHasAncestor(sub, @"TransportControlsView") &&
                           CGRectGetMinX(sub.frame) > 90);
        if (isRouteBtn) {
            sub.hidden = !npWantVisible() || !cfgShow[5];
            npApplyOffsetToView(sub, 5); // v0.1.67: 输出设备按钮也支持位置偏移
            if (!objc_getAssociatedObject(sub, &kNPRouteLoggedKey)) {
                objc_setAssociatedObject(sub, &kNPRouteLoggedKey, @YES, OBJC_ASSOCIATION_RETAIN);
                CCVLog(@"np-bg: 路由按钮 %@ frame=%@ hidden=%d alpha=%.2f 父=%@",
                       c, NSStringFromCGRect(sub.frame), sub.hidden, sub.alpha,
                       NSStringFromClass([[sub superview] class]));
            }
        }
        npScanRouteButtons(sub, depth + 1);
    }
}

// v0.1.82: 隐藏系统原本显示的歌词行。音乐 App 把滚动歌词塞进 MediaRemote 的 artist 字段，
// 控制中心 Header 副标题会原样显示这一行；我们已自行采集渲染三行，必须把系统那行藏掉，
// 否则同一句歌词显示两遍。按"文本等于当前歌词行"匹配，不依赖私有类名。
static void npHideSystemLyricLine(UIView *v, int depth) {
    if (!v || depth > 10) return;
    for (UIView *sub in [v subviews]) {
        if (objc_getAssociatedObject(sub, &kNPLyricKey)) continue; // 跳过我们自己加的歌词 label
        @try {
            if (gNPArtist.length &&
                [sub respondsToSelector:@selector(text)]) {
                NSString *txt = [(NSString *)[(id)sub text] stringByTrimmingCharactersInSet:
                                 [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                // v0.1.85: 只隐藏单行 label（系统副标题就是单行），避免误伤多行容器。
                if ([txt isEqualToString:gNPArtist] &&
                    (![sub isKindOfClass:[UILabel class]] || ((UILabel *)sub).numberOfLines <= 1)) {
                    if (!gNPSysLyricLabels) gNPSysLyricLabels = [NSHashTable weakObjectsHashTable];
                    [gNPSysLyricLabels addObject:sub]; // 缓存引用，layout hook 里持续压制
                    if (!sub.hidden) {
                        sub.hidden = YES;
                        gNPHiddenSysLyric++;
                    }
                }
            }
        } @catch (NSException *e) {}
        npHideSystemLyricLine(sub, depth + 1);
    }
}

// v0.1.85: 快速压制已缓存的系统歌词行（O(k)，k=已识别行数，不递归整棵树）。
// 在 layout hook 里调用：切歌/重建后系统常把 hidden 改回 NO，靠这里每帧压回去，
// 消除"系统那行歌词一闪一闪"。
static void npSuppressSysLyricLabels(void) {
    if (!gNPSysLyricLabels || !cfgLyricOn) return;
    for (UIView *lb in gNPSysLyricLabels) {
        if (!lb.hidden) lb.hidden = YES;
    }
}

// 对一个模块视图（网格 MRUNowPlayingView 或紧凑条 CellContentView）应用显隐/布局
static void npApplyControls(UIView *npView) {
    @try {
        for (UIView *sub in [npView subviews]) {
            NSString *c = NSStringFromClass([sub class]);
            if ([c containsString:@"NowPlayingHeaderView"])          npApplyControlToView(sub, 0);
            else if ([c containsString:@"TransportControlsView"])    npApplyControlToView(sub, 1);
            else if ([c containsString:@"TimeControlsView"]) {
                npApplyControlToView(sub, 2);
                npApplyTimeStyle(sub); // v0.1.74: 进度条宽高 + 颜色
            }
            else if ([c containsString:@"VolumeControlsView"])       npApplyControlToView(sub, 3);
            else if ([c containsString:@"ArtworkView"])              npApplyControlToView(sub, 4);
        }
        // v0.1.60: 从父容器递归扫所有层级的输出设备按钮
        npScanRouteButtons(npView.superview ?: npView, 0);
        // v0.1.83: 隐藏系统歌词行移出此处——本函数在 layoutSubviews hook 里每次布局都触发，
        // 控制中心滚动时每秒几十次，递归扫整棵树会卡。改到 npPollOnce 每秒一次低频执行。
        // 歌词标签位置随布局同步
        UILabel *lb = objc_getAssociatedObject(npView, &kNPLyricKey);
        if (lb) {
            double h = cfgLyricSize * 1.7 * 3 + 8; // v0.1.73: 三行高度
            lb.font = [UIFont systemFontOfSize:(CGFloat)cfgLyricSize];
            lb.frame = CGRectMake(0,
                                  (CGFloat)(npView.bounds.size.height - h - 4 + cfgLyricY),
                                  npView.bounds.size.width,
                                  (CGFloat)h);
        }
    } @catch (NSException *e) {}
}

static void npApplyAll(void) {
    @try {
        npRefreshCfg();
        for (UIView *v in gNPViews) npApplyControls(v);
        for (UIView *v in gNPStripViews) npApplyControls(v);
        npUpdateLyricsText();
    } @catch (NSException *e) {}
}

// v0.1.59: 没歌时点击模块 → 显示控件，3 秒后自动收起；3 秒内再点 → 立刻收起。
// 有歌播放时控件常显，点击不生效。
static void npTapPeek(void) {
    @try {
        if (cfgBehavior != 0) return; // 始终显示模式下不需要切换
        if (gNPTitle.length) return;  // v0.1.79: 有歌（含暂停）时控件常显，点击忽略
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (gNPToggleShow && now - gNPToggleShownAt < 0.4) return; // 双击防抖
        if (gNPToggleShow) {
            gNPToggleShow = NO; // 3 秒内再点 → 立即隐藏
            CCVLog(@"np-bg: 点击收起控件");
            npApplyAll();
        } else {
            gNPToggleShow = YES;
            gNPToggleShownAt = now;
            CCVLog(@"np-bg: 点击显示控件，3 秒后自动收起");
            npApplyAll();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                // 只有仍是同一次点击显示（没被再次点击/没开始播歌）才自动收起
                if (gNPToggleShow && [NSDate date].timeIntervalSince1970 - gNPToggleShownAt >= 2.9) {
                    gNPToggleShow = NO;
                    npApplyAll();
                    CCVLog(@"np-bg: 3 秒到，自动收起控件");
                }
            });
        }
    } @catch (NSException *e) {}
}

@interface CCVNPTapHelper : NSObject <UIGestureRecognizerDelegate>
@end
@implementation CCVNPTapHelper
+ (instancetype)shared {
    static id s = nil;
    if (!s) s = [[self alloc] init];
    return s;
}
// v0.1.79: 点系统播放/切歌/进度等按钮时不触发 peek 切换，
// 否则一次点击既执行系统按钮动作、又把控件显隐状态翻掉（表现为"点一下控件没了"）。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldReceiveTouch:(UITouch *)touch {
    UIView *v = touch.view;
    UIView *root = gr.view;
    while (v && v != root) {
        if ([v isKindOfClass:[UIControl class]]) return NO;
        NSString *c = NSStringFromClass([v class]);
        if ([c containsString:@"Button"] || [c containsString:@"Slider"] ||
            [c containsString:@"TransportControls"] || [c containsString:@"TimeControls"] ||
            [c containsString:@"VolumeControls"] || [c containsString:@"HeaderView"]) return NO;
        v = v.superview;
    }
    return YES;
}
- (void)peekTapped:(UITapGestureRecognizer *)g {
    npTapPeek();
}
@end

// 歌词标签（网格实例挂一个，垫在控件之上、视频之上）
static void npEnsureLyricLabel(UIView *npView) {
    @try {
        if (objc_getAssociatedObject(npView, &kNPLyricKey)) return;
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectZero];
        lb.textAlignment = NSTextAlignmentCenter;
        lb.textColor = [UIColor whiteColor];
        lb.shadowColor = [UIColor colorWithWhite:0 alpha:0.6];
        lb.shadowOffset = CGSizeMake(0, 1);
        lb.numberOfLines = 3; // v0.1.73: 三行滚动歌词
        lb.font = [UIFont systemFontOfSize:13];
        lb.userInteractionEnabled = NO;
        lb.hidden = NO;
        [npView addSubview:lb];
        objc_setAssociatedObject(npView, &kNPLyricKey, lb, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // v0.1.84: 给 label 自身也打标记。npHideSystemLyricLine 递归扫描子视图时按
        // objc_getAssociatedObject(sub, &kNPLyricKey) 跳过自己的歌词 label，但原来标记
        // 只挂在 npView 上、label 身上没有——单行歌词时 label.text 恰好等于当前歌词行，
        // 会被当成"系统那行"误隐藏，且 npUpdateLyricsText 从不改回 hidden，导致歌词永久消失。
        objc_setAssociatedObject(lb, &kNPLyricKey, @YES, OBJC_ASSOCIATION_RETAIN);
    } @catch (NSException *e) {}
}


// ---------- 挂层/摘层（由 CCVSBProbe 的 UIView didMoveToWindow hook 驱动） ----------
void CCVNPViewAttached(UIView *npView);
void CCVNPViewDetached(UIView *npView);
void CCVNPLayoutForView(UIView *npView);
void CCVNPSettingsChanged(void);

void CCVNPViewAttached(UIView *npView) {
    @try {
        if (objc_getAssociatedObject(npView, &kNPLayerAddedKey)) return;
        objc_setAssociatedObject(npView, &kNPLayerAddedKey, @YES, OBJC_ASSOCIATION_RETAIN);
        npEnsurePlayer();

        AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:gNPPlayer];
        layer.videoGravity = npGravity();
        layer.frame = (CGRect){CGPointZero, npView.bounds.size};
        layer.zPosition = -9999; // 压到 MRUNowPlayingView 所有内容子层之下
        [npView.layer insertSublayer:layer atIndex:0];
        objc_setAssociatedObject(npView, &kNPLayerObjKey, layer, OBJC_ASSOCIATION_RETAIN);
        [gNPViews addObject:npView];
        CCVLog(@"np-bg: 已铺视频层 %.0fx%.0f（实例数=%lu）",
               npView.bounds.size.width, npView.bounds.size.height,
               (unsigned long)gNPViews.count);

        // v0.1.56: 点击临时显示控件（跟播放显隐模式）+ 歌词标签
        if (!objc_getAssociatedObject(npView, &kNPTapKey)) {
            objc_setAssociatedObject(npView, &kNPTapKey, @YES, OBJC_ASSOCIATION_RETAIN);
            UITapGestureRecognizer *tg = [[UITapGestureRecognizer alloc] initWithTarget:[CCVNPTapHelper shared]
                                                                                action:@selector(peekTapped:)];
            tg.cancelsTouchesInView = NO; // 不影响系统按钮/长按展开
            tg.delegate = [CCVNPTapHelper shared]; // v0.1.79: 点系统按钮时跳过 peek
            [npView addGestureRecognizer:tg];
        }
        npEnsureLyricLabel(npView);
        npStartPoll();
        npApplyAll();

        gNPWantsPlaying = YES;
        if (gNPPlayer.items.count == 0) {
            npRebuildQueue(YES);
        } else {
            // v0.1.53: 停在片尾的 item 再 play 不前进也不触发通知（卡住暂停根因），
            // 挂载时主动检测并接下一条/重建
            if (npItemAtEnd(gNPPlayer.currentItem)) {
                CCVLog(@"np-bg: 挂载发现播放器停在片尾，主动接播");
                if (CCVPlayModeForModule(NP_MODULE_INDEX) == 0) {
                    npRebuildQueue(YES); // 固定模式走 looper 重建（断点钳制后从头播）
                } else {
                    npHandleItemEnd([NSNotification notificationWithName:AVPlayerItemDidPlayToEndTimeNotification
                                                                  object:gNPPlayer.currentItem]);
                }
            }
            [gNPPlayer play]; // AVPlayer 暂停后 play 自动从暂停位置继续
            // 延迟自检兜底：1.5s 后仍停在片尾（seek 到末尾等边缘）→ 再接一次
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (gNPWantsPlaying && gNPViews.count > 0 && npItemAtEnd(gNPPlayer.currentItem)) {
                    CCVLog(@"np-bg: 自检发现仍停在片尾，兜底接播");
                    if (CCVPlayModeForModule(NP_MODULE_INDEX) == 0) npRebuildQueue(YES);
                    else npHandleItemEnd([NSNotification notificationWithName:AVPlayerItemDidPlayToEndTimeNotification
                                                                       object:gNPPlayer.currentItem]);
                    [gNPPlayer play];
                }
            });
        }
    } @catch (NSException *e) {
        CCVLog(@"np-bg: attach 异常 %@", e);
    }
}

void CCVNPViewDetached(UIView *npView) {
    @try {
        if (!objc_getAssociatedObject(npView, &kNPLayerAddedKey)) return;
        objc_setAssociatedObject(npView, &kNPLayerAddedKey, nil, OBJC_ASSOCIATION_RETAIN);
        AVPlayerLayer *layer = objc_getAssociatedObject(npView, &kNPLayerObjKey);
        if ([layer isKindOfClass:[AVPlayerLayer class]]) [layer removeFromSuperlayer];
        objc_setAssociatedObject(npView, &kNPLayerObjKey, nil, OBJC_ASSOCIATION_RETAIN);
        [gNPViews removeObject:npView];
        if (gNPViews.count == 0) {
            gNPWantsPlaying = NO;
            npPauseAndSave(); // 关闭控制中心：暂停+存断点（重新打开自动续播）
            npStopPoll();
            CCVLog(@"np-bg: 全部实例离窗，暂停并记录断点");
        }
    } @catch (NSException *e) {
        CCVLog(@"np-bg: detach 异常 %@", e);
    }
}

// MRUNowPlayingView 布局变化（模块尺寸/展开横条）→ 同步视频层 frame
void CCVNPLayoutForView(UIView *npView) {
    @try {
        AVPlayerLayer *l = objc_getAssociatedObject(npView, &kNPLayerObjKey);
        if (![l isKindOfClass:[AVPlayerLayer class]]) return;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        l.frame = (CGRect){CGPointZero, npView.bounds.size};
        l.videoGravity = npGravity();
        [CATransaction commit];
    } @catch (NSException *e) {}
}

// 设置变更（素材/模式/显示模式/控件/歌词）→ 同步偏好 + 重建队列 + 刷新 gravity + 应用控件
void CCVNPSettingsChanged(void) {
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)CCVBundleID);
        if (!gNPPlayer) { npRefreshCfg(); return; }
        npUpdateGravity();
        npRebuildQueue(gNPWantsPlaying);
        npApplyAll();
        CCVLog(@"np-bg: 设置变更已重建队列并应用控件配置");
    } @catch (NSException *e) {
        CCVLog(@"np-bg: settingsChanged 异常 %@", e);
    }
}

// ---------- MRUNowPlayingView / 紧凑条 CellContentView 的 layoutSubviews 原地替换 ----------
// 不用 selector 交换（method_getInstanceMethod 沿继承链取 Method，交换会污染 UIView 基类），
// 改为保存原 imp + method_setImplementation 只改本类；类无自有实现时 addMethod 覆盖。
static IMP gNPOrigLayout = NULL;
static IMP gNPOrigStripLayout = NULL;
static IMP gNPOrigTimeLayout = NULL;

// 网格实例：同步视频层 frame + 应用控件显隐/布局
static void np_layoutSubviewsIMP(id self, SEL _cmd) {
    if (gNPOrigLayout) ((void (*)(id, SEL))gNPOrigLayout)(self, _cmd);
    @try {
        CCVNPLayoutForView(self);
        // v0.1.77: didMoveToWindow 的 attach 在部分场景不触发（日志实证无"已铺视频层"），
        // 导致歌词 label 不创建、轮询不更新。layout 一定触发，这里兜底纳入轮询+建歌词标签。
        [gNPViews addObject:self];
        npEnsureLyricLabel((UIView *)self);
        npApplyControls(self);
        npSuppressSysLyricLabels(); // v0.1.85: layout 后立刻压制系统歌词行，消除闪现
    } @catch (NSException *e) {}
}

// v0.1.77: 时间控件自己的 layoutSubviews——系统在这里会重设 MRUSlider 的 frame，
// 必须在它之后立即重新应用长度/粗细/颜色（父视图 hook 早于它，改完会被覆盖）。
static void np_timeLayoutIMP(id self, SEL _cmd) {
    if (gNPOrigTimeLayout) ((void (*)(id, SEL))gNPOrigTimeLayout)(self, _cmd);
    @try {
        gNPTimeLayoutCount++;
        static NSTimeInterval lastLog = 0;
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (now - lastLog > 10) {
            lastLog = now;
            CCVLog(@"np-bg: timeLayout hook 已触发 %d 次 cls=%@",
                   gNPTimeLayoutCount, NSStringFromClass([self class]));
        }
        npRefreshCfg();
        npApplyTimeStyle((UIView *)self);
    } @catch (NSException *e) {}
}

// 紧凑条实例：只应用控件显隐/布局（歌名/封面）
static void np_stripLayoutIMP(id self, SEL _cmd) {
    if (gNPOrigStripLayout) ((void (*)(id, SEL))gNPOrigStripLayout)(self, _cmd);
    @try {
        [gNPStripViews addObject:self];
        npApplyControls(self);
    } @catch (NSException *e) {}
}

static void npInstallLayoutImpl(Class cls, IMP replacement, IMP *origOut, const char *tag) {
    @try {
        SEL sel = @selector(layoutSubviews);
        Method own = class_getInstanceMethod(cls, sel);
        Method inherited = class_getInstanceMethod([cls superclass], sel);
        if (own && own != inherited) {
            // 类自有实现：原地替换，保存原 imp
            *origOut = method_getImplementation(own);
            method_setImplementation(own, replacement);
        } else {
            // 只有继承实现：给本类加覆盖，原实现走 UIView 的 layoutSubviews
            if (inherited) *origOut = method_getImplementation(inherited);
            class_addMethod(cls, sel, replacement, "v16@0:8");
        }
        CCVLog(@"np-bg: layout hook(%s) 已装到 %@", tag, NSStringFromClass(cls));
    } @catch (NSException *e) {
        CCVLog(@"np-bg: layout hook(%s) 失败 %@", tag, e);
    }
}

void CCVNPInstallLayoutHook(Class npClass) {
    npInstallLayoutImpl(npClass, (IMP)np_layoutSubviewsIMP, &gNPOrigLayout, "grid");
}

// 紧凑条（展开横条内容视图）：歌名/封面控件的显隐也生效（v0.1.56）
void CCVNPInstallStripHook(Class stripClass) {
    npInstallLayoutImpl(stripClass, (IMP)np_stripLayoutIMP, &gNPOrigStripLayout, "strip");
}

// v0.1.77: 时间控件 layout hook（长度/粗细/颜色在系统布局后重新应用）
void CCVNPInstallTimeHook(Class timeClass) {
    npInstallLayoutImpl(timeClass, (IMP)np_timeLayoutIMP, &gNPOrigTimeLayout, "time");
}
