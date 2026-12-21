#pragma once
#include <stdint.h>
#include <math.h>
#include <stddef.h>

static inline int sd_rects_intersect(int32_t l1, int32_t t1, int32_t r1, int32_t b1,
                                     int32_t l2, int32_t t2, int32_t r2, int32_t b2) {
  return l1 < r1 && t1 < b1 && l2 < r2 && t2 < b2 &&
         l1 < r2 && r1 > l2 && t1 < b2 && b1 > t2;
}

// A zero entry means unmapped. Mac keycode zero is a valid physical key.
typedef struct { uint16_t code_plus_one; int shift; } sd_key;
typedef struct { sd_key keys[128]; } sd_layout;

static inline unsigned sd_key_char(unsigned c) {
  if (c < 32 || c >= 127) return 0;
  return c >= 'A' && c <= 'Z' ? c + ('a'-'A') : c;
}

static inline void sd_map_key(sd_layout *map, unsigned c, unsigned code, int shift) {
  unsigned index = sd_key_char(c);
  if (!index || (map->keys[index].code_plus_one && (shift || !map->keys[index].shift))) return;
  map->keys[index] = (sd_key){(uint16_t)(code+1),shift};
}

// VkKeyScanEx encodes modifiers in its high byte. Never synthesize AltGr,
// Control or a shortcut modifier for a printable key.
static inline sd_key sd_scan_key(int scan) {
  if (scan < 0 || scan > 0x1ff || !(scan & 255)) return (sd_key){0,0};
  return (sd_key){(uint16_t)((scan & 255)+1),scan >> 8};
}

static inline int sd_auto_shift(sd_key key, unsigned c, int shift_down) {
  return key.shift && !shift_down && !(c >= 'a' && c <= 'z');
}

static inline int32_t sd_wheel_units(double pixels, int delta) {
  int32_t units = (int32_t)llround(pixels * (double)delta / 100.0);
  if (pixels != 0 && units > -12 && units < 12) return pixels < 0 ? -12 : 12;
  return units;
}

static inline size_t sd_first_slice(const uint8_t *data, size_t size) {
  for (size_t i = 0; i + 3 < size; ++i) {
    if (data[i] || data[i+1] || data[i+2] != 1) continue;
    unsigned type = data[i+3] & 31;
    if (type >= 1 && type <= 5) return i && !data[i-1] ? i-1 : i;
  }
  return size;
}
#include <wchar.h>
#include <string.h>

// The compositor can retain a static display timestamp indefinitely.
// Report that PTS in STIME, independently of the request fence.
static inline int64_t capture_sample_us(int64_t requested, int64_t now_us,
                                        int valid_pts, int64_t age_us) {
  if (!valid_pts || age_us < 0 || age_us >= now_us) return requested;
  return now_us - age_us;
}

// A new sequence alone can be a late callback from a previous request.
static inline int capture_matches_request(int64_t started, int64_t fence, int64_t seq, int64_t previous) {
  return started >= fence && seq > previous;
}

// Only an explicit, complete device name can select a non-default input.
static inline int mic_name_matches(const char *listed, const char *requested) {
  return *listed && strcmp(listed, requested) == 0;
}

// Reject old QPC values before scaling. The multiplication must fit even for
// a corrupt counter or a display that has been idle for days.
static inline int64_t sd_present_age_us(int64_t now, int64_t shown, int64_t hz) {
  if (hz <= 0 || shown <= 0 || shown > now) return -1;
  int64_t ticks = now - shown;
  if (ticks > hz || ticks > INT64_MAX / 1000000) return -1;
  return ticks * 1000000 / hz;
}

// WinMM truncates names to MAXPNAMELEN - 1 UTF-16 code units. Prefer an exact
// match and never choose between two endpoints with the same truncated name.
static inline int sd_wave_match(const wchar_t *listed, const wchar_t *wanted, size_t limit) {
  if (!*listed || !*wanted) return 0;
  if (!wcscmp(listed,wanted)) return 2;
  return wcslen(listed)==limit && !wcsncmp(listed,wanted,limit);
}

