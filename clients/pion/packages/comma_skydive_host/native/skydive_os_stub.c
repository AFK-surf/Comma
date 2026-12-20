/* Linux deterministic OS stub for SkydiveHost:
 * test gradient BGRA frames, no-op input executor, stub mic + playback. */
#include "skydive_native.h"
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

static int64_t g_frame_seq = 0;
static int32_t g_cursor_x = 640;
static int32_t g_cursor_y = 360;

static int64_t stub_mono_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static int connected = 1, scale100 = 100, active = 1;
static int focused = 1, pinned;
void sd_os_test_focus(int display) { focused = display; }
int32_t sd_os_test_display(int present, int scale) {
  connected = present;
  scale100 = scale;
  if (!connected) { active = 1; if (pinned == 2) pinned = 0; }
  return 0;
}
int32_t sd_os_set_display(int64_t id) {
  if (id != 0 && id != 1 && !(id == 2 && connected)) return -1;
  pinned = (int)id;
  return 0;
}
int32_t sd_os_list_displays(char *buf, int32_t cap) {
  if (!buf || cap < 2) return -1;
  char extra[256] = "";
  if (connected) snprintf(extra, sizeof extra,
    ",{\"id\":2,\"name\":\"Secondary\",\"x\":1920,\"y\":0,\"w\":1920,\"h\":1080,\"scale\":%.2f,\"primary\":false}", scale100 / 100.);
  int n = snprintf(buf, cap, "[{\"id\":1,\"name\":\"Primary\",\"x\":0,\"y\":0,\"w\":1920,\"h\":1080,\"scale\":1,\"primary\":true}%s]", extra);
  return n < cap ? n : -1;
}
int32_t sd_os_screen_geometry_ex(int32_t *x,int32_t *y,int32_t *w,int32_t *h,int32_t *scale,int64_t *id) {
  active = pinned ? pinned : (connected ? focused : 1);
  *x = active == 2 ? 1920 : 0; *y = 0; *w = 1920; *h = 1080;
  *scale = active == 2 ? scale100 : 100; *id = active;
  return 0;
}

void sd_os_screen_bounds(int32_t *out_xywh) {
  if (!out_xywh) return;
  out_xywh[0] = active == 2 ? 1920 : 0;
  out_xywh[1] = 0;
  out_xywh[2] = 1920;
  out_xywh[3] = 1080;
}

void sd_os_capture_reset(void) {}

int32_t sd_os_capture_bgra(uint8_t *buf, int32_t w, int32_t h) {
  int64_t wall, mono, seq;
  return sd_os_capture_bgra_meta(buf, w, h, &wall, &mono, &seq);
}

