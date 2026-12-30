#pragma once

#include <cstdint>

namespace comma::qcc::win {

// 32-bit synthetic input marker ("SYNT") attached to SendInput dwExtraInfo.
// Windows NT truncates INPUT_MOUSE dwExtraInfo to its low 32 bits before delivering
// MSLLHOOKSTRUCT::dwExtraInfo to WH_MOUSE_LL, so the tag MUST fit in uint32_t with
// zero upper 32 bits and stay outside Windows touch/pen MI_WP_SIGNATURE (0xFF515700..0xFF5157FF).
inline constexpr uint32_t kSyntheticInputTag32 = 0x53594E54U;
static_assert(
    kSyntheticInputTag32 != 0 &&
        (kSyntheticInputTag32 < 0xFF515700U || kSyntheticInputTag32 > 0xFF5157FFU),
    "kSyntheticInputTag32 must be non-zero and outside Windows MI_WP_SIGNATURE range");

// Win32 LLMHF_INJECTED / LLKHF_INJECTED bitmasks, mirrored here so protocol tests on
// non-Windows hosts validate the exact same hook filter logic as the Win32 daemon.
inline constexpr uint32_t kLowLevelMouseInjectedFlag = 0x00000001U;
inline constexpr uint32_t kLowLevelKeyboardInjectedFlag = 0x00000010U;

inline constexpr bool is_our_synthetic_mouse_input(uint32_t flags, uint64_t extra_info) noexcept {
  return (flags & kLowLevelMouseInjectedFlag) != 0 &&
         extra_info == static_cast<uint64_t>(kSyntheticInputTag32);
}

inline constexpr bool is_our_synthetic_keyboard_input(uint32_t flags, uint64_t extra_info) noexcept {
  return (flags & kLowLevelKeyboardInjectedFlag) != 0 &&
         extra_info == static_cast<uint64_t>(kSyntheticInputTag32);
}

}  // namespace comma::qcc::win

#ifdef _WIN32

#include <windows.h>

#include <atomic>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <thread>

namespace comma::qcc::win {

// Synthetic input marker attached to SendInput dwExtraInfo so our WH_KEYBOARD_LL / WH_MOUSE_LL
// hooks ignore our own injected events while immediately detecting physical user input.
inline constexpr ULONG_PTR kSyntheticInputTag = static_cast<ULONG_PTR>(kSyntheticInputTag32);
static_assert(
    static_cast<uint64_t>(kSyntheticInputTag) == static_cast<uint64_t>(kSyntheticInputTag32) &&
        static_cast<uint64_t>(static_cast<uint32_t>(kSyntheticInputTag)) ==
            static_cast<uint64_t>(kSyntheticInputTag),
    "kSyntheticInputTag must survive 32-bit dwExtraInfo truncation without loss");
static_assert(
    kLowLevelMouseInjectedFlag == static_cast<uint32_t>(LLMHF_INJECTED) &&
        kLowLevelKeyboardInjectedFlag == static_cast<uint32_t>(LLKHF_INJECTED),
    "Injected hook flag constants must match Win32 LLMHF_INJECTED and LLKHF_INJECTED");

struct HookCallbacks {
  std::function<void()> on_escape;
  std::function<void(bool is_key, bool is_pointer)> on_user_input;
};

// Dedicated message-pump thread hosting WH_KEYBOARD_LL and WH_MOUSE_LL hooks.
// Callbacks are bound to a monotonic lease generation so an old connection closing
// can never wipe a newer session's callbacks, and clearing waits for any in-flight
// callback invocation to complete before the session object is destroyed.
class LowLevelInputHooks {
 public:
  LowLevelInputHooks() = default;
  ~LowLevelInputHooks() { stop(); }

  LowLevelInputHooks(const LowLevelInputHooks&) = delete;
  LowLevelInputHooks& operator=(const LowLevelInputHooks&) = delete;

  bool is_ready() const { return started_ok_.load() && !stop_requested_.load(); }

  void set_callbacks(uint64_t generation, HookCallbacks cb) {
    std::lock_guard<std::mutex> lock(cb_mu_);
    callback_generation_ = generation;
    callbacks_ = std::move(cb);
  }

  void clear_callbacks(uint64_t generation) {
    std::unique_lock<std::mutex> lock(cb_mu_);
    if (callback_generation_ == generation) {
      callback_generation_ = 0;
      callbacks_ = {};
    }
    cb_cv_.wait(lock, [this]() { return in_flight_callbacks_ == 0; });
  }

  bool start() {
    if (running_.exchange(true)) return is_ready();
    stop_requested_.store(false);
    queue_ready_.store(false);
    started_ok_.store(false);
    thread_id_.store(0);
    active_instance().store(this);

    ready_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!ready_event_) {
      running_.store(false);
      active_instance().store(nullptr);
      return false;
    }

    pump_active_.store(true);
    thread_ = std::thread([this]() { pump(); });
    DWORD wait_res = WaitForSingleObject(ready_event_, 2000);
    if (wait_res != WAIT_OBJECT_0 || !started_ok_.load()) {
      // Do NOT close ready_event_ until stop() joins thread_ so pump() never touches a closed handle.
      stop();
      return false;
    }
    return true;
  }

