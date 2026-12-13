# SwitchHelper — root 特权快照助手（LaunchDaemon）
# 手机壳 APP 经本地 Unix socket 调用本助手完成容器快照读写 / 进程控制；
# 壳自身受 iOS 沙盒限制无法直读目标容器，所有特权操作收口到本 daemon。
# rootless 构建，GitHub Actions (macOS) 交叉编译，ad-hoc 签名。

ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

TARGET_CODESIGN = codesign
TARGET_CODESIGN_FLAGS = -f -s - --timestamp=none

include $(THEOS)/makefiles/common.mk

TOOL_NAME = SwitchHelper
SwitchHelper_FILES = SwitchHelper.m
SwitchHelper_FRAMEWORKS = Foundation
SwitchHelper_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tool.mk

# LaunchDaemon plist 装入 rootless 前缀下的 LaunchDaemons 目录
internal-stage::
	mkdir -p $(THEOS_STAGING_DIR)/Library/LaunchDaemons
	cp Resources/com.kun.switchhelper.plist $(THEOS_STAGING_DIR)/Library/LaunchDaemons/
