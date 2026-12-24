// clang -Wall -Werror tests/point_mac_test.m -framework Cocoa -framework ApplicationServices -o <test>
// Use real CF types, without reading the desktop or any application's accessibility tree.
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#include <assert.h>
#include <stdatomic.h>
static BOOL unlocked, secret;
static AXError parent, optErr, childrenErr, batchErrOnChild;
static int visits, chainLimit, secretAt, secretRoleAt;
static BOOL useFakeBounds, fakeChildrenSelfLoop, fakeTwoNodes;
static int visibleChildrenReads, childrenReads, batchCallCount;
static NSString *fakeRoleOverride;
static CGRect fakeElBounds;
static CFBooleanRef manual, enhancedAx;
static int enables, restores, manualReads;
static BOOL failEnable, cancelOnEnable;
static NSArray *customWindows;
static BOOL useFakeGetWindow;
static AXError fakeGetWindowErr, fakeFocusedAttrErr;
static CGWindowID fakeFocusedWid, fakeMainWid;
static AXUIElementRef fakeFocusedWinEl, fakeMainWinEl;
static BOOL useFillBackSim;
enum { SimTargetPid = 999980, SimFieldAPid = 999981, SimFieldBPid = 999982, SimWinPid = 999983, SimWinId = 4242 };
static _Atomic int simFocusPid = SimFieldAPid;
static _Atomic int simPostedState = 0;
static _Atomic int simPastedFieldPid = 0;
static _Atomic int simActivations = 0;
static _Atomic int simALoc = 0, simALen = 0, simBLoc = 0, simBLen = 0;
static int simScenario = 0, simFocWinReads = 0, simFocElReads = 0;
static NSPasteboard *simPB = nil;
static NSString *simConsumedText = nil;
@interface SimPanel : NSObject
@property(nonatomic) BOOL visible;
@property(nonatomic) NSWindowAnimationBehavior animationBehavior;
@property(nonatomic) BOOL ignoresMouseEvents;
@property(nonatomic) int outs, fronts, keyed;  // keyed: how often AppKit gave it the keys
@end
static NSArray<SimPanel *> *simPanels = nil;
static SimPanel *simKeyPanel = nil;  // unretained: simPanels owns every panel
static SimPanel *simFrontPanel = nil;  // the one last ordered front
@implementation SimPanel
- (BOOL)isVisible { return _visible; }
- (BOOL)isKeyWindow { return self == simKeyPanel; }
- (BOOL)canBecomeKeyWindow { return YES; }
- (NSWindowLevel)level { return NSStatusWindowLevel; }
- (NSWindowStyleMask)styleMask { return NSWindowStyleMaskNonactivatingPanel; }
// As AppKit may: the next visible panel becomes key when the key panel is ordered out.
- (void)orderOut:(id)sender {
  (void)sender;
  _visible = NO; _outs++;
  if (simKeyPanel != self) return;
  simKeyPanel = nil;
  for (SimPanel *p in simPanels) if (p.visible) { simKeyPanel = p; p.keyed++; break; }
}
- (void)orderFrontRegardless { _visible = YES; _fronts++; simFrontPanel = self; }
@end
void comma_point_end_session(void);
void comma_point_generation(int gen);
void comma_point_release_key(void);
static pid_t simPidOf(AXUIElementRef el) {
  pid_t p = 0;
  if (el) AXUIElementGetPid(el, &p);
  return p;
}
static AXError setAttribute(AXUIElementRef el, CFStringRef key, CFTypeRef value) {
  if (useFillBackSim && CFEqual(key, kAXFocusedAttribute)) {
    atomic_store(&simFocusPid, simPidOf(el));
    return kAXErrorSuccess;
  }
  BOOL isEnhanced = CFEqual(key,CFSTR("AXEnhancedUserInterface"));
  assert(CFEqual(key,CFSTR("AXManualAccessibility")) || isEnhanced);
  if (value == kCFBooleanTrue) {
    enables++;
    if (failEnable) return kAXErrorCannotComplete;
    if (cancelOnEnable) comma_point_end_session();
  } else {
    assert(value == kCFBooleanFalse);
    restores++;
  }
  if (isEnhanced) enhancedAx = value;
  else manual = value;
  return kAXErrorSuccess;
}
static CFDictionaryRef session(void) {
  return unlocked ? CFRetain((__bridge CFDictionaryRef)@{}) : NULL;
}
static AXError fakeAttribute(AXUIElementRef el, CFStringRef key, CFTypeRef *out) {
  if (useFillBackSim) {
    pid_t p = simPidOf(el);
    *out = NULL;
    if (CFEqual(key, kAXFocusedWindowAttribute)) {
      simFocWinReads++;
      if (simScenario == 7 && simFocWinReads == 1) return kAXErrorCannotComplete;
      *out = AXUIElementCreateApplication(SimWinPid);
      return kAXErrorSuccess;
    }
    if (CFEqual(key, kAXMainWindowAttribute)) {
      *out = AXUIElementCreateApplication(SimWinPid);
      return kAXErrorSuccess;
    }
    if (CFEqual(key, kAXFocusedUIElementAttribute)) {
      simFocElReads++;
      // Scenario 1: external app is already frontmost, but focus element returns NoValue until reactivated + 3 polls.
      if (simScenario == 1 && (simKeyPanel != nil || atomic_load(&simActivations) == 0 || simFocElReads < 4)) return kAXErrorNoValue;
      // Scenario 5: converged on Field A, then intra-window focus jumps to Field B right before Cmd+V.
      if (simScenario == 5 && simFocElReads >= 2) atomic_store(&simFocusPid, SimFieldBPid);
      // Scenario 3: selection settles between convergence and final pre-paste snapshot.
      if (simScenario == 3 && simFocElReads >= 2) atomic_store(&simALoc, 3);
      *out = AXUIElementCreateApplication(atomic_load(&simFocusPid));
      return kAXErrorSuccess;
    }
    if (CFEqual(key, kAXRoleAttribute)) {
      *out = CFRetain(p == SimWinPid ? kAXWindowRole : kAXTextFieldRole);
      return kAXErrorSuccess;
    }
    if (CFEqual(key, kAXParentAttribute)) {
      if (p == SimWinPid) return kAXErrorNoValue;
      *out = AXUIElementCreateApplication(SimWinPid);
      return kAXErrorSuccess;
    }
    if (CFEqual(key, kAXPositionAttribute)) {
      CGPoint q = CGPointMake(120, p == SimFieldBPid ? 160 : 120);
      *out = AXValueCreate(kAXValueTypeCGPoint, &q);
      return kAXErrorSuccess;
    }
    if (CFEqual(key, kAXSizeAttribute)) {
      CGSize s = CGSizeMake(200, 22);
      *out = AXValueCreate(kAXValueTypeCGSize, &s);
      return kAXErrorSuccess;
    }
    if (CFEqual(key, kAXSelectedTextRangeAttribute)) {
      CFRange r = (p == SimFieldBPid)
                      ? CFRangeMake(atomic_load(&simBLoc), atomic_load(&simBLen))
                      : CFRangeMake(atomic_load(&simALoc), atomic_load(&simALen));
      *out = AXValueCreate(kAXValueTypeCFRange, &r);
      return kAXErrorSuccess;
    }
    return kAXErrorAttributeUnsupported;
  }
  if (CFEqual(key,CFSTR("AXManualAccessibility"))) {
    manualReads++;
    if (!manual) return kAXErrorCannotComplete;
    *out = CFRetain(manual);
  } else if (CFEqual(key,CFSTR("AXEnhancedUserInterface"))) {
    manualReads++;
    if (!enhancedAx) return kAXErrorAttributeUnsupported;
    *out = CFRetain(enhancedAx);
  } else if (CFEqual(key,kAXRoleAttribute)) {
    if (fakeRoleOverride) *out = CFRetain((__bridge CFStringRef)fakeRoleOverride);
    else *out = CFRetain((secretRoleAt > 0 && visits == secretRoleAt - 1) ? CFSTR("AXSecureTextField") : kAXTextFieldRole);
  } else if (CFEqual(key,kAXParentAttribute)) {
    visits++;
    if (parent != kAXErrorSuccess) return parent;
    if (chainLimit > 0 && visits >= chainLimit) return kAXErrorNoValue;
    *out = CFRetain(el);
  } else if (CFEqual(key,CFSTR("AXProtectedContent"))) {
    if (secret || (secretAt > 0 && visits == secretAt - 1)) *out = CFRetain(kCFBooleanTrue);
    else if (optErr != kAXErrorSuccess) return optErr;
    else *out = CFRetain(kCFBooleanFalse);
  } else if (CFEqual(key,kAXSubroleAttribute) && optErr != kAXErrorSuccess) return optErr;
  else if (CFEqual(key,kAXPositionAttribute) && useFakeBounds) {
    CGPoint p = fakeElBounds.origin;
    *out = AXValueCreate(kAXValueTypeCGPoint, &p);
  } else if (CFEqual(key,kAXSizeAttribute) && useFakeBounds) {
    CGSize sz = fakeElBounds.size;
    *out = AXValueCreate(kAXValueTypeCGSize, &sz);
  } else if (CFEqual(key,kAXVisibleChildrenAttribute)) {
    visibleChildrenReads++;
    if (childrenErr != kAXErrorSuccess) return childrenErr;
    if (fakeChildrenSelfLoop) {
      *out = CFRetain((__bridge CFArrayRef)@[(__bridge id)el]);
    } else if (fakeTwoNodes) {
      fakeTwoNodes = NO;
      *out = CFRetain((__bridge CFArrayRef)@[(__bridge id)el]);
    } else {
      return kAXErrorAttributeUnsupported;
    }
  } else if (CFEqual(key,kAXChildrenAttribute)) {
    childrenReads++;
    if (childrenErr != kAXErrorSuccess) return childrenErr;
    if (fakeChildrenSelfLoop) {
      *out = CFRetain((__bridge CFArrayRef)@[(__bridge id)el]);
    } else if (fakeTwoNodes) {
      fakeTwoNodes = NO;
      *out = CFRetain((__bridge CFArrayRef)@[(__bridge id)el]);
    } else {
      return kAXErrorAttributeUnsupported;
    }
  } else if (CFEqual(key,kAXFocusedWindowAttribute)) {
    if (fakeFocusedAttrErr != kAXErrorSuccess) return fakeFocusedAttrErr;
    if (fakeFocusedWinEl) *out = CFRetain(fakeFocusedWinEl);
    else return kAXErrorNoValue;
  } else if (CFEqual(key,kAXMainWindowAttribute) && fakeMainWinEl) {
    *out = CFRetain(fakeMainWinEl);
  } else if (CFEqual(key,kAXFocusedUIElementAttribute) && fakeFocusedWinEl) {
    *out = CFRetain(fakeFocusedWinEl);
  } else return kAXErrorAttributeUnsupported;
  return kAXErrorSuccess;
}
static CFArrayRef windows(CGWindowListOption options, CGWindowID wid) {
  if (useFillBackSim) {
    CFDictionaryRef b = CGRectCreateDictionaryRepresentation(CGRectMake(100, 100, 800, 600));
    NSDictionary *w = @{
      (__bridge NSString *)kCGWindowOwnerName: @"SimEditor",
      (__bridge NSString *)kCGWindowOwnerPID: @(SimTargetPid),
      (__bridge NSString *)kCGWindowNumber: @(SimWinId),
      (__bridge NSString *)kCGWindowLayer: @0,
      (__bridge NSString *)kCGWindowBounds: (__bridge NSDictionary *)b,
    };
    CFRelease(b);
    return CFRetain((__bridge CFArrayRef)@[w]);
  }
  if (customWindows) return CFRetain((__bridge CFArrayRef)customWindows);
  CFDictionaryRef b = CGRectCreateDictionaryRepresentation(CGRectMake(10,20,300,200));
  NSDictionary *window = @{(__bridge NSString *)kCGWindowOwnerName:@"Chrome", (__bridge NSString *)kCGWindowOwnerPID:@999999, (__bridge NSString *)kCGWindowNumber:@42,
    (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)b};
  CFRelease(b);
  return CFRetain((__bridge CFArrayRef)@[window]);
}
static AXError miss(AXUIElementRef app, float x, float y, AXUIElementRef *hit) { return kAXErrorNoValue; }
static AXError fakeBatch(AXUIElementRef el, CFArrayRef keys, AXCopyMultipleAttributeOptions opt, CFArrayRef *out) {
  batchCallCount++;
  if (batchErrOnChild != kAXErrorSuccess && batchCallCount > 1) return batchErrOnChild;
  CFMutableArrayRef results = CFArrayCreateMutable(NULL,0,&kCFTypeArrayCallBacks);
  for (CFIndex i=0; i<CFArrayGetCount(keys); ++i) {
    CFTypeRef v = NULL;
    AXError err = fakeAttribute(el,CFArrayGetValueAtIndex(keys,i),&v);
    if (err) v = AXValueCreate(kAXValueTypeAXError,&err);
    CFArrayAppendValue(results,v); CFRelease(v);
  }
  *out = results; return kAXErrorSuccess;
}
static AXError fakeSettable(AXUIElementRef el, CFStringRef attr, Boolean *settable) {
  if (useFillBackSim) { *settable = true; return kAXErrorSuccess; }
  return AXUIElementIsAttributeSettable(el, attr, settable);
}
static AXError fakePerformAction(AXUIElementRef el, CFStringRef action) {
  if (useFillBackSim) return kAXErrorSuccess;
  return AXUIElementPerformAction(el, action);
}
static Boolean fakeIsTrusted(void) {
  if (useFillBackSim) return true;
  return AXIsProcessTrusted();
}
static void fakePostToPid(pid_t pid, CGEventRef ev) {
  if (!useFillBackSim) { CGEventPostToPid(pid, ev); return; }
  if (CGEventGetType(ev) != kCGEventKeyDown) return;
  int f = atomic_load(&simFocusPid);
  atomic_store(&simPastedFieldPid, f);
  atomic_store(&simPostedState, 1);
  int scen = simScenario;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    @autoreleasepool {
      if (scen == 2) {
        usleep(20000);
        comma_point_generation(99);
        comma_point_end_session();
        usleep(160000);
      } else if (scen == 3) {
        usleep(220000);
      } else {
        usleep(90000);
      }
      NSString *readText = [[simPB stringForType:NSPasteboardTypeString] copy];
      @synchronized (simPB) {
#if !__has_feature(objc_arc)
        [simConsumedText release];
#endif
        simConsumedText = readText;
      }
      if (f == SimFieldBPid) {
        atomic_store(&simBLoc, 9);
        atomic_store(&simBLen, 0);
      } else {
        atomic_store(&simALoc, 9);
        atomic_store(&simALen, 0);
      }
      atomic_store(&simPostedState, 2);
    }
  });
}
#define AXUIElementCopyMultipleAttributeValues fakeBatch
#define AXUIElementIsAttributeSettable fakeSettable
#define AXUIElementPerformAction fakePerformAction
#define AXIsProcessTrusted fakeIsTrusted
#define CGEventPostToPid fakePostToPid
#define CGSessionCopyCurrentDictionary session
#define CGWindowListCopyWindowInfo windows
#define AXUIElementCopyElementAtPosition miss
#define AXUIElementCopyAttributeValue fakeAttribute
#define AXUIElementSetAttributeValue setAttribute
#define _AXUIElementGetWindow fakeGetWindow
#include "../native/point_mac.m"
AXError fakeGetWindow(AXUIElementRef el, CGWindowID *out) {
  if (useFillBackSim) { *out = SimWinId; return kAXErrorSuccess; }
  if (!useFakeGetWindow) return kAXErrorCannotComplete;
  if (fakeGetWindowErr != kAXErrorSuccess) return fakeGetWindowErr;
  if (el == fakeFocusedWinEl) { *out = fakeFocusedWid; return kAXErrorSuccess; }
  if (el == fakeMainWinEl) { *out = fakeMainWid; return kAXErrorSuccess; }
  return kAXErrorFailure;
}

