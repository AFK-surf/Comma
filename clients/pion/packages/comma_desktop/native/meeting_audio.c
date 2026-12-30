/* A meeting's recording made the file it is kept as, for meeting_save.pion: its WAV encoded to AAC in an M4A by
 * AudioToolbox (macOS, as RecordingEncoder.swift: mono, 48 kbps, the source's rate where AAC has it) or by Windows
 * Media Foundation (Windows, loaded at run time via LoadLibraryExW/GetProcAddress so Windows N/KN editions without the
 * Media Feature Pack never fail at process startup: mono 16-bit PCM resampled to 44.1/48 kHz into MFAudioFormat_AAC in
 * an MP4/M4A container, staged to a temporary file and atomically committed only after Finalize() succeeds with a
 * non-empty output), and a finished file given its name in a folder without ever replacing one there. An encode and a
 * copy go one bounded step a call, so the caller stops between two whenever it wants. On Linux (or Windows N/KN without
 * Media Foundation), `comma_recording_encode_here` is 0 and the WAV itself is kept. */

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#if defined(_WIN32) && !defined(_CRT_SECURE_NO_WARNINGS)
#define _CRT_SECURE_NO_WARNINGS
#endif

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef COBJMACROS
#define COBJMACROS
#endif
#include <io.h>
#include <wchar.h>
#include <windows.h>
#include <objbase.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfobjects.h>
#include <mfreadwrite.h>

static wchar_t *ma_wide(const char *s) {
  if (!s) return NULL;
  int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
  if (!w) return NULL;
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) <= 0) {
    free(w);
    return NULL;
  }
  return w;
}

/* `to` made another name of the file `from`: 0 made, 1 the name is taken, 2 this volume (or these two) cannot, -1. */
int32_t comma_recording_link(const char *from, const char *to) {
  wchar_t *a = ma_wide(from), *b = ma_wide(to);
  int32_t said = -1;
  if (a && b) {
    if (CreateHardLinkW(b, a, NULL)) {
      said = 0;
    } else {
      DWORD e = GetLastError();
      said = e == ERROR_ALREADY_EXISTS || e == ERROR_FILE_EXISTS ? 1 : e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND ? -1 : 2;
    }
  }
  free(a);
  free(b);
  return said;
}

/* `from` renamed to `to`, which must not be there: 0 done, 1 the name is taken, -1. */
int32_t comma_recording_rename(const char *from, const char *to) {
  wchar_t *a = ma_wide(from), *b = ma_wide(to);
  int32_t said = -1;
  if (a && b) {
    if (MoveFileExW(a, b, MOVEFILE_WRITE_THROUGH)) {
      said = 0;
    } else {
      DWORD e = GetLastError();
      said = e == ERROR_ALREADY_EXISTS || e == ERROR_FILE_EXISTS ? 1 : -1;
    }
  }
  free(a);
  free(b);
  return said;
}

static FILE *ma_open(const char *path, const wchar_t *mode) {
  wchar_t *w = ma_wide(path);
  FILE *f = w ? _wfopen(w, mode) : NULL;
  free(w);
  return f;
}
#define MA_READ L"rb"
#define MA_NEW L"wbx"
static int ma_sync(FILE *f) { return fflush(f) == 0 && _commit(_fileno(f)) == 0 ? 0 : -1; }
#else
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/syscall.h>
#endif

int32_t comma_recording_link(const char *from, const char *to) {
  if (link(from, to) == 0) return 0;
  if (errno == EEXIST) return 1;
  return errno == ENOENT || errno == ENOTDIR ? -1 : 2;
}

int32_t comma_recording_rename(const char *from, const char *to) {
#ifdef __APPLE__
  if (renamex_np(from, to, RENAME_EXCL) == 0) return 0;
  if (errno == EEXIST) return 1;
  if (errno != ENOTSUP && errno != EINVAL) return -1;
#elif defined(__linux__) && defined(SYS_renameat2)
  /* (RENAME_NOREPLACE, by its number: older headers lack its name) */
  if (syscall(SYS_renameat2, AT_FDCWD, from, AT_FDCWD, to, 1u) == 0) return 0;
  if (errno == EEXIST) return 1;
  if (errno != ENOSYS && errno != EINVAL && errno != ENOTSUP) return -1;
#endif
  /* (a system or a volume with neither: looked first) */
  struct stat st;
  if (lstat(to, &st) == 0) return 1;
  return errno == ENOENT && rename(from, to) == 0 ? 0 : -1;
}

static FILE *ma_open(const char *path, const char *mode) { return fopen(path, mode); }
#define MA_READ "rb"
#define MA_NEW "wbx"
static int ma_sync(FILE *f) { return fflush(f) == 0 && fsync(fileno(f)) == 0 ? 0 : -1; }
#endif

#define MA_CHUNK (1 << 20)
#define MA_FRAMES 8192
/* (a WAV's header says any: past these it is no recording of ours, and its numbers fit what is worked out of them) */
#define MA_CHANNELS_MOST 64
#define MA_RATE_MOST 768000.0

typedef struct ma_copy {
  FILE *from;
  FILE *to;
  unsigned char *buf;
} ma_copy;

/* A copy of `from` begun at `to`, which must not be there; NULL where it cannot be. */
void *comma_recording_copy_open(const char *from, const char *to) {
  ma_copy *c = (ma_copy *)calloc(1, sizeof(ma_copy));
  if (!c) return NULL;
  c->buf = (unsigned char *)malloc(MA_CHUNK);
  c->from = c->buf ? ma_open(from, MA_READ) : NULL;
  c->to = c->from ? ma_open(to, MA_NEW) : NULL;
  if (c->to) return c;
  if (c->from) fclose(c->from);
  free(c->buf);
  free(c);
  return NULL;
}

/* One step: 1 more to do, 0 all copied, -1 failed. */
int32_t comma_recording_copy_step(void *h) {
  ma_copy *c = (ma_copy *)h;
  size_t n = fread(c->buf, 1, MA_CHUNK, c->from);
  if (n > 0 && fwrite(c->buf, 1, n, c->to) != n) return -1;
  if (n == MA_CHUNK) return 1;
  return ferror(c->from) ? -1 : 0;
}

/* The copy ended, whole or not: 0 what was written is on the disk. */
int32_t comma_recording_copy_close(void *h) {
  ma_copy *c = (ma_copy *)h;
  int ok = ma_sync(c->to);
  if (fclose(c->to) != 0) ok = -1;
  fclose(c->from);
  free(c->buf);
  free(c);
  return ok;
}

