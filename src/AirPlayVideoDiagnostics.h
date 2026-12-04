#import <Foundation/Foundation.h>
#include <stdint.h>

void AirPlayVideoDiagnosticsReset(void);
void AirPlayVideoDiagnosticsRecordPacket(uint8_t type);
void AirPlayVideoDiagnosticsRecordVideoInput(NSUInteger bytes);
void AirPlayVideoDiagnosticsRecordDecode(BOOL valid);
void AirPlayVideoDiagnosticsRecordEnqueued(NSInteger layerStatus, NSTimeInterval receivedAt);
void AirPlayVideoDiagnosticsRecordDrop(NSUInteger count);
void AirPlayVideoDiagnosticsSetQueueDepth(NSUInteger count);
void AirPlayVideoDiagnosticsRecordMainStall(double milliseconds);
void AirPlayVideoDiagnosticsRecordFeedback(void);
void AirPlayVideoDiagnosticsSetDisplayProfile(NSString *name);
void AirPlayVideoDiagnosticsRecordIDR(void);
void AirPlayVideoDiagnosticsSetIDRWait(BOOL waiting, NSTimeInterval since);
void AirPlayVideoDiagnosticsRecordAudioReceive(void);
void AirPlayVideoDiagnosticsRecordAudioDecode(void);
void AirPlayVideoDiagnosticsRecordAudioEnqueued(void);
void AirPlayVideoDiagnosticsRecordAudioUnderrun(void);
void AirPlayVideoDiagnosticsRecordAudioDrop(void);
void AirPlayVideoDiagnosticsSetFormat(NSUInteger width, NSUInteger height,
										 uint8_t profile, uint8_t level);
void AirPlayVideoDiagnosticsSetLayerStatus(NSInteger layerStatus, NSError *error);
NSDictionary<NSString *, id> *AirPlayVideoDiagnosticsSnapshot(void);
NSDictionary<NSString *, id> *AirPlayVideoDiagnosticsWatchdogSnapshot(void);
