/* macOS thin native OS + audio layer for SkydiveHost:
 * - Screen capture: CGMainDisplayID / CGDisplayBounds / CGDisplayCreateImage scaled to BGRA + cursor overlay
 * - Input injection: CGEventPost(kCGHIDEventTap) for mouse, scroll, keys, Unicode typing, release_all
 * - Audio: CoreAudio mic enumeration + AudioQueue 48kHz mono PCM16 capture & playback */
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Carbon/Carbon.h>
#include <unistd.h>
#include <libproc.h>
#include "skydive_mac_exclude.h"
#import <CoreGraphics/CoreGraphics.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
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
#import <Network/Network.h>
#include <stdatomic.h>

static nw_path_monitor_t path_monitor;
static _Atomic int64_t net_epoch;
int64_t sd_os_network_epoch(void) {
  if (!path_monitor) {
    path_monitor = nw_path_monitor_create();
    if (path_monitor) {
      dispatch_queue_t queue = dispatch_queue_create("surf.cue.skydive.net", DISPATCH_QUEUE_SERIAL);
      nw_path_monitor_set_queue(path_monitor, queue);
#if !__has_feature(objc_arc)
      dispatch_release(queue);
#endif
      __block BOOL initial = YES;
      nw_path_monitor_set_update_handler(path_monitor, ^(nw_path_t path) {
        if (!initial) atomic_fetch_add(&net_epoch, 1);
        initial = NO;
      });
      nw_path_monitor_start(path_monitor);
    }
  }
  return atomic_load(&net_epoch);
}
void sd_os_network_close(void) {
  if (!path_monitor) return;
  nw_path_monitor_cancel(path_monitor);
#if !__has_feature(objc_arc)
  nw_release(path_monitor);
#endif
  path_monitor = NULL;
}
void sd_os_stub_network_change(void) {}

static void post_model_event(CGEventRef ev) {
  CGEventSetIntegerValueField(ev, kCGEventSourceUserData, SD_INJECTED_EVENT_MAGIC);
  CGEventPost(kCGHIDEventTap, ev);
}

static pthread_t monitor_thread;
static pthread_mutex_t monitor_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t monitor_ready = PTHREAD_COND_INITIALIZER;
static CFRunLoopRef monitor_loop;
static CFMachPortRef monitor_tap;
static BOOL monitor_started, monitor_joinable;
static _Atomic int g_escape_stop;
static int64_t escape_us;
int32_t sd_os_take_escape_stop(void) { return atomic_exchange(&g_escape_stop,0); }
void sd_os_stub_trigger_escape_stop(void) {}
static uint32_t input_mask;
static int64_t input_time;

static CGEventRef observe_input(CGEventTapProxy proxy, CGEventType type, CGEventRef ev, void *ctx) {
  (void)proxy;
  (void)ctx;
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    if (monitor_tap) CGEventTapEnable(monitor_tap, true);
    if (!monitor_tap || !CGEventTapIsEnabled(monitor_tap)) CFRunLoopStop(CFRunLoopGetCurrent());
    return ev;
  }
  if (CGEventGetIntegerValueField(ev, kCGEventSourceUserData) == SD_INJECTED_EVENT_MAGIC) return ev;
  if (type == kCGEventFlagsChanged) escape_us = 0;
  if (type == kCGEventKeyDown && !CGEventGetIntegerValueField(ev,kCGKeyboardEventAutorepeat)) {
    if (CGEventGetIntegerValueField(ev,kCGKeyboardEventKeycode) != 53 ||
        (CGEventGetFlags(ev) & (kCGEventFlagMaskShift | kCGEventFlagMaskControl |
                                kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand))) escape_us = 0;
    else if (sd_escape_press(&escape_us,sd_mono_us())) atomic_store(&g_escape_stop,1);
  }
  uint32_t bit = type == kCGEventMouseMoved ? SD_USER_INPUT_POINTER :
    (type == kCGEventKeyDown || type == kCGEventFlagsChanged) ? SD_USER_INPUT_KEY : SD_USER_INPUT_CLICK;
  pthread_mutex_lock(&monitor_lock);
  input_mask |= bit;
  input_time = sd_mono_us() / 1000;
  pthread_mutex_unlock(&monitor_lock);
  return ev;
}

static void *monitor_main(void *ctx) {
  (void)ctx;
  escape_us = 0;
  atomic_store(&g_escape_stop,0);
  CGEventMask mask = CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDown) |
    CGEventMaskBit(kCGEventLeftMouseDragged) | CGEventMaskBit(kCGEventRightMouseDragged) |
    CGEventMaskBit(kCGEventOtherMouseDragged) | CGEventMaskBit(kCGEventRightMouseDown) | CGEventMaskBit(kCGEventOtherMouseDown) |
    CGEventMaskBit(kCGEventScrollWheel) | CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventFlagsChanged);
  monitor_tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap,
    kCGEventTapOptionListenOnly, mask, observe_input, NULL);
  CFRunLoopSourceRef source = monitor_tap ? CFMachPortCreateRunLoopSource(NULL, monitor_tap, 0) : NULL;
  pthread_mutex_lock(&monitor_lock);
  if (source) {
    monitor_loop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
    CFRunLoopAddSource(monitor_loop, source, kCFRunLoopCommonModes);
  }
  monitor_started = YES;
  pthread_cond_signal(&monitor_ready);
  pthread_mutex_unlock(&monitor_lock);
  if (source) {
    CFRunLoopRun();
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
    CFRelease(source);
    pthread_mutex_lock(&monitor_lock);
    CFRelease(monitor_loop);
    monitor_loop = NULL;
    pthread_mutex_unlock(&monitor_lock);
  }
  if (monitor_tap) {
    CFMachPortInvalidate(monitor_tap);
    CFRelease(monitor_tap);
    monitor_tap = NULL;
  }
  return NULL;
}

int32_t sd_os_input_monitor_start(void) {
  // Start and stop run on the host pump. The worker can exit independently.
  if (monitor_joinable) {
    pthread_mutex_lock(&monitor_lock);
    BOOL active = monitor_loop != NULL;
    pthread_mutex_unlock(&monitor_lock);
    if (active) return 0;
    sd_os_input_monitor_stop();
  }
  monitor_started = NO;
  input_mask = 0;
  if (pthread_create(&monitor_thread, NULL, monitor_main, NULL)) return -1;
  pthread_mutex_lock(&monitor_lock);
  while (!monitor_started) pthread_cond_wait(&monitor_ready, &monitor_lock);
  monitor_joinable = monitor_loop != NULL;
  pthread_mutex_unlock(&monitor_lock);
  if (monitor_joinable) return 0;
  pthread_join(monitor_thread, NULL);
  return -1;
}