static BOOL pt_chain_prot(AXUIElementRef el) {
  id block = nil, parent = nil; NSString *role = nil; PtClimbState st;
  return !pt_climb_element_ex(el, CGRectMake(0, 0, 1000, 1000), CGPointMake(10, 10), NO, "", &block, &parent, &role, NULL, &st);
}
static BOOL eq_rect(CGRect a, CGRect b) {
  return fabs(a.origin.x - b.origin.x) < 1e-6 && fabs(a.origin.y - b.origin.y) < 1e-6 &&
         fabs(a.size.width - b.size.width) < 1e-6 && fabs(a.size.height - b.size.height) < 1e-6;
}
static void checkBoundsAndRegion(void) {
  const CGRect win = CGRectMake(100, 100, 1200, 800);
  const CGPoint pt = CGPointMake(300, 300);

  // 1. Stale/off-screen leaf not containing cursor is rejected (falls back to window).
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(!pt_eval_climb_step(0, "AXStaticText", 1, CGRectMake(700, 300, 120, 20), win, pt, &st));
    assert(!st.has_bounds && !st.climbing);
  }
  // 2. Leaf extending past window edge is clipped to win.
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(pt_eval_climb_step(0, "AXButton", 1, CGRectMake(50, 280, 300, 40), win, pt, &st));
    assert(st.has_bounds && eq_rect(st.bounds, CGRectMake(100, 280, 250, 40)));
  }
  // 3. >= 80% window area leaf or cross-column giant AXGroup is rejected.
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(!pt_eval_climb_step(0, "AXGroup", 1, CGRectMake(100, 100, 1100, 750), win, pt, &st));
    assert(!st.has_bounds && !st.climbing);
  }
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(pt_eval_climb_step(0, "AXStaticText", 1, CGRectMake(250, 290, 100, 18), win, pt, &st));
    assert(!pt_eval_climb_step(1, "AXGroup", 1, CGRectMake(120, 150, 950, 400), win, pt, &st));
    assert(!st.climbing && eq_rect(st.bounds, CGRectMake(250, 290, 100, 18)));
  }
  // 4a. AXStaticText climbs to AXRow (360x60) and stops immediately before outer AXGroup (400x300).
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(pt_eval_climb_step(0, "AXStaticText", 1, CGRectMake(250, 290, 100, 18), win, pt, &st));
    assert(pt_eval_climb_step(1, "AXRow", 1, CGRectMake(200, 270, 360, 60), win, pt, &st));
    assert(!st.climbing && eq_rect(st.bounds, CGRectMake(200, 270, 360, 60)));
    assert(!pt_eval_climb_step(2, "AXGroup", 1, CGRectMake(180, 200, 400, 300), win, pt, &st));
    assert(eq_rect(st.bounds, CGRectMake(200, 270, 360, 60)));
  }
  // 4b. AXStaticText -> inline wrapper AXGroup (140x22) -> card AXGroup (280x96) stops before multi-card AXGroup.
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(pt_eval_climb_step(0, "AXStaticText", 1, CGRectMake(250, 290, 100, 18), win, pt, &st));
    assert(pt_eval_climb_step(1, "AXGroup", 1, CGRectMake(240, 288, 140, 22), win, pt, &st));
    assert(st.climbing);
    assert(pt_eval_climb_step(2, "AXGroup", 1, CGRectMake(200, 260, 280, 96), win, pt, &st));
    assert(!st.climbing && eq_rect(st.bounds, CGRectMake(200, 260, 280, 96)));
    assert(!pt_eval_climb_step(3, "AXGroup", 1, CGRectMake(150, 200, 600, 400), win, pt, &st));
    assert(eq_rect(st.bounds, CGRectMake(200, 260, 280, 96)));
  }
  // 4c. AXStaticText -> inline wrapper AXGroup (140x22) -> AXSplitGroup stops immediately.
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(pt_eval_climb_step(0, "AXStaticText", 1, CGRectMake(250, 290, 100, 18), win, pt, &st));
    assert(pt_eval_climb_step(1, "AXGroup", 1, CGRectMake(240, 288, 140, 22), win, pt, &st));
    assert(st.climbing);
    assert(!pt_eval_climb_step(2, "AXSplitGroup", 1, CGRectMake(150, 150, 600, 400), win, pt, &st));
    assert(!st.climbing && eq_rect(st.bounds, CGRectMake(240, 288, 140, 22)));
  }
  // 5. Normal-sized standalone block (AXGroup card) does not climb to outer container.
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(pt_eval_climb_step(0, "AXGroup", 1, CGRectMake(200, 260, 280, 96), win, pt, &st));
    assert(!st.climbing);
    assert(!pt_eval_climb_step(1, "AXGroup", 1, CGRectMake(150, 200, 600, 400), win, pt, &st));
    assert(eq_rect(st.bounds, CGRectMake(200, 260, 280, 96)));
  }
  // 6. Oversized AXRow (> 400px height or >= 60% winArea) is rejected.
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(pt_eval_climb_step(0, "AXStaticText", 1, CGRectMake(250, 290, 100, 18), win, pt, &st));
    assert(!pt_eval_climb_step(1, "AXRow", 1, CGRectMake(150, 120, 400, 450), win, pt, &st));
    assert(!st.climbing && eq_rect(st.bounds, CGRectMake(250, 290, 100, 18)));
  }
  // 7. Leaf without geometry can climb to a valid compact parent.
  {
    PtClimbState st = {1, 0, CGRectZero};
    assert(!pt_eval_climb_step(0, "AXStaticText", 0, CGRectZero, win, pt, &st));
    assert(!st.has_bounds && st.climbing);
    assert(pt_eval_climb_step(1, "AXRow", 1, CGRectMake(200, 270, 360, 60), win, pt, &st));
    assert(st.has_bounds && !st.climbing && eq_rect(st.bounds, CGRectMake(200, 270, 360, 60)));
  }
  // 8. Password manager bundle check & bundle_id validation.
  assert(pt_is_password_manager_bundle("com.1password.1password"));
  assert(pt_is_password_manager_bundle("com.apple.Passwords"));
  assert(!pt_is_password_manager_bundle("com.apple.Notes"));
  assert(!pt_is_password_manager_bundle(""));
  assert(pt_valid_bundle_id("com.apple.Notes"));
  assert(!pt_valid_bundle_id("../bad"));
  assert(!pt_valid_bundle_id(""));

  // 10. ClipRegionBounds clips dragged regions to window bounds and enforces 12x12 minimum.
  {
    CGRect out = CGRectZero;
    assert(pt_clip_region_bounds(CGRectMake(200, 200, 320, 180), win, &out));
    assert(eq_rect(out, CGRectMake(200, 200, 320, 180)));
    assert(pt_clip_region_bounds(CGRectMake(50, 80, 200, 120), win, &out));
    assert(eq_rect(out, CGRectMake(100, 100, 150, 100)));
    assert(!pt_clip_region_bounds(CGRectMake(20, 200, 90, 100), win, &out));
    assert(!pt_clip_region_bounds(CGRectMake(200, 20, 100, 90), win, &out));
    assert(!pt_clip_region_bounds(CGRectMake(1400, 200, 100, 100), win, &out));
    assert(!pt_clip_region_bounds(CGRectMake(200, 200, 11, 100), win, &out));
    assert(!pt_clip_region_bounds(CGRectMake(NAN, 200, 100, 100), win, &out));
    assert(!pt_clip_region_bounds(CGRectMake(200, 200, INFINITY, 100), win, &out));
  }
  // 11. RegionOccludedBy detects foreground self/third-party occlusion and ignores background/invisible layers.
  {
    const PtWindowLayer layers[] = {
      {CGRectMake(100, 100, 120, 120), 1.0, 1},
      {CGRectMake(500, 100, 140, 140), 1.0, 0},
      {CGRectMake(300, 300, 40, 40), 0.01, 0},
      {CGRectMake(100, 100, 800, 600), 1.0, 0},
      {CGRectMake(250, 250, 300, 300), 1.0, 0},
    };
    assert(pt_region_occluded_by(layers, 5, 3, CGRectMake(180, 180, 200, 150)) == 0);
    assert(pt_region_occluded_by(layers, 5, 3, CGRectMake(400, 180, 150, 120)) == 1);
    assert(pt_region_occluded_by(layers, 5, 3, CGRectMake(250, 250, 200, 150)) == -1);
    assert(pt_region_occluded_by(layers, 5, 3, CGRectMake(290, 290, 80, 80)) == -1);
  }

  // 12. Editable target detection: distinguishes editable controls & contentEditable from read-only/protected/password managers.
  {
    assert(pt_is_editable_role("AXTextArea", ""));
    assert(pt_is_editable_role("AXTextField", ""));
    assert(pt_is_editable_role("AXComboBox", ""));
    assert(pt_is_editable_role("AXSearchField", ""));
    assert(pt_is_editable_role("AXTextField", "AXSearchField"));
    assert(!pt_is_editable_role("AXStaticText", ""));
    assert(!pt_is_editable_role("AXWebArea", ""));

    assert(pt_is_editable_target("AXTextArea", "", 1, 0, 0, 0, "com.apple.Notes"));
    assert(pt_is_editable_target("AXTextField", "", 0, 1, 0, 0, "com.tinyspeck.slackmacgap"));
    assert(!pt_is_editable_target("AXTextField", "", 0, 0, 0, 0, "com.apple.Notes"));
    assert(pt_is_editable_target("AXWebArea", "", 1, 0, 0, 0, "com.apple.mail"));
    assert(!pt_is_editable_target("AXWebArea", "", 0, 0, 0, 0, "com.apple.Safari"));
    assert(!pt_is_editable_target("AXTextArea", "", 1, 1, 1, 0, "com.apple.Notes"));
    assert(!pt_is_editable_target("AXTextArea", "", 1, 1, 0, 1, "com.apple.Notes"));
    assert(!pt_is_editable_target("AXTextArea", "", 1, 1, 0, 0, "com.1password.1password"));
    assert(!pt_is_editable_target("AXTextArea", "", 1, 1, 0, 0, "com.apple.Passwords"));
  }

  // 13. Sensitive pasteboard types and clipboard restore changeCount guard.
  {
    assert(pt_is_sensitive_pasteboard_type("org.nspasteboard.ConcealedType"));
    assert(pt_is_sensitive_pasteboard_type("org.nspasteboard.TransientType"));
    assert(pt_is_sensitive_pasteboard_type("org.nspasteboard.AutoGeneratedType"));
    assert(pt_is_sensitive_pasteboard_type("com.agilebits.onepassword"));
    assert(pt_is_sensitive_pasteboard_type("com.example.PasswordManager"));
    assert(!pt_is_sensitive_pasteboard_type("public.utf8-plain-text"));
    assert(!pt_is_sensitive_pasteboard_type("public.rtf"));
    assert(!pt_is_sensitive_pasteboard_type(PT_INTERNAL_CLIPBOARD_RESTORE_TYPE));

    assert(pt_is_internal_clipboard_restore_type("surf.comma.proactivity.clipboard-restore"));
    assert(!pt_is_internal_clipboard_restore_type("public.utf8-plain-text"));
    assert(!pt_is_internal_clipboard_restore_type("public.png"));
    assert(!pt_is_internal_clipboard_restore_type("public.file-url"));
    assert(!pt_is_internal_clipboard_restore_type(""));
    assert(!pt_is_internal_clipboard_restore_type(NULL));

    // A restore marks its first item, and only it, with the zero-byte restore type; the person's data comes back whole.
    {
      NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
      NSData *text = [@"hello" dataUsingEncoding:NSUTF8StringEncoding];
      NSData *rtf = [@"{\\rtf1 hi}" dataUsingEncoding:NSUTF8StringEncoding];
      pt_restore_pasteboard_items(pb, @[
        @{NSPasteboardTypeString: text, NSPasteboardTypeRTF: rtf},
        @{NSPasteboardTypeString: text},
      ]);
      NSArray<NSPasteboardItem *> *back = pb.pasteboardItems;
      NSString *marker = [NSString stringWithUTF8String:PT_INTERNAL_CLIPBOARD_RESTORE_TYPE];
      assert(back.count == 2);
      assert([back[0].types containsObject:marker] && [back[0] dataForType:marker].length == 0);
      assert(![back[1].types containsObject:marker]);
      assert([[back[0] dataForType:NSPasteboardTypeString] isEqualToData:text]);
      assert([[back[0] dataForType:NSPasteboardTypeRTF] isEqualToData:rtf]);
      assert([[back[1] dataForType:NSPasteboardTypeString] isEqualToData:text]);
      // (nothing to restore: the clipboard is only cleared, never marked)
      pt_restore_pasteboard_items(pb, @[]);
      assert(pb.pasteboardItems.count == 0);
      [pb releaseGlobally];
    }

    assert(pt_can_restore_clipboard(42, 42));
    assert(!pt_can_restore_clipboard(42, 43));
    assert(!pt_can_restore_clipboard(-1, -1));
  }

  // 14. FocusedBoundsMatchesTarget rejects wrong-box focus and degenerate rects.
  {
    const CGRect body = CGRectMake(100, 260, 600, 320);
    const CGRect subject = CGRectMake(100, 140, 600, 32);
    assert(pt_focused_bounds_matches_target(body, body));
    assert(pt_focused_bounds_matches_target(CGRectMake(120, 280, 300, 24), body));
    assert(!pt_focused_bounds_matches_target(subject, body));
    assert(!pt_focused_bounds_matches_target(CGRectMake(100, 260, 0, 100), body));
    assert(!pt_focused_bounds_matches_target(body, CGRectMake(100, 260, 100, 0)));
    assert(!pt_focused_bounds_matches_target(CGRectMake(NAN, 260, 100, 100), body));
  }

  // 15. DidPasteMutateTarget confirms real paste mutations and rejects unchanged or unreadable snapshots.
  {
    PtEditableAxSnapshot base;
    memset(&base, 0, sizeof(base));
    base.readable = 1;
    base.has_char_count = 1;
    base.char_count = 10;
    base.has_selection_range = 1;
    base.sel_location = 4;
    base.sel_length = 3;
    base.has_value = 1;
    base.value_len = 10;
    base.value_hash = pt_fnv1a_64("hello worl", 10);

    assert(!pt_did_paste_mutate_target(&base, &base));

    PtEditableAxSnapshot unreadable;
    memset(&unreadable, 0, sizeof(unreadable));
    assert(!pt_did_paste_mutate_target(&unreadable, &base));
    assert(!pt_did_paste_mutate_target(&base, &unreadable));

    PtEditableAxSnapshot inserted = base;
    inserted.char_count = 15;
    assert(pt_did_paste_mutate_target(&base, &inserted));

    PtEditableAxSnapshot sameLenReplace = base;
    sameLenReplace.value_hash = pt_fnv1a_64("hello mars", 10);
    assert(pt_did_paste_mutate_target(&base, &sameLenReplace));

    PtEditableAxSnapshot selChanged = base;
    selChanged.sel_location = 7;
    selChanged.sel_length = 0;
    assert(pt_did_paste_mutate_target(&base, &selChanged));
  }

  // 16. RefocusedSelectionSafe blocks AppKit NSTextField auto-select-all on insert and expanded selection on replace.
  {
    assert(pt_refocused_selection_safe(0, 1, 12, 0, 1, 12, 0));
    assert(!pt_refocused_selection_safe(0, 1, 12, 0, 1, 0, 48));
    assert(pt_refocused_selection_safe(1, 1, 5, 10, 1, 5, 10));
    assert(!pt_refocused_selection_safe(1, 1, 5, 10, 1, 0, 48));
    assert(!pt_refocused_selection_safe(1, 1, 5, 10, 1, 6, 10));
    assert(!pt_refocused_selection_safe(0, 1, 12, 0, 0, 0, 0));
    assert(pt_refocused_selection_safe(0, 0, 0, 0, 0, 0, 0));
    assert(!pt_refocused_selection_safe(1, 0, 0, 0, 0, 0, 0));
    assert(!pt_refocused_selection_safe(1, 0, 0, 0, 1, 5, 10));
  }

  // 17. Fill-back fail-closed guards (locked, stale generation) & saved target cleanup on end_session.
  {
    long long flen = 0;
    unlocked = NO;
    char *rLocked = comma_point_fill_back(8, 999999, 42, 10, 20, 100, 40, "hi", 2, &flen);
    assert(rLocked && strstr(rLocked, "\"error\":\"locked\"") != NULL);
    comma_point_free(rLocked);
    unlocked = YES;
    comma_point_generation(9);
    char *rStale = comma_point_fill_back(8, 999999, 42, 10, 20, 100, 40, "hi", 2, &flen);
    assert(rStale && strstr(rStale, "\"error\":\"window_changed\"") != NULL);
    comma_point_free(rStale);
    AXUIElementRef dummy = AXUIElementCreateApplication(getpid());
    pt_save_fill_target(dummy, 999999, 42, 1, 1, 5, 10);
    CFRelease(dummy);
    assert(pt_fill_target != NULL && pt_fill_pid == 999999 && pt_fill_wid == 42);
    comma_point_drop_preview();
    assert(pt_fill_target != NULL); // drop_preview must preserve saved fill target across click->panel open
    comma_point_end_session();
    assert(pt_fill_target == NULL && pt_fill_pid == 0 && pt_fill_wid == 0);
    comma_point_generation(8);
  }

  // 18. ClickFocusBounds centers around click, clamps to window edges, fits small windows, and rejects invalid inputs.
  {
    CGRect out = CGRectZero;
    assert(pt_click_focus_bounds(CGPointMake(700, 500), win, &out, 640.0, 480.0));
    assert(eq_rect(out, CGRectMake(380, 260, 640, 480)));
    assert(pt_click_focus_bounds(CGPointMake(110, 110), win, &out, 640.0, 480.0));
    assert(eq_rect(out, CGRectMake(100, 100, 640, 480)));
    assert(pt_click_focus_bounds(CGPointMake(1290, 890), win, &out, 640.0, 480.0));
    assert(eq_rect(out, CGRectMake(660, 420, 640, 480)));
    const CGRect smallWin = CGRectMake(100, 100, 300, 200);
    assert(pt_click_focus_bounds(CGPointMake(150, 150), smallWin, &out, 640.0, 480.0));
    assert(eq_rect(out, smallWin));
    assert(!pt_click_focus_bounds(CGPointMake(50, 300), win, &out, 640.0, 480.0));
    assert(!pt_click_focus_bounds(CGPointMake(105, 150), CGRectMake(100, 100, 11, 200), &out, 640.0, 480.0));
    assert(!pt_click_focus_bounds(CGPointMake(150, 105), CGRectMake(100, 100, 200, 11), &out, 640.0, 480.0));
    assert(!pt_click_focus_bounds(CGPointMake(NAN, 300), win, &out, 640.0, 480.0));
    assert(!pt_click_focus_bounds(CGPointMake(300, INFINITY), win, &out, 640.0, 480.0));
    assert(!pt_click_focus_bounds(CGPointMake(300, 300), win, NULL, 640.0, 480.0));
  }

  // 19. Fail-closed AX error classification and unbacked self-drawn region guard.
  {
    // Only AttributeUnsupported (-25205), NotImplemented (-25208), NoValue (-25212) are benign absent errors.
    assert(pt_is_benign_absent_ax_error(-25205));
    assert(pt_is_benign_absent_ax_error(-25208));
    assert(pt_is_benign_absent_ax_error(-25212));
    assert(!pt_is_benign_absent_ax_error(-25204)); // kAXErrorCannotComplete
    assert(!pt_is_benign_absent_ax_error(-25200)); // kAXErrorFailure
    assert(!pt_is_benign_absent_ax_error(-25202)); // kAXErrorInvalidUIElement
    assert(!pt_is_benign_absent_ax_error(-25211)); // kAXErrorAPIDisabled
    assert(!pt_is_benign_absent_ax_error(0));

    // ClassifyAxWindowLookup: Found, Absent (only when healthy & valid or benign absent), Unknown (all error/missing paths).
    assert(pt_classify_ax_window_lookup(1, 1, 0, 1, 1) == PtAxLookupFound);
    assert(pt_classify_ax_window_lookup(1, 1, 0, 1, 0) == PtAxLookupAbsent);
    assert(pt_classify_ax_window_lookup(1, 1, -25205, 0, 0) == PtAxLookupAbsent);
    assert(pt_classify_ax_window_lookup(1, 1, -25208, 0, 0) == PtAxLookupAbsent);
    assert(pt_classify_ax_window_lookup(1, 1, -25212, 0, 0) == PtAxLookupAbsent);
    assert(pt_classify_ax_window_lookup(0, 1, 0, 1, 0) == PtAxLookupUnknown);
    assert(pt_classify_ax_window_lookup(1, 0, 0, 1, 0) == PtAxLookupUnknown);
    assert(pt_classify_ax_window_lookup(1, 1, 0, 0, 0) == PtAxLookupUnknown);
    assert(pt_classify_ax_window_lookup(1, 1, -25204, 0, 0) == PtAxLookupUnknown);
    assert(pt_classify_ax_window_lookup(1, 1, -25200, 0, 0) == PtAxLookupUnknown);
    assert(pt_classify_ax_window_lookup(1, 1, -25202, 0, 0) == PtAxLookupUnknown);
    assert(pt_classify_ax_window_lookup(1, 1, -25211, 0, 0) == PtAxLookupUnknown);

    // CanAllowUnbackedSelfDrawnRegion: only Absent + no elements + no AX error + unlocked + non-password-manager.
    assert(pt_can_allow_unbacked_self_drawn_region(0, 0, PtAxLookupAbsent, 0, "fail.still.app"));
    assert(!pt_can_allow_unbacked_self_drawn_region(0, 0, PtAxLookupUnknown, 0, "fail.still.app"));
    assert(!pt_can_allow_unbacked_self_drawn_region(0, 0, PtAxLookupFound, 0, "fail.still.app"));
    assert(!pt_can_allow_unbacked_self_drawn_region(0, 1, PtAxLookupAbsent, 0, "fail.still.app"));
    assert(!pt_can_allow_unbacked_self_drawn_region(1, 0, PtAxLookupAbsent, 0, "fail.still.app"));
    assert(!pt_can_allow_unbacked_self_drawn_region(0, 0, PtAxLookupAbsent, 1, "fail.still.app"));
    assert(!pt_can_allow_unbacked_self_drawn_region(0, 0, PtAxLookupAbsent, 0, "com.1password.1password"));
    assert(!pt_can_allow_unbacked_self_drawn_region(0, 0, PtAxLookupAbsent, 0, "com.apple.Passwords"));
  }
}

