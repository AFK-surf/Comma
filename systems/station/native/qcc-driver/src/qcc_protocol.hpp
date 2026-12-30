#pragma once

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "qcc_json.hpp"

namespace comma::qcc {

inline constexpr size_t kMaxLineBytes = 8 * 1024 * 1024;
inline constexpr int64_t kMinWatchdogMs = 1000;
inline constexpr int64_t kMaxWatchdogMs = 30000;
inline constexpr int64_t kDefaultWatchdogMs = 5000;
inline constexpr int kMinMaxWidth = 320;
inline constexpr int kMaxMaxWidth = 1920;
inline constexpr int kDefaultMaxWidth = 1280;
inline constexpr int kMaxKeyRepeat = 20;
inline constexpr size_t kMaxTypeTextBytes = 4096;
inline constexpr size_t kTypeChunkMaxUnits = 16;
inline constexpr double kMaxCoordAbs = 1000000.0;
inline constexpr double kMaxScrollDeltaPt = 10000.0;
inline constexpr double kCoordBoundsTolerancePt = 12.0;
inline constexpr int kDragInterpolationSteps = 6;
inline constexpr int64_t kDragStepDelayMs = 8;
inline constexpr int kMaxDragReleaseAttempts = 3;
inline constexpr int64_t kFocusSettleTimeoutMs = 50;
inline constexpr int64_t kMaxWaitMs = 2000;
inline constexpr int64_t kMaxReturnFrameAfterMs = 300;
inline constexpr int64_t kDefaultFrameWaitTimeoutMs = 250;
inline constexpr size_t kActionIdRingSize = 64;
inline constexpr int64_t kStopDrainTimeoutMs = 250;
inline constexpr int64_t kSharedCloseTimeoutMs = 450;

// Constant-time byte comparison for auth_token verification.
bool constant_time_equals(std::string_view a, std::string_view b);

// Validates local Windows Named Pipe path: \\.\pipe\<safe>, max 250 chars.
bool is_valid_windows_pipe_path(std::string_view path);

// Encodes binary bytes to Base64 in memory.
std::string base64_encode(const uint8_t* data, size_t len);

// Single physical-screen lease with monotonic generation token.
// Closing an old session/connection with a stale generation token NEVER releases a newer lease.
class LeaseManager {
 public:
  std::optional<uint64_t> acquire(const std::string& session_id);
  bool is_active(uint64_t generation) const;
  bool release(uint64_t generation);
  bool is_held() const;

 private:
  mutable std::mutex mu_;
  bool held_ = false;
  uint64_t generation_ = 0;
  std::string holder_session_id_;
};

// Fixed-capacity 64-slot FIFO ring buffer for action_id idempotency or cancellation tracking.
template <size_t N>
class StringRing {
 public:
  bool contains(std::string_view item) const {
    std::lock_guard<std::mutex> lock(mu_);
    for (size_t i = 0; i < count_; ++i) {
      if (slots_[i] == item) return true;
    }
    return false;
  }

  void record(std::string_view item) {
    std::lock_guard<std::mutex> lock(mu_);
    for (size_t i = 0; i < count_; ++i) {
      if (slots_[i] == item) return;
    }
    slots_[head_] = std::string(item);
    head_ = (head_ + 1) % N;
    if (count_ < N) ++count_;
  }

  void clear() {
    std::lock_guard<std::mutex> lock(mu_);
    count_ = 0;
    head_ = 0;
    for (auto& s : slots_) s.clear();
  }

