#import <Foundation/Foundation.h>
#include <stdint.h>

void AirPlayVideoDiagnosticsReset(void);
void AirPlayVideoDiagnosticsRecordPacket(uint8_t type);
void AirPlayVideoDiagnosticsRecordDecode(BOOL valid);
void AirPlayVideoDiagnosticsRecordEnqueued(NSInteger layerStatus);
void AirPlayVideoDiagnosticsSetLayerStatus(NSInteger layerStatus, NSError *error);
NSDictionary<NSString *, id> *AirPlayVideoDiagnosticsSnapshot(void);