static inline void sd_parse_color(const char *s, uint8_t rgba[4]) {
  static const struct { const char *name; uint32_t rgb; } palette[] = {
    {"purple",0xa78bfa}, {"amber",0xf59e0b}, {"yellow",0xf59e0b}, {"red",0xef4444},
    {"green",0x22c55e}, {"white",0xf8fafc}, {"blue",0x1040f2}
  };
  uint32_t color = 0x38bdf8ffu;
  if (s && *s=='#') {
    size_t len = strlen(++s);
    if (len==6 || len==8) {
      uint32_t value = 0;
      size_t i = 0;
      for (; i<len; ++i) {
        int c = s[i];
        int digit;
        if (c>='0' && c<='9') digit=c-'0';
        else if (c>='a' && c<='f') digit=c-'a'+10;
        else if (c>='A' && c<='F') digit=c-'A'+10;
        else break;
        value = (value<<4) | (uint32_t)digit;
      }
      if (i==len) color = len==6 ? (value<<8)|255u : value;
    }
  } else if (s) {
    for (size_t i=0; i<sizeof palette/sizeof palette[0]; ++i)
      if (!strcmp(s,palette[i].name)) color=(palette[i].rgb<<8)|255u;
  }
  for (int i=0; i<4; ++i) rgba[i]=(uint8_t)(color>>(24-8*i));
}

static inline int sd_escape_press(int64_t *previous, int64_t now) {
  int stop = *previous > 0 && now >= *previous && now-*previous <= 500000;
  *previous = stop ? 0 : now;
  return stop;
}
int32_t sd_os_take_escape_stop(void);
void sd_os_stub_trigger_escape_stop(void);
int64_t sd_now_ms(void);
int64_t sd_mono_us(void);
// Positive byte count for a new frame, zero while pending, negative on failure.
int32_t sd_os_capture_bgra_meta(uint8_t *buf, int32_t w, int32_t h,
                                int64_t *wall, int64_t *mono, int64_t *seq);
int32_t sd_os_capture_bgra(uint8_t *buf, int32_t w, int32_t h);
int32_t sd_os_mouse_button_clicks(int32_t button, int32_t down, int32_t x, int32_t y, int32_t count);
void sd_os_capture_reset(void);
int32_t sd_os_audio_reset(void);
int32_t sd_os_stub_audio_events(void);
int32_t sd_os_earcon(int32_t up);
void sd_os_overlay_wait(int32_t ms);

// WinMM can complete the four input slots out of order.
static inline int mic_ready_slot(int next, unsigned ready) {
  for (int offset = 0; offset < 4; ++offset) {
    int slot = (next + offset) % 4;
    if (ready & (1u << slot)) return slot;
  }
  return -1;
}

// Pure card placement in top-left screen coordinates. Both hosts place the
// measured card (including padding), never the glyph bounds.

typedef struct { int left, top, right, bottom; } OverlayRect;

#if defined(__APPLE__) && defined(__OBJC__)
typedef NSRect PlacedRect;
static inline OverlayRect overlay_bounds(NSRect r) {
  OverlayRect bounds = {(int)NSMinX(r), (int)NSMinY(r), (int)NSMaxX(r), (int)NSMaxY(r)};
  return bounds;
}
#else
typedef OverlayRect PlacedRect;
static inline OverlayRect overlay_bounds(OverlayRect r) { return r; }
#endif

// Try each direction monotonically so cards near an edge cannot bounce
// between the same two neighbours. Never paint through an earlier label.
static inline int overlay_place(int x, int y, int w, int h, int sw, int sh, int gap,
                                const PlacedRect *placed, int count, OverlayRect *out) {
  if (count >= 64 || w > sw - 32 || h > sh - 32) return 0;
  if (x < 16) x = 16;
  if (y < 16) y = 16;
  if (x > sw - w - 16) x = sw - w - 16;
  if (y > sh - h - 16) y = sh - h - 16;
  int left = x, top = y, direction = 0;
  for (int round = 0; round < 16; ++round) {
    int j = 0;
    for (; j < count; ++j) {
      OverlayRect r = overlay_bounds(placed[j]);
      if (left + w <= r.left || left >= r.right || top + h <= r.top || top >= r.bottom) continue;
      if (direction == 0 && r.bottom + gap + h <= sh - 16) {
        top = r.bottom + gap;
      } else if (direction <= 1 && r.top - gap - h >= 16) {
        direction = 1;
        top = r.top - gap - h;
      } else if (direction <= 2 && r.right + gap + w <= sw - 16) {
        direction = 2;
        left = r.right + gap;
        top = y;
      } else if (r.left - gap - w >= 16) {
        direction = 3;
        left = r.left - gap - w;
        top = y;
      } else {
        return 0;
      }
      break;
    }
    if (j == count) {
      OverlayRect card = {left, top, left + w, top + h};
      *out = card;
      return 1;
    }
  }
  return 0;
}

