#ifdef _WIN32

#include <windows.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <vector>

#include "qcc_protocol.hpp"
#include "qcc_win_capture.hpp"
#include "qcc_win_hooks.hpp"
#include "qcc_win_input.hpp"
#include "qcc_win_pipe.hpp"
#include "qcc_win_security.hpp"

#ifdef _MSC_VER
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "oleaut32.lib")
#pragma comment(lib, "windowscodecs.lib")
#pragma comment(lib, "wtsapi32.lib")
#endif

namespace comma::qcc::win {

namespace {

std::atomic<bool> g_shutdown{false};

BOOL WINAPI console_ctrl_handler(DWORD) {
  g_shutdown.store(true);
  return TRUE;
}

// RAII wrapper for a connected Named Pipe handle so DisconnectNamedPipe + CloseHandle
// always run even on exception (e.g. std::bad_alloc).
struct ScopedPipeConnection {
  HANDLE pipe = INVALID_HANDLE_VALUE;
  explicit ScopedPipeConnection(HANDLE h) : pipe(h) {}
  ~ScopedPipeConnection() {
    if (pipe != INVALID_HANDLE_VALUE) {
      DisconnectNamedPipe(pipe);
      CloseHandle(pipe);
      pipe = INVALID_HANDLE_VALUE;
    }
  }
  ScopedPipeConnection(const ScopedPipeConnection&) = delete;
  ScopedPipeConnection& operator=(const ScopedPipeConnection&) = delete;
};

// RAII wrapper for generation-scoped hook callback registration.
struct ScopedHookRegistration {
  LowLevelInputHooks& hooks;
  uint64_t gen = 0;
  ScopedHookRegistration(LowLevelInputHooks& h, uint64_t g, HookCallbacks cb) : hooks(h), gen(g) {
    hooks.set_callbacks(gen, std::move(cb));
  }
  void clear_now() {
    if (gen != 0) {
      uint64_t g = gen;
      gen = 0;
      hooks.clear_callbacks(g);
    }
  }
  ~ScopedHookRegistration() { clear_now(); }
  ScopedHookRegistration(const ScopedHookRegistration&) = delete;
  ScopedHookRegistration& operator=(const ScopedHookRegistration&) = delete;
};

class WinHostBackend final : public HostBackend {
 public:
  WinHostBackend(const ProcessSecurity& security, const LowLevelInputHooks& hooks)
      : security_(security), hooks_(hooks) {}

  bool are_hooks_ready() override {
    return hooks_.is_ready();
  }

  bool is_screen_locked() override {
    return ProcessSecurity::is_screen_locked_or_secure_desktop();
  }

  bool is_uipi_blocked(std::optional<int64_t> anchor_window_id) override {
    HWND target = nullptr;
    if (anchor_window_id && *anchor_window_id != 0) {
      target = reinterpret_cast<HWND>(static_cast<uintptr_t>(*anchor_window_id));
    }
    if (!target || !IsWindow(target)) {
      target = GetForegroundWindow();
    }
    return security_.is_uipi_blocked_for_hwnd(target);
  }

  std::optional<FrameSnapshot> capture_frame(const FrameRequest& req, std::string& error_code) override {
    return capture_.capture(req, error_code);
  }

  std::optional<ActiveWindowInfo> current_active_window() override {
    return capture_.query_active_window();
  }

  std::optional<WindowIdentity> window_at_point(double x, double y) override {
    if (!std::isfinite(x) || !std::isfinite(y)) return std::nullopt;
    POINT pt{static_cast<LONG>(std::floor(x)), static_cast<LONG>(std::floor(y))};
    HWND hit = WindowFromPoint(pt);
    if (!hit) return std::nullopt;
    HWND root = GetAncestor(hit, GA_ROOT);
    if (!root) root = hit;
    if (!IsWindow(root)) return std::nullopt;
    RECT rc{};
    if (!GetWindowRect(root, &rc)) return std::nullopt;
    DWORD pid = 0;
    GetWindowThreadProcessId(root, &pid);
    if (pid == 0) return std::nullopt;
    const LONG_PTR ex = GetWindowLongPtrW(root, GWL_EXSTYLE);
    WindowIdentity out{};
    out.window_id = static_cast<int64_t>(reinterpret_cast<uintptr_t>(root));
    out.pid = static_cast<int64_t>(pid);
    out.bounds_pt = Rect{
        static_cast<double>(rc.left),
        static_cast<double>(rc.top),
        static_cast<double>(std::max<LONG>(0, rc.right - rc.left)),
        static_cast<double>(std::max<LONG>(0, rc.bottom - rc.top)),
    };
    out.no_activate = (ex & WS_EX_NOACTIVATE) != 0;
    out.uipi_blocked = security_.is_uipi_blocked_for_hwnd(root);
    return out;
  }

