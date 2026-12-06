// CCVideo.bundle 侧探测（v0.1.50）：
// 模块 bundle 被 CCSupport 直接 dlopen 进 SpringBoard 进程——视频能播、SB 侧日志能写
// 都是实证。把 NowPlaying 视图探测放进 bundle，绕开 CCVideoSBS.dylib 的
// MobileSubstrate 注入（用户环境实测无 /var/jb/Library/MobileSubstrate 目录，dylib 不生效）。
// 探测只写日志不铺视频，铺视频的 hook 确认视图结构后另行加入。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "CCVideoPrefs.h"

// 播放控制视频背景（CCVNPBackground.m 实现，v0.1.52）
void CCVNPViewAttached(UIView *npView);
void CCVNPViewDetached(UIView *npView);
void CCVNPSettingsChanged(void);
void CCVNPInstallLayoutHook(Class npClass);
void CCVNPInstallStripHook(Class stripClass); // v0.1.56 紧凑条控件显隐
void CCVNPInstallTimeHook(Class timeClass);   // v0.1.77 时间条样式
void CCVNPSetSelfDrawnActive(BOOL active);    // v0.2.2 自绘模块让位开关（跨 bundle）

static void CCVNPDarwinCallback(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // v0.2.2: 自绘模块与旧 MRU hook 分属两份独立二进制，全局变量不共享，
        // 改用偏好键 + Darwin 通知同步"自绘接管"开关。
        if (name && CFStringCompare(name, (__bridge CFStringRef)CCVDarwinSelfDrawnChanged, 0)
            == kCFCompareEqualTo) {
            CCVNPSetSelfDrawnActive([[CCVPrefs() objectForKey:@"NPSelfDrawnActive"] boolValue]);
            return;
        }
        CCVNPSettingsChanged();
    });
}

static Class gNPViewClass = nil; // MRUNowPlayingView，懒查找

#define CCV_PROBE_MAX_SEGMENTS 24
static int gCCVProbeCount = 0;
static NSMutableSet *gCCVDumpedKeys;
static NSMutableSet *gCCVDumpedWins;

static void CCVProbeAppendLog(NSString *text) {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *candidates = @[
            @"/var/mobile/Documents/CCVideo_np_probe.txt",
            @"/var/mobile/Library/CCVideo/CCVideo_np_probe.txt",
        ];
        for (NSString *path in candidates) {
            @try {
                NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
                if ([attrs fileSize] > 2 * 1024 * 1024) [fm removeItemAtPath:path error:nil];
                if (![fm fileExistsAtPath:path]) {
                    if (![fm createFileAtPath:path contents:nil attributes:nil]) continue;
                }
                NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
                if (!h) continue;
                [h seekToEndOfFile];
                [h writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
                [h closeFile];
                return;
            } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
}

// 写指定路径（v0.1.54 控件结构日志用）；失败静默
static void CCVProbeAppendLog2(NSString *text, NSString *path) {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if ([attrs fileSize] > 300 * 1024) [fm removeItemAtPath:path error:nil];
        if (![fm fileExistsAtPath:path]) {
            if (![fm createFileAtPath:path contents:nil attributes:nil]) return;
        }
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!h) return;
        [h seekToEndOfFile];
        [h writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    } @catch (NSException *e) {}
}

static void CCVDumpView(UIView *v, int depth, NSMutableString *out) {
    if (!v || depth > 18) return;
    NSMutableString *line = [NSMutableString string];
    for (int i = 0; i < depth; i++) [line appendString:@"| "];
    [line appendFormat:@"%@ frame=%@ hidden=%d alpha=%.2f layer=%@",
        NSStringFromClass([v class]), NSStringFromCGRect(v.frame),
        v.isHidden ? 1 : 0, v.alpha, NSStringFromClass([v.layer class])];
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = [(UILabel *)v text];
        if (t.length) [line appendFormat:@" text=%@", t];
    } else if ([v isKindOfClass:[UIImageView class]]) {
        UIImage *img = [(UIImageView *)v image];
        if (img) [line appendFormat:@" image=%.0fx%.0f", img.size.width, img.size.height];
    }
    [out appendFormat:@"%@\n", line];
    for (UIView *s in [v subviews]) CCVDumpView(s, depth + 1, out);
}

