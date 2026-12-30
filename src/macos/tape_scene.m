#import "tape_scene.h"
#include <math.h>

unsigned tapeMix(unsigned first, unsigned second, float amount) {
  Clay_Color a = deckColor(first), b = deckColor(second);
  unsigned r = (unsigned)(a.r + (b.r - a.r) * amount);
  unsigned g = (unsigned)(a.g + (b.g - a.g) * amount);
  unsigned blue = (unsigned)(a.b + (b.b - a.b) * amount);
  return (r << 16) | (g << 8) | blue;
}

static void finish(SDL_Renderer *s, float x, float y, float w, float h, float radius,
                   unsigned top, unsigned bottom) {
  deckGradient(s, (SDL_FRect){x, y, w, h}, radius, deckColor(top), deckColor(bottom));
}

static void solid(SDL_Renderer *s, float x, float y, float w, float h, unsigned color) {
  deckFill(s, (SDL_FRect){x, y, w, h}, 0, deckColor(color));
}

static void facet(SDL_Renderer *s, const SDL_FPoint *points, int count, unsigned rgb) {
  Clay_Color ink = deckColor(rgb);
  deckPolygon(s, points, count, (SDL_Color){ink.r, ink.g, ink.b, 255});
}

typedef struct {
  SDL_Renderer *renderer;
  float scale;
} TapeDrawing;

static void tapeGradient(TapeDrawing d, float x, float y, float w, float h,
                         float radius, unsigned top, unsigned bottom) {
  float scale = d.scale;
  finish(d.renderer, x * scale, y * scale, w * scale, h * scale, radius * scale, top, bottom);
}

static void tapeSolid(TapeDrawing d, float x, float y, float w, float h, unsigned color) {
  tapeGradient(d, x, y, w, h, 0, color, color);
}

static void tapeDisk(TapeDrawing d, float x, float y, float radius,
                     unsigned top, unsigned bottom) {
  tapeGradient(d, x - radius, y - radius, radius * 2, radius * 2, radius, top, bottom);
}

static void tapeFacet(TapeDrawing d, SDL_FPoint *points, unsigned color) {
  for (int i = 0; i < 4; ++i) {
    points[i].x *= d.scale;
    points[i].y *= d.scale;
  }
  facet(d.renderer, points, 4, color);
}

static void spool(TapeDrawing d, float x, float y, float turns, float radius) {
  tapeDisk(d, x, y, radius + 2, 0x603f29, 0x20160f);
  for (float ring = radius; ring > 15; ring -= 3) {
    tapeDisk(d, x, y, ring, 0x422a1e, 0x1b120d);
    tapeDisk(d, x, y, ring - 1, 0x5c3e2b, 0x271911);
  }

  tapeDisk(d, x, y, 14, 0xddd5c4, 0x8b8172);
  tapeDisk(d, x, y, 9, 0x302924, 0x111418);
  for (int i = 0; i < 6; ++i) {
    float angle = turns + i * (float)M_PI / 3;
    float px = x + 8.3f * cosf(angle), py = y + 8.3f * sinf(angle);
    tapeDisk(d, px, py, 2.2f, 0xd6cfbd, 0xa79e8f);
  }
  tapeDisk(d, x, y, 3.2f, 0x4f4e49, 0x171918);
}

static void screw(TapeDrawing d, float x, float y) {
  tapeDisk(d, x, y, 3.7f, 0x252728, 0x858785);
  tapeDisk(d, x, y, 2.7f, 0xa6a5a1, 0x434746);
  tapeSolid(d, x - 1.7f, y - .45f, 3.4f, .9f, 0x242628);
  tapeSolid(d, x - .45f, y - 1.7f, .9f, 3.4f, 0x313333);
}

static unsigned metalShade(TapeFinish material, unsigned silver) {
  if (!material.metal) return silver;
  float light = ((silver >> 8) & 255) / 255.0f;
  return light < .75f
      ? tapeMix(0x161a1c, material.metal, light / .75f)
      : tapeMix(material.metal, 0xe8efed, (light - .75f) * 1.6f);
}

