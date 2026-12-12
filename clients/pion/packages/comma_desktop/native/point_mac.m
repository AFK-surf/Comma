/* Point-to-Ask: selection-scoped preview, fresh protected-first click, <=16KiB JSON. */
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <stdatomic.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *windowID) __attribute__((weak_import));

// A notification can revoke a selection, never authorize it. An unlock also
// invalidates the old question. Only a new, checked selection resets the latch.
static atomic_int pt_session_locked = -1;
@interface CommaPointLock : NSObject
@end
@implementation CommaPointLock
+ (void)revoke:(NSNotification *)note {
  int open = 0;
  atomic_compare_exchange_strong(&pt_session_locked,&open,1);
}
+ (void)watch {
  static BOOL watching;
  if (watching) return; // Called on the UI thread before starting the worker read.
  watching = YES;
  for (NSString *name in @[@"com.apple.screenIsLocked",@"com.apple.screenIsUnlocked"])
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self selector:@selector(revoke:) name:name
      object:nil suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
  [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(revoke:)
    name:NSWorkspaceSessionDidResignActiveNotification object:nil];
}
@end

static int pt_system_locked(void) {
  CFDictionaryRef d = CGSessionCopyCurrentDictionary();
  if (!d) return 1;
  CFBooleanRef v = (CFBooleanRef)CFDictionaryGetValue(d, CFSTR("CGSSessionScreenIsLocked"));
  int locked = v && (CFGetTypeID(v) != CFBooleanGetTypeID() || CFBooleanGetValue(v));
  CFBooleanRef active = CFDictionaryGetValue(d,kCGSessionOnConsoleKey);
  if (active && active != kCFBooleanTrue) locked = 1;
  CFRelease(d); return locked;
}
int comma_point_is_screen_locked(void) {
  if (pt_system_locked()) { [CommaPointLock revoke:nil]; return 1; }
  return atomic_load(&pt_session_locked) == 1;
}
int comma_point_revoked(void) {
  int state = atomic_load(&pt_session_locked);
  return state < 0 ? comma_point_is_screen_locked() : state;
}
int comma_point_cursor(double *out_x, double *out_y) {
  CGEventRef ev = CGEventCreate(NULL);
  if (!ev) return 0;
  CGPoint p = CGEventGetLocation(ev);
  CFRelease(ev);
  if (out_x) *out_x = p.x;
  if (out_y) *out_y = p.y;
  return 1;
}
static int pt_own(pid_t pid, NSString *bid) {
  NSString *sb = [[NSBundle mainBundle] bundleIdentifier];
  return pid == getpid() || (sb && bid && [sb isEqualToString:bid]);
}
static NSString *pt_utf8(NSString *s, size_t cap) {
  if (!s) return @"";
  NSString *c = [s stringByReplacingOccurrencesOfString:@"\0" withString:@""];
  NSData *d = [c dataUsingEncoding:NSUTF8StringEncoding];
  if (!d || d.length == 0) return @"";
  if (d.length <= cap) return [NSString stringWithString:c];
  size_t k = cap; const unsigned char *b = (const unsigned char *)d.bytes;
  while (k > 0 && (b[k] & 0xC0) == 0x80) k--;
  NSString *o = [[NSString alloc] initWithBytes:b length:k encoding:NSUTF8StringEncoding];
#if !__has_feature(objc_arc)
  if (o) [o autorelease];
#endif
  return o ?: @"";
}
static int pt_secret(NSString *s) {
  return s && ([s isEqualToString:@"AXSecureTextField"] || [s rangeOfString:@"Secure" options:NSCaseInsensitiveSearch].location != NSNotFound || [s rangeOfString:@"Password" options:NSCaseInsensitiveSearch].location != NSNotFound);
}
// A missing optional attribute is different from a failed permission check. On servers
// returning CFNull instead of the per-key AX error, resolve the ambiguity individually.
static id pt_take(CFTypeRef value) {
#if __has_feature(objc_arc)
  return (__bridge_transfer id)value;
#else
  return [(id)value autorelease];
#endif
}
static NSArray *pt_batch(AXUIElementRef el, NSArray *keys) {
  CFArrayRef raw = NULL;
  if (!el || CFGetTypeID(el) != AXUIElementGetTypeID() ||
      AXUIElementCopyMultipleAttributeValues(el, (__bridge CFArrayRef)keys, 0, &raw) || !raw) return nil;
  NSArray *result = pt_take(raw);
  return result.count == keys.count ? result : nil;
}
static int pt_optional(AXUIElementRef el, CFStringRef key, id v, id *out) {
  AXError err = kAXErrorSuccess;
  if (!v) return 0;
  if (v == [NSNull null]) {
    CFTypeRef one = NULL;
    err = AXUIElementCopyAttributeValue(el,key,&one);
    v = pt_take(one);
  } else if (CFGetTypeID((__bridge CFTypeRef)v) == AXValueGetTypeID()) {
    if (!AXValueGetValue((__bridge AXValueRef)v,kAXValueTypeAXError,&err) || !err) return 0;
  }
  if (err == kAXErrorAttributeUnsupported || err == kAXErrorNoValue) { *out = nil; return 1; }
  if (err || !v) return 0;
  *out = v; return 1;
}
static NSArray *pt_guard(AXUIElementRef el, BOOL parent) {
  NSArray *keys = @[@"AXRole",@"AXSubrole",@"AXProtectedContent"];
  NSArray *v = pt_batch(el,parent ? [keys arrayByAddingObject:@"AXParent"] : keys);
  id sub = nil, flag = nil;
  if (!v || CFGetTypeID((__bridge CFTypeRef)v[0]) != CFStringGetTypeID() || pt_secret(v[0]) ||
      !pt_optional(el,kAXSubroleAttribute,v[1],&sub) || (sub && (CFGetTypeID((__bridge CFTypeRef)sub) != CFStringGetTypeID() || pt_secret(sub))) ||
      !pt_optional(el,CFSTR("AXProtectedContent"),v[2],&flag) || (flag && flag != (__bridge id)kCFBooleanFalse)) return nil;
  return v;
}
static int pt_prot(AXUIElementRef el) { return !pt_guard(el,NO); }
static NSString *pt_chain_role(AXUIElementRef el, id *parent) {
  NSString *role = nil; id ancestor = nil;
  for (int i = 0; i < 16; i++) {
    if (i) el = (__bridge AXUIElementRef)ancestor;
    NSArray *v = pt_guard(el,YES);
    id next = nil;
    if (!v || !pt_optional(el,kAXParentAttribute,v[3],&next)) return nil;
    if (!i) { role = pt_utf8(v[0],128); *parent = next; }
    if (!next) return role;
    ancestor = next;
  }
  return nil;
}
static NSString *pt_text(id v, size_t cap) {
  if (!v) return @"";
  CFTypeID type = CFGetTypeID((__bridge CFTypeRef)v);
  if (type == CFStringGetTypeID()) return pt_utf8(v,cap);
  if (type == CFURLGetTypeID()) return pt_utf8((__bridge NSString *)CFURLGetString((__bridge CFURLRef)v),cap);
  return @"";
}
static NSString *pt_str(AXUIElementRef el, CFStringRef attr, size_t cap) {
  CFTypeRef v = NULL;
  if (AXUIElementCopyAttributeValue(el, attr, &v) != kAXErrorSuccess || !v) return @"";
  return pt_text(pt_take(v),cap);
}
static int pt_bounds(AXUIElementRef el, CGRect *r) {
  NSArray *v = pt_batch(el,@[@"AXPosition",@"AXSize"]);
  if (!v) return 0;
  AXValueRef pv = (__bridge AXValueRef)v[0], sv = (__bridge AXValueRef)v[1];
  CGPoint p; CGSize s;
  if (CFGetTypeID(pv) != AXValueGetTypeID() || CFGetTypeID(sv) != AXValueGetTypeID() ||
      !AXValueGetValue(pv,kAXValueTypeCGPoint,&p) || !AXValueGetValue(sv,kAXValueTypeCGSize,&s) ||
      !isfinite(p.x) || !isfinite(p.y) || !isfinite(s.width) || !isfinite(s.height) || s.width <= 1 || s.height <= 1) return 0;
  *r = CGRectMake(p.x,p.y,s.width,s.height); return 1;
}
static char *pt_dup(NSDictionary *d, long long *len) {
  NSData *j = [NSJSONSerialization dataWithJSONObject:d options:0 error:NULL];
  char *b = j ? (char *)malloc(j.length + 1) : NULL;
  if (!b) { *len = 0; return NULL; }
  memcpy(b, j.bytes, j.length); b[j.length] = '\0'; *len = (long long)j.length; return b;
}
// Draw only the application icon, never a window or screen. One 16pt mark at 2x.
static NSString *pt_png(NSImage *icon) {
  NSRect rect = NSMakeRect(0, 0, 32, 32);
  CGImageRef src = [icon CGImageForProposedRect:&rect context:nil hints:nil];
  if (!src) return @"";
  CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(NULL, 32, 32, 8, 128, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGColorSpaceRelease(rgb);
  if (!ctx) return @"";
  CGContextDrawImage(ctx, CGRectMake(0, 0, 32, 32), src);
  CGImageRef thumb = CGBitmapContextCreateImage(ctx);
  CGContextRelease(ctx);
  if (!thumb) return @"";
  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:thumb];
  CGImageRelease(thumb);
  NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
#if !__has_feature(objc_arc)
  [rep release];
#endif
  return png.length <= 6144 ? [png base64EncodedStringWithOptions:0] ?: @"" : @"";
}

