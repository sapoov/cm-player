#import "file_explorer.h"
#import "music_queue.h"

enum { FileRows = 6, FileRowHeight = 24 };

@interface FileEntry : NSObject
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) BOOL folder;
@end

@implementation FileEntry
@end

static NSArray<FileEntry *> *readDirectory(NSURL *directory, NSError **error) {
  NSArray *keys = @[NSURLIsDirectoryKey, NSURLIsRegularFileKey, NSURLIsPackageKey,
                    NSURLIsSymbolicLinkKey, NSURLLocalizedNameKey];
  NSArray<NSURL *> *urls = [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory
      includingPropertiesForKeys:keys options:NSDirectoryEnumerationSkipsHiddenFiles error:error];
  if (!urls) return nil;

  NSMutableArray<FileEntry *> *entries = [NSMutableArray array];
  for (NSURL *url in urls) {
    @autoreleasepool {
      NSDictionary *values = [url resourceValuesForKeys:keys error:NULL];
      NSDictionary *kind = [values[NSURLIsSymbolicLinkKey] boolValue]
          ? [url.URLByResolvingSymlinksInPath resourceValuesForKeys:keys error:NULL] : values;
      BOOL folder = [kind[NSURLIsDirectoryKey] boolValue] && ![kind[NSURLIsPackageKey] boolValue];
      BOOL audio = [kind[NSURLIsRegularFileKey] boolValue] && musicFileExtensionSupported(url);
      if (!folder && !audio) continue;
      FileEntry *entry = [[FileEntry alloc] init];
      entry.url = url;
      entry.name = values[NSURLLocalizedNameKey] ?: url.lastPathComponent;
      entry.folder = folder;
      [entries addObject:entry];
    }
  }
  [entries sortUsingComparator:^NSComparisonResult(FileEntry *a, FileEntry *b) {
    if (a.folder != b.folder) return a.folder ? NSOrderedAscending : NSOrderedDescending;
    return [a.name localizedStandardCompare:b.name];
  }];
  return entries;
}

static BOOL hitFileElement(Clay_ElementId id, Clay_Vector2 point) {
  Clay_ElementData item = Clay_GetElementData(id);
  Clay_BoundingBox box = item.boundingBox;
  return item.found && point.x >= box.x && point.x < box.x + box.width &&
      point.y >= box.y && point.y < box.y + box.height;
}

@implementation FileExplorer {
  SDL_Renderer *_renderer;
  DeckRenderer *_text;
  NSArray<NSURL *> *_places;
  NSArray<NSString *> *_placeNames;
  NSArray<FileEntry *> *_entries;
  NSString *_error;
  NSUInteger _generation;
  NSUInteger _first;
  NSUInteger _cursor;
  NSUInteger _anchor;
  NSUInteger _placeCursor;
  NSMutableIndexSet *_selectedRows;
  BOOL _placeFocus;
  BOOL _loading;
}

- (instancetype)initWithRenderer:(SDL_Renderer *)renderer text:(DeckRenderer *)text {
  if ((self = [super init])) {
    _renderer = renderer;
    _text = text;
    NSURL *home = NSFileManager.defaultManager.homeDirectoryForCurrentUser;
    _places = @[home, [home URLByAppendingPathComponent:@"Music" isDirectory:YES],
        [home URLByAppendingPathComponent:@"Downloads" isDirectory:YES],
        [home URLByAppendingPathComponent:@"Desktop" isDirectory:YES],
        [NSURL fileURLWithPath:@"/Volumes" isDirectory:YES]];
    _placeNames = @[@"Home", @"Music", @"Downloads", @"Desktop", @"Volumes"];
    _directory = [NSFileManager.defaultManager fileExistsAtPath:_places[1].path] ? _places[1] : home;
    _anchor = _cursor = NSNotFound;
    _selectedRows = [NSMutableIndexSet indexSet];
  }
  return self;
}

- (void)navigateTo:(NSURL *)directory {
  if (!directory.isFileURL) return;
  NSUInteger generation = ++_generation;
  _loading = YES;
  _error = nil;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError *error = nil;
    NSArray<FileEntry *> *entries = readDirectory(directory, &error);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (generation != self->_generation) return;
      self->_loading = NO;
      if (!entries) {
        self->_error = error.localizedDescription ?: @"Couldn’t open this folder.";
        return;
      }
      self->_directory = directory;
      self->_entries = entries;
      self->_first = 0;
      self->_anchor = self->_cursor = NSNotFound;
      [self->_selectedRows removeAllIndexes];
      NSUInteger place = [self->_places indexOfObject:directory];
      if (place != NSNotFound) self->_placeCursor = place;
    });
  });
}

- (void)refresh {
  [self navigateTo:_directory];
}

- (FileEntry *)selection {
  return _selectedRows.count == 1 ? _entries[_selectedRows.firstIndex] : nil;
}

