#import "music_queue.h"
#import "music_storage.h"

#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>

#include "miniaudio/flac_metadata.h"

NSString *const MusicDiscNumberKey = @"disc number";

@interface AlbumTrack : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *albumGroup;
@property (nonatomic, copy) NSDictionary *tags;
@property (nonatomic) NSInteger disc;
@property (nonatomic) NSInteger track;
@end

@implementation AlbumTrack
@end

static NSDictionary *audioFileTags(NSURL *url) {
  AudioFileID file;
  if (AudioFileOpenURL((__bridge CFURLRef)url, kAudioFileReadPermission, 0,
                       &file) != noErr) {
    return nil;
  }
  CFDictionaryRef tags = NULL;
  UInt32 size = sizeof(tags);
  AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size, &tags);
  AudioFileClose(file);
  return CFBridgingRelease(tags);
}

static NSInteger mp3DiscNumber(NSURL *url) {
  AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
  dispatch_semaphore_t loaded = dispatch_semaphore_create(0);
  __block NSInteger disc = 0;
  [asset loadMetadataForFormat:AVMetadataFormatID3Metadata
      completionHandler:^(NSArray<AVMetadataItem *> *items, NSError *error) {
        if (!error) {
          NSArray<AVMetadataItem *> *discItems = [AVMetadataItem
              metadataItemsFromArray:items
               filteredByIdentifier:AVMetadataIdentifierID3MetadataPartOfASet];
          disc = discItems.firstObject.stringValue.integerValue;
        }
        dispatch_semaphore_signal(loaded);
      }];
  dispatch_semaphore_wait(loaded, DISPATCH_TIME_FOREVER);
  return disc;
}

static NSDictionary *musicFileTags(NSURL *url) {
  NSDictionary *tags = audioFileTags(url) ?: @{};
  NSString *extension = url.pathExtension.lowercaseString;
  NSInteger disc = 0;
  NSInteger track = 0;
  if ([extension isEqualToString:@"flac"]) {
    FlacTrackNumbers numbers = flac_read_track_numbers(url.fileSystemRepresentation);
    disc = numbers.disc;
    track = numbers.track;
  } else if ([extension isEqualToString:@"mp3"] && tags.count > 0) {
    disc = mp3DiscNumber(url);
  }
  NSMutableDictionary *normalized = [NSMutableDictionary dictionary];
  for (NSString *key in @[@kAFInfoDictionary_Title, @kAFInfoDictionary_Artist,
                            @kAFInfoDictionary_Album, @kAFInfoDictionary_TrackNumber]) {
    id value = tags[key];
    if ([value isKindOfClass:NSString.class] ||
        ([key isEqualToString:@kAFInfoDictionary_TrackNumber] && [value isKindOfClass:NSNumber.class])) {
      normalized[key] = value;
    }
  }
  if (disc > 0) {
    normalized[MusicDiscNumberKey] = @(disc);
  }
  if (track > 0) {
    normalized[@kAFInfoDictionary_TrackNumber] = @(track);
  }
  return normalized;
}

dispatch_queue_t musicLibraryQueue(void) {
  static dispatch_queue_t queue;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    queue = dispatch_queue_create("local.cm-player.library", attributes);
  });
  return queue;
}

static NSURL *tagCacheURL(void) {
  return [musicDataDirectory(NSCachesDirectory) URLByAppendingPathComponent:@"TrackTags-v1.plist"];
}

static NSMutableDictionary *readTagCache(void) {
  return [[NSDictionary dictionaryWithContentsOfURL:tagCacheURL() error:NULL] mutableCopy]
      ?: [NSMutableDictionary dictionary];
}

static NSDictionary *cachedTags(NSURL *url, NSMutableDictionary *cache, BOOL refresh, BOOL *changed) {
  NSString *path = url.path;
  NSDictionary *entry = cache[path];
  NSDictionary *tags = [entry isKindOfClass:NSDictionary.class] ? entry[@"tags"] : nil;
  if (![tags isKindOfClass:NSDictionary.class]) tags = nil;
  if (!refresh) return tags ?: @{};

  NSArray *version = musicFileVersion(url);
  if (!version) return @{};
  if (tags && [entry[@"version"] isEqual:version]) return tags;
  tags = musicFileTags(url);
  cache[path] = @{@"version": version, @"tags": tags};
  *changed = YES;
  return tags;
}

NSArray<NSDictionary *> *musicTrackTags(NSArray<NSString *> *paths, BOOL refresh,
                                        MusicScanCancelled cancelled) {
  NSMutableDictionary *cache = readTagCache();
  NSMutableArray *tags = [NSMutableArray arrayWithCapacity:paths.count];
  BOOL changed = NO;
  for (NSString *path in paths) {
    if (cancelled && cancelled()) return nil;
    @autoreleasepool {
      [tags addObject:cachedTags([NSURL fileURLWithPath:path], cache, refresh, &changed)];
    }
  }
  if (changed) musicWritePlist(cache, tagCacheURL());
  return tags;
}

