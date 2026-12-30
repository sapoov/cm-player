#import "music_browser.h"
#import "album_artwork.h"
#import "music_queue.h"
#import <AudioToolbox/AudioToolbox.h>

enum { BackToDeck, QueuePage, AlbumsPage, ArtistsPage, FoldersPage, PageCount };
enum { RowHeight = 29 };
enum { CoverSize = 154, CoverTileHeight = 184, CoverColumnGap = 14, CoverRowGap = 10,
       CoverHeaderHeight = 35, CoverHeaderGap = 8 };

static NSArray<NSString *> *pageNames(void) {
  return @[@"Now Playing", @"Queue", @"Albums", @"Artists", @"Folders"];
}

static BOOL hit(Clay_ElementId id, Clay_Vector2 point) {
  Clay_ElementData data = Clay_GetElementData(id);
  Clay_BoundingBox box = data.boundingBox;
  return data.found && point.x >= box.x && point.x < box.x + box.width &&
      point.y >= box.y && point.y < box.y + box.height;
}

static void fill(SDL_Renderer *renderer, SDL_FRect box, unsigned rgb) {
  SDL_SetRenderDrawColor(renderer, rgb >> 16, (rgb >> 8) & 255, rgb & 255, 255);
  SDL_RenderFillRectF(renderer, &box);
}

@implementation MusicBrowser {
  SDL_Renderer *_renderer;
  DeckRenderer *_text;
  NSArray<NSString *> *_titles;
  NSArray<NSString *> *_paths;
  NSArray<NSDictionary *> *_tags;
  NSArray<NSDictionary<NSString *, NSArray<NSNumber *> *> *> *_groups;
  NSMutableDictionary<NSNumber *, NSArray<NSString *> *> *_sortedGroupNames;
  NSArray<NSString *> *_groupNames;
  NSArray<NSNumber *> *_tracks;
  NSArray<NSString *> *_albumNumbers;
  NSString *_group;
  NSUInteger _page;
  NSUInteger _railCursor;
  NSUInteger _cursor;
  NSUInteger _first;
  NSUInteger _groupCursor;
  NSUInteger _playingIndex;
  BOOL _railFocused;
  BOOL _gridKeyboardFocus;
  NSUInteger _coverColumns;
  NSUInteger _coverRows;
  NSUInteger _coverListRows;
  NSCache<NSString *, id> *_thumbnails;
  BOOL _loadingArtwork;
  dispatch_queue_t _artworkQueue;
}

- (instancetype)initWithRenderer:(SDL_Renderer *)renderer text:(DeckRenderer *)text {
  if ((self = [super init])) {
    _renderer = renderer;
    _text = text;
    _thumbnails = [[NSCache alloc] init];
    _thumbnails.countLimit = 64;
    _sortedGroupNames = [NSMutableDictionary dictionary];
    _artworkQueue = dispatch_queue_create("local.cm-player.album-art", DISPATCH_QUEUE_SERIAL);
    _coverColumns = _coverRows = _coverListRows = 1;
    [self showQueueAtTrack:0];
  }
  return self;
}

- (NSUInteger)visibleRows {
  if ([self isCoverGrid]) return _coverRows * _coverColumns;
  return _coverWall ? _coverListRows : 6;
}

- (BOOL)isCoverGrid {
  return _coverWall && _page == AlbumsPage && !_group;
}

- (void)setCoverWall:(BOOL)coverWall {
  if (_coverWall == coverWall) return;
  _coverWall = coverWall;
  if (coverWall) [self showAlbums];
  else [self showQueueAtTrack:0];
}

- (void)showAlbums {
  [self selectPage:AlbumsPage];
  _railFocused = NO;
}