static void hover(void) {
  long long len;
  char *preview = comma_point_read(8,30,40,0,0,0,0,0,0,0,&len);
  assert(preview && len > 0);
  comma_point_free(preview);
}
static void endSelection(void) {
  comma_point_end_session();
  dispatch_sync(pt_manual_queue, ^{}); // Wait for the UI's asynchronous cleanup.
}
static void checkRestored(void) {
  assert(manual == kCFBooleanFalse && enables == 1 && restores == 1);
}
static void checkSelfOcclusion(void) {
  CFDictionaryRef selfB = CGRectCreateDictionaryRepresentation(CGRectMake(10,20,150,200));
  CFDictionaryRef slackB = CGRectCreateDictionaryRepresentation(CGRectMake(10,20,300,200));
  NSDictionary *slack = @{(__bridge NSString *)kCGWindowOwnerName:@"Slack", (__bridge NSString *)kCGWindowOwnerPID:@999999,
    (__bridge NSString *)kCGWindowNumber:@77, (__bridge NSString *)kCGWindowAlpha:@1.0,
    (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)slackB};
  NSDictionary *selfWin = @{(__bridge NSString *)kCGWindowOwnerName:@"Comma", (__bridge NSString *)kCGWindowOwnerPID:@(getpid()),
    (__bridge NSString *)kCGWindowNumber:@88, (__bridge NSString *)kCGWindowAlpha:@1.0,
    (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)selfB};
  customWindows = @[selfWin, slack];
  NSMutableDictionary *cache = [NSMutableDictionary new];
  NSDictionary *hitSelf = pt_top_win(cache, 50, 50);
  assert(hitSelf && [hitSelf[@"pid"] intValue] == getpid() && [hitSelf[@"window_id"] unsignedIntValue] == 88); // foreground normal Comma window is pickable and occludes Slack
  NSDictionary *exposed = pt_top_win(cache, 200, 50);
  assert(exposed && [exposed[@"pid"] intValue] == 999999 && ![exposed[@"clear"] boolValue]);
  NSDictionary *hitSelfAgain = pt_top_win(cache, 50, 50);
  assert(hitSelfAgain && [hitSelfAgain[@"pid"] intValue] == getpid() && [hitSelfAgain[@"window_id"] unsignedIntValue] == 88); // cached exposed hit must not punch through foreground Comma window

  NSDictionary *overlaySelf = @{(__bridge NSString *)kCGWindowOwnerName:@"Comma", (__bridge NSString *)kCGWindowOwnerPID:@(getpid()),
    (__bridge NSString *)kCGWindowNumber:@90, (__bridge NSString *)kCGWindowLayer:@25, (__bridge NSString *)kCGWindowAlpha:@1.0,
    (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)selfB};
  customWindows = @[overlaySelf, slack];
  NSDictionary *underOverlay = pt_top_win([NSMutableDictionary new], 50, 50);
  assert(underOverlay && [underOverlay[@"pid"] intValue] == 999999); // non-normal overlay window is skipped
  assert(pt_is_non_normal_self_window(getpid(), 90));
  assert(!pt_is_non_normal_self_window(getpid(), 88));
  assert(!pt_is_non_normal_self_window(999999, 90));

  NSDictionary *transparentSelf = @{(__bridge NSString *)kCGWindowOwnerName:@"Comma", (__bridge NSString *)kCGWindowOwnerPID:@(getpid()),
    (__bridge NSString *)kCGWindowNumber:@89, (__bridge NSString *)kCGWindowAlpha:@0.01,
    (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)selfB};
  customWindows = @[transparentSelf, slack];
  NSDictionary *through = pt_top_win([NSMutableDictionary new], 50, 50);
  assert(through && [through[@"pid"] intValue] == 999999);

  assert(pt_should_retry_ax_hit_in_window(1, 1, 1, 90, 88, 1));
  assert(pt_should_retry_ax_hit_in_window(1, 0, 0, 0, 88, 0));
  assert(!pt_should_retry_ax_hit_in_window(1, 1, 1, 88, 88, 0));
  assert(!pt_should_retry_ax_hit_in_window(1, 1, 1, 87, 88, 0));
  assert(!pt_should_retry_ax_hit_in_window(0, 1, 1, 90, 88, 1));

  customWindows = nil;
  CFRelease(selfB);
  CFRelease(slackB);
}
static void checkSubtreeAndPointOcclusion(void) {
  // 1. Safe leaf subtree passes pt_verify_safe_subtree.
  AXUIElementRef el = AXUIElementCreateApplication(getpid());
  BOOL prot = NO;
  const char *reason = NULL;
  secret = NO; optErr = kAXErrorSuccess; childrenErr = kAXErrorSuccess; batchErrOnChild = kAXErrorSuccess;
  fakeRoleOverride = nil; fakeTwoNodes = NO;
  useFakeBounds = YES; fakeElBounds = CGRectMake(20, 20, 100, 40); fakeChildrenSelfLoop = NO;
  visibleChildrenReads = 0; childrenReads = 0; batchCallCount = 0;
  assert(pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && !prot);
  assert(visibleChildrenReads == 0 && childrenReads == 1); // non-scrollable skips kAXVisibleChildrenAttribute

  // 1b. Scrollable roles probe kAXVisibleChildrenAttribute; AXStaticText/AXImage leaves skip children completely.
  assert(pt_is_scrollable_role(@"AXScrollArea") && pt_is_scrollable_role(@"AXWebArea") && pt_is_scrollable_role(@"AXTable"));
  assert(!pt_is_scrollable_role(@"AXButton") && !pt_is_scrollable_role(@"AXStaticText"));
  fakeRoleOverride = @"AXScrollArea"; visibleChildrenReads = 0; childrenReads = 0;
  assert(pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && !prot);
  assert(visibleChildrenReads == 1);
  fakeRoleOverride = @"AXStaticText"; visibleChildrenReads = 0; childrenReads = 0;
  assert(pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && !prot);
  assert(visibleChildrenReads == 0 && childrenReads == 0); // leaf skip
  fakeRoleOverride = @"AXImage"; visibleChildrenReads = 0; childrenReads = 0;
  assert(pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && !prot);
  assert(visibleChildrenReads == 0 && childrenReads == 0); // leaf skip
  fakeRoleOverride = @"AXHeading"; visibleChildrenReads = 0; childrenReads = 0;
  assert(pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && !prot);
  assert(visibleChildrenReads == 0 && childrenReads == 0); // atomic leaf skip
  fakeRoleOverride = @"AXCheckBox"; visibleChildrenReads = 0; childrenReads = 0;
  assert(pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && !prot);
  assert(visibleChildrenReads == 0 && childrenReads == 0); // atomic leaf skip
  assert(!pt_is_atomic_leaf_role(@"AXSecureTextField") && !pt_is_atomic_leaf_role(@"AXTextField") && !pt_is_atomic_leaf_role(@"AXGroup") && !pt_is_atomic_leaf_role(@"AXWebArea"));
  fakeRoleOverride = nil;

  // 1b2. Pixel crop & downsample helpers for SCK full-window fallback and >4MB PNG downsampling.
  {
    CGRect px = CGRectZero;
    CGRect w = CGRectMake(100, 100, 1200, 800);
    assert(pt_compute_pixel_crop_rect(w, CGRectMake(250, 200, 300, 150), 2400, 1600, &px));
    assert(eq_rect(px, CGRectMake(300, 200, 600, 300)));
    assert(!pt_compute_pixel_crop_rect(w, CGRectMake(2000, 2000, 100, 100), 2400, 1600, &px));
    assert(pt_window_bounds_match(w, CGRectMake(102, 98, 1203, 797)));
    assert(!pt_window_bounds_match(w, CGRectMake(110, 100, 1200, 800)));
    size_t nw = 0, nh = 0;
    assert(pt_compute_half_size(2400, 1600, &nw, &nh) && nw == 1200 && nh == 800);
    assert(!pt_compute_half_size(1, 1, &nw, &nh));
  }

  // 1c. Vanished child returning kAXErrorInvalidUIElement is skipped (visited > 1).
  fakeTwoNodes = YES; batchCallCount = 0; batchErrOnChild = kAXErrorInvalidUIElement; prot = NO; reason = NULL;
  assert(pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && !prot);
  batchErrOnChild = kAXErrorSuccess; fakeTwoNodes = NO;

  // 2. Intersecting protected element fails closed with ax_protected.
  secret = YES; prot = NO; reason = NULL;
  assert(!pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && prot && reason && strcmp(reason, "ax_protected") == 0);

  // 3. Disjoint protected element is pruned before Protected check and passes.
  prot = NO; reason = NULL;
  assert(pt_verify_safe_subtree(el, CGRectMake(500, 500, 100, 100), 8, &prot, &reason) && !prot);
  secret = NO;

  // 4. Unbounded / >4096-node subtree fails closed with subtree_budget (not marked protected).
  fakeChildrenSelfLoop = YES; prot = NO; reason = NULL;
  assert(!pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && !prot && reason && strcmp(reason, "subtree_budget") == 0);
  fakeChildrenSelfLoop = NO;

  // 5. Missing/failed children attribute fails closed with ax_protected.
  childrenErr = kAXErrorCannotComplete; prot = NO; reason = NULL;
  assert(!pt_verify_safe_subtree(el, CGRectMake(10, 10, 200, 200), 8, &prot, &reason) && prot && reason && strcmp(reason, "ax_protected") == 0);
  childrenErr = kAXErrorSuccess;
  useFakeBounds = NO;
  CFRelease(el);

  // 5b. comma_point_read_region returns structured abortReason (locked, no_window, bounds_invalid).
  {
    long long rlen = 0;
    unlocked = NO;
    char *rLocked = comma_point_read_region(8, 0, 20, 30, 100, 100, &rlen);
    assert(rLocked && strstr(rLocked, "\"abortReason\":\"locked\"") != NULL);
    comma_point_free(rLocked);
    unlocked = YES;
  }

  // 5c. Window region over a self-drawn app: every probe is a benign "no element", so only an app whose
  //     AXWindows lookup is confirmed empty passes; an unknown lookup or a password manager fails closed.
  {
    AXUIElementRef app = AXUIElementCreateApplication(999999);
    BOOL wprot = NO;
    const char *wreason = NULL;
    fakeRoleOverride = nil;
    assert(!pt_verify_safe_window_region(app, 999999, 42, CGRectMake(10, 20, 300, 200), @"fail.still.app",
                                         CGRectMake(20, 30, 100, 80), 8, &wprot, &wreason));
    assert(!wprot && wreason && strcmp(wreason, "ax_window_missing") == 0);
    fakeRoleOverride = @"AXApplication";
    if (_AXUIElementGetWindow) {
      wprot = NO; wreason = NULL;
      assert(pt_verify_safe_window_region(app, 999999, 42, CGRectMake(10, 20, 300, 200), @"fail.still.app",
                                          CGRectMake(20, 30, 100, 80), 8, &wprot, &wreason));
      assert(!wprot && !wreason);
    }
    wprot = NO; wreason = NULL;
    assert(!pt_verify_safe_window_region(app, 999999, 42, CGRectMake(10, 20, 300, 200), @"com.1password.1password",
                                         CGRectMake(20, 30, 100, 80), 8, &wprot, &wreason));
    assert(!wprot && wreason && strcmp(wreason, "ax_window_missing") == 0);
    fakeRoleOverride = nil;
    CFRelease(app);
    // No focused element: no selection, not protected.
    BOOL fprot = YES;
    assert([pt_read_focused_selection_if_safe(999999, 42, "fail.still.app", &fprot) length] == 0 && !fprot);
    fprot = YES;
    assert([pt_read_focused_selection_if_safe(999999, 42, "com.1password.1password", &fprot) length] == 0 && !fprot);
  }

  // 6. pt_point_region_occluded detects foreground occlusion on point-click target rects.
  CFDictionaryRef fgB = CGRectCreateDictionaryRepresentation(CGRectMake(10, 20, 120, 120));
  CFDictionaryRef bgB = CGRectCreateDictionaryRepresentation(CGRectMake(10, 20, 300, 200));
  NSDictionary *fg = @{(__bridge NSString *)kCGWindowOwnerName:@"Overlay", (__bridge NSString *)kCGWindowOwnerPID:@999998,
    (__bridge NSString *)kCGWindowNumber:@91, (__bridge NSString *)kCGWindowAlpha:@1.0,
    (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)fgB};
  NSDictionary *bg = @{(__bridge NSString *)kCGWindowOwnerName:@"Notes", (__bridge NSString *)kCGWindowOwnerPID:@999999,
    (__bridge NSString *)kCGWindowNumber:@92, (__bridge NSString *)kCGWindowAlpha:@1.0,
    (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)bgB};
  customWindows = @[fg, bg];
  assert(pt_point_region_occluded(92, CGRectMake(50, 50, 80, 40)));   // occluded by fg
  assert(!pt_point_region_occluded(92, CGRectMake(180, 50, 80, 40))); // exposed region
  assert(pt_point_region_occluded(999, CGRectMake(180, 50, 80, 40))); // unknown window fails closed
  customWindows = nil;
  CFRelease(fgB);
  CFRelease(bgB);
}
static void checkManualAccessibility(void) {
  // Exit handlers run in reverse order. Check the last selection after native cleanup.
  assert(atexit(checkRestored) == 0);
  manual = kCFBooleanFalse;
  comma_point_begin_session();
  NSMutableDictionary *old = pt_session();
  hover(); hover();
  assert(manual == kCFBooleanTrue && enables == 1 && !restores);
  comma_point_drop_preview(); // A click still needs AX for the fresh read.
  assert(manual == kCFBooleanTrue && !restores);
  endSelection();
  checkRestored();

  enables = restores = 0;
  manual = kCFBooleanTrue;
  comma_point_begin_session();
  hover();
  endSelection();
  assert(manual == kCFBooleanTrue && !enables && !restores);

  manual = NULL;
  comma_point_begin_session();
  hover();
  endSelection();
  assert(!enables && !restores);

  manual = kCFBooleanFalse;
  failEnable = YES;
  comma_point_begin_session();
  hover();
  endSelection();
  assert(enables == 1 && !restores && manual == kCFBooleanFalse);

  enables = 0;
  failEnable = NO;
  cancelOnEnable = YES;
  comma_point_begin_session();
  hover();
  dispatch_sync(pt_manual_queue, ^{});
  checkRestored();

  enables = restores = manualReads = 0;
  cancelOnEnable = NO;
  manual = kCFBooleanFalse;
  enhancedAx = NULL;
  comma_point_begin_session();
  pt_manual_ax(pt_session(), 999997, @"com.1password.1password", NO);
  pt_manual_ax(pt_session(), 999996, @"com.apple.Passwords", YES);
  assert(!manualReads && !enables);
  pt_manual_ax(pt_session(), 999995, @"com.spotify.client", NO);
  assert(manualReads == 1 && enables == 1 && manual == kCFBooleanTrue);
  pt_manual_ax(pt_session(), 999995, @"com.spotify.client", NO);
  assert(manualReads == 1); // deduped per session
  endSelection();
  checkRestored();

  // Window-only fallback enables AXEnhancedUserInterface only for allowlisted WeChat Qt, never Safari/Xcode/unknown.
  enables = restores = manualReads = 0;
  manual = NULL;
  enhancedAx = kCFBooleanFalse;
  comma_point_begin_session();
  hover();
  assert(enables == 0 && enhancedAx == kCFBooleanFalse);
  pt_manual_ax(pt_session(), 999994, @"com.apple.Safari", NO);
  pt_manual_ax(pt_session(), 999994, @"com.apple.Safari", YES);
  pt_manual_ax(pt_session(), 999993, @"com.apple.dt.Xcode", NO);
  pt_manual_ax(pt_session(), 999993, @"com.apple.dt.Xcode", YES);
  assert(enables == 0 && enhancedAx == kCFBooleanFalse);
  pt_manual_ax(pt_session(), 999992, @"com.tencent.xinWeChat", NO);
  pt_manual_ax(pt_session(), 999992, @"com.tencent.xinWeChat", YES);
  assert(enables == 1 && enhancedAx == kCFBooleanTrue);
  endSelection();
  assert(restores == 1 && enhancedAx == kCFBooleanFalse);
  enhancedAx = NULL;

  // FocusedWindowMatches keeps strict kAXFocusedWindow precedence (no fallback to kAXMainWindow when focused
  // mismatches or is unresolvable); only falls back to kAXMainWindow when kAXFocusedWindow is cleanly absent.
  {
    assert(pt_should_yield_self_key_window_for_external_fill(1, 1, 1));
    assert(!pt_should_yield_self_key_window_for_external_fill(1, 1, 0));
    assert(!pt_should_yield_self_key_window_for_external_fill(1, 0, 1));
    assert(!pt_should_yield_self_key_window_for_external_fill(0, 1, 1));

    assert(pt_classify_ax_window_attr(0, 1, 1, 0) == PtAxWinAttrResolved);
    assert(pt_classify_ax_window_attr(0, 1, 1, -25204) == PtAxWinAttrUnresolvable);
    assert(pt_classify_ax_window_attr(0, 0, 1, 0) == PtAxWinAttrUnresolvable);
    assert(pt_classify_ax_window_attr(0, 1, 0, 0) == PtAxWinAttrUnresolvable);
    assert(pt_classify_ax_window_attr(-25212, 0, 1, 0) == PtAxWinAttrAbsent);
    assert(pt_classify_ax_window_attr(-25205, 0, 1, 0) == PtAxWinAttrAbsent);
    assert(pt_classify_ax_window_attr(-25208, 0, 1, 0) == PtAxWinAttrAbsent);
    assert(pt_classify_ax_window_attr(-25204, 0, 1, 0) == PtAxWinAttrUnresolvable);
    assert(pt_classify_ax_window_attr(-25211, 0, 1, 0) == PtAxWinAttrUnresolvable);

    assert(pt_classify_focused_window(PtAxWinAttrResolved, 100, PtAxWinAttrResolved, 100, 100) == PtFocusedWinMatches);
    assert(pt_classify_focused_window(PtAxWinAttrResolved, 900, PtAxWinAttrResolved, 100, 100) == PtFocusedWinMismatch);
    assert(pt_classify_focused_window(PtAxWinAttrUnresolvable, 0, PtAxWinAttrResolved, 100, 100) == PtFocusedWinUnresolvable);
    assert(pt_classify_focused_window(PtAxWinAttrAbsent, 0, PtAxWinAttrResolved, 100, 100) == PtFocusedWinMainNeedsKey);
    assert(pt_classify_focused_window(PtAxWinAttrAbsent, 0, PtAxWinAttrResolved, 200, 100) == PtFocusedWinMismatch);
    assert(pt_classify_focused_window(PtAxWinAttrAbsent, 0, PtAxWinAttrAbsent, 0, 100) == PtFocusedWinPending);
    assert(pt_classify_focused_window(PtAxWinAttrAbsent, 0, PtAxWinAttrUnresolvable, 0, 100) == PtFocusedWinUnresolvable);
    assert(pt_classify_focused_window(PtAxWinAttrResolved, 0, PtAxWinAttrResolved, 0, 0) == PtFocusedWinMismatch);

    assert(pt_is_focused_window_ready_for_paste(PtFocusedWinMatches));
    assert(pt_is_focused_window_ready_for_paste(PtFocusedWinMainNeedsKey));
    assert(!pt_is_focused_window_ready_for_paste(PtFocusedWinPending));
    assert(!pt_is_focused_window_ready_for_paste(PtFocusedWinUnresolvable));
    assert(!pt_is_focused_window_ready_for_paste(PtFocusedWinMismatch));
    assert(pt_is_focused_window_transient(PtFocusedWinPending));
    assert(pt_is_focused_window_transient(PtFocusedWinUnresolvable));
    assert(!pt_is_focused_window_transient(PtFocusedWinMismatch));
    assert(!pt_is_focused_window_transient(PtFocusedWinMatches));

    // Main-thread direct, off-main pumped completion, and timeout CAS cancellation checks.
    assert(pt_run_on_main_with_timeout(^BOOL { return YES; }, 50));
    assert(!pt_run_on_main_with_timeout(^BOOL { return NO; }, 50));
    {
      __block _Atomic int ranOnMain = 0;
      __block _Atomic int workerDone = 0;
      __block _Atomic int workerRes = 0;
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = pt_run_on_main_with_timeout(^BOOL {
          atomic_store(&ranOnMain, [NSThread isMainThread] ? 1 : -1);
          return YES;
        }, 500);
        atomic_store(&workerRes, ok ? 1 : 0);
        atomic_store(&workerDone, 1);
      });
      uint64_t waitDeadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 1000000000ULL;
      while (!atomic_load(&workerDone) && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < waitDeadline) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
      }
      assert(atomic_load(&workerDone) == 1);
      assert(atomic_load(&workerRes) == 1);
      assert(atomic_load(&ranOnMain) == 1);
    }
    {
      // When the main queue is stalled past the timeout, CAS transitions Pending -> TimedOut
      // so the queued closure MUST NOT execute when the main runloop later drains.
      __block _Atomic int lateRan = 0;
      __block _Atomic int timeoutDone = 0;
      __block _Atomic int timeoutRes = 1;
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = pt_run_on_main_with_timeout(^BOOL {
          atomic_store(&lateRan, 1);
          return YES;
        }, 30);
        atomic_store(&timeoutRes, ok ? 1 : 0);
        atomic_store(&timeoutDone, 1);
      });
      uint64_t stallDeadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 500000000ULL;
      while (!atomic_load(&timeoutDone) && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < stallDeadline) {
        usleep(5000);
      }
      assert(atomic_load(&timeoutDone) == 1);
      assert(atomic_load(&timeoutRes) == 0);
      // Now drain the main queue so the timed-out block executes its guard and exits cleanly.
      CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
      assert(atomic_load(&lateRan) == 0);
    }
    {
      // Claimed-past-grace branch: main claims Pending -> Claimed, then blocks until worker exits
      // past timeout + 50ms grace. Worker returns NO cleanly without UAF or leak while main finishes.
      __block _Atomic int claimedEntered = 0;
      __block _Atomic int claimedFinished = 0;
      __block _Atomic int workerDone = 0;
      __block _Atomic int workerRes = 1;
      dispatch_semaphore_t releaseMain = dispatch_semaphore_create(0);
#if !__has_feature(objc_arc)
      dispatch_retain(releaseMain);
#endif
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = pt_run_on_main_with_timeout(^BOOL {
          atomic_store(&claimedEntered, 1);
          dispatch_semaphore_wait(releaseMain, dispatch_time(DISPATCH_TIME_NOW, 1000 * NSEC_PER_MSEC));
          atomic_store(&claimedFinished, 1);
          return YES;
        }, 80);
        atomic_store(&workerRes, ok ? 1 : 0);
        atomic_store(&workerDone, 1);
        dispatch_semaphore_signal(releaseMain);
#if !__has_feature(objc_arc)
        dispatch_release(releaseMain);
#endif
      });
      uint64_t pumpDeadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 2000000000ULL;
      while ((!atomic_load(&workerDone) || !atomic_load(&claimedFinished)) &&
             clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < pumpDeadline) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
      }
      assert(atomic_load(&claimedEntered) == 1);
      assert(atomic_load(&claimedFinished) == 1);
      assert(atomic_load(&workerDone) == 1);
      assert(atomic_load(&workerRes) == 0);
