#ifndef CM_PLAYBACK_H
#define CM_PLAYBACK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct Playback Playback;

typedef enum { PlaybackSpeedNormal, PlaybackSpeedFast } PlaybackSpeed;

typedef struct {
  char device_uid[256];
  unsigned int sample_rate;
  unsigned int buffer_frames;
  unsigned int resampler_order;
  unsigned int headroom_db;
  bool allow_hardware_rate_change;
} PlaybackOutputConfig;

typedef struct {
  char name[256];
  unsigned int stream_rate;
  unsigned int device_rate;
  unsigned int buffer_frames;
} PlaybackOutputInfo;

typedef struct {
  const char *path;
  size_t track_index;
  uint64_t elapsed_frames;
  unsigned int sample_rate;
  size_t track_count;
  float peak_left;
  float peak_right;
  float rate;
  bool paused;
  bool rewinding;
  bool finished;
} PlaybackStatus;

/* Call from one control thread. Paths must remain valid until playback_close().
 */
Playback *playback_open(size_t track_count, char *const paths[], bool paused);
Playback *playback_open_with_output(size_t track_count, char *const paths[],
                                    const PlaybackOutputConfig *output,
                                    const PlaybackStatus *position);
bool playback_probe_output(const PlaybackOutputConfig *output);
PlaybackOutputInfo playback_output_info(const Playback *playback);
PlaybackStatus playback_status(const Playback *playback);
bool playback_set_paused(Playback *playback, bool paused);
bool playback_skip(Playback *playback, bool forward);
bool playback_select(Playback *playback, size_t index);
bool playback_seek(Playback *playback, double seconds);
void playback_set_volume(Playback *playback, float volume);
void playback_set_speed(Playback *playback, PlaybackSpeed speed);
bool playback_set_rewinding(Playback *playback, bool rewinding);
void playback_close(Playback *playback);

#endif
