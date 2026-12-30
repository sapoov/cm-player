#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <MediaPlayer/MediaPlayer.h>

#import "album_artwork.h"
#import "audio_settings.h"
#import "cassette_ui.h"
#import "music_queue.h"
#import "music_storage.h"
#include <math.h>
#include <stdatomic.h>

#include "playback/playback.h"

static NSString *const ThemePreference = @"DeckTheme";
static NSString *const SizePreference = @"DeckSize";
static NSString *const AlwaysOnTopPreference = @"AlwaysOnTop";
static NSString *const HasLaunchedPreference = @"HasLaunched";
static NSString *const PlaybackSessionPreference = @"PlaybackSession";
static NSString *const PlaybackPositionPreference = @"PlaybackPosition";
static const float displayScales[] = {.875f, 1, 1.2f};

static NSURL *playbackQueueURL(void) {
  return [musicDataDirectory(NSApplicationSupportDirectory) URLByAppendingPathComponent:@"PlaybackQueue.plist"];
}

static NSDictionary *readMetadata(NSURL *url) {
  NSMutableDictionary *info = [@{
    MPMediaItemPropertyTitle: url.lastPathComponent.stringByDeletingPathExtension,
    MPNowPlayingInfoPropertyMediaType: @(MPNowPlayingInfoMediaTypeAudio),
  } mutableCopy];

  AudioFileID file;
  if (AudioFileOpenURL((__bridge CFURLRef)url, kAudioFileReadPermission, 0,
                       &file) != noErr) {
    return info;
  }

  CFDictionaryRef properties = NULL;
  UInt32 size = sizeof(properties);
  if (AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size,
                           &properties) == noErr) {
    NSDictionary *tags = CFBridgingRelease(properties);
    info[MPMediaItemPropertyTitle] =
        tags[@kAFInfoDictionary_Title] ?: info[MPMediaItemPropertyTitle];
    info[MPMediaItemPropertyArtist] = tags[@kAFInfoDictionary_Artist];
    info[MPMediaItemPropertyAlbumTitle] = tags[@kAFInfoDictionary_Album];
  }

  Float64 duration = 0;
  size = sizeof(duration);
  if (AudioFileGetProperty(file, kAudioFilePropertyEstimatedDuration, &size,
                           &duration) == noErr && duration > 0) {
    info[MPMediaItemPropertyPlaybackDuration] = @(duration);
  }

  NSData *picture = musicArtworkData(url, file);
  AudioFileClose(file);
  NSImage *image = picture ? [[NSImage alloc] initWithData:picture] : nil;
  if (image && image.size.width > 0 && image.size.height > 0) {
    info[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc]
        initWithBoundsSize:image.size requestHandler:^NSImage *(CGSize size) {
          (void)size;
          return image;
        }];
  }
  return info;
}

static void freePaths(char **paths, NSUInteger count) {
  for (NSUInteger index = 0; index < count; ++index) {
    free(paths[index]);
  }
  free(paths);
}

@interface PlayerApp : NSObject <NSApplicationDelegate, NSMenuItemValidation>
- (void)openMusic:(id)sender;
@end

