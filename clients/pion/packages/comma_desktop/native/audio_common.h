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
 *   int  comma_audio_system_access(void)  the system's grant to record its audio: COMMA_SYSTEM_ACCESS_*
 */
#ifndef COMMA_AUDIO_COMMON_H
#define COMMA_AUDIO_COMMON_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <io.h>
#include <windows.h>
#else
#include <unistd.h>
#endif

#define COMMA_AUDIO_UNAVAILABLE (-1)
#define COMMA_AUDIO_DENIED (-2)
#define COMMA_AUDIO_FAILED (-3)

/* The system's answer for recording its audio (macOS "System Audio Recording Only"), read without asking the person:
 * UNKNOWN where it cannot be read (Linux, Windows, macOS before 14.2, a process without a bundle id), and the capture's
 * silence is left to guess it. */
#define COMMA_SYSTEM_ACCESS_UNKNOWN 0
#define COMMA_SYSTEM_ACCESS_GRANTED 1
#define COMMA_SYSTEM_ACCESS_DENIED 2
#define COMMA_SYSTEM_ACCESS_UNDECIDED 3

/* At most this many seconds wait unread in a stream's ring (the reader keeps up: 4 s at 48 kHz stereo is 1.5 MB). */
#define COMMA_AUDIO_RING_SECONDS 4

int comma_audio_open(const char *device, int rate, int channels);
int comma_audio_open_system(int rate, int channels);
int comma_audio_system_access(void);
void comma_audio_abort_open(void);
int comma_audio_open_voice(const char *device, int rate, int channels);
void comma_audio_abort_voice_open(void);
int comma_audio_read(int h, short *out, int max_frames, int timeout_ms);
int comma_audio_rate(int h);
int comma_audio_channels(int h);
void comma_audio_close(int h);
char *comma_audio_devices(long long *len);
char *comma_meeting_audio_processes(long long *len);
void comma_audio_free(void *p);

/* Speaker playback (PCM16, used by desktop voice calls: voice_call_host.pion). */
int comma_audio_out_open(const char *device, int rate, int channels);
int comma_audio_out_write(int h, const short *samples, int frames);
int64_t comma_audio_out_completed(int h);
int comma_audio_out_clear(int h);
void comma_audio_out_close(int h);
char *comma_audio_out_devices(long long *len);
int comma_audio_play_wav(const char *path);

/* Streaming WAV file writer & crash-interrupted header repair (compiled once in audio_<os>.c). */
#define COMMA_WAV_SLOTS 16
static FILE *comma_wav_slots[COMMA_WAV_SLOTS];

static FILE *comma_wav_fopen(const char *path, const char *mode) {
#ifdef _WIN32
  int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
  int mlen = MultiByteToWideChar(CP_UTF8, 0, mode, -1, NULL, 0);
  if (wlen <= 0 || mlen <= 0) return NULL;
  wchar_t *wp = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
  wchar_t *wm = (wchar_t *)malloc((size_t)mlen * sizeof(wchar_t));
  if (!wp || !wm) { free(wp); free(wm); return NULL; }
  MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, wlen);
  MultiByteToWideChar(CP_UTF8, 0, mode, -1, wm, mlen);
  FILE *f = _wfopen(wp, wm);
  free(wp);
  free(wm);
  return f;
#else
  return fopen(path, mode);
#endif
}

static void comma_wav_unlink(const char *path) {
#ifdef _WIN32
  int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
  if (wlen <= 0) return;
  wchar_t *wp = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
  if (!wp) return;
  MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, wlen);
  DeleteFileW(wp);
  free(wp);
#else
  unlink(path);
#endif
}

static void comma_wav_put32(unsigned char *p, uint32_t v) {
  p[0] = (unsigned char)(v & 0xFFu);
  p[1] = (unsigned char)((v >> 8) & 0xFFu);
  p[2] = (unsigned char)((v >> 16) & 0xFFu);
  p[3] = (unsigned char)((v >> 24) & 0xFFu);
}

