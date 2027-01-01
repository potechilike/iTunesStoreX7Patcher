#import <Foundation/Foundation.h>

// Buffered NSURLProtocol relay for the store responses that need
// patching before iOS 7 can render them (see ASFXBootstrapBridge.m).
// +install registers the protocol class; call once at load.
@interface ASFXBootstrapBridge : NSURLProtocol

+ (void)install;

@end
