#include "../src/qcc_input_plan.hpp"
#include "../src/qcc_protocol.hpp"
#include "../src/qcc_win_hooks.hpp"

#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <functional>
#include <future>
#include <iostream>
#include <string>
#include <thread>
#include <vector>

using namespace comma::qcc;

namespace {

int g_passed = 0;

#define CHECK(cond)                                                                         \
  do {                                                                                      \
    if (!(cond)) {                                                                          \
      std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);                  \
      std::exit(1);                                                                         \
    }                                                                                       \
  } while (0)

class MockBackend final : public HostBackend {
 public:
  std::atomic<bool> hooks_ready{true};
  std::atomic<bool> screen_locked{false};
  std::atomic<bool> uipi_blocked{false};
  std::atomic<bool> window_missing{false};
  std::atomic<int64_t> clock_ms{1000};
  std::atomic<int64_t> geom_gen{1};
  std::atomic<uint64_t> frame_seq{0};
  std::atomic<int64_t> active_window_id{7};
  std::atomic<int64_t> active_window_pid{4242};
  std::atomic<int> click_count{0};
  std::atomic<int> key_count{0};
  std::atomic<int> type_chunk_count{0};
  std::atomic<int> scroll_count{0};
  std::atomic<int> drag_step_count{0};
  MouseButton last_button = MouseButton::kLeft;
  int last_clicks = 0;
  double last_x = 0.0;
  double last_y = 0.0;
  double last_scroll_x = 0.0;
  double last_scroll_y = 0.0;
  double last_scroll_dx = 0.0;
  double last_scroll_dy = 0.0;
  std::string last_key;
  std::vector<std::vector<PlannedInputOp>> recorded_type_chunks;
  struct DragCall {
    DragStepKind step;
    double x;
    double y;
  };
  std::vector<DragCall> recorded_drag_steps;
  FrameRequest last_frame_req{};
  std::function<void(int)> on_key_step;
  std::function<void(int, const std::vector<PlannedInputOp>&)> on_type_chunk;
  std::function<void(int, DragStepKind, double, double)> on_drag_step;
  std::function<void(int64_t)> on_sleep_step;
  std::function<void(uint64_t)> on_capture_step;
  std::function<void()> on_active_window_query;
  std::function<void()> on_screen_locked_query;
  std::function<InputResult(double, double, MouseButton, int)> click_override;
  std::function<InputResult(const std::vector<PlannedInputOp>&)> type_chunk_override;
  std::function<InputResult(double, double, double, double)> scroll_override;
  std::function<InputResult(DragStepKind, double, double)> drag_step_override;
  std::function<std::optional<WindowIdentity>(double, double)> window_at_point_override;
  std::function<bool(int64_t, int64_t)> is_window_alive_override;
  std::function<bool(std::optional<int64_t>)> uipi_override;
  std::vector<WindowIdentity> extra_visible_windows;
  std::vector<Rect> mock_displays{Rect{-1920.0, 0.0, 1920.0, 1080.0}, Rect{0.0, 0.0, 1920.0, 1080.0}};
  Rect mock_crop_rect{0.0, 0.0, 1280.0, 720.0};
  Rect active_window_bounds{0.0, 0.0, 1280.0, 720.0};
  bool freeze_frame_seq = false;
  uint64_t frozen_seq = 1;
  int64_t frozen_ts = 1000;

  bool are_hooks_ready() override { return hooks_ready.load(); }
  bool is_screen_locked() override {
    if (on_screen_locked_query) on_screen_locked_query();
    return screen_locked.load();
  }
  bool is_uipi_blocked(std::optional<int64_t> awid) override {
    if (uipi_override) return uipi_override(awid);
    return uipi_blocked.load();
  }

  std::optional<FrameSnapshot> capture_frame(const FrameRequest& req, std::string& error_code) override {
    if (screen_locked.load()) {
      error_code = "screen_locked";
      return std::nullopt;
    }
    last_frame_req = req;
    const uint64_t seq = freeze_frame_seq ? frozen_seq : (++frame_seq);
    const int64_t ts = freeze_frame_seq ? frozen_ts : clock_ms.load();
    const int64_t ggen = geom_gen.load();
    if (on_capture_step) on_capture_step(seq);

    FrameSnapshot f;
    f.frame_seq = seq;
    f.capture_ts_ms = ts;
    f.display_id = 1;
    f.geom_gen = ggen;
    f.crop_origin_pt = Point{mock_crop_rect.x, mock_crop_rect.y};
    f.crop_width_pt = mock_crop_rect.width;
    f.crop_height_pt = mock_crop_rect.height;
    f.image_width = req.max_width;
    f.image_height = 720;
    f.active_window = current_active_window();
    f.visible_windows = extra_visible_windows;
    f.secure_input = false;
    f.jpeg_base64 = "/9j/2Q==";
    return f;
  }

  std::optional<ActiveWindowInfo> current_active_window() override {
    if (on_active_window_query) on_active_window_query();
    if (window_missing.load()) return std::nullopt;
    ActiveWindowInfo w;
    w.window_id = active_window_id.load();
    w.pid = active_window_pid.load();
    w.app_name = "example";
    w.bundle_id = "example.exe";
    w.bounds_pt = active_window_bounds;
    return w;
  }

  std::optional<WindowIdentity> window_at_point(double x, double y) override {
    if (window_at_point_override) return window_at_point_override(x, y);
    if (window_missing.load()) return std::nullopt;
    WindowIdentity out{};
    out.window_id = active_window_id.load();
    out.pid = active_window_pid.load();
    out.bounds_pt = active_window_bounds;
    out.uipi_blocked = is_uipi_blocked(out.window_id);
    return out;
  }

  bool is_window_alive(int64_t window_id, int64_t pid) override {
    if (is_window_alive_override) return is_window_alive_override(window_id, pid);
    if (window_missing.load()) return false;
    return active_window_id.load() == window_id && active_window_pid.load() == pid;
  }

  std::vector<Rect> display_rects() override { return mock_displays; }

  int64_t current_geom_gen() override { return geom_gen.load(); }

  InputResult execute_click(double x, double y, MouseButton button, int clicks) override {
    if (click_override) return click_override(x, y, button, clicks);
    click_count.fetch_add(1);
    last_x = x;
    last_y = y;
    last_button = button;
    last_clicks = clicks;
    return {true, false, static_cast<size_t>(1 + clicks * 2), 0, ""};
  }

  InputResult execute_key(const std::string& key_combo) override {
    int n = key_count.fetch_add(1) + 1;
    last_key = key_combo;
    if (on_key_step) on_key_step(n);
    return {true, false, 2, 0, ""};
  }

  InputResult execute_type_chunk(const std::vector<PlannedInputOp>& chunk_ops) override {
    if (type_chunk_override) return type_chunk_override(chunk_ops);
    int n = type_chunk_count.fetch_add(1) + 1;
    recorded_type_chunks.push_back(chunk_ops);
    if (on_type_chunk) on_type_chunk(n, chunk_ops);
    return {true, false, chunk_ops.size(), 0, ""};
  }

  InputResult execute_scroll(double x, double y, double dx, double dy) override {
    if (scroll_override) return scroll_override(x, y, dx, dy);
    scroll_count.fetch_add(1);
    last_scroll_x = x;
    last_scroll_y = y;
    last_scroll_dx = dx;
    last_scroll_dy = dy;
    return {true, false, 2, 0, ""};
  }

  InputResult execute_drag_step(DragStepKind step, double x, double y) override {
    if (drag_step_override) return drag_step_override(step, x, y);
    int n = drag_step_count.fetch_add(1) + 1;
    recorded_drag_steps.push_back(DragCall{step, x, y});
    if (on_drag_step) on_drag_step(n, step, x, y);
    return {true, false, (step == DragStepKind::kStartDown) ? size_t{2} : size_t{1}, 0, ""};
  }

  int64_t now_ms() override { return clock_ms.load(); }

  void sleep_ms(int64_t ms) override {
    clock_ms.fetch_add(ms);
    if (on_sleep_step) on_sleep_step(ms);
  }
};

std::string make_handshake(
    const std::string& token,
    const std::string& sid,
    int watchdog_ms = 5000,
    const std::string& ax_mode = "off") {
  return R"({"control":"live.control","auth_token":")" + token + R"(","session_id":")" + sid +
         R"(","options":{"max_width":1280,"crop":"active_window","watchdog_ms":)" +
         std::to_string(watchdog_ms) + R"(,"ax_mode":")" + ax_mode + R"("}})";
}

void test_pipe_path_constant_time_and_json_depth() {
  CHECK(constant_time_equals("secret-token-123", "secret-token-123"));
  CHECK(!constant_time_equals("secret-token-123", "secret-token-124"));
  CHECK(!constant_time_equals("secret-token-123", "secret-token-12"));
  CHECK(!constant_time_equals("", "a"));
  CHECK(constant_time_equals("", ""));

  CHECK(is_valid_windows_pipe_path(R"(\\.\pipe\comma-qcc-abc123)"));
  CHECK(is_valid_windows_pipe_path(R"(\\.\pipe\comma_qcc.1-2)"));
  CHECK(!is_valid_windows_pipe_path(""));
  CHECK(!is_valid_windows_pipe_path(R"(\\remotehost\pipe\comma-qcc-1)"));
  CHECK(!is_valid_windows_pipe_path(R"(\\.\pipe\..\evil)"));
  CHECK(!is_valid_windows_pipe_path(R"(\\.\pipe\has space)"));
  CHECK(!is_valid_windows_pipe_path("/tmp/comma.sock"));
  CHECK(!is_valid_windows_pipe_path(R"(\\.\pipe\)" + std::string(250, 'a')));

  // P2-4: JSON nesting depth must reject 65-deep empty array/object as well as scalar-bearing arrays.
  std::string ok64 = std::string(64, '[') + std::string(64, ']');
  std::string bad65_arr = std::string(65, '[') + std::string(65, ']');
  std::string bad65_obj;
  for (int i = 0; i < 65; ++i) bad65_obj += R"({"a":)";
  bad65_obj += "{}";
  for (int i = 0; i < 65; ++i) bad65_obj += "}";
  CHECK(json_parse(ok64).has_value());
  CHECK(!json_parse(bad65_arr).has_value());
  CHECK(!json_parse(bad65_obj).has_value());
  ++g_passed;
}

void test_handshake_validation_hooks_and_ax_mode() {
  LeaseManager leases;
  MockBackend backend;

  // Wrong token -> unauthorized & close.
  {
    SessionHandler s(leases, backend, "good-token");
    auto r = s.handle_handshake_line(make_handshake("bad-token", "s1"));
    CHECK(r.should_close);
    CHECK(r.reply.get("ok")->as_bool() == false);
    CHECK(r.reply.get("type")->as_string() == "error");
    CHECK(r.reply.get("code")->as_string() == "unauthorized");
    CHECK(!leases.is_held());
  }

  // Malformed JSON -> fail-closed.
  {
    SessionHandler s(leases, backend, "good-token");
    auto r = s.handle_handshake_line("{bad json");
    CHECK(r.should_close);
    CHECK(r.reply.get("ok")->as_bool() == false);
    CHECK(!leases.is_held());
  }

  // Over 8 MiB line -> fail-closed.
  {
    SessionHandler s(leases, backend, "good-token");
    std::string huge(kMaxLineBytes + 16, 'x');
    auto r = s.handle_handshake_line(huge);
    CHECK(r.should_close);
    CHECK(r.reply.get("ok")->as_bool() == false);
    CHECK(!leases.is_held());
  }

  // P1-4: Hooks unavailable -> permission_denied & close & no lease acquired.
  {
    backend.hooks_ready.store(false);
    SessionHandler s(leases, backend, "good-token");
    auto r = s.handle_handshake_line(make_handshake("good-token", "s1"));
    CHECK(r.should_close);
    CHECK(r.reply.get("code")->as_string() == "permission_denied");
    CHECK(!leases.is_held());
    backend.hooks_ready.store(true);
  }

  // Screen locked -> screen_locked & close & no lease leak.
  {
    backend.screen_locked.store(true);
    SessionHandler s(leases, backend, "good-token");
    auto r = s.handle_handshake_line(make_handshake("good-token", "s1"));
    CHECK(r.should_close);
    CHECK(r.reply.get("code")->as_string() == "screen_locked");
    CHECK(!leases.is_held());
    backend.screen_locked.store(false);
  }

  // P2-2: Handshake honestly negotiates ax_mode="off" even if client asks for "delta".
  {
    SessionHandler s(leases, backend, "good-token");
    auto r = s.handle_handshake_line(make_handshake("good-token", "s1", 250, "delta"));
    CHECK(!r.should_close);
    CHECK(r.reply.get("ok")->as_bool() == true);
    CHECK(r.reply.get("type")->as_string() == "ack");
    CHECK(r.reply.get("ax_mode")->as_string() == "off");
    CHECK(r.reply.get("platform") && r.reply.get("platform")->as_string() == "windows");
    const auto* caps = r.reply.get("capabilities");
    CHECK(caps && caps->get("zoom_rect") && caps->get("zoom_rect")->as_bool() == false);
    const auto* actions = caps->get("actions");
    CHECK(actions && actions->is_array());
    const std::vector<std::string> expected = {
        "click", "double_click", "right_click", "drag", "scroll", "type", "key", "wait"};
    CHECK(actions->as_array()->size() == expected.size());
    for (size_t i = 0; i < expected.size(); ++i) {
      CHECK((*actions->as_array())[i].as_string() == expected[i]);
    }
    CHECK(s.watchdog_ms() == 1000);
    CHECK(leases.is_held());
  }
  CHECK(!leases.is_held());

  {
    SessionHandler s(leases, backend, "good-token");
    auto r = s.handle_handshake_line(make_handshake("good-token", "s2", 99999));
    CHECK(!r.should_close);
    CHECK(s.watchdog_ms() == 30000);
  }
  ++g_passed;
}

void test_single_lease_and_generation_isolation() {
  LeaseManager leases;
  MockBackend backend;

  SessionHandler s1(leases, backend, "tok");
  auto r1 = s1.handle_handshake_line(make_handshake("tok", "s1"));
  CHECK(!r1.should_close);
  uint64_t gen1 = s1.lease_generation();
  CHECK(gen1 == 1);

  // Concurrent s2 must be rejected with lease_lost.
  {
    SessionHandler s2(leases, backend, "tok");
    auto r2 = s2.handle_handshake_line(make_handshake("tok", "s2"));
    CHECK(r2.should_close);
    CHECK(r2.reply.get("code")->as_string() == "lease_lost");
  }
  CHECK(leases.is_active(gen1));

  // Release s1, acquire s3 (generation 2).
  s1.on_disconnect();
  CHECK(!leases.is_held());

  SessionHandler s3(leases, backend, "tok");
  auto r3 = s3.handle_handshake_line(make_handshake("tok", "s3"));
  CHECK(!r3.should_close);
  uint64_t gen3 = s3.lease_generation();
  CHECK(gen3 == 2);

  // Stale s1 disconnect / release MUST NOT release s3's lease!
  s1.on_disconnect();
  CHECK(!leases.release(gen1));
  CHECK(leases.is_active(gen3));
  CHECK(leases.is_held());

  auto hb = s3.handle_message_line(R"({"id":"1","op":"heartbeat"})");
  CHECK(!hb.should_close);
  CHECK(hb.reply.get("ok")->as_bool() == true);
  CHECK(hb.reply.get("type")->as_string() == "ack");
  ++g_passed;
}

