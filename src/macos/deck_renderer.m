#import "tape_scene.h"
#import <CoreText/CoreText.h>
#include <math.h>

DeckPalette deckPalette(BOOL monochrome) {
  return monochrome
      ? (DeckPalette){0x0d0d0d, 0x181818, 0x353535, 0x292929,
                      0xffffff, 0xf4f4f4, 0xa0a0a0, 0x6e6e6e}
      : (DeckPalette){0x181c1e, 0x222729, 0x3e4648, 0x373e40,
                      0xe65b4d, 0xe5e6e2, 0xaeb5b4, 0x777f81};
}

NSString *deckString(Clay_StringSlice text) {
  return [[NSString alloc] initWithBytes:text.chars length:(NSUInteger)text.length
                                encoding:NSUTF8StringEncoding] ?: @"";
}

NSFont *deckFont(DeckFont style, float size) {
  if (style == DeckMono) {
    return [NSFont fontWithName:@"Monaco" size:size]
        ?: [NSFont monospacedSystemFontOfSize:size weight:NSFontWeightRegular];
  }
  NSString *name = style == DeckTitle ? @"LucidaGrande-Bold" : @"LucidaGrande";
  return [NSFont fontWithName:name size:size]
      ?: [NSFont systemFontOfSize:size weight:style == DeckTitle
          ? NSFontWeightSemibold : NSFontWeightRegular];
}

Clay_Color deckColor(unsigned rgb) {
  return (Clay_Color){(rgb >> 16) & 255, (rgb >> 8) & 255, rgb & 255, 255};
}

static SDL_Color interpolateColor(Clay_Color top, Clay_Color bottom, float t) {
  return (SDL_Color){top.r + (bottom.r - top.r) * t, top.g + (bottom.g - top.g) * t,
                     top.b + (bottom.b - top.b) * t, top.a + (bottom.a - top.a) * t};
}

enum { CornerSteps = 12, MaxOutlinePoints = 4 * (CornerSteps + 1) };

static void drawPath(SDL_Renderer *renderer, const SDL_Vertex *outline,
                     const SDL_FPoint *normals, int count, float insetLimit) {
  float scaleX = 1, scaleY = 1;
  SDL_RenderGetScale(renderer, &scaleX, &scaleY);
  // Blend from full to zero coverage across one physical pixel at the boundary.
  float insetX = fminf(.5f / scaleX, insetLimit);
  float insetY = fminf(.5f / scaleY, insetLimit);
  SDL_Vertex vertices[2 * MaxOutlinePoints];
  int indices[9 * MaxOutlinePoints];
  int used = 0;

  for (int i = 0; i < count; ++i) {
    SDL_FPoint offset = {normals[i].x * insetX, normals[i].y * insetY};
    vertices[i] = outline[i];
    vertices[i].position.x -= offset.x;
    vertices[i].position.y -= offset.y;
    vertices[count + i] = outline[i];
    vertices[count + i].position.x += offset.x;
    vertices[count + i].position.y += offset.y;
    vertices[count + i].color.a = 0;

    if (i > 0 && i < count - 1) {
      indices[used++] = 0;
      indices[used++] = i;
      indices[used++] = i + 1;
    }
    int next = (i + 1) % count;
    indices[used++] = i;
    indices[used++] = count + i;
    indices[used++] = count + next;
    indices[used++] = i;
    indices[used++] = count + next;
    indices[used++] = next;
  }
  SDL_RenderGeometry(renderer, NULL, vertices, 2 * count, indices, used);
}

