/* macOS thin native OS + audio layer for SkydiveHost:
 * - Screen capture: CGMainDisplayID / CGDisplayBounds / CGDisplayCreateImage scaled to BGRA + cursor overlay
 * - Input injection: CGEventPost(kCGHIDEventTap) for mouse, scroll, keys, Unicode typing, release_all
 * - Audio: CoreAudio mic enumeration + AudioQueue 48kHz mono PCM16 capture & playback */
#import <AppKit/AppKit.h>
#include <unistd.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <os/lock.h>
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "skydive_native.h"
#include "skydive_diag_posix.h"

void sd_os_diag_log(const char *line) {
  @autoreleasepool {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Comma"];
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                   attributes:nil error:NULL]) return;
    NSString *path = [dir stringByAppendingPathComponent:@"skydive-host.log"];
    sd_diag_append(path.fileSystemRepresentation, line);
  }
}

static uint32_t g_held_buttons = 0;
static CGKeyCode g_held_keys[64];
static int32_t g_held_key_count = 0;

void sd_os_screen_bounds(int32_t *out_xywh) {
  if (!out_xywh) return;
  CGRect b = CGDisplayBounds(CGMainDisplayID());
  out_xywh[0] = (int32_t)b.origin.x;
  out_xywh[1] = (int32_t)b.origin.y;
  out_xywh[2] = b.size.width > 1.0 ? (int32_t)b.size.width : 1920;
  out_xywh[3] = b.size.height > 1.0 ? (int32_t)b.size.height : 1080;
}

int32_t sd_os_cursor_pos(int32_t *out_xy) {
  if (!out_xy) return -1;
  CGEventRef ev = CGEventCreate(NULL);
  if (!ev) return -1;
  CGPoint pt = CGEventGetLocation(ev);
  CFRelease(ev);
  out_xy[0] = (int32_t)pt.x;
  out_xy[1] = (int32_t)pt.y;
  return 0;
}

static void draw_cursor_overlay(uint8_t *buf, int32_t w, int32_t h, int32_t cx, int32_t cy) {
  for (int32_t i = 0; i < 15; i++) {
    for (int32_t j = 0; j <= i / 2; j++) {
      int32_t px = cx + j;
      int32_t py = cy + i;
      if (px >= 0 && px < w && py >= 0 && py < h) {
        int32_t off = (py * w + px) * 4;
        uint8_t c = (j == 0 || j == i / 2 || i == 14) ? 0 : 255;
        buf[off + 0] = c;
        buf[off + 1] = c;
        buf[off + 2] = c;
        buf[off + 3] = 255;
      }
    }
  }
}

static int64_t mac_mono_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

/* Cached SCContentFilter/SCStreamConfiguration + non-blocking async latest-frame slot. */
static os_unfair_lock g_sck_lock = OS_UNFAIR_LOCK_INIT;
// Unlike the legacy window server, ScreenCaptureKit needs an explicit exclusion.
// A visibility change also invalidates in-flight results and cached filters.
static NSPanel *overlay_panel;
static uint64_t g_overlay_epoch;
static BOOL g_overlay_visible;

static void overlay_visibility(BOOL visible) {
  os_unfair_lock_lock(&g_sck_lock);
  if (visible != g_overlay_visible) {
    g_overlay_visible = visible;
    g_overlay_epoch++;
  }
  os_unfair_lock_unlock(&g_sck_lock);
}

static uint64_t g_filter_epoch;
static CGDirectDisplayID g_sck_disp = 0;
static int32_t g_sck_w = 0;
static int32_t g_sck_h = 0;
static int64_t g_sck_filter_ms = 0;
static SCContentFilter *g_sck_filter API_AVAILABLE(macos(14.0)) = nil;
static SCStreamConfiguration *g_sck_cfg API_AVAILABLE(macos(14.0)) = nil;
static CGImageRef g_sck_latest_img = NULL;
static BOOL g_sck_inflight = NO;
static dispatch_semaphore_t g_sck_first_sem = nil;

// Called under g_sck_lock when no other capture uses the cached objects.
static void drop_sck_filter(void) API_AVAILABLE(macos(14.0)) {
#if !__has_feature(objc_arc)
  [g_sck_filter release];
  [g_sck_cfg release];
#endif
  g_sck_filter = nil;
  g_sck_cfg = nil;
}