static void CCVProbeEnsureSets(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gCCVDumpedKeys = [NSMutableSet new];
        gCCVDumpedWins = [NSMutableSet new];
    });
}

static BOOL CCVProbeMarkKey(NSString *key) {
    CCVProbeEnsureSets();
    if ([gCCVDumpedKeys containsObject:key]) return NO;
    [gCCVDumpedKeys addObject:key];
    return YES;
}

static BOOL CCVProbeNameInteresting(NSString *cls) {
    if (!cls) return NO;
    return [cls containsString:@"NowPlaying"] || [cls containsString:@"NPB"]
        || [cls containsString:@"CCUIModule"] || [cls containsString:@"SBCC"]
        || [cls containsString:@"ControlCenter"] || [cls containsString:@"CCUI"];
}

static void CCVProbeSchedule(UIView *hitView, NSString *kind, NSString *cls) {
    @try {
        UIWindow *win = hitView.window;
        if (!win) return;
        NSString *key = [NSString stringWithFormat:@"%@:%@", kind, cls];
        BOOL newKey = CCVProbeMarkKey(key);
        NSValue *winKey = [NSValue valueWithNonretainedObject:win];
        BOOL newWin = ![gCCVDumpedWins containsObject:winKey];
        if (!newKey && !newWin) return;
        [gCCVDumpedWins addObject:winKey];
        if (gCCVProbeCount >= CCV_PROBE_MAX_SEGMENTS) return;
        int n = ++gCCVProbeCount;
        CGRect hitFrame = hitView.frame;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                NSMutableString *out = [NSMutableString stringWithFormat:
                    @"\n===== 探测#%d %@ 触发:%@(%@) 视图frame=%@ =====\n",
                    n, [NSDate date], kind, cls, NSStringFromCGRect(hitFrame)];
                CCVDumpView(win, 0, out);
                CCVProbeAppendLog(out);
            } @catch (NSException *e) {
                CCVProbeAppendLog([NSString stringWithFormat:@"[探测异常] %@\n", e]);
            }
        });
    } @catch (NSException *e) {}
}

// v0.1.54: 播放控制子控件结构探测——MRUNowPlayingView 子树逐层类名/frame/hidden/alpha
// + 每层 AutoLayout 约束（控件位置/大小调整需要知道系统怎么布局的），写独立文件
// /var/mobile/Documents/CCVideo_np_ctrl.txt（按尺寸签名去重，每种形态只 dump 一次）
static NSMutableSet *gCCVCtrlDumped = nil;

static void CCVCtrlDumpView(UIView *v, int depth, NSMutableString *out, int *lines) {
    if (!v || depth > 14 || *lines > 500) return;
    NSMutableString *line = [NSMutableString string];
    for (int i = 0; i < depth; i++) [line appendString:@"| "];
    [line appendFormat:@"%@ frame=%@ hidden=%d alpha=%.2f",
        NSStringFromClass([v class]), NSStringFromCGRect(v.frame),
        v.isHidden ? 1 : 0, v.alpha];
    [out appendFormat:@"%@\n", line]; (*lines)++;
    // 该视图直接持有的约束（相对兄弟/父视图的位置与大小来源）
    for (NSLayoutConstraint *c in v.constraints) {
        if (*lines > 500) break;
        NSString *f = c.firstItem && [c.firstItem isKindOfClass:[UIView class]]
            ? NSStringFromClass([c.firstItem class]) : @"?";
        NSString *s = c.secondItem && [c.secondItem isKindOfClass:[UIView class]]
            ? NSStringFromClass([c.secondItem class]) : (c.secondItem ? @"superview" : @"-");
        [out appendFormat:@"|   ↳ %@.%ld %@ %@.%ld *%.2f + %.1f pri=%.0f\n",
            f, (long)c.firstAttribute,
            c.relation == NSLayoutRelationEqual ? @"==" : (c.relation == NSLayoutRelationGreaterThanOrEqual ? @">=" : @"<="),
            s, (long)c.secondAttribute, c.multiplier, c.constant, c.priority];
        (*lines)++;
    }
    for (UIView *s in [v subviews]) CCVCtrlDumpView(s, depth + 1, out, lines);
}