#if defined(__APPLE__) && !defined(MEETING_AUDIO_WIN_TEST)
#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>

typedef struct ma_encode {
  ExtAudioFileRef from;
  ExtAudioFileRef to;
  AudioBufferList list;
  UInt32 bytes;
  void *buf;
} ma_encode;

/* (RecordingEncoder.swift `aacSampleRate`) */
static double ma_rate(double from) {
  static const double rates[] = {8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000};
  if (from > MA_RATE_MOST) return 48000;
  if (from > 48000) return (uint64_t)from % 44100 == 0 ? 44100 : 48000;
  for (size_t i = 0; i < sizeof(rates) / sizeof(rates[0]); i++)
    if (rates[i] >= from) return rates[i];
  return 48000;
}

/* (RecordingEncoder.swift `aacBitRate`: the target where the encoder takes it, else the highest under it, else the
 * lowest over it) */
static UInt32 ma_bit_rate(AudioConverterRef conv) {
  const UInt32 want = 48000;
  UInt32 size = 0;
  if (AudioConverterGetPropertyInfo(conv, kAudioConverterApplicableEncodeBitRates, &size, NULL) != noErr ||
      size < sizeof(AudioValueRange))
    return want;
  AudioValueRange *r = (AudioValueRange *)calloc(1, size);
  if (!r) return want;
  double below = 0, above = 0;
  int fits = 0;
  if (AudioConverterGetProperty(conv, kAudioConverterApplicableEncodeBitRates, &size, r) == noErr) {
    for (size_t i = 0; i < size / sizeof(AudioValueRange); i++) {
      if (r[i].mMaximum <= 0) continue;
      if (r[i].mMinimum <= want && want <= r[i].mMaximum) fits = 1;
      if (r[i].mMaximum <= want && r[i].mMaximum > below) below = r[i].mMaximum;
      if (r[i].mMinimum > want && (above == 0 || r[i].mMinimum < above)) above = r[i].mMinimum;
    }
  }
  free(r);
  return fits ? want : below > 0 ? (UInt32)below : above > 0 && above <= UINT32_MAX ? (UInt32)above : want;
}

static CFURLRef ma_url(const char *path) {
  return CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
}

int32_t comma_recording_encode_here(void) { return 1; }

int32_t comma_recording_encode_close(void *h) {
  ma_encode *e = (ma_encode *)h;
  /* (closing writes the AAC tail and the container's index: whether it did is part of the encode) */
  OSStatus said = e->to ? ExtAudioFileDispose(e->to) : -1;
  if (e->from) ExtAudioFileDispose(e->from);
  free(e->buf);
  free(e);
  return said == noErr ? 0 : -1;
}

/* The encode of the WAV `from` begun at `to` (one there is replaced: it is this recording's own scratch file). */
void *comma_recording_encode_open(const char *from, const char *to) {
  ma_encode *e = (ma_encode *)calloc(1, sizeof(ma_encode));
  if (!e) return NULL;
  CFURLRef a = ma_url(from), b = ma_url(to);
  AudioStreamBasicDescription src = {0}, pcm = {0}, aac = {0};
  UInt32 size = sizeof(src);
  int ok = a && b && ExtAudioFileOpenURL(a, &e->from) == noErr &&
           ExtAudioFileGetProperty(e->from, kExtAudioFileProperty_FileDataFormat, &size, &src) == noErr &&
           src.mSampleRate > 0 && src.mSampleRate <= MA_RATE_MOST && src.mChannelsPerFrame > 0 &&
           src.mChannelsPerFrame <= MA_CHANNELS_MOST;
  if (ok) {
    pcm.mFormatID = kAudioFormatLinearPCM;
    pcm.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    pcm.mSampleRate = src.mSampleRate;
    pcm.mChannelsPerFrame = src.mChannelsPerFrame;
    pcm.mBitsPerChannel = 16;
    pcm.mFramesPerPacket = 1;
    pcm.mBytesPerFrame = pcm.mBytesPerPacket = 2 * src.mChannelsPerFrame;
    aac.mFormatID = kAudioFormatMPEG4AAC;
    aac.mSampleRate = ma_rate(src.mSampleRate);
    aac.mChannelsPerFrame = 1;
    e->bytes = MA_FRAMES * pcm.mBytesPerFrame;
    e->buf = malloc(e->bytes);
    size = sizeof(aac);
    ok = e->buf && AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, NULL, &size, &aac) == noErr &&
         ExtAudioFileSetProperty(e->from, kExtAudioFileProperty_ClientDataFormat, sizeof(pcm), &pcm) == noErr &&
         ExtAudioFileCreateWithURL(b, kAudioFileM4AType, &aac, NULL, kAudioFileFlags_EraseFile, &e->to) == noErr &&
         ExtAudioFileSetProperty(e->to, kExtAudioFileProperty_ClientDataFormat, sizeof(pcm), &pcm) == noErr;
  }
  if (ok) {
    AudioConverterRef conv = NULL;
    size = sizeof(conv);
    ok = ExtAudioFileGetProperty(e->to, kExtAudioFileProperty_AudioConverter, &size, &conv) == noErr && conv;
    UInt32 rate = ok ? ma_bit_rate(conv) : 0;
    CFArrayRef config = NULL;
    ok = ok && AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, sizeof(rate), &rate) == noErr &&
         ExtAudioFileSetProperty(e->to, kExtAudioFileProperty_ConverterConfig, sizeof(config), &config) == noErr;
  }
  if (a) CFRelease(a);
  if (b) CFRelease(b);
  if (ok) {
    e->list.mNumberBuffers = 1;
    e->list.mBuffers[0].mNumberChannels = pcm.mChannelsPerFrame;
    return e;
  }
  comma_recording_encode_close(e);
  return NULL;
}

/* One step: 1 more to do, 0 all written, -1 failed. */
int32_t comma_recording_encode_step(void *h) {
  ma_encode *e = (ma_encode *)h;
  UInt32 n = MA_FRAMES;
  e->list.mBuffers[0].mData = e->buf;
  e->list.mBuffers[0].mDataByteSize = e->bytes;
  if (ExtAudioFileRead(e->from, &n, &e->list) != noErr) return -1;
  if (n == 0) return 0;
  return ExtAudioFileWrite(e->to, n, &e->list) == noErr ? 1 : -1;
}
#elif defined(_WIN32) || defined(MEETING_AUDIO_WIN_TEST)

