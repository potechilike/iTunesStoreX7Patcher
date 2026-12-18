ARCHS = armv7 arm64
TARGET = iphone:clang:9.3:7.0
INSTALL_TARGET_PROCESSES = AppStore MobileStore itunesstored

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = iTunesStoreX7Patcher

iTunesStoreX7Patcher_FILES = src/Tweak.m src/ASFXFileLog.m src/ASFXBootstrapBridge.m src/ASFXStoreCompatibility.m
# -fno-autolink is REQUIRED (iPhoneOS 9.3 SDK autolink binds Foundation
# class symbols to CFNetwork, which iOS 7's CFNetwork does not export,
# so dyld silently fails to load the dylib). Paired with dynamic_lookup.
iTunesStoreX7Patcher_CFLAGS = -fobjc-arc -fobjc-exceptions -Wall -DASFX_VERSION_STR=\"2.0.0-beta1\" -DASFX_VERBOSE_URL_LOG -fno-autolink
iTunesStoreX7Patcher_LDFLAGS = -Wl,-undefined,dynamic_lookup
iTunesStoreX7Patcher_FRAMEWORKS = Foundation UIKit CoreFoundation Security

include $(THEOS_MAKE_PATH)/tweak.mk
