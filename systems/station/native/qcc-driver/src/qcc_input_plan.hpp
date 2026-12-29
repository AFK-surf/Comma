#pragma once

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "qcc_protocol.hpp"

namespace comma::qcc {

// Platform-independent Windows virtual-key constants (matching WinUser.h).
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
inline constexpr uint16_t kVkDelete = 0x2E;
inline constexpr uint16_t kVkLWin = 0x5B;
inline constexpr uint16_t kVkF1 = 0x70;
inline constexpr uint16_t kVkOemPlus = 0xBB;
inline constexpr uint16_t kVkOemComma = 0xBC;
inline constexpr uint16_t kVkOemMinus = 0xBD;
inline constexpr uint16_t kVkOemPeriod = 0xBE;

enum class PlannedInputKind {
  kMouseMove,
  kMouseLeftDown,
  kMouseLeftUp,
  kMouseRightDown,
  kMouseRightUp,
  kKeyDown,
  kKeyUp,
};

struct PlannedInputOp {
  PlannedInputKind kind = PlannedInputKind::kMouseMove;
  int32_t abs_x = 0;
  int32_t abs_y = 0;
  uint16_t vk = 0;
};

struct CharKeyResolution {
  uint16_t vk = 0;
  uint8_t shift_state = 0;  // bit0=Shift, bit1=Ctrl, bit2=Alt; bits 3..7 unsupported
};

using CharKeyResolver = std::function<std::optional<CharKeyResolution>(char)>;
using SendBatchFn = std::function<size_t(const std::vector<PlannedInputOp>&)>;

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

  std::vector<uint16_t> keys;
  auto push_unique_mod = [&](uint16_t mod_vk) {
    if (std::find(keys.begin(), keys.end(), mod_vk) == keys.end()) {
      keys.push_back(mod_vk);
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
    if (k == "enter" || k == "return") vk = kVkReturn;
    else if (k == "tab") vk = kVkTab;
    else if (k == "escape" || k == "esc") vk = kVkEscape;
    else if (k == "backspace" || k == "bksp") vk = kVkBack;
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
    else if (k == "ctrl" || k == "control") vk = kVkControl;
    else if (k == "alt" || k == "option") vk = kVkMenu;
    else if (k == "shift") vk = kVkShift;
    else if (k == "win" || k == "meta" || k == "cmd" || k == "command" || k == "super") vk = kVkLWin;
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
    keys.push_back(vk);
  }

  if (keys.empty()) return false;
  out_ops.reserve(keys.size() * 2);
  for (uint16_t vk : keys) {
    out_ops.push_back(PlannedInputOp{PlannedInputKind::kKeyDown, 0, 0, vk});
  }
  for (auto it = keys.rbegin(); it != keys.rend(); ++it) {
    out_ops.push_back(PlannedInputOp{PlannedInputKind::kKeyUp, 0, 0, *it});
  }
  return true;
}

inline std::vector<PlannedInputOp> plan_mouse_click(
    int32_t abs_x, int32_t abs_y, MouseButton button, int clicks) {
  std::vector<PlannedInputOp> ops;
  ops.reserve(static_cast<size_t>(1 + clicks * 2));
  ops.push_back(PlannedInputOp{PlannedInputKind::kMouseMove, abs_x, abs_y, 0});
  const PlannedInputKind down_kind =
      (button == MouseButton::kRight) ? PlannedInputKind::kMouseRightDown : PlannedInputKind::kMouseLeftDown;
  const PlannedInputKind up_kind =
      (button == MouseButton::kRight) ? PlannedInputKind::kMouseRightUp : PlannedInputKind::kMouseLeftUp;
  for (int i = 0; i < clicks; ++i) {
    ops.push_back(PlannedInputOp{down_kind, abs_x, abs_y, 0});
    ops.push_back(PlannedInputOp{up_kind, abs_x, abs_y, 0});
  }
  return ops;
}

// Builds reverse-order cleanup release ops for any mouse button or key that was pressed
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
          if (it->kind == PlannedInputKind::kKeyDown && it->vk == op.vk) {
            pressed_stack.erase(std::next(it).base());
            break;
          }
        }
        break;
      case PlannedInputKind::kMouseMove:
        break;
    }
  }

  std::vector<PlannedInputOp> cleanup;
  cleanup.reserve(pressed_stack.size());
  for (auto it = pressed_stack.rbegin(); it != pressed_stack.rend(); ++it) {
    if (it->kind == PlannedInputKind::kMouseLeftDown) {
      cleanup.push_back(PlannedInputOp{PlannedInputKind::kMouseLeftUp, it->abs_x, it->abs_y, 0});
    } else if (it->kind == PlannedInputKind::kMouseRightDown) {
      cleanup.push_back(PlannedInputOp{PlannedInputKind::kMouseRightUp, it->abs_x, it->abs_y, 0});
    } else if (it->kind == PlannedInputKind::kKeyDown) {
      cleanup.push_back(PlannedInputOp{PlannedInputKind::kKeyUp, 0, 0, it->vk});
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