/* Windows Media Foundation M4A/AAC encoder, dynamically loaded so Windows N/KN editions lacking Media Feature Pack
 * never fail with STATUS_DLL_NOT_FOUND at startup and gracefully fall back to lossless WAV archiving. */

#define MA_WIN_OUT_FRAMES 24576u
#define MA_WIN_MF_VERSION 0x00020070u
#define MA_WIN_MFSTARTUP_NOSOCKET 0x1u
/* MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_ASYNCMFT | MFT_ENUM_FLAG_LOCALMFT | MFT_ENUM_FLAG_SORTANDFILTER */
#define MA_WIN_MFT_ENUM_FLAGS 0x00000053u

/* Inline Media Foundation GUIDs so this translation unit introduces zero link dependency on mfuuid.lib. */
static const GUID MA_MFMediaType_Audio = {0x73647561, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
static const GUID MA_MFAudioFormat_PCM = {0x00000001, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
static const GUID MA_MFAudioFormat_IEEE_FLOAT = {0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
static const GUID MA_MFAudioFormat_AAC = {0x00001610, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
static const GUID MA_MFT_CATEGORY_AUDIO_ENCODER = {0x91c64bd0, 0xf91e, 0x4d8c, {0x92, 0x76, 0xdb, 0x24, 0x82, 0x79, 0xd9, 0x75}};
static const GUID MA_MF_MT_MAJOR_TYPE = {0x48eba18e, 0xf8c9, 0x4687, {0xbf, 0x11, 0x0a, 0x74, 0xc9, 0xf9, 0x6a, 0x8f}};
static const GUID MA_MF_MT_SUBTYPE = {0xf7e34c9a, 0x42e8, 0x4714, {0xb7, 0x4b, 0xcb, 0x29, 0xd7, 0x2c, 0x35, 0xe5}};
static const GUID MA_MF_MT_ALL_SAMPLES_INDEPENDENT = {0xc9173739, 0x5e56, 0x461c, {0xb7, 0x13, 0x46, 0xfb, 0x99, 0x5c, 0xb9, 0x5f}};
static const GUID MA_MF_MT_AUDIO_NUM_CHANNELS = {0x37e48bf5, 0x645e, 0x4c5b, {0x89, 0xde, 0xad, 0xa9, 0xe2, 0x9b, 0x69, 0x6a}};
static const GUID MA_MF_MT_AUDIO_SAMPLES_PER_SECOND = {0x5faeeae7, 0x0290, 0x4c31, {0x9e, 0x8a, 0xc5, 0x34, 0xf6, 0x8d, 0x9d, 0xba}};
static const GUID MA_MF_MT_AUDIO_AVG_BYTES_PER_SECOND = {0x1aab75c8, 0xcfef, 0x451c, {0xab, 0x95, 0xac, 0x03, 0x4b, 0x8e, 0x17, 0x31}};
static const GUID MA_MF_MT_AUDIO_BLOCK_ALIGNMENT = {0x322de230, 0x9eeb, 0x43bd, {0xab, 0x7a, 0xff, 0x41, 0x22, 0x51, 0x54, 0x1d}};
static const GUID MA_MF_MT_AUDIO_BITS_PER_SAMPLE = {0xf2deb57f, 0x40fa, 0x4764, {0xaa, 0x33, 0xed, 0x4f, 0x2d, 0x1f, 0xf6, 0x69}};
static const GUID MA_MF_MT_AAC_PAYLOAD_TYPE = {0xbfbabe79, 0x7434, 0x4d1c, {0x94, 0xf0, 0x72, 0xa3, 0xb9, 0xe1, 0x71, 0x88}};
static const GUID MA_MF_MT_AAC_AUDIO_PROFILE_LEVEL_INDICATION = {0x7632f0e6, 0x9538, 0x4d61, {0xac, 0xda, 0xea, 0x29, 0xc8, 0xc1, 0x44, 0x56}};
static const GUID MA_MF_TRANSCODE_CONTAINERTYPE = {0x150ff23f, 0x4abc, 0x478b, {0xac, 0x4f, 0xe1, 0x91, 0x6f, 0xba, 0x1c, 0xca}};
static const GUID MA_MFTranscodeContainerType_MPEG4 = {0xdc6cd05d, 0xb9d0, 0x40ef, {0xbd, 0x35, 0xfa, 0x62, 0x2c, 0x1a, 0xb2, 0x8a}};
static const GUID MA_MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS = {0xa634a91c, 0x822b, 0x41b9, {0xa4, 0x94, 0x4d, 0xe4, 0x64, 0x36, 0x12, 0xb0}};

typedef HRESULT (WINAPI *ma_mf_startup_fn)(ULONG, DWORD);
typedef HRESULT (WINAPI *ma_mf_shutdown_fn)(void);
typedef HRESULT (WINAPI *ma_mf_create_media_type_fn)(IMFMediaType **);
typedef HRESULT (WINAPI *ma_mf_create_memory_buffer_fn)(DWORD, IMFMediaBuffer **);
typedef HRESULT (WINAPI *ma_mf_create_sample_fn)(IMFSample **);
typedef HRESULT (WINAPI *ma_mf_create_attributes_fn)(IMFAttributes **, UINT32);
typedef HRESULT (WINAPI *ma_mf_mft_enum_ex_fn)(GUID, UINT32, const MFT_REGISTER_TYPE_INFO *, const MFT_REGISTER_TYPE_INFO *, IMFActivate ***, UINT32 *);
typedef HRESULT (WINAPI *ma_mf_create_sink_writer_fn)(LPCWSTR, IMFByteStream *, IMFAttributes *, IMFSinkWriter **);

typedef struct ma_mf_api {
  HMODULE mod_plat;
  HMODULE mod_rw;
  ma_mf_startup_fn MFStartup;
  ma_mf_shutdown_fn MFShutdown;
  ma_mf_create_media_type_fn MFCreateMediaType;
  ma_mf_create_memory_buffer_fn MFCreateMemoryBuffer;
  ma_mf_create_sample_fn MFCreateSample;
  ma_mf_create_attributes_fn MFCreateAttributes;
  ma_mf_mft_enum_ex_fn MFTEnumEx;
  ma_mf_create_sink_writer_fn MFCreateSinkWriterFromURL;
  int ok;
} ma_mf_api;

#ifndef MEETING_AUDIO_WIN_TEST
#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800u
#endif
static HMODULE ma_win_load_dll(const wchar_t *name) {
  HMODULE m = LoadLibraryExW(name, NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!m && GetLastError() == ERROR_INVALID_PARAMETER) {
    m = LoadLibraryW(name);
  }
  return m;
}
static void ma_win_free_dll(HMODULE m) { if (m) FreeLibrary(m); }
static FARPROC ma_win_get_proc(HMODULE m, const char *name) { return GetProcAddress(m, name); }
static void ma_win_delete(const wchar_t *path) { if (path) DeleteFileW(path); }
static int ma_win_move_replace(const wchar_t *from, const wchar_t *to) {
  return MoveFileExW(from, to, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) ? 1 : 0;
}
static int64_t ma_win_file_size(const wchar_t *path) {
  WIN32_FILE_ATTRIBUTE_DATA st;
  if (!path || !GetFileAttributesExW(path, GetFileExInfoStandard, &st)) return -1;
  return (int64_t)(((uint64_t)st.nFileSizeHigh << 32) | (uint64_t)st.nFileSizeLow);
}
static int ma_win_fseek64(FILE *f, int64_t off, int whence) { return _fseeki64(f, off, whence); }
static int64_t ma_win_ftell64(FILE *f) { return _ftelli64(f); }
static wchar_t *ma_win_wide_norm(const char *path) {
  wchar_t *w = ma_wide(path);
  if (w) {
    for (wchar_t *p = w; *p; p++) {
      if (*p == L'/') *p = L'\\';
    }
  }
  return w;
}
#endif

static ma_mf_api ma_mf_state;
static INIT_ONCE ma_mf_once = INIT_ONCE_STATIC_INIT;

#define MA_LOAD_PROC(dst, mod, sym)                          \
  do {                                                       \
    FARPROC ma_proc_ = ma_win_get_proc((mod), (sym));        \
    if (!ma_proc_) goto fail;                                \
    memcpy(&(dst), &ma_proc_, sizeof(dst));                  \
  } while (0)

static int ma_mf_probe_aac(const ma_mf_api *mf) {
  int com_init = 0;
  int mf_started = 0;
  int ok = 0;
  IMFActivate **acts = NULL;
  UINT32 count = 0;

  HRESULT hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  if (hr == S_OK || hr == S_FALSE) {
    com_init = 1;
  } else if (hr != RPC_E_CHANGED_MODE) {
    return 0;
  }
  if (FAILED(mf->MFStartup(MA_WIN_MF_VERSION, MA_WIN_MFSTARTUP_NOSOCKET))) goto done;
  mf_started = 1;

  MFT_REGISTER_TYPE_INFO in_info;
  in_info.guidMajorType = MA_MFMediaType_Audio;
  in_info.guidSubtype = MA_MFAudioFormat_PCM;
  MFT_REGISTER_TYPE_INFO out_info;
  out_info.guidMajorType = MA_MFMediaType_Audio;
  out_info.guidSubtype = MA_MFAudioFormat_AAC;
  if (SUCCEEDED(mf->MFTEnumEx(
          MA_MFT_CATEGORY_AUDIO_ENCODER, MA_WIN_MFT_ENUM_FLAGS, &in_info, &out_info, &acts, &count))) {
    if (acts) {
      for (UINT32 i = 0; i < count; i++) {
        if (acts[i]) {
          ok = 1;
          IMFActivate_Release(acts[i]);
        }
      }
      CoTaskMemFree(acts);
    }
  }

done:
  if (mf_started) mf->MFShutdown();
  if (com_init) CoUninitialize();
  return ok;
}

static BOOL CALLBACK ma_mf_init_once(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once; (void)param; (void)ctx;
  memset(&ma_mf_state, 0, sizeof(ma_mf_state));
  ma_mf_state.mod_plat = ma_win_load_dll(L"mfplat.dll");
  if (!ma_mf_state.mod_plat) return TRUE;
  ma_mf_state.mod_rw = ma_win_load_dll(L"mfreadwrite.dll");
  if (!ma_mf_state.mod_rw) goto fail;
  MA_LOAD_PROC(ma_mf_state.MFStartup, ma_mf_state.mod_plat, "MFStartup");
  MA_LOAD_PROC(ma_mf_state.MFShutdown, ma_mf_state.mod_plat, "MFShutdown");
  MA_LOAD_PROC(ma_mf_state.MFCreateMediaType, ma_mf_state.mod_plat, "MFCreateMediaType");
  MA_LOAD_PROC(ma_mf_state.MFCreateMemoryBuffer, ma_mf_state.mod_plat, "MFCreateMemoryBuffer");
  MA_LOAD_PROC(ma_mf_state.MFCreateSample, ma_mf_state.mod_plat, "MFCreateSample");
  MA_LOAD_PROC(ma_mf_state.MFCreateAttributes, ma_mf_state.mod_plat, "MFCreateAttributes");
  MA_LOAD_PROC(ma_mf_state.MFTEnumEx, ma_mf_state.mod_plat, "MFTEnumEx");
  MA_LOAD_PROC(ma_mf_state.MFCreateSinkWriterFromURL, ma_mf_state.mod_rw, "MFCreateSinkWriterFromURL");
  if (!ma_mf_probe_aac(&ma_mf_state)) goto fail;
  ma_mf_state.ok = 1;
  return TRUE;
fail:
  ma_win_free_dll(ma_mf_state.mod_rw);
  ma_win_free_dll(ma_mf_state.mod_plat);
  memset(&ma_mf_state, 0, sizeof(ma_mf_state));
  return TRUE;
}
#undef MA_LOAD_PROC

static const ma_mf_api *ma_mf_get(void) {
  InitOnceExecuteOnce(&ma_mf_once, ma_mf_init_once, NULL, NULL);
  return ma_mf_state.ok ? &ma_mf_state : NULL;
}

static uint16_t ma_le16(const unsigned char *p) {
  return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t ma_le32(const unsigned char *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

enum ma_wav_fmt_kind {
  MA_WAV_PCM8 = 1,
  MA_WAV_PCM16 = 2,
  MA_WAV_PCM24 = 3,
  MA_WAV_PCM32 = 4,
  MA_WAV_F32 = 5
};

typedef struct ma_wav_info {
  int kind;
  uint32_t channels;
  uint32_t sample_rate;
  uint32_t block_align;
  int64_t data_offset;
  uint64_t data_bytes;
} ma_wav_info;

static int ma_wav_parse(FILE *f, ma_wav_info *out) {
  memset(out, 0, sizeof(*out));
  if (ma_win_fseek64(f, 0, SEEK_END) != 0) return 0;
  int64_t file_size = ma_win_ftell64(f);
  if (file_size < 44 || ma_win_fseek64(f, 0, SEEK_SET) != 0) return 0;
  unsigned char riff[12];
  if (fread(riff, 1, 12, f) != 12) return 0;
  if (memcmp(riff, "RIFF", 4) != 0 || memcmp(riff + 8, "WAVE", 4) != 0) return 0;
  uint32_t riff_size = ma_le32(riff + 4);
  if (riff_size < 36u || (uint64_t)riff_size + 8ULL > (uint64_t)file_size) return 0;
  int64_t riff_end = 8 + (int64_t)riff_size;

  int have_fmt = 0, have_data = 0;
  int64_t pos = 12;
  while (pos + 8 <= riff_end) {
    unsigned char ch[8];
    if (ma_win_fseek64(f, pos, SEEK_SET) != 0 || fread(ch, 1, 8, f) != 8) return 0;
    uint32_t csize = ma_le32(ch + 4);
    int64_t data_pos = pos + 8;
    if ((uint64_t)csize > (uint64_t)(riff_end - data_pos)) return 0;
    if (memcmp(ch, "fmt ", 4) == 0) {
      if (csize < 16u) return 0;
      unsigned char fmt[40];
      size_t want = csize >= 40u ? 40u : 16u;
      if (fread(fmt, 1, want, f) != want) return 0;
      uint16_t tag = ma_le16(fmt + 0);
      uint16_t channels = ma_le16(fmt + 2);
      uint32_t rate = ma_le32(fmt + 4);
      uint16_t align = ma_le16(fmt + 12);
      uint16_t bits = ma_le16(fmt + 14);
      if (channels == 0 || channels > MA_CHANNELS_MOST) return 0;
      if (rate == 0 || rate > (uint32_t)MA_RATE_MOST) return 0;
      if (bits != 8 && bits != 16 && bits != 24 && bits != 32) return 0;
      if (align == 0 || (uint32_t)align != (uint32_t)channels * (uint32_t)(bits / 8)) return 0;
      int is_pcm = 0, is_float = 0;
      if (tag == 1u) {
        is_pcm = 1;
      } else if (tag == 3u) {
        is_float = 1;
      } else if (tag == 0xFFFEu && want == 40) {
        uint16_t cb_size = ma_le16(fmt + 16);
        uint16_t valid_bits = ma_le16(fmt + 18);
        if (cb_size < 22 || valid_bits > bits) return 0;
        GUID sub;
        sub.Data1 = ma_le32(fmt + 24);
        sub.Data2 = ma_le16(fmt + 28);
        sub.Data3 = ma_le16(fmt + 30);
        memcpy(sub.Data4, fmt + 32, 8);
        if (memcmp(&sub, &MA_MFAudioFormat_PCM, sizeof(GUID)) == 0) is_pcm = 1;
        else if (memcmp(&sub, &MA_MFAudioFormat_IEEE_FLOAT, sizeof(GUID)) == 0) is_float = 1;
        else return 0;
      } else {
        return 0;
      }
      if (is_float) {
        if (bits != 32) return 0;
        out->kind = MA_WAV_F32;
      } else if (is_pcm) {
        out->kind = bits == 8 ? MA_WAV_PCM8 : bits == 16 ? MA_WAV_PCM16 : bits == 24 ? MA_WAV_PCM24 : MA_WAV_PCM32;
      } else {
        return 0;
      }
      out->channels = channels;
      out->sample_rate = rate;
      out->block_align = align;
      have_fmt = 1;
    } else if (memcmp(ch, "data", 4) == 0) {
      out->data_offset = data_pos;
      out->data_bytes = (uint64_t)csize;
      have_data = 1;
    }
    if (have_fmt && have_data) break;
    uint64_t step = (uint64_t)csize + ((uint64_t)csize & 1ULL);
    if (step > (uint64_t)(riff_end - data_pos)) break;
    pos = data_pos + (int64_t)step;
  }

  if (!have_fmt || !have_data || out->data_bytes == 0 || (out->data_bytes % (uint64_t)out->block_align) != 0) return 0;
  return ma_win_fseek64(f, out->data_offset, SEEK_SET) == 0;
}

/* Windows inbox Media Foundation AAC Encoder MFT supports 44100 Hz and 48000 Hz input/output only. */
static uint32_t ma_win_target_rate(uint32_t src_rate) {
  if (src_rate == 11025u || src_rate == 22050u || src_rate == 44100u ||
      (src_rate > 44100u && src_rate % 44100u == 0))
    return 44100u;
  return 48000u;
}

static int16_t ma_clamp_i16(double v) {
  if (!(v == v)) return 0;
  if (v >= 32767.0) return 32767;
  if (v <= -32768.0) return -32768;
  return (int16_t)(v >= 0.0 ? (int32_t)(v + 0.5) : (int32_t)(v - 0.5));
}

static int16_t ma_decode_sample(const unsigned char *p, int kind) {
  if (kind == MA_WAV_PCM16) {
    uint32_t u = (uint32_t)p[0] | ((uint32_t)p[1] << 8);
    return (int16_t)(u >= 0x8000u ? (int32_t)u - 0x10000 : (int32_t)u);
  }
  if (kind == MA_WAV_PCM8) {
    return (int16_t)(((int32_t)p[0] - 128) * 256);
  }
  if (kind == MA_WAV_PCM24) {
    uint32_t u = (uint32_t)p[1] | ((uint32_t)p[2] << 8);
    return (int16_t)(u >= 0x8000u ? (int32_t)u - 0x10000 : (int32_t)u);
  }
  if (kind == MA_WAV_PCM32) {
    uint32_t u = (uint32_t)p[2] | ((uint32_t)p[3] << 8);
    return (int16_t)(u >= 0x8000u ? (int32_t)u - 0x10000 : (int32_t)u);
  }
  float fv = 0.0f;
  memcpy(&fv, p, sizeof(fv));
  if (!(fv == fv)) return 0;
  if (fv >= 1.0f) return 32767;
  if (fv <= -1.0f) return -32768;
  double scaled = fv >= 0.0f ? (double)fv * 32767.0 : (double)fv * 32768.0;
  return ma_clamp_i16(scaled);
}

static int16_t ma_catmull_rom(int16_t y0, int16_t y1, int16_t y2, int16_t y3, double t) {
  double d0 = (double)y0, d1 = (double)y1, d2 = (double)y2, d3 = (double)y3;
  double a0 = -0.5 * d0 + 1.5 * d1 - 1.5 * d2 + 0.5 * d3;
  double a1 =        d0 - 2.5 * d1 + 2.0 * d2 - 0.5 * d3;
  double a2 = -0.5 * d0            + 0.5 * d2;
  double a3 =                   d1;
  return ma_clamp_i16(((a0 * t + a1) * t + a2) * t + a3);
}

static LONGLONG ma_frames_to_hns(uint64_t frames, uint32_t rate) {
  uint64_t sec = frames / rate;
  uint64_t rem = frames % rate;
  return (LONGLONG)(sec * 10000000ULL + (rem * 10000000ULL) / rate);
}

static int ma_wends_ci(const wchar_t *s, size_t slen, const wchar_t *suf, size_t suflen) {
  if (slen < suflen) return 0;
  for (size_t i = 0; i < suflen; i++) {
    wchar_t a = s[slen - suflen + i];
    wchar_t b = suf[i];
    if (a >= L'A' && a <= L'Z') a = (wchar_t)(a - L'A' + L'a');
    if (b >= L'A' && b <= L'Z') b = (wchar_t)(b - L'A' + L'a');
    if (a != b) return 0;
  }
  return 1;
}

/* Stage temp path beside `dst`: preserves the `.wav.partial.m4a` suffix for app reset cleanup when `dst` uses it, and
 * always ends in `.m4a` so the MPEG-4 sink writer sees both the attribute and extension. */
static wchar_t *ma_win_make_tmp_path(const wchar_t *dst) {
  size_t n = wcslen(dst);
  wchar_t *tmp = (wchar_t *)malloc((n + 16) * sizeof(wchar_t));
  if (!tmp) return NULL;
  static const wchar_t k_wp[] = L".wav.partial.m4a";
  static const wchar_t k_twp[] = L".tmp.wav.partial.m4a";
  static const wchar_t k_m4a[] = L".m4a";
  static const wchar_t k_tm4a[] = L".tmp.m4a";
  if (ma_wends_ci(dst, n, k_wp, 16)) {
    memcpy(tmp, dst, (n - 16) * sizeof(wchar_t));
    memcpy(tmp + (n - 16), k_twp, sizeof(k_twp));
  } else if (ma_wends_ci(dst, n, k_m4a, 4)) {
    memcpy(tmp, dst, (n - 4) * sizeof(wchar_t));
    memcpy(tmp + (n - 4), k_tm4a, sizeof(k_tm4a));
  } else {
    memcpy(tmp, dst, n * sizeof(wchar_t));
    memcpy(tmp + n, k_tm4a, sizeof(k_tm4a));
  }
  return tmp;
}

typedef struct ma_encode_win {
  const ma_mf_api *mf;
  FILE *from;
  wchar_t *dst_path;
  wchar_t *tmp_path;
  int com_init;
  int mf_started;
  IMFSinkWriter *writer;
  DWORD stream_index;
  ma_wav_info wav;
  uint64_t rem_bytes;
  uint32_t dst_rate;
  unsigned char *raw_buf;
  int16_t *mono_buf;
  size_t mono_cap;
  uint64_t buf_start;
  size_t buf_len;
  int eof_in;
  uint64_t total_src_frames;
  uint64_t rs_src_idx;
  uint64_t rs_num;
  int16_t *out_buf;
  uint64_t out_frames_written;
  int eof;
  int failed;
} ma_encode_win;

static int ma_win_try_open_writer(ma_encode_win *e, UINT32 avg_bytes_per_sec) {
  const ma_mf_api *mf = e->mf;
  IMFAttributes *attrs = NULL;
  IMFSinkWriter *writer = NULL;
  IMFMediaType *out_type = NULL;
  IMFMediaType *in_type = NULL;
  DWORD stream_idx = 0;
  int ok = 0;

  ma_win_delete(e->tmp_path);
  if (FAILED(mf->MFCreateAttributes(&attrs, 2))) goto done;
  if (FAILED(IMFAttributes_SetGUID(attrs, &MA_MF_TRANSCODE_CONTAINERTYPE, &MA_MFTranscodeContainerType_MPEG4))) goto done;
  if (FAILED(IMFAttributes_SetUINT32(attrs, &MA_MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, 0u))) goto done;
  if (FAILED(mf->MFCreateSinkWriterFromURL(e->tmp_path, NULL, attrs, &writer))) goto done;

  if (FAILED(mf->MFCreateMediaType(&out_type))) goto done;
  if (FAILED(IMFMediaType_SetGUID(out_type, &MA_MF_MT_MAJOR_TYPE, &MA_MFMediaType_Audio))) goto done;
  if (FAILED(IMFMediaType_SetGUID(out_type, &MA_MF_MT_SUBTYPE, &MA_MFAudioFormat_AAC))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(out_type, &MA_MF_MT_AUDIO_BITS_PER_SAMPLE, 16u))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(out_type, &MA_MF_MT_AUDIO_NUM_CHANNELS, 1u))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(out_type, &MA_MF_MT_AUDIO_SAMPLES_PER_SECOND, e->dst_rate))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(out_type, &MA_MF_MT_AUDIO_AVG_BYTES_PER_SECOND, avg_bytes_per_sec))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(out_type, &MA_MF_MT_AAC_PAYLOAD_TYPE, 0u))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(out_type, &MA_MF_MT_AAC_AUDIO_PROFILE_LEVEL_INDICATION, 0x29u))) goto done;
  if (FAILED(IMFSinkWriter_AddStream(writer, out_type, &stream_idx))) goto done;

  if (FAILED(mf->MFCreateMediaType(&in_type))) goto done;
  if (FAILED(IMFMediaType_SetGUID(in_type, &MA_MF_MT_MAJOR_TYPE, &MA_MFMediaType_Audio))) goto done;
  if (FAILED(IMFMediaType_SetGUID(in_type, &MA_MF_MT_SUBTYPE, &MA_MFAudioFormat_PCM))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(in_type, &MA_MF_MT_AUDIO_BITS_PER_SAMPLE, 16u))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(in_type, &MA_MF_MT_AUDIO_NUM_CHANNELS, 1u))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(in_type, &MA_MF_MT_AUDIO_SAMPLES_PER_SECOND, e->dst_rate))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(in_type, &MA_MF_MT_AUDIO_BLOCK_ALIGNMENT, 2u))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(in_type, &MA_MF_MT_AUDIO_AVG_BYTES_PER_SECOND, e->dst_rate * 2u))) goto done;
  if (FAILED(IMFMediaType_SetUINT32(in_type, &MA_MF_MT_ALL_SAMPLES_INDEPENDENT, 1u))) goto done;
  if (FAILED(IMFSinkWriter_SetInputMediaType(writer, stream_idx, in_type, NULL))) goto done;

  if (FAILED(IMFSinkWriter_BeginWriting(writer))) goto done;
  e->writer = writer;
  e->stream_index = stream_idx;
  writer = NULL;
  ok = 1;

