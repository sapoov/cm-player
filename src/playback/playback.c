#include "playback.h"
#include "miniaudio/miniaudio.h"

#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum {
  OUTPUT_CHANNELS = 2,
  RING_FRAMES = 131072,
  PREFILL_FRAMES = 32768,
  DECODE_CHUNK_FRAMES = 4096,
  SPEED_CHUNK_FRAMES = 256,
  REVERSE_CHUNK_FRAMES = 16384,
  WIND_RATE = 4,
};

typedef struct {
  size_t track_index;
  uint64_t first_frame;
  uint64_t offset;
} TrackBoundary;

typedef struct {
  ma_pcm_rb pcm;
  pthread_t worker;
  char *const *paths;
  size_t track_count;
  size_t start_index;
  uint64_t start_frame;
  bool search_backward;
  bool reverse;
  unsigned int resampler_order;
  TrackBoundary *boundaries;
  atomic_size_t boundary_count;
  atomic_uint sample_rate;
  _Atomic uint64_t consumed_frames;
  atomic_bool stopping;
  atomic_bool decoder_done;
  atomic_bool finished;
  uint64_t trailing_silence;
} DecodeQueue;

struct Playback {
  ma_device device;
  DecodeQueue *queue;
  atomic_bool paused;
  atomic_int speed;
  bool paused_before_rewind;
  _Atomic uint32_t peak;
  uint64_t drain_frames;
  float headroom_gain;
};

static void wait_for_buffer(void) {
  const struct timespec interval = {.tv_nsec = 2000000};
  nanosleep(&interval, NULL);
}

static ma_decoder_config decoder_config(const DecodeQueue *queue) {
  ma_decoder_config config = ma_decoder_config_init(
      ma_format_f32, OUTPUT_CHANNELS, atomic_load(&queue->sample_rate));
  if (queue->resampler_order)
    config.resampling.linear.lpfOrder = queue->resampler_order;
  return config;
}

static uint64_t decode_track(DecodeQueue *queue, size_t index, uint64_t written,
                             uint64_t offset) {
  const char *path = queue->paths[index];
  ma_uint32 rate = atomic_load(&queue->sample_rate);
  ma_decoder_config config = decoder_config(queue);
  ma_decoder decoder;
  ma_result result = ma_decoder_init_file(path, &config, &decoder);
  if (result != MA_SUCCESS) {
    fprintf(stderr, "%s: %s\n", path, ma_result_description(result));
    return 0;
  }

  if (offset > 0) {
    ma_uint64 length = 0;
    ma_decoder_get_length_in_pcm_frames(&decoder, &length);
    if (length > 0 && offset >= length) {
      offset = length - 1;
    }
    result = ma_decoder_seek_to_pcm_frame(&decoder, offset);
  }

  uint64_t track_frames = 0;
  while (result == MA_SUCCESS && !atomic_load(&queue->stopping)) {
    ma_uint32 capacity = DECODE_CHUNK_FRAMES;
    void *destination;
    ma_pcm_rb_acquire_write(&queue->pcm, &capacity, &destination);
    if (capacity == 0) {
      wait_for_buffer();
      continue;
    }

    ma_uint64 decoded = 0;
    result =
        ma_decoder_read_pcm_frames(&decoder, destination, capacity, &decoded);
    if (decoded == 0) {
      break;
    }
    if (track_frames == 0) {
      ma_decoder_get_data_format(&decoder, NULL, NULL, &rate, NULL, 0);
      atomic_store(&queue->sample_rate, rate);
      /* Publish the boundary before making its PCM available. */
      size_t count = atomic_load(&queue->boundary_count);
      queue->boundaries[count] = (TrackBoundary){index, written, offset};
      atomic_store(&queue->boundary_count, count + 1);
    }
    ma_pcm_rb_commit_write(&queue->pcm, (ma_uint32)decoded);
    track_frames += decoded;
  }

  ma_decoder_uninit(&decoder);
  if (result != MA_SUCCESS && result != MA_AT_END) {
    fprintf(stderr, "%s: %s\n", path, ma_result_description(result));
  } else if (track_frames == 0 && !atomic_load(&queue->stopping)) {
    fprintf(stderr, "%s: no audio frames\n", path);
  }
  return track_frames;
}

