ARCHS = arm64
TARGET := iphone:clang:latest:15.0

INSTALL_TARGET_PROCESSES = Clawd AI

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ClawdAI_Bypass

ClawdAI_Bypass_FILES = Tweak.x
ClawdAI_Bypass_CFLAGS = -fobjc-arc
ClawdAI_Bypass_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
