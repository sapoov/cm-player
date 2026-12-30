#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"
#include "flac_metadata.h"

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

typedef struct {
  void *data;
  size_t size;
  bool front_cover;
} FlacArtwork;

static void read_picture(void *user_data, ma_dr_flac_metadata *metadata) {
  FlacArtwork *artwork = user_data;
  if (metadata->type != MA_DR_FLAC_METADATA_BLOCK_TYPE_PICTURE ||
      artwork->front_cover) {
    return;
  }
  bool front_cover = metadata->data.picture.type == 3;
  size_t size = metadata->data.picture.pictureDataSize;
  if (size == 0 || (artwork->data && !front_cover)) {
    return;
  }
  void *data = malloc(size);
  if (data) {
    memcpy(data, metadata->data.picture.pPictureData, size);
    free(artwork->data);
    *artwork = (FlacArtwork){data, size, front_cover};
  }
}

void *flac_read_artwork(const char *path, size_t *size) {
  FlacArtwork artwork = {0};
  ma_dr_flac *flac =
      ma_dr_flac_open_file_with_metadata(path, read_picture, &artwork, NULL);
  ma_dr_flac_close(flac);
  *size = artwork.size;
  return artwork.data;
}

static unsigned int comment_number(const char *value, size_t length) {
  unsigned int number = 0;
  for (size_t index = 0; index < length && value[index] != '/'; ++index) {
    if (value[index] < '0' || value[index] > '9' || number > 99999) {
      return 0;
    }
    number = 10 * number + (unsigned int)(value[index] - '0');
  }
  return number;
}

static void read_track_numbers(void *user_data, ma_dr_flac_metadata *metadata) {
  if (metadata->type != MA_DR_FLAC_METADATA_BLOCK_TYPE_VORBIS_COMMENT) {
    return;
  }
  FlacTrackNumbers *numbers = user_data;
  ma_dr_flac_vorbis_comment_iterator iterator;
  ma_dr_flac_init_vorbis_comment_iterator(&iterator,
      metadata->data.vorbis_comment.commentCount,
      metadata->data.vorbis_comment.pComments);

  const char *comment;
  ma_uint32 length;
  while ((comment = ma_dr_flac_next_vorbis_comment(&iterator, &length))) {
    if (length > 11 && strncasecmp(comment, "DISCNUMBER=", 11) == 0) {
      numbers->disc = comment_number(comment + 11, length - 11);
    } else if (length > 12 && strncasecmp(comment, "TRACKNUMBER=", 12) == 0) {
      numbers->track = comment_number(comment + 12, length - 12);
    }
  }
}

FlacTrackNumbers flac_read_track_numbers(const char *path) {
  FlacTrackNumbers numbers = {0};
  ma_dr_flac *flac =
      ma_dr_flac_open_file_with_metadata(path, read_track_numbers, &numbers, NULL);
  ma_dr_flac_close(flac);
  return numbers;
}