done:
  if (in_type) IMFMediaType_Release(in_type);
  if (out_type) IMFMediaType_Release(out_type);
  if (writer) {
    IMFSinkWriter_Release(writer);
    ma_win_delete(e->tmp_path);
  }
  if (attrs) IMFAttributes_Release(attrs);
  return ok;
}

int32_t comma_recording_encode_here(void) { return ma_mf_get() ? 1 : 0; }

int32_t comma_recording_encode_close(void *h) {
  ma_encode_win *e = (ma_encode_win *)h;
  if (!e) return -1;
  if (e->from) {
    fclose(e->from);
    e->from = NULL;
  }
  int ok = -1;
  if (e->writer) {
    HRESULT hr = E_FAIL;
    if (e->eof && !e->failed && e->out_frames_written > 0) {
      hr = IMFSinkWriter_Finalize(e->writer);
    }
    IMFSinkWriter_Release(e->writer);
    e->writer = NULL;
    if (e->eof && !e->failed && e->out_frames_written > 0 && SUCCEEDED(hr)) {
      if (ma_win_file_size(e->tmp_path) > 0 && ma_win_move_replace(e->tmp_path, e->dst_path)) {
        ok = 0;
      }
    }
  }
  if (ok != 0 && e->tmp_path) {
    ma_win_delete(e->tmp_path);
  }
  if (e->mf_started && e->mf) e->mf->MFShutdown();
  if (e->com_init) CoUninitialize();
  free(e->raw_buf);
  free(e->mono_buf);
  free(e->out_buf);
  free(e->tmp_path);
  free(e->dst_path);
  free(e);
  return ok;
}

