#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <node_api.h>
#include <cmath>
#include <string>
#include <unordered_set>
#include <vector>
#include <atomic>
#include <condition_variable>
#include <thread>
#include <memory>
#include <type_traits>
#include <utility>
#include "screen_pointer_bounds.h"
extern "C" AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *) __attribute__((weak_import));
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
bool IsNonNormalSelfWindow(pid_t pid, CGWindowID wid) {
  if (pid <= 0 || wid == 0 || pid != getpid()) return false;
  NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid));
  for (NSDictionary *d in list) {
    if ([d[(id)kCGWindowNumber] unsignedIntValue] != wid) continue;
    return [d[(id)kCGWindowOwnerPID] intValue] == pid && [d[(id)kCGWindowLayer] intValue] != 0;
  }
  return false;
}
NSArray *Read(AXUIElementRef el, NSArray *keys, AXError *errOut = nullptr) {
  CFArrayRef values = nullptr;
  if (!el || g_locked) { if (errOut) *errOut = kAXErrorFailure; return nil; }
  AXError err = AXUIElementCopyMultipleAttributeValues(el, (__bridge CFArrayRef)keys, 0, &values);
  if (errOut) *errOut = err;
  if (err != kAXErrorSuccess) return nil;
  NSArray *a = CFBridgingRelease(values);
  return a.count == keys.count ? a : nil;
}
NSString *Text(id v) { return [v isKindOfClass:NSString.class] ? v : nil; }
AXUIElementRef Element(id v) {
  return v && CFGetTypeID((__bridge CFTypeRef)v) == AXUIElementGetTypeID() ? (__bridge AXUIElementRef)v : nullptr;
}
bool OptionalEmpty(id v) {
  if (v == NSNull.null) return true;
  AXError err;
  auto ax = (__bridge AXValueRef)v;
  return ax && CFGetTypeID(ax) == AXValueGetTypeID() && AXValueGetValue(ax, kAXValueTypeAXError, &err) &&
    (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported || err == kAXErrorNotImplemented);
}
bool Protected(NSArray *a) {
  NSString *role = Text(a[0]), *sub = Text(a[1]);
  if (!role.length || [role localizedCaseInsensitiveContainsString:@"Secure"] || [role localizedCaseInsensitiveContainsString:@"Password"]) return true;
  if (sub) return [sub localizedCaseInsensitiveContainsString:@"Secure"] || [sub localizedCaseInsensitiveContainsString:@"Password"];
  return !OptionalEmpty(a[1]);
}
bool Rect(NSArray *a, CGRect *out) {
  NSUInteger n = a.count;
  if (n < 4) return false;
  auto p = (__bridge AXValueRef)a[n - 2], s = (__bridge AXValueRef)a[n - 1];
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
  if (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported || err == kAXErrorNotImplemented) return @[];
  id children = CFBridgingRelease(v);
  return err == kAXErrorSuccess && [children isKindOfClass:NSArray.class] ? children : nil;
}
bool IsScrollableRole(NSString *role) {
  return [role isEqual:@"AXScrollArea"] || [role isEqual:@"AXTable"] || [role isEqual:@"AXOutline"] ||
         [role isEqual:@"AXList"] || [role isEqual:@"AXBrowser"] || [role isEqual:@"AXGrid"] || [role isEqual:@"AXWebArea"];
}
bool VerifySafeSubtree(AXUIElementRef root, CGRect clip, bool &prot, std::string *reasonOut = nullptr) {
  if (!root || g_locked) { prot = true; if (reasonOut) *reasonOut = g_locked ? "locked" : "ax_window_missing"; return false; }
  NSArray *geom = @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, (id)kAXPositionAttribute, (id)kAXSizeAttribute];
  uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 1500000000ULL;
  std::unordered_set<std::string> visUnsupported;
  std::vector<id> stack = {(__bridge id)root};
  for (size_t visited = 0; !stack.empty();) {
    if (g_locked) { prot = true; if (reasonOut) *reasonOut = "locked"; return false; }
    if (++visited > 16384 || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline) { if (reasonOut) *reasonOut = "subtree_budget"; return false; }
    id cur = stack.back(); stack.pop_back();
    AXUIElementRef el = Element(cur); if (!el) continue;
    AXError readErr = kAXErrorSuccess;
    NSArray *a = Read(el, geom, &readErr);
    if (!a) {
      if (visited > 1 && readErr == kAXErrorInvalidUIElement) continue;
      prot = true; if (reasonOut) *reasonOut = "ax_protected"; return false;
    }
    if (CGRect nb = CGRectZero; Rect(a, &nb)) {
      CGRect inter = CGRectIntersection(nb, clip);
      if (CGRectIsNull(inter) || inter.size.width <= 0 || inter.size.height <= 0) continue;
    }
    if (Protected(a)) { prot = true; if (reasonOut) *reasonOut = "ax_protected"; return false; }
    NSString *role = Text(a[0]);
    std::string roleStr = role.UTF8String ?: "";
    if (screen_pointer::IsAtomicLeafRole(roleStr)) continue;
    id kids = nil;
    if (IsScrollableRole(role) && !visUnsupported.count(roleStr)) {
      CFTypeRef cv = nullptr; AXError ce = AXUIElementCopyAttributeValue(el, kAXVisibleChildrenAttribute, &cv);
      if (ce == kAXErrorSuccess) kids = CFBridgingRelease(cv);
      else {
        if (cv) CFRelease(cv);
        if (ce == kAXErrorAttributeUnsupported || ce == kAXErrorNotImplemented) visUnsupported.insert(roleStr);
      }
      if (![kids isKindOfClass:NSArray.class]) kids = nil;
    }
    if (!kids) kids = Children(el);
    if (!kids) { prot = true; if (reasonOut) *reasonOut = "ax_protected"; return false; }
    for (id k in (NSArray *)kids) stack.push_back(k);
  }
  return true;
}
static_assert(kAXErrorSuccess == 0);
static_assert(kAXErrorAttributeUnsupported == -25205);
static_assert(kAXErrorNotImplemented == -25208);
static_assert(kAXErrorNoValue == -25212);
screen_pointer::AxLookupStatus FindAxWindow(AXUIElementRef app, uint32_t wid, CGRect winBounds,
                                            id __autoreleasing *outWin, bool &axDisabled) {
  if (outWin) *outWin = nil;
  axDisabled = false;
  if (!app || g_locked) return screen_pointer::AxLookupStatus::Unknown;
  CFTypeRef rawRole = nullptr;
  AXError roleErr = AXUIElementCopyAttributeValue(app, kAXRoleAttribute, &rawRole);
  id roleObj = CFBridgingRelease(rawRole);
  if (roleErr == kAXErrorAPIDisabled) { axDisabled = true; return screen_pointer::AxLookupStatus::Unknown; }
  bool appRoleIsApplication = (roleErr == kAXErrorSuccess && [Text(roleObj) isEqual:@"AXApplication"]);
  CFTypeRef ws = nullptr;
  AXError err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &ws);
  id list = CFBridgingRelease(ws);
  if (err == kAXErrorAPIDisabled) { axDisabled = true; return screen_pointer::AxLookupStatus::Unknown; }
  bool windowsListValid = false;
  if (err == kAXErrorSuccess && [list isKindOfClass:NSArray.class]) {
    windowsListValid = true;
    NSArray *posSize = @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, (id)kAXPositionAttribute, (id)kAXSizeAttribute];
    for (id w in (NSArray *)list) {
      CGWindowID axw = 0;
      if (_AXUIElementGetWindow && _AXUIElementGetWindow(Element(w), &axw) == kAXErrorSuccess) {
        if (axw == wid) { if (outWin) *outWin = w; return screen_pointer::AxLookupStatus::Found; }
      } else {
        windowsListValid = false;
        if (CGRect wb = CGRectZero; Rect(Read(Element(w), posSize), &wb) && screen_pointer::WindowBoundsMatch(wb, winBounds)) {
          if (outWin) *outWin = w;
          return screen_pointer::AxLookupStatus::Found;
        }
      }
    }
  }
  return screen_pointer::ClassifyAxWindowLookup(
      _AXUIElementGetWindow != nullptr, appRoleIsApplication, (int32_t)err, windowsListValid, false);
}
id HitTestAxWindow(AXUIElementRef app, uint32_t wid, CGRect winBounds, CGPoint pt) {
  if (!app || wid == 0 || g_locked) return nil;
  id axWin = nil;
  bool axDisabled = false;
  if (FindAxWindow(app, wid, winBounds, &axWin, axDisabled) != screen_pointer::AxLookupStatus::Found || !axWin || axDisabled) {
    return nil;
  }
  NSArray *geom = @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, (id)kAXPositionAttribute, (id)kAXSizeAttribute];
  uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 80000000ULL;
  std::unordered_set<std::string> visUnsupported;
  struct Entry { id el; int depth; };
  std::vector<Entry> stack = {{axWin, 0}};
  id best = nil;
  int bestDepth = -1;
  double bestArea = HUGE_VAL;
  for (size_t visited = 0; !stack.empty();) {
    if (g_locked) return nil;
    if (++visited > 1024 || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline) break;
    Entry cur = stack.back();
    stack.pop_back();
    AXUIElementRef el = Element(cur.el);
    if (!el) continue;
    NSArray *a = Read(el, geom);
    if (!a) continue;
    CGRect nb = CGRectZero;
    bool hasRect = Rect(a, &nb);
    if (Protected(a)) {
      if (!hasRect || CGRectContainsPoint(nb, pt)) return cur.el;
      continue;
    }
    if (hasRect && !CGRectContainsPoint(CGRectInset(nb, -1.0, -1.0), pt)) continue;
    if (cur.depth > 0 && hasRect && CGRectContainsPoint(nb, pt)) {
      double area = nb.size.width * nb.size.height;
      if (cur.depth > bestDepth || (cur.depth == bestDepth && area < bestArea)) {
        best = cur.el;
        bestDepth = cur.depth;
        bestArea = area;
      }
    }
    if (cur.depth >= 64) continue;
    NSString *role = Text(a[0]);
    std::string roleStr = role.UTF8String ?: "";
    if (screen_pointer::IsAtomicLeafRole(roleStr)) continue;
    id kids = nil;
    if (IsScrollableRole(role) && !visUnsupported.count(roleStr)) {
      CFTypeRef cv = nullptr;
      AXError ce = AXUIElementCopyAttributeValue(el, kAXVisibleChildrenAttribute, &cv);
      if (ce == kAXErrorSuccess) kids = CFBridgingRelease(cv);
      else {
        if (cv) CFRelease(cv);
        if (ce == kAXErrorAttributeUnsupported || ce == kAXErrorNotImplemented) visUnsupported.insert(roleStr);
      }
      if (![kids isKindOfClass:NSArray.class]) kids = nil;
    }
    if (!kids) kids = Children(el);
    if (!kids) continue;
    NSArray *arr = (NSArray *)kids;
    for (NSInteger i = (NSInteger)arr.count - 1; i >= 0; --i) {
      stack.push_back({arr[(NSUInteger)i], cur.depth + 1});
    }
  }
  return best;
}
bool VerifySafeWindowRegion(AXUIElementRef app, pid_t pid, uint32_t wid, CGRect winBounds, const std::string &bid,
                            CGRect rect, bool &protOut, std::string *reasonOut) {
  NSArray *guard = @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, (id)kAXParentAttribute];
  double ix = std::min(4.0, rect.size.width * 0.25), iy = std::min(4.0, rect.size.height * 0.25);
  CGPoint pts[5] = {
      {CGRectGetMidX(rect), CGRectGetMidY(rect)},
      {CGRectGetMinX(rect) + ix, CGRectGetMinY(rect) + iy},
      {CGRectGetMaxX(rect) - ix, CGRectGetMinY(rect) + iy},
      {CGRectGetMinX(rect) + ix, CGRectGetMaxY(rect) - iy},
      {CGRectGetMaxX(rect) - ix, CGRectGetMaxY(rect) - iy},
  };
  id axWin = nil;
  bool sawAnyElement = false, sawAxError = false;
  for (CGPoint pt : pts) {
    AXUIElementRef raw = nullptr;
    AXError e = AXUIElementCopyElementAtPosition(app, pt.x, pt.y, &raw);
    id leaf = CFBridgingRelease(raw);
    if (e == kAXErrorAPIDisabled) { protOut = true; if (reasonOut) *reasonOut = "ax_protected"; return false; }
    if (e != kAXErrorSuccess || !leaf) {
      if (e == kAXErrorSuccess || !screen_pointer::IsBenignAbsentAxError((int32_t)e)) sawAxError = true;
      continue;
    }
    sawAnyElement = true;
    if (CGWindowID axw = 0; _AXUIElementGetWindow && _AXUIElementGetWindow(Element(leaf), &axw) == kAXErrorSuccess && axw != wid) {
      if (IsNonNormalSelfWindow(pid, axw)) continue;
      if (reasonOut) *reasonOut = "occluded";
      return false;
    }
    id cur = leaf; bool safe = false;
    for (int depth = 0; depth < 128 && Element(cur); ++depth) {
      NSArray *a = Read(Element(cur), guard);
      if (!a || Protected(a)) { protOut = true; if (reasonOut) *reasonOut = "ax_protected"; return false; }
      if ([a[0] isEqual:@"AXWindow"] && !axWin) {
        CGWindowID wId = 0;
        if (!_AXUIElementGetWindow || (_AXUIElementGetWindow(Element(cur), &wId) == kAXErrorSuccess && wId == wid)) axWin = cur;
      }
      if ([a[0] isEqual:@"AXApplication"] || ([a[0] isEqual:@"AXWindow"] && OptionalEmpty(a[2]))) { safe = true; break; }
      cur = a[2];
    }
    if (!safe || g_locked) { protOut = true; if (reasonOut) *reasonOut = g_locked ? "locked" : "ax_protected"; return false; }
  }
  if (!axWin) {
    bool axDisabled = false;
    auto status = FindAxWindow(app, wid, winBounds, &axWin, axDisabled);
    if (axDisabled) { protOut = true; if (reasonOut) *reasonOut = "ax_protected"; return false; }
    if (status != screen_pointer::AxLookupStatus::Found || !axWin) {
      if (screen_pointer::CanAllowUnbackedSelfDrawnRegion(sawAnyElement, sawAxError, status, g_locked, bid)) return true;
      if (reasonOut) *reasonOut = g_locked ? "locked" : "ax_window_missing";
      return false;
    }
  }
  return VerifySafeSubtree(Element(axWin), rect, protOut, reasonOut);
}
std::string TruncUtf8(std::string s, size_t maxB) { if (s.size() <= maxB) return s; size_t n = maxB; while (n > 0 && (((unsigned char)s[n]) & 0xC0) == 0x80) --n; s.resize(n); return s; }
std::string Clean(NSString *s, size_t maxB) { if (!s) return ""; std::string raw([s UTF8String] ?: ""), out; out.reserve(std::min(raw.size(), maxB)); for (unsigned char c : raw) if (c != 0) out.push_back((char)c); return TruncUtf8(std::move(out), maxB); }
std::string ReadFocusedSelectionIfSafe(pid_t pid, uint32_t expectedWid, const std::string &bid, bool &protOut) {
  protOut = false;
  if (g_locked || screen_pointer::IsPasswordManagerBundle(bid)) return "";
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  if (!app) return "";
  AXUIElementSetMessagingTimeout(app, 0.25f);
  CFTypeRef rawFocused = nullptr;
  AXError err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute, &rawFocused);
  CFRelease(app);
  id focused = CFBridgingRelease(rawFocused);
  if (err != kAXErrorSuccess || !Element(focused)) return "";
  CGWindowID axw = 0;
  if (!_AXUIElementGetWindow ||
      _AXUIElementGetWindow(Element(focused), &axw) != kAXErrorSuccess ||
      axw != expectedWid) return "";
  NSArray *guard = @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, (id)kAXParentAttribute];
  id cur = focused;
  bool safe = false;
  for (int depth = 0; depth < 128 && Element(cur); ++depth) {
    NSArray *a = Read(Element(cur), guard);
    if (!a || Protected(a)) { protOut = true; return ""; }
    if ([a[0] isEqual:@"AXApplication"] || ([a[0] isEqual:@"AXWindow"] && OptionalEmpty(a[2]))) { safe = true; break; }
    cur = a[2];
  }
  if (!safe || g_locked) { protOut = true; return ""; }
  NSArray *selRead = Read(Element(focused), @[(id)kAXSelectedTextAttribute]);
  return selRead ? Clean(Text(selRead[0]), 2048) : "";
}
// Only the serial picker thread touches these. Keep the original AX handles for restore.
thread_local std::unordered_set<pid_t> manualAXChecked, manualAXUnsupported, enhancedAXChecked;
thread_local std::vector<std::pair<id, CFStringRef>> manualAXEnabled;
void TryEnableAX(AXUIElementRef app, pid_t pid, const std::string &bid, CFStringRef key, std::unordered_set<pid_t> &checked, bool recordUnsupported) {
  if (!app || checked.count(pid) || screen_pointer::IsPasswordManagerBundle(bid)) return;
  checked.insert(pid);
  CFTypeRef value = nullptr;
  AXError err = AXUIElementCopyAttributeValue(app, key, &value);
  if (err != kAXErrorSuccess && recordUnsupported) manualAXUnsupported.insert(pid);
  bool off = err == kAXErrorSuccess && value == kCFBooleanFalse;
  if (value) CFRelease(value);
  if (off && !g_locked && AXUIElementSetAttributeValue(app, key, kCFBooleanTrue) == kAXErrorSuccess)
    manualAXEnabled.push_back({(__bridge id)app, key});
}
void TryEnhancedAX(pid_t pid, const std::string &bid) {
  if (!screen_pointer::IsEnhancedAXAllowlistedBundle(bid) || !manualAXUnsupported.count(pid) || enhancedAXChecked.count(pid)) return;
  if (AXUIElementRef app = AXUIElementCreateApplication(pid)) {
    AXUIElementSetMessagingTimeout(app, 0.25f);
    TryEnableAX(app, pid, bid, CFSTR("AXEnhancedUserInterface"), enhancedAXChecked, false);
    CFRelease(app);
  }
}
void RestoreManualAX() {
  for (auto &[app, key] : manualAXEnabled)
    AXUIElementSetAttributeValue((__bridge AXUIElementRef)app, key, kCFBooleanFalse);
  manualAXEnabled.clear();
  manualAXChecked.clear();
  manualAXUnsupported.clear();
  enhancedAXChecked.clear();
}
struct Hit { bool same = false, found = false, prot = false, winOnly = false, canCrop = false, editable = false, hasSelection = false; pid_t pid = 0; uint32_t wid = 0; CGRect b = CGRectZero; std::string bid, app, winT, role, title, val, sel, sum, abortReason; std::vector<std::string> sibs; };
struct FillResult { bool ok = false, clipboardRestored = false; std::string error; };
bool IsAttrSettable(AXUIElementRef el, CFStringRef attr) {
  if (!el || g_locked) return false;
  Boolean settable = false;
  return AXUIElementIsAttributeSettable(el, attr, &settable) == kAXErrorSuccess && settable;
}
bool CheckElementEditable(AXUIElementRef el, NSString *role, NSString *subrole, bool prot, bool winOnly, const std::string &bid) {
  if (!el || prot || winOnly || g_locked || screen_pointer::IsPasswordManagerBundle(bid)) return false;
  std::string r = role ? (role.UTF8String ?: "") : "";
  std::string sr = subrole ? (subrole.UTF8String ?: "") : "";
  bool valSet = IsAttrSettable(el, kAXValueAttribute);
  bool selSet = IsAttrSettable(el, kAXSelectedTextAttribute);
  return screen_pointer::IsEditableTarget(r, sr, valSet, selSet, prot, winOnly, bid);
}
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
  std::vector<screen_pointer::WindowLayer> layers;
  uint64_t expires = 0;
  id last = nil;
  id fillTarget = nil;
  pid_t fillPid = 0;
  uint32_t fillWid = 0;
  bool fillHadSelection = false;
  bool fillHasSelectionRange = false;
  long long fillSelLocation = 0;
  long long fillSelLength = 0;
  uint32_t wid = 0;
  CGRect bounds = CGRectZero;
  void clearFillTarget() {
    fillTarget = nil;
    fillPid = 0;
    fillWid = 0;
    fillHadSelection = false;
    fillHasSelectionRange = false;
    fillSelLocation = 0;
    fillSelLength = 0;
  }
  void refresh() {
    windows.clear(); layers.clear(); last = nil; clearFillTarget();
    expires = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 500000000;
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *d in list) {
      Hit h;
      h.pid = [d[(id)kCGWindowOwnerPID] intValue];
      NSNumber *alpha = d[(id)kCGWindowAlpha];
      double a = alpha ? [alpha doubleValue] : 1.0;
      if (h.pid <= 0 || [d[(id)kCGWindowLayer] intValue] || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(id)kCGWindowBounds], &h.b) ||
          !screen_pointer::IsVisibleWindow(h.b, a)) continue;
      NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:h.pid];
      layers.push_back({h.b, a, false});
      h.found = h.winOnly = true; h.wid = [d[(id)kCGWindowNumber] unsignedIntValue];
      h.bid = Clean(app.bundleIdentifier ?: @"unknown", 128);
      h.winT = Clean(d[(id)kCGWindowName], 256);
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
  int idx = screen_pointer::PickTopWindow(picker.layers.data(), picker.layers.size(), {x, y});
  if (idx >= 0) win = picker.windows[idx];
  id previous = picker.last;
  picker.last = nil;
  if (!win.found || (selection && (selection->pid != win.pid || selection->wid != win.wid))) return r;
  AXUIElementRef app = AXUIElementCreateApplication(win.pid), raw = nullptr;
  if (app) AXUIElementSetMessagingTimeout(app, 0.25f);
  TryEnableAX(app, win.pid, win.bid, CFSTR("AXManualAccessibility"), manualAXChecked, true);
  AXError e = app ? AXUIElementCopyElementAtPosition(app, x, y, &raw) : kAXErrorFailure;
  id leaf = CFBridgingRelease(raw);
  if (app && win.pid == getpid()) {
    CGWindowID leafWid = 0;
    bool hasAxWin = leaf && _AXUIElementGetWindow && _AXUIElementGetWindow(Element(leaf), &leafWid) == kAXErrorSuccess;
    bool nonNormalSelf = hasAxWin && leafWid != win.wid && IsNonNormalSelfWindow(win.pid, leafWid);
    if (screen_pointer::ShouldRetryAxHitInWindow(true, e == kAXErrorSuccess && leaf != nil, hasAxWin, leafWid, win.wid, nonNormalSelf)) {
      id direct = HitTestAxWindow(app, win.wid, win.b, {x, y});
      if (direct) { leaf = direct; e = kAXErrorSuccess; }
      else if (nonNormalSelf) { leaf = nil; e = kAXErrorFailure; }
    }
  }
  if (app) CFRelease(app);
  raw = Element(leaf);
  auto fallbackWin = [&]() -> Hit {
    if (selection && !win.prot && !g_locked && !screen_pointer::IsPasswordManagerBundle(win.bid)) {
      bool focusedProt = false;
      std::string sel = ReadFocusedSelectionIfSafe(win.pid, win.wid, win.bid, focusedProt);
      if (focusedProt) { win.prot = true; win.sel.clear(); }
      else if (!sel.empty()) win.sel = std::move(sel);
    }
    return win;
  };
  if (e != kAXErrorSuccess || !leaf) { if (!selection) TryEnhancedAX(win.pid, win.bid); return fallbackWin(); }
  if (!selection && previous && picker.wid == win.wid && CGRectContainsPoint(picker.bounds, {x, y}) && CFEqual(raw, (__bridge CFTypeRef)previous)) {
    picker.last = previous; r.same = true; return r;
  }
  // Validate the path to the application before asking for any text.
  NSArray *guard = @[(id)kAXRoleAttribute,(id)kAXSubroleAttribute,(id)kAXParentAttribute];
  NSArray *geometry = [guard arrayByAddingObjectsFromArray:@[(id)kAXPositionAttribute,(id)kAXSizeAttribute]];
  id current = leaf, block = leaf, parent = nil, window = nil, editableEl = nil;
  NSString *role = nil;
  bool safe = false;
  screen_pointer::ClimbState climb;
  for (int depth = 0; depth < 128 && Element(current); ++depth) {
    NSArray *a = Read(Element(current), climb.climbing ? geometry : guard);
    if (Protected(a)) { if (!depth) climb.hasBounds = Rect(a,&climb.bounds); break; }
    NSString *name = a[0];
    if ([name isEqual:@"AXApplication"]) { safe = true; break; }
    if ([name isEqual:@"AXWindow"]) window = current;
    if (selection && !window && !editableEl) {
      NSString *sub = Text(a[1]);
      std::string nameStr = name.UTF8String ?: "";
      std::string subStr = sub ? (sub.UTF8String ?: "") : "";
      if (depth == 0 || screen_pointer::IsEditableRole(nameStr, subStr) || [name isEqual:@"AXWebArea"]) {
        if (CheckElementEditable(Element(current), name, sub, false, false, win.bid)) editableEl = current;
      }
    }
    if (climb.climbing) {
      CGRect b;
      bool bounded = Rect(a,&b);
      if (screen_pointer::EvalClimbStep(depth, name.UTF8String ?: "", bounded, b, win.b, {x, y}, climb)) {
        role = name; block = current; parent = a[2];
      }
    }
    if ([name isEqual:@"AXWindow"] && OptionalEmpty(a[2])) { safe = true; break; }
    current = a[2];
  }
  if (!safe || g_locked) {
    win.prot = true;
    if (climb.hasBounds) { win.b = climb.bounds; win.winOnly = false; }
    return win;
  }
  CGWindowID axw = 0;
  if (_AXUIElementGetWindow && (_AXUIElementGetWindow(Element(leaf), &axw) != kAXErrorSuccess || axw != win.wid)) return fallbackWin();
  if (!climb.hasBounds || [role isEqual:@"AXWindow"]) { if (!selection) TryEnhancedAX(win.pid, win.bid); return fallbackWin(); }
  r.b = climb.bounds;
  if (selection && (selection->windowOnly || !selection->matches(r.b))) return {};
  r.found = true; r.pid = win.pid; r.wid = win.wid; r.bid = win.bid; r.app = win.app;
  r.editable = selection && editableEl != nil && !r.prot && !r.winOnly && !screen_pointer::IsPasswordManagerBundle(r.bid);
  NSArray *content = @[(id)kAXTitleAttribute,(id)kAXDescriptionAttribute,(id)kAXValueAttribute];
  NSArray *selected = @[(id)kAXSelectedTextAttribute];
  bool direct = block == leaf;
  NSArray *text = Read(Element(block), selection && direct ? [content arrayByAddingObjectsFromArray:selected] : content);
  if (!text) return {};
  r.role = Clean(role,64); r.title = Clean(Text(text[0]) ?: Text(text[1]),512); r.val = Clean(Text(text[2]),4096);
  r.sum = !r.title.empty() ? TruncUtf8(r.title, 120) : (!r.val.empty() ? TruncUtf8(r.val, 120) : r.app);
  if (!selection) {
    picker.last = leaf; picker.wid = win.wid; picker.bounds = r.b; return r;
  }
  r.sel = Clean(Text(direct ? text[3] : Read(raw, selected)[0]),2048);
  if (r.sel.empty() && editableEl && Element(editableEl) != raw) {
    NSArray *selRead = Read(Element(editableEl), selected);
    r.sel = Clean(Text(selRead[0]), 2048);
  }
  r.hasSelection = r.editable && !r.sel.empty();
  if (r.editable) {
    picker.fillTarget = editableEl;
    picker.fillPid = r.pid;
    picker.fillWid = r.wid;
    picker.fillHadSelection = r.hasSelection;
    picker.fillHasSelectionRange = false;
    picker.fillSelLocation = 0;
    picker.fillSelLength = 0;
    NSArray *rangeRead = Read(Element(editableEl), @[(id)kAXSelectedTextRangeAttribute]);
    if (rangeRead) {
      auto rangeVal = (__bridge AXValueRef)rangeRead[0];
      CFRange range = CFRangeMake(0, 0);
      if (rangeVal && CFGetTypeID(rangeVal) == AXValueGetTypeID() &&
          AXValueGetValue(rangeVal, kAXValueTypeCFRange, &range)) {
        picker.fillHasSelectionRange = true;
        picker.fillSelLocation = range.location;
        picker.fillSelLength = range.length;
      }
    }
  } else {
    picker.clearFillTarget();
  }
  if (window) r.winT = Clean(Text(Read(Element(window), @[(id)kAXTitleAttribute])[0]),256);
  bool subtreeProt = false;
  r.canCrop = !r.winOnly && !g_locked && !screen_pointer::IsPasswordManagerBundle(r.bid) &&
              screen_pointer::RegionOccludedBy(picker.layers.data(), picker.layers.size(), (size_t)idx, r.b) < 0 &&
              VerifySafeSubtree(Element(block), r.b, subtreeProt);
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
CGImageRef CaptureSckOnce(SCContentFilter *filter, SCStreamConfiguration *cfg) API_AVAILABLE(macos(14.0)) {
  struct ImgState { std::mutex m; bool done = false; CGImageRef img = nullptr; };
  auto is = std::make_shared<ImgState>();
  dispatch_semaphore_t capSem = dispatch_semaphore_create(0);
  [SCScreenshotManager captureImageWithFilter:filter configuration:cfg completionHandler:^(CGImageRef img, NSError *err) {
    std::lock_guard lock(is->m);
    if (is->done) return;
    if (!err && img) is->img = CGImageRetain(img);
    dispatch_semaphore_signal(capSem);
  }];
  bool capTimedOut = dispatch_semaphore_wait(capSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC))) != 0;
  CGImageRef captured = nullptr;
  { std::lock_guard lock(is->m); is->done = true; captured = is->img; is->img = nullptr; }
  if (capTimedOut || g_locked) { if (captured) CGImageRelease(captured); return nullptr; }
  return captured;
}
CGImageRef CaptureWithScreenCaptureKit(uint32_t wid, CGRect b) {
  if (@available(macOS 14.0, *)) {
    if (!NSClassFromString(@"SCShareableContent") || !NSClassFromString(@"SCScreenshotManager")) return nullptr;
    struct WinState { std::mutex m; bool done = false; SCWindow *win = nil; };
    auto ws = std::make_shared<WinState>();
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES completionHandler:^(SCShareableContent *content, NSError *err) {
      std::lock_guard lock(ws->m);
      if (ws->done) return;
      if (!err && content) for (SCWindow *w in content.windows) if (w.windowID == wid) { ws->win = w; break; }
      dispatch_semaphore_signal(sem);
    }];
    bool timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC))) != 0;
    SCWindow *target = nil;
    { std::lock_guard lock(ws->m); ws->done = true; target = ws->win; ws->win = nil; }
    if (timedOut || !target || g_locked) return nullptr;
    CGRect wf = target.frame;
    CGRect local = CGRectIntersection(CGRectMake(b.origin.x - wf.origin.x, b.origin.y - wf.origin.y, b.size.width, b.size.height),
                                      CGRectMake(0, 0, wf.size.width, wf.size.height));
    if (CGRectIsNull(local) || local.size.width < 1 || local.size.height < 1) return nullptr;
    double scale = 1.0; CGDirectDisplayID did = 0; uint32_t dc = 0;
    if (CGGetDisplaysWithRect(b, 1, &did, &dc) == kCGErrorSuccess && dc > 0) {
      if (CGDisplayModeRef mode = CGDisplayCopyDisplayMode(did)) {
        size_t pw = CGDisplayModeGetPixelWidth(mode), lw = CGDisplayModeGetWidth(mode);
        if (lw > 0 && pw > 0) scale = std::clamp((double)pw / (double)lw, 1.0, 2.0);
        CGDisplayModeRelease(mode);
      }
    }
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
    SCStreamConfiguration *cfg = [SCStreamConfiguration new];
    cfg.sourceRect = local;
    cfg.width = std::max<size_t>(1, (size_t)std::llround(local.size.width * scale));
    cfg.height = std::max<size_t>(1, (size_t)std::llround(local.size.height * scale));
    cfg.showsCursor = NO;
    if (CGImageRef cropped = CaptureSckOnce(filter, cfg)) return cropped;
    if (g_locked) return nullptr;
    // Fallback: macOS 15+ initWithDesktopIndependentWindow + sourceRect may return nil; capture full window and crop.
    SCStreamConfiguration *fullCfg = [SCStreamConfiguration new];
    fullCfg.width = std::max<size_t>(1, (size_t)std::llround(wf.size.width * scale));
    fullCfg.height = std::max<size_t>(1, (size_t)std::llround(wf.size.height * scale));
    fullCfg.showsCursor = NO;
    CGImageRef fullImg = CaptureSckOnce(filter, fullCfg);
    if (!fullImg) return nullptr;
    CGRect pxCrop = CGRectZero;
    CGImageRef cropped = screen_pointer::ComputePixelCropRect(wf, b, CGImageGetWidth(fullImg), CGImageGetHeight(fullImg), &pxCrop)
        ? CGImageCreateWithImageInRect(fullImg, pxCrop) : nullptr;
    CGImageRelease(fullImg);
    return cropped;
  }
  return nullptr;
}
CGImageRef DownsampleImage(CGImageRef src, size_t w, size_t h) {
  CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(nullptr, w, h, 8, 0, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGColorSpaceRelease(rgb);
  if (!ctx) return nullptr;
  CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
  CGContextDrawImage(ctx, CGRectMake(0, 0, (double)w, (double)h), src);
  CGImageRef out = CGBitmapContextCreateImage(ctx);
  CGContextRelease(ctx);
  return out;
}
NSMutableData *EncodePngData(CGImageRef img) {
  NSMutableData *d = [NSMutableData data];
  if (CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)d, CFSTR("public.png"), 1, nullptr)) {
    CGImageDestinationAddImage(dst, img, nullptr);
    CGImageDestinationFinalize(dst);
    CFRelease(dst);
  }
  return d;
}
std::string CropPng(uint32_t wid, CGRect b, std::string *reasonOut = nullptr) {
  if (!wid) { if (reasonOut) *reasonOut = "crop_failed"; return ""; }
  if (!CGPreflightScreenCaptureAccess()) { if (reasonOut) *reasonOut = "no_screen_recording"; return ""; }
  CGImageRef img = CGWindowListCreateImage(b, kCGWindowListOptionIncludingWindow, wid, kCGWindowImageBoundsIgnoreFraming);
  if (!img) img = CaptureWithScreenCaptureKit(wid, b);
  if (!img || g_locked) {
    if (img) CGImageRelease(img);
    if (reasonOut) *reasonOut = g_locked ? "locked" : "crop_failed";
    return "";
  }
  constexpr size_t kMaxPngBytes = 4 * 1024 * 1024;
  NSMutableData *d = EncodePngData(img);
  for (int attempt = 0; d.length > kMaxPngBytes && attempt < 3 && !g_locked; ++attempt) {
    size_t nw = 0, nh = 0;
    if (!screen_pointer::ComputeHalfSize(CGImageGetWidth(img), CGImageGetHeight(img), &nw, &nh)) break;
    CGImageRef scaled = DownsampleImage(img, nw, nh);
    if (!scaled) break;
    CGImageRelease(img);
    img = scaled;
    d = EncodePngData(img);
  }
  CGImageRelease(img);
  if (!g_locked && d.length > 0 && d.length <= kMaxPngBytes) return std::string([[d base64EncodedStringWithOptions:0] UTF8String] ?: "");
  if (reasonOut) *reasonOut = g_locked ? "locked" : "crop_failed";
  return "";
}
bool WindowVisibleForPid(pid_t pid, uint32_t wid) {
  NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid));
  for (NSDictionary *d in list) {
    if ([d[(id)kCGWindowNumber] unsignedIntValue] != wid) continue;
    if ([d[(id)kCGWindowOwnerPID] intValue] != pid) return false;
    if ([d[(id)kCGWindowLayer] intValue] != 0) return false;
    NSNumber *onscreen = d[(id)kCGWindowIsOnscreen];
    if (onscreen && ![onscreen boolValue]) return false;
    CGRect b = CGRectZero;
    if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(id)kCGWindowBounds], &b)) return false;
    NSNumber *alpha = d[(id)kCGWindowAlpha];
    double a = alpha ? [alpha doubleValue] : 1.0;
    return screen_pointer::IsVisibleWindow(b, a);
  }
  return false;
}
screen_pointer::AxWindowAttrState ReadAxWindowAttr(AXUIElementRef appAx, CFStringRef attr,
                                                   CGWindowID *widOut, id __autoreleasing *winOut = nullptr) {
  if (widOut) *widOut = 0;
  if (winOut) *winOut = nil;
  CFTypeRef rawWin = nullptr;
  AXError attrErr = AXUIElementCopyAttributeValue(appAx, attr, &rawWin);
  id winObj = CFBridgingRelease(rawWin);
  AXUIElementRef el = (attrErr == kAXErrorSuccess) ? Element(winObj) : nullptr;
  CGWindowID wid = 0;
  AXError getWinErr = (el && _AXUIElementGetWindow) ? _AXUIElementGetWindow(el, &wid) : kAXErrorFailure;
  auto state = screen_pointer::ClassifyAxWindowAttr(
      (int32_t)attrErr, el != nullptr, _AXUIElementGetWindow != nullptr, (int32_t)getWinErr);
  if (state == screen_pointer::AxWindowAttrState::Resolved) {
    if (widOut) *widOut = wid;
    if (winOut) *winOut = winObj;
  }
  return state;
}
screen_pointer::FocusedWindowCheck InspectFocusedWindow(
    AXUIElementRef appAx, uint32_t expectedWid, id __autoreleasing *mainWinOut = nullptr) {
  if (mainWinOut) *mainWinOut = nil;
  if (!appAx || !_AXUIElementGetWindow) return screen_pointer::FocusedWindowCheck::Mismatch;
  CGWindowID focusedWid = 0, mainWid = 0;
  auto focusedState = ReadAxWindowAttr(appAx, kAXFocusedWindowAttribute, &focusedWid);
  auto mainState = screen_pointer::AxWindowAttrState::Absent;
  id mainWinObj = nil;
  if (focusedState == screen_pointer::AxWindowAttrState::Absent) {
    mainState = ReadAxWindowAttr(appAx, kAXMainWindowAttribute, &mainWid, &mainWinObj);
  }
  auto check = screen_pointer::ClassifyFocusedWindow(focusedState, focusedWid, mainState, mainWid, expectedWid);
  if (check == screen_pointer::FocusedWindowCheck::MainMatchesNeedsKey && mainWinOut) {
    *mainWinOut = mainWinObj;
  }
  return check;
}
bool FocusedWindowMatches(AXUIElementRef appAx, uint32_t expectedWid) {
  return screen_pointer::IsFocusedWindowReadyForPaste(InspectFocusedWindow(appAx, expectedWid));
}
void SetAxTimeout(AXUIElementRef el) {
  if (el) AXUIElementSetMessagingTimeout(el, 0.25f);
}
bool ReadElementBounds(AXUIElementRef el, CGRect *out) {
  if (!el || g_locked) return false;
  SetAxTimeout(el);
  NSArray *a = Read(el, @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, (id)kAXPositionAttribute, (id)kAXSizeAttribute]);
  return a && Rect(a, out);
}
screen_pointer::EditableAxSnapshot ParseEditableAxSnapshot(NSArray *a) {
  screen_pointer::EditableAxSnapshot snap;
  if (!a || a.count != 3) return snap;
  if ([a[0] isKindOfClass:NSNumber.class]) {
    snap.hasCharCount = true;
    snap.charCount = [(NSNumber *)a[0] longLongValue];
  }
  auto rangeVal = (__bridge AXValueRef)a[1];
  CFRange range = CFRangeMake(0, 0);
  if (rangeVal && CFGetTypeID(rangeVal) == AXValueGetTypeID() &&
      AXValueGetValue(rangeVal, kAXValueTypeCFRange, &range)) {
    snap.hasSelectionRange = true;
    snap.selLocation = range.location;
    snap.selLength = range.length;
  }
  if (NSString *val = Text(a[2])) {
    NSData *utf8 = [val dataUsingEncoding:NSUTF8StringEncoding];
    snap.hasValue = true;
    snap.valueLen = utf8 ? utf8.length : 0;
    const char *bytes = (utf8 && snap.valueLen > 0 && utf8.bytes) ? (const char *)utf8.bytes : "";
    snap.valueHash = screen_pointer::Fnv1a64(std::string_view(bytes, snap.valueLen));
  }
  snap.readable = snap.hasCharCount || snap.hasSelectionRange || snap.hasValue;
  return snap;
}
screen_pointer::EditableAxSnapshot CaptureEditableAxSnapshot(AXUIElementRef el) {
  if (!el || g_locked) return {};
  SetAxTimeout(el);
  return ParseEditableAxSnapshot(
      Read(el, @[(id)kAXNumberOfCharactersAttribute, (id)kAXSelectedTextRangeAttribute, (id)kAXValueAttribute]));
}
// Post-Cmd+V confirmation snapshot: ignores session cancellation (g_locked) so canceling a session
// after Cmd+V has already been posted does not blind mutation detection and restore the old clipboard early.
screen_pointer::EditableAxSnapshot CapturePostPasteAxSnapshot(AXUIElementRef el) {
  if (!el || IsLocked()) return {};
  SetAxTimeout(el);
  NSArray *keys = @[(id)kAXNumberOfCharactersAttribute, (id)kAXSelectedTextRangeAttribute, (id)kAXValueAttribute];
  CFArrayRef values = nullptr;
  if (AXUIElementCopyMultipleAttributeValues(el, (__bridge CFArrayRef)keys, 0, &values) != kAXErrorSuccess || !values) {
    return {};
  }
  NSArray *a = CFBridgingRelease(values);
  return ParseEditableAxSnapshot(a);
}
bool ProtectedContentAttr(AXUIElementRef el, id v) {
  if (v == (__bridge id)kCFBooleanFalse) return false;
  if (v == NSNull.null) {
    // Parity with Pion pt_optional: NSNull from batch read must be verified via single-attribute read.
    CFTypeRef raw = nullptr;
    AXError err = AXUIElementCopyAttributeValue(el, CFSTR("AXProtectedContent"), &raw);
    if (screen_pointer::IsBenignAbsentAxError((int32_t)err)) return false;
    if (err != kAXErrorSuccess) return true;
    bool isProtected = (raw != nullptr && raw != kCFBooleanFalse);
    if (raw) CFRelease(raw);
    return isProtected;
  }
  return !OptionalEmpty(v);
}
enum class ElementIdentityResult { Matches, Different, RefStale };
ElementIdentityResult CheckElementIdentityWithRef(AXUIElementRef el, AXUIElementRef editableEl,
                                                  AXUIElementRef refTarget, bool matchedInElAncestors,
                                                  uint64_t deadlineNs) {
  if (!refTarget) return ElementIdentityResult::Matches;
  if (matchedInElAncestors || CFEqual(el, refTarget) || (editableEl && CFEqual(editableEl, refTarget))) {
    return ElementIdentityResult::Matches;
  }
  // Walk refTarget's ancestors (up to 32) to allow refTarget being a child of el/editableEl,
  // and detect whether refTarget itself has gone stale (kAXErrorInvalidUIElement).
  NSArray *keys = @[(id)kAXRoleAttribute, (id)kAXParentAttribute];
  id cur = (__bridge id)refTarget;
  for (int depth = 0; depth < 32 && Element(cur); ++depth) {
    if (deadlineNs != 0 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadlineNs) {
      return ElementIdentityResult::Different;
    }
    AXUIElementRef curEl = Element(cur);
    SetAxTimeout(curEl);
    AXError readErr = kAXErrorSuccess;
    NSArray *a = Read(curEl, keys, &readErr);
    if (!a) {
      return (depth == 0 && readErr == kAXErrorInvalidUIElement)
                 ? ElementIdentityResult::RefStale
                 : ElementIdentityResult::Different;
    }
    NSString *role = Text(a[0]);
    if (!role) {
      if (depth == 0) {
        AXError attrErr = kAXErrorSuccess;
        auto ax = (__bridge AXValueRef)a[0];
        if (ax && CFGetTypeID(ax) == AXValueGetTypeID() &&
            AXValueGetValue(ax, kAXValueTypeAXError, &attrErr) &&
            attrErr == kAXErrorInvalidUIElement) {
          return ElementIdentityResult::RefStale;
        }
      }
      return ElementIdentityResult::Different;
    }
    if ([role isEqual:@"AXWindow"] || [role isEqual:@"AXApplication"]) break;
    id next = a[1];
    AXUIElementRef nextEl = Element(next);
    if (!nextEl) break;
    if (CFEqual(nextEl, el) || (editableEl && CFEqual(nextEl, editableEl))) {
      return ElementIdentityResult::Matches;
    }
    cur = next;
  }
  return ElementIdentityResult::Different;
}
bool ValidateEditableElement(AXUIElementRef el, uint32_t expectedWid, CGRect expectedBounds,
                             const std::string &bid, AXUIElementRef refTarget, bool allowStaleRef,
                             uint64_t deadlineNs, std::string &errorOut, id *editableOut,
                             AXError *axErrOut = nullptr) {
  if (editableOut) *editableOut = nil;
  if (axErrOut) *axErrOut = kAXErrorSuccess;
  if (!el || g_locked) {
    errorOut = g_locked ? "locked" : "target_not_editable";
    return false;
  }
  SetAxTimeout(el);
  CGWindowID axw = 0;
  AXError getWinErr = _AXUIElementGetWindow ? _AXUIElementGetWindow(el, &axw) : kAXErrorFailure;
  if (axErrOut) *axErrOut = getWinErr;
  if (!_AXUIElementGetWindow || getWinErr != kAXErrorSuccess || axw != expectedWid) {
    errorOut = (allowStaleRef && deadlineNs != 0 && getWinErr == kAXErrorCannotComplete)
                   ? "transient_window"
                   : "window_changed";
    return false;
  }
  NSArray *guard = @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, @"AXProtectedContent", (id)kAXParentAttribute];
  id cur = (__bridge id)el, editableEl = nil;
  bool safe = false, hitWindow = false, matchedRef = false;
  for (int depth = 0; depth < 128 && Element(cur); ++depth) {
    if (deadlineNs != 0 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadlineNs) {
      errorOut = "transient_ax";
      return false;
    }
    AXUIElementRef curEl = Element(cur);
    SetAxTimeout(curEl);
    AXError readErr = kAXErrorSuccess;
    NSArray *a = Read(curEl, guard, &readErr);
    if (depth == 0 && axErrOut && readErr != kAXErrorSuccess) *axErrOut = readErr;
    if (!a) {
      if (g_locked) { errorOut = "locked"; return false; }
      errorOut = (readErr == kAXErrorCannotComplete) ? "transient_ax" : "protected_target";
      return false;
    }
    if (Protected(a) || ProtectedContentAttr(curEl, a[2])) {
      errorOut = g_locked ? "locked" : "protected_target";
      return false;
    }
    NSString *name = a[0];
    if ([name isEqual:@"AXApplication"]) { safe = true; break; }
    if ([name isEqual:@"AXWindow"]) hitWindow = true;
    if (!hitWindow) {
      if (refTarget && CFEqual(curEl, refTarget)) matchedRef = true;
      if (!editableEl) {
        NSString *sub = Text(a[1]);
        std::string nameStr = name.UTF8String ?: "";
        std::string subStr = sub ? (sub.UTF8String ?: "") : "";
        if (depth == 0 || screen_pointer::IsEditableRole(nameStr, subStr) || [name isEqual:@"AXWebArea"]) {
          if (CheckElementEditable(curEl, name, sub, false, false, bid)) editableEl = cur;
        }
      }
    }
    if ([name isEqual:@"AXWindow"] && OptionalEmpty(a[3])) { safe = true; break; }
    cur = a[3];
  }
  if (!safe || g_locked) {
    errorOut = g_locked ? "locked" : "protected_target";
    return false;
  }
  if (!editableEl) {
    errorOut = "target_not_editable";
    return false;
  }
  CGRect elRect = CGRectZero, editableRect = CGRectZero;
  bool boundsMatch =
      (ReadElementBounds(el, &elRect) &&
       screen_pointer::FocusedBoundsMatchesTarget(elRect, expectedBounds)) ||
      (Element(editableEl) != el &&
       ReadElementBounds(Element(editableEl), &editableRect) &&
       screen_pointer::FocusedBoundsMatchesTarget(editableRect, expectedBounds));
  if (!boundsMatch) {
    errorOut = "target_not_editable";
    return false;
  }
  if (refTarget) {
    auto idRes = CheckElementIdentityWithRef(el, Element(editableEl), refTarget, matchedRef, deadlineNs);
    if (idRes == ElementIdentityResult::Different ||
        (idRes == ElementIdentityResult::RefStale && !allowStaleRef)) {
      errorOut = allowStaleRef ? "target_not_editable" : "window_changed";
      return false;
    }
  }
  if (editableOut) *editableOut = editableEl;
  return true;
}
bool VerifyFocusedElementEditable(AXUIElementRef appAx, uint32_t expectedWid, CGRect expectedBounds,
                                  const std::string &bid, AXUIElementRef refTarget, bool allowStaleRef,
                                  uint64_t deadlineNs, std::string &errorOut, id *editableOut) {
  if (editableOut) *editableOut = nil;
  CFTypeRef rawFocused = nullptr;
  AXError err = AXUIElementCopyAttributeValue(appAx, kAXFocusedUIElementAttribute, &rawFocused);
  id focused = CFBridgingRelease(rawFocused);
  if (err != kAXErrorSuccess || !Element(focused)) {
    errorOut = (err == kAXErrorCannotComplete) ? "transient_ax" : "target_not_editable";
    return false;
  }
  return ValidateEditableElement(Element(focused), expectedWid, expectedBounds, bid,
                                 refTarget, allowStaleRef, deadlineNs, errorOut, editableOut);
}
enum class FocusCandidateStatus { Focused, Stale, Rejected };
FocusCandidateStatus TryFocusCandidate(AXUIElementRef candidate, uint32_t expectedWid,
                                       CGRect expectedBounds, const std::string &bid,
                                       uint64_t deadlineNs) {
  if (!candidate || g_locked) return FocusCandidateStatus::Rejected;
  std::string err;
  AXError axErr = kAXErrorSuccess;
  if (!ValidateEditableElement(candidate, expectedWid, expectedBounds, bid,
                               nullptr, true, deadlineNs, err, nullptr, &axErr)) {
    return (!g_locked && axErr == kAXErrorInvalidUIElement)
               ? FocusCandidateStatus::Stale
               : FocusCandidateStatus::Rejected;
  }
  SetAxTimeout(candidate);
  AXError setErr = AXUIElementSetAttributeValue(candidate, kAXFocusedAttribute, kCFBooleanTrue);
  if (setErr == kAXErrorSuccess) return FocusCandidateStatus::Focused;
  return (!g_locked && setErr == kAXErrorInvalidUIElement)
             ? FocusCandidateStatus::Stale
             : FocusCandidateStatus::Rejected;
}
bool TryFocusPickedTarget(AXUIElementRef appAx, pid_t pid, uint32_t expectedWid,
                          CGRect expectedBounds, const std::string &bid, uint64_t deadlineNs) {
  if (picker.fillPid == pid && picker.fillWid == expectedWid && Element(picker.fillTarget)) {
    FocusCandidateStatus st = TryFocusCandidate(Element(picker.fillTarget), expectedWid, expectedBounds, bid, deadlineNs);
    if (st == FocusCandidateStatus::Focused) return true;
    // Only fall back to position hit-test if the saved AX element specifically went stale.
    if (st == FocusCandidateStatus::Rejected) return false;
  }
  if (expectedBounds.size.width > 1.0 && expectedBounds.size.height > 1.0) {
    AXUIElementRef raw = nullptr;
    if (AXUIElementCopyElementAtPosition(appAx, CGRectGetMidX(expectedBounds), CGRectGetMidY(expectedBounds), &raw) == kAXErrorSuccess && raw) {
      id candidate = CFBridgingRelease(raw);
      return TryFocusCandidate(Element(candidate), expectedWid, expectedBounds, bid, deadlineNs) == FocusCandidateStatus::Focused;
    }
  }
  return false;
}
struct SavedPasteboardItem {
  std::vector<std::pair<NSString *, NSData *>> entries;
};
bool RestorePasteboardItems(NSPasteboard *pb, const std::vector<SavedPasteboardItem> &saved) {
  NSMutableArray<NSPasteboardItem *> *restored = [NSMutableArray arrayWithCapacity:saved.size()];
  for (const auto &s : saved) {
    NSPasteboardItem *item = [NSPasteboardItem new];
    for (const auto &[type, data] : s.entries) {
      [item setData:data forType:type];
    }
    [restored addObject:item];
  }
  [pb clearContents];
  if (restored.count > 0) {
    NSString *marker = [[NSString alloc] initWithBytes:screen_pointer::kInternalClipboardRestoreType.data() length:screen_pointer::kInternalClipboardRestoreType.size() encoding:NSUTF8StringEncoding];
    if (marker) [restored[0] setData:[NSData data] forType:marker];
    return [pb writeObjects:restored] ? true : false;
  }
  return true;
}
// Race-free main-thread execution with atomic claim handoff: a timed-out closure can never run mid-paste.
enum MainExecPhase : int { kMainExecPending = 0, kMainExecClaimed = 1, kMainExecTimedOut = 2 };
template <typename Fn>
bool RunOnMainWithTimeout(Fn &&fn, int64_t timeoutMs = 250) {
  if ([NSThread isMainThread]) return fn();
  struct MainExecState {
    std::atomic<int> phase{kMainExecPending};
    std::atomic<bool> ok{false};
  };
  auto state = std::make_shared<MainExecState>();
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  if (!sem) return false;
  auto work = std::make_shared<std::decay_t<Fn>>(std::forward<Fn>(fn));
  dispatch_async(dispatch_get_main_queue(), ^{
    @autoreleasepool {
      int expected = kMainExecPending;
      if (state->phase.compare_exchange_strong(expected, kMainExecClaimed, std::memory_order_acq_rel)) {
        state->ok.store((*work)(), std::memory_order_release);
      }
    }
    dispatch_semaphore_signal(sem);
  });
  if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, timeoutMs * NSEC_PER_MSEC)) == 0) {
    return state->ok.load(std::memory_order_acquire);
  }
  int expected = kMainExecPending;
  if (state->phase.compare_exchange_strong(expected, kMainExecTimedOut, std::memory_order_acq_rel)) {
    return false;
  }
  // Main thread already claimed the task right before the deadline; wait briefly so it finishes cleanly.
  if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC)) == 0) {
    return state->ok.load(std::memory_order_acquire);
  }
  return false;
}
std::string FillAbortReason(const std::atomic<uint64_t> *currentGen, uint64_t expectedGen) {
  if (IsLocked()) { g_locked = true; return "locked"; }
  if (currentGen && currentGen->load(std::memory_order_acquire) != expectedGen) return "window_changed";
  if (g_locked) return "locked";
  return "";
}
struct ClipboardSnapshot {
  NSPasteboard *pb = nil;
  NSInteger initialCount = 0;
  std::vector<SavedPasteboardItem> saved;
};
bool SnapshotClipboard(ClipboardSnapshot &out, std::string &errorOut) {
  out.pb = [NSPasteboard generalPasteboard];
  out.initialCount = out.pb.changeCount;
  NSArray<NSPasteboardItem *> *items = out.pb.pasteboardItems ?: @[];
  for (NSPasteboardItem *item in items) {
    for (NSPasteboardType type in item.types) {
      std::string t = type.UTF8String ?: "";
      if (screen_pointer::IsInternalClipboardRestoreType(t)) continue;
      if (screen_pointer::IsSensitivePasteboardType(t)) {
        errorOut = "clipboard_sensitive";
        return false;
      }
    }
  }
  out.saved.clear();
  out.saved.reserve(items.count);
  size_t totalBytes = 0;
  for (NSPasteboardItem *item in items) {
    SavedPasteboardItem s;
    for (NSPasteboardType type in item.types) {
      std::string t = type.UTF8String ?: "";
      if (screen_pointer::IsInternalClipboardRestoreType(t)) continue;
      NSData *data = [item dataForType:type];
      if (!data) continue;
      totalBytes += data.length;
      if (totalBytes > screen_pointer::kMaxClipboardSnapshotBytes) {
        errorOut = "clipboard_too_large";
        return false;
      }
      s.entries.push_back({[type copy], [data copy]});
    }
    if (!s.entries.empty()) out.saved.push_back(std::move(s));
  }
  if (out.pb.changeCount != out.initialCount) {
    errorOut = "clipboard_changed";
    return false;
  }
  return true;
}
bool YieldSelfNonActivatingPanelsOnMain(const std::atomic<uint64_t> *currentGen, uint64_t expectedGen) {
  if (!FillAbortReason(currentGen, expectedGen).empty()) return false;
  // Two-phase yield prevents A->B->A key ping-pong across multiple non-activating panels.
  const NSUInteger maxPasses = std::max<NSUInteger>([NSApp windows].count, 4);
  std::vector<std::pair<NSWindow *, NSWindowAnimationBehavior>> yielded;
  for (NSUInteger pass = 0; pass < maxPasses; ++pass) {
    if (!FillAbortReason(currentGen, expectedGen).empty()) break;
    NSWindow *kw = [NSApp keyWindow];
    if (!kw) break;
    bool seen = false;
    for (const auto &entry : yielded) {
      if (entry.first == kw) { seen = true; break; }
    }
    if (seen) break;
    bool isNonActivating = ([kw styleMask] & NSWindowStyleMaskNonactivatingPanel) != 0;
    if (!screen_pointer::ShouldYieldSelfKeyWindowForExternalFill([kw isVisible], [kw isKeyWindow], isNonActivating)) {
      break;
    }
    yielded.push_back({kw, [kw animationBehavior]});
    [kw setAnimationBehavior:NSWindowAnimationBehaviorNone];
    [kw orderOut:nil];
  }
  const bool aborted = !FillAbortReason(currentGen, expectedGen).empty();
  NSArray<NSWindow *> *liveWindows = [NSApp windows];
  for (size_t i = 0; i < yielded.size(); ++i) {
    NSWindow *w = yielded[i].first;
    const NSWindowAnimationBehavior prevBehavior = yielded[i].second;
    // Point-to-Ask dismisses panels by hiding rather than closing (they remain in liveWindows).
    // On abort, skip re-showing yielded[0] (the Point-to-Ask panel that initiated yield) while
    // still restoring any unrelated secondary panels that also gave up key focus.
    if ([liveWindows containsObject:w]) {
      if ((!aborted || i > 0) && ![w isVisible]) [w orderFrontRegardless];
      [w setAnimationBehavior:prevBehavior];
    }
  }
  if (aborted) return false;
  NSWindow *kw = [NSApp keyWindow];
  if (!kw) return true;
  bool kwNonActivating = ([kw styleMask] & NSWindowStyleMaskNonactivatingPanel) != 0;
  return !screen_pointer::ShouldYieldSelfKeyWindowForExternalFill([kw isVisible], [kw isKeyWindow], kwNonActivating);
}
bool ActivateSelfWindowOnMain(uint32_t wid, const std::atomic<uint64_t> *currentGen, uint64_t expectedGen) {
  if (!FillAbortReason(currentGen, expectedGen).empty()) return false;
  NSArray<NSWindow *> *wins = [[NSApp windows] copy];
  for (NSWindow *w in wins) {
    if ([w windowNumber] == (NSInteger)wid && [w isVisible] && ![w isMiniaturized] &&
        [w isOnActiveSpace] && [w level] == NSNormalWindowLevel) {
      [w makeKeyAndOrderFront:nil];
      break;
    }
  }
  NSWindow *kw = [NSApp keyWindow];
  return kw != nil && [kw windowNumber] == (NSInteger)wid;
}
bool HandoffFocusToTarget(NSRunningApplication *runningApp, pid_t pid, uint32_t wid,
                          const std::atomic<uint64_t> *currentGen, uint64_t expectedGen,
                          std::string &errorOut) {
  const bool isSelf = (pid == getpid());
  if (!isSelf) {
    if (!RunOnMainWithTimeout([currentGen, expectedGen]() {
          return YieldSelfNonActivatingPanelsOnMain(currentGen, expectedGen);
        })) {
      std::string abortErr = FillAbortReason(currentGen, expectedGen);
      errorOut = abortErr.empty() ? "window_changed" : std::move(abortErr);
      return false;
    }
    if (std::string abortErr = FillAbortReason(currentGen, expectedGen); !abortErr.empty()) {
      errorOut = std::move(abortErr);
      return false;
    }
  }
  const bool wasFrontmost = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == pid;
  if (!isSelf || !wasFrontmost) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [runningApp activateWithOptions:NSApplicationActivateIgnoringOtherApps];
#pragma clang diagnostic pop
  }
  if (!wasFrontmost) {
    const uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 400000000ULL;
    while (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid &&
           clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline) {
      if (std::string abortErr = FillAbortReason(currentGen, expectedGen); !abortErr.empty()) {
        errorOut = std::move(abortErr);
        return false;
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
  }
  if (std::string abortErr = FillAbortReason(currentGen, expectedGen); !abortErr.empty()) {
    errorOut = std::move(abortErr);
    return false;
  }
  if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid) {
    errorOut = "app_not_frontmost";
    return false;
  }
  if (isSelf && !RunOnMainWithTimeout([wid, currentGen, expectedGen]() {
        return ActivateSelfWindowOnMain(wid, currentGen, expectedGen);
      })) {
    std::string abortErr = FillAbortReason(currentGen, expectedGen);
    errorOut = abortErr.empty() ? "window_changed" : std::move(abortErr);
    return false;
  }
  return true;
}
bool PollEditableTarget(AXUIElementRef appAx, pid_t pid, uint32_t wid, CGRect expectedBounds,
                        const std::string &bid, AXUIElementRef savedTarget,
                        const std::atomic<uint64_t> *currentGen, uint64_t expectedGen,
                        uint64_t deadlineNs, bool allowRaiseMain, bool &raisedMain,
                        screen_pointer::FocusedWindowCheck &lastWinCheckOut,
                        id __autoreleasing *editableOut, std::string &errorOut) {
  *editableOut = nil;
  id verifiedEditable = nil;
  std::string focusErr = "target_not_editable";
  for (;;) {
    bool matched = false, hardFail = false;
    @autoreleasepool {
      if (std::string abortErr = FillAbortReason(currentGen, expectedGen); !abortErr.empty()) {
        errorOut = std::move(abortErr);
        hardFail = true;
      } else if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid) {
        errorOut = "app_not_frontmost";
        hardFail = true;
      } else {
        id mainWinToRaise = nil;
        lastWinCheckOut = InspectFocusedWindow(appAx, wid, allowRaiseMain ? &mainWinToRaise : nullptr);
        if (lastWinCheckOut == screen_pointer::FocusedWindowCheck::Mismatch) {
          errorOut = "window_changed";
          hardFail = true;
        } else if (screen_pointer::IsFocusedWindowTransient(lastWinCheckOut)) {
          focusErr = "window_changed";
        } else {
          if (allowRaiseMain &&
              lastWinCheckOut == screen_pointer::FocusedWindowCheck::MainMatchesNeedsKey &&
              pid != getpid() && !raisedMain && Element(mainWinToRaise)) {
            SetAxTimeout(Element(mainWinToRaise));
            AXUIElementPerformAction(Element(mainWinToRaise), kAXRaiseAction);
            raisedMain = true;
          }
          id localEditable = nil;
          const uint64_t walkDeadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 250000000ULL;
          if (VerifyFocusedElementEditable(appAx, wid, expectedBounds, bid,
                                           savedTarget, /*allowStaleRef=*/true, walkDeadline,
                                           focusErr, &localEditable)) {
            verifiedEditable = localEditable;
            matched = true;
          } else if (focusErr != "target_not_editable" &&
                     focusErr != "transient_ax" &&
                     focusErr != "transient_window") {
            errorOut = focusErr;
            hardFail = true;
          }
        }
      }
    }
    if (hardFail) return false;
    if (matched) {
      *editableOut = verifiedEditable;
      return true;
    }
    if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadlineNs) {
      errorOut = (focusErr == "transient_ax")
                     ? "protected_target"
                     : ((focusErr == "transient_window")
                            ? "window_changed"
                            : (focusErr.empty() ? "target_not_editable" : focusErr));
      return false;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
}
bool ConvergeEditableTarget(AXUIElementRef appAx, pid_t pid, uint32_t wid, CGRect expectedBounds,
                            const std::string &bid, const std::atomic<uint64_t> *currentGen,
                            uint64_t expectedGen, id __autoreleasing *editableOut,
                            std::string &errorOut) {
  *editableOut = nil;
  const bool hasSavedTarget = (picker.fillPid == pid && picker.fillWid == wid);
  AXUIElementRef savedTarget = hasSavedTarget ? Element(picker.fillTarget) : nullptr;
  bool raisedMain = false;
  auto lastWinCheck = screen_pointer::FocusedWindowCheck::Mismatch;
  std::string focusErr = "target_not_editable";

  // Phase A: Wall-clock bounded native focus settle (250 ms) after key-window handoff.
  const uint64_t nativeDeadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 250000000ULL;
  if (PollEditableTarget(appAx, pid, wid, expectedBounds, bid, savedTarget, currentGen, expectedGen,
                         nativeDeadline, /*allowRaiseMain=*/true, raisedMain, lastWinCheck,
                         editableOut, focusErr)) {
    return true;
  }

  // Phase B: Bounded explicit AX refocus fallback (200 ms) only if we have saved pick state and target window matched.
  if (hasSavedTarget && focusErr == "target_not_editable" &&
      screen_pointer::IsFocusedWindowReadyForPaste(lastWinCheck)) {
    const uint64_t refocusDeadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 200000000ULL;
    if (TryFocusPickedTarget(appAx, pid, wid, expectedBounds, bid, refocusDeadline)) {
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
      if (PollEditableTarget(appAx, pid, wid, expectedBounds, bid, savedTarget, currentGen, expectedGen,
                             refocusDeadline, /*allowRaiseMain=*/false, raisedMain, lastWinCheck,
                             editableOut, focusErr)) {
        return true;
      }
    }
  }

  errorOut = focusErr.empty() ? "target_not_editable" : focusErr;
  return false;
}
FillResult ExecuteSafePaste(const ClipboardSnapshot &clip, AXUIElementRef appAx,
                            AXUIElementRef verifiedEditable, pid_t pid, uint32_t wid,
                            CGRect expectedBounds, const std::string &bid, const std::string &text,
                            const std::atomic<uint64_t> *currentGen, uint64_t expectedGen) {
  if (std::string abortErr = FillAbortReason(currentGen, expectedGen); !abortErr.empty()) {
    return {false, false, std::move(abortErr)};
  }
  NSString *nsText = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
  if (nsText == nil) return {false, false, "write_failed"};
  if (clip.pb.changeCount != clip.initialCount) return {false, false, "clipboard_changed"};
  if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid) {
    return {false, false, "app_not_frontmost"};
  }

  NSInteger cleared = [clip.pb clearContents];
  if (cleared != clip.initialCount + 1) return {false, false, "clipboard_changed"};

  NSInteger ownedCount = cleared;
  auto restoreIfOwned = [&]() -> bool {
    if (!screen_pointer::CanRestoreClipboard(ownedCount, clip.pb.changeCount)) return false;
    return RestorePasteboardItems(clip.pb, clip.saved);
  };

  NSPasteboardItem *tempItem = [NSPasteboardItem new];
  [tempItem setString:nsText forType:NSPasteboardTypeString];
  [tempItem setData:[NSData data] forType:@"org.nspasteboard.TransientType"];
  [tempItem setData:[NSData data] forType:@"org.nspasteboard.AutoGeneratedType"];
  BOOL wrote = [clip.pb writeObjects:@[tempItem]];
  if (!wrote) {
    bool restored = restoreIfOwned();
    return {false, restored, "write_failed"};
  }
  ownedCount = clip.pb.changeCount;
  if (ownedCount != cleared) return {false, false, "clipboard_changed"};

  // Final TOCTOU check immediately before posting ⌘V (never Enter/Return):
  // verify generation/lock, frontmost app, target window, exact focused element identity,
  // fresh pre-paste AX snapshot, and selection safety.
  if (std::string abortErr = FillAbortReason(currentGen, expectedGen); !abortErr.empty()) {
    bool restored = restoreIfOwned();
    return {false, restored, std::move(abortErr)};
  }
  if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid ||
      !FocusedWindowMatches(appAx, wid)) {
    bool restored = restoreIfOwned();
    return {false, restored, "window_changed"};
  }
  const uint64_t finalDeadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 250000000ULL;
  std::string focusErr;
  id finalEditable = nil;
  if (!VerifyFocusedElementEditable(appAx, wid, expectedBounds, bid,
                                    verifiedEditable, /*allowStaleRef=*/false, finalDeadline,
                                    focusErr, &finalEditable) ||
      !Element(finalEditable)) {
    bool restored = restoreIfOwned();
    std::string finalErr = (focusErr == "transient_ax") ? "protected_target"
                                                        : (focusErr.empty() ? "window_changed" : focusErr);
    return {false, restored, std::move(finalErr)};
  }
  screen_pointer::EditableAxSnapshot beforeSnap = CaptureEditableAxSnapshot(Element(finalEditable));
  if (!beforeSnap.readable) {
    bool restored = restoreIfOwned();
    return {false, restored, "target_not_editable"};
  }
  if (picker.fillPid == pid && picker.fillWid == wid) {
    if (!screen_pointer::RefocusedSelectionSafe(
            picker.fillHadSelection, picker.fillHasSelectionRange,
            picker.fillSelLocation, picker.fillSelLength,
            beforeSnap.hasSelectionRange, beforeSnap.selLocation, beforeSnap.selLength)) {
      bool restored = restoreIfOwned();
      return {false, restored, "target_not_editable"};
    }
  }
  if (std::string abortErr = FillAbortReason(currentGen, expectedGen); !abortErr.empty()) {
    bool restored = restoreIfOwned();
    return {false, restored, std::move(abortErr)};
  }
  if (clip.pb.changeCount != ownedCount) return {false, false, "clipboard_changed"};

  // Commit point: once ⌘V is posted, never shorten the clipboard-hold window on session cancellation
  // or the target app may read the user's restored old clipboard instead of the pasted reply.
  constexpr CGKeyCode kAnsiVKeyCode = 9;
  CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
  CGEventRef down = CGEventCreateKeyboardEvent(source, kAnsiVKeyCode, true);
  CGEventRef up = CGEventCreateKeyboardEvent(source, kAnsiVKeyCode, false);
  if (source) CFRelease(source);
  if (!down || !up) {
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    bool restored = restoreIfOwned();
    return {false, restored, "paste_failed"};
  }
  CGEventSetFlags(down, kCGEventFlagMaskCommand);
  CGEventSetFlags(up, kCGEventFlagMaskCommand);
  CGEventPostToPid(pid, down);
  CGEventPostToPid(pid, up);
  CFRelease(down);
  CFRelease(up);

  // Poll AX snapshot on the same verified element up to 1500 ms (matching safe-paste-and-toctou.ts
  // DRAFT_CONFIRM_WINDOW_MS) to confirm the paste actually mutated the target before restoring the clipboard.
  const uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 1500000000ULL;
  bool mutated = false;
  bool hitScreenLock = false;
  while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline) {
    std::this_thread::sleep_for(std::chrono::milliseconds(30));
    bool stopPoll = false;
    @autoreleasepool {
      screen_pointer::EditableAxSnapshot afterSnap = CapturePostPasteAxSnapshot(Element(finalEditable));
      if (screen_pointer::DidPasteMutateTarget(beforeSnap, afterSnap)) {
        mutated = true;
        stopPoll = true;
      } else if (clip.pb.changeCount != ownedCount) {
        stopPoll = true;
      } else if (IsLocked()) {
        g_locked = true;
        hitScreenLock = true;
        stopPoll = true;
      }
    }
    if (mutated) {
      std::this_thread::sleep_for(std::chrono::milliseconds(45));
      break;
    }
    if (stopPoll) break;
  }

  bool restored = restoreIfOwned();
  if (!mutated) return {false, restored, hitScreenLock ? "locked" : "paste_failed"};
  return {true, restored, ""};
}
FillResult DoFillBack(pid_t pid, uint32_t wid, CGRect expectedBounds, const std::string &text,
                      const std::atomic<uint64_t> *currentGen, uint64_t expectedGen) {
  if (std::string abortErr = FillAbortReason(currentGen, expectedGen); !abortErr.empty()) {
    return {false, false, std::move(abortErr)};
  }
  if (!AXIsProcessTrusted()) return {false, false, "no_accessibility"};
  if (pid <= 0 || wid == 0 || text.empty()) return {false, false, "target_not_editable"};
  NSRunningApplication *runningApp = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
  if (!runningApp || runningApp.isTerminated) return {false, false, "app_not_found"};
  std::string bid = Clean(runningApp.bundleIdentifier ?: @"", 128);
  if (screen_pointer::IsPasswordManagerBundle(bid)) return {false, false, "protected_target"};
  if (!WindowVisibleForPid(pid, wid)) return {false, false, "window_changed"};

  ClipboardSnapshot clip;
  std::string err;
  if (!SnapshotClipboard(clip, err)) return {false, false, std::move(err)};
  if (!HandoffFocusToTarget(runningApp, pid, wid, currentGen, expectedGen, err)) {
    return {false, false, std::move(err)};
  }

  AXUIElementRef appAx = AXUIElementCreateApplication(pid);
  if (!appAx) return {false, false, "app_not_found"};
  SetAxTimeout(appAx);

  id verifiedEditable = nil;
  if (!ConvergeEditableTarget(appAx, pid, wid, expectedBounds, bid, currentGen, expectedGen,
                              &verifiedEditable, err)) {
    CFRelease(appAx);
    return {false, false, std::move(err)};
  }
  FillResult res = ExecuteSafePaste(clip, appAx, Element(verifiedEditable),
                                    pid, wid, expectedBounds, bid, text, currentGen, expectedGen);
  CFRelease(appAx);
  return res;
}
void SStr(napi_env e, napi_value o, const char *k, const std::string &v) { if (!v.empty()) { napi_value x; napi_create_string_utf8(e, v.c_str(), v.size(), &x); napi_set_named_property(e, o, k, x); } }
void SNum(napi_env e, napi_value o, const char *k, double v) { napi_value x; napi_create_double(e, v, &x); napi_set_named_property(e, o, k, x); }
void SBool(napi_env e, napi_value o, const char *k, bool v) { napi_value x; napi_get_boolean(e, v, &x); napi_set_named_property(e, o, k, x); }
napi_value BObj(napi_env e, CGRect b) { napi_value o; napi_create_object(e, &o); SNum(e, o, "x", b.origin.x); SNum(e, o, "y", b.origin.y); SNum(e, o, "w", b.size.width); SNum(e, o, "h", b.size.height); return o; }
struct Request {
  uint64_t generation;
  napi_deferred deferred;
  double v[8] = {};
  uint32_t expectedWindowId = 0;
  bool snapshot = false, region = false, windowOnly = false, fillBack = false;
  Hit result;
  FillResult fillResult;
  std::string icon, png, fillText;
  void run(const std::atomic<uint64_t> *currentGen) {
    if (fillBack) {
      fillResult = DoFillBack((pid_t)v[0], (uint32_t)v[1], CGRectMake(v[2], v[3], v[4], v[5]),
                              fillText, currentGen, generation);
      return;
    }
    if (!snapshot) {
      result = DoHit(v[0],v[1]);
      if (result.found && result.bid != icon && !g_locked) {
        NSString *url = AppIcon([NSRunningApplication runningApplicationWithProcessIdentifier:result.pid]);
        icon = url.UTF8String ?: "";
      } else icon.clear();
      return;
    }
    if (IsLocked()) { g_locked = true; result.abortReason = "locked"; return; }
    auto &r = result;
    if (region) {
      if (!AXIsProcessTrusted()) { r.prot = true; r.abortReason = "no_accessibility"; return; }
      picker.refresh();
      CGRect drag = CGRectMake(v[0], v[1], v[2], v[3]), clipped = CGRectZero;
      int idx = screen_pointer::PickTopWindow(picker.layers.data(), picker.layers.size(), {CGRectGetMidX(drag), CGRectGetMidY(drag)});
      if (idx < 0 || !picker.windows[idx].found) { r.abortReason = "no_window"; return; }
      Hit win = picker.windows[idx];
      if (expectedWindowId != 0 && win.wid != expectedWindowId) { r.abortReason = "target_changed"; return; }
      if (screen_pointer::IsPasswordManagerBundle(win.bid)) { r.prot = true; r.abortReason = "password_manager"; return; }
      if (!screen_pointer::ClipRegionBounds(drag, win.b, &clipped)) { r.abortReason = "bounds_invalid"; return; }
      if (int occ = screen_pointer::RegionOccludedBy(picker.layers.data(), picker.layers.size(), (size_t)idx, clipped); occ >= 0) {
        if (!picker.layers[occ].isSelf && screen_pointer::IsPasswordManagerBundle(picker.windows[occ].bid)) { r.prot = true; r.abortReason = "password_manager"; }
        else r.abortReason = "occluded";
        return;
      }
      AXUIElementRef app = AXUIElementCreateApplication(win.pid);
      if (!app) { r.prot = true; r.abortReason = "ax_window_missing"; return; }
      AXUIElementSetMessagingTimeout(app, 0.25f);
      TryEnableAX(app, win.pid, win.bid, CFSTR("AXManualAccessibility"), manualAXChecked, true);
      TryEnhancedAX(win.pid, win.bid);
      bool safe = VerifySafeWindowRegion(app, win.pid, win.wid, win.b, win.bid, clipped, r.prot, &r.abortReason);
      CFRelease(app);
      if (!safe || IsLocked()) { if (IsLocked()) { g_locked = true; r.abortReason = "locked"; } return; }
      r = std::move(win); r.winOnly = false; r.role = "AXRegion"; r.b = clipped; r.sibs.clear();
      std::string cropReason;
      png = CropPng(r.wid, clipped, &cropReason);
      if (png.empty() || IsLocked()) {
        if (IsLocked()) { g_locked = true; r.abortReason = "locked"; }
        else r.abortReason = cropReason.empty() ? "crop_failed" : cropReason;
        png.clear(); r.found = false; return;
      }
      icon = AppIcon([NSRunningApplication runningApplicationWithProcessIdentifier:r.pid]).UTF8String ?: "";
      return;
    }
    Selection selection{(pid_t)v[2],(uint32_t)v[3],CGRectMake(v[4],v[5],v[6],v[7]),windowOnly};
    r = DoHit(v[0],v[1],&selection);
    r.found = r.found && !r.prot && r.winOnly == windowOnly && selection.matches(r.b);
    if (r.found && !r.winOnly && r.canCrop && !g_locked && !screen_pointer::IsPasswordManagerBundle(r.bid))
      png = CropPng(r.wid, r.b);
    else if (r.found && r.winOnly && !r.prot && !g_locked && !screen_pointer::IsPasswordManagerBundle(r.bid)) {
      int idx = -1;
      for (size_t i = 0; i < picker.windows.size(); ++i)
        if (picker.windows[i].found && picker.windows[i].pid == r.pid && picker.windows[i].wid == r.wid) { idx = (int)i; break; }
      CGRect cropRect = CGRectZero;
      if (idx >= 0 && screen_pointer::ClickFocusBounds({v[0], v[1]}, r.b, &cropRect) &&
          screen_pointer::RegionOccludedBy(picker.layers.data(), picker.layers.size(), (size_t)idx, cropRect) < 0 &&
          AXIsProcessTrusted()) {
        if (AXUIElementRef app = AXUIElementCreateApplication(r.pid)) {
          AXUIElementSetMessagingTimeout(app, 0.25f);
          bool subtreeProt = false;
          bool safe = VerifySafeWindowRegion(app, r.pid, r.wid, r.b, r.bid, cropRect, subtreeProt, nullptr);
          CFRelease(app);
          if (safe && !subtreeProt && !g_locked) png = CropPng(r.wid, cropRect);
        }
      }
    }
    if (IsLocked()) g_locked = true;
  }
  napi_value value(napi_env env, bool stale) {
    napi_value o; napi_create_object(env,&o);
    if (fillBack) {
      bool ok = !stale && fillResult.ok;
      SBool(env, o, "ok", ok);
      SBool(env, o, "clipboardRestored", fillResult.clipboardRestored);
      if (!ok) SStr(env, o, "error", stale ? "window_changed" : (fillResult.error.empty() ? "paste_failed" : fillResult.error));
      return o;
    }
    auto &r = result;
    SBool(env,o,"protected",r.prot || g_locked); SBool(env,o,"windowOnly",r.winOnly);
    if (!snapshot) {
      if (stale || (r.same && !g_locked)) { napi_get_null(env,&o); return o; }
      SBool(env,o,"found",r.found && !g_locked);
      if (!r.found || g_locked) return o;
      SStr(env,o,"appName",r.app); SStr(env,o,"bundleId",r.bid); SStr(env,o,"appIcon",icon);
      napi_set_named_property(env,o,"bounds",BObj(env,r.b));
      if (!r.prot) {
        SNum(env,o,"pid",r.pid); SNum(env,o,"windowId",r.wid); SStr(env,o,"summary",r.sum);
        SBool(env,o,"editable",r.editable); SBool(env,o,"hasSelection",r.hasSelection);
      }
      return o;
    }
    bool ok = !stale && r.found && !g_locked;
    SBool(env,o,"aborted",!ok);
    if (!ok) {
      if (g_locked) SStr(env, o, "abortReason", "locked");
      else if (!r.abortReason.empty()) SStr(env, o, "abortReason", r.abortReason);
      return o;
    }
    SBool(env, o, "editable", r.editable && !region);
    SBool(env, o, "hasSelection", r.hasSelection && !region);
    if (r.wid != 0) SNum(env, o, "windowId", r.wid);
    napi_value app, win, tgt, sibs, ctx; napi_create_object(env, &app); SStr(env, app, "bundle_id", r.bid); SStr(env, app, "name", r.app); napi_create_object(env, &win); SStr(env, win, "title", r.winT);
    napi_create_object(env, &tgt); SStr(env, tgt, "role", r.role); SStr(env, tgt, "title", r.title); SStr(env, tgt, "value", r.val); SStr(env, tgt, "selected_text", r.sel); napi_set_named_property(env, tgt, "bounds", BObj(env, r.b));
    napi_create_array_with_length(env, r.sibs.size(), &sibs); for (size_t i = 0; i < r.sibs.size(); ++i) { napi_value s; napi_create_string_utf8(env, r.sibs[i].c_str(), r.sibs[i].size(), &s); napi_set_element(env, sibs, (uint32_t)i, s); }
    napi_create_object(env, &ctx); napi_set_named_property(env, ctx, "app", app); napi_set_named_property(env, ctx, "window", win); napi_set_named_property(env, ctx, "target", tgt); napi_set_named_property(env, ctx, "siblings", sibs); napi_set_named_property(env, o, "screenContext", ctx);

    SStr(env,o,"screenshotPngBase64",png);
    SStr(env,o,"appIcon",icon);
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
      if (last == generation) req->run(&generation);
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
enum Operation { Begin, End, Hover, Capture, Region, FillBack };
template<Operation op> napi_value Submit(napi_env env, napi_callback_info info) {
  size_t c = 9; napi_value a[9], value; void *data;
  napi_get_cb_info(env,info,&c,a,nullptr,&data);
  auto w = static_cast<Worker *>(data);
  std::unique_ptr<Request> req;
  if constexpr (op == Hover || op == Capture || op == Region || op == FillBack) {
    req = std::make_unique<Request>();
    req->snapshot = op == Capture || op == Region;
    req->region = op == Region;
    req->fillBack = op == FillBack;
    constexpr size_t want = op == Capture ? 9 : (op == FillBack ? 7 : (op == Region ? 4 : 3));
    constexpr size_t nums = op == Capture ? 8 : (op == FillBack ? 6 : (op == Region ? 4 : 2));
    if constexpr (op == Region) {
      if (c != 4 && c != 5) return nullptr;
    } else {
      if (c != want) return nullptr;
    }
    for (size_t i = 0; i < nums; ++i)
      if (napi_get_value_double(env,a[i],req->v+i) != napi_ok) return nullptr;
    if constexpr (op == Region) {
      if (c == 5) {
        napi_valuetype t = napi_undefined;
        if (napi_typeof(env, a[4], &t) == napi_ok && t == napi_number) {
          double wid = 0;
          if (napi_get_value_double(env, a[4], &wid) == napi_ok && wid > 0) {
            req->expectedWindowId = (uint32_t)wid;
          }
        }
      }
    } else if constexpr (op == Capture) napi_get_value_bool(env,a[8],&req->windowOnly);
    else if constexpr (op == Hover) { char key[129] = {}; napi_get_value_string_utf8(env,a[2],key,sizeof key,nullptr); req->icon = key; }
    else if constexpr (op == FillBack) {
      size_t len = 0;
      if (napi_get_value_string_utf8(env, a[6], nullptr, 0, &len) != napi_ok || len > 512 * 1024) return nullptr;
      req->fillText.resize(len);
      if (len > 0 && napi_get_value_string_utf8(env, a[6], req->fillText.data(), len + 1, nullptr) != napi_ok) return nullptr;
    }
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
  add("snapshotRegionAsync",Submit<Region>); add("fillBackAsync",Submit<FillBack>);
  add("requestScreenCaptureAccess",[](napi_env e, napi_callback_info) {
    napi_value out = nullptr;
    napi_get_boolean(e, CGRequestScreenCaptureAccess(), &out);
    return out;
  });
  return exports;
}
}
NAPI_MODULE(NODE_GYP_MODULE_NAME, Init)