@implementation PlayerApp {
  NSWindow *_window;
  CassetteUI *_deck;
  NSMenu *_viewMenu;
  float _volume;
  NSArray<NSString *> *_paths;
  char **_filePaths;
  Playback *_playback;
  AudioSettingsPanel *_audioSettings;
  PlaybackOutputConfig _audioOutput;
  NSTimer *_timer;
  _Atomic NSUInteger _importGeneration;

  NSArray<MPRemoteCommand *> *_commands;
  NSURL *_metadataURL;
  NSDictionary *_metadata;
  NSDictionary *_displayMetadata;
  NSCache<NSURL *, NSDictionary *> *_metadataCache;
  NSMutableSet<NSURL *> *_metadataPending;
  PlaybackStatus _published;
  PlaybackStatus _savedPosition;
  NSTimeInterval _lastSessionSave;
  NSArray<NSString *> *_savedQueuePaths;
  NSString *_savedQueueID;
  BOOL _ejectedAtEnd;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  (void)notification;
  atomic_init(&_importGeneration, 0);
  NSMenu *menu = [[NSMenu alloc] init];
  NSMenuItem *application = [[NSMenuItem alloc] init];
  [menu addItem:application];
  application.submenu = [[NSMenu alloc] initWithTitle:@"CM Player"];
  NSMenuItem *open = [application.submenu addItemWithTitle:@"Open Music…"
      action:@selector(openMusic:) keyEquivalent:@"o"];
  open.target = self;
  NSMenuItem *settings = [application.submenu addItemWithTitle:@"Settings…"
      action:@selector(showSettings:) keyEquivalent:@","];
  settings.target = self;
  NSMenuItem *folder = [application.submenu addItemWithTitle:@"Go to Folder…"
      action:@selector(goToFolder:) keyEquivalent:@"g"];
  folder.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
  folder.target = self;
  [application.submenu addItemWithTitle:@"Quit CM Player"
      action:@selector(terminate:) keyEquivalent:@"q"];
  NSMenuItem *view = [[NSMenuItem alloc] init];
  _viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
  view.submenu = _viewMenu;
  [menu addItem:view];
  NSArray<NSString *> *themes = @[@"Cassette — Silver", @"Cassette — Graphite",
                                  @"Cassette — Seafoam", @"Monochrome Theme", @"Cover Wall"];
  NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
  NSInteger theme = [defaults objectForKey:ThemePreference]
      ? [defaults integerForKey:ThemePreference]
      : ([defaults boolForKey:@"MonochromeTheme"] ? DeckMonochrome : DeckSilver);
  if (theme < 0 || theme >= (NSInteger)themes.count) theme = DeckSilver;
  [themes enumerateObjectsUsingBlock:^(NSString *name, NSUInteger index, BOOL *stop) {
    (void)stop;
    NSString *shortcut = index == DeckSilver ? @"1" : index == DeckMonochrome ? @"2"
        : index == DeckCoverWall ? @"3" : @"";
    NSMenuItem *item = [self->_viewMenu addItemWithTitle:name
        action:@selector(selectTheme:) keyEquivalent:shortcut];
    item.target = self;
    item.tag = index;
    item.state = item.tag == theme ? NSControlStateValueOn : NSControlStateValueOff;
  }];
  [_viewMenu addItem:NSMenuItem.separatorItem];

  NSArray<NSString *> *sizes = @[@"Small", @"Medium", @"Large"];
  NSInteger size = [defaults objectForKey:SizePreference] ? [defaults integerForKey:SizePreference] : 1;
  if (size < 0 || size >= (NSInteger)sizes.count) size = 1;
  [sizes enumerateObjectsUsingBlock:^(NSString *name, NSUInteger index, BOOL *stop) {
    (void)stop;
    NSMenuItem *item = [self->_viewMenu addItemWithTitle:name
        action:@selector(selectSize:) keyEquivalent:@""];
    item.target = self;
    item.tag = index;
    item.state = item.tag == size ? NSControlStateValueOn : NSControlStateValueOff;
  }];
  [_viewMenu addItem:NSMenuItem.separatorItem];
  NSMenuItem *browse = [_viewMenu addItemWithTitle:@"Browse Queue"
      action:@selector(toggleBrowser:) keyEquivalent:@"b"];
  browse.target = self;
  NSMenuItem *alwaysOnTop = [_viewMenu addItemWithTitle:@"Always on Top"
      action:@selector(toggleAlwaysOnTop:) keyEquivalent:@""];
  alwaysOnTop.target = self;
  [self addPlayMenuTo:menu];
  NSApp.mainMenu = menu;

  _deck = [[CassetteUI alloc] init];
  if (!_deck) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Couldn’t start the player display.";
    [alert runModal];
    [NSApp terminate:nil];
    return;
  }
  _window = _deck.window;
  [self setAlwaysOnTop:[defaults boolForKey:AlwaysOnTopPreference]];
  _deck.theme = theme;
  [_deck setDisplayScale:displayScales[size]];
  _volume = 1;
  _audioOutput = loadAudioSettings();
  __weak PlayerApp *weakSelf = self;
  _deck.action = ^(DeckAction action, double value) {
    [weakSelf performAction:action value:value];
  };
  _deck.dropFiles = ^(NSArray<NSURL *> *urls) {
    [weakSelf openSelection:urls];
  };
  _deck.fileExplorerClosed = ^{
    PlayerApp *player = weakSelf;
    if (player) ++player->_importGeneration;
  };

  MPRemoteCommandCenter *center = MPRemoteCommandCenter.sharedCommandCenter;
  _commands = @[center.playCommand, center.pauseCommand,
                center.togglePlayPauseCommand, center.previousTrackCommand,
                center.nextTrackCommand, center.changePlaybackPositionCommand];
  for (MPRemoteCommand *command in _commands) {
    command.enabled = NO;
    [command addTarget:self action:@selector(handleRemoteCommand:)];
  }
  center.stopCommand.enabled = NO;
  center.seekForwardCommand.enabled = NO;
  center.seekBackwardCommand.enabled = NO;

  _timer = [NSTimer timerWithTimeInterval:1.0 / 60 target:self
      selector:@selector(tick:) userInfo:nil repeats:YES];
  [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];

  NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
  NSMutableArray<NSURL *> *files = [NSMutableArray array];
  for (NSUInteger index = 1; index < arguments.count; ++index) {
    if (![arguments[index] hasPrefix:@"-psn_"]) {
      [files addObject:[NSURL fileURLWithPath:arguments[index]]];
    }
  }
  if (files.count > 0) {
    [self openSelection:files];
  } else if (![self restoreSavedQueue] && ![defaults boolForKey:HasLaunchedPreference]) {
    [self openMusic:nil];
  }
  [defaults setBool:YES forKey:HasLaunchedPreference];
}