static void kick_sck_capture_async(CGDirectDisplayID disp, int32_t w, int32_t h) API_AVAILABLE(macos(14.0)) {
  int64_t now = mac_mono_ms();
  os_unfair_lock_lock(&g_sck_lock);
  if (g_sck_inflight) {
    os_unfair_lock_unlock(&g_sck_lock);
    return;
  }
  g_sck_inflight = YES;
  uint64_t epoch = g_overlay_epoch;
  BOOL exclude_host = g_overlay_visible;
  SCContentFilter *filter = nil;
  SCStreamConfiguration *cfg = nil;
  if (g_filter_epoch == epoch && g_sck_filter && g_sck_cfg &&
      g_sck_disp == disp && g_sck_w == w && g_sck_h == h &&
      (now - g_sck_filter_ms) < 30000LL) {
    filter = g_sck_filter;
    cfg = g_sck_cfg;
  }
  os_unfair_lock_unlock(&g_sck_lock);

  CGWindowID panel_id = exclude_host ? (CGWindowID)overlay_panel.windowNumber : 0;
  void (^do_capture)(SCContentFilter *, SCStreamConfiguration *) = ^(SCContentFilter *f, SCStreamConfiguration *c) {
    [SCScreenshotManager captureImageWithFilter:f
                                  configuration:c
                              completionHandler:^(CGImageRef _Nullable image, NSError * _Nullable capErr) {
      os_unfair_lock_lock(&g_sck_lock);
      if (epoch == g_overlay_epoch && !capErr && image) {
        if (g_sck_latest_img) CGImageRelease(g_sck_latest_img);
        g_sck_latest_img = CGImageRetain(image);
      } else if (capErr) {
        drop_sck_filter();
      }
      g_sck_inflight = NO;
      dispatch_semaphore_t sem = g_sck_first_sem;
      g_sck_first_sem = nil;
      os_unfair_lock_unlock(&g_sck_lock);
      if (sem) dispatch_semaphore_signal(sem);
    }];
  };

  if (filter && cfg) {
    do_capture(filter, cfg);
    return;
  }

  [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                             onScreenWindowsOnly:YES
                                               completionHandler:^(SCShareableContent * _Nullable content, NSError * _Nullable err) {
    if (err || !content) {
      os_unfair_lock_lock(&g_sck_lock);
      g_sck_inflight = NO;
      dispatch_semaphore_t sem = g_sck_first_sem;
      g_sck_first_sem = nil;
      os_unfair_lock_unlock(&g_sck_lock);
      if (sem) dispatch_semaphore_signal(sem);
      return;
    }
    SCDisplay *target = nil;
    for (SCDisplay *d in content.displays) {
      if (d.displayID == disp) {
        target = d;
        break;
      }
    }
    if (!target && content.displays.count > 0) {
      target = content.displays.firstObject;
    }
    NSMutableArray<SCRunningApplication *> *excluded = [NSMutableArray array];
    if (exclude_host) {
      for (SCRunningApplication *app in content.applications) {
        if (app.processID == getpid()) [excluded addObject:app];
      }
    }
    // A background-only process may not be listed as a running application.
    NSMutableArray<SCWindow *> *windows = [NSMutableArray array];
    if (exclude_host && !excluded.count) {
      for (SCWindow *window in content.windows) {
        if (window.windowID == panel_id) [windows addObject:window];
      }
    }
    // The panel can be absent from the initial shareable-content snapshot.
    if (!target) {
      os_unfair_lock_lock(&g_sck_lock);
      // Let the below-window fallback run instead of replaying a stale frame.
      if (epoch == g_overlay_epoch && g_sck_latest_img) {
        CGImageRelease(g_sck_latest_img);
        g_sck_latest_img = NULL;
      }
      g_sck_inflight = NO;
      dispatch_semaphore_t sem = g_sck_first_sem;
      g_sck_first_sem = nil;
      os_unfair_lock_unlock(&g_sck_lock);
      if (sem) dispatch_semaphore_signal(sem);
      return;
    }
    SCContentFilter *nf = excluded.count
        ? [[SCContentFilter alloc] initWithDisplay:target excludingApplications:excluded exceptingWindows:@[]]
        : [[SCContentFilter alloc] initWithDisplay:target excludingWindows:windows];
    SCStreamConfiguration *nc = [[SCStreamConfiguration alloc] init];
    nc.width = (size_t)w;
    nc.height = (size_t)h;
    nc.showsCursor = NO;
    os_unfair_lock_lock(&g_sck_lock);
    drop_sck_filter();
    g_filter_epoch = epoch;
    g_sck_disp = disp;
    g_sck_w = w;
    g_sck_h = h;
    g_sck_filter_ms = mac_mono_ms();
    g_sck_filter = nf;
    g_sck_cfg = nc;
    os_unfair_lock_unlock(&g_sck_lock);
    do_capture(nf, nc);
  }];
}

static CGImageRef capture_main_display_sck(CGDirectDisplayID disp, int32_t w, int32_t h) {
  if (@available(macOS 14.0, *)) {
    CGImageRef existing = NULL;
    dispatch_semaphore_t wait_sem = nil;
    os_unfair_lock_lock(&g_sck_lock);
    if (g_sck_latest_img) {
      existing = CGImageRetain(g_sck_latest_img);
    } else {
      wait_sem = dispatch_semaphore_create(0);
      g_sck_first_sem = wait_sem;
    }
    os_unfair_lock_unlock(&g_sck_lock);

    kick_sck_capture_async(disp, w, h);

    if (existing) {
      return existing;
    }
    if (wait_sem) {
      dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC));
      dispatch_semaphore_wait(wait_sem, deadline);
      os_unfair_lock_lock(&g_sck_lock);
      if (g_sck_first_sem == wait_sem) g_sck_first_sem = nil;
      CGImageRef res = g_sck_latest_img ? CGImageRetain(g_sck_latest_img) : NULL;
      os_unfair_lock_unlock(&g_sck_lock);
      return res;
    }
  }
  return NULL;
}

