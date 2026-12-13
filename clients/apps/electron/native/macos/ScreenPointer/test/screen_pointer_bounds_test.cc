#include "../src/screen_pointer_bounds.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <limits>

namespace {
void Check(bool ok, int line) {
  if (!ok) {
    std::fprintf(stderr, "screen_pointer_bounds_test failed at line %d\n", line);
    std::exit(1);
  }
}
bool EqRect(CGRect a, CGRect b) {
  return std::abs(a.origin.x - b.origin.x) < 1e-6 &&
         std::abs(a.origin.y - b.origin.y) < 1e-6 &&
         std::abs(a.size.width - b.size.width) < 1e-6 &&
         std::abs(a.size.height - b.size.height) < 1e-6;
}
}  // namespace

int main() {
  const CGRect win = CGRectMake(100, 100, 1200, 800);
  const CGPoint pt = CGPointMake(300, 300);

  // 1. Stale/off-screen leaf not containing cursor is rejected (falls back to window).
  {
    screen_pointer::ClimbState st;
    Check(!screen_pointer::EvalClimbStep(0, "AXStaticText", true, CGRectMake(700, 300, 120, 20), win, pt, st), __LINE__);
    Check(!st.hasBounds, __LINE__);
    Check(!st.climbing, __LINE__);
  }

  // 2. Leaf extending past window edge is clipped to win.b.
  {
    screen_pointer::ClimbState st;
    Check(screen_pointer::EvalClimbStep(0, "AXButton", true, CGRectMake(50, 280, 300, 40), win, pt, st), __LINE__);
    Check(st.hasBounds, __LINE__);
    Check(EqRect(st.bounds, CGRectMake(100, 280, 250, 40)), __LINE__);
  }

  // 3. >= 80% window area leaf or cross-column giant AXGroup is rejected.
  {
    screen_pointer::ClimbState st;
    Check(!screen_pointer::EvalClimbStep(0, "AXGroup", true, CGRectMake(100, 100, 1100, 750), win, pt, st), __LINE__);
    Check(!st.hasBounds, __LINE__);
    Check(!st.climbing, __LINE__);
  }
  {
    screen_pointer::ClimbState st;
    Check(screen_pointer::EvalClimbStep(0, "AXStaticText", true, CGRectMake(250, 290, 100, 18), win, pt, st), __LINE__);
    Check(!screen_pointer::EvalClimbStep(1, "AXGroup", true, CGRectMake(120, 150, 950, 400), win, pt, st), __LINE__);
    Check(!st.climbing, __LINE__);
    Check(EqRect(st.bounds, CGRectMake(250, 290, 100, 18)), __LINE__);
  }

  // 4a. AXStaticText climbs to AXRow (360x60) and stops immediately before outer AXGroup (400x300).
  {
    screen_pointer::ClimbState st;
    Check(screen_pointer::EvalClimbStep(0, "AXStaticText", true, CGRectMake(250, 290, 100, 18), win, pt, st), __LINE__);
    Check(screen_pointer::EvalClimbStep(1, "AXRow", true, CGRectMake(200, 270, 360, 60), win, pt, st), __LINE__);
    Check(!st.climbing, __LINE__);
    Check(EqRect(st.bounds, CGRectMake(200, 270, 360, 60)), __LINE__);
    Check(!screen_pointer::EvalClimbStep(2, "AXGroup", true, CGRectMake(180, 200, 400, 300), win, pt, st), __LINE__);
    Check(EqRect(st.bounds, CGRectMake(200, 270, 360, 60)), __LINE__);
  }

  // 4b. AXStaticText -> inline wrapper AXGroup (140x22) -> card AXGroup (280x96) stops before multi-card AXGroup (600x400).
  {
    screen_pointer::ClimbState st;
    Check(screen_pointer::EvalClimbStep(0, "AXStaticText", true, CGRectMake(250, 290, 100, 18), win, pt, st), __LINE__);
    Check(screen_pointer::EvalClimbStep(1, "AXGroup", true, CGRectMake(240, 288, 140, 22), win, pt, st), __LINE__);
    Check(st.climbing, __LINE__);
    Check(screen_pointer::EvalClimbStep(2, "AXGroup", true, CGRectMake(200, 260, 280, 96), win, pt, st), __LINE__);
    Check(!st.climbing, __LINE__);
    Check(EqRect(st.bounds, CGRectMake(200, 260, 280, 96)), __LINE__);
    Check(!screen_pointer::EvalClimbStep(3, "AXGroup", true, CGRectMake(150, 200, 600, 400), win, pt, st), __LINE__);
    Check(EqRect(st.bounds, CGRectMake(200, 260, 280, 96)), __LINE__);
  }

  // 4c. AXStaticText -> inline wrapper AXGroup (140x22) -> AXSplitGroup stops immediately.
  {
    screen_pointer::ClimbState st;
    Check(screen_pointer::EvalClimbStep(0, "AXStaticText", true, CGRectMake(250, 290, 100, 18), win, pt, st), __LINE__);
    Check(screen_pointer::EvalClimbStep(1, "AXGroup", true, CGRectMake(240, 288, 140, 22), win, pt, st), __LINE__);
    Check(st.climbing, __LINE__);
    Check(!screen_pointer::EvalClimbStep(2, "AXSplitGroup", true, CGRectMake(150, 150, 600, 400), win, pt, st), __LINE__);
    Check(!st.climbing, __LINE__);
    Check(EqRect(st.bounds, CGRectMake(240, 288, 140, 22)), __LINE__);
  }

  // 5. Normal-sized standalone block (AXButton / AXGroup card) does not climb to outer container.
  {
    screen_pointer::ClimbState st;
    Check(screen_pointer::EvalClimbStep(0, "AXGroup", true, CGRectMake(200, 260, 280, 96), win, pt, st), __LINE__);
    Check(!st.climbing, __LINE__);
    Check(!screen_pointer::EvalClimbStep(1, "AXGroup", true, CGRectMake(150, 200, 600, 400), win, pt, st), __LINE__);
    Check(EqRect(st.bounds, CGRectMake(200, 260, 280, 96)), __LINE__);
  }

  // 6. Oversized AXRow (> 400px height or >= 60% winArea) is rejected.
  {
    screen_pointer::ClimbState st;
    Check(screen_pointer::EvalClimbStep(0, "AXStaticText", true, CGRectMake(250, 290, 100, 18), win, pt, st), __LINE__);
    Check(!screen_pointer::EvalClimbStep(1, "AXRow", true, CGRectMake(150, 120, 400, 450), win, pt, st), __LINE__);
    Check(!st.climbing, __LINE__);
    Check(EqRect(st.bounds, CGRectMake(250, 290, 100, 18)), __LINE__);
  }

  // 7. Leaf without geometry can climb to a valid compact parent.
  {
    screen_pointer::ClimbState st;
    Check(!screen_pointer::EvalClimbStep(0, "AXStaticText", false, CGRectZero, win, pt, st), __LINE__);
    Check(!st.hasBounds, __LINE__);
    Check(st.climbing, __LINE__);
    Check(screen_pointer::EvalClimbStep(1, "AXRow", true, CGRectMake(200, 270, 360, 60), win, pt, st), __LINE__);
    Check(st.hasBounds, __LINE__);
    Check(!st.climbing, __LINE__);
    Check(EqRect(st.bounds, CGRectMake(200, 270, 360, 60)), __LINE__);
  }

  // 8. Z-order self-window occlusion and visibility rules.
  {
    const screen_pointer::WindowLayer stack[] = {
      {CGRectMake(100, 100, 500, 500), 1.0, true},   // Foreground Comma window
      {CGRectMake(100, 100, 900, 700), 1.0, false},  // Background Slack window
    };
    Check(screen_pointer::PickTopWindow(stack, 2, CGPointMake(250, 250)) == -1, __LINE__);
    Check(screen_pointer::PickTopWindow(stack, 2, CGPointMake(750, 250)) == 1, __LINE__);

    const screen_pointer::WindowLayer transparentSelf[] = {
      {CGRectMake(100, 100, 500, 500), 0.01, true},  // Transparent self window does not occlude
      {CGRectMake(100, 100, 900, 700), 1.0, false},
    };
    Check(screen_pointer::PickTopWindow(transparentSelf, 2, CGPointMake(250, 250)) == 1, __LINE__);
  }

  // 9. Password managers are excluded from AXManualAccessibility probing; CEF apps like Spotify are allowed.
  {
    Check(screen_pointer::IsPasswordManagerBundle("com.1password.1password"), __LINE__);
    Check(screen_pointer::IsPasswordManagerBundle("com.bitwarden.desktop"), __LINE__);
    Check(screen_pointer::IsPasswordManagerBundle("org.keepassxc.keepassxc"), __LINE__);
    Check(screen_pointer::IsPasswordManagerBundle("com.apple.keychainaccess"), __LINE__);
    Check(screen_pointer::IsPasswordManagerBundle("com.apple.Passwords"), __LINE__);
    Check(!screen_pointer::IsPasswordManagerBundle("com.spotify.client"), __LINE__);
    Check(!screen_pointer::IsPasswordManagerBundle("com.tinyspeck.slackmacgap"), __LINE__);
    Check(!screen_pointer::IsPasswordManagerBundle(""), __LINE__);
  }

  // 10. ClipRegionBounds clips dragged regions to window bounds and enforces 12x12 minimum.
  {
    CGRect out = CGRectZero;
    // Completely inside window.
    Check(screen_pointer::ClipRegionBounds(CGRectMake(200, 200, 320, 180), win, &out), __LINE__);
    Check(EqRect(out, CGRectMake(200, 200, 320, 180)), __LINE__);
    // Crosses window top-left edge -> clipped to win.
    Check(screen_pointer::ClipRegionBounds(CGRectMake(50, 80, 200, 120), win, &out), __LINE__);
    Check(EqRect(out, CGRectMake(100, 100, 150, 100)), __LINE__);
    // Clipped width < 12px -> rejected.
    Check(!screen_pointer::ClipRegionBounds(CGRectMake(20, 200, 90, 100), win, &out), __LINE__);
    // Clipped height < 12px -> rejected.
    Check(!screen_pointer::ClipRegionBounds(CGRectMake(200, 20, 100, 90), win, &out), __LINE__);
    // Disjoint from window -> rejected.
    Check(!screen_pointer::ClipRegionBounds(CGRectMake(1400, 200, 100, 100), win, &out), __LINE__);
    // Drag itself < 12px -> rejected.
    Check(!screen_pointer::ClipRegionBounds(CGRectMake(200, 200, 11, 100), win, &out), __LINE__);
    // NaN / Inf drag coordinates -> rejected.
    const double nan = std::numeric_limits<double>::quiet_NaN();
    const double inf = std::numeric_limits<double>::infinity();
    Check(!screen_pointer::ClipRegionBounds(CGRectMake(nan, 200, 100, 100), win, &out), __LINE__);
    Check(!screen_pointer::ClipRegionBounds(CGRectMake(200, 200, inf, 100), win, &out), __LINE__);
  }

  // 11. RegionOccludedBy detects foreground self/third-party occlusion and ignores background/invisible layers.
  {
    const screen_pointer::WindowLayer layers[] = {
      {CGRectMake(100, 100, 120, 120), 1.0, true},   // Foreground Comma self window
      {CGRectMake(500, 100, 140, 140), 1.0, false},  // Foreground 1Password/third-party window
      {CGRectMake(300, 300, 40, 40), 0.01, false},   // Invisible overlay does not occlude
      {CGRectMake(100, 100, 800, 600), 1.0, false},  // Target window (idx 3)
      {CGRectMake(250, 250, 300, 300), 1.0, false},  // Background window behind target (idx 4)
    };
    Check(screen_pointer::RegionOccludedBy(layers, 5, 3, CGRectMake(180, 180, 200, 150)) == 0, __LINE__);
    Check(screen_pointer::RegionOccludedBy(layers, 5, 3, CGRectMake(400, 180, 150, 120)) == 1, __LINE__);
    Check(screen_pointer::RegionOccludedBy(layers, 5, 3, CGRectMake(250, 250, 200, 150)) == -1, __LINE__);
    Check(screen_pointer::RegionOccludedBy(layers, 5, 3, CGRectMake(290, 290, 80, 80)) == -1, __LINE__);
  }

  // 12. Editable target detection: distinguishes editable controls & contentEditable from read-only/protected/password managers.
  {
    Check(screen_pointer::IsEditableRole("AXTextArea", ""), __LINE__);
    Check(screen_pointer::IsEditableRole("AXTextField", ""), __LINE__);
    Check(screen_pointer::IsEditableRole("AXComboBox", ""), __LINE__);
    Check(screen_pointer::IsEditableRole("AXSearchField", ""), __LINE__);
    Check(screen_pointer::IsEditableRole("AXTextField", "AXSearchField"), __LINE__);
    Check(!screen_pointer::IsEditableRole("AXStaticText", ""), __LINE__);
    Check(!screen_pointer::IsEditableRole("AXWebArea", ""), __LINE__);

    // Editable AXTextArea / AXTextField with settable value or selected text.
    Check(screen_pointer::IsEditableTarget("AXTextArea", "", true, false, false, false, "com.apple.Notes"), __LINE__);
    Check(screen_pointer::IsEditableTarget("AXTextField", "", false, true, false, false, "com.tinyspeck.slackmacgap"), __LINE__);
    // Read-only AXTextField (neither value nor selectedText settable) -> rejected.
    Check(!screen_pointer::IsEditableTarget("AXTextField", "", false, false, false, false, "com.apple.Notes"), __LINE__);
    // ContentEditable AXWebArea (settable AXValue or AXSelectedText) -> editable; read-only AXWebArea -> rejected.
    Check(screen_pointer::IsEditableTarget("AXWebArea", "", true, false, false, false, "com.apple.mail"), __LINE__);
    Check(!screen_pointer::IsEditableTarget("AXWebArea", "", false, false, false, false, "com.apple.Safari"), __LINE__);
    // Protected, windowOnly, or password manager -> always rejected.
    Check(!screen_pointer::IsEditableTarget("AXTextArea", "", true, true, true, false, "com.apple.Notes"), __LINE__);
    Check(!screen_pointer::IsEditableTarget("AXTextArea", "", true, true, false, true, "com.apple.Notes"), __LINE__);
    Check(!screen_pointer::IsEditableTarget("AXTextArea", "", true, true, false, false, "com.1password.1password"), __LINE__);
    Check(!screen_pointer::IsEditableTarget("AXTextArea", "", true, true, false, false, "com.apple.Passwords"), __LINE__);
  }

  // 13. Sensitive pasteboard types and clipboard restore changeCount guard.
  {
    Check(screen_pointer::IsSensitivePasteboardType("org.nspasteboard.ConcealedType"), __LINE__);
    Check(screen_pointer::IsSensitivePasteboardType("org.nspasteboard.TransientType"), __LINE__);
    Check(screen_pointer::IsSensitivePasteboardType("org.nspasteboard.AutoGeneratedType"), __LINE__);
    Check(screen_pointer::IsSensitivePasteboardType("com.agilebits.onepassword"), __LINE__);
    Check(screen_pointer::IsSensitivePasteboardType("com.example.PasswordManager"), __LINE__);
    Check(!screen_pointer::IsSensitivePasteboardType("public.utf8-plain-text"), __LINE__);
    Check(!screen_pointer::IsSensitivePasteboardType("public.rtf"), __LINE__);

    Check(screen_pointer::CanRestoreClipboard(42, 42), __LINE__);
    Check(!screen_pointer::CanRestoreClipboard(42, 43), __LINE__);
    Check(!screen_pointer::CanRestoreClipboard(-1, -1), __LINE__);
  }

  // 14. FocusedBoundsMatchesTarget rejects wrong-box focus (e.g. subject field vs compose body) and degenerate rects.
  {
    const CGRect body = CGRectMake(100, 260, 600, 320);
    const CGRect subject = CGRectMake(100, 140, 600, 32);
    // Exact or overlapping focused element matches.
    Check(screen_pointer::FocusedBoundsMatchesTarget(body, body), __LINE__);
    Check(screen_pointer::FocusedBoundsMatchesTarget(CGRectMake(120, 280, 300, 24), body), __LINE__);
    // Disjoint editable field in the same window (subject vs body) is rejected.
    Check(!screen_pointer::FocusedBoundsMatchesTarget(subject, body), __LINE__);
    // Zero-width, zero-height, or NaN bounds are rejected.
    const double nan = std::numeric_limits<double>::quiet_NaN();
    Check(!screen_pointer::FocusedBoundsMatchesTarget(CGRectMake(100, 260, 0, 100), body), __LINE__);
    Check(!screen_pointer::FocusedBoundsMatchesTarget(body, CGRectMake(100, 260, 100, 0)), __LINE__);
    Check(!screen_pointer::FocusedBoundsMatchesTarget(CGRectMake(nan, 260, 100, 100), body), __LINE__);
  }

  // 15. DidPasteMutateTarget confirms real paste mutations and rejects unchanged or unreadable snapshots.
  {
    screen_pointer::EditableAxSnapshot base;
    base.readable = true;
    base.hasCharCount = true;
    base.charCount = 10;
    base.hasSelectionRange = true;
    base.selLocation = 4;
    base.selLength = 3;
    base.hasValue = true;
    base.valueLen = 10;
    base.valueHash = screen_pointer::Fnv1a64("hello worl");

    // Identical snapshot (dropped ⌘V) -> false.
    Check(!screen_pointer::DidPasteMutateTarget(base, base), __LINE__);

    // Unreadable before or after -> fail closed (false).
    screen_pointer::EditableAxSnapshot unreadable;
    Check(!screen_pointer::DidPasteMutateTarget(unreadable, base), __LINE__);
    Check(!screen_pointer::DidPasteMutateTarget(base, unreadable), __LINE__);

    // Character count increased (insert) -> true.
    auto inserted = base;
    inserted.charCount = 15;
    Check(screen_pointer::DidPasteMutateTarget(base, inserted), __LINE__);

    // Same length replacement (value hash changes) -> true.
    auto sameLenReplace = base;
    sameLenReplace.valueHash = screen_pointer::Fnv1a64("hello mars");
    Check(screen_pointer::DidPasteMutateTarget(base, sameLenReplace), __LINE__);

    // Selection range collapsed after paste -> true.
    auto selChanged = base;
    selChanged.selLocation = 7;
    selChanged.selLength = 0;
    Check(screen_pointer::DidPasteMutateTarget(base, selChanged), __LINE__);
  }

  // 16. RefocusedSelectionSafe blocks AppKit NSTextField auto-select-all on insert and expanded selection on replace.
  {
    // Insert mode (!hadSelection): caret preserved (actualLength == 0) -> safe; auto-select-all (actualLength > 0) -> rejected.
    Check(screen_pointer::RefocusedSelectionSafe(false, true, 12, 0, true, 12, 0), __LINE__);
    Check(!screen_pointer::RefocusedSelectionSafe(false, true, 12, 0, true, 0, 48), __LINE__);
    // Replace mode (hadSelection): exact selection preserved -> safe; expanded/shifted selection -> rejected.
    Check(screen_pointer::RefocusedSelectionSafe(true, true, 5, 10, true, 5, 10), __LINE__);
    Check(!screen_pointer::RefocusedSelectionSafe(true, true, 5, 10, true, 0, 48), __LINE__);
    Check(!screen_pointer::RefocusedSelectionSafe(true, true, 5, 10, true, 6, 10), __LINE__);
    // Unreadable selection range -> fail closed.
    Check(!screen_pointer::RefocusedSelectionSafe(false, true, 12, 0, false, 0, 0), __LINE__);
    Check(!screen_pointer::RefocusedSelectionSafe(true, false, 0, 0, true, 5, 10), __LINE__);
  }

  std::puts("screen_pointer_bounds_test: PASS");
  return 0;
}
