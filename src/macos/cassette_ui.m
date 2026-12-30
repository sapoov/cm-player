#import "cassette_ui.h"
#import "music_browser.h"
#import "file_explorer.h"
#import "tape_scene.h"
#import <QuartzCore/QuartzCore.h>
#include <SDL2/SDL_syswm.h>
#include <math.h>

enum { DeckWidth = 594, CassetteHeight = 352, MonochromeHeight = 304, DrawerHeight = 264 };
enum { CoverWallWidth = 918, CoverWallHeight = 668 };
enum { CoverSidebarWidth = 194, CoverMainPadding = 24 };
enum { MonochromeMinWidth = 460, MonochromeMinHeight = 244,
       CoverWallMinWidth = 580, CoverWallMinHeight = 512 };
enum { ToolbarHeight = 33, ToolbarRevealHeight = 8 };
enum { MeterWidth = 44, FaderWidth = 28, DeckGap = 16,
       InstrumentsWidth = MeterWidth + FaderWidth + DeckGap,
       DeckInset = 20, DeckRowGap = 8, TransportGap = 4, TransportHeight = 35 };
typedef enum { PreviousControl, RewindControl, PlayControl, FastForwardControl, NextControl,
               OpenControl, BrowseControl, SeekControl, VolumeControl,
               ControlCount, NoControl } Control;
typedef enum { DrawerClosed, DrawerExplore, DrawerFiles } DrawerTab;

static const TapeFinish tapeFinishes[] = {
  [DeckSilver] = {0x000000, 0, 0xa99170, 0x252e31, 0xffc079},
  [DeckGraphite] = {0x141619, 0x444950, 0xb87b59, 0xf0f1ef, 0x9dd9ff},
  [DeckSeafoam] = {0x172724, 0x8fbbb0, 0x649787, 0x172a25, 0xa9f4bd},
  [DeckMonochrome] = {0},
  [DeckCoverWall] = {.background = 0x191b1c},
};

static Clay_String clayString(NSString *text) {
  return (Clay_String){.length = (int32_t)[text lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
                       .chars = text.UTF8String};
}

static Clay_Dimensions measure(Clay_StringSlice text, Clay_TextElementConfig *config, void *context) {
  (void)context;
  NSFont *font = deckFont(config->fontId, config->fontSize);
  NSSize size = [deckString(text) sizeWithAttributes:@{NSFontAttributeName: font}];
  return (Clay_Dimensions){ceilf(size.width), ceilf(size.height)};
}

static void layoutError(Clay_ErrorData error) {
  fprintf(stderr, "Clay: %.*s\n", error.errorText.length, error.errorText.chars);
}

static void label(Clay_String text, unsigned color, DeckFont font, unsigned size) {
  CLAY_TEXT(text, {.fontId = font, .fontSize = size, .textColor = deckColor(color),
                   .wrapMode = CLAY_TEXT_WRAP_NONE});
}

static Clay_ElementId controlID(Control control) {
  return CLAY_IDI("Control", control);
}

static bool isWindControl(Control control) {
  return control == RewindControl || control == FastForwardControl;
}

static bool isToolbarControl(Control control) {
  return control == OpenControl || control == BrowseControl || control == PreviousControl ||
         control == PlayControl || control == NextControl;
}

static bool contains(Clay_BoundingBox box, float x, float y) {
  return x >= box.x && x < box.x + box.width && y >= box.y && y < box.y + box.height;
}

static NSString *timestamp(double seconds) {
  NSInteger total = (NSInteger)fmax(0, seconds);
  return [NSString stringWithFormat:@"%02ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

@implementation CassetteUI {
  SDL_Window *_windowHandle;
  SDL_Renderer *_renderer;
  DeckRenderer *_draw;
  MusicBrowser *_browser;
  FileExplorer *_files;
  void *_arena;
  Clay_Context *_layout;
  NSMutableArray<NSURL *> *_dropped;
  id _eventMonitor;
  NSTrackingArea *_contentTracking;
  float _displayScale;
  CGFloat _windowScale;
  NSSize _preferredSize[DeckCoverWall + 1];
  NSSize _contentSize;
  int _layoutWidth;
  int _layoutHeight;
  BOOL _monochrome;
  BOOL _coverWall;
  BOOL _toolbarVisible;
  BOOL _pointerInContent;

  PlaybackStatus _status;
  double _duration;
  DrawerTab _drawerTab;
  bool _drawerFocused;
  bool _filesVisited;
  bool _scrubbing;
  bool _adjustingVolume;
  float _volume;
  float _meterLeft;
  float _meterRight;
  bool _laidOut;
  bool _needsResize;
  CALayer *_resizeFrame;
  Control _focus;
  Control _pressedControl;
  NSInteger _windKey;
  float _door;
  Clay_Vector2 _pointer;
  NSString *_remainingText;
  NSString *_elapsedText;
  NSString *_durationText;
  double _previousFrame;
  uint64_t _lastFrame;
  size_t _lastTrack;
  float _reelAngle;
}

- (instancetype)init {
  if (!(self = [super init])) {
    return nil;
  }
  SDL_SetMainReady();
  SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "linear");
  if (SDL_Init(SDL_INIT_VIDEO) != 0) {
    return nil;
  }
  _windowHandle = SDL_CreateWindow("CM Player", SDL_WINDOWPOS_CENTERED,
      SDL_WINDOWPOS_CENTERED, DeckWidth, CassetteHeight, SDL_WINDOW_ALLOW_HIGHDPI);
  if (!_windowHandle) {
    return nil;
  }
  _renderer = SDL_CreateRenderer(_windowHandle, -1, 0);
  if (!_renderer) {
    return nil;
  }
  CALayer *surface = (__bridge CALayer *)SDL_RenderGetMetalLayer(_renderer);
  // Keep the last drawable at its original size until Metal presents the resized frame.
  surface.contentsGravity = kCAGravityTopLeft;
  _draw = [[DeckRenderer alloc] initWithRenderer:_renderer];
  _browser = [[MusicBrowser alloc] initWithRenderer:_renderer text:_draw];
  _files = [[FileExplorer alloc] initWithRenderer:_renderer text:_draw];
  SDL_SetRenderDrawBlendMode(_renderer, SDL_BLENDMODE_BLEND);

  SDL_SysWMinfo native;
  SDL_VERSION(&native.version);
  if (!SDL_GetWindowWMInfo(_windowHandle, &native) || native.subsystem != SDL_SYSWM_COCOA) {
    return nil;
  }
  _window = native.info.cocoa.window;
  _window.acceptsMouseMovedEvents = YES;
  _contentTracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect
      options:NSTrackingInVisibleRect | NSTrackingActiveInKeyWindow | NSTrackingMouseEnteredAndExited
      owner:self userInfo:nil];
  [_window.contentView addTrackingArea:_contentTracking];
  _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
  _window.titlebarAppearsTransparent = YES;
  _window.backgroundColor = NSColor.blackColor;
  _displayScale = 1;
  _windowScale = 1;
  _layoutWidth = DeckWidth;
  _layoutHeight = CassetteHeight;
  _preferredSize[DeckMonochrome] = NSMakeSize(DeckWidth, MonochromeHeight);
  _preferredSize[DeckCoverWall] = NSMakeSize(CoverWallWidth, CoverWallHeight);
  [self requestResize];
  SDL_RenderSetLogicalSize(_renderer, DeckWidth, CassetteHeight);

  uint32_t bytes = Clay_MinMemorySize();
  _arena = malloc(bytes);
  if (!_arena) {
    return nil;
  }
  _layout = Clay_Initialize(Clay_CreateArenaWithCapacityAndMemory(bytes, _arena),
      (Clay_Dimensions){DeckWidth, CassetteHeight},
      (Clay_ErrorHandler){.errorHandlerFunction = layoutError});
  Clay_SetMeasureTextFunction(measure, NULL);
  _dropped = [NSMutableArray array];
  _focus = NoControl;
  _lastTrack = SIZE_MAX;
  _pressedControl = NoControl;
  _windKey = -1;
  __weak CassetteUI *weakSelf = self;
  _files.openURLs = ^(NSArray<NSURL *> *urls) {
    CassetteUI *deck = weakSelf;
    if (deck.dropFiles) deck.dropFiles(urls);
  };
  _files.requestPath = ^{
    [weakSelf goToFolder];
  };
  _browser.showDeck = ^{
    [weakSelf closeDrawer];
  };
  _browser.playTrack = ^(NSUInteger index) {
    CassetteUI *deck = weakSelf;
    if (deck.action) deck.action(DeckSelectTrack, index);
  };
  _eventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:
      NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp |
      NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskScrollWheel
      handler:^NSEvent *(NSEvent *event) {
        return [weakSelf handleInput:event] ? nil : event;
      }];
  return self;
}

