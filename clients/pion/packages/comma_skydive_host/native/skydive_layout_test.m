// Standalone macOS test. Read installed layouts without switching the user's
// input source or posting keyboard events. Link the host's C sources and frameworks.
#import <CoreGraphics/CoreGraphics.h>
#define CGEventPost(tap,event) ((void)(event))
#include "skydive_os_mac.m"
#include <assert.h>

static void check_layout(CFStringRef name, const char *keys) {
  const CGKeyCode expected[] = {0,12,6,13,16};
  NSDictionary *filter = @{(__bridge NSString *)kTISPropertyInputSourceID:(__bridge NSString *)name};
  CFArrayRef sources = TISCreateInputSourceList((__bridge CFDictionaryRef)filter,true);
  assert(sources && CFArrayGetCount(sources));
  TISInputSourceRef source = (TISInputSourceRef)CFArrayGetValueAtIndex(sources,0);
  for (size_t i=0; i<sizeof expected/sizeof *expected; ++i) {
    sd_key key = mac_source_key(source,keys[i]);
    assert(key.code_plus_one == expected[i]+1 && !key.shift);
  }
  if (CFEqual(name, CFSTR("com.apple.keylayout.German"))) {
    assert(!mac_source_key(source,'@').code_plus_one);
    assert(!mac_source_key(source,'^').code_plus_one);
    assert(!mac_source_key(source,'`').code_plus_one);
    assert(mac_source_key(source,'/').shift);
    assert(mac_source_key(source,'+').code_plus_one && !mac_source_key(source,'+').shift);
  } else if (CFEqual(name, CFSTR("com.apple.keylayout.French"))) {
    assert(mac_source_key(source,'1').shift);
  } else {
    assert(mac_source_key(source,'@').shift && mac_source_key(source,'+').shift);
  }
  CFRelease(sources);
}

int main(void) {
  @autoreleasepool {
    check_layout(CFSTR("com.apple.keylayout.US"),"aqzwy");
    check_layout(CFSTR("com.apple.keylayout.French"),"qawzy");
    check_layout(CFSTR("com.apple.keylayout.German"),"aqywz");
    check_layout(CFSTR("com.apple.keylayout.US"),"aqzwy");
    held_chars.keys['/'] = (sd_key){27,1};
    assert(!sd_os_key_event("/",1) && auto_shift);
    assert(!sd_os_key_event("shift",1) && !auto_shift);
    assert(!sd_os_key_event("/",0) && (g_held_mods & kCGEventFlagMaskShift));
    assert(!sd_os_key_event("shift",0) && !g_held_mods);
    CGKeyCode code;
    assert(!mac_source_key(NULL,'a').code_plus_one);
    assert(lookup_mac_keycode("a",&code) && code==0);
    assert(lookup_mac_keycode("cmd",&code) && code==55);
    assert(lookup_mac_keycode("f1",&code) && code==122);
    puts("TIS US / French / German / US, missing layout and fixed keys OK");
  }
  return 0;
}