- (BOOL)restoreSavedQueue {
  NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
  NSDictionary *savedQueue = [NSDictionary dictionaryWithContentsOfURL:playbackQueueURL() error:NULL];
  if ([savedQueue[@"paths"] isKindOfClass:NSArray.class] && [savedQueue[@"id"] isKindOfClass:NSString.class]) {
    _savedQueuePaths = savedQueue[@"paths"];
    _savedQueueID = savedQueue[@"id"];
  }
  NSDictionary *position = [defaults dictionaryForKey:PlaybackPositionPreference];
  if (![position[@"id"] isEqual:_savedQueueID]) position = savedQueue[@"initialPosition"];
  if (![position isKindOfClass:NSDictionary.class]) position = nil;
  NSDictionary *legacySession = _savedQueueID ? nil : [defaults dictionaryForKey:PlaybackSessionPreference];
  NSArray *sessionPaths = _savedQueuePaths ?: legacySession[@"paths"];
  if (![sessionPaths isKindOfClass:NSArray.class] || !sessionPaths.count) return NO;
  [self restorePlaybackPaths:sessionPaths position:position ?: legacySession];
  return YES;
}

- (void)addPlayMenuTo:(NSMenu *)menu {
  NSMenuItem *play = [[NSMenuItem alloc] init];
  play.submenu = [[NSMenu alloc] initWithTitle:@"Play"];
  [menu addItem:play];

  NSArray<NSString *> *titles = @[@"Play", @"Previous Track", @"Next Track",
                                  @"Rewind", @"Fast Forward"];
  const DeckAction actions[] = {DeckToggle, DeckPrevious, DeckNext,
                                DeckSetRewinding, DeckSetSpeed};
  for (NSUInteger index = 0; index < titles.count; ++index) {
    DeckAction action = actions[index];
    if (action == DeckPrevious || action == DeckSetRewinding) {
      [play.submenu addItem:NSMenuItem.separatorItem];
    }
    NSMenuItem *item = [play.submenu addItemWithTitle:titles[index]
        action:@selector(performTransportMenuAction:) keyEquivalent:@""];
    item.target = self;
    item.tag = action;
  }
}

- (void)setAlwaysOnTop:(BOOL)enabled {
  NSWindowLevel level = enabled ? NSFloatingWindowLevel : NSNormalWindowLevel;
  _window.level = level;
  [_audioSettings setWindowLevel:level];
}

- (void)toggleAlwaysOnTop:(id)sender {
  (void)sender;
  BOOL enabled = _window.level != NSFloatingWindowLevel;
  [self setAlwaysOnTop:enabled];
  [NSUserDefaults.standardUserDefaults setBool:enabled forKey:AlwaysOnTopPreference];
}

- (void)checkViewItem:(NSMenuItem *)item {
  for (NSMenuItem *choice in _viewMenu.itemArray) {
    if (choice.action == item.action) {
      choice.state = choice == item ? NSControlStateValueOn : NSControlStateValueOff;
    }
  }
}