static void CCVNPDumpControlsIfNeeded(UIView *npView) {
    @try {
        if (!npView.window) return;
        if (!gCCVCtrlDumped) gCCVCtrlDumped = [NSMutableSet new];
        NSString *sig = [NSString stringWithFormat:@"%.0fx%.0f",
                         npView.bounds.size.width, npView.bounds.size.height];
        if ([gCCVCtrlDumped containsObject:sig]) return;
        [gCCVCtrlDumped addObject:sig];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                if (!npView.window) return;
                int lines = 0;
                NSMutableString *out = [NSMutableString stringWithFormat:
                    @"\n===== 播放控制子控件结构 %@ (%.0fx%.0f) =====\n",
                    [NSDate date], npView.bounds.size.width, npView.bounds.size.height];
                CCVCtrlDumpView(npView, 0, out, &lines);
                CCVProbeAppendLog2(out, @"/var/mobile/Documents/CCVideo_np_ctrl.txt");
            } @catch (NSException *e) {}
        });
    } @catch (NSException *e) {}
}


@implementation UIView (CCVBundleProbe)
- (void)ccv_didMoveToWindow {
    [self ccv_didMoveToWindow];
    @try {
        // v0.1.52: 播放控制模块视图（MRUNowPlayingView）挂窗=铺视频背景并播放；
        // 离窗=摘除计数归零后暂停存断点（关闭 CC 暂停、打开 CC 续播）
        if (!gNPViewClass) gNPViewClass = NSClassFromString(@"MRUNowPlayingView");
        if (gNPViewClass && [self isKindOfClass:gNPViewClass]) {
            if (self.window) {
                CCVNPViewAttached(self);
                CCVNPDumpControlsIfNeeded(self); // v0.1.54: 子控件结构探测
            }
            else CCVNPViewDetached(self);
            return;
        }
        if (!self.window) return;
        NSString *cls = NSStringFromClass([self class]);
        if (!CCVProbeNameInteresting(cls)) return;
        CCVProbeSchedule(self, @"UIView", cls);
    } @catch (NSException *e) {}
}
// v0.1.51: 模块集合视图布局 hook——CC 展开后模块列表变化（NowPlaying 模块出现/消失）
// 时 dump 模块列表子树，不依赖模块类名（不管 NowPlaying 视图类叫什么都能抓到）
static const char kCCVCollSigKey;
- (void)ccv_collLayout {
    [self ccv_collLayout];
    @try {
        if (!self.window || self.bounds.size.height <= 100) return; // 只看展开状态
        // 用当前 cells 的类集合做签名：变化才 dump（避免每帧刷爆）
        NSMutableString *sig = [NSMutableString string];
        for (UIView *s in self.subviews) [sig appendFormat:@"%@,", NSStringFromClass([s class])];
        NSString *last = objc_getAssociatedObject(self, &kCCVCollSigKey);
        if ([sig isEqualToString:last]) return;
        objc_setAssociatedObject(self, &kCCVCollSigKey, [sig copy], OBJC_ASSOCIATION_RETAIN);
        CCVProbeSchedule(self, @"模块列表", [NSString stringWithFormat:@"CCUIModuleCollectionView[%@]", sig]);
    } @catch (NSException *e) {}
}
@end

@interface UIViewController (CCVBundleProbe)
@end
@implementation UIViewController (CCVBundleProbe)
- (void)ccv_viewDidAppear:(BOOL)animated {
    [self ccv_viewDidAppear:animated];
    @try {
        if (!self.view) return;
        NSString *cls = NSStringFromClass([self class]);
        if (!CCVProbeNameInteresting(cls)) return;
        CCVProbeSchedule(self.view, @"VC", cls);
    } @catch (NSException *e) {}
}
@end

