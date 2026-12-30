/* Exercise the real device callback without opening an audio device. */
#undef NDEBUG
#include "playback/playback.c"

#include <assert.h>
#include <limits.h>
#include <unistd.h>

enum {
  FIRST_TRACK_FRAMES = 31,
  PAUSE_AT_FRAME = 29,
  TOTAL_FRAMES = 270011,
  CALLBACK_FRAMES = 257,
};

static int16_t sample_at(uint64_t frame, unsigned channel) {
  int16_t sample = (int16_t)((int)(frame % 30001) - 15000);
  return channel ? -sample / 2 : sample;
}

static void write_track(const char *path, uint64_t start, uint64_t end) {
  ma_encoder encoder;
  ma_encoder_config config =
      ma_encoder_config_init(ma_encoding_format_wav, ma_format_s16, OUTPUT_CHANNELS, 44100);
  assert(ma_encoder_init_file(path, &config, &encoder) == MA_SUCCESS);
  while (start < end) {
    int16_t samples[CALLBACK_FRAMES * OUTPUT_CHANNELS];
    ma_uint64 frames = end - start < CALLBACK_FRAMES ? end - start : CALLBACK_FRAMES;
    for (ma_uint64 i = 0; i < frames; ++i) {
      for (unsigned channel = 0; channel < OUTPUT_CHANNELS; ++channel) {
        samples[i * OUTPUT_CHANNELS + channel] = sample_at(start + i, channel);
      }
    }
    ma_uint64 written = 0;
    assert(ma_encoder_write_pcm_frames(&encoder, samples, frames, &written) == MA_SUCCESS);
    assert(written == frames);
    start += written;
  }
  ma_encoder_uninit(&encoder);
}

static void render_and_check(ma_device *device, uint64_t first,
                             ma_uint32 frames, ma_uint32 music_frames) {
  float output[CALLBACK_FRAMES * OUTPUT_CHANNELS];
  float peaks[OUTPUT_CHANNELS] = {0};
  render_audio(device, output, NULL, frames);
  for (ma_uint32 i = 0; i < frames; ++i) {
    for (unsigned channel = 0; channel < OUTPUT_CHANNELS; ++channel) {
      float expected = i < music_frames ? sample_at(first + i, channel) / 32768.0f : 0;
      assert(output[i * OUTPUT_CHANNELS + channel] == expected);
      peaks[channel] = fmaxf(peaks[channel], fabsf(expected));
    }
  }
  PlaybackStatus status = playback_status(device->pUserData);
  assert(fabsf(status.peak_left - peaks[0]) <= 1.0f / 65535);
  assert(fabsf(status.peak_right - peaks[1]) <= 1.0f / 65535);
}

static float average_sample(uint64_t first, ma_uint32 count, unsigned channel) {
  float sum = 0;
  for (ma_uint32 i = 0; i < count; ++i) sum += sample_at(first + i, channel);
  return sum / (count * 32768.0f);
}

static void check_speed_changes(char *paths[]) {
  Playback playback = {.drain_frames = CALLBACK_FRAMES};
  playback.queue = queue_open(2, paths, 0, 0, false, 0, false, 0);
  assert(playback.queue);
  ma_device device = {.pUserData = &playback};
  float output[CALLBACK_FRAMES * OUTPUT_CHANNELS];

  render_and_check(&device, 0, 4, 4);
  playback_set_speed(&playback, PlaybackSpeedFast);
  render_audio(&device, output, NULL, 8);
  PlaybackStatus status = playback_status(&playback);
  assert(status.rate == 4.0f && status.track_index == 1 && status.elapsed_frames == 5);
  for (unsigned i = 0; i < 8; ++i) {
    for (unsigned channel = 0; channel < OUTPUT_CHANNELS; ++channel) {
      assert(output[i * OUTPUT_CHANNELS + channel] == average_sample(4 + 4 * i, 4, channel));
    }
  }
  playback_set_speed(&playback, PlaybackSpeedNormal);
  render_and_check(&device, 36, 1, 1);
  assert(playback_status(&playback).rate == 1.0f);
  queue_close(playback.queue);

  playback.queue = queue_open(1, paths, 0, 0, false, 0, false, 0);
  assert(playback.queue);
  playback_set_speed(&playback, PlaybackSpeedFast);
  render_audio(&device, output, NULL, CALLBACK_FRAMES);
  assert(playback_status(&playback).elapsed_frames == FIRST_TRACK_FRAMES);
  for (unsigned channel = 0; channel < OUTPUT_CHANNELS; ++channel) {
    assert(output[7 * OUTPUT_CHANNELS + channel] == average_sample(28, 3, channel));
    assert(output[8 * OUTPUT_CHANNELS + channel] == 0);
  }
  render_and_check(&device, 0, CALLBACK_FRAMES, 0);
  assert(playback_status(&playback).finished);
  queue_close(playback.queue);
  puts("Verified 4× fast-forward across a track boundary and return to normal speed.");
}

