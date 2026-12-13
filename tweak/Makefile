# CMCCSwitchTweak — 注入 cn.10086.app 的轻量指纹/会话切换 dylib
# rootless 构建，GitHub Actions (Linux) 交叉编译，ldid 签名，无需开发者证书

ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = ChinaMobile

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = CMCCSwitchTweak

CMCCSwitchTweak_FILES = CMCCSwitchTweak.xm
CMCCSwitchTweak_CFLAGS = -fobjc-arc
CMCCSwitchTweak_FRAMEWORKS = Foundation UIKit CoreTelephony CoreLocation AdSupport SystemConfiguration Security

include $(THEOS_MAKE_PATH)/tweak.mk
