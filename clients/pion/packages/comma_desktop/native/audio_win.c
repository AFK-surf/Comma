/* Windows:
 * - Microphone input: WinMM's waveIn (`winmm.dll`), its buffers polled for WHDR_DONE and queued again.
 * - System audio loopback: real WASAPI loopback (`IMMDeviceEnumerator` -> default `eRender` endpoint ->
 *   `IAudioClient` initialized with `AUDCLNT_STREAMFLAGS_LOOPBACK` -> `IAudioCaptureClient`) running on its own MTA
 *   thread into a ring buffer drained by `comma_audio_read`.
 * - OS meeting presence: WASAPI `IAudioSessionManager2` across all active `eCapture` endpoints listing processes
 *   holding an active (`AudioSessionStateActive`) microphone session.
 * - Speaker output: WinMM waveOut (`comma_audio_out_*`) with WHDR_INQUEUE completion tracking.
 * Slot allocation and close lifetime are protected by CRITICAL_SECTION + CONDITION_VARIABLE + reference counts +
 * `SLOT_RETIRED` deferred reaping so concurrent meeting recording and voice calls never collide on a handle slot,
 * race close against active I/O, or free buffers/threads still held by a driver or slow WASAPI call. */
#define _CRT_SECURE_NO_WARNINGS
#include "audio_common.h"

#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <mmsystem.h>
#include <mmreg.h>
#include <objbase.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <audiopolicy.h>

#define COMMA_AUDIO_MAX 16
#define COMMA_AUDIO_BUFFERS 4
#define COMMA_OUT_BUFFERS 12

#define SLOT_FREE 0
#define SLOT_OPENING 1
#define SLOT_READY 2
#define SLOT_CLOSING 3
#define SLOT_RETIRED 4

static const GUID COMMA_CLSID_MMDeviceEnumerator = {0xBCDE0395, 0xE52F, 0x467C, {0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}};
static const GUID COMMA_IID_IMMDeviceEnumerator = {0xA95664D2, 0x9614, 0x4F35, {0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}};
static const GUID COMMA_IID_IAudioClient = {0x1CB9AD4C, 0xDBFA, 0x4C32, {0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}};
static const GUID COMMA_IID_IAudioCaptureClient = {0xC8ADBD64, 0xE71E, 0x48A0, {0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17}};
static const GUID COMMA_IID_IAudioSessionManager2 = {0x77AA99A0, 0x1BD6, 0x484F, {0x8B, 0xC7, 0x2C, 0x65, 0x4C, 0x9A, 0x9B, 0x6F}};
static const GUID COMMA_IID_IAudioSessionControl2 = {0xBFB7FF88, 0x7239, 0x4FC9, {0x8F, 0xA2, 0x07, 0xC9, 0x50, 0xBE, 0x9C, 0x6D}};
static const GUID COMMA_SUBTYPE_PCM = {0x00000001, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}};
static const GUID COMMA_SUBTYPE_IEEE_FLOAT = {0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}};

/* Refcounted heap-allocated WASAPI loopback state: caller and worker each hold 1 ref so a slow
 * device timeout on init or close never causes use-after-free of event, critical section, or ring. */
typedef struct {
  volatile LONG refs;
  volatile LONG stop;
  HANDLE init_ev;
  int init_done;
  int init_rc;
  int failed;
  int req_channels;
  int rate;
  int channels;
  CRITICAL_SECTION cs;
  short *ring;
  size_t cap;
  size_t head;
  size_t count;
} comma_lb_ctx;

typedef struct {
  int is_loopback;
  /* WinMM microphone fields */
  HWAVEIN in;
  WAVEHDR hdr[COMMA_AUDIO_BUFFERS];
  short *data[COMMA_AUDIO_BUFFERS];
  int next;   /* the buffer read next */
  int offset; /* samples of it already read */
  /* WASAPI loopback fields: slot holds `lb_thread` + refcounted `lb`; if a worker times out on init/close,
   * the slot transitions to `SLOT_RETIRED` and MUST NOT be reused until the thread actually exits. */
  HANDLE lb_thread;
  comma_lb_ctx *lb;
  /* Shared */
  int rate;
  int channels;
  volatile LONG ending;
} comma_stream;

typedef struct {
  int state;
  int refs;
  comma_stream *st;
} comma_in_slot;

static INIT_ONCE audio_sync_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION in_table_cs;
static CONDITION_VARIABLE in_table_cv;
static CRITICAL_SECTION out_table_cs;
static CONDITION_VARIABLE out_table_cv;
static comma_in_slot in_slots[COMMA_AUDIO_MAX + 1];

static BOOL CALLBACK audio_sync_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once; (void)param; (void)ctx;
  InitializeCriticalSection(&in_table_cs);
  InitializeConditionVariable(&in_table_cv);
  InitializeCriticalSection(&out_table_cs);
  InitializeConditionVariable(&out_table_cv);
  return TRUE;
}

static void ensure_sync(void) {
  InitOnceExecuteOnce(&audio_sync_once, audio_sync_init, NULL, NULL);
}

static comma_stream *in_acquire(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return NULL;
  ensure_sync();
  EnterCriticalSection(&in_table_cs);
  comma_stream *s = NULL;
  if (in_slots[h].state == SLOT_READY && in_slots[h].st) {
    in_slots[h].refs++;
    s = in_slots[h].st;
  }
  LeaveCriticalSection(&in_table_cs);
  return s;
}

static void in_release(int h) {
  EnterCriticalSection(&in_table_cs);
  if (in_slots[h].refs > 0) in_slots[h].refs--;
  if (in_slots[h].refs == 0 && in_slots[h].state == SLOT_CLOSING) {
    WakeAllConditionVariable(&in_table_cv);
  }
  LeaveCriticalSection(&in_table_cs);
}

static void lb_ctx_release(comma_lb_ctx *ctx) {
  if (!ctx) return;
  if (InterlockedDecrement(&ctx->refs) == 0) {
    if (ctx->init_ev) CloseHandle(ctx->init_ev);
    DeleteCriticalSection(&ctx->cs);
    free(ctx->ring);
    free(ctx);
  }
}

static void sanitize_tsv_field(const char *src, char *dst, size_t dst_cap) {
  if (!dst || dst_cap == 0) return;
  if (!src) { dst[0] = 0; return; }
  size_t out = 0;
  for (size_t i = 0; src[i] && out + 1 < dst_cap; i++) {
    unsigned char ch = (unsigned char)src[i];
    dst[out++] = (ch < 0x20 || ch == '\t' || ch == '\r' || ch == '\n') ? ' ' : (char)ch;
  }
  dst[out] = 0;
}