int32_t sd_os_capture_bgra(uint8_t *buf, int32_t w, int32_t h) {
  if (!buf || w <= 0 || h <= 0) return -1;
  CGDirectDisplayID disp = CGMainDisplayID();
  CGRect bounds = CGDisplayBounds(disp);
  CGImageRef img = capture_main_display_sck(disp, w, h);
  if (!img && g_overlay_visible) {
    // Never use an unfiltered display fallback with a panel on screen.
    typedef CGImageRef (*below_fn)(CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption);
    below_fn below = (below_fn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
    if (below) img = below(bounds, kCGWindowListOptionOnScreenBelowWindow,
                           (CGWindowID)overlay_panel.windowNumber, kCGWindowImageDefault);
  } else if (!img) {
    typedef CGImageRef (*cg_display_create_image_fn)(CGDirectDisplayID);
    static cg_display_create_image_fn fn_create_image = NULL;
    static int fn_resolved = 0;
    if (!fn_resolved) {
      fn_create_image = (cg_display_create_image_fn)dlsym(RTLD_DEFAULT, "CGDisplayCreateImage");
      fn_resolved = 1;
    }
    img = fn_create_image ? fn_create_image(disp) : NULL;
  }
  if (!img) return -1;

  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  if (!cs) {
    CGImageRelease(img);
    return -1;
  }
  CGBitmapInfo info = (CGBitmapInfo)kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaPremultipliedFirst;
  CGContextRef ctx = CGBitmapContextCreate(buf, (size_t)w, (size_t)h, 8, (size_t)w * 4, cs, info);
  CGColorSpaceRelease(cs);
  if (!ctx) {
    CGImageRelease(img);
    return -1;
  }
  CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
  CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), img);
  CGContextRelease(ctx);
  CGImageRelease(img);

  int32_t cur[2] = {0, 0};
  if (sd_os_cursor_pos(cur) == 0 && bounds.size.width > 0 && bounds.size.height > 0) {
    int32_t vx = (int32_t)(((double)(cur[0] - (int32_t)bounds.origin.x) * (double)w) / bounds.size.width);
    int32_t vy = (int32_t)(((double)(cur[1] - (int32_t)bounds.origin.y) * (double)h) / bounds.size.height);
    draw_cursor_overlay(buf, w, h, vx, vy);
  }
  return w * h * 4;
}

int32_t sd_os_mouse_move(int32_t x, int32_t y) {
  CGEventType et = (g_held_buttons & 1u) ? kCGEventLeftMouseDragged
                 : (g_held_buttons & 2u) ? kCGEventRightMouseDragged
                 : kCGEventMouseMoved;
  CGMouseButton mb = (g_held_buttons & 2u) ? kCGMouseButtonRight : kCGMouseButtonLeft;
  CGEventRef ev = CGEventCreateMouseEvent(NULL, et, CGPointMake((CGFloat)x, (CGFloat)y), mb);
  if (!ev) return -1;
  CGEventPost(kCGHIDEventTap, ev);
  CFRelease(ev);
  return 0;
}

int32_t sd_os_mouse_button(int32_t button, int32_t down, int32_t x, int32_t y) {
  CGEventType et;
  CGMouseButton mb;
  uint32_t bit = 1u;
  if (button == 1) {
    et = down ? kCGEventRightMouseDown : kCGEventRightMouseUp;
    mb = kCGMouseButtonRight;
    bit = 2u;
  } else if (button == 2) {
    et = down ? kCGEventOtherMouseDown : kCGEventOtherMouseUp;
    mb = kCGMouseButtonCenter;
    bit = 4u;
  } else {
    et = down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp;
    mb = kCGMouseButtonLeft;
    bit = 1u;
  }
  CGEventRef ev = CGEventCreateMouseEvent(NULL, et, CGPointMake((CGFloat)x, (CGFloat)y), mb);
  if (!ev) return -1;
  CGEventPost(kCGHIDEventTap, ev);
  CFRelease(ev);
  if (down) g_held_buttons |= bit;
  else g_held_buttons &= ~bit;
  return 0;
}

int32_t sd_os_mouse_scroll(int32_t dx_100, int32_t dy_100) {
  double dx = (double)dx_100 / 100.0;
  double dy = (double)dy_100 / 100.0;
  int32_t v_lines = (int32_t)llround(-dy);
  int32_t h_lines = (int32_t)llround(dx);
  if (fabs(dy) > 0.01 && v_lines == 0) v_lines = (dy > 0.0) ? -1 : 1;
  if (fabs(dx) > 0.01 && h_lines == 0) h_lines = (dx > 0.0) ? 1 : -1;
  if (v_lines == 0 && h_lines == 0) return 0;
  CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 2, v_lines, h_lines);
  if (!ev) return -1;
  CGEventPost(kCGHIDEventTap, ev);
  CFRelease(ev);
  return 0;
}

