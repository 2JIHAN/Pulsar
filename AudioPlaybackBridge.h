#import <AVFAudio/AVFAudio.h>

// Returns nil on success. AVFAudio may raise an exception that Swift cannot catch.
NSString * _Nullable PulsarStartPlayerNode(AVAudioPlayerNode * _Nonnull node);