- (void)buildGroupsForPaths:(NSArray<NSString *> *)paths tags:(NSArray<NSDictionary *> *)tags {
  NSMutableArray *titles = [NSMutableArray arrayWithCapacity:paths.count];
  NSMutableDictionary *albumGroups = [NSMutableDictionary dictionary];
  NSMutableDictionary *artistGroups = [NSMutableDictionary dictionary];
  NSMutableDictionary *folderGroups = [NSMutableDictionary dictionary];
  NSMutableDictionary *grouping[] = {albumGroups, artistGroups, folderGroups};
  for (NSUInteger i = 0; i < paths.count; ++i) {
    NSDictionary *info = tags[i];
    NSString *title = info[@kAFInfoDictionary_Title];
    [titles addObject:title.length ? title : paths[i].lastPathComponent.stringByDeletingPathExtension];
    NSString *album = info[@kAFInfoDictionary_Album];
    NSString *artist = info[@kAFInfoDictionary_Artist];
    NSString *keys[] = {album.length ? album : @"Unknown album",
                       artist.length ? artist : @"Unknown artist",
                       paths[i].stringByDeletingLastPathComponent};
    for (NSUInteger j = 0; j < 3; ++j) {
      NSMutableDictionary *groups = grouping[j];
      NSMutableArray *indices = groups[keys[j]];
      if (!indices) {
        indices = [NSMutableArray array];
        groups[keys[j]] = indices;
      }
      [indices addObject:@(i)];
    }
  }
  _titles = [titles copy];
  _paths = paths;
  _tags = tags;
  _groups = @[albumGroups, artistGroups, folderGroups];
  [_sortedGroupNames removeAllObjects];
  [_thumbnails removeAllObjects];
}

- (void)setPaths:(NSArray<NSString *> *)paths tags:(NSArray<NSDictionary *> *)tags {
  [self buildGroupsForPaths:paths tags:tags];
  if (_coverWall) [self showAlbums];
  else [self showQueueAtTrack:0];
}

- (void)refreshTags:(NSArray<NSDictionary *> *)tags {
  NSString *group = _group;
  NSUInteger cursor = _cursor, first = _first;
  [self buildGroupsForPaths:_paths tags:tags];
  _groupNames = [self groupNamesForPage:_page];
  NSUInteger groupRow = group ? [_groupNames indexOfObject:group] : NSNotFound;
  if (groupRow != NSNotFound) {
    _cursor = groupRow;
    _group = nil;
    [self openRow];
  } else {
    _group = nil;
    _tracks = nil;
    _albumNumbers = nil;
  }
  NSUInteger last = [self rowCount] ? [self rowCount] - 1 : 0;
  _cursor = MIN(cursor, last);
  _first = MIN(first, _cursor);
}

- (void)showQueueAtTrack:(NSUInteger)index {
  _page = _railCursor = QueuePage;
  _railFocused = NO;
  _group = nil;
  _groupNames = nil;
  _tracks = nil;
  _albumNumbers = nil;
  _cursor = MIN(index, _titles.count ? _titles.count - 1 : 0);
  _first = _cursor < [self visibleRows] ? 0 : _cursor - [self visibleRows] + 1;
}

- (BOOL)showsGroups {
  return _page >= AlbumsPage && !_group;
}

- (NSUInteger)rowCount {
  if ([self showsGroups]) return _groupNames.count;
  return _group ? _tracks.count : _titles.count;
}

- (NSUInteger)trackForRow:(NSUInteger)row {
  return _group ? _tracks[row].unsignedIntegerValue : row;
}