static int lookup_mac_keycode(const char *key, CGKeyCode *out) {
  if (!key || !out) return 0;
  struct { const char *name; CGKeyCode code; } tbl[] = {
    {"return", 36}, {"enter", 36}, {"tab", 48}, {"space", 49}, {" ", 49},
    {"backspace", 51}, {"escape", 53}, {"esc", 53}, {"delete", 117}, {"del", 117},
    {"insert", 114}, {"ins", 114}, {"capslock", 57},
    {"printscreen", 105}, {"prtsc", 105},
    {"left", 123}, {"arrowleft", 123},
    {"right", 124}, {"arrowright", 124},
    {"down", 125}, {"arrowdown", 125},
    {"up", 126}, {"arrowup", 126},
    {"home", 115}, {"end", 119},
    {"pageup", 116}, {"page_up", 116},
    {"pagedown", 121}, {"page_down", 121},
    {"shift", 56}, {"ctrl", 59}, {"control", 59}, {"alt", 58}, {"option", 58},
    {"cmd", 55}, {"command", 55}, {"meta", 55}, {"win", 55}, {"super", 55},
    {"apps", 110}, {"menu", 110},
    {"f1", 122}, {"f2", 120}, {"f3", 99}, {"f4", 118}, {"f5", 96}, {"f6", 97},
    {"f7", 98}, {"f8", 100}, {"f9", 101}, {"f10", 109}, {"f11", 103}, {"f12", 111},
    {"a", 0}, {"s", 1}, {"d", 2}, {"f", 3}, {"h", 4}, {"g", 5}, {"z", 6},
    {"x", 7}, {"c", 8}, {"v", 9}, {"b", 11}, {"q", 12}, {"w", 13}, {"e", 14},
    {"r", 15}, {"y", 16}, {"t", 17}, {"1", 18}, {"2", 19}, {"3", 20}, {"4", 21},
    {"6", 22}, {"5", 23}, {"=", 24}, {"+", 24}, {"plus", 24}, {"9", 25}, {"7", 26},
    {"-", 27}, {"8", 28}, {"0", 29}, {"]", 30}, {"o", 31}, {"u", 32}, {"[", 33},
    {"i", 34}, {"p", 35}, {"l", 37}, {"j", 38}, {"'", 39}, {"k", 40}, {";", 41},
    {"\\", 42}, {",", 43}, {"/", 44}, {"n", 45}, {"m", 46}, {".", 47}, {"`", 50},
  };
  for (size_t i = 0; i < sizeof(tbl) / sizeof(tbl[0]); i++) {
    if (strcasecmp(key, tbl[i].name) == 0) {
      *out = tbl[i].code;
      return 1;
    }
  }
  return 0;
}

int32_t sd_os_key_event(const char *key, int32_t down) {
  CGKeyCode kc = 0;
  if (!lookup_mac_keycode(key, &kc)) return -1;
  CGEventRef ev = CGEventCreateKeyboardEvent(NULL, kc, down != 0);
  if (!ev) return -1;
  CGEventPost(kCGHIDEventTap, ev);
  CFRelease(ev);
  if (down) {
    if (g_held_key_count < 64) g_held_keys[g_held_key_count++] = kc;
  } else {
    for (int32_t i = 0; i < g_held_key_count; i++) {
      if (g_held_keys[i] == kc) {
        g_held_keys[i] = g_held_keys[--g_held_key_count];
        break;
      }
    }
  }
  return 0;
}

static void post_mac_keycode_tap(CGKeyCode kc) {
  CGEventRef dn = CGEventCreateKeyboardEvent(NULL, kc, true);
  CGEventRef up = CGEventCreateKeyboardEvent(NULL, kc, false);
  if (dn && up) {
    CGEventPost(kCGHIDEventTap, dn);
    CGEventPost(kCGHIDEventTap, up);
  }
  if (dn) CFRelease(dn);
  if (up) CFRelease(up);
}

static void post_mac_unichars(const UniChar *chars, NSUInteger count) {
  if (!chars || count == 0) return;
  CGEventRef dn = CGEventCreateKeyboardEvent(NULL, 0, true);
  CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0, false);
  if (dn && up) {
    CGEventKeyboardSetUnicodeString(dn, (UniCharCount)count, chars);
    CGEventKeyboardSetUnicodeString(up, (UniCharCount)count, chars);
    CGEventPost(kCGHIDEventTap, dn);
    CGEventPost(kCGHIDEventTap, up);
  }
  if (dn) CFRelease(dn);
  if (up) CFRelease(up);
}

