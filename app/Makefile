# SwitchPad — 手机端本地快照控制台（独立 SpringBoard APP）
# rootless 构建，GitHub Actions (macOS) 交叉编译，ad-hoc 签名，无需开发者证书

ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

# 与注入 dylib 一致：macOS codesign ad-hoc 签名，产出 iOS15+ 接受的 DER entitlements 槽位。
TARGET_CODESIGN = codesign
TARGET_CODESIGN_FLAGS = -f -s - --timestamp=none

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = SwitchPad
SwitchPad_FILES = SwitchPad.m
SwitchPad_FRAMEWORKS = Foundation UIKit UniformTypeIdentifiers
SwitchPad_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/application.mk

after-install::
	install.exec "killall -9 SpringBoard"