/* Strictly defined C11 unsigned 24-bit LE PCM to signed 16-bit conversion (zero negative left-shift UB). */
static inline short comma_pcm24_to_i16(const BYTE *p) {
  unsigned int hi16 = ((unsigned int)p[2] << 8) | (unsigned int)p[1];
  return (hi16 >= 0x8000u) ? (short)((int)hi16 - 0x10000) : (short)hi16;
}

static inline short comma_f32_to_i16(float x) {
  if (!(x == x)) return 0;
  if (x >= 1.0f) return 32767;
  if (x <= -1.0f) return -32768;
  float v = x >= 0.0f ? x * 32767.0f : x * 32768.0f;
  return (short)(v >= 0.0f ? (int)(v + 0.5f) : (int)(v - 0.5f));
}

static void lb_push_locked(comma_lb_ctx *c, short sample) {
  if (c->count == c->cap) {
    c->head = (c->head + 1) % c->cap;
    c->count--;
  }
  c->ring[(c->head + c->count) % c->cap] = sample;
  c->count++;
}

/* Validates WASAPI mix format subtype, bit depth, channels, and block alignment before Initialize so
 * unsupported formats degrade cleanly rather than silently discarding captured audio packets.
 * Sets *out_fmt: 1 = float32, 2 = pcm16, 3 = pcm24, 4 = pcm32. Returns 1 if supported, 0 otherwise. */
static int validate_wasapi_format(const WAVEFORMATEX *wf, int *out_fmt) {
  if (!wf || wf->nChannels == 0 || wf->nSamplesPerSec == 0) return 0;
  int bytes_per_sample = wf->wBitsPerSample / 8;
  if (bytes_per_sample <= 0 || (wf->wBitsPerSample % 8) != 0) return 0;
  if ((size_t)wf->nBlockAlign != (size_t)wf->nChannels * (size_t)bytes_per_sample) return 0;

  int is_float = 0;
  int is_pcm = 0;
  if (wf->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) {
    is_float = 1;
  } else if (wf->wFormatTag == WAVE_FORMAT_PCM) {
    is_pcm = 1;
  } else if (wf->wFormatTag == WAVE_FORMAT_EXTENSIBLE && wf->cbSize >= 22) {
    const WAVEFORMATEXTENSIBLE *ext = (const WAVEFORMATEXTENSIBLE *)wf;
    if (ext->Samples.wValidBitsPerSample > wf->wBitsPerSample) return 0;
    if (memcmp(&ext->SubFormat, &COMMA_SUBTYPE_IEEE_FLOAT, sizeof(GUID)) == 0) {
      is_float = 1;
    } else if (memcmp(&ext->SubFormat, &COMMA_SUBTYPE_PCM, sizeof(GUID)) == 0) {
      is_pcm = 1;
    } else {
      return 0;
    }
  } else {
    return 0;
  }

  if (is_float && wf->wBitsPerSample == 32) { *out_fmt = 1; return 1; }
  if (is_pcm && wf->wBitsPerSample == 16) { *out_fmt = 2; return 1; }
  if (is_pcm && wf->wBitsPerSample == 24) { *out_fmt = 3; return 1; }
  if (is_pcm && wf->wBitsPerSample == 32) { *out_fmt = 4; return 1; }
  return 0;
}

static DWORD WINAPI wasapi_loopback_thread(LPVOID arg) {
  comma_lb_ctx *c = (comma_lb_ctx *)arg;
  HRESULT hr_com = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  int need_uninit = SUCCEEDED(hr_com);
  IMMDeviceEnumerator *enumerator = NULL;
  IMMDevice *device = NULL;
  IAudioClient *client = NULL;
  IAudioCaptureClient *capture = NULL;
  WAVEFORMATEX *wf = NULL;
  int started = 0;
  int init_rc = COMMA_AUDIO_UNAVAILABLE;
  int sample_fmt = 0;
  int in_ch = 2;

  if (InterlockedCompareExchange(&c->stop, 0, 0) != 0) { goto done_init; }

  HRESULT hr = CoCreateInstance(&COMMA_CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &COMMA_IID_IMMDeviceEnumerator, (void **)&enumerator);
  if (FAILED(hr) || !enumerator) { init_rc = COMMA_AUDIO_UNAVAILABLE; goto done_init; }

  hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, eRender, eConsole, &device);
  if (FAILED(hr) || !device) { init_rc = COMMA_AUDIO_UNAVAILABLE; goto done_init; }

  hr = IMMDevice_Activate(device, &COMMA_IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&client);
  if (FAILED(hr) || !client) { init_rc = COMMA_AUDIO_UNAVAILABLE; goto done_init; }

  hr = IAudioClient_GetMixFormat(client, &wf);
  if (FAILED(hr) || !wf) { init_rc = COMMA_AUDIO_UNAVAILABLE; goto done_init; }

  if (!validate_wasapi_format(wf, &sample_fmt)) {
    init_rc = COMMA_AUDIO_UNAVAILABLE;
    goto done_init;
  }

  if (InterlockedCompareExchange(&c->stop, 0, 0) != 0) { goto done_init; }

  hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK, 1000000, 0, wf, NULL);
  if (FAILED(hr)) {
    init_rc = (hr == E_ACCESSDENIED) ? COMMA_AUDIO_DENIED : COMMA_AUDIO_UNAVAILABLE;
    goto done_init;
  }

  hr = IAudioClient_GetService(client, &COMMA_IID_IAudioCaptureClient, (void **)&capture);
  if (FAILED(hr) || !capture) { init_rc = COMMA_AUDIO_FAILED; goto done_init; }

  int rate = (int)(wf->nSamplesPerSec > 0 ? wf->nSamplesPerSec : 48000);
  in_ch = (int)(wf->nChannels > 0 ? wf->nChannels : 2);
  int out_ch = (c->req_channels == 1 || in_ch == 1) ? 1 : 2;
  size_t cap = (size_t)rate * (size_t)out_ch * COMMA_AUDIO_RING_SECONDS;
  short *ring = (short *)malloc(cap * sizeof(short));
  if (!ring) { init_rc = COMMA_AUDIO_FAILED; goto done_init; }

  if (InterlockedCompareExchange(&c->stop, 0, 0) != 0) {
    free(ring);
    goto done_init;
  }

  hr = IAudioClient_Start(client);
  if (FAILED(hr)) {
    free(ring);
    init_rc = (hr == E_ACCESSDENIED) ? COMMA_AUDIO_DENIED : COMMA_AUDIO_UNAVAILABLE;
    goto done_init;
  }

  EnterCriticalSection(&c->cs);
  c->rate = rate;
  c->channels = out_ch;
  c->cap = cap;
  c->ring = ring;
  c->init_rc = 0;
  c->init_done = 1;
  LeaveCriticalSection(&c->cs);
  started = 1;
  init_rc = 0;

