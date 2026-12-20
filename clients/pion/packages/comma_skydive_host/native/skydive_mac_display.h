#include <stdatomic.h>
static _Atomic(CGDirectDisplayID) selected, automatic;

// Resolve focus on the host pump. Capture and overlay workers must use the
// same display until the host invalidates the previous frame coordinates.
static CGDirectDisplayID foreground_display(void) {
  CGDirectDisplayID displays[64];
  uint32_t count = 0;
  if (CGGetActiveDisplayList(64, displays, &count) || count < 2) return CGMainDisplayID();
  pid_t pid = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
  if (!pid) return CGMainDisplayID();
  static pid_t last_pid;
  static int64_t next_query;
  int64_t now = sd_mono_us();
  CGDirectDisplayID previous = atomic_load(&automatic);
  if (pid == last_pid && now < next_query && previous && CGDisplayIsActive(previous)) return previous;
  last_pid = pid;
  next_query = now + 100000; // At most once per active video frame for the same app.
  CGDirectDisplayID best = CGMainDisplayID();
  CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly |
      kCGWindowListExcludeDesktopElements, kCGNullWindowID);
  if (!windows) return best;
  for (CFIndex i = 0; i < CFArrayGetCount(windows); ++i) {
    CFDictionaryRef window = CFArrayGetValueAtIndex(windows, i);
    CFNumberRef owner = CFDictionaryGetValue(window, kCGWindowOwnerPID);
    CFNumberRef layer = CFDictionaryGetValue(window, kCGWindowLayer);
    CFDictionaryRef bounds = CFDictionaryGetValue(window, kCGWindowBounds);
    int app, level;
    CGRect frame;
    if (!owner || !CFNumberGetValue(owner, kCFNumberIntType, &app) || app != pid ||
        !layer || !CFNumberGetValue(layer, kCFNumberIntType, &level) || level ||
        !bounds || !CGRectMakeWithDictionaryRepresentation(bounds, &frame)) continue;
    CGFloat largest = 0;
    for (uint32_t j = 0; j < count; ++j) {
      CGRect overlap = CGRectIntersection(frame, CGDisplayBounds(displays[j]));
      CGFloat area = overlap.size.width * overlap.size.height;
      if (area > largest) { best = displays[j]; largest = area; }
    }
    if (largest > 0) break;
  }
  CFRelease(windows);
  return best;
}

static CGDirectDisplayID active_display(void) {
  CGDirectDisplayID id = atomic_load(&selected);
  if (id && CGDisplayIsActive(id)) return id;
  if (id) atomic_compare_exchange_strong(&selected, &id, 0);
  CGDirectDisplayID resolved = atomic_load(&automatic);
  return resolved && CGDisplayIsActive(resolved) ? resolved : CGMainDisplayID();
}

static NSScreen *display_screen(CGDirectDisplayID display) {
  for (NSScreen *screen in NSScreen.screens)
    if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display) return screen;
  return NSScreen.screens.firstObject;
}

int32_t sd_os_set_display(int64_t id) {
  BOOL valid = id == 0 || (id > 0 && id <= UINT32_MAX && CGDisplayIsActive((CGDirectDisplayID)id));
  if (valid) atomic_store(&selected, (CGDirectDisplayID)id);
  return valid ? 0 : -1;
}

int32_t sd_os_screen_geometry_ex(int32_t *x, int32_t *y, int32_t *w, int32_t *h, int32_t *scale, int64_t *id) {
  @autoreleasepool {
    CGDirectDisplayID pin = atomic_load(&selected);
    if (!pin || !CGDisplayIsActive(pin)) atomic_store(&automatic, foreground_display());
    CGDirectDisplayID d = active_display();
    CGRect b = CGDisplayBounds(d);
    *id = d;
    *x = b.origin.x; *y = b.origin.y;
    *w = b.size.width > 1 ? b.size.width : 1920;
    *h = b.size.height > 1 ? b.size.height : 1080;
    *scale = MAX(100, (int)round(display_screen(d).backingScaleFactor * 100));
    return 0;
  }
}

int32_t sd_os_list_displays(char *buf, int32_t cap) {
  @autoreleasepool {
    CGDirectDisplayID displays[64];
    uint32_t count = 0;
    if (!buf || cap < 3 || CGGetActiveDisplayList(64, displays, &count)) return -1;
    NSMutableArray *entries = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) {
      CGDirectDisplayID d = displays[i];
      CGRect b = CGDisplayBounds(d);
      NSScreen *screen = display_screen(d);
      NSString *name = @"Display";
      if (@available(macOS 10.15, *)) name = screen.localizedName ?: name;
      [entries addObject:@{@"id":@(d), @"name":name, @"primary":@(d == CGMainDisplayID()),
          @"x":@((int)b.origin.x), @"y":@((int)b.origin.y), @"w":@((int)b.size.width),
          @"h":@((int)b.size.height), @"scale":@(MAX(1.,screen.backingScaleFactor))}];
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:entries options:0 error:NULL];
    if (!json || json.length >= (NSUInteger)cap) return -1;
    memcpy(buf, json.bytes, json.length);
    buf[json.length] = 0;
    return (int32_t)json.length;
  }
}
