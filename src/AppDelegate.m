#import "AppDelegate.h"
#import "AirPlayServer.h"
#import "Discovery.h"
#import "AirReceiverLog.h"
#import "ReceiverViewController.h"

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
	(void)application;
	(void)launchOptions;

	self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
	self.window.rootViewController = [[ReceiverViewController alloc] init];
	[self.window makeKeyAndVisible];

	self.server = [[AirPlayServer alloc] init];
	if (![self.server start]) {
		AirReceiverLog(@"TCP server startup failed");
		return YES;
	}

	self.discovery = [[Discovery alloc] init];
	[self.discovery start];
	return YES;
}

- (void)applicationWillTerminate:(UIApplication *)application {
	(void)application;
	[self.discovery stop];
	[self.server stop];
}

@end