- (NSArray<NSString *> *)groupNamesForPage:(NSUInteger)page {
  if (page < AlbumsPage || !_groups) return nil;
  NSArray *names = _sortedGroupNames[@(page)];
  if (!names) {
    names = [_groups[page - AlbumsPage].allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    _sortedGroupNames[@(page)] = names;
  }
  return names;
}

- (void)selectPage:(NSUInteger)page {
  if (page == BackToDeck) {
    if (_coverWall) [self showQueueAtTrack:_playingIndex == NSNotFound ? 0 : _playingIndex];
    else self.showDeck();
    return;
  }
  _page = _railCursor = page;
  _gridKeyboardFocus = NO;
  _cursor = _first = 0;
  _group = nil;
  _tracks = nil;
  _albumNumbers = nil;
  _groupNames = [self groupNamesForPage:page];
}

- (NSImage *)thumbnailForAlbum:(NSString *)album {
  NSArray<NSNumber *> *tracks = _groups.firstObject[album];
  NSUInteger representative = tracks.firstObject.unsignedIntegerValue;
  if (!tracks.count || representative >= _paths.count) return nil;
  NSString *key = _paths[representative];
  id cached = [_thumbnails objectForKey:key];
  if (cached) return cached == NSNull.null ? nil : cached;
  if (_loadingArtwork) return nil;

  // Only keep one request in flight. The next rendered frame picks from the current viewport.
  _loadingArtwork = YES;
  NSArray *groups = _groups;
  NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:5];
  for (NSUInteger i = 0; i < MIN(tracks.count, 5); ++i) {
    [paths addObject:_paths[tracks[i].unsignedIntegerValue]];
  }
  __weak MusicBrowser *weakSelf = self;
  dispatch_async(_artworkQueue, ^{
    NSImage *image = musicAlbumThumbnail(paths);
    dispatch_async(dispatch_get_main_queue(), ^{
      MusicBrowser *browser = weakSelf;
      if (!browser) return;
      browser->_loadingArtwork = NO;
      if (groups == browser->_groups) [browser->_thumbnails setObject:image ?: (id)NSNull.null forKey:key];
    });
  });
  return nil;
}

- (NSArray<NSString *> *)albumNumbers {
  NSMutableDictionary<NSNumber *, NSNumber *> *counts = [NSMutableDictionary dictionary];
  NSMutableArray<NSString *> *numbers = [NSMutableArray arrayWithCapacity:_tracks.count];
  for (NSNumber *index in _tracks) {
    NSInteger disc = MAX(1, [_tags[index.unsignedIntegerValue][MusicDiscNumberKey] integerValue]);
    NSUInteger number = counts[@(disc)].unsignedIntegerValue + 1;
    counts[@(disc)] = @(number);
    [numbers addObject:[NSString stringWithFormat:@"%ld-%lu", (long)disc, (unsigned long)number]];
  }
  if (counts.count == 1 && counts[@1]) {
    for (NSUInteger row = 0; row < numbers.count; ++row) {
      numbers[row] = [NSString stringWithFormat:@"%lu", (unsigned long)row + 1];
    }
  }
  return numbers;
}

- (void)openRow {
  if (_cursor >= [self rowCount]) return;
  if ([self showsGroups]) {
    _group = _groupNames[_cursor];
    _tracks = _groups[_page - AlbumsPage][_group];
    if (_page == AlbumsPage) {
      _albumNumbers = [self albumNumbers];
    }
    _groupCursor = _cursor;
    _cursor = _first = 0;
  } else {
    self.playTrack([self trackForRow:_cursor]);
  }
}

- (void)back {
  if (_group) {
    _group = nil;
    _tracks = nil;
    _albumNumbers = nil;
    _cursor = _groupCursor;
    _first = 0;
    [self revealCursor];
  } else if (!_railFocused) {
    _railFocused = YES;
  } else {
    if (_coverWall) [self showAlbums];
    else self.showDeck();
  }
}

- (void)revealCursor {
  NSUInteger step = [self isCoverGrid] ? _coverColumns : 1;
  if (_cursor < _first) _first = (_cursor / step) * step;
  if (_cursor >= _first + [self visibleRows]) {
    _first = (_cursor / step + 1) * step - [self visibleRows];
  }
}

- (void)moveCursor:(NSInteger)amount {
  _gridKeyboardFocus = [self isCoverGrid];
  NSInteger last = MAX(0, (NSInteger)[self rowCount] - 1);
  _cursor = (NSUInteger)MIN(last, MAX(0, (NSInteger)_cursor + amount));
  [self revealCursor];
}

