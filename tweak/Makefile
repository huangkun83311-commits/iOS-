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

SessionSwitchTweak_FILES = SessionSwitchTweak.xm
SessionSwitchTweak_CFLAGS = -fobjc-arc
SessionSwitchTweak_FRAMEWORKS = Foundation UIKit CoreTelephony CoreLocation AdSupport SystemConfiguration Security
# rootless 兼容层（ElleKit/CydiaSubstrate 软链）所在目录，供 @rpath 解析
ADDITIONAL_LDFLAGS = -Wl,-rpath,/var/jb/Library/Frameworks -Wl,-rpath,/var/jb/usr/lib

include $(THEOS_MAKE_PATH)/tweak.mk