static uint32_t comma_wav_get32(const unsigned char *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void comma_wav_put16(unsigned char *p, uint16_t v) {
  p[0] = (unsigned char)(v & 0xFFu);
  p[1] = (unsigned char)((v >> 8) & 0xFFu);
}

int comma_wav_open(const char *path, int sample_rate) {
  int slot = -1;
  for (int i = 1; i < COMMA_WAV_SLOTS; i++) {
    if (!comma_wav_slots[i]) { slot = i; break; }
  }
  if (slot < 0) return -1;
  FILE *f = comma_wav_fopen(path, "wb");
  if (!f) return -1;
  unsigned char hdr[44];
  memcpy(hdr, "RIFF", 4);
  comma_wav_put32(hdr + 4, 36u);
  memcpy(hdr + 8, "WAVE", 4);
  memcpy(hdr + 12, "fmt ", 4);
  comma_wav_put32(hdr + 16, 16u);
  comma_wav_put16(hdr + 20, 1u);
  comma_wav_put16(hdr + 22, 1u);
  comma_wav_put32(hdr + 24, (uint32_t)sample_rate);
  comma_wav_put32(hdr + 28, (uint32_t)(sample_rate * 2));
  comma_wav_put16(hdr + 32, 2u);
  comma_wav_put16(hdr + 34, 16u);
  memcpy(hdr + 36, "data", 4);
  comma_wav_put32(hdr + 40, 0u);
  if (fwrite(hdr, 1, 44, f) != 44) {
    fclose(f);
    comma_wav_unlink(path);
    return -1;
  }
  fflush(f);
  comma_wav_slots[slot] = f;
  return slot;
}

int comma_wav_write(int h, const unsigned char *buf, int len) {
  if (h <= 0 || h >= COMMA_WAV_SLOTS || !comma_wav_slots[h] || len < 0) return -1;
  if (len == 0) return 0;
  return fwrite(buf, 1, (size_t)len, comma_wav_slots[h]) == (size_t)len ? 0 : -1;
}

static int comma_wav_fsync(FILE *f) {
  if (fflush(f) != 0) return -1;
#ifdef _WIN32
  return _commit(_fileno(f)) == 0 ? 0 : -1;
#else
  return fsync(fileno(f)) == 0 ? 0 : -1;
#endif
}

int comma_wav_flush(int h) {
  if (h <= 0 || h >= COMMA_WAV_SLOTS || !comma_wav_slots[h]) return -1;
  return comma_wav_fsync(comma_wav_slots[h]);
}

int comma_wav_finalize(int h, long long data_bytes) {
  if (h <= 0 || h >= COMMA_WAV_SLOTS || !comma_wav_slots[h]) return -1;
  FILE *f = comma_wav_slots[h];
  comma_wav_slots[h] = NULL;
  uint64_t max_data = 0xFFFFFFFFull - 36ull;
  uint32_t d = data_bytes < 0 ? 0u : ((uint64_t)data_bytes > max_data ? (uint32_t)max_data : (uint32_t)data_bytes);
  unsigned char b4[4];
  int ok = 0;
  comma_wav_put32(b4, 36u + d);
  if (fseek(f, 4, SEEK_SET) != 0 || fwrite(b4, 1, 4, f) != 4) ok = -1;
  comma_wav_put32(b4, d);
  if (ok == 0 && (fseek(f, 40, SEEK_SET) != 0 || fwrite(b4, 1, 4, f) != 4)) ok = -1;
  if (comma_wav_fsync(f) != 0) ok = -1;
  if (fclose(f) != 0) ok = -1;
  return ok;
}

void comma_wav_discard(int h, const char *path) {
  if (h > 0 && h < COMMA_WAV_SLOTS && comma_wav_slots[h]) {
    fclose(comma_wav_slots[h]);
    comma_wav_slots[h] = NULL;
  }
  if (path && path[0]) comma_wav_unlink(path);
}

int comma_wav_repair_file(const char *path) {
  FILE *f = comma_wav_fopen(path, "r+b");
  if (!f) return 0;
#ifdef _WIN32
  if (_fseeki64(f, 0, SEEK_END) != 0) { fclose(f); return 0; }
  long long size = _ftelli64(f);
#else
  if (fseeko(f, 0, SEEK_END) != 0) { fclose(f); return 0; }
  long long size = (long long)ftello(f);
#endif
  if (size <= 44) { fclose(f); return 0; }
  if (fseek(f, 0, SEEK_SET) != 0) { fclose(f); return 0; }
  unsigned char hdr[44];
  if (fread(hdr, 1, 44, f) != 44) { fclose(f); return 0; }
  if (memcmp(hdr, "RIFF", 4) != 0 || memcmp(hdr + 8, "WAVE", 4) != 0 || memcmp(hdr + 36, "data", 4) != 0) {
    fclose(f);
    return 0;
  }
  uint64_t max_data = 0xFFFFFFFFull - 36ull;
  uint64_t actual64 = (uint64_t)(size - 44);
  uint32_t actual = actual64 > max_data ? (uint32_t)max_data : (uint32_t)actual64;
  uint32_t expected_riff = 36u + actual;
  uint32_t stored_riff = comma_wav_get32(hdr + 4);
  uint32_t stored_data = comma_wav_get32(hdr + 40);
  if (stored_data == actual && stored_riff == expected_riff) {
    fclose(f);
    return 0;
  }
  unsigned char b4[4];
  comma_wav_put32(b4, expected_riff);
  if (fseek(f, 4, SEEK_SET) != 0 || fwrite(b4, 1, 4, f) != 4) { fclose(f); return 0; }
  comma_wav_put32(b4, actual);
  if (fseek(f, 40, SEEK_SET) != 0 || fwrite(b4, 1, 4, f) != 4) { fclose(f); return 0; }
  comma_wav_fsync(f);
  fclose(f);
  return 1;
}

int comma_wav_inspect_file(const char *path, long long *out_size, long long *out_riff, long long *out_data) {
  FILE *f = comma_wav_fopen(path, "rb");
  if (!f) return -1;
#ifdef _WIN32
  if (_fseeki64(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
  long long size = _ftelli64(f);
#else
  if (fseeko(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
  long long size = (long long)ftello(f);
#endif
  if (size < 44 || fseek(f, 0, SEEK_SET) != 0) { fclose(f); return -1; }
  unsigned char hdr[44];
  if (fread(hdr, 1, 44, f) != 44) { fclose(f); return -1; }
  fclose(f);
  if (out_size) *out_size = size;
  if (out_riff) *out_riff = (long long)comma_wav_get32(hdr + 4);
  if (out_data) *out_data = (long long)comma_wav_get32(hdr + 40);
  return 0;
}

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