static void decode_reverse(DecodeQueue *queue) {
  ma_uint32 rate = atomic_load(&queue->sample_rate);
  ma_decoder_config config = decoder_config(queue);
  ma_decoder decoder;
  if (ma_decoder_init_file(queue->paths[queue->start_index], &config,
                           &decoder) != MA_SUCCESS) {
    return;
  }
  ma_decoder_get_data_format(&decoder, NULL, NULL, &rate, NULL, 0);
  atomic_store(&queue->sample_rate, rate);
  queue->boundaries[0] =
      (TrackBoundary){queue->start_index, 0, queue->start_frame};
  atomic_store(&queue->boundary_count, 1);

  float pcm[REVERSE_CHUNK_FRAMES * OUTPUT_CHANNELS];
  uint64_t cursor = queue->start_frame;
  while (cursor > 0 && !atomic_load(&queue->stopping)) {
    ma_uint32 frames = cursor < REVERSE_CHUNK_FRAMES ? (ma_uint32)cursor
                                                     : REVERSE_CHUNK_FRAMES;
    uint64_t first = cursor - frames;
    if (ma_decoder_seek_to_pcm_frame(&decoder, first) != MA_SUCCESS)
      break;
    ma_uint64 decoded = 0;
    ma_decoder_read_pcm_frames(&decoder, pcm, frames, &decoded);
    if (decoded != frames)
      break;

    while (frames > 0 && !atomic_load(&queue->stopping)) {
      ma_uint32 writable = frames;
      void *destination;
      ma_pcm_rb_acquire_write(&queue->pcm, &writable, &destination);
      if (writable == 0) {
        wait_for_buffer();
        continue;
      }
      float *output = destination;
      for (ma_uint32 i = 0; i < writable; ++i) {
        memcpy(output + i * OUTPUT_CHANNELS,
               pcm + (frames - 1 - i) * OUTPUT_CHANNELS,
               OUTPUT_CHANNELS * sizeof(float));
      }
      ma_pcm_rb_commit_write(&queue->pcm, writable);
      frames -= writable;
    }
    cursor = first;
  }
  ma_decoder_uninit(&decoder);
}

static void *decode_queue(void *data) {
  DecodeQueue *queue = data;
  if (queue->reverse) {
    decode_reverse(queue);
    atomic_store(&queue->decoder_done, true);
    return NULL;
  }
  uint64_t written = 0;
  size_t index = queue->start_index;
  while (index < queue->track_count && !atomic_load(&queue->stopping)) {
    uint64_t offset = index == queue->start_index ? queue->start_frame : 0;
    uint64_t frames = decode_track(queue, index, written, offset);
    if (written == 0 && frames == 0) {
      if (queue->start_frame > 0) {
        break;
      }
      if (queue->search_backward) {
        if (index == 0) {
          break;
        }
        --index;
        continue;
      }
    }
    written += frames;
    ++index;
  }
  atomic_store(&queue->decoder_done, true);
  return NULL;
}

static void queue_close(DecodeQueue *queue) {
  atomic_store(&queue->stopping, true);
  pthread_join(queue->worker, NULL);
  ma_pcm_rb_uninit(&queue->pcm);
  free(queue->boundaries);
  free(queue);
}

