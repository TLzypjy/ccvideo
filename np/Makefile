TARGET := iphone:clang:latest:14.0

include $(THEOS)/makefiles/common.mk

# v0.2.2: 自绘播放控制模块独立 bundle——只有自绘需要的 3 个源文件，
# 不编 CCVSBProbe.m（UIView category + constructor swizzle）和 CCVNPBackground.m。
# 历史 bug：CCVideoNP.bundle 直接复制 CCVideo.bundle 二进制，两个 bundle 同时被
# dlopen 时 CCVSBProbe 的 category 注册两遍、swizzle 做两遍，
# [self ccv_didMoveToWindow] 自己调自己 → SpringBoard 主线程栈溢出安全模式。
BUNDLE_NAME = CCVideoNP
CCVideoNP_FILES = ../module/CCVideoPrefs.m ../module/CCVideoNPModule.m ../module/CCVideoNPContentView.m
CCVideoNP_CFLAGS = -fobjc-arc
CCVideoNP_FRAMEWORKS = UIKit AVFoundation CoreMedia
CCVideoNP_PRIVATE_FRAMEWORKS = ControlCenterUIKit
CCVideoNP_INSTALL_PATH = /Library/ControlCenter/Bundles/

include $(THEOS_MAKE_PATH)/bundle.mk
