// clang -Wall -Werror tests/point_mac_test.m -framework Cocoa -framework ApplicationServices -o <test>
// Use real CF types, without reading the desktop or any application's accessibility tree.
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#include <assert.h>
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
void comma_point_end_session(void);
static AXError setAttribute(AXUIElementRef el, CFStringRef key, CFTypeRef value) {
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
  } else return kAXErrorAttributeUnsupported;
  return kAXErrorSuccess;
}
static CFArrayRef windows(CGWindowListOption options, CGWindowID wid) {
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
#define AXUIElementCopyMultipleAttributeValues fakeBatch
#define CGSessionCopyCurrentDictionary session
#define CGWindowListCopyWindowInfo windows
#define AXUIElementCopyElementAtPosition miss
#define AXUIElementCopyAttributeValue fakeAttribute
#define AXUIElementSetAttributeValue setAttribute
#include "../native/point_mac.m"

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
  assert(pt_top_win(cache, 50, 50) == nil); // foreground self window occludes background Slack
  NSDictionary *exposed = pt_top_win(cache, 200, 50);
  assert(exposed && [exposed[@"pid"] intValue] == 999999 && ![exposed[@"clear"] boolValue]);
  assert(pt_top_win(cache, 50, 50) == nil); // cached exposed hit must not punch through self window

  NSDictionary *transparentSelf = @{(__bridge NSString *)kCGWindowOwnerName:@"Comma", (__bridge NSString *)kCGWindowOwnerPID:@(getpid()),
    (__bridge NSString *)kCGWindowNumber:@89, (__bridge NSString *)kCGWindowAlpha:@0.01,
    (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)selfB};
  customWindows = @[transparentSelf, slack];
  NSDictionary *through = pt_top_win([NSMutableDictionary new], 50, 50);
  assert(through && [through[@"pid"] intValue] == 999999);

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
  fakeRoleOverride = nil;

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
    char *rLocked = comma_point_read_region(8, 20, 30, 100, 100, &rlen);
    assert(rLocked && strstr(rLocked, "\"abortReason\":\"locked\"") != NULL);
    comma_point_free(rLocked);
    unlocked = YES;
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

  // Window-only fallback enables AXEnhancedUserInterface when AXManualAccessibility is unsupported, then restores it.
  enables = restores = manualReads = 0;
  manual = NULL;
  enhancedAx = kCFBooleanFalse;
  comma_point_begin_session();
  hover();
  assert(enables == 1 && enhancedAx == kCFBooleanTrue);
  endSelection();
  assert(restores == 1 && enhancedAx == kCFBooleanFalse);
  enhancedAx = NULL;

  enables = restores = 0;
  manual = kCFBooleanFalse;
  comma_point_begin_session();
  pt_manual_ax(old,999999,@"", NO); // Late hover from a canceled selection.
  assert(!enables);
  hover();
  assert(manual == kCFBooleanTrue && enables == 1 && !restores);
  // Leave the selection open until process exit.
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
    assert(ok && len > 0 && !strstr(ok, "\"icon\"")); comma_point_free(ok);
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
  }
}
