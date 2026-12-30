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

#ifndef MAPVK_VK_TO_VSC
#define MAPVK_VK_TO_VSC 0
#endif

#ifndef MOUSEEVENTF_HWHEEL
#define MOUSEEVENTF_HWHEEL 0x01000
#endif

namespace comma::qcc::win {

static_assert(kWinInputMouse == static_cast<uint32_t>(INPUT_MOUSE), "INPUT_MOUSE mismatch");
static_assert(kWinInputKeyboard == static_cast<uint32_t>(INPUT_KEYBOARD), "INPUT_KEYBOARD mismatch");
static_assert(kWinMouseEventfMove == static_cast<uint32_t>(MOUSEEVENTF_MOVE), "MOUSEEVENTF_MOVE mismatch");
static_assert(kWinMouseEventfLeftDown == static_cast<uint32_t>(MOUSEEVENTF_LEFTDOWN), "MOUSEEVENTF_LEFTDOWN mismatch");
static_assert(kWinMouseEventfLeftUp == static_cast<uint32_t>(MOUSEEVENTF_LEFTUP), "MOUSEEVENTF_LEFTUP mismatch");
static_assert(kWinMouseEventfRightDown == static_cast<uint32_t>(MOUSEEVENTF_RIGHTDOWN), "MOUSEEVENTF_RIGHTDOWN mismatch");
static_assert(kWinMouseEventfRightUp == static_cast<uint32_t>(MOUSEEVENTF_RIGHTUP), "MOUSEEVENTF_RIGHTUP mismatch");
static_assert(kWinMouseEventfWheel == static_cast<uint32_t>(MOUSEEVENTF_WHEEL), "MOUSEEVENTF_WHEEL mismatch");
static_assert(kWinMouseEventfHWheel == static_cast<uint32_t>(MOUSEEVENTF_HWHEEL), "MOUSEEVENTF_HWHEEL mismatch");
static_assert(kWinMouseEventfVirtualDesk == static_cast<uint32_t>(MOUSEEVENTF_VIRTUALDESK), "MOUSEEVENTF_VIRTUALDESK mismatch");
static_assert(kWinMouseEventfAbsolute == static_cast<uint32_t>(MOUSEEVENTF_ABSOLUTE), "MOUSEEVENTF_ABSOLUTE mismatch");
static_assert(kWinKeyEventfExtendedKey == static_cast<uint32_t>(KEYEVENTF_EXTENDEDKEY), "KEYEVENTF_EXTENDEDKEY mismatch");
static_assert(kWinKeyEventfKeyUp == static_cast<uint32_t>(KEYEVENTF_KEYUP), "KEYEVENTF_KEYUP mismatch");
static_assert(kWinKeyEventfUnicode == static_cast<uint32_t>(KEYEVENTF_UNICODE), "KEYEVENTF_UNICODE mismatch");
static_assert(kWinWheelDelta == static_cast<int32_t>(WHEEL_DELTA), "WHEEL_DELTA mismatch");

static_assert(kVkCancel == static_cast<uint16_t>(VK_CANCEL), "VK_CANCEL mismatch");
static_assert(kVkInsert == static_cast<uint16_t>(VK_INSERT), "VK_INSERT mismatch");
static_assert(kVkDelete == static_cast<uint16_t>(VK_DELETE), "VK_DELETE mismatch");
static_assert(kVkSnapshot == static_cast<uint16_t>(VK_SNAPSHOT), "VK_SNAPSHOT mismatch");
static_assert(kVkLWin == static_cast<uint16_t>(VK_LWIN), "VK_LWIN mismatch");
static_assert(kVkRWin == static_cast<uint16_t>(VK_RWIN), "VK_RWIN mismatch");
static_assert(kVkApps == static_cast<uint16_t>(VK_APPS), "VK_APPS mismatch");
static_assert(kVkDivide == static_cast<uint16_t>(VK_DIVIDE), "VK_DIVIDE mismatch");
static_assert(kVkNumLock == static_cast<uint16_t>(VK_NUMLOCK), "VK_NUMLOCK mismatch");
static_assert(kVkLShift == static_cast<uint16_t>(VK_LSHIFT), "VK_LSHIFT mismatch");
static_assert(kVkRShift == static_cast<uint16_t>(VK_RSHIFT), "VK_RSHIFT mismatch");
static_assert(kVkLControl == static_cast<uint16_t>(VK_LCONTROL), "VK_LCONTROL mismatch");
static_assert(kVkRControl == static_cast<uint16_t>(VK_RCONTROL), "VK_RCONTROL mismatch");
static_assert(kVkLMenu == static_cast<uint16_t>(VK_LMENU), "VK_LMENU mismatch");
static_assert(kVkRMenu == static_cast<uint16_t>(VK_RMENU), "VK_RMENU mismatch");

inline uint16_t resolve_scan_code_win32(uint16_t vk) {
  return static_cast<uint16_t>(MapVirtualKeyW(static_cast<UINT>(vk), MAPVK_VK_TO_VSC));
}

inline std::vector<Rect> query_display_rects_win32() {
  std::vector<Rect> monitors;
  auto proc = [](HMONITOR mon, HDC, LPRECT, LPARAM lparam) -> BOOL {
    auto* out = reinterpret_cast<std::vector<Rect>*>(lparam);
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (GetMonitorInfoW(mon, &mi)) {
      const LONG w = mi.rcMonitor.right - mi.rcMonitor.left;
      const LONG h = mi.rcMonitor.bottom - mi.rcMonitor.top;
      if (w > 0 && h > 0) {
        out->push_back(Rect{
            static_cast<double>(mi.rcMonitor.left),
            static_cast<double>(mi.rcMonitor.top),
            static_cast<double>(w),
            static_cast<double>(h),
        });
      }
    }
    return TRUE;
  };
  if (!EnumDisplayMonitors(nullptr, nullptr, proc, reinterpret_cast<LPARAM>(&monitors))) {
    monitors.clear();
  }
  return monitors;
}

inline bool is_point_on_live_display_win32(double x, double y, int vx, int vy, int vw, int vh) {
  if (!is_point_in_virtual_desktop(x, y, vx, vy, vw, vh)) return false;
  auto monitors = query_display_rects_win32();
  if (monitors.empty()) return false;  // Fail closed when monitor enumeration fails or returns empty.
  return is_point_in_any_display(x, y, monitors);
}

// Allocation-free, noexcept single LEFTUP SendInput with kSyntheticInputTag.
inline bool send_left_up_noexcept(double x, double y) noexcept {
  const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
  const int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
  const int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
  const bool use_abs = (vw > 0 && vh > 0 && std::isfinite(x) && std::isfinite(y));
  const int32_t ax = use_abs ? virtual_desktop_abs(x, vx, vw) : 0;
  const int32_t ay = use_abs ? virtual_desktop_abs(y, vy, vh) : 0;
  const EncodedWinInput e = encode_left_up_win32(ax, ay, use_abs);
  INPUT in{};
  in.type = INPUT_MOUSE;
  in.mi.dx = static_cast<LONG>(e.dx);
  in.mi.dy = static_cast<LONG>(e.dy);
  in.mi.mouseData = static_cast<DWORD>(e.mouse_data);
  in.mi.dwFlags = static_cast<DWORD>(e.flags);
  in.mi.dwExtraInfo = static_cast<ULONG_PTR>(e.extra_info);
  return SendInput(1, &in, sizeof(INPUT)) == 1;
}

inline size_t send_planned_ops_win32(const std::vector<PlannedInputOp>& ops) {
  if (ops.empty()) return 0;
  const auto encoded = encode_planned_ops_win32(ops, resolve_scan_code_win32);
  std::vector<INPUT> inputs;
  inputs.reserve(encoded.size());
  for (const auto& e : encoded) {
    INPUT in{};
    if (e.type == kWinInputMouse) {
      in.type = INPUT_MOUSE;
      in.mi.dx = static_cast<LONG>(e.dx);
      in.mi.dy = static_cast<LONG>(e.dy);
      in.mi.mouseData = static_cast<DWORD>(e.mouse_data);
      in.mi.dwFlags = static_cast<DWORD>(e.flags);
      in.mi.dwExtraInfo = static_cast<ULONG_PTR>(e.extra_info);
    } else {
      in.type = INPUT_KEYBOARD;
      in.ki.wVk = static_cast<WORD>(e.vk);
      in.ki.wScan = static_cast<WORD>(e.scan);
      in.ki.dwFlags = static_cast<DWORD>(e.flags);
      in.ki.dwExtraInfo = static_cast<ULONG_PTR>(e.extra_info);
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
  if (!is_point_on_live_display_win32(x, y, vx, vy, vw, vh)) {
    return {false, false, 0, 0, "stale_target"};
  }

  const int32_t ax = virtual_desktop_abs(x, vx, vw);
  const int32_t ay = virtual_desktop_abs(y, vy, vh);
  auto ops = plan_mouse_click(ax, ay, button, clicks);
  return execute_input_batch(ops, send_planned_ops_win32);
}

inline InputResult send_scroll_win(double x, double y, double dx, double dy) {
  const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
  const int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
  const int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
  if (vw <= 0 || vh <= 0) return {false, false, 0, 0, "input_failed"};
  if (!is_point_on_live_display_win32(x, y, vx, vy, vw, vh)) {
    return {false, false, 0, 0, "stale_target"};
  }

  const int32_t ax = virtual_desktop_abs(x, vx, vw);
  const int32_t ay = virtual_desktop_abs(y, vy, vh);
  auto ops = plan_mouse_scroll(ax, ay, dx, dy);
  return execute_input_batch(ops, send_planned_ops_win32);
}

inline InputResult send_drag_step_win(DragStepKind step, double x, double y) {
  if (step == DragStepKind::kReleaseUp) {
    // Allocation-free noexcept MOUSEEVENTF_LEFTUP; never rejected on bounds/metrics drift.
    if (send_left_up_noexcept(x, y)) {
      return {true, false, 1, 0, ""};
    }
    return {false, false, 0, 1, "permission_denied"};
  }

  const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
  const int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
  const int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
  if (vw <= 0 || vh <= 0) return {false, false, 0, 0, "input_failed"};
  if (!is_point_on_live_display_win32(x, y, vx, vy, vw, vh)) {
    return {false, false, 0, 0, "stale_target"};
  }

  const int32_t ax = virtual_desktop_abs(x, vx, vw);
  const int32_t ay = virtual_desktop_abs(y, vy, vh);
  if (step == DragStepKind::kStartDown) {
    std::vector<PlannedInputOp> ops{
        PlannedInputOp{PlannedInputKind::kMouseMove, ax, ay},
        PlannedInputOp{PlannedInputKind::kMouseLeftDown, ax, ay},
    };
    const size_t sent = send_planned_ops_win32(ops);
    if (sent == ops.size()) return {true, false, sent, 0, ""};
    if (sent == 0) return {false, false, 0, 0, "permission_denied"};
    // sent == 1: only move was posted, left button was NOT pressed.
    return {false, true, sent, 0, "permission_denied"};
  }

  // DragStepKind::kMove
  std::vector<PlannedInputOp> ops{PlannedInputOp{PlannedInputKind::kMouseMove, ax, ay}};
  const size_t sent = send_planned_ops_win32(ops);
  if (sent == 1) return {true, false, 1, 0, ""};
  return {false, false, 0, 0, "permission_denied"};
}

inline InputResult send_type_chunk_win(const std::vector<PlannedInputOp>& chunk_ops) {
  return execute_input_batch(chunk_ops, send_planned_ops_win32);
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