 private:
  mutable std::mutex mu_;
  std::array<std::string, N> slots_{};
  size_t head_ = 0;
  size_t count_ = 0;
};

struct Point {
  double x = 0.0;
  double y = 0.0;
};

struct Rect {
  double x = 0.0;
  double y = 0.0;
  double width = 0.0;
  double height = 0.0;
};

struct ActiveWindowInfo {
  int64_t window_id = 0;
  int64_t pid = 0;
  std::string app_name;
  std::string bundle_id;
  Rect bounds_pt{};
};

struct WindowIdentity {
  int64_t window_id = 0;
  int64_t pid = 0;
  Rect bounds_pt{};
  bool no_activate = false;
  bool uipi_blocked = false;
};

struct FrameRequest {
  std::string crop = "active_window";
  int max_width = kDefaultMaxWidth;
  double quality = 0.75;
  std::optional<uint64_t> min_frame_seq;
  std::optional<int64_t> min_capture_ts_ms;
  int64_t wait_timeout_ms = kDefaultFrameWaitTimeoutMs;
};

struct FrameSnapshot {
  uint64_t frame_seq = 0;
  int64_t capture_ts_ms = 0;
  int64_t display_id = 1;
  int64_t geom_gen = 1;
  Point crop_origin_pt{};
  double crop_width_pt = 0.0;
  double crop_height_pt = 0.0;
  int image_width = 0;
  int image_height = 0;
  std::optional<ActiveWindowInfo> active_window;
  std::vector<WindowIdentity> visible_windows;
  bool secure_input = false;
  std::string jpeg_base64;
};

enum class MouseButton { kLeft, kRight };

enum class DragStepKind { kStartDown, kMove, kReleaseUp };

struct PlannedInputOp;

struct InputResult {
  bool ok = false;
  bool partial = false;
  size_t events_sent = 0;
  size_t cleanup_unreleased = 0;
  std::string error_code;  // e.g. "permission_denied", "input_failed", "unsupported_action"
};

// Platform host abstraction implemented by Win32 host and by mocks in cross-platform unit tests.
class HostBackend {
 public:
  virtual ~HostBackend() = default;
  virtual bool are_hooks_ready() { return true; }
  virtual bool is_screen_locked() = 0;
  virtual bool is_uipi_blocked(std::optional<int64_t> anchor_window_id) = 0;
  virtual std::optional<FrameSnapshot> capture_frame(const FrameRequest& req, std::string& error_code) = 0;
  virtual std::optional<ActiveWindowInfo> current_active_window() = 0;
  virtual std::optional<WindowIdentity> window_at_point(double x, double y) {
    (void)x;
    (void)y;
    auto active = current_active_window();
    if (!active) return std::nullopt;
    WindowIdentity out{};
    out.window_id = active->window_id;
    out.pid = active->pid;
    out.bounds_pt = active->bounds_pt;
    out.uipi_blocked = is_uipi_blocked(active->window_id);
    return out;
  }
  virtual bool is_window_alive(int64_t window_id, int64_t pid) {
    auto active = current_active_window();
    return active.has_value() && active->window_id == window_id && active->pid == pid;
  }
  virtual std::vector<Rect> display_rects() { return {}; }
  virtual int64_t current_geom_gen() = 0;
  virtual InputResult execute_click(double x, double y, MouseButton button, int clicks) = 0;
  virtual InputResult execute_key(const std::string& key_combo) = 0;
  virtual InputResult execute_type_chunk(const std::vector<PlannedInputOp>& chunk_ops) = 0;
  virtual InputResult execute_scroll(double x, double y, double dx, double dy) = 0;
  virtual InputResult execute_drag_step(DragStepKind step, double x, double y) = 0;
  virtual int64_t now_ms() = 0;
  virtual void sleep_ms(int64_t ms) = 0;
};

struct DispatchResult {
  JsonValue reply;
  bool should_close = false;
};

// Per-connection NDJSON session state machine.
// Thread-safe for concurrent reader-thread calls (cancel_act, heartbeat, stop, watchdog, hooks)
// while a worker thread executes frame_req or act.
class SessionHandler {
 public:
  SessionHandler(LeaseManager& leases, HostBackend& backend, std::string expected_auth_token);
  ~SessionHandler();

  // When true, watchdog/heartbeat expiry marks stopping_ only and leaves lease release to
  // the connection owner after the work queue has drained/joined and hooks have cleared.
  void set_owner_managed_lease(bool managed) { owner_managed_lease_.store(managed); }

  // Processes the initial handshake line (no `id`).
  DispatchResult handle_handshake_line(std::string_view raw_line);

  // Processes a post-handshake control or work line.
  // For fast control ops (`heartbeat`, `cancel_act`), can be called directly on the reader thread.
  DispatchResult handle_message_line(std::string_view raw_line);

  // Fast-path classification so the Win32 pipe reader thread can execute `heartbeat` / `cancel_act` / `stop`
  // immediately without waiting behind an in-flight `frame_req` or `act`.
  enum class OpClass { kInvalid, kHeartbeat, kCancelAct, kStop, kWork };
  static OpClass classify_line(std::string_view raw_line);