void sd_os_input_monitor_stop(void) {
  if (!monitor_joinable) return;
  pthread_mutex_lock(&monitor_lock);
  CFRunLoopRef loop = monitor_loop ? (CFRunLoopRef)CFRetain(monitor_loop) : NULL;
  pthread_mutex_unlock(&monitor_lock);
  if (loop) {
    CFRunLoopPerformBlock(loop, kCFRunLoopDefaultMode, ^{ CFRunLoopStop(CFRunLoopGetCurrent()); });
    CFRunLoopWakeUp(loop);
    CFRelease(loop);
  }
  pthread_join(monitor_thread, NULL);
  monitor_joinable = NO;
}
uint32_t sd_os_poll_user_input(int64_t *last_ms) {
  pthread_mutex_lock(&monitor_lock);
  uint32_t bits = input_mask | (monitor_joinable && !monitor_loop ? SD_USER_INPUT_LOST : 0u);
  *last_ms = input_time;
  input_mask = 0;
  pthread_mutex_unlock(&monitor_lock);
  return bits;
}
int64_t sd_os_frontmost_window_id(void) {
  @autoreleasepool { return NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier; }
}

void sd_os_diag_log(const char *line) {
  @autoreleasepool {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Comma"];
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                   attributes:nil error:NULL]) return;
    NSString *path = [dir stringByAppendingPathComponent:@"skydive-host.log"];
    sd_diag_append(path.fileSystemRepresentation, line);
  }
}

static CGEventFlags g_held_mods;
static uint32_t g_held_buttons = 0;
static CGKeyCode g_held_keys[64];
static int32_t g_held_key_count = 0;

#include "skydive_mac_display.h"

void sd_os_screen_bounds(int32_t *out_xywh) {
  if (!out_xywh) return;
  CGRect b = CGDisplayBounds(active_display());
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
static CGWindowID g_panel_id, g_dismiss_panel_id;

static void stop_stream(void);
static void clear_frame(BOOL failed);

static uint64_t g_companion_qcc_sig;
static CGWindowID g_companion_qcc_id, g_below_window_id;
static int64_t g_companion_scan_ms;
static unsigned g_companion_mismatch_retries;

static pid_t parent_pid_of(pid_t pid) {
  struct proc_bsdinfo info;
  return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) == sizeof info
      ? (pid_t)info.pbi_ppid : 0;
}

// Only parent windows depend on the title. Resolve each other process once per snapshot.
static BOOL companion_window(NSMutableDictionary<NSNumber *, NSNumber *> *owners,
    pid_t parent, pid_t owner, NSString *title, NSString *bundle, NSString *name) {
  if (parent <= 1 || owner <= 0 || owner == getpid()) return NO;
  if (owner == parent)
    return sd_is_companion_qcc_window(getpid(),parent,owner,0,title.UTF8String,NULL,NULL);
  NSNumber *cached = owners[@(owner)];
  if (cached) return cached.boolValue;
  pid_t ppid = parent_pid_of(owner);
  if (ppid == parent && !bundle)
    bundle = [NSRunningApplication runningApplicationWithProcessIdentifier:owner].bundleIdentifier;
  BOOL match = sd_is_companion_qcc_window(getpid(),parent,owner,ppid,NULL,
                                          bundle.UTF8String,name.UTF8String);
  owners[@(owner)] = @(match);
  return match;
}

// Scan at most once per 150 ms except while reconciling a stale snapshot.
// A change in window order alone must not restart the filter.
static void sync_companion_qcc_windows(void) {
  int64_t now = mac_mono_ms();
  os_unfair_lock_lock(&g_sck_lock);
  BOOL scan = !g_companion_scan_ms || now - g_companion_scan_ms >= 150;
  CGWindowID panel_id = g_panel_id;
  if (scan) g_companion_scan_ms = now;
  os_unfair_lock_unlock(&g_sck_lock);
  if (!scan) return;

  @autoreleasepool {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly |
        kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!list) return;
    pid_t parent = getppid();
    NSMutableDictionary *owners = [NSMutableDictionary dictionary];
    NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
    // WindowServer lists windows front to back. Either panel can be lower.
    CGWindowID lowest_id = 0;
    for (NSDictionary *item in (__bridge NSArray *)list) {
      pid_t owner = [item[(__bridge NSString *)kCGWindowOwnerPID] intValue];
      NSNumber *number = item[(__bridge NSString *)kCGWindowNumber];
      if (number.unsignedIntValue == panel_id) {
        lowest_id = panel_id;
      } else if (companion_window(owners,parent,owner,item[(__bridge NSString *)kCGWindowName],nil,
                                  item[(__bridge NSString *)kCGWindowOwnerName])) {
        lowest_id = number.unsignedIntValue;
        [ids addObject:number];
      }
    }
    CFRelease(list);
    CGWindowID companion_id = ids.lastObject.unsignedIntValue;
    uint64_t sig = companion_sig_from_ids(ids);
    os_unfair_lock_lock(&g_sck_lock);
    if (now == g_companion_scan_ms) {
      g_companion_qcc_id = companion_id;
      g_below_window_id = lowest_id;
      if (sig != g_companion_qcc_sig) {
        g_companion_qcc_sig = sig;
        g_companion_mismatch_retries = 0;
        g_overlay_epoch++;
        clear_frame(NO);
      }
    }
    os_unfair_lock_unlock(&g_sck_lock);
  }
}

static void overlay_visibility(BOOL visible) {
  os_unfair_lock_lock(&g_sck_lock);
  if (visible != g_overlay_visible) {
    g_overlay_visible = visible;
    g_panel_id = visible ? (CGWindowID)overlay_panel.windowNumber : 0;
    g_below_window_id = 0;
    g_companion_scan_ms = 0;
    g_overlay_epoch++;
    clear_frame(NO);
  }
  os_unfair_lock_unlock(&g_sck_lock);
}

static uint64_t g_filter_epoch;
static CGDirectDisplayID g_sck_disp = 0;
static int32_t g_sck_w = 0;
static int32_t g_sck_h = 0;
static int64_t g_sck_filter_ms = 0;
static SCContentFilter *g_sck_filter API_AVAILABLE(macos(12.3)) = nil;
static SCStreamConfiguration *g_sck_cfg API_AVAILABLE(macos(12.3)) = nil;
static CGImageRef g_sck_latest_img = NULL;
static BOOL g_sck_inflight = NO;
static int64_t g_sck_latest_wall_ms, g_sck_latest_mono_us, g_sck_requested_us;
static int64_t g_sck_latest_seq, g_sck_last_returned_seq;
static BOOL g_sck_failed;

#include "skydive_stream.h"

static void clear_frame(BOOL failed) {
  if (latest_surface) CVPixelBufferRelease(latest_surface);
  latest_surface = NULL;
  if (g_sck_latest_img) CGImageRelease(g_sck_latest_img);
  g_sck_latest_img = NULL;
  g_sck_failed = failed;
}

void sd_os_capture_reset(void) {
  os_unfair_lock_lock(&g_sck_lock);
  ++g_overlay_epoch;
  stop_stream();
  clear_frame(NO);
  os_unfair_lock_unlock(&g_sck_lock);
}

// Called under g_sck_lock when no other capture uses the cached objects.
static void drop_sck_filter(void) API_AVAILABLE(macos(12.3)) {
#if !__has_feature(objc_arc)
  [g_sck_filter release];
  [g_sck_cfg release];
#endif
  g_sck_filter = nil;
  g_sck_cfg = nil;
}

