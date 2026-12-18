/* Point-to-Ask: selection-scoped preview, fresh protected-first click, <=16KiB JSON. */
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <ctype.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *windowID) __attribute__((weak_import));

// Pure geometry & protection helpers mirroring Electron ScreenPointer/src/screen_pointer_bounds.h.
typedef struct { CGRect bounds; double alpha; int is_self; } PtWindowLayer;
static int pt_is_visible_window(CGRect b, double alpha) {
  return b.size.width > 1.0 && b.size.height > 1.0 && alpha > 0.01;
}
static int pt_pick_top_window(const PtWindowLayer *wins, size_t n, CGPoint pt) {
  for (size_t i = 0; i < n; ++i) {
    if (pt_is_visible_window(wins[i].bounds, wins[i].alpha) && CGRectContainsPoint(wins[i].bounds, pt)) {
      return wins[i].is_self ? -1 : (int)i;
    }
  }
  return -1;
}
static int pt_contains_icase(const char *hay, const char *needle) {
  if (!hay || !needle || !*needle) return 0;
  size_t nlen = strlen(needle);
  for (const char *p = hay; *p; ++p) {
    size_t i = 0;
    while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) ++i;
    if (i == nlen) return 1;
  }
  return 0;
}
static int pt_is_password_manager_bundle(const char *bid) {
  static const char *const kManagers[] = {"1password", "bitwarden", "keepass", "keychainaccess", "com.apple.passwords"};
  if (!bid || !*bid) return 0;
  for (size_t i = 0; i < sizeof(kManagers) / sizeof(kManagers[0]); ++i) {
    if (pt_contains_icase(bid, kManagers[i])) return 1;
  }
  return 0;
}
static int pt_is_enhanced_ax_allowlisted_bundle(const char *bid) {
  return bid != NULL && strcmp(bid, "com.tencent.xinWeChat") == 0;
}
static int pt_clip_region_bounds(CGRect d, CGRect winB, CGRect *out) {
  if (!isfinite(d.origin.x) || !isfinite(d.origin.y) || !isfinite(d.size.width) || !isfinite(d.size.height) ||
      d.size.width < 12.0 || d.size.height < 12.0 || winB.size.width <= 0.0 || winB.size.height <= 0.0) return 0;
  CGRect c = CGRectIntersection(d, winB);
  if (CGRectIsNull(c) || c.size.width < 12.0 || c.size.height < 12.0) return 0;
  *out = c;
  return 1;
}
static int pt_region_occluded_by(const PtWindowLayer *layers, size_t count, size_t target_idx, CGRect clipped) {
  size_t limit = target_idx < count ? target_idx : count;
  for (size_t i = 0; i < limit; ++i) {
    if (pt_is_visible_window(layers[i].bounds, layers[i].alpha)) {
      CGRect inter = CGRectIntersection(layers[i].bounds, clipped);
      if (!CGRectIsNull(inter) && inter.size.width > 0.0 && inter.size.height > 0.0) return (int)i;
    }
  }
  return -1;
}
// A window-only click crops at most 640x480 around the click, clamped inside the window.
static int pt_click_focus_bounds(CGPoint clickPt, CGRect winB, CGRect *out, double maxW, double maxH) {
  if (!out || !isfinite(clickPt.x) || !isfinite(clickPt.y) ||
      !isfinite(winB.origin.x) || !isfinite(winB.origin.y) ||
      !isfinite(winB.size.width) || !isfinite(winB.size.height) ||
      !isfinite(maxW) || !isfinite(maxH) ||
      winB.size.width < 12.0 || winB.size.height < 12.0 ||
      maxW < 12.0 || maxH < 12.0 || !CGRectContainsPoint(winB, clickPt)) {
    return 0;
  }
  const double w = fmin(maxW, winB.size.width);
  const double h = fmin(maxH, winB.size.height);
  const double x = fmin(fmax(clickPt.x - w * 0.5, winB.origin.x), winB.origin.x + winB.size.width - w);
  const double y = fmin(fmax(clickPt.y - h * 0.5, winB.origin.y), winB.origin.y + winB.size.height - h);
  *out = CGRectMake(x, y, w, h);
  return 1;
}
typedef enum { PtAxLookupFound, PtAxLookupAbsent, PtAxLookupUnknown } PtAxLookupStatus;
static int pt_is_benign_absent_ax_error(int32_t err) {
  // kAXErrorAttributeUnsupported (-25205), kAXErrorNotImplemented (-25208), kAXErrorNoValue (-25212).
  return err == -25205 || err == -25208 || err == -25212;
}
static PtAxLookupStatus pt_classify_ax_window_lookup(int hasGetWindowSymbol, int appRoleIsApplication,
                                                     int32_t windowsAttrErr, int windowsListValid, int matchedWindow) {
  if (matchedWindow) return PtAxLookupFound;
  if (!hasGetWindowSymbol || !appRoleIsApplication) return PtAxLookupUnknown;
  if ((windowsAttrErr == 0 && windowsListValid) || pt_is_benign_absent_ax_error(windowsAttrErr)) return PtAxLookupAbsent;
  return PtAxLookupUnknown;
}
// A self-drawn app exposes no AX element and no AX window: only a healthy, confirmed-empty lookup lets it through.
static int pt_can_allow_unbacked_self_drawn_region(int sawAnyElement, int sawAxError, PtAxLookupStatus winLookup,
                                                   int locked, const char *bundleId) {
  return !sawAnyElement && !sawAxError && winLookup == PtAxLookupAbsent &&
         !locked && !pt_is_password_manager_bundle(bundleId);
}
static int pt_should_retry_ax_hit_in_window(int isSelfPid, int hasLeaf, int hasAxWindow,
                                            CGWindowID leafWid, CGWindowID targetWid,
                                            int leafIsNonNormalSelf) {
  if (!isSelfPid) return 0;
  if (!hasLeaf) return 1;
  return hasAxWindow && leafWid != targetWid && leafIsNonNormalSelf;
}
typedef struct { int climbing; int has_bounds; CGRect bounds; } PtClimbState;
static int pt_clip_local_bounds(CGRect b, CGRect winB, CGPoint pt, CGRect *out) {
  if (winB.size.width <= 0.0 || winB.size.height <= 0.0 || !CGRectContainsPoint(b, pt)) return 0;
  CGRect c = CGRectIntersection(b, winB);
  if (CGRectIsNull(c) || !CGRectContainsPoint(c, pt) || c.size.width <= 1.0 || c.size.height <= 1.0) return 0;
  if (c.size.width * c.size.height >= winB.size.width * winB.size.height * 0.8) return 0;
  *out = c;
  return 1;
}
static int pt_eval_climb_step(int depth, const char *role, int bounded, CGRect rawB,
                              CGRect winB, CGPoint pt, PtClimbState *st) {
  if (!role) role = "";
  CGRect c = CGRectZero;
  int valid = bounded && pt_clip_local_bounds(rawB, winB, pt, &c);
  if (depth == 0) {
    st->has_bounds = valid;
    if (valid) {
      st->bounds = c;
      st->climbing = (strcmp(role, "AXStaticText") == 0 || strcmp(role, "AXImage") == 0 ||
                      strcmp(role, "AXLink") == 0 || c.size.height < 28.0);
    } else {
      st->climbing = !bounded;
    }
    return valid;
  }
  if (!st->climbing || !valid || strcmp(role, "AXScrollArea") == 0 ||
      strcmp(role, "AXSplitGroup") == 0 || strcmp(role, "AXWebArea") == 0) {
    st->climbing = 0;
    return 0;
  }
  double winArea = winB.size.width * winB.size.height;
  int ok = 0;
  if (strcmp(role, "AXGroup") == 0) {
    double maxW = winB.size.width * 0.7;
    if (900.0 < maxW) maxW = 900.0;
    double maxH = winB.size.height * 0.7;
    if (500.0 < maxH) maxH = 500.0;
    ok = (c.size.width <= maxW && c.size.height <= maxH);
  } else if (strcmp(role, "AXRow") == 0 || strcmp(role, "AXCell") == 0 || strcmp(role, "AXListItem") == 0) {
    ok = (c.size.height <= 400.0 && c.size.width * c.size.height < winArea * 0.6);
  }
  if (ok) {
    st->has_bounds = 1;
    st->bounds = c;
    if (depth >= 4 || strcmp(role, "AXGroup") != 0 || c.size.height >= 28.0) st->climbing = 0;
    return 1;
  }
  st->climbing = 0;
  return 0;
}
static int pt_valid_bundle_id(const char *s) {
  if (!s || !*s) return 0;
  unsigned char c0 = (unsigned char)s[0];
  if (!isalnum(c0)) return 0;
  size_t n = 0;
  for (; s[n]; ++n) {
    if (n >= 128) return 0;
    unsigned char c = (unsigned char)s[n];
    if (!isalnum(c) && c != '.' && c != '_' && c != '-') return 0;
  }
  return n > 0;
}

