#import <AppKit/AppKit.h>
#include "playback/playback.h"

PlaybackOutputConfig loadAudioSettings(void);
void saveAudioSettings(PlaybackOutputConfig config);

@interface AudioSettingsPanel : NSObject
@property (nonatomic, copy) BOOL (^apply)(PlaybackOutputConfig config);
- (void)setWindowLevel:(NSWindowLevel)level;
- (void)showWithConfig:(PlaybackOutputConfig)config info:(PlaybackOutputInfo)info;
- (void)updateOutputInfo:(PlaybackOutputInfo)info;
@end