  bool is_window_alive(int64_t window_id, int64_t pid) override {
    if (window_id == 0 || pid <= 0) return false;
    HWND hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(window_id));
    if (!hwnd || !IsWindow(hwnd) || !IsWindowVisible(hwnd) || IsIconic(hwnd)) return false;
    DWORD live_pid = 0;
    GetWindowThreadProcessId(hwnd, &live_pid);
    if (live_pid == 0 || static_cast<int64_t>(live_pid) != pid) return false;
    if (security_.is_uipi_blocked_for_hwnd(hwnd)) return false;
    return true;
  }

  std::vector<Rect> display_rects() override {
    return query_display_rects_win32();
  }

  int64_t current_geom_gen() override {
    return capture_.current_geom_gen();
  }

  InputResult execute_click(double x, double y, MouseButton button, int clicks) override {
    return send_click_win(x, y, button, clicks);
  }

  InputResult execute_key(const std::string& key_combo) override {
    return send_key_combo_win(key_combo);
  }

  InputResult execute_type_chunk(const std::vector<PlannedInputOp>& chunk_ops) override {
    return send_type_chunk_win(chunk_ops);
  }

  InputResult execute_scroll(double x, double y, double dx, double dy) override {
    return send_scroll_win(x, y, dx, dy);
  }

  InputResult execute_drag_step(DragStepKind step, double x, double y) override {
    return send_drag_step_win(step, x, y);
  }

  int64_t now_ms() override {
    return monotonic_now_ms();
  }

  void sleep_ms(int64_t ms) override {
    if (ms > 0) Sleep(static_cast<DWORD>(ms));
  }

 private:
  const ProcessSecurity& security_;
  const LowLevelInputHooks& hooks_;
  WinCaptureEngine capture_;
};

// Tracks active connection threads so main() never detaches threads holding references to
// stack-owned objects and always cancels & joins them cleanly before exiting.
class ConnectionTracker {
 public:
  struct Entry {
    HANDLE pipe = INVALID_HANDLE_VALUE;
    std::shared_ptr<std::atomic<bool>> done = std::make_shared<std::atomic<bool>>(false);
    std::thread thread;
  };

  size_t active_count() {
    reap_finished();
    std::lock_guard<std::mutex> lock(mu_);
    return entries_.size();
  }

  template <typename Fn>
  void spawn(HANDLE pipe, Fn&& fn) {
    reap_finished();
    auto done = std::make_shared<std::atomic<bool>>(false);
    std::thread th([done, f = std::forward<Fn>(fn)]() mutable {
      try {
        f();
      } catch (const std::bad_alloc&) {
      } catch (...) {
      }
      done->store(true);
    });
    std::lock_guard<std::mutex> lock(mu_);
    entries_.push_back(Entry{pipe, done, std::move(th)});
  }

  void reap_finished() {
    std::vector<std::thread> to_join;
    {
      std::lock_guard<std::mutex> lock(mu_);
      for (auto it = entries_.begin(); it != entries_.end();) {
        if (it->done->load()) {
          to_join.push_back(std::move(it->thread));
          it = entries_.erase(it);
        } else {
          ++it;
        }
      }
    }
    for (auto& t : to_join) {
      if (t.joinable()) t.join();
    }
  }

  void cancel_and_join_all() {
    std::vector<std::thread> to_join;
    {
      std::lock_guard<std::mutex> lock(mu_);
      for (auto& e : entries_) {
        if (e.pipe != INVALID_HANDLE_VALUE) {
          CancelIoEx(e.pipe, nullptr);
        }
        to_join.push_back(std::move(e.thread));
      }
      entries_.clear();
    }
    for (auto& t : to_join) {
      if (t.joinable()) t.join();
    }
  }

