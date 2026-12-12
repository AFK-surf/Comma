// Run tests/point_bench.sh. Count calls at the Cocoa boundary, not Mach messages.
// No foreign AX tree is queried. The live list benchmark discards all window data.
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#include <assert.h>
#include <time.h>

static unsigned lists, hits, attrs, locks, windows, generation;
static AXUIElementRef nodes[76]; // two targets, 62 peers, 11 ancestors and a window
static CFArrayRef table, children;
static AXValueRef sizeValue, positions[2];
static BOOL liveList, denyAncestor, failParent, locked;
static unsigned failLockAt;
static unsigned texts;
static CFDictionaryRef liveSession(void) { return CGSessionCopyCurrentDictionary(); }
static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static CFArrayRef benchList(CGWindowListOption flags, CGWindowID wid) {
  ++lists;
  if (liveList) {
    CFArrayRef real = CGWindowListCopyWindowInfo(flags,wid);
    assert(real); CFRelease(real);
  }
  return CFRetain(table);
}
static CFDictionaryRef session(void) {
  ++locks;
  if (locked || locks == failLockAt) return NULL;
  if (liveList) { CFDictionaryRef s=liveSession(); if (s) CFRelease(s); }
  return CFRetain((__bridge CFDictionaryRef)@{});
}
static AXError benchHit(AXUIElementRef app, float x, float y, AXUIElementRef *out) {
  ++hits; *out = CFRetain(nodes[x >= 200]); return kAXErrorSuccess;
}
static AXError win(AXUIElementRef el, CGWindowID *out) {
  ++windows; *out = 42; return kAXErrorSuccess;
}
static AXError peers(AXUIElementRef el, CFStringRef key, CFIndex i, CFIndex n, CFArrayRef *out) {
  ++attrs; assert(el == nodes[64] && n == 64); *out = CFRetain(children); return kAXErrorSuccess;
}
static AXError value(AXUIElementRef el, CFStringRef key, CFTypeRef *out) {
  if (CFEqual(key,kAXRoleAttribute)) *out = CFRetain(kAXStaticTextRole);
  else if (CFEqual(key,CFSTR("AXProtectedContent"))) *out = CFRetain(denyAncestor && el == nodes[70] ? kCFBooleanTrue : kCFBooleanFalse);
  else if (CFEqual(key,kAXPositionAttribute)) *out = CFRetain(positions[el == nodes[1]]);
  else if (CFEqual(key,kAXSizeAttribute)) *out = CFRetain(sizeValue);
  else if (CFEqual(key,kAXWindowAttribute)) *out = CFRetain(nodes[75]);
  else if (CFEqual(key,kAXParentAttribute)) {
    if (failParent && el == nodes[69]) return kAXErrorCannotComplete;
    int i = 64;
    while (i <= 74 && el != nodes[i]) ++i;
    if (i == 74) return kAXErrorNoValue;
    *out = CFRetain(nodes[i == 75 ? 64 : i+1]);
  } else if (CFEqual(key,kAXTitleAttribute)) { ++texts; *out = CFRetain(CFSTR("Quarterly sales")); }
  else return kAXErrorAttributeUnsupported;
  return kAXErrorSuccess;
}
static AXError __attribute__((unused)) single(AXUIElementRef el, CFStringRef key, CFTypeRef *out) {
  ++attrs; return value(el,key,out);
}
static AXError __attribute__((unused)) batch(AXUIElementRef el, CFArrayRef keys, AXCopyMultipleAttributeOptions opt, CFArrayRef *out) {
  ++attrs;
  CFMutableArrayRef results = CFArrayCreateMutable(NULL,0,&kCFTypeArrayCallBacks);
  for (CFIndex i=0; i<CFArrayGetCount(keys); ++i) {
    CFTypeRef v = NULL;
    AXError err = value(el,CFArrayGetValueAtIndex(keys,i),&v);
    if (err) v = AXValueCreate(kAXValueTypeAXError,&err);
    CFArrayAppendValue(results,v); CFRelease(v);
  }
  *out = results;
  return kAXErrorSuccess;
}
#define CGSessionCopyCurrentDictionary session
#define CGWindowListCopyWindowInfo benchList
#define AXUIElementCopyElementAtPosition benchHit
#define AXUIElementCopyAttributeValues peers
#define AXUIElementCopyAttributeValue single
#define AXUIElementCopyMultipleAttributeValues batch
#define _AXUIElementGetWindow benchWindow
#include "../native/point_mac.m"
AXError benchWindow(AXUIElementRef el, CGWindowID *out) { return win(el,out); }