done_init:
  if (!started) {
    EnterCriticalSection(&c->cs);
    c->init_rc = init_rc;
    c->init_done = 1;
    LeaveCriticalSection(&c->cs);
  }
  SetEvent(c->init_ev);
  if (!started) goto cleanup;

  while (InterlockedCompareExchange(&c->stop, 0, 0) == 0) {
    UINT32 packet_frames = 0;
    hr = IAudioCaptureClient_GetNextPacketSize(capture, &packet_frames);
    if (FAILED(hr)) {
      EnterCriticalSection(&c->cs);
      c->failed = 1;
      LeaveCriticalSection(&c->cs);
      break;
    }
    if (packet_frames == 0) {
      Sleep(10);
      continue;
    }
    while (packet_frames > 0 && InterlockedCompareExchange(&c->stop, 0, 0) == 0) {
      BYTE *data = NULL;
      UINT32 num_frames = 0;
      DWORD flags = 0;
      hr = IAudioCaptureClient_GetBuffer(capture, &data, &num_frames, &flags, NULL, NULL);
      if (FAILED(hr)) {
        EnterCriticalSection(&c->cs);
        c->failed = 1;
        LeaveCriticalSection(&c->cs);
        break;
      }
      EnterCriticalSection(&c->cs);
      if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || !data) {
        size_t zeros = (size_t)num_frames * (size_t)c->channels;
        for (size_t z = 0; z < zeros; z++) lb_push_locked(c, 0);
      } else if (sample_fmt == 1) {
        const float *in = (const float *)data;
        for (UINT32 f = 0; f < num_frames; f++) {
          if (c->channels == 1) {
            float acc = 0.0f;
            for (int k = 0; k < in_ch; k++) acc += in[(size_t)f * (size_t)in_ch + (size_t)k];
            lb_push_locked(c, comma_f32_to_i16(acc / (float)in_ch));
          } else {
            float l = in[(size_t)f * (size_t)in_ch];
            float r = in_ch >= 2 ? in[(size_t)f * (size_t)in_ch + 1] : l;
            lb_push_locked(c, comma_f32_to_i16(l));
            lb_push_locked(c, comma_f32_to_i16(r));
          }
        }
      } else if (sample_fmt == 2) {
        const short *in = (const short *)data;
        for (UINT32 f = 0; f < num_frames; f++) {
          if (c->channels == 1) {
            int acc = 0;
            for (int k = 0; k < in_ch; k++) acc += (int)in[(size_t)f * (size_t)in_ch + (size_t)k];
            lb_push_locked(c, (short)(acc / in_ch));
          } else {
            short l = in[(size_t)f * (size_t)in_ch];
            short r = in_ch >= 2 ? in[(size_t)f * (size_t)in_ch + 1] : l;
            lb_push_locked(c, l);
            lb_push_locked(c, r);
          }
        }
      } else if (sample_fmt == 3) {
        for (UINT32 f = 0; f < num_frames; f++) {
          size_t base_off = (size_t)f * (size_t)in_ch * 3;
          if (c->channels == 1) {
            int acc = 0;
            for (int k = 0; k < in_ch; k++) {
              acc += (int)comma_pcm24_to_i16(data + base_off + (size_t)k * 3);
            }
            lb_push_locked(c, (short)(acc / in_ch));
          } else {
            short l = comma_pcm24_to_i16(data + base_off);
            short r = in_ch >= 2 ? comma_pcm24_to_i16(data + base_off + 3) : l;
            lb_push_locked(c, l);
            lb_push_locked(c, r);
          }
        }
      } else if (sample_fmt == 4) {
        const int32_t *in = (const int32_t *)data;
        for (UINT32 f = 0; f < num_frames; f++) {
          if (c->channels == 1) {
            int64_t acc = 0;
            for (int k = 0; k < in_ch; k++) acc += (int64_t)(in[(size_t)f * (size_t)in_ch + (size_t)k] >> 16);
            lb_push_locked(c, (short)(acc / in_ch));
          } else {
            short l = (short)(in[(size_t)f * (size_t)in_ch] >> 16);
            short r = in_ch >= 2 ? (short)(in[(size_t)f * (size_t)in_ch + 1] >> 16) : l;
            lb_push_locked(c, l);
            lb_push_locked(c, r);
          }
        }
      }
      LeaveCriticalSection(&c->cs);
      IAudioCaptureClient_ReleaseBuffer(capture, num_frames);
      if (FAILED(IAudioCaptureClient_GetNextPacketSize(capture, &packet_frames))) break;
    }
  }
  IAudioClient_Stop(client);

cleanup:
  if (capture) IAudioCaptureClient_Release(capture);
  if (wf) CoTaskMemFree(wf);
  if (client) IAudioClient_Release(client);
  if (device) IMMDevice_Release(device);
  if (enumerator) IMMDeviceEnumerator_Release(enumerator);
  if (need_uninit) CoUninitialize();
  lb_ctx_release(c);
  return 0;
}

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

/* Attempts to reclaim a Windows input stream (either WASAPI loopback or WinMM waveIn) safely without freeing
 * buffers or threads still held by the driver/WASAPI. `max_tries` == 1 performs a non-blocking retry sweep;
 * returns 1 once fully reclaimed & freed, 0 if still draining (slot remains `SLOT_RETIRED`). */