 private:
  std::mutex mu_;
  std::vector<Entry> entries_;
};

void serve_connection(
    HANDLE raw_pipe,
    const ProcessSecurity& security,
    LeaseManager& leases,
    WinHostBackend& backend,
    LowLevelInputHooks& hooks,
    const std::string& auth_token) {
  ScopedPipeConnection conn(raw_pipe);

  // Verify connected client belongs to the exact same user SID before reading anything.
  if (!security.verify_pipe_client_sid(conn.pipe)) {
    return;
  }

  OverlappedPipeWriter writer(conn.pipe);
  OverlappedLineReader reader(conn.pipe);
  SessionHandler session(leases, backend, auth_token);
  // Owner manages lease teardown after work queue exits and hooks clear.
  session.set_owner_managed_lease(true);

  // 1. Handshake line.
  std::string hs_line;
  auto hs_status = reader.next_line(hs_line, session, writer, g_shutdown);
  if (hs_status != OverlappedLineReader::Status::kLine) {
    writer.mark_closed();
    return;
  }
  DispatchResult hs_res = session.handle_handshake_line(hs_line);
  const int64_t hs_deadline = monotonic_now_ms() + kSharedCloseTimeoutMs;
  writer.write_line_until(json_stringify(hs_res.reply), hs_deadline);
  if (hs_res.should_close) {
    // Allow client to consume the handshake error reply before DisconnectNamedPipe discards pipe buffer.
    wait_client_drain_until(conn.pipe, hs_deadline);
    writer.mark_closed();
    return;
  }

  const uint64_t lease_gen = session.lease_generation();
  ScopedHookRegistration hook_reg(
      hooks,
      lease_gen,
      HookCallbacks{
          .on_escape = [&session]() { session.trigger_user_takeover(); },
          .on_user_input = [&session](bool is_key, bool is_pointer) {
            session.handle_local_user_input(is_key, is_pointer);
          },
      });

  bool lease_released = false;
  int64_t final_drain_deadline = 0;
  {
    SessionWorkQueue work_queue(session, writer);
    std::string line;
    while (!g_shutdown.load() && !session.is_stopping() && !writer.is_broken()) {
      auto st = reader.next_line(line, session, writer, g_shutdown);
      if (st != OverlappedLineReader::Status::kLine) {
        break;
      }
      auto parsed = json_parse(line);
      if (!parsed || !parsed->is_object()) {
        const int64_t close_deadline = monotonic_now_ms() + kSharedCloseTimeoutMs;
        JsonObject err;
        err["ok"] = false;
        err["type"] = "error";
        err["code"] = "invalid_params";
        err["message"] = "malformed JSON message";
        writer.write_line_until(json_stringify(JsonValue(std::move(err))), close_deadline);
        final_drain_deadline = close_deadline;
        break;
      }
      auto op_class = SessionHandler::classify_line(line);
      if (op_class == SessionHandler::OpClass::kHeartbeat) {
        DispatchResult r = session.handle_heartbeat_parsed(*parsed);
        const int64_t hb_deadline = monotonic_now_ms() + kSharedCloseTimeoutMs;
        writer.write_line_until(json_stringify(r.reply), hb_deadline);
        if (r.should_close) {
          final_drain_deadline = hb_deadline;
          break;
        }
      } else if (op_class == SessionHandler::OpClass::kCancelAct) {
        DispatchResult r = session.handle_cancel_act_parsed(*parsed);
        writer.write_line(json_stringify(r.reply));
      } else if (op_class == SessionHandler::OpClass::kStop) {
        // Shared close deadline covering drain, final reply write, and peer drain wait (Station budget: 500ms).
        const int64_t close_deadline = monotonic_now_ms() + kSharedCloseTimeoutMs;
        session.request_stop();
        const int64_t drain_budget =
            std::min<int64_t>(kStopDrainTimeoutMs, std::max<int64_t>(0, close_deadline - monotonic_now_ms()));
        bool drained = work_queue.shutdown_and_drain(drain_budget);
        if (drained) {
          work_queue.join();
          hook_reg.clear_now();
          session.release_lease_on_stop();
          lease_released = true;
          writer.write_line_until(json_stringify(session.make_stop_ack(*parsed).reply), close_deadline);
        } else {
          // In-flight work did not drain within budget: do NOT release lease yet; return error.
          JsonObject err;
          if (const auto* id = parsed->get("id"); id && !id->is_null()) err["id"] = *id;
          err["ok"] = false;
          err["type"] = "error";
          err["code"] = "transport_error";
          err["message"] = "in-flight action did not stop within 250ms";
          writer.write_line_until(json_stringify(JsonValue(std::move(err))), close_deadline);
        }
        final_drain_deadline = close_deadline;
        break;
      } else {
        if (!work_queue.enqueue(std::move(line))) {
          JsonObject err;
          if (const auto* id = parsed->get("id"); id && !id->is_null()) err["id"] = *id;
          err["ok"] = false;
          err["type"] = "error";
          err["code"] = "transport_error";
          err["message"] = "work queue full";
          writer.write_line(json_stringify(JsonValue(std::move(err))));
        }
      }
    }
    session.request_stop();
    work_queue.shutdown_and_drain(kStopDrainTimeoutMs);
    work_queue.join();
  }

  hook_reg.clear_now();
  if (!lease_released) {
    session.on_disconnect();
  }
  if (final_drain_deadline > 0 && !writer.is_broken()) {
    wait_client_drain_until(conn.pipe, final_drain_deadline);
  }
  writer.mark_closed();
}

HANDLE create_pipe_instance(const std::wstring& pipe_name, SECURITY_ATTRIBUTES* sa, bool first) {
  DWORD open_mode = PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED;
  if (first) open_mode |= FILE_FLAG_FIRST_PIPE_INSTANCE;
  return CreateNamedPipeW(
      pipe_name.c_str(),
      open_mode,
      PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
      4,
      65536,
      65536,
      0,
      sa);
}

}  // namespace

}  // namespace comma::qcc::win

