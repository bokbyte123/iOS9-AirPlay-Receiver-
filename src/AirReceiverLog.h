#import <Foundation/Foundation.h>

extern NSString * const AirReceiverLogDidWriteNotification;
void AirReceiverLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
NSArray<NSString *> *AirReceiverLogRecentLines(NSUInteger limit);
NSArray<NSString *> *AirReceiverLogAllLines(void);
BOOL AirReceiverLogClear(NSError **error);
