/* Temporary stand-in for macOS input method candidate window ordering on elevated windows.
 *
 * Why: the pinned Invar host view (`MBView`) does not answer `NSTextInputClient`'s optional `-windowLevel`. Measured
 * on macOS 27.2.1 with the system Simplified Pinyin input method, the candidate window was then at layer 20 for a
 * normal (0), a floating (3) and a status-level (25) window: in front of the first two, behind the menu bar chat panel
 * (`NSStatusWindowLevel`). With `-windowLevel` answered, it was at layer 26 for the panel, in front of it, and still
 * at 20 for the normal and the floating window.
 *
 * What it does: at process load, installs `-windowLevel` on `MBView` via `class_addMethod`, returning the view's
 * window level (or `NSNormalWindowLevel` when detached).
 *
 * When it does nothing: if `MBView` already answers `-windowLevel` or is absent, it does nothing; it never swizzles
 * or replaces an existing implementation.
 *
 * When to remove: delete this file, `ime_level_mac_test.m`, its `pion.toml` and `comma-pion-macos.yml` entries, and
 * the `AGENTS.md` note once the pinned Invar host implements `-windowLevel` itself. */
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <stdint.h>

static NSInteger comma_ime_window_level(id self, SEL _cmd) {
  (void)_cmd;
  NSWindow *w = [(NSView *)self window];
  return w ? w.level : NSNormalWindowLevel;
}

/* 1: added. 2: the class answers it already, nothing done. 0: no such class, nothing done. */
int32_t comma_ime_level_install_on(const char *cls) {
  Class c = cls ? objc_getClass(cls) : Nil;
  if (c == Nil) return 0;
  if ([c instancesRespondToSelector:@selector(windowLevel)]) return 2;
  return class_addMethod(c, @selector(windowLevel), (IMP)comma_ime_window_level, "q@:") ? 1 : 2;
}

__attribute__((constructor)) static void comma_ime_level_at_load(void) {
  (void)comma_ime_level_install_on("MBView");
}