int32_t sd_os_type_utf8(const char *utf8) {
  if (!utf8 || !utf8[0]) return 0;
  @autoreleasepool {
    NSString *s = [NSString stringWithUTF8String:utf8];
    if (!s) return -1;
    NSUInteger len = [s length];
    if (len == 0) return 0;
    UniChar *buf = (UniChar *)malloc(sizeof(UniChar) * (size_t)len);
    if (!buf) return -1;
    [s getCharacters:buf range:NSMakeRange(0, len)];

    UniChar chunk[20];
    NSUInteger chunk_len = 0;
    BOOL prev_cr = NO;
    for (NSUInteger i = 0; i < len; i++) {
      UniChar u = buf[i];
      if (prev_cr && u == 10) {
        prev_cr = NO;
        continue;
      }
      prev_cr = (u == 13);
      if (u == 10 || u == 13) {
        if (chunk_len > 0) {
          post_mac_unichars(chunk, chunk_len);
          chunk_len = 0;
        }
        post_mac_keycode_tap(36);
        continue;
      }
      if (u == 9) {
        if (chunk_len > 0) {
          post_mac_unichars(chunk, chunk_len);
          chunk_len = 0;
        }
        post_mac_keycode_tap(48);
        continue;
      }
      BOOL is_high_surrogate = (u >= 0xD800 && u <= 0xDBFF);
      NSUInteger need = (is_high_surrogate && (i + 1 < len)) ? 2 : 1;
      if (chunk_len + need > 20) {
        post_mac_unichars(chunk, chunk_len);
        chunk_len = 0;
      }
      chunk[chunk_len++] = u;
      if (need == 2) {
        chunk[chunk_len++] = buf[++i];
      }
    }
    if (chunk_len > 0) {
      post_mac_unichars(chunk, chunk_len);
    }
    free(buf);
  }
  return 0;
}

int32_t sd_os_release_all(void) {
  int32_t cur[2] = {0, 0};
  sd_os_cursor_pos(cur);
  if (g_held_buttons & 1u) sd_os_mouse_button(0, 0, cur[0], cur[1]);
  if (g_held_buttons & 2u) sd_os_mouse_button(1, 0, cur[0], cur[1]);
  if (g_held_buttons & 4u) sd_os_mouse_button(2, 0, cur[0], cur[1]);
  while (g_held_key_count > 0) {
    CGKeyCode kc = g_held_keys[--g_held_key_count];
    CGEventRef ev = CGEventCreateKeyboardEvent(NULL, kc, false);
    if (ev) {
      CGEventPost(kCGHIDEventTap, ev);
      CFRelease(ev);
    }
  }
  return 0;
}

/* --- CoreAudio mic enumeration + AudioQueue 48kHz mono PCM16 capture & playback --- */

#define SD_RING_CAP 48000
static pthread_mutex_t g_mic_mu = PTHREAD_MUTEX_INITIALIZER;
static AudioQueueRef g_mic_q = NULL;
static AudioQueueBufferRef g_mic_bufs[3];
static int16_t g_mic_ring[SD_RING_CAP];
static int32_t g_mic_head = 0;
static int32_t g_mic_count = 0;

static void mic_input_cb(
    void *user_data,
    AudioQueueRef inAQ,
    AudioQueueBufferRef inBuffer,
    const AudioTimeStamp *inStartTime,
    UInt32 inNumPackets,
    const AudioStreamPacketDescription *inPacketDesc) {
  (void)user_data; (void)inStartTime; (void)inNumPackets; (void)inPacketDesc;
  if (inBuffer && inBuffer->mAudioDataByteSize >= 2) {
    int32_t n = (int32_t)(inBuffer->mAudioDataByteSize / sizeof(int16_t));
    const int16_t *src = (const int16_t *)inBuffer->mAudioData;
    pthread_mutex_lock(&g_mic_mu);
    for (int32_t i = 0; i < n; i++) {
      int32_t tail = (g_mic_head + g_mic_count) % SD_RING_CAP;
      g_mic_ring[tail] = src[i];
      if (g_mic_count < SD_RING_CAP) {
        g_mic_count++;
      } else {
        g_mic_head = (g_mic_head + 1) % SD_RING_CAP;
      }
    }
    pthread_mutex_unlock(&g_mic_mu);
  }
  if (inAQ && inBuffer) {
    AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
  }
}

int32_t sd_os_list_mics(uint8_t *out_buf, int32_t out_cap) {
  if (!out_buf || out_cap <= 1) return 0;
  AudioObjectPropertyAddress addr = {
    kAudioHardwarePropertyDevices,
    kAudioObjectPropertyScopeGlobal,
    kAudioObjectPropertyElementMain
  };
  UInt32 sz = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &sz) != noErr || sz == 0) {
    return 0;
  }
  UInt32 count = sz / (UInt32)sizeof(AudioDeviceID);
  AudioDeviceID *devs = (AudioDeviceID *)malloc(sz);
  if (!devs) return 0;
  int32_t written = 0;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, devs) == noErr) {
    for (UInt32 i = 0; i < count; i++) {
      AudioObjectPropertyAddress sc = {
        kAudioDevicePropertyStreamConfiguration,
        kAudioDevicePropertyScopeInput,
        kAudioObjectPropertyElementMain
      };
      UInt32 bsz = 0;
      if (AudioObjectGetPropertyDataSize(devs[i], &sc, 0, NULL, &bsz) != noErr || bsz == 0) continue;
      AudioBufferList *bl = (AudioBufferList *)malloc(bsz);
      if (!bl) continue;
      UInt32 ch = 0;
      if (AudioObjectGetPropertyData(devs[i], &sc, 0, NULL, &bsz, bl) == noErr) {
        for (UInt32 b = 0; b < bl->mNumberBuffers; b++) ch += bl->mBuffers[b].mNumberChannels;
      }
      free(bl);
      if (ch == 0) continue;
      CFStringRef name = NULL;
      UInt32 nsz = sizeof(name);
      AudioObjectPropertyAddress na = {
        kAudioObjectPropertyName,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
      };
      if (AudioObjectGetPropertyData(devs[i], &na, 0, NULL, &nsz, &name) == noErr && name) {
        char tmp[256];
        if (CFStringGetCString(name, tmp, sizeof(tmp), kCFStringEncodingUTF8)) {
          int32_t n = (int32_t)strlen(tmp);
          if (written + n + 2 < out_cap) {
            if (written > 0) out_buf[written++] = '\n';
            memcpy(out_buf + written, tmp, (size_t)n);
            written += n;
          }
        }
        CFRelease(name);
      }
    }
  }
  free(devs);
  return written;
}

