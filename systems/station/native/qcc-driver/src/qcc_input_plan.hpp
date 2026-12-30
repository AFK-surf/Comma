#pragma once

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "qcc_protocol.hpp"
#include "qcc_win_hooks.hpp"

namespace comma::qcc {

// Platform-independent Windows virtual-key constants (matching WinUser.h).
inline constexpr uint16_t kVkCancel = 0x03;
inline constexpr uint16_t kVkBack = 0x08;
inline constexpr uint16_t kVkTab = 0x09;
inline constexpr uint16_t kVkReturn = 0x0D;
inline constexpr uint16_t kVkShift = 0x10;
inline constexpr uint16_t kVkControl = 0x11;
inline constexpr uint16_t kVkMenu = 0x12;
inline constexpr uint16_t kVkEscape = 0x1B;
inline constexpr uint16_t kVkSpace = 0x20;
inline constexpr uint16_t kVkPrior = 0x21;
inline constexpr uint16_t kVkNext = 0x22;
inline constexpr uint16_t kVkEnd = 0x23;
inline constexpr uint16_t kVkHome = 0x24;
inline constexpr uint16_t kVkLeft = 0x25;
inline constexpr uint16_t kVkUp = 0x26;
inline constexpr uint16_t kVkRight = 0x27;
inline constexpr uint16_t kVkDown = 0x28;
inline constexpr uint16_t kVkSnapshot = 0x2C;
inline constexpr uint16_t kVkInsert = 0x2D;
inline constexpr uint16_t kVkDelete = 0x2E;
inline constexpr uint16_t kVkLWin = 0x5B;
inline constexpr uint16_t kVkRWin = 0x5C;
inline constexpr uint16_t kVkApps = 0x5D;
inline constexpr uint16_t kVkDivide = 0x6F;
inline constexpr uint16_t kVkF1 = 0x70;
inline constexpr uint16_t kVkNumLock = 0x90;
inline constexpr uint16_t kVkLShift = 0xA0;
inline constexpr uint16_t kVkRShift = 0xA1;
inline constexpr uint16_t kVkLControl = 0xA2;
inline constexpr uint16_t kVkRControl = 0xA3;
inline constexpr uint16_t kVkLMenu = 0xA4;
inline constexpr uint16_t kVkRMenu = 0xA5;
inline constexpr uint16_t kVkOemPlus = 0xBB;
inline constexpr uint16_t kVkOemComma = 0xBC;
inline constexpr uint16_t kVkOemMinus = 0xBD;
inline constexpr uint16_t kVkOemPeriod = 0xBE;

// Win32 SendInput constants mirrored for cross-platform unit testing (static_assert verified against WinSDK).
inline constexpr uint32_t kWinInputMouse = 0U;
inline constexpr uint32_t kWinInputKeyboard = 1U;
inline constexpr uint32_t kWinMouseEventfMove = 0x0001U;
inline constexpr uint32_t kWinMouseEventfLeftDown = 0x0002U;
inline constexpr uint32_t kWinMouseEventfLeftUp = 0x0004U;
inline constexpr uint32_t kWinMouseEventfRightDown = 0x0008U;
inline constexpr uint32_t kWinMouseEventfRightUp = 0x0010U;
inline constexpr uint32_t kWinMouseEventfWheel = 0x0800U;
inline constexpr uint32_t kWinMouseEventfHWheel = 0x01000U;
inline constexpr uint32_t kWinMouseEventfVirtualDesk = 0x4000U;
inline constexpr uint32_t kWinMouseEventfAbsolute = 0x8000U;
inline constexpr uint32_t kWinKeyEventfExtendedKey = 0x0001U;
inline constexpr uint32_t kWinKeyEventfKeyUp = 0x0002U;
inline constexpr uint32_t kWinKeyEventfUnicode = 0x0004U;
inline constexpr int32_t kWinWheelDelta = 120;
inline constexpr double kWheelDeltaPerScreenPt = 1.2;  // 120 WHEEL_DELTA per 100 screen points

// Returns true for all Win32 virtual keys that require KEYEVENTF_EXTENDEDKEY (PS/2 Set 1 E0 prefix).
// Note: Numpad Enter shares VK_RETURN with main Enter and sets PlannedInputOp::extended = true explicitly.
inline constexpr bool is_extended_virtual_key(uint16_t vk) noexcept {
  switch (vk) {
    case kVkCancel:
    case kVkPrior:
    case kVkNext:
    case kVkEnd:
    case kVkHome:
    case kVkLeft:
    case kVkUp:
    case kVkRight:
    case kVkDown:
    case kVkSnapshot:
    case kVkInsert:
    case kVkDelete:
    case kVkLWin:
    case kVkRWin:
    case kVkApps:
    case kVkDivide:
    case kVkNumLock:
    case kVkRControl:
    case kVkRMenu:
      return true;
    default:
      return false;
  }
}

enum class PlannedInputKind {
  kMouseMove,
  kMouseLeftDown,
  kMouseLeftUp,
  kMouseRightDown,
  kMouseRightUp,
  kMouseWheel,
  kMouseHWheel,
  kKeyDown,
  kKeyUp,
  kUnicodeDown,
  kUnicodeUp,
};

struct PlannedInputOp {
  PlannedInputKind kind = PlannedInputKind::kMouseMove;
  int32_t abs_x = 0;
  int32_t abs_y = 0;
  uint16_t vk = 0;
  uint16_t unicode_unit = 0;
  int32_t wheel_delta = 0;
  bool extended = false;
};

struct EncodedWinInput {
  uint32_t type = kWinInputMouse;
  int32_t dx = 0;
  int32_t dy = 0;
  uint32_t mouse_data = 0;
  uint16_t vk = 0;
  uint16_t scan = 0;
  uint32_t flags = 0;
  uint64_t extra_info = 0;
};

struct CharKeyResolution {
  uint16_t vk = 0;
  uint8_t shift_state = 0;  // bit0=Shift, bit1=Ctrl, bit2=Alt; bits 3..7 unsupported
};

using CharKeyResolver = std::function<std::optional<CharKeyResolution>(char)>;
using ScanCodeResolver = std::function<uint16_t(uint16_t vk)>;
using SendBatchFn = std::function<size_t(const std::vector<PlannedInputOp>&)>;

// Half-open rectangle containment [left, right) x [top, bottom), matching Win32 PtInRect semantics.
inline bool is_point_in_rect_half_open(double x, double y, const Rect& r) noexcept {
  if (!std::isfinite(x) || !std::isfinite(y)) return false;
  if (r.width <= 0.0 || r.height <= 0.0) return false;
  return x >= r.x && x < (r.x + r.width) &&
         y >= r.y && y < (r.y + r.height);
}

inline bool rects_equal_exact(const Rect& a, const Rect& b) noexcept {
  return a.x == b.x && a.y == b.y && a.width == b.width && a.height == b.height;
}

inline bool rects_intersect_half_open(const Rect& a, const Rect& b) noexcept {
  if (a.width <= 0.0 || a.height <= 0.0 || b.width <= 0.0 || b.height <= 0.0) return false;
  return a.x < (b.x + b.width) && (a.x + a.width) > b.x &&
         a.y < (b.y + b.height) && (a.y + a.height) > b.y;
}

// Compares the ordered Z-order subsequence of visible windows intersecting `crop_rect`
// across capture start/end (window_id, pid, and exact bounds_pt).
inline bool visible_windows_match_in_crop(
    const std::vector<WindowIdentity>& before,
    const std::vector<WindowIdentity>& after,
    const Rect& crop_rect) noexcept {
  size_t i = 0;
  size_t j = 0;
  while (true) {
    while (i < before.size() && !rects_intersect_half_open(before[i].bounds_pt, crop_rect)) ++i;
    while (j < after.size() && !rects_intersect_half_open(after[j].bounds_pt, crop_rect)) ++j;
    if (i == before.size() && j == after.size()) return true;
    if (i == before.size() || j == after.size()) return false;
    if (before[i].window_id != after[j].window_id ||
        before[i].pid != after[j].pid ||
        !rects_equal_exact(before[i].bounds_pt, after[j].bounds_pt)) {
      return false;
    }
    ++i;
    ++j;
  }
}

inline bool is_point_in_any_display(double x, double y, const std::vector<Rect>& displays) noexcept {
  for (const auto& d : displays) {
    if (is_point_in_rect_half_open(x, y, d)) return true;
  }
  return false;
}

inline bool is_point_in_virtual_desktop(double x, double y, int vx, int vy, int vw, int vh) noexcept {
  if (vw <= 0 || vh <= 0) return false;
  if (!std::isfinite(x) || !std::isfinite(y)) return false;
  return x >= static_cast<double>(vx) && x < static_cast<double>(vx + vw) &&
         y >= static_cast<double>(vy) && y < static_cast<double>(vy + vh);
}

inline constexpr bool is_unicode_whitespace(uint32_t cp) noexcept {
  return cp == 0x09U || cp == 0x0AU || cp == 0x0BU || cp == 0x0CU || cp == 0x0DU ||
         cp == 0x20U || cp == 0x85U || cp == 0xA0U || cp == 0x1680U ||
         (cp >= 0x2000U && cp <= 0x200AU) || cp == 0x2028U || cp == 0x2029U ||
         cp == 0x202FU || cp == 0x205FU || cp == 0x3000U || cp == 0xFEFFU;
}

// Allocation-free noexcept encoder for a single MOUSEEVENTF_LEFTUP with kSyntheticInputTag32.
inline EncodedWinInput encode_left_up_win32(int32_t abs_x, int32_t abs_y, bool use_absolute) noexcept {
  EncodedWinInput in{};
  in.type = kWinInputMouse;
  if (use_absolute) {
    in.dx = abs_x;
    in.dy = abs_y;
    in.flags = kWinMouseEventfLeftUp | kWinMouseEventfAbsolute | kWinMouseEventfVirtualDesk;
  } else {
    in.flags = kWinMouseEventfLeftUp;
  }
  in.extra_info = static_cast<uint64_t>(win::kSyntheticInputTag32);
  return in;
}

inline int32_t virtual_desktop_abs(double coord, int origin, int span) {
  if (span <= 1) return 0;
  double norm = (coord - static_cast<double>(origin)) / static_cast<double>(span - 1);
  norm = std::clamp(norm, 0.0, 1.0);
  return static_cast<int32_t>(std::llround(norm * 65535.0));
}

// Converts LiveControl protocol scroll delta in screen points (positive = right/down) to Win32 WHEEL_DELTA units.
// Vertical (MOUSEEVENTF_WHEEL): Windows positive = UP, negative = DOWN -> invert_sign = true.
// Horizontal (MOUSEEVENTF_HWHEEL): Windows positive = RIGHT, negative = LEFT -> invert_sign = false.
inline int32_t scroll_pt_to_win32_wheel(double delta_pt, bool invert_sign) {
  if (!std::isfinite(delta_pt) || delta_pt == 0.0) return 0;
  const double clamped = std::clamp(delta_pt, -kMaxScrollDeltaPt, kMaxScrollDeltaPt);
  double scaled = clamped * kWheelDeltaPerScreenPt;
  if (invert_sign) scaled = -scaled;
  int32_t rounded = static_cast<int32_t>(std::llround(scaled));
  if (rounded == 0) {
    rounded = (scaled > 0.0) ? 1 : -1;
  }
  return rounded;
}

// Splits key combo string while preserving literal `+` keys (e.g. `"+"`, `"ctrl++"`, `"ctrl+shift++"`).
inline bool split_key_combo_tokens(std::string_view combo, std::vector<std::string>& out_tokens) {
  out_tokens.clear();
  auto trim = [](std::string_view s) {
    while (!s.empty() && std::isspace(static_cast<unsigned char>(s.front()))) s.remove_prefix(1);
    while (!s.empty() && std::isspace(static_cast<unsigned char>(s.back()))) s.remove_suffix(1);
    return s;
  };

  combo = trim(combo);
  if (combo.empty()) return false;
  if (combo == "+") {
    out_tokens.push_back("+");
    return true;
  }

  size_t i = 0;
  while (i < combo.size()) {
    size_t plus = combo.find('+', i);
    if (plus == std::string_view::npos) {
      std::string_view part = trim(combo.substr(i));
      if (part.empty()) return false;
      out_tokens.emplace_back(part);
      break;
    }
    if (plus == i) {
      // A `+` right after another `+` (or leading `+`) is only valid as the final literal `+` key.
      std::string_view rest = trim(combo.substr(i + 1));
      if (!rest.empty()) return false;
      out_tokens.push_back("+");
      break;
    }
    std::string_view part = trim(combo.substr(i, plus - i));
    if (part.empty()) return false;
    out_tokens.emplace_back(part);
    i = plus + 1;
    if (i == combo.size()) {
      // Trailing single `+` like `"ctrl+"` is malformed (use `"ctrl++"` or `"ctrl+plus"`).
      return false;
    }
  }
  return !out_tokens.empty();
}

// Plans a key combo into a sequence of keydown / reverse keyup ops.
// Distinguishes named physical keys (`minus`, `equal`, `comma`, `period`, `plus`) from
// literal single-character punctuation (`-`, `=`, `,`, `.`, `+`, etc.), which always resolve
// through `char_resolver` (VkKeyScanA + required shift/ctrl/alt modifiers) when provided.
inline bool plan_key_combo(
    std::string_view combo,
    const CharKeyResolver& char_resolver,
    std::vector<PlannedInputOp>& out_ops) {
  out_ops.clear();
  std::vector<std::string> tokens;
  if (!split_key_combo_tokens(combo, tokens)) return false;

  struct KeyEntry {
    uint16_t vk = 0;
    bool extended = false;
  };
  std::vector<KeyEntry> keys;
  auto push_unique_mod = [&](uint16_t mod_vk) {
    const bool ext = is_extended_virtual_key(mod_vk);
    if (std::none_of(keys.begin(), keys.end(), [&](const KeyEntry& e) {
          return e.vk == mod_vk && e.extended == ext;
        })) {
      keys.push_back(KeyEntry{mod_vk, ext});
    }
  };

  auto resolve_literal_char = [&](char ch, uint16_t& out_vk) -> bool {
    if (!char_resolver) return false;
    auto resolved = char_resolver(ch);
    if (!resolved || resolved->vk == 0 || (resolved->shift_state & ~0x07U) != 0) return false;
    if (resolved->shift_state & 0x01U) push_unique_mod(kVkShift);
    if (resolved->shift_state & 0x02U) push_unique_mod(kVkControl);
    if (resolved->shift_state & 0x04U) push_unique_mod(kVkMenu);
    out_vk = resolved->vk;
    return true;
  };

  for (size_t idx = 0; idx < tokens.size(); ++idx) {
    std::string k;
    k.reserve(tokens[idx].size());
    for (unsigned char c : tokens[idx]) k.push_back(static_cast<char>(std::tolower(c)));

    uint16_t vk = 0;
    bool explicit_extended = false;
    if (k == "enter" || k == "return") vk = kVkReturn;
    else if (k == "numpadenter" || k == "numpad_enter" || k == "kp_enter") {
      vk = kVkReturn;
      explicit_extended = true;
    } else if (k == "numpaddivide" || k == "numpad_divide" || k == "kp_divide" || k == "divide") {
      vk = kVkDivide;
    } else if (k == "tab") vk = kVkTab;
    else if (k == "escape" || k == "esc") vk = kVkEscape;
    else if (k == "backspace" || k == "bksp") vk = kVkBack;
    else if (k == "insert" || k == "ins") vk = kVkInsert;
    else if (k == "delete" || k == "del") vk = kVkDelete;
    else if (k == "space") vk = kVkSpace;
    else if (k == "up" || k == "arrowup") vk = kVkUp;
    else if (k == "down" || k == "arrowdown") vk = kVkDown;
    else if (k == "left" || k == "arrowleft") vk = kVkLeft;
    else if (k == "right" || k == "arrowright") vk = kVkRight;
    else if (k == "home") vk = kVkHome;
    else if (k == "end") vk = kVkEnd;
    else if (k == "pageup" || k == "pgup") vk = kVkPrior;
    else if (k == "pagedown" || k == "pgdn") vk = kVkNext;
    else if (k == "printscreen" || k == "prtsc" || k == "snapshot") vk = kVkSnapshot;
    else if (k == "numlock") vk = kVkNumLock;
    else if (k == "apps" || k == "contextmenu" || k == "menu") vk = kVkApps;
    else if (k == "ctrl" || k == "control") vk = kVkControl;
    else if (k == "lctrl" || k == "leftctrl" || k == "lcontrol" || k == "leftcontrol") vk = kVkLControl;
    else if (k == "rctrl" || k == "rightctrl" || k == "rcontrol" || k == "rightcontrol") vk = kVkRControl;
    else if (k == "alt" || k == "option") vk = kVkMenu;
    else if (k == "lalt" || k == "leftalt" || k == "loption") vk = kVkLMenu;
    else if (k == "ralt" || k == "rightalt" || k == "altgr" || k == "roption") vk = kVkRMenu;
    else if (k == "shift") vk = kVkShift;
    else if (k == "lshift" || k == "leftshift") vk = kVkLShift;
    else if (k == "rshift" || k == "rightshift") vk = kVkRShift;
    else if (k == "win" || k == "meta" || k == "cmd" || k == "command" || k == "super" ||
             k == "lwin" || k == "leftwin" || k == "lmeta") vk = kVkLWin;
    else if (k == "rwin" || k == "rightwin" || k == "rmeta") vk = kVkRWin;
    else if (k == "plus") {
      if (char_resolver) {
        if (!resolve_literal_char('+', vk)) return false;
      } else {
        push_unique_mod(kVkShift);
        vk = kVkOemPlus;
      }
    } else if (k == "minus") {
      vk = kVkOemMinus;
    } else if (k == "equal" || k == "equals") {
      vk = kVkOemPlus;
    } else if (k == "comma") {
      vk = kVkOemComma;
    } else if (k == "period") {
      vk = kVkOemPeriod;
    } else if (k.size() >= 2 && k[0] == 'f') {
      int fnum = 0;
      bool all_digits = true;
      for (size_t j = 1; j < k.size(); ++j) {
        if (k[j] < '0' || k[j] > '9') {
          all_digits = false;
          break;
        }
        fnum = fnum * 10 + (k[j] - '0');
      }
      if (all_digits && fnum >= 1 && fnum <= 24) {
        vk = static_cast<uint16_t>(kVkF1 + (fnum - 1));
      }
    } else if (tokens[idx].size() == 1) {
      unsigned char ch = static_cast<unsigned char>(tokens[idx][0]);
      if (ch >= 'a' && ch <= 'z') {
        vk = static_cast<uint16_t>('A' + (ch - 'a'));
      } else if (ch >= 'A' && ch <= 'Z') {
        if (tokens.size() == 1) push_unique_mod(kVkShift);
        vk = static_cast<uint16_t>(ch);
      } else if (ch >= '0' && ch <= '9') {
        vk = static_cast<uint16_t>(ch);
      } else {
        // All literal single-character punctuation (`+`, `=`, `-`, `,`, `.`, `!`, `@`, ...)
        // must resolve through the active keyboard layout so required modifiers are never lost.
        if (!resolve_literal_char(static_cast<char>(ch), vk)) return false;
      }
    }

    if (vk == 0) return false;
    keys.push_back(KeyEntry{vk, explicit_extended || is_extended_virtual_key(vk)});
  }

  if (keys.empty()) return false;
  out_ops.reserve(keys.size() * 2);
  for (const auto& entry : keys) {
    PlannedInputOp op{};
    op.kind = PlannedInputKind::kKeyDown;
    op.vk = entry.vk;
    op.extended = entry.extended;
    out_ops.push_back(op);
  }
  for (auto it = keys.rbegin(); it != keys.rend(); ++it) {
    PlannedInputOp op{};
    op.kind = PlannedInputKind::kKeyUp;
    op.vk = it->vk;
    op.extended = it->extended;
    out_ops.push_back(op);
  }
  return true;
}

// Strictly decodes UTF-8 into chunked PlannedInputOp batches:
// - `\r\n`, `\n`, `\r` map to VK_RETURN keydown+keyup
// - `\t` maps to VK_TAB keydown+keyup
// - BMP codepoints map to KEYEVENTF_UNICODE down+up
// - Supplementary codepoints (e.g. emoji) map to UTF-16 surrogate pairs kept intact within a single chunk
// Rejects empty text, whitespace-only text, > kMaxTypeTextBytes, NUL bytes, overlong encodings,
// lone surrogates, and invalid UTF-8. Preserves leading/trailing whitespace on non-blank text.
inline bool plan_type_text_chunks(
    std::string_view utf8,
    size_t max_units_per_chunk,
    std::vector<std::vector<PlannedInputOp>>& out_chunks) {
  out_chunks.clear();
  if (utf8.empty() || utf8.size() > kMaxTypeTextBytes || max_units_per_chunk == 0) return false;
  const size_t chunk_cap = std::max<size_t>(2, max_units_per_chunk);

  std::vector<PlannedInputOp> current;
  size_t current_units = 0;
  bool has_non_whitespace = false;
  auto flush_chunk = [&]() {
    if (!current.empty()) {
      out_chunks.push_back(std::move(current));
      current.clear();
      current_units = 0;
    }
  };

  size_t i = 0;
  while (i < utf8.size()) {
    const unsigned char b0 = static_cast<unsigned char>(utf8[i]);
    uint32_t cp = 0;
    size_t seq_len = 0;
    if (b0 < 0x80U) {
      cp = b0;
      seq_len = 1;
    } else if (b0 >= 0xC2U && b0 <= 0xDFU) {
      if (i + 1 >= utf8.size()) return false;
      const unsigned char b1 = static_cast<unsigned char>(utf8[i + 1]);
      if ((b1 & 0xC0U) != 0x80U) return false;
      cp = ((b0 & 0x1FU) << 6) | (b1 & 0x3FU);
      seq_len = 2;
    } else if (b0 >= 0xE0U && b0 <= 0xEFU) {
      if (i + 2 >= utf8.size()) return false;
      const unsigned char b1 = static_cast<unsigned char>(utf8[i + 1]);
      const unsigned char b2 = static_cast<unsigned char>(utf8[i + 2]);
      if ((b1 & 0xC0U) != 0x80U || (b2 & 0xC0U) != 0x80U) return false;
      if (b0 == 0xE0U && b1 < 0xA0U) return false;  // overlong
      if (b0 == 0xEDU && b1 >= 0xA0U) return false;  // UTF-16 surrogate U+D800..U+DFFF
      cp = ((b0 & 0x0FU) << 12) | ((b1 & 0x3FU) << 6) | (b2 & 0x3FU);
      seq_len = 3;
    } else if (b0 >= 0xF0U && b0 <= 0xF4U) {
      if (i + 3 >= utf8.size()) return false;
      const unsigned char b1 = static_cast<unsigned char>(utf8[i + 1]);
      const unsigned char b2 = static_cast<unsigned char>(utf8[i + 2]);
      const unsigned char b3 = static_cast<unsigned char>(utf8[i + 3]);
      if ((b1 & 0xC0U) != 0x80U || (b2 & 0xC0U) != 0x80U || (b3 & 0xC0U) != 0x80U) return false;
      if (b0 == 0xF0U && b1 < 0x90U) return false;  // overlong
      if (b0 == 0xF4U && b1 > 0x8FU) return false;  // > U+10FFFF
      cp = ((b0 & 0x07U) << 18) | ((b1 & 0x3FU) << 12) | ((b2 & 0x3FU) << 6) | (b3 & 0x3FU);
      seq_len = 4;
    } else {
      return false;
    }

    if (cp == 0) return false;  // Reject embedded NUL bytes.
    if (!is_unicode_whitespace(cp)) has_non_whitespace = true;
    i += seq_len;

    // Coalesce CRLF (`\r\n`) into a single Enter keypress.
    if (cp == '\r' && i < utf8.size() && utf8[i] == '\n') {
      ++i;
    }

    const size_t units_needed = (cp > 0xFFFFU) ? 2 : 1;
    if (current_units + units_needed > chunk_cap) {
      flush_chunk();
    }

    if (cp == '\n' || cp == '\r') {
      PlannedInputOp down{};
      down.kind = PlannedInputKind::kKeyDown;
      down.vk = kVkReturn;
      PlannedInputOp up{};
      up.kind = PlannedInputKind::kKeyUp;
      up.vk = kVkReturn;
      current.push_back(down);
      current.push_back(up);
    } else if (cp == '\t') {
      PlannedInputOp down{};
      down.kind = PlannedInputKind::kKeyDown;
      down.vk = kVkTab;
      PlannedInputOp up{};
      up.kind = PlannedInputKind::kKeyUp;
      up.vk = kVkTab;
      current.push_back(down);
      current.push_back(up);
    } else if (cp <= 0xFFFFU) {
      const uint16_t unit = static_cast<uint16_t>(cp);
      PlannedInputOp down{};
      down.kind = PlannedInputKind::kUnicodeDown;
      down.unicode_unit = unit;
      PlannedInputOp up{};
      up.kind = PlannedInputKind::kUnicodeUp;
      up.unicode_unit = unit;
      current.push_back(down);
      current.push_back(up);
    } else {
      const uint32_t v = cp - 0x10000U;
      const uint16_t high = static_cast<uint16_t>(0xD800U + (v >> 10));
      const uint16_t low = static_cast<uint16_t>(0xDC00U + (v & 0x3FFU));
      PlannedInputOp h_down{};
      h_down.kind = PlannedInputKind::kUnicodeDown;
      h_down.unicode_unit = high;
      PlannedInputOp h_up{};
      h_up.kind = PlannedInputKind::kUnicodeUp;
      h_up.unicode_unit = high;
      PlannedInputOp l_down{};
      l_down.kind = PlannedInputKind::kUnicodeDown;
      l_down.unicode_unit = low;
      PlannedInputOp l_up{};
      l_up.kind = PlannedInputKind::kUnicodeUp;
      l_up.unicode_unit = low;
      current.push_back(h_down);
      current.push_back(h_up);
      current.push_back(l_down);
      current.push_back(l_up);
    }
    current_units += units_needed;
  }

  flush_chunk();
  if (!has_non_whitespace) {
    out_chunks.clear();
    return false;
  }
  return !out_chunks.empty();
}

inline std::vector<PlannedInputOp> plan_mouse_click(
    int32_t abs_x, int32_t abs_y, MouseButton button, int clicks) {
  std::vector<PlannedInputOp> ops;
  ops.reserve(static_cast<size_t>(1 + clicks * 2));
  ops.push_back(PlannedInputOp{PlannedInputKind::kMouseMove, abs_x, abs_y});
  const PlannedInputKind down_kind =
      (button == MouseButton::kRight) ? PlannedInputKind::kMouseRightDown : PlannedInputKind::kMouseLeftDown;
  const PlannedInputKind up_kind =
      (button == MouseButton::kRight) ? PlannedInputKind::kMouseRightUp : PlannedInputKind::kMouseLeftUp;
  for (int i = 0; i < clicks; ++i) {
    ops.push_back(PlannedInputOp{down_kind, abs_x, abs_y});
    ops.push_back(PlannedInputOp{up_kind, abs_x, abs_y});
  }
  return ops;
}

inline std::vector<PlannedInputOp> plan_mouse_scroll(
    int32_t abs_x, int32_t abs_y, double dx_pt, double dy_pt) {
  std::vector<PlannedInputOp> ops;
  ops.reserve(3);
  ops.push_back(PlannedInputOp{PlannedInputKind::kMouseMove, abs_x, abs_y});
  const int32_t wheel_y = scroll_pt_to_win32_wheel(dy_pt, /*invert_sign=*/true);
  const int32_t wheel_x = scroll_pt_to_win32_wheel(dx_pt, /*invert_sign=*/false);
  if (wheel_y != 0) {
    PlannedInputOp op{};
    op.kind = PlannedInputKind::kMouseWheel;
    op.wheel_delta = wheel_y;
    ops.push_back(op);
  }
  if (wheel_x != 0) {
    PlannedInputOp op{};
    op.kind = PlannedInputKind::kMouseHWheel;
    op.wheel_delta = wheel_x;
    ops.push_back(op);
  }
  return ops;
}

inline std::vector<Point> plan_drag_points(double x, double y, double x2, double y2, int steps) {
  const int n = std::max(1, steps);
  std::vector<Point> pts;
  pts.reserve(static_cast<size_t>(n));
  for (int s = 1; s <= n; ++s) {
    const double t = static_cast<double>(s) / static_cast<double>(n);
    pts.push_back(Point{x + (x2 - x) * t, y + (y2 - y) * t});
  }
  return pts;
}

// Encodes PlannedInputOp batch into Win32 INPUT field layout (platform-independent so host tests
// verify dwExtraInfo = kSyntheticInputTag32, KEYEVENTF_EXTENDEDKEY, wScan, KEYEVENTF_UNICODE,
// and MOUSEEVENTF_WHEEL / MOUSEEVENTF_HWHEEL directly).
inline std::vector<EncodedWinInput> encode_planned_ops_win32(
    const std::vector<PlannedInputOp>& ops, const ScanCodeResolver& scan_resolver) {
  std::vector<EncodedWinInput> out;
  out.reserve(ops.size());
  const uint64_t tag = static_cast<uint64_t>(win::kSyntheticInputTag32);
  for (const auto& op : ops) {
    EncodedWinInput in{};
    in.extra_info = tag;
    switch (op.kind) {
      case PlannedInputKind::kMouseMove:
        in.type = kWinInputMouse;
        in.dx = op.abs_x;
        in.dy = op.abs_y;
        in.flags = kWinMouseEventfMove | kWinMouseEventfAbsolute | kWinMouseEventfVirtualDesk;
        break;
      case PlannedInputKind::kMouseLeftDown:
        in.type = kWinInputMouse;
        in.dx = op.abs_x;
        in.dy = op.abs_y;
        in.flags = kWinMouseEventfLeftDown | kWinMouseEventfAbsolute | kWinMouseEventfVirtualDesk;
        break;
      case PlannedInputKind::kMouseLeftUp:
        in.type = kWinInputMouse;
        in.dx = op.abs_x;
        in.dy = op.abs_y;
        in.flags = kWinMouseEventfLeftUp | kWinMouseEventfAbsolute | kWinMouseEventfVirtualDesk;
        break;
      case PlannedInputKind::kMouseRightDown:
        in.type = kWinInputMouse;
        in.dx = op.abs_x;
        in.dy = op.abs_y;
        in.flags = kWinMouseEventfRightDown | kWinMouseEventfAbsolute | kWinMouseEventfVirtualDesk;
        break;
      case PlannedInputKind::kMouseRightUp:
        in.type = kWinInputMouse;
        in.dx = op.abs_x;
        in.dy = op.abs_y;
        in.flags = kWinMouseEventfRightUp | kWinMouseEventfAbsolute | kWinMouseEventfVirtualDesk;
        break;
      case PlannedInputKind::kMouseWheel:
        in.type = kWinInputMouse;
        in.mouse_data = static_cast<uint32_t>(op.wheel_delta);
        in.flags = kWinMouseEventfWheel;
        break;
      case PlannedInputKind::kMouseHWheel:
        in.type = kWinInputMouse;
        in.mouse_data = static_cast<uint32_t>(op.wheel_delta);
        in.flags = kWinMouseEventfHWheel;
        break;
      case PlannedInputKind::kKeyDown: {
        const bool is_ext = op.extended || is_extended_virtual_key(op.vk);
        in.type = kWinInputKeyboard;
        in.vk = op.vk;
        in.scan = scan_resolver ? scan_resolver(op.vk) : 0;
        in.flags = is_ext ? kWinKeyEventfExtendedKey : 0U;
        break;
      }
      case PlannedInputKind::kKeyUp: {
        const bool is_ext = op.extended || is_extended_virtual_key(op.vk);
        in.type = kWinInputKeyboard;
        in.vk = op.vk;
        in.scan = scan_resolver ? scan_resolver(op.vk) : 0;
        in.flags = kWinKeyEventfKeyUp | (is_ext ? kWinKeyEventfExtendedKey : 0U);
        break;
      }
      case PlannedInputKind::kUnicodeDown:
        in.type = kWinInputKeyboard;
        in.vk = 0;
        in.scan = op.unicode_unit;
        in.flags = kWinKeyEventfUnicode;
        break;
      case PlannedInputKind::kUnicodeUp:
        in.type = kWinInputKeyboard;
        in.vk = 0;
        in.scan = op.unicode_unit;
        in.flags = kWinKeyEventfUnicode | kWinKeyEventfKeyUp;
        break;
    }
    out.push_back(in);
  }
  return out;
}

// Builds reverse-order cleanup release ops for any mouse button, key, or unicode key that was pressed
// in `ops[0..sent-1]` without a matching release.
inline std::vector<PlannedInputOp> build_short_write_cleanup(
    const std::vector<PlannedInputOp>& ops, size_t sent) {
  std::vector<PlannedInputOp> pressed_stack;
  const size_t limit = std::min(sent, ops.size());
  for (size_t i = 0; i < limit; ++i) {
    const auto& op = ops[i];
    switch (op.kind) {
      case PlannedInputKind::kMouseLeftDown:
      case PlannedInputKind::kMouseRightDown:
      case PlannedInputKind::kKeyDown:
      case PlannedInputKind::kUnicodeDown:
        pressed_stack.push_back(op);
        break;
      case PlannedInputKind::kMouseLeftUp:
        for (auto it = pressed_stack.rbegin(); it != pressed_stack.rend(); ++it) {
          if (it->kind == PlannedInputKind::kMouseLeftDown) {
            pressed_stack.erase(std::next(it).base());
            break;
          }
        }
        break;
      case PlannedInputKind::kMouseRightUp:
        for (auto it = pressed_stack.rbegin(); it != pressed_stack.rend(); ++it) {
          if (it->kind == PlannedInputKind::kMouseRightDown) {
            pressed_stack.erase(std::next(it).base());
            break;
          }
        }
        break;
      case PlannedInputKind::kKeyUp:
        for (auto it = pressed_stack.rbegin(); it != pressed_stack.rend(); ++it) {
          if (it->kind == PlannedInputKind::kKeyDown && it->vk == op.vk && it->extended == op.extended) {
            pressed_stack.erase(std::next(it).base());
            break;
          }
        }
        break;
      case PlannedInputKind::kUnicodeUp:
        for (auto it = pressed_stack.rbegin(); it != pressed_stack.rend(); ++it) {
          if (it->kind == PlannedInputKind::kUnicodeDown && it->unicode_unit == op.unicode_unit) {
            pressed_stack.erase(std::next(it).base());
            break;
          }
        }
        break;
      case PlannedInputKind::kMouseMove:
      case PlannedInputKind::kMouseWheel:
      case PlannedInputKind::kMouseHWheel:
        break;
    }
  }

  std::vector<PlannedInputOp> cleanup;
  cleanup.reserve(pressed_stack.size());
  for (auto it = pressed_stack.rbegin(); it != pressed_stack.rend(); ++it) {
    if (it->kind == PlannedInputKind::kMouseLeftDown) {
      cleanup.push_back(PlannedInputOp{PlannedInputKind::kMouseLeftUp, it->abs_x, it->abs_y});
    } else if (it->kind == PlannedInputKind::kMouseRightDown) {
      cleanup.push_back(PlannedInputOp{PlannedInputKind::kMouseRightUp, it->abs_x, it->abs_y});
    } else if (it->kind == PlannedInputKind::kKeyDown) {
      PlannedInputOp up{};
      up.kind = PlannedInputKind::kKeyUp;
      up.vk = it->vk;
      up.extended = it->extended;
      cleanup.push_back(up);
    } else if (it->kind == PlannedInputKind::kUnicodeDown) {
      PlannedInputOp up{};
      up.kind = PlannedInputKind::kUnicodeUp;
      up.unicode_unit = it->unicode_unit;
      cleanup.push_back(up);
    }
  }
  return cleanup;
}

// Executes a planned batch via `send_fn`, tracking exact event count and releasing
// any unpaired pressed keys/mouse buttons in reverse order on short-write.
// If the cleanup release itself short-writes, retries only the remaining release ops
// up to a bounded limit and stops immediately on zero progress (never replays key-downs).
inline InputResult execute_input_batch(
    const std::vector<PlannedInputOp>& ops, const SendBatchFn& send_fn) {
  if (ops.empty()) return {true, false, 0, 0, ""};
  const size_t sent = send_fn(ops);
  if (sent == ops.size()) {
    return {true, false, sent, 0, ""};
  }
  if (sent == 0) {
    return {false, false, 0, 0, "permission_denied"};
  }
  auto cleanup = build_short_write_cleanup(ops, sent);
  size_t cleanup_offset = 0;
  const size_t max_attempts = cleanup.size() + 1;
  for (size_t attempt = 0; attempt < max_attempts && cleanup_offset < cleanup.size(); ++attempt) {
    std::vector<PlannedInputOp> remaining(cleanup.begin() + static_cast<std::ptrdiff_t>(cleanup_offset),
                                          cleanup.end());
    size_t released = send_fn(remaining);
    if (released == 0) break;  // Zero progress: stop immediately and record remaining count.
    cleanup_offset += std::min(released, remaining.size());
  }
  const size_t unreleased = cleanup.size() - cleanup_offset;
  return {false, true, sent, unreleased, "permission_denied"};
}

}  // namespace comma::qcc
