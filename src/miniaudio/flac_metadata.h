#ifndef CM_FLAC_METADATA_H
#define CM_FLAC_METADATA_H

#include <stddef.h>

/* Returns a malloc-owned copy of the embedded picture, if present. */
void *flac_read_artwork(const char *path, size_t *size);

typedef struct {
  unsigned int disc;
  unsigned int track;
} FlacTrackNumbers;

FlacTrackNumbers flac_read_track_numbers(const char *path);

#endif