void sd_os_mic_close(void) {
  if (g_mic_q) {
    AudioQueueStop(g_mic_q, true);
    AudioQueueDispose(g_mic_q, true);
    g_mic_q = NULL;
  }
  pthread_mutex_lock(&g_mic_mu);
  g_mic_head = 0;
  g_mic_count = 0;
  pthread_mutex_unlock(&g_mic_mu);
}

int32_t sd_os_mic_open(const char *device_name) {
  (void)device_name;
  sd_os_mic_close();
  AudioStreamBasicDescription fmt;
  memset(&fmt, 0, sizeof(fmt));
  fmt.mSampleRate = 48000.0;
  fmt.mFormatID = kAudioFormatLinearPCM;
  fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
  fmt.mBitsPerChannel = 16;
  fmt.mChannelsPerFrame = 1;
  fmt.mBytesPerFrame = 2;
  fmt.mFramesPerPacket = 1;
  fmt.mBytesPerPacket = 2;
  if (AudioQueueNewInput(&fmt, mic_input_cb, NULL, NULL, NULL, 0, &g_mic_q) != noErr) {
    g_mic_q = NULL;
    return -1;
  }
  for (int i = 0; i < 3; i++) {
    if (AudioQueueAllocateBuffer(g_mic_q, 960 * 2, &g_mic_bufs[i]) != noErr) {
      sd_os_mic_close();
      return -1;
    }
    AudioQueueEnqueueBuffer(g_mic_q, g_mic_bufs[i], 0, NULL);
  }
  if (AudioQueueStart(g_mic_q, NULL) != noErr) {
    sd_os_mic_close();
    return -1;
  }
  return 0;
}

int32_t sd_os_mic_available_samples(void) {
  pthread_mutex_lock(&g_mic_mu);
  int32_t c = g_mic_count;
  pthread_mutex_unlock(&g_mic_mu);
  return c;
}

int32_t sd_os_mic_read_pcm(int16_t *out_pcm, int32_t samples) {
  if (!out_pcm || samples <= 0) return 0;
  pthread_mutex_lock(&g_mic_mu);
  int32_t n = samples < g_mic_count ? samples : g_mic_count;
  for (int32_t i = 0; i < n; i++) {
    out_pcm[i] = g_mic_ring[g_mic_head];
    g_mic_head = (g_mic_head + 1) % SD_RING_CAP;
  }
  g_mic_count -= n;
  pthread_mutex_unlock(&g_mic_mu);
  if (n < samples) {
    memset(out_pcm + n, 0, (size_t)(samples - n) * sizeof(int16_t));
  }
  return samples;
}

#define SD_MAC_OUT_SLOTS 16
static pthread_mutex_t g_out_mu = PTHREAD_MUTEX_INITIALIZER;
static AudioQueueRef g_out_q = NULL;
static AudioQueueBufferRef g_out_bufs[SD_MAC_OUT_SLOTS];
static int g_out_in_use[SD_MAC_OUT_SLOTS];

static void out_cb(void *user_data, AudioQueueRef inAQ, AudioQueueBufferRef inBuffer) {
  (void)user_data; (void)inAQ;
  pthread_mutex_lock(&g_out_mu);
  for (int i = 0; i < SD_MAC_OUT_SLOTS; i++) {
    if (g_out_bufs[i] == inBuffer) {
      g_out_in_use[i] = 0;
      break;
    }
  }
  pthread_mutex_unlock(&g_out_mu);
}

void sd_os_audio_close(void) {
  AudioQueueRef q = NULL;
  pthread_mutex_lock(&g_out_mu);
  q = g_out_q;
  g_out_q = NULL;
  memset(g_out_bufs, 0, sizeof(g_out_bufs));
  memset(g_out_in_use, 0, sizeof(g_out_in_use));
  pthread_mutex_unlock(&g_out_mu);
  if (q) {
    AudioQueueStop(q, true);
    AudioQueueDispose(q, true);
  }
}

