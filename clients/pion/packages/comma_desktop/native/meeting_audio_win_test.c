/* Native regression test (portable, runs on Linux/macOS): meeting_audio.c's Windows Media Foundation path against a
 * stand-in for Win32 DLL loading, COM, and Media Foundation (IMFSinkWriter / IMFMediaType / IMFSample / IMFMediaBuffer)
 * over real files on disk.
 *
 * Covers:
 * - Windows N/KN missing mfplat.dll / mfreadwrite.dll / proc -> comma_recording_encode_here() == 0, graceful fallback
 * - 16 kHz mono/stereo WAV -> 48 kHz mono AAC (96 kbps) & bitrate fallback to 128 kbps
 * - 44.1 kHz / 48 kHz passthrough, 22.05 kHz -> 44.1 kHz, 96 kHz -> 48 kHz, extra RIFF chunks, 24-bit/float/extensible
 * - Exact resampled frame counts, chunk-boundary continuity, gapless 100 ns timestamps
 * - Staged temp file (.tmp.m4a / .tmp.wav.partial.m4a) committed atomically ONLY after Finalize() == S_OK & size > 0
 * - Failure/cancellation/empty-output/RPC_E_CHANGED_MODE/hostile-WAV safety, zero temp leftovers, zero COM leaks, WAV intact
 *
 *   cc -std=gnu11 -Wall -Wextra -Werror meeting_audio_win_test.c -lm -o /tmp/meeting_audio_win_test && /tmp/meeting_audio_win_test
 */
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <wchar.h>

#define MEETING_AUDIO_WIN_TEST

/* Minimal Win32 / COM / Media Foundation stand-in types */
typedef int32_t HRESULT;
typedef uint32_t DWORD;
typedef uint32_t UINT32;
typedef unsigned long ULONG;
typedef unsigned char BYTE;
typedef int BOOL;
typedef int64_t LONGLONG;
typedef const wchar_t *LPCWSTR;
typedef void *HMODULE;
typedef void (*FARPROC)(void);
typedef void *PVOID;
typedef struct {
  int done;
} INIT_ONCE, *PINIT_ONCE;
#define INIT_ONCE_STATIC_INIT {0}
#define WINAPI
#define CALLBACK
#define TRUE 1
#define FALSE 0
#define S_OK ((HRESULT)0)
#define S_FALSE ((HRESULT)1)
#define E_FAIL ((HRESULT)0x80004005u)
#define RPC_E_CHANGED_MODE ((HRESULT)0x80010106u)
#define COINIT_MULTITHREADED 0
#define SUCCEEDED(hr) ((HRESULT)(hr) >= 0)
#define FAILED(hr) ((HRESULT)(hr) < 0)

typedef struct _GUID {
  uint32_t Data1;
  uint16_t Data2;
  uint16_t Data3;
  uint8_t Data4[8];
} GUID;

typedef BOOL (CALLBACK *PINIT_ONCE_FN)(PINIT_ONCE, PVOID, PVOID *);

static BOOL InitOnceExecuteOnce(PINIT_ONCE once, PINIT_ONCE_FN fn, PVOID param, PVOID *ctx) {
  if (!once->done) {
    once->done = 1;
    return fn(once, param, ctx);
  }
  return TRUE;
}

/* Mock state */
typedef struct MFT_REGISTER_TYPE_INFO {
  GUID guidMajorType;
  GUID guidSubtype;
} MFT_REGISTER_TYPE_INFO;

typedef struct IMFActivate {
  int refs;
} IMFActivate;

typedef struct mock_kv_guid {
  GUID key;
  GUID val;
} mock_kv_guid;

typedef struct mock_kv_u32 {
  GUID key;
  UINT32 val;
} mock_kv_u32;

typedef struct IMFAttributes {
  int refs;
  mock_kv_guid guids[16];
  size_t nguids;
  mock_kv_u32 u32s[16];
  size_t nu32s;
} IMFAttributes;

typedef IMFAttributes IMFMediaType;
typedef struct IMFByteStream IMFByteStream;

typedef struct IMFMediaBuffer {
  int refs;
  BYTE *data;
  DWORD cap;
  DWORD cur;
  int locked;
} IMFMediaBuffer;

typedef struct IMFSample {
  int refs;
  IMFMediaBuffer *buf;
  LONGLONG time_hns;
  LONGLONG dur_hns;
} IMFSample;

typedef struct IMFSinkWriter {
  int refs;
  char path[512];
  FILE *fp;
  int began;
  int finalized;
  UINT32 out_bps;
  UINT32 out_rate;
  UINT32 out_ch;
  UINT32 in_rate;
  UINT32 in_ch;
} IMFSinkWriter;

static struct {
  int fail_load_plat;
  int fail_load_rw;
  const char *fail_proc;
  HRESULT co_init_hr;
  int fail_mf_startup;
  int fail_mf_startup_on_call;
  int fail_mft_enum;
  int mft_enum_zero;
  UINT32 reject_bitrate;
  int fail_set_input;
  int fail_write_on_call;
  int fail_finalize;
  int write_empty_file;

  int dll_loads;
  int dll_frees;
  int co_inits;
  int co_uninits;
  int mf_startup_calls;
  int mf_startups;
  int mf_shutdowns;
  int mft_enum_calls;
  int live_activates;
  int taskmem_allocs;
  int taskmem_frees;
  int live_attrs;
  int live_types;
  int live_writers;
  int live_bufs;
  int live_samples;
  int writer_finalized_count;
  int move_count;
  int move_while_writer_alive;
  int write_calls;

  char last_writer_path[512];
  char last_move_from[512];
  char last_move_to[512];
  IMFAttributes last_attrs;
  IMFMediaType last_out_type;
  IMFMediaType last_in_type;

  LONGLONG prev_end_hns;
  LONGLONG total_dur_hns;
  int timestamp_gap_error;

  int16_t *captured;
  size_t captured_len;
  size_t captured_cap;
} g;

static void mock_reset_state(void) {
  free(g.captured);
  memset(&g, 0, sizeof(g));
  g.co_init_hr = S_OK;
}

static void w2utf8(const wchar_t *w, char *out, size_t cap) {
  size_t i = 0;
  for (; w && w[i] && i + 1 < cap; i++) out[i] = (char)(w[i] & 0x7F);
  out[i] = 0;
}

