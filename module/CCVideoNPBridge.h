// 自绘播放控制模块与旧 MRU hook 之间的开关。
// 自绘模块挂窗时置 YES，旧 CCVNPBackground 停止轮询和视频播放，避免两套播放背景抢同一份素材。
#import <Foundation/Foundation.h>

FOUNDATION_EXPORT BOOL CCVSelfDrawnNPActive;
void CCVNPSetSelfDrawnActive(BOOL active);
