#import <AppKit/AppKit.h>
#include <SDL2/SDL.h>
#include "clay/clay.h"

typedef enum { DeckMono, DeckTitle, DeckLabel } DeckFont;
typedef enum {
  TapeOpen, TapePrevious, TapePlay, TapePause, TapeNext, TapeRewind, TapeFastForward
} TapeIcon;

typedef struct {
  unsigned background, metal, tape, buttonInk, display;
} TapeFinish;

enum { DeckBlack = 0x000000 };

typedef struct {
  unsigned panel, surface, edge, selected, active, ink, muted, disabled;
} DeckPalette;

DeckPalette deckPalette(BOOL monochrome);
NSString *deckString(Clay_StringSlice text);
NSFont *deckFont(DeckFont style, float size);
Clay_Color deckColor(unsigned rgb);
void deckFill(SDL_Renderer *renderer, SDL_FRect rect, float radius, Clay_Color color);
void deckGradient(SDL_Renderer *renderer, SDL_FRect rect, float radius,
                  Clay_Color top, Clay_Color bottom);
// The points form a convex outline in either winding order.
void deckPolygon(SDL_Renderer *renderer, const SDL_FPoint *points, int count, SDL_Color color);
// The outer and inner outlines have corresponding points in the same winding order.
void deckFrame(SDL_Renderer *renderer, const SDL_FPoint *outer, const SDL_FPoint *inner,
               int count, Clay_Color top, Clay_Color bottom);

@interface DeckRenderer : NSObject
- (instancetype)initWithRenderer:(SDL_Renderer *)renderer;
- (void)beginFrame;
- (void)drawText:(NSString *)text x:(float)x y:(float)y width:(float)width
            font:(DeckFont)font size:(float)size color:(Clay_Color)color;
- (void)setTapeArtwork:(NSImage *)cover;
- (void)drawCassette:(SDL_FRect)rect title:(NSString *)title detail:(NSString *)detail
              turns:(float)turns progress:(float)progress loaded:(BOOL)loaded door:(float)door
             finish:(TapeFinish)finish;
- (void)drawCover:(NSImage *)cover inRect:(SDL_FRect)rect;
- (void)drawThumbnail:(NSImage *)image inRect:(SDL_FRect)rect;
@end