static int pt_is_editable_role(const char *role, const char *subrole) {
  if (!role) role = "";
  if (!subrole) subrole = "";
  return strcmp(role, "AXTextArea") == 0 || strcmp(role, "AXTextField") == 0 ||
         strcmp(role, "AXComboBox") == 0 || strcmp(role, "AXSearchField") == 0 ||
         strcmp(subrole, "AXSearchField") == 0;
}
static int pt_is_editable_target(const char *role, const char *subrole,
                                 int value_settable, int selected_text_settable,
                                 int protected_target, int window_only,
                                 const char *bundle_id) {
  if (protected_target || window_only || pt_is_password_manager_bundle(bundle_id)) return 0;
  if (!role) role = "";
  if (pt_is_editable_role(role, subrole) || strcmp(role, "AXWebArea") == 0) {
    return value_settable || selected_text_settable;
  }
  return selected_text_settable;
}
// The zero-byte type a fill-back puts on the first item it restores, so the sensor and the next snapshot know the
// clipboard write as Comma's own (kInternalClipboardRestoreType, #7581).
static const char *const PT_INTERNAL_CLIPBOARD_RESTORE_TYPE = "surf.comma.proactivity.clipboard-restore";
static int pt_is_internal_clipboard_restore_type(const char *type) {
  return type && strcmp(type, PT_INTERNAL_CLIPBOARD_RESTORE_TYPE) == 0;
}
static int pt_is_sensitive_pasteboard_type(const char *type) {
  if (!type || !*type) return 0;
  if (strcmp(type, "org.nspasteboard.ConcealedType") == 0 ||
      strcmp(type, "org.nspasteboard.TransientType") == 0 ||
      strcmp(type, "org.nspasteboard.AutoGeneratedType") == 0 ||
      strcmp(type, "com.agilebits.onepassword") == 0) {
    return 1;
  }
  return pt_contains_icase(type, "password");
}
enum { PT_MAX_CLIPBOARD_SNAPSHOT_BYTES = 8 * 1024 * 1024 };
static int pt_can_restore_clipboard(long long written_change_count, long long current_change_count) {
  return written_change_count >= 0 && current_change_count == written_change_count;
}
static int pt_focused_bounds_matches_target(CGRect focused_rect, CGRect expected_bounds) {
  if (!isfinite(focused_rect.origin.x) || !isfinite(focused_rect.origin.y) ||
      !isfinite(focused_rect.size.width) || !isfinite(focused_rect.size.height) ||
      !isfinite(expected_bounds.origin.x) || !isfinite(expected_bounds.origin.y) ||
      !isfinite(expected_bounds.size.width) || !isfinite(expected_bounds.size.height)) {
    return 0;
  }
  if (focused_rect.size.width <= 1.0 || focused_rect.size.height <= 1.0 ||
      expected_bounds.size.width <= 1.0 || expected_bounds.size.height <= 1.0) {
    return 0;
  }
  CGRect inter = CGRectIntersection(focused_rect, expected_bounds);
  return !CGRectIsNull(inter) && inter.size.width > 0.0 && inter.size.height > 0.0;
}
typedef struct {
  int readable;
  int has_char_count;
  long long char_count;
  int has_selection_range;
  long long sel_location;
  long long sel_length;
  int has_value;
  size_t value_len;
  uint64_t value_hash;
} PtEditableAxSnapshot;
static uint64_t pt_fnv1a_64(const char *s, size_t len) {
  uint64_t h = 14695981039346656037ULL;
  for (size_t i = 0; i < len; ++i) {
    h ^= (unsigned char)s[i];
    h *= 1099511628211ULL;
  }
  return h;
}
static int pt_did_paste_mutate_target(const PtEditableAxSnapshot *before,
                                      const PtEditableAxSnapshot *after) {
  if (!before || !after || !before->readable || !after->readable) return 0;
  if (before->has_char_count && after->has_char_count && before->char_count != after->char_count) {
    return 1;
  }
  if (before->has_selection_range && after->has_selection_range &&
      (before->sel_location != after->sel_location || before->sel_length != after->sel_length)) {
    return 1;
  }
  if (before->has_value && after->has_value &&
      (before->value_len != after->value_len || before->value_hash != after->value_hash)) {
    return 1;
  }
  return 0;
}
static int pt_refocused_selection_safe(int had_selection,
                                       int has_expected_range,
                                       long long expected_location,
                                       long long expected_length,
                                       int has_actual_range,
                                       long long actual_location,
                                       long long actual_length) {
  if (!has_actual_range) return 0;
  if (!had_selection) {
    return actual_length == 0;
  }
  if (!has_expected_range) return 0;
  return actual_location == expected_location && actual_length == expected_length;
}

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
static BOOL pt_is_non_normal_self_window(pid_t pid, CGWindowID wid) {
  if (pid <= 0 || wid == 0 || pid != getpid()) return NO;
  NSArray *list = pt_take(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid));
  for (NSDictionary *d in list) {
    if ([d[(NSString *)kCGWindowNumber] unsignedIntValue] != wid) continue;
    return [d[(NSString *)kCGWindowOwnerPID] intValue] == pid && [d[(NSString *)kCGWindowLayer] intValue] != 0;
  }
  return NO;
}
static NSArray *pt_batch_err(AXUIElementRef el, NSArray *keys, AXError *err_out) {
  CFArrayRef raw = NULL;
  if (!el || CFGetTypeID(el) != AXUIElementGetTypeID() || comma_point_revoked()) {
    if (err_out) *err_out = kAXErrorFailure;
    return nil;
  }
  AXError err = AXUIElementCopyMultipleAttributeValues(el, (__bridge CFArrayRef)keys, 0, &raw);
  if (err_out) *err_out = err;
  if (err != kAXErrorSuccess || !raw) {
    if (raw) CFRelease(raw);
    return nil;
  }
  NSArray *result = pt_take(raw);
  return result.count == keys.count ? result : nil;
}
static NSArray *pt_batch(AXUIElementRef el, NSArray *keys) {
  return pt_batch_err(el, keys, NULL);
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
  if (err == kAXErrorAttributeUnsupported || err == kAXErrorNoValue || err == kAXErrorNotImplemented) { *out = nil; return 1; }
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
static int pt_rect_from_pair(id posObj, id sizeObj, CGRect *r) {
  if (!posObj || !sizeObj) return 0;
  AXValueRef pv = (__bridge AXValueRef)posObj, sv = (__bridge AXValueRef)sizeObj;
  CGPoint p; CGSize s;
  if (CFGetTypeID(pv) != AXValueGetTypeID() || CFGetTypeID(sv) != AXValueGetTypeID() ||
      !AXValueGetValue(pv,kAXValueTypeCGPoint,&p) || !AXValueGetValue(sv,kAXValueTypeCGSize,&s) ||
      !isfinite(p.x) || !isfinite(p.y) || !isfinite(s.width) || !isfinite(s.height) || s.width <= 1 || s.height <= 1) return 0;
  *r = CGRectMake(p.x,p.y,s.width,s.height); return 1;
}
static int pt_bounds(AXUIElementRef el, CGRect *r) {
  NSArray *v = pt_batch(el,@[@"AXPosition",@"AXSize"]);
  if (!v) return 0;
  return pt_rect_from_pair(v[0], v[1], r);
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
  if (!icons) { icons = [NSCache new]; icons.countLimit = 128; }
  if (!bid.length || [bid isEqual:@"unknown.app"]) return @"";
  NSString *data = [icons objectForKey:bid];
  if (!data) {
    data = pt_png([NSRunningApplication runningApplicationWithProcessIdentifier:pid].icon);
    if (data.length) [icons setObject:data forKey:bid];
  }
  return data;
}

// Public OS-owned bundle icon by bundle_id (bounded cache, validated identifier).
char *comma_point_app_icon(const char *bundle_id, long long *len) {
  @autoreleasepool {
    *len = 0;
    if (!pt_valid_bundle_id(bundle_id)) return NULL;
    static NSCache *bundle_icons;
    if (!bundle_icons) { bundle_icons = [NSCache new]; bundle_icons.countLimit = 128; }
    NSString *bid = [NSString stringWithUTF8String:bundle_id];
    if (!bid.length) return NULL;
    NSString *cached = [bundle_icons objectForKey:bid];
    if (!cached) {
      NSURL *url = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bid];
      NSImage *img = url.path.length ? [[NSWorkspace sharedWorkspace] iconForFile:url.path] : nil;
      cached = img ? pt_png(img) : @"";
      [bundle_icons setObject:cached forKey:bid];
    }
    if (!cached.length) return NULL;
    NSData *d = [cached dataUsingEncoding:NSUTF8StringEncoding];
    if (!d.length) return NULL;
    char *buf = (char *)malloc(d.length + 1);
    if (!buf) return NULL;
    memcpy(buf, d.bytes, d.length);
    buf[d.length] = '\0';
    *len = (long long)d.length;
    return buf;
  }
}

