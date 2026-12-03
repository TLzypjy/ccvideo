// SpringBoard 侧助手（v0.1.47 恢复注入）：
// (1) 监听 Darwin 通知同步模块 bundle（原逻辑保留，与设置页 CCVSyncPendingBundles 幂等共存）
// (2) NowPlaying 模块视图探测：swizzle UIViewController viewDidAppear:/viewDidLayoutSubviews，
//     对类名命中的 VC dump 完整视图树到 /var/mobile/Documents/CCVideo_np_probe.txt，
//     供实现"播放控制视频背景"前摸清控制中心模块的视图结构。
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

// ---------- NowPlaying 视图探测 ----------
static int gCCVProbeCount = 0;   // 全局段数上限
#define CCV_PROBE_MAX_SEGMENTS 24
static const char kCCVProbedKey; // 每 VC 去重（关联对象）

static void CCVProbeAppendLog(NSString *text) {
    @try {
        NSString *path = @"/var/mobile/Documents/CCVideo_np_probe.txt";
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if ([attrs fileSize] > 300 * 1024) [fm removeItemAtPath:path error:nil];
        if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!h) return;
        [h seekToEndOfFile];
        [h writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    } @catch (NSException *e) {
        NSLog(@"[CCVideoSBS] probe log write failed: %@", e);
    }
}

static void CCVDumpView(UIView *v, int depth, NSMutableString *out) {
    if (!v || depth > 14) return;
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
        if (img) [line appendFormat:@" image=%@x%.0f", NSStringFromClass([img class]), img.size.width];
    }
    [out appendFormat:@"%@\n", line];
    for (UIView *s in [v subviews]) CCVDumpView(s, depth + 1, out);
    if (depth <= 2) {
        // 顶层顺带列出独立子层（如直接挂在 layer 上的效果层）
        for (CALayer *l in [v.layer sublayers]) {
            if (![l isKindOfClass:[CALayer class]] || l.delegate) continue;
            [out appendFormat:@"%@  [sublayer] %@ frame=%@\n",
                [@"| " stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
                NSStringFromClass([l class]), NSStringFromCGRect(l.frame)];
        }
    }
}

static BOOL CCVProbeNameInteresting(NSString *cls) {
    if (!cls) return NO;
    return [cls containsString:@"NowPlaying"] || [cls containsString:@"NPB"]
        || [cls containsString:@"CCUIModule"] || [cls containsString:@"SBCC"]
        || [cls containsString:@"ControlCenter"];
}

static void CCVProbeCheck(id selfVC, NSString *phase) {
    @try {
        UIViewController *vc = selfVC;
        if (!vc || !vc.view) return;
        if (objc_getAssociatedObject(vc, &kCCVProbedKey)) return; // 每个 VC 只 dump 一次
        NSString *cls = NSStringFromClass([vc class]);
        NSString *vcls = NSStringFromClass([vc.view class]);
        if (!CCVProbeNameInteresting(cls) && !CCVProbeNameInteresting(vcls)) return;
        objc_setAssociatedObject(vc, &kCCVProbedKey, @YES, OBJC_ASSOCIATION_RETAIN);
        if (gCCVProbeCount >= CCV_PROBE_MAX_SEGMENTS) return;
        // 延迟 dump：等一轮布局完成，frame 才有参考价值
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                if (!vc.view.window) { // 已滑走就不 dump 了
                    CCVProbeAppendLog([NSString stringWithFormat:@"[探测] %@ 转瞬即逝未入窗口\n", cls]);
                    return;
                }
                gCCVProbeCount++;
                NSMutableString *out = [NSMutableString stringWithFormat:
                    @"\n===== 探测#%d %@ (%s) =====\nVC=%@ view=%@ vcFrame=%@\n",
                    gCCVProbeCount, phase, __TIME__, cls, vcls,
                    NSStringFromCGRect(vc.view.frame)];
                CCVDumpView(vc.view, 0, out);
                CCVProbeAppendLog(out);
            } @catch (NSException *e) {
                CCVProbeAppendLog([NSString stringWithFormat:@"[探测异常] %@\n", e]);
            }
        });
    } @catch (NSException *e) {
        NSLog(@"[CCVideoSBS] probe check failed: %@", e);
    }
}

@interface UIViewController (CCVProbe)
@end
@implementation UIViewController (CCVProbe)
- (void)ccv_viewDidAppear:(BOOL)animated {
    [self ccv_viewDidAppear:animated];
    CCVProbeCheck(self, @"viewDidAppear");
}
- (void)ccv_viewDidLayoutSubviews {
    [self ccv_viewDidLayoutSubviews];
    CCVProbeCheck(self, @"layout");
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

    // 视图探测 swizzle
    CCVSwizzleInstanceMethod([UIViewController class],
                             @selector(viewDidAppear:), @selector(ccv_viewDidAppear:));
    CCVSwizzleInstanceMethod([UIViewController class],
                             @selector(viewDidLayoutSubviews), @selector(ccv_viewDidLayoutSubviews));

    // 兜底说明：90 秒后仍未命中任何类，写一条"注入可能未生效"提示
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gCCVProbeCount == 0) {
            CCVProbeAppendLog(@"\n[兜底] 注入后 90 秒内未命中任何 NowPlaying/CCUIModule 类："
                               @"请确认已下拉控制中心且当前有媒体在播放（播放控制模块才会出现）。\n");
        }
    });
}
