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
#import "CCVideoPrefs.h"

#define NP_MODULE_INDEX 9 // 模块只有 1~8，9 不冲突（素材库 nowPlaying 同款）

static AVQueuePlayer *gNPPlayer = nil;
static AVPlayerLooper *gNPLooper = nil;
static NSHashTable *gNPViews = nil; // 已铺层的 MRUNowPlayingView（weak，不延长生命周期）
static NSArray<NSString *> *gNPPlayNames = nil;
static BOOL gNPWantsPlaying = NO;  // 任一实例挂窗=YES，全部离窗=NO
static id gNPItemEndObserver = nil;
static id gNPFailObserver = nil;
static const char kNPLayerAddedKey;
static const char kNPLayerObjKey;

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
        if (!curName || gNPPlayer.currentItem != ended) return; // 别的/已被替换的 item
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

// 设置变更（素材/模式/显示模式）→ 同步偏好 + 重建队列 + 刷新 gravity
void CCVNPSettingsChanged(void) {
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)CCVBundleID);
        if (!gNPPlayer) return;
        npUpdateGravity();
        npRebuildQueue(gNPWantsPlaying);
        CCVLog(@"np-bg: 设置变更已重建队列");
    } @catch (NSException *e) {
        CCVLog(@"np-bg: settingsChanged 异常 %@", e);
    }
}

// ---------- MRUNowPlayingView layoutSubviews 原地替换 ----------
// 不用 selector 交换（method_getInstanceMethod 沿继承链取 Method，交换会污染 UIView 基类），
// 改为保存原 imp + method_setImplementation 只改本类；类无自有实现时 addMethod 覆盖。
static IMP gNPOrigLayout = NULL;

static void np_layoutSubviewsIMP(id self, SEL _cmd) {
    if (gNPOrigLayout) ((void (*)(id, SEL))gNPOrigLayout)(self, _cmd);
    @try {
        CCVNPLayoutForView(self);
    } @catch (NSException *e) {}
}

void CCVNPInstallLayoutHook(Class npClass) {
    @try {
        SEL sel = @selector(layoutSubviews);
        Method own = class_getInstanceMethod(npClass, sel);
        Method inherited = class_getInstanceMethod([npClass superclass], sel);
        if (own && own != inherited) {
            // 类自有实现：原地替换，保存原 imp
            gNPOrigLayout = method_getImplementation(own);
            method_setImplementation(own, (IMP)np_layoutSubviewsIMP);
        } else {
            // 只有继承实现：给本类加覆盖，原实现走 UIView 的 layoutSubviews
            if (inherited) gNPOrigLayout = method_getImplementation(inherited);
            class_addMethod(npClass, sel, (IMP)np_layoutSubviewsIMP, "v16@0:8");
        }
        CCVLog(@"np-bg: layout hook 已装到 %@", NSStringFromClass(npClass));
    } @catch (NSException *e) {
        CCVLog(@"np-bg: layout hook 失败 %@", e);
    }
}