static float outlineNormals(const SDL_FPoint *points, SDL_FPoint *normals, int count) {
  SDL_FPoint edges[MaxOutlinePoints];
  SDL_FPoint center = {0, 0};
  float area = 0;
  if (count < 3 || count > MaxOutlinePoints) return 0;
  for (int i = 0; i < count; ++i) {
    SDL_FPoint a = points[i], b = points[(i + 1) % count];
    float dx = b.x - a.x, dy = b.y - a.y;
    float length = hypotf(dx, dy);
    if (length == 0) return 0;
    edges[i] = (SDL_FPoint){dy / length, -dx / length};
    area += a.x * b.y - b.x * a.y;
    center.x += a.x / count;
    center.y += a.y / count;
  }
  if (area == 0) return 0;
  float direction = area > 0 ? 1 : -1;
  float insetLimit = INFINITY;
  for (int i = 0; i < count; ++i) {
    SDL_FPoint edge = edges[i], previous = edges[(i + count - 1) % count];
    // Miter the two edge normals so the fringe has constant width along straight sides.
    float miter = direction / fmaxf(.001f, 1 + edge.x * previous.x + edge.y * previous.y);
    normals[i] = (SDL_FPoint){(edge.x + previous.x) * miter, (edge.y + previous.y) * miter};
    float distance = fabsf((center.x - points[i].x) * edge.x + (center.y - points[i].y) * edge.y);
    insetLimit = fminf(insetLimit, distance);
  }
  return insetLimit * .95f;
}

void deckPolygon(SDL_Renderer *renderer, const SDL_FPoint *points, int count, SDL_Color color) {
  SDL_Vertex outline[MaxOutlinePoints];
  SDL_FPoint normals[MaxOutlinePoints];
  float limit = outlineNormals(points, normals, count);
  if (limit <= 0) return;
  for (int i = 0; i < count; ++i) {
    outline[i] = (SDL_Vertex){.position = points[i], .color = color};
  }
  drawPath(renderer, outline, normals, count, limit);
}

void deckFrame(SDL_Renderer *renderer, const SDL_FPoint *outer, const SDL_FPoint *inner,
               int count, Clay_Color top, Clay_Color bottom) {
  SDL_FPoint outerNormals[MaxOutlinePoints], innerNormals[MaxOutlinePoints];
  float limit = fminf(outlineNormals(outer, outerNormals, count),
                      outlineNormals(inner, innerNormals, count));
  if (limit <= 0) return;
  float scaleX = 1, scaleY = 1;
  SDL_RenderGetScale(renderer, &scaleX, &scaleY);
  float dx = fminf(.5f / scaleX, limit), dy = fminf(.5f / scaleY, limit);
  float minY = outer[0].y, maxY = outer[0].y;
  for (int i = 1; i < count; ++i) {
    minY = fminf(minY, outer[i].y);
    maxY = fmaxf(maxY, outer[i].y);
  }

  // Build a single ring with coverage fading at both the silhouette and the glass opening.
  SDL_Vertex vertices[4 * MaxOutlinePoints];
  for (int i = 0; i < count; ++i) {
    SDL_Color face = interpolateColor(top, bottom, (outer[i].y - minY) / (maxY - minY));
    SDL_Color bevel = {face.r * .76f, face.g * .76f, face.b * .76f, face.a};
    SDL_Color clearFace = face, clearBevel = bevel;
    clearFace.a = clearBevel.a = 0;
    SDL_FPoint a = outer[i], b = inner[i], n = outerNormals[i], m = innerNormals[i];
    vertices[i] = (SDL_Vertex){{a.x + n.x * dx, a.y + n.y * dy}, clearFace, {0, 0}};
    vertices[count + i] = (SDL_Vertex){{a.x - n.x * dx, a.y - n.y * dy}, face, {0, 0}};
    vertices[2 * count + i] = (SDL_Vertex){{b.x + m.x * dx, b.y + m.y * dy}, bevel, {0, 0}};
    vertices[3 * count + i] = (SDL_Vertex){{b.x - m.x * dx, b.y - m.y * dy}, clearBevel, {0, 0}};
  }

  int indices[18 * MaxOutlinePoints];
  int used = 0;
  for (int layer = 0; layer < 3; ++layer) {
    for (int i = 0; i < count; ++i) {
      int start = layer * count;
      int a = start + i, b = start + (i + 1) % count;
      indices[used++] = a;
      indices[used++] = b;
      indices[used++] = b + count;
      indices[used++] = a;
      indices[used++] = b + count;
      indices[used++] = a + count;
    }
  }
  SDL_RenderGeometry(renderer, NULL, vertices, 4 * count, indices, used);
}

