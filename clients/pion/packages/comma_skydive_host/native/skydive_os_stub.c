/* Linux deterministic OS stub for SkydiveHost:
 * test gradient BGRA frames, no-op input executor, stub mic + playback. */
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <stdlib.h>
#include "skydive_diag_posix.h"

void sd_os_diag_log(const char *line) {
  const char *tmp = getenv("TMPDIR");
  char path[4096];
  int n = snprintf(path, sizeof(path), "%s/comma-skydive-host.log", tmp && *tmp ? tmp : "/tmp");
  if (n > 0 && (size_t)n < sizeof(path)) sd_diag_append(path, line);
}

static uint32_t g_frame_seq = 0;
static int32_t g_cursor_x = 640;
static int32_t g_cursor_y = 360;

static int64_t stub_mono_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

void sd_os_screen_bounds(int32_t *out_xywh) {
  if (!out_xywh) return;
  out_xywh[0] = 0;
  out_xywh[1] = 0;
  out_xywh[2] = 1920;
  out_xywh[3] = 1080;
}

int32_t sd_os_capture_bgra(uint8_t *buf, int32_t w, int32_t h) {
  if (!buf || w <= 0 || h <= 0) return -1;
  g_frame_seq++;
  for (int32_t y = 0; y < h; y++) {
    for (int32_t x = 0; x < w; x++) {
      int32_t idx = (y * w + x) * 4;
      buf[idx + 0] = (uint8_t)((x + (int32_t)g_frame_seq) & 0xFF);
      buf[idx + 1] = (uint8_t)((y * 255) / (h > 0 ? h : 1));
      buf[idx + 2] = 48;
      buf[idx + 3] = 255;
    }
  }
  return w * h * 4;
}

int32_t sd_os_cursor_pos(int32_t *out_xy) {
  if (!out_xy) return -1;
  out_xy[0] = g_cursor_x;
  out_xy[1] = g_cursor_y;
  return 0;
}

int32_t sd_os_mouse_move(int32_t x, int32_t y) {
  g_cursor_x = x;
  g_cursor_y = y;
  return 0;
}

int32_t sd_os_mouse_button(int32_t button, int32_t down, int32_t x, int32_t y) {
  (void)button; (void)down;
  g_cursor_x = x;
  g_cursor_y = y;
  return 0;
}

int32_t sd_os_mouse_scroll(int32_t dx, int32_t dy) {
  (void)dx; (void)dy;
  return 0;
}

int32_t sd_os_key_event(const char *key, int32_t down) {
  (void)key; (void)down;
  return 0;
}

int32_t sd_os_type_utf8(const char *utf8) {
  (void)utf8;
  return 0;
}

int32_t sd_os_release_all(void) {
  return 0;
}

int32_t sd_os_list_mics(uint8_t *out_buf, int32_t out_cap) {
  const char *def = "Default Stub Mic";
  int32_t n = (int32_t)strlen(def);
  if (!out_buf || out_cap <= n) return 0;
  memcpy(out_buf, def, (size_t)n);
  return n;
}

static int32_t g_stub_mic_open = 0;
static int32_t g_stub_mic_avail = 0;
static int64_t g_stub_mic_last_ms = 0;

int32_t sd_os_mic_open(const char *device_name) {
  (void)device_name;
  g_stub_mic_open = 1;
  g_stub_mic_avail = 960;
  g_stub_mic_last_ms = stub_mono_ms();
  return 0;
}

int32_t sd_os_mic_available_samples(void) {
  if (!g_stub_mic_open) return 0;
  int64_t now = stub_mono_ms();
  int64_t dt = now - g_stub_mic_last_ms;
  if (dt >= 20) {
    int64_t add = (dt * 48LL);
    g_stub_mic_last_ms = now;
    if (add > 4800) add = 4800;
    g_stub_mic_avail += (int32_t)add;
    if (g_stub_mic_avail > 4800) g_stub_mic_avail = 4800;
  }
  return g_stub_mic_avail;
}

int32_t sd_os_mic_read_pcm(int16_t *out_pcm, int32_t samples) {
  if (!out_pcm || samples <= 0) return 0;
  memset(out_pcm, 0, (size_t)samples * sizeof(int16_t));
  if (g_stub_mic_avail >= samples) {
    g_stub_mic_avail -= samples;
  } else {
    g_stub_mic_avail = 0;
  }
  return samples;
}

void sd_os_mic_close(void) {
  g_stub_mic_open = 0;
  g_stub_mic_avail = 0;
}

void sd_os_audio_close(void) {}

int32_t sd_os_audio_play_pcm(const int16_t *pcm, int32_t samples) {
  (void)pcm; (void)samples;
  return 0;
}

void sd_os_overlay_update(const char *json, int32_t visible, double x, double y) {
  (void)json;
  (void)visible;
  (void)x;
  (void)y;
}
void sd_os_overlay_clear(void) {}
void sd_os_overlay_pump(void) {}
