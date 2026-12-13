# SessionSwitchTweak — 注入目标 APP 的轻量指纹/会话切换 dylib
# rootless 构建，GitHub Actions (macOS) 交叉编译，ldid 签名，无需开发者证书

ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = ChinaMobile

# 用 macOS 官方 codesign 做 ad-hoc 签名（产出 iOS15+ 要求的 DER entitlements 槽位），
# 避免 ldid 空签名写出旧 plain(0x1000) 格式被 amfid 静默拒载。
TARGET_CODESIGN = codesign
TARGET_CODESIGN_FLAGS = -f -s - --timestamp=none

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SessionSwitchTweak

SessionSwitchTweak_FILES = SessionSwitchTweak.m
SessionSwitchTweak_CFLAGS = -fobjc-arc
SessionSwitchTweak_FRAMEWORKS = Foundation UIKit CoreTelephony CoreLocation AdSupport SystemConfiguration Security IOKit
# 纯 runtime swizzle，不链接 CydiaSubstrate / ElleKit Hook 库，避免 @rpath framework 解析失败导致 dyld 拒载。

include $(THEOS_MAKE_PATH)/tweak.mk
