#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>

NSData *musicArtworkData(NSURL *url, AudioFileID file);
NSImage *musicAlbumThumbnail(NSArray<NSString *> *paths);
