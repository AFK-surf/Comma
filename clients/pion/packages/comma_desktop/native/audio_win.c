/* Windows: WinMM's waveIn (winmm.dll, the system's own), its buffers polled for WHDR_DONE and queued again. Windows'
 * privacy settings that deny the microphone make waveInOpen fail: said as denied. */
#define _CRT_SECURE_NO_WARNINGS
#include "audio_common.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>

#define COMMA_AUDIO_MAX 8
#define COMMA_AUDIO_BUFFERS 4

typedef struct {
  HWAVEIN in;
  WAVEHDR hdr[COMMA_AUDIO_BUFFERS];
  short *data[COMMA_AUDIO_BUFFERS];
  int next; /* the buffer read next */
  int offset; /* samples of it already read */
  int rate;
  int channels;
  int used;
} comma_stream;

static comma_stream streams[COMMA_AUDIO_MAX + 1];

/* (the device whose name is `name`, by its index; WAVE_MAPPER, the system's default, where none is) */
static UINT device_id(const char *name) {
  if (!name || !name[0] || strcmp(name, "default") == 0) return WAVE_MAPPER;
  UINT n = waveInGetNumDevs();
  for (UINT i = 0; i < n; i++) {
    WAVEINCAPSW caps;
    if (waveInGetDevCapsW(i, &caps, sizeof(caps)) != MMSYSERR_NOERROR) continue;
    char buf[128];
    if (WideCharToMultiByte(CP_UTF8, 0, caps.szPname, -1, buf, sizeof(buf), NULL, NULL) > 0 && strcmp(buf, name) == 0) return i;
  }
  return WAVE_MAPPER;
}

int comma_audio_open(const char *device, int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
  if (waveInGetNumDevs() == 0) return COMMA_AUDIO_UNAVAILABLE;
  int h = 0;
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (!streams[i].used) {
      h = i;
      break;
    }
  }
  if (!h) return COMMA_AUDIO_FAILED;
  comma_stream *s = &streams[h];
  memset(s, 0, sizeof(*s));
  /* (the rate and channels asked first, then what most devices take: a device that takes none of them is unavailable) */
  const int tries[5][2] = {{rate > 0 ? rate : 48000, channels == 2 ? 2 : 1}, {48000, 1}, {44100, 2}, {44100, 1}, {16000, 1}};
  WAVEFORMATEX fmt;
  MMRESULT r = WAVERR_BADFORMAT;
  UINT dev = device_id(device);
  for (int i = 0; i < 5 && r == WAVERR_BADFORMAT; i++) {
    s->rate = tries[i][0];
    s->channels = tries[i][1];
    memset(&fmt, 0, sizeof(fmt));
    fmt.wFormatTag = WAVE_FORMAT_PCM;
    fmt.nChannels = (WORD)s->channels;
    fmt.nSamplesPerSec = (DWORD)s->rate;
    fmt.wBitsPerSample = 16;
    fmt.nBlockAlign = (WORD)(2 * s->channels);
    fmt.nAvgBytesPerSec = fmt.nSamplesPerSec * fmt.nBlockAlign;
    r = waveInOpen(&s->in, dev, &fmt, 0, 0, CALLBACK_NULL);
  }
  if (r != MMSYSERR_NOERROR) {
    /* (a device in use, gone, or that takes none of these formats is unavailable; only what is left (the system's
     * privacy settings refusing the app) is said denied) */
    if (r == MMSYSERR_ALLOCATED || r == MMSYSERR_NODRIVER || r == MMSYSERR_BADDEVICEID || r == WAVERR_BADFORMAT || r == MMSYSERR_NOMEM) return COMMA_AUDIO_UNAVAILABLE;
    return COMMA_AUDIO_DENIED;
  }
  DWORD bytes = (DWORD)(s->rate / 50) * fmt.nBlockAlign; /* 20 ms a buffer */
  for (int i = 0; i < COMMA_AUDIO_BUFFERS; i++) {
    s->data[i] = (short *)malloc(bytes);
    memset(&s->hdr[i], 0, sizeof(WAVEHDR));
    s->hdr[i].lpData = (LPSTR)s->data[i];
    s->hdr[i].dwBufferLength = bytes;
    if (!s->data[i] || waveInPrepareHeader(s->in, &s->hdr[i], sizeof(WAVEHDR)) != MMSYSERR_NOERROR || waveInAddBuffer(s->in, &s->hdr[i], sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      waveInReset(s->in);
      for (int j = 0; j <= i; j++) {
        if (s->hdr[j].dwFlags & WHDR_PREPARED) waveInUnprepareHeader(s->in, &s->hdr[j], sizeof(WAVEHDR));
        free(s->data[j]);
      }
      waveInClose(s->in);
      return COMMA_AUDIO_FAILED;
    }
  }
  if (waveInStart(s->in) != MMSYSERR_NOERROR) {
    waveInReset(s->in);
    for (int i = 0; i < COMMA_AUDIO_BUFFERS; i++) {
      waveInUnprepareHeader(s->in, &s->hdr[i], sizeof(WAVEHDR));
      free(s->data[i]);
    }
    waveInClose(s->in);
    return COMMA_AUDIO_FAILED;
  }
  s->used = 1;
  return h;
}

