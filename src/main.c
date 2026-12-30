#include "playback/playback.h"

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static volatile sig_atomic_t interrupted;

static void handle_interrupt(int signum) {
  (void)signum;
  interrupted = 1;
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "Usage: %s music-file [music-file ...]\n", argv[0]);
    return EXIT_FAILURE;
  }

  signal(SIGINT, handle_interrupt);
  Playback *playback = playback_open((size_t)(argc - 1), argv + 1, false);
  if (!playback) {
    return EXIT_FAILURE;
  }

  size_t current_track = SIZE_MAX;
  const struct timespec interval = {.tv_nsec = 20000000};
  while (!interrupted) {
    PlaybackStatus status = playback_status(playback);
    if (status.path && status.track_index != current_track) {
      current_track = status.track_index;
      printf("Playing %s\n", status.path);
      fflush(stdout);
    }
    if (status.finished) {
      break;
    }
    nanosleep(&interval, NULL);
  }
  playback_close(playback);
  return interrupted ? 130 : EXIT_SUCCESS;
}