static void metal(SDL_Renderer *s, TapeFinish material, float x, float y,
                  float w, float h, float radius, unsigned top, unsigned bottom) {
  finish(s, x, y, w, h, radius, metalShade(material, top), metalShade(material, bottom));
}

void drawTapeChassis(SDL_Renderer *s, SDL_FRect b, TapeFinish material) {
  metal(s, material, b.x + 6, b.y + 8, b.w - 12, b.h - 13, 20, 0x858e92, 0x343c40);
  metal(s, material, b.x + 7, b.y + 5, b.w - 14, b.h - 13, 19, 0xc9d2d4, 0x879499);
  metal(s, material, b.x + 10, b.y + 8, b.w - 20, b.h - 19, 16, 0xd9e1e2, 0xb1bec1);
}

enum { TapeWidth = 338, TapeHeight = 185 };

static SDL_FRect drawTape(TapeDrawing d, float cx, float y, unsigned tint,
                          float turns, float progress, BOOL loaded) {
  float w = TapeWidth, h = TapeHeight, x = cx - w / 2;
  if (!loaded) {
    tapeGradient(d, x, y + 1, w, h + 8, 7, 0x151a1b, 0x222b2b);
    tapeGradient(d, x + 8, y + 8, w - 16, h - 8, 5, 0x28302f, 0x090c0c);
    for (int side = -1; side <= 1; side += 2) {
      float hub = cx + side * 71;
      tapeDisk(d, hub, y + 97, 24, 0x090b0c, 0x3d4442);
      tapeDisk(d, hub, y + 97, 12, 0xa3a9a4, 0x414a49);
      tapeDisk(d, hub, y + 97, 6, 0x1a1f20, 0x363e3c);
      tapeSolid(d, hub - 1, y + 91, 2, 12, 0xa3a9a4);
      screw(d, cx + side * (w / 2 - 14), y + 15);
    }
    tapeGradient(d, cx - 29, y + h - 28, 58, 18, 3, 0x626967, 0x222625);
    tapeSolid(d, cx - 13, y + h - 21, 26, 6, 0x8e9181);
    for (int side = -1; side <= 1; side += 2) {
      tapeGradient(d, cx + side * 117 - 19, y + h - 8, 38, 11, 2, 0x7d8480, 0x1f2727);
    }
    return (SDL_FRect){x + 24, y + 22, w - 48, 32};
  }
  tapeGradient(d, x - 4, y - 4, w + 8, h + 12, 11, 0x07090a, 0x141817);
  tapeGradient(d, x, y + 7, w, h, 8, 0x272b2b, 0x101313);
  tapeGradient(d, x, y, w, h, 8, tapeMix(0xb3b3a8, tint, .28f), 0x292d2b);
  tapeGradient(d, x + 1, y + 1, w - 2, h - 3, 7, tapeMix(0x646862, tint, .48f),
         tapeMix(0x282d2c, tint, .32f));

  unsigned paper = tapeMix(0xe0ded2, tint, .30f);
  tapeGradient(d, x + 17, y + 14, w - 34, 126, 3, 0x0d1010, 0x5a6059);
  tapeGradient(d, x + 18, y + 15, w - 36, 124, 2, paper, tapeMix(paper, 0x44463f, .19f));
  tapeSolid(d, x + 19, y + 16, w - 38, 4, tapeMix(tint, 0x202423, .23f));
  tapeSolid(d, x + 21, y + 56, w - 42, 1, tapeMix(paper, 0x3a3e39, .31f));

  float wellY = y + 65, wellH = 65;
  tapeGradient(d, x + 41, wellY - 2, w - 82, wellH + 4, 15, 0x535750, 0xd4d5c9);
  tapeGradient(d, x + 43, wellY, w - 86, wellH, 13, 0x111616, 0x333c3b);
  tapeGradient(d, x + 47, wellY + 4, w - 94, wellH - 8, 10, 0x222b2b, 0x151a1b);
  float left = cx - 71, right = cx + 71, cy = wellY + wellH / 2;
  float r1 = 19 + 9 * (1 - progress), r2 = 19 + 9 * progress;
  float leftEdge = cy + r1 - 2, rightEdge = cy + r2 - 2;
  SDL_FPoint tape[] = {{left, leftEdge - 3}, {right, rightEdge - 3},
                       {right, rightEdge}, {left, leftEdge}};
  tapeFacet(d, tape, 0x4b3123);
  float scale = d.scale;
  SDL_SetRenderDrawColor(d.renderer, 113, 78, 55, 255);
  SDL_RenderDrawLineF(d.renderer, left * scale, (leftEdge - 3) * scale,
                      right * scale, (rightEdge - 3) * scale);
  spool(d, left, cy, turns, r1);
  spool(d, right, cy, turns * .87f, r2);
  for (int tick = -2; tick <= 2; ++tick) {
    tapeSolid(d, cx + tick * 10, wellY + 12, 1, tick == 0 ? 7 : 4, 0x52625f);
  }
  SDL_FRect reflection = {(cx - 34) * scale, (wellY + 8) * scale, 68 * scale, scale};
  deckFill(d.renderer, reflection, 0, (Clay_Color){175, 200, 198, 70});

  SDL_FPoint bevel[] = {{cx - 70, y + 149}, {cx + 70, y + 149},
                       {cx + 91, y + h - 1}, {cx - 91, y + h - 1}};
  tapeFacet(d, bevel, 0x777a6f);
  SDL_FPoint head[] = {{cx - 69, y + 151}, {cx + 69, y + 151},
                      {cx + 88, y + h - 1}, {cx - 88, y + h - 1}};
  tapeFacet(d, head, tapeMix(0x353a36, tint, .22f));
  tapeGradient(d, cx - 23, y + h - 13, 46, 12, 2, 0x0a0d0d, 0x171c1b);
  tapeSolid(d, cx - 13, y + h - 6, 26, 3, 0x776348);
  for (int side = -1; side <= 1; side += 2) {
    tapeDisk(d, cx + side * 53, y + h - 10, 5, 0x141815, 0x8c9081);
    tapeDisk(d, cx + side * 32, y + h - 9, 3, 0x171c19, 0x696d61);
    screw(d, cx + side * (w / 2 - 9), y + 9);
    screw(d, cx + side * (w / 2 - 9), y + h - 10);
  }
  return (SDL_FRect){x + 24, y + 22, w - 48, 32};
}