- (void)selectTheme:(NSMenuItem *)item {
  _deck.theme = item.tag;
  [NSUserDefaults.standardUserDefaults setInteger:item.tag forKey:ThemePreference];
  [self checkViewItem:item];
}

- (void)selectSize:(NSMenuItem *)item {
  [_deck setDisplayScale:displayScales[item.tag]];
  [NSUserDefaults.standardUserDefaults setInteger:item.tag forKey:SizePreference];
  [self checkViewItem:item];
}

- (void)toggleBrowser:(id)sender {
  (void)sender;
  if (!_window.attachedSheet) [_deck toggleBrowser];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)application
                   hasVisibleWindows:(BOOL)visible {
  (void)application;
  if (!visible) {
    [_deck show];
  }
  return YES;
}

- (void)openMusic:(id)sender {
  (void)sender;
  if (_window.attachedSheet) {
    return;
  }
  if (!_window.isKeyWindow) [_deck show];
  if (_deck.theme == DeckCoverWall) {
    [_deck toggleCoverFiles];
    return;
  }
  if (_deck.isTapeEjected) {
    [_deck closeDrawer];
    return;
  }
  ++_importGeneration;
  [self ejectTape];
}

- (void)ejectTape {
  NSURL *directory = nil;
  if (_playback) {
    playback_set_rewinding(_playback, false);
    playback_set_paused(_playback, true);
    playback_set_speed(_playback, PlaybackSpeedNormal);
    PlaybackStatus status = playback_status(_playback);
    _ejectedAtEnd = status.finished;
    directory = [NSURL fileURLWithPath:_paths[status.track_index]].URLByDeletingLastPathComponent;
    [self publishStatus:status];
  }
  [_deck showFileExplorerAt:directory];
}

- (void)goToFolder:(id)sender {
  (void)sender;
  [_deck goToFolder];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
  if (item.action == @selector(goToFolder:)) return _deck.isFileExplorerOpen;
  if (item.action == @selector(toggleAlwaysOnTop:)) {
    item.state = _window.level == NSFloatingWindowLevel ? NSControlStateValueOn : NSControlStateValueOff;
    return _window != nil;
  }
  if (item.action != @selector(performTransportMenuAction:)) return YES;

  PlaybackStatus status = _playback ? playback_status(_playback) : (PlaybackStatus){0};
  BOOL playing = _playback && !status.paused && !status.finished;
  switch ((DeckAction)item.tag) {
    case DeckToggle:
      item.title = playing ? @"Pause" : @"Play";
      return _playback != NULL;
    case DeckPrevious: return status.track_index > 0;
    case DeckNext: return status.track_index + 1 < status.track_count;
    case DeckSetRewinding:
      item.state = status.rewinding ? NSControlStateValueOn : NSControlStateValueOff;
      return playing && (status.rewinding || status.elapsed_frames > 0);
    case DeckSetSpeed:
      item.state = status.rate > 1 ? NSControlStateValueOn : NSControlStateValueOff;
      return playing;
    default: return NO;
  }
}

- (void)performTransportMenuAction:(NSMenuItem *)item {
  if (!_playback || ![self validateMenuItem:item]) return;
  PlaybackStatus status = playback_status(_playback);
  DeckAction action = (DeckAction)item.tag;
  if (action == DeckSetRewinding) {
    [self performAction:action value:!status.rewinding];
  } else if (action == DeckSetSpeed) {
    [self performAction:action value:status.rate > 1 ? PlaybackSpeedNormal : PlaybackSpeedFast];
  } else {
    [self performAction:action value:0];
  }
}

- (PlaybackOutputInfo)audioOutputInfo {
  return _playback ? playback_output_info(_playback) : (PlaybackOutputInfo){0};
}

- (void)showSettings:(id)sender {
  (void)sender;
  if (!_audioSettings) {
    _audioSettings = [[AudioSettingsPanel alloc] init];
    [_audioSettings setWindowLevel:_window.level];
    __weak PlayerApp *weakSelf = self;
    _audioSettings.apply = ^BOOL(PlaybackOutputConfig output) {
      return [weakSelf applyAudioOutput:output];
    };
  }
  [_audioSettings showWithConfig:_audioOutput info:[self audioOutputInfo]];
}