/* The encode of the WAV `from` begun at `to` (staged via a temp file and atomically committed only on Finalize S_OK). */
void *comma_recording_encode_open(const char *from, const char *to) {
  const ma_mf_api *mf = ma_mf_get();
  if (!mf || !from || !to || !from[0] || !to[0]) return NULL;

  ma_encode_win *e = (ma_encode_win *)calloc(1, sizeof(ma_encode_win));
  if (!e) return NULL;
  e->mf = mf;
  e->from = ma_open(from, MA_READ);
  if (!e->from || !ma_wav_parse(e->from, &e->wav)) {
    comma_recording_encode_close(e);
    return NULL;
  }

  e->rem_bytes = e->wav.data_bytes;
  e->dst_rate = ma_win_target_rate(e->wav.sample_rate);
  e->dst_path = ma_win_wide_norm(to);
  e->tmp_path = e->dst_path ? ma_win_make_tmp_path(e->dst_path) : NULL;
  e->mono_cap = (size_t)MA_FRAMES + 4u;
  e->raw_buf = (unsigned char *)malloc((size_t)MA_FRAMES * (size_t)e->wav.block_align);
  e->mono_buf = (int16_t *)malloc(e->mono_cap * sizeof(int16_t));
  e->out_buf = (int16_t *)malloc((size_t)MA_WIN_OUT_FRAMES * sizeof(int16_t));
  if (!e->dst_path || !e->tmp_path || !e->raw_buf || !e->mono_buf || !e->out_buf) {
    comma_recording_encode_close(e);
    return NULL;
  }

  HRESULT hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  if (hr == S_OK || hr == S_FALSE) {
    e->com_init = 1;
  } else if (hr != RPC_E_CHANGED_MODE) {
    comma_recording_encode_close(e);
    return NULL;
  }

  if (FAILED(mf->MFStartup(MA_WIN_MF_VERSION, MA_WIN_MFSTARTUP_NOSOCKET))) {
    comma_recording_encode_close(e);
    return NULL;
  }
  e->mf_started = 1;

  static const UINT32 k_bitrates[] = {12000u, 16000u};
  int opened = 0;
  for (size_t i = 0; i < sizeof(k_bitrates) / sizeof(k_bitrates[0]); i++) {
    if (ma_win_try_open_writer(e, k_bitrates[i])) {
      opened = 1;
      break;
    }
  }
  if (!opened) {
    comma_recording_encode_close(e);
    return NULL;
  }
  return e;
}

