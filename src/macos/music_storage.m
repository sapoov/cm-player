#import "music_storage.h"
#include <sys/stat.h>

NSURL *musicDataDirectory(NSSearchPathDirectory directory) {
  NSURL *root = [NSFileManager.defaultManager URLsForDirectory:directory
                                                  inDomains:NSUserDomainMask].firstObject;
  NSString *identifier = NSBundle.mainBundle.bundleIdentifier ?: @"local.cm-player";
  return [root URLByAppendingPathComponent:identifier isDirectory:YES];
}

BOOL musicWritePlist(NSDictionary *contents, NSURL *url) {
  NSData *data = [NSPropertyListSerialization dataWithPropertyList:contents
      format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
  return data &&
      [NSFileManager.defaultManager createDirectoryAtURL:url.URLByDeletingLastPathComponent
                           withIntermediateDirectories:YES attributes:nil error:NULL] &&
      [data writeToURL:url options:NSDataWritingAtomic error:NULL];
}

NSArray<NSNumber *> *musicFileVersion(NSURL *url) {
  struct stat info;
  if (stat(url.fileSystemRepresentation, &info) != 0 || !S_ISREG(info.st_mode)) return nil;
  return @[@(info.st_dev), @(info.st_ino), @(info.st_size),
           @(info.st_mtimespec.tv_sec), @(info.st_mtimespec.tv_nsec),
           @(info.st_ctimespec.tv_sec), @(info.st_ctimespec.tv_nsec)];
}