  void stop() {
    if (!running_.exchange(false)) return;
    stop_requested_.store(true);
    started_ok_.store(false);

    // Wait briefly for the message queue to exist if stop() raced with startup, then post WM_QUIT.
    for (int attempt = 0; attempt < 50 && pump_active_.load(); ++attempt) {
      DWORD tid = thread_id_.load();
      if (queue_ready_.load() && tid != 0) {
        if (PostThreadMessageW(tid, WM_QUIT, 0, 0)) break;
      }
      Sleep(5);
    }

    if (thread_.joinable()) {
      thread_.join();
    }
    if (ready_event_) {
      CloseHandle(ready_event_);
      ready_event_ = nullptr;
    }
    queue_ready_.store(false);
    thread_id_.store(0);
    if (active_instance().load() == this) {
      active_instance().store(nullptr);
    }
  }

 private:
  static std::atomic<LowLevelInputHooks*>& active_instance() {
    static std::atomic<LowLevelInputHooks*> inst{nullptr};
    return inst;
  }

  static LRESULT CALLBACK keyboard_proc(int code, WPARAM wparam, LPARAM lparam) {
    if (code == HC_ACTION && lparam != 0) {
      const auto* kb = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lparam);
      if (!is_our_synthetic_keyboard_input(kb->flags, static_cast<uint64_t>(kb->dwExtraInfo)) &&
          (wparam == WM_KEYDOWN || wparam == WM_SYSKEYDOWN)) {
        if (auto* self = active_instance().load()) {
          self->dispatch_key(kb->vkCode == VK_ESCAPE);
        }
      }
    }
    return CallNextHookEx(nullptr, code, wparam, lparam);
  }

  static LRESULT CALLBACK mouse_proc(int code, WPARAM wparam, LPARAM lparam) {
    if (code == HC_ACTION && lparam != 0) {
      const auto* ms = reinterpret_cast<const MSLLHOOKSTRUCT*>(lparam);
      if (!is_our_synthetic_mouse_input(ms->flags, static_cast<uint64_t>(ms->dwExtraInfo)) &&
          (wparam == WM_LBUTTONDOWN || wparam == WM_RBUTTONDOWN ||
           wparam == WM_MBUTTONDOWN || wparam == WM_XBUTTONDOWN ||
           wparam == WM_MOUSEWHEEL || wparam == WM_MOUSEHWHEEL)) {
        if (auto* self = active_instance().load()) {
          self->dispatch_pointer();
        }
      }
    }
    return CallNextHookEx(nullptr, code, wparam, lparam);
  }

  void dispatch_key(bool is_escape) {
    HookCallbacks cb;
    {
      std::lock_guard<std::mutex> lock(cb_mu_);
      if (callback_generation_ == 0) return;
      cb = callbacks_;
      ++in_flight_callbacks_;
    }
    try {
      if (is_escape) {
        if (cb.on_escape) cb.on_escape();
      } else if (cb.on_user_input) {
        cb.on_user_input(true, false);
      }
    } catch (...) {
    }
    {
      std::lock_guard<std::mutex> lock(cb_mu_);
      --in_flight_callbacks_;
      if (in_flight_callbacks_ == 0) cb_cv_.notify_all();
    }
  }

  void dispatch_pointer() {
    HookCallbacks cb;
    {
      std::lock_guard<std::mutex> lock(cb_mu_);
      if (callback_generation_ == 0) return;
      cb = callbacks_;
      ++in_flight_callbacks_;
    }
    try {
      if (cb.on_user_input) cb.on_user_input(false, true);
    } catch (...) {
    }
    {
      std::lock_guard<std::mutex> lock(cb_mu_);
      --in_flight_callbacks_;
      if (in_flight_callbacks_ == 0) cb_cv_.notify_all();
    }
  }

  void pump() {
    // Create the thread message queue BEFORE publishing thread_id_/queue_ready_.
    MSG msg{};
    PeekMessageW(&msg, nullptr, WM_USER, WM_USER, PM_NOREMOVE);
    thread_id_.store(GetCurrentThreadId());
    queue_ready_.store(true);

    HHOOK kb_hook = nullptr;
    HHOOK ms_hook = nullptr;
    if (!stop_requested_.load()) {
      kb_hook = SetWindowsHookExW(WH_KEYBOARD_LL, keyboard_proc, GetModuleHandleW(nullptr), 0);
      ms_hook = SetWindowsHookExW(WH_MOUSE_LL, mouse_proc, GetModuleHandleW(nullptr), 0);
    }
    const bool ok = (kb_hook != nullptr && ms_hook != nullptr && !stop_requested_.load());
    started_ok_.store(ok);
    if (ready_event_) SetEvent(ready_event_);

    if (ok) {
      while (!stop_requested_.load() && GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
      }
    }
    started_ok_.store(false);
    if (kb_hook) UnhookWindowsHookEx(kb_hook);
    if (ms_hook) UnhookWindowsHookEx(ms_hook);
    pump_active_.store(false);
  }

  std::atomic<bool> running_{false};
  std::atomic<bool> stop_requested_{false};
  std::atomic<bool> queue_ready_{false};
  std::atomic<bool> pump_active_{false};
  std::atomic<bool> started_ok_{false};
  std::atomic<DWORD> thread_id_{0};
  HANDLE ready_event_ = nullptr;
  std::thread thread_;
  std::mutex cb_mu_;
  std::condition_variable cb_cv_;
  uint64_t callback_generation_ = 0;
  int in_flight_callbacks_ = 0;
  HookCallbacks callbacks_;
};

}  // namespace comma::qcc::win

#endif  // _WIN32