- (void)dealloc {
  if (_contentTracking) [_window.contentView removeTrackingArea:_contentTracking];
  if (_eventMonitor) {
    [NSEvent removeMonitor:_eventMonitor];
  }
  if (_layout) {
    Clay_SetCurrentContext(NULL);
  }
  free(_arena);
  _browser = nil;
  _files = nil;
  _draw = nil;
  if (_renderer) {
    SDL_DestroyRenderer(_renderer);
  }
  if (_windowHandle) {
    SDL_DestroyWindow(_windowHandle);
  }
  SDL_QuitSubSystem(SDL_INIT_VIDEO);
}

- (void)setQueuePaths:(NSArray<NSString *> *)paths tags:(NSArray<NSDictionary *> *)tags {
  [_browser setPaths:paths tags:tags];
  _lastTrack = SIZE_MAX;
  [self cancelPress];
}

- (void)refreshQueueTags:(NSArray<NSDictionary *> *)tags {
  [_browser refreshTags:tags];
}

- (void)show {
  SDL_ShowWindow(_windowHandle);
  SDL_RaiseWindow(_windowHandle);
}

- (int)playerHeight {
  return _layoutHeight - [self drawerHeight];
}

- (int)drawerHeight {
  return !_coverWall && _drawerTab != DrawerClosed ? DrawerHeight : 0;
}

- (int)layoutHeight {
  return _layoutHeight;
}

- (int)playerWidth {
  return _layoutWidth;
}

- (void)requestResize {
  _needsResize = true;
  _laidOut = false;
}

- (void)syncWindowLayoutRememberingSize:(BOOL)rememberSize {
  _contentSize = _window.contentView.bounds.size;
  _layoutWidth = MAX(1, lround(_contentSize.width / _windowScale));
  _layoutHeight = MAX(1, lround(_contentSize.height / _windowScale));
  if (rememberSize) {
    _preferredSize[_theme] = NSMakeSize(_layoutWidth, [self playerHeight]);
  }
  SDL_RenderSetLogicalSize(_renderer, _layoutWidth, _layoutHeight);
}

- (BOOL)applyWindowSize {
  _needsResize = false;
  NSRect before = _window.frame;
  NSScreen *screen = _window.screen;
  NSRect visible = screen.visibleFrame;
  int defaultWidth = _coverWall ? CoverWallWidth : DeckWidth;
  int defaultHeight = _coverWall ? CoverWallHeight : _monochrome ? MonochromeHeight : CassetteHeight;
  NSSize size = _monochrome ? _preferredSize[_theme] : NSMakeSize(defaultWidth, defaultHeight);
  size.height += [self drawerHeight];
  NSSize available = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
  CGFloat scale = _displayScale;
  if (screen) {
    NSRect content = [_window contentRectForFrameRect:before];
    available = NSMakeSize(NSWidth(visible) - (NSWidth(before) - NSWidth(content)),
                           NSHeight(visible) - (NSHeight(before) - NSHeight(content)));
    int maxHeight = defaultHeight + (_coverWall ? 0 : DrawerHeight);
    scale = MIN(scale, available.height / maxHeight);
    scale = MIN(scale, available.width / defaultWidth);
  }
  _windowScale = scale;
  NSRect frame = [_window frameRectForContentRect:
      NSMakeRect(0, 0, MIN(available.width, lround(size.width * scale)),
                        MIN(available.height, lround(size.height * scale)))];
  frame.origin = NSMakePoint(NSMinX(before), NSMaxY(before) - NSHeight(frame));
  if (screen) {
    frame.origin.x = MAX(NSMinX(visible), MIN(frame.origin.x, NSMaxX(visible) - NSWidth(frame)));
    frame.origin.y = MAX(NSMinY(visible), MIN(frame.origin.y, NSMaxY(visible) - NSHeight(frame)));
  }
  BOOL resized = !NSEqualRects(before, frame);
  int minWidth = _coverWall ? CoverWallMinWidth : MonochromeMinWidth;
  int minHeight = (_coverWall ? CoverWallMinHeight : MonochromeMinHeight) + [self drawerHeight];
  _window.contentMinSize = _monochrome
      ? NSMakeSize(lround(minWidth * scale), lround(minHeight * scale)) : NSZeroSize;
  if (resized) {
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
      context.duration = 0;
      context.allowsImplicitAnimation = NO;
      [self->_window setFrame:frame display:NO animate:NO];
    } completionHandler:nil];
  }
  if (_monochrome) {
    [self syncWindowLayoutRememberingSize:NO];
  } else {
    _layoutWidth = defaultWidth;
    _layoutHeight = defaultHeight + [self drawerHeight];
    SDL_RenderSetLogicalSize(_renderer, _layoutWidth, _layoutHeight);
  }
  return resized;
}