void deckGradient(SDL_Renderer *renderer, SDL_FRect rect, float radius,
                  Clay_Color top, Clay_Color bottom) {
  if (rect.w <= 0 || rect.h <= 0) {
    return;
  }
  if (radius <= 0 && top.r == bottom.r && top.g == bottom.g &&
      top.b == bottom.b && top.a == bottom.a) {
    SDL_SetRenderDrawColor(renderer, top.r, top.g, top.b, top.a);
    SDL_RenderFillRectF(renderer, &rect);
    return;
  }
  radius = fminf(fmaxf(radius, 0), fminf(rect.w, rect.h) / 2);
  SDL_Vertex outline[MaxOutlinePoints];
  SDL_FPoint normals[MaxOutlinePoints];
  float centerX[] = {rect.x + rect.w - radius, rect.x + rect.w - radius,
                     rect.x + radius, rect.x + radius};
  float centerY[] = {rect.y + radius, rect.y + rect.h - radius,
                     rect.y + rect.h - radius, rect.y + radius};
  int steps = radius > 0 ? CornerSteps : 0;
  int count = 0;
  for (int corner = 0; corner < 4; ++corner) {
    for (int step = 0; step <= steps; ++step) {
      float angle = (corner - 1 + (float)step / CornerSteps) * M_PI_2;
      SDL_FPoint normal = steps ? (SDL_FPoint){cosf(angle), sinf(angle)}
          : (SDL_FPoint){corner < 2 ? 1 : -1, corner == 1 || corner == 2 ? 1 : -1};
      SDL_FPoint point = {centerX[corner] + radius * normal.x, centerY[corner] + radius * normal.y};
      float shade = fminf(1, fmaxf(0, (point.y - rect.y) / rect.h));
      outline[count] = (SDL_Vertex){point, interpolateColor(top, bottom, shade), {0, 0}};
      normals[count++] = normal;
    }
  }
  float insetLimit = radius > 0 ? radius : .49f * fminf(rect.w, rect.h);
  drawPath(renderer, outline, normals, count, insetLimit);
}

void deckFill(SDL_Renderer *renderer, SDL_FRect rect, float radius, Clay_Color color) {
  deckGradient(renderer, rect, radius, color, color);
}

static unsigned artworkTint(const unsigned char *pixels, int side) {
  double sum[3] = {0}, total = 0;
  for (int y = 4; y < side; y += 8) {
    for (int x = 4; x < side; x += 8) {
      const unsigned char *rgb = pixels + 4 * (y * side + x);
      int high = MAX(rgb[0], MAX(rgb[1], rgb[2]));
      int low = MIN(rgb[0], MIN(rgb[1], rgb[2]));
      if (high < 18) continue;
      double chroma = (high - low) / 255.0;
      double weight = .1 + 3 * chroma * chroma;
      for (int channel = 0; channel < 3; ++channel) {
        sum[channel] += rgb[channel] * weight;
      }
      total += weight;
    }
  }
  if (total == 0) return 0xa99170;
  return ((unsigned)(sum[0] / total) << 16) | ((unsigned)(sum[1] / total) << 8)
      | (unsigned)(sum[2] / total);
}

@interface DeckTexture : NSObject
@property (nonatomic) SDL_Texture *texture;
@property (nonatomic) SDL_FPoint size;
@end
@implementation DeckTexture
- (void)dealloc {
  if (_texture) {
    SDL_DestroyTexture(_texture);
  }
}
@end

@implementation DeckRenderer {
  SDL_Renderer *_renderer;
  SDL_FPoint _pixelScale;
  NSCache<NSArray *, DeckTexture *> *_text;
  NSCache<NSImage *, DeckTexture *> *_thumbnails;
  NSImage *_coverSource;
  SDL_Texture *_coverTexture;
  unsigned _tapeTint;
}

- (instancetype)initWithRenderer:(SDL_Renderer *)renderer {
  if ((self = [super init])) {
    _renderer = renderer;
    _text = [[NSCache alloc] init];
    _text.countLimit = 256;
    _thumbnails = [[NSCache alloc] init];
    _thumbnails.countLimit = 48;
    _pixelScale = (SDL_FPoint){1, 1};
  }
  return self;
}

- (void)dealloc {
  if (_coverTexture) SDL_DestroyTexture(_coverTexture);
}