- (BOOL)applyAudioOutput:(PlaybackOutputConfig)output {
  if (_playback) {
    if (!playback_set_rewinding(_playback, false)) return NO;
    PlaybackStatus position = playback_status(_playback);
    BOOL wasPlaying = !position.paused && !position.finished;
    playback_set_paused(_playback, true);
    Playback *replacement = playback_open_with_output(_paths.count, _filePaths, &output, &position);
    if (!replacement) {
      if (wasPlaying) playback_set_paused(_playback, false);
      return NO;
    }
    playback_close(_playback);
    _playback = replacement;
    playback_set_volume(_playback, _volume);
    if (wasPlaying) playback_set_paused(_playback, false);
    [self publishStatus:playback_status(_playback)];
  } else if (!playback_probe_output(&output)) {
    return NO;
  }
  _audioOutput = output;
  saveAudioSettings(output);
  [_audioSettings updateOutputInfo:[self audioOutputInfo]];
  return YES;
}

- (void)openSelection:(NSArray<NSURL *> *)urls {
  NSUInteger generation = ++_importGeneration;
  MusicScanCancelled cancelled = ^BOOL{ return generation != self->_importGeneration; };
  dispatch_async(musicLibraryQueue(), ^{
    NSArray<NSDictionary *> *tags;
    NSArray<NSString *> *paths = musicQueuePaths(urls, &tags, cancelled);
    if (!paths) return;
    dispatch_async(dispatch_get_main_queue(), ^{
      if (generation == self->_importGeneration) {
        [self loadFiles:paths tags:tags position:NULL];
      }
    });
  });
}

- (void)restorePlaybackPaths:(NSArray *)savedPaths position:(NSDictionary *)session {
  NSUInteger generation = ++_importGeneration;
  MusicScanCancelled cancelled = ^BOOL{ return generation != self->_importGeneration; };
  dispatch_async(musicLibraryQueue(), ^{
    NSUInteger savedIndex = [session[@"track"] isKindOfClass:NSNumber.class]
        ? [session[@"track"] unsignedIntegerValue] : 0;
    if (savedIndex >= savedPaths.count) savedIndex = 0;
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    PlaybackStatus position = {0};
    for (NSUInteger index = 0; index < savedPaths.count; ++index) {
      if (cancelled()) return;
      id path = savedPaths[index];
      if (![path isKindOfClass:NSString.class] || ![path isAbsolutePath]) continue;
      NSURL *url = [NSURL fileURLWithPath:path];
      NSNumber *regularFile = nil;
      [url getResourceValue:&regularFile forKey:NSURLIsRegularFileKey error:nil];
      if (!regularFile.boolValue) continue;
      if (index < savedIndex) {
        ++position.track_index;
      } else if (index == savedIndex && [session[@"frames"] isKindOfClass:NSNumber.class] &&
                 [session[@"rate"] isKindOfClass:NSNumber.class]) {
        position.elapsed_frames = (uint64_t)MAX(0, [session[@"frames"] longLongValue]);
        position.sample_rate = [session[@"rate"] unsignedIntValue];
      }
      [paths addObject:path];
    }
    if (position.track_index >= paths.count) position.track_index = 0;
    NSArray<NSDictionary *> *tags = musicTrackTags(paths, NO, cancelled);
    if (!tags) return;
    dispatch_async(dispatch_get_main_queue(), ^{
      if (generation != self->_importGeneration) return;
      PlaybackStatus restored = position;
      [self loadFiles:paths tags:tags position:&restored];
    });
    NSArray<NSDictionary *> *updatedTags = musicTrackTags(paths, YES, cancelled);
    if (updatedTags && ![updatedTags isEqualToArray:tags]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (generation == self->_importGeneration && [self->_paths isEqualToArray:paths]) {
          [self->_deck refreshQueueTags:updatedTags];
        }
      });
    }
  });
}

- (Playback *)openQueue:(size_t)count paths:(char **)paths position:(const PlaybackStatus *)position {
  Playback *playback = playback_open_with_output(count, paths, &_audioOutput, position);
  if (!playback && _audioOutput.device_uid[0]) {
    PlaybackOutputConfig fallback = _audioOutput;
    fallback.device_uid[0] = '\0';
    fallback.allow_hardware_rate_change = false;
    playback = playback_open_with_output(count, paths, &fallback, position);
  }
  return playback;
}