// The UI swaps the session, the single worker alone touches its contents. An in-flight
// read keeps its old map until return and cannot populate the next selection.
static NSMutableDictionary *pt_cache;
static NSString *const pt_guard_key = @"comma.point.session";
static AXUIElementRef pt_fill_target = NULL;
static pid_t pt_fill_pid = 0;
static CGWindowID pt_fill_wid = 0;
static int pt_fill_had_selection = 0;
static int pt_fill_has_selection_range = 0;
static long long pt_fill_sel_location = 0;
static long long pt_fill_sel_length = 0;
static void pt_clear_fill_target(void) {
  @synchronized (pt_guard_key) {
    if (pt_fill_target) {
      CFRelease(pt_fill_target);
      pt_fill_target = NULL;
    }
    pt_fill_pid = 0;
    pt_fill_wid = 0;
    pt_fill_had_selection = 0;
    pt_fill_has_selection_range = 0;
    pt_fill_sel_location = 0;
    pt_fill_sel_length = 0;
  }
}
static void pt_save_fill_target(AXUIElementRef el, pid_t pid, CGWindowID wid,
                                int had_selection, int has_range,
                                long long sel_loc, long long sel_len) {
  @synchronized (pt_guard_key) {
    if (pt_fill_target) {
      CFRelease(pt_fill_target);
      pt_fill_target = NULL;
    }
    if (el) pt_fill_target = (AXUIElementRef)CFRetain(el);
    pt_fill_pid = pid;
    pt_fill_wid = wid;
    pt_fill_had_selection = had_selection;
    pt_fill_has_selection_range = has_range;
    pt_fill_sel_location = sel_loc;
    pt_fill_sel_length = sel_len;
  }
}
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
static struct { pid_t pid; AXUIElementRef app; CFStringRef key; } pt_manual[64];
static size_t pt_manual_n;
static struct { pid_t pid; int unsupported; int enhanced; } pt_manual_tried[64];
static size_t pt_manual_tried_n;
static void pt_restore_manual(void) {
  pt_manual_tried_n = 0;
  while (pt_manual_n) {
    --pt_manual_n;
    AXUIElementSetAttributeValue(pt_manual[pt_manual_n].app, pt_manual[pt_manual_n].key, kCFBooleanFalse);
    CFRelease(pt_manual[pt_manual_n].app);
  }
}
void comma_point_end_session(void) {
  atomic_store(&pt_session_locked,-1);
  comma_point_drop_preview();
  pt_clear_fill_target();
  if (pt_manual_queue) dispatch_async(pt_manual_queue, ^{ pt_restore_manual(); });
}
int comma_point_request_permissions(void) {
  if (!AXIsProcessTrusted()) {
    const void *keys[] = { kAXTrustedCheckOptionPrompt };
    const void *vals[] = { kCFBooleanTrue };
    CFDictionaryRef opts = CFDictionaryCreate(
      kCFAllocatorDefault, keys, vals, 1,
      &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    AXIsProcessTrustedWithOptions(opts);
    if (opts) CFRelease(opts);
    return 1;
  }
  if (!CGPreflightScreenCaptureAccess()) {
    if (!CGRequestScreenCaptureAccess()) return 2;
  }
  return 0;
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
static void pt_manual_ax(NSMutableDictionary *cache, pid_t pid, NSString *bid, BOOL enhanced) {
  if (enhanced && !pt_is_enhanced_ax_allowlisted_bundle(bid.UTF8String)) return;
  for (NSString *p in @[@"1password",@"bitwarden",@"keepass",@"keychainaccess",@"com.apple.Passwords"])
    if (bid && [bid rangeOfString:p options:NSCaseInsensitiveSearch].location != NSNotFound) return;
  dispatch_sync(pt_manual_queue, ^{
    // A hover can reach the queue after cancellation or a new selection.
    if (cache != pt_session() || pt_manual_n == sizeof(pt_manual)/sizeof(pt_manual[0])) return;
    size_t idx = pt_manual_tried_n;
    for (size_t i = 0; i < pt_manual_tried_n; i++) if (pt_manual_tried[i].pid == pid) { idx = i; break; }
    if (!enhanced) {
      if (idx < pt_manual_tried_n || pt_manual_tried_n == sizeof(pt_manual_tried)/sizeof(pt_manual_tried[0])) return;
      pt_manual_tried[pt_manual_tried_n++] = (typeof(pt_manual_tried[0])){pid, 0, 0};
    } else {
      if (idx == pt_manual_tried_n || !pt_manual_tried[idx].unsupported || pt_manual_tried[idx].enhanced) return;
      pt_manual_tried[idx].enhanced = 1;
    }
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return;
    AXUIElementSetMessagingTimeout(app, 0.25f);
    CFStringRef key = enhanced ? CFSTR("AXEnhancedUserInterface") : CFSTR("AXManualAccessibility");
    CFTypeRef old = NULL;
    AXError err = AXUIElementCopyAttributeValue(app,key,&old);
    if (err && !enhanced) pt_manual_tried[idx].unsupported = 1;
    if (!err && old == kCFBooleanFalse && !AXUIElementSetAttributeValue(app,key,kCFBooleanTrue)) {
      pt_manual[pt_manual_n++] = (typeof(pt_manual[0])){pid, app, key};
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
    NSNumber *alpha = w[(NSString *)kCGWindowAlpha];
    if (pid <= 0 || [w[(NSString *)kCGWindowLayer] intValue] != 0 ||
        !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(NSString *)kCGWindowBounds], &b) ||
        b.size.width <= 1 || b.size.height <= 1 || (alpha && [alpha doubleValue] <= 0.01)) continue;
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
    AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)app, 0.25f);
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
static int pt_is_attr_settable(AXUIElementRef el, CFStringRef attr) {
  if (!el || comma_point_revoked()) return 0;
  Boolean settable = false;
  return AXUIElementIsAttributeSettable(el, attr, &settable) == kAXErrorSuccess && settable ? 1 : 0;
}
static int pt_check_element_editable(AXUIElementRef el, const char *role, const char *subrole,
                                     int prot, int win_only, const char *bid) {
  if (!el || prot || win_only || comma_point_revoked() || pt_is_password_manager_bundle(bid)) return 0;
  int val_set = pt_is_attr_settable(el, kAXValueAttribute);
  int sel_set = pt_is_attr_settable(el, kAXSelectedTextAttribute);
  return pt_is_editable_target(role, subrole, val_set, sel_set, prot, win_only, bid);
}
static BOOL pt_climb_element_ex(AXUIElementRef leaf, CGRect win, CGPoint pt,
                                BOOL detect_editable, const char *bundle_id,
                                id *out_block, id *out_parent, NSString **out_role,
                                id *out_editable, PtClimbState *st) {
  st->climbing = 1; st->has_bounds = 0; st->bounds = CGRectZero;
  *out_block = (__bridge id)leaf; *out_parent = nil; *out_role = nil;
  if (out_editable) *out_editable = nil;
  id curObj = (__bridge id)leaf;
  BOOL hitWindow = NO;
  for (int depth = 0; depth < 128 && curObj; ++depth) {
    AXUIElementRef cur = (__bridge AXUIElementRef)curObj;
    NSArray *v = pt_guard(cur, YES);
    id next = nil;
    if (!v || !pt_optional(cur, kAXParentAttribute, v[3], &next)) {
      if (depth == 0) {
        CGRect nb = CGRectZero;
        if (pt_bounds(cur, &nb)) { st->has_bounds = 1; st->bounds = nb; }
      }
      return NO;
    }
    NSString *name = pt_utf8(v[0], 128);
    if ([name isEqualToString:@"AXApplication"]) return YES;
    if ([name isEqualToString:@"AXWindow"]) hitWindow = YES;
    if (detect_editable && !hitWindow && out_editable && !*out_editable) {
      id subObj = nil;
      NSString *sub = (pt_optional(cur, kAXSubroleAttribute, v[1], &subObj) && subObj) ? pt_text(subObj, 128) : @"";
      const char *nameStr = name.UTF8String ?: "";
      const char *subStr = sub.UTF8String ?: "";
      if (depth == 0 || pt_is_editable_role(nameStr, subStr) || [name isEqualToString:@"AXWebArea"]) {
        if (pt_check_element_editable(cur, nameStr, subStr, 0, 0, bundle_id)) {
          *out_editable = curObj;
        }
      }
    }
    if (st->climbing) {
      CGRect nb = CGRectZero;
      int bounded = pt_bounds(cur, &nb);
      if (pt_eval_climb_step(depth, name.UTF8String ?: "", bounded, nb, win, pt, st)) {
        *out_role = name;
        *out_block = curObj;
        *out_parent = next;
      }
    }
    if (!next) return YES;
    curObj = next;
  }
  return NO;
}
typedef CGImageRef (*PtCGWindowListCreateImageFn)(CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption);
static NSArray *pt_children_list(AXUIElementRef el) {
  if (!el || comma_point_revoked()) return nil;
  CFTypeRef v = NULL;
  AXError err = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &v);
  if (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported || err == kAXErrorNotImplemented) return @[];
  if (err != kAXErrorSuccess || !v) { if (v) CFRelease(v); return nil; }
  id kids = pt_take(v);
  return [kids isKindOfClass:[NSArray class]] ? (NSArray *)kids : nil;
}
static int pt_is_scrollable_role(NSString *role) {
  return role && ([role isEqualToString:@"AXScrollArea"] || [role isEqualToString:@"AXTable"] ||
                  [role isEqualToString:@"AXOutline"] || [role isEqualToString:@"AXList"] ||
                  [role isEqualToString:@"AXBrowser"] || [role isEqualToString:@"AXGrid"] ||
                  [role isEqualToString:@"AXWebArea"]);
}
static int pt_is_atomic_leaf_role(NSString *role) {
  return role && ([role isEqualToString:@"AXStaticText"] || [role isEqualToString:@"AXImage"] ||
                  [role isEqualToString:@"AXHeading"] || [role isEqualToString:@"AXCheckBox"] ||
                  [role isEqualToString:@"AXRadioButton"] || [role isEqualToString:@"AXSlider"] ||
                  [role isEqualToString:@"AXProgressIndicator"] || [role isEqualToString:@"AXValueIndicator"] ||
                  [role isEqualToString:@"AXIncrementor"] || [role isEqualToString:@"AXSplitter"] ||
                  [role isEqualToString:@"AXColorWell"] || [role isEqualToString:@"AXBusyIndicator"] ||
                  [role isEqualToString:@"AXRelevanceIndicator"] || [role isEqualToString:@"AXLevelIndicator"]);
}
static int pt_window_bounds_match(CGRect a, CGRect b) {
  return isfinite(a.origin.x) && isfinite(a.origin.y) && isfinite(a.size.width) && isfinite(a.size.height) &&
         isfinite(b.origin.x) && isfinite(b.origin.y) && isfinite(b.size.width) && isfinite(b.size.height) &&
         a.size.width > 1.0 && a.size.height > 1.0 &&
         fabs(a.origin.x - b.origin.x) <= 4.0 && fabs(a.origin.y - b.origin.y) <= 4.0 &&
         fabs(a.size.width - b.size.width) <= 4.0 && fabs(a.size.height - b.size.height) <= 4.0;
}
static int pt_compute_pixel_crop_rect(CGRect winFrame, CGRect regionBounds,
                                      size_t imgW, size_t imgH, CGRect *out) {
  if (!out || imgW == 0 || imgH == 0 ||
      !isfinite(winFrame.origin.x) || !isfinite(winFrame.origin.y) ||
      !isfinite(winFrame.size.width) || !isfinite(winFrame.size.height) ||
      winFrame.size.width <= 0.0 || winFrame.size.height <= 0.0) {
    return 0;
  }
  CGRect local = CGRectIntersection(
      CGRectMake(regionBounds.origin.x - winFrame.origin.x,
                 regionBounds.origin.y - winFrame.origin.y,
                 regionBounds.size.width, regionBounds.size.height),
      CGRectMake(0.0, 0.0, winFrame.size.width, winFrame.size.height));
  if (CGRectIsNull(local) || local.size.width < 1.0 || local.size.height < 1.0) return 0;
  double sx = (double)imgW / winFrame.size.width;
  double sy = (double)imgH / winFrame.size.height;
  double x0 = floor(local.origin.x * sx); if (x0 < 0.0) x0 = 0.0; if (x0 > (double)imgW) x0 = (double)imgW;
  double y0 = floor(local.origin.y * sy); if (y0 < 0.0) y0 = 0.0; if (y0 > (double)imgH) y0 = (double)imgH;
  double x1 = ceil((local.origin.x + local.size.width) * sx); if (x1 < 0.0) x1 = 0.0; if (x1 > (double)imgW) x1 = (double)imgW;
  double y1 = ceil((local.origin.y + local.size.height) * sy); if (y1 < 0.0) y1 = 0.0; if (y1 > (double)imgH) y1 = (double)imgH;
  if (x1 - x0 < 1.0 || y1 - y0 < 1.0) return 0;
  *out = CGRectMake(x0, y0, x1 - x0, y1 - y0);
  return 1;
}
static int pt_compute_half_size(size_t imgW, size_t imgH, size_t *outW, size_t *outH) {
  if (!outW || !outH || (imgW <= 1 && imgH <= 1)) return 0;
  size_t nw = imgW / 2; if (nw < 1) nw = 1;
  size_t nh = imgH / 2; if (nh < 1) nh = 1;
  *outW = nw; *outH = nh;
  return (nw < imgW || nh < imgH) ? 1 : 0;
}
static BOOL pt_verify_safe_subtree(AXUIElementRef root, CGRect clip, int gen, BOOL *out_prot, const char **out_reason) {
  if (!root || !pt_current(gen) || comma_point_is_screen_locked()) {
    if (out_prot) *out_prot = YES;
    if (out_reason) *out_reason = comma_point_is_screen_locked() ? "locked" : "ax_window_missing";
    return NO;
  }
  NSArray *geom = @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, @"AXProtectedContent", (id)kAXPositionAttribute, (id)kAXSizeAttribute];
  uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 1500000000ULL;
  NSMutableSet *visUnsupported = [NSMutableSet set];
  NSMutableArray *stack = [NSMutableArray arrayWithObject:(__bridge id)root];
  size_t visited = 0;
  while (stack.count > 0) {
    if (!pt_current(gen) || comma_point_is_screen_locked()) {
      if (out_prot) *out_prot = YES;
      if (out_reason) *out_reason = "locked";
      return NO;
    }
    if (++visited > 16384 || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline) {
      if (out_reason) *out_reason = "subtree_budget";
      return NO;
    }
    id curObj = stack.lastObject;
    [stack removeLastObject];
    AXUIElementRef cur = (__bridge AXUIElementRef)curObj;
    if (!cur || CFGetTypeID(cur) != AXUIElementGetTypeID()) continue;
    AXError readErr = kAXErrorSuccess;
    NSArray *a = pt_batch_err(cur, geom, &readErr);
    if (!a) {
      if (visited > 1 && readErr == kAXErrorInvalidUIElement) continue;
      if (out_prot) *out_prot = YES;
      if (out_reason) *out_reason = "ax_protected";
      return NO;
    }
    // Prune disjoint subtrees BEFORE Protected check (mirrors screen_pointer.mm VerifySafeSubtree).
    CGRect nb = CGRectZero;
    if (pt_rect_from_pair(a[3], a[4], &nb)) {
      CGRect inter = CGRectIntersection(nb, clip);
      if (CGRectIsNull(inter) || inter.size.width <= 0.0 || inter.size.height <= 0.0) continue;
    }
    id sub = nil, flag = nil;
    if (CFGetTypeID((__bridge CFTypeRef)a[0]) != CFStringGetTypeID() || pt_secret(a[0]) ||
        !pt_optional(cur, kAXSubroleAttribute, a[1], &sub) ||
        (sub && (CFGetTypeID((__bridge CFTypeRef)sub) != CFStringGetTypeID() || pt_secret(sub))) ||
        !pt_optional(cur, CFSTR("AXProtectedContent"), a[2], &flag) ||
        (flag && flag != (__bridge id)kCFBooleanFalse)) {
      if (out_prot) *out_prot = YES;
      if (out_reason) *out_reason = "ax_protected";
      return NO;
    }
    NSString *role = pt_text(a[0], 128);
    if (pt_is_atomic_leaf_role(role)) continue;
    id kids = nil;
    if (pt_is_scrollable_role(role) && ![visUnsupported containsObject:role]) {
      CFTypeRef cv = NULL;
      AXError ce = AXUIElementCopyAttributeValue(cur, kAXVisibleChildrenAttribute, &cv);
      if (ce == kAXErrorSuccess && cv) kids = pt_take(cv);
      else {
        if (cv) CFRelease(cv);
        if (ce == kAXErrorAttributeUnsupported || ce == kAXErrorNotImplemented) [visUnsupported addObject:role];
      }
      if (![kids isKindOfClass:[NSArray class]]) kids = nil;
    }
    if (!kids) kids = pt_children_list(cur);
    if (!kids) {
      if (out_prot) *out_prot = YES;
      if (out_reason) *out_reason = "ax_protected";
      return NO;
    }
    for (id k in (NSArray *)kids) [stack addObject:k];
  }
  return YES;
}
static BOOL pt_point_region_occluded(CGWindowID target_wid, CGRect rect) {
  NSArray *rows = pt_windows(0, 0, YES);
  size_t count = rows.count;
  if (count == 0) return YES;
  PtWindowLayer *layers = (PtWindowLayer *)calloc(count, sizeof(PtWindowLayer));
  if (!layers) return YES;
  size_t target_idx = count;
  for (size_t i = 0; i < count; ++i) {
    NSDictionary *w = rows[i];
    layers[i].bounds = [w[@"bounds"] rectValue];
    layers[i].alpha = 1.0;
    layers[i].is_self = 0;
    if (target_idx == count && [w[@"window_id"] unsignedIntValue] == target_wid) {
      target_idx = i;
    }
  }
  BOOL occluded = (target_idx == count) || (pt_region_occluded_by(layers, count, target_idx, rect) >= 0);
  free(layers);
  return occluded;
}
_Static_assert(kAXErrorSuccess == 0, "kAXErrorSuccess");
_Static_assert(kAXErrorAttributeUnsupported == -25205, "kAXErrorAttributeUnsupported");
_Static_assert(kAXErrorNotImplemented == -25208, "kAXErrorNotImplemented");
_Static_assert(kAXErrorNoValue == -25212, "kAXErrorNoValue");
// The AX window backing wid. *out_win is borrowed from the current autorelease pool.
static PtAxLookupStatus pt_find_ax_window(AXUIElementRef app, CGWindowID wid, CGRect winBounds, id *out_win, BOOL *ax_disabled) {
  if (out_win) *out_win = nil;
  *ax_disabled = NO;
  if (!app || comma_point_is_screen_locked()) return PtAxLookupUnknown;
  CFTypeRef rawRole = NULL;
  AXError roleErr = AXUIElementCopyAttributeValue(app, kAXRoleAttribute, &rawRole);
  id roleObj = rawRole ? pt_take(rawRole) : nil;
  if (roleErr == kAXErrorAPIDisabled) { *ax_disabled = YES; return PtAxLookupUnknown; }
  int appRoleIsApplication = roleErr == kAXErrorSuccess && [pt_text(roleObj, 128) isEqualToString:@"AXApplication"];
  CFTypeRef ws = NULL;
  AXError err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &ws);
  id list = ws ? pt_take(ws) : nil;
  if (err == kAXErrorAPIDisabled) { *ax_disabled = YES; return PtAxLookupUnknown; }
  int windowsListValid = 0;
  if (err == kAXErrorSuccess && [list isKindOfClass:[NSArray class]]) {
    windowsListValid = 1;
    for (id w in (NSArray *)list) {
      CGWindowID axw = 0;
      CGRect wb = CGRectZero;
      if (_AXUIElementGetWindow && _AXUIElementGetWindow((__bridge AXUIElementRef)w, &axw) == kAXErrorSuccess) {
        if (axw == wid) { if (out_win) *out_win = w; return PtAxLookupFound; }
      } else {
        windowsListValid = 0;
        if (pt_bounds((__bridge AXUIElementRef)w, &wb) && pt_window_bounds_match(wb, winBounds)) {
          if (out_win) *out_win = w;
          return PtAxLookupFound;
        }
      }
    }
  }
  return pt_classify_ax_window_lookup(_AXUIElementGetWindow != NULL, appRoleIsApplication, (int32_t)err, windowsListValid, 0);
}
static AXUIElementRef pt_hit_ax_window(AXUIElementRef app, CGWindowID wid, CGRect winBounds, CGPoint pt, int gen) {
  if (!app || wid == 0 || !pt_current(gen) || comma_point_is_screen_locked()) return NULL;
  id axWin = nil;
  BOOL axDisabled = NO;
  if (pt_find_ax_window(app, wid, winBounds, &axWin, &axDisabled) != PtAxLookupFound || !axWin || axDisabled) {
    return NULL;
  }
  NSArray *geom = @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, @"AXProtectedContent", (id)kAXPositionAttribute, (id)kAXSizeAttribute];
  uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 80000000ULL;
  NSMutableSet *visUnsupported = [NSMutableSet set];
  NSMutableArray *stack = [NSMutableArray arrayWithObject:axWin];
  NSMutableArray *depths = [NSMutableArray arrayWithObject:@0];
  id best = nil;
  int bestDepth = -1;
  double bestArea = HUGE_VAL;
  size_t visited = 0;
  while (stack.count > 0) {
    if (!pt_current(gen) || comma_point_is_screen_locked()) return NULL;
    if (++visited > 1024 || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline) break;
    id curObj = stack.lastObject;
#if !__has_feature(objc_arc)
    [[curObj retain] autorelease];
#endif
    int depth = [depths.lastObject intValue];
    [stack removeLastObject];
    [depths removeLastObject];
    AXUIElementRef cur = (__bridge AXUIElementRef)curObj;
    if (!cur || CFGetTypeID(cur) != AXUIElementGetTypeID()) continue;
    NSArray *a = pt_batch(cur, geom);
    if (!a) continue;
    CGRect nb = CGRectZero;
    BOOL hasRect = pt_rect_from_pair(a[3], a[4], &nb) ? YES : NO;
    id sub = nil, flag = nil;
    BOOL isProt = (CFGetTypeID((__bridge CFTypeRef)a[0]) != CFStringGetTypeID() || pt_secret(a[0]) ||
                   !pt_optional(cur, kAXSubroleAttribute, a[1], &sub) ||
                   (sub && (CFGetTypeID((__bridge CFTypeRef)sub) != CFStringGetTypeID() || pt_secret(sub))) ||
                   !pt_optional(cur, CFSTR("AXProtectedContent"), a[2], &flag) ||
                   (flag && flag != (__bridge id)kCFBooleanFalse));
    if (isProt) {
      if (!hasRect || CGRectContainsPoint(nb, pt)) return (AXUIElementRef)CFRetain(cur);
      continue;
    }
    if (hasRect && !CGRectContainsPoint(CGRectInset(nb, -1.0, -1.0), pt)) continue;
    if (depth > 0 && hasRect && CGRectContainsPoint(nb, pt)) {
      double area = nb.size.width * nb.size.height;
      if (depth > bestDepth || (depth == bestDepth && area < bestArea)) {
        best = curObj;
        bestDepth = depth;
        bestArea = area;
      }
    }
    if (depth >= 64) continue;
    NSString *role = pt_text(a[0], 128);
    if (pt_is_atomic_leaf_role(role)) continue;
    id kids = nil;
    if (pt_is_scrollable_role(role) && ![visUnsupported containsObject:role]) {
      CFTypeRef cv = NULL;
      AXError ce = AXUIElementCopyAttributeValue(cur, kAXVisibleChildrenAttribute, &cv);
      if (ce == kAXErrorSuccess && cv) kids = pt_take(cv);
      else {
        if (cv) CFRelease(cv);
        if (ce == kAXErrorAttributeUnsupported || ce == kAXErrorNotImplemented) [visUnsupported addObject:role];
      }
      if (![kids isKindOfClass:[NSArray class]]) kids = nil;
    }
    if (!kids) kids = pt_children_list(cur);
    if (!kids) continue;
    NSArray *arr = (NSArray *)kids;
    NSNumber *nextDepth = @(depth + 1);
    for (NSInteger i = (NSInteger)arr.count - 1; i >= 0; --i) {
      [stack addObject:arr[(NSUInteger)i]];
      [depths addObject:nextDepth];
    }
  }
  return best ? (AXUIElementRef)CFRetain((__bridge AXUIElementRef)best) : NULL;
}
// Five probes (center and inset corners) must climb safely to the app; then the window subtree inside rect is verified.
static BOOL pt_verify_safe_window_region(AXUIElementRef app, pid_t pid, CGWindowID wid, CGRect winBounds, NSString *bid,
                                         CGRect rect, int gen, BOOL *prot_out, const char **reason_out) {
  double ix = rect.size.width * 0.25; if (4.0 < ix) ix = 4.0;
  double iy = rect.size.height * 0.25; if (4.0 < iy) iy = 4.0;
  CGPoint pts[5] = {
    {CGRectGetMidX(rect), CGRectGetMidY(rect)},
    {CGRectGetMinX(rect) + ix, CGRectGetMinY(rect) + iy},
    {CGRectGetMaxX(rect) - ix, CGRectGetMinY(rect) + iy},
    {CGRectGetMinX(rect) + ix, CGRectGetMaxY(rect) - iy},
    {CGRectGetMaxX(rect) - ix, CGRectGetMaxY(rect) - iy},
  };
  id axWin = nil;
  BOOL sawAnyElement = NO, sawAxError = NO;
  for (int pi = 0; pi < 5; ++pi) {
    AXUIElementRef raw = NULL;
    AXError e = AXUIElementCopyElementAtPosition(app, (float)pts[pi].x, (float)pts[pi].y, &raw);
    id leaf = raw ? pt_take(raw) : nil;
    if (e == kAXErrorAPIDisabled) { *prot_out = YES; if (reason_out) *reason_out = "ax_protected"; return NO; }
    if (e != kAXErrorSuccess || !leaf) {
      if (e == kAXErrorSuccess || !pt_is_benign_absent_ax_error((int32_t)e)) sawAxError = YES;
      continue;
    }
    sawAnyElement = YES;
    CGWindowID axw = 0;
    if (_AXUIElementGetWindow && _AXUIElementGetWindow((__bridge AXUIElementRef)leaf, &axw) == kAXErrorSuccess && axw != wid) {
      if (pt_is_non_normal_self_window(pid, axw)) continue;
      if (reason_out) *reason_out = "occluded";
      return NO;
    }
    id curObj = leaf;
    BOOL safe = NO;
    for (int depth = 0; depth < 128 && curObj; ++depth) {
      AXUIElementRef cur = (__bridge AXUIElementRef)curObj;
      NSArray *v = pt_guard(cur, YES);
      id next = nil;
      if (!v || !pt_optional(cur, kAXParentAttribute, v[3], &next)) {
        *prot_out = YES; if (reason_out) *reason_out = "ax_protected"; return NO;
      }
      NSString *role = pt_utf8(v[0], 128);
      if ([role isEqualToString:@"AXWindow"] && !axWin) {
        CGWindowID wId = 0;
        if (!_AXUIElementGetWindow || (_AXUIElementGetWindow(cur, &wId) == kAXErrorSuccess && wId == wid)) axWin = curObj;
      }
      if ([role isEqualToString:@"AXApplication"] || ([role isEqualToString:@"AXWindow"] && !next)) { safe = YES; break; }
      curObj = next;
    }
    if (!safe || !pt_current(gen) || comma_point_is_screen_locked()) {
      *prot_out = YES;
      if (reason_out) *reason_out = comma_point_is_screen_locked() ? "locked" : "ax_protected";
      return NO;
    }
  }
  if (!axWin) {
    BOOL axDisabled = NO;
    PtAxLookupStatus status = pt_find_ax_window(app, wid, winBounds, &axWin, &axDisabled);
    if (axDisabled) { *prot_out = YES; if (reason_out) *reason_out = "ax_protected"; return NO; }
    if (status != PtAxLookupFound || !axWin) {
      if (pt_can_allow_unbacked_self_drawn_region(sawAnyElement, sawAxError, status, comma_point_is_screen_locked(),
                                                  bid.UTF8String ?: "")) return YES;
      if (reason_out) *reason_out = comma_point_is_screen_locked() ? "locked" : "ax_window_missing";
      return NO;
    }
  }
  return pt_verify_safe_subtree((__bridge AXUIElementRef)axWin, rect, gen, prot_out, reason_out);
}
// Selected text of the focused element in the expected window, after its path to the app is proven safe.
static NSString *pt_read_focused_selection_if_safe(pid_t pid, CGWindowID expectedWid, const char *bid, BOOL *prot_out) {
  *prot_out = NO;
  if (comma_point_is_screen_locked() || pt_is_password_manager_bundle(bid)) return @"";
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  if (!app) return @"";
  AXUIElementSetMessagingTimeout(app, 0.25f);
  CFTypeRef rawFocused = NULL;
  AXError err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute, &rawFocused);
  CFRelease(app);
  id focused = rawFocused ? pt_take(rawFocused) : nil;
  if (err != kAXErrorSuccess || !focused || CFGetTypeID((__bridge CFTypeRef)focused) != AXUIElementGetTypeID()) return @"";
  CGWindowID axw = 0;
  if (!_AXUIElementGetWindow ||
      _AXUIElementGetWindow((__bridge AXUIElementRef)focused, &axw) != kAXErrorSuccess ||
      axw != expectedWid) return @"";
  id curObj = focused;
  BOOL safe = NO;
  for (int depth = 0; depth < 128 && curObj; ++depth) {
    AXUIElementRef cur = (__bridge AXUIElementRef)curObj;
    NSArray *v = pt_guard(cur, YES);
    id next = nil;
    if (!v || !pt_optional(cur, kAXParentAttribute, v[3], &next)) { *prot_out = YES; return @""; }
    NSString *role = pt_utf8(v[0], 128);
    if ([role isEqualToString:@"AXApplication"] || ([role isEqualToString:@"AXWindow"] && !next)) { safe = YES; break; }
    curObj = next;
  }
  if (!safe || comma_point_is_screen_locked()) { *prot_out = YES; return @""; }
  NSArray *selRead = pt_batch((__bridge AXUIElementRef)focused, @[(id)kAXSelectedTextAttribute]);
  return selRead ? pt_text(selRead[0], 2048) : @"";
}
// Weak-linked ScreenCaptureKit fallback (loaded via dlopen, zero extra link flags).
@protocol PtSCWindow <NSObject>
- (CGWindowID)windowID;
- (CGRect)frame;
@end
@protocol PtSCShareableContent <NSObject>
- (NSArray *)windows;
@end
@protocol PtSCShareableContentClass <NSObject>
+ (void)getShareableContentExcludingDesktopWindows:(BOOL)excludeDesktopWindows
                               onScreenWindowsOnly:(BOOL)onScreenWindowsOnly
                                 completionHandler:(void (^)(id content, NSError *error))completionHandler;