void test_frame_bounds_zoom_rect_and_atomic_observation() {
  LeaseManager leases;
  MockBackend backend;
  SessionHandler s(leases, backend, "tok");
  CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);

  // P2-2: zoom_rect is explicitly rejected with unsupported_action.
  auto zr = s.handle_message_line(
      R"({"id":"z1","op":"frame_req","zoom_rect":{"x":0,"y":0,"width":100,"height":100}})");
  CHECK(!zr.should_close);
  CHECK(zr.reply.get("ok")->as_bool() == false);
  CHECK(zr.reply.get("code")->as_string() == "unsupported_action");

  // P1-2: Single min_frame_seq bound, single min_capture_ts_ms bound, dual bounds, exact equality, and timeout.
  auto f1 = s.handle_message_line(R"({"id":"f1","op":"frame_req","min_frame_seq":3})");
  CHECK(f1.reply.get("ok")->as_bool() == true);
  CHECK(f1.reply.get("frame_seq")->as_strict_int() == 3);

  // Exact equality boundary (frame_seq == 4, capture_ts_ms == clock_ms).
  const int64_t now_eq = backend.clock_ms.load();
  auto f_eq = s.handle_message_line(
      R"({"id":"f2","op":"frame_req","min_frame_seq":4,"min_capture_ts_ms":)" + std::to_string(now_eq) + "}");
  CHECK(f_eq.reply.get("ok")->as_bool() == true);
  CHECK(f_eq.reply.get("frame_seq")->as_strict_int() == 4);
  CHECK(f_eq.reply.get("capture_ts_ms")->as_strict_int() == now_eq);

  // Dual bounds requiring wait until clock advances past min_capture_ts_ms.
  const int64_t target_ts = backend.clock_ms.load() + 20;
  auto f_dual = s.handle_message_line(
      R"({"id":"f3","op":"frame_req","min_frame_seq":6,"min_capture_ts_ms":)" + std::to_string(target_ts) +
      R"(,"wait_timeout_ms":100})");
  CHECK(f_dual.reply.get("ok")->as_bool() == true);
  CHECK(f_dual.reply.get("frame_seq")->as_strict_int() >= 6);
  CHECK(f_dual.reply.get("capture_ts_ms")->as_strict_int() >= target_ts);

  // Timeout when backend cannot meet min_frame_seq / min_capture_ts_ms -> capture_failed.
  backend.freeze_frame_seq = true;
  backend.frozen_seq = 6;
  backend.frozen_ts = target_ts;
  auto f_timeout = s.handle_message_line(
      R"({"id":"f4","op":"frame_req","min_frame_seq":99,"min_capture_ts_ms":)" + std::to_string(target_ts + 5000) +
      R"(,"wait_timeout_ms":25})");
  CHECK(!f_timeout.should_close);
  CHECK(f_timeout.reply.get("ok")->as_bool() == false);
  CHECK(f_timeout.reply.get("code")->as_string() == "capture_failed");
  backend.freeze_frame_seq = false;

  // P1-3: Observation invalidation during capture must NOT be silently cleared; retry succeeds on next clean capture.
  int invalidations = 0;
  backend.on_capture_step = [&](uint64_t) {
    if (invalidations == 0) {
      ++invalidations;
      s.handle_local_user_input(false, true);
    }
  };
  auto f_obs = s.handle_message_line(R"({"id":"f5","op":"frame_req","wait_timeout_ms":50})");
  backend.on_capture_step = nullptr;
  CHECK(f_obs.reply.get("ok")->as_bool() == true);
  CHECK(invalidations == 1);
  // The frame returned must be the retry AFTER the invalidation, so a subsequent act succeeds.
  const int64_t clean_seq = f_obs.reply.get("frame_seq")->as_strict_int().value();
  auto act_ok = s.handle_message_line(
      R"({"id":"a_obs","op":"act","action_id":"obs-ok","expected_frame_seq":)" + std::to_string(clean_seq) +
      R"(,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"wait","ms":0}})");
  CHECK(act_ok.reply.get("outcome")->as_string() == "posted");

  // P1-3: Window geometry change mid-capture invalidates that frame and retries cleanly.
  int geom_bumps = 0;
  backend.on_capture_step = [&](uint64_t) {
    if (geom_bumps == 0) {
      ++geom_bumps;
      backend.geom_gen.store(2);
    }
  };
  auto f_geom = s.handle_message_line(R"({"id":"f6","op":"frame_req","wait_timeout_ms":50})");
  backend.on_capture_step = nullptr;
  CHECK(f_geom.reply.get("ok")->as_bool() == true);
  CHECK(f_geom.reply.get("geom_gen")->as_strict_int() == 2);
  ++g_passed;
}

void test_action_id_verbatim_and_idempotency_and_stale_pid() {
  LeaseManager leases;
  MockBackend backend;
  SessionHandler s(leases, backend, "tok");
  CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
  auto fr = s.handle_message_line(R"({"id":"1","op":"frame_req"})");
  CHECK(fr.reply.get("frame_seq")->as_strict_int() == 1);

  // P2-1: Raw action_id with leading/trailing spaces is echoed verbatim and matched verbatim.
  auto raw_click = s.handle_message_line(
      R"({"id":"2","op":"act","action_id":" task-1 ","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":120,"y":80},"return_frame_after_ms":20})");
  CHECK(raw_click.reply.get("ok")->as_bool() == true);
  CHECK(raw_click.reply.get("action_id")->as_string() == " task-1 ");
  CHECK(raw_click.reply.get("outcome")->as_string() == "posted");
  CHECK(raw_click.reply.get("reason")->is_null());
  CHECK(raw_click.reply.get("next_frame")->get("frame_seq")->as_strict_int() == 2);

  // Duplicate raw action_id rejected with verbatim echo; trimmed "task-1" is distinct.
  auto dup_raw = s.handle_message_line(
      R"({"id":"3","op":"act","action_id":" task-1 ","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":120,"y":80}})");
  CHECK(dup_raw.reply.get("action_id")->as_string() == " task-1 ");
  CHECK(dup_raw.reply.get("outcome")->as_string() == "rejected");
  CHECK(dup_raw.reply.get("reason")->as_string() == "duplicate_action_id");
  CHECK(backend.click_count.load() == 1);

  // P1-3: Missing active window or changed PID must be rejected as stale_target.
  backend.window_missing.store(true);
  auto miss_win = s.handle_message_line(
      R"({"id":"4","op":"act","action_id":"miss-win","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":10,"y":10}})");
  CHECK(miss_win.reply.get("outcome")->as_string() == "rejected");
  CHECK(miss_win.reply.get("reason")->as_string() == "stale_target");
  backend.window_missing.store(false);

  backend.active_window_pid.store(9999);
  auto pid_chg = s.handle_message_line(
      R"({"id":"5","op":"act","action_id":"pid-chg","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":10,"y":10}})");
  CHECK(pid_chg.reply.get("outcome")->as_string() == "rejected");
  CHECK(pid_chg.reply.get("reason")->as_string() == "stale_target");
  backend.active_window_pid.store(4242);

  // 64-slot ring eviction.
  for (int i = 0; i < 64; ++i) {
    auto r = s.handle_message_line(
        R"({"id":"ring","op":"act","action_id":"ring-)" + std::to_string(i) +
        R"(","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"wait","ms":0}})");
    CHECK(r.reply.get("outcome")->as_string() == "posted");
  }
  auto replay_after_evict = s.handle_message_line(
      R"({"id":"ring2","op":"act","action_id":" task-1 ","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"wait","ms":0}})");
  CHECK(replay_after_evict.reply.get("outcome")->as_string() == "posted");
  ++g_passed;
}

void test_partial_input_outcomes_and_cancel_act() {
  LeaseManager leases;
  MockBackend backend;
  SessionHandler s(leases, backend, "tok");
  CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
  CHECK(s.handle_message_line(R"({"id":"1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

  // P1-1 Case 1: Pre-cancelled before any side effect -> outcome="rejected", reason="cancelled".
  {
    auto parsed = json_parse(R"({"id":"c0","op":"cancel_act","action_id":" pre-cancel "})");
    auto cres = s.handle_cancel_act_parsed(*parsed);
    CHECK(!cres.should_close);
    CHECK(cres.reply.get("ok")->as_bool() == true);
    auto r = s.handle_message_line(
        R"({"id":"2","op":"act","action_id":" pre-cancel ","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"key","key":"tab","repeat":3}})");
    CHECK(r.reply.get("action_id")->as_string() == " pre-cancel ");
    CHECK(r.reply.get("outcome")->as_string() == "rejected");
    CHECK(r.reply.get("reason")->as_string() == "cancelled");
    CHECK(backend.key_count.load() == 0);
  }

  // P1-1 Case 2: Single action interrupted mid-way (2/10 keys sent) -> MUST return outcome="unknown", reason="cancelled"!
  backend.on_key_step = [&](int step) {
    if (step == 2) {
      auto parsed = json_parse(R"({"id":"c1","op":"cancel_act","action_id":"k-cancel"})");
      auto cres = s.handle_cancel_act_parsed(*parsed);
      CHECK(!cres.should_close);
      CHECK(cres.reply.get("ok")->as_bool() == true);
      CHECK(cres.reply.get("type")->as_string() == "ack");
      CHECK(leases.is_active(s.lease_generation()));
    }
  };
  auto kres = s.handle_message_line(
      R"({"id":"3","op":"act","action_id":"k-cancel","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"key","key":"tab","repeat":10}})");
  backend.on_key_step = nullptr;
  CHECK(!kres.should_close);
  CHECK(kres.reply.get("outcome")->as_string() == "unknown");
  CHECK(kres.reply.get("reason")->as_string() == "cancelled");
  CHECK(kres.reply.get("action_id")->as_string() == "k-cancel");
  CHECK(backend.key_count.load() == 2);

  // Pipe & lease MUST still be alive, and replaying k-cancel MUST be rejected as duplicate_action_id.
  CHECK(!s.is_stopping());
  CHECK(leases.is_active(s.lease_generation()));
  auto dup_k = s.handle_message_line(
      R"({"id":"3b","op":"act","action_id":"k-cancel","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"key","key":"tab","repeat":10}})");
  CHECK(dup_k.reply.get("outcome")->as_string() == "rejected");
  CHECK(dup_k.reply.get("reason")->as_string() == "duplicate_action_id");

  // P1-1 Case 3: Full action posted, then cancelled during return_frame_after_ms wait -> outcome="posted", reason=null, next_frame=null.
  int64_t slept = 0;
  backend.on_sleep_step = [&](int64_t ms) {
    slept += ms;
    if (slept >= 5) {
      auto parsed = json_parse(R"({"id":"c2","op":"cancel_act","action_id":"post-wait-cancel"})");
      auto cres = s.handle_cancel_act_parsed(*parsed);
      CHECK(!cres.should_close);
      CHECK(cres.reply.get("ok")->as_bool() == true);
    }
  };
  auto pw = s.handle_message_line(
      R"({"id":"4","op":"act","action_id":"post-wait-cancel","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":50,"y":60},"return_frame_after_ms":100})");
  backend.on_sleep_step = nullptr;
  CHECK(!pw.should_close);
  CHECK(pw.reply.get("outcome")->as_string() == "posted");
  CHECK(pw.reply.get("reason")->is_null());
  CHECK(pw.reply.get("next_frame")->is_null());

  // P1-1 Case 4: Partial click short-write from backend -> outcome="unknown", reason="permission_denied".
  backend.click_override = [](double, double, MouseButton, int) -> InputResult {
    return {false, true, 2, 0, "permission_denied"};
  };
  auto pclick = s.handle_message_line(
      R"({"id":"5","op":"act","action_id":"short-click","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":10,"y":20}})");
  backend.click_override = nullptr;
  CHECK(pclick.reply.get("outcome")->as_string() == "unknown");
  CHECK(pclick.reply.get("reason")->as_string() == "permission_denied");

  // Zero-event click failure -> outcome="rejected", reason="permission_denied".
  backend.click_override = [](double, double, MouseButton, int) -> InputResult {
    return {false, false, 0, 0, "permission_denied"};
  };
  auto zclick = s.handle_message_line(
      R"({"id":"6","op":"act","action_id":"zero-click","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":10,"y":20}})");
  backend.click_override = nullptr;
  CHECK(zclick.reply.get("outcome")->as_string() == "rejected");
  CHECK(zclick.reply.get("reason")->as_string() == "permission_denied");

  // Cancel during wait(ms: 2000) aborts within <= 10ms and returns rejected/cancelled.
  slept = 0;
  backend.on_sleep_step = [&](int64_t ms) {
    slept += ms;
    if (slept >= 5) {
      auto parsed = json_parse(R"({"id":"c3","op":"cancel_act","action_id":"w-cancel"})");
      auto cres = s.handle_cancel_act_parsed(*parsed);
      CHECK(!cres.should_close);
    }
  };
  auto wres = s.handle_message_line(
      R"({"id":"7","op":"act","action_id":"w-cancel","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"wait","ms":2000}})");
  backend.on_sleep_step = nullptr;
  CHECK(wres.reply.get("outcome")->as_string() == "rejected");
  CHECK(wres.reply.get("reason")->as_string() == "cancelled");
  CHECK(slept <= 10);
  CHECK(leases.is_active(s.lease_generation()));
  ++g_passed;
}

