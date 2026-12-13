//
//  ObjCExceptionCatcher.m
//  Cosmos Music Player
//
//  Catches Objective-C exceptions that Swift can't handle
//

#import "ObjCExceptionCatcher.h"
#import <AVFAudio/AVFAudio.h>
#import <math.h>
#import <objc/runtime.h>

@interface AVAudioEngine (CosmosSafeOutputConnect)
- (void)cosmos_safeConnect:(AVAudioNode *)node1
                        to:(AVAudioNode *)node2
                    format:(nullable AVAudioFormat *)format;
@end

@implementation AVAudioEngine (CosmosSafeOutputConnect)

- (void)cosmos_safeConnect:(AVAudioNode *)node1
                        to:(AVAudioNode *)node2
                    format:(nullable AVAudioFormat *)format {
    // Only guard connections targeting an AVAudioOutputNode (checking class
    // rather than self.outputNode avoids triggering lazy outputNode creation).
    // SFBAudioEngine's handleAudioEngineConfigurationChange() is `noexcept`
    // and passes [outputNode outputFormatForBus:0] straight to
    // connect:to:format:; on iOS route transitions that format can temporarily
    // report 0 Hz / 0 channels, causing AVAudioEngineGraph::_Connect to throw
    // an NSException that aborts the process via std::terminate().
    if ([node2 isKindOfClass:[AVAudioOutputNode class]]) {
        AVAudioFormat *effectiveFormat = format;
        if (effectiveFormat != nil &&
            (!isfinite(effectiveFormat.sampleRate) || effectiveFormat.sampleRate <= 0.0 || effectiveFormat.channelCount == 0)) {
            NSLog(@"⚠️ Skipping invalid AVAudioOutputNode format (rate=%g, ch=%u) in connect:to:format:; falling back to nil format",
                  effectiveFormat.sampleRate, (unsigned)effectiveFormat.channelCount);
            effectiveFormat = nil;
        }

        @try {
            [self cosmos_safeConnect:node1 to:node2 format:effectiveFormat];
        } @catch (NSException *exception) {
            NSLog(@"⚠️ Caught NSException in AVAudioEngine connect:to:outputNode:format: (%@ - %@)",
                  exception.name, exception.reason);
            if (effectiveFormat != nil) {
                @try {
                    [self cosmos_safeConnect:node1 to:node2 format:nil];
                } @catch (NSException *fallbackException) {
                    NSLog(@"⚠️ Fallback nil-format connect to AVAudioOutputNode also threw (%@ - %@)",
                          fallbackException.name, fallbackException.reason);
                }
            }
        }
        return;
    }

    [self cosmos_safeConnect:node1 to:node2 format:format];
}

@end

@implementation ObjCExceptionCatcher

+ (void)installAudioEngineOutputConnectGuard {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method original = class_getInstanceMethod([AVAudioEngine class], @selector(connect:to:format:));
        Method swizzled = class_getInstanceMethod([AVAudioEngine class], @selector(cosmos_safeConnect:to:format:));
        if (original && swizzled) {
            method_exchangeImplementations(original, swizzled);
        }
    });
}

+ (BOOL)tryCatch:(void(^)(void))tryBlock error:(NSError **)error {
    @try {
        tryBlock();
        return YES;
    }
    @catch (NSException *exception) {
        NSLog(@"⚠️ Caught Objective-C exception: %@ - %@", exception.name, exception.reason);
        if (error) {
            *error = [NSError errorWithDomain:@"ObjCException"
                                        code:-1
                                    userInfo:@{
                                        NSLocalizedDescriptionKey: exception.reason ?: @"Objective-C exception occurred",
                                        NSLocalizedFailureReasonErrorKey: exception.name,
                                        @"ExceptionName": exception.name,
                                        @"ExceptionReason": exception.reason ?: @"Unknown"
                                    }];
        }
        return NO;
    }
}

@end
