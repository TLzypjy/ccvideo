// SpringBoard 侧助手（v0.1.47 恢复注入，v0.1.48 探测增强）：
// (1) 监听 Darwin 通知同步模块 bundle（原逻辑保留，与设置页 CCVSyncPendingBundles 幂等共存）
// (2) NowPlaying 模块视图探测：
//     v0.1.47 只 hook UIViewController 生命周期——实测没日志（播放控制模块是纯 UIView 组装，
//     不走 VC 的 viewDidAppear）。v0.1.48 改为同时 hook UIView didMoveToWindow：
//     类名命中的 view 一挂窗就延迟 dump 其整个 window 视图树，拿完整层级。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdlib.h>

// 从 tweak 自身 dylib 加载路径推导 jbroot（rootless=/var/jb，roothide=随机 jbroot，通用）
static NSString *CCVJBRoot(void) {
    Dl_info info;
    if (dladdr((void *)&CCVJBRoot, &info) && info.dli_fname) {
        NSString *selfPath = [NSString stringWithUTF8String:info.dli_fname];
        NSString *marker = @"/Library/MobileSubstrate/DynamicLibraries/";
        NSRange r = [selfPath rangeOfString:marker];
        if (r.location != NSNotFound && r.location > 0) {
            return [selfPath substringToIndex:r.location];
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:@"/var/jb"]) return @"/var/jb"; // rootless 兜底
    return @"/var/jb";
}

// ---------- bundle 同步（原逻辑） ----------
static void CCVSBNotifyCallback(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        CFPreferencesAppSynchronize((__bridge CFStringRef)@"com.wuba.ccvideo");
        NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:@"com.wuba.ccvideo"];
        NSInteger max = [ud integerForKey:@"MaxModules"];
        if (max < 1) max = 1;
        if (max > 8) max = 8;

        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *root = CCVJBRoot();
        NSString *ccDir = [root stringByAppendingPathComponent:@"Library/ControlCenter/Bundles"];
        NSString *pendDir = [root stringByAppendingPathComponent:@"Library/CCVideoPendingBundles"];
        NSString *firstErr = nil;
        BOOL copied = NO, removed = NO;
        for (int n = 2; n <= max; n++) {
            NSString *bundleName = [NSString stringWithFormat:@"CCVideo%d.bundle", n];
            NSString *dst = [ccDir stringByAppendingPathComponent:bundleName];
            if ([fm fileExistsAtPath:dst]) continue;
            NSString *src = [pendDir stringByAppendingPathComponent:bundleName];
            if (![fm fileExistsAtPath:src]) continue;
            NSError *err = nil;
            if ([fm copyItemAtPath:src toPath:dst error:&err]) {
                copied = YES;
                NSLog(@"[CCVideoSBS] copied %@ (载入需下次注销)", bundleName);
            } else {
                firstErr = [NSString stringWithFormat:@"拷贝%@: %@", bundleName, err.localizedDescription];
                NSLog(@"[CCVideoSBS] copy %@ failed: %@", bundleName, err);
            }
        }
        for (int n = max + 1; n <= 8; n++) {
            NSString *bundleName = [NSString stringWithFormat:@"CCVideo%d.bundle", n];
            NSString *dst = [ccDir stringByAppendingPathComponent:bundleName];
            if (![fm fileExistsAtPath:dst]) continue;
            NSError *err = nil;
            if ([fm removeItemAtPath:dst error:&err]) {
                removed = YES;
                NSLog(@"[CCVideoSBS] removed %@ (同步需下次注销)", bundleName);
            } else {
                firstErr = [NSString stringWithFormat:@"清理%@: %@", bundleName, err.localizedDescription];
                NSLog(@"[CCVideoSBS] remove %@ failed: %@", bundleName, err);
            }
        }
        NSUserDefaults *diag = [[NSUserDefaults alloc] initWithSuiteName:@"com.wuba.ccvideo"];
        [diag setObject:[NSString stringWithFormat:@"已注入 %@ 拷%d清%d jbroot=%@",
                         [NSDate date], copied ? 1 : 0, removed ? 1 : 0, root]
                 forKey:@"SBSDiag"];
        if (firstErr) [diag setObject:firstErr forKey:@"SBSError"];
        else [diag removeObjectForKey:@"SBSError"];
        [diag synchronize];
    });
}