static DecodeQueue *queue_open(size_t count, char *const paths[], size_t index,
                               uint64_t frame, bool backward, unsigned int rate,
                               bool reverse, unsigned int resampler_order) {
  if (index >= count) {
    return NULL;
  }
  DecodeQueue *queue = calloc(1, sizeof(*queue));
  if (!queue) {
    return NULL;
  }
  queue->paths = paths;
  queue->track_count = count;
  queue->start_index = index;
  queue->start_frame = frame;
  queue->search_backward = backward;
  queue->reverse = reverse;
  queue->resampler_order = resampler_order;
  atomic_init(&queue->boundary_count, 0);
  atomic_init(&queue->sample_rate, rate);
  atomic_init(&queue->consumed_frames, 0);
  atomic_init(&queue->stopping, false);
  atomic_init(&queue->decoder_done, false);
  atomic_init(&queue->finished, false);

  queue->boundaries = calloc(count, sizeof(*queue->boundaries));
  if (!queue->boundaries ||
      ma_pcm_rb_init(ma_format_f32, OUTPUT_CHANNELS, RING_FRAMES, NULL, NULL,
                     &queue->pcm) != MA_SUCCESS) {
    free(queue->boundaries);
    free(queue);
    return NULL;
  }
  int error = pthread_create(&queue->worker, NULL, decode_queue, queue);
  if (error != 0) {
    fprintf(stderr, "Couldn't start the decoder: %s\n", strerror(error));
    ma_pcm_rb_uninit(&queue->pcm);
    free(queue->boundaries);
    free(queue);
    return NULL;
  }

  while (!atomic_load(&queue->decoder_done) &&
         ma_pcm_rb_available_read(&queue->pcm) < PREFILL_FRAMES) {
    wait_for_buffer();
  }
  if (ma_pcm_rb_available_read(&queue->pcm) == 0) {
    queue_close(queue);
    return NULL;
  }
  return queue;
}

static ma_uint32 read_audio(DecodeQueue *queue, float *samples,
                            ma_uint32 frame_count) {
  ma_uint32 copied = 0;
  while (copied < frame_count) {
    ma_uint32 available = frame_count - copied;
    void *source;
    ma_pcm_rb_acquire_read(&queue->pcm, &available, &source);
    if (available == 0) {
      break;
    }
    memcpy(samples + (size_t)copied * OUTPUT_CHANNELS, source,
           (size_t)available * OUTPUT_CHANNELS * sizeof(*samples));
    ma_pcm_rb_commit_read(&queue->pcm, available);
    copied += available;
  }
  return copied;
}

static ma_uint32 render_fast(DecodeQueue *queue, float *output, ma_uint32 count,
                             bool decoder_done, ma_uint32 *consumed) {
  ma_uint32 produced = 0;
  while (produced < count) {
    float source[SPEED_CHUNK_FRAMES * OUTPUT_CHANNELS];
    ma_uint32 remaining = count - produced;
    ma_uint32 wanted = remaining > SPEED_CHUNK_FRAMES / WIND_RATE
                           ? SPEED_CHUNK_FRAMES
                           : WIND_RATE * remaining;
    ma_uint32 available = ma_pcm_rb_available_read(&queue->pcm);
    if (available > wanted)
      available = wanted;
    if (!decoder_done)
      available -= available % WIND_RATE;
    if (!available)
      break;
    ma_uint32 frames = read_audio(queue, source, available);
    if (!frames)
      break;
    *consumed += frames;
    for (ma_uint32 i = 0; i < frames; i += WIND_RATE) {
      ma_uint32 group = frames - i < WIND_RATE ? frames - i : WIND_RATE;
      for (unsigned channel = 0; channel < OUTPUT_CHANNELS; ++channel) {
        float sum = 0;
        for (ma_uint32 j = 0; j < group; ++j) {
          sum += source[(i + j) * OUTPUT_CHANNELS + channel];
        }
        output[produced * OUTPUT_CHANNELS + channel] = sum / group;
      }
      ++produced;
    }
  }
  return produced;
}