static void CCVSwizzleInstanceMethod(Class cls, SEL originalSelector, SEL swizzledSelector) {    Method originalMethod = class_getInstanceMethod(cls, originalSelector);
    Method swizzledMethod = class_getInstanceMethod(cls, swizzledSelector);
    if (!originalMethod || !swizzledMethod) return;
    BOOL added = class_addMethod(cls, originalSelector,
                                 method_getImplementation(swizzledMethod),
                                 method_getTypeEncoding(originalMethod));
    if (added) {
        class_replaceMethod(cls, swizzledSelector,
                            method_getImplementation(originalMethod),
                            method_getTypeEncoding(originalMethod));
    } else {
        method_exchangeImplementations(originalMethod, swizzledMethod);
    }
}

__attribute__((constructor)) static void CCVBundleProbeInit(void) {
    NSString *proc = [NSProcessInfo processInfo].processName ?: @"";
    // 只在 SpringBoard 里启用（bundle 二进制也可能被设置进程加载做素材管理，不能在那边 swizzle）
    if (![proc containsString:@"SpringBoard"] && ![proc containsString:@"Springboard"]) return;

    CCVProbeAppendLog([NSString stringWithFormat:
        @"[bundle] 探测已加载 process=%@ %@\n", proc, [NSDate date]]);

    CCVSwizzleInstanceMethod([UIView class],
                             @selector(didMoveToWindow), @selector(ccv_didMoveToWindow));
    CCVSwizzleInstanceMethod([UIViewController class],
                             @selector(viewDidAppear:), @selector(ccv_viewDidAppear:));
    // v0.1.51: 模块集合视图（运行时类，SB 进程内才存在）——展开面板的模块列表变化入口
    Class collCls = NSClassFromString(@"CCUIModuleCollectionView");
    if (collCls) {
        CCVSwizzleInstanceMethod(collCls, @selector(layoutSubviews), @selector(ccv_collLayout));
    } else {
        CCVProbeAppendLog(@"[bundle] 未找到 CCUIModuleCollectionView（布局 hook 跳过）\n");
    }

    // v0.1.52: 播放控制模块视频背景——布局 hook + 设置变更监听
    Class npCls = NSClassFromString(@"MRUNowPlayingView");
    if (npCls) {
        CCVNPInstallLayoutHook(npCls);
    } else {
        CCVProbeAppendLog(@"[bundle] 未找到 MRUNowPlayingView（背景 hook 跳过）\n");
    }
    // v0.1.56: 紧凑条内容视图——歌名/封面显隐也生效
    Class stripCls = NSClassFromString(@"MRUNowPlayingCellContentView");
    if (stripCls) {
        CCVNPInstallStripHook(stripCls);
    } else {
        CCVProbeAppendLog(@"[bundle] 未找到 MRUNowPlayingCellContentView（紧凑条 hook 跳过）\n");
    }
    // v0.1.77: 时间控件——系统布局会重设进度条 frame，装 hook 在其后重新应用长度/粗细/颜色
    Class timeCls = NSClassFromString(@"MRUNowPlayingTimeControlsView");
    if (timeCls) {
        CCVNPInstallTimeHook(timeCls);
    } else {
        CCVProbeAppendLog(@"[bundle] 未找到 MRUNowPlayingTimeControlsView（时间条 hook 跳过）\n");
    }
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    CCVNPDarwinCallback,
                                    (__bridge CFStringRef)CCVDarwinSettingsChanged,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    // v0.2.2: 自绘模块挂/离窗时通知旧 hook 让位（偏好键 NPSelfDrawnActive）
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    CCVNPDarwinCallback,
                                    (__bridge CFStringRef)CCVDarwinSelfDrawnChanged,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CCVProbeEnsureSets();
        if (gCCVDumpedKeys.count == 0) {
            CCVProbeAppendLog(@"\n[兜底] 加载后 90 秒未命中任何 NowPlaying/CCUI 类："
                               @"请下拉控制中心且确保有媒体在播放。\n");
        }
    });
}
