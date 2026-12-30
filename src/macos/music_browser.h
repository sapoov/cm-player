#import "deck_renderer.h"

@interface MusicBrowser : NSObject
@property (nonatomic) BOOL monochrome;
@property (nonatomic) BOOL coverWall;
@property (nonatomic, copy) void (^showDeck)(void);
@property (nonatomic, copy) void (^playTrack)(NSUInteger index);
- (instancetype)initWithRenderer:(SDL_Renderer *)renderer text:(DeckRenderer *)text;
- (void)setPaths:(NSArray<NSString *> *)paths tags:(NSArray<NSDictionary *> *)tags;
- (void)refreshTags:(NSArray<NSDictionary *> *)tags;
- (void)showQueueAtTrack:(NSUInteger)index;
- (BOOL)handleKey:(unichar)key;
- (void)clickAt:(Clay_Vector2)point;
- (BOOL)clickRailAt:(Clay_Vector2)point;
- (void)scroll:(NSInteger)rows at:(Clay_Vector2)point;
- (void)layout;
- (void)layoutRail;
- (void)layoutContentWithSize:(NSSize)size;
- (void)showAlbums;
- (void)draw:(const Clay_RenderCommand *)command playingIndex:(NSUInteger)playingIndex;
- (void)drawScrollIndicator;
@end