static void render_audio(ma_device *device, void *output, const void *input,
                         ma_uint32 frame_count) {
  (void)input;
  Playback *playback = device->pUserData;
  DecodeQueue *queue = playback->queue;
  float *samples = output;
  ma_uint32 copied = 0, consumed = 0;
  bool paused = atomic_load(&playback->paused);
  PlaybackSpeed speed = atomic_load(&playback->speed);
  /* If done was observed here, there can be no later writes to the ring. */
  bool decoder_done = atomic_load(&queue->decoder_done);
  if (!paused && frame_count > 0) {
    if (queue->reverse || speed == PlaybackSpeedFast) {
      copied =
          render_fast(queue, samples, frame_count, decoder_done, &consumed);
    } else {
      copied = consumed = read_audio(queue, samples, frame_count);
    }
  }

  atomic_fetch_add(&queue->consumed_frames, consumed);
  float left = 0, right = 0;
  for (size_t i = 0; i < (size_t)copied * OUTPUT_CHANNELS;
       i += OUTPUT_CHANNELS) {
    float l = fabsf(samples[i]), r = fabsf(samples[i + 1]);
    if (l > left)
      left = l;
    if (r > right)
      right = r;
  }
  uint32_t meter = ((uint32_t)(fminf(left, 1) * 65535) << 16) |
                   (uint32_t)(fminf(right, 1) * 65535);
  atomic_store_explicit(&playback->peak, meter, memory_order_relaxed);
  ma_uint32 silence = frame_count - copied;
  memset(samples + (size_t)copied * OUTPUT_CHANNELS, 0,
         (size_t)silence * OUTPUT_CHANNELS * sizeof(*samples));
  if (!paused && !queue->reverse && decoder_done &&
      !atomic_load(&queue->finished)) {
    /* Leave time for the backend's queued audio to play before shutdown. */
    queue->trailing_silence += silence;
    if (queue->trailing_silence >= playback->drain_frames) {
      atomic_store(&queue->finished, true);
    }
  }
}

static ma_device_config output_device_config(const PlaybackOutputConfig *output,
                                             ma_device_id *device_id) {
  ma_device_config config = ma_device_config_init(ma_device_type_playback);
  config.playback.format = ma_format_f32;
  config.playback.channels = OUTPUT_CHANNELS;
  config.sampleRate = output->sample_rate;
  config.periodSizeInFrames = output->buffer_frames;
  if (output->resampler_order)
    config.resampling.linear.lpfOrder = output->resampler_order;
#ifdef MA_SUPPORT_COREAUDIO
  if (output->device_uid[0]) {
    snprintf(device_id->coreaudio, sizeof(device_id->coreaudio), "%s",
             output->device_uid);
    config.playback.pDeviceID = device_id;
  }
  config.coreaudio.allowNominalSampleRateChange =
      output->allow_hardware_rate_change;
#else
  (void)device_id;
#endif
  return config;
}

static ma_result init_output_device(const ma_device_config *config,
                                    ma_device *device) {
#ifdef MA_HAS_COREAUDIO
  const ma_backend backend = ma_backend_coreaudio;
  return ma_device_init_ex(&backend, 1, NULL, config, device);
#else
  return ma_device_init(NULL, config, device);
#endif
}

bool playback_probe_output(const PlaybackOutputConfig *output) {
  ma_device_id id = {0};
  ma_device_config config = output_device_config(output, &id);
  config.coreaudio.allowNominalSampleRateChange = false;
  ma_device device;
  if (init_output_device(&config, &device) != MA_SUCCESS)
    return false;
  ma_device_uninit(&device);
  return true;
}

static unsigned int first_track_rate(size_t count, char *const paths[],
                                     unsigned int fallback) {
  ma_decoder_config config =
      ma_decoder_config_init(ma_format_f32, OUTPUT_CHANNELS, 0);
  for (size_t index = 0; index < count; ++index) {
    ma_decoder decoder;
    if (ma_decoder_init_file(paths[index], &config, &decoder) != MA_SUCCESS)
      continue;
    ma_uint32 rate = 0;
    ma_decoder_get_data_format(&decoder, NULL, NULL, &rate, NULL, 0);
    ma_decoder_uninit(&decoder);
    if (rate)
      return rate;
  }
  return fallback;
}