SDL_FRect drawTapeScene(SDL_Renderer *s, SDL_FRect bay, unsigned tint,
                        float turns, float progress, BOOL loaded, TapeFinish material) {
  metal(s, material, bay.x, bay.y, bay.w, bay.h, 12, 0x62696e, 0xe4e7e7);
  metal(s, material, bay.x + 1, bay.y + 1, bay.w - 2, bay.h - 2, 11, 0xe4e7e7, 0xa1a9ad);
  metal(s, material, bay.x + 7, bay.y + 7, bay.w - 14, bay.h - 14, 8, 0x555f64, 0xd0d5d5);
  finish(s, bay.x + 10, bay.y + 10, bay.w - 20, bay.h - 20, 7, 0x171e22, 0x353e42);
  solid(s, bay.x + 14, bay.y + bay.h - 13, bay.w - 28, 1, 0x646e73);

  float scale = fminf((bay.w - 30) / TapeWidth, (bay.h - 33) / TapeHeight);
  TapeDrawing drawing = {s, scale};
  SDL_FRect label = drawTape(drawing, (bay.x + bay.w / 2) / scale,
      (bay.y + bay.h / 2) / scale - TapeHeight / 2.0f - 3, tint, turns, progress, loaded);
  return (SDL_FRect){label.x * scale, label.y * scale, label.w * scale, label.h * scale};
}

static float doorAngle(float door) {
  const float maxAngle = 25 * (float)M_PI / 180;
  return maxAngle * door * door * (3 - 2 * door);
}

static const float doorLipStart = .89f;