@end
@protocol PtSCContentFilter <NSObject>
- (instancetype)initWithDesktopIndependentWindow:(id)window;
@end
@protocol PtSCStreamConfiguration <NSObject>
- (void)setSourceRect:(CGRect)rect;
- (void)setWidth:(size_t)width;
- (void)setHeight:(size_t)height;
- (void)setShowsCursor:(BOOL)showsCursor;
@end
@protocol PtSCScreenshotManagerClass <NSObject>
+ (void)captureImageWithFilter:(id)contentFilter
                 configuration:(id)config
             completionHandler:(void (^)(CGImageRef sampleBuffer, NSError *error))completionHandler;
@end

@interface PtSckState : NSObject {
  dispatch_semaphore_t _sem;
}
@property (nonatomic, assign) BOOL done;
@property (nonatomic, retain) id win;
@property (nonatomic, assign) CGImageRef img;
- (dispatch_semaphore_t)sem;
@end
@implementation PtSckState
- (instancetype)init {
  self = [super init];
  if (self) _sem = dispatch_semaphore_create(0);
  return self;
}
- (dispatch_semaphore_t)sem { return _sem; }
- (void)dealloc {
#if !__has_feature(objc_arc)
  [_win release];
  if (_sem) dispatch_release(_sem);
#endif
  if (_img) CGImageRelease(_img);
#if !__has_feature(objc_arc)
  [super dealloc];
#endif
}
@end