static int ma_win_read_more(ma_encode_win *e) {
  uint64_t buf_end = e->buf_start + (uint64_t)e->buf_len;
  uint64_t need_from = (e->wav.sample_rate == e->dst_rate)
      ? e->rs_src_idx
      : (e->rs_src_idx > 0 ? e->rs_src_idx - 1u : 0u);
  if (need_from >= buf_end) {
    e->buf_start = buf_end;
    e->buf_len = 0;
  } else if (need_from > e->buf_start) {
    size_t drop = (size_t)(need_from - e->buf_start);
    size_t keep = e->buf_len - drop;
    memmove(e->mono_buf, e->mono_buf + drop, keep * sizeof(int16_t));
    e->buf_start = need_from;
    e->buf_len = keep;
  }

  size_t space = e->mono_cap - e->buf_len;
  if (space > MA_FRAMES) space = MA_FRAMES;
  uint64_t avail_frames = e->rem_bytes / (uint64_t)e->wav.block_align;
  size_t want_frames = avail_frames < (uint64_t)space ? (size_t)avail_frames : space;
  if (want_frames == 0) {
    e->eof_in = 1;
    e->total_src_frames = e->buf_start + (uint64_t)e->buf_len;
    return 1;
  }

  size_t want_bytes = want_frames * (size_t)e->wav.block_align;
  size_t got_bytes = fread(e->raw_buf, 1, want_bytes, e->from);
  if (got_bytes != want_bytes) return 0;
  e->rem_bytes -= (uint64_t)want_bytes;

  uint32_t ch = e->wav.channels;
  uint32_t bps = e->wav.block_align / ch;
  for (size_t i = 0; i < want_frames; i++) {
    const unsigned char *frame = e->raw_buf + i * (size_t)e->wav.block_align;
    int16_t mono;
    if (ch == 1u) {
      mono = ma_decode_sample(frame, e->wav.kind);
    } else {
      int64_t sum = 0;
      for (uint32_t c = 0; c < ch; c++) {
        sum += (int64_t)ma_decode_sample(frame + (size_t)c * (size_t)bps, e->wav.kind);
      }
      int64_t avg = sum >= 0 ? (sum + (int64_t)(ch / 2u)) / (int64_t)ch : (sum - (int64_t)(ch / 2u)) / (int64_t)ch;
      if (avg > 32767) avg = 32767;
      if (avg < -32768) avg = -32768;
      mono = (int16_t)avg;
    }
    e->mono_buf[e->buf_len++] = mono;
  }

  if (e->rem_bytes == 0) {
    e->eof_in = 1;
    e->total_src_frames = e->buf_start + (uint64_t)e->buf_len;
  }
  return 1;
}