void test_input_plan_short_write_and_key_combos() {
  // P1-1: Simulated SendInput short-write: 0 sent, partial sent (verifying reverse-order cleanup), full sent.
  auto click_ops = plan_mouse_click(1000, 2000, MouseButton::kLeft, 1);
  CHECK(click_ops.size() == 3);  // move, left_down, left_up

  // 0 sent -> ok=false, partial=false.
  {
    int calls = 0;
    auto r = execute_input_batch(click_ops, [&](const std::vector<PlannedInputOp>&) -> size_t {
      ++calls;
      return 0;
    });
    CHECK(!r.ok && !r.partial && r.events_sent == 0 && r.error_code == "permission_denied");
    CHECK(calls == 1);
  }

  // Partial sent (move + left_down, missing left_up) -> cleanup sends left_up, returns partial=true.
  {
    std::vector<PlannedInputOp> cleanup_seen;
    int call = 0;
    auto r = execute_input_batch(click_ops, [&](const std::vector<PlannedInputOp>& batch) -> size_t {
      ++call;
      if (call == 1) return 2;  // short-write after left_down
      cleanup_seen = batch;
      return batch.size();
    });
    CHECK(!r.ok && r.partial && r.events_sent == 2 && r.error_code == "permission_denied");
    CHECK(cleanup_seen.size() == 1);
    CHECK(cleanup_seen[0].kind == PlannedInputKind::kMouseLeftUp);
  }

  // Full sent -> ok=true, partial=false.
  {
    auto r = execute_input_batch(click_ops, [](const std::vector<PlannedInputOp>& batch) -> size_t {
      return batch.size();
    });
    CHECK(r.ok && !r.partial && r.events_sent == 3);
  }

  // P2-3: Key combo parser preserves VkKeyScanA modifiers and handles `ctrl++`, `+`, and rejects unsupported shift states.
  auto mock_us_layout = [](char ch) -> std::optional<CharKeyResolution> {
    if (ch == '+') return CharKeyResolution{kVkOemPlus, 0x01};  // Shift + OEM_PLUS
    if (ch == '!') return CharKeyResolution{'1', 0x01};         // Shift + 1
    if (ch == '@') return CharKeyResolution{'2', 0x01};         // Shift + 2
    if (ch == '~') return CharKeyResolution{0xC0, 0x08};        // Unsupported shift bit -> must reject
    return std::nullopt;
  };

  // `ctrl++` -> Ctrl down, Shift down, OEM_PLUS down, OEM_PLUS up, Shift up, Ctrl up.
  std::vector<PlannedInputOp> plus_ops;
  CHECK(plan_key_combo("ctrl++", mock_us_layout, plus_ops));
  CHECK(plus_ops.size() == 6);
  CHECK(plus_ops[0].kind == PlannedInputKind::kKeyDown && plus_ops[0].vk == kVkControl);
  CHECK(plus_ops[1].kind == PlannedInputKind::kKeyDown && plus_ops[1].vk == kVkShift);
  CHECK(plus_ops[2].kind == PlannedInputKind::kKeyDown && plus_ops[2].vk == kVkOemPlus);
  CHECK(plus_ops[3].kind == PlannedInputKind::kKeyUp && plus_ops[3].vk == kVkOemPlus);
  CHECK(plus_ops[4].kind == PlannedInputKind::kKeyUp && plus_ops[4].vk == kVkShift);
  CHECK(plus_ops[5].kind == PlannedInputKind::kKeyUp && plus_ops[5].vk == kVkControl);

  // Short-write after Ctrl+Shift+OEM_PLUS down (3/6) -> cleanup releases OEM_PLUS, Shift, Ctrl in reverse order!
  {
    std::vector<PlannedInputOp> cleanup_seen;
    int call = 0;
    auto r = execute_input_batch(plus_ops, [&](const std::vector<PlannedInputOp>& batch) -> size_t {
      ++call;
      if (call == 1) return 3;
      cleanup_seen = batch;
      return batch.size();
    });
    CHECK(!r.ok && r.partial && r.events_sent == 3);
    CHECK(cleanup_seen.size() == 3);
    CHECK(cleanup_seen[0].vk == kVkOemPlus && cleanup_seen[0].kind == PlannedInputKind::kKeyUp);
    CHECK(cleanup_seen[1].vk == kVkShift && cleanup_seen[1].kind == PlannedInputKind::kKeyUp);
    CHECK(cleanup_seen[2].vk == kVkControl && cleanup_seen[2].kind == PlannedInputKind::kKeyUp);
  }

  // Literal `+` alone and `!` requiring Shift modifier.
  std::vector<PlannedInputOp> bang_ops;
  CHECK(plan_key_combo("!", mock_us_layout, bang_ops));
  CHECK(bang_ops.size() == 4);
  CHECK(bang_ops[0].vk == kVkShift && bang_ops[1].vk == '1');

  // Malformed trailing `+` ("ctrl+") and unsupported shift-state character ("~") must fail.
  std::vector<PlannedInputOp> bad_ops;
  CHECK(!plan_key_combo("ctrl+", mock_us_layout, bad_ops));
  CHECK(!plan_key_combo("~", mock_us_layout, bad_ops));
  CHECK(!plan_key_combo("unknownkey", mock_us_layout, bad_ops));

  // P2-a: Cleanup short-write retries only remaining release ops and stops on zero progress.
  {
    std::vector<std::vector<PlannedInputOp>> cleanup_batches;
    int call = 0;
    auto r = execute_input_batch(plus_ops, [&](const std::vector<PlannedInputOp>& batch) -> size_t {
      ++call;
      if (call == 1) return 3;  // Ctrl+Shift+OEM_PLUS down
      cleanup_batches.push_back(batch);
      if (call == 2) return 1;  // only OEM_PLUS up succeeded
      return batch.size();      // remaining Shift up + Ctrl up succeed
    });
    CHECK(!r.ok && r.partial && r.events_sent == 3 && r.cleanup_unreleased == 0);
    CHECK(cleanup_batches.size() == 2);
    CHECK(cleanup_batches[0].size() == 3 && cleanup_batches[0][0].vk == kVkOemPlus);
    CHECK(cleanup_batches[1].size() == 2 && cleanup_batches[1][0].vk == kVkShift &&
          cleanup_batches[1][1].vk == kVkControl);
    for (const auto& cb : cleanup_batches) {
      for (const auto& op : cb) CHECK(op.kind == PlannedInputKind::kKeyUp);
    }
  }
  {
    int calls = 0;
    auto r = execute_input_batch(plus_ops, [&](const std::vector<PlannedInputOp>&) -> size_t {
      ++calls;
      if (calls == 1) return 3;
      return 0;  // zero progress on cleanup -> stop immediately
    });
    CHECK(!r.ok && r.partial && r.events_sent == 3 && r.cleanup_unreleased == 3);
    CHECK(calls == 2);
  }

  // P2-c: Literal punctuation (`=`, `-`, `,`, `.`) routes through char_resolver (e.g. non-US layout),
  // while named physical keys (`equal`, `minus`, `comma`, `period`) map directly without resolver.
  {
    int resolver_calls = 0;
    auto non_us_layout = [&](char ch) -> std::optional<CharKeyResolution> {
      ++resolver_calls;
      if (ch == '=') return CharKeyResolution{'0', 0x01};  // Shift + 0 on DE/FR layout
      if (ch == '-') return CharKeyResolution{0xBF, 0x00};
      return std::nullopt;
    };
    std::vector<PlannedInputOp> eq_ops;
    CHECK(plan_key_combo("=", non_us_layout, eq_ops));
    CHECK(resolver_calls == 1);
    CHECK(eq_ops.size() == 4);
    CHECK(eq_ops[0].vk == kVkShift && eq_ops[1].vk == '0');

    // Unresolvable literal punctuation fails closed.
    std::vector<PlannedInputOp> unres_ops;
    CHECK(!plan_key_combo(",", non_us_layout, unres_ops));

    // Named physical keys do NOT invoke char_resolver.
    resolver_calls = 0;
    std::vector<PlannedInputOp> named_ops;
    CHECK(plan_key_combo("equal", non_us_layout, named_ops));
    CHECK(resolver_calls == 0);
    CHECK(named_ops.size() == 2 && named_ops[0].vk == kVkOemPlus);
    CHECK(plan_key_combo("minus", non_us_layout, named_ops));
    CHECK(resolver_calls == 0);
    CHECK(named_ops.size() == 2 && named_ops[0].vk == kVkOemMinus);
    CHECK(plan_key_combo("comma", non_us_layout, named_ops));
    CHECK(resolver_calls == 0);
    CHECK(named_ops.size() == 2 && named_ops[0].vk == kVkOemComma);
    CHECK(plan_key_combo("period", non_us_layout, named_ops));
    CHECK(resolver_calls == 0);
    CHECK(named_ops.size() == 2 && named_ops[0].vk == kVkOemPeriod);
  }
  ++g_passed;
}

void test_uipi_unsupported_stop_watchdog_and_takeover() {
  // UIPI blocked + PR 2 unsupported actions.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    backend.uipi_blocked.store(true);
    auto uipi = s.handle_message_line(
        R"({"id":"2","op":"act","action_id":"uipi1","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":5,"y":5}})");
    CHECK(uipi.reply.get("outcome")->as_string() == "rejected");
    CHECK(uipi.reply.get("reason")->as_string() == "permission_denied");
    CHECK(backend.click_count.load() == 0);
    backend.uipi_blocked.store(false);

    const std::vector<std::string> unimplemented_actions = {
        R"({"type":"batch","steps":[{"type":"click","x":1,"y":2}]})",
        R"({"type":"open_app","name":"Notepad"})",
        R"({"type":"open_url","url":"https://example.com"})",
        R"({"type":"system","action":"mute"})",
        R"({"type":"point","x":1,"y":2})",
        R"({"type":"wait","until":"screen_changed"})",
    };
    for (size_t i = 0; i < unimplemented_actions.size(); ++i) {
      auto res = s.handle_message_line(
          R"({"id":"pr2","op":"act","action_id":"pr2-)" + std::to_string(i) +
          R"(","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":)" +
          unimplemented_actions[i] + "}");
      CHECK(res.reply.get("ok")->as_bool() == true);
      CHECK(res.reply.get("type")->as_string() == "act_receipt");
      CHECK(res.reply.get("outcome")->as_string() == "rejected");
      CHECK(res.reply.get("reason")->as_string() == "unsupported_action");
    }

    // stop releases lease and allows immediate reopen.
    auto st = s.handle_message_line(R"({"id":"9","op":"stop"})");
    CHECK(st.should_close);
    CHECK(st.reply.get("ok")->as_bool() == true);
    CHECK(st.reply.get("type")->as_string() == "ack");
    CHECK(!leases.is_held());

    SessionHandler s2(leases, backend, "tok");
    CHECK(!s2.handle_handshake_line(make_handshake("tok", "s2")).should_close);
    CHECK(leases.is_active(s2.lease_generation()));
  }

  // Watchdog expiry releases lease when idle and cuts off subsequent actions.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1", 1000)).should_close);
    CHECK(s.handle_message_line(R"({"id":"1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);
    backend.clock_ms.fetch_add(1500);
    CHECK(s.check_watchdog());
    CHECK(!leases.is_held());
    auto act = s.handle_message_line(
        R"({"id":"2","op":"act","action_id":"wd1","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":1,"y":2}})");
    CHECK(act.should_close);
    CHECK(act.reply.get("code")->as_string() == "lease_lost");
    CHECK(backend.click_count.load() == 0);
  }

  // user_takeover fails closed on subsequent act and frame_req.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);
    s.trigger_user_takeover();
    auto act = s.handle_message_line(
        R"({"id":"2","op":"act","action_id":"tk1","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":1,"y":2}})");
    CHECK(act.reply.get("outcome")->as_string() == "rejected");
    CHECK(act.reply.get("reason")->as_string() == "user_takeover");
    CHECK(backend.click_count.load() == 0);
    auto fr = s.handle_message_line(R"({"id":"3","op":"frame_req"})");
    CHECK(fr.should_close);
    CHECK(fr.reply.get("code")->as_string() == "user_takeover");
  }
  ++g_passed;
}

void test_v3_concurrency_toctou_priority_repeat_key_and_watchdog_lease() {
  // P1-A: Two-thread concurrency — cancel / takeover / local pointer / stop during current_active_window()
  // MUST all result in 0 clicks and proper rejection reason.
  auto run_precheck_race = [](const std::string& action_id,
                              std::function<void(SessionHandler&)> race_fn,
                              const std::string& expected_reason) {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    std::promise<void> entered_precheck;
    std::promise<void> release_precheck;
    std::shared_future<void> release_fut = release_precheck.get_future().share();
    std::atomic<bool> armed{true};

    backend.on_active_window_query = [&]() {
      if (armed.exchange(false)) {
        entered_precheck.set_value();
        release_fut.wait();
      }
    };

    DispatchResult worker_res;
    std::thread worker([&]() {
      worker_res = s.handle_message_line(
          R"({"id":"2","op":"act","action_id":")" + action_id +
          R"(","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":10,"y":20}})");
    });

    entered_precheck.get_future().wait();
    race_fn(s);
    release_precheck.set_value();
    worker.join();
    backend.on_active_window_query = nullptr;

    CHECK(backend.click_count.load() == 0);
    CHECK(worker_res.reply.get("outcome")->as_string() == "rejected");
    CHECK(worker_res.reply.get("reason")->as_string() == expected_reason);
    CHECK(worker_res.reply.get("action_id")->as_string() == action_id);
  };

  run_precheck_race(
      "race-cancel",
      [](SessionHandler& s) {
        auto parsed = json_parse(R"({"id":"c1","op":"cancel_act","action_id":"race-cancel"})");
        auto ack = s.handle_cancel_act_parsed(*parsed);
        CHECK(!ack.should_close && ack.reply.get("ok")->as_bool() == true);
      },
      "cancelled");

  run_precheck_race(
      "race-takeover",
      [](SessionHandler& s) { s.trigger_user_takeover(); },
      "user_takeover");

  run_precheck_race(
      "race-pointer",
      [](SessionHandler& s) { s.handle_local_user_input(false, true); },
      "stale_target");

  run_precheck_race(
      "race-stop",
      [](SessionHandler& s) { s.request_stop(); },
      "lease_lost");

  // P1-A: RFD 414 priority — simultaneous user_takeover + cancel_act MUST return user_takeover (not cancelled).
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    auto parsed = json_parse(R"({"id":"c1","op":"cancel_act","action_id":"both-tk-cancel"})");
    CHECK(s.handle_cancel_act_parsed(*parsed).reply.get("ok")->as_bool() == true);
    s.trigger_user_takeover();

    auto res = s.handle_message_line(
        R"({"id":"2","op":"act","action_id":"both-tk-cancel","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":10,"y":20}})");
    CHECK(backend.click_count.load() == 0);
    CHECK(res.reply.get("outcome")->as_string() == "rejected");
    CHECK(res.reply.get("reason")->as_string() == "user_takeover");
  }

  // P1-B: Repeated key checks target window_id, PID, and geom_gen on EVERY iteration.
  // Changing target after 1st key MUST stop at 1 key and return outcome="unknown", reason="stale_target".
  auto run_repeat_key_drift = [](const std::string& action_id, std::function<void(MockBackend&)> drift_fn) {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    backend.on_key_step = [&](int step) {
      if (step == 1) drift_fn(backend);
    };
    auto res = s.handle_message_line(
        R"({"id":"2","op":"act","action_id":")" + action_id +
        R"(","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"key","key":"tab","repeat":4}})");
    backend.on_key_step = nullptr;

    CHECK(backend.key_count.load() == 1);
    CHECK(res.reply.get("action_id")->as_string() == action_id);
    CHECK(res.reply.get("outcome")->as_string() == "unknown");
    CHECK(res.reply.get("reason")->as_string() == "stale_target");
  };

  run_repeat_key_drift("drift-win", [](MockBackend& b) { b.active_window_id.store(99); });
  run_repeat_key_drift("drift-pid", [](MockBackend& b) { b.active_window_pid.store(8888); });
  run_repeat_key_drift("drift-geom", [](MockBackend& b) { b.geom_gen.store(2); });

  // P1-C: Watchdog expiry during in-flight capture_frame MUST NOT release lease while worker is active.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    s.set_owner_managed_lease(true);
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1", 1000)).should_close);

    std::promise<void> in_capture;
    std::promise<void> finish_capture;
    std::shared_future<void> finish_fut = finish_capture.get_future().share();
    std::atomic<bool> armed{true};

    backend.on_capture_step = [&](uint64_t) {
      if (armed.exchange(false)) {
        in_capture.set_value();
        finish_fut.wait();
      }
    };

    DispatchResult worker_res;
    std::thread worker([&]() {
      worker_res = s.handle_message_line(R"({"id":"1","op":"frame_req"})");
    });

    in_capture.get_future().wait();
    CHECK(s.active_work_count() == 1);
    backend.clock_ms.fetch_add(2000);
    CHECK(s.check_watchdog());
    CHECK(s.is_stopping());
    // Lease MUST still be held while worker_pending == 1!
    CHECK(leases.is_held());
    CHECK(leases.is_active(s.lease_generation()));

    // A failed heartbeat while worker is active must also NOT release the lease.
    auto hb_fail = s.handle_heartbeat_parsed(*json_parse(R"({"id":"hb","op":"heartbeat"})"));
    CHECK(hb_fail.should_close);
    CHECK(leases.is_held());

    finish_capture.set_value();
    worker.join();
    backend.on_capture_step = nullptr;
    CHECK(s.active_work_count() == 0);
    // Owner-managed lease stays held until owner explicitly releases on stop/disconnect.
    CHECK(leases.is_held());
    s.on_disconnect();
    CHECK(!leases.is_held());
  }
  ++g_passed;
}