- (void)stageResizeFrame {
  CALayer *surface = (__bridge CALayer *)SDL_RenderGetMetalLayer(_renderer);
  int width, height;
  if (!surface || SDL_GetRendererOutputSize(_renderer, &width, &height) != 0 ||
      width <= 0 || height <= 0) return;

  int stride = width * 4;
  CGColorSpaceRef colors = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef bitmap = CGBitmapContextCreate(NULL, width, height, 8, stride, colors,
      kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(colors);
  if (!bitmap) return;

  // Read the whole drawable, including any pixels outside SDL's logical viewport.
  SDL_RenderSetLogicalSize(_renderer, 0, 0);
  int result = SDL_RenderReadPixels(_renderer, NULL, SDL_PIXELFORMAT_RGBA32,
                                   CGBitmapContextGetData(bitmap), stride);
  SDL_RenderSetLogicalSize(_renderer, [self playerWidth], [self layoutHeight]);
  if (result == 0) {
    CGImageRef image = CGBitmapContextCreateImage(bitmap);
    if (image) {
      // Commit the resized window with its new frame while Metal presents asynchronously.
      _resizeFrame = [CALayer layer];
      _resizeFrame.frame = surface.bounds;
      _resizeFrame.contentsScale = surface.contentsScale;
      _resizeFrame.contentsGravity = kCAGravityTopLeft;
      _resizeFrame.contents = (__bridge id)image;
      [surface addSublayer:_resizeFrame];
      CGImageRelease(image);
    }
  }
  CGContextRelease(bitmap);
}

- (void)setTheme:(DeckTheme)theme {
  [self cancelPress];
  BOOL wasResizable = _monochrome;
  DeckTheme previousTheme = _theme;
  _theme = theme;
  _coverWall = theme == DeckCoverWall;
  _monochrome = theme == DeckMonochrome || _coverWall;
  if (wasResizable != _monochrome) SDL_SetWindowResizable(_windowHandle, _monochrome);
  _toolbarVisible = NO;
  _browser.coverWall = _coverWall;
  if (_coverWall && _drawerTab == DrawerExplore) [self setDrawerTab:DrawerClosed];
  if (_coverWall) _drawerFocused = true;
  if (previousTheme != theme && (wasResizable || _monochrome)) [self requestResize];
  Clay_Color background = deckColor(tapeFinishes[theme].background);
  _window.backgroundColor = [NSColor colorWithSRGBRed:background.r / 255.0
      green:background.g / 255.0 blue:background.b / 255.0 alpha:1];
  if (_focus != NoControl && ![self enabled:_focus]) _focus = NoControl;
  _laidOut = false;
}

- (void)setDisplayScale:(float)scale {
  if (_displayScale == scale) return;
  _displayScale = scale;
  [self requestResize];
}

- (BOOL)isFileExplorerOpen {
  return _drawerTab == DrawerFiles;
}

- (void)setDrawerTab:(DrawerTab)tab {
  if (_drawerTab == tab) return;
  BOOL resize = _drawerTab == DrawerClosed || tab == DrawerClosed;
  _drawerTab = tab;
  _drawerFocused = tab != DrawerClosed;
  _scrubbing = false;
  _adjustingVolume = false;
  _focus = NoControl;
  [self cancelPress];
  _laidOut = false;
  if (resize && !_coverWall) [self requestResize];
  if (tab == DrawerFiles && !_filesVisited) {
    _filesVisited = true;
    [_files refresh];
  }
}

- (void)showFileExplorerAt:(NSURL *)directory {
  [self cancelPress];
  _tapeEjected = YES;
  _filesVisited = true;
  if (directory) {
    [_files navigateTo:directory];
  } else {
    [_files refresh];
  }
  [self setDrawerTab:DrawerFiles];
}

- (void)hideFileExplorer {
  [self seatTape];
  if (!self.isFileExplorerOpen) return;
  if (_window.attachedSheet) {
    [_window endSheet:_window.attachedSheet returnCode:NSModalResponseCancel];
  }
  [self setDrawerTab:DrawerClosed];
}

- (void)seatTape {
  _tapeEjected = NO;
}

- (void)closeDrawer {
  BOOL cancelImport = self.isFileExplorerOpen || _tapeEjected;
  _tapeEjected = NO;
  [self setDrawerTab:DrawerClosed];
  if (cancelImport && self.fileExplorerClosed) self.fileExplorerClosed();
}

- (void)goToFolder {
  if (!self.isFileExplorerOpen || _window.attachedSheet) return;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = @"Go to Folder";
  [alert addButtonWithTitle:@"Go"];
  [alert addButtonWithTitle:@"Cancel"];
  NSTextField *path = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 310, 24)];
  path.stringValue = [_files.directory.path stringByAbbreviatingWithTildeInPath];
  alert.accessoryView = path;
  alert.window.initialFirstResponder = path;
  [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse result) {
    if (result != NSAlertFirstButtonReturn) return;
    NSString *value = [path.stringValue stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (value.length) {
      NSURL *url = [NSURL fileURLWithPath:value.stringByExpandingTildeInPath
                              isDirectory:YES relativeToURL:self->_files.directory];
      [self->_files navigateTo:url.URLByStandardizingPath];
    }
  }];
}

- (void)toggleBrowser {
  if (_coverWall) {
    [self closeDrawer];
    [_browser showQueueAtTrack:_status.track_index];
    _drawerFocused = true;
    return;
  }
  if (_drawerTab == DrawerExplore) {
    [self closeDrawer];
  } else {
    if (_drawerTab == DrawerClosed) {
      [_browser showQueueAtTrack:_status.track_index];
    }
    [self setDrawerTab:DrawerExplore];
  }
}

- (void)toggleCoverFiles {
  if (self.isFileExplorerOpen) [self closeDrawer];
  else [self setDrawerTab:DrawerFiles];
}

- (BOOL)enabled:(Control)control {
  switch (control) {
    case PreviousControl: return _status.track_index > 0;
    case NextControl: return _status.track_index + 1 < _status.track_count;
    case PlayControl: return _status.track_count > 0;
    case BrowseControl: return _monochrome && !_coverWall;
    case SeekControl: return _monochrome && _duration > 0;
    case VolumeControl: return !_monochrome;
    case RewindControl:
    case FastForwardControl: return !_monochrome && _status.track_count && !_status.finished && !_tapeEjected;
    default: return YES;
  }
}

- (double)seekFraction {
  Clay_BoundingBox bar = Clay_GetElementData(controlID(SeekControl)).boundingBox;
  return bar.width > 0 ? fmin(1, fmax(0, (_pointer.x - bar.x) / bar.width)) : 0;
}

- (double)elapsed {
  return _status.sample_rate ? (double)_status.elapsed_frames / _status.sample_rate : 0;
}

- (void)cancelPress {
  Control control = _pressedControl;
  _pressedControl = NoControl;
  _windKey = -1;
  if (control == FastForwardControl) {
    self.action(DeckSetSpeed, PlaybackSpeedNormal);
  } else if (control == RewindControl) {
    self.action(DeckSetRewinding, 0);
  }
}