static SDL_FPoint doorPoint(SDL_FRect bay, float angle, float u, float v) {
  float hinge = bay.y + 13;
  float height = bay.h - 26;
  float drop = height * v;
  float depth = drop * sinf(angle);
  return (SDL_FPoint){
    bay.x + bay.w / 2 + (u - .5f) * (bay.w - 28 + depth * .17f),
    hinge + drop * cosf(angle) - depth * .32f
  };
}

SDL_FRect tapeEjectButtonBounds(SDL_FRect bay, float door) {
  float angle = doorAngle(door);
  SDL_FPoint top = doorPoint(bay, angle, .5f, doorLipStart);
  SDL_FPoint bottom = doorPoint(bay, angle, .5f, 1);
  const float inset = 2;
  return (SDL_FRect){top.x - TapeButtonWidth / 2.0f, top.y + inset,
                     TapeButtonWidth, bottom.y - top.y - 2 * inset};
}

enum { DoorCornerSteps = 8, DoorOutlinePoints = 4 * (DoorCornerSteps + 1) };

static void doorOutline(SDL_FRect bay, float angle, SDL_FRect panel, float radius,
                        SDL_FPoint points[DoorOutlinePoints]) {
  float width = bay.w - 28, height = bay.h - 26;
  float left = panel.x + radius, right = panel.x + panel.w - radius;
  float top = panel.y + radius, bottom = panel.y + panel.h - radius;
  const SDL_FPoint centers[] = {{right, top}, {right, bottom}, {left, bottom}, {left, top}};
  for (int corner = 0; corner < 4; ++corner) {
    for (int step = 0; step <= DoorCornerSteps; ++step) {
      float sweep = (corner - 1 + (float)step / DoorCornerSteps) * M_PI_2;
      float u = (centers[corner].x + radius * cosf(sweep)) / width;
      float v = (centers[corner].y + radius * sinf(sweep)) / height;
      points[corner * (DoorCornerSteps + 1) + step] = doorPoint(bay, angle, u, v);
    }
  }
}

void drawTapeDoor(SDL_Renderer *s, SDL_FRect bay, float door, TapeFinish material) {
  float angle = doorAngle(door);
  float width = bay.w - 28, height = bay.h - 26;
  float topRail = height * .055f;
  float sideRail = width * .025f;
  SDL_FPoint outer[DoorOutlinePoints], glass[DoorOutlinePoints];
  doorOutline(bay, angle, (SDL_FRect){0, 0, width, height}, 8, outer);
  doorOutline(bay, angle, (SDL_FRect){sideRail, topRail, width - 2 * sideRail,
                                    height * doorLipStart - topRail}, 5, glass);

  deckPolygon(s, glass, DoorOutlinePoints, (SDL_Color){61, 82, 87, (Uint8)(14 + 46 * door)});
  deckFrame(s, outer, glass, DoorOutlinePoints,
            deckColor(metalShade(material, 0xb9c6ca)), deckColor(metalShade(material, 0xa0b0b6)));

  SDL_FPoint lipLeft = doorPoint(bay, angle, .03f, .912f);
  SDL_FPoint lipRight = doorPoint(bay, angle, .97f, .912f);
  deckFill(s, (SDL_FRect){lipLeft.x, lipLeft.y, lipRight.x - lipLeft.x, 1.2f},
           .6f, deckColor(metalShade(material, 0xd0dbde)));

  // Keep the fixed hinge over the upper edge as the door swings out.
  metal(s, material, bay.x + 10, bay.y + 10, bay.w - 20,
        6 + (bay.h - 26) * .055f, 7, 0xb9c6ca, 0xb9c6ca);
}