int main(int argc, char** argv) {
  using namespace comma::qcc;
  using namespace comma::qcc::win;

  std::string pipe_path;
  std::string auth_token;
  std::string runtime_dir;

  for (int i = 1; i < argc; ++i) {
    std::string arg = argv[i];
    if (arg == "--pipe" && i + 1 < argc) {
      pipe_path = argv[++i];
    } else if (arg == "--auth-token" && i + 1 < argc) {
      auth_token = argv[++i];
    } else if (arg == "--runtime-dir" && i + 1 < argc) {
      runtime_dir = argv[++i];
    } else {
      std::fprintf(stderr, "comma-qcc-driver: unknown or incomplete argument: %s\n", arg.c_str());
      return 2;
    }
  }

  if (!is_valid_windows_pipe_path(pipe_path) || auth_token.empty()) {
    std::fprintf(stderr, "comma-qcc-driver: invalid --pipe or empty --auth-token\n");
    return 2;
  }

  (void)runtime_dir;
  enable_per_monitor_dpi_awareness();
  SetConsoleCtrlHandler(console_ctrl_handler, TRUE);

  ProcessSecurity security;
  std::string sec_err;
  if (!security.init(sec_err)) {
    std::fprintf(stderr, "comma-qcc-driver: security init failed: %s\n", sec_err.c_str());
    return 1;
  }

  LowLevelInputHooks hooks;
  if (!hooks.start()) {
    std::fprintf(stderr, "comma-qcc-driver: failed to install low-level input takeover hooks\n");
    return 1;
  }

  const std::wstring pipe_w = utf8_to_wide(pipe_path);
  // First instance MUST succeed with FILE_FLAG_FIRST_PIPE_INSTANCE; fail closed if squatted.
  HANDLE pipe = create_pipe_instance(pipe_w, security.security_attributes(), true);
  if (pipe == INVALID_HANDLE_VALUE) {
    std::fprintf(stderr, "comma-qcc-driver: CreateNamedPipeW(FIRST_PIPE_INSTANCE) failed (%lu)\n",
                 static_cast<unsigned long>(GetLastError()));
    hooks.stop();
    return 1;
  }

  HANDLE connect_event = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (!connect_event) {
    std::fprintf(stderr, "comma-qcc-driver: CreateEventW failed (%lu)\n",
                 static_cast<unsigned long>(GetLastError()));
    CloseHandle(pipe);
    hooks.stop();
    return 1;
  }

  LeaseManager leases;
  WinHostBackend backend(security, hooks);
  ConnectionTracker tracker;

  while (!g_shutdown.load()) {
    if (pipe == INVALID_HANDLE_VALUE) {
      if (tracker.active_count() >= 4) {
        Sleep(20);
        continue;
      }
      pipe = create_pipe_instance(pipe_w, security.security_attributes(), false);
      if (pipe == INVALID_HANDLE_VALUE) {
        Sleep(25);
        continue;
      }
    }

    ResetEvent(connect_event);
    OVERLAPPED ov{};
    ov.hEvent = connect_event;
    BOOL connected = ConnectNamedPipe(pipe, &ov);
    if (!connected) {
      DWORD err = GetLastError();
      if (err == ERROR_PIPE_CONNECTED) {
        connected = TRUE;
      } else if (err == ERROR_IO_PENDING) {
        while (!g_shutdown.load()) {
          DWORD w = WaitForSingleObject(connect_event, 100);
          if (w == WAIT_OBJECT_0) {
            DWORD dummy = 0;
            connected = GetOverlappedResult(pipe, &ov, &dummy, FALSE);
            break;
          }
          if (w != WAIT_TIMEOUT) {
            CancelIoEx(pipe, &ov);
            DWORD dummy = 0;
            GetOverlappedResult(pipe, &ov, &dummy, TRUE);
            break;
          }
        }
        if (g_shutdown.load() && !connected) {
          CancelIoEx(pipe, &ov);
          DWORD dummy = 0;
          GetOverlappedResult(pipe, &ov, &dummy, TRUE);
        }
      }
    }

    if (g_shutdown.load()) {
      CloseHandle(pipe);
      pipe = INVALID_HANDLE_VALUE;
      break;
    }

    if (!connected) {
      CloseHandle(pipe);
      pipe = INVALID_HANDLE_VALUE;
      continue;
    }

    HANDLE client_pipe = pipe;
    pipe = INVALID_HANDLE_VALUE;
    tracker.spawn(client_pipe, [client_pipe, &security, &leases, &backend, &hooks, &auth_token]() {
      serve_connection(client_pipe, security, leases, backend, hooks, auth_token);
    });
  }

  tracker.cancel_and_join_all();
  CloseHandle(connect_event);
  hooks.stop();
  return 0;
}

#endif  // _WIN32