#define SD_INJECTED_EVENT_MAGIC INT64_C(0x53444D4F4E49544F)
enum { SD_USER_INPUT_POINTER = 1, SD_USER_INPUT_CLICK = 2,
       SD_USER_INPUT_KEY = 4, SD_USER_INPUT_FOCUS = 8, SD_USER_INPUT_LOST = 16 };
int32_t sd_os_input_monitor_start(void);
void sd_os_input_monitor_stop(void);
uint32_t sd_os_poll_user_input(int64_t *last_ms);
int64_t sd_os_frontmost_window_id(void);
void sd_os_stub_inject_user_input(uint32_t mask, int64_t now_ms);
void sd_os_stub_set_frontmost_window(int64_t id);

// Return basis points. Equal weighting of samples makes this independent of resolution.
typedef struct { uint16_t luma[32*24]; } sd_grid;

static inline void sd_sample_grid(sd_grid *grid, const uint8_t *src, size_t stride, int w, int h) {
  for (int y = 0; y < 24; ++y) for (int x = 0; x < 32; ++x) {
    const uint8_t *p = src + ((2*y+1)*(size_t)h/48)*stride + ((2*x+1)*(size_t)w/64)*4;
    grid->luma[y*32+x] = 29*p[0] + 150*p[1] + 77*p[2];
  }
}

static inline int32_t sd_grid_diff(const sd_grid *a, const sd_grid *b) {
  int changed = 0;
  for (int i = 0; i < 768; i++) {
    int delta = a->luma[i] - b->luma[i];
    if (delta > 12*256 || delta < -12*256) ++changed;
  }
  return changed * 10000 / 768;
}

int32_t sd_os_capture_request(void *rtc, int32_t w, int32_t h, int64_t requested);
uint8_t *sd_os_capture_poll(int64_t *wall, int64_t *mono, int64_t *seq, int32_t *diff);
int64_t sd_os_capture_fence_us(void);
void sd_os_capture_finish(int32_t sent);
void sd_os_capture_stop(void);
void sd_sleep_ms(int32_t ms);

int32_t sd_os_list_displays(char *buf, int32_t cap);
int32_t sd_os_set_display(int64_t id);
void sd_os_screen_bounds(int32_t *bounds);
int32_t sd_os_screen_geometry_ex(int32_t *x, int32_t *y, int32_t *w, int32_t *h,
                                int32_t *scale, int64_t *active);

#include <stdlib.h>
#include <stdio.h>
enum { SD_PERM_SCREEN = 1, SD_PERM_ACCESSIBILITY = 2, SD_PERM_MICROPHONE = 4 };
uint32_t sd_os_check_permissions(void);
int32_t sd_os_open_permission_settings(const char *kind);
int32_t sd_os_check_input_guardrail(char *reason, int32_t cap);
static inline int sd_allow_forbidden(void) {
  const char *override_value = getenv("SKYDIVE_ALLOW_FORBIDDEN_TARGETS");
  return override_value && strcmp(override_value, "1") == 0;
}
static inline int sd_block(char *reason, int cap, const char *message) {
  if (!reason || cap <= 1) return 1;
  int n = snprintf(reason, (size_t)cap, "%s", message);
  return n > 0 && n < cap ? n : cap - 1;
}
#define SD_PASSWORD_BLOCK "Blocked: password manager or system security dialog"

#define SD_NOTE_SAMPLES 2880
static inline int16_t sd_earcon_sample(int i, int up) {
  if (i < 0 || i >= 2 * SD_NOTE_SAMPLES) return 0;
  const double tau = 6.283185307179586;
  const int hz = i < SD_NOTE_SAMPLES ? 523 : (up ? 659 : 392);
  int j = i % SD_NOTE_SAMPLES;
  double window = .5 - .5 * cos(tau * j / (SD_NOTE_SAMPLES - 1));
  return (int16_t)(3932 * window * sin(tau * hz * j / 48000.0));
}