int32_t sd_os_capture_bgra_meta(uint8_t *buf, int32_t w, int32_t h,
                                int64_t *wall, int64_t *mono, int64_t *seq) {
  if (!buf || w <= 0 || h <= 0) return -1;
  *wall = sd_now_ms();
  *mono = sd_mono_us();
  *seq = ++g_frame_seq;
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

static uint32_t held_buttons;
int32_t sd_os_mouse_button(int32_t button, int32_t down, int32_t x, int32_t y) {
  if (button < 0 || button > 2) return -1;
  if (down) held_buttons |= 1u << button;
  else held_buttons &= ~(1u << button);
  g_cursor_x = x;
  g_cursor_y = y;
  return 0;
}

int32_t sd_os_mouse_button_clicks(int32_t button, int32_t down, int32_t x, int32_t y, int32_t count) {
  (void)count;
  return sd_os_mouse_button(button, down, x, y);
}

int32_t sd_os_mouse_scroll(int32_t dx, int32_t dy) {
  (void)dx; (void)dy;
  return 0;
}

static int32_t held_keys, typed_chunks;
static int escape_stop;
void sd_os_stub_trigger_escape_stop(void) { escape_stop = 1; }
int32_t sd_os_take_escape_stop(void) {
  int stop = escape_stop;
  escape_stop = 0;
  return stop;
}
int32_t sd_os_stub_held_keys(void) { return held_keys; }
int32_t sd_os_stub_typed_chunks(void) { return typed_chunks; }
int32_t sd_os_key_event(const char *key, int32_t down) {
  // Exercise unmapped printable keys without a desktop layout.
  if (down == 2) return !strcmp(key,"@") || !strcmp(key,"^") ? -1 : 0;
  if (down) held_keys++;
  else if (held_keys > 0) held_keys--;
  return 0;
}

int32_t sd_os_type_utf8(const char *utf8) {
  (void)utf8;
  typed_chunks++;
  return 0;
}

int32_t sd_os_has_held_input(void) { return held_buttons || held_keys; }

int32_t sd_os_release_all(void) {
  held_buttons = 0;
  held_keys = 0;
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
  if (device_name && *device_name && strcmp(device_name, "Default Stub Mic")) {
    g_stub_mic_open = 0;
    return -1;
  }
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

static int64_t net_epoch;
int64_t sd_os_network_epoch(void) { return net_epoch; }
void sd_os_stub_network_change(void) { ++net_epoch; }
void sd_os_network_close(void) {}
int32_t sd_os_route_changed(void) { return 0; }
int32_t sd_os_audio_reset(void) { return 0; }
void sd_os_audio_unwatch(void) {}
int32_t sd_os_audio_close(void) { return 0; }

// Decimal trace for host tests: 1 = start, 2 = speech, 3 = stop.
static int audio_events;
int32_t sd_os_stub_audio_events(void) { int events = audio_events; audio_events = 0; return events; }
int32_t sd_os_audio_play_pcm(const int16_t *pcm, int32_t samples) {
  audio_events = (audio_events % 1000) * 10 + 2;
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

static uint32_t input_mask;
static int64_t input_time, foreground_id;
// Repeated readiness checks must not consume pending takeover events.
int32_t sd_os_input_monitor_start(void) { return 0; }
void sd_os_input_monitor_stop(void) { input_mask = 0; }
void sd_os_stub_inject_user_input(uint32_t mask, int64_t now_ms) {
  input_mask |= mask;
  input_time = now_ms;
}
uint32_t sd_os_poll_user_input(int64_t *last_ms) {
  uint32_t mask = input_mask;
  *last_ms = input_time;
  input_mask = 0;
  return mask;
}
void sd_os_stub_set_frontmost_window(int64_t id) { foreground_id = id; }
int64_t sd_os_frontmost_window_id(void) { return foreground_id; }

#include "skydive_capture.h"

static uint32_t permissions = 7;
static char blocked[256];
void sd_os_stub_set_permissions(uint32_t mask) { permissions = mask; }
uint32_t sd_os_check_permissions(void) { return permissions; }
static char last_pane[32];
static int pane_count;
int32_t sd_os_open_permission_settings(const char *kind) {
  snprintf(last_pane, sizeof last_pane, "%s", kind);
  ++pane_count;
  return 0;
}
int32_t sd_os_test_pane(const char *expected) {
  int count = strcmp(expected, last_pane) ? -1 : pane_count;
  pane_count = 0;
  last_pane[0] = 0;
  return count;
}
void sd_os_stub_set_guardrail(const char *reason) {
  snprintf(blocked, sizeof blocked, "%s", reason ? reason : "");
}
int32_t sd_os_check_input_guardrail(char *reason, int32_t cap) {
  return *blocked && !sd_allow_forbidden() ? sd_block(reason, cap, blocked) : 0;
}
static char dismissed[SD_ID_CAP];
void sd_os_stub_dismiss(const char *id) { snprintf(dismissed, sizeof dismissed, "%s", id); }
int32_t sd_os_overlay_poll_dismissed_id(char *buf, int32_t cap) {
  int n = snprintf(buf, (size_t)cap, "%s", dismissed);
  dismissed[0] = 0;
  return n;
}
void sd_os_overlay_click_ripple(double nx, double ny) { (void)nx; (void)ny; }
int32_t sd_os_earcon(int32_t up) { audio_events = (audio_events % 1000) * 10 + (up ? 1 : 3); return 0; }
void sd_os_overlay_wait(int32_t ms) { sd_sleep_ms(ms); }
