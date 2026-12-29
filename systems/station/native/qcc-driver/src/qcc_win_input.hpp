#pragma once

#ifdef _WIN32

#include <windows.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>
#include <string_view>
#include <vector>

#include "qcc_input_plan.hpp"
#include "qcc_protocol.hpp"
#include "qcc_win_hooks.hpp"

namespace comma::qcc::win {

inline int32_t virtual_desktop_abs(double coord, int origin, int span) {
  if (span <= 1) return 0;
  double norm = (coord - static_cast<double>(origin)) / static_cast<double>(span - 1);
  norm = std::clamp(norm, 0.0, 1.0);
  return static_cast<int32_t>(std::llround(norm * 65535.0));
}

inline size_t send_planned_ops_win32(const std::vector<PlannedInputOp>& ops) {
  if (ops.empty()) return 0;
  std::vector<INPUT> inputs;
  inputs.reserve(ops.size());
  for (const auto& op : ops) {
    INPUT in{};
    switch (op.kind) {
      case PlannedInputKind::kMouseMove:
        in.type = INPUT_MOUSE;
        in.mi.dx = static_cast<LONG>(op.abs_x);
        in.mi.dy = static_cast<LONG>(op.abs_y);
        in.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        in.mi.dwExtraInfo = kSyntheticInputTag;
        break;
      case PlannedInputKind::kMouseLeftDown:
        in.type = INPUT_MOUSE;
        in.mi.dx = static_cast<LONG>(op.abs_x);
        in.mi.dy = static_cast<LONG>(op.abs_y);
        in.mi.dwFlags = MOUSEEVENTF_LEFTDOWN | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        in.mi.dwExtraInfo = kSyntheticInputTag;
        break;
      case PlannedInputKind::kMouseLeftUp:
        in.type = INPUT_MOUSE;
        in.mi.dx = static_cast<LONG>(op.abs_x);
        in.mi.dy = static_cast<LONG>(op.abs_y);
        in.mi.dwFlags = MOUSEEVENTF_LEFTUP | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        in.mi.dwExtraInfo = kSyntheticInputTag;
        break;
      case PlannedInputKind::kMouseRightDown:
        in.type = INPUT_MOUSE;
        in.mi.dx = static_cast<LONG>(op.abs_x);
        in.mi.dy = static_cast<LONG>(op.abs_y);
        in.mi.dwFlags = MOUSEEVENTF_RIGHTDOWN | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        in.mi.dwExtraInfo = kSyntheticInputTag;
        break;
      case PlannedInputKind::kMouseRightUp:
        in.type = INPUT_MOUSE;
        in.mi.dx = static_cast<LONG>(op.abs_x);
        in.mi.dy = static_cast<LONG>(op.abs_y);
        in.mi.dwFlags = MOUSEEVENTF_RIGHTUP | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        in.mi.dwExtraInfo = kSyntheticInputTag;
        break;
      case PlannedInputKind::kKeyDown:
        in.type = INPUT_KEYBOARD;
        in.ki.wVk = static_cast<WORD>(op.vk);
        in.ki.dwExtraInfo = kSyntheticInputTag;
        break;
      case PlannedInputKind::kKeyUp:
        in.type = INPUT_KEYBOARD;
        in.ki.wVk = static_cast<WORD>(op.vk);
        in.ki.dwFlags = KEYEVENTF_KEYUP;
        in.ki.dwExtraInfo = kSyntheticInputTag;
        break;
    }
    inputs.push_back(in);
  }
  return static_cast<size_t>(SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT)));
}

inline InputResult send_click_win(double x, double y, MouseButton button, int clicks) {
  const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
  const int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
  const int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
  if (vw <= 0 || vh <= 0) return {false, false, 0, 0, "input_failed"};

  const int32_t ax = virtual_desktop_abs(x, vx, vw);
  const int32_t ay = virtual_desktop_abs(y, vy, vh);
  auto ops = plan_mouse_click(ax, ay, button, clicks);
  return execute_input_batch(ops, send_planned_ops_win32);
}

inline std::optional<CharKeyResolution> resolve_char_win32(char ch) {
  SHORT scan = VkKeyScanA(ch);
  if (scan == -1) return std::nullopt;
  uint16_t vk = static_cast<uint16_t>(scan & 0xFF);
  uint8_t shift_state = static_cast<uint8_t>((scan >> 8) & 0xFF);
  if (vk == 0) return std::nullopt;
  return CharKeyResolution{vk, shift_state};
}

inline InputResult send_key_combo_win(std::string_view combo) {
  std::vector<PlannedInputOp> ops;
  if (!plan_key_combo(combo, resolve_char_win32, ops)) {
    return {false, false, 0, 0, "unsupported_action"};
  }
  return execute_input_batch(ops, send_planned_ops_win32);
}

}  // namespace comma::qcc::win

#endif  // _WIN32