- (void)selectRow:(NSUInteger)row modifiers:(NSEventModifierFlags)modifiers {
  _cursor = row;
  if ((modifiers & NSEventModifierFlagShift) && _anchor != NSNotFound) {
    [_selectedRows removeAllIndexes];
    NSUInteger first = MIN(_anchor, row), last = MAX(_anchor, row);
    [_selectedRows addIndexesInRange:NSMakeRange(first, last - first + 1)];
  } else if (modifiers & NSEventModifierFlagCommand) {
    _anchor = row;
    if ([_selectedRows containsIndex:row]) {
      [_selectedRows removeIndex:row];
    } else {
      [_selectedRows addIndex:row];
    }
  } else {
    _anchor = row;
    [_selectedRows removeAllIndexes];
    [_selectedRows addIndex:row];
  }
}

- (void)openSelection {
  if (_loading) return;
  if (_selectedRows.count > 1) {
    [self playSelection];
    return;
  }
  FileEntry *entry = [self selection];
  if (!entry) return;
  if (entry.folder) {
    [self navigateTo:entry.url];
  } else {
    self.openURLs(@[entry.url]);
  }
}

- (void)playSelection {
  if (_loading) return;
  if (!_selectedRows.count) {
    self.openURLs(@[_directory]);
    return;
  }
  NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:_selectedRows.count];
  [_selectedRows enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *stop) {
    (void)stop;
    [urls addObject:self->_entries[index].url];
  }];
  self.openURLs(urls);
}

- (void)up {
  NSURL *parent = _directory.URLByDeletingLastPathComponent;
  if (parent && ![parent isEqual:_directory]) [self navigateTo:parent];
}

- (BOOL)handleKey:(unichar)key modifiers:(NSEventModifierFlags)modifiers {
  switch (key) {
    case '\t':
    case NSBackTabCharacter: _placeFocus = !_placeFocus; return YES;
    case NSBackspaceCharacter:
    case NSDeleteCharacter: [self up]; return YES;
    case NSLeftArrowFunctionKey: _placeFocus = YES; return YES;
    case NSRightArrowFunctionKey: _placeFocus = NO; return YES;
    case '\r':
    case NSEnterCharacter:
      if (_placeFocus) {
        [self navigateTo:_places[_placeCursor]];
        _placeFocus = NO;
      } else {
        [self openSelection];
      }
      return YES;
    case NSUpArrowFunctionKey:
    case NSDownArrowFunctionKey: {
      NSInteger step = key == NSUpArrowFunctionKey ? -1 : 1;
      if (_placeFocus) {
        _placeCursor = (NSUInteger)MIN((NSInteger)_places.count - 1, MAX(0, (NSInteger)_placeCursor + step));
      } else if (_entries.count > 0) {
        NSInteger cursor = _cursor == NSNotFound ? (NSInteger)_first : (NSInteger)_cursor + step;
        [self selectRow:(NSUInteger)MIN((NSInteger)_entries.count - 1, MAX(0, cursor))
              modifiers:modifiers];
        if (_cursor < _first) _first = _cursor;
        if (_cursor >= _first + FileRows) _first = _cursor - FileRows + 1;
      }
      return YES;
    }
    default: return NO;
  }
}

- (void)clickAt:(Clay_Vector2)point count:(NSInteger)count modifiers:(NSEventModifierFlags)modifiers {
  if (hitFileElement(CLAY_ID("FileUp"), point)) {
    [self up];
  } else if (hitFileElement(CLAY_ID("FilePath"), point)) {
    self.requestPath();
  } else if (hitFileElement(CLAY_ID("FilePlay"), point)) {
    [self playSelection];
  } else {
    Clay_BoundingBox rows = Clay_GetElementData(CLAY_ID("FileRows")).boundingBox;
    if (_entries.count > FileRows && hitFileElement(CLAY_ID("FileRows"), point) &&
        point.x >= rows.x + rows.width - 7) {
      float fraction = (point.y - rows.y) / rows.height;
      _first = (NSUInteger)lroundf(fraction * (_entries.count - FileRows));
      return;
    }
    for (NSUInteger i = 0; i < _places.count; ++i) {
      if (hitFileElement(CLAY_IDI("FilePlace", i), point)) {
        _placeFocus = NO;
        [self navigateTo:_places[i]];
        return;
      }
    }
    for (NSUInteger i = 0; i < FileRows && _first + i < _entries.count; ++i) {
      if (hitFileElement(CLAY_IDI("FileRow", i), point)) {
        _placeFocus = NO;
        [self selectRow:_first + i modifiers:modifiers];
        if (count > 1 && !(modifiers & (NSEventModifierFlagCommand | NSEventModifierFlagShift))) {
          [self openSelection];
        }
        return;
      }
    }
  }
}

- (void)scroll:(NSInteger)rows at:(Clay_Vector2)point {
  if (hitFileElement(CLAY_ID("FileRows"), point)) {
    NSInteger limit = MAX(0, (NSInteger)_entries.count - FileRows);
    _first = (NSUInteger)MIN(limit, MAX(0, (NSInteger)_first + rows));
  }
}