static Playback *open_playback(size_t count, char *const paths[], bool paused,
                               const PlaybackOutputConfig *output,
                               const PlaybackStatus *position) {
  Playback *playback = calloc(1, sizeof(*playback));
  if (!playback) {
    return NULL;
  }
  atomic_init(&playback->paused, paused);
  atomic_init(&playback->speed, PlaybackSpeedNormal);
  atomic_init(&playback->peak, 0);
  unsigned int rate = output->sample_rate;
  uint64_t frame = 0;
  size_t track = 0;
  if (position) {
    track = position->track_index;
    if (!rate)
      rate = first_track_rate(count, paths, position->sample_rate);
    if (position->sample_rate) {
      frame = (uint64_t)((double)position->elapsed_frames * rate /
                         position->sample_rate);
    }
  }
  playback->queue = queue_open(count, paths, track, frame, false, rate, false,
                               output->resampler_order);
  if (!playback->queue) {
    fprintf(stderr, "Couldn't buffer audio from the queue\n");
    free(playback);
    return NULL;
  }

  if (position && position->finished)
    atomic_store(&playback->queue->finished, true);
  playback->headroom_gain = powf(10, -(float)output->headroom_db / 20);
  ma_device_id id = {0};
  ma_device_config config = output_device_config(output, &id);
  config.sampleRate = atomic_load(&playback->queue->sample_rate);
  config.noPreSilencedOutputBuffer = MA_TRUE;
  config.dataCallback = render_audio;
  config.pUserData = playback;

  ma_device *device = &playback->device;
  ma_result result = init_output_device(&config, device);
  if (result == MA_SUCCESS) {
    ma_device_set_master_volume(device, playback->headroom_gain);
    uint64_t backend_frames = (uint64_t)device->playback.internalPeriods *
                              device->playback.internalPeriodSizeInFrames;
    playback->drain_frames = config.sampleRate / 10;
    if (device->playback.internalSampleRate > 0) {
      playback->drain_frames += backend_frames * config.sampleRate /
                                device->playback.internalSampleRate;
    }
    result = ma_device_start(device);
    if (result != MA_SUCCESS) {
      ma_device_uninit(device);
    }
  }
  if (result != MA_SUCCESS) {
    fprintf(stderr, "Couldn't start the audio device: %s\n",
            ma_result_description(result));
    queue_close(playback->queue);
    free(playback);
    return NULL;
  }
  return playback;
}

Playback *playback_open(size_t count, char *const paths[], bool paused) {
  return open_playback(count, paths, paused, &(PlaybackOutputConfig){0}, NULL);
}

Playback *playback_open_with_output(size_t count, char *const paths[],
                                    const PlaybackOutputConfig *output,
                                    const PlaybackStatus *position) {
  return open_playback(count, paths, true, output, position);
}

PlaybackOutputInfo playback_output_info(const Playback *playback) {
  const ma_device *device = &playback->device;
  PlaybackOutputInfo info = {
      .stream_rate = device->sampleRate,
      .device_rate = device->playback.internalSampleRate,
      .buffer_frames = device->playback.internalPeriodSizeInFrames,
  };
  snprintf(info.name, sizeof(info.name), "%s", device->playback.name);
  return info;
}

