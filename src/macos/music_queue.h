#import <Foundation/Foundation.h>

extern NSString *const MusicDiscNumberKey;
BOOL musicFileExtensionSupported(NSURL *url);
dispatch_queue_t musicLibraryQueue(void);
typedef BOOL (^MusicScanCancelled)(void);
NSArray<NSDictionary *> *musicTrackTags(NSArray<NSString *> *paths, BOOL refresh,
                                        MusicScanCancelled cancelled);

// Expand each directory in place and return the tags in matching order.
NSArray<NSString *> *musicQueuePaths(NSArray<NSURL *> *selection,
                                    NSArray<NSDictionary *> **tags, MusicScanCancelled cancelled);