static int try_reclaim_in_stream(comma_stream *s, int max_tries) {
  if (!s) return 1;
  if (s->is_loopback) {
    if (s->lb) InterlockedExchange(&s->lb->stop, 1);
    DWORD wait_ms = (max_tries <= 1) ? 0 : 2000;
    DWORD tw = s->lb_thread ? WaitForSingleObject(s->lb_thread, wait_ms) : WAIT_OBJECT_0;
    if (tw == WAIT_OBJECT_0) {
      if (s->lb_thread) CloseHandle(s->lb_thread);
      if (s->lb) lb_ctx_release(s->lb);
      free(s);
      return 1;
    }
    return 0;
  }
  MMRESULT sr = waveInStop(s->in);
  MMRESULT rr = waveInReset(s->in);
  (void)sr;
  int busy = (rr != MMSYSERR_NOERROR) ? 1 : 0;
  for (int i = 0; i < COMMA_AUDIO_BUFFERS; i++) {
    if (!s->data[i]) continue;
    MMRESULT ur = MMSYSERR_NOERROR;
    if (s->hdr[i].dwFlags & WHDR_PREPARED) {
      for (int t = 0; t < max_tries; t++) {
        if (!(s->hdr[i].dwFlags & WHDR_INQUEUE)) {
          ur = waveInUnprepareHeader(s->in, &s->hdr[i], sizeof(WAVEHDR));
          if (ur != WAVERR_STILLPLAYING) break;
        } else {
          ur = WAVERR_STILLPLAYING;
        }
        if (t + 1 < max_tries) Sleep(5);
      }
    }
    if (ur == MMSYSERR_NOERROR) {
      free(s->data[i]);
      s->data[i] = NULL;
    } else {
      busy = 1;
    }
  }
  if (!busy) {
    MMRESULT cr = waveInClose(s->in);
    if (cr == MMSYSERR_NOERROR) {
      free(s);
      return 1;
    }
  }
  return 0;
}

static void sweep_retired_in_locked(void) {
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (in_slots[i].state == SLOT_RETIRED && in_slots[i].st) {
      if (try_reclaim_in_stream(in_slots[i].st, 1)) {
        in_slots[i].st = NULL;
        in_slots[i].state = SLOT_FREE;
      }
    }
  }
}

int comma_audio_open(const char *device, int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
  if (waveInGetNumDevs() == 0) return COMMA_AUDIO_UNAVAILABLE;
  ensure_sync();
  int h = 0;
  EnterCriticalSection(&in_table_cs);
  sweep_retired_in_locked();
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (in_slots[i].state == SLOT_FREE) {
      in_slots[i].state = SLOT_OPENING;
      in_slots[i].refs = 0;
      in_slots[i].st = NULL;
      h = i;
      break;
    }
  }
  LeaveCriticalSection(&in_table_cs);
  if (!h) return COMMA_AUDIO_FAILED;

  comma_stream *s = (comma_stream *)calloc(1, sizeof(comma_stream));
  if (!s) {
    EnterCriticalSection(&in_table_cs);
    in_slots[h].state = SLOT_FREE;
    LeaveCriticalSection(&in_table_cs);
    return COMMA_AUDIO_FAILED;
  }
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
    free(s);
    EnterCriticalSection(&in_table_cs);
    in_slots[h].state = SLOT_FREE;
    LeaveCriticalSection(&in_table_cs);
    if (r == MMSYSERR_ALLOCATED || r == MMSYSERR_NODRIVER || r == MMSYSERR_BADDEVICEID || r == WAVERR_BADFORMAT || r == MMSYSERR_NOMEM) return COMMA_AUDIO_UNAVAILABLE;
    return COMMA_AUDIO_DENIED;
  }
  DWORD bytes = (DWORD)(s->rate / 50) * fmt.nBlockAlign;
  for (int i = 0; i < COMMA_AUDIO_BUFFERS; i++) {
    s->data[i] = (short *)malloc(bytes);
    memset(&s->hdr[i], 0, sizeof(WAVEHDR));
    s->hdr[i].lpData = (LPSTR)s->data[i];
    s->hdr[i].dwBufferLength = bytes;
    if (!s->data[i] || waveInPrepareHeader(s->in, &s->hdr[i], sizeof(WAVEHDR)) != MMSYSERR_NOERROR || waveInAddBuffer(s->in, &s->hdr[i], sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      int reclaimed = try_reclaim_in_stream(s, 40);
      EnterCriticalSection(&in_table_cs);
      in_slots[h].st = reclaimed ? NULL : s;
      in_slots[h].state = reclaimed ? SLOT_FREE : SLOT_RETIRED;
      LeaveCriticalSection(&in_table_cs);
      return COMMA_AUDIO_FAILED;
    }
  }
  if (waveInStart(s->in) != MMSYSERR_NOERROR) {
    int reclaimed = try_reclaim_in_stream(s, 40);
    EnterCriticalSection(&in_table_cs);
    in_slots[h].st = reclaimed ? NULL : s;
    in_slots[h].state = reclaimed ? SLOT_FREE : SLOT_RETIRED;
    LeaveCriticalSection(&in_table_cs);
    return COMMA_AUDIO_FAILED;
  }
  EnterCriticalSection(&in_table_cs);
  in_slots[h].st = s;
  in_slots[h].state = SLOT_READY;
  LeaveCriticalSection(&in_table_cs);
  return h;
}

/* No system grant to read here: the capture's silence is left to guess it (audio_common.h). */
int comma_audio_system_access(void) { return COMMA_SYSTEM_ACCESS_UNKNOWN; }