- (void)loadFiles:(NSArray<NSString *> *)paths tags:(NSArray<NSDictionary *> *)tags
         position:(const PlaybackStatus *)position {
  char **filePaths = paths.count ? calloc(paths.count, sizeof(*filePaths)) : NULL;
  for (NSUInteger index = 0; filePaths && index < paths.count; ++index) {
    const char *path = paths[index].fileSystemRepresentation;
    filePaths[index] = path ? strdup(path) : NULL;
    if (!filePaths[index]) {
      freePaths(filePaths, index);
      return;
    }
  }
  Playback *playback = filePaths ? [self openQueue:paths.count paths:filePaths position:position] : NULL;
  if (!playback && filePaths && position && position->elapsed_frames) {
    PlaybackStatus start = {.track_index = position->track_index};
    playback = [self openQueue:paths.count paths:filePaths position:&start];
  }
  if (!playback && filePaths && position && position->track_index) {
    playback = [self openQueue:paths.count paths:filePaths position:NULL];
  }
  if (!playback) {
    if (filePaths) {
      freePaths(filePaths, paths.count);
    }
    if (position) {
      if (!_deck.isFileExplorerOpen) [self openMusic:nil];
      return;
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Couldn’t play the selected files.";
    [alert beginSheetModalForWindow:_window completionHandler:nil];
    return;
  }

  [self closePlayback];
  [_deck hideFileExplorer];
  _paths = [paths copy];
  _filePaths = filePaths;
  _playback = playback;
  _metadataCache = [[NSCache alloc] init];
  _metadataCache.countLimit = 4;
  _metadataPending = [NSMutableSet set];
  [_deck setQueuePaths:paths tags:tags];
  playback_set_volume(playback, _volume);
  if (!position) playback_set_paused(playback, false);
  [self savePlaybackSession:playback_status(playback) force:YES];
  [_audioSettings updateOutputInfo:[self audioOutputInfo]];
  [self updateNowPlaying];
}

- (void)savePlaybackSession:(PlaybackStatus)status force:(BOOL)force {
  uint64_t frames = status.finished ? 0 : status.elapsed_frames;
  NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
  BOOL changedState = status.track_index != _savedPosition.track_index ||
      status.paused != _savedPosition.paused || status.finished != _savedPosition.finished;
  if (!force && !changedState &&
      (now - _lastSessionSave < 5 ||
       (frames == _savedPosition.elapsed_frames && status.sample_rate == _savedPosition.sample_rate))) {
    return;
  }
  NSMutableDictionary *position = [@{
    @"track": @(status.track_index),
    @"frames": @(frames), @"rate": @(status.sample_rate),
  } mutableCopy];
  if (force && [_savedQueuePaths isEqualToArray:_paths]) _savedQueuePaths = _paths;
  if (force && _savedQueuePaths != _paths) {
    NSString *identifier = NSUUID.UUID.UUIDString;
    if (musicWritePlist(@{@"paths": _paths, @"id": identifier, @"initialPosition": position},
                       playbackQueueURL())) {
      _savedQueueID = identifier;
      _savedQueuePaths = _paths;
      [NSUserDefaults.standardUserDefaults removeObjectForKey:PlaybackSessionPreference];
    }
  }
  if (_savedQueuePaths == _paths) {
    position[@"id"] = _savedQueueID;
    [NSUserDefaults.standardUserDefaults setObject:position forKey:PlaybackPositionPreference];
  }
  _savedPosition = status;
  _savedPosition.elapsed_frames = frames;
  _lastSessionSave = now;
}

- (void)closePlayback {
  _ejectedAtEnd = NO;
  if (_playback) {
    playback_close(_playback);
    _playback = NULL;
    freePaths(_filePaths, _paths.count);
    _filePaths = NULL;
    _paths = nil;
  }
  _metadataURL = nil;
  _metadata = nil;
  _displayMetadata = nil;
  _metadataCache = nil;
  _metadataPending = nil;
  _deck.coverArt = nil;
}

- (void)setPlaybackPaused:(BOOL)paused {
  playback_set_speed(_playback, PlaybackSpeedNormal);
  if (!playback_set_rewinding(_playback, false) && !paused) return;
  if (playback_set_paused(_playback, paused) && !paused) {
    _ejectedAtEnd = NO;
    [_deck seatTape];
  }
}

- (MPRemoteCommandHandlerStatus)handleRemoteCommand:(MPRemoteCommandEvent *)event {
  // Serialize input and playback lifetime on the AppKit thread.
  dispatch_async(dispatch_get_main_queue(), ^{
    [self performRemoteCommand:event];
  });
  return MPRemoteCommandHandlerStatusSuccess;
}

- (void)performAction:(DeckAction)action value:(double)value {
  if (action == DeckOpen) {
    [self openMusic:nil];
    return;
  }
  if (action == DeckVolume || action == DeckSetVolume) {
    _volume = fminf(1, fmaxf(0, action == DeckSetVolume ? value : _volume + value));
    if (_playback) {
      playback_set_volume(_playback, _volume);
    }
    return;
  }
  if (!_playback) {
    return;
  }
  PlaybackStatus status = playback_status(_playback);
  switch (action) {
    case DeckToggle:
      [self setPlaybackPaused:!status.paused && !status.finished];
      break;
    case DeckPrevious:
    case DeckNext:
      if (playback_skip(_playback, action == DeckNext)) {
        playback_set_speed(_playback, PlaybackSpeedNormal);
      }
      break;
    case DeckSeek: playback_seek(_playback, value); break;
    case DeckSetSpeed:
      if (value == PlaybackSpeedNormal || !status.rewinding ||
          playback_set_rewinding(_playback, false)) {
        playback_set_speed(_playback, (PlaybackSpeed)value);
      }
      break;
    case DeckSetRewinding:
      if (playback_set_rewinding(_playback, value != 0) && value != 0) {
        playback_set_speed(_playback, PlaybackSpeedNormal);
      }
      break;
    case DeckSelectTrack:
      if (playback_select(_playback, (size_t)value)) {
        [self setPlaybackPaused:NO];
      }
      break;
    default: break;
  }
  [self publishStatus:playback_status(_playback)];
}

- (void)performRemoteCommand:(MPRemoteCommandEvent *)event {
  if (!_playback) {
    return;
  }
  MPRemoteCommandCenter *center = MPRemoteCommandCenter.sharedCommandCenter;
  if (event.command == center.playCommand || event.command == center.pauseCommand) {
    [self setPlaybackPaused:event.command == center.pauseCommand];
    [self publishStatus:playback_status(_playback)];
  } else if (event.command == center.togglePlayPauseCommand) {
    [self performAction:DeckToggle value:0];
  } else if (event.command == center.previousTrackCommand) {
    [self performAction:DeckPrevious value:0];
  } else if (event.command == center.nextTrackCommand) {
    [self performAction:DeckNext value:0];
  } else if (event.command == center.changePlaybackPositionCommand) {
    [self performAction:DeckSeek value:((MPChangePlaybackPositionCommandEvent *)event).positionTime];
  }
}

- (void)tick:(NSTimer *)timer {
  (void)timer;
  [self updateNowPlaying];
  PlaybackStatus status = _playback ? playback_status(_playback) : (PlaybackStatus){0};
  if (_playback) [self savePlaybackSession:status force:NO];
  NSDictionary *display = _displayMetadata ?: _metadata;
  NSString *detail = display[MPMediaItemPropertyArtist] ?: display[MPMediaItemPropertyAlbumTitle];
  [_deck update:status title:display[MPMediaItemPropertyTitle] detail:detail
       duration:[_metadata[MPMediaItemPropertyPlaybackDuration] doubleValue] volume:_volume];
}

- (void)updateNowPlaying {
  if (!_playback) {
    return;
  }
  PlaybackStatus current = playback_status(_playback);
  if (current.finished && !_ejectedAtEnd) {
    if (_deck.theme == DeckCoverWall) {
      _ejectedAtEnd = YES;
      [self publishStatus:current];
    } else {
      [self ejectTape];
    }
    return;
  }
  if (!current.finished) _ejectedAtEnd = NO;
  if (!_metadataURL || current.track_index != _published.track_index ||
      current.paused != _published.paused || current.finished != _published.finished ||
      current.rate != _published.rate) {
    [self publishStatus:current];
  }
}

- (void)displayMetadata:(NSDictionary *)metadata {
  _displayMetadata = metadata;
  MPMediaItemArtwork *art = metadata[MPMediaItemPropertyArtwork];
  _deck.coverArt = art ? [art imageWithSize:art.bounds.size] : nil;
}

- (void)requestMetadata:(NSURL *)url {
  if ([_metadataCache objectForKey:url] || [_metadataPending containsObject:url]) return;
  NSMutableSet<NSURL *> *pending = _metadataPending;
  [pending addObject:url];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    NSDictionary *metadata = readMetadata(url);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self->_metadataPending != pending) return;
      [pending removeObject:url];
      [self->_metadataCache setObject:metadata forKey:url];
      PlaybackStatus current = playback_status(self->_playback);
      NSURL *currentURL = [NSURL fileURLWithPath:self->_paths[current.track_index]];
      if (!current.finished && [currentURL isEqual:url] && [self->_metadataURL isEqual:url]) {
        self->_metadata = metadata;
        [self displayMetadata:metadata];
        [self publishStatus:current];
      }
    });
  });
}