typedef struct {
  double x, y, tx, ty, rx[4], ry[4];
  int64_t ripple_end[4], last_us;
  int moving;
} SdMotion;

static inline int sd_animating(const SdMotion *m) {
  for (int i=0; i<4; ++i) if (m->ripple_end[i]) return 1;
  return m->moving;
}

static inline void sd_ripple(SdMotion *m, double x, double y, int64_t now) {
  int slot=0;
  for (int i=1; i<4; ++i)
    if (m->ripple_end[i] < m->ripple_end[slot]) slot=i;
  m->rx[slot]=x;
  m->ry[slot]=y;
  m->ripple_end[slot]=now+220000;
}

static inline void sd_target(SdMotion *m, int animate, double x, double y) {
  if (!m->moving || !animate) m->last_us = 0;
  m->tx = x; m->ty = y;
  if (!animate) { m->x = x; m->y = y; }
  m->moving = x != m->x || y != m->y;
}

static inline void sd_step(SdMotion *m, double w, double h, int64_t now) {
  double dt = m->last_us ? (now-m->last_us)/1e6 : 1.0/60;
  double alpha = 1.0-exp(-24.0*fmin(.1,fmax(.001,dt)));
  m->last_us = now;
  m->x += (m->tx - m->x) * alpha;
  m->y += (m->ty - m->y) * alpha;
  if (hypot((m->tx - m->x)*w, (m->ty - m->y)*h) < .5)
    sd_target(m, 0, m->tx, m->ty);
  for (int i=0; i<4; ++i)
    if (now >= m->ripple_end[i]) m->ripple_end[i] = 0;
}

static inline int sd_ripple_coord(double n) {
  if (!(n > 0)) return 0;
  return n >= 1 ? 1000000 : (int)(n * 1000000);
}

typedef struct {
  OverlayRect bounds;
  double wing_x[2], wing_y[2];
} SdLine;

static inline SdLine sd_line_geometry(double x, double y, double u, double v, double wing) {
  SdLine line = {0};
  double left = fmin(x,u), right = fmax(x,u), top = fmin(y,v), bottom = fmax(y,v);
  if (wing > 0) {
    double angle = atan2(v-y,u-x);
    for (int j = 0; j < 2; ++j) {
      double theta = angle + j - .5;
      line.wing_x[j] = u - wing*cos(theta);
      line.wing_y[j] = v - wing*sin(theta);
      left = fmin(left,line.wing_x[j]);
      right = fmax(right,line.wing_x[j]);
      top = fmin(top,line.wing_y[j]);
      bottom = fmax(bottom,line.wing_y[j]);
    }
  }
  line.bounds.left = (int)floor(left);
  line.bounds.right = (int)ceil(right);
  line.bounds.top = (int)floor(top);
  line.bounds.bottom = (int)ceil(bottom);
  return line;
}

#define SD_ID_CAP 1024
typedef struct { OverlayRect rect; char id[SD_ID_CAP]; } SdHit;
typedef struct { SdHit hits[512]; int count; } SdHits;
static inline void sd_hit_add(SdHits *hits, const char *id, OverlayRect rect) {
  if (!id || !*id || hits->count >= 512 || strlen(id) >= SD_ID_CAP) return;
  SdHit *hit = &hits->hits[hits->count++];
  hit->rect = rect;
  strcpy(hit->id, id);
}
// Retain the active target over the close circle, even at a clamped screen edge.
static inline const SdHit *sd_visible_hit(const SdHits *hits, const char *id) {
  for (int i = hits->count - 1; i >= 0; --i)
    if (!strcmp(hits->hits[i].id, id)) return &hits->hits[i];
  return NULL;
}
static inline const SdHit *sd_hit_at(const SdHits *hits, int x, int y, int margin) {
  for (int i = hits->count - 1; i >= 0; --i) {
    OverlayRect r = hits->hits[i].rect;
    if (x >= r.left-margin && x <= r.right+margin && y >= r.top-margin && y <= r.bottom+margin)
      return &hits->hits[i];
  }
  return NULL;
}
int32_t sd_os_overlay_poll_dismissed_id(char *buf, int32_t cap);
void sd_os_overlay_click_ripple(double nx, double ny);
void sd_os_stub_dismiss(const char *id);
void sd_os_stub_set_permissions(uint32_t mask);
void sd_os_stub_set_guardrail(const char *reason);
int32_t sd_os_stub_held_keys(void);
int32_t sd_os_stub_typed_chunks(void);