#if !__has_feature(objc_arc)
      dispatch_release(releaseMain);
#endif
    }

    AXUIElementRef app = AXUIElementCreateApplication(999990);
    fakeFocusedWinEl = AXUIElementCreateApplication(999991);
    fakeMainWinEl = AXUIElementCreateApplication(999992);
    useFakeGetWindow = YES;
    fakeGetWindowErr = kAXErrorSuccess;
    fakeFocusedAttrErr = kAXErrorSuccess;
    fakeFocusedWid = 900;
    fakeMainWid = 100;
    AXUIElementRef mainOut = NULL;
    assert(pt_inspect_focused_window(app, 900, &mainOut) == PtFocusedWinMatches && mainOut == NULL);
    assert(pt_inspect_focused_window(app, 100, &mainOut) == PtFocusedWinMismatch && mainOut == NULL);
    assert(pt_focused_window_matches(app, 900));
    assert(!pt_focused_window_matches(app, 100));
    assert(!pt_focused_window_matches(app, 200));

    // Regression: when kAXFocusedWindow returns an element whose _AXUIElementGetWindow fails,
    // NEVER fall back to kAXMainWindow — returns Unresolvable (transient, NOT paste-ready).
    fakeGetWindowErr = kAXErrorCannotComplete;
    assert(pt_inspect_focused_window(app, 100, &mainOut) == PtFocusedWinUnresolvable && mainOut == NULL);
    assert(!pt_focused_window_matches(app, 100));
    fakeGetWindowErr = kAXErrorSuccess;

    // Regression: when kAXFocusedWindow returns a hard AX error (e.g. kAXErrorCannotComplete),
    // NEVER fall back to kAXMainWindow — returns Unresolvable (transient, NOT paste-ready).
    fakeFocusedAttrErr = kAXErrorCannotComplete;
    assert(pt_inspect_focused_window(app, 100, &mainOut) == PtFocusedWinUnresolvable && mainOut == NULL);
    assert(!pt_focused_window_matches(app, 100));
    fakeFocusedAttrErr = kAXErrorSuccess;

    // When kAXFocusedWindow is cleanly absent (kAXErrorNoValue) and kAXMainWindow matches expectedWid -> MainNeedsKey.
    AXUIElementRef savedFocused = fakeFocusedWinEl;
    fakeFocusedWinEl = NULL;
    assert(pt_inspect_focused_window(app, 100, &mainOut) == PtFocusedWinMainNeedsKey && mainOut == fakeMainWinEl);
    if (mainOut) { CFRelease(mainOut); mainOut = NULL; }
    assert(pt_inspect_focused_window(app, 900, &mainOut) == PtFocusedWinMismatch && mainOut == NULL);
    assert(pt_focused_window_matches(app, 100));
    assert(!pt_focused_window_matches(app, 900));

    // When both kAXFocusedWindow and kAXMainWindow are cleanly absent -> Pending (NOT paste-ready).
    AXUIElementRef savedMain = fakeMainWinEl;
    fakeMainWinEl = NULL;
    assert(pt_inspect_focused_window(app, 100, &mainOut) == PtFocusedWinPending && mainOut == NULL);
    assert(!pt_focused_window_matches(app, 100));
    fakeMainWinEl = savedMain;
    fakeFocusedWinEl = savedFocused;

    fakeGetWindowErr = kAXErrorCannotComplete;
    const char *errOut = NULL;
    AXUIElementRef edOut = NULL;
    assert(!pt_verify_focused_element_editable(app, 100, CGRectMake(0, 0, 100, 40), "com.apple.Notes", NULL, YES, 0, &errOut, &edOut));
    assert(errOut && strcmp(errOut, "window_changed") == 0 && edOut == NULL);

    // Regression: pt_try_focus_candidate returns Stale ONLY on kAXErrorInvalidUIElement,
    // and Rejected (fail-closed, no hit-test fallback) on hard errors or window mismatch.
    fakeGetWindowErr = kAXErrorInvalidUIElement;
    assert(pt_try_focus_candidate(fakeFocusedWinEl, 900, CGRectMake(0, 0, 100, 40), "com.apple.Notes", 0) == PtFocusCandStale);
    fakeGetWindowErr = kAXErrorCannotComplete;
    assert(pt_try_focus_candidate(fakeFocusedWinEl, 900, CGRectMake(0, 0, 100, 40), "com.apple.Notes", 0) == PtFocusCandRejected);
    fakeGetWindowErr = kAXErrorSuccess;
    assert(pt_try_focus_candidate(fakeFocusedWinEl, 100, CGRectMake(0, 0, 100, 40), "com.apple.Notes", 0) == PtFocusCandRejected);

    useFakeGetWindow = NO;
    fakeGetWindowErr = kAXErrorSuccess;
    fakeFocusedAttrErr = kAXErrorSuccess;
    CFRelease(fakeFocusedWinEl); fakeFocusedWinEl = NULL;
    CFRelease(fakeMainWinEl); fakeMainWinEl = NULL;
    CFRelease(app);
  }

  enables = restores = 0;
  manual = kCFBooleanFalse;
  comma_point_begin_session();
  pt_manual_ax(old,999999,@"", NO); // Late hover from a canceled selection.
  assert(!enables);
  hover();
  assert(manual == kCFBooleanTrue && enables == 1 && !restores);
  // Leave the selection open until process exit.
}