- (void)pressControl:(Control)control {
  if (![self enabled:control]) return;
  [self cancelPress];
  _pressedControl = control;
  if (control == RewindControl) {
    self.action(DeckSetRewinding, 1);
  } else if (control == FastForwardControl) {
    self.action(DeckSetSpeed, PlaybackSpeedFast);
  }
}

- (void)adjustVolume {
  Clay_BoundingBox bar = Clay_GetElementData(controlID(VolumeControl)).boundingBox;
  float travel = bar.height - 2 * TapeFaderInset;
  if (travel <= 0) return;
  _volume = fminf(1, fmaxf(0, (bar.y + bar.height - TapeFaderInset - _pointer.y) / travel));
  self.action(DeckSetVolume, _volume);
}

- (void)activate:(Control)control {
  if (![self enabled:control]) {
    return;
  }
  switch (control) {
    case OpenControl: self.action(DeckOpen, 0); break;
    case PreviousControl: self.action(DeckPrevious, 0); break;
    case PlayControl: self.action(DeckToggle, 0); break;
    case NextControl: self.action(DeckNext, 0); break;
    case BrowseControl: [self toggleBrowser]; break;
    case SeekControl: self.action(DeckSeek, [self seekFraction] * _duration); break;
    default: break;
  }
}

- (BOOL)keyDown:(NSEvent *)event {
  if (event.modifierFlags & (NSEventModifierFlagCommand |
      NSEventModifierFlagControl | NSEventModifierFlagOption)) {
    return NO;
  }
  NSString *characters = event.charactersIgnoringModifiers.lowercaseString;
  if (characters.length != 1) {
    return NO;
  }
  unichar key = [characters characterAtIndex:0];
  if (event.isARepeat && key != NSUpArrowFunctionKey && key != NSDownArrowFunctionKey) {
    return NO;
  }
  if (_drawerFocused && ((self.isFileExplorerOpen && [_files handleKey:key modifiers:event.modifierFlags]) ||
      ((_drawerTab == DrawerExplore || (_coverWall && !self.isFileExplorerOpen)) &&
       [_browser handleKey:key]))) {
    return YES;
  }
  switch (key) {
    case ' ': [self activate:PlayControl]; break;
    case 'q': [self toggleBrowser]; break;
    case 0x1b:
      if (_coverWall && !self.isFileExplorerOpen) [_browser showAlbums];
      else [self closeDrawer];
      break;
    case '\t':
    case NSBackTabCharacter: {
      int direction = event.modifierFlags & NSEventModifierFlagShift ? -1 : 1;
      int focus = _focus == NoControl ? (direction > 0 ? ControlCount - 1 : 0) : _focus;
      do {
        focus = (focus + direction + ControlCount) % ControlCount;
      } while (![self enabled:focus]);
      _focus = focus;
      break;
    }
    case '\r':
    case NSEnterCharacter:
      if (isWindControl(_focus) && [self enabled:_focus]) {
        [self pressControl:_focus];
        _windKey = event.keyCode;
      } else if (_focus != NoControl && _focus != SeekControl) {
        [self activate:_focus];
      }
      break;
    case NSUpArrowFunctionKey:
    case NSDownArrowFunctionKey:
      if (_focus == VolumeControl && !_monochrome) {
        self.action(DeckVolume, key == NSUpArrowFunctionKey ? .05 : -.05);
      } else {
        return NO;
      }
      break;
    case NSLeftArrowFunctionKey:
    case NSRightArrowFunctionKey:
      if (_focus == VolumeControl && !_monochrome) {
        self.action(DeckVolume, key == NSRightArrowFunctionKey ? .05 : -.05);
      } else if (_focus == SeekControl && _duration > 0) {
        double elapsed = (double)_status.elapsed_frames / _status.sample_rate;
        self.action(DeckSeek, fmin(_duration, fmax(0, elapsed + (key == NSLeftArrowFunctionKey ? -5 : 5))));
      } else {
        [self activate:key == NSLeftArrowFunctionKey ? PreviousControl : NextControl];
      }
      break;
    case '-': self.action(DeckVolume, -.05); break;
    case '+':
    case '=': self.action(DeckVolume, .05); break;
    default: return NO;
  }
  return YES;
}

- (BOOL)pointerOverElement:(Clay_ElementId)id {
  Clay_ElementData element = Clay_GetElementData(id);
  return element.found && contains(element.boundingBox, _pointer.x, _pointer.y);
}

- (BOOL)pointerOverControl:(Control)control {
  if (_theme == DeckMonochrome && !_toolbarVisible && isToolbarControl(control)) return NO;
  if (control == OpenControl && !_monochrome) {
    Clay_ElementData bay = Clay_GetElementData(CLAY_ID("Cassette"));
    if (!bay.found) return NO;
    Clay_BoundingBox box = bay.boundingBox;
    SDL_FRect button = tapeEjectButtonBounds((SDL_FRect){box.x, box.y, box.width, box.height}, _door);
    return contains((Clay_BoundingBox){button.x, button.y, button.w, button.h}, _pointer.x, _pointer.y);
  }
  return [self pointerOverElement:controlID(control)];
}

- (void)mouseDown:(NSInteger)clickCount modifiers:(NSEventModifierFlags)modifiers {
  if (!_laidOut) {
    return;
  }
  _focus = NoControl;
  _drawerFocused = !_coverWall && _drawerTab != DrawerClosed && _pointer.y >= [self playerHeight];
  if (_drawerFocused) {
    if ([self pointerOverElement:CLAY_ID("DrawerClose")]) {
      [self closeDrawer];
    } else if ([self pointerOverElement:CLAY_IDI("DrawerTab", DrawerExplore)]) {
      [self setDrawerTab:DrawerExplore];
    } else if ([self pointerOverElement:CLAY_IDI("DrawerTab", DrawerFiles)]) {
      [self setDrawerTab:DrawerFiles];
    } else if (self.isFileExplorerOpen) {
      [_files clickAt:_pointer count:clickCount modifiers:modifiers];
    } else {
      [_browser clickAt:_pointer];
    }
    return;
  }
  for (Control control = PreviousControl; control < ControlCount; ++control) {
    if ([self pointerOverControl:control]) {
      if (control == SeekControl) {
        _scrubbing = [self enabled:control];
      } else if (control == VolumeControl && !_monochrome) {
        _focus = VolumeControl;
        _adjustingVolume = true;
        [self adjustVolume];
      } else if (!_monochrome) {
        [self pressControl:control];
      } else {
        [self activate:control];
      }
      return;
    }
  }
  if (_coverWall) {
    _drawerFocused = true;
    if ([_browser clickRailAt:_pointer]) {
      [self setDrawerTab:DrawerClosed];
      _drawerFocused = true;
    } else if (self.isFileExplorerOpen) {
      [_files clickAt:_pointer count:clickCount modifiers:modifiers];
    } else {
      [_browser clickAt:_pointer];
    }
  }
}