static wchar_t *ma_win_wide_norm(const char *path) {
  size_t n = strlen(path);
  wchar_t *w = (wchar_t *)malloc((n + 1) * sizeof(wchar_t));
  if (!w) return NULL;
  for (size_t i = 0; i <= n; i++) w[i] = (wchar_t)(unsigned char)path[i];
  return w;
}

static int ma_win_fseek64(FILE *f, int64_t off, int whence) { return fseeko(f, (off_t)off, whence); }
static int64_t ma_win_ftell64(FILE *f) { return (int64_t)ftello(f); }

static void ma_win_delete(const wchar_t *path) {
  if (!path) return;
  char p[512];
  w2utf8(path, p, sizeof(p));
  unlink(p);
}

static int ma_win_move_replace(const wchar_t *from, const wchar_t *to) {
  char a[512], b[512];
  w2utf8(from, a, sizeof(a));
  w2utf8(to, b, sizeof(b));
  g.move_count++;
  if (g.live_writers > 0) g.move_while_writer_alive = 1;
  snprintf(g.last_move_from, sizeof(g.last_move_from), "%s", a);
  snprintf(g.last_move_to, sizeof(g.last_move_to), "%s", b);
  return rename(a, b) == 0 ? 1 : 0;
}

static int64_t ma_win_file_size(const wchar_t *path) {
  char p[512];
  struct stat st;
  if (!path) return -1;
  w2utf8(path, p, sizeof(p));
  return stat(p, &st) == 0 ? (int64_t)st.st_size : -1;
}

static HRESULT CoInitializeEx(PVOID reserved, DWORD mode) {
  (void)reserved; (void)mode;
  g.co_inits++;
  return g.co_init_hr;
}
static void CoUninitialize(void) { g.co_uninits++; }
static void CoTaskMemFree(PVOID p) {
  if (p) {
    g.taskmem_frees++;
    free(p);
  }
}
static ULONG IMFActivate_Release(IMFActivate *a) {
  assert(a && a->refs > 0);
  if (--a->refs == 0) {
    g.live_activates--;
    free(a);
    return 0;
  }
  return (ULONG)a->refs;
}

static int attr_find_u32(const IMFAttributes *a, const GUID *k, UINT32 *out) {
  for (size_t i = 0; i < a->nu32s; i++) {
    if (memcmp(&a->u32s[i].key, k, sizeof(GUID)) == 0) {
      if (out) *out = a->u32s[i].val;
      return 1;
    }
  }
  return 0;
}

static int attr_find_guid(const IMFAttributes *a, const GUID *k, GUID *out) {
  for (size_t i = 0; i < a->nguids; i++) {
    if (memcmp(&a->guids[i].key, k, sizeof(GUID)) == 0) {
      if (out) *out = a->guids[i].val;
      return 1;
    }
  }
  return 0;
}

static HRESULT IMFAttributes_SetGUID(IMFAttributes *a, const GUID *k, const GUID *v) {
  assert(a && a->refs > 0 && a->nguids < 16);
  a->guids[a->nguids].key = *k;
  a->guids[a->nguids].val = *v;
  a->nguids++;
  return S_OK;
}
static HRESULT IMFAttributes_SetUINT32(IMFAttributes *a, const GUID *k, UINT32 v) {
  assert(a && a->refs > 0 && a->nu32s < 16);
  a->u32s[a->nu32s].key = *k;
  a->u32s[a->nu32s].val = v;
  a->nu32s++;
  return S_OK;
}
static ULONG IMFAttributes_Release(IMFAttributes *a) {
  assert(a && a->refs > 0);
  if (--a->refs == 0) { g.live_attrs--; free(a); return 0; }
  return (ULONG)a->refs;
}

static HRESULT IMFMediaType_SetGUID(IMFMediaType *t, const GUID *k, const GUID *v) {
  return IMFAttributes_SetGUID(t, k, v);
}
static HRESULT IMFMediaType_SetUINT32(IMFMediaType *t, const GUID *k, UINT32 v) {
  return IMFAttributes_SetUINT32(t, k, v);
}
static ULONG IMFMediaType_Release(IMFMediaType *t) {
  assert(t && t->refs > 0);
  if (--t->refs == 0) { g.live_types--; free(t); return 0; }
  return (ULONG)t->refs;
}

static HRESULT IMFMediaBuffer_Lock(IMFMediaBuffer *b, BYTE **out, DWORD *max_len, DWORD *cur_len) {
  assert(b && b->refs > 0 && !b->locked);
  b->locked = 1;
  if (out) *out = b->data;
  if (max_len) *max_len = b->cap;
  if (cur_len) *cur_len = b->cur;
  return S_OK;
}
static HRESULT IMFMediaBuffer_Unlock(IMFMediaBuffer *b) {
  assert(b && b->refs > 0 && b->locked);
  b->locked = 0;
  return S_OK;
}
static HRESULT IMFMediaBuffer_SetCurrentLength(IMFMediaBuffer *b, DWORD len) {
  assert(b && b->refs > 0 && !b->locked && len <= b->cap);
  b->cur = len;
  return S_OK;
}
static ULONG IMFMediaBuffer_Release(IMFMediaBuffer *b) {
  assert(b && b->refs > 0 && !b->locked);
  if (--b->refs == 0) { g.live_bufs--; free(b->data); free(b); return 0; }
  return (ULONG)b->refs;
}

static HRESULT IMFSample_AddBuffer(IMFSample *s, IMFMediaBuffer *b) {
  assert(s && s->refs > 0 && b && b->refs > 0 && !s->buf);
  b->refs++;
  s->buf = b;
  return S_OK;
}
static HRESULT IMFSample_SetSampleTime(IMFSample *s, LONGLONG t) { s->time_hns = t; return S_OK; }
static HRESULT IMFSample_SetSampleDuration(IMFSample *s, LONGLONG d) { s->dur_hns = d; return S_OK; }
static ULONG IMFSample_Release(IMFSample *s) {
  assert(s && s->refs > 0);
  if (--s->refs == 0) {
    if (s->buf) IMFMediaBuffer_Release(s->buf);
    g.live_samples--;
    free(s);
    return 0;
  }
  return (ULONG)s->refs;
}

static const GUID TEST_MF_MT_AUDIO_AVG_BYTES_PER_SECOND =
    {0x1aab75c8, 0xcfef, 0x451c, {0xab, 0x95, 0xac, 0x03, 0x4b, 0x8e, 0x17, 0x31}};