static void kick_sck_capture_async(CGDirectDisplayID disp, int32_t w, int32_t h, int64_t fence) API_AVAILABLE(macos(12.3)) {
  sync_companion_qcc_windows();
  int64_t now = mac_mono_ms();
  os_unfair_lock_lock(&g_sck_lock);
  if (g_sck_inflight) {
    os_unfair_lock_unlock(&g_sck_lock);
    return;
  }
  if (stream && (g_sck_disp != disp || g_sck_w != w || g_sck_h != h)) stop_stream();
  if (stream && stream_epoch == g_overlay_epoch && sd_mono_us() - MAX(stream_started, fence) < 150000) {
    os_unfair_lock_unlock(&g_sck_lock);
    return;
  }
  g_sck_inflight = YES;
  uint64_t epoch = g_overlay_epoch;
  uint64_t wanted_companion_sig = g_companion_qcc_sig;
  BOOL exclude_host = g_overlay_visible;
  CGWindowID panel_id = g_panel_id;
  CGWindowID dismiss_id = g_dismiss_panel_id;
  SCContentFilter *filter = nil;
  SCStreamConfiguration *cfg = nil;
  if (g_filter_epoch == epoch && g_sck_filter && g_sck_cfg &&
      g_sck_disp == disp && g_sck_w == w && g_sck_h == h &&
      (now - g_sck_filter_ms) < 30000LL) {
    filter = g_sck_filter;
    cfg = g_sck_cfg;
  }
  os_unfair_lock_unlock(&g_sck_lock);


  void (^do_capture)(SCContentFilter *, SCStreamConfiguration *) = ^(SCContentFilter *f, SCStreamConfiguration *c) {
    os_unfair_lock_lock(&g_sck_lock);
    if (epoch != g_overlay_epoch) {
      g_sck_inflight = NO;
      os_unfair_lock_unlock(&g_sck_lock);
      return;
    }
    if (stream && stream_epoch != epoch) {
      SCStream *current = stream;
#if !__has_feature(objc_arc)
      [current retain];
#endif
      os_unfair_lock_unlock(&g_sck_lock);
      [current updateContentFilter:f completionHandler:^(NSError *error) {
        os_unfair_lock_lock(&g_sck_lock);
        if (stream == current) {
          if (error) {
            stop_stream();
            drop_sck_filter();
            g_sck_failed = YES;
          } else {
            stream_epoch = epoch;
            filter_since = sd_mono_us();
          }
        }
        // The request owns the global slot even if its stream stopped.
        g_sck_inflight = NO;
        os_unfair_lock_unlock(&g_sck_lock);
      }];
#if !__has_feature(objc_arc)
      [current release];
#endif
      return;
    }
    BOOL running = stream != nil;
    os_unfair_lock_unlock(&g_sck_lock);
    if (!running && receive_stream(f, c, epoch)) return;
    os_unfair_lock_lock(&g_sck_lock);
    BOOL stale = epoch != g_overlay_epoch;
    if (stale) g_sck_inflight = NO;
    os_unfair_lock_unlock(&g_sck_lock);
    if (stale) return;
    if (@available(macOS 14.0, *)) {
    int64_t requested = sd_mono_us();
    [SCScreenshotManager captureSampleBufferWithFilter:f
                                        configuration:c
                                    completionHandler:^(CMSampleBufferRef _Nullable sample, NSError * _Nullable capErr) {
      CGImageRef image = NULL;
      const int64_t now_us = sd_mono_us();
      const int64_t now_ms = sd_now_ms();
      int64_t mono = requested;
      if (!capErr && sample) {
        // ScreenCaptureKit timestamps use the host clock. Translate to the
        // daemon's monotonic clock before image conversion or slot buffering.
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
        CMTime host = CMClockGetTime(CMClockGetHostTimeClock());
        CMTime age = CMTimeConvertScale(CMTimeSubtract(host, pts), 1000000, kCMTimeRoundingMethod_Default);
        int valid = CMTIME_IS_NUMERIC(pts) && CMTimeCompare(pts, kCMTimeZero) > 0 &&
                    CMTIME_IS_NUMERIC(age);
        mono = capture_sample_us(requested, now_us, valid, age.value);
        CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
        if (pixels) VTCreateCGImageFromCVPixelBuffer(pixels, NULL, &image);
      }
      int64_t wall = now_ms - (now_us - mono) / 1000;
      os_unfair_lock_lock(&g_sck_lock);
      if (epoch == g_overlay_epoch && g_sck_received_mono_us > requested && latest_surface) {
        // A newer continuous frame won the race with a still capture.
      } else if (epoch == g_overlay_epoch && !capErr && image) {
        clear_frame(NO);
        g_sck_latest_wall_ms = wall;
        g_sck_latest_mono_us = mono;
        g_sck_requested_us = requested;
        ++g_sck_latest_seq;
        g_sck_latest_img = image;
        image = NULL;
      } else if (epoch == g_overlay_epoch) {
        clear_frame(YES);
        drop_sck_filter();
      }
      g_sck_inflight = NO;
      os_unfair_lock_unlock(&g_sck_lock);
      if (image) CGImageRelease(image);
    }];
    } else {
      os_unfair_lock_lock(&g_sck_lock);
      g_sck_inflight = NO;
      if (epoch == g_overlay_epoch) g_sck_failed = YES;
      os_unfair_lock_unlock(&g_sck_lock);
    }
  };

  if (filter && cfg) {
    do_capture(filter, cfg);
    return;
  }

  [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                             onScreenWindowsOnly:!(exclude_host && dismiss_id)
                                               completionHandler:^(SCShareableContent * _Nullable content, NSError * _Nullable err) {
    if (err || !content) {
      os_unfair_lock_lock(&g_sck_lock);
      if (epoch == g_overlay_epoch) clear_frame(YES);
      g_sck_inflight = NO;
      os_unfair_lock_unlock(&g_sck_lock);
      return;
    }
    SCDisplay *target = nil;
    for (SCDisplay *d in content.displays) {
      if (d.displayID == disp) {
        target = d;
        break;
      }
    }
    NSMutableArray<SCRunningApplication *> *excluded = [NSMutableArray array];
    if (exclude_host) {
      for (SCRunningApplication *app in content.applications) {
        if (app.processID == getpid()) [excluded addObject:app];
      }
    }
    NSMutableArray<SCWindow *> *windows = [NSMutableArray array];
    NSMutableArray<SCWindow *> *companions = [NSMutableArray array];
    NSMutableArray<NSNumber *> *companion_ids = [NSMutableArray array];
    NSMutableDictionary *owners = [NSMutableDictionary dictionary];
    pid_t parent = getppid();
    for (SCWindow *window in content.windows) {
      SCRunningApplication *app = window.owningApplication;
      if (exclude_host && (window.windowID == panel_id || (dismiss_id && window.windowID == dismiss_id) ||
                           app.processID == getpid())) [windows addObject:window];
      if (companion_window(owners,parent,app.processID,window.title,app.bundleIdentifier,app.applicationName)) {
        [companions addObject:window];
        [companion_ids addObject:@(window.windowID)];
      }
    }
    // App exclusion alone would also hide the parent's main window. Wait for
    // our own panel to appear before switching to individual windows.
    BOOL by_app = !companions.count && excluded.count;
    if (!target || (exclude_host && !by_app && !windows.count)) {
      os_unfair_lock_lock(&g_sck_lock);
      if (epoch == g_overlay_epoch) clear_frame(YES);
      g_sck_inflight = NO;
      os_unfair_lock_unlock(&g_sck_lock);
      return;
    }
    uint64_t sck_sig = companion_sig_from_ids(companion_ids);
    os_unfair_lock_lock(&g_sck_lock);
    if (epoch != g_overlay_epoch ||
        companion_needs_retry(wanted_companion_sig,sck_sig,&g_companion_mismatch_retries)) {
      if (epoch == g_overlay_epoch) {
        g_companion_scan_ms = 0;
        clear_frame(YES);
      }
      g_sck_inflight = NO;
      os_unfair_lock_unlock(&g_sck_lock);
      return;
    }
    if (sck_sig != wanted_companion_sig) {
      g_companion_qcc_sig = sck_sig;
      // Even a refresh within this epoch must update a running stream.
      if (stream && stream_epoch == epoch) stream_epoch = epoch - 1;
    }
    os_unfair_lock_unlock(&g_sck_lock);
    [windows addObjectsFromArray:companions];
    SCContentFilter *nf = by_app
        ? [[SCContentFilter alloc] initWithDisplay:target excludingApplications:excluded exceptingWindows:@[]]
        : [[SCContentFilter alloc] initWithDisplay:target excludingWindows:windows];
    SCStreamConfiguration *nc = [[SCStreamConfiguration alloc] init];
    nc.width = (size_t)w;
    nc.height = (size_t)h;
    nc.showsCursor = YES; // Let SCK composite before read-only VT submission.
    nc.minimumFrameInterval = CMTimeMake(1, 10);
    nc.queueDepth = 4; // Keep one slot for the frame borrowed until submission.
    nc.colorSpaceName = kCGColorSpaceSRGB;
    nc.pixelFormat = kCVPixelFormatType_32BGRA;
    os_unfair_lock_lock(&g_sck_lock);
    if (epoch != g_overlay_epoch) {
      g_sck_inflight = NO;
      os_unfair_lock_unlock(&g_sck_lock);
#if !__has_feature(objc_arc)
      [nf release];
      [nc release];
#endif
      return;
    }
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

int32_t sd_os_capture_bgra(uint8_t *buf, int32_t w, int32_t h) {
  int64_t wall, mono, seq;
  return sd_os_capture_bgra_meta(buf, w, h, &wall, &mono, &seq);
}

#include "skydive_vt.h"

static int32_t capture_after(uint8_t *buf, int32_t w, int32_t h,
                             int64_t *wall, int64_t *mono, int64_t *seq, int64_t fence, sd_grid *grid) {
  if (!buf || w <= 0 || h <= 0) return -1;
  sync_companion_qcc_windows();
  CGDirectDisplayID disp = active_display();
  CGRect bounds = CGDisplayBounds(disp);
  CGImageRef img = NULL;
  if (@available(macOS 12.3, *)) {
    CVPixelBufferRef surface = NULL;
    os_unfair_lock_lock(&g_sck_lock);
    BOOL failed = g_sck_failed;
    g_sck_failed = NO;
    if ((g_sck_latest_img || latest_surface) && capture_matches_request(g_sck_requested_us, fence, g_sck_latest_seq, g_sck_last_returned_seq) &&
        g_sck_disp == disp && g_sck_w == w && g_sck_h == h) {
      if (latest_surface) surface = CVPixelBufferRetain(latest_surface);
      else img = CGImageRetain(g_sck_latest_img);
      *wall = g_sck_latest_wall_ms;
      *mono = g_sck_latest_mono_us;
      *seq = g_sck_last_returned_seq = g_sck_latest_seq;
      clear_frame(NO);
    }
    os_unfair_lock_unlock(&g_sck_lock);
    if (surface) {
      if (grid && matches_vt(surface,w,h) && read_frame(surface,grid,NULL)) {
        if (sd_os_hw_encode_pixel_buffer(surface,w,h,request_idr,target_rate,*mono)) {
          borrowed_frame = surface;
          return w*h*4;
        }
        // Never retry the same timestamp on a partially configured session.
        close_hw_enc();
        sd_hw_failure(&request_idr,&retry_hw,&hw_failures,sd_mono_us(),0);
      }
      VTCreateCGImageFromCVPixelBuffer(surface, NULL, &img);
      CVPixelBufferRelease(surface);
    }
    if (!img) {
      kick_sck_capture_async(disp, w, h, fence);
      if (@available(macOS 14.0, *)) return failed ? -1 : 0;
      if (!failed) return 0;
    }
  }
  BOOL needs_cursor = !img;
  if (!img) {
    *wall = sd_now_ms();
    *mono = sd_mono_us();
    os_unfair_lock_lock(&g_sck_lock);
    *seq = ++g_sck_latest_seq;
    os_unfair_lock_unlock(&g_sck_lock);
  }
  os_unfair_lock_lock(&g_sck_lock);
  CGWindowID below_id = g_below_window_id ? g_below_window_id : (g_panel_id ? g_panel_id : g_companion_qcc_id);
  os_unfair_lock_unlock(&g_sck_lock);
  if (!img && below_id) {
    // Never use an unfiltered display fallback with a panel on screen.
    typedef CGImageRef (*below_fn)(CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption);
    below_fn below = (below_fn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
    if (below) img = below(bounds, kCGWindowListOptionOnScreenBelowWindow,
                           below_id, kCGWindowImageDefault);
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

  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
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
  if (needs_cursor && sd_os_cursor_pos(cur) == 0 && bounds.size.width > 0 && bounds.size.height > 0) {
    int32_t vx = (int32_t)(((double)(cur[0] - (int32_t)bounds.origin.x) * (double)w) / bounds.size.width);
    int32_t vy = (int32_t)(((double)(cur[1] - (int32_t)bounds.origin.y) * (double)h) / bounds.size.height);
    draw_cursor_overlay(buf, w, h, vx, vy);
  }
  return w * h * 4;
}

int32_t sd_os_mouse_move(int32_t x, int32_t y) {
  CGEventType et = (g_held_buttons & 1u) ? kCGEventLeftMouseDragged
                 : (g_held_buttons & 2u) ? kCGEventRightMouseDragged
                 : (g_held_buttons & 4u) ? kCGEventOtherMouseDragged : kCGEventMouseMoved;
  CGMouseButton mb = et == kCGEventOtherMouseDragged ? kCGMouseButtonCenter :
                     et == kCGEventRightMouseDragged ? kCGMouseButtonRight : kCGMouseButtonLeft;
  CGEventRef ev = CGEventCreateMouseEvent(NULL, et, CGPointMake((CGFloat)x, (CGFloat)y), mb);
  if (!ev) return -1;
  CGEventSetFlags(ev, g_held_mods);
  post_model_event(ev);
  CFRelease(ev);
  return 0;
}

int32_t sd_os_mouse_button(int32_t button, int32_t down, int32_t x, int32_t y) {
  return sd_os_mouse_button_clicks(button, down, x, y, 1);
}

int32_t sd_os_mouse_button_clicks(int32_t button, int32_t down, int32_t x, int32_t y, int32_t count) {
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
  CGEventSetIntegerValueField(ev, kCGMouseEventClickState, count);
  CGEventSetFlags(ev, g_held_mods);
  post_model_event(ev);
  CFRelease(ev);
  if (down) g_held_buttons |= bit;
  else g_held_buttons &= ~bit;
  return 0;
}

int32_t sd_os_mouse_scroll(int32_t dx_100, int32_t dy_100) {
  double dx = (double)dx_100 / 100.0;
  double dy = (double)dy_100 / 100.0;
  int32_t v_pixels = (int32_t)llround(-dy);
  int32_t h_pixels = (int32_t)llround(-dx);
  if (dy != 0 && v_pixels == 0) v_pixels = (dy > 0.0) ? -1 : 1;
  if (dx != 0 && h_pixels == 0) h_pixels = (dx > 0.0) ? -1 : 1;
  if (v_pixels == 0 && h_pixels == 0) return 0;
  CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, v_pixels, h_pixels);
  if (!ev) return -1;
  CGEventSetFlags(ev, g_held_mods);
  post_model_event(ev);
  CFRelease(ev);
  return 0;
}

static sd_layout held_chars;
static int auto_shift;

static sd_key mac_source_key(TISInputSourceRef source, unsigned c) {
  static sd_layout map;
  static CFStringRef cached_id;
  static UInt32 cached_type;
  sd_key result = {0};
  if (!source) return result;
  CFStringRef identifier = TISGetInputSourceProperty(source,kTISPropertyInputSourceID);
  CFDataRef data = TISGetInputSourceProperty(source,kTISPropertyUnicodeKeyLayoutData);
  UInt32 type = LMGetKbdType();
  if (identifier && data && CFDataGetLength(data) >= (CFIndex)sizeof(UCKeyboardLayout)) {
    if (!cached_id || !CFEqual(cached_id,identifier) || cached_type != type) {
      if (cached_id) CFRelease(cached_id);
      cached_id = CFStringCreateCopy(NULL,identifier);
      cached_type = type;
      memset(&map,0,sizeof map);
      const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(data);
      for (int shifted=0; shifted<=1; ++shifted) for (UInt16 k=0; k<128; ++k) {
        // Avoid mapping the number row to numeric keypad digits on AZERTY.
        if (k >= 54 && k != kVK_JIS_Yen && k != kVK_JIS_Underscore) continue;
        UInt32 state=0;
        UniChar chars[4];
        UniCharCount n=0;
        if (!UCKeyTranslate(layout,k,kUCKeyActionDown,shifted ? shiftKey >> 8 : 0,
                            type,0,&state,4,&n,chars) && !state && n==1)
          sd_map_key(&map,chars[0],k,shifted);
      }
    }
    result = map.keys[c];
  }
  return result;
}

static sd_key mac_layout_key(unsigned c) {
  TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
  sd_key result = mac_source_key(source,c);
  if (source) CFRelease(source);
  return result;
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
    {"right_cmd", 54}, {"right_shift", 60}, {"right_alt", 61}, {"right_ctrl", 62},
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

static CGEventFlags key_flags(CGKeyCode kc) {
  switch (kc) {
    case 56: case 60: return kCGEventFlagMaskShift;
    case 59: case 62: return kCGEventFlagMaskControl;
    case 58: case 61: return kCGEventFlagMaskAlternate;
    case 55: case 54: return kCGEventFlagMaskCommand;
    default: return 0;
  }
}

int32_t sd_os_key_event(const char *key, int32_t down) {
  CGKeyCode kc = 0;
  unsigned c = key && key[0] && !key[1] ? sd_key_char((unsigned char)key[0]) : 0;
  sd_key mapped = held_chars.keys[c];
  if (c && !mapped.code_plus_one) mapped = mac_layout_key(c);
  if (mapped.code_plus_one) kc = mapped.code_plus_one-1;
  else if (c) return -1;
  else if (!lookup_mac_keycode(key, &kc)) return -1;
  if (down == 2) return 0;
  CGEventRef ev = CGEventCreateKeyboardEvent(NULL, kc, down != 0);
  if (!ev) return -1;
  if (down && sd_auto_shift(mapped,c,g_held_mods & kCGEventFlagMaskShift)) {
    if (sd_os_key_event("shift",1)) { CFRelease(ev); return -1; }
    auto_shift = 1;
  }
  g_held_mods = down ? key_flags(kc) : 0;
  for (int i = 0; i < g_held_key_count; ++i)
    if (g_held_keys[i] != kc) g_held_mods |= key_flags(g_held_keys[i]);
  CGEventFlags flags = g_held_mods;
  CGEventSetFlags(ev,flags);
  post_model_event(ev);
  CFRelease(ev);
  if (!c && !strcmp(key,"shift")) auto_shift = 0;
  if (c) held_chars.keys[c] = down ? (sd_key){(uint16_t)(kc+1),mapped.shift} : (sd_key){0};
  if (down) {
    for (int i = 0; i < g_held_key_count; ++i) if (g_held_keys[i] == kc) return 0;
    if (g_held_key_count < 64) g_held_keys[g_held_key_count++] = kc;
  } else {
    for (int32_t i = 0; i < g_held_key_count; i++) {
      if (g_held_keys[i] == kc) {
        g_held_keys[i] = g_held_keys[--g_held_key_count];
        break;
      }
    }
  }
  if (!down && c && auto_shift) {
    for (int i=32; i<127; ++i) if (held_chars.keys[i].shift) return 0;
    return sd_os_key_event("shift",0);
  }
  return 0;
}

static BOOL post_mac_keycode_tap(CGKeyCode kc) {
  if (sd_os_check_input_guardrail(NULL, 0)) return NO;
  CGEventRef dn = CGEventCreateKeyboardEvent(NULL, kc, true);
  CGEventRef up = CGEventCreateKeyboardEvent(NULL, kc, false);
  if (dn && up) {
    post_model_event(dn);
    post_model_event(up);
  }
  if (dn) CFRelease(dn);
  if (up) CFRelease(up);
  return dn && up;
}

static BOOL post_mac_unichars(const UniChar *chars, NSUInteger count) {
  if (sd_os_check_input_guardrail(NULL, 0)) return NO;
  if (!chars || count == 0) return NO;
  CGEventRef dn = CGEventCreateKeyboardEvent(NULL, 0, true);
  CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0, false);
  if (dn && up) {
    CGEventKeyboardSetUnicodeString(dn, (UniCharCount)count, chars);
    CGEventKeyboardSetUnicodeString(up, (UniCharCount)count, chars);
    post_model_event(dn);
    post_model_event(up);
  }
  if (dn) CFRelease(dn);
  if (up) CFRelease(up);
  return dn && up;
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
          if (!post_mac_unichars(chunk, chunk_len)) { free(buf); return -1; }
          chunk_len = 0;
        }
        if (!post_mac_keycode_tap(36)) { free(buf); return -1; }
        continue;
      }
      if (u == 9) {
        if (chunk_len > 0) {
          if (!post_mac_unichars(chunk, chunk_len)) { free(buf); return -1; }
          chunk_len = 0;
        }
        if (!post_mac_keycode_tap(48)) { free(buf); return -1; }
        continue;
      }
      BOOL is_high_surrogate = (u >= 0xD800 && u <= 0xDBFF);
      NSUInteger need = (is_high_surrogate && (i + 1 < len)) ? 2 : 1;
      if (chunk_len + need > 20) {
        if (!post_mac_unichars(chunk, chunk_len)) { free(buf); return -1; }
        chunk_len = 0;
      }
      chunk[chunk_len++] = u;
      if (need == 2) {
        chunk[chunk_len++] = buf[++i];
      }
    }
    if (chunk_len > 0) {
      if (!post_mac_unichars(chunk, chunk_len)) { free(buf); return -1; }
    }
    free(buf);
  }
  return 0;
}

