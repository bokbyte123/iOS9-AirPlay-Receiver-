#import <UIKit/UIKit.h>

@class AirPlayServer;
@class Discovery;

@interface AppDelegate : UIResponder <UIApplicationDelegate>

@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) AirPlayServer *server;
@property (nonatomic, strong) Discovery *discovery;

@end