- (BOOL)handleKey:(unichar)key {
  switch (key) {
    case '\t':
    case NSBackTabCharacter: _railFocused = !_railFocused; return YES;
    case NSLeftArrowFunctionKey:
      if ([self isCoverGrid] && !_railFocused) {
        if (_cursor % _coverColumns) [self moveCursor:-1];
        else _railFocused = YES;
        return YES;
      }
      [self back];
      return YES;
    case NSBackspaceCharacter:
    case NSDeleteCharacter: [self back]; return YES;
    case NSRightArrowFunctionKey:
      if (_railFocused) {
        _railFocused = NO;
        [self selectPage:_railCursor];
      } else if ([self isCoverGrid]) {
        [self moveCursor:1];
      } else if ([self showsGroups]) {
        [self openRow];
      }
      return YES;
    case '\r':
    case NSEnterCharacter:
      if (_railFocused) {
        _railFocused = NO;
        [self selectPage:_railCursor];
      } else {
        [self openRow];
      }
      return YES;
    case NSUpArrowFunctionKey:
    case NSDownArrowFunctionKey: {
      NSInteger direction = key == NSUpArrowFunctionKey ? -1 : 1;
      if (_railFocused) {
        _railCursor = (NSUInteger)MIN(PageCount - 1, MAX(0, (NSInteger)_railCursor + direction));
      } else {
        [self moveCursor:direction * ([self isCoverGrid] ? (NSInteger)_coverColumns : 1)];
      }
      return YES;
    }
    default: return NO;
  }
}

- (BOOL)clickRailAt:(Clay_Vector2)point {
  for (NSUInteger page = 0; page < PageCount; ++page) {
    if (hit(CLAY_IDI("BrowsePage", page), point)) {
      _railFocused = NO;
      [self selectPage:page];
      return YES;
    }
  }
  return NO;
}

- (void)clickAt:(Clay_Vector2)point {
  if ([self clickRailAt:point]) return;
  if (_coverWall && _group && hit(CLAY_ID("BrowseHeader"), point)) {
    [self back];
    return;
  }
  if ([self isCoverGrid]) {
    for (NSUInteger tile = 0; tile < [self visibleRows]; ++tile) {
      if (hit(CLAY_IDI("BrowseTile", tile), point)) {
        _railFocused = NO;
        _cursor = _first + tile;
        [self openRow];
        return;
      }
    }
    return;
  }
  Clay_BoundingBox results = Clay_GetElementData(CLAY_ID("BrowseResults")).boundingBox;
  NSUInteger count = [self rowCount];
  if (_monochrome && count > [self visibleRows] && hit(CLAY_ID("BrowseResults"), point) &&
      point.x >= results.x + results.width - 8) {
    float position = (point.y - results.y) / results.height;
    _first = (NSUInteger)lroundf(position * (count - [self visibleRows]));
    return;
  }
  for (NSUInteger row = 0; row < [self visibleRows] && _first + row < [self rowCount]; ++row) {
    if (hit(CLAY_IDI("BrowseRow", row), point)) {
      _railFocused = NO;
      _cursor = _first + row;
      [self openRow];
      return;
    }
  }
}

- (NSInteger)lastFirstRow {
  NSInteger step = [self isCoverGrid] ? (NSInteger)_coverColumns : 1;
  return MAX(0, ((NSInteger)[self rowCount] + step - 1) / step * step
                - (NSInteger)[self visibleRows]);
}

- (void)scroll:(NSInteger)rows at:(Clay_Vector2)point {
  if (hit(CLAY_ID("BrowseResults"), point)) {
    NSInteger step = [self isCoverGrid] ? (NSInteger)_coverColumns : 1;
    _first = (NSUInteger)MIN([self lastFirstRow], MAX(0, (NSInteger)_first + rows * step));
  }
}