int32_t sd_os_audio_play_pcm(const int16_t *pcm, int32_t samples) {
  if (!pcm || samples <= 0) return 0;
  pthread_mutex_lock(&g_out_mu);
  if (!g_out_q) {
    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = 48000.0;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mBitsPerChannel = 16;
    fmt.mChannelsPerFrame = 1;
    fmt.mBytesPerFrame = 2;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerPacket = 2;
    if (AudioQueueNewOutput(&fmt, out_cb, NULL, NULL, NULL, 0, &g_out_q) != noErr) {
      g_out_q = NULL;
      pthread_mutex_unlock(&g_out_mu);
      return -1;
    }
    for (int i = 0; i < SD_MAC_OUT_SLOTS; i++) {
      g_out_bufs[i] = NULL;
      g_out_in_use[i] = 0;
      if (AudioQueueAllocateBuffer(g_out_q, 960 * 2, &g_out_bufs[i]) != noErr) {
        AudioQueueRef bad = g_out_q;
        g_out_q = NULL;
        memset(g_out_bufs, 0, sizeof(g_out_bufs));
        pthread_mutex_unlock(&g_out_mu);
        AudioQueueDispose(bad, true);
        return -1;
      }
    }
    AudioQueueStart(g_out_q, NULL);
  }
  int slot = -1;
  for (int i = 0; i < SD_MAC_OUT_SLOTS; i++) {
    if (!g_out_in_use[i] && g_out_bufs[i]) {
      slot = i;
      g_out_in_use[i] = 1;
      break;
    }
  }
  if (slot < 0) {
    pthread_mutex_unlock(&g_out_mu);
    return 0;
  }
  AudioQueueRef q = g_out_q;
  AudioQueueBufferRef buf = g_out_bufs[slot];
  pthread_mutex_unlock(&g_out_mu);

  int32_t n = samples > 960 ? 960 : samples;
  UInt32 bytes = (UInt32)n * (UInt32)sizeof(int16_t);
  memcpy(buf->mAudioData, pcm, bytes);
  buf->mAudioDataByteSize = bytes;
  if (AudioQueueEnqueueBuffer(q, buf, 0, NULL) != noErr) {
    pthread_mutex_lock(&g_out_mu);
    if (g_out_bufs[slot] == buf) g_out_in_use[slot] = 0;
    pthread_mutex_unlock(&g_out_mu);
    return -1;
  }
  return 0;
}

// The host's main loop owns AppKit. No NSApplication is created for idle hosts.
static NSColor *overlay_color(unsigned rgb, CGFloat alpha) {
  return [NSColor colorWithSRGBRed:(rgb >> 16) / 255.0 green:((rgb >> 8) & 255) / 255.0
                              blue:(rgb & 255) / 255.0 alpha:alpha];
}

static void overlay_label(NSString *text, CGFloat x, CGFloat y, NSSize size, NSRect *placed, int *placed_count) {
  if (!text.length) return;
  CGFloat width = MIN(420, size.width - 56);
  CGFloat height = size.height - 48;
  if (width <= 0 || height <= 0) return;
  NSStringDrawingOptions flags = NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading;
  NSAttributedString *label;
  NSRect measured;
  CGFloat fontSize = 14;
  do {
    label = [[NSAttributedString alloc] initWithString:text attributes:@{
      NSFontAttributeName: [NSFont systemFontOfSize:fontSize weight:NSFontWeightSemibold],
      NSForegroundColorAttributeName: overlay_color(0xf8fafc, 1)
    }];
#if !__has_feature(objc_arc)
    [label autorelease];
#endif
    measured = [label boundingRectWithSize:NSMakeSize(width, CGFLOAT_MAX) options:flags];
    fontSize -= 1;
  } while (measured.size.height > height && fontSize >= 6);
  CGFloat w = MIN(width, ceil(measured.size.width)) + 24;
  CGFloat h = MIN(height, ceil(measured.size.height)) + 16;
  OverlayRect bounds;
  if (!overlay_place((int)x, (int)y, (int)w, (int)h, (int)size.width, (int)size.height,
                     8, placed, *placed_count, &bounds)) return;
  NSRect card = NSMakeRect(bounds.left, bounds.top, w, h);
  placed[(*placed_count)++] = card;
  NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:card xRadius:10 yRadius:10];
  [overlay_color(0x141820, .92) setFill];
  [path fill];
  [overlay_color(0xffffff, .28) setStroke];
  path.lineWidth = .5;
  [path stroke];
  [label drawWithRect:NSInsetRect(card, 12, 8) options:flags];
}

@interface SDOverlayView : NSView
@property(nonatomic, copy) NSArray<NSDictionary *> *annotations;
@property(nonatomic) BOOL cursorVisible;
@property(nonatomic) NSPoint cursor;
@end

