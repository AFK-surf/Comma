#include "../src/qcc_input_plan.hpp"
#include "../src/qcc_protocol.hpp"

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
  MouseButton last_button = MouseButton::kLeft;
  int last_clicks = 0;
  double last_x = 0.0;
  double last_y = 0.0;
  std::string last_key;
  FrameRequest last_frame_req{};
  std::function<void(int)> on_key_step;
  std::function<void(int64_t)> on_sleep_step;
  std::function<void(uint64_t)> on_capture_step;
  std::function<void()> on_active_window_query;
  std::function<void()> on_screen_locked_query;
  std::function<InputResult(double, double, MouseButton, int)> click_override;
  bool freeze_frame_seq = false;
  uint64_t frozen_seq = 1;
  int64_t frozen_ts = 1000;

  bool are_hooks_ready() override { return hooks_ready.load(); }
  bool is_screen_locked() override {
    if (on_screen_locked_query) on_screen_locked_query();
    return screen_locked.load();
  }
  bool is_uipi_blocked(std::optional<int64_t>) override { return uipi_blocked.load(); }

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
    f.crop_origin_pt = Point{-1920.0, 0.0};
    f.crop_width_pt = 1280.0;
    f.crop_height_pt = 720.0;
    f.image_width = req.max_width;
    f.image_height = 720;
    f.active_window = current_active_window();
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
    w.bounds_pt = Rect{0.0, 0.0, 1280.0, 720.0};
    return w;
  }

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

    const std::vector<std::string> pr2_actions = {
        R"({"type":"batch","steps":[{"type":"click","x":1,"y":2}]})",
        R"({"type":"drag","x":1,"y":2,"x2":3,"y2":4})",
        R"({"type":"scroll","x":1,"y":2,"dx":0,"dy":-10})",
        R"({"type":"type","text":"hello"})",
        R"({"type":"open_app","name":"Notepad"})",
        R"({"type":"open_url","url":"https://example.com"})",
        R"({"type":"system","action":"mute"})",
        R"({"type":"point","x":1,"y":2})",
        R"({"type":"wait","until":"screen_changed"})",
    };
    for (size_t i = 0; i < pr2_actions.size(); ++i) {
      auto res = s.handle_message_line(
          R"({"id":"pr2","op":"act","action_id":"pr2-)" + std::to_string(i) +
          R"(","expected_frame_seq":1,"expected_geom_gen":1,"anchor_window_id":7,"action":)" + pr2_actions[i] + "}");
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
  std::printf("qcc_protocol_test: %d/10 test groups passed\n", g_passed);
  return 0;
}
