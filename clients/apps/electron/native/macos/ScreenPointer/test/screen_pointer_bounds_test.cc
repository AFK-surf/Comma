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
    Check(!screen_pointer::IsSensitivePasteboardType(screen_pointer::kInternalClipboardRestoreType), __LINE__);

    Check(screen_pointer::IsInternalClipboardRestoreType("surf.comma.proactivity.clipboard-restore"), __LINE__);
    Check(!screen_pointer::IsInternalClipboardRestoreType("public.utf8-plain-text"), __LINE__);
    Check(!screen_pointer::IsInternalClipboardRestoreType("public.png"), __LINE__);
    Check(!screen_pointer::IsInternalClipboardRestoreType("public.file-url"), __LINE__);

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
    // Unreadable selection range -> fail closed when range was previously readable or in replace mode;
    // AXValue-only insert controls (no range at pick or paste time) stay insertable.
    Check(!screen_pointer::RefocusedSelectionSafe(false, true, 12, 0, false, 0, 0), __LINE__);
    Check(screen_pointer::RefocusedSelectionSafe(false, false, 0, 0, false, 0, 0), __LINE__);
    Check(!screen_pointer::RefocusedSelectionSafe(true, false, 0, 0, false, 0, 0), __LINE__);
    Check(!screen_pointer::RefocusedSelectionSafe(true, false, 0, 0, true, 5, 10), __LINE__);
  }

  // 17. Region capture helpers: atomic leaf roles, window bounds match, SCK pixel crop, and >4MB downsample sizing.
  {
    Check(screen_pointer::IsAtomicLeafRole("AXStaticText"), __LINE__);
    Check(screen_pointer::IsAtomicLeafRole("AXImage"), __LINE__);
    Check(screen_pointer::IsAtomicLeafRole("AXHeading"), __LINE__);
    Check(screen_pointer::IsAtomicLeafRole("AXCheckBox"), __LINE__);
    Check(!screen_pointer::IsAtomicLeafRole("AXSecureTextField"), __LINE__);
    Check(!screen_pointer::IsAtomicLeafRole("AXTextField"), __LINE__);
    Check(!screen_pointer::IsAtomicLeafRole("AXGroup"), __LINE__);
    Check(!screen_pointer::IsAtomicLeafRole("AXWebArea"), __LINE__);

    Check(screen_pointer::WindowBoundsMatch(CGRectMake(100, 100, 1200, 800), CGRectMake(102, 98, 1203, 797)), __LINE__);
    Check(!screen_pointer::WindowBoundsMatch(CGRectMake(100, 100, 1200, 800), CGRectMake(110, 100, 1200, 800)), __LINE__);

    CGRect px = CGRectZero;
    // Retina 2x full-window (2400x1600) for window at (100, 100, 1200, 800); region (250, 200, 300, 150) -> (300, 200, 600, 300) px.
    Check(screen_pointer::ComputePixelCropRect(win, CGRectMake(250, 200, 300, 150), 2400, 1600, &px), __LINE__);
    Check(EqRect(px, CGRectMake(300, 200, 600, 300)), __LINE__);
    // Disjoint region -> false.
    Check(!screen_pointer::ComputePixelCropRect(win, CGRectMake(2000, 2000, 100, 100), 2400, 1600, &px), __LINE__);
    Check(!screen_pointer::ComputePixelCropRect(win, CGRectMake(250, 200, 300, 150), 0, 1600, &px), __LINE__);

    size_t nw = 0, nh = 0;
    Check(screen_pointer::ComputeHalfSize(2400, 1600, &nw, &nh) && nw == 1200 && nh == 800, __LINE__);
    Check(!screen_pointer::ComputeHalfSize(1, 1, &nw, &nh), __LINE__);
  }

  // 18. ClickFocusBounds centers around click, clamps to window edges, fits small windows, and rejects invalid inputs.
  {
    CGRect out = CGRectZero;
    Check(screen_pointer::ClickFocusBounds(CGPointMake(700, 500), win, &out), __LINE__);
    Check(EqRect(out, CGRectMake(380, 260, 640, 480)), __LINE__);
    Check(screen_pointer::ClickFocusBounds(CGPointMake(110, 110), win, &out), __LINE__);
    Check(EqRect(out, CGRectMake(100, 100, 640, 480)), __LINE__);
    Check(screen_pointer::ClickFocusBounds(CGPointMake(1290, 890), win, &out), __LINE__);
    Check(EqRect(out, CGRectMake(660, 420, 640, 480)), __LINE__);
    const CGRect smallWin = CGRectMake(100, 100, 300, 200);
    Check(screen_pointer::ClickFocusBounds(CGPointMake(150, 150), smallWin, &out), __LINE__);
    Check(EqRect(out, smallWin), __LINE__);
    Check(!screen_pointer::ClickFocusBounds(CGPointMake(50, 300), win, &out), __LINE__);
    Check(!screen_pointer::ClickFocusBounds(CGPointMake(105, 150), CGRectMake(100, 100, 11, 200), &out), __LINE__);
    Check(!screen_pointer::ClickFocusBounds(CGPointMake(150, 105), CGRectMake(100, 100, 200, 11), &out), __LINE__);
    const double nan = std::numeric_limits<double>::quiet_NaN();
    const double inf = std::numeric_limits<double>::infinity();
    Check(!screen_pointer::ClickFocusBounds(CGPointMake(nan, 300), win, &out), __LINE__);
    Check(!screen_pointer::ClickFocusBounds(CGPointMake(300, inf), win, &out), __LINE__);
    Check(!screen_pointer::ClickFocusBounds(CGPointMake(300, 300), win, nullptr), __LINE__);
  }

  // 19. Fail-closed AX error classification and unbacked self-drawn region guard.
  {
    using screen_pointer::AxLookupStatus;
    // Only AttributeUnsupported (-25205), NotImplemented (-25208), NoValue (-25212) are benign absent errors.
    Check(screen_pointer::IsBenignAbsentAxError(-25205), __LINE__);
    Check(screen_pointer::IsBenignAbsentAxError(-25208), __LINE__);
    Check(screen_pointer::IsBenignAbsentAxError(-25212), __LINE__);
    Check(!screen_pointer::IsBenignAbsentAxError(-25204), __LINE__);  // kAXErrorCannotComplete
    Check(!screen_pointer::IsBenignAbsentAxError(-25200), __LINE__);  // kAXErrorFailure
    Check(!screen_pointer::IsBenignAbsentAxError(-25202), __LINE__);  // kAXErrorInvalidUIElement
    Check(!screen_pointer::IsBenignAbsentAxError(-25211), __LINE__);  // kAXErrorAPIDisabled
    Check(!screen_pointer::IsBenignAbsentAxError(0), __LINE__);

    // ClassifyAxWindowLookup: Found, Absent (only when healthy & valid or benign absent), Unknown (all error/missing paths).
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, 0, true, true) == AxLookupStatus::Found, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, 0, true, false) == AxLookupStatus::Absent, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, -25205, false, false) == AxLookupStatus::Absent, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, -25208, false, false) == AxLookupStatus::Absent, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, -25212, false, false) == AxLookupStatus::Absent, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(false, true, 0, true, false) == AxLookupStatus::Unknown, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, false, 0, true, false) == AxLookupStatus::Unknown, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, 0, false, false) == AxLookupStatus::Unknown, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, -25204, false, false) == AxLookupStatus::Unknown, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, -25200, false, false) == AxLookupStatus::Unknown, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, -25202, false, false) == AxLookupStatus::Unknown, __LINE__);
    Check(screen_pointer::ClassifyAxWindowLookup(true, true, -25211, false, false) == AxLookupStatus::Unknown, __LINE__);

    // CanAllowUnbackedSelfDrawnRegion: only Absent + no elements + no AX error + unlocked + non-password-manager.
    Check(screen_pointer::CanAllowUnbackedSelfDrawnRegion(false, false, AxLookupStatus::Absent, false, "fail.still.app"), __LINE__);
    Check(!screen_pointer::CanAllowUnbackedSelfDrawnRegion(false, false, AxLookupStatus::Unknown, false, "fail.still.app"), __LINE__);
    Check(!screen_pointer::CanAllowUnbackedSelfDrawnRegion(false, false, AxLookupStatus::Found, false, "fail.still.app"), __LINE__);
    Check(!screen_pointer::CanAllowUnbackedSelfDrawnRegion(false, true, AxLookupStatus::Absent, false, "fail.still.app"), __LINE__);
    Check(!screen_pointer::CanAllowUnbackedSelfDrawnRegion(true, false, AxLookupStatus::Absent, false, "fail.still.app"), __LINE__);
    Check(!screen_pointer::CanAllowUnbackedSelfDrawnRegion(false, false, AxLookupStatus::Absent, true, "fail.still.app"), __LINE__);
    Check(!screen_pointer::CanAllowUnbackedSelfDrawnRegion(false, false, AxLookupStatus::Absent, false, "com.1password.1password"), __LINE__);
    Check(!screen_pointer::CanAllowUnbackedSelfDrawnRegion(false, false, AxLookupStatus::Absent, false, "com.apple.Passwords"), __LINE__);
  }

  // 20. Self-process AX hit-test retries inside target AXWindow when the overlay intercepts the hit.
  {
    Check(screen_pointer::ShouldRetryAxHitInWindow(true, true, true, 900, 100, true), __LINE__);
    Check(screen_pointer::ShouldRetryAxHitInWindow(true, false, false, 0, 100, false), __LINE__);
    Check(!screen_pointer::ShouldRetryAxHitInWindow(true, true, true, 100, 100, false), __LINE__);
    Check(!screen_pointer::ShouldRetryAxHitInWindow(true, true, true, 200, 100, false), __LINE__);
    Check(!screen_pointer::ShouldRetryAxHitInWindow(false, true, true, 900, 100, true), __LINE__);
    Check(!screen_pointer::ShouldRetryAxHitInWindow(false, false, false, 0, 100, false), __LINE__);
  }

  // 21. AXEnhancedUserInterface allowlist permits only WeChat Qt and rejects Safari/Xcode/empty.
  {
    Check(screen_pointer::IsEnhancedAXAllowlistedBundle("com.tencent.xinWeChat"), __LINE__);
    Check(!screen_pointer::IsEnhancedAXAllowlistedBundle("com.apple.Safari"), __LINE__);
    Check(!screen_pointer::IsEnhancedAXAllowlistedBundle("com.apple.dt.Xcode"), __LINE__);
    Check(!screen_pointer::IsEnhancedAXAllowlistedBundle("com.tencent.xinWeChat.helper"), __LINE__);
    Check(!screen_pointer::IsEnhancedAXAllowlistedBundle(""), __LINE__);
  }

  // 22. External fill-back key-window handoff & fail-closed AX window attribute classification.
  {
    // Yield ONLY visible key non-activating panels; regular/alwaysOnTop windows, hidden, and non-key panels stay untouched.
    Check(screen_pointer::ShouldYieldSelfKeyWindowForExternalFill(true, true, true), __LINE__);
    Check(!screen_pointer::ShouldYieldSelfKeyWindowForExternalFill(true, true, false), __LINE__);
    Check(!screen_pointer::ShouldYieldSelfKeyWindowForExternalFill(true, false, true), __LINE__);
    Check(!screen_pointer::ShouldYieldSelfKeyWindowForExternalFill(false, true, true), __LINE__);

    using screen_pointer::AxWindowAttrState;
    using screen_pointer::FocusedWindowCheck;

    // ClassifyAxWindowAttr separates Resolved, benign Absent, and Unresolvable (hard AX error or _AXUIElementGetWindow error).
    Check(screen_pointer::ClassifyAxWindowAttr(0, true, true, 0) == AxWindowAttrState::Resolved, __LINE__);
    Check(screen_pointer::ClassifyAxWindowAttr(0, true, true, -25204) == AxWindowAttrState::Unresolvable, __LINE__);
    Check(screen_pointer::ClassifyAxWindowAttr(0, false, true, 0) == AxWindowAttrState::Unresolvable, __LINE__);
    Check(screen_pointer::ClassifyAxWindowAttr(0, true, false, 0) == AxWindowAttrState::Unresolvable, __LINE__);
    Check(screen_pointer::ClassifyAxWindowAttr(-25212, false, true, 0) == AxWindowAttrState::Absent, __LINE__);
    Check(screen_pointer::ClassifyAxWindowAttr(-25205, false, true, 0) == AxWindowAttrState::Absent, __LINE__);
    Check(screen_pointer::ClassifyAxWindowAttr(-25208, false, true, 0) == AxWindowAttrState::Absent, __LINE__);
    Check(screen_pointer::ClassifyAxWindowAttr(-25204, false, true, 0) == AxWindowAttrState::Unresolvable, __LINE__);
    Check(screen_pointer::ClassifyAxWindowAttr(-25211, false, true, 0) == AxWindowAttrState::Unresolvable, __LINE__);

    // ClassifyFocusedWindow: strict kAXFocusedWindow precedence; never fall back to kAXMainWindow when focused is Unresolvable.
    Check(screen_pointer::ClassifyFocusedWindow(AxWindowAttrState::Resolved, 100, AxWindowAttrState::Resolved, 100, 100) == FocusedWindowCheck::FocusedMatches, __LINE__);
    Check(screen_pointer::ClassifyFocusedWindow(AxWindowAttrState::Resolved, 900, AxWindowAttrState::Resolved, 100, 100) == FocusedWindowCheck::Mismatch, __LINE__);
    Check(screen_pointer::ClassifyFocusedWindow(AxWindowAttrState::Unresolvable, 0, AxWindowAttrState::Resolved, 100, 100) == FocusedWindowCheck::Unresolvable, __LINE__);
    Check(screen_pointer::ClassifyFocusedWindow(AxWindowAttrState::Absent, 0, AxWindowAttrState::Resolved, 100, 100) == FocusedWindowCheck::MainMatchesNeedsKey, __LINE__);
    Check(screen_pointer::ClassifyFocusedWindow(AxWindowAttrState::Absent, 0, AxWindowAttrState::Resolved, 200, 100) == FocusedWindowCheck::Mismatch, __LINE__);
    Check(screen_pointer::ClassifyFocusedWindow(AxWindowAttrState::Absent, 0, AxWindowAttrState::Absent, 0, 100) == FocusedWindowCheck::Pending, __LINE__);
    Check(screen_pointer::ClassifyFocusedWindow(AxWindowAttrState::Absent, 0, AxWindowAttrState::Unresolvable, 0, 100) == FocusedWindowCheck::Unresolvable, __LINE__);
    Check(screen_pointer::ClassifyFocusedWindow(AxWindowAttrState::Resolved, 0, AxWindowAttrState::Resolved, 0, 0) == FocusedWindowCheck::Mismatch, __LINE__);

    // Only FocusedMatches and MainMatchesNeedsKey are paste-ready; Pending, Unresolvable, and Mismatch fail closed.
    Check(screen_pointer::IsFocusedWindowReadyForPaste(FocusedWindowCheck::FocusedMatches), __LINE__);
    Check(screen_pointer::IsFocusedWindowReadyForPaste(FocusedWindowCheck::MainMatchesNeedsKey), __LINE__);
    Check(!screen_pointer::IsFocusedWindowReadyForPaste(FocusedWindowCheck::Pending), __LINE__);
    Check(!screen_pointer::IsFocusedWindowReadyForPaste(FocusedWindowCheck::Unresolvable), __LINE__);
    Check(!screen_pointer::IsFocusedWindowReadyForPaste(FocusedWindowCheck::Mismatch), __LINE__);
    Check(screen_pointer::IsFocusedWindowTransient(FocusedWindowCheck::Pending), __LINE__);
    Check(screen_pointer::IsFocusedWindowTransient(FocusedWindowCheck::Unresolvable), __LINE__);
    Check(!screen_pointer::IsFocusedWindowTransient(FocusedWindowCheck::Mismatch), __LINE__);
    Check(!screen_pointer::IsFocusedWindowTransient(FocusedWindowCheck::FocusedMatches), __LINE__);
  }

  std::puts("screen_pointer_bounds_test: PASS");
  return 0;
}