int32_t sd_os_has_held_input(void) { return g_held_buttons || g_held_key_count; }

int32_t sd_os_release_all(void) {
  int32_t cur[2] = {0, 0};
  sd_os_cursor_pos(cur);
  if (g_held_buttons & 1u) sd_os_mouse_button(0, 0, cur[0], cur[1]);
  if (g_held_buttons & 2u) sd_os_mouse_button(1, 0, cur[0], cur[1]);
  if (g_held_buttons & 4u) sd_os_mouse_button(2, 0, cur[0], cur[1]);
  g_held_mods = 0;
  auto_shift = 0;
  memset(&held_chars,0,sizeof held_chars);
  while (g_held_key_count > 0) {
    CGKeyCode kc = g_held_keys[--g_held_key_count];
    CGEventRef ev = CGEventCreateKeyboardEvent(NULL, kc, false);
    if (ev) {
      CGEventSetFlags(ev, 0);
      post_model_event(ev);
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

static void record_pcm(const int16_t *src, int32_t n) {
    if (pthread_mutex_trylock(&g_mic_mu)) return;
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
    record_pcm(src, n);
  }
  if (inAQ && inBuffer) {
    AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
  }
}

static int32_t enumerate_mics(uint8_t *out_buf, int32_t out_cap, CFStringRef wanted, CFStringRef *selected) {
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
      AudioObjectGetPropertyData(devs[i], &na, 0, NULL, &nsz, &name);
      if (wanted) {
        CFStringRef uid = NULL;
        na.mSelector = kAudioDevicePropertyDeviceUID;
        nsz = sizeof(uid);
        OSStatus rc = AudioObjectGetPropertyData(devs[i], &na, 0, NULL, &nsz, &uid);
        BOOL matches = rc == noErr && uid && (CFEqual(wanted, uid) || (name && CFEqual(wanted, name)));
        if (name) CFRelease(name);
        if (matches) { *selected = uid; break; }
        if (uid) CFRelease(uid);
        continue;
      }
      if (name) {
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

int32_t sd_os_list_mics(uint8_t *out_buf, int32_t out_cap) {
  if (!out_buf || out_cap <= 1) return 0;
  return enumerate_mics(out_buf, out_cap, NULL, NULL);
}

#include "skydive_voice.h"
int32_t sd_os_audio_close(void);

void sd_os_mic_close(void) {
  stop_voice();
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
  watch_routes(YES);
  sd_os_mic_close();
  AVAuthorizationStatus permission = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
  if (permission == AVAuthorizationStatusDenied || permission == AVAuthorizationStatusRestricted) return -2;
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
  if (start_voice(&fmt, device_name)) { sd_os_audio_close(); return 0; }
  if (AudioQueueNewInput(&fmt, mic_input_cb, NULL, NULL, NULL, 0, &g_mic_q) != noErr) {
    g_mic_q = NULL;
    return -1;
  }
  if (device_name && *device_name) {
    CFStringRef wanted = CFStringCreateWithCString(NULL, device_name, kCFStringEncodingUTF8);
    CFStringRef uid = NULL;
    if (wanted) {
      enumerate_mics(NULL, 0, wanted, &uid);
      CFRelease(wanted);
    }
    BOOL bound = uid && AudioQueueSetProperty(g_mic_q, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid)) == noErr;
    if (uid) CFRelease(uid);
    if (!bound) { sd_os_mic_close(); return -1; }
  }
  for (int i = 0; i < 3; i++) {
    if (AudioQueueAllocateBuffer(g_mic_q, 960 * 2, &g_mic_bufs[i]) != noErr) {
      sd_os_mic_close();
      return -1;
    }
    if (AudioQueueEnqueueBuffer(g_mic_q, g_mic_bufs[i], 0, NULL) != noErr) {
      sd_os_mic_close();
      return -1;
    }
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

int32_t sd_os_audio_reset(void) {
  sd_flush(&speaker);
  // Reset returns queued buffers via out_cb. Do not hold the callback mutex.
  pthread_mutex_lock(&g_out_mu);
  AudioQueueRef q = g_out_q;
  pthread_mutex_unlock(&g_out_mu);
  return q && AudioQueueReset(q) ? -1 : 0;
}

void sd_os_audio_unwatch(void) { watch_routes(NO); }
int32_t sd_os_audio_close(void) {
  AudioQueueRef q = NULL;
  pthread_mutex_lock(&g_out_mu);
  q = g_out_q;
  g_out_q = NULL;
  memset(g_out_bufs, 0, sizeof(g_out_bufs));
  memset(g_out_in_use, 0, sizeof(g_out_in_use));
  pthread_mutex_unlock(&g_out_mu);
  if (q) {
    OSStatus err = AudioQueueStop(q, true);
    return AudioQueueDispose(q, true) || err ? -1 : 0;
  }
  return 0;
}

int32_t sd_os_audio_play_pcm(const int16_t *pcm, int32_t samples) {
  if (!pcm || samples <= 0) return 0;
  if (voice) return sd_write(&speaker, pcm, samples);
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
    if (AudioQueueStart(g_out_q, NULL) != noErr) {
      pthread_mutex_unlock(&g_out_mu);
      sd_os_audio_close();
      return -1;
    }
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
    return -2;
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

static SdMotion motion;
static SdHits hits;
static NSTimer *animation;
static NSPanel *dismissPanel;
static char hovered[SD_ID_CAP], dismissed[SD_ID_CAP];

@interface SDDismissView : NSView
@end
@implementation SDDismissView
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
- (void)mouseDown:(NSEvent *)event {
  NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
  if (hypot(pt.x-10, pt.y-10) <= 10 && !dismissed[0]) {
    strcpy(dismissed, hovered);
    [dismissPanel orderOut:nil];
  }
}
- (void)drawRect:(NSRect)dirty {
  (void)dirty;
  [overlay_color(0x333333, .94) setFill];
  [[NSBezierPath bezierPathWithOvalInRect:self.bounds] fill];
  [NSColor.whiteColor setStroke];
  NSBezierPath *path = [NSBezierPath bezierPath];
  path.lineWidth = 1.5;
  path.lineCapStyle = NSLineCapStyleRound;
  [path moveToPoint:NSMakePoint(7,7)]; [path lineToPoint:NSMakePoint(13,13)];
  [path moveToPoint:NSMakePoint(7,13)]; [path lineToPoint:NSMakePoint(13,7)];
  [path stroke];
}
@end

static void hover_dismiss(void) {
  if (!hits.count || !overlay_panel.visible) { if (dismissPanel.visible) [dismissPanel orderOut:nil]; return; }
  NSPoint mouse = NSEvent.mouseLocation;
  NSRect f = overlay_panel.frame;
  const SdHit *hit = NULL;
  if (dismissPanel.visible && hypot(mouse.x-NSMidX(dismissPanel.frame),
                                    mouse.y-NSMidY(dismissPanel.frame)) <= 10)
    hit = sd_visible_hit(&hits,hovered);
  if (!hit) hit = sd_hit_at(&hits, mouse.x-NSMinX(f), NSMaxY(f)-mouse.y, 10);
  if (!hit || dismissed[0]) { if (dismissPanel.visible) [dismissPanel orderOut:nil]; return; }
  if (!dismissPanel) {
    dismissPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,20,20)
      styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
      backing:NSBackingStoreBuffered defer:NO];
    dismissPanel.opaque = NO;
    dismissPanel.backgroundColor = NSColor.clearColor;
    dismissPanel.hasShadow = NO;
    dismissPanel.level = NSStatusWindowLevel - 1;
    dismissPanel.collectionBehavior = overlay_panel.collectionBehavior;
    dismissPanel.hidesOnDeactivate = NO;
    SDDismissView *content = [[SDDismissView alloc] initWithFrame:NSMakeRect(0,0,20,20)];
    dismissPanel.contentView = content;
    // Invalidate filters built before the close panel existed. Include it even
    // when temporarily hidden during the next shareable-content query.
    CGWindowID windowID = (CGWindowID)dismissPanel.windowNumber;
    os_unfair_lock_lock(&g_sck_lock);
    g_dismiss_panel_id = windowID;
    ++g_overlay_epoch;
    clear_frame(NO);
    os_unfair_lock_unlock(&g_sck_lock);
#if !__has_feature(objc_arc)
    [content release];
#endif
  }
  strcpy(hovered, hit->id);
  CGFloat x = NSMinX(f)+fmax(10,fmin(f.size.width-10,hit->rect.right));
  CGFloat y = NSMaxY(f)-fmax(10,fmin(f.size.height-10,hit->rect.top));
  NSPoint origin = NSMakePoint(x-10,y-10);
  if (!NSEqualPoints(dismissPanel.frame.origin,origin)) [dismissPanel setFrameOrigin:origin];
  BOOL ignore = hypot(mouse.x-x,mouse.y-y)>10;
  if (dismissPanel.ignoresMouseEvents != ignore) dismissPanel.ignoresMouseEvents = ignore;
  if (!dismissPanel.visible) [dismissPanel orderFrontRegardless];
}

void sd_os_stub_dismiss(const char *id) { (void)id; }
int32_t sd_os_overlay_poll_dismissed_id(char *buf, int32_t cap) {
  int n = snprintf(buf, (size_t)cap, "%s", dismissed);
  dismissed[0] = 0;
  return n;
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
  hits.count = 0;
  for (NSDictionary *a in self.annotations) {
    NSString *kind = a[@"kind"];
    CGFloat x = [a[@"x"] doubleValue] * size.width, y = [a[@"y"] doubleValue] * size.height;
    CGFloat w = [a[@"w"] doubleValue] * size.width, h = [a[@"h"] doubleValue] * size.height;
    uint8_t rgba[4];
    sd_parse_color([a[@"color"] UTF8String],rgba);
    unsigned rgb = (rgba[0]<<16) | (rgba[1]<<8) | rgba[2];
    CGFloat alpha = rgba[3]/255.0 * (a[@"opacity"] ? [a[@"opacity"] doubleValue] : 1);
    // AppKit points are already scaled by the backing transform.
    CGFloat stroke = a[@"stroke_w"] ? [a[@"stroke_w"] doubleValue] : 3;
    NSBezierPath *path;
    if ([kind isEqualToString:@"ink"]) {
      CGContextRef c = NSGraphicsContext.currentContext.CGContext;
      CGContextSaveGState(c);
      BOOL marker = [a[@"style"] isEqualToString:@"marker"];
      if (marker) CGContextSetBlendMode(c,kCGBlendModeMultiply);
      CGContextSetLineCap(c, marker ? kCGLineCapButt : kCGLineCapRound);
      CGContextSetLineJoin(c, kCGLineJoinRound);
      CGContextSetLineWidth(c, stroke);
      [overlay_color(rgb, alpha) setStroke];
      CGContextBeginPath(c);
      CGContextMoveToPoint(c,x,y);
      for (NSArray *pt in a[@"points"]) {
        CGFloat nx = [pt[0] doubleValue]*size.width, ny = [pt[1] doubleValue]*size.height;
        CGContextAddQuadCurveToPoint(c,x,y,(x+nx)/2,(y+ny)/2);
        x = nx; y = ny;
      }
      CGContextAddLineToPoint(c,x,y);
      sd_hit_add(&hits,[a[@"id"] UTF8String],overlay_bounds(CGContextGetPathBoundingBox(c)));
      CGContextStrokePath(c);
      CGContextRestoreGState(c);
      continue;
    } else if ([a[@"style"] isEqualToString:@"platter"]) {
      path = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x,y,w,h) xRadius:10 yRadius:10];
      [overlay_color(0x141820,.92) setFill];
      [path fill];
      sd_hit_add(&hits,[a[@"id"] UTF8String],overlay_bounds(path.bounds));
      continue;
    } else if ([kind isEqualToString:@"box"] || [kind isEqualToString:@"fill"]) {
      path = [NSBezierPath bezierPathWithRect:NSMakeRect(x, y, w, h)];
      [overlay_color(rgb, [kind isEqualToString:@"fill"] ? alpha : alpha*.1) setFill];
      [path fill];
    } else if ([kind isEqualToString:@"circle"]) {
      path = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x-w, y-h, 2*w, 2*h)];
    } else if ([kind isEqualToString:@"line"]) {
      path = [NSBezierPath bezierPath];
      [path moveToPoint:NSMakePoint(x, y)];
      [path lineToPoint:NSMakePoint([a[@"x2"] doubleValue]*size.width, [a[@"y2"] doubleValue]*size.height)];
      if ([a[@"style"] isEqualToString:@"arrow"]) {
        NSPoint end = path.currentPoint;
        CGFloat angle = atan2(end.y-y,end.x-x);
        for (int i=-1; i<=1; i+=2) {
          [path moveToPoint:end];
          [path lineToPoint:NSMakePoint(end.x-12*cos(angle+i*.5),end.y-12*sin(angle+i*.5))];
        }
      }
    } else continue;
    sd_hit_add(&hits,[a[@"id"] UTF8String],overlay_bounds(path.bounds));
    if ([kind isEqualToString:@"fill"]) continue;
    path.lineWidth = stroke;
    path.lineCapStyle = NSLineCapStyleRound;
    [overlay_color(rgb, alpha) setStroke];
    [path stroke];
  }
  NSRect placed[64];
  int placed_count = 0;
  for (NSDictionary *a in self.annotations) {
    if (![a[@"kind"] isEqualToString:@"label"]) continue;
    int old = placed_count;
    overlay_label(a[@"text"], [a[@"x"] doubleValue] * size.width, [a[@"y"] doubleValue] * size.height,
                  size, placed, &placed_count);
    if (placed_count > old) sd_hit_add(&hits,[a[@"id"] UTF8String],overlay_bounds(placed[old]));
  }
  for (int i=0; i<4; ++i) {
    if (!motion.ripple_end[i]) continue;
    double remaining = fmax(0,(motion.ripple_end[i]-sd_mono_us())/220000.0);
    double r = 28-20*remaining;
    [overlay_color(0x777777,.72*remaining) setStroke];
    NSBezierPath *wave = [NSBezierPath bezierPathWithOvalInRect:
      NSMakeRect(motion.rx[i]*size.width-r,motion.ry[i]*size.height-r,2*r,2*r)];
    wave.lineWidth = 2;
    [wave stroke];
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

static void animate_overlay(void) {
  if (animation || !sd_animating(&motion)) return;
  motion.last_us = sd_mono_us();
  animation = [NSTimer scheduledTimerWithTimeInterval:1.0/60 repeats:YES block:^(NSTimer *timer) {
    SDOverlayView *v = (SDOverlayView *)overlay_panel.contentView;
    CGFloat scale = overlay_panel.backingScaleFactor;
    sd_step(&motion,v.bounds.size.width*scale,v.bounds.size.height*scale,sd_mono_us());
    v.cursor = NSMakePoint(motion.x,motion.y);
    v.needsDisplay = YES;
    [overlay_panel displayIfNeeded];
    if (!sd_animating(&motion)) { [timer invalidate]; animation = nil; }
  }];
}
void sd_os_overlay_click_ripple(double nx, double ny) {
  @autoreleasepool {
    if (!overlay_panel.visible) return;
    sd_ripple(&motion,nx,ny,sd_mono_us());
    animate_overlay();
  }
}
void sd_os_overlay_wait(int32_t ms) {
  @autoreleasepool {
    if (animation) [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:ms/1000.0]];
    else usleep((useconds_t)ms*1000);
  }
}
void sd_os_overlay_clear(void) {
  @autoreleasepool {
    [animation invalidate]; animation = nil;
    memset(&motion,0,sizeof motion);
    hits.count = 0; dismissed[0] = 0;
    [dismissPanel orderOut:nil];
    if (!overlay_panel) return;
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
      NSRect frame = display_screen(active_display()).frame;
      overlay_panel = [[NSPanel alloc] initWithContentRect:frame
          styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
          backing:NSBackingStoreBuffered defer:NO];
      overlay_panel.opaque = NO;
      overlay_panel.backgroundColor = NSColor.clearColor;
      overlay_panel.hasShadow = NO;
      overlay_panel.ignoresMouseEvents = YES;
      overlay_panel.level = NSStatusWindowLevel - 2;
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
    [overlay_panel setFrame:display_screen(active_display()).frame display:NO];
    SDOverlayView *view = (SDOverlayView *)overlay_panel.contentView;
    view.annotations = items;
    sd_target(&motion,view.cursorVisible && visible,x,y);
    view.cursorVisible = visible != 0;
    view.cursor = NSMakePoint(motion.x, motion.y);
    animate_overlay();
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
    hover_dismiss();
  }
}

int32_t sd_os_capture_bgra_meta(uint8_t *buf, int32_t w, int32_t h,
                                int64_t *wall, int64_t *mono, int64_t *seq) {
  return capture_after(buf, w, h, wall, mono, seq, 0, NULL);
}

#include "skydive_capture.h"

// Linked by cross-platform host tests. Only the Linux stub simulates input.
void sd_os_stub_inject_user_input(uint32_t mask, int64_t now) { (void)mask; (void)now; }
void sd_os_stub_set_frontmost_window(int64_t id) { (void)id; }

uint32_t sd_os_check_permissions(void) {
  @autoreleasepool {
    return (CGPreflightScreenCaptureAccess() ? SD_PERM_SCREEN : 0) |
           (AXIsProcessTrusted() ? SD_PERM_ACCESSIBILITY : 0) |
           ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] ==
             AVAuthorizationStatusAuthorized ? SD_PERM_MICROPHONE : 0);
  }
}
int32_t sd_os_open_permission_settings(const char *kind) {
  @autoreleasepool {
    NSString *pane = !strcmp(kind,"screen") ? @"ScreenCapture" :
                     !strcmp(kind,"accessibility") ? @"Accessibility" :
                     !strcmp(kind,"microphone") ? @"Microphone" : nil;
    if (!pane) return -1;
    NSString *url = [@"x-apple.systempreferences:com.apple.preference.security?Privacy_" stringByAppendingString:pane];
    return [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:url]] ? 0 : -1;
  }
}
int32_t sd_os_check_input_guardrail(char *reason, int32_t cap) {
  CFDictionaryRef session = CGSessionCopyCurrentDictionary();
  if (!session) return sd_block(reason, cap, "Blocked: cannot verify console session");
  BOOL locked = CFDictionaryGetValue(session, CFSTR("CGSSessionScreenIsLocked")) == kCFBooleanTrue;
  BOOL away = CFDictionaryGetValue(session, kCGSessionOnConsoleKey) == kCFBooleanFalse;
  CFRelease(session);
  if (locked || away) return sd_block(reason, cap, "Blocked: locked or inactive console session");
  if (sd_allow_forbidden()) return 0;
  @autoreleasepool {
    typedef Boolean (*SecureInputFn)(void);
    SecureInputFn secure = (SecureInputFn)dlsym(RTLD_DEFAULT, "IsSecureEventInputEnabled");
    if (secure && secure()) return sd_block(reason, cap, "Blocked: secure password input is active");
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!app) return sd_block(reason, cap, "Blocked: cannot verify foreground application");
    NSString *bundle = app.bundleIdentifier;
    for (NSString *name in @[@"com.apple.keychainaccess", @"com.apple.Passwords",
         @"org.keepassxc.keepassxc", @"com.agilebits.onepassword7",
         @"com.1password.1password", @"com.1password.safari", @"com.bitwarden.desktop",
         @"com.dashlane.dashlanephonefinal", @"com.lastpass.LastPass", @"com.nordsec.nordpass",
         @"me.proton.pass.electron", @"me.proton.pass.catalyst", @"com.apple.LocalAuthenticationRemoteService",
         @"com.apple.UserNotificationCenter", @"com.apple.SecurityAgent", @"com.apple.ScreenContinuity"]) {
      if (bundle && [bundle caseInsensitiveCompare:name] == NSOrderedSame)
        return sd_block(reason, cap, SD_PASSWORD_BLOCK);
    }
    return 0;
  }
}
void sd_os_stub_set_permissions(uint32_t mask) { (void)mask; }
void sd_os_stub_set_guardrail(const char *reason) { (void)reason; }
int32_t sd_os_stub_audio_events(void) { return 0; }
int32_t sd_os_earcon(int32_t up) {
  // After closing duplex voice, the final cue uses the output-only queue.
  int16_t pcm[960];
  for (int i = 0; i < 5760; i += 960) {
    for (int j = 0; j < 960; j++) pcm[j] = sd_earcon_sample(i+j, up);
    if (sd_os_audio_play_pcm(pcm, 960) < 0) return -1;
  }
  return 0;
}

int32_t sd_os_stub_held_keys(void) { return 0; }
int32_t sd_os_stub_typed_chunks(void) { return 0; }
