#import <AppKit/AppKit.h>
#include "playback/playback.h"

typedef NS_ENUM(NSUInteger, DeckAction) {
  DeckOpen, DeckPrevious, DeckToggle, DeckNext, DeckSeek, DeckSelectTrack,
  DeckVolume, DeckSetVolume, DeckSetSpeed, DeckSetRewinding
};

typedef NS_ENUM(NSInteger, DeckTheme) {
  DeckSilver, DeckGraphite, DeckSeafoam, DeckMonochrome, DeckCoverWall
};

@interface CassetteUI : NSObject
@property (nonatomic, readonly) NSWindow *window;
@property (nonatomic) DeckTheme theme;
@property (nonatomic, strong) NSImage *coverArt;
@property (nonatomic, copy) void (^action)(DeckAction action, double value);
@property (nonatomic, copy) void (^dropFiles)(NSArray<NSURL *> *urls);
@property (nonatomic, copy) void (^fileExplorerClosed)(void);
@property (nonatomic, readonly, getter=isFileExplorerOpen) BOOL fileExplorerOpen;
@property (nonatomic, readonly, getter=isTapeEjected) BOOL tapeEjected;
- (void)setQueuePaths:(NSArray<NSString *> *)paths tags:(NSArray<NSDictionary *> *)tags;
- (void)refreshQueueTags:(NSArray<NSDictionary *> *)tags;
- (void)showFileExplorerAt:(NSURL *)directory;
- (void)hideFileExplorer;
- (void)seatTape;
- (void)closeDrawer;
- (void)goToFolder;
- (void)toggleBrowser;
- (void)toggleCoverFiles;
- (void)setDisplayScale:(float)scale;
- (void)show;
- (void)update:(PlaybackStatus)status
         title:(NSString *)title detail:(NSString *)detail duration:(double)duration
        volume:(float)volume;
@end
