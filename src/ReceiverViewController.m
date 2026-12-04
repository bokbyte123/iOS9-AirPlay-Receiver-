#import "ReceiverViewController.h"
#import "AirReceiverBuild.h"
#import "AirReceiverLog.h"
#import "AirPlayVideoDiagnostics.h"
#import "Discovery.h"
#import "VideoRenderer.h"

@interface ReceiverViewController ()
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *buildLabel;
@property (nonatomic, strong) UIButton *debugButton;
@property (nonatomic, strong) UILabel *debugLabel;
@property (nonatomic, strong) UILabel *videoStatsLabel;
@property (nonatomic, strong) UIView *logOverlay;
@property (nonatomic, strong) UITextView *logTextView;
@property (nonatomic, strong) VideoRenderer *videoRenderer;
@property (nonatomic, assign) BOOL debugEnabled;
@property (nonatomic, assign) BOOL videoPlaying;
@property (nonatomic, strong) NSTimer *videoStatsTimer;
@end

@implementation ReceiverViewController

- (void)viewDidLoad {
	[super viewDidLoad];
	self.view.backgroundColor = [UIColor blackColor];

	self.videoRenderer = [[VideoRenderer alloc] initWithFrame:CGRectZero];
	self.videoRenderer.hidden = YES;
	self.videoRenderer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	[self.view addSubview:self.videoRenderer];

	self.statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
	self.statusLabel.text = [NSString stringWithFormat:@"Đang chờ kết nối\n%@", [Discovery displayName]];
	self.statusLabel.textColor = [UIColor whiteColor];
	self.statusLabel.textAlignment = NSTextAlignmentCenter;
	self.statusLabel.numberOfLines = 0;
	self.statusLabel.font = [UIFont systemFontOfSize:30.0];
	self.statusLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	[self.view addSubview:self.statusLabel];

	self.buildLabel = [[UILabel alloc] initWithFrame:CGRectZero];
	self.buildLabel.text = [NSString stringWithFormat:@"M6 | build %s", AIRRECEIVER_BUILD_ID];
	self.buildLabel.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
	self.buildLabel.font = [UIFont systemFontOfSize:11.0];
	self.buildLabel.textAlignment = NSTextAlignmentRight;
	[self.view addSubview:self.buildLabel];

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

	self.videoStatsLabel = [[UILabel alloc] initWithFrame:CGRectZero];
	self.videoStatsLabel.textColor = [UIColor whiteColor];
	self.videoStatsLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.6];
	self.videoStatsLabel.font = [UIFont fontWithName:@"Menlo" size:10.0] ?: [UIFont systemFontOfSize:10.0];
	self.videoStatsLabel.text = @"pkts 0 | dec 0 | enq 0 | layer -1";
	self.videoStatsLabel.hidden = YES;
	self.videoStatsLabel.layer.zPosition = 11.0;
	[self.view addSubview:self.videoStatsLabel];

	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(logDidWrite:)
												 name:AirReceiverLogDidWriteNotification
											   object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(videoFormatDidChange:)
												 name:AirPlayVideoFormatNotification
											   object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(videoFrameDidArrive:)
												 name:AirPlayVideoFrameNotification
											   object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(videoFrameDidEnqueue:)
												 name:AirPlayVideoEnqueuedNotification
											   object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(videoDidReset:)
												 name:AirPlayVideoResetNotification
											   object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(mirrorStateDidChange:)
												 name:AirPlayVideoStateNotification
											   object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(videoStatsDidUpdate:)
												 name:AirPlayVideoStatsNotification
											   object:nil];

	UITapGestureRecognizer *threeFingerTap =
		[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(showLogOverlay)];
	threeFingerTap.numberOfTouchesRequired = 3;
	threeFingerTap.cancelsTouchesInView = NO;
	[self.view addGestureRecognizer:threeFingerTap];

	UILongPressGestureRecognizer *cornerPress =
		[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleCornerPress:)];
	cornerPress.minimumPressDuration = 1.0;
	cornerPress.cancelsTouchesInView = NO;
	[self.view addGestureRecognizer:cornerPress];
}

- (void)viewDidLayoutSubviews {
	[super viewDidLayoutSubviews];
	CGRect bounds = self.view.bounds;
	self.videoRenderer.frame = bounds;
	self.statusLabel.frame = bounds;
	self.buildLabel.frame = CGRectMake(MAX(12.0, CGRectGetWidth(bounds) - 145.0), 8.0, 133.0, 20.0);
	self.debugButton.frame = CGRectMake(MAX(0.0, CGRectGetWidth(bounds) - 130.0),
										MAX(20.0, CGRectGetHeight(bounds) - 55.0),
										120.0, 40.0);
	self.debugLabel.frame = CGRectMake(12.0, MAX(20.0, CGRectGetHeight(bounds) - 82.0),
									   MAX(0.0, CGRectGetWidth(bounds) - 150.0), 72.0);
	self.videoStatsLabel.frame = CGRectMake(8.0, MAX(20.0, CGRectGetHeight(bounds) - 28.0),
											MAX(220.0, CGRectGetWidth(bounds) - 16.0), 20.0);
	self.logOverlay.frame = bounds;
}

