TARGET = iphone:clang:9.3:9.0
ARCHS = armv7
THEOS_PACKAGE_SCHEME = rootful

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = AirReceiver9
AirReceiver9_FILES = src/main.m src/AppDelegate.m src/ReceiverViewController.m src/AirPlayServer.m src/Discovery.m src/AirReceiverLog.m
AirReceiver9_FRAMEWORKS = Foundation UIKit
AirReceiver9_LIBRARIES = system_dnssd
AirReceiver9_CFLAGS = -fobjc-arc -Wall -Wextra
AirReceiver9_INFOPLIST = AirReceiver9.plist
AirReceiver9_INSTALL_PATH = /Applications

include $(THEOS_MAKE_PATH)/application.mk