PlaybackStatus playback_status(const Playback *playback) {
  const DecodeQueue *queue = playback->queue;
  uint32_t peak = atomic_load_explicit(&playback->peak, memory_order_relaxed);
  PlaybackSpeed speed = atomic_load(&playback->speed);
  PlaybackStatus status = {
      .sample_rate = atomic_load(&queue->sample_rate),
      .paused = atomic_load(&playback->paused),
      .finished = atomic_load(&queue->finished),
      .track_count = queue->track_count,
      .peak_left = (peak >> 16) / 65535.0f,
      .peak_right = (peak & 65535) / 65535.0f,
      .rate = queue->reverse               ? -WIND_RATE
              : speed == PlaybackSpeedFast ? WIND_RATE
                                           : 1.0f,
      .rewinding = queue->reverse,
  };
  uint64_t consumed = atomic_load(&queue->consumed_frames);
  size_t low = 1;
  size_t high = atomic_load(&queue->boundary_count);
  /* The initial track is visible even while paused before its first frame. */
  while (low < high) {
    size_t middle = low + (high - low) / 2;
    if (queue->boundaries[middle].first_frame < consumed) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  TrackBoundary boundary = queue->boundaries[low - 1];
  status.track_index = boundary.track_index;
  status.path = queue->paths[status.track_index];
  status.elapsed_frames =
      queue->reverse ? boundary.offset - consumed
                     : boundary.offset + consumed - boundary.first_frame;
  return status;
}

static bool replace_queue(Playback *playback, size_t index, uint64_t frame,
                          bool backward, bool reverse) {
  DecodeQueue *old = playback->queue;
  DecodeQueue *replacement =
      queue_open(old->track_count, old->paths, index, frame, backward,
                 playback->device.sampleRate, reverse, old->resampler_order);
  if (!replacement) {
    return false;
  }
  /* Stop callbacks before swapping buffers. Natural transitions never stop the
   * device. */
  if (ma_device_stop(&playback->device) != MA_SUCCESS) {
    queue_close(replacement);
    return false;
  }
  bool was_paused = atomic_load(&playback->paused);
  if (reverse) {
    playback->paused_before_rewind = was_paused;
    atomic_store(&playback->paused, false);
  } else if (old->reverse) {
    atomic_store(&playback->paused, playback->paused_before_rewind);
  }
  playback->queue = replacement;
  if (ma_device_start(&playback->device) != MA_SUCCESS) {
    playback->queue = old;
    atomic_store(&playback->paused, was_paused);
    if (ma_device_start(&playback->device) != MA_SUCCESS) {
      atomic_store(&old->finished, true);
    }
    queue_close(replacement);
    return false;
  }
  queue_close(old);
  return true;
}

bool playback_set_paused(Playback *playback, bool paused) {
  if (!paused && atomic_load(&playback->queue->finished)) {
    PlaybackStatus status = playback_status(playback);
    if (!replace_queue(playback, status.track_index, 0, false, false)) {
      return false;
    }
  }
  atomic_store(&playback->paused, paused);
  return true;
}

bool playback_skip(Playback *playback, bool forward) {
  PlaybackStatus status = playback_status(playback);
  if (forward) {
    return replace_queue(playback, status.track_index + 1, 0, false, false);
  }
  if (status.track_index == 0) {
    return false;
  }
  return replace_queue(playback, status.track_index - 1, 0, true, false);
}

bool playback_seek(Playback *playback, double seconds) {
  PlaybackStatus status = playback_status(playback);
  double frame = seconds * status.sample_rate;
  if (!(frame >= 0 && frame < 0x1p64)) {
    return false;
  }
  if (status.finished) {
    atomic_store(&playback->paused, true);
  }
  return replace_queue(playback, status.track_index, (uint64_t)frame, false,
                       false);
}

bool playback_select(Playback *playback, size_t index) {
  return replace_queue(playback, index, 0, false, false);
}

void playback_set_volume(Playback *playback, float volume) {
  ma_device_set_master_volume(&playback->device,
                              volume * playback->headroom_gain);
}

void playback_set_speed(Playback *playback, PlaybackSpeed speed) {
  atomic_store(&playback->speed, speed);
}

bool playback_set_rewinding(Playback *playback, bool rewinding) {
  PlaybackStatus status = playback_status(playback);
  if (rewinding == status.rewinding)
    return true;
  if (rewinding && (!status.elapsed_frames || status.finished))
    return false;
  if (replace_queue(playback, status.track_index, status.elapsed_frames, false,
                    rewinding)) {
    return true;
  }
  if (!rewinding)
    atomic_store(&playback->paused, true);
  return false;
}

void playback_close(Playback *playback) {
  ma_device_uninit(&playback->device);
  queue_close(playback->queue);
  free(playback);
}