static CGImageRef pt_sck_capture_once(Class scShotCls, id filter, id cfg) {
  PtSckState *is = [PtSckState new];
#if !__has_feature(objc_arc)
  [is autorelease];
#endif
  if (![is sem]) return NULL;
  [(id<PtSCScreenshotManagerClass>)scShotCls
    captureImageWithFilter:filter
             configuration:cfg
         completionHandler:^(CGImageRef img, NSError *err) {
    @synchronized (is) {
      if (is.done) return;
      if (!err && img) is.img = CGImageRetain(img);
    }
    dispatch_semaphore_signal([is sem]);
  }];
  BOOL capTimedOut = dispatch_semaphore_wait([is sem], dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC))) != 0;
  CGImageRef captured = NULL;
  @synchronized (is) {
    is.done = YES;
    captured = is.img;
    is.img = NULL;
  }
  if (capTimedOut || comma_point_is_screen_locked()) {
    if (captured) CGImageRelease(captured);
    return NULL;
  }
  return captured;
}

static CGImageRef pt_capture_with_sck(CGWindowID wid, CGRect b) {
  if (@available(macOS 14.0, *)) {
    static dispatch_once_t sck_once;
    dispatch_once(&sck_once, ^{
      dlopen("/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit", RTLD_LAZY);
    });
    Class scContentCls = NSClassFromString(@"SCShareableContent");
    Class scFilterCls = NSClassFromString(@"SCContentFilter");
    Class scCfgCls = NSClassFromString(@"SCStreamConfiguration");
    Class scShotCls = NSClassFromString(@"SCScreenshotManager");
    if (!scContentCls || !scFilterCls || !scCfgCls || !scShotCls) return NULL;

    PtSckState *ws = [PtSckState new];
#if !__has_feature(objc_arc)
    [ws autorelease];
#endif
    if (![ws sem]) return NULL;
    [(id<PtSCShareableContentClass>)scContentCls
      getShareableContentExcludingDesktopWindows:YES
                             onScreenWindowsOnly:YES
                               completionHandler:^(id content, NSError *err) {
      @synchronized (ws) {
        if (ws.done) return;
        if (!err && content) {
          for (id<PtSCWindow> w in [(id<PtSCShareableContent>)content windows]) {
            if ([w windowID] == wid) { ws.win = w; break; }
          }
        }
      }
      dispatch_semaphore_signal([ws sem]);
    }];
    BOOL timedOut = dispatch_semaphore_wait([ws sem], dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC))) != 0;
    id<PtSCWindow> target = nil;
    @synchronized (ws) {
      ws.done = YES;
      target = ws.win;
#if !__has_feature(objc_arc)
      [[target retain] autorelease];
#endif
      ws.win = nil;
    }
    if (timedOut || !target || comma_point_is_screen_locked()) return NULL;
    CGRect wf = [target frame];
    CGRect local = CGRectIntersection(CGRectMake(b.origin.x - wf.origin.x, b.origin.y - wf.origin.y, b.size.width, b.size.height),
                                      CGRectMake(0, 0, wf.size.width, wf.size.height));
    if (CGRectIsNull(local) || local.size.width < 1.0 || local.size.height < 1.0) return NULL;
    double scale = 1.0;
    CGDirectDisplayID did = 0; uint32_t dc = 0;
    if (CGGetDisplaysWithRect(b, 1, &did, &dc) == kCGErrorSuccess && dc > 0) {
      CGDisplayModeRef mode = CGDisplayCopyDisplayMode(did);
      if (mode) {
        size_t pw = CGDisplayModeGetPixelWidth(mode), lw = CGDisplayModeGetWidth(mode);
        if (lw > 0 && pw > 0) {
          double s = (double)pw / (double)lw;
          if (s < 1.0) s = 1.0;
          if (s > 2.0) s = 2.0;
          scale = s;
        }
        CGDisplayModeRelease(mode);
      }
    }
    id filter = [(id<PtSCContentFilter>)[scFilterCls alloc] initWithDesktopIndependentWindow:target];
    id<PtSCStreamConfiguration> cfg = [scCfgCls new];
#if !__has_feature(objc_arc)
    [filter autorelease];
    [cfg autorelease];
#endif
    [cfg setSourceRect:local];
    long long pw = llround(local.size.width * scale);
    long long ph = llround(local.size.height * scale);
    [cfg setWidth:(size_t)(pw > 1 ? pw : 1)];
    [cfg setHeight:(size_t)(ph > 1 ? ph : 1)];
    [cfg setShowsCursor:NO];
    CGImageRef cropped = pt_sck_capture_once(scShotCls, filter, cfg);
    if (cropped) return cropped;
    if (comma_point_is_screen_locked()) return NULL;
    // Fallback: macOS 15+ initWithDesktopIndependentWindow + sourceRect may return nil; capture full window and crop.
    id<PtSCStreamConfiguration> fullCfg = [scCfgCls new];
#if !__has_feature(objc_arc)
    [fullCfg autorelease];
#endif
    long long fw = llround(wf.size.width * scale);
    long long fh = llround(wf.size.height * scale);
    [fullCfg setWidth:(size_t)(fw > 1 ? fw : 1)];
    [fullCfg setHeight:(size_t)(fh > 1 ? fh : 1)];
    [fullCfg setShowsCursor:NO];
    CGImageRef fullImg = pt_sck_capture_once(scShotCls, filter, fullCfg);
    if (!fullImg) return NULL;
    CGRect pxCrop = CGRectZero;
    CGImageRef subImg = pt_compute_pixel_crop_rect(wf, b, CGImageGetWidth(fullImg), CGImageGetHeight(fullImg), &pxCrop)
        ? CGImageCreateWithImageInRect(fullImg, pxCrop) : NULL;
    CGImageRelease(fullImg);
    return subImg;
  }
  return NULL;
}