static void drawButtonIcon(SDL_Renderer *s, SDL_FRect b, TapeIcon icon,
                           BOOL enabled, TapeFinish material) {
  float x = b.x + b.w / 2, y = b.y + b.h / 2 - .5f;
  unsigned ink = enabled ? material.buttonInk : metalShade(material, 0x778084);
  if (icon == TapePause) {
    solid(s, x - 6, y - 7, 4, 14, ink);
    solid(s, x + 2, y - 7, 4, 14, ink);
  } else if (icon == TapeOpen) {
    float scale = fminf(1, (b.h - 3) / 14);
    SDL_FPoint arrow[] = {{x - 7, y + 3 * scale}, {x, y - 7 * scale}, {x + 7, y + 3 * scale}};
    facet(s, arrow, 3, ink);
    solid(s, x - 7, y + 5 * scale, 14, 2 * scale, ink);
  } else if (icon == TapeRewind || icon == TapeFastForward) {
    int direction = icon == TapeRewind ? -1 : 1;
    const float halfWidth = 4;
    for (int i = -1; i <= 1; i += 2) {
      float center = x + i * halfWidth;
      SDL_FPoint arrow[] = {{center - direction * halfWidth, y - 6},
                           {center + direction * halfWidth, y},
                           {center - direction * halfWidth, y + 6}};
      facet(s, arrow, 3, ink);
    }
  } else {
    int direction = icon == TapePrevious ? -1 : 1;
    SDL_FPoint arrow[] = {{x - direction * 5, y - 7}, {x + direction * 6, y},
                         {x - direction * 5, y + 7}};
    facet(s, arrow, 3, ink);
    if (icon != TapePlay) solid(s, x + direction * 7 - 1, y - 7, 2, 14, ink);
  }
}

void drawTapeButton(SDL_Renderer *s, SDL_FRect b, TapeIcon icon,
                    BOOL enabled, BOOL highlighted, BOOL depressed, TapeFinish material) {
  metal(s, material, b.x, b.y, b.w, b.h, 5, 0x666f74, 0xe3e8e7);
  metal(s, material, b.x + 1, b.y + 1, b.w - 2, b.h - 2, 4, 0x424a4d, 0x6b7579);
  b.x += 3;
  b.y += 1;
  if (depressed) b.y += 1;
  b.w -= 6;
  b.h -= 4;
  metal(s, material, b.x, b.y, b.w, b.h, 4, depressed ? 0xb7bfc1 : 0xf1f2f1, 0x707a7f);
  metal(s, material, b.x + 1, b.y + 1, b.w - 2, b.h - 4, 3,
         highlighted ? 0xf0f1ee : 0xd8dcdd, depressed ? 0x949da0 : 0xb1b9bc);
  solid(s, b.x + 4, b.y + b.h - 3, b.w - 8, 1, metalShade(material, 0x7e898e));
  drawButtonIcon(s, b, icon, enabled, material);
}

static void instrumentRim(SDL_Renderer *s, SDL_FRect b, TapeFinish material) {
  metal(s, material, b.x, b.y, b.w, b.h, 5, 0x737c80, 0xe0e4e3);
}

static void displayGlass(SDL_Renderer *s, SDL_FRect b, TapeFinish material) {
  instrumentRim(s, b, material);
  unsigned tint = material.display;
  finish(s, b.x + 1, b.y + 1, b.w - 2, b.h - 2, 4, 0x0a0b09,
         tapeMix(0x303233, tint, .12f));
  finish(s, b.x + 3, b.y + 3, b.w - 6, b.h - 6, 2,
         tapeMix(0x10100d, tint, .06f), 0x10100d);
  solid(s, b.x + 6, b.y + 4, b.w - 12, 1, tapeMix(0x212226, tint, .08f));
}

static void lightSegment(SDL_Renderer *s, SDL_FRect b, unsigned tint, BOOL on, BOOL bright) {
  if (on) {
    Clay_Color glow = deckColor(tint);
    glow.a = 52;
    deckFill(s, (SDL_FRect){b.x - 1, b.y - .75f, b.w + 2, b.h + 1.5f}, 1, glow);
  }
  unsigned fill = on ? (bright ? tint : tapeMix(0x684735, tint, .8f))
                     : tapeMix(0x151616, tint, .13f);
  deckFill(s, b, .7f, deckColor(fill));
}