// ---------- NowPlaying 视图探测（v0.1.48：UIView + UIViewController 双 hook） ----------
#define CCV_PROBE_MAX_SEGMENTS 12
static int gCCVProbeCount = 0;
static NSMutableSet *gCCVDumpedKeys;   // 按 "UIView:类名" / "VC:类名" 去重
static NSMutableSet *gCCVDumpedWins;   // 已 dump 过的 window（NSValue 指针），防同窗重复刷爆

static void CCVProbeAppendLog(NSString *text) {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        // 主路径 Documents；SB 沙盒若拦截则退到 /var/mobile/Library/CCVideo（deb 已放开权限）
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
                NSLog(@"[CCVideoSBS] probe log written to %@", path);
                return;
            } @catch (NSException *e) {
                NSLog(@"[CCVideoSBS] probe write %@ failed: %@", path, e);
            }
        }
        NSLog(@"[CCVideoSBS] probe log ALL paths failed");
    } @catch (NSException *e) {
        NSLog(@"[CCVideoSBS] probe log write failed: %@", e);
    }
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

// 统一入口：命中类 → 延迟 dump 其 window 全树（每个 window 只 dump 一次）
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
                if (![win isKeyWindow] && win.window == nil) {
                    CCVProbeAppendLog([NSString stringWithFormat:@"[探测#%d] %@ 转瞬即逝 window 已销毁\n", n, cls]);
                    return;
                }
                NSMutableString *out = [NSMutableString stringWithFormat:
                    @"\n===== 探测#%d %s 触发:%@(%@) 视图frame=%@ =====\n",
                    n, __TIME__, kind, cls, NSStringFromCGRect(hitFrame)];
                CCVDumpView(win, 0, out);
                CCVProbeAppendLog(out);
            } @catch (NSException *e) {
                CCVProbeAppendLog([NSString stringWithFormat:@"[探测异常] %@\n", e]);
            }
        });
    } @catch (NSException *e) {
        NSLog(@"[CCVideoSBS] probe schedule failed: %@", e);
    }
}

// UIView hook：播放控制模块是纯 UIView 组装，挂窗时机是唯一可靠入口
@interface UIView (CCVProbe)
@end
@implementation UIView (CCVProbe)
- (void)ccv_didMoveToWindow {
    [self ccv_didMoveToWindow];
    @try {
        if (!self.window) return;
        NSString *cls = NSStringFromClass([self class]);
        if (!CCVProbeNameInteresting(cls)) return;
        CCVProbeSchedule(self, @"UIView", cls);
    } @catch (NSException *e) {
        NSLog(@"[CCVideoSBS] probe view failed: %@", e);
    }
}
@end

// UIViewController hook 保留（万一某些模块走 VC）
@interface UIViewController (CCVProbe)
@end
@implementation UIViewController (CCVProbe)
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

static void CCVSwizzleInstanceMethod(Class cls, SEL originalSelector, SEL swizzledSelector) {
    Method originalMethod = class_getInstanceMethod(cls, originalSelector);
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

__attribute__((constructor)) static void CCVideoSBSInit(void) {
    // v0.1.49: 注入标记——constructor 一执行就写一行，装完重启桌面即可确认注入是否生效
    CCVProbeAppendLog([NSString stringWithFormat:@"[SBS] 注入成功 constructor %@ (%s)\n", [NSDate date], __TIME__]);

    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    CCVSBNotifyCallback,
                                    CFSTR("com.wuba.ccvideo/SettingsChanged"),
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    // 启动时同步一次（兜底上次注销前未完成拷贝 / deb 升级后补齐）
    dispatch_async(dispatch_get_main_queue(), ^{
        CFPreferencesAppSynchronize((__bridge CFStringRef)@"com.wuba.ccvideo");
        CCVSBNotifyCallback(NULL, NULL, NULL, NULL, NULL);
    });

    // 视图探测 swizzle（UIView 为主、VC 为辅）
    CCVSwizzleInstanceMethod([UIView class],
                             @selector(didMoveToWindow), @selector(ccv_didMoveToWindow));
    CCVSwizzleInstanceMethod([UIViewController class],
                             @selector(viewDidAppear:), @selector(ccv_viewDidAppear:));

    // 兜底说明：90 秒后未命中任何类，写提示（注入未生效 / 未下拉 CC / 无媒体在播）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CCVProbeEnsureSets();
        if (gCCVDumpedKeys.count == 0) {
            CCVProbeAppendLog(@"\n[兜底] 注入后 90 秒内未命中任何 NowPlaying/CCUI 类："
                               @"请确认已下拉控制中心且当前有媒体在播放。\n");
        }
    });
}