- (void)publishStatus:(PlaybackStatus)status {
  NSURL *url = [NSURL fileURLWithPath:_paths[status.track_index]];
  if (![_metadataURL isEqual:url]) {
    _metadataURL = url;
    NSDictionary *ready = [_metadataCache objectForKey:url];
    _metadata = ready ?: @{MPMediaItemPropertyTitle:
        url.lastPathComponent.stringByDeletingPathExtension,
        MPNowPlayingInfoPropertyMediaType: @(MPNowPlayingInfoMediaTypeAudio)};
    if (ready) {
      [self displayMetadata:ready];
    } else {
      [self requestMetadata:url];
    }
    if (status.track_index + 1 < _paths.count) {
      [self requestMetadata:[NSURL fileURLWithPath:_paths[status.track_index + 1]]];
    }
  }

  bool playing = !status.paused && !status.finished;
  NSMutableDictionary *info = [_metadata mutableCopy];
  info[MPNowPlayingInfoPropertyElapsedPlaybackTime] =
      @((double)status.elapsed_frames / status.sample_rate);
  info[MPNowPlayingInfoPropertyPlaybackRate] = @(playing ? status.rate : 0.0);
  info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = @(status.track_index);
  info[MPNowPlayingInfoPropertyPlaybackQueueCount] = @(status.track_count);

  MPNowPlayingInfoCenter *nowPlaying = MPNowPlayingInfoCenter.defaultCenter;
  nowPlaying.nowPlayingInfo = info;
  nowPlaying.playbackState = status.finished ? MPNowPlayingPlaybackStateStopped
      : status.paused ? MPNowPlayingPlaybackStatePaused : MPNowPlayingPlaybackStatePlaying;

  MPRemoteCommandCenter *center = MPRemoteCommandCenter.sharedCommandCenter;
  center.playCommand.enabled = !playing;
  center.pauseCommand.enabled = playing;
  center.togglePlayPauseCommand.enabled = YES;
  center.previousTrackCommand.enabled = status.track_index > 0;
  center.nextTrackCommand.enabled = status.track_index + 1 < status.track_count;
  center.changePlaybackPositionCommand.enabled = info[MPMediaItemPropertyPlaybackDuration] != nil;

  _published = status;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  (void)notification;
  ++_importGeneration;
  [_timer invalidate];
  if (_playback) [self savePlaybackSession:playback_status(_playback) force:YES];
  for (MPRemoteCommand *command in _commands) {
    [command removeTarget:self];
  }
  [self clearNowPlaying];
  [self closePlayback];
  _window = nil;
  _deck = nil;
}

- (void)clearNowPlaying {
  for (MPRemoteCommand *command in _commands) {
    command.enabled = NO;
  }
  MPNowPlayingInfoCenter *nowPlaying = MPNowPlayingInfoCenter.defaultCenter;
  nowPlaying.playbackState = MPNowPlayingPlaybackStateStopped;
  nowPlaying.nowPlayingInfo = nil;
}
@end

int main(void) {
  @autoreleasepool {
    NSApplication *app = NSApplication.sharedApplication;
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    __attribute__((objc_precise_lifetime)) PlayerApp *delegate = [[PlayerApp alloc] init];
    app.delegate = delegate;
    [app run];
  }
  return 0;
}