- (void)beginFrame {
  SDL_FPoint scale = {1, 1};
  SDL_RenderGetScale(_renderer, &scale.x, &scale.y);
  if (scale.x <= 0 || scale.y <= 0) return;
  if (scale.x != _pixelScale.x || scale.y != _pixelScale.y) {
    [_text removeAllObjects];
    _pixelScale = scale;
  }
}

- (DeckTexture *)makeText:(NSString *)text font:(NSFont *)font width:(float)available {
  NSDictionary *attributes = @{NSFontAttributeName: font, NSForegroundColorAttributeName: NSColor.whiteColor};
  NSAttributedString *label = [[NSAttributedString alloc] initWithString:text attributes:attributes];
  CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)label);
  if (CTLineGetTypographicBounds(line, NULL, NULL, NULL) > available) {
    NSAttributedString *ellipsis = [[NSAttributedString alloc] initWithString:@"…" attributes:attributes];
    CTLineRef token = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)ellipsis);
    CTLineRef shortened = CTLineCreateTruncatedLine(line, available, kCTLineTruncationEnd, token);
    CFRelease(line);
    CFRelease(token);
    line = shortened;
  }
  if (!line) {
    return nil;
  }

  CGFloat ascent, descent, leading;
  double advance = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
  int padding = (int)ceilf(_pixelScale.x);
  int baseline = (int)ceil((descent + 1) * _pixelScale.y);
  int width = padding + (int)ceil((advance + 1) * _pixelScale.x);
  int height = baseline + (int)ceil((ascent + leading + 1) * _pixelScale.y);
  CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
  CGContextRef image = CGBitmapContextCreate(NULL, width, height, 8, width * 4, space,
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(space);
  if (!image) {
    CFRelease(line);
    return nil;
  }
  CGContextScaleCTM(image, _pixelScale.x, _pixelScale.y);
  CGContextSetTextPosition(image, padding / _pixelScale.x, baseline / _pixelScale.y);
  CTLineDraw(line, image);
  CFRelease(line);

  unsigned char *pixels = CGBitmapContextGetData(image);
  for (int i = 0; i < width * height; ++i) {
    memset(pixels + 4 * i, 255, 3);
  }
  SDL_Texture *texture = SDL_CreateTexture(_renderer, SDL_PIXELFORMAT_RGBA32,
                                          SDL_TEXTUREACCESS_STATIC, width, height);
  if (texture) {
    SDL_UpdateTexture(texture, NULL, pixels, width * 4);
    SDL_SetTextureBlendMode(texture, SDL_BLENDMODE_BLEND);
    SDL_SetTextureScaleMode(texture, SDL_ScaleModeNearest);
  }
  CGContextRelease(image);
  if (!texture) {
    return nil;
  }
  DeckTexture *result = [[DeckTexture alloc] init];
  result.texture = texture;
  result.size = (SDL_FPoint){width / _pixelScale.x, height / _pixelScale.y};
  return result;
}

- (void)drawText:(NSString *)text x:(float)x y:(float)y width:(float)width
            font:(DeckFont)font size:(float)size color:(Clay_Color)color {
  if (text.length == 0 || width < 4) {
    return;
  }
  NSArray *key = @[text, @(font), @(size), @((int)width)];
  DeckTexture *label = [_text objectForKey:key];
  if (!label) {
    label = [self makeText:text font:deckFont(font, size) width:floorf(width)];
    if (!label) {
      return;
    }
    [_text setObject:label forKey:key];
  }
  SDL_SetTextureColorMod(label.texture, color.r, color.g, color.b);
  SDL_SetTextureAlphaMod(label.texture, color.a);
  // Copy the glyph bitmap one-to-one at a whole-pixel origin, including at fractional window scales.
  float left = (roundf(x * _pixelScale.x) - ceilf(_pixelScale.x)) / _pixelScale.x;
  float top = roundf(y * _pixelScale.y) / _pixelScale.y;
  SDL_FRect target = {left, top, label.size.x, label.size.y};
  SDL_RenderCopyF(_renderer, label.texture, NULL, &target);
}

- (void)setTapeArtwork:(NSImage *)cover {
  if (_coverSource != cover) {
    [self loadCover:cover];
  }
}