void test_v4_screen_locked_final_gate_and_capture_abort() {
  // Deterministic std::promise barrier inside is_screen_locked() while DispatchGuard is active.
  // Covers all 6 events: control, cancel, local_takeover_key, local_takeover_pointer, stop, watchdog
  // across click, key(repeat=2) iter 1, and key(repeat=2) iter 2.
  const std::vector<std::string> events = {
      "control", "cancel", "local_takeover_key", "local_takeover_pointer", "invalidate_observation", "stop", "watchdog"};

  auto fire_event = [](const std::string& ev, SessionHandler& s, MockBackend& b, const std::string& aid) {
    if (ev == "cancel") {
      auto parsed = json_parse(R"({"id":"c","op":"cancel_act","action_id":")" + aid + R"("})");
      auto ack = s.handle_cancel_act_parsed(*parsed);
      CHECK(!ack.should_close && ack.reply.get("ok")->as_bool() == true);
    } else if (ev == "local_takeover_key") {
      s.handle_local_user_input(true, false);
    } else if (ev == "local_takeover_pointer") {
      s.handle_local_user_input(false, true);
    } else if (ev == "invalidate_observation") {
      s.invalidate_observation();
    } else if (ev == "stop") {
      s.request_stop();
    } else if (ev == "watchdog") {
      b.clock_ms.store(s.watchdog_deadline_ms());
      CHECK(s.check_watchdog());
    }
  };

  auto expected_reason_for = [](const std::string& ev) -> std::string {
    if (ev == "cancel") return "cancelled";
    if (ev == "local_takeover_key" || ev == "local_takeover_pointer") return "user_takeover";
    if (ev == "invalidate_observation") return "stale_target";
    return "lease_lost";  // stop or watchdog
  };

  // 1) Click paused inside is_screen_locked() in DispatchGuard.
  for (const auto& ev : events) {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    s.set_owner_managed_lease(true);
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    std::promise<void> arrived, resume;
    std::shared_future<void> resume_fut = resume.get_future().share();
    std::atomic<bool> armed{true};
    backend.on_screen_locked_query = [&]() {
      if (s.is_in_action_dispatch() && armed.exchange(false)) {
        arrived.set_value();
        resume_fut.wait();
      }
    };

    auto fut = std::async(std::launch::async, [&]() {
      return s.handle_message_line(
          R"({"id":"q","op":"act","action_id":"chk-click","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":16,"y":22}})");
    });
    CHECK(arrived.get_future().wait_for(std::chrono::seconds(3)) == std::future_status::ready);
    CHECK(s.active_work_count() == 1 && s.is_in_action_dispatch() && backend.click_count.load() == 0);
    fire_event(ev, s, backend, "chk-click");
    CHECK(backend.click_count.load() == 0 && leases.is_held());
    resume.set_value();
    auto res = fut.get();
    backend.on_screen_locked_query = nullptr;

    if (ev == "control") {
      CHECK(backend.click_count.load() == 1);
      CHECK(res.reply.get("outcome")->as_string() == "posted");
    } else {
      CHECK(backend.click_count.load() == 0);
      CHECK(res.reply.get("outcome")->as_string() == "rejected");
      CHECK(res.reply.get("reason")->as_string() == expected_reason_for(ev));
    }
    s.on_disconnect();
    CHECK(!leases.is_held());
  }

  // 2) Key(repeat=2) paused inside is_screen_locked() in DispatchGuard on iter 1 (0 keys sent) AND iter 2 (1 key sent).
  for (int target_iter : {1, 2}) {
    for (const auto& ev : events) {
      LeaseManager leases;
      MockBackend backend;
      SessionHandler s(leases, backend, "tok");
      s.set_owner_managed_lease(true);
      CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
      CHECK(s.handle_message_line(R"({"id":"f","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

      std::promise<void> arrived, resume;
      std::shared_future<void> resume_fut = resume.get_future().share();
      std::atomic<bool> armed{true};
      backend.on_screen_locked_query = [&]() {
        if (!s.is_in_action_dispatch()) return;
        const int sent_so_far = backend.key_count.load();
        if (target_iter == 1 && sent_so_far == 0 && armed.exchange(false)) {
          arrived.set_value();
          resume_fut.wait();
        } else if (target_iter == 2 && sent_so_far == 1 && armed.exchange(false)) {
          arrived.set_value();
          resume_fut.wait();
        }
      };

      auto fut = std::async(std::launch::async, [&]() {
        return s.handle_message_line(
            R"({"id":"q","op":"act","action_id":"chk-key","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"key","key":"tab","repeat":2}})");
      });
      CHECK(arrived.get_future().wait_for(std::chrono::seconds(3)) == std::future_status::ready);
      CHECK(s.active_work_count() == 1 && s.is_in_action_dispatch());
      CHECK(backend.key_count.load() == target_iter - 1);
      fire_event(ev, s, backend, "chk-key");
      CHECK(backend.key_count.load() == target_iter - 1 && leases.is_held());
      resume.set_value();
      auto res = fut.get();
      backend.on_screen_locked_query = nullptr;

      if (ev == "control") {
        CHECK(backend.key_count.load() == 2);
        CHECK(res.reply.get("outcome")->as_string() == "posted");
      } else if (target_iter == 1) {
        CHECK(backend.key_count.load() == 0);
        CHECK(res.reply.get("outcome")->as_string() == "rejected");
        CHECK(res.reply.get("reason")->as_string() == expected_reason_for(ev));
      } else {
        CHECK(backend.key_count.load() == 1);
        CHECK(res.reply.get("outcome")->as_string() == "unknown");
        CHECK(res.reply.get("reason")->as_string() == expected_reason_for(ev));
      }
      s.on_disconnect();
      CHECK(!leases.is_held());
    }
  }

  // 3) capture_meeting_bounds() MUST abort instead of committing/returning frame if takeover/stop arrives mid-capture.
  for (const std::string& ev : {std::string("local_takeover_key"), std::string("stop")}) {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    s.set_owner_managed_lease(true);
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);

    std::promise<void> arrived, resume;
    std::shared_future<void> resume_fut = resume.get_future().share();
    std::atomic<bool> armed{true};
    backend.on_capture_step = [&](uint64_t) {
      if (armed.exchange(false)) {
        arrived.set_value();
        resume_fut.wait();
      }
    };

    auto fut = std::async(std::launch::async, [&]() {
      return s.handle_message_line(R"({"id":"f1","op":"frame_req"})");
    });
    CHECK(arrived.get_future().wait_for(std::chrono::seconds(3)) == std::future_status::ready);
    fire_event(ev, s, backend, "");
    resume.set_value();
    auto res = fut.get();
    backend.on_capture_step = nullptr;

    CHECK(res.should_close);
    CHECK(res.reply.get("ok")->as_bool() == false);
    CHECK(res.reply.get("code")->as_string() == expected_reason_for(ev));
    s.on_disconnect();
    CHECK(!leases.is_held());
  }
  ++g_passed;
}

void test_win_synthetic_input_tag_and_hook_filter() {
  // 32-bit truncation lossless check & MI_WP_SIGNATURE (0xFF515700..0xFF5157FF) avoidance.
  CHECK(win::kSyntheticInputTag32 != 0U);
  CHECK(static_cast<uint32_t>(win::kSyntheticInputTag32) == win::kSyntheticInputTag32);
  CHECK(static_cast<uint64_t>(static_cast<uint32_t>(win::kSyntheticInputTag32)) ==
        static_cast<uint64_t>(win::kSyntheticInputTag32));
  CHECK(win::kSyntheticInputTag32 < 0xFF515700U || win::kSyntheticInputTag32 > 0xFF5157FFU);

  const uint64_t tag = static_cast<uint64_t>(win::kSyntheticInputTag32);
  const uint64_t truncated_tag = static_cast<uint64_t>(static_cast<uint32_t>(win::kSyntheticInputTag32));
  CHECK(truncated_tag == tag);

  // Injected mouse events with our 32-bit tag must be recognized as ours (no takeover).
  CHECK(win::is_our_synthetic_mouse_input(0x00000001U, truncated_tag));
  CHECK(win::is_our_synthetic_mouse_input(0x00000003U, truncated_tag));

  // Injected keyboard events (with or without extra flags such as LLKHF_UP 0x80) must be recognized as ours.
  CHECK(win::is_our_synthetic_keyboard_input(0x00000010U, tag));
  CHECK(win::is_our_synthetic_keyboard_input(0x00000090U, tag));

  // Physical mouse/keyboard events (flags == 0) MUST trigger takeover even if dwExtraInfo matches.
  CHECK(!win::is_our_synthetic_mouse_input(0x00000000U, tag));
  CHECK(!win::is_our_synthetic_mouse_input(0x00000000U, 0ULL));
  CHECK(!win::is_our_synthetic_keyboard_input(0x00000000U, tag));
  CHECK(!win::is_our_synthetic_keyboard_input(0x00000000U, 0ULL));
  CHECK(!win::is_our_synthetic_mouse_input(0x00000002U, tag));     // lower-IL bit without LLMHF_INJECTED
  CHECK(!win::is_our_synthetic_keyboard_input(0x00000080U, tag));  // LLKHF_UP without LLKHF_INJECTED

  // Cross-device injected flag bits must not match the wrong hook filter.
  CHECK(!win::is_our_synthetic_mouse_input(0x00000010U, tag));
  CHECK(!win::is_our_synthetic_keyboard_input(0x00000001U, tag));

  // Third-party injected events (injected flag set, foreign or zero dwExtraInfo) MUST trigger takeover.
  CHECK(!win::is_our_synthetic_mouse_input(0x00000001U, 0ULL));
  CHECK(!win::is_our_synthetic_mouse_input(0x00000001U, 0x12345678ULL));
  CHECK(!win::is_our_synthetic_mouse_input(0x00000001U, 0xFF515700ULL));
  CHECK(!win::is_our_synthetic_keyboard_input(0x00000010U, 0ULL));
  CHECK(!win::is_our_synthetic_keyboard_input(0x00000010U, 0x12345678ULL));
  CHECK(!win::is_our_synthetic_keyboard_input(0x00000010U, 0xFF515700ULL));

  // Upper 32-bit non-zero polluted values (such as the legacy 64-bit tag 0x4351434353594E54ULL) MUST NOT match.
  constexpr uint64_t kLegacy64BitTag = 0x4351434353594E54ULL;
  CHECK(static_cast<uint32_t>(kLegacy64BitTag) == win::kSyntheticInputTag32);
  CHECK(!win::is_our_synthetic_mouse_input(0x00000001U, kLegacy64BitTag));
  CHECK(!win::is_our_synthetic_keyboard_input(0x00000010U, kLegacy64BitTag));
  ++g_passed;
}

uint16_t mock_scan_code_for_vk(uint16_t vk) {
  switch (vk) {
    case kVkReturn: return 0x1C;
    case kVkTab: return 0x0F;
    case kVkSpace: return 0x39;
    case kVkLeft: return 0x4B;
    case kVkUp: return 0x48;
    case kVkRight: return 0x4D;
    case kVkDown: return 0x50;
    case kVkHome: return 0x47;
    case kVkEnd: return 0x4F;
    case kVkPrior: return 0x49;
    case kVkNext: return 0x51;
    case kVkInsert: return 0x52;
    case kVkDelete: return 0x53;
    case kVkSnapshot: return 0x37;
    case kVkLWin: return 0x5B;
    case kVkRWin: return 0x5C;
    case kVkApps: return 0x5D;
    case kVkDivide: return 0x35;
    case kVkNumLock: return 0x45;
    case kVkControl:
    case kVkLControl:
    case kVkRControl: return 0x1D;
    case kVkMenu:
    case kVkLMenu:
    case kVkRMenu: return 0x38;
    case kVkShift:
    case kVkLShift: return 0x2A;
    case kVkRShift: return 0x36;
    case kVkF1: return 0x3B;
    case 'A': return 0x1E;
    default: return static_cast<uint16_t>(vk & 0x7FU);
  }
}