static CGImageRef pt_downsample_image(CGImageRef src, size_t w, size_t h) {
  CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGColorSpaceRelease(rgb);
  if (!ctx) return NULL;
  CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
  CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, (double)w, (double)h), src);
  CGImageRef out = CGBitmapContextCreateImage(ctx);
  CGContextRelease(ctx);
  return out;
}
static NSData *pt_encode_png_data(CGImageRef img) {
  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
  NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
#if !__has_feature(objc_arc)
  [rep release];
#endif
  return png;
}
static NSString *pt_crop_png(CGWindowID wid, CGRect b, const char **out_reason) {
  if (!wid) { if (out_reason) *out_reason = "crop_failed"; return @""; }
  if (!CGPreflightScreenCaptureAccess()) { if (out_reason) *out_reason = "no_screen_recording"; return @""; }
  static PtCGWindowListCreateImageFn fn;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ fn = (PtCGWindowListCreateImageFn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage"); });
  CGImageRef img = fn ? fn(b, kCGWindowListOptionIncludingWindow, wid, kCGWindowImageBoundsIgnoreFraming) : NULL;
  if (!img) img = pt_capture_with_sck(wid, b);
  if (!img || comma_point_is_screen_locked()) {
    if (img) CGImageRelease(img);
    if (out_reason) *out_reason = comma_point_is_screen_locked() ? "locked" : "crop_failed";
    return @"";
  }
  const size_t kMaxPngBytes = 4 * 1024 * 1024;
  NSData *png = pt_encode_png_data(img);
  for (int attempt = 0; png.length > kMaxPngBytes && attempt < 3 && !comma_point_is_screen_locked(); ++attempt) {
    size_t nw = 0, nh = 0;
    if (!pt_compute_half_size(CGImageGetWidth(img), CGImageGetHeight(img), &nw, &nh)) break;
    CGImageRef scaled = pt_downsample_image(img, nw, nh);
    if (!scaled) break;
    CGImageRelease(img);
    img = scaled;
    png = pt_encode_png_data(img);
  }
  CGImageRelease(img);
  if (comma_point_is_screen_locked() || !png.length || png.length > kMaxPngBytes) {
    if (out_reason) *out_reason = comma_point_is_screen_locked() ? "locked" : "crop_failed";
    return @"";
  }
  return [png base64EncodedStringWithOptions:0] ?: @"";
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
      pt_manual_ax(cache,pid,bid,NO);
      cache[@"manualWindow"] = fb;
    }
    AXUIElementRef el = pt_hit_under_overlay(cache,pid,x,y);
    if (pid == getpid()) {
      CGWindowID leafWid = 0;
      int hasAxWin = el && _AXUIElementGetWindow && _AXUIElementGetWindow(el, &leafWid) == kAXErrorSuccess;
      int nonNormalSelf = hasAxWin && leafWid != wid && pt_is_non_normal_self_window(pid, leafWid);
      if (pt_should_retry_ax_hit_in_window(1, el != NULL, hasAxWin, leafWid, wid, nonNormalSelf)) {
        AXUIElementRef appRef = [cache[@"pid"] intValue] == pid ? (__bridge AXUIElementRef)cache[@"app"] : NULL;
        AXUIElementRef tempApp = NULL;
        if (!appRef) {
          tempApp = AXUIElementCreateApplication(pid);
          if (tempApp) AXUIElementSetMessagingTimeout(tempApp, 0.25f);
          appRef = tempApp;
        }
        AXUIElementRef direct = appRef ? pt_hit_ax_window(appRef, wid, win, CGPointMake(x, y), gen) : NULL;
        if (tempApp) CFRelease(tempApp);
        if (direct) {
          if (el) CFRelease(el);
          el = direct;
        } else if (nonNormalSelf && el) {
          CFRelease(el);
          el = NULL;
        }
      }
    }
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
    PtClimbState climb = {1, 0, CGRectZero};
    id block = nil, parent = nil, editableObj = nil;
    NSString *role = nil;
    BOOL safe = el ? pt_climb_element_ex(el, win, CGPointMake(x, y), mode != 0, bid.UTF8String ?: "", &block, &parent, &role, &editableObj, &climb) : YES;
    BOOL protected = el && (!safe || comma_point_revoked());
    BOOL owned = YES;
    if (el && !protected) {
      CGWindowID axw = 0;
      if (_AXUIElementGetWindow && (_AXUIElementGetWindow(el, &axw) != kAXErrorSuccess || axw != wid)) owned = NO;
    }
    BOOL local = el && !protected && owned && climb.has_bounds && role.length &&
      ![role isEqualToString:@"AXWindow"] && ![role isEqualToString:@"AXApplication"];
    CGRect rect = (local || (protected && climb.has_bounds)) ? climb.bounds : win;
    NSDictionary *bounds = @{@"x":@(rect.origin.x), @"y":@(rect.origin.y), @"w":@(rect.size.width), @"h":@(rect.size.height)};
    NSDictionary *result = nil;
    AXUIElementRef blockEl = block ? (__bridge AXUIElementRef)block : el;
    if (!mode && pt_current(gen) && !comma_point_is_screen_locked()) {
      if (cache && !protected && !local) pt_manual_ax(cache, pid, bid, YES);
      NSString *summary = @"";
      if (local && blockEl) {
        NSArray *text = pt_batch(blockEl,@[@"AXTitle",@"AXDescription",@"AXValue"]);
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
      BOOL editable = local && editableObj != nil && !protected && !pt_is_password_manager_bundle(bid.UTF8String ?: "");
      BOOL hasSelection = NO;
      if (local && blockEl) {
        target[@"role"] = role;
        NSArray *text = pt_batch(blockEl,@[@"AXTitle",@"AXValue",@"AXSelectedText"]);
        target[@"title"] = pt_text(text[0],1024);
        target[@"value"] = pt_text(text[1],4096);
        NSString *sel = blockEl == el ? pt_text(text[2],2048) : pt_str(el, kAXSelectedTextAttribute, 2048);
        if (!sel.length && editableObj && (__bridge AXUIElementRef)editableObj != el) {
          sel = pt_str((__bridge AXUIElementRef)editableObj, kAXSelectedTextAttribute, 2048);
        }
        target[@"selected_text"] = sel;
        hasSelection = editable && sel.length > 0;
        if (editable && editableObj) {
          AXUIElementRef edRef = (__bridge AXUIElementRef)editableObj;
          int hasRange = 0;
          long long selLoc = 0, selLen = 0;
          NSArray *rangeRead = pt_batch(edRef, @[(id)kAXSelectedTextRangeAttribute]);
          if (rangeRead && rangeRead.count == 1) {
            AXValueRef rv = (__bridge AXValueRef)rangeRead[0];
            CFRange range = CFRangeMake(0, 0);
            if (rv && CFGetTypeID(rv) == AXValueGetTypeID() &&
                AXValueGetValue(rv, kAXValueTypeCFRange, &range)) {
              hasRange = 1;
              selLoc = (long long)range.location;
              selLen = (long long)range.length;
            }
          }
          pt_save_fill_target(edRef, pid, wid, hasSelection ? 1 : 0, hasRange, selLoc, selLen);
        } else {
          pt_clear_fill_target();
        }
        CFTypeRef wr = NULL;
        if (AXUIElementCopyAttributeValue(blockEl, kAXWindowAttribute, &wr) == kAXErrorSuccess && wr) {
          if (pt_current(gen) && !pt_prot((AXUIElementRef)wr)) window[@"url"] = pt_str((AXUIElementRef)wr, kAXDocumentAttribute, 1024);
          CFRelease(wr);
        }
        siblings = pt_siblings(blockEl, (__bridge AXUIElementRef)parent, gen);
      } else {
        pt_clear_fill_target();
        // Window-only click (self-drawn apps): the focused element's selection, read only after a safe climb.
        if (!pt_is_password_manager_bundle(bid.UTF8String ?: "") && !comma_point_is_screen_locked()) {
          BOOL focusedProt = NO;
          NSString *sel = pt_read_focused_selection_if_safe(pid, wid, bid.UTF8String ?: "", &focusedProt);
          if (focusedProt) siblings = nil;
          else if (sel.length) target[@"selected_text"] = sel;
        }
      }
      if (siblings) result = pt_limited(@{@"app":@{@"bundle_id":bid, @"name":name}, @"window":window, @"target":target, @"siblings":siblings});
      if (result) {
        NSMutableDictionary *withMeta = [result mutableCopy];
#if !__has_feature(objc_arc)
        [withMeta autorelease];
#endif
        withMeta[@"editable"] = @(editable);
        withMeta[@"has_selection"] = @(hasSelection);
        if (local && blockEl && !comma_point_is_screen_locked() &&
            !pt_is_password_manager_bundle(bid.UTF8String ?: "") &&
            !pt_point_region_occluded(wid, rect)) {
          BOOL subtreeProt = NO;
          if (pt_verify_safe_subtree(blockEl, rect, gen, &subtreeProt, NULL) &&
              pt_current(gen) && !comma_point_is_screen_locked()) {
            NSString *png = pt_crop_png(wid, rect, NULL);
            if (png.length > 0) {
              withMeta[@"screenshot_png_base64"] = png;
            }
          }
        } else if (!local && !comma_point_is_screen_locked() && !pt_is_password_manager_bundle(bid.UTF8String ?: "")) {
          // Window-only click: a focus crop around the click, only over an exposed, AX-safe region of the window.
          CGRect cropRect = CGRectZero;
          if (pt_click_focus_bounds(CGPointMake(x, y), rect, &cropRect, 640.0, 480.0) &&
              !pt_point_region_occluded(wid, cropRect) && AXIsProcessTrusted()) {
            AXUIElementRef app = AXUIElementCreateApplication(pid);
            if (app) {
              AXUIElementSetMessagingTimeout(app, 0.25f);
              BOOL subtreeProt = NO;
              BOOL safeRegion = pt_verify_safe_window_region(app, pid, wid, rect, bid, cropRect, gen, &subtreeProt, NULL);
              CFRelease(app);
              if (safeRegion && !subtreeProt && pt_current(gen) && !comma_point_is_screen_locked()) {
                NSString *png = pt_crop_png(wid, cropRect, NULL);
                if (png.length > 0) withMeta[@"screenshot_png_base64"] = png;
              }
            }
          }
        }
        result = withMeta;
      }
    }
    char *bytes = result && pt_current(gen) && (!mode || !comma_point_is_screen_locked()) ? pt_dup(result,len) : NULL;
    if (cache && bytes && local) {
      cache[@"source"] = fb; cache[@"element"] = (__bridge id)el; cache[@"rect"] = [NSValue valueWithRect:climb.bounds];
      cache[@"last"] = [NSData dataWithBytes:bytes length:*len+1];
    }
    if (el) CFRelease(el);
    return bytes;
  }
}

// Drag-to-select region snapshot: mirrors Electron ScreenPointer snapshotRegionAsync (fail-closed).
static char *pt_region_abort(BOOL prot, const char *reason, long long *len) {
  if (reason && *reason) {
    return pt_dup(@{@"aborted":@YES, @"protected":@(prot), @"abortReason":[NSString stringWithUTF8String:reason]}, len);
  }
  return pt_dup(@{@"aborted":@YES, @"protected":@(prot)}, len);
}
char *comma_point_read_region(int gen, unsigned int expected, double rx, double ry, double rw, double rh, long long *len) {
  @autoreleasepool {
    *len = 0;
    pt_clear_fill_target();
    if (comma_point_is_screen_locked()) return pt_region_abort(NO, "locked", len);
    if (!pt_current(gen)) return NULL;
    if (!AXIsProcessTrusted()) return pt_region_abort(YES, "no_accessibility", len);
    NSArray *rows = pt_windows(0, 0, YES);
    size_t count = rows.count;
    if (count == 0) return pt_region_abort(NO, "no_window", len);
    PtWindowLayer *layers = (PtWindowLayer *)calloc(count, sizeof(PtWindowLayer));
    NSMutableArray *bids = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray *names = [NSMutableArray arrayWithCapacity:count];
    if (!layers) return NULL;
    for (size_t i = 0; i < count; ++i) {
      NSDictionary *w = rows[i];
      pid_t pid = [w[@"pid"] intValue];
      NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
      NSString *bid = pt_utf8(ra.bundleIdentifier, 128);
      NSString *nm = pt_utf8(ra.localizedName ?: w[@"name"], 128);
      layers[i].bounds = [w[@"bounds"] rectValue];
      layers[i].alpha = 1.0;
      layers[i].is_self = 0;
      [bids addObject:bid.length ? bid : @"unknown.app"];
      [names addObject:nm.length ? nm : @"App"];
    }
    CGRect drag = CGRectMake(rx, ry, rw, rh);
    CGRect clipped = CGRectZero;
    int idx = pt_pick_top_window(layers, count, CGPointMake(CGRectGetMidX(drag), CGRectGetMidY(drag)));
    if (idx < 0) { free(layers); return pt_region_abort(NO, "no_window", len); }
    NSDictionary *win = rows[(NSUInteger)idx];
    pid_t pid = [win[@"pid"] intValue];
    CGWindowID wid = [win[@"window_id"] unsignedIntValue];
    if (expected && wid != expected) { free(layers); return pt_region_abort(NO, "target_changed", len); }
    NSString *bid = bids[(NSUInteger)idx];
    NSString *name = names[(NSUInteger)idx];
    NSString *title = pt_utf8(win[@"title"], 256);
    if (pt_is_password_manager_bundle(bid.UTF8String ?: "")) {
      free(layers);
      return pt_region_abort(YES, "password_manager", len);
    }
    if (!pt_clip_region_bounds(drag, layers[idx].bounds, &clipped)) {
      free(layers);
      return pt_region_abort(NO, "bounds_invalid", len);
    }
    int occ = pt_region_occluded_by(layers, count, (size_t)idx, clipped);
    if (occ >= 0) {
      BOOL occProt = !layers[occ].is_self && pt_is_password_manager_bundle([bids[(NSUInteger)occ] UTF8String] ?: "");
      free(layers);
      return pt_region_abort(occProt, occProt ? "password_manager" : "occluded", len);
    }
    CGRect winBounds = layers[idx].bounds;
    free(layers);
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return pt_region_abort(YES, "ax_window_missing", len);
    AXUIElementSetMessagingTimeout(app, 0.25f);
    NSMutableDictionary *sess = pt_session();
    if (sess) {
      pt_manual_ax(sess, pid, bid, NO);
      pt_manual_ax(sess, pid, bid, YES);
    }
    BOOL regionProt = NO;
    const char *abortReason = NULL;
    BOOL regionOk = pt_verify_safe_window_region(app, pid, wid, winBounds, bid, clipped, gen, &regionProt, &abortReason);
    CFRelease(app);
    if (!regionOk || !pt_current(gen) || comma_point_is_screen_locked()) {
      const char *finalReason = comma_point_is_screen_locked() ? "locked" : (abortReason ?: "ax_protected");
      return pt_region_abort(regionProt, finalReason, len);
    }
    const char *cropReason = NULL;
    NSString *png = pt_crop_png(wid, clipped, &cropReason);
    if (!png.length || !pt_current(gen) || comma_point_is_screen_locked()) {
      const char *finalReason = comma_point_is_screen_locked() ? "locked" : (cropReason ?: "crop_failed");
      return pt_region_abort(NO, finalReason, len);
    }
    NSDictionary *bounds = @{@"x":@(clipped.origin.x), @"y":@(clipped.origin.y), @"w":@(clipped.size.width), @"h":@(clipped.size.height)};
    NSDictionary *sc = @{
      @"app": @{@"bundle_id": bid, @"name": name},
      @"window": @{@"title": title.length ? title : name},
      @"target": @{@"role": @"AXRegion", @"bounds": bounds},
      @"siblings": @[],
    };
    return pt_dup(@{
      @"aborted": @NO,
      @"protected": @NO,
      @"window_id": @(wid),
      @"screen_context": sc,
      @"screenshot_png_base64": png,
      @"icon": pt_icon(pid, bid),
    }, len);
  }
}

