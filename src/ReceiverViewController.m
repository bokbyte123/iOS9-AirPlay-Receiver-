#import "ReceiverViewController.h"
#import "AirReceiverBuild.h"
#import "AirReceiverLog.h"
#import "AirPlayVideoDiagnostics.h"
#import "AirPlayDisplayProfile.h"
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
@property (nonatomic, strong) NSTimer *mainStallTimer;
@property (nonatomic, assign) NSTimeInterval lastMainTick;
@property (nonatomic, assign) BOOL aspectFillEnabled;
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
	self.buildLabel.text = [NSString stringWithFormat:@"M7 | build %s", AIRRECEIVER_BUILD_ID];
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
	self.videoStatsLabel.font = [UIFont fontWithName:@"Menlo" size:9.0] ?: [UIFont systemFontOfSize:9.0];
	self.videoStatsLabel.text = @"in 0 out 0 | 0kbps | -- A p0/l0 | lat 0/0ms | q0 d0 | main 0ms | fb --";
	self.videoStatsLabel.hidden = YES;
	self.videoStatsLabel.layer.zPosition = 11.0;
	self.videoStatsLabel.userInteractionEnabled = YES;
	[self.view addSubview:self.videoStatsLabel];
	UILongPressGestureRecognizer *profilePress =
		[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(cycleDisplayProfile:)];
	profilePress.numberOfTouchesRequired = 2;
	profilePress.minimumPressDuration = 1.0;
	[self.videoStatsLabel addGestureRecognizer:profilePress];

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
	self.lastMainTick = NSProcessInfo.processInfo.systemUptime;
	self.mainStallTimer = [NSTimer timerWithTimeInterval:0.1
		target:self selector:@selector(measureMainThreadStall) userInfo:nil repeats:YES];
	[[NSRunLoop mainRunLoop] addTimer:self.mainStallTimer forMode:NSRunLoopCommonModes];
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
	NSNumber *receivedAt = notification.userInfo[@"receivedAt"];
	if (![data isKindOfClass:[NSData class]] || ![timestamp isKindOfClass:[NSNumber class]] ||
		![receivedAt isKindOfClass:[NSNumber class]]) {
		return;
	}
	[self.videoRenderer displayAVCCData:data
				 presentationTimeNanoseconds:timestamp.unsignedLongLongValue
							 receivedAt:receivedAt.doubleValue];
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
}

- (void)videoStatsDidUpdate:(NSNotification *)notification {
	NSDictionary<NSString *, id> *stats = notification.userInfo;
	if (![stats isKindOfClass:[NSDictionary class]]) {
		return;
	}
	dispatch_async(dispatch_get_main_queue(), ^{
		NSUInteger width = [stats[@"width"] unsignedIntegerValue];
		NSUInteger height = [stats[@"height"] unsignedIntegerValue];
		NSString *dimensions = width && height
			? [NSString stringWithFormat:@"%lux%lu", (unsigned long)width, (unsigned long)height]
			: @"--";
		double feedbackGap = [stats[@"fbGap"] doubleValue];
		NSString *feedbackText = feedbackGap < 0 ? @"--" : [NSString stringWithFormat:@"%.1f", feedbackGap];
		NSString *profileName = stats[@"displayProfile"] ?: AirPlayDisplayProfileName();
		self.videoStatsLabel.text = [NSString stringWithFormat:
			@"in %@ out %@ | %@kbps | %@ %@ p%@/l%@ | lat %.0f/%.0fms | q%@ d%@ | main %.0fms | fb %@s",
			stats[@"inFPS"], stats[@"outFPS"], stats[@"kbps"], dimensions, profileName,
			stats[@"profile"], stats[@"level"], [stats[@"latAvg"] doubleValue],
			[stats[@"latMax"] doubleValue], stats[@"queue"], stats[@"drop"],
			[stats[@"mainStall"] doubleValue], feedbackText];
		AirReceiverLog(@"M7 stats: in fps=%@ out fps=%@ kbps=%@ WxH=%@ profile=%@ profile_idc=%@ level_idc=%@ lat avg/max=%.1f/%.1fms queue=%@ drop=%@ mainStall=%.1fms fbGap=%@s",
			stats[@"inFPS"], stats[@"outFPS"], stats[@"kbps"], dimensions, profileName,
			stats[@"profile"], stats[@"level"], [stats[@"latAvg"] doubleValue],
			[stats[@"latMax"] doubleValue], stats[@"queue"], stats[@"drop"],
			[stats[@"mainStall"] doubleValue], feedbackText);
	});
}