void test_type_utf8_surrogates_newlines_bounds_and_abort() {
  // 1) UTF-8 -> UTF-16 planning: ASCII + Chinese + emoji surrogate pairs + \r\n, \n, \r, \t.
  {
    const std::string mixed = "A\xE4\xBD\xA0\xE5\xA5\xBD\xF0\x9F\x98\x80\r\nB\nC\rD\t";
    std::vector<std::vector<PlannedInputOp>> chunks;
    CHECK(plan_type_text_chunks(mixed, /*max_units_per_chunk=*/4, chunks));
    CHECK(chunks.size() >= 2);

    // Flatten and verify exact UTF-16 code units, Return/Tab VKs, and Win32 KEYEVENTF_UNICODE + dwExtraInfo encoding.
    std::vector<EncodedWinInput> all_encoded;
    for (const auto& chunk : chunks) {
      // Surrogate pair MUST stay intact inside a single chunk.
      size_t high_surr = 0;
      size_t low_surr = 0;
      for (const auto& op : chunk) {
        if (op.kind == PlannedInputKind::kUnicodeDown) {
          if (op.unicode_unit >= 0xD800U && op.unicode_unit <= 0xDBFFU) ++high_surr;
          if (op.unicode_unit >= 0xDC00U && op.unicode_unit <= 0xDFFFU) ++low_surr;
        }
      }
      CHECK(high_surr == low_surr);

      auto encoded = encode_planned_ops_win32(chunk, mock_scan_code_for_vk);
      CHECK(encoded.size() == chunk.size());
      for (const auto& e : encoded) {
        CHECK(e.type == kWinInputKeyboard);
        CHECK(e.extra_info == static_cast<uint64_t>(win::kSyntheticInputTag32));
        CHECK(win::is_our_synthetic_keyboard_input(win::kLowLevelKeyboardInjectedFlag, e.extra_info));
        all_encoded.push_back(e);
      }
    }

    // Expected sequence:
    // 'A' (0x0041), '你' (0x4F60), '好' (0x597D), '😀' (0xD83D, 0xDE00),
    // \r\n -> single VK_RETURN, 'B', \n -> VK_RETURN, 'C', \r -> VK_RETURN, 'D', \t -> VK_TAB.
    // Total = 12 logical press/release pairs = 24 INPUT events.
    CHECK(all_encoded.size() == 24);
    auto check_unicode_pair = [&](size_t idx, uint16_t unit) {
      CHECK(all_encoded[idx].vk == 0);
      CHECK(all_encoded[idx].scan == unit);
      CHECK(all_encoded[idx].flags == kWinKeyEventfUnicode);
      CHECK(all_encoded[idx + 1].vk == 0);
      CHECK(all_encoded[idx + 1].scan == unit);
      CHECK(all_encoded[idx + 1].flags == (kWinKeyEventfUnicode | kWinKeyEventfKeyUp));
    };
    auto check_vk_pair = [&](size_t idx, uint16_t vk, uint16_t scan) {
      CHECK(all_encoded[idx].vk == vk);
      CHECK(all_encoded[idx].scan == scan);
      CHECK(all_encoded[idx].flags == 0U);
      CHECK(all_encoded[idx + 1].vk == vk);
      CHECK(all_encoded[idx + 1].scan == scan);
      CHECK(all_encoded[idx + 1].flags == kWinKeyEventfKeyUp);
    };

    check_unicode_pair(0, 0x0041U);   // 'A'
    check_unicode_pair(2, 0x4F60U);   // '你'
    check_unicode_pair(4, 0x597DU);   // '好'
    check_unicode_pair(6, 0xD83DU);   // '😀' high surrogate
    check_unicode_pair(8, 0xDE00U);   // '😀' low surrogate
    check_vk_pair(10, kVkReturn, 0x1C);  // \r\n coalesced to ONE Return
    check_unicode_pair(12, 0x0042U);  // 'B'
    check_vk_pair(14, kVkReturn, 0x1C);  // \n
    check_unicode_pair(16, 0x0043U);  // 'C'
    check_vk_pair(18, kVkReturn, 0x1C);  // \r
    check_unicode_pair(20, 0x0044U);  // 'D'
    check_vk_pair(22, kVkTab, 0x0F);     // \t
  }

  // Surrogate pair right at chunk boundary (3 BMP + 1 emoji with cap=4 -> chunk 1 has 3 BMP, chunk 2 has emoji pair).
  {
    const std::string boundary = "abc\xF0\x9F\x9A\x80";  // "abc🚀"
    std::vector<std::vector<PlannedInputOp>> chunks;
    CHECK(plan_type_text_chunks(boundary, /*max_units_per_chunk=*/4, chunks));
    CHECK(chunks.size() == 2);
    CHECK(chunks[0].size() == 6);  // a, b, c (down+up each)
    CHECK(chunks[1].size() == 4);  // 0xD83D down+up, 0xDE80 down+up
    CHECK(chunks[1][0].unicode_unit == 0xD83DU && chunks[1][2].unicode_unit == 0xDE80U);
  }

  // Short-write cleanup releases unpaired kUnicodeDown.
  {
    std::vector<std::vector<PlannedInputOp>> chunks;
    CHECK(plan_type_text_chunks("Z", 16, chunks));
    CHECK(chunks.size() == 1 && chunks[0].size() == 2);
    std::vector<PlannedInputOp> cleanup_seen;
    int call = 0;
    auto r = execute_input_batch(chunks[0], [&](const std::vector<PlannedInputOp>& batch) -> size_t {
      ++call;
      if (call == 1) return 1;  // only unicode down sent
      cleanup_seen = batch;
      return batch.size();
    });
    CHECK(!r.ok && r.partial && r.events_sent == 1 && r.cleanup_unreleased == 0);
    CHECK(cleanup_seen.size() == 1);
    CHECK(cleanup_seen[0].kind == PlannedInputKind::kUnicodeUp && cleanup_seen[0].unicode_unit == 'Z');
  }

  // Validation: empty, over-length (>4096), exact 4096, invalid UTF-8 (overlong, truncated, lone surrogate, NUL).
  {
    std::vector<std::vector<PlannedInputOp>> chunks;
    CHECK(!plan_type_text_chunks("", 16, chunks));
    CHECK(!plan_type_text_chunks(std::string(kMaxTypeTextBytes + 1, 'a'), 16, chunks));
    CHECK(plan_type_text_chunks(std::string(kMaxTypeTextBytes, 'a'), 16, chunks));
    CHECK(chunks.size() == kMaxTypeTextBytes / 16);
    CHECK(!plan_type_text_chunks(std::string("\xC0\xAF", 2), 16, chunks));          // overlong '/'
    CHECK(!plan_type_text_chunks(std::string("\xE4\xBD", 2), 16, chunks));          // truncated 3-byte
    CHECK(!plan_type_text_chunks(std::string("\xED\xA0\x80", 3), 16, chunks));      // lone surrogate U+D800
    CHECK(!plan_type_text_chunks(std::string("\xF4\x90\x80\x80", 4), 16, chunks));  // > U+10FFFF
    CHECK(!plan_type_text_chunks(std::string("a\0b", 3), 16, chunks));              // embedded NUL
  }

  // 2) Protocol-level type: empty, over-length, unpaired x/y, pointed type + submit, and mid-chunk aborts.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    // Empty string -> rejected unsupported_action.
    auto empty_r = s.handle_message_line(
        R"({"id":"t0","op":"act","action_id":"t-empty","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","text":""}})");
    CHECK(empty_r.reply.get("outcome")->as_string() == "rejected");
    CHECK(empty_r.reply.get("reason")->as_string() == "unsupported_action");
    CHECK(backend.type_chunk_count.load() == 0);

    // Over-length string (>4096) -> rejected unsupported_action.
    auto huge_r = s.handle_message_line(
        R"({"id":"t1","op":"act","action_id":"t-huge","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","text":")" +
        std::string(kMaxTypeTextBytes + 1, 'x') + R"("}})");
    CHECK(huge_r.reply.get("outcome")->as_string() == "rejected");
    CHECK(huge_r.reply.get("reason")->as_string() == "unsupported_action");
    CHECK(backend.type_chunk_count.load() == 0);

    // Unpaired x without y -> rejected unsupported_action.
    auto unpaired_r = s.handle_message_line(
        R"({"id":"t2","op":"act","action_id":"t-unpaired","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","x":100,"text":"hi"}})");
    CHECK(unpaired_r.reply.get("outcome")->as_string() == "rejected");
    CHECK(unpaired_r.reply.get("reason")->as_string() == "unsupported_action");

    // Out-of-bounds (x, y) -> rejected stale_target.
    auto oob_r = s.handle_message_line(
        R"({"id":"t3","op":"act","action_id":"t-oob","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","x":5000,"y":5000,"text":"hi"}})");
    CHECK(oob_r.reply.get("outcome")->as_string() == "rejected");
    CHECK(oob_r.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 0 && backend.type_chunk_count.load() == 0);

    // Pointed type with Chinese + emoji + submit=true -> clicks first, sends chunks, presses return, sets cursor_pt.
    auto ok_r = s.handle_message_line(
        R"({"id":"t4","op":"act","action_id":"t-ok","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","x":240,"y":180,"text":"Hi \u4f60\u597d \ud83d\ude00","submit":true}})");
    CHECK(ok_r.reply.get("outcome")->as_string() == "posted");
    CHECK(ok_r.reply.get("reason")->is_null());
    CHECK(ok_r.reply.get("cursor_pt")->get("x")->as_finite_double() == 240.0);
    CHECK(ok_r.reply.get("cursor_pt")->get("y")->as_finite_double() == 180.0);
    CHECK(backend.click_count.load() == 1);
    CHECK(backend.type_chunk_count.load() == 1);
    CHECK(backend.key_count.load() == 1 && backend.last_key == "return");
  }

  // 3) Mid-type abort between chunks: cancel_act, user_takeover, stop, screen_locked.
  auto run_mid_type_abort = [](const std::string& aid,
                               std::function<void(SessionHandler&, MockBackend&)> trigger_fn,
                               const std::string& expected_reason) {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    backend.on_type_chunk = [&](int chunk_num, const std::vector<PlannedInputOp>&) {
      if (chunk_num == 1) trigger_fn(s, backend);
    };
    // 40 ASCII chars with kTypeChunkMaxUnits=16 -> 3 chunks; must stop after chunk 1 and skip submit.
    std::string text40(40, 'k');
    auto r = s.handle_message_line(
        R"({"id":"t","op":"act","action_id":")" + aid +
        R"(","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","text":")" +
        text40 + R"(","submit":true}})");
    backend.on_type_chunk = nullptr;

    CHECK(backend.type_chunk_count.load() == 1);
    CHECK(backend.key_count.load() == 0);  // submit must NOT run after abort
    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == expected_reason);
  };

  run_mid_type_abort(
      "type-cancel",
      [](SessionHandler& s, MockBackend&) {
        auto parsed = json_parse(R"({"id":"c","op":"cancel_act","action_id":"type-cancel"})");
        CHECK(s.handle_cancel_act_parsed(*parsed).reply.get("ok")->as_bool() == true);
      },
      "cancelled");
  run_mid_type_abort(
      "type-takeover",
      [](SessionHandler& s, MockBackend&) { s.handle_local_user_input(true, false); },
      "user_takeover");
  run_mid_type_abort(
      "type-stop",
      [](SessionHandler& s, MockBackend&) { s.request_stop(); },
      "lease_lost");
  run_mid_type_abort(
      "type-lock",
      [](SessionHandler&, MockBackend& b) { b.screen_locked.store(true); },
      "screen_locked");
  ++g_passed;
}

void test_scroll_direction_conversion_and_bounds() {
  // 1) Direction & step conversion (protocol: dy>0 down, dy<0 up, dx>0 right, dx<0 left).
  // Win32: MOUSEEVENTF_WHEEL positive=UP/negative=DOWN; MOUSEEVENTF_HWHEEL positive=RIGHT/negative=LEFT.
  CHECK(scroll_pt_to_win32_wheel(400.0, true) == -480);    // down -> -4 * WHEEL_DELTA
  CHECK(scroll_pt_to_win32_wheel(-400.0, true) == 480);    // up -> +4 * WHEEL_DELTA
  CHECK(scroll_pt_to_win32_wheel(200.0, false) == 240);    // right -> +2 * WHEEL_DELTA
  CHECK(scroll_pt_to_win32_wheel(-200.0, false) == -240);  // left -> -2 * WHEEL_DELTA
  CHECK(scroll_pt_to_win32_wheel(0.0, true) == 0);
  CHECK(scroll_pt_to_win32_wheel(0.2, true) == -1);        // small non-zero preserves direction
  CHECK(scroll_pt_to_win32_wheel(-0.2, true) == 1);
  CHECK(scroll_pt_to_win32_wheel(50000.0, true) == -12000);  // clamped at kMaxScrollDeltaPt

  // Verify Win32 INPUT encoding for diagonal scroll (dx=+100 right, dy=+400 down).
  {
    auto ops = plan_mouse_scroll(12345, 23456, 100.0, 400.0);
    CHECK(ops.size() == 3);
    auto encoded = encode_planned_ops_win32(ops, mock_scan_code_for_vk);
    CHECK(encoded.size() == 3);

    CHECK(encoded[0].type == kWinInputMouse);
    CHECK(encoded[0].dx == 12345 && encoded[0].dy == 23456);
    CHECK(encoded[0].flags == (kWinMouseEventfMove | kWinMouseEventfAbsolute | kWinMouseEventfVirtualDesk));
    CHECK(encoded[0].extra_info == static_cast<uint64_t>(win::kSyntheticInputTag32));

    CHECK(encoded[1].type == kWinInputMouse);
    CHECK(encoded[1].flags == kWinMouseEventfWheel);
    CHECK(static_cast<int32_t>(encoded[1].mouse_data) == -480);
    CHECK(encoded[1].extra_info == static_cast<uint64_t>(win::kSyntheticInputTag32));
    CHECK(win::is_our_synthetic_mouse_input(win::kLowLevelMouseInjectedFlag, encoded[1].extra_info));

    CHECK(encoded[2].type == kWinInputMouse);
    CHECK(encoded[2].flags == kWinMouseEventfHWheel);
    CHECK(static_cast<int32_t>(encoded[2].mouse_data) == 120);
    CHECK(encoded[2].extra_info == static_cast<uint64_t>(win::kSyntheticInputTag32));
    CHECK(win::is_our_synthetic_mouse_input(win::kLowLevelMouseInjectedFlag, encoded[2].extra_info));
  }

  // Virtual desktop bounds check (Win32 half-open [left, right) x [top, bottom), negative origin allowed).
  CHECK(is_point_in_virtual_desktop(-1920.0, 0.0, -1920, 0, 3840, 1080));
  CHECK(is_point_in_virtual_desktop(1919.999, 1079.999, -1920, 0, 3840, 1080));
  CHECK(!is_point_in_virtual_desktop(1920.0, 1080.0, -1920, 0, 3840, 1080));
  CHECK(!is_point_in_virtual_desktop(1920.0, 100.0, -1920, 0, 3840, 1080));
  CHECK(!is_point_in_virtual_desktop(100.0, 1080.0, -1920, 0, 3840, 1080));
  CHECK(!is_point_in_virtual_desktop(-1921.0, 100.0, -1920, 0, 3840, 1080));
  CHECK(!is_point_in_virtual_desktop(1921.0, 100.0, -1920, 0, 3840, 1080));
  CHECK(!is_point_in_virtual_desktop(100.0, -1.0, -1920, 0, 3840, 1080));

  // 2) Protocol-level scroll dispatch & coordinate validation.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    // Valid scroll in active window.
    auto r1 = s.handle_message_line(
        R"({"id":"s1","op":"act","action_id":"sc-ok","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"scroll","x":320,"y":240,"dx":-50,"dy":400}})");
    CHECK(r1.reply.get("outcome")->as_string() == "posted");
    CHECK(r1.reply.get("cursor_pt")->get("x")->as_finite_double() == 320.0);
    CHECK(r1.reply.get("cursor_pt")->get("y")->as_finite_double() == 240.0);
    CHECK(backend.scroll_count.load() == 1);
    CHECK(backend.last_scroll_dx == -50.0 && backend.last_scroll_dy == 400.0);

    // Valid negative multi-monitor point inside observed negative crop_origin_pt (-1920..-640).
    backend.mock_crop_rect = Rect{-1920.0, 0.0, 1280.0, 720.0};
    backend.active_window_bounds = Rect{-1920.0, 0.0, 1280.0, 720.0};
    CHECK(s.handle_message_line(R"({"id":"f2","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 2);
    auto r_neg = s.handle_message_line(
        R"({"id":"s2","op":"act","action_id":"sc-neg","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"scroll","x":-1000,"y":300,"dx":0,"dy":-120}})");
    CHECK(r_neg.reply.get("outcome")->as_string() == "posted");
    CHECK(backend.scroll_count.load() == 2);

    // Out-of-bounds coordinate -> rejected stale_target, 0 scrolls added.
    auto r_oob = s.handle_message_line(
        R"({"id":"s3","op":"act","action_id":"sc-oob","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"scroll","x":5000,"y":240,"dx":0,"dy":100}})");
    CHECK(r_oob.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_oob.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.scroll_count.load() == 2);

    // Out-of-protocol range (>1_000_000) or missing dy -> rejected unsupported_action.
    auto r_huge = s.handle_message_line(
        R"({"id":"s4","op":"act","action_id":"sc-huge","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"scroll","x":2000000,"y":240,"dx":0,"dy":100}})");
    CHECK(r_huge.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_huge.reply.get("reason")->as_string() == "unsupported_action");

    auto r_miss = s.handle_message_line(
        R"({"id":"s5","op":"act","action_id":"sc-miss","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"scroll","x":-1000,"y":100,"dx":0}})");
    CHECK(r_miss.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_miss.reply.get("reason")->as_string() == "unsupported_action");

    // UIPI blocked -> permission_denied.
    backend.uipi_blocked.store(true);
    auto r_uipi = s.handle_message_line(
        R"({"id":"s6","op":"act","action_id":"sc-uipi","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"scroll","x":-1000,"y":100,"dx":0,"dy":100}})");
    CHECK(r_uipi.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_uipi.reply.get("reason")->as_string() == "permission_denied");
    CHECK(backend.scroll_count.load() == 2);
  }
  ++g_passed;
}