int comma_audio_read(int h, short *out, int max_frames, int timeout_ms) {
  if (h <= 0 || h > COMMA_AUDIO_MAX || !streams[h].used || max_frames <= 0) return COMMA_AUDIO_FAILED;
  comma_stream *s = &streams[h];
  int want = max_frames * s->channels;
  int got = 0;
  DWORD waited = 0;
  while (got < want) {
    WAVEHDR *hd = &s->hdr[s->next];
    if (!(hd->dwFlags & WHDR_DONE)) {
      if (got > 0 || (int)waited >= timeout_ms) break;
      Sleep(5);
      waited += 5;
      continue;
    }
    int have = (int)(hd->dwBytesRecorded / sizeof(short)) - s->offset;
    int take = have < want - got ? have : want - got;
    memcpy(out + got, s->data[s->next] + s->offset, (size_t)take * sizeof(short));
    got += take;
    s->offset += take;
    if (s->offset * (int)sizeof(short) >= (int)hd->dwBytesRecorded) {
      hd->dwFlags &= ~WHDR_DONE;
      waveInAddBuffer(s->in, hd, sizeof(WAVEHDR));
      s->offset = 0;
      s->next = (s->next + 1) % COMMA_AUDIO_BUFFERS;
    }
  }
  return got / s->channels;
}

int comma_audio_rate(int h) { return (h > 0 && h <= COMMA_AUDIO_MAX && streams[h].used) ? streams[h].rate : 0; }

int comma_audio_channels(int h) { return (h > 0 && h <= COMMA_AUDIO_MAX && streams[h].used) ? streams[h].channels : 0; }

void comma_audio_close(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX || !streams[h].used) return;
  comma_stream *s = &streams[h];
  waveInStop(s->in);
  waveInReset(s->in);
  for (int i = 0; i < COMMA_AUDIO_BUFFERS; i++) {
    waveInUnprepareHeader(s->in, &s->hdr[i], sizeof(WAVEHDR));
    free(s->data[i]);
  }
  waveInClose(s->in);
  s->used = 0;
}

char *comma_audio_devices(long long *len) {
  UINT n = waveInGetNumDevs();
  size_t cap = 4096, used = 0;
  char *out = (char *)malloc(cap);
  if (!out) {
    *len = -1;
    return NULL;
  }
  out[0] = 0;
  for (UINT i = 0; i < n; i++) {
    WAVEINCAPSW caps;
    if (waveInGetDevCapsW(i, &caps, sizeof(caps)) != MMSYSERR_NOERROR) continue;
    char buf[128];
    int bl = WideCharToMultiByte(CP_UTF8, 0, caps.szPname, -1, buf, sizeof(buf), NULL, NULL);
    if (bl <= 1) continue;
    bl -= 1;
    if (used + (size_t)bl + 2 < cap) {
      if (used > 0) out[used++] = '\n';
      memcpy(out + used, buf, (size_t)bl);
      used += (size_t)bl;
      out[used] = 0;
    }
  }
  *len = (long long)used;
  return out;
}

void comma_audio_free(void *p) { free(p); }