- (BOOL)handleInput:(NSEvent *)event {
  if (event.window != _window || _window.attachedSheet) {
    return NO;
  }
  if (event.type == NSEventTypeKeyDown) {
    return [self keyDown:event];
  }
  if (event.type == NSEventTypeKeyUp) {
    if (_windKey != event.keyCode) return NO;
    [self cancelPress];
    return YES;
  }
  NSView *content = _window.contentView;
  NSPoint location = [content convertPoint:event.locationInWindow fromView:nil];
  _pointerInContent = NSPointInRect(location, content.bounds);
  float y = content.isFlipped ? location.y : NSHeight(content.bounds) - location.y;
  SDL_RenderWindowToLogical(_renderer, lround(location.x), lroundf(y), &_pointer.x, &_pointer.y);
  Clay_SetCurrentContext(_layout);
  if (event.type == NSEventTypeLeftMouseDown && _pointerInContent) {
    [self mouseDown:event.clickCount modifiers:event.modifierFlags];
  } else if (_adjustingVolume && event.type == NSEventTypeLeftMouseDragged) {
    [self adjustVolume];
  } else if (event.type == NSEventTypeLeftMouseUp) {
    if (_adjustingVolume) {
      [self adjustVolume];
      _adjustingVolume = false;
    } else if (_scrubbing) {
      _scrubbing = false;
      [self activate:SeekControl];
    } else if (_pressedControl != NoControl && _windKey < 0) {
      Control control = _pressedControl;
      [self cancelPress];
      if (!isWindControl(control) && [self pointerOverControl:control]) {
        [self activate:control];
      }
    }
  } else if (event.type == NSEventTypeScrollWheel && event.deltaY != 0) {
    NSInteger rows = event.deltaY < 0 ? 1 : -1;
    if (self.isFileExplorerOpen) [_files scroll:rows at:_pointer];
    if (_drawerTab == DrawerExplore || (_coverWall && !self.isFileExplorerOpen)) {
      [_browser scroll:rows at:_pointer];
    }
  }
  return NO;
}

- (void)mouseEntered:(NSEvent *)event {
  [self handleInput:event];
}

- (void)mouseExited:(NSEvent *)event {
  (void)event;
  _pointerInContent = NO;
}

- (void)pollEvents {
  // AppKit owns mouse tracking for native controls and menus.
  if (NSApp.keyWindow == _window && !_window.attachedSheet &&
      [NSRunLoop.currentRunLoop.currentMode isEqualToString:NSDefaultRunLoopMode]) {
    SDL_PumpEvents();
  }
  SDL_Event event;
  while (SDL_PeepEvents(&event, 1, SDL_GETEVENT, SDL_FIRSTEVENT, SDL_LASTEVENT) > 0) {
    switch (event.type) {
      case SDL_QUIT:
      case SDL_WINDOWEVENT:
        if (event.type == SDL_QUIT || event.window.event == SDL_WINDOWEVENT_CLOSE) {
          [self cancelPress];
          SDL_HideWindow(_windowHandle);
        } else if (event.window.event == SDL_WINDOWEVENT_FOCUS_LOST) {
          _scrubbing = false;
          _adjustingVolume = false;
          [self cancelPress];
        }
        break;
      case SDL_DROPBEGIN: [_dropped removeAllObjects]; break;
      case SDL_DROPFILE:
        if (event.drop.file) {
          [_dropped addObject:[NSURL fileURLWithFileSystemRepresentation:event.drop.file
                                                            isDirectory:NO relativeToURL:nil]];
          SDL_free(event.drop.file);
        }
        break;
      case SDL_DROPCOMPLETE:
        if (_dropped.count && self.dropFiles) {
          self.dropFiles([_dropped copy]);
          [_dropped removeAllObjects];
        }
        break;
      case SDL_DROPTEXT: SDL_free(event.drop.file); break;
      default: break;
    }
  }
}

- (void)cassetteButton:(Control)control {
  CLAY(controlID(control), {
    .layout = {.sizing = {CLAY_SIZING_FIXED(InstrumentsWidth), CLAY_SIZING_GROW()}},
    .custom = {.customData = &_status}}) {}
}

- (void)toolbarItem:(Control)control icon:(Clay_String)icon label:(Clay_String)text {
  DeckPalette colors = deckPalette(YES);
  BOOL focused = Clay_PointerOver(controlID(control)) || _focus == control;
  BOOL primary = control == PlayControl || (control == BrowseControl && _drawerTab == DrawerExplore);
  unsigned ink = ![self enabled:control] ? colors.disabled
      : focused || primary ? colors.active : colors.muted;
  CLAY(controlID(control), {.layout = {.childGap = 5, .childAlignment = {.y = CLAY_ALIGN_Y_CENTER}}}) {
    label(icon, ink, DeckMono, 12);
    label(text, ink, DeckLabel, 12);
  }
}

- (BOOL)shouldShowToolbar {
  if (!_window.isKeyWindow || _window.attachedSheet) return NO;
  if (!_drawerFocused && isToolbarControl(_focus)) return YES;
  return _pointerInContent && _pointer.x >= 0 && _pointer.x < [self playerWidth] &&
      _pointer.y >= 0 && _pointer.y < (_toolbarVisible ? ToolbarHeight : ToolbarRevealHeight);
}

- (void)layoutToolbar:(BOOL)playing {
  DeckPalette colors = deckPalette(YES);
  CLAY(CLAY_ID("Toolbar"), {.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(ToolbarHeight)},
      .layoutDirection = CLAY_TOP_TO_BOTTOM},
      .floating = {.attachTo = CLAY_ATTACH_TO_PARENT, .zIndex = 1}}) {
    CLAY(CLAY_ID("ToolbarTop"), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(1)}},
        .backgroundColor = deckColor(colors.edge)}) {}
    CLAY(CLAY_ID("ToolbarItems"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}, .padding = {DeckGap, DeckGap, 0, 0},
        .childGap = 14, .childAlignment = {.y = CLAY_ALIGN_Y_CENTER}},
        .backgroundColor = deckColor(colors.surface)}) {
      [self toolbarItem:OpenControl icon:CLAY_STRING("↥") label:CLAY_STRING("Open")];
      [self toolbarItem:BrowseControl icon:CLAY_STRING("≡") label:CLAY_STRING("Browse")];
      CLAY(CLAY_ID("ToolbarSeparator"), {.layout = {.sizing = {CLAY_SIZING_FIXED(1), CLAY_SIZING_FIXED(15)}},
          .backgroundColor = deckColor(colors.edge)}) {}
      [self toolbarItem:PreviousControl icon:CLAY_STRING("◂") label:CLAY_STRING("Previous")];
      [self toolbarItem:PlayControl icon:playing ? CLAY_STRING("Ⅱ") : CLAY_STRING("▶")
                  label:playing ? CLAY_STRING("Pause") : CLAY_STRING("Play")];
      [self toolbarItem:NextControl icon:CLAY_STRING("▸") label:CLAY_STRING("Next")];
    }
    CLAY(CLAY_ID("ToolbarBottom"), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(1)}},
        .backgroundColor = deckColor(colors.edge)}) {}
  }
}

