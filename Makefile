TARGET = iphone:clang:9.3:9.0
ARCHS = armv7
include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = AirReceiver9
AirReceiver9_FILES = src/main.m src/AppDelegate.m src/ReceiverViewController.m src/VideoRenderer.m src/AirPlayServer.m src/AirPlayPairingSession.m src/AirPlayFairPlaySession.m src/AirPlayMirrorReceiver.m src/AirPlayAudioReceiver.m src/AirPlayTimingSession.m src/AirPlayVideoDiagnostics.m src/AirPlayDisplayProfile.m src/AirPlayH264SPSParser.c src/Discovery.m src/AirReceiverLog.m src/AirReceiverIdentity.m lib/crypto/tweetnacl.c lib/fairplay_playfair.c lib/playfair/hand_garble.c lib/playfair/modified_md5.c lib/playfair/omg_hax.c lib/playfair/playfair.c lib/playfair/sap_hash.c
AirReceiver9_FRAMEWORKS = Foundation UIKit AVFoundation AudioToolbox CoreMedia
AirReceiver9_LIBRARIES = system_dnssd m
AirReceiver9_LDFLAGS = -L$(THEOS)/sdks/iPhoneOS9.3.sdk/usr/lib/system
AirReceiver9_CFLAGS = -fno-objc-arc -Wall -Wextra -Wno-deprecated-module-dot-map
AirReceiver9_OBJCFLAGS = -fobjc-arc
AirReceiver9_INSTALL_PATH = /Applications

include $(THEOS_MAKE_PATH)/application.mk