- (BOOL)prefersStatusBarHidden {
	return self.videoPlaying;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
	return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (void)videoFormatDidChange:(NSNotification *)notification {
	NSData *sps = notification.userInfo[@"sps"];
	NSData *pps = notification.userInfo[@"pps"];
	if (![sps isKindOfClass:[NSData class]] || ![pps isKindOfClass:[NSData class]]) {
		return;
	}
	[self.videoRenderer setSequenceParameterSet:sps pictureParameterSet:pps];
}

- (void)videoFrameDidArrive:(NSNotification *)notification {
	NSData *data = notification.userInfo[@"data"];
	NSNumber *timestamp = notification.userInfo[@"timestamp"];
	if (![data isKindOfClass:[NSData class]] || ![timestamp isKindOfClass:[NSNumber class]]) {
		return;
	}
	[self.videoRenderer displayAVCCData:data
			 presentationTimeNanoseconds:timestamp.unsignedLongLongValue];
}

- (void)videoFrameDidEnqueue:(NSNotification *)notification {
	(void)notification;
	dispatch_async(dispatch_get_main_queue(), ^{
		self.videoPlaying = YES;
		self.videoRenderer.hidden = NO;
		self.statusLabel.hidden = YES;
		self.buildLabel.hidden = YES;
		self.debugButton.hidden = YES;
		self.debugLabel.hidden = YES;
		self.videoStatsLabel.hidden = NO;
		[UIApplication sharedApplication].idleTimerDisabled = YES;
		[self setNeedsStatusBarAppearanceUpdate];
	});
}

- (void)videoDidReset:(NSNotification *)notification {
	(void)notification;
	[self.videoRenderer reset];
	dispatch_async(dispatch_get_main_queue(), ^{
		self.videoPlaying = NO;
		self.videoRenderer.hidden = YES;
		self.statusLabel.hidden = NO;
		self.buildLabel.hidden = NO;
		self.debugButton.hidden = NO;
		self.debugLabel.hidden = !self.debugEnabled;
		self.videoStatsLabel.hidden = YES;
		[UIApplication sharedApplication].idleTimerDisabled = NO;
		[self setNeedsStatusBarAppearanceUpdate];
	});
}

- (void)mirrorStateDidChange:(NSNotification *)notification {
	BOOL receiving = [notification.userInfo[@"receiving"] boolValue];
	dispatch_async(dispatch_get_main_queue(), ^{
		[self.videoStatsTimer invalidate];
		self.videoStatsTimer = nil;
		if (!receiving) {
			return;
		}
		self.videoStatsTimer = [NSTimer timerWithTimeInterval:1.0
			target:self selector:@selector(updateVideoStats) userInfo:nil repeats:YES];
		[[NSRunLoop mainRunLoop] addTimer:self.videoStatsTimer forMode:NSRunLoopCommonModes];
		self.videoStatsLabel.hidden = NO;
		[self updateVideoStats];
	});
}

- (NSString *)layerStatusName:(NSInteger)status {
	switch (status) {
		case 0: return @"Unknown";
		case 1: return @"Rendering";
		case 2: return @"Failed";
		default: return @"-1";
	}
}

- (void)updateVideoStats {
	[self.videoRenderer refreshDisplayStatus];
	NSDictionary<NSString *, id> *stats = AirPlayVideoDiagnosticsSnapshot();
	NSString *layerStatus = [self layerStatusName:[stats[@"layerStatus"] integerValue]];
	NSString *error = stats[@"err"] ?: @"none";
	self.videoStatsLabel.text = [NSString stringWithFormat:@"pkts %@ | dec %@ | enq %@ | layer %@",
		stats[@"pkts"], stats[@"decOK"], stats[@"enq"], layerStatus];
	AirReceiverLog(@"mirror stats: pkts=%@ video=%@ codec=%@ heartbeat=%@ other=%@ decOK=%@ nalErr=%@ enq=%@ layerStatus=%@ err=%@",
		stats[@"pkts"], stats[@"video"], stats[@"codec"], stats[@"heartbeat"],
		stats[@"other"], stats[@"decOK"], stats[@"nalErr"], stats[@"enq"],
		layerStatus, error);
}

- (void)videoStatsDidUpdate:(NSNotification *)notification {
	NSDictionary<NSString *, id> *stats = notification.userInfo;
	if (![stats isKindOfClass:[NSDictionary class]]) {
		return;
	}
	dispatch_async(dispatch_get_main_queue(), ^{
		self.videoStatsLabel.text = [NSString stringWithFormat:@"pkts %@ | dec %@ | enq %@ | layer %@",
			stats[@"pkts"], stats[@"decOK"], stats[@"enq"],
			[self layerStatusName:[stats[@"layerStatus"] integerValue]]];
	});
}

- (void)handleCornerPress:(UILongPressGestureRecognizer *)recognizer {
	if (recognizer.state != UIGestureRecognizerStateBegan) {
		return;
	}
	CGPoint point = [recognizer locationInView:self.view];
	if (point.x <= 80.0 && point.y <= 80.0) {
		[self showLogOverlay];
	}
}

- (void)showLogOverlay {
	if (self.logOverlay) {
		return;
	}

	UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
	overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.94];
	overlay.layer.zPosition = 12.0;

	UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
	title.text = @"AirReceiver9 — log gần nhất";
	title.textColor = [UIColor whiteColor];
	title.font = [UIFont boldSystemFontOfSize:15.0];
	[overlay addSubview:title];

	UIButton *clearButton = [self logButtonWithTitle:@"Xóa" action:@selector(clearLog)];
	UIButton *copyButton = [self logButtonWithTitle:@"Copy" action:@selector(copyLog)];
	UIButton *closeButton = [self logButtonWithTitle:@"Đóng" action:@selector(closeLogOverlay)];
	[overlay addSubview:clearButton];
	[overlay addSubview:copyButton];
	[overlay addSubview:closeButton];

	UITextView *textView = [[UITextView alloc] initWithFrame:CGRectZero];
	textView.editable = NO;
	textView.selectable = YES;
	textView.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1.0];
	textView.textColor = [UIColor colorWithWhite:0.9 alpha:1.0];
	textView.font = [UIFont fontWithName:@"Menlo" size:9.0] ?: [UIFont systemFontOfSize:10.0];
	textView.autocorrectionType = UITextAutocorrectionTypeNo;
	textView.autocapitalizationType = UITextAutocapitalizationTypeNone;
	[overlay addSubview:textView];

	[self.view addSubview:overlay];
	self.logOverlay = overlay;
	self.logTextView = textView;
	[self layoutLogOverlay];
	[self refreshLogOverlay];
}