// Only the point worker reads this cache. Art stays on the hover path, outside ScreenContext.
static NSString *pt_icon(pid_t pid, NSString *bid) {
  static NSCache *icons;
  if (!icons) { icons = [NSCache new]; icons.countLimit = 64; }
  if (!bid.length || [bid isEqual:@"unknown.app"]) return @"";
  NSString *data = [icons objectForKey:bid];
  if (!data) {
    data = pt_png([NSRunningApplication runningApplicationWithProcessIdentifier:pid].icon);
    if (data.length) [icons setObject:data forKey:bid];
  }
  return data;
}

// The UI swaps the session, the single worker alone touches its contents. An in-flight
// read keeps its old map until return and cannot populate the next selection.
static NSMutableDictionary *pt_cache;
static NSString *const pt_guard_key = @"comma.point.session";
void comma_point_drop_preview(void) {
  @synchronized (pt_guard_key) {
#if !__has_feature(objc_arc)
    [pt_cache release];
#endif
    pt_cache = nil;
  }
}
// Serialize AX writes with cleanup without waiting for another app on the UI thread.
// Keep the original AX handle. A PID can belong to a different process at teardown.
static dispatch_queue_t pt_manual_queue;
static struct { pid_t pid; AXUIElementRef app; } pt_manual[64];
static size_t pt_manual_n;
static void pt_restore_manual(void) {
  while (pt_manual_n) {
    AXUIElementRef app = pt_manual[--pt_manual_n].app;
    AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanFalse);
    CFRelease(app);
  }
}
void comma_point_end_session(void) {
  atomic_store(&pt_session_locked,-1);
  comma_point_drop_preview();
  if (pt_manual_queue) dispatch_async(pt_manual_queue, ^{ pt_restore_manual(); });
}
void comma_point_begin_session(void) {
  [CommaPointLock watch];
  comma_point_end_session();
  if (!pt_manual_queue) {
    pt_manual_queue = dispatch_queue_create("comma.point.manual-ax", DISPATCH_QUEUE_SERIAL);
    atexit_b(^{
      comma_point_drop_preview();
      dispatch_sync(pt_manual_queue, ^{ pt_restore_manual(); });
    });
  }
  atomic_store(&pt_session_locked,0);
  if (comma_point_is_screen_locked()) return;
  @synchronized (pt_guard_key) { pt_cache = [NSMutableDictionary new]; }
}
static NSMutableDictionary *pt_session(void) {
  @synchronized (pt_guard_key) {
#if __has_feature(objc_arc)
    return pt_cache;
#else
    return [[pt_cache retain] autorelease];
#endif
  }
}
static void pt_manual_ax(NSMutableDictionary *cache, pid_t pid, NSString *bid, NSString *name) {
  NSString *hay = [NSString stringWithFormat:@"%@ %@", bid ?: @"", name ?: @""]; int hit = 0;
  for (NSString *h in @[@"Chrome",@"Chromium",@"Electron",@"Arc",@"Brave",@"Edge",@"Code",@"Cursor",@"Slack",@"Discord",@"Notion",@"Linear",@"Figma"])
    if ([hay rangeOfString:h options:NSCaseInsensitiveSearch].location != NSNotFound) { hit = 1; break; }
  if (!hit) return;
  dispatch_sync(pt_manual_queue, ^{
    // A hover can reach the queue after cancellation or a new selection.
    if (cache != pt_session() || pt_manual_n == sizeof(pt_manual)/sizeof(pt_manual[0])) return;
    for (size_t i = 0; i < pt_manual_n; i++) if (pt_manual[i].pid == pid) return;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return;
    CFStringRef key = CFSTR("AXManualAccessibility");
    CFTypeRef old = NULL;
    AXError err = AXUIElementCopyAttributeValue(app,key,&old);
    if (!err && old == kCFBooleanFalse && !AXUIElementSetAttributeValue(app,key,kCFBooleanTrue)) {
      pt_manual[pt_manual_n].pid = pid;
      pt_manual[pt_manual_n++].app = app;
    } else CFRelease(app);
    if (old) CFRelease(old);
  });
}
static NSArray *pt_windows(double x, double y, BOOL all) {
  NSArray *list = pt_take(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
  NSMutableArray *rows = [NSMutableArray array];
  for (NSDictionary *w in list) {
    CGRect b;
    pid_t pid = [w[(NSString *)kCGWindowOwnerPID] intValue];
    if (pid <= 0 || pid == getpid() || [w[(NSString *)kCGWindowLayer] intValue] != 0 ||
        !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(NSString *)kCGWindowBounds], &b)) continue;
    if (!all && !CGRectContainsPoint(b,CGPointMake(x,y))) continue;
    [rows addObject:@{@"pid":@(pid), @"window_id":w[(NSString *)kCGWindowNumber] ?: @0,
      @"bounds":[NSValue valueWithRect:b], @"name":w[(NSString *)kCGWindowOwnerName] ?: @"App",
      @"title":w[(NSString *)kCGWindowName] ?: @""}];
  }
  return rows;
}
static NSDictionary *pt_top_win(NSMutableDictionary *cache, double x, double y) {
  uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  NSArray *rows = cache[@"rows"];
  if (!rows || t - [cache[@"time"] unsignedLongLongValue] >= 500000000) {
    rows = pt_windows(x,y,cache != nil);
    [cache removeAllObjects]; cache[@"rows"] = rows; cache[@"time"] = @(t);
  }
  // Only bypass the z-order scan if no earlier row covers any part of this window.
  CGPoint point = CGPointMake(x,y);
  NSDictionary *last = cache[@"win"];
  if (last && [last[@"clear"] boolValue] && CGRectContainsPoint([last[@"bounds"] rectValue],point)) return last;
  for (NSDictionary *w in rows) {
    CGRect rect = [w[@"bounds"] rectValue];
    if (!CGRectContainsPoint(rect,point)) continue;
    if (w == cache[@"row"]) return cache[@"win"];
    pid_t pid = [w[@"pid"] intValue];
    NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *bid = pt_utf8(ra.bundleIdentifier,128);
    if (pt_own(pid,bid)) continue;
    NSString *name = pt_utf8(ra.localizedName ?: w[@"name"],128);
    BOOL clear = YES;
    if (cache) for (NSDictionary *above in rows) {
      if (above == w) break;
      if (CGRectIntersectsRect(rect,[above[@"bounds"] rectValue])) { clear = NO; break; }
    }
    NSDictionary *win = @{@"clear":@(clear), @"pid":w[@"pid"], @"window_id":w[@"window_id"], @"bounds":w[@"bounds"],
      @"bundle_id":bid.length ? bid : @"unknown.app", @"app_name":name.length ? name : @"App", @"title":pt_utf8(w[@"title"],256)};
    cache[@"row"] = w; cache[@"win"] = win;
    return win;
  }
  return nil;
}
static AXUIElementRef pt_hit_under_overlay(NSMutableDictionary *cache, pid_t pid, double x, double y) {
  id app = [cache[@"pid"] intValue] == pid ? cache[@"app"] : nil;
  if (!app) {
    app = pt_take(AXUIElementCreateApplication(pid));
    if (!app) return NULL;
    cache[@"app"] = app; cache[@"pid"] = @(pid);
  }
  AXUIElementRef hit = NULL;
  AXError err = AXUIElementCopyElementAtPosition((__bridge AXUIElementRef)app,(float)x,(float)y,&hit);
  if (err && hit) CFRelease(hit);
  return err == kAXErrorSuccess ? hit : NULL;
}
// A process has one selection. Invalidate queued and running reads on Escape or a new selection.
static atomic_int pt_generation;
void comma_point_generation(int gen) { atomic_store(&pt_generation, gen); }
static int pt_current(int gen) { return gen == atomic_load(&pt_generation) && !comma_point_revoked(); }
static int pt_same_rect(CGRect a, CGRect b) {
  return a.size.width > 0 && a.size.height > 0 && fabs(a.origin.x-b.origin.x) <= 3 &&
    fabs(a.origin.y-b.origin.y) <= 3 && fabs(a.size.width-b.size.width) <= 3 && fabs(a.size.height-b.size.height) <= 3;
}
static NSMutableArray *pt_siblings(AXUIElementRef el, AXUIElementRef parent, int gen) {
  NSMutableArray *out = [NSMutableArray array];
  CFArrayRef kids = NULL;
  if (parent && pt_current(gen) && !pt_prot(parent) &&
      AXUIElementCopyAttributeValues((AXUIElementRef)parent, kAXChildrenAttribute, 0, 64, &kids) == kAXErrorSuccess && kids) {
    for (CFIndex i = 0; i < MIN(64, CFArrayGetCount(kids)) && out.count < 20 && gen == atomic_load(&pt_generation); i++) {
      AXUIElementRef ch = CFArrayGetValueAtIndex(kids, i);
      if (!ch || CFEqual(ch, el) || pt_prot(ch)) continue;
      if (!pt_current(gen)) { CFRelease(kids); return nil; }
      NSArray *text = pt_batch(ch,@[@"AXTitle",@"AXValue"]);
      NSString *str = pt_text(text[0],512);
      if (!str.length) str = pt_text(text[1],512);
      if (str.length) [out addObject:str];
    }
    CFRelease(kids);
  }
  return out;
}
static NSDictionary *pt_limited(NSDictionary *sc) {
  NSMutableArray *siblings = sc[@"siblings"];
  NSMutableDictionary *target = sc[@"target"];
  for (;;) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:sc options:0 error:NULL];
    if (!data) return nil;
    if (data.length <= 16384) return sc;
    if (siblings.count) { [siblings removeLastObject]; continue; }
    NSString *key = target[@"value"] ? @"value" : target[@"selected_text"] ? @"selected_text" : @"title";
    if (!target[key]) return nil;
    NSUInteger n = [target[key] lengthOfBytesUsingEncoding:NSUTF8StringEncoding] / 2;
    if (n) target[key] = pt_utf8(target[key], n); else [target removeObjectForKey:key];
  }
}
// Hover and click take exactly the same path to the element. A window-only hover can never expand into an AX read.
char *comma_point_read(int gen, double x, double y, int mode, int ep, unsigned int ew,
                       double bx, double by, double bw, double bh, long long *len) {
  @autoreleasepool {
    *len = 0;
    NSMutableDictionary *cache = mode ? nil : pt_session();
    if (!pt_current(gen) || (mode && comma_point_is_screen_locked())) return NULL;
    NSDictionary *fb = pt_top_win(cache,x,y);
    pid_t pid = [fb[@"pid"] intValue]; CGWindowID wid = [fb[@"window_id"] unsignedIntValue];
    if (!fb || pid <= 0 || !wid || (mode && (ep != pid || ew != wid))) return NULL;
    NSString *bid = fb[@"bundle_id"], *name = fb[@"app_name"], *title = fb[@"title"];
    CGRect win = [fb[@"bounds"] rectValue];
    if (cache && cache[@"manualWindow"] != fb) {
      pt_manual_ax(cache,pid,bid,name);
      cache[@"manualWindow"] = fb;
    }
    AXUIElementRef el = pt_hit_under_overlay(cache,pid,x,y);
    // Reuse only the already visible preview. A click never sees this cache.
    NSData *last = cache[@"last"];
    if (last && el && cache[@"source"] == fb && CFEqual(el,(__bridge CFTypeRef)cache[@"element"]) &&
        CGRectContainsPoint([cache[@"rect"] rectValue],CGPointMake(x,y))) {
      CFRelease(el);
      if (!pt_current(gen)) return NULL;
      char *copy = strdup(last.bytes);
      if (copy) *len = last.length-1;
      return copy;
    }
    [cache removeObjectForKey:@"last"];
    CGRect b = CGRectZero;
    id parent = nil;
    NSString *role = el ? pt_chain_role(el,&parent) : nil;
    BOOL protected = el && !role;
    BOOL bounded = el && pt_bounds(el, &b);
    BOOL local = bounded && role.length && ![role isEqual:@"AXWindow"] && ![role isEqual:@"AXApplication"] &&
      CGRectContainsPoint(b, CGPointMake(x,y)) && b.size.width * b.size.height < win.size.width * win.size.height * 0.8;
    CGWindowID axw = 0;
    if (local && (!_AXUIElementGetWindow || _AXUIElementGetWindow(el, &axw) != kAXErrorSuccess || axw != wid)) local = NO;
    CGRect rect = local || (protected && bounded) ? b : win;
    NSDictionary *bounds = @{@"x":@(rect.origin.x), @"y":@(rect.origin.y), @"w":@(rect.size.width), @"h":@(rect.size.height)};
    NSDictionary *result = nil;
    if (!mode && pt_current(gen) && !comma_point_is_screen_locked()) {
      NSString *summary = @"";
      if (local) {
        NSArray *text = pt_batch(el,@[@"AXTitle",@"AXDescription",@"AXValue"]);
        summary = pt_text(text[0],120);
        if (!summary.length) summary = pt_text(text[1],120);
        if (!summary.length) summary = pt_text(text[2],120);
      }
      NSMutableDictionary *hover = [@{@"pid":@(pid),@"window_id":@(wid),@"bundle_id":bid,@"app_name":name,
        @"summary":title.length ? title : name,@"window_only":@YES,@"protected":@NO,@"bounds":bounds} mutableCopy];
#if !__has_feature(objc_arc)
      [hover autorelease];
#endif
      if (protected || local) [hover addEntriesFromDictionary:@{@"protected":@(protected), @"window_only":@NO,
        @"summary":protected ? @"" : (summary.length ? summary : role), @"bounds":bounds}];
      hover[@"icon"] = pt_icon(pid, bid);
      result = hover;
    } else if (mode && !protected && local == (mode == 1) && pt_same_rect(CGRectMake(bx,by,bw,bh), rect) && pt_current(gen)) {
      NSMutableDictionary *target = [NSMutableDictionary dictionaryWithObject:bounds forKey:@"bounds"];
      NSMutableDictionary *window = [NSMutableDictionary dictionaryWithObject:title.length ? title : name forKey:@"title"];
      NSMutableArray *siblings = [NSMutableArray array];
      if (local) {
        target[@"role"] = role;
        NSArray *text = pt_batch(el,@[@"AXTitle",@"AXValue",@"AXSelectedText"]);
        target[@"title"] = pt_text(text[0],1024);
        target[@"value"] = pt_text(text[1],4096);
        target[@"selected_text"] = pt_text(text[2],2048);
        CFTypeRef wr = NULL;
        if (AXUIElementCopyAttributeValue(el, kAXWindowAttribute, &wr) == kAXErrorSuccess && wr) {
          if (pt_current(gen) && !pt_prot((AXUIElementRef)wr)) window[@"url"] = pt_str((AXUIElementRef)wr, kAXDocumentAttribute, 1024);
          CFRelease(wr);
        }
        siblings = pt_siblings(el, (__bridge AXUIElementRef)parent, gen);
      }
      if (siblings) result = pt_limited(@{@"app":@{@"bundle_id":bid, @"name":name}, @"window":window, @"target":target, @"siblings":siblings});
    }
    char *bytes = result && pt_current(gen) && (!mode || !comma_point_is_screen_locked()) ? pt_dup(result,len) : NULL;
    if (cache && bytes && local) {
      cache[@"source"] = fb; cache[@"element"] = (__bridge id)el; cache[@"rect"] = [NSValue valueWithRect:b];
      cache[@"last"] = [NSData dataWithBytes:bytes length:*len+1];
    }
    if (el) CFRelease(el);
    return bytes;
  }
}
void comma_point_free(void *p) { free(p); }
