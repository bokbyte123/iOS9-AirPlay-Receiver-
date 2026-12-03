#import <Foundation/Foundation.h>

@interface AirPlayFairPlaySession : NSObject

- (NSData *)handleSetup:(NSData *)body error:(NSError **)error;
- (NSData *)handleHandshake:(NSData *)body error:(NSError **)error;
- (NSData *)decryptEncryptedKey:(NSData *)encryptedKey error:(NSError **)error;

@end