- (UIButton *)logButtonWithTitle:(NSString *)title action:(SEL)action {
	UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
	[button setTitle:title forState:UIControlStateNormal];
	[button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
	button.titleLabel.font = [UIFont systemFontOfSize:13.0];
	[button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
	return button;
}

- (void)layoutLogOverlay {
	if (!self.logOverlay) {
		return;
	}
	CGRect bounds = self.logOverlay.bounds;
	CGFloat width = CGRectGetWidth(bounds);
	CGFloat height = CGRectGetHeight(bounds);
	NSArray<UIView *> *controls = self.logOverlay.subviews;
	controls[0].frame = CGRectMake(10.0, 4.0, MAX(100.0, width - 190.0), 36.0);
	controls[1].frame = CGRectMake(MAX(0.0, width - 180.0), 4.0, 52.0, 36.0);
	controls[2].frame = CGRectMake(MAX(0.0, width - 124.0), 4.0, 58.0, 36.0);
	controls[3].frame = CGRectMake(MAX(0.0, width - 64.0), 4.0, 60.0, 36.0);
	self.logTextView.frame = CGRectMake(8.0, 42.0, MAX(0.0, width - 16.0), MAX(0.0, height - 50.0));
}

- (void)refreshLogOverlay {
	NSArray<NSString *> *lines = AirReceiverLogRecentLines(200);
	self.logTextView.text = [lines componentsJoinedByString:@"\n"];
	if (self.logTextView.text.length > 0) {
		[self.logTextView scrollRangeToVisible:NSMakeRange(self.logTextView.text.length - 1, 1)];
	}
}

- (void)clearLog {
	NSError *error = nil;
	if (!AirReceiverLogClear(&error)) {
		AirReceiverLog(@"Could not clear log file: %@", error);
		return;
	}
	AirReceiverLog(@"Log cleared by user");
	[self refreshLogOverlay];
}

- (void)copyLog {
	UIPasteboard.generalPasteboard.string = self.logTextView.text ?: @"";
	AirReceiverLog(@"Log copied to pasteboard");
	[self refreshLogOverlay];
}

- (void)closeLogOverlay {
	[self.logOverlay removeFromSuperview];
	self.logOverlay = nil;
	self.logTextView = nil;
}

- (void)toggleDebug {
	self.debugEnabled = !self.debugEnabled;
	self.debugLabel.hidden = !self.debugEnabled;
	[self.debugButton setTitle:(self.debugEnabled ? @"Debug: bật" : @"Debug: tắt")
					  forState:UIControlStateNormal];
	AirReceiverLog(@"Debug display %@", self.debugEnabled ? @"enabled" : @"disabled");
}

- (void)logDidWrite:(NSNotification *)notification {
	if (!self.debugEnabled && !self.logOverlay) {
		return;
	}
	NSString *message = notification.userInfo[@"message"];
	dispatch_async(dispatch_get_main_queue(), ^{
		if (self.debugEnabled) {
			self.debugLabel.text = message;
		}
		if (self.logOverlay) {
			NSArray<NSString *> *lines = AirReceiverLogRecentLines(200);
			self.logTextView.text = [lines componentsJoinedByString:@"\n"];
			if (self.logTextView.text.length > 0) {
				[self.logTextView scrollRangeToVisible:NSMakeRange(self.logTextView.text.length - 1, 1)];
			}
		}
	});
}

- (void)dealloc {
	[self.videoStatsTimer invalidate];
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