@interface SimRunningApp : NSObject
@end
@implementation SimRunningApp
- (BOOL)isTerminated { return NO; }
- (NSString *)bundleIdentifier { return @"com.anthropic.claudefordesktop"; }
- (pid_t)processIdentifier { return SimTargetPid; }
- (BOOL)activateWithOptions:(NSApplicationActivationOptions)opts {
  (void)opts;
  atomic_fetch_add(&simActivations, 1);
  return YES;
}
@end

static void checkFillBackEndToEnd(void) {
  SimRunningApp *fakeApp = [SimRunningApp new];
  simPB = [NSPasteboard pasteboardWithUniqueName];
#if !__has_feature(objc_arc)
  [simPB retain];
#endif
  Method mGenPB = class_getClassMethod([NSPasteboard class], @selector(generalPasteboard));
  Method mRunApp = class_getClassMethod([NSRunningApplication class], @selector(runningApplicationWithProcessIdentifier:));
  Method mFront = class_getInstanceMethod([NSWorkspace class], @selector(frontmostApplication));
  IMP origGenPB = method_getImplementation(mGenPB);
  IMP origRunApp = method_getImplementation(mRunApp);
  IMP origFront = method_getImplementation(mFront);
  method_setImplementation(mGenPB, imp_implementationWithBlock(^id(id self_) { (void)self_; return simPB; }));
  method_setImplementation(mRunApp, imp_implementationWithBlock(^id(id self_, pid_t p) { (void)self_; return (p == SimTargetPid) ? fakeApp : nil; }));
  method_setImplementation(mFront, imp_implementationWithBlock(^id(id self_) { (void)self_; return fakeApp; }));

  [NSApplication sharedApplication];
  Method mKey = class_getInstanceMethod([NSApplication class], @selector(keyWindow));
  Method mWins = class_getInstanceMethod([NSApplication class], @selector(windows));
  IMP origKey = method_getImplementation(mKey), origWins = method_getImplementation(mWins);
  method_setImplementation(mKey, imp_implementationWithBlock(^id(id self_) { (void)self_; return simKeyPanel; }));
  method_setImplementation(mWins, imp_implementationWithBlock(^id(id self_) { (void)self_; return simPanels; }));
  SimPanel *panelA = [SimPanel new], *panelB = [SimPanel new];
  simPanels = [[NSArray alloc] initWithObjects:panelA, panelB, nil];

  useFillBackSim = YES;
  unlocked = YES;

  AXUIElementRef fieldA = AXUIElementCreateApplication(SimFieldAPid);
  const char *reply = "AI-REPLY";

  typedef struct {
    int scenario;
    int initialFocusPid;
    int savedHadSel;
    int savedHasRange;
    long long savedLoc;
    long long savedLen;
    int initALoc;
    int initALen;
    BOOL expectOk;
    const char *expectErr;
    BOOL expectPosted;
    int expectFieldPid;
    BOOL expectReactivated;
  } FillBackCase;

  FillBackCase cases[] = {
    // 1. Original Claude Desktop bug: already frontmost, focus appears only after reactivation + settle polls.
    {1, SimFieldAPid, 0, 1, 0, 0, 0, 0, YES, NULL, YES, SimFieldAPid, YES},
    // 2. Session cancelled 20ms after Cmd+V; target reads clipboard at 180ms -> MUST read AI-REPLY, then restore old clipboard.
    {2, SimFieldAPid, 0, 1, 0, 0, 0, 0, YES, NULL, YES, SimFieldAPid, YES},
    // 3. Selection settles between convergence and Cmd+V -> fresh pre-paste snapshot avoids premature restore; target reads AI-REPLY.
    {3, SimFieldAPid, 0, 1, 0, 0, 0, 0, YES, NULL, YES, SimFieldAPid, YES},
    // 4. Picked Field A, focus starts on Field B inside same climbed bounds -> Phase B refocuses A and pastes into A (never B).
    {4, SimFieldBPid, 0, 1, 0, 0, 0, 0, YES, NULL, YES, SimFieldAPid, YES},
    // 5. Converged on Field A, then intra-window focus jumps to Field B before Cmd+V -> fail-closed window_changed, NEVER posts Cmd+V.
    {5, SimFieldAPid, 0, 1, 0, 0, 0, 0, NO, "window_changed", NO, 0, YES},
    // 6. Replace-selection mode where selection collapsed before paste on direct Phase A convergence -> refuse insert, NEVER posts Cmd+V.
    {6, SimFieldAPid, 1, 1, 2, 5, 2, 0, NO, "target_not_editable", NO, 0, YES},
    // 7. Transient kAXErrorCannotComplete on kAXFocusedWindow tick 1 -> retried during convergence and succeeds.
    {7, SimFieldAPid, 0, 1, 0, 0, 0, 0, YES, NULL, YES, SimFieldAPid, YES},
  };

  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
    FillBackCase tc = cases[i];
    simScenario = tc.scenario;
    simFocWinReads = 0;
    simFocElReads = 0;
    atomic_store(&simFocusPid, tc.initialFocusPid);
    atomic_store(&simPostedState, 0);
    atomic_store(&simPastedFieldPid, 0);
    atomic_store(&simActivations, 0);
    atomic_store(&simALoc, tc.initALoc);
    atomic_store(&simALen, tc.initALen);
    atomic_store(&simBLoc, 0);
    atomic_store(&simBLen, 0);
    @synchronized (simPB) {
#if !__has_feature(objc_arc)
      [simConsumedText release];
#endif
      simConsumedText = nil;
    }
    [simPB clearContents];
    [simPB setString:@"USER-OLD-CLIPBOARD" forType:NSPasteboardTypeString];
    // Comma's own panels hold the key focus until fill-back yields it (two of them: no A->B->A ping-pong).
    for (SimPanel *p in simPanels) { p.visible = YES; p.outs = p.fronts = 0; }
    simKeyPanel = panelA;
    comma_point_begin_session();
    comma_point_generation(70 + (int)i);
    pt_save_fill_target(fieldA, SimTargetPid, SimWinId, tc.savedHadSel, tc.savedHasRange, tc.savedLoc, tc.savedLen);

    long long outLen = 0;
    char *json = comma_point_fill_back(70 + (int)i, SimTargetPid, SimWinId,
                                       100, 100, 300, 100, reply, (long long)strlen(reply), &outLen);
    assert(json != NULL && outLen > 0);
    if (atomic_load(&simPostedState) != 0) {
      uint64_t waitEnd = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 1000000000ULL;
      while (atomic_load(&simPostedState) != 2 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < waitEnd) {
        usleep(5000);
      }
      assert(atomic_load(&simPostedState) == 2);
    }
    if (tc.expectOk) {
      assert(strstr(json, "\"ok\":true") != NULL);
      assert(strstr(json, "\"clipboard_restored\":true") != NULL);
    } else {
      assert(strstr(json, "\"ok\":false") != NULL);
      if (tc.expectErr) assert(strstr(json, tc.expectErr) != NULL);
    }
    // Every panel gave up the key focus exactly once and is back on screen.
    assert(simKeyPanel == nil);
    for (SimPanel *p in simPanels) assert(p.visible && p.outs == 1 && p.fronts == 1);
    if (tc.expectReactivated) assert(atomic_load(&simActivations) >= 1);
    if (tc.expectPosted) {
      assert(atomic_load(&simPostedState) == 2);
      assert(atomic_load(&simPastedFieldPid) == tc.expectFieldPid);
      @synchronized (simPB) {
        assert(simConsumedText && [simConsumedText isEqualToString:@"AI-REPLY"]);
      }
    } else {
      assert(atomic_load(&simPostedState) == 0);
    }
    // User's original clipboard must always be restored cleanly afterward.
    NSString *finalPB = [simPB stringForType:NSPasteboardTypeString];
    assert(finalPB && [finalPB isEqualToString:@"USER-OLD-CLIPBOARD"]);
    comma_point_free(json);
  }

  // Closed with nothing sent: the panel and the overlay are both in sight, the panel gives the keys back and stays in
  // front. The overlay never has them: its blur, told late, would end the next selection. Closed after a question: the
  // panel alone.
  for (int both = 1; both >= 0; --both) {
    panelA.visible = YES; panelB.visible = both ? YES : NO;
    for (SimPanel *p in simPanels) { p.outs = p.fronts = p.keyed = 0; p.ignoresMouseEvents = YES; }
    simKeyPanel = panelA; simFrontPanel = nil;
    comma_point_release_key();
    assert(simKeyPanel == nil);
    assert(panelA.keyed == 0 && panelB.keyed == 0);
    assert(panelA.visible && panelA.outs == 1 && panelA.fronts == 1 && simFrontPanel == panelA);
    assert(panelB.visible == (both ? YES : NO) && panelB.outs == both && panelB.fronts == both);
    comma_point_release_key();
    assert(panelA.outs == 1 && panelB.outs == both);
  }

  CFRelease(fieldA);
  useFillBackSim = NO;
  method_setImplementation(mGenPB, origGenPB);
  method_setImplementation(mRunApp, origRunApp);
  method_setImplementation(mFront, origFront);
  method_setImplementation(mKey, origKey);
  method_setImplementation(mWins, origWins);