static int16_t ma_win_sample_clamped(const ma_encode_win *e, uint64_t idx) {
  if (idx < e->buf_start) idx = e->buf_start;
  uint64_t last = e->buf_start + (uint64_t)e->buf_len - 1u;
  if (idx > last) idx = last;
  return e->mono_buf[idx - e->buf_start];
}

static int ma_win_write_sample(ma_encode_win *e, size_t out_frames) {
  const ma_mf_api *mf = e->mf;
  IMFMediaBuffer *buf = NULL;
  IMFSample *sample = NULL;
  BYTE *dst = NULL;
  DWORD max_len = 0;
  DWORD cb = (DWORD)(out_frames * sizeof(int16_t));
  int ok = 0;

  if (FAILED(mf->MFCreateMemoryBuffer(cb, &buf))) goto done;
  if (FAILED(IMFMediaBuffer_Lock(buf, &dst, &max_len, NULL))) goto done;
  if (!dst || max_len < cb) {
    IMFMediaBuffer_Unlock(buf);
    goto done;
  }
  memcpy(dst, e->out_buf, cb);
  if (FAILED(IMFMediaBuffer_Unlock(buf))) goto done;
  if (FAILED(IMFMediaBuffer_SetCurrentLength(buf, cb))) goto done;
  if (FAILED(mf->MFCreateSample(&sample))) goto done;
  if (FAILED(IMFSample_AddBuffer(sample, buf))) goto done;

  LONGLONG t0 = ma_frames_to_hns(e->out_frames_written, e->dst_rate);
  LONGLONG t1 = ma_frames_to_hns(e->out_frames_written + (uint64_t)out_frames, e->dst_rate);
  if (FAILED(IMFSample_SetSampleTime(sample, t0))) goto done;
  if (FAILED(IMFSample_SetSampleDuration(sample, t1 - t0))) goto done;
  if (FAILED(IMFSinkWriter_WriteSample(e->writer, e->stream_index, sample))) goto done;

  e->out_frames_written += (uint64_t)out_frames;
  ok = 1;

done:
  if (sample) IMFSample_Release(sample);
  if (buf) IMFMediaBuffer_Release(buf);
  return ok;
}

