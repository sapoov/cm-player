#import "deck_renderer.h"

enum { TapeFaderInset = 10, TapeButtonWidth = 44 };

unsigned tapeMix(unsigned first, unsigned second, float amount);
void drawTapeChassis(SDL_Renderer *renderer, SDL_FRect bounds, TapeFinish material);
SDL_FRect drawTapeScene(SDL_Renderer *renderer, SDL_FRect bay, unsigned tint,
                        float turns, float progress, BOOL loaded, TapeFinish material);
void drawTapeDoor(SDL_Renderer *renderer, SDL_FRect bay, float door, TapeFinish material);
SDL_FRect tapeEjectButtonBounds(SDL_FRect bay, float door);
void drawTapeButton(SDL_Renderer *renderer, SDL_FRect box, TapeIcon icon,
                    BOOL enabled, BOOL highlighted, BOOL depressed, TapeFinish material);
void drawVolumeFader(SDL_Renderer *renderer, SDL_FRect box, float value, BOOL active,
                     TapeFinish material);
void drawTapeMeter(SDL_Renderer *renderer, SDL_FRect box, float left, float right, TapeFinish material);
void drawTapeTimer(SDL_Renderer *renderer, SDL_FRect box, const char *time, TapeFinish material);
