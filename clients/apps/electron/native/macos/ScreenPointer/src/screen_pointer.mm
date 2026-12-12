#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <node_api.h>
#include <cmath>
#include <string>
#include <unordered_set>
#include <vector>
#include <atomic>
#include <condition_variable>
#include <thread>
#include <memory>
namespace {
std::atomic_bool g_locked{true};
void ObserveLock() {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    // Neither an unlock notification nor a previously safe element authorizes a read.
    auto invalidate = ^(NSNotification *) { g_locked = true; };
    for (NSString *name in @[@"com.apple.screenIsLocked", @"com.apple.screenIsUnlocked"])
      [NSDistributedNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:invalidate];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceSessionDidResignActiveNotification
      object:nil queue:nil usingBlock:invalidate];
  });
}
bool IsLocked() {
  CFDictionaryRef d = CGSessionCopyCurrentDictionary(); if (!d) return true;
  CFTypeRef v = CFDictionaryGetValue(d, CFSTR("CGSSessionScreenIsLocked"));
  bool l = v && CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)v); CFRelease(d); return l;
}
bool IsSelf(pid_t pid, NSString *bid) { NSString *s = [[NSBundle mainBundle] bundleIdentifier]; return pid <= 0 || pid == getpid() || (s && bid && [bid isEqualToString:s]) || (bid && [bid hasPrefix:@"surf.comma."]); }
NSArray *Read(AXUIElementRef el, NSArray *keys) {
  CFArrayRef values = nullptr;
  if (!el || g_locked || AXUIElementCopyMultipleAttributeValues(el, (__bridge CFArrayRef)keys, 0, &values) != kAXErrorSuccess) return nil;
  NSArray *a = CFBridgingRelease(values);
  return a.count == keys.count ? a : nil;
}
NSString *Text(id v) { return [v isKindOfClass:NSString.class] ? v : nil; }
AXUIElementRef Element(id v) {
  return v && CFGetTypeID((__bridge CFTypeRef)v) == AXUIElementGetTypeID() ? (__bridge AXUIElementRef)v : nullptr;
}
bool Protected(NSArray *a) {
  NSString *role = Text(a[0]), *sub = Text(a[1]);
  if (!role.length || [role containsString:@"Secure"] || [role containsString:@"Password"]) return true;
  if (sub) return [sub containsString:@"Secure"] || [sub containsString:@"Password"];
  if (a[1] == NSNull.null) return false;
  AXError err;
  auto v = (__bridge AXValueRef)a[1];
  return !v || CFGetTypeID(v) != AXValueGetTypeID() || !AXValueGetValue(v, kAXValueTypeAXError, &err) ||
    (err != kAXErrorNoValue && err != kAXErrorAttributeUnsupported);
}
bool Rect(NSArray *a, CGRect *out) {
  auto p = (__bridge AXValueRef)a[3], s = (__bridge AXValueRef)a[4];
  CGPoint pt; CGSize sz;
  if (!p || !s || CFGetTypeID(p) != AXValueGetTypeID() || CFGetTypeID(s) != AXValueGetTypeID() ||
      !AXValueGetValue(p,kAXValueTypeCGPoint,&pt) || !AXValueGetValue(s,kAXValueTypeCGSize,&sz) ||
      !std::isfinite(pt.x) || !std::isfinite(pt.y) || !std::isfinite(sz.width) || !std::isfinite(sz.height) ||
      sz.width <= 1 || sz.height <= 1) return false;
  *out = {pt, sz}; return true;
}
NSArray *Children(AXUIElementRef el) {
  CFTypeRef v = nullptr;
  if (!el || g_locked) return nil;
  AXError err = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &v);
  if (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported) return @[];
  id children = CFBridgingRelease(v);
  return err == kAXErrorSuccess && [children isKindOfClass:NSArray.class] ? children : nil;
}
std::string TruncUtf8(std::string s, size_t maxB) { if (s.size() <= maxB) return s; size_t n = maxB; while (n > 0 && (((unsigned char)s[n]) & 0xC0) == 0x80) --n; s.resize(n); return s; }
std::string Clean(NSString *s, size_t maxB) { if (!s) return ""; std::string raw([s UTF8String] ?: ""), out; out.reserve(std::min(raw.size(), maxB)); for (unsigned char c : raw) if (c != 0) out.push_back((char)c); return TruncUtf8(std::move(out), maxB); }
// Only the serial picker thread touches these. Keep the original AX handles for restore.
thread_local std::unordered_set<pid_t> manualAXChecked;
thread_local std::vector<id> manualAXEnabled;
void LazyManualAX(AXUIElementRef app, pid_t pid, NSString *bid) {
  if (!app || !bid || manualAXChecked.count(pid)) return;
  for (NSString *k in @[@"Chrome", @"Electron", @"Slack", @"Discord", @"Arc", @"Brave", @"VSCode", @"Linear"]) {
    if (![bid containsString:k]) continue;
    manualAXChecked.insert(pid);
    CFTypeRef value = nullptr;
    auto key = CFSTR("AXManualAccessibility");
    AXError err = AXUIElementCopyAttributeValue(app, key, &value);
    bool off = err == kAXErrorSuccess && value == kCFBooleanFalse;
    if (value) CFRelease(value);
    if (off && !g_locked && AXUIElementSetAttributeValue(app, key, kCFBooleanTrue) == kAXErrorSuccess)
      manualAXEnabled.push_back((__bridge id)app);
    return;
  }
}
void RestoreManualAX() {
  for (id app : manualAXEnabled)
    AXUIElementSetAttributeValue((__bridge AXUIElementRef)app, CFSTR("AXManualAccessibility"), kCFBooleanFalse);
  manualAXEnabled.clear();
  manualAXChecked.clear();
}
struct Hit { bool same = false, found = false, prot = false, winOnly = false, canCrop = false; pid_t pid = 0; uint32_t wid = 0; CGRect b = CGRectZero; std::string bid, app, winT, role, title, val, sel, sum; std::vector<std::string> sibs; };
NSString *AppIcon(NSRunningApplication *app) {
  static NSCache<NSString *, NSString *> *cache = [NSCache new];
  NSString *key = app.bundleIdentifier;
  if (!key.length) return nil;
  NSString *url = [cache objectForKey:key];
  if (url) return url;
  NSImage *icon = app.icon;
  if (!icon) return nil;
  NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nil pixelsWide:32 pixelsHigh:32
      bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
  NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
  if (!context) return nil;
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = context;
  [icon drawInRect:NSMakeRect(0, 0, 32, 32) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
  [NSGraphicsContext restoreGraphicsState];
  NSData *data = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  if (!data.length) return nil;
  url = [@"data:image/png;base64," stringByAppendingString:[data base64EncodedStringWithOptions:0]];
  [cache setObject:url forKey:key];
  return url;
}
// Only the serial worker owns the z-order table and the last hover reference.
struct Picker {
  std::vector<Hit> windows;
  uint64_t expires = 0;
  id last = nil;
  uint32_t wid = 0;
  void refresh() {
    windows.clear(); last = nil;
    expires = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 500000000;
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *d in list) {
      Hit h;
      h.pid = [d[(id)kCGWindowOwnerPID] intValue];
      if ([d[(id)kCGWindowLayer] intValue] || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(id)kCGWindowBounds], &h.b)) continue;
      NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:h.pid];
      if (IsSelf(h.pid, app.bundleIdentifier)) continue;
      h.found = h.winOnly = true; h.wid = [d[(id)kCGWindowNumber] unsignedIntValue];
      h.bid = Clean(app.bundleIdentifier ?: @"unknown", 128);
      h.sum = h.app = Clean(app.localizedName ?: d[(id)kCGWindowOwnerName] ?: @"App", 128);
      windows.push_back(std::move(h));
    }
  }
};
thread_local Picker picker;
// A click may arrive after the window under the pointer has changed.
struct Selection {
  pid_t pid;
  uint32_t wid;
  CGRect bounds;
  bool windowOnly;
  bool matches(CGRect b) const {
    return std::abs(b.origin.x - bounds.origin.x) <= 4 && std::abs(b.origin.y - bounds.origin.y) <= 4 &&
           std::abs(b.size.width - bounds.size.width) <= 4 && std::abs(b.size.height - bounds.size.height) <= 4;
  }
};
Hit DoHit(double x, double y, const Selection *selection = nullptr) {
  Hit r, win;
  if (g_locked) { r.prot = true; return r; }
  if (selection || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= picker.expires) picker.refresh();
  for (auto &w : picker.windows) if (CGRectContainsPoint(w.b, {x,y})) { win = w; break; }
  id previous = picker.last;
  picker.last = nil;
  if (!win.found || (selection && (selection->pid != win.pid || selection->wid != win.wid))) return r;
  AXUIElementRef app = AXUIElementCreateApplication(win.pid), raw = nullptr;
  LazyManualAX(app, win.pid, [NSString stringWithUTF8String:win.bid.c_str()]);
  AXError e = app ? AXUIElementCopyElementAtPosition(app, x, y, &raw) : kAXErrorFailure;
  if (app) CFRelease(app);
  id leaf = CFBridgingRelease(raw);
  if (e != kAXErrorSuccess || !leaf) return win;
  if (!selection && previous && picker.wid == win.wid && CFEqual(raw, (__bridge CFTypeRef)previous)) {
    picker.last = previous; r.same = true; return r;
  }
  // Validate the path to the application before asking for any text.
  NSArray *guard = @[(id)kAXRoleAttribute,(id)kAXSubroleAttribute,(id)kAXParentAttribute];
  NSArray *geometry = [guard arrayByAddingObjectsFromArray:@[(id)kAXPositionAttribute,(id)kAXSizeAttribute]];
  id current = leaf, block = leaf, parent = nil, window = nil;
  NSString *role = nil;
  bool safe = false, climbing = true, hasBounds = false;
  for (int depth = 0; depth < 12 && Element(current); ++depth) {
    NSArray *a = Read(Element(current), climbing ? geometry : guard);
    if (Protected(a)) { if (!depth) hasBounds = Rect(a,&r.b); break; }
    NSString *name = a[0];
    if ([name isEqual:@"AXApplication"]) { safe = true; break; }
    if ([name isEqual:@"AXWindow"]) window = current;
    if (climbing) {
      CGRect b;
      bool bounded = Rect(a,&b);
      if (!depth || (bounded && b.size.width <= 1200 && b.size.height <= 900 &&
          [@[@"AXRow",@"AXCell",@"AXGroup",@"AXListItem"] containsObject:name])) {
        role = name; block = current; parent = a[2]; hasBounds = bounded;
        if (bounded) r.b = b;
      } else climbing = false;
      if (depth == 4) climbing = false;
    }
    current = a[2];
  }
  if (!safe || g_locked) {
    win.prot = true;
    if (hasBounds) { win.b = r.b; win.winOnly = false; }
    return win;
  }
  if (!hasBounds || [role isEqual:@"AXWindow"]) return win;
  if (selection && (selection->windowOnly || !selection->matches(r.b))) return {};
  r.found = true; r.pid = win.pid; r.wid = win.wid; r.bid = win.bid; r.app = win.app;
  NSArray *content = @[(id)kAXTitleAttribute,(id)kAXDescriptionAttribute,(id)kAXValueAttribute];
  NSArray *selected = @[(id)kAXSelectedTextAttribute];
  bool direct = block == leaf;
  NSArray *text = Read(Element(block), selection && direct ? [content arrayByAddingObjectsFromArray:selected] : content);
  if (!text) return {};
  r.role = Clean(role,64); r.title = Clean(Text(text[0]) ?: Text(text[1]),512); r.val = Clean(Text(text[2]),4096);
  r.sum = !r.title.empty() ? TruncUtf8(r.title, 120) : (!r.val.empty() ? TruncUtf8(r.val, 120) : r.app);
  if (!selection) { picker.last = leaf; picker.wid = win.wid; return r; }
  r.sel = Clean(Text(direct ? text[3] : Read(raw, selected)[0]),2048);
  if (window) r.winT = Clean(Text(Read(Element(window), @[(id)kAXTitleAttribute])[0]),256);
  NSArray *children = direct ? Children(raw) : nil;
  r.canCrop = children && children.count <= 20;
  if (r.canCrop) for (id child in children)
    if (Protected(Read(Element(child),guard))) { r.canCrop = false; break; }
  NSArray *siblings = Children(Element(parent));
  for (NSUInteger i = 0; i < MIN(siblings.count,20); ++i) {
    auto el = Element(siblings[i]);
    if (!el || CFEqual(el, Element(block))) continue;
    NSArray *a = Read(el,guard);
    if (Protected(a) || !Element(a[2]) || !CFEqual(Element(a[2]),Element(parent))) continue;
    NSArray *t = Read(el,content);
    auto v = Clean(Text(t[2]) ?: Text(t[0]) ?: Text(t[1]),512);
    if (!v.empty()) r.sibs.push_back(std::move(v));
  }
  auto est = [&]() { size_t n = 512 + r.bid.size() + r.app.size() + r.winT.size() + r.role.size() + r.title.size() + r.val.size() + r.sel.size(); for (const auto &s : r.sibs) n += s.size() + 6; return n; };
  while (est() > 16384) { if (!r.sibs.empty()) r.sibs.pop_back(); else if (!r.val.empty()) r.val = TruncUtf8(r.val, r.val.size() / 2); else break; }
  return r;
}
std::string CropPng(uint32_t wid, CGRect b) {
  if (!wid || !CGPreflightScreenCaptureAccess()) return "";
  CGImageRef img = CGWindowListCreateImage(b, kCGWindowListOptionIncludingWindow, wid, kCGWindowImageBoundsIgnoreFraming); if (!img) return "";
  NSMutableData *d = [NSMutableData data]; if (CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)d, CFSTR("public.png"), 1, nullptr)) { CGImageDestinationAddImage(dst, img, nullptr); CGImageDestinationFinalize(dst); CFRelease(dst); }
  CGImageRelease(img); return (d.length > 0 && d.length <= 4 * 1024 * 1024) ? std::string([[d base64EncodedStringWithOptions:0] UTF8String] ?: "") : "";
}
void SStr(napi_env e, napi_value o, const char *k, const std::string &v) { if (!v.empty()) { napi_value x; napi_create_string_utf8(e, v.c_str(), v.size(), &x); napi_set_named_property(e, o, k, x); } }
void SNum(napi_env e, napi_value o, const char *k, double v) { napi_value x; napi_create_double(e, v, &x); napi_set_named_property(e, o, k, x); }
void SBool(napi_env e, napi_value o, const char *k, bool v) { napi_value x; napi_get_boolean(e, v, &x); napi_set_named_property(e, o, k, x); }
napi_value BObj(napi_env e, CGRect b) { napi_value o; napi_create_object(e, &o); SNum(e, o, "x", b.origin.x); SNum(e, o, "y", b.origin.y); SNum(e, o, "w", b.size.width); SNum(e, o, "h", b.size.height); return o; }
struct Request {
  uint64_t generation;
  napi_deferred deferred;
  double v[8] = {};
  bool snapshot = false, windowOnly = false;
  Hit result;
  std::string icon, png;
  void run() {
    if (!snapshot) {
      result = DoHit(v[0],v[1]);
      if (result.found && result.bid != icon && !g_locked) {
        NSString *url = AppIcon([NSRunningApplication runningApplicationWithProcessIdentifier:result.pid]);
        icon = url.UTF8String ?: "";
      } else icon.clear();
      return;
    }
    Selection selection{(pid_t)v[2],(uint32_t)v[3],CGRectMake(v[4],v[5],v[6],v[7]),windowOnly};
    if (IsLocked()) { g_locked = true; return; }
    auto &r = result;
    r = DoHit(v[0],v[1],&selection);
    r.found = r.found && !r.prot && r.winOnly == windowOnly && selection.matches(r.b);
    if (r.found && r.canCrop && !g_locked) {
      size_t len = r.title.size() + r.val.size() + r.sel.size();
      for (auto &s : r.sibs) len += s.size();
      if (len < 12) png = CropPng(r.wid,r.b);
    }
    if (IsLocked()) g_locked = true;
  }
  napi_value value(napi_env env, bool stale) {
    auto &r = result;
    napi_value o; napi_create_object(env,&o);
    SBool(env,o,"protected",r.prot || g_locked); SBool(env,o,"windowOnly",r.winOnly);
    if (!snapshot) {
      if (stale || (r.same && !g_locked)) { napi_get_null(env,&o); return o; }
      SBool(env,o,"found",r.found && !g_locked);
      if (!r.found || g_locked) return o;
      SStr(env,o,"appName",r.app); SStr(env,o,"bundleId",r.bid); SStr(env,o,"appIcon",icon);
      napi_set_named_property(env,o,"bounds",BObj(env,r.b));
      if (!r.prot) { SNum(env,o,"pid",r.pid); SNum(env,o,"windowId",r.wid); SStr(env,o,"summary",r.sum); }
      return o;
    }
    bool ok = !stale && r.found && !g_locked;
    SBool(env,o,"aborted",!ok); if (!ok) return o;
    napi_value app, win, tgt, sibs, ctx; napi_create_object(env, &app); SStr(env, app, "bundle_id", r.bid); SStr(env, app, "name", r.app); napi_create_object(env, &win); SStr(env, win, "title", r.winT);
    napi_create_object(env, &tgt); SStr(env, tgt, "role", r.role); SStr(env, tgt, "title", r.title); SStr(env, tgt, "value", r.val); SStr(env, tgt, "selected_text", r.sel); napi_set_named_property(env, tgt, "bounds", BObj(env, r.b));
    napi_create_array_with_length(env, r.sibs.size(), &sibs); for (size_t i = 0; i < r.sibs.size(); ++i) { napi_value s; napi_create_string_utf8(env, r.sibs[i].c_str(), r.sibs[i].size(), &s); napi_set_element(env, sibs, (uint32_t)i, s); }
    napi_create_object(env, &ctx); napi_set_named_property(env, ctx, "app", app); napi_set_named_property(env, ctx, "window", win); napi_set_named_property(env, ctx, "target", tgt); napi_set_named_property(env, ctx, "siblings", sibs); napi_set_named_property(env, o, "screenContext", ctx);

    SStr(env,o,"screenshotPngBase64",png);
    return o;
  }
};

