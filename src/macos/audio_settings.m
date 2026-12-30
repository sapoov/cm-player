#import "audio_settings.h"
#include "miniaudio/miniaudio.h"

static NSString *const AudioPreference = @"AudioOutput";
static const unsigned rates[] = {0, 44100, 48000, 88200, 96000, 176400, 192000};
static const unsigned buffers[] = {0, 128, 256, 512, 1024, 2048};
static const unsigned filters[] = {0, 2, 4, 8};
static const unsigned headrooms[] = {0, 3, 6, 12};

static NSString *stringFromUTF8(const char *text) {
  return [NSString stringWithUTF8String:text] ?: @"";
}

static void copyDeviceUID(NSString *uid, PlaybackOutputConfig *config) {
  if (![uid getCString:config->device_uid maxLength:sizeof(config->device_uid)
              encoding:NSUTF8StringEncoding]) {
    config->device_uid[0] = '\0';
  }
}

static unsigned storedChoice(NSNumber *number, const unsigned *choices, size_t count) {
  if (![number isKindOfClass:NSNumber.class]) return 0;
  for (size_t i = 0; i < count; ++i) {
    if (number.integerValue == choices[i]) return choices[i];
  }
  return 0;
}

PlaybackOutputConfig loadAudioSettings(void) {
  NSDictionary *prefs = [NSUserDefaults.standardUserDefaults dictionaryForKey:AudioPreference];
  PlaybackOutputConfig config = {
    .sample_rate = storedChoice(prefs[@"rate"], rates, sizeof(rates) / sizeof(*rates)),
    .buffer_frames = storedChoice(prefs[@"buffer"], buffers, sizeof(buffers) / sizeof(*buffers)),
    .resampler_order = storedChoice(prefs[@"filter"], filters, sizeof(filters) / sizeof(*filters)),
    .headroom_db = storedChoice(prefs[@"headroom"], headrooms, sizeof(headrooms) / sizeof(*headrooms)),
    .allow_hardware_rate_change = [prefs[@"hardwareRate"] isEqual:@YES],
  };
  if ([prefs[@"device"] isKindOfClass:NSString.class]) copyDeviceUID(prefs[@"device"], &config);
  return config;
}

void saveAudioSettings(PlaybackOutputConfig config) {
  [NSUserDefaults.standardUserDefaults setObject:@{
    @"device": stringFromUTF8(config.device_uid), @"rate": @(config.sample_rate),
    @"buffer": @(config.buffer_frames), @"filter": @(config.resampler_order),
    @"headroom": @(config.headroom_db), @"hardwareRate": @(config.allow_hardware_rate_change),
  } forKey:AudioPreference];
}

static NSTextField *fieldLabel(NSString *title) {
  NSTextField *label = [NSTextField labelWithString:title];
  label.alignment = NSTextAlignmentRight;
  return label;
}

static NSPopUpButton *choiceBox(NSArray<NSString *> *titles, const unsigned *values) {
  NSPopUpButton *button = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
  [button addItemsWithTitles:titles];
  for (NSUInteger index = 0; index < titles.count; ++index) {
    [button itemAtIndex:index].tag = values[index];
  }
  return button;
}

@implementation AudioSettingsPanel {
  NSPanel *_panel;
  NSPopUpButton *_devices;
  NSPopUpButton *_rate;
  NSPopUpButton *_buffer;
  NSPopUpButton *_filter;
  NSPopUpButton *_headroom;
  NSButton *_hardwareRate;
  NSTextField *_outputInfo;
}

- (instancetype)init {
  if (!(self = [super init])) return nil;
  _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 530, 340)
      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
      backing:NSBackingStoreBuffered defer:NO];
  _panel.title = @"Audio Settings";
  _panel.releasedWhenClosed = NO;
  _panel.hidesOnDeactivate = NO;

  _devices = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
  _rate = choiceBox(@[@"Match first track", @"44.1 kHz", @"48 kHz", @"88.2 kHz",
                      @"96 kHz", @"176.4 kHz", @"192 kHz"], rates);
  _buffer = choiceBox(@[@"Automatic", @"128 frames", @"256 frames", @"512 frames",
                        @"1,024 frames", @"2,048 frames"], buffers);
  _filter = choiceBox(@[@"Automatic", @"2nd-order", @"4th-order", @"8th-order"], filters);
  _headroom = choiceBox(@[@"0 dB", @"−3 dB", @"−6 dB", @"−12 dB"], headrooms);
  _rate.toolTip = @"The output stream keeps one sample rate for the queue.";
  _buffer.toolTip = @"Requested device buffer size. Larger buffers can help prevent dropouts.";
  _filter.toolTip = @"Low-pass filter order used by miniaudio when converting sample rates.";
  _headroom.toolTip = @"Attenuates the digital output while keeping the player’s volume control active.";

  NSButton *refresh = [NSButton buttonWithTitle:@"Refresh" target:self action:@selector(refreshDevices:)];
  NSStackView *deviceRow = [NSStackView stackViewWithViews:@[_devices, refresh]];
  deviceRow.spacing = 8;
  [_devices.widthAnchor constraintEqualToConstant:237].active = YES;

  NSGridView *form = [NSGridView gridViewWithViews:@[
    @[fieldLabel(@"Output device"), deviceRow],
    @[fieldLabel(@"Sample rate"), _rate],
    @[fieldLabel(@"I/O buffer"), _buffer],
    @[fieldLabel(@"Resampling filter"), _filter],
    @[fieldLabel(@"Digital headroom"), _headroom],
  ]];
  form.rowSpacing = 11;
  form.columnSpacing = 14;
  [form columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
  [form columnAtIndex:1].xPlacement = NSGridCellPlacementLeading;
  form.yPlacement = NSGridCellPlacementCenter;

  _hardwareRate = [NSButton checkboxWithTitle:@"Allow hardware sample-rate changes" target:nil action:NULL];
  NSTextField *rateHint = [NSTextField labelWithString:@"This can change the device’s rate for other apps."];
  rateHint.textColor = NSColor.secondaryLabelColor;
  rateHint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];

  _outputInfo = [NSTextField labelWithString:@""];
  _outputInfo.textColor = NSColor.secondaryLabelColor;
  _outputInfo.lineBreakMode = NSLineBreakByTruncatingMiddle;
  _outputInfo.maximumNumberOfLines = 1;

  NSButton *close = [NSButton buttonWithTitle:@"Close" target:self action:@selector(close:)];
  close.keyEquivalent = @"\e";
  NSButton *apply = [NSButton buttonWithTitle:@"Apply" target:self action:@selector(apply:)];
  apply.keyEquivalent = @"\r";
  NSStackView *buttons = [NSStackView stackViewWithViews:@[close, apply]];
  buttons.spacing = 8;

  NSView *content = _panel.contentView;
  NSArray<NSView *> *views = @[form, _hardwareRate, rateHint, _outputInfo, buttons];
  for (NSView *view in views) {
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:view];
  }
  [NSLayoutConstraint activateConstraints:@[
    [form.topAnchor constraintEqualToAnchor:content.topAnchor constant:25],
    [form.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
    [_hardwareRate.leadingAnchor constraintEqualToAnchor:deviceRow.leadingAnchor],
    [_hardwareRate.topAnchor constraintEqualToAnchor:form.bottomAnchor constant:20],
    [rateHint.leadingAnchor constraintEqualToAnchor:_hardwareRate.leadingAnchor constant:19],
    [rateHint.topAnchor constraintEqualToAnchor:_hardwareRate.bottomAnchor constant:4],
    [_outputInfo.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22],
    [_outputInfo.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22],
    [_outputInfo.bottomAnchor constraintEqualToAnchor:buttons.topAnchor constant:-14],
    [buttons.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22],
    [buttons.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-19],
  ]];
  [_panel center];
  return self;
}