- (void)layoutMonochrome:(BOOL)playing {
  DeckPalette colors = deckPalette(YES);
  int coverSize = MIN([self playerHeight] - 88, ([self playerWidth] - 52) * 2 / 5);
  CLAY(CLAY_ID("Monochrome"), {.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}, .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
    _toolbarVisible = [self shouldShowToolbar];
    if (_toolbarVisible) [self layoutToolbar:playing];
    CLAY(CLAY_ID("AlbumPlayer"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}, .padding = {26, 26, 0, 0},
        .childGap = 28, .childAlignment = {.y = CLAY_ALIGN_Y_CENTER}}}) {
      CLAY(CLAY_ID("Cover"), {.layout = {.sizing = {CLAY_SIZING_FIXED(coverSize), CLAY_SIZING_FIXED(coverSize)}},
          .custom = {.customData = &_status}}) {}
      CLAY(CLAY_ID("AlbumControls"), {.layout = {
          .sizing = {.width = CLAY_SIZING_GROW()}, .childGap = 8,
          .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
        CLAY(CLAY_ID("AlbumTitle"), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(76)}},
            .custom = {.customData = &_status}}) {}
        CLAY(controlID(SeekControl), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(22)}},
            .custom = {.customData = &_status}}) {}
        CLAY(CLAY_ID("AlbumTime"), {.layout = {.sizing = {.width = CLAY_SIZING_GROW()}}}) {
          label(clayString(_elapsedText), colors.muted, DeckLabel, 11);
          CLAY_AUTO_ID({.layout = {.sizing = {.width = CLAY_SIZING_GROW()}}}) {}
          label(clayString(_durationText), colors.muted, DeckLabel, 11);
        }
      }
    }
  }
}

- (void)coverTransport:(Control)control symbol:(Clay_String)symbol {
  DeckPalette colors = deckPalette(YES);
  BOOL focused = _focus == control || Clay_PointerOver(controlID(control));
  CLAY(controlID(control), {.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(28)},
      .childAlignment = {CLAY_ALIGN_X_CENTER, CLAY_ALIGN_Y_CENTER}},
      .backgroundColor = deckColor(focused ? colors.selected : colors.surface),
      .cornerRadius = CLAY_CORNER_RADIUS(3)}) {
    label(symbol, [self enabled:control] ? colors.ink : colors.disabled, DeckMono, 14);
  }
}

- (void)layoutCoverWall:(BOOL)playing {
  DeckPalette colors = deckPalette(YES);
  _browser.monochrome = YES;
  CLAY(CLAY_ID("CoverWall"), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}},
                            .backgroundColor = deckColor(0x191b1c)}) {
    CLAY(CLAY_ID("CoverSidebar"), {.layout = {
        .sizing = {CLAY_SIZING_FIXED(CoverSidebarWidth), CLAY_SIZING_GROW()},
        .padding = {16, 16, 24, 20}, .layoutDirection = CLAY_TOP_TO_BOTTOM},
        .backgroundColor = deckColor(0x131516)}) {
      [_browser layoutRail];
      CLAY(controlID(OpenControl), {.layout = {
          .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(29)}, .padding = {.left = 12},
          .childAlignment = {.y = CLAY_ALIGN_Y_CENTER}},
          .backgroundColor = deckColor(self.isFileExplorerOpen ? colors.selected : 0x131516)}) {
        label(CLAY_STRING("Files"), self.isFileExplorerOpen ? colors.ink : colors.muted, DeckLabel, 13);
      }
      CLAY_AUTO_ID({.layout = {.sizing = {.height = CLAY_SIZING_GROW()}}}) {}
      CLAY(CLAY_ID("CoverPlayer"), {.layout = {
          .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIT()}, .childGap = 4,
          .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
        CLAY(CLAY_ID("Cover"), {.layout = {.sizing = {CLAY_SIZING_FIXED(162), CLAY_SIZING_FIXED(162)}},
            .custom = {.customData = &_status}}) {}
        CLAY(CLAY_ID("CoverTitle"), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(37)}},
            .custom = {.customData = &_status}}) {}
        CLAY(controlID(SeekControl), {.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(16)}},
            .custom = {.customData = &_status}}) {}
        CLAY_AUTO_ID({.layout = {.sizing = {.width = CLAY_SIZING_GROW()}}}) {
          label(clayString(_elapsedText), colors.muted, DeckMono, 10);
          CLAY_AUTO_ID({.layout = {.sizing = {.width = CLAY_SIZING_GROW()}}}) {}
          label(clayString(_durationText), colors.muted, DeckMono, 10);
        }
        CLAY_AUTO_ID({.layout = {.sizing = {.width = CLAY_SIZING_GROW()},
                                 .padding = {.top = 5}, .childGap = 4}}) {
          [self coverTransport:PreviousControl symbol:CLAY_STRING("|◂")];
          [self coverTransport:PlayControl symbol:playing ? CLAY_STRING("Ⅱ") : CLAY_STRING("▶")];
          [self coverTransport:NextControl symbol:CLAY_STRING("▸|")];
        }
      }
    }
    CLAY(CLAY_ID("CoverMain"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()},
        .padding = CLAY_PADDING_ALL(CoverMainPadding),
        .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
      if (self.isFileExplorerOpen) {
        _files.monochrome = YES;
        CLAY_AUTO_ID({.layout = {.sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(253)}}}) {
          [_files layout];
        }
      } else {
        [_browser layoutContentWithSize:NSMakeSize([self playerWidth] - CoverSidebarWidth - 2 * CoverMainPadding,
                                                   [self playerHeight] - 2 * CoverMainPadding)];
      }
    }
  }
}