@implementation SDOverlayView
#if !__has_feature(objc_arc)
- (void)dealloc {
  [_annotations release];
  [super dealloc];
}
#endif
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return NO; }
- (void)drawRect:(NSRect)dirty {
  NSRectFillUsingOperation(dirty, NSCompositingOperationClear);
  NSSize size = self.bounds.size;
  NSDictionary *palette = @{@"purple": @0xa78bfa, @"amber": @0xf59e0b, @"yellow": @0xf59e0b,
    @"red": @0xef4444, @"green": @0x22c55e, @"white": @0xf8fafc, @"blue": @0x1040f2};
  for (NSDictionary *a in self.annotations) {
    NSString *kind = a[@"kind"];
    CGFloat x = [a[@"x"] doubleValue] * size.width, y = [a[@"y"] doubleValue] * size.height;
    CGFloat w = [a[@"w"] doubleValue] * size.width, h = [a[@"h"] doubleValue] * size.height;
    NSNumber *rgb = palette[a[@"color"]] ?: @0x38bdf8;
    NSBezierPath *path;
    if ([kind isEqualToString:@"box"]) {
      path = [NSBezierPath bezierPathWithRect:NSMakeRect(x, y, w, h)];
      [overlay_color(rgb.unsignedIntValue, .1) setFill];
      [path fill];
    } else if ([kind isEqualToString:@"circle"]) {
      path = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x-w, y-h, 2*w, 2*h)];
    } else if ([kind isEqualToString:@"line"]) {
      path = [NSBezierPath bezierPath];
      [path moveToPoint:NSMakePoint(x, y)];
      [path lineToPoint:NSMakePoint([a[@"x2"] doubleValue]*size.width, [a[@"y2"] doubleValue]*size.height)];
    } else continue;
    path.lineWidth = 3;
    path.lineCapStyle = NSLineCapStyleRound;
    [overlay_color(rgb.unsignedIntValue, 1) setStroke];
    [path stroke];
  }
  NSRect placed[64];
  int placed_count = 0;
  for (NSDictionary *a in self.annotations) {
    if (![a[@"kind"] isEqualToString:@"label"]) continue;
    overlay_label(a[@"text"], [a[@"x"] doubleValue] * size.width, [a[@"y"] doubleValue] * size.height,
                  size, placed, &placed_count);
  }
  if (!self.cursorVisible) return;
  CGFloat x = self.cursor.x * size.width, y = self.cursor.y * size.height, u = 30.8 / 101;
  NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x-14, y-14, 28, 28)];
  [overlay_color(0x1040f2, .08) setFill];
  [ring fill];
  [overlay_color(0x1040f2, .45) setStroke];
  [ring stroke];
  NSBezierPath *arrow = [NSBezierPath bezierPath];
  [arrow moveToPoint:NSMakePoint(x, y)];
  [arrow lineToPoint:NSMakePoint(x+58*u, y+23*u)];
  [arrow lineToPoint:NSMakePoint(x+30*u, y+33*u)];
  [arrow lineToPoint:NSMakePoint(x+21*u, y+62*u)];
  [arrow closePath];
  arrow.lineJoinStyle = NSLineJoinStyleRound;
  arrow.lineWidth = 4;
  [NSColor.whiteColor setStroke];
  [arrow stroke];
  [overlay_color(0x1040f2, 1) setFill];
  [arrow fill];
}
@end

void sd_os_overlay_clear(void) {
  if (!overlay_panel) return;
  @autoreleasepool {
    [overlay_panel orderOut:nil];
    overlay_visibility(NO);
    SDOverlayView *view = (SDOverlayView *)overlay_panel.contentView;
    view.annotations = @[];
    view.cursorVisible = NO;
  }
}

void sd_os_overlay_update(const char *json, int32_t visible, double x, double y) {
  @autoreleasepool {
    NSData *data = [NSData dataWithBytes:json length:strlen(json)];
    NSArray *items = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (!visible && !items.count) { sd_os_overlay_clear(); return; }
    if (!overlay_panel) {
      [NSApplication sharedApplication];
      [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
      NSRect frame = NSScreen.screens.firstObject.frame;
      overlay_panel = [[NSPanel alloc] initWithContentRect:frame
          styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
          backing:NSBackingStoreBuffered defer:NO];
      overlay_panel.opaque = NO;
      overlay_panel.backgroundColor = NSColor.clearColor;
      overlay_panel.hasShadow = NO;
      overlay_panel.ignoresMouseEvents = YES;
      overlay_panel.level = NSScreenSaverWindowLevel;
      overlay_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
          NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary |
          NSWindowCollectionBehaviorIgnoresCycle;
      overlay_panel.hidesOnDeactivate = NO;
      SDOverlayView *content = [[SDOverlayView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
#if !__has_feature(objc_arc)
      [content autorelease];
#endif
      overlay_panel.contentView = content;
    }
    [overlay_panel setFrame:NSScreen.screens.firstObject.frame display:NO];
    SDOverlayView *view = (SDOverlayView *)overlay_panel.contentView;
    view.annotations = items;
    view.cursorVisible = visible != 0;
    view.cursor = NSMakePoint(x, y);
    view.needsDisplay = YES;
    if (!overlay_panel.visible) {
      overlay_visibility(YES);
      [overlay_panel displayIfNeeded];
      [overlay_panel orderFrontRegardless];
    }
  }
}

void sd_os_overlay_pump(void) {
  if (!overlay_panel) return;
  @autoreleasepool {
    NSEvent *event;
    while ((event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantPast
                                          inMode:NSDefaultRunLoopMode dequeue:YES])) {
      [NSApp sendEvent:event];
    }
    [overlay_panel displayIfNeeded];
  }
}