- (void)loadDevicesSelecting:(NSString *)uid {
  [_devices removeAllItems];
  [_devices addItemWithTitle:@"System Default"];
  _devices.lastItem.representedObject = @"";
  ma_context context;
  ma_backend backend = ma_backend_coreaudio;
  if (ma_context_init(&backend, 1, NULL, &context) == MA_SUCCESS) {
    ma_device_info *devices = NULL;
    ma_uint32 count = 0;
    if (ma_context_get_devices(&context, &devices, &count, NULL, NULL) == MA_SUCCESS) {
      for (ma_uint32 i = 0; i < count; ++i) {
        NSString *deviceUID = stringFromUTF8(devices[i].id.coreaudio);
        if (!deviceUID.length) continue;
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:stringFromUTF8(devices[i].name)
            action:NULL keyEquivalent:@""];
        item.representedObject = deviceUID;
        [_devices.menu addItem:item];
      }
    }
    ma_context_uninit(&context);
  }
  NSInteger index = [_devices indexOfItemWithRepresentedObject:uid];
  if (index < 0) {
    [_devices addItemWithTitle:@"Saved device unavailable"];
    _devices.lastItem.representedObject = uid;
    index = _devices.numberOfItems - 1;
  }
  [_devices selectItemAtIndex:index];
}

- (void)setWindowLevel:(NSWindowLevel)level {
  _panel.level = level;
}

- (void)showWithConfig:(PlaybackOutputConfig)config info:(PlaybackOutputInfo)info {
  if (!_panel.isVisible) {
    [self loadDevicesSelecting:stringFromUTF8(config.device_uid)];
    [_rate selectItemWithTag:config.sample_rate];
    [_buffer selectItemWithTag:config.buffer_frames];
    [_filter selectItemWithTag:config.resampler_order];
    [_headroom selectItemWithTag:config.headroom_db];
    _hardwareRate.state = config.allow_hardware_rate_change ? NSControlStateValueOn : NSControlStateValueOff;
  }
  [self updateOutputInfo:info];
  [_panel makeKeyAndOrderFront:nil];
}

- (void)updateOutputInfo:(PlaybackOutputInfo)info {
  NSString *status = info.stream_rate ? [NSString stringWithFormat:@"%@  •  %g kHz stream  •  %g kHz device  •  %u frames",
      stringFromUTF8(info.name), info.stream_rate / 1000.0, info.device_rate / 1000.0, info.buffer_frames]
      : @"No active audio stream";
  if (![_outputInfo.stringValue isEqualToString:status]) _outputInfo.stringValue = status;
}

- (void)refreshDevices:(id)sender {
  (void)sender;
  [self loadDevicesSelecting:_devices.selectedItem.representedObject ?: @""];
}

- (void)close:(id)sender {
  [_panel performClose:sender];
}

- (void)apply:(id)sender {
  (void)sender;
  PlaybackOutputConfig config = {
    .sample_rate = (unsigned)_rate.selectedItem.tag,
    .buffer_frames = (unsigned)_buffer.selectedItem.tag,
    .resampler_order = (unsigned)_filter.selectedItem.tag,
    .headroom_db = (unsigned)_headroom.selectedItem.tag,
    .allow_hardware_rate_change = _hardwareRate.state == NSControlStateValueOn,
  };
  copyDeviceUID(_devices.selectedItem.representedObject, &config);
  if (self.apply && !self.apply(config)) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Couldn’t apply these audio settings.";
    alert.informativeText = @"Check that the output device is connected or choose System Default.";
    [alert beginSheetModalForWindow:_panel completionHandler:nil];
  }
}
@end