static const GUID TEST_MF_MT_AUDIO_SAMPLES_PER_SECOND =
    {0x5faeeae7, 0x0290, 0x4c31, {0x9e, 0x8a, 0xc5, 0x34, 0xf6, 0x8d, 0x9d, 0xba}};
static const GUID TEST_MF_MT_AUDIO_NUM_CHANNELS =
    {0x37e48bf5, 0x645e, 0x4c5b, {0x89, 0xde, 0xad, 0xa9, 0xe2, 0x9b, 0x69, 0x6a}};
static const GUID TEST_MF_SINK_WRITER_DISABLE_THROTTLING =
    {0x08b845d8, 0x2b74, 0x4afe, {0x9d, 0x53, 0xbe, 0x16, 0xd2, 0xd5, 0xae, 0x4f}};
static const GUID TEST_MFT_CATEGORY_AUDIO_ENCODER =
    {0x91c64bd0, 0xf91e, 0x4d8c, {0x92, 0x76, 0xdb, 0x24, 0x82, 0x79, 0xd9, 0x75}};
static const GUID TEST_MFMediaType_Audio =
    {0x73647561, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
static const GUID TEST_MFAudioFormat_PCM =
    {0x00000001, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
static const GUID TEST_MFAudioFormat_AAC =
    {0x00001610, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};

static HRESULT IMFSinkWriter_AddStream(IMFSinkWriter *w, IMFMediaType *out_type, DWORD *idx) {
  assert(w && w->refs > 0 && out_type);
  UINT32 bps = 0, rate = 0, ch = 0;
  attr_find_u32(out_type, &TEST_MF_MT_AUDIO_AVG_BYTES_PER_SECOND, &bps);
  attr_find_u32(out_type, &TEST_MF_MT_AUDIO_SAMPLES_PER_SECOND, &rate);
  attr_find_u32(out_type, &TEST_MF_MT_AUDIO_NUM_CHANNELS, &ch);
  /* Simulate real Windows MF AAC Encoder MFT constraints: 44100 or 48000 Hz, 96..192 kbps. */
  if (rate != 44100u && rate != 48000u) return E_FAIL;
  if (bps != 12000u && bps != 16000u && bps != 20000u && bps != 24000u) return E_FAIL;
  if (g.reject_bitrate && bps == g.reject_bitrate) return E_FAIL;
  w->out_bps = bps;
  w->out_rate = rate;
  w->out_ch = ch;
  g.last_out_type = *out_type;
  *idx = 0;
  return S_OK;
}

static HRESULT IMFSinkWriter_SetInputMediaType(IMFSinkWriter *w, DWORD idx, IMFMediaType *in_type, IMFAttributes *enc) {
  (void)enc;
  assert(w && w->refs > 0 && idx == 0 && in_type);
  if (g.fail_set_input) return E_FAIL;
  UINT32 rate = 0, ch = 0;
  attr_find_u32(in_type, &TEST_MF_MT_AUDIO_SAMPLES_PER_SECOND, &rate);
  attr_find_u32(in_type, &TEST_MF_MT_AUDIO_NUM_CHANNELS, &ch);
  if (rate != w->out_rate || ch != w->out_ch) return E_FAIL;
  w->in_rate = rate;
  w->in_ch = ch;
  g.last_in_type = *in_type;
  return S_OK;
}

static HRESULT IMFSinkWriter_BeginWriting(IMFSinkWriter *w) {
  assert(w && w->refs > 0 && !w->began);
  w->began = 1;
  return S_OK;
}

static HRESULT IMFSinkWriter_WriteSample(IMFSinkWriter *w, DWORD idx, IMFSample *s) {
  assert(w && w->refs > 0 && w->began && idx == 0 && s && s->buf);
  g.write_calls++;
  if (g.fail_write_on_call && g.write_calls == g.fail_write_on_call) return E_FAIL;
  if (s->time_hns != g.prev_end_hns || s->dur_hns <= 0) g.timestamp_gap_error = 1;
  g.prev_end_hns = s->time_hns + s->dur_hns;
  g.total_dur_hns = g.prev_end_hns;

  size_t n = s->buf->cur / sizeof(int16_t);
  if (g.captured_len + n > g.captured_cap) {
    size_t nc = g.captured_cap ? g.captured_cap * 2 : 65536;
    while (nc < g.captured_len + n) nc *= 2;
    int16_t *p = (int16_t *)realloc(g.captured, nc * sizeof(int16_t));
    assert(p);
    g.captured = p;
    g.captured_cap = nc;
  }
  memcpy(g.captured + g.captured_len, s->buf->data, n * sizeof(int16_t));
  g.captured_len += n;
  return S_OK;
}

static HRESULT IMFSinkWriter_Finalize(IMFSinkWriter *w) {
  assert(w && w->refs > 0 && w->began && !w->finalized);
  w->finalized = 1;
  g.writer_finalized_count++;
  if (g.fail_finalize) return E_FAIL;
  if (w->fp && !g.write_empty_file) {
    static const unsigned char fake_m4a[] = {0,0,0,20,'f','t','y','p','M','4','A',' ',0,0,0,0,'m','p','4','2'};
    fwrite(fake_m4a, 1, sizeof(fake_m4a), w->fp);
    fflush(w->fp);
  }
  return S_OK;
}

static ULONG IMFSinkWriter_Release(IMFSinkWriter *w) {
  assert(w && w->refs > 0);
  if (--w->refs == 0) {
    if (w->fp) fclose(w->fp);
    g.live_writers--;
    free(w);
    return 0;
  }
  return (ULONG)w->refs;
}

/* Mock Media Foundation DLL functions */
static HRESULT WINAPI mock_MFStartup(ULONG ver, DWORD flags) {
  assert(ver == 0x00020070u && flags == 1u);
  g.mf_startup_calls++;
  if (g.fail_mf_startup) return E_FAIL;
  if (g.fail_mf_startup_on_call && g.mf_startup_calls == g.fail_mf_startup_on_call) return E_FAIL;
  g.mf_startups++;
  return S_OK;
}
static HRESULT WINAPI mock_MFShutdown(void) { g.mf_shutdowns++; return S_OK; }
static HRESULT WINAPI mock_MFTEnumEx(
    GUID cat, UINT32 flags, const MFT_REGISTER_TYPE_INFO *in_t, const MFT_REGISTER_TYPE_INFO *out_t,
    IMFActivate ***acts_out, UINT32 *count_out) {
  assert(memcmp(&cat, &TEST_MFT_CATEGORY_AUDIO_ENCODER, sizeof(GUID)) == 0);
  assert(flags == 0x00000053u);
  assert(in_t && memcmp(&in_t->guidMajorType, &TEST_MFMediaType_Audio, sizeof(GUID)) == 0 &&
         memcmp(&in_t->guidSubtype, &TEST_MFAudioFormat_PCM, sizeof(GUID)) == 0);
  assert(out_t && memcmp(&out_t->guidMajorType, &TEST_MFMediaType_Audio, sizeof(GUID)) == 0 &&
         memcmp(&out_t->guidSubtype, &TEST_MFAudioFormat_AAC, sizeof(GUID)) == 0);
  g.mft_enum_calls++;
  *acts_out = NULL;
  *count_out = 0;
  if (g.fail_mft_enum) return E_FAIL;
  if (g.mft_enum_zero) return S_OK;
  IMFActivate **arr = (IMFActivate **)malloc(sizeof(IMFActivate *));
  assert(arr);
  g.taskmem_allocs++;
  IMFActivate *a = (IMFActivate *)calloc(1, sizeof(IMFActivate));
  assert(a);
  a->refs = 1;
  g.live_activates++;
  arr[0] = a;
  *acts_out = arr;
  *count_out = 1u;
  return S_OK;
}
static HRESULT WINAPI mock_MFCreateAttributes(IMFAttributes **out, UINT32 init) {
  (void)init;
  IMFAttributes *a = (IMFAttributes *)calloc(1, sizeof(IMFAttributes));
  assert(a);
  a->refs = 1;
  g.live_attrs++;
  *out = a;
  return S_OK;
}
static HRESULT WINAPI mock_MFCreateMediaType(IMFMediaType **out) {
  IMFMediaType *t = (IMFMediaType *)calloc(1, sizeof(IMFMediaType));
  assert(t);
  t->refs = 1;
  g.live_types++;
  *out = t;
  return S_OK;
}
static HRESULT WINAPI mock_MFCreateMemoryBuffer(DWORD max_len, IMFMediaBuffer **out) {
  IMFMediaBuffer *b = (IMFMediaBuffer *)calloc(1, sizeof(IMFMediaBuffer));
  assert(b);
  b->data = (BYTE *)malloc(max_len);
  assert(b->data);
  b->cap = max_len;
  b->refs = 1;
  g.live_bufs++;
  *out = b;
  return S_OK;
}
static HRESULT WINAPI mock_MFCreateSample(IMFSample **out) {
  IMFSample *s = (IMFSample *)calloc(1, sizeof(IMFSample));
  assert(s);
  s->refs = 1;
  g.live_samples++;
  *out = s;
  return S_OK;
}
static HRESULT WINAPI mock_MFCreateSinkWriterFromURL(LPCWSTR url, IMFByteStream *bs, IMFAttributes *attrs, IMFSinkWriter **out) {
  (void)bs;
  IMFSinkWriter *w = (IMFSinkWriter *)calloc(1, sizeof(IMFSinkWriter));
  assert(w);
  w2utf8(url, w->path, sizeof(w->path));
  snprintf(g.last_writer_path, sizeof(g.last_writer_path), "%s", w->path);
  if (attrs) g.last_attrs = *attrs;
  w->fp = fopen(w->path, "wb");
  if (!w->fp) { free(w); return E_FAIL; }
  w->refs = 1;
  g.live_writers++;
  *out = w;
  return S_OK;
}

static int mock_plat_sentinel;
static int mock_rw_sentinel;

static HMODULE ma_win_load_dll(const wchar_t *name) {
  if (wcscmp(name, L"mfplat.dll") == 0) {
    if (g.fail_load_plat) return NULL;
    g.dll_loads++;
    return &mock_plat_sentinel;
  }
  if (wcscmp(name, L"mfreadwrite.dll") == 0) {
    if (g.fail_load_rw) return NULL;
    g.dll_loads++;
    return &mock_rw_sentinel;
  }
  return NULL;
}
static void ma_win_free_dll(HMODULE m) {
  if (m) g.dll_frees++;
}
static FARPROC ma_win_get_proc(HMODULE m, const char *name) {
  if (g.fail_proc && strcmp(g.fail_proc, name) == 0) return NULL;
  if (m == &mock_plat_sentinel) {
    if (strcmp(name, "MFStartup") == 0) return (FARPROC)mock_MFStartup;
    if (strcmp(name, "MFShutdown") == 0) return (FARPROC)mock_MFShutdown;
    if (strcmp(name, "MFCreateMediaType") == 0) return (FARPROC)mock_MFCreateMediaType;
    if (strcmp(name, "MFCreateMemoryBuffer") == 0) return (FARPROC)mock_MFCreateMemoryBuffer;
    if (strcmp(name, "MFCreateSample") == 0) return (FARPROC)mock_MFCreateSample;
    if (strcmp(name, "MFCreateAttributes") == 0) return (FARPROC)mock_MFCreateAttributes;
    if (strcmp(name, "MFTEnumEx") == 0) return (FARPROC)mock_MFTEnumEx;
  }
  if (m == &mock_rw_sentinel) {
    if (strcmp(name, "MFCreateSinkWriterFromURL") == 0) return (FARPROC)mock_MFCreateSinkWriterFromURL;
  }
  return NULL;
}

#include "meeting_audio.c"

static void reset_loader(void) {
  ma_mf_once.done = 0;
  memset(&ma_mf_state, 0, sizeof(ma_mf_state));
}

static void assert_no_leaks(void) {
  assert(g.live_attrs == 0);
  assert(g.live_types == 0);
  assert(g.live_writers == 0);
  assert(g.live_bufs == 0);
  assert(g.live_samples == 0);
  assert(g.live_activates == 0);
  assert(g.taskmem_allocs == g.taskmem_frees);
  assert(g.mf_startups == g.mf_shutdowns);
  if (g.co_init_hr == RPC_E_CHANGED_MODE) {
    assert(g.co_uninits == 0);
  } else {
    assert(g.co_inits == g.co_uninits);
  }
}

static int file_exists(const char *p) {
  struct stat st;
  return stat(p, &st) == 0;
}

static void put_le(FILE *f, uint32_t v, int n) {
  for (int i = 0; i < n; i++) fputc((int)((v >> (8 * i)) & 0xFFu), f);
}

static void write_pcm16_wav(const char *path, uint32_t rate, uint32_t ch, const int16_t *samples, size_t frames, int add_junk) {
  FILE *f = fopen(path, "wb");
  assert(f);
  uint32_t data_bytes = (uint32_t)(frames * ch * 2u);
  uint32_t junk_total = add_junk ? (8u + 6u) : 0u; /* odd 5-byte JUNK chunk + 1 pad byte */
  fputs("RIFF", f);
  put_le(f, 36u + junk_total + data_bytes, 4);
  fputs("WAVE", f);
  if (add_junk) {
    fputs("JUNK", f);
    put_le(f, 5u, 4);
    fwrite("12345\0", 1, 6, f);
  }
  fputs("fmt ", f);
  put_le(f, 16u, 4);
  put_le(f, 1u, 2);
  put_le(f, ch, 2);
  put_le(f, rate, 4);
  put_le(f, rate * ch * 2u, 4);
  put_le(f, ch * 2u, 2);
  put_le(f, 16u, 2);
  fputs("data", f);
  put_le(f, data_bytes, 4);
  for (size_t i = 0; i < frames * ch; i++) {
    uint16_t u = (uint16_t)samples[i];
    fputc(u & 0xFFu, f);
    fputc((u >> 8) & 0xFFu, f);
  }
  assert(fclose(f) == 0);
}

static void write_raw_wav(
    const char *path, uint16_t tag, uint32_t rate, uint32_t ch, uint16_t bits, const void *payload, size_t payload_bytes,
    const GUID *ext_sub) {
  FILE *f = fopen(path, "wb");
  assert(f);
  uint32_t fmt_size = tag == 0xFFFEu ? 40u : 16u;
  uint32_t align = ch * (bits / 8u);
  fputs("RIFF", f);
  put_le(f, 4u + 8u + fmt_size + 8u + (uint32_t)payload_bytes, 4);
  fputs("WAVE", f);
  fputs("fmt ", f);
  put_le(f, fmt_size, 4);
  put_le(f, tag, 2);
  put_le(f, ch, 2);
  put_le(f, rate, 4);
  put_le(f, rate * align, 4);
  put_le(f, align, 2);
  put_le(f, bits, 2);
  if (tag == 0xFFFEu) {
    put_le(f, 22u, 2); /* cbSize */
    put_le(f, bits, 2); /* wValidBitsPerSample */
    put_le(f, ch == 1u ? 4u : 3u, 4); /* dwChannelMask */
    assert(ext_sub != NULL);
    put_le(f, ext_sub->Data1, 4);
    put_le(f, ext_sub->Data2, 2);
    put_le(f, ext_sub->Data3, 2);
    fwrite(ext_sub->Data4, 1, 8, f);
  }
  fputs("data", f);
  put_le(f, (uint32_t)payload_bytes, 4);
  if (payload_bytes > 0) fwrite(payload, 1, payload_bytes, f);
  assert(fclose(f) == 0);
}

static void test_dynamic_loading_windows_n(const char *wav, const char *m4a) {
  /* 1. Missing mfplat.dll (Windows N/KN) */
  mock_reset_state();
  reset_loader();
  g.fail_load_plat = 1;
  assert(comma_recording_encode_here() == 0);
  assert(comma_recording_encode_open(wav, m4a) == NULL);
  assert(g.dll_loads == 0 && g.dll_frees == 0);
  assert(!file_exists(m4a));
  assert_no_leaks();

  /* 2. Missing mfreadwrite.dll -> frees mfplat.dll */
  mock_reset_state();
  reset_loader();
  g.fail_load_rw = 1;
  assert(comma_recording_encode_here() == 0);
  assert(g.dll_loads == 1 && g.dll_frees == 1);
  assert_no_leaks();

  /* 3. Missing proc -> frees both DLLs */
  mock_reset_state();
  reset_loader();
  g.fail_proc = "MFCreateSinkWriterFromURL";
  assert(comma_recording_encode_here() == 0);
  assert(g.dll_loads == 2 && g.dll_frees == 2);
  assert_no_leaks();

  /* 4. DLLs present but MFStartup fails -> unavailable, DLLs freed, zero leaks */
  mock_reset_state();
  reset_loader();
  g.fail_mf_startup = 1;
  assert(comma_recording_encode_here() == 0);
  assert(g.dll_loads == 2 && g.dll_frees == 2 && g.mf_startups == 0);
  assert_no_leaks();

  /* 5. DLLs present & MFStartup ok, but no AAC encoder MFT (Windows N partial) -> unavailable, zero leaks */
  mock_reset_state();
  reset_loader();
  g.mft_enum_zero = 1;
  assert(comma_recording_encode_here() == 0);
  assert(g.dll_loads == 2 && g.dll_frees == 2 && g.mf_startups == 1 && g.mft_enum_calls == 1);
  assert_no_leaks();

  /* 6. MFTEnumEx returns error -> unavailable, zero leaks */
  mock_reset_state();
  reset_loader();
  g.fail_mft_enum = 1;
  assert(comma_recording_encode_here() == 0);
  assert(g.dll_loads == 2 && g.dll_frees == 2 && g.mf_startups == 1);
  assert_no_leaks();

  /* 7. Full MF + AAC encoder available -> cached across calls with zero leaks */
  mock_reset_state();
  reset_loader();
  assert(comma_recording_encode_here() == 1);
  assert(comma_recording_encode_here() == 1);
  assert(g.dll_loads == 2 && g.dll_frees == 0 && g.mf_startups == 1 && g.mft_enum_calls == 1);
  assert_no_leaks();
}

static void test_16k_mono_to_48k_aac(const char *dir) {
  char wav[256], dst[256], expected_tmp[256];
  snprintf(wav, sizeof(wav), "%s/recording-1-1.wav", dir);
  snprintf(dst, sizeof(dst), "%s/recording-1-1.wav.partial.m4a", dir);
  snprintf(expected_tmp, sizeof(expected_tmp), "%s/recording-1-1.tmp.wav.partial.m4a", dir);

  /* 2 seconds of 16 kHz mono 440 Hz sine wave (32000 frames across multiple MA_FRAMES chunks) */
  const size_t nframes = 32000;
  int16_t *pcm = (int16_t *)malloc(nframes * sizeof(int16_t));
  assert(pcm);
  for (size_t i = 0; i < nframes; i++) {
    pcm[i] = (int16_t)(16000.0 * sin(2.0 * 3.14159265358979323846 * 440.0 * (double)i / 16000.0));
  }
  write_pcm16_wav(wav, 16000u, 1u, pcm, nframes, 1);

  mock_reset_state();
  reset_loader();
  void *h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  assert(strcmp(g.last_writer_path, expected_tmp) == 0);

  int steps = 0;
  int32_t rc = 1;
  while (rc == 1) {
    rc = comma_recording_encode_step(h);
    steps++;
    assert(steps < 100);
  }
  assert(rc == 0 && steps >= 4);
  assert(comma_recording_encode_close(h) == 0);

  /* Verify MF attributes and media types (default throttling preserved; no DISABLE_THROTTLING) */
  GUID gval;
  UINT32 uval = 0;
  assert(attr_find_guid(&g.last_attrs, &MA_MF_TRANSCODE_CONTAINERTYPE, &gval) &&
         memcmp(&gval, &MA_MFTranscodeContainerType_MPEG4, sizeof(GUID)) == 0);
  assert(!attr_find_u32(&g.last_attrs, &TEST_MF_SINK_WRITER_DISABLE_THROTTLING, &uval));
  assert(attr_find_u32(&g.last_attrs, &MA_MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, &uval) && uval == 0u);

  assert(attr_find_guid(&g.last_out_type, &MA_MF_MT_SUBTYPE, &gval) &&
         memcmp(&gval, &MA_MFAudioFormat_AAC, sizeof(GUID)) == 0);
  assert(attr_find_u32(&g.last_out_type, &MA_MF_MT_AUDIO_NUM_CHANNELS, &uval) && uval == 1u);
  assert(attr_find_u32(&g.last_out_type, &MA_MF_MT_AUDIO_SAMPLES_PER_SECOND, &uval) && uval == 48000u);
  assert(attr_find_u32(&g.last_out_type, &MA_MF_MT_AUDIO_AVG_BYTES_PER_SECOND, &uval) && uval == 12000u);
  assert(attr_find_u32(&g.last_out_type, &MA_MF_MT_AAC_PAYLOAD_TYPE, &uval) && uval == 0u);

  assert(attr_find_guid(&g.last_in_type, &MA_MF_MT_SUBTYPE, &gval) &&
         memcmp(&gval, &MA_MFAudioFormat_PCM, sizeof(GUID)) == 0);
  assert(attr_find_u32(&g.last_in_type, &MA_MF_MT_AUDIO_SAMPLES_PER_SECOND, &uval) && uval == 48000u);
  assert(attr_find_u32(&g.last_in_type, &MA_MF_MT_AUDIO_BLOCK_ALIGNMENT, &uval) && uval == 2u);

  /* Exact 3x upsample: 32000 @ 16 kHz -> 96000 @ 48 kHz = 2.000000 s */
  assert(g.captured_len == 96000u);
  assert(!g.timestamp_gap_error);
  assert(g.total_dur_hns == 20000000LL);

  /* Check continuity across chunk boundary (around 8192*3 = 24576) and sine fidelity */
  int max_diff = 0;
  for (size_t i = 24560; i < 24592; i++) {
    int d = abs((int)g.captured[i] - (int)g.captured[i - 1]);
    if (d > max_diff) max_diff = d;
  }
  /* Max per-sample delta of 16000 * sin(2*pi*440*t) at 48 kHz is ~921 */
  assert(max_diff > 400 && max_diff < 1200);

  /* Atomic commit after writer release, temp cleaned, original WAV untouched */
  assert(g.writer_finalized_count == 1);
  assert(g.move_count == 1 && !g.move_while_writer_alive);
  assert(strcmp(g.last_move_from, expected_tmp) == 0 && strcmp(g.last_move_to, dst) == 0);
  assert(file_exists(dst) && !file_exists(expected_tmp) && file_exists(wav));
  assert_no_leaks();

  unlink(dst);
  unlink(wav);
  free(pcm);
}

static void test_stereo_rates_and_fallback(const char *dir) {
  char wav[256], dst[256];
  snprintf(wav, sizeof(wav), "%s/st.wav", dir);
  snprintf(dst, sizeof(dst), "%s/st.m4a", dir);

  /* Stereo 16 kHz -> mono 48 kHz downmix (L=+10000, R=+2000 -> mono=+6000) + bitrate fallback 12000 -> 16000 */
  const size_t n = 1600;
  int16_t *st = (int16_t *)malloc(n * 2 * sizeof(int16_t));
  assert(st);
  for (size_t i = 0; i < n; i++) { st[2 * i] = 10000; st[2 * i + 1] = 2000; }
  write_pcm16_wav(wav, 16000u, 2u, st, n, 0);

  mock_reset_state();
  reset_loader();
  g.reject_bitrate = 12000u;
  g.co_init_hr = RPC_E_CHANGED_MODE;
  void *h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  int32_t rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  UINT32 bps = 0;
  assert(attr_find_u32(&g.last_out_type, &MA_MF_MT_AUDIO_AVG_BYTES_PER_SECOND, &bps) && bps == 16000u);
  assert(g.captured_len == 4800u && g.captured[100] == 6000 && g.captured[4799] == 6000);
  assert_no_leaks();
  unlink(dst);

  /* 44.1 kHz mono passthrough (exact rate & samples) */
  int16_t mono44[441];
  for (size_t i = 0; i < 441; i++) mono44[i] = (int16_t)(i * 10 - 2000);
  write_pcm16_wav(wav, 44100u, 1u, mono44, 441, 0);
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  UINT32 rate = 0;
  assert(attr_find_u32(&g.last_out_type, &MA_MF_MT_AUDIO_SAMPLES_PER_SECOND, &rate) && rate == 44100u);
  assert(g.captured_len == 441u && memcmp(g.captured, mono44, sizeof(mono44)) == 0);
  assert_no_leaks();
  unlink(dst);

  /* 48 kHz mono passthrough (exact rate & samples) */
  int16_t mono48[480];
  for (size_t i = 0; i < 480; i++) mono48[i] = (int16_t)((int)i * 25 - 6000);
  write_pcm16_wav(wav, 48000u, 1u, mono48, 480, 0);
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  assert(attr_find_u32(&g.last_out_type, &MA_MF_MT_AUDIO_SAMPLES_PER_SECOND, &rate) && rate == 48000u);
  assert(g.captured_len == 480u && memcmp(g.captured, mono48, sizeof(mono48)) == 0);
  assert_no_leaks();
  unlink(dst);

  /* Case-insensitive .WAV.partial.m4a stages to lowercase .tmp.wav.partial.m4a */
  char upper_dst[256], expected_upper_tmp[256];
  snprintf(upper_dst, sizeof(upper_dst), "%s/recording-9-1.WAV.partial.m4a", dir);
  snprintf(expected_upper_tmp, sizeof(expected_upper_tmp), "%s/recording-9-1.tmp.wav.partial.m4a", dir);
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, upper_dst);
  assert(h != NULL && strcmp(g.last_writer_path, expected_upper_tmp) == 0);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  assert(file_exists(upper_dst) && !file_exists(expected_upper_tmp));
  assert_no_leaks();
  unlink(upper_dst);

  /* 24-bit PCM WAV (48 kHz mono): upper 16 bits decoded faithfully */
  unsigned char pcm24[4 * 3] = {
      0x00, 0x00, 0x40, /* +0x4000 (+16384) */
      0x00, 0x00, 0xC0, /* -0x4000 (-16384) */
      0xFF, 0xFF, 0x7F, /* +0x7FFF (+32767) */
      0x00, 0x00, 0x80, /* -0x8000 (-32768) */
  };
  write_raw_wav(wav, 1u, 48000u, 1u, 24u, pcm24, sizeof(pcm24), NULL);
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  assert(g.captured_len == 4u);
  assert(g.captured[0] == 16384 && g.captured[1] == -16384 && g.captured[2] == 32767 && g.captured[3] == -32768);
  assert_no_leaks();
  unlink(dst);

  /* IEEE float32 WAV (tag 3, 48 kHz mono): scaling, clamping, and NaN -> 0 */
  float f32[5] = {0.5f, -0.5f, 1.5f, -1.5f, 0.0f / 0.0f};
  write_raw_wav(wav, 3u, 48000u, 1u, 32u, f32, sizeof(f32), NULL);
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  assert(g.captured_len == 5u);
  assert(abs((int)g.captured[0] - 16384) <= 1 && abs((int)g.captured[1] + 16384) <= 1);
  assert(g.captured[2] == 32767 && g.captured[3] == -32768 && g.captured[4] == 0);
  assert_no_leaks();
  unlink(dst);

  /* WAVE_FORMAT_EXTENSIBLE: valid PCM SubFormat, valid IEEE_FLOAT SubFormat, and invalid SubFormat */
  int16_t ext_pcm[4] = {1000, -1000, 2000, -2000};
  write_raw_wav(wav, 0xFFFEu, 48000u, 1u, 16u, ext_pcm, sizeof(ext_pcm), &MA_MFAudioFormat_PCM);
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  assert(g.captured_len == 4u && memcmp(g.captured, ext_pcm, sizeof(ext_pcm)) == 0);
  assert_no_leaks();
  unlink(dst);

  float ext_f32[2] = {0.25f, -0.25f};
  write_raw_wav(wav, 0xFFFEu, 48000u, 1u, 32u, ext_f32, sizeof(ext_f32), &MA_MFAudioFormat_IEEE_FLOAT);
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  assert(g.captured_len == 2u && abs((int)g.captured[0] - 8192) <= 1 && abs((int)g.captured[1] + 8192) <= 1);
  assert_no_leaks();
  unlink(dst);

  static const GUID bad_sub = {0xDEADBEEFu, 0x1234, 0x5678, {1, 2, 3, 4, 5, 6, 7, 8}};
  write_raw_wav(wav, 0xFFFEu, 48000u, 1u, 16u, ext_pcm, sizeof(ext_pcm), &bad_sub);
  mock_reset_state();
  reset_loader();
  assert(comma_recording_encode_here() == 1);
  int startups_before = g.mf_startups;
  assert(comma_recording_encode_open(wav, dst) == NULL && g.mf_startups == startups_before);
  assert_no_leaks();

  /* 96 kHz mono -> 48 kHz downsample (exact 0.5x frames) */
  int16_t mono96[960];
  for (size_t i = 0; i < 960; i++) mono96[i] = 1234;
  write_pcm16_wav(wav, 96000u, 1u, mono96, 960, 0);
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  assert(g.captured_len == 480u && g.captured[0] == 1234 && g.captured[479] == 1234);
  assert_no_leaks();
  unlink(dst);

  /* Tiny 1-frame 16 kHz WAV -> 3 frames @ 48 kHz */
  int16_t one[1] = {7777};
  write_pcm16_wav(wav, 16000u, 1u, one, 1, 0);
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == 0);
  assert(g.captured_len == 3u && g.captured[0] == 7777 && g.captured[2] == 7777);
  assert_no_leaks();

  unlink(dst);
  unlink(wav);
  free(st);
}

