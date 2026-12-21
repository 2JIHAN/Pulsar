#import "AudioPlaybackBridge.h"

NSString *PulsarStartPlayerNode(AVAudioPlayerNode *node) {
    @try {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
        if (@available(macOS 27.0, *)) {
            NSError *error = nil;
            if (![node playAndReturnError:&error]) return error.description ?: @"Audio playback start failed";
            return nil;
        }
#endif
        [node play];
        return nil;
    } @catch (NSException *exception) {
        if (![exception.name isEqualToString:@"com.apple.coreaudio.avfaudio"]) @throw;
        return exception.reason ?: exception.name;
    }
}