// A single in-flight AX call and one replaceable request. Only the JS thread touches N-API values.
struct Worker {
  std::mutex mutex;
  std::condition_variable wake;
  bool stop = false, reset = false, active = false;
  std::atomic<uint64_t> generation{0}, delivered{0};
  std::unique_ptr<Request> pending;
  napi_threadsafe_function done;
  std::thread thread;
  void loop() {
    uint64_t last = 0;
    for (;;) @autoreleasepool {
      std::unique_lock lock(mutex);
      wake.wait(lock,[&]{return stop || reset || pending;});
      if (stop) break;
      auto req = std::move(pending);
      bool clear = reset, begin = active;
      reset = false;
      lock.unlock();
      if (clear) {
        // A fast restart can combine End and Begin in one reset.
        RestoreManualAX();
        picker = {};
        g_locked = !begin;
        if (begin && IsLocked()) g_locked = true;
        if (!g_locked) picker.refresh();
      }
      if (!req) continue;
      if (last != delivered) picker.last = nil;
      last = req->generation;
      if (last == generation) req->run();
      if (napi_call_threadsafe_function(done,req.get(),napi_tsfn_nonblocking) != napi_ok) break;
      req.release();
    }
    @autoreleasepool { RestoreManualAX(); }
  }
  static void deliver(napi_env env, napi_value, void *context, void *data) {
    std::unique_ptr<Request> req(static_cast<Request *>(data));
    if (!env) return;
    auto w = static_cast<Worker *>(context);
    bool stale = req->generation != w->generation;
    if (!stale) w->delivered = req->generation;
    napi_resolve_deferred(env,req->deferred,req->value(env,stale));
  }
  static void close(void *data) {
    auto w = static_cast<Worker *>(data);
    { std::lock_guard lock(w->mutex); w->stop = true; }
    w->wake.notify_one();
    w->thread.join();
    napi_release_threadsafe_function(w->done,napi_tsfn_abort);
  }
};
enum Operation { Begin, End, Hover, Capture };
template<Operation op> napi_value Submit(napi_env env, napi_callback_info info) {
  size_t c = 9; napi_value a[9], value; void *data;
  napi_get_cb_info(env,info,&c,a,nullptr,&data);
  auto w = static_cast<Worker *>(data);
  std::unique_ptr<Request> req;
  if constexpr (op == Hover || op == Capture) {
    req = std::make_unique<Request>();
    req->snapshot = op == Capture;
    if (c != (req->snapshot ? 9 : 3)) return nullptr;
    for (size_t i=0;i<(req->snapshot?8:2);++i)
      if (napi_get_value_double(env,a[i],req->v+i) != napi_ok) return nullptr;
    if (req->snapshot) napi_get_value_bool(env,a[8],&req->windowOnly);
    else { char key[129] = {}; napi_get_value_string_utf8(env,a[2],key,sizeof key,nullptr); req->icon = key; }
    napi_create_promise(env,&req->deferred,&value);
  } else napi_get_undefined(env,&value);
  {
    std::lock_guard lock(w->mutex);
    ++w->generation;
    if (req) req->generation = w->generation;
    else { g_locked = true; w->reset = true; w->active = op == Begin; }
    req.swap(w->pending);
  }
  w->wake.notify_one();
  if (req) napi_resolve_deferred(env,req->deferred,req->value(env,true));
  return value;
}
napi_value Init(napi_env env, napi_value exports) {
  ObserveLock();
  auto w = new Worker;
  napi_value label; napi_create_string_utf8(env,"ScreenPointer",NAPI_AUTO_LENGTH,&label);
  napi_create_threadsafe_function(env,nullptr,nullptr,label,0,1,w,
    [](napi_env,void *p,void *) { delete static_cast<Worker *>(p); },w,Worker::deliver,&w->done);
  napi_unref_threadsafe_function(env,w->done);
  napi_add_env_cleanup_hook(env, Worker::close,w);
  w->thread = std::thread([w]{w->loop();});
  auto add = [&](const char *name, napi_callback fn) {
    napi_value f; napi_create_function(env,name,NAPI_AUTO_LENGTH,fn,w,&f); napi_set_named_property(env,exports,name,f);
  };
  add("beginSession",Submit<Begin>); add("endSession",Submit<End>);
  add("hitTestAsync",Submit<Hover>); add("snapshotAsync",Submit<Capture>);
  return exports;
}
}
NAPI_MODULE(NODE_GYP_MODULE_NAME, Init)