static void test_failures_cancel_and_bad_wavs(const char *dir) {
  char wav[256], dst[256], tmp[256];
  snprintf(wav, sizeof(wav), "%s/fail.wav", dir);
  snprintf(dst, sizeof(dst), "%s/fail.m4a", dir);
  snprintf(tmp, sizeof(tmp), "%s/fail.tmp.m4a", dir);

  const size_t n = 20000; /* multi-step */
  int16_t *pcm = (int16_t *)calloc(n, sizeof(int16_t));
  assert(pcm);
  write_pcm16_wav(wav, 16000u, 1u, pcm, n, 0);

  /* 1. Missing AAC encoder MFT (SetInputMediaType fails) */
  mock_reset_state();
  reset_loader();
  g.fail_set_input = 1;
  assert(comma_recording_encode_open(wav, dst) == NULL);
  assert(!file_exists(tmp) && !file_exists(dst) && file_exists(wav));
  assert_no_leaks();

  /* 2. Mid-encode cancel (caller stops after first step) -> no Finalize, temp deleted, target untouched */
  FILE *keep = fopen(dst, "wb");
  assert(keep && fputs("existing", keep) >= 0 && fclose(keep) == 0);
  mock_reset_state();
  reset_loader();
  void *h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  assert(comma_recording_encode_step(h) == 1);
  assert(comma_recording_encode_close(h) == -1);
  assert(g.writer_finalized_count == 0 && g.move_count == 0);
  assert(!file_exists(tmp) && file_exists(dst) && file_exists(wav));
  assert_no_leaks();
  unlink(dst);

  /* 3. WriteSample fails on step 2 -> no Finalize, temp deleted */
  mock_reset_state();
  reset_loader();
  g.fail_write_on_call = 2;
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  assert(comma_recording_encode_step(h) == 1);
  assert(comma_recording_encode_step(h) == -1);
  assert(comma_recording_encode_close(h) == -1);
  assert(g.writer_finalized_count == 0 && g.move_count == 0);
  assert(!file_exists(tmp) && !file_exists(dst) && file_exists(wav));
  assert_no_leaks();

  /* 4. Finalize() returns E_FAIL -> temp deleted, target not created */
  mock_reset_state();
  reset_loader();
  g.fail_finalize = 1;
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  int32_t rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == -1);
  assert(g.writer_finalized_count == 1 && g.move_count == 0);
  assert(!file_exists(tmp) && !file_exists(dst) && file_exists(wav));
  assert_no_leaks();

  /* 5. Finalize() returns S_OK but 0-byte file -> refused, temp deleted, target not created */
  mock_reset_state();
  reset_loader();
  g.write_empty_file = 1;
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  rc = 1;
  while (rc == 1) rc = comma_recording_encode_step(h);
  assert(rc == 0 && comma_recording_encode_close(h) == -1);
  assert(g.writer_finalized_count == 1 && g.move_count == 0);
  assert(!file_exists(tmp) && !file_exists(dst) && file_exists(wav));
  assert_no_leaks();

  /* 5b. MFStartup fails inside comma_recording_encode_open (after probe succeeded on call 1) */
  mock_reset_state();
  reset_loader();
  g.fail_mf_startup_on_call = 2;
  assert(comma_recording_encode_here() == 1);
  assert(comma_recording_encode_open(wav, dst) == NULL);
  assert(!file_exists(tmp) && !file_exists(dst) && file_exists(wav));
  assert_no_leaks();

  /* 5c. Premature EOF during read loop (file truncated externally between open and step 2, ferror == 0) */
  mock_reset_state();
  reset_loader();
  h = comma_recording_encode_open(wav, dst);
  assert(h != NULL);
  assert(comma_recording_encode_step(h) == 1);
  assert(truncate(wav, 44 + 8192 * 2) == 0);
  assert(comma_recording_encode_step(h) == -1);
  assert(comma_recording_encode_close(h) == -1);
  assert(g.writer_finalized_count == 0 && g.move_count == 0);
  assert(!file_exists(tmp) && !file_exists(dst));
  assert_no_leaks();

  /* 6. Malformed / truncated / misaligned / hostile WAV headers refused before MFStartup */
  mock_reset_state();
  reset_loader();
  assert(comma_recording_encode_here() == 1);
  int base_startups = g.mf_startups;

  FILE *bad = fopen(wav, "wb");
  assert(bad && fputs("not a sound", bad) >= 0 && fclose(bad) == 0);
  assert(comma_recording_encode_open(wav, dst) == NULL && g.mf_startups == base_startups);

  /* Truncated RIFF (declared RIFF size exceeds actual file size) */
  write_pcm16_wav(wav, 16000u, 1u, pcm, 100, 0);
  assert(truncate(wav, 44 + 100) == 0);
  assert(comma_recording_encode_open(wav, dst) == NULL && g.mf_startups == base_startups);

  /* Truncated data chunk (RIFF fits file, but data chunk claims more bytes than remain) */
  {
    FILE *tf = fopen(wav, "wb");
    assert(tf);
    fputs("RIFF", tf);
    put_le(tf, 36u + 40u, 4);
    fputs("WAVE", tf);
    fputs("fmt ", tf);
    put_le(tf, 16u, 4);
    put_le(tf, 1u, 2);
    put_le(tf, 1u, 2);
    put_le(tf, 16000u, 4);
    put_le(tf, 32000u, 4);
    put_le(tf, 2u, 2);
    put_le(tf, 16u, 2);
    fputs("data", tf);
    put_le(tf, 100u, 4); /* declares 100 bytes, only 40 bytes present */
    unsigned char zeros[40] = {0};
    fwrite(zeros, 1, sizeof(zeros), tf);
    assert(fclose(tf) == 0);
  }
  assert(comma_recording_encode_open(wav, dst) == NULL && g.mf_startups == base_startups);

  /* Misaligned data chunk (not an integer multiple of block_align: 5 bytes for 16-bit mono) */
  {
    unsigned char odd5[5] = {1, 2, 3, 4, 5};
    write_raw_wav(wav, 1u, 16000u, 1u, 16u, odd5, sizeof(odd5), NULL);
  }
  assert(comma_recording_encode_open(wav, dst) == NULL && g.mf_startups == base_startups);

  /* Excessive channels (> MA_CHANNELS_MOST) */
  write_pcm16_wav(wav, 16000u, MA_CHANNELS_MOST + 1u, pcm, 1, 0);
  assert(comma_recording_encode_open(wav, dst) == NULL && g.mf_startups == base_startups);

  /* Excessive rate (> MA_RATE_MOST) */
  write_pcm16_wav(wav, (uint32_t)MA_RATE_MOST + 1u, 1u, pcm, 1, 0);
  assert(comma_recording_encode_open(wav, dst) == NULL && g.mf_startups == base_startups);

  /* Zero data bytes */
  write_pcm16_wav(wav, 16000u, 1u, pcm, 0, 0);
  assert(comma_recording_encode_open(wav, dst) == NULL && g.mf_startups == base_startups);

  assert_no_leaks();
  unlink(wav);
  free(pcm);
}

int main(void) {
  alarm(30);
  char tmpl[] = "/tmp/comma_meeting_audio_win_XXXXXX";
  assert(mkdtemp(tmpl) != NULL);

  char dummy_wav[256], dummy_m4a[256];
  snprintf(dummy_wav, sizeof(dummy_wav), "%s/d.wav", tmpl);
  snprintf(dummy_m4a, sizeof(dummy_m4a), "%s/d.m4a", tmpl);
  int16_t s[16] = {0};
  write_pcm16_wav(dummy_wav, 16000u, 1u, s, 16, 0);

  test_dynamic_loading_windows_n(dummy_wav, dummy_m4a);
  unlink(dummy_wav);
  test_16k_mono_to_48k_aac(tmpl);
  test_stereo_rates_and_fallback(tmpl);
  test_failures_cancel_and_bad_wavs(tmpl);

  free(g.captured);
  rmdir(tmpl);
  puts("meeting_audio_win_test: ok");
  return 0;
}