static void fixture(void) {
  for (int i=0;i<76;i++) nodes[i] = AXUIElementCreateApplication(900000+i);
  children = CFArrayCreate(NULL,(const void **)nodes,64,&kCFTypeArrayCallBacks);
  CGSize size = CGSizeMake(100,40);
  sizeValue = AXValueCreate(kAXValueTypeCGSize,&size);
  for (int i=0;i<2;i++) {
    CGPoint p = CGPointMake(100+i*100,100);
    positions[i] = AXValueCreate(kAXValueTypeCGPoint,&p);
  }
  NSMutableArray *a = [NSMutableArray array];
  for (int i=0;i<32;i++) {
    CFDictionaryRef b = CGRectCreateDictionaryRepresentation(CGRectMake(i==31 ? 0 : 500,0,400,300));
    [a addObject:@{(__bridge NSString *)kCGWindowOwnerPID:@999999,(__bridge NSString *)kCGWindowNumber:@(11+i),
      (__bridge NSString *)kCGWindowBounds:(__bridge NSDictionary *)b,(__bridge NSString *)kCGWindowOwnerName:@"Charts"}];
    CFRelease(b);
  }
  table = CFRetain((__bridge CFArrayRef)a);
}
static void readPoint(int x,int mode) {
  long long len;
  comma_point_generation(++generation);
  char *j = comma_point_read(generation,x,120,mode,999999,42,100,100,100,40,&len);
  assert(j && len>0 && strstr(j,"Quarterly sales"));
  assert(strstr(j,mode ? "\"siblings\"" : "\"summary\""));
  comma_point_free(j);
}
static int order(const void *a,const void *b) {
  uint64_t x=*(const uint64_t *)a,y=*(const uint64_t *)b;
  return (x>y)-(x<y);
}
static void measure(const char *name,int cross,int mode,int real) {
  liveList = real;
#ifndef POINT_BASELINE
  comma_point_begin_session();
#endif
  readPoint(120,0);
  unsigned n=0;
  static uint64_t times[1000000];
  lists=hits=attrs=locks=windows=0;
  uint64_t start=now();
  do {
    uint64_t t=now();
    readPoint(120+(cross && !(n&1) ? 100 : 0),mode);
    times[n++]=now()-t;
  } while (n<1000000 && (n<100 || now()-start<300000000));
#ifndef POINT_BASELINE
  comma_point_end_session();
#endif
  double ms=(now()-start)/1e6;
  qsort(times,n,sizeof(*times),order);
  printf("%s,%u,%.1f,%.3f,%.3f,%.3f,%.4f,%.4f,%.4f,%.4f,%.4f\n",name,n,ms,
    times[(n-1)/2]/1e3,times[(n-1)*95/100]/1e3,times[(n-1)*99/100]/1e3,
    (double)lists/n,(double)hits/n,(double)attrs/n,(double)windows/n,(double)locks/n);
}
#ifndef POINT_BASELINE
static void checkSession(void) {
  comma_point_begin_session();
  readPoint(120,0);
  unsigned cold = lists, reads = texts;
  readPoint(121,0);
  assert(lists == cold && texts == reads);
  // Same identity, same geometry, changed protection. No cached authorization on click
  // or when a different child under that ancestor becomes the hover target.
  denyAncestor = YES;
  long long len;
  char *preview = comma_point_read(generation,220,120,0,0,0,0,0,0,0,&len);
  assert(preview && strstr(preview,"\"protected\":true") && texts == reads);
  comma_point_free(preview);
  assert(!comma_point_read(generation,120,120,1,999999,42,100,100,100,40,&len));
  assert(lists == cold+1 && texts == reads);
  denyAncestor = NO; failParent = YES;
  assert(!comma_point_read(generation,120,120,1,999999,42,100,100,100,40,&len));
  assert(texts == reads);
  failParent = NO;
  readPoint(120,0);
  [CommaPointLock revoke:nil];
  assert(!comma_point_read(generation,120,120,0,0,0,0,0,0,0,&len));
  assert(comma_point_is_screen_locked());
  comma_point_end_session();
  locked = YES;
  comma_point_begin_session();
  assert(comma_point_revoked());
  locked = NO;
  assert(comma_point_revoked());
  comma_point_end_session();
  comma_point_begin_session();
  cold = lists; reads = texts;
  readPoint(120,0);
  assert(lists == cold+1 && texts > reads);
  failLockAt = locks+2; // Worker entered unlocked, but the final authoritative check fails.
  assert(!comma_point_read(generation,120,120,1,999999,42,100,100,100,40,&len));
  assert(comma_point_revoked() && !len);
  failLockAt = 0;
  comma_point_end_session();
}
#endif
int main(void) {
  @autoreleasepool {
    fixture();
#ifndef POINT_BASELINE
    checkSession();
#endif
    puts("scenario,n,ms,p50_us,p95_us,p99_us,list,hit,attrs,window,lock");
    for (int i=0;i<3;i++) {
      measure("same",0,0,0);
      measure("cross",1,0,0);
      measure("snapshot",0,1,0);
      measure("live-list+same",0,0,1);
      measure("live-list+cross",1,0,1);
      measure("live-list+snapshot",0,1,1);
    }
    CFRelease(table); CFRelease(children); CFRelease(sizeValue);
    for (int i=0;i<2;i++) CFRelease(positions[i]);
    for (int i=0;i<76;i++) CFRelease(nodes[i]);
  }
}