BOOL musicFileExtensionSupported(NSURL *url) {
  return [@[@"flac", @"wav", @"wave", @"mp3"] containsObject:url.pathExtension.lowercaseString];
}

static AlbumTrack *albumTrack(NSURL *url, NSDictionary *tags) {
  AlbumTrack *item = [[AlbumTrack alloc] init];
  item.path = url.path;
  item.tags = tags;
  NSString *album = tags[@kAFInfoDictionary_Album];
  item.albumGroup = album.length > 0
      ? [@"album:" stringByAppendingString:album]
      : [@"folder:" stringByAppendingString:url.URLByDeletingLastPathComponent.path];
  item.track = [tags[@kAFInfoDictionary_TrackNumber] integerValue];
  item.disc = [tags[MusicDiscNumberKey] integerValue];
  return item;
}

static NSComparisonResult naturalPathOrder(NSString *first, NSString *second) {
  NSComparisonResult order = [first localizedStandardCompare:second];
  return order == NSOrderedSame ? [first compare:second] : order;
}

static NSArray<AlbumTrack *> *directoryTracks(NSURL *directory, NSMutableDictionary *cache,
                                             BOOL *changed, MusicScanCancelled cancelled) {
  NSArray *keys = @[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey];
  NSDirectoryEnumerator<NSURL *> *files = [NSFileManager.defaultManager
      enumeratorAtURL:directory includingPropertiesForKeys:keys
      options:NSDirectoryEnumerationSkipsHiddenFiles | NSDirectoryEnumerationSkipsPackageDescendants
      errorHandler:nil];
  NSMutableArray<AlbumTrack *> *tracks = [NSMutableArray array];
  for (NSURL *url in files) {
    if (cancelled && cancelled()) return nil;
    @autoreleasepool {
      NSDictionary *values = [url resourceValuesForKeys:keys error:NULL];
      if ([values[NSURLIsRegularFileKey] boolValue] &&
          ![values[NSURLIsSymbolicLinkKey] boolValue] && musicFileExtensionSupported(url)) {
        [tracks addObject:albumTrack(url, cachedTags(url, cache, YES, changed))];
      }
    }
  }

  // Keep albums in the order of their first natural path.
  [tracks sortUsingComparator:^NSComparisonResult(AlbumTrack *a, AlbumTrack *b) {
    return naturalPathOrder(a.path, b.path);
  }];
  NSMutableDictionary<NSString *, NSMutableArray<AlbumTrack *> *> *groups = [NSMutableDictionary dictionary];
  NSMutableArray<NSMutableArray<AlbumTrack *> *> *albums = [NSMutableArray array];
  for (AlbumTrack *track in tracks) {
    NSMutableArray *album = groups[track.albumGroup];
    if (!album) {
      album = groups[track.albumGroup] = [NSMutableArray array];
      [albums addObject:album];
    }
    [album addObject:track];
  }
  [tracks removeAllObjects];
  for (NSMutableArray *album in albums) {
    [album sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(AlbumTrack *a, AlbumTrack *b) {
      NSInteger discA = MAX(a.disc, 1), discB = MAX(b.disc, 1);
      if (discA != discB) return discA < discB ? NSOrderedAscending : NSOrderedDescending;
      NSInteger trackA = a.track > 0 ? a.track : NSIntegerMax;
      NSInteger trackB = b.track > 0 ? b.track : NSIntegerMax;
      return trackA == trackB ? NSOrderedSame
          : trackA < trackB ? NSOrderedAscending : NSOrderedDescending;
    }];
    [tracks addObjectsFromArray:album];
  }
  return tracks;
}

NSArray<NSString *> *musicQueuePaths(NSArray<NSURL *> *selection,
                                    NSArray<NSDictionary *> **tags, MusicScanCancelled cancelled) {
  NSMutableArray<NSString *> *paths = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *trackTags = [NSMutableArray array];
  NSMutableDictionary *cache = readTagCache();
  BOOL changed = NO;
  for (NSURL *url in selection) {
    if (cancelled && cancelled()) return nil;
    if (!url.isFileURL) {
      continue;
    }
    NSURL *file = url.URLByResolvingSymlinksInPath;
    NSNumber *directory = nil;
    [file getResourceValue:&directory forKey:NSURLIsDirectoryKey error:NULL];
    if (directory.boolValue) {
      NSArray<AlbumTrack *> *tracks = directoryTracks(file, cache, &changed, cancelled);
      if (!tracks) return nil;
      for (AlbumTrack *track in tracks) {
        [paths addObject:track.path];
        [trackTags addObject:track.tags];
      }
    } else {
      [paths addObject:url.path];
      [trackTags addObject:cachedTags(url, cache, YES, &changed)];
    }
  }
  *tags = trackTags;
  if (changed) musicWritePlist(cache, tagCacheURL());
  return paths;
}