- (void)layoutHeader {
  CLAY(CLAY_ID("BrowseHeader"), {.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(_coverWall ? CoverHeaderHeight : RowHeight)}},
      .custom = {.customData = (__bridge void *)self}}) {}
}

- (void)layoutRail {
  DeckPalette colors = deckPalette(_monochrome);
  CLAY(CLAY_ID("BrowseRail"), {.layout = {
      .sizing = {_coverWall ? CLAY_SIZING_GROW() : CLAY_SIZING_FIXED(146),
                 _coverWall ? CLAY_SIZING_FIT() : CLAY_SIZING_GROW()},
      .layoutDirection = CLAY_TOP_TO_BOTTOM},
      .backgroundColor = deckColor(_coverWall ? 0x131516 : colors.panel)}) {
    for (NSUInteger page = 0; page < PageCount; ++page) {
      CLAY(CLAY_IDI("BrowsePage", page), {.layout = {
          .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(RowHeight)}},
          .custom = {.customData = (__bridge void *)self}}) {}
    }
  }
}

- (void)layoutCoverGrid {
  NSUInteger count = [self rowCount];
  if (!count) {
    CLAY(CLAY_ID("BrowseEmpty"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(RowHeight)}},
        .custom = {.customData = (__bridge void *)self}}) {}
    return;
  }
  for (NSUInteger row = 0; row < _coverRows && _first + row * _coverColumns < count; ++row) {
    CLAY_AUTO_ID({.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(CoverTileHeight)},
                             .childGap = CoverColumnGap}}) {
      for (NSUInteger col = 0; col < _coverColumns; ++col) {
        NSUInteger tile = row * _coverColumns + col;
        if (_first + tile >= count) break;
        CLAY(CLAY_IDI("BrowseTile", tile), {.layout = {
            .sizing = {CLAY_SIZING_FIXED(CoverSize), CLAY_SIZING_GROW()}},
            .custom = {.customData = (__bridge void *)self}}) {}
      }
    }
  }
}

- (void)layoutResults {
  DeckPalette colors = deckPalette(_monochrome);
  BOOL covers = [self isCoverGrid];
  CLAY(CLAY_ID("BrowseResults"), {.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}, .childGap = covers ? CoverRowGap : 0,
      .layoutDirection = CLAY_TOP_TO_BOTTOM},
      .backgroundColor = deckColor(_coverWall ? 0x191b1c : colors.panel)}) {
    if (covers) {
      [self layoutCoverGrid];
    } else {
      for (NSUInteger row = 0; row < [self visibleRows]; ++row) {
        CLAY(CLAY_IDI("BrowseRow", row), {.layout = {
            .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(RowHeight)}},
            .custom = {.customData = (__bridge void *)self}}) {}
      }
    }
  }
}

- (void)layoutContentWithSize:(NSSize)size {
  CGFloat height = size.height - CoverHeaderHeight - CoverHeaderGap;
  NSUInteger columns = MAX(1, floor((size.width + CoverColumnGap) / (CoverSize + CoverColumnGap)));
  NSUInteger gridRows = MAX(1, floor((height + CoverRowGap) / (CoverTileHeight + CoverRowGap)));
  NSUInteger listRows = MAX(1, floor(height / RowHeight));
  if (columns != _coverColumns || gridRows != _coverRows || listRows != _coverListRows) {
    BOOL cursorVisible = _cursor >= _first && _cursor < _first + [self visibleRows];
    _coverColumns = columns;
    _coverRows = gridRows;
    _coverListRows = listRows;
    if ([self isCoverGrid]) _first -= _first % _coverColumns;
    _first = MIN(_first, (NSUInteger)[self lastFirstRow]);
    if (cursorVisible) [self revealCursor];
  }
  CLAY_AUTO_ID({.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}, .childGap = CoverHeaderGap,
      .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
    [self layoutHeader];
    [self layoutResults];
  }
}

