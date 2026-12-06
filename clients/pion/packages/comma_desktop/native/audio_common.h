/* The microphone for Comma's desktop app (audio_host.pion): 16-bit PCM read from the system's own capture API, no
 * library of ours. One file per system builds it (audio_mac.c: AudioQueue; audio_linux.c: PulseAudio's simple API
 * loaded at run time, PipeWire's pulse server included; audio_win.c: WinMM's waveIn). Each gives the same calls:
 *
 *   int  comma_audio_open(const char *device, int rate, int channels)   a handle > 0, or COMMA_AUDIO_* < 0
 *   int  comma_audio_read(int h, short *out, int max_frames, int timeout_ms)  frames read (0: none yet), < 0 failed
 *   int  comma_audio_rate(int h), comma_audio_channels(int h)            what the device gives
 *   void comma_audio_close(int h)
 *   char *comma_audio_devices(long long *len)  the input devices' names, one a line (malloc'ed; comma_audio_free)
 *   void comma_audio_free(void *p)
 */
#ifndef COMMA_AUDIO_COMMON_H
#define COMMA_AUDIO_COMMON_H

#include <stdlib.h>
#include <string.h>

#define COMMA_AUDIO_UNAVAILABLE (-1)
#define COMMA_AUDIO_DENIED (-2)
#define COMMA_AUDIO_FAILED (-3)

/* At most this many seconds wait unread in a stream's ring (the reader keeps up: 4 s at 48 kHz stereo is 1.5 MB). */
#define COMMA_AUDIO_RING_SECONDS 4

int comma_audio_open(const char *device, int rate, int channels);
int comma_audio_read(int h, short *out, int max_frames, int timeout_ms);
int comma_audio_rate(int h);
int comma_audio_channels(int h);
void comma_audio_close(int h);
char *comma_audio_devices(long long *len);
void comma_audio_free(void *p);

static inline char *comma_audio_dup(const char *s, long long *len) {
  size_t n = strlen(s);
  char *out = (char *)malloc(n + 1);
  if (!out) {
    *len = -1;
    return NULL;
  }
  memcpy(out, s, n + 1);
  *len = (long long)n;
  return out;
}

#endif
