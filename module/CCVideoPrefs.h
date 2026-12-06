#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// ---------- 常量 ----------
FOUNDATION_EXPORT NSString * const CCVBundleID;
FOUNDATION_EXPORT NSString * const CCVLibraryRoot;   // /var/mobile/Library/CCVideo
FOUNDATION_EXPORT NSString * const CCVVideoDir;      // .../Video
FOUNDATION_EXPORT NSString * const CCVThumbDir;      // .../Thumb
FOUNDATION_EXPORT NSString * const CCVLyricsDir;     // .../Lyrics（播放控制歌词 .lrc 文件）

// 偏好键
FOUNDATION_EXPORT NSString * const CCVKeySelectedVideo; // 选中的视频文件名
FOUNDATION_EXPORT NSString * const CCVKeyPortraitW;     // 竖屏宽
FOUNDATION_EXPORT NSString * const CCVKeyPortraitH;     // 竖屏高
FOUNDATION_EXPORT NSString * const CCVKeyLandscapeW;    // 横屏宽
FOUNDATION_EXPORT NSString * const CCVKeyLandscapeH;    // 横屏高
FOUNDATION_EXPORT NSString * const CCVKeyAspectFill;    // 画面填充模式（旧版，仅迁移用）
FOUNDATION_EXPORT NSString * const CCVKeyDisplayMode;   // 显示模式 0=裁切填满 1=完整适应(模糊背景) 2=拉伸填满（全局，适用所有模块）
FOUNDATION_EXPORT NSString * const CCVKeyMaxModules;    // 已创建模块数（1~8）
FOUNDATION_EXPORT NSString * const CCVKeyPlayMode;      // 播放模式（每模块）0=固定 1=随机 2=顺序
FOUNDATION_EXPORT NSString * const CCVKeySelectedList;  // 多素材选中列表（每模块，NSArray<NSString*>）
FOUNDATION_EXPORT NSString * const CCVKeyNPSizeW;       // 自绘播放控制模块宽度（1~4 格，默认 4）
FOUNDATION_EXPORT NSString * const CCVKeyNPSizeH;       // 自绘播放控制模块高度（1~4 格，默认 2）

// Darwin 通知
FOUNDATION_EXPORT NSString * const CCVDarwinSettingsChanged;                  // 本插件：设置变更
FOUNDATION_EXPORT NSString * const CCVDarwinReloadSizes;                      // CCSupport：重新上报模块尺寸
FOUNDATION_EXPORT NSString * const CCVDarwinSelfDrawnChanged;                 // 自绘模块挂/离窗：通知旧 MRU hook 让位

// ---------- 工具 ----------
NSUserDefaults *CCVPrefs(void);
void CCVEnsureDirs(void);
void CCVPostDarwin(NSString *name);
void CCVPostSizeChange(void);          // SettingsChanged + ReloadSizes

// 调试日志：追加写 /var/mobile/Library/CCVideo/log.txt（>300KB 自动重建），同时 NSLog
void CCVLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

// ---------- 多模块 ----------
#define CCV_MAX_MODULES 8
NSUInteger CCVMaxModules(void);                          // 已创建模块数，1~8
void CCVSetMaxModules(NSUInteger n);
NSString *CCVKeyForModule(NSString *baseKey, NSUInteger moduleIndex); // 模块 1 = 原键（兼容旧数据）
NSInteger CCVDisplayMode(void);                          // 全局显示模式，0~2（自动从旧画面填充键迁移）
NSString *CCVSelectedVideoNameForModule(NSUInteger moduleIndex);
void CCVSetSelectedVideo(NSString *name, NSUInteger moduleIndex);
// 播放模式：0=固定（单选，蓝点） 1=随机 2=顺序（多选，绿点）
NSInteger CCVPlayModeForModule(NSUInteger moduleIndex);
void CCVSetPlayMode(NSInteger mode, NSUInteger moduleIndex);
// 多素材选中列表（随机 mode=1 / 顺序 mode=2 各自独立存储，互不干扰；固定 mode=0 用单选）
NSArray<NSString *> *CCVSelectedListForModule(NSUInteger moduleIndex, NSInteger mode);
void CCVSetSelectedList(NSArray<NSString *> *names, NSUInteger moduleIndex, NSInteger mode);
BOOL CCVListContainsVideo(NSString *name, NSUInteger moduleIndex, NSInteger mode);
void CCVToggleVideoInList(NSString *name, NSUInteger moduleIndex, NSInteger mode); // 加/删，返回后可读列表
NSUInteger CCVSizeForModule(NSString *baseKey, NSUInteger moduleIndex); // 读取并钳位 1~4

// 模块 bundle 同步：把 PendingBundles 里缺失的拷入 ControlCenter/Bundles，
// 并清掉超出 MaxModules 的多余 bundle。返回 YES 表示有文件变更；失败时 *outError 带原因。
BOOL CCVSyncPendingBundles(NSError *__autoreleasing _Nullable *outError);
NSString *CCVJBRootForProcess(void);                     // 当前进程的 jbroot（rootless/roothide 通用）

NSString *CCVSelectedVideoName(void);  // 模块 1 便捷（可能为空）
NSArray<NSString *> *CCVVideoFileNames(void); // 排序后的视频文件名列表
NSArray<NSString *> *CCVVideoFileNamesInDir(NSString *dir); // 指定目录版（播放控制素材库用）
NSString *CCVThumbPathForVideoName(NSString *videoName);
NSString *CCVVideoPathForName(NSString *name);
void CCVClampSize(NSUInteger *w, NSUInteger *h); // 限制在 1..4，0 归 2

NS_ASSUME_NONNULL_END