void test_drag_interpolation_and_abort_left_up_release() {
  // 1) Smooth drag from (100, 120) to (400, 300): StartDown -> 6 interpolated Moves -> ReleaseUp.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    auto r = s.handle_message_line(
        R"({"id":"d1","op":"act","action_id":"drag-ok","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":120,"x2":400,"y2":300}})");
    CHECK(r.reply.get("outcome")->as_string() == "posted");
    CHECK(r.reply.get("reason")->is_null());
    CHECK(r.reply.get("cursor_pt")->get("x")->as_finite_double() == 400.0);
    CHECK(r.reply.get("cursor_pt")->get("y")->as_finite_double() == 300.0);

    CHECK(backend.recorded_drag_steps.size() == static_cast<size_t>(kDragInterpolationSteps + 2));
    CHECK(backend.recorded_drag_steps.front().step == DragStepKind::kStartDown);
    CHECK(backend.recorded_drag_steps.front().x == 100.0 && backend.recorded_drag_steps.front().y == 120.0);
    for (int i = 1; i <= kDragInterpolationSteps; ++i) {
      const auto& c = backend.recorded_drag_steps[static_cast<size_t>(i)];
      CHECK(c.step == DragStepKind::kMove);
      const double t = static_cast<double>(i) / static_cast<double>(kDragInterpolationSteps);
      CHECK(std::abs(c.x - (100.0 + 300.0 * t)) < 1e-6);
      CHECK(std::abs(c.y - (120.0 + 180.0 * t)) < 1e-6);
    }
    CHECK(backend.recorded_drag_steps.back().step == DragStepKind::kReleaseUp);
    CHECK(backend.recorded_drag_steps.back().x == 400.0 && backend.recorded_drag_steps.back().y == 300.0);

    // Out-of-bounds end point rejected with 0 drag events.
    backend.recorded_drag_steps.clear();
    auto oob = s.handle_message_line(
        R"({"id":"d2","op":"act","action_id":"drag-oob","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":120,"x2":5000,"y2":300}})");
    CHECK(oob.reply.get("outcome")->as_string() == "rejected");
    CHECK(oob.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.recorded_drag_steps.empty());
  }

  // 2) Verify Win32 encoding for drag ops includes dwExtraInfo = kSyntheticInputTag32 on MOVE/LEFTDOWN/LEFTUP.
  {
    std::vector<PlannedInputOp> ops{
        PlannedInputOp{PlannedInputKind::kMouseMove, 1000, 2000},
        PlannedInputOp{PlannedInputKind::kMouseLeftDown, 1000, 2000},
        PlannedInputOp{PlannedInputKind::kMouseMove, 3000, 4000},
        PlannedInputOp{PlannedInputKind::kMouseLeftUp, 3000, 4000},
    };
    auto encoded = encode_planned_ops_win32(ops, mock_scan_code_for_vk);
    CHECK(encoded.size() == 4);
    for (const auto& e : encoded) {
      CHECK(e.type == kWinInputMouse);
      CHECK(e.extra_info == static_cast<uint64_t>(win::kSyntheticInputTag32));
      CHECK(win::is_our_synthetic_mouse_input(win::kLowLevelMouseInjectedFlag, e.extra_info));
    }
    CHECK((encoded[1].flags & kWinMouseEventfLeftDown) != 0);
    CHECK((encoded[3].flags & kWinMouseEventfLeftUp) != 0);
  }

  // 3) Mid-drag abort MUST ALWAYS send kReleaseUp (MOUSEEVENTF_LEFTUP) to prevent stuck mouse button!
  auto run_mid_drag_abort = [](const std::string& aid,
                               std::function<void(SessionHandler&, MockBackend&)> trigger_fn,
                               const std::string& expected_reason) {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    backend.on_drag_step = [&](int call_num, DragStepKind step, double, double) {
      // Trigger after StartDown (1) + Move #1 (2) + Move #2 (3).
      if (call_num == 3 && step == DragStepKind::kMove) {
        trigger_fn(s, backend);
      }
    };
    auto r = s.handle_message_line(
        R"({"id":"d","op":"act","action_id":")" + aid +
        R"(","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":700,"y2":400}})");
    backend.on_drag_step = nullptr;

    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == expected_reason);
    // Must have StartDown + 2 Moves + guaranteed ReleaseUp (4 calls total, NOT all 6 moves).
    CHECK(backend.recorded_drag_steps.size() == 4);
    CHECK(backend.recorded_drag_steps[0].step == DragStepKind::kStartDown);
    CHECK(backend.recorded_drag_steps[1].step == DragStepKind::kMove);
    CHECK(backend.recorded_drag_steps[2].step == DragStepKind::kMove);
    CHECK(backend.recorded_drag_steps[3].step == DragStepKind::kReleaseUp);
  };

  run_mid_drag_abort(
      "drag-cancel",
      [](SessionHandler& s, MockBackend&) {
        auto parsed = json_parse(R"({"id":"c","op":"cancel_act","action_id":"drag-cancel"})");
        CHECK(s.handle_cancel_act_parsed(*parsed).reply.get("ok")->as_bool() == true);
      },
      "cancelled");
  run_mid_drag_abort(
      "drag-takeover",
      [](SessionHandler& s, MockBackend&) { s.handle_local_user_input(false, true); },
      "user_takeover");
  run_mid_drag_abort(
      "drag-stop",
      [](SessionHandler& s, MockBackend&) { s.request_stop(); },
      "lease_lost");
  run_mid_drag_abort(
      "drag-lock",
      [](SessionHandler&, MockBackend& b) { b.screen_locked.store(true); },
      "screen_locked");

  // Mid-drag move failure MUST also guarantee kReleaseUp.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    int calls = 0;
    bool released = false;
    backend.drag_step_override = [&](DragStepKind step, double, double) -> InputResult {
      ++calls;
      if (step == DragStepKind::kMove && calls == 3) {
        return {false, false, 0, 0, "permission_denied"};
      }
      if (step == DragStepKind::kReleaseUp) {
        released = true;
      }
      return {true, false, 1, 0, ""};
    };
    auto r = s.handle_message_line(
        R"({"id":"df","op":"act","action_id":"drag-fail","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":400,"y2":300}})");
    CHECK(released);
    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == "permission_denied");
  }
  ++g_passed;
}

void test_extended_keys_and_wscan_encoding() {
  struct KeyExpectation {
    const char* name;
    uint16_t vk;
    uint16_t expected_scan;
    bool expected_extended;
  };
  const std::vector<KeyExpectation> cases = {
      // Extended keys (must have KEYEVENTF_EXTENDEDKEY on both keydown and keyup)
      {"left", kVkLeft, 0x4B, true},
      {"up", kVkUp, 0x48, true},
      {"right", kVkRight, 0x4D, true},
      {"down", kVkDown, 0x50, true},
      {"home", kVkHome, 0x47, true},
      {"end", kVkEnd, 0x4F, true},
      {"pageup", kVkPrior, 0x49, true},
      {"pagedown", kVkNext, 0x51, true},
      {"insert", kVkInsert, 0x52, true},
      {"delete", kVkDelete, 0x53, true},
      {"printscreen", kVkSnapshot, 0x37, true},
      {"ralt", kVkRMenu, 0x38, true},
      {"rctrl", kVkRControl, 0x1D, true},
      {"lwin", kVkLWin, 0x5B, true},
      {"rwin", kVkRWin, 0x5C, true},
      {"apps", kVkApps, 0x5D, true},
      {"numlock", kVkNumLock, 0x45, true},
      {"numpadenter", kVkReturn, 0x1C, true},
      {"numpaddivide", kVkDivide, 0x35, true},
      // Non-extended keys (must NOT set KEYEVENTF_EXTENDEDKEY, must still set wScan and dwExtraInfo)
      {"enter", kVkReturn, 0x1C, false},
      {"return", kVkReturn, 0x1C, false},
      {"tab", kVkTab, 0x0F, false},
      {"space", kVkSpace, 0x39, false},
      {"lctrl", kVkLControl, 0x1D, false},
      {"lalt", kVkLMenu, 0x38, false},
      {"lshift", kVkLShift, 0x2A, false},
      {"rshift", kVkRShift, 0x36, false},
      {"f1", kVkF1, 0x3B, false},
      {"a", 'A', 0x1E, false},
  };

  for (const auto& tc : cases) {
    std::vector<PlannedInputOp> ops;
    CHECK(plan_key_combo(tc.name, nullptr, ops));
    CHECK(ops.size() == 2);
    CHECK(ops[0].kind == PlannedInputKind::kKeyDown && ops[0].vk == tc.vk && ops[0].extended == tc.expected_extended);
    CHECK(ops[1].kind == PlannedInputKind::kKeyUp && ops[1].vk == tc.vk && ops[1].extended == tc.expected_extended);

    auto encoded = encode_planned_ops_win32(ops, mock_scan_code_for_vk);
    CHECK(encoded.size() == 2);

    const uint32_t expected_down_flags = tc.expected_extended ? kWinKeyEventfExtendedKey : 0U;
    const uint32_t expected_up_flags = kWinKeyEventfKeyUp | (tc.expected_extended ? kWinKeyEventfExtendedKey : 0U);

    CHECK(encoded[0].type == kWinInputKeyboard);
    CHECK(encoded[0].vk == tc.vk);
    CHECK(encoded[0].scan == tc.expected_scan);
    CHECK(encoded[0].flags == expected_down_flags);
    CHECK(encoded[0].extra_info == static_cast<uint64_t>(win::kSyntheticInputTag32));

    CHECK(encoded[1].type == kWinInputKeyboard);
    CHECK(encoded[1].vk == tc.vk);
    CHECK(encoded[1].scan == tc.expected_scan);
    CHECK(encoded[1].flags == expected_up_flags);
    CHECK(encoded[1].extra_info == static_cast<uint64_t>(win::kSyntheticInputTag32));
  }

  // Short-write cleanup of extended combo (rctrl+numpadenter) preserves KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP.
  {
    std::vector<PlannedInputOp> ops;
    CHECK(plan_key_combo("rctrl+numpadenter", nullptr, ops));
    CHECK(ops.size() == 4);
    auto cleanup = build_short_write_cleanup(ops, 2);
    CHECK(cleanup.size() == 2);
    CHECK(cleanup[0].kind == PlannedInputKind::kKeyUp && cleanup[0].vk == kVkReturn && cleanup[0].extended);
    CHECK(cleanup[1].kind == PlannedInputKind::kKeyUp && cleanup[1].vk == kVkRControl && cleanup[1].extended);

    auto encoded = encode_planned_ops_win32(cleanup, mock_scan_code_for_vk);
    CHECK(encoded.size() == 2);
    CHECK(encoded[0].flags == (kWinKeyEventfExtendedKey | kWinKeyEventfKeyUp));
    CHECK(encoded[0].scan == 0x1C);
    CHECK(encoded[1].flags == (kWinKeyEventfExtendedKey | kWinKeyEventfKeyUp));
    CHECK(encoded[1].scan == 0x1D);
  }
  ++g_passed;
}

void test_r2_drag_release_retry_and_sustained_failure() {
  // Verify allocation-free LEFTUP encoder always carries 0x53594E54 synthetic tag.
  {
    auto abs_up = encode_left_up_win32(1000, 2000, true);
    CHECK(abs_up.type == kWinInputMouse);
    CHECK(abs_up.flags == (kWinMouseEventfLeftUp | kWinMouseEventfAbsolute | kWinMouseEventfVirtualDesk));
    CHECK(abs_up.extra_info == static_cast<uint64_t>(win::kSyntheticInputTag32));

    auto fallback_up = encode_left_up_win32(0, 0, false);
    CHECK(fallback_up.type == kWinInputMouse);
    CHECK(fallback_up.flags == kWinMouseEventfLeftUp);
    CHECK(fallback_up.extra_info == static_cast<uint64_t>(win::kSyntheticInputTag32));
  }

  // 1) Normal drag end: first LEFTUP fails, second retry succeeds -> posted, cleanup_unreleased == 0.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    int release_attempts = 0;
    backend.drag_step_override = [&](DragStepKind step, double, double) -> InputResult {
      if (step == DragStepKind::kReleaseUp) {
        ++release_attempts;
        if (release_attempts == 1) return {false, false, 0, 1, "permission_denied"};
        return {true, false, 1, 0, ""};
      }
      return {true, false, (step == DragStepKind::kStartDown) ? size_t{2} : size_t{1}, 0, ""};
    };
    auto r = s.handle_message_line(
        R"({"id":"dr1","op":"act","action_id":"drag-retry-ok","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":400,"y2":300}})");
    CHECK(release_attempts == 2);
    CHECK(r.reply.get("outcome")->as_string() == "posted");
    CHECK(r.reply.get("cleanup_unreleased") == nullptr);
    CHECK(s.last_cleanup_unreleased() == 0);
  }

  // 2) Normal drag end: sustained LEFTUP failure -> MUST NOT return posted; returns unknown + cleanup_unreleased=1.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    int release_attempts = 0;
    backend.drag_step_override = [&](DragStepKind step, double, double) -> InputResult {
      if (step == DragStepKind::kReleaseUp) {
        ++release_attempts;
        return {false, false, 0, 1, "permission_denied"};
      }
      return {true, false, (step == DragStepKind::kStartDown) ? size_t{2} : size_t{1}, 0, ""};
    };
    auto r = s.handle_message_line(
        R"({"id":"dr2","op":"act","action_id":"drag-rel-fail","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":400,"y2":300}})");
    CHECK(release_attempts == kMaxDragReleaseAttempts);
    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == "permission_denied");
    CHECK(r.reply.get("cleanup_unreleased") != nullptr);
    CHECK(r.reply.get("cleanup_unreleased")->as_strict_int() == 1);
    CHECK(s.last_cleanup_unreleased() == 1);
  }

  // 3) Mid-drag cancel: first LEFTUP fails, second retry succeeds -> unknown/cancelled, cleanup_unreleased == 0.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    int move_calls = 0;
    int release_attempts = 0;
    backend.drag_step_override = [&](DragStepKind step, double, double) -> InputResult {
      if (step == DragStepKind::kMove) {
        ++move_calls;
        if (move_calls == 2) {
          auto parsed = json_parse(R"({"id":"c","op":"cancel_act","action_id":"drag-cancel-retry"})");
          CHECK(s.handle_cancel_act_parsed(*parsed).reply.get("ok")->as_bool() == true);
        }
        return {true, false, 1, 0, ""};
      }
      if (step == DragStepKind::kReleaseUp) {
        ++release_attempts;
        if (release_attempts == 1) return {false, false, 0, 1, "permission_denied"};
        return {true, false, 1, 0, ""};
      }
      return {true, false, 2, 0, ""};
    };
    auto r = s.handle_message_line(
        R"({"id":"dr3","op":"act","action_id":"drag-cancel-retry","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":500,"y2":300}})");
    CHECK(move_calls == 2);
    CHECK(release_attempts == 2);
    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == "cancelled");
    CHECK(r.reply.get("cleanup_unreleased") == nullptr);
    CHECK(s.last_cleanup_unreleased() == 0);
  }

  // 4) Mid-drag cancel: sustained LEFTUP failure -> unknown/cancelled + cleanup_unreleased=1.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    int move_calls = 0;
    int release_attempts = 0;
    backend.drag_step_override = [&](DragStepKind step, double, double) -> InputResult {
      if (step == DragStepKind::kMove) {
        ++move_calls;
        if (move_calls == 2) {
          auto parsed = json_parse(R"({"id":"c","op":"cancel_act","action_id":"drag-cancel-stuck"})");
          CHECK(s.handle_cancel_act_parsed(*parsed).reply.get("ok")->as_bool() == true);
        }
        return {true, false, 1, 0, ""};
      }
      if (step == DragStepKind::kReleaseUp) {
        ++release_attempts;
        return {false, false, 0, 1, "permission_denied"};
      }
      return {true, false, 2, 0, ""};
    };
    auto r = s.handle_message_line(
        R"({"id":"dr4","op":"act","action_id":"drag-cancel-stuck","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":500,"y2":300}})");
    CHECK(move_calls == 2);
    CHECK(release_attempts == kMaxDragReleaseAttempts);
    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == "cancelled");
    CHECK(r.reply.get("cleanup_unreleased") != nullptr);
    CHECK(r.reply.get("cleanup_unreleased")->as_strict_int() == 1);
    CHECK(s.last_cleanup_unreleased() == 1);
  }
  ++g_passed;
}