// Safe fill-back: mirrors Electron ScreenPointer DoFillBack invariants 1:1.
static BOOL pt_window_visible_for_pid(pid_t pid, CGWindowID wid) {
  NSArray *list = pt_take(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid));
  for (NSDictionary *d in list) {
    if ([d[(NSString *)kCGWindowNumber] unsignedIntValue] != wid) continue;
    if ([d[(NSString *)kCGWindowOwnerPID] intValue] != pid) return NO;
    if ([d[(NSString *)kCGWindowLayer] intValue] != 0) return NO;
    NSNumber *onscreen = d[(NSString *)kCGWindowIsOnscreen];
    if (onscreen && ![onscreen boolValue]) return NO;
    CGRect b = CGRectZero;
    if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(NSString *)kCGWindowBounds], &b)) return NO;
    NSNumber *alpha = d[(NSString *)kCGWindowAlpha];
    double a = alpha ? [alpha doubleValue] : 1.0;
    return pt_is_visible_window(b, a) ? YES : NO;
  }
  return NO;
}
static BOOL pt_focused_window_matches(AXUIElementRef appAx, CGWindowID expectedWid) {
  if (!appAx || !_AXUIElementGetWindow) return NO;
  CFStringRef attrs[2] = {kAXFocusedWindowAttribute, kAXMainWindowAttribute};
  for (int i = 0; i < 2; ++i) {
    CFTypeRef rawWin = NULL;
    if (AXUIElementCopyAttributeValue(appAx, attrs[i], &rawWin) == kAXErrorSuccess && rawWin) {
      id winObj = pt_take(rawWin);
      CGWindowID axw = 0;
      if (CFGetTypeID((__bridge CFTypeRef)winObj) == AXUIElementGetTypeID() &&
          _AXUIElementGetWindow((__bridge AXUIElementRef)winObj, &axw) == kAXErrorSuccess) {
        return axw == expectedWid;
      }
    }
  }
  return NO;
}
static PtEditableAxSnapshot pt_capture_editable_ax_snapshot(AXUIElementRef el) {
  PtEditableAxSnapshot snap;
  memset(&snap, 0, sizeof(snap));
  if (!el || comma_point_revoked()) return snap;
  NSArray *a = pt_batch(el, @[(id)kAXNumberOfCharactersAttribute, (id)kAXSelectedTextRangeAttribute, (id)kAXValueAttribute]);
  if (!a || a.count != 3) return snap;
  if ([a[0] isKindOfClass:[NSNumber class]]) {
    snap.has_char_count = 1;
    snap.char_count = [(NSNumber *)a[0] longLongValue];
  }
  AXValueRef rangeVal = (__bridge AXValueRef)a[1];
  CFRange range = CFRangeMake(0, 0);
  if (rangeVal && CFGetTypeID(rangeVal) == AXValueGetTypeID() &&
      AXValueGetValue(rangeVal, kAXValueTypeCFRange, &range)) {
    snap.has_selection_range = 1;
    snap.sel_location = (long long)range.location;
    snap.sel_length = (long long)range.length;
  }
  if (a[2] && CFGetTypeID((__bridge CFTypeRef)a[2]) == CFStringGetTypeID()) {
    NSString *val = (NSString *)a[2];
    NSData *utf8 = [val dataUsingEncoding:NSUTF8StringEncoding];
    snap.has_value = 1;
    snap.value_len = utf8 ? utf8.length : 0;
    snap.value_hash = pt_fnv1a_64(utf8 ? (const char *)utf8.bytes : "", snap.value_len);
  }
  snap.readable = (snap.has_char_count || snap.has_selection_range || snap.has_value) ? 1 : 0;
  return snap;
}
static BOOL pt_verify_focused_element_editable(AXUIElementRef appAx, CGWindowID expectedWid,
                                               CGRect expectedBounds, const char *bid,
                                               const char **errorOut, AXUIElementRef *editableOut) {
  if (editableOut) *editableOut = NULL;
  CFTypeRef rawFocused = NULL;
  AXError err = AXUIElementCopyAttributeValue(appAx, kAXFocusedUIElementAttribute, &rawFocused);
  id focused = rawFocused ? pt_take(rawFocused) : nil;
  if (err != kAXErrorSuccess || !focused || CFGetTypeID((__bridge CFTypeRef)focused) != AXUIElementGetTypeID()) {
    if (errorOut) *errorOut = "target_not_editable";
    return NO;
  }
  AXUIElementRef focusedRef = (__bridge AXUIElementRef)focused;
  CGWindowID axw = 0;
  if (!_AXUIElementGetWindow ||
      _AXUIElementGetWindow(focusedRef, &axw) != kAXErrorSuccess ||
      axw != expectedWid) {
    if (errorOut) *errorOut = "window_changed";
    return NO;
  }
  id curObj = focused, editableObj = nil;
  BOOL safe = NO, hitWindow = NO;
  for (int depth = 0; depth < 128 && curObj; ++depth) {
    AXUIElementRef cur = (__bridge AXUIElementRef)curObj;
    NSArray *v = pt_guard(cur, YES);
    id next = nil;
    if (!v || !pt_optional(cur, kAXParentAttribute, v[3], &next)) {
      if (errorOut) *errorOut = "protected_target";
      return NO;
    }
    NSString *name = pt_utf8(v[0], 128);
    if ([name isEqualToString:@"AXApplication"]) { safe = YES; break; }
    if ([name isEqualToString:@"AXWindow"]) hitWindow = YES;
    if (!hitWindow && !editableObj) {
      id subObj = nil;
      NSString *sub = (pt_optional(cur, kAXSubroleAttribute, v[1], &subObj) && subObj) ? pt_text(subObj, 128) : @"";
      const char *nameStr = name.UTF8String ?: "";
      const char *subStr = sub.UTF8String ?: "";
      if (depth == 0 || pt_is_editable_role(nameStr, subStr) || [name isEqualToString:@"AXWebArea"]) {
        if (pt_check_element_editable(cur, nameStr, subStr, 0, 0, bid)) editableObj = curObj;
      }
    }
    if ([name isEqualToString:@"AXWindow"] && !next) { safe = YES; break; }
    curObj = next;
  }
  if (!safe || comma_point_revoked()) {
    if (errorOut) *errorOut = comma_point_is_screen_locked() ? "locked" : "protected_target";
    return NO;
  }
  if (!editableObj) {
    if (errorOut) *errorOut = "target_not_editable";
    return NO;
  }
  AXUIElementRef edRef = (__bridge AXUIElementRef)editableObj;
  CGRect focusedRect = CGRectZero, editableRect = CGRectZero;
  BOOL boundsMatch =
      (pt_bounds(focusedRef, &focusedRect) && pt_focused_bounds_matches_target(focusedRect, expectedBounds)) ||
      (edRef != focusedRef && pt_bounds(edRef, &editableRect) && pt_focused_bounds_matches_target(editableRect, expectedBounds));
  if (!boundsMatch) {
    if (errorOut) *errorOut = "target_not_editable";
    return NO;
  }
  if (editableOut) *editableOut = (AXUIElementRef)CFRetain(edRef);
  return YES;
}
static BOOL pt_try_focus_picked_target(AXUIElementRef appAx, pid_t pid, CGWindowID expectedWid, CGRect expectedBounds) {
  AXUIElementRef candidate = NULL;
  @synchronized (pt_guard_key) {
    if (pt_fill_pid == pid && pt_fill_wid == expectedWid && pt_fill_target) {
      candidate = (AXUIElementRef)CFRetain(pt_fill_target);
    }
  }
  if (!candidate && expectedBounds.size.width > 1.0 && expectedBounds.size.height > 1.0) {
    AXUIElementRef raw = NULL;
    if (AXUIElementCopyElementAtPosition(appAx, (float)CGRectGetMidX(expectedBounds), (float)CGRectGetMidY(expectedBounds), &raw) == kAXErrorSuccess && raw) {
      candidate = raw;
    }
  }
  if (!candidate) return NO;
  BOOL ok = YES;
  if (_AXUIElementGetWindow) {
    CGWindowID axw = 0;
    if (_AXUIElementGetWindow(candidate, &axw) != kAXErrorSuccess || axw != expectedWid) ok = NO;
  }
  if (ok && pt_prot(candidate)) ok = NO;
  if (ok) {
    ok = AXUIElementSetAttributeValue(candidate, kAXFocusedAttribute, kCFBooleanTrue) == kAXErrorSuccess;
  }
  CFRelease(candidate);
  return ok;
}
static void pt_restore_pasteboard_items(NSPasteboard *pb, NSArray<NSDictionary<NSString *, NSData *> *> *saved) {
  NSMutableArray<NSPasteboardItem *> *restored = [NSMutableArray arrayWithCapacity:saved.count];
  for (NSDictionary<NSString *, NSData *> *entries in saved) {
    NSPasteboardItem *item = [NSPasteboardItem new];
#if !__has_feature(objc_arc)
    [item autorelease];
#endif
    for (NSString *type in entries) {
      [item setData:entries[type] forType:type];
    }
    [restored addObject:item];
  }
  [pb clearContents];
  if (restored.count > 0) {
    NSString *marker = [NSString stringWithUTF8String:PT_INTERNAL_CLIPBOARD_RESTORE_TYPE];
    if (marker) [restored[0] setData:[NSData data] forType:marker];
    [pb writeObjects:restored];
  }
}
static char *pt_fill_json(BOOL ok, BOOL restored, const char *err, long long *len) {
  if (ok) {
    return pt_dup(@{@"ok": @YES, @"clipboard_restored": @(restored)}, len);
  }
  return pt_dup(@{
    @"ok": @NO,
    @"clipboard_restored": @(restored),
    @"error": [NSString stringWithUTF8String:(err && *err) ? err : "paste_failed"],
  }, len);
}
char *comma_point_fill_back(int gen, int pid_in, unsigned int wid_in,
                            double bx, double by, double bw, double bh,
                            const char *text, long long text_len, long long *len) {
  @autoreleasepool {
    *len = 0;
    if (comma_point_is_screen_locked()) return pt_fill_json(NO, NO, "locked", len);
    if (!pt_current(gen)) return pt_fill_json(NO, NO, "window_changed", len);
    if (!AXIsProcessTrusted()) return pt_fill_json(NO, NO, "no_accessibility", len);
    pid_t pid = (pid_t)pid_in;
    CGWindowID wid = (CGWindowID)wid_in;
    CGRect expectedBounds = CGRectMake(bx, by, bw, bh);
    if (pid <= 0 || wid == 0 || !text || text_len <= 0 || text_len > 512 * 1024) {
      return pt_fill_json(NO, NO, "target_not_editable", len);
    }
    NSRunningApplication *runningApp = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!runningApp || runningApp.isTerminated) return pt_fill_json(NO, NO, "app_not_found", len);
    NSString *bidStr = pt_utf8(runningApp.bundleIdentifier, 128);
    const char *bid = bidStr.UTF8String ?: "";
    if (pt_is_password_manager_bundle(bid)) {
      return pt_fill_json(NO, NO, "protected_target", len);
    }
    if (!pt_window_visible_for_pid(pid, wid)) return pt_fill_json(NO, NO, "window_changed", len);

    // Snapshot clipboard before touching focus or pasteboard (fail closed on sensitive/oversized content).
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSInteger initialCount = pb.changeCount;
    NSArray<NSPasteboardItem *> *items = pb.pasteboardItems ?: @[];
    for (NSPasteboardItem *item in items) {
      for (NSPasteboardType type in item.types) {
        const char *t = type.UTF8String ?: "";
        if (pt_is_internal_clipboard_restore_type(t)) continue;
        if (pt_is_sensitive_pasteboard_type(t)) {
          return pt_fill_json(NO, NO, "clipboard_sensitive", len);
        }
      }
    }
    NSMutableArray<NSDictionary<NSString *, NSData *> *> *saved = [NSMutableArray arrayWithCapacity:items.count];
    size_t totalBytes = 0;
    for (NSPasteboardItem *item in items) {
      NSMutableDictionary<NSString *, NSData *> *entries = [NSMutableDictionary dictionary];
      for (NSPasteboardType type in item.types) {
        if (pt_is_internal_clipboard_restore_type(type.UTF8String ?: "")) continue;
        NSData *data = [item dataForType:type];
        if (!data) continue;
        totalBytes += data.length;
        if (totalBytes > (size_t)PT_MAX_CLIPBOARD_SNAPSHOT_BYTES) {
          return pt_fill_json(NO, NO, "clipboard_too_large", len);
        }
        NSData *copied = [NSData dataWithData:data];
        entries[[NSString stringWithString:type]] = copied;
      }
      if (entries.count > 0) [saved addObject:entries];
    }
    if (pb.changeCount != initialCount) return pt_fill_json(NO, NO, "clipboard_changed", len);

    // Activate the original target app and wait up to 400 ms for it to become frontmost.
    if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
      [runningApp activateWithOptions:NSApplicationActivateIgnoringOtherApps];
#pragma clang diagnostic pop
      for (int i = 0; i < 20; ++i) {
        if (comma_point_is_screen_locked()) return pt_fill_json(NO, NO, "locked", len);
        if (!pt_current(gen)) return pt_fill_json(NO, NO, "window_changed", len);
        if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == pid) break;
        usleep(20000);
      }
    }
    if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid) {
      return pt_fill_json(NO, NO, "app_not_frontmost", len);
    }
    if (pid == getpid()) {
      BOOL (^activateSelf)(void) = ^BOOL {
        for (NSWindow *w in [NSApp windows]) {
          if ([w windowNumber] == (NSInteger)wid && [w isVisible] && ![w isMiniaturized] &&
              [w isOnActiveSpace] && [w level] == NSNormalWindowLevel) {
            [w makeKeyAndOrderFront:nil];
            break;
          }
        }
        NSWindow *kw = [NSApp keyWindow];
        return kw != nil && [kw windowNumber] == (NSInteger)wid;
      };
      BOOL keyOk = NO;
      if ([NSThread isMainThread]) {
        keyOk = activateSelf();
      } else {
        __block _Atomic BOOL timedOut = NO;
        __block _Atomic BOOL okOut = NO;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
#if !__has_feature(objc_arc)
        dispatch_retain(sem);
#endif
        dispatch_async(dispatch_get_main_queue(), ^{
          if (!atomic_load(&timedOut)) {
            atomic_store(&okOut, activateSelf());
          }
          dispatch_semaphore_signal(sem);
#if !__has_feature(objc_arc)
          dispatch_release(sem);
#endif
        });
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC)) != 0) {
          atomic_store(&timedOut, YES);
        } else {
          keyOk = atomic_load(&okOut);
        }