- (void)layout {
  CLAY(CLAY_ID("Browser"), {.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()},
      .childGap = 6, .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
    [self layoutHeader];
    CLAY(CLAY_ID("BrowsePanes"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}, .childGap = 16}}) {
      [self layoutRail];
      [self layoutResults];
    }
  }
}

- (void)draw:(const Clay_RenderCommand *)command playingIndex:(NSUInteger)playingIndex {
  _playingIndex = playingIndex;
  Clay_BoundingBox b = command->boundingBox;
  SDL_FRect rect = {b.x, b.y, b.width, b.height};
  DeckPalette colors = deckPalette(_monochrome);
  Clay_Color ink = deckColor(colors.ink), muted = deckColor(colors.muted);
  if (command->id == CLAY_ID("BrowseEmpty").id) {
    [_text drawText:@"No albums loaded" x:b.x y:b.y + 8 width:b.width
               font:DeckLabel size:13 color:muted];
    return;
  }
  if (command->id == CLAY_ID("BrowseHeader").id) {
    if (_coverWall) {
      NSString *heading = pageNames()[_page];
      if (_group) {
        NSString *group = _page == FoldersPage ? _group.lastPathComponent : _group;
        heading = [NSString stringWithFormat:@"‹  %@  /  %@", heading, group];
      }
      [_text drawText:heading x:b.x + 1 y:b.y + 3 width:b.width - 8
                 font:DeckTitle size:21 color:ink];
      return;
    }
    fill(_renderer, rect, _monochrome ? DeckBlack : colors.surface);
    fill(_renderer, (SDL_FRect){b.x, b.y + b.height - 1, b.width, 1},
         _monochrome ? colors.edge : colors.active);
    [_text drawText:pageNames()[_page] x:b.x + 12 y:b.y + 4 width:131
               font:DeckTitle size:16 color:ink];
    if (_group) {
      NSString *name = _page == FoldersPage ? _group.lastPathComponent : _group;
      [_text drawText:name x:b.x + 163 y:b.y + 6 width:b.width - 280
                 font:DeckLabel size:13 color:muted];
    }
    if ([self rowCount] > [self visibleRows]) {
      NSString *range = [NSString stringWithFormat:@"%lu–%lu / %lu",
          (unsigned long)_first + 1, (unsigned long)MIN(_first + [self visibleRows], [self rowCount]),
          (unsigned long)[self rowCount]];
      [_text drawText:range x:b.x + b.width - 105 y:b.y + 7 width:96
                 font:DeckMono size:11 color:muted];
    }
    return;
  }
  for (NSUInteger page = 0; page < PageCount; ++page) {
    if (command->id != CLAY_IDI("BrowsePage", page).id) continue;
    BOOL focused = _railFocused && page == _railCursor;
    BOOL selected = page == _page;
    unsigned background = focused ? colors.selected
        : selected ? (_coverWall ? colors.selected : colors.edge)
        : _coverWall ? 0x131516 : colors.surface;
    fill(_renderer, rect, background);
    if (!_coverWall) {
      fill(_renderer, (SDL_FRect){b.x, b.y + b.height - 1, b.width, 1}, DeckBlack);
    }
    if (focused || page == _page) {
      fill(_renderer, (SDL_FRect){b.x, b.y, 2, b.height - 1}, focused ? colors.active : colors.muted);
    }
    [_text drawText:pageNames()[page] x:b.x + 12 y:b.y + 7 width:b.width - 19
               font:DeckLabel size:13 color:ink];
    return;
  }

  if ([self isCoverGrid]) {
    for (NSUInteger tile = 0; tile < [self visibleRows] && _first + tile < [self rowCount]; ++tile) {
      if (command->id != CLAY_IDI("BrowseTile", tile).id) continue;
      NSUInteger index = _first + tile;
      NSString *album = _groupNames[index];
      NSArray<NSNumber *> *tracks = _groups.firstObject[album];
      NSString *artist = _tags[tracks.firstObject.unsignedIntegerValue][@kAFInfoDictionary_Artist];
      SDL_FRect cover = {b.x, b.y, b.width, b.width};
      [_text drawThumbnail:[self thumbnailForAlbum:album] inRect:cover];
      NSString *playingAlbum = playingIndex < _tags.count ? _tags[playingIndex][@kAFInfoDictionary_Album] : nil;
      BOOL current = playingIndex < _tags.count &&
          [album isEqualToString:playingAlbum.length ? playingAlbum : @"Unknown album"];
      BOOL focused = _gridKeyboardFocus && !_railFocused && index == _cursor;
      if (current || focused) {
        fill(_renderer, (SDL_FRect){b.x, b.y + b.width - 2, b.width, 2}, 0xc3a578);
      }
      [_text drawText:album x:b.x + 1 y:b.y + b.width + 2 width:b.width - 2
                 font:DeckTitle size:12 color:ink];
      [_text drawText:artist x:b.x + 1 y:b.y + b.width + 16 width:b.width - 2
                 font:DeckLabel size:11 color:muted];
      return;
    }
    return;
  }

  for (NSUInteger row = 0; row < [self visibleRows]; ++row) {
    if (command->id != CLAY_IDI("BrowseRow", row).id) continue;
    NSUInteger index = _first + row;
    if (index >= [self rowCount]) {
      if (row == 0) {
        [_text drawText:@"No tracks" x:b.x + 12 y:b.y + 7 width:b.width - 24
                   font:DeckLabel size:13 color:muted];
      }
      return;
    }
    BOOL selected = index == _cursor;
    fill(_renderer, rect, selected ? (_railFocused ? colors.edge : colors.selected) : colors.surface);
    fill(_renderer, (SDL_FRect){b.x, b.y + b.height - 1, b.width, 1}, DeckBlack);
    if (selected && !_railFocused) {
      fill(_renderer, (SDL_FRect){b.x, b.y, 2, b.height - 1}, colors.active);
    }
    BOOL groupRow = [self showsGroups];
    NSUInteger track = groupRow ? NSNotFound : [self trackForRow:index];
    NSString *name = groupRow ? _groupNames[index] : _titles[track];
    if (groupRow && _page == FoldersPage) name = name.lastPathComponent;
    BOOL albumTrack = _page == AlbumsPage && !groupRow;
    BOOL playing = !groupRow && track == playingIndex;
    NSString *prefix = groupRow ? @"›" : albumTrack ? _albumNumbers[index] : playing ? @"▶"
        : [NSString stringWithFormat:@"%02lu", (unsigned long)track + 1];
    float numberStart = albumTrack ? 23 : 11;
    float titleStart = albumTrack ? 80 : 45;
    if (albumTrack && playing) {
      [_text drawText:@"▶" x:b.x + 9 y:b.y + 8 width:12 font:DeckMono size:10
                  color:deckColor(colors.active)];
    }
    [_text drawText:prefix x:b.x + numberStart y:b.y + 7 width:titleStart - numberStart - 4
               font:DeckMono size:13 color:playing ? deckColor(colors.active) : muted];
    [_text drawText:name x:b.x + titleStart y:b.y + 7 width:b.width - titleStart - 10
               font:DeckLabel size:13 color:ink];
    return;
  }
}

- (void)drawScrollIndicator {
  NSUInteger count = [self rowCount];
  if ((!_monochrome && !_coverWall) || count <= [self visibleRows]) return;
  if ([self isCoverGrid]) count = (count + _coverColumns - 1) / _coverColumns * _coverColumns;
  Clay_BoundingBox box = Clay_GetElementData(CLAY_ID("BrowseResults")).boundingBox;
  float length = box.height * [self visibleRows] / count;
  float top = box.y + (box.height - length) * _first / (count - [self visibleRows]);
  deckFill(_renderer, (SDL_FRect){box.x + box.width - 3, top, 2, length}, 0,
           deckColor(deckPalette(YES).muted));
}
@end
