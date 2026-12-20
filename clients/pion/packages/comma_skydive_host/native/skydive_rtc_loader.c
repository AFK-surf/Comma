/* Runtime dynamic loader for the minimal Rust `skydive_rtc` media library.
 * Looks up `SKYDIVE_RTC_LIB`, beside the executable, or standard OS library paths. */
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
typedef HMODULE sd_lib_t;
static sd_lib_t sd_dlopen(const char *path) {
  int n = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc(sizeof(wchar_t) * (size_t)n);
  if (!w) return NULL;
  MultiByteToWideChar(CP_UTF8, 0, path, -1, w, n);
  HMODULE h = LoadLibraryExW(w, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
  if (!h) h = LoadLibraryW(w);
  free(w);
  return h;
}
static void *sd_dlsym(sd_lib_t h, const char *name) { return (void *)GetProcAddress(h, name); }
static const char *SD_RTC_DEFAULT_NAME = "skydive_rtc.dll";
#else
#include <dlfcn.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
static const char *SD_RTC_DEFAULT_NAME = "libskydive_rtc.dylib";
#else
static const char *SD_RTC_DEFAULT_NAME = "libskydive_rtc.so";
#endif
typedef void *sd_lib_t;
static sd_lib_t sd_dlopen(const char *path) { return dlopen(path, RTLD_NOW | RTLD_LOCAL); }
static void *sd_dlsym(sd_lib_t h, const char *name) { return dlsym(h, name); }
#endif

typedef void *(*fn_new_t)(int32_t, uint32_t, uint32_t);
typedef char *(*fn_create_offer_t)(void *);
typedef int32_t (*fn_set_answer_t)(void *, const char *);
typedef char *(*fn_mock_answer_t)(void *, const char *);
typedef int32_t (*fn_push_video_t)(void *, const uint8_t *, size_t, uint32_t, uint32_t, const uint8_t *, size_t);
typedef int32_t (*fn_push_audio_t)(void *, const int16_t *, size_t);
typedef int32_t (*fn_pull_audio_t)(void *, int16_t *, size_t);
typedef int32_t (*fn_dc_send_t)(void *, int32_t, const uint8_t *, size_t);
typedef uint8_t *(*fn_dc_poll_t)(void *, int32_t *, size_t *, int32_t);
typedef int32_t (*fn_is_conn_t)(void *);
typedef int32_t (*fn_is_failed_t)(void *);
typedef char *(*fn_diag_t)(void *);
typedef void (*fn_close_t)(void *);
typedef void (*fn_free_str_t)(char *);
typedef void (*fn_free_bytes_t)(uint8_t *, size_t);

#if defined(__APPLE__) || defined(_WIN32)
typedef int32_t (*feedback_fn)(void *,int32_t *,uint32_t *);
typedef int32_t (*h264_fn)(void *,const uint8_t *,size_t);
typedef void (*processed_fn)(void *,int32_t);
extern int32_t sd_os_voice_processed(void);
static processed_fn processed;
#endif
#if defined(__APPLE__) || defined(_WIN32)
static feedback_fn feedback;
static h264_fn h264;
extern int32_t sd_os_materialize_bgra(uint8_t *,int,int,int);
extern int32_t sd_os_submit_h264(void *,const uint8_t *,int32_t,h264_fn);
int32_t sd_rtc_take_feedback(void *h,int32_t *force,uint32_t *rate) {
  return h264 && feedback ? feedback(h,force,rate) : -1;
}
#endif
static fn_set_answer_t g_ice_servers;
static fn_is_conn_t g_ice_state;
static sd_lib_t g_lib = NULL;
static fn_new_t g_new = NULL;
static fn_create_offer_t g_create_offer = NULL;
static fn_set_answer_t g_set_answer = NULL;
static fn_mock_answer_t g_mock_answer = NULL;
typedef uint64_t (*video_stats_fn)(void *);
static video_stats_fn g_video_stats;
int64_t sd_rtc_written_video_stats(void *h) {
  // Older libraries can still stream but cannot establish freshness.
  return h && g_video_stats ? (int64_t)g_video_stats(h) : 0;
}
static fn_push_video_t g_push_video = NULL;
static fn_push_audio_t g_push_audio = NULL;
static fn_pull_audio_t g_pull_audio = NULL;
static fn_dc_send_t g_dc_send = NULL;
static fn_dc_poll_t g_dc_poll = NULL;
static fn_is_conn_t g_is_conn = NULL;
static fn_is_failed_t g_is_failed = NULL; /* optional: older libraries lack it */
static fn_diag_t g_diag = NULL;           /* optional: older libraries lack it */
static fn_close_t g_clear_rx_audio = NULL; /* optional on older libraries */
static void (*g_played)(void *, const int16_t *, size_t);
static fn_close_t g_reset_echo = NULL; /* optional on older libraries */
static fn_close_t g_close = NULL;
static fn_free_str_t g_free_str = NULL;
static fn_free_bytes_t g_free_bytes = NULL;

static int resolve_all(sd_lib_t h) {
  if (!h) return 0;
#if defined(__APPLE__) || defined(_WIN32)
  processed = (processed_fn)sd_dlsym(h,"skydive_rtc_voice_processed");
#endif
#if defined(__APPLE__) || defined(_WIN32)
  feedback = (feedback_fn)sd_dlsym(h,"skydive_rtc_take_feedback");
  h264 = (h264_fn)sd_dlsym(h,"skydive_rtc_push_video_h264");
#endif
  g_ice_servers = (fn_set_answer_t)sd_dlsym(h, "skydive_rtc_set_ice_servers");
  g_ice_state = (fn_is_conn_t)sd_dlsym(h, "skydive_rtc_ice_state");
  g_new = (fn_new_t)sd_dlsym(h, "skydive_rtc_new");
  g_create_offer = (fn_create_offer_t)sd_dlsym(h, "skydive_rtc_create_offer");
  g_set_answer = (fn_set_answer_t)sd_dlsym(h, "skydive_rtc_set_answer");
  g_mock_answer = (fn_mock_answer_t)sd_dlsym(h, "skydive_rtc_mock_answer");
  g_video_stats = (video_stats_fn)sd_dlsym(h, "skydive_rtc_written_video_stats");
  g_push_video = (fn_push_video_t)sd_dlsym(h, "skydive_rtc_push_video_bgra");
  g_push_audio = (fn_push_audio_t)sd_dlsym(h, "skydive_rtc_push_audio_pcm");
  g_pull_audio = (fn_pull_audio_t)sd_dlsym(h, "skydive_rtc_pull_audio_pcm");
  g_dc_send = (fn_dc_send_t)sd_dlsym(h, "skydive_rtc_dc_send");
  g_dc_poll = (fn_dc_poll_t)sd_dlsym(h, "skydive_rtc_dc_poll");
  g_is_conn = (fn_is_conn_t)sd_dlsym(h, "skydive_rtc_is_connected");
  g_clear_rx_audio = (fn_close_t)sd_dlsym(h, "skydive_rtc_clear_rx_audio");
  g_played = (void (*)(void *, const int16_t *, size_t))sd_dlsym(h, "skydive_rtc_played");
  g_reset_echo = (fn_close_t)sd_dlsym(h, "skydive_rtc_reset_echo");
  g_close = (fn_close_t)sd_dlsym(h, "skydive_rtc_close");
  g_free_str = (fn_free_str_t)sd_dlsym(h, "skydive_rtc_free_str");
  g_free_bytes = (fn_free_bytes_t)sd_dlsym(h, "skydive_rtc_free_bytes");
  g_is_failed = (fn_is_failed_t)sd_dlsym(h, "skydive_rtc_is_failed");
  g_diag = (fn_diag_t)sd_dlsym(h, "skydive_rtc_diag");
  if (!g_new || !g_create_offer || !g_set_answer || !g_push_video ||
      !g_push_audio || !g_dc_send || !g_dc_poll || !g_is_conn ||
      !g_close || !g_free_str || !g_free_bytes) {
    return 0;
  }
  g_lib = h;
  return 1;
}

static int get_exe_dir(char *out, size_t cap) {
#ifdef _WIN32
  DWORD n = GetModuleFileNameA(NULL, out, (DWORD)cap);
  if (n == 0 || n >= cap) return 0;
  char *slash = strrchr(out, '\\');
  if (slash) *slash = 0;
  return 1;
#elif defined(__APPLE__)
  uint32_t sz = (uint32_t)cap;
  if (_NSGetExecutablePath(out, &sz) != 0) return 0;
  char *slash = strrchr(out, '/');
  if (slash) *slash = 0;
  return 1;
#else
  ssize_t n = readlink("/proc/self/exe", out, cap - 1);
  if (n <= 0) return 0;
  out[n] = 0;
  char *slash = strrchr(out, '/');
  if (slash) *slash = 0;
  return 1;
#endif
}

int32_t sd_rtc_load(const char *explicit_path) {
  if (g_lib) return 1;
  if (explicit_path && explicit_path[0]) {
    if (resolve_all(sd_dlopen(explicit_path))) return 1;
  }
  const char *env_p = getenv("SKYDIVE_RTC_LIB");
  if (env_p && env_p[0]) {
    if (resolve_all(sd_dlopen(env_p))) return 1;
  }
  char exe_dir[1024];
  if (get_exe_dir(exe_dir, sizeof(exe_dir))) {
    char cand[1280];
#ifdef _WIN32
    snprintf(cand, sizeof(cand), "%s\\%s", exe_dir, SD_RTC_DEFAULT_NAME);
#else
    snprintf(cand, sizeof(cand), "%s/%s", exe_dir, SD_RTC_DEFAULT_NAME);
#endif
    if (resolve_all(sd_dlopen(cand))) return 1;
  }
  return 0;
}

void *sd_rtc_new(int32_t mock_mode, int32_t video_w, int32_t video_h) {
  if (!g_lib && !sd_rtc_load(NULL)) return NULL;
  return g_new(mock_mode, (uint32_t)video_w, (uint32_t)video_h);
}

char *sd_rtc_create_offer(void *h) {
  return (g_create_offer && h) ? g_create_offer(h) : NULL;
}

int32_t sd_rtc_set_answer(void *h, const char *sdp) {
  return (g_set_answer && h && sdp) ? g_set_answer(h, sdp) : -1;
}

char *sd_rtc_mock_answer(void *h, const char *offer_sdp) {
  return (g_mock_answer && h && offer_sdp) ? g_mock_answer(h, offer_sdp) : NULL;
}

int32_t sd_rtc_push_video_bgra(void *h, uint8_t *bgra, int32_t len, int32_t w, int32_t h_px, const uint8_t *sei, int32_t sei_len) {
  if (!g_push_video || !h || !bgra || len <= 0) return -1;
#if defined(__APPLE__) || defined(_WIN32)
  if (h264) {
    int rc = sd_os_submit_h264(h,sei,sei_len,h264);
    // A busy slot still owns a reference picture. BGRA would replace it.
    if (rc == 0 || rc == -3) return rc;
  }
  if (!sd_os_materialize_bgra(bgra,w,h_px,len)) return -1;
#endif
  return g_push_video(h, bgra, (size_t)len, (uint32_t)w, (uint32_t)h_px, sei, sei_len > 0 ? (size_t)sei_len : 0);
}

int32_t sd_rtc_push_audio_pcm(void *h, const int16_t *pcm, int32_t samples) {
  if (!g_push_audio || !h) return -1;
#if defined(__APPLE__) || defined(_WIN32)
  if (processed) processed(h,sd_os_voice_processed());
#endif
  return g_push_audio(h, pcm, samples > 0 ? (size_t)samples : 0);
}

void sd_rtc_played(void *h, const int16_t *pcm, int32_t n) {
  /* Legacy libraries already account for the frame on pull. */
  if (g_played && h && pcm && n > 0) g_played(h, pcm, (size_t)n);
}

static int32_t stub_echo_resets;
int32_t sd_rtc_stub_echo_resets(void) { return stub_echo_resets; }

void sd_rtc_reset_echo(void *h) {
  if (!h) {
#if !defined(__APPLE__) && !defined(_WIN32)
    ++stub_echo_resets;
#endif
    return;
  }
  if (g_reset_echo) g_reset_echo(h);
  else if (g_clear_rx_audio) g_clear_rx_audio(h);
}

void sd_rtc_clear_rx_audio(void *h) {
  if (g_clear_rx_audio && h) g_clear_rx_audio(h);
}

int32_t sd_rtc_pull_audio_pcm(void *h, int16_t *out_pcm, int32_t max_samples) {
  if (!g_pull_audio || !h || !out_pcm || max_samples <= 0) return 0;
  return g_pull_audio(h, out_pcm, (size_t)max_samples);
}

int32_t sd_rtc_dc_send(void *h, int32_t is_binary, const uint8_t *data, int32_t len) {
  if (!g_dc_send || !h) return -1;
  return g_dc_send(h, is_binary, data, len > 0 ? (size_t)len : 0);
}

uint8_t *sd_rtc_dc_poll(void *h, int32_t *out_is_binary, int64_t *out_len, int32_t timeout_ms) {
  if (!g_dc_poll || !h) {
    if (out_len) *out_len = 0;
    return NULL;
  }
  size_t sz = 0;
  int32_t bin = 0;
  uint8_t *p = g_dc_poll(h, &bin, &sz, timeout_ms);
  if (out_is_binary) *out_is_binary = bin;
  if (out_len) *out_len = (int64_t)sz;
  return p;
}

int32_t sd_rtc_is_connected(void *h) {
  return (g_is_conn && h) ? g_is_conn(h) : 0;
}

int32_t sd_rtc_is_failed(void *h) {
  return (g_is_failed && h) ? g_is_failed(h) : 0;
}

char *sd_rtc_diag(void *h) {
  return (g_diag && h) ? g_diag(h) : NULL;
}

void sd_rtc_close(void *h) {
  if (g_close && h) g_close(h);
}

void sd_rtc_free_str(char *p) {
  if (g_free_str && p) g_free_str(p);
}

void sd_rtc_free_bytes(uint8_t *p, int64_t len) {
  if (g_free_bytes && p && len > 0) g_free_bytes(p, (size_t)len);
}

int32_t sd_rtc_set_ice_servers(void *h, const char *json) {
  return g_ice_servers ? g_ice_servers(h, json) : -1;
}
int32_t sd_rtc_ice_state(void *h) {
  return g_ice_state ? g_ice_state(h) : 0;
}
