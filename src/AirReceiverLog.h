#import <Foundation/Foundation.h>

extern NSString * const AirReceiverLogDidWriteNotification;
void AirReceiverLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
