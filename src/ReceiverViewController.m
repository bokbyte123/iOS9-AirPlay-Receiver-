#import "ReceiverViewController.h"
#import "AirReceiverLog.h"
#import "Discovery.h"

@interface ReceiverViewController ()
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *debugButton;
@property (nonatomic, strong) UILabel *debugLabel;
@property (nonatomic, assign) BOOL debugEnabled;
@end

@implementation ReceiverViewController

- (void)viewDidLoad {
	[super viewDidLoad];
	self.view.backgroundColor = [UIColor blackColor];

	self.statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
	self.statusLabel.text = [NSString stringWithFormat:@"Đang chờ kết nối\n%@", [Discovery displayName]];
	self.statusLabel.textColor = [UIColor whiteColor];
	self.statusLabel.textAlignment = NSTextAlignmentCenter;
	self.statusLabel.numberOfLines = 0;
	self.statusLabel.font = [UIFont systemFontOfSize:30.0];
	self.statusLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	[self.view addSubview:self.statusLabel];

	self.debugButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[self.debugButton setTitle:@"Debug: tắt" forState:UIControlStateNormal];
	[self.debugButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
	[self.debugButton addTarget:self action:@selector(toggleDebug) forControlEvents:UIControlEventTouchUpInside];
	[self.view addSubview:self.debugButton];

	self.debugLabel = [[UILabel alloc] initWithFrame:CGRectZero];
	self.debugLabel.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
	self.debugLabel.font = [UIFont systemFontOfSize:12.0];
	self.debugLabel.numberOfLines = 3;
	self.debugLabel.hidden = YES;
	[self.view addSubview:self.debugLabel];

	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(logDidWrite:)
												 name:AirReceiverLogDidWriteNotification
											   object:nil];
}

- (void)viewDidLayoutSubviews {
	[super viewDidLayoutSubviews];
	CGRect bounds = self.view.bounds;
	self.statusLabel.frame = bounds;
	self.debugButton.frame = CGRectMake(MAX(0.0, CGRectGetWidth(bounds) - 130.0),
										MAX(20.0, CGRectGetHeight(bounds) - 55.0),
										120.0, 40.0);
	self.debugLabel.frame = CGRectMake(12.0, MAX(20.0, CGRectGetHeight(bounds) - 82.0),
									   MAX(0.0, CGRectGetWidth(bounds) - 150.0), 72.0);
}

- (void)toggleDebug {
	self.debugEnabled = !self.debugEnabled;
	self.debugLabel.hidden = !self.debugEnabled;
	[self.debugButton setTitle:(self.debugEnabled ? @"Debug: bật" : @"Debug: tắt")
					  forState:UIControlStateNormal];
	AirReceiverLog(@"Debug display %@", self.debugEnabled ? @"enabled" : @"disabled");
}

- (void)logDidWrite:(NSNotification *)notification {
	if (!self.debugEnabled) {
		return;
	}
	NSString *message = notification.userInfo[@"message"];
	dispatch_async(dispatch_get_main_queue(), ^{
		self.debugLabel.text = message;
	});
}

- (void)dealloc {
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