- (void)layout {
  DeckPalette colors = deckPalette(_monochrome);
  void *content = (__bridge void *)self;
  CLAY(CLAY_ID("FileExplorer"), {.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()},
      .childGap = 6, .layoutDirection = CLAY_TOP_TO_BOTTOM},
      .backgroundColor = deckColor(DeckBlack)}) {
    CLAY(CLAY_ID("FileHeader"), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(28)}},
        .backgroundColor = deckColor(colors.surface)}) {
      CLAY(CLAY_ID("FileUp"), {.layout = {.sizing = {CLAY_SIZING_FIXED(34), CLAY_SIZING_GROW()}},
          .custom = {.customData = content}}) {}
      CLAY(CLAY_ID("FilePath"), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}},
          .custom = {.customData = content}}) {}
    }
    CLAY(CLAY_ID("FilePanes"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(FileRows * FileRowHeight)}, .childGap = 16}}) {
      CLAY(CLAY_ID("FileRail"), {.layout = {
          .sizing = {CLAY_SIZING_FIXED(146), CLAY_SIZING_GROW()}, .layoutDirection = CLAY_TOP_TO_BOTTOM},
          .backgroundColor = deckColor(colors.panel)}) {
        for (NSUInteger i = 0; i < _places.count; ++i) {
          CLAY(CLAY_IDI("FilePlace", i), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(FileRowHeight)}},
              .custom = {.customData = content}}) {}
        }
      }
      CLAY(CLAY_ID("FileRows"), {.layout = {
          .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}, .layoutDirection = CLAY_TOP_TO_BOTTOM},
          .backgroundColor = deckColor(colors.panel)}) {
        for (NSUInteger i = 0; i < FileRows; ++i) {
          CLAY(CLAY_IDI("FileRow", i), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(FileRowHeight)}},
              .custom = {.customData = content}}) {}
        }
      }
    }
    CLAY(CLAY_ID("FileFooter"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(29)}},
        .backgroundColor = deckColor(colors.surface)}) {
      CLAY(CLAY_ID("FileStatus"), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}},
          .custom = {.customData = content}}) {}
      CLAY(CLAY_ID("FilePlay"), {.layout = {.sizing = {CLAY_SIZING_FIXED(126), CLAY_SIZING_GROW()}},
          .custom = {.customData = content}}) {}
    }
  }
}

- (void)draw:(const Clay_RenderCommand *)command {
  Clay_BoundingBox b = command->boundingBox;
  SDL_FRect rect = {b.x, b.y, b.width, b.height};
  DeckPalette colors = deckPalette(_monochrome);
  NSString *text = nil;
  unsigned background = colors.surface;
  unsigned foreground = colors.ink;
  if (command->id == CLAY_ID("FileUp").id) {
    text = @"↑";
  } else if (command->id == CLAY_ID("FilePath").id) {
    text = [_directory.path stringByAbbreviatingWithTildeInPath];
  } else if (command->id == CLAY_ID("FileStatus").id) {
    text = _loading ? @"Loading…" : _error;
    foreground = colors.muted;
  } else if (command->id == CLAY_ID("FilePlay").id) {
    FileEntry *entry = [self selection];
    text = _selectedRows.count > 1 ? @"Play Selection"
        : entry && !entry.folder ? @"Play File" : @"Play Folder";
    background = colors.selected;
    if (_loading) foreground = colors.disabled;
  } else {
    for (NSUInteger i = 0; i < _places.count; ++i) {
      if (command->id == CLAY_IDI("FilePlace", i).id) {
        text = _placeNames[i];
        if ((_placeFocus && i == _placeCursor) || [_directory isEqual:_places[i]]) {
          background = colors.selected;
        }
        break;
      }
    }
    if (!text) {
      for (NSUInteger i = 0; i < FileRows && _first + i < _entries.count; ++i) {
        if (command->id == CLAY_IDI("FileRow", i).id) {
          FileEntry *entry = _entries[_first + i];
          text = [NSString stringWithFormat:@"%@  %@", entry.folder ? @"›" : @"♪", entry.name];
          if ([_selectedRows containsIndex:_first + i]) background = colors.selected;
          break;
        }
      }
    }
    if (!text && command->id == CLAY_IDI("FileRow", 0).id && !_entries.count && !_loading) {
      text = @"No music files or folders";
      foreground = colors.muted;
    }
  }

  if (text.length) {
    deckFill(_renderer, rect, 0, deckColor(background));
    if (background == colors.selected) {
      deckFill(_renderer, (SDL_FRect){b.x, b.y, 2, b.height}, 0, deckColor(colors.active));
    }
    [_text drawText:text x:b.x + 10 y:b.y + 5 width:b.width - 17 font:DeckLabel size:13
                color:deckColor(foreground)];
  }
}

- (void)drawScrollIndicator {
  if (_entries.count <= FileRows) return;
  Clay_BoundingBox box = Clay_GetElementData(CLAY_ID("FileRows")).boundingBox;
  float length = box.height * FileRows / _entries.count;
  float top = box.y + (box.height - length) * _first / (_entries.count - FileRows);
  deckFill(_renderer, (SDL_FRect){box.x + box.width - 3, top, 2, length}, 0,
           deckColor(deckPalette(_monochrome).muted));
}
@end
