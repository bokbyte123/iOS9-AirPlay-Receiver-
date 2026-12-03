TARGET = iphone:clang:9.3:9.0
ARCHS = armv7
include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = AirReceiver9
AirReceiver9_FILES = src/main.m src/AppDelegate.m src/ReceiverViewController.m src/AirPlayServer.m src/Discovery.m src/AirReceiverLog.m src/AirReceiverIdentity.m lib/crypto/tweetnacl.c
AirReceiver9_FRAMEWORKS = Foundation UIKit
AirReceiver9_LIBRARIES = system_dnssd
AirReceiver9_LDFLAGS = -L$(THEOS)/sdks/iPhoneOS9.3.sdk/usr/lib/system
AirReceiver9_CFLAGS = -fobjc-arc -Wall -Wextra -Wno-deprecated-module-dot-map
AirReceiver9_CFLAGS_lib/crypto/tweetnacl.c = -fno-objc-arc -Wno-sign-compare
AirReceiver9_INSTALL_PATH = /Applications

include $(THEOS_MAKE_PATH)/application.mk
