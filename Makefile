TARGET = iphone:clang:9.3:9.0
ARCHS = armv7
include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = AirReceiver9
AirReceiver9_FILES = src/main.m src/AppDelegate.m src/ReceiverViewController.m src/AirPlayServer.m src/Discovery.m src/AirReceiverLog.m
AirReceiver9_FRAMEWORKS = Foundation UIKit
AirReceiver9_LIBRARIES = system_dnssd
AirReceiver9_LDFLAGS = -L$(THEOS)/sdks/iPhoneOS9.3.sdk/usr/lib/system
AIRRECEIVER_BUILD_ID ?= $(shell git rev-parse --short=7 HEAD 2>/dev/null || echo dev)
AirReceiver9_CFLAGS = -fobjc-arc -Wall -Wextra -Wno-deprecated-module-dot-map -DAIRRECEIVER_BUILD_ID=\\\"$(AIRRECEIVER_BUILD_ID)\\\"
AirReceiver9_INSTALL_PATH = /Applications

include $(THEOS_MAKE_PATH)/application.mk