/* One step: 1 more to do, 0 all written, -1 failed. */
int32_t comma_recording_encode_step(void *h) {
  ma_encode_win *e = (ma_encode_win *)h;
  if (!e || e->failed) return -1;
  if (e->eof) return 0;

  size_t out_len = 0;
  while (out_len == 0) {
    int need_read = 0;
    if (!e->eof_in) {
      uint64_t buf_end = e->buf_start + (uint64_t)e->buf_len;
      if (e->wav.sample_rate == e->dst_rate) {
        need_read = e->rs_src_idx >= buf_end;
      } else {
        need_read = (e->buf_len == 0) || (e->rs_src_idx + 2u >= buf_end);
      }
    }
    if (need_read) {
      if (!ma_win_read_more(e)) {
        e->failed = 1;
        return -1;
      }
    }

    uint64_t buf_end = e->buf_start + (uint64_t)e->buf_len;
    if (e->wav.sample_rate == e->dst_rate) {
      uint64_t limit = e->eof_in ? e->total_src_frames : buf_end;
      while (out_len < MA_WIN_OUT_FRAMES && e->rs_src_idx < limit) {
        e->out_buf[out_len++] = e->mono_buf[e->rs_src_idx - e->buf_start];
        e->rs_src_idx++;
      }
    } else {
      while (out_len < MA_WIN_OUT_FRAMES) {
        if (!e->eof_in) {
          if (e->buf_len == 0 || e->rs_src_idx + 2u >= buf_end) break;
        } else {
          if (e->rs_src_idx >= e->total_src_frames || e->buf_len == 0) break;
        }
        int16_t y0 = ma_win_sample_clamped(e, e->rs_src_idx > 0 ? e->rs_src_idx - 1u : 0u);
        int16_t y1 = ma_win_sample_clamped(e, e->rs_src_idx);
        int16_t y2 = ma_win_sample_clamped(e, e->rs_src_idx + 1u);
        int16_t y3 = ma_win_sample_clamped(e, e->rs_src_idx + 2u);
        double t = (double)e->rs_num / (double)e->dst_rate;
        e->out_buf[out_len++] = ma_catmull_rom(y0, y1, y2, y3, t);

        e->rs_num += (uint64_t)e->wav.sample_rate;
        while (e->rs_num >= (uint64_t)e->dst_rate) {
          e->rs_num -= (uint64_t)e->dst_rate;
          e->rs_src_idx++;
        }
      }
    }

    if (out_len == 0 && e->eof_in) {
      if (e->out_frames_written == 0) {
        e->failed = 1;
        return -1;
      }
      e->eof = 1;
      return 0;
    }
  }

  if (!ma_win_write_sample(e, out_len)) {
    e->failed = 1;
    return -1;
  }

  if (e->eof_in && e->rs_src_idx >= e->total_src_frames) {
    e->eof = 1;
    return 0;
  }
  return 1;
}
#else
int32_t comma_recording_encode_here(void) { return 0; }
void *comma_recording_encode_open(const char *from, const char *to) { (void)from; (void)to; return NULL; }
int32_t comma_recording_encode_step(void *h) { (void)h; return -1; }
int32_t comma_recording_encode_close(void *h) { (void)h; return -1; }
#endif