void drawTapeTimer(SDL_Renderer *s, SDL_FRect b, const char *time, TapeFinish material) {
  displayGlass(s, b, material);
  static const unsigned char digits[] = {
    0x3f, 0x06, 0x5b, 0x4f, 0x66, 0x6d, 0x7d, 0x07, 0x7f, 0x6f
  };
  SDL_FRect segments[] = {
    {2, 0, 8, 2}, {10, 2, 2, 8}, {10, 11, 2, 8}, {2, 19, 8, 2},
    {0, 11, 2, 8}, {0, 2, 2, 8}, {2, 9.5f, 8, 2}
  };
  float width = 0;
  for (const char *character = time; *character; ++character) {
    width += *character == ':' ? 6 : 15;
  }
  width -= 3;
  float scale = fminf(1, (b.w - 8) / width);
  float x = b.x + (b.w - width * scale) / 2;
  float y = b.y + (b.h - 21) / 2;
  for (const char *character = time; *character; ++character) {
    if (*character == ':') {
      lightSegment(s, (SDL_FRect){x + scale, y + 5, 2 * scale, 2}, material.display, YES, YES);
      lightSegment(s, (SDL_FRect){x + scale, y + 14, 2 * scale, 2}, material.display, YES, YES);
      x += 6 * scale;
      continue;
    }
    if (*character == '-') {
      lightSegment(s, (SDL_FRect){x + 2 * scale, y + 9.5f, 8 * scale, 2}, material.display, YES, YES);
    } else if (*character >= '0' && *character <= '9') {
      unsigned char mask = digits[*character - '0'];
      for (int segment = 0; segment < 7; ++segment) {
        SDL_FRect r = segments[segment];
        r.x = x + r.x * scale;
        r.w *= scale;
        r.y += y;
        lightSegment(s, r, material.display, mask & (1 << segment), YES);
      }
    }
    x += 15 * scale;
  }
}

void drawTapeMeter(SDL_Renderer *s, SDL_FRect b, float left, float right, TapeFinish material) {
  displayGlass(s, b, material);
  enum { Segments = 14 };
  float step = (b.h - 30) / Segments;
  float width = (b.w - 20) / 2;
  int levels[] = {(int)ceilf(left * Segments), (int)ceilf(right * Segments)};
  for (int channel = 0; channel < 2; ++channel) {
    float x = b.x + 8 + channel * (width + 4);
    for (int segment = 0; segment < Segments; ++segment) {
      float y = b.y + b.h - 21 - (segment + 1) * step;
      lightSegment(s, (SDL_FRect){x, y, width, step - 3}, material.display,
                   segment < levels[channel], segment >= 10);
    }
  }
}

void drawVolumeFader(SDL_Renderer *s, SDL_FRect b, float value, BOOL active, TapeFinish material) {
  instrumentRim(s, b, material);
  unsigned tint = material.display;
  finish(s, b.x + 1, b.y + 1, b.w - 2, b.h - 2, 4, 0x101417,
         metalShade(material, 0x828d90));
  finish(s, b.x + 3, b.y + 3, b.w - 6, b.h - 6, 3, 0x15191c,
         tapeMix(0x282e30, tint, .10f));
  float center = b.x + b.w / 2;
  float knob = b.y + TapeFaderInset + (b.h - 2 * TapeFaderInset) * (1 - value);
  finish(s, center - 3, b.y + 5, 6, b.h - 10, 2, 0x090d0f, 0x42494b);
  finish(s, center - 2, b.y + 6, 4, b.h - 12, 1, 0x090c0e, 0x111618);
  SDL_FRect cap = {center - 9, knob - 4, 18, 9};
  finish(s, cap.x, cap.y + 1, cap.w, cap.h, 2, 0x0c1012, 0x181d20);
  finish(s, cap.x, cap.y, cap.w, cap.h - 1, 2,
         tapeMix(metalShade(material, 0xd6dddf), tint, active ? .6f : .32f),
         metalShade(material, 0x818a8e));
  solid(s, cap.x + 4, knob, cap.w - 8, 1, tapeMix(0x303839, tint, .77f));
}