#if !__has_feature(objc_arc)
        dispatch_release(sem);
#endif
      }
      if (!keyOk) return pt_fill_json(NO, NO, "window_changed", len);
    }

    AXUIElementRef appAx = AXUIElementCreateApplication(pid);
    if (!appAx) return pt_fill_json(NO, NO, "app_not_found", len);
    AXUIElementSetMessagingTimeout(appAx, 0.25f);
    if (!pt_focused_window_matches(appAx, wid)) {
      CFRelease(appAx);
      return pt_fill_json(NO, NO, "window_changed", len);
    }
    const char *focusErr = "target_not_editable";
    AXUIElementRef verifiedEditable = NULL;
    BOOL refocused = NO;
    BOOL editableOk = pt_verify_focused_element_editable(appAx, wid, expectedBounds, bid, &focusErr, &verifiedEditable);
    if (!editableOk && focusErr && strcmp(focusErr, "target_not_editable") == 0 &&
        pt_try_focus_picked_target(appAx, pid, wid, expectedBounds)) {
      refocused = YES;
      for (int i = 0; i < 6; ++i) {
        usleep(20000);
        if (comma_point_is_screen_locked()) { CFRelease(appAx); return pt_fill_json(NO, NO, "locked", len); }
        editableOk = pt_verify_focused_element_editable(appAx, wid, expectedBounds, bid, &focusErr, &verifiedEditable);
        if (editableOk) break;
      }
    }
    if (!editableOk || !verifiedEditable) {
      if (verifiedEditable) CFRelease(verifiedEditable);
      CFRelease(appAx);
      return pt_fill_json(NO, NO, focusErr ?: "target_not_editable", len);
    }

    // Capture lightweight AX snapshot before paste to verify refocus selection safety and confirm mutation after Cmd+V.
    PtEditableAxSnapshot beforeSnap = pt_capture_editable_ax_snapshot(verifiedEditable);
    if (!beforeSnap.readable) {
      CFRelease(verifiedEditable);
      CFRelease(appAx);
      return pt_fill_json(NO, NO, "target_not_editable", len);
    }
    if (refocused) {
      int hasSaved = 0, hadSel = 0, hasRange = 0;
      long long selLoc = 0, selLen = 0;
      @synchronized (pt_guard_key) {
        hasSaved = (pt_fill_pid == pid && pt_fill_wid == wid) ? 1 : 0;
        hadSel = pt_fill_had_selection;
        hasRange = pt_fill_has_selection_range;
        selLoc = pt_fill_sel_location;
        selLen = pt_fill_sel_length;
      }
      if (!hasSaved || !pt_refocused_selection_safe(hadSel, hasRange, selLoc, selLen,
                                                    beforeSnap.has_selection_range,
                                                    beforeSnap.sel_location,
                                                    beforeSnap.sel_length)) {
        CFRelease(verifiedEditable);
        CFRelease(appAx);
        return pt_fill_json(NO, NO, "target_not_editable", len);
      }
    }

    // Last check before writing clipboard.
    if (comma_point_is_screen_locked()) {
      CFRelease(verifiedEditable); CFRelease(appAx);
      return pt_fill_json(NO, NO, "locked", len);
    }
    if (pb.changeCount != initialCount) {
      CFRelease(verifiedEditable); CFRelease(appAx);
      return pt_fill_json(NO, NO, "clipboard_changed", len);
    }
    if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid) {
      CFRelease(verifiedEditable); CFRelease(appAx);
      return pt_fill_json(NO, NO, "app_not_frontmost", len);
    }

    NSInteger cleared = [pb clearContents];
    if (cleared != initialCount + 1) {
      CFRelease(verifiedEditable); CFRelease(appAx);
      return pt_fill_json(NO, NO, "clipboard_changed", len);
    }
    NSString *nsText = [[NSString alloc] initWithBytes:text length:(NSUInteger)text_len encoding:NSUTF8StringEncoding];
#if !__has_feature(objc_arc)
    if (nsText) [nsText autorelease];
#endif
    BOOL wrote = NO;
    if (nsText != nil) {
      NSPasteboardItem *tempItem = [NSPasteboardItem new];
#if !__has_feature(objc_arc)
      [tempItem autorelease];
#endif
      [tempItem setString:nsText forType:NSPasteboardTypeString];
      [tempItem setData:[NSData data] forType:@"org.nspasteboard.TransientType"];
      [tempItem setData:[NSData data] forType:@"org.nspasteboard.AutoGeneratedType"];
      wrote = [pb writeObjects:@[tempItem]];
    }
    if (!wrote) {
      if (pt_can_restore_clipboard(cleared, pb.changeCount)) pt_restore_pasteboard_items(pb, saved);
      CFRelease(verifiedEditable); CFRelease(appAx);
      return pt_fill_json(NO, NO, "write_failed", len);
    }
    NSInteger writtenCount = pb.changeCount;
    if (writtenCount != cleared) {
      CFRelease(verifiedEditable); CFRelease(appAx);
      return pt_fill_json(NO, NO, "clipboard_changed", len);
    }

    // Final TOCTOU check immediately before posting Cmd+V (never Enter/Return).
    if (comma_point_is_screen_locked() || !pt_current(gen) ||
        NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid ||
        !pt_focused_window_matches(appAx, wid)) {
      BOOL locked = comma_point_is_screen_locked();
      if (pt_can_restore_clipboard(writtenCount, pb.changeCount)) pt_restore_pasteboard_items(pb, saved);
      CFRelease(verifiedEditable); CFRelease(appAx);
      return pt_fill_json(NO, NO, locked ? "locked" : "window_changed", len);
    }
    if (pb.changeCount != writtenCount) {
      CFRelease(verifiedEditable); CFRelease(appAx);
      return pt_fill_json(NO, NO, "clipboard_changed", len);
    }

    const CGKeyCode kAnsiVKeyCode = 9;
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef down = CGEventCreateKeyboardEvent(source, kAnsiVKeyCode, true);
    CGEventRef up = CGEventCreateKeyboardEvent(source, kAnsiVKeyCode, false);
    if (source) CFRelease(source);
    if (!down || !up) {
      if (down) CFRelease(down);
      if (up) CFRelease(up);
      if (pt_can_restore_clipboard(writtenCount, pb.changeCount)) pt_restore_pasteboard_items(pb, saved);
      CFRelease(verifiedEditable); CFRelease(appAx);
      return pt_fill_json(NO, NO, "paste_failed", len);
    }
    CGEventSetFlags(down, kCGEventFlagMaskCommand);
    CGEventSetFlags(up, kCGEventFlagMaskCommand);
    CGEventPostToPid(pid, down);
    CGEventPostToPid(pid, up);
    CFRelease(down);
    CFRelease(up);

    // Poll AX snapshot on the same verified element up to 1500 ms to confirm mutation before restoring clipboard.
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 1500000000ULL;
    BOOL mutated = NO;
    while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline) {
      usleep(30000);
      PtEditableAxSnapshot afterSnap = pt_capture_editable_ax_snapshot(verifiedEditable);
      if (pt_did_paste_mutate_target(&beforeSnap, &afterSnap)) {
        mutated = YES;
        usleep(45000);
        break;
      }
      if (pb.changeCount != writtenCount || comma_point_is_screen_locked()) break;
    }
    CFRelease(verifiedEditable);
    CFRelease(appAx);

    BOOL restored = NO;
    if (pt_can_restore_clipboard(writtenCount, pb.changeCount)) {
      pt_restore_pasteboard_items(pb, saved);
      restored = YES;
    }
    if (!mutated) {
      return pt_fill_json(NO, restored, "paste_failed", len);
    }
    return pt_fill_json(YES, restored, "", len);
  }
}
void comma_point_free(void *p) { free(p); }

// Global AX coordinates have their origin at the primary display's top left.
int comma_point_display(double x, double y, double *out) {
  NSArray<NSScreen *> *screens = [NSScreen screens];
  CGFloat top = NSMaxY([[screens firstObject] frame]);
  for (NSScreen *screen in screens) {
    NSRect f = screen.frame, v = screen.visibleFrame;
    if (!CGRectContainsPoint(CGRectMake(f.origin.x, top-NSMaxY(f), f.size.width, f.size.height), CGPointMake(x,y))) continue;
    out[0]=f.origin.x; out[1]=top-NSMaxY(f); out[2]=f.size.width; out[3]=f.size.height;
    out[4]=v.origin.x; out[5]=top-NSMaxY(v); out[6]=v.size.width; out[7]=v.size.height;
    return 1;
  }
  return 0;
}