- (void)measureMainThreadStall {
	NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
	double elapsed = now - self.lastMainTick;
	self.lastMainTick = now;
	if (elapsed > 0.15) {
		AirPlayVideoDiagnosticsRecordMainStall((elapsed - 0.1) * 1000.0);
	}
}

- (void)cycleDisplayProfile:(UILongPressGestureRecognizer *)recognizer {
	if (recognizer.state != UIGestureRecognizerStateBegan) {
		return;
	}
	NSUInteger index = AirPlayDisplayProfileAdvance();
	NSDictionary *profile = AirPlayDisplayProfileInfo();
	AirReceiverLog(@"Display profile changed to %@ (%@x%@); applies on next connection",
				   profile[@"name"], profile[@"width"], profile[@"height"]);
	self.videoStatsLabel.accessibilityLabel = [NSString stringWithFormat:
		@"Display profile %@, %@ by %@, applies on next connection",
		profile[@"name"], profile[@"width"], profile[@"height"]];
	(void)index;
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
	UILongPressGestureRecognizer *profilePress =
		[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(cycleDisplayProfile:)];
	profilePress.numberOfTouchesRequired = 2;
	profilePress.minimumPressDuration = 1.0;
	[overlay addGestureRecognizer:profilePress];

	UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
	title.text = @"AirReceiver9 — log gần nhất";
	title.textColor = [UIColor whiteColor];
	title.font = [UIFont boldSystemFontOfSize:15.0];
	[overlay addSubview:title];

	UIButton *clearButton = [self logButtonWithTitle:@"Xóa" action:@selector(clearLog)];
	UIButton *copyButton = [self logButtonWithTitle:@"Copy" action:@selector(copyLog)];
	UIButton *closeButton = [self logButtonWithTitle:@"Đóng" action:@selector(closeLogOverlay)];
	UIButton *aspectButton = [self logButtonWithTitle:@"AspectFit" action:@selector(toggleAspectFill)];
	[overlay addSubview:aspectButton];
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
	controls[0].frame = CGRectMake(10.0, 4.0, MAX(80.0, width - 280.0), 36.0);
	controls[1].frame = CGRectMake(MAX(0.0, width - 270.0), 4.0, 74.0, 36.0);
	controls[2].frame = CGRectMake(MAX(0.0, width - 190.0), 4.0, 52.0, 36.0);
	controls[3].frame = CGRectMake(MAX(0.0, width - 132.0), 4.0, 58.0, 36.0);
	controls[4].frame = CGRectMake(MAX(0.0, width - 68.0), 4.0, 60.0, 36.0);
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

- (void)toggleAspectFill {
	self.aspectFillEnabled = !self.aspectFillEnabled;
	[self.videoRenderer setAspectFillEnabled:self.aspectFillEnabled];
	UIButton *aspectButton = self.logOverlay.subviews.count > 1
		? (UIButton *)self.logOverlay.subviews[1] : nil;
	[aspectButton setTitle:(self.aspectFillEnabled ? @"AspectFill" : @"AspectFit")
				 forState:UIControlStateNormal];
	AirReceiverLog(@"Video gravity changed to %@",
				   self.aspectFillEnabled ? @"AspectFill" : @"AspectFit");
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
	[self.mainStallTimer invalidate];
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