- (void)layoutPlayer {
  bool playing = _status.track_count && !_status.paused && !_status.finished && !_status.rewinding;
  if (_coverWall) {
    [self layoutCoverWall:playing];
    return;
  }
  if (_monochrome) {
    [self layoutMonochrome:playing];
    return;
  }
  CLAY(CLAY_ID("Deck"), {.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()},
      .padding = {DeckGap, DeckGap, DeckInset, DeckInset}, .childGap = DeckGap}}) {
    CLAY(CLAY_ID("TapeAndTransport"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()},
        .childGap = DeckRowGap, .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
      CLAY(CLAY_ID("Cassette"), {.layout = {
          .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}},
          .custom = {.customData = &_status}}) {}
      CLAY(CLAY_ID("Controls"), {.layout = {
          .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(TransportHeight)},
          .childGap = TransportGap, .childAlignment = {.x = CLAY_ALIGN_X_CENTER}}}) {
        for (Control control = PreviousControl; control <= NextControl; ++control) {
          [self cassetteButton:control];
        }
      }
    }
    CLAY(CLAY_ID("TapeInstruments"), {.layout = {
        .sizing = {CLAY_SIZING_FIXED(InstrumentsWidth), CLAY_SIZING_GROW()},
        .childGap = DeckRowGap, .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
      CLAY(CLAY_ID("MeterAndFader"), {.layout = {
          .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}, .childGap = DeckGap}}) {
        CLAY(CLAY_ID("TapeMeter"), {.layout = {
            .sizing = {CLAY_SIZING_FIXED(MeterWidth), CLAY_SIZING_GROW()}},
            .custom = {.customData = &_status}}) {}
        CLAY(controlID(VolumeControl), {.layout = {
            .sizing = {CLAY_SIZING_FIXED(FaderWidth), CLAY_SIZING_GROW()}},
            .custom = {.customData = &_status}}) {}
      }
      CLAY(CLAY_ID("TapeTimer"), {.layout = {
          .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(TransportHeight)}},
          .custom = {.customData = &_status}}) {}
    }
  }
}

- (void)layoutDrawer {
  DeckPalette colors = deckPalette(_monochrome);
  CLAY(CLAY_ID("Drawer"), {.layout = {
      .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(DrawerHeight)},
      .padding = {DeckGap, DeckGap, 8, 10}, .childGap = 6, .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
    CLAY(CLAY_ID("DrawerTabs"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED(27)}, .childGap = 1},
        .backgroundColor = deckColor(colors.panel)}) {
      for (DrawerTab tab = DrawerExplore; tab <= DrawerFiles; ++tab) {
        BOOL selected = _drawerTab == tab;
        CLAY(CLAY_IDI("DrawerTab", tab), {.layout = {
            .sizing = {CLAY_SIZING_FIXED(76), CLAY_SIZING_GROW()},
            .childAlignment = {CLAY_ALIGN_X_CENTER, CLAY_ALIGN_Y_CENTER}},
            .backgroundColor = deckColor(selected ? colors.selected : colors.surface),
            .border = {.color = deckColor(colors.active), .width = {.bottom = selected ? 1 : 0}}}) {
          label(tab == DrawerExplore ? CLAY_STRING("Explore") : CLAY_STRING("Files"),
                selected ? colors.ink : colors.muted, DeckLabel, 12);
        }
      }
      CLAY_AUTO_ID({.layout = {.sizing = {.width = CLAY_SIZING_GROW()}}}) {}
      CLAY(CLAY_ID("DrawerClose"), {.layout = {
          .sizing = {CLAY_SIZING_FIXED(36), CLAY_SIZING_GROW()},
          .childAlignment = {CLAY_ALIGN_X_CENTER, CLAY_ALIGN_Y_CENTER}}}) {
        label(CLAY_STRING("×"), colors.ink, DeckLabel, 14);
      }
    }
    if (self.isFileExplorerOpen) {
      _files.monochrome = _monochrome;
      [_files layout];
    } else {
      _browser.monochrome = _monochrome;
      [_browser layout];
    }
  }
}

- (Clay_RenderCommandArray)layoutForWidth:(int)width height:(int)height delta:(float)delta {
  Clay_SetLayoutDimensions((Clay_Dimensions){width, height});
  Clay_SetPointerState(_pointer, false);
  Clay_BeginLayout();
  if (!_coverWall && _drawerTab != DrawerClosed) {
    CLAY(CLAY_ID("PlayerAndDrawer"), {.layout = {
        .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_GROW()}, .layoutDirection = CLAY_TOP_TO_BOTTOM}}) {
      CLAY(CLAY_ID("PlayerSection"), {.layout = {
          .sizing = {CLAY_SIZING_GROW(), CLAY_SIZING_FIXED([self playerHeight])}}}) {
        [self layoutPlayer];
      }
      [self layoutDrawer];
    }
  } else {
    [self layoutPlayer];
  }
  return Clay_EndLayout(delta);
}