- (void)drawCassette:(SDL_FRect)r title:(NSString *)title detail:(NSString *)detail
              turns:(float)turns progress:(float)progress loaded:(BOOL)loaded door:(float)door
             finish:(TapeFinish)finish {
  SDL_FRect label = drawTapeScene(_renderer, r, _tapeTint ?: finish.tape,
                                 turns, progress, loaded, finish);
  if (loaded) {
    float width = label.w;
    if (_coverTexture) {
      SDL_FRect art = {label.x + label.w - 31, label.y, 31, 31};
      SDL_RenderCopyF(_renderer, _coverTexture, NULL, &art);
      width -= 42;
    }
    [self drawText:title x:label.x y:label.y + (detail.length ? -1 : 6) width:width
              font:DeckTitle size:14 color:deckColor(0x17201e)];
    [self drawText:detail x:label.x y:label.y + 15 width:width
              font:DeckLabel size:10 color:deckColor(0x333b36)];
  }
  drawTapeDoor(_renderer, r, door, finish);
}

static SDL_Texture *makeCoverTexture(SDL_Renderer *renderer, NSImage *cover, int size, unsigned *tint) {
  CGImageRef image = [cover CGImageForProposedRect:NULL context:nil hints:nil];
  if (!image) return NULL;

  int stride = size * 4;
  CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
  CGContextRef bitmap = CGBitmapContextCreate(NULL, size, size, 8, stride, space,
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(space);
  if (!bitmap) return NULL;

  CGContextSetRGBFillColor(bitmap, 0, 0, 0, 1);
  CGContextFillRect(bitmap, CGRectMake(0, 0, size, size));
  size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
  CGFloat scale = size / (CGFloat)MAX(width, height);
  CGRect target = CGRectMake((size - width * scale) / 2, (size - height * scale) / 2,
                             width * scale, height * scale);
  CGContextSetInterpolationQuality(bitmap, kCGInterpolationHigh);
  CGContextDrawImage(bitmap, target, image);
  if (tint) *tint = artworkTint(CGBitmapContextGetData(bitmap), size);
  SDL_Texture *texture = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_RGBA32,
                                           SDL_TEXTUREACCESS_STATIC, size, size);
  if (texture) SDL_UpdateTexture(texture, NULL, CGBitmapContextGetData(bitmap), stride);
  CGContextRelease(bitmap);
  return texture;
}

- (void)loadCover:(NSImage *)cover {
  if (_coverTexture) SDL_DestroyTexture(_coverTexture);
  _coverSource = cover;
  _tapeTint = 0;
  _coverTexture = makeCoverTexture(_renderer, cover, 512, &_tapeTint);
}

- (void)drawCoverPlaceholder:(SDL_FRect)rect {
  deckFill(_renderer, rect, 0, deckColor(0x353535));
  deckFill(_renderer, (SDL_FRect){rect.x + 1, rect.y + 1, rect.w - 2, rect.h - 2},
           0, deckColor(0x101010));
  [self drawText:@"♪" x:rect.x + rect.w / 2 - 9 y:rect.y + rect.h / 2 - 19
           width:30 font:DeckLabel size:29 color:deckColor(0xa0a0a0)];
}

- (void)drawThumbnail:(NSImage *)image inRect:(SDL_FRect)rect {
  DeckTexture *thumbnail = image ? [_thumbnails objectForKey:image] : nil;
  if (image && !thumbnail) {
    thumbnail = [[DeckTexture alloc] init];
    thumbnail.texture = makeCoverTexture(_renderer, image, 384, NULL);
    if (thumbnail.texture) [_thumbnails setObject:thumbnail forKey:image];
  }
  if (thumbnail.texture) SDL_RenderCopyF(_renderer, thumbnail.texture, NULL, &rect);
  else [self drawCoverPlaceholder:rect];
}

- (void)drawCover:(NSImage *)cover inRect:(SDL_FRect)rect {
  [self setTapeArtwork:cover];
  if (_coverTexture) {
    SDL_RenderCopyF(_renderer, _coverTexture, NULL, &rect);
    return;
  }
  [self drawCoverPlaceholder:rect];
}
@end