enum { SD_CAPTURE = 1, SD_RENDER = 2, SD_ENDPOINT = 4, SD_RESET_ECHO = 8 };

// A default route change retries WASAPI even if WinMM is still delivering.
// A named input stays bound until its own stream stalls.
static inline int sd_reopen_capture(int flags, int named, int wave, int stalled,
                                    uint64_t now, uint64_t retry_after) {
  if (now < retry_after) return 0;
  if (wave && stalled) return 1;
  return (flags & SD_CAPTURE) && !named;
}

static inline int sd_win_mic_denied(const wchar_t *v) {
  return v && (v[0]=='D'||v[0]=='d') && (v[1]=='E'||v[1]=='e') &&
         (v[2]=='N'||v[2]=='n') && (v[3]=='Y'||v[3]=='y') && !v[4];
}

static inline uint32_t sd_hw_rate(int w,int h,uint32_t rate) {
  int64_t estimate = (int64_t)w*h*3384/1000;
  return rate ? rate : estimate < 500000 ? 500000 : estimate > 3200000 ? 3200000 : (uint32_t)estimate;
}

static inline void sd_hw_failure(int32_t *idr,int64_t *retry,int *failures,int64_t now,int busy) {
  *idr = 1;
  if (busy) return;
  if (*failures < 4) ++*failures;
  static const int64_t delays[] = {5000000, 20000000, 80000000};
  *retry = *failures == 4 ? INT64_MAX : now + delays[*failures - 1];
}

static inline void sd_hw_submitted(int32_t *idr,int *failures,int keyframe) {
  *failures = 0;
  if (keyframe) *idr = 0;
}

// Annex B only. Keep the parameter sets ahead of the timing SEI. A missing
// half of a pair is repaired in SPS/PPS order, even for a PPS-only frame.
typedef struct { size_t start, size; } sd_nal;
typedef struct { sd_nal sps, pps; int idr; } sd_sets;
static inline sd_sets sd_scan_nals(const uint8_t *p,size_t n) {
  sd_sets sets = {0};
  sd_nal *last = NULL;
  for (size_t i=0; i+3<n; ++i) {
    if (p[i] || p[i+1] || p[i+2]!=1) continue;
    size_t start = i && !p[i-1] ? i-1 : i;
    if (last) last->size = start-last->start;
    unsigned type = p[i+3]&31;
    last = type==7 ? &sets.sps : type==8 ? &sets.pps : NULL;
    if (last) *last = (sd_nal){start,n-start};
    if (type==5) sets.idr=1;
    i+=2;
  }
  return sets;
}

static inline size_t sd_annex_b(uint8_t *out,size_t capacity,const uint8_t *au,size_t n,
                                const uint8_t *header,size_t hn,const uint8_t *sei,size_t sn,int *idr) {
  size_t at=sd_first_slice(au,n);
  if (at==n || n>capacity || sn>capacity-n) return 0;
  sd_sets frame=sd_scan_nals(au,at);
  *idr=sd_scan_nals(au+at,n-at).idr;
  sd_nal add_sps={0},add_pps={0};
  if (*idr && (!frame.sps.size || !frame.pps.size)) {
    sd_sets cache=sd_scan_nals(header,hn);
    if (!frame.sps.size) add_sps=cache.sps;
    if (!frame.pps.size) add_pps=cache.pps;
    if ((!frame.sps.size && !add_sps.size) || (!frame.pps.size && !add_pps.size)) return 0;
  }
  if (add_sps.size+add_pps.size>capacity-n-sn) return 0;
  size_t split=frame.pps.size ? frame.pps.start : at;
  memcpy(out,au,split);
  size_t pos=split;
  if (add_sps.size) {
    memcpy(out+pos,header+add_sps.start,add_sps.size);
    pos+=add_sps.size;
  }
  memcpy(out+pos,au+split,at-split);
  pos+=at-split;
  if (add_pps.size) {
    memcpy(out+pos,header+add_pps.start,add_pps.size);
    pos+=add_pps.size;
  }
  if (sn) memcpy(out+pos,sei,sn);
  memcpy(out+pos+sn,au+at,n-at);
  return pos+sn+n-at;
}