- (void)render:(Clay_RenderCommandArray)commands
         title:(NSString *)title detail:(NSString *)detail progress:(float)progress {
  TapeFinish material = tapeFinishes[_theme];
  bool playing = _status.track_count && !_status.paused && !_status.finished && !_status.rewinding;
  const TapeIcon icons[] = {
    [PreviousControl] = TapePrevious, [RewindControl] = TapeRewind,
    [PlayControl] = playing ? TapePause : TapePlay, [FastForwardControl] = TapeFastForward,
    [NextControl] = TapeNext,
  };
  for (int i = 0; i < commands.length; ++i) {
    Clay_RenderCommand *command = Clay_RenderCommandArray_Get(&commands, i);
    Clay_BoundingBox box = command->boundingBox;
    SDL_FRect rectangle = {box.x, box.y, box.width, box.height};
    switch (command->commandType) {
      case CLAY_RENDER_COMMAND_TYPE_RECTANGLE: {
        Clay_RectangleRenderData data = command->renderData.rectangle;
        deckFill(_renderer, rectangle, data.cornerRadius.topLeft, data.backgroundColor);
        break;
      }
      case CLAY_RENDER_COMMAND_TYPE_TEXT: {
        Clay_TextRenderData data = command->renderData.text;
        [_draw drawText:deckString(data.stringContents) x:box.x y:box.y - 1 width:box.width + 3
                   font:data.fontId size:data.fontSize color:data.textColor];
        break;
      }
      case CLAY_RENDER_COMMAND_TYPE_BORDER: {
        Clay_BorderRenderData border = command->renderData.border;
        if (border.width.bottom) {
          deckFill(_renderer, (SDL_FRect){box.x, box.y + box.height - border.width.bottom,
              box.width, border.width.bottom}, 0, border.color);
        }
        break;
      }
      case CLAY_RENDER_COMMAND_TYPE_CUSTOM:
        if (command->renderData.custom.customData == (__bridge void *)_files) {
          [_files draw:command];
        } else if (command->renderData.custom.customData == (__bridge void *)_browser) {
          NSUInteger playingIndex = _status.track_count && !_tapeEjected ? _status.track_index : NSNotFound;
          [_browser draw:command playingIndex:playingIndex];
        } else if (command->id == CLAY_ID("Cover").id) {
          [_draw drawCover:_coverArt inRect:rectangle];
        } else if (command->id == CLAY_ID("CoverTitle").id) {
          DeckPalette colors = deckPalette(YES);
          [_draw drawText:title x:box.x + 1 y:box.y + 4 width:box.width - 2
                     font:DeckTitle size:13 color:deckColor(colors.ink)];
          [_draw drawText:detail x:box.x + 1 y:box.y + 22 width:box.width - 2
                     font:DeckLabel size:11 color:deckColor(colors.muted)];
        } else if (command->id == CLAY_ID("AlbumTitle").id) {
          DeckPalette colors = deckPalette(YES);
          [_draw drawText:title x:box.x y:box.y + (detail.length ? 8 : 19) width:box.width
                     font:DeckTitle size:27 color:deckColor(colors.ink)];
          [_draw drawText:detail x:box.x y:box.y + 47 width:box.width
                     font:DeckLabel size:14 color:deckColor(colors.muted)];
        } else if (command->id == CLAY_ID("Cassette").id) {
          [_draw drawCassette:rectangle title:title detail:detail turns:_reelAngle progress:progress
                       loaded:_status.track_count > 0 && !_tapeEjected door:_door finish:material];
          SDL_FRect eject = tapeEjectButtonBounds(rectangle, _door);
          BOOL highlighted = _focus == OpenControl || [self pointerOverControl:OpenControl];
          drawTapeButton(_renderer, eject, TapeOpen, YES, highlighted,
                         _pressedControl == OpenControl, material);
        } else if (command->id == CLAY_ID("TapeMeter").id) {
          drawTapeMeter(_renderer, rectangle, _meterLeft, _meterRight, material);
          Clay_Color ink = deckColor(tapeMix(0x262729, material.display, .70f));
          [_draw drawText:@"L" x:box.x + box.width / 4 y:box.y + box.height - 18 width:12
                     font:DeckMono size:9 color:ink];
          [_draw drawText:@"R" x:box.x + box.width * 3 / 4 - 6 y:box.y + box.height - 18 width:12
                     font:DeckMono size:9 color:ink];
        } else if (command->id == CLAY_ID("TapeTimer").id) {
          drawTapeTimer(_renderer, rectangle, _remainingText.UTF8String, material);
        } else if (command->id == controlID(VolumeControl).id) {
          drawVolumeFader(_renderer, rectangle, _volume,
                          _adjustingVolume || _focus == VolumeControl, material);
        } else if (command->id == controlID(SeekControl).id) {
          DeckPalette colors = deckPalette(YES);
          SDL_FRect bar = {box.x, box.y + (box.height - 2) / 2, box.width, 2};
          deckFill(_renderer, bar, 0, deckColor(_focus == SeekControl ? colors.muted : colors.edge));
          bar.w *= progress;
          deckFill(_renderer, bar, 0, deckColor(colors.active));
        } else if (!_monochrome) {
          for (Control control = PreviousControl; control <= NextControl; ++control) {
            if (command->id == controlID(control).id) {
              bool highlighted = Clay_PointerOver(controlID(control)) || _focus == control;
              BOOL depressed = _pressedControl == control || (control == PlayControl && playing) ||
                  (control == RewindControl && _status.rewinding) ||
                  (control == FastForwardControl && !_status.paused && _status.rate > 1);
              drawTapeButton(_renderer, rectangle, icons[control], [self enabled:control],
                             highlighted, depressed, material);
              break;
            }
          }
        }
        break;
      default: break;
    }
  }
  if (_drawerTab == DrawerExplore || (_coverWall && !self.isFileExplorerOpen)) {
    [_browser drawScrollIndicator];
  }
  if (self.isFileExplorerOpen) [_files drawScrollIndicator];
}

- (void)update:(PlaybackStatus)status
         title:(NSString *)title detail:(NSString *)detail duration:(double)duration
        volume:(float)volume {
  _status = status;
  _duration = duration;
  _volume = volume;
  Clay_SetCurrentContext(_layout);
  [self pollEvents];
  if (SDL_GetWindowFlags(_windowHandle) & (SDL_WINDOW_HIDDEN | SDL_WINDOW_MINIMIZED)) {
    return;
  }
  BOOL frameTransaction = _needsResize || _resizeFrame != nil;
  if (frameTransaction) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [_resizeFrame removeFromSuperlayer];
    _resizeFrame = nil;
  }
  BOOL resized = _needsResize && [self applyWindowSize];
  if (_monochrome && !NSEqualSizes(_contentSize, _window.contentView.bounds.size)) {
    [self syncWindowLayoutRememberingSize:YES];
  }

  [_draw beginFrame];

  double now = NSProcessInfo.processInfo.systemUptime;
  float delta = _previousFrame ? fmin(.1, now - _previousFrame) : 0;
  _previousFrame = now;
  float target = _tapeEjected ? 1 : 0;
  if (NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
    _door = target;
  } else {
    _door += fminf(delta * 6, fabsf(target - _door)) * (target >= _door ? 1 : -1);
    if (resized && _tapeEjected) _door = fmaxf(.25f, _door);
  }
  if (status.track_index == _lastTrack && status.sample_rate &&
      (status.rewinding || status.elapsed_frames >= _lastFrame)) {
    double advance = ((double)status.elapsed_frames - _lastFrame) / status.sample_rate;
    _reelAngle = fmodf(_reelAngle + (float)fmax(-.15, fmin(.15, advance)) * 3.3f, 2 * M_PI);
  }
  _lastFrame = status.elapsed_frames;
  _lastTrack = status.track_index;

  double elapsed = [self elapsed];
  if (_scrubbing && _duration > 0) {
    elapsed = [self seekFraction] * _duration;
  }
  float progress = _duration > 0 ? fmin(1, elapsed / _duration) : 0;
  _remainingText = _duration > 0 && !_tapeEjected ? [@"-" stringByAppendingString:timestamp(ceil(_duration - elapsed))]
      : @"--:--";
  float left = status.paused ? 0 : status.peak_left * volume;
  float right = status.paused ? 0 : status.peak_right * volume;
  float litLeft = fmaxf(0, 1 + log10f(fmaxf(left, .0001f)) / 2.1f);
  float litRight = fmaxf(0, 1 + log10f(fmaxf(right, .0001f)) / 2.1f);
  _meterLeft = fmaxf(litLeft, _meterLeft - delta * 1.5f);
  _meterRight = fmaxf(litRight, _meterRight - delta * 1.5f);
  _elapsedText = timestamp(elapsed);
  _durationText = _duration > 0 ? timestamp(_duration) : @"--:--";

  BOOL cassette = !_monochrome;
  TapeFinish material = tapeFinishes[_theme];
  Clay_Color background = deckColor(cassette ? material.background : DeckBlack);
  SDL_SetRenderDrawColor(_renderer, background.r, background.g, background.b, 255);
  SDL_RenderClear(_renderer);
  if (cassette) {
    [_draw setTapeArtwork:_coverArt];
    drawTapeChassis(_renderer, (SDL_FRect){0, 0, DeckWidth, CassetteHeight}, material);
  }
  [self render:[self layoutForWidth:[self playerWidth] height:[self layoutHeight] delta:delta]
         title:title ?: @"No track loaded" detail:detail
      progress:progress];
  if (resized) [self stageResizeFrame];
  SDL_RenderPresent(_renderer);
  if (frameTransaction) [CATransaction commit];
  _laidOut = true;
}
@end