void test_r2_hit_window_focus_binding_and_occlusion() {
  // 1) Full-screen pointed type clicking another visible normal window B -> activates B & types + submits.
  //    Also verifies out-of-crop coordinate (x=800 when crop_rect is [0,640)x[0,720)) is rejected with 0 inputs!
  {
    LeaseManager leases;
    MockBackend backend;
    WindowIdentity win_a{7, 4242, Rect{0.0, 0.0, 640.0, 720.0}, false, false};
    WindowIdentity win_b{20, 5555, Rect{640.0, 0.0, 640.0, 720.0}, false, false};
    backend.active_window_bounds = win_a.bounds_pt;
    backend.extra_visible_windows = {win_a, win_b};
    backend.window_at_point_override = [&](double x, double) -> std::optional<WindowIdentity> {
      if (x >= 640.0) return win_b;
      return win_a;
    };
    backend.click_override = [&](double x, double y, MouseButton btn, int clicks) -> InputResult {
      backend.click_count.fetch_add(1);
      backend.last_x = x;
      backend.last_y = y;
      backend.last_button = btn;
      backend.last_clicks = clicks;
      // Clicking normal window B activates B and bumps geom_gen.
      backend.active_window_id.store(20);
      backend.active_window_pid.store(5555);
      backend.geom_gen.store(2);
      return {true, false, 3, 0, ""};
    };

    // 1a) Active-window crop [0, 640) x [0, 720): x=800 is outside screenshot crop -> rejected/stale_target, 0 inputs.
    backend.mock_crop_rect = Rect{0.0, 0.0, 640.0, 720.0};
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f0","op":"frame_req","crop":"active_window"})").reply.get("frame_seq")->as_strict_int() == 1);
    auto r_out_crop = s.handle_message_line(
        R"({"id":"tb0","op":"act","action_id":"type-out-crop","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","x":800,"y":200,"text":"nope","submit":true}})");
    CHECK(r_out_crop.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_out_crop.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 0 && backend.type_chunk_count.load() == 0 && backend.key_count.load() == 0);

    // 1b) Full-screen display crop [0, 1280) x [0, 720): x=800 is inside crop and hits observed B -> activates B & types.
    backend.mock_crop_rect = Rect{0.0, 0.0, 1280.0, 720.0};
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req","crop":"display"})").reply.get("frame_seq")->as_strict_int() == 2);

    auto r = s.handle_message_line(
        R"({"id":"tb","op":"act","action_id":"type-win-b","expected_frame_seq":2,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","x":800,"y":200,"text":"hello B","submit":true}})");
    CHECK(r.reply.get("outcome")->as_string() == "posted");
    CHECK(r.reply.get("cursor_pt")->get("x")->as_finite_double() == 800.0);
    CHECK(backend.click_count.load() == 1);
    CHECK(backend.type_chunk_count.load() == 1);
    CHECK(backend.key_count.load() == 1 && backend.last_key == "return");
  }

  // 2) Pointed type clicking a WS_EX_NOACTIVATE floating window -> foreground stays on A -> abort unknown/stale_target, 0 text/submit.
  {
    LeaseManager leases;
    MockBackend backend;
    WindowIdentity win_a{7, 4242, Rect{0.0, 0.0, 640.0, 720.0}, false, false};
    WindowIdentity float_b{30, 6666, Rect{640.0, 0.0, 400.0, 400.0}, true, false};
    backend.mock_crop_rect = Rect{0.0, 0.0, 1280.0, 720.0};
    backend.active_window_bounds = win_a.bounds_pt;
    backend.extra_visible_windows = {float_b, win_a};
    backend.window_at_point_override = [&](double, double) -> std::optional<WindowIdentity> {
      return float_b;
    };

    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req","crop":"display"})").reply.get("frame_seq")->as_strict_int() == 1);

    auto r = s.handle_message_line(
        R"({"id":"tf","op":"act","action_id":"type-noact","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","x":700,"y":100,"text":"secret","submit":true}})");
    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 1);
    CHECK(backend.type_chunk_count.load() == 0);
    CHECK(backend.key_count.load() == 0);
  }

  // 3) Real-time occlusion & UIPI block at scroll/drag start reject BEFORE any input.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    // Unobserved popup window occluding point (200, 200).
    backend.window_at_point_override = [](double, double) -> std::optional<WindowIdentity> {
      return WindowIdentity{999, 8888, Rect{100.0, 100.0, 300.0, 300.0}, false, false};
    };
    auto sc_occ = s.handle_message_line(
        R"({"id":"o1","op":"act","action_id":"sc-occ","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"scroll","x":200,"y":200,"dx":0,"dy":100}})");
    CHECK(sc_occ.reply.get("outcome")->as_string() == "rejected");
    CHECK(sc_occ.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.scroll_count.load() == 0);

    auto dg_occ = s.handle_message_line(
        R"({"id":"o2","op":"act","action_id":"dg-occ","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":200,"y":200,"x2":400,"y2":300}})");
    CHECK(dg_occ.reply.get("outcome")->as_string() == "rejected");
    CHECK(dg_occ.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.drag_step_count.load() == 0);

    // UIPI-blocked elevated window covering point (200, 200).
    backend.window_at_point_override = [](double, double) -> std::optional<WindowIdentity> {
      return WindowIdentity{777, 1111, Rect{100.0, 100.0, 300.0, 300.0}, false, true};
    };
    auto sc_uipi = s.handle_message_line(
        R"({"id":"o3","op":"act","action_id":"sc-uipi-hit","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"scroll","x":200,"y":200,"dx":0,"dy":100}})");
    CHECK(sc_uipi.reply.get("outcome")->as_string() == "rejected");
    CHECK(sc_uipi.reply.get("reason")->as_string() == "permission_denied");
    CHECK(backend.scroll_count.load() == 0);

    auto dg_uipi = s.handle_message_line(
        R"({"id":"o4","op":"act","action_id":"dg-uipi-hit","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":200,"y":200,"x2":400,"y2":300}})");
    CHECK(dg_uipi.reply.get("outcome")->as_string() == "rejected");
    CHECK(dg_uipi.reply.get("reason")->as_string() == "permission_denied");
    CHECK(backend.drag_step_count.load() == 0);
  }
  ++g_passed;
}

void test_r2_post_screen_lock_hwnd_switch_and_mid_drag_window_loss() {
  // 1) Foreground HWND switches inside blocking is_screen_locked() AFTER last type chunk, right BEFORE submit Return.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    // 1 chunk ("hello") + submit=true. Switch foreground HWND inside is_screen_locked() once chunk 1 has been sent!
    backend.on_screen_locked_query = [&]() {
      if (s.is_in_action_dispatch() && backend.type_chunk_count.load() == 1) {
        backend.active_window_id.store(99);
        backend.active_window_pid.store(9999);
      }
    };
    auto r = s.handle_message_line(
        R"({"id":"ts1","op":"act","action_id":"type-lock-submit","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","text":"hello","submit":true}})");
    backend.on_screen_locked_query = nullptr;
    CHECK(backend.type_chunk_count.load() == 1);
    CHECK(backend.key_count.load() == 0);  // Return MUST NOT be sent after foreground switch!
    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == "stale_target");
  }

  // 2) Foreground HWND switches inside blocking is_screen_locked() BEFORE chunk 0 -> rejected/stale_target, 0 chunks.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    backend.on_screen_locked_query = [&]() {
      if (s.is_in_action_dispatch()) {
        backend.active_window_id.store(99);
      }
    };
    auto r = s.handle_message_line(
        R"({"id":"ts0","op":"act","action_id":"type-lock-ch0","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","text":"hello"}})");
    backend.on_screen_locked_query = nullptr;
    CHECK(backend.type_chunk_count.load() == 0);
    CHECK(r.reply.get("outcome")->as_string() == "rejected");
    CHECK(r.reply.get("reason")->as_string() == "stale_target");
  }

  // 3) Mid-drag target window lost after Move #2 -> zero further moves, shared LEFTUP released, returns unknown/stale_target.
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    backend.on_drag_step = [&](int call_num, DragStepKind step, double, double) {
      if (call_num == 3 && step == DragStepKind::kMove) {
        backend.window_missing.store(true);
      }
    };
    auto r = s.handle_message_line(
        R"({"id":"dl1","op":"act","action_id":"drag-win-lost","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":600,"y2":300}})");
    backend.on_drag_step = nullptr;
    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.recorded_drag_steps.size() == 4);  // StartDown + Move#1 + Move#2 + ReleaseUp
    CHECK(backend.recorded_drag_steps.back().step == DragStepKind::kReleaseUp);
  }

  // 4) Normal window-move drag where geom_gen changes mid-drag while window stays alive & foreground -> still succeeds!
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    backend.on_drag_step = [&](int call_num, DragStepKind step, double, double) {
      if (call_num == 2 && step == DragStepKind::kMove) {
        backend.geom_gen.store(2);
      }
    };
    auto r = s.handle_message_line(
        R"({"id":"dl2","op":"act","action_id":"drag-self-move","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":400,"y2":300}})");
    backend.on_drag_step = nullptr;
    CHECK(r.reply.get("outcome")->as_string() == "posted");
    CHECK(backend.recorded_drag_steps.size() == static_cast<size_t>(kDragInterpolationSteps + 2));
  }
  ++g_passed;
}

void test_r2_half_open_bounds_multi_monitor_gap_and_type_params() {
  // 1) Half-open boundary, x2=1921, and multi-monitor dead-space gap -> 0 inputs sent across all pointer actions.
  {
    LeaseManager leases;
    MockBackend backend;
    // Left monitor: [-1920, 0) x [0, 720); Right monitor: [0, 1920) x [0, 1080).
    // Point (-100, 900) is inside virtual bbox [-1920, 1920) x [0, 1080) but in the dead-space gap!
    backend.mock_displays = {Rect{-1920.0, 0.0, 1920.0, 720.0}, Rect{0.0, 0.0, 1920.0, 1080.0}};
    WindowIdentity huge_win{7, 4242, Rect{-1920.0, 0.0, 3840.0, 1080.0}, false, false};
    backend.extra_visible_windows = {huge_win};

    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    // Drag with x2=1921 -> MUST fail before kStartDown (0 drag steps!).
    auto d_x2 = s.handle_message_line(
        R"({"id":"b1","op":"act","action_id":"b-x2","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":1921,"y2":300}})");
    CHECK(d_x2.reply.get("outcome")->as_string() == "rejected");
    CHECK(d_x2.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.drag_step_count.load() == 0);

    // Right/bottom half-open edge (1920, 1080) -> 0 inputs on click, scroll, drag, type.
    auto c_edge = s.handle_message_line(
        R"({"id":"b2","op":"act","action_id":"b-edge-c","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":1920,"y":1080}})");
    CHECK(c_edge.reply.get("outcome")->as_string() == "rejected");
    CHECK(c_edge.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 0);

    auto sc_edge = s.handle_message_line(
        R"({"id":"b3","op":"act","action_id":"b-edge-s","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"scroll","x":1920,"y":500,"dx":0,"dy":100}})");
    CHECK(sc_edge.reply.get("outcome")->as_string() == "rejected");
    CHECK(backend.scroll_count.load() == 0);

    // Multi-monitor dead-space gap (-100, 900) -> 0 inputs on click, scroll, drag, pointed type.
    auto c_gap = s.handle_message_line(
        R"({"id":"b4","op":"act","action_id":"b-gap-c","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":-100,"y":900}})");
    CHECK(c_gap.reply.get("outcome")->as_string() == "rejected");
    CHECK(c_gap.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 0);

    auto d_gap = s.handle_message_line(
        R"({"id":"b5","op":"act","action_id":"b-gap-d","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":-100,"y2":900}})");
    CHECK(d_gap.reply.get("outcome")->as_string() == "rejected");
    CHECK(backend.drag_step_count.load() == 0);

    auto t_gap = s.handle_message_line(
        R"({"id":"b6","op":"act","action_id":"b-gap-t","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","x":-100,"y":900,"text":"hi"}})");
    CHECK(t_gap.reply.get("outcome")->as_string() == "rejected");
    CHECK(backend.click_count.load() == 0 && backend.type_chunk_count.load() == 0);
  }

  // 2) P2-1: type explicit null fields & whitespace-only rejection, while preserving leading/trailing whitespace on non-blank text.
  {
    std::vector<std::vector<PlannedInputOp>> chunks;
    CHECK(!plan_type_text_chunks("   ", 16, chunks));
    CHECK(!plan_type_text_chunks("\n", 16, chunks));
    CHECK(!plan_type_text_chunks("\r\n\t ", 16, chunks));
    CHECK(!plan_type_text_chunks("\xE3\x80\x80", 16, chunks));  // U+3000 ideographic space
    // Leading & trailing whitespace on non-blank text MUST be preserved verbatim.
    CHECK(plan_type_text_chunks("  hi  ", 16, chunks));
    CHECK(chunks.size() == 1 && chunks[0].size() == 12);
    CHECK(chunks[0][0].unicode_unit == ' ' && chunks[0][2].unicode_unit == ' ' &&
          chunks[0][4].unicode_unit == 'h' && chunks[0][6].unicode_unit == 'i' &&
          chunks[0][8].unicode_unit == ' ' && chunks[0][10].unicode_unit == ' ');

    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    const std::vector<std::string> bad_type_actions = {
        R"({"type":"type","text":"   "})",
        R"({"type":"type","text":"\n"})",
        R"({"type":"type","text":"hi","x":null,"y":null})",
        R"({"type":"type","text":"hi","x":100,"y":null})",
        R"({"type":"type","text":"hi","submit":null})",
    };
    for (size_t i = 0; i < bad_type_actions.size(); ++i) {
      auto r = s.handle_message_line(
          R"({"id":"p2","op":"act","action_id":"p2-)" + std::to_string(i) +
          R"(","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":)" +
          bad_type_actions[i] + "}");
      CHECK(r.reply.get("outcome")->as_string() == "rejected");
      CHECK(r.reply.get("reason")->as_string() == "unsupported_action");
    }
    CHECK(backend.click_count.load() == 0 && backend.type_chunk_count.load() == 0);
  }
  ++g_passed;
}

