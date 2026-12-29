/* Native regression test (macOS): input method candidate window level stand-in (ime_level_mac.m).
 *
 * At process load, `MBView` gets `-windowLevel` if it does not answer it already: detached it returns
 * `NSNormalWindowLevel`, attached to a real deferred `NSWindow` it tracks `NSStatusWindowLevel` (25) and
 * `NSFloatingWindowLevel` (3), and a second install returns 2. A class that already answers `-windowLevel`, or a
 * subclass that inherits it, is left alone (returns 2, keeps its own value); an absent class name or NULL returns 0.
 *
 *   cc -std=gnu11 -Wall -Wextra -Werror ime_level_mac_test.m -framework AppKit -o <dir>/ime_level_mac_test
 *   <dir>/ime_level_mac_test
 */
#import <AppKit/AppKit.h>
#include <assert.h>
#include <stdio.h>
#include <unistd.h>

@interface MBView : NSView
@end
@implementation MBView
@end

@interface OwnLevelView : NSView
- (NSInteger)windowLevel;
@end
@implementation OwnLevelView
- (NSInteger)windowLevel {
  return 7;
}
@end

@interface OwnLevelSubView : OwnLevelView
@end
@implementation OwnLevelSubView
@end

#include "ime_level_mac.m"

int main(void) {
  alarm(30);
  @autoreleasepool {
    /* 1. Unimplemented -> installed at process load (checked before any manual install). */
    assert([MBView instancesRespondToSelector:@selector(windowLevel)]);
    assert(comma_ime_level_install_on("MBView") == 2);

    [NSApplication sharedApplication];
    MBView *v = [[MBView alloc] initWithFrame:NSMakeRect(0, 0, 80, 40)];
    assert([(id<NSTextInputClient>)v windowLevel] == NSNormalWindowLevel);

    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                              styleMask:NSWindowStyleMaskBorderless
                                                backing:NSBackingStoreBuffered
                                                  defer:YES];
    [w.contentView addSubview:v];
    w.level = NSStatusWindowLevel;
    assert([(id<NSTextInputClient>)v windowLevel] == 25);
    w.level = NSFloatingWindowLevel;
    assert([(id<NSTextInputClient>)v windowLevel] == 3);
    [v removeFromSuperview];
#if !__has_feature(objc_arc)
    [v release];
    [w release];
#endif

    /* 2. Already implemented (directly or inherited) -> untouched. */
    assert(comma_ime_level_install_on("OwnLevelView") == 2);
    OwnLevelView *own = [[OwnLevelView alloc] initWithFrame:NSMakeRect(0, 0, 20, 20)];
    assert([own windowLevel] == 7);
#if !__has_feature(objc_arc)
    [own release];
#endif

    assert(comma_ime_level_install_on("OwnLevelSubView") == 2);
    OwnLevelSubView *sub = [[OwnLevelSubView alloc] initWithFrame:NSMakeRect(0, 0, 20, 20)];
    assert([sub windowLevel] == 7);
#if !__has_feature(objc_arc)
    [sub release];
#endif

    /* 3. Absent class or NULL -> 0. */
    assert(comma_ime_level_install_on("CommaNoSuchImeViewClass") == 0);
    assert(comma_ime_level_install_on(NULL) == 0);
  }
  puts("ime_level_mac_test: ok");
  return 0;
}