int comma_audio_open_system(int rate, int channels) {
  (void)rate;
  if (getenv("COMMA_AUDIO_NONE") || getenv("COMMA_SYSTEM_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
  ensure_sync();
  int h = 0;
  EnterCriticalSection(&in_table_cs);
  sweep_retired_in_locked();
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (in_slots[i].state == SLOT_FREE) {
      in_slots[i].state = SLOT_OPENING;
      in_slots[i].refs = 0;
      in_slots[i].st = NULL;
      h = i;
      break;
    }
  }
  LeaveCriticalSection(&in_table_cs);
  if (!h) return COMMA_AUDIO_FAILED;

  comma_stream *s = (comma_stream *)calloc(1, sizeof(comma_stream));
  if (!s) {
    EnterCriticalSection(&in_table_cs);
    in_slots[h].state = SLOT_FREE;
    LeaveCriticalSection(&in_table_cs);
    return COMMA_AUDIO_FAILED;
  }
  comma_lb_ctx *ctx = (comma_lb_ctx *)calloc(1, sizeof(comma_lb_ctx));
  if (!ctx) {
    free(s);
    EnterCriticalSection(&in_table_cs);
    in_slots[h].state = SLOT_FREE;
    LeaveCriticalSection(&in_table_cs);
    return COMMA_AUDIO_FAILED;
  }
  ctx->refs = 2; /* 1 for slot/caller, 1 for worker thread */
  ctx->req_channels = channels == 1 ? 1 : 2;
  ctx->init_rc = COMMA_AUDIO_UNAVAILABLE;
  InitializeCriticalSection(&ctx->cs);
  ctx->init_ev = CreateEventW(NULL, TRUE, FALSE, NULL);
  if (!ctx->init_ev) {
    ctx->refs = 1;
    lb_ctx_release(ctx);
    free(s);
    EnterCriticalSection(&in_table_cs);
    in_slots[h].state = SLOT_FREE;
    LeaveCriticalSection(&in_table_cs);
    return COMMA_AUDIO_FAILED;
  }
  HANDLE th = CreateThread(NULL, 0, wasapi_loopback_thread, ctx, 0, NULL);
  if (!th) {
    ctx->refs = 1;
    lb_ctx_release(ctx);
    free(s);
    EnterCriticalSection(&in_table_cs);
    in_slots[h].state = SLOT_FREE;
    LeaveCriticalSection(&in_table_cs);
    return COMMA_AUDIO_FAILED;
  }
  DWORD w = WaitForSingleObject(ctx->init_ev, 5000);
  EnterCriticalSection(&ctx->cs);
  int init_done = ctx->init_done;
  int rc = ctx->init_rc;
  int out_rate = ctx->rate;
  int out_ch = ctx->channels;
  LeaveCriticalSection(&ctx->cs);

  if (w != WAIT_OBJECT_0 || !init_done || rc != 0) {
    InterlockedExchange(&ctx->stop, 1);
    DWORD tw = WaitForSingleObject(th, 2000);
    if (tw == WAIT_OBJECT_0) {
      CloseHandle(th);
      lb_ctx_release(ctx);
      free(s);
      EnterCriticalSection(&in_table_cs);
      in_slots[h].state = SLOT_FREE;
      LeaveCriticalSection(&in_table_cs);
    } else {
      /* Worker still blocked in slow WASAPI call: park in SLOT_RETIRED until worker thread exits. */
      s->is_loopback = 1;
      s->lb_thread = th;
      s->lb = ctx;
      EnterCriticalSection(&in_table_cs);
      in_slots[h].st = s;
      in_slots[h].state = SLOT_RETIRED;
      LeaveCriticalSection(&in_table_cs);
    }
    return (w != WAIT_OBJECT_0 || !init_done) ? COMMA_AUDIO_UNAVAILABLE : rc;
  }

  s->is_loopback = 1;
  s->lb_thread = th;
  s->lb = ctx;
  s->rate = out_rate;
  s->channels = out_ch;
  EnterCriticalSection(&in_table_cs);
  in_slots[h].st = s;
  in_slots[h].state = SLOT_READY;
  LeaveCriticalSection(&in_table_cs);
  return h;
}

int comma_audio_read(int h, short *out, int max_frames, int timeout_ms) {
  if (max_frames <= 0 || !out) return COMMA_AUDIO_FAILED;
  comma_stream *s = in_acquire(h);
  if (!s) return COMMA_AUDIO_FAILED;
  if (s->is_loopback) {
    comma_lb_ctx *c = s->lb;
    if (!c) {
      in_release(h);
      return COMMA_AUDIO_FAILED;
    }
    size_t want = (size_t)max_frames * (size_t)s->channels;
    DWORD waited = 0;
    for (;;) {
      int ending = InterlockedCompareExchange(&s->ending, 0, 0) != 0;
      EnterCriticalSection(&c->cs);
      if (c->count >= (size_t)s->channels || c->failed || ending || (int)waited >= timeout_ms) {
        if ((c->failed || ending) && c->count == 0) {
          LeaveCriticalSection(&c->cs);
          in_release(h);
          return COMMA_AUDIO_FAILED;
        }
        size_t take = c->count < want ? c->count : want;
        take -= take % (size_t)s->channels;
        for (size_t i = 0; i < take; i++) {
          out[i] = c->ring[(c->head + i) % c->cap];
        }
        c->head = (c->head + take) % c->cap;
        c->count -= take;
        int ch = s->channels;
        LeaveCriticalSection(&c->cs);
        in_release(h);
        return (int)(take / (size_t)ch);
      }
      LeaveCriticalSection(&c->cs);
      Sleep(5);
      waited += 5;
    }
  }
  int want = max_frames * s->channels;
  int got = 0;
  DWORD waited = 0;
  while (got < want && !InterlockedCompareExchange(&s->ending, 0, 0)) {
    WAVEHDR *hd = &s->hdr[s->next];
    if (!(hd->dwFlags & WHDR_DONE)) {
      if (got > 0 || (int)waited >= timeout_ms) break;
      Sleep(5);
      waited += 5;
      continue;
    }
    int have = (int)(hd->dwBytesRecorded / sizeof(short)) - s->offset;
    int take = have < want - got ? have : want - got;
    if (take > 0) {
      memcpy(out + got, s->data[s->next] + s->offset, (size_t)take * sizeof(short));
      got += take;
      s->offset += take;
    }
    if (s->offset * (int)sizeof(short) >= (int)hd->dwBytesRecorded) {
      hd->dwFlags &= ~WHDR_DONE;
      waveInAddBuffer(s->in, hd, sizeof(WAVEHDR));
      s->offset = 0;
      s->next = (s->next + 1) % COMMA_AUDIO_BUFFERS;
    }
  }
  int ch = s->channels;
  in_release(h);
  return got / ch;
}

int comma_audio_rate(int h) {
  comma_stream *s = in_acquire(h);
  if (!s) return 0;
  int r = s->rate;
  in_release(h);
  return r;
}

int comma_audio_channels(int h) {
  comma_stream *s = in_acquire(h);
  if (!s) return 0;
  int c = s->channels;
  in_release(h);
  return c;
}

void comma_audio_close(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return;
  ensure_sync();
  EnterCriticalSection(&in_table_cs);
  if (in_slots[h].state != SLOT_READY || !in_slots[h].st) {
    LeaveCriticalSection(&in_table_cs);
    return;
  }
  comma_stream *s = in_slots[h].st;
  in_slots[h].state = SLOT_CLOSING;
  InterlockedExchange(&s->ending, 1);
  if (s->is_loopback && s->lb) {
    InterlockedExchange(&s->lb->stop, 1);
  }
  while (in_slots[h].refs > 0) {
    SleepConditionVariableCS(&in_table_cv, &in_table_cs, INFINITE);
  }
  in_slots[h].st = NULL;
  LeaveCriticalSection(&in_table_cs);

  int reclaimed = try_reclaim_in_stream(s, 100);
  EnterCriticalSection(&in_table_cs);
  in_slots[h].st = reclaimed ? NULL : s;
  in_slots[h].state = reclaimed ? SLOT_FREE : SLOT_RETIRED;
  sweep_retired_in_locked();
  LeaveCriticalSection(&in_table_cs);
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

char *comma_meeting_audio_processes(long long *len) {
  if (getenv("COMMA_AUDIO_NONE")) return comma_audio_dup("", len);
  HRESULT hr_com = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  int need_uninit = SUCCEEDED(hr_com);
  if (FAILED(hr_com) && hr_com != RPC_E_CHANGED_MODE) {
    *len = -1;
    return NULL;
  }

  size_t cap = 4096, used = 0;
  char *out = (char *)malloc(cap);
  if (!out) {
    if (need_uninit) CoUninitialize();
    *len = -1;
    return NULL;
  }
  out[0] = 0;

  IMMDeviceEnumerator *enumerator = NULL;
  IMMDeviceCollection *collection = NULL;
  DWORD self_pid = GetCurrentProcessId();
  DWORD seen_pids[128];
  size_t seen_count = 0;
  int probe_ok = 0;

  if (SUCCEEDED(CoCreateInstance(&COMMA_CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &COMMA_IID_IMMDeviceEnumerator, (void **)&enumerator)) && enumerator) {
    /* Enumerate ALL active capture endpoints (not just default eConsole) so USB/communications mics are detected. */
    if (SUCCEEDED(IMMDeviceEnumerator_EnumAudioEndpoints(enumerator, eCapture, DEVICE_STATE_ACTIVE, &collection)) && collection) {
      UINT dev_count = 0;
      if (SUCCEEDED(IMMDeviceCollection_GetCount(collection, &dev_count))) {
        int oom = 0;
        int has_unreadable = 0;
        UINT endpoints_enumerated = 0;
        for (UINT d = 0; d < dev_count; d++) {
          IMMDevice *device = NULL;
          if (FAILED(IMMDeviceCollection_Item(collection, d, &device)) || !device) {
            has_unreadable = 1;
            continue;
          }
          IAudioSessionManager2 *mgr = NULL;
          if (SUCCEEDED(IMMDevice_Activate(device, &COMMA_IID_IAudioSessionManager2, CLSCTX_ALL, NULL, (void **)&mgr)) && mgr) {
            IAudioSessionEnumerator *se = NULL;
            if (SUCCEEDED(IAudioSessionManager2_GetSessionEnumerator(mgr, &se)) && se) {
              int count = 0;
              if (SUCCEEDED(IAudioSessionEnumerator_GetCount(se, &count))) {
                endpoints_enumerated++;
                for (int i = 0; i < count; i++) {
                  IAudioSessionControl *ctrl = NULL;
                  if (FAILED(IAudioSessionEnumerator_GetSession(se, i, &ctrl)) || !ctrl) {
                    has_unreadable = 1;
                    continue;
                  }
                  AudioSessionState st = AudioSessionStateInactive;
                  if (FAILED(IAudioSessionControl_GetState(ctrl, &st))) {
                    has_unreadable = 1;
                  } else if (st == AudioSessionStateActive) {
                    IAudioSessionControl2 *ctrl2 = NULL;
                    if (FAILED(IAudioSessionControl_QueryInterface(ctrl, &COMMA_IID_IAudioSessionControl2, (void **)&ctrl2)) || !ctrl2) {
                      has_unreadable = 1;
                    } else {
                      DWORD pid = 0;
                      HRESULT pid_hr = IAudioSessionControl2_GetProcessId(ctrl2, &pid);
                      if (FAILED(pid_hr)) {
                        has_unreadable = 1;
                      } else if (pid > 0 && pid != self_pid) {
                        int dup = 0;
                        for (size_t sp = 0; sp < seen_count; sp++) {
                          if (seen_pids[sp] == pid) { dup = 1; break; }
                        }
                        if (!dup) {
                          if (seen_count < 128) seen_pids[seen_count++] = pid;
                          HANDLE proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
                          if (!proc) {
                            has_unreadable = 1;
                          } else {
                            wchar_t wpath[MAX_PATH];
                            DWORD wlen = MAX_PATH;
                            if (!QueryFullProcessImageNameW(proc, 0, wpath, &wlen) || wlen == 0) {
                              has_unreadable = 1;
                            } else {
                              const wchar_t *base = wpath;
                              for (const wchar_t *p = wpath; *p; p++) {
                                if (*p == L'\\' || *p == L'/') base = p + 1;
                              }
                              char raw_utf8[256];
                              int ulen = WideCharToMultiByte(CP_UTF8, 0, base, -1, raw_utf8, sizeof(raw_utf8), NULL, NULL);
                              if (ulen <= 1) {
                                has_unreadable = 1;
                              } else {
                                char utf8[256];
                                sanitize_tsv_field(raw_utf8, utf8, sizeof(utf8));
                                if (!utf8[0]) {
                                  has_unreadable = 1;
                                } else {
                                  char low[256];
                                  size_t sl = strlen(utf8);
                                  for (size_t k = 0; k < sl && k < 255; k++) {
                                    char ch = utf8[k];
                                    low[k] = (ch >= 'A' && ch <= 'Z') ? (char)(ch + 32) : ch;
                                  }
                                  low[sl < 255 ? sl : 255] = 0;
                                  char line[600];
                                  int ln = snprintf(line, sizeof(line), "%lu\t%s\t%s\t1", (unsigned long)pid, low, utf8);
                                  if (ln > 0 && (size_t)ln < sizeof(line)) {
                                    size_t wl = (size_t)ln;
                                    size_t need = used + wl + 2;
                                    if (need > cap) {
                                      size_t ncap = cap * 2;
                                      while (ncap < need) ncap *= 2;
                                      char *grown = (char *)realloc(out, ncap);
                                      if (grown) { out = grown; cap = ncap; } else { oom = 1; }
                                    }
                                    if (!oom && used + wl + 2 <= cap) {
                                      if (used > 0) out[used++] = '\n';
                                      memcpy(out + used, line, wl);
                                      used += wl;
                                      out[used] = 0;
                                    }
                                  }
                                }
                              }
                            }
                            CloseHandle(proc);
                          }
                        }
                      }
                      IAudioSessionControl2_Release(ctrl2);
                    }
                  }
                  IAudioSessionControl_Release(ctrl);
                }
              } else {
                has_unreadable = 1;
              }
              IAudioSessionEnumerator_Release(se);
            } else {
              has_unreadable = 1;
            }
            IAudioSessionManager2_Release(mgr);
          } else {
            has_unreadable = 1;
          }
          IMMDevice_Release(device);
        }
        /* Keep partial successes (readable meetings + incomplete marker) whenever at least one endpoint was
         * enumerated (or dev_count == 0). Return whole-probe error only when 0 endpoints could be opened or on OOM. */
        int can_return = !oom && (dev_count == 0 || endpoints_enumerated > 0);
        if (can_return && has_unreadable) {
          static const char marker[] = "0\t__probe_incomplete__\t__probe_incomplete__\t0";
          size_t wl = sizeof(marker) - 1;
          size_t need = used + wl + 2;
          if (need > cap) {
            size_t ncap = cap * 2;
            while (ncap < need) ncap *= 2;
            char *grown = (char *)realloc(out, ncap);
            if (grown) { out = grown; cap = ncap; } else { can_return = 0; }
          }
          if (can_return && used + wl + 2 <= cap) {
            if (used > 0) out[used++] = '\n';
            memcpy(out + used, marker, wl);
            used += wl;
            out[used] = 0;
          }
        }
        probe_ok = can_return;
      }
      IMMDeviceCollection_Release(collection);
    }
    IMMDeviceEnumerator_Release(enumerator);
  }
  if (need_uninit) CoUninitialize();
  if (!probe_ok) {
    free(out);
    *len = -1;
    return NULL;
  }
  *len = (long long)used;
  return out;
}

int comma_audio_open_voice(const char *device, int rate, int channels) {
  return comma_audio_open(device, rate, channels);
}

void comma_audio_abort_open(void) {}

void comma_audio_abort_voice_open(void) {}

void comma_audio_free(void *p) { free(p); }

/* --- Speaker playback (WinMM waveOut) ----------------------------------------------------------------------------- */

typedef struct {
  HWAVEOUT out;
  WAVEHDR hdr[COMMA_OUT_BUFFERS];
  short *data[COMMA_OUT_BUFFERS];
  int hdr_frames[COMMA_OUT_BUFFERS];
  int next;
  int buf_frames;
  int rate;
  int channels;
  int64_t completed_frames;
  CRITICAL_SECTION cs;
} comma_out_stream;

typedef struct {
  int state;
  int refs;
  comma_out_stream *st;
} comma_out_slot;

static comma_out_slot out_slots[COMMA_AUDIO_MAX + 1];

static comma_out_stream *out_acquire(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return NULL;
  ensure_sync();
  EnterCriticalSection(&out_table_cs);
  comma_out_stream *s = NULL;
  if (out_slots[h].state == SLOT_READY && out_slots[h].st) {
    out_slots[h].refs++;
    s = out_slots[h].st;
  }
  LeaveCriticalSection(&out_table_cs);
  return s;
}

static void out_release(int h) {
  EnterCriticalSection(&out_table_cs);
  if (out_slots[h].refs > 0) out_slots[h].refs--;
  if (out_slots[h].refs == 0 && out_slots[h].state == SLOT_CLOSING) {
    WakeAllConditionVariable(&out_table_cv);
  }
  LeaveCriticalSection(&out_table_cs);
}

static void out_reap_locked(comma_out_stream *s) {
  for (int i = 0; i < COMMA_OUT_BUFFERS; i++) {
    if (s->hdr_frames[i] > 0 && !(s->hdr[i].dwFlags & WHDR_INQUEUE)) {
      s->completed_frames += (int64_t)s->hdr_frames[i];
      s->hdr_frames[i] = 0;
    }
  }
}

static UINT out_device_id(const char *name) {
  if (!name || !name[0] || strcmp(name, "default") == 0) return WAVE_MAPPER;
  UINT n = waveOutGetNumDevs();
  for (UINT i = 0; i < n; i++) {
    WAVEOUTCAPSW caps;
    if (waveOutGetDevCapsW(i, &caps, sizeof(caps)) != MMSYSERR_NOERROR) continue;
    char buf[128];
    if (WideCharToMultiByte(CP_UTF8, 0, caps.szPname, -1, buf, sizeof(buf), NULL, NULL) > 0 && strcmp(buf, name) == 0) return i;
  }
  return WAVE_MAPPER;
}

static int try_reclaim_out_stream(comma_out_stream *s, int max_tries) {
  if (!s) return 1;
  MMRESULT rr = waveOutReset(s->out);
  int busy = (rr != MMSYSERR_NOERROR) ? 1 : 0;
  for (int i = 0; i < COMMA_OUT_BUFFERS; i++) {
    if (!s->data[i]) continue;
    MMRESULT ur = MMSYSERR_NOERROR;
    if (s->hdr[i].dwFlags & WHDR_PREPARED) {
      for (int t = 0; t < max_tries; t++) {
        if (!(s->hdr[i].dwFlags & WHDR_INQUEUE)) {
          ur = waveOutUnprepareHeader(s->out, &s->hdr[i], sizeof(WAVEHDR));
          if (ur != WAVERR_STILLPLAYING) break;
        } else {
          ur = WAVERR_STILLPLAYING;
        }
        if (t + 1 < max_tries) Sleep(5);
      }
    }
    if (ur == MMSYSERR_NOERROR) {
      free(s->data[i]);
      s->data[i] = NULL;
    } else {
      busy = 1;
    }
  }
  if (!busy) {
    MMRESULT cr = waveOutClose(s->out);
    if (cr == MMSYSERR_NOERROR) {
      DeleteCriticalSection(&s->cs);
      free(s);
      return 1;
    }
  }
  return 0;
}

static void sweep_retired_out_locked(void) {
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (out_slots[i].state == SLOT_RETIRED && out_slots[i].st) {
      if (try_reclaim_out_stream(out_slots[i].st, 1)) {
        out_slots[i].st = NULL;
        out_slots[i].state = SLOT_FREE;
      }
    }
  }
}

int comma_audio_out_open(const char *device, int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
  if (waveOutGetNumDevs() == 0) return COMMA_AUDIO_UNAVAILABLE;
  ensure_sync();
  int h = 0;
  EnterCriticalSection(&out_table_cs);
  sweep_retired_out_locked();
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (out_slots[i].state == SLOT_FREE) {
      out_slots[i].state = SLOT_OPENING;
      out_slots[i].refs = 0;
      out_slots[i].st = NULL;
      h = i;
      break;
    }
  }
  LeaveCriticalSection(&out_table_cs);
  if (!h) return COMMA_AUDIO_FAILED;

  comma_out_stream *s = (comma_out_stream *)calloc(1, sizeof(comma_out_stream));
  if (!s) {
    EnterCriticalSection(&out_table_cs);
    out_slots[h].state = SLOT_FREE;
    LeaveCriticalSection(&out_table_cs);
    return COMMA_AUDIO_FAILED;
  }
  s->rate = rate > 0 ? rate : 24000;
  s->channels = channels == 2 ? 2 : 1;
  s->buf_frames = s->rate / 50;
  if (s->buf_frames < 128) s->buf_frames = 128;
  InitializeCriticalSection(&s->cs);
  WAVEFORMATEX fmt;
  memset(&fmt, 0, sizeof(fmt));
  fmt.wFormatTag = WAVE_FORMAT_PCM;
  fmt.nChannels = (WORD)s->channels;
  fmt.nSamplesPerSec = (DWORD)s->rate;
  fmt.wBitsPerSample = 16;
  fmt.nBlockAlign = (WORD)(2 * s->channels);
  fmt.nAvgBytesPerSec = fmt.nSamplesPerSec * fmt.nBlockAlign;
  UINT dev = out_device_id(device);
  if (waveOutOpen(&s->out, dev, &fmt, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) {
    DeleteCriticalSection(&s->cs);
    free(s);
    EnterCriticalSection(&out_table_cs);
    out_slots[h].state = SLOT_FREE;
    LeaveCriticalSection(&out_table_cs);
    return COMMA_AUDIO_UNAVAILABLE;
  }
  DWORD bytes = (DWORD)s->buf_frames * fmt.nBlockAlign;
  for (int i = 0; i < COMMA_OUT_BUFFERS; i++) {
    s->data[i] = (short *)malloc(bytes);
    memset(&s->hdr[i], 0, sizeof(WAVEHDR));
    s->hdr[i].lpData = (LPSTR)s->data[i];
    s->hdr[i].dwBufferLength = bytes;
    if (!s->data[i] || waveOutPrepareHeader(s->out, &s->hdr[i], sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      int reclaimed = try_reclaim_out_stream(s, 40);
      EnterCriticalSection(&out_table_cs);
      out_slots[h].st = reclaimed ? NULL : s;
      out_slots[h].state = reclaimed ? SLOT_FREE : SLOT_RETIRED;
      LeaveCriticalSection(&out_table_cs);
      return COMMA_AUDIO_FAILED;
    }
  }
  EnterCriticalSection(&out_table_cs);
  out_slots[h].st = s;
  out_slots[h].state = SLOT_READY;
  LeaveCriticalSection(&out_table_cs);
  return h;
}

int comma_audio_out_write(int h, const short *samples, int frames) {
  if (!samples || frames <= 0) return COMMA_AUDIO_FAILED;
  comma_out_stream *s = out_acquire(h);
  if (!s) return COMMA_AUDIO_FAILED;
  EnterCriticalSection(&s->cs);
  out_reap_locked(s);
  int written = 0;
  while (written < frames) {
    int take = frames - written;
    if (take > s->buf_frames) take = s->buf_frames;
    int idx = s->next;
    WAVEHDR *hd = &s->hdr[idx];
    int waited = 0;
    while ((hd->dwFlags & WHDR_INQUEUE) && waited < 40) {
      LeaveCriticalSection(&s->cs);
      Sleep(2);
      EnterCriticalSection(&s->cs);
      waited += 2;
    }
    out_reap_locked(s);
    if (hd->dwFlags & WHDR_INQUEUE) break;
    DWORD bytes = (DWORD)(take * s->channels) * (DWORD)sizeof(short);
    memcpy(s->data[idx], samples + (written * s->channels), bytes);
    hd->dwBufferLength = bytes;
    if (waveOutWrite(s->out, hd, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      LeaveCriticalSection(&s->cs);
      out_release(h);
      return written > 0 ? written : COMMA_AUDIO_FAILED;
    }
    s->hdr_frames[idx] = take;
    written += take;
    s->next = (idx + 1) % COMMA_OUT_BUFFERS;
  }
  LeaveCriticalSection(&s->cs);
  out_release(h);
  return written;
}

int64_t comma_audio_out_completed(int h) {
  comma_out_stream *s = out_acquire(h);
  if (!s) return -1;
  EnterCriticalSection(&s->cs);
  out_reap_locked(s);
  int64_t c = s->completed_frames;
  LeaveCriticalSection(&s->cs);
  out_release(h);
  return c;
}

int comma_audio_out_clear(int h) {
  comma_out_stream *s = out_acquire(h);
  if (!s) return COMMA_AUDIO_FAILED;
  EnterCriticalSection(&s->cs);
  MMRESULT r = waveOutReset(s->out);
  for (int i = 0; i < COMMA_OUT_BUFFERS; i++) s->hdr_frames[i] = 0;
  s->completed_frames = 0;
  LeaveCriticalSection(&s->cs);
  out_release(h);
  return r == MMSYSERR_NOERROR ? 0 : COMMA_AUDIO_FAILED;
}

void comma_audio_out_close(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return;
  ensure_sync();
  EnterCriticalSection(&out_table_cs);
  if (out_slots[h].state != SLOT_READY || !out_slots[h].st) {
    LeaveCriticalSection(&out_table_cs);
    return;
  }
  comma_out_stream *s = out_slots[h].st;
  out_slots[h].state = SLOT_CLOSING;
  while (out_slots[h].refs > 0) {
    SleepConditionVariableCS(&out_table_cv, &out_table_cs, INFINITE);
  }
  out_slots[h].st = NULL;
  LeaveCriticalSection(&out_table_cs);

  int reclaimed = try_reclaim_out_stream(s, 100);
  EnterCriticalSection(&out_table_cs);
  out_slots[h].st = reclaimed ? NULL : s;
  out_slots[h].state = reclaimed ? SLOT_FREE : SLOT_RETIRED;
  sweep_retired_out_locked();
  LeaveCriticalSection(&out_table_cs);
}

char *comma_audio_out_devices(long long *len) {
  UINT n = waveOutGetNumDevs();
  size_t cap = 4096, used = 0;
  char *out = (char *)malloc(cap);
  if (!out) {
    *len = -1;
    return NULL;
  }
  out[0] = 0;
  for (UINT i = 0; i < n; i++) {
    WAVEOUTCAPSW caps;
    if (waveOutGetDevCapsW(i, &caps, sizeof(caps)) != MMSYSERR_NOERROR) continue;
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

int comma_audio_play_wav(const char *path) {
  if (!path || !*path) return 0;
  int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
  if (wlen <= 0) return 0;
  wchar_t *wp = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
  if (!wp) return 0;
  int ok = 0;
  if (MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, wlen) > 0) {
    for (int i = 0; wp[i]; i++) {
      if (wp[i] == L'/') wp[i] = L'\\';
    }
    ok = PlaySoundW(wp, NULL, SND_FILENAME | SND_SYNC | SND_NODEFAULT) ? 1 : 0;
  }
  free(wp);
  return ok;
}