#if !__has_feature(objc_arc)
  [simPanels release];
  [panelA release];
  [panelB release];
#endif
  simPanels = nil;
  [simPB releaseGlobally];
#if !__has_feature(objc_arc)
  [simConsumedText release];
  [simPB release];
  [fakeApp release];
#endif
  simConsumedText = nil;
  simPB = nil;
}

int main(void) {
  @autoreleasepool {
    comma_point_generation(7);
    assert(!pt_current(7));
    unlocked = YES;
    assert(pt_current(7) && !pt_current(6));
    AXUIElementRef el = AXUIElementCreateApplication(getpid());
    parent = kAXErrorNoValue; assert(!pt_chain_prot(el));
    parent = kAXErrorAttributeUnsupported; assert(!pt_chain_prot(el));
    secret = YES; assert(pt_chain_prot(el)); secret = NO;
    parent = kAXErrorCannotComplete; assert(pt_chain_prot(el));
    visits = 0; parent = kAXErrorSuccess; assert(pt_chain_prot(el) && visits == 128);
    visits = 0; chainLimit = 32; assert(!pt_chain_prot(el) && visits == 32);
    visits = 0; secretAt = 24; assert(pt_chain_prot(el) && visits == 24);
    visits = 0; secretAt = 0; secretRoleAt = 24; assert(pt_chain_prot(el) && visits == 24);
    secretRoleAt = 0; chainLimit = 0;
    optErr = kAXErrorNotImplemented; parent = kAXErrorNoValue; assert(!pt_chain_prot(el));
    optErr = kAXErrorSuccess;
    CFRelease(el);

    NSData *png = [[NSData alloc] initWithBase64EncodedString:pt_png([NSImage imageNamed:NSImageNameApplicationIcon]) options:0];
    NSBitmapImageRep *mark = [NSBitmapImageRep imageRepWithData:png];
    assert(mark.pixelsWide == 32 && mark.pixelsHigh == 32);
    assert(!pt_png(nil).length);
    long long len;
    char *ok = comma_point_read(7,30,40,2,999999,42,10,20,300,200,&len);
    assert(ok && len > 0 && !strstr(ok, "\"icon\"")); // window-only click without AX: no focus selection, no crop
    assert(!strstr(ok, "\"selected_text\"") && !strstr(ok, "\"screenshot_png_base64\"")); comma_point_free(ok);
    assert(!comma_point_read(7,30,40,1,999999,42,10,20,300,200,&len)); // lost local AX hit
    assert(!comma_point_read(7,30,40,2,999998,42,10,20,300,200,&len));
    assert(!comma_point_read(7,30,40,2,999999,0,10,20,300,200,&len));
    assert(!comma_point_read(7,30,40,2,999999,42,14,20,300,200,&len));
    assert(!comma_point_read(7,30,40,2,999999,42,10,24,300,200,&len));
    assert(!comma_point_read(7,30,40,2,999999,42,10,20,304,200,&len));
    assert(!comma_point_read(7,30,40,2,999999,42,10,20,300,204,&len));
    comma_point_generation(8);
    assert(!comma_point_read(7,30,40,2,999999,42,10,20,300,200,&len));

    NSString *s = [@"" stringByPaddingToLength:4096 withString:@"\001" startingAtIndex:0];
    NSMutableDictionary *t = [NSMutableDictionary dictionaryWithDictionary:@{@"title":s,@"value":s,@"selected_text":s}];
    NSMutableArray *siblings = [NSMutableArray arrayWithObject:s];
    NSDictionary *limited = pt_limited(@{@"target":t,@"siblings":siblings});
    assert(limited && !siblings.count && !t[@"value"] && !t[@"selected_text"] && [t[@"title"] length] > 0);
    assert([NSJSONSerialization dataWithJSONObject:limited options:0 error:NULL].length <= 16384);
    assert(!pt_limited(@{@"other":s}));
    checkBoundsAndRegion();
    checkSelfOcclusion();
    checkSubtreeAndPointOcclusion();
    checkManualAccessibility();
    checkFillBackEndToEnd();
  }
}
