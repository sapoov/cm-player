#import <Foundation/Foundation.h>

NSURL *musicDataDirectory(NSSearchPathDirectory directory);
BOOL musicWritePlist(NSDictionary *contents, NSURL *url);
NSArray<NSNumber *> *musicFileVersion(NSURL *url);
