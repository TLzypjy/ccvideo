TARGET := iphone:clang:latest:14.0
# v0.1.47: 恢复 SpringBoard 注入（播放控制视频背景需要 SB 侧 hook），装完自动 respring 使探测生效
INSTALL_TARGET_PROCESSES = SpringBoard Preferences

include $(THEOS)/makefiles/common.mk

# 控制中心模块 bundle（模块 1 常驻；模块 2~8 由根 Makefile 的 after-stage 打包进 PendingBundles）
BUNDLE_NAME = CCVideo
CCVideo_BUNDLE_EXTENSION = bundle
CCVideo_FILES = CCVideoPrefs.m CCVideo.m CCVideoContentViewController.m CCVideoSettingsListController.m CCVideoLibraryViewController.m CCVNPSettingsListController.m CCVSBProbe.m CCVNPBackground.m
# v0.2.2: CCVideoNPModule.m/CCVideoNPContentView.m 移到独立子项目 np/ 编译。
# 不能再跟本 bundle 共用二进制：两个 bundle 同时 dlopen 同一 Mach-O 会让
# CCVSBProbe 的 UIView category 注册两遍 + swizzle 做两遍 → 自递归栈溢出安全模式。
CCVideo_CFLAGS = -fobjc-arc
CCVideo_FRAMEWORKS = UIKit AVFoundation PhotosUI CoreMedia
CCVideo_PRIVATE_FRAMEWORKS = ControlCenterUIKit Preferences
CCVideo_INSTALL_PATH = /Library/ControlCenter/Bundles/

# SpringBoard 助手 tweak（v0.1.47 恢复）：bundle 同步 + NowPlaying 模块视图探测
TWEAK_NAME = CCVideoSBS
CCVideoSBS_FILES = CCVideoSBS.m
CCVideoSBS_CFLAGS = -fobjc-arc
CCVideoSBS_FRAMEWORKS = Foundation UIKit
CCVideoSBS_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

include $(THEOS_MAKE_PATH)/bundle.mk
include $(THEOS_MAKE_PATH)/tweak.mk