  // Records cancellation immediately from reader thread; never closes pipe or releases lease.
  DispatchResult handle_cancel_act_parsed(const JsonValue& msg);
  DispatchResult handle_heartbeat_parsed(const JsonValue& msg);
  // Marks session stopping; lease is released only after in-flight work has actually exited.
  void request_stop();
  void release_lease_on_stop();
  DispatchResult make_stop_ack(const JsonValue& msg);

  // Watchdog & local input takeover hooks.
  bool check_watchdog();
  void trigger_user_takeover();
  void handle_local_user_input(bool is_key, bool is_pointer);
  void invalidate_observation();

  // Releases this session's lease (by its own generation token) and cancels in-flight waits.
  void on_disconnect();

  bool is_authenticated() const { return authenticated_.load(); }
  bool is_stopping() const { return stopping_.load(); }
  bool is_taken_over() const { return user_takeover_.load(); }
  bool is_in_action_dispatch() const { return in_action_dispatch_.load(); }
  int active_work_count() const { return active_work_count_.load(); }
  int64_t watchdog_ms() const { return watchdog_ms_; }
  int64_t watchdog_deadline_ms() const { return watchdog_deadline_ms_.load(); }
  uint64_t lease_generation() const { return lease_generation_; }
  size_t last_cleanup_unreleased() const { return last_cleanup_unreleased_.load(); }

 private:
  void renew_watchdog();
  bool is_lease_valid_and_alive() const;
  bool is_action_aborted_in_memory(std::string_view action_id, std::string& abort_reason) const;
  bool is_action_aborted(std::string_view action_id, std::string& abort_reason) const;
  bool verify_target_matches(
      uint64_t exp_fseq_val,
      int64_t exp_ggen_val,
      int64_t exp_awid_val,
      uint64_t last_fseq,
      int64_t last_ggen,
      uint64_t last_obs_epoch,
      const std::optional<int64_t>& last_awid,
      const std::optional<int64_t>& last_apid,
      std::optional<ActiveWindowInfo>* out_cur_win = nullptr) const;

  std::optional<FrameSnapshot> capture_meeting_bounds(
      const FrameRequest& req,
      std::optional<std::string_view> cancel_action_id,
      std::string& error_code);

  DispatchResult handle_frame_req(const JsonValue& msg, const std::optional<JsonValue>& id);
  DispatchResult handle_act(const JsonValue& msg, const std::optional<JsonValue>& id);

  static JsonValue make_error(const std::optional<JsonValue>& id, std::string_view code, std::string_view message);
  static JsonValue make_ack(const std::optional<JsonValue>& id);
  static JsonValue make_frame_object(const FrameSnapshot& f);
  static JsonValue make_act_receipt(
      const std::optional<JsonValue>& id,
      const std::string& action_id,
      std::string_view outcome,
      std::optional<std::string_view> reason,
      std::optional<Point> cursor_pt,
      std::optional<int64_t> post_action_ts_ms,
      int64_t elapsed_ms,
      const std::optional<FrameSnapshot>& next_frame,
      bool include_next_frame_field,
      size_t cleanup_unreleased = 0);

  LeaseManager& leases_;
  HostBackend& backend_;
  std::string expected_auth_token_;

  std::atomic<bool> authenticated_{false};
  std::atomic<bool> stopping_{false};
  std::atomic<bool> user_takeover_{false};
  std::atomic<bool> in_action_dispatch_{false};
  std::atomic<bool> owner_managed_lease_{false};
  std::atomic<int> active_work_count_{0};
  std::atomic<uint64_t> observation_epoch_{0};
  std::atomic<int64_t> watchdog_deadline_ms_{0};
  std::atomic<size_t> last_cleanup_unreleased_{0};

  std::string session_id_;
  std::string default_crop_ = "active_window";
  int default_max_width_ = kDefaultMaxWidth;
  double default_quality_ = 0.75;
  int64_t watchdog_ms_ = kDefaultWatchdogMs;
  std::string ax_mode_ = "off";
  uint64_t lease_generation_ = 0;

  mutable std::mutex state_mu_;
  uint64_t last_frame_seq_ = 0;
  int64_t last_geom_gen_ = 0;
  uint64_t last_observation_epoch_ = 0;
  std::optional<Rect> last_crop_rect_;
  std::vector<WindowIdentity> last_visible_windows_;
  std::optional<int64_t> last_active_window_id_;
  std::optional<int64_t> last_active_window_pid_;

  StringRing<kActionIdRingSize> idempotency_ring_;
  StringRing<kActionIdRingSize> cancel_ring_;
};

}  // namespace comma::qcc
