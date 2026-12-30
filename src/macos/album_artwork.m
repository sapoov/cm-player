#import "album_artwork.h"
#import "music_storage.h"
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>
#include "miniaudio/flac_metadata.h"
#include <stdatomic.h>

static NSArray<NSString *> *coverNames(void) {
  return @[@"cover.jpg", @"cover.png", @"folder.jpg", @"front.jpg"];
}

NSData *musicArtworkData(NSURL *url, AudioFileID file) {
  BOOL opened = !file && AudioFileOpenURL((__bridge CFURLRef)url, kAudioFileReadPermission, 0, &file) == noErr;
  CFDataRef cover = NULL;
  if (file) {
    UInt32 size = sizeof(cover);
    AudioFileGetProperty(file, kAudioFilePropertyAlbumArtwork, &size, &cover);
  }
  if (opened) AudioFileClose(file);
  NSData *picture = CFBridgingRelease(cover);
  if (picture.length) return picture;

  if ([url.pathExtension.lowercaseString isEqualToString:@"flac"]) {
    size_t length;
    void *bytes = flac_read_artwork(url.fileSystemRepresentation, &length);
    if (bytes) return [NSData dataWithBytesNoCopy:bytes length:length freeWhenDone:YES];
  }
  NSURL *directory = url.URLByDeletingLastPathComponent;
  for (NSString *name in coverNames()) {
    picture = [NSData dataWithContentsOfURL:[directory URLByAppendingPathComponent:name]
                                  options:NSDataReadingMappedIfSafe error:NULL];
    if (picture.length) return picture;
  }
  return nil;
}

static CGImageRef createThumbnail(NSURL *url) {
  NSData *picture = musicArtworkData(url, NULL);
  if (!picture.length) return NULL;
  CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)picture, NULL);
  if (!source) return NULL;
  NSDictionary *options = @{
    (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
    (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
    (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @384,
  };
  CGImageRef thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
  CFRelease(source);
  return thumbnail;
}

static NSString *thumbnailName(NSArray<NSString *> *paths) {
  NSData *key = [NSPropertyListSerialization dataWithPropertyList:paths
      format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(key.bytes, (CC_LONG)key.length, digest);
  NSMutableString *name = [NSMutableString stringWithCapacity:sizeof(digest) * 2 + 6];
  for (NSUInteger i = 0; i < sizeof(digest); ++i) [name appendFormat:@"%02x", digest[i]];
  return [name stringByAppendingString:@".plist"];
}

static NSDictionary *artworkVersions(NSArray<NSString *> *paths) {
  NSMutableDictionary *versions = [NSMutableDictionary dictionary];
  NSMutableSet *folders = [NSMutableSet set];
  for (NSString *path in paths) {
    NSURL *url = [NSURL fileURLWithPath:path];
    versions[path] = musicFileVersion(url);
    NSURL *folder = url.URLByDeletingLastPathComponent;
    if ([folders containsObject:folder]) continue;
    [folders addObject:folder];
    for (NSString *name in coverNames()) {
      NSURL *cover = [folder URLByAppendingPathComponent:name];
      versions[cover.path] = musicFileVersion(cover);
    }
  }
  return versions;
}

static void saveThumbnail(NSURL *url, NSDictionary *versions, NSData *image) {
  if (!musicWritePlist(@{@"versions": versions, @"image": image}, url)) return;
  static atomic_uint saves;
  if (atomic_fetch_add_explicit(&saves, 1, memory_order_relaxed) % 64 != 0) return;

  NSFileManager *files = NSFileManager.defaultManager;
  NSArray *keys = @[NSURLFileSizeKey, NSURLContentModificationDateKey];
  NSArray<NSURL *> *entries = [files contentsOfDirectoryAtURL:url.URLByDeletingLastPathComponent
                                 includingPropertiesForKeys:keys options:0 error:NULL];
  NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
  NSUInteger bytes = 0;
  for (NSURL *entry in entries) {
    if (![entry.pathExtension isEqualToString:@"plist"]) continue;
    NSDictionary *properties = [entry resourceValuesForKeys:keys error:NULL];
    if (!properties[NSURLFileSizeKey] || !properties[NSURLContentModificationDateKey]) continue;
    bytes += [properties[NSURLFileSizeKey] unsignedIntegerValue];
    [records addObject:@{@"url": entry, @"date": properties[NSURLContentModificationDateKey],
                         @"size": properties[NSURLFileSizeKey]}];
  }
  const NSUInteger budget = 128 * 1024 * 1024;
  if (bytes <= budget) return;
  [records sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"date" ascending:YES]]];
  for (NSDictionary *record in records) {
    if (bytes <= budget) break;
    if ([files removeItemAtURL:record[@"url"] error:NULL]) bytes -= [record[@"size"] unsignedIntegerValue];
  }
}

NSImage *musicAlbumThumbnail(NSArray<NSString *> *paths) {
  NSURL *directory = [musicDataDirectory(NSCachesDirectory) URLByAppendingPathComponent:@"Covers-v1"
                                                                          isDirectory:YES];
  NSURL *location = [directory URLByAppendingPathComponent:thumbnailName(paths)];
  NSDictionary *versions = artworkVersions(paths);
  NSDictionary *entry = [NSDictionary dictionaryWithContentsOfURL:location error:NULL];
  NSData *cached = entry[@"image"];
  if ([entry[@"versions"] isEqual:versions] && [cached isKindOfClass:NSData.class]) {
    if (!cached.length) return nil;
    NSImage *image = [[NSImage alloc] initWithData:cached];
    if (image) return image;
  }
  for (NSString *path in paths) {
    CGImageRef thumbnail = createThumbnail([NSURL fileURLWithPath:path]);
    if (!thumbnail) continue;
    NSMutableData *png = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png,
                                                                        CFSTR("public.png"), 1, NULL);
    if (destination) {
      CGImageDestinationAddImage(destination, thumbnail, NULL);
      if (CGImageDestinationFinalize(destination)) {
        saveThumbnail(location, versions, png);
      }
      CFRelease(destination);
    }
    NSImage *image = [[NSImage alloc] initWithCGImage:thumbnail size:NSZeroSize];
    CGImageRelease(thumbnail);
    return image;
  }
  saveThumbnail(location, versions, NSData.data);
  return nil;
}
