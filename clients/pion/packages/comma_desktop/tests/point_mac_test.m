// clang -Wall -Werror tests/point_mac_test.m -framework Cocoa -framework ApplicationServices -o <test>
// Use real CF types, without reading the desktop or any application's accessibility tree.
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#include <assert.h>
static BOOL unlocked, secret;
static AXError parent;
static int visits;
static CFBooleanRef manual;
static int enables, restores;
static BOOL failEnable, cancelOnEnable;
void comma_point_end_session(void);
static AXError setAttribute(AXUIElementRef el, CFStringRef key, CFTypeRef value) {
  assert(CFEqual(key,CFSTR("AXManualAccessibility")));
  if (value == kCFBooleanTrue) {
    enables++;
    if (failEnable) return kAXErrorCannotComplete;
    if (cancelOnEnable) comma_point_end_session();
  } else {
    assert(value == kCFBooleanFalse);
    restores++;
  }
  manual = value;
  return kAXErrorSuccess;
}
static CFDictionaryRef session(void) {
  return unlocked ? CFRetain((__bridge CFDictionaryRef)@{}) : NULL;
}
static AXError fakeAttribute(AXUIElementRef el, CFStringRef key, CFTypeRef *out) {
  if (CFEqual(key,CFSTR("AXManualAccessibility"))) {
    if (!manual) return kAXErrorCannotComplete;
    *out = CFRetain(manual);
  } else if (CFEqual(key,kAXRoleAttribute)) *out = CFRetain(kAXTextFieldRole);
  else if (CFEqual(key,kAXParentAttribute)) {
    visits++;
    if (parent != kAXErrorSuccess) return parent;
    *out = CFRetain(el);
  } else if (CFEqual(key,CFSTR("AXProtectedContent"))) *out = CFRetain(secret ? kCFBooleanTrue : kCFBooleanFalse);
  else return kAXErrorAttributeUnsupported;
  return kAXErrorSuccess;
}
static CFArrayRef windows(CGWindowListOption options, CGWindowID wid) {
  CFDictionaryRef b = CGRectCreateDictionaryRepresentation(CGRectMake(10,20,300,200));
  NSDictionary *window = @{(__bridge NSString *)kCGWindowOwnerName:@"Chrome", (__bridge NSString *)kCGWindowOwnerPID:@999999, (__bridge NSString *)kCGWindowNumber:@42,
    (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)b};
  CFRelease(b);
  return CFRetain((__bridge CFArrayRef)@[window]);
}
static AXError miss(AXUIElementRef app, float x, float y, AXUIElementRef *hit) { return kAXErrorNoValue; }
static AXError fakeBatch(AXUIElementRef el, CFArrayRef keys, AXCopyMultipleAttributeOptions opt, CFArrayRef *out) {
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

static BOOL pt_chain_prot(AXUIElementRef el) { id parent = nil; return !pt_chain_role(el,&parent); }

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

  enables = restores = 0;
  cancelOnEnable = NO;
  comma_point_begin_session();
  pt_manual_ax(old,999999,@"", @"Chrome"); // Late hover from a canceled selection.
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
    visits = 0; parent = kAXErrorSuccess; assert(pt_chain_prot(el) && visits == 16);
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
    checkManualAccessibility();
  }
}