static void check_reverse(char *paths[]) {
  Playback playback = {.drain_frames = CALLBACK_FRAMES};
  ma_device device = {.pUserData = &playback};
  float output[CALLBACK_FRAMES * OUTPUT_CHANNELS];
  const uint64_t start = REVERSE_CHUNK_FRAMES + 103;
  playback.queue = queue_open(2, paths, 1, start, false, 44100, true, 0);
  assert(playback.queue);
  uint64_t cursor = start;
  while (cursor) {
    ma_uint32 frames = (cursor + 3) / 4 < CALLBACK_FRAMES
        ? (ma_uint32)((cursor + 3) / 4) : CALLBACK_FRAMES;
    while (ma_pcm_rb_available_read(&playback.queue->pcm) < frames * 4 &&
           !atomic_load(&playback.queue->decoder_done)) {
      wait_for_buffer();
    }
    render_audio(&device, output, NULL, frames);
    for (ma_uint32 i = 0; i < frames; ++i) {
      ma_uint32 group = cursor < 4 ? (ma_uint32)cursor : 4;
      cursor -= group;
      for (unsigned channel = 0; channel < OUTPUT_CHANNELS; ++channel) {
        assert(output[i * OUTPUT_CHANNELS + channel] ==
               average_sample(FIRST_TRACK_FRAMES + cursor, group, channel));
      }
    }
    PlaybackStatus status = playback_status(&playback);
    assert(status.rewinding && !status.finished && status.rate == -4.0f);
    assert(status.track_index == 1 && status.elapsed_frames == cursor);
  }
  render_and_check(&device, 0, CALLBACK_FRAMES, 0);
  assert(!playback_status(&playback).finished);
  queue_close(playback.queue);
  puts("Verified audible 4× rewind across decode blocks to the start of the track.");
}

int main(int argc, char **argv) {
  assert(argc == 2);
  alarm(15);

  char first[PATH_MAX], second[PATH_MAX];
  assert(snprintf(first, sizeof(first), "%s/first.wav", argv[1]) < (int)sizeof(first));
  assert(snprintf(second, sizeof(second), "%s/second.wav", argv[1]) < (int)sizeof(second));
  write_track(first, 0, FIRST_TRACK_FRAMES);
  write_track(second, FIRST_TRACK_FRAMES, TOTAL_FRAMES);

  char *paths[] = {first, second};
  Playback playback = {.drain_frames = CALLBACK_FRAMES};
  playback.queue = queue_open(2, paths, 0, 0, false, 0, false, 0);
  assert(playback.queue);
  ma_device device = {.pUserData = &playback};

  render_and_check(&device, 0, PAUSE_AT_FRAME, PAUSE_AT_FRAME);
  assert(playback_set_paused(&playback, true));
  render_and_check(&device, PAUSE_AT_FRAME, CALLBACK_FRAMES, 0);
  PlaybackStatus paused = playback_status(&playback);
  assert(paused.paused && paused.track_index == 0 && paused.elapsed_frames == PAUSE_AT_FRAME);
  assert(playback_set_paused(&playback, false));

  uint64_t consumed = PAUSE_AT_FRAME;
  while (!playback_status(&playback).finished) {
    /* The offline reader runs faster than a real device. */
    while (ma_pcm_rb_available_read(&playback.queue->pcm) < CALLBACK_FRAMES &&
           !atomic_load(&playback.queue->decoder_done)) {
      wait_for_buffer();
    }
    uint64_t remaining = TOTAL_FRAMES - consumed;
    ma_uint32 expected = remaining < CALLBACK_FRAMES ? (ma_uint32)remaining : CALLBACK_FRAMES;
    render_and_check(&device, consumed, CALLBACK_FRAMES, expected);
    consumed += expected;
    PlaybackStatus status = playback_status(&playback);
    assert(status.sample_rate == 44100 && status.track_index == 1);
    assert(status.elapsed_frames == consumed - FIRST_TRACK_FRAMES);
  }
  assert(consumed == TOTAL_FRAMES);
  queue_close(playback.queue);
  printf("Verified %llu gapless stereo frames with a pause before the track boundary.\n",
         (unsigned long long)consumed);
  check_speed_changes(paths);
  check_reverse(paths);
}