void test_r3_zorder_window_c_move_in_cross_window_drag_gap_and_key_uipi() {
  // 1) P1-2: In observed frame, B is at p=(800, 200) and C is in the snapshot elsewhere [100, 400).
  //    Before execution, C moves over p=(800, 200). Live window_at_point returns C -> MUST reject with 0 inputs!
  {
    LeaseManager leases;
    MockBackend backend;
    WindowIdentity win_a{7, 4242, Rect{0.0, 0.0, 400.0, 720.0}, false, false};
    WindowIdentity win_c{30, 6666, Rect{100.0, 100.0, 300.0, 300.0}, false, false};
    WindowIdentity win_b{20, 5555, Rect{640.0, 0.0, 640.0, 720.0}, false, false};
    backend.mock_crop_rect = Rect{0.0, 0.0, 1280.0, 720.0};
    backend.active_window_bounds = win_a.bounds_pt;
    // Top-down Z-order snapshot: C is elsewhere, B covers (800, 200).
    backend.extra_visible_windows = {win_a, win_c, win_b};

    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req","crop":"display"})").reply.get("frame_seq")->as_strict_int() == 1);

    // Now C moves over (800, 200), covering B!
    WindowIdentity win_c_moved{30, 6666, Rect{640.0, 0.0, 640.0, 720.0}, false, false};
    backend.window_at_point_override = [&](double, double) -> std::optional<WindowIdentity> {
      return win_c_moved;
    };

    auto r_type = s.handle_message_line(
        R"({"id":"z1","op":"act","action_id":"z-c-cover-type","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","x":800,"y":200,"text":"secret","submit":true}})");
    CHECK(r_type.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_type.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 0 && backend.type_chunk_count.load() == 0 && backend.key_count.load() == 0);

    auto r_click = s.handle_message_line(
        R"({"id":"z2","op":"act","action_id":"z-c-cover-click","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":800,"y":200}})");
    CHECK(r_click.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_click.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 0);
  }

  // 2) P1-3: Cross-window drag activates B (while B stays alive via is_window_alive_override),
  //    then foreground switches back to A -> MUST release immediately and return unknown/stale_target!
  auto run_cross_win_drag_focus_back_to_a = [](const std::string& aid, int switch_on_move_step) {
    LeaseManager leases;
    MockBackend backend;
    WindowIdentity win_a{7, 4242, Rect{0.0, 0.0, 640.0, 720.0}, false, false};
    WindowIdentity win_b{20, 5555, Rect{640.0, 0.0, 640.0, 720.0}, false, false};
    backend.mock_crop_rect = Rect{0.0, 0.0, 1280.0, 720.0};
    backend.active_window_bounds = win_a.bounds_pt;
    backend.extra_visible_windows = {win_a, win_b};
    backend.window_at_point_override = [&](double x, double) -> std::optional<WindowIdentity> {
      return (x >= 640.0) ? win_b : win_a;
    };
    // B remains alive throughout even after foreground switches back to A.
    backend.is_window_alive_override = [](int64_t wid, int64_t pid) {
      return (wid == 20 && pid == 5555) || (wid == 7 && pid == 4242);
    };

    int move_count = 0;
    backend.on_drag_step = [&](int, DragStepKind step, double, double) {
      if (step == DragStepKind::kStartDown) {
        // Pressing left button on B activates B!
        backend.active_window_id.store(20);
        backend.active_window_pid.store(5555);
      } else if (step == DragStepKind::kMove) {
        ++move_count;
        if (move_count == switch_on_move_step) {
          // Switch foreground back to old A while B is still alive.
          backend.active_window_id.store(7);
          backend.active_window_pid.store(4242);
        }
      }
    };

    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req","crop":"display"})").reply.get("frame_seq")->as_strict_int() == 1);

    auto r = s.handle_message_line(
        R"({"id":"xd","op":"act","action_id":")" + aid +
        R"(","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":700,"y":100,"x2":1100,"y2":400}})");
    backend.on_drag_step = nullptr;

    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == "stale_target");
    CHECK(move_count == switch_on_move_step);
    CHECK(backend.recorded_drag_steps.back().step == DragStepKind::kReleaseUp);
  };
  // Case A: foreground switches back to A after Move #2 (stops before Move #3).
  run_cross_win_drag_focus_back_to_a("xdrag-back-m2", 2);
  // Case B: foreground switches back to A after Move #6, right before final release (must still release & return unknown).
  run_cross_win_drag_focus_back_to_a("xdrag-back-final", kDragInterpolationSteps);

  // 3) P1-4: Drag whose start (-600, 600) and end (300, 960) are valid on 720-high left + 1080-high right monitors,
  //    but step #2 (-300, 720) lands outside left monitor's half-open bottom edge -> MUST reject with 0 OS inputs!
  {
    LeaseManager leases;
    MockBackend backend;
    backend.mock_displays = {Rect{-1920.0, 0.0, 1920.0, 720.0}, Rect{0.0, 0.0, 1920.0, 1080.0}};
    backend.mock_crop_rect = Rect{-1920.0, 0.0, 3840.0, 1080.0};
    backend.active_window_bounds = Rect{-1920.0, 0.0, 3840.0, 1080.0};

    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req","crop":"display"})").reply.get("frame_seq")->as_strict_int() == 1);

    auto r_mid_gap = s.handle_message_line(
        R"({"id":"dg-mid","op":"act","action_id":"drag-mid-gap","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":-600,"y":600,"x2":300,"y2":960}})");
    CHECK(r_mid_gap.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_mid_gap.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.drag_step_count.load() == 0);

    // P1-4: Empty display_rects (EnumDisplayMonitors failure) MUST fail closed with 0 OS inputs!
    backend.mock_displays.clear();
    auto r_no_disp_click = s.handle_message_line(
        R"({"id":"nd1","op":"act","action_id":"no-disp-click","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":100,"y":100}})");
    CHECK(r_no_disp_click.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_no_disp_click.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 0);

    auto r_no_disp_drag = s.handle_message_line(
        R"({"id":"nd2","op":"act","action_id":"no-disp-drag","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"drag","x":100,"y":100,"x2":200,"y2":200}})");
    CHECK(r_no_disp_drag.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_no_disp_drag.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.drag_step_count.load() == 0);
  }

  // 4) P2: Repeated key re-checks UIPI on every iteration (with HWND/PID unchanged).
  {
    LeaseManager leases;
    MockBackend backend;
    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req"})").reply.get("frame_seq")->as_strict_int() == 1);

    backend.on_key_step = [&](int step) {
      if (step == 1) {
        backend.uipi_blocked.store(true);
      }
    };
    auto r = s.handle_message_line(
        R"({"id":"ku","op":"act","action_id":"key-uipi-mid","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"key","key":"tab","repeat":3}})");
    backend.on_key_step = nullptr;
    CHECK(backend.key_count.load() == 1);
    CHECK(r.reply.get("outcome")->as_string() == "unknown");
    CHECK(r.reply.get("reason")->as_string() == "permission_denied");
  }
  ++g_passed;
}

void test_r4_bounds_drift_zorder_overlap_and_capture_crop_consistency() {
  // (a) Target window B keeps same (hwnd, pid) but translates (640,0) -> (640,100):
  //     1) translated BEFORE first hit-test; 2) translated BETWEEN first & second hit-test (during is_screen_locked).
  //     Click, pointed type+submit, scroll, and pre-press drag MUST emit 0 OS inputs and return rejected/stale_target.
  {
    LeaseManager leases;
    MockBackend backend;
    WindowIdentity win_a{7, 4242, Rect{0.0, 0.0, 640.0, 720.0}, false, false};
    WindowIdentity win_b_obs{20, 5555, Rect{640.0, 0.0, 640.0, 720.0}, false, false};
    WindowIdentity win_b_shifted{20, 5555, Rect{640.0, 100.0, 640.0, 720.0}, false, false};
    backend.mock_crop_rect = Rect{0.0, 0.0, 1280.0, 720.0};
    backend.active_window_bounds = win_a.bounds_pt;
    backend.extra_visible_windows = {win_a, win_b_obs};

    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req","crop":"display"})").reply.get("frame_seq")->as_strict_int() == 1);

    // Case 1: B translated BEFORE first hit-test.
    backend.window_at_point_override = [&](double, double) -> std::optional<WindowIdentity> {
      return win_b_shifted;
    };
    auto r1_click = s.handle_message_line(
        R"({"id":"bd1","op":"act","action_id":"bd-pre-click","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":800,"y":200}})");
    CHECK(r1_click.reply.get("outcome")->as_string() == "rejected");
    CHECK(r1_click.reply.get("reason")->as_string() == "stale_target");

    auto r1_type = s.handle_message_line(
        R"({"id":"bd2","op":"act","action_id":"bd-pre-type","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"type","x":800,"y":200,"text":"hello","submit":true}})");
    CHECK(r1_type.reply.get("outcome")->as_string() == "rejected");
    CHECK(r1_type.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 0 && backend.type_chunk_count.load() == 0 && backend.key_count.load() == 0);

    // Case 2: B matches on first hit-test, then translates inside blocking is_screen_locked() before second hit-test.
    auto run_shift_during_lock = [&](const std::string& aid, const std::string& action_json) {
      bool shifted = false;
      backend.window_at_point_override = [&](double, double) -> std::optional<WindowIdentity> {
        return shifted ? win_b_shifted : win_b_obs;
      };
      backend.on_screen_locked_query = [&]() {
        if (s.is_in_action_dispatch()) shifted = true;
      };
      auto r = s.handle_message_line(
          R"({"id":"bdl","op":"act","action_id":")" + aid +
          R"(","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":)" + action_json + "}");
      backend.on_screen_locked_query = nullptr;
      CHECK(r.reply.get("outcome")->as_string() == "rejected");
      CHECK(r.reply.get("reason")->as_string() == "stale_target");
    };
    run_shift_during_lock("bd-mid-click", R"({"type":"click","x":800,"y":200})");
    run_shift_during_lock("bd-mid-type", R"({"type":"type","x":800,"y":200,"text":"hello","submit":true})");
    run_shift_during_lock("bd-mid-scroll", R"({"type":"scroll","x":800,"y":200,"dx":0,"dy":100})");
    run_shift_during_lock("bd-mid-drag", R"({"type":"drag","x":800,"y":200,"x2":900,"y2":300})");
    CHECK(backend.click_count.load() == 0 && backend.type_chunk_count.load() == 0 &&
          backend.key_count.load() == 0 && backend.scroll_count.load() == 0 && backend.drag_step_count.load() == 0);
  }

  // (b) Two overlapping windows in observed frame covering the same point p=(800, 200):
  //     C (top Z-order) and B (lower Z-order). Must lock strictly to top window C!
  {
    LeaseManager leases;
    MockBackend backend;
    WindowIdentity win_a{7, 4242, Rect{0.0, 0.0, 640.0, 720.0}, false, false};
    WindowIdentity win_c_top{30, 6666, Rect{640.0, 0.0, 640.0, 720.0}, false, false};
    WindowIdentity win_b_under{20, 5555, Rect{640.0, 0.0, 640.0, 720.0}, false, false};
    backend.mock_crop_rect = Rect{0.0, 0.0, 1280.0, 720.0};
    backend.active_window_bounds = win_a.bounds_pt;
    backend.extra_visible_windows = {win_a, win_c_top, win_b_under};

    SessionHandler s(leases, backend, "tok");
    CHECK(!s.handle_handshake_line(make_handshake("tok", "s1")).should_close);
    CHECK(s.handle_message_line(R"({"id":"f1","op":"frame_req","crop":"display"})").reply.get("frame_seq")->as_strict_int() == 1);

    // Live hit returns underlying B -> rejected/stale_target (0 inputs) because observed top Z-order window is C.
    backend.window_at_point_override = [&](double, double) -> std::optional<WindowIdentity> {
      return win_b_under;
    };
    auto r_under = s.handle_message_line(
        R"({"id":"zo1","op":"act","action_id":"zo-under-b","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":800,"y":200}})");
    CHECK(r_under.reply.get("outcome")->as_string() == "rejected");
    CHECK(r_under.reply.get("reason")->as_string() == "stale_target");
    CHECK(backend.click_count.load() == 0);

    // Live hit returns top window C with matching bounds -> succeeds!
    backend.window_at_point_override = [&](double, double) -> std::optional<WindowIdentity> {
      return win_c_top;
    };
    auto r_top = s.handle_message_line(
        R"({"id":"zo2","op":"act","action_id":"zo-top-c","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":{"type":"click","x":800,"y":200}})");
    CHECK(r_top.reply.get("outcome")->as_string() == "posted");
    CHECK(backend.click_count.load() == 1);
  }

  // (c) Capture crop visible-window consistency helper (visible_windows_match_in_crop):
  {
    const Rect crop{0.0, 0.0, 1280.0, 720.0};
    WindowIdentity w1{1, 100, Rect{100.0, 100.0, 400.0, 300.0}, false, false};
    WindowIdentity w2{2, 200, Rect{600.0, 100.0, 400.0, 300.0}, false, false};
    WindowIdentity outside{9, 900, Rect{1500.0, 0.0, 300.0, 300.0}, false, false};
    WindowIdentity outside_moved{9, 900, Rect{1600.0, 50.0, 300.0, 300.0}, false, false};
    WindowIdentity popup_in_crop{3, 300, Rect{200.0, 200.0, 200.0, 150.0}, true, false};
    WindowIdentity w2_shifted{2, 200, Rect{600.0, 150.0, 400.0, 300.0}, false, false};

    // Unrelated window outside crop moving or appearing does NOT invalidate the frame.
    CHECK(visible_windows_match_in_crop({outside, w1, w2}, {w1, outside_moved, w2}, crop));
    // Non-activating popup appearing inside crop invalidates capture.
    CHECK(!visible_windows_match_in_crop({w1, w2}, {popup_in_crop, w1, w2}, crop));
    // Z-order swap of windows inside crop invalidates capture.
    CHECK(!visible_windows_match_in_crop({w1, w2}, {w2, w1}, crop));
    // Translation/resize of a window inside crop invalidates capture.
    CHECK(!visible_windows_match_in_crop({w1, w2}, {w1, w2_shifted}, crop));
  }
  ++g_passed;
}

}  // namespace

int main() {
  test_pipe_path_constant_time_and_json_depth();
  test_handshake_validation_hooks_and_ax_mode();
  test_single_lease_and_generation_isolation();
  test_frame_bounds_zoom_rect_and_atomic_observation();
  test_action_id_verbatim_and_idempotency_and_stale_pid();
  test_partial_input_outcomes_and_cancel_act();
  test_input_plan_short_write_and_key_combos();
  test_uipi_unsupported_stop_watchdog_and_takeover();
  test_v3_concurrency_toctou_priority_repeat_key_and_watchdog_lease();
  test_v4_screen_locked_final_gate_and_capture_abort();
  test_win_synthetic_input_tag_and_hook_filter();
  test_type_utf8_surrogates_newlines_bounds_and_abort();
  test_scroll_direction_conversion_and_bounds();
  test_drag_interpolation_and_abort_left_up_release();
  test_extended_keys_and_wscan_encoding();
  test_r2_drag_release_retry_and_sustained_failure();
  test_r2_hit_window_focus_binding_and_occlusion();
  test_r2_post_screen_lock_hwnd_switch_and_mid_drag_window_loss();
  test_r2_half_open_bounds_multi_monitor_gap_and_type_params();
  test_r3_zorder_window_c_move_in_cross_window_drag_gap_and_key_uipi();
  test_r4_bounds_drift_zorder_overlap_and_capture_crop_consistency();
  std::printf("qcc_protocol_test: %d/21 test groups passed\n", g_passed);
  return 0;
}
