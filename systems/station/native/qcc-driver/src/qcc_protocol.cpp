#include "qcc_protocol.hpp"

#include <algorithm>
#include <cctype>
#include <cmath>

namespace comma::qcc {

namespace {

std::string to_lower_ascii(std::string_view s) {
  std::string out;
  out.reserve(s.size());
  for (unsigned char c : s) out.push_back(static_cast<char>(std::tolower(c)));
  return out;
}

std::string trim_ascii(std::string_view s) {
  size_t b = 0;
  while (b < s.size() && std::isspace(static_cast<unsigned char>(s[b]))) ++b;
  size_t e = s.size();
  while (e > b && std::isspace(static_cast<unsigned char>(s[e - 1]))) --e;
  return std::string(s.substr(b, e - b));
}

bool is_non_blank(std::string_view s) {
  for (unsigned char c : s) {
    if (!std::isspace(c)) return true;
  }
  return false;
}

std::optional<JsonValue> extract_id(const JsonValue& msg) {
  if (const auto* id = msg.get("id")) {
    if (!id->is_null()) return *id;
  }
  return std::nullopt;
}

struct WorkScopeGuard {
  std::atomic<int>& counter;
  explicit WorkScopeGuard(std::atomic<int>& c) : counter(c) { counter.fetch_add(1); }
  ~WorkScopeGuard() { counter.fetch_sub(1); }
};

struct DispatchGuard {
  std::atomic<bool>& flag;
  explicit DispatchGuard(std::atomic<bool>& f) : flag(f) { flag.store(true); }
  ~DispatchGuard() { flag.store(false); }
};

}  // namespace

bool constant_time_equals(std::string_view a, std::string_view b) {
  const size_t max_len = std::max(a.size(), b.size());
  volatile uint8_t diff = (a.size() == b.size()) ? 0 : 1;
  for (size_t i = 0; i < max_len; ++i) {
    const uint8_t ca = i < a.size() ? static_cast<uint8_t>(a[i]) : 0;
    const uint8_t cb = i < b.size() ? static_cast<uint8_t>(b[i]) : 0;
    diff = static_cast<uint8_t>(diff | (ca ^ cb));
  }
  return diff == 0;
}

bool is_valid_windows_pipe_path(std::string_view path) {
  std::string trimmed = trim_ascii(path);
  constexpr std::string_view kPrefix = "\\\\.\\pipe\\";
  if (trimmed.size() <= kPrefix.size() || trimmed.size() > 250) return false;
  if (trimmed.compare(0, kPrefix.size(), kPrefix) != 0) return false;
  for (size_t i = kPrefix.size(); i < trimmed.size(); ++i) {
    unsigned char c = static_cast<unsigned char>(trimmed[i]);
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
    if (!ok) return false;
  }
  return true;
}

std::string base64_encode(const uint8_t* data, size_t len) {
  static constexpr char kTable[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve(((len + 2) / 3) * 4);
  for (size_t i = 0; i < len; i += 3) {
    uint32_t v = static_cast<uint32_t>(data[i]) << 16;
    if (i + 1 < len) v |= static_cast<uint32_t>(data[i + 1]) << 8;
    if (i + 2 < len) v |= static_cast<uint32_t>(data[i + 2]);
    out.push_back(kTable[(v >> 18) & 0x3F]);
    out.push_back(kTable[(v >> 12) & 0x3F]);
    out.push_back(i + 1 < len ? kTable[(v >> 6) & 0x3F] : '=');
    out.push_back(i + 2 < len ? kTable[v & 0x3F] : '=');
  }
  return out;
}

std::optional<uint64_t> LeaseManager::acquire(const std::string& session_id) {
  std::lock_guard<std::mutex> lock(mu_);
  if (held_) return std::nullopt;
  // Allocate copy before mutating held_/generation_ so bad_alloc never leaves a half-held lease.
  std::string next_holder = session_id;
  held_ = true;
  ++generation_;
  holder_session_id_ = std::move(next_holder);
  return generation_;
}

bool LeaseManager::is_active(uint64_t generation) const {
  std::lock_guard<std::mutex> lock(mu_);
  return held_ && generation != 0 && generation_ == generation;
}

bool LeaseManager::release(uint64_t generation) {
  std::lock_guard<std::mutex> lock(mu_);
  if (!held_ || generation == 0 || generation_ != generation) return false;
  held_ = false;
  holder_session_id_.clear();
  return true;
}

bool LeaseManager::is_held() const {
  std::lock_guard<std::mutex> lock(mu_);
  return held_;
}

SessionHandler::SessionHandler(LeaseManager& leases, HostBackend& backend, std::string expected_auth_token)
    : leases_(leases), backend_(backend), expected_auth_token_(std::move(expected_auth_token)) {}

SessionHandler::~SessionHandler() {
  on_disconnect();
}

void SessionHandler::renew_watchdog() {
  watchdog_deadline_ms_.store(backend_.now_ms() + watchdog_ms_);
}

bool SessionHandler::is_lease_valid_and_alive() const {
  if (!authenticated_.load() || stopping_.load()) return false;
  if (!leases_.is_active(lease_generation_)) return false;
  if (backend_.now_ms() >= watchdog_deadline_ms_.load()) return false;
  return true;
}

bool SessionHandler::check_watchdog() {
  if (!authenticated_.load() || stopping_.load()) return false;
  if (backend_.now_ms() >= watchdog_deadline_ms_.load()) {
    stopping_.store(true);
    // Never release lease while any worker operation (capture, pre-check, input, post-frame) is active
    // or when the connection owner manages drain + hook-clear + lease-release teardown.
    if (active_work_count_.load() == 0 && !owner_managed_lease_.load()) {
      leases_.release(lease_generation_);
    }
    return true;
  }
  return false;
}

void SessionHandler::trigger_user_takeover() {
  user_takeover_.store(true);
}

void SessionHandler::handle_local_user_input(bool is_key, bool is_pointer) {
  if (is_key || in_action_dispatch_.load()) {
    user_takeover_.store(true);
  } else if (is_pointer) {
    observation_epoch_.fetch_add(1);
  }
}

void SessionHandler::invalidate_observation() {
  observation_epoch_.fetch_add(1);
}

void SessionHandler::request_stop() {
  stopping_.store(true);
}

void SessionHandler::release_lease_on_stop() {
  leases_.release(lease_generation_);
}

void SessionHandler::on_disconnect() {
  stopping_.store(true);
  if (lease_generation_ != 0) {
    leases_.release(lease_generation_);
  }
}

JsonValue SessionHandler::make_error(
    const std::optional<JsonValue>& id, std::string_view code, std::string_view message) {
  JsonObject obj;
  if (id) obj["id"] = *id;
  obj["ok"] = false;
  obj["type"] = "error";
  obj["code"] = std::string(code);
  obj["message"] = std::string(message);
  return JsonValue(std::move(obj));
}

JsonValue SessionHandler::make_ack(const std::optional<JsonValue>& id) {
  JsonObject obj;
  if (id) obj["id"] = *id;
  obj["ok"] = true;
  obj["type"] = "ack";
  return JsonValue(std::move(obj));
}

JsonValue SessionHandler::make_frame_object(const FrameSnapshot& f) {
  JsonObject out;
  out["frame_seq"] = static_cast<int64_t>(f.frame_seq);
  out["capture_ts_ms"] = f.capture_ts_ms;
  out["display_id"] = f.display_id;
  out["geom_gen"] = f.geom_gen;
  out["crop_origin_pt"] = JsonObject{{"x", f.crop_origin_pt.x}, {"y", f.crop_origin_pt.y}};
  out["crop_size_pt"] = JsonObject{{"width", f.crop_width_pt}, {"height", f.crop_height_pt}};
  out["image_width"] = f.image_width;
  out["image_height"] = f.image_height;
  if (f.active_window) {
    const auto& w = *f.active_window;
    out["active_window"] = JsonObject{
        {"window_id", w.window_id},
        {"pid", w.pid},
        {"app_name", w.app_name},
        {"bundle_id", w.bundle_id},
        {"bounds_pt",
         JsonObject{
             {"x", w.bounds_pt.x},
             {"y", w.bounds_pt.y},
             {"width", w.bounds_pt.width},
             {"height", w.bounds_pt.height},
         }},
    };
  } else {
    out["active_window"] = nullptr;
  }
  out["secure_input"] = f.secure_input;
  out["jpeg_base64"] = f.jpeg_base64;
  return JsonValue(std::move(out));
}

JsonValue SessionHandler::make_act_receipt(
    const std::optional<JsonValue>& id,
    const std::string& action_id,
    std::string_view outcome,
    std::optional<std::string_view> reason,
    std::optional<Point> cursor_pt,
    std::optional<int64_t> post_action_ts_ms,
    int64_t elapsed_ms,
    const std::optional<FrameSnapshot>& next_frame,
    bool include_next_frame_field) {
  JsonObject out;
  if (id) out["id"] = *id;
  out["ok"] = true;
  out["type"] = "act_receipt";
  out["action_id"] = action_id;
  out["outcome"] = std::string(outcome);
  if (reason) {
    out["reason"] = std::string(*reason);
  } else {
    out["reason"] = nullptr;
  }
  out["snapped_ax"] = nullptr;
  if (cursor_pt) {
    out["cursor_pt"] = JsonObject{{"x", cursor_pt->x}, {"y", cursor_pt->y}};
  } else {
    out["cursor_pt"] = nullptr;
  }
  if (post_action_ts_ms) {
    out["post_action_ts_ms"] = *post_action_ts_ms;
  } else {
    out["post_action_ts_ms"] = nullptr;
  }
  out["elapsed_ms"] = elapsed_ms < 0 ? int64_t{0} : elapsed_ms;
  if (include_next_frame_field) {
    if (next_frame) {
      out["next_frame"] = make_frame_object(*next_frame);
    } else {
      out["next_frame"] = nullptr;
    }
  }
  return JsonValue(std::move(out));
}

SessionHandler::OpClass SessionHandler::classify_line(std::string_view raw_line) {
  if (raw_line.empty() || raw_line.size() > kMaxLineBytes) return OpClass::kInvalid;
  auto parsed = json_parse(raw_line);
  if (!parsed || !parsed->is_object()) return OpClass::kInvalid;
  const auto* op_val = parsed->get("op");
  if (!op_val || !op_val->is_string()) return OpClass::kInvalid;
  const std::string op = to_lower_ascii(*op_val->as_string());
  if (op == "heartbeat") return OpClass::kHeartbeat;
  if (op == "cancel_act") return OpClass::kCancelAct;
  if (op == "stop") return OpClass::kStop;
  return OpClass::kWork;
}

DispatchResult SessionHandler::handle_handshake_line(std::string_view raw_line) {
  if (raw_line.empty() || raw_line.size() > kMaxLineBytes) {
    return {make_error(std::nullopt, "invalid_params", "handshake line empty or exceeds 8 MiB limit"), true};
  }
  auto parsed = json_parse(raw_line);
  if (!parsed || !parsed->is_object()) {
    return {make_error(std::nullopt, "invalid_params", "malformed handshake JSON"), true};
  }

  const auto* ctrl = parsed->get("control");
  if (!ctrl || ctrl->as_string() != "live.control") {
    return {make_error(std::nullopt, "invalid_params", "missing or invalid control field"), true};
  }

  const auto* tok = parsed->get("auth_token");
  if (!tok || !tok->is_string() || expected_auth_token_.empty() ||
      !constant_time_equals(*tok->as_string(), expected_auth_token_)) {
    return {make_error(std::nullopt, "unauthorized", "invalid auth_token"), true};
  }

  const auto* sid = parsed->get("session_id");
  std::string session_id = (sid && sid->is_string()) ? trim_ascii(*sid->as_string()) : "";
  if (session_id.empty()) {
    return {make_error(std::nullopt, "invalid_params", "missing session_id"), true};
  }

  // Parse optional options object and prepare all owned strings BEFORE acquiring the lease
  // so any std::bad_alloc during string construction cannot leave a leaked lease.
  std::string crop = "active_window";
  int max_width = kDefaultMaxWidth;
  double quality = 0.75;
  int64_t watchdog_ms = kDefaultWatchdogMs;
  std::string negotiated_ax_mode = "off";
  if (const auto* opts = parsed->get("options"); opts && opts->is_object()) {
    if (const auto* v = opts->get("crop"); v && v->is_string()) {
      const std::string c = *v->as_string();
      if (c == "active_window" || c == "display") crop = c;
    }
    if (const auto* v = opts->get("max_width"); v) {
      if (auto n = v->as_strict_int()) {
        max_width = static_cast<int>(std::clamp<int64_t>(*n, kMinMaxWidth, kMaxMaxWidth));
      }
    }
    if (const auto* v = opts->get("quality"); v) {
      if (auto d = v->as_finite_double()) {
        quality = std::clamp(*d, 0.1, 1.0);
      }
    }
    if (const auto* v = opts->get("watchdog_ms"); v) {
      if (auto n = v->as_strict_int()) {
        watchdog_ms = std::clamp<int64_t>(*n, kMinWatchdogMs, kMaxWatchdogMs);
      }
    }
  }

  if (!backend_.are_hooks_ready()) {
    return {make_error(std::nullopt, "permission_denied", "global input takeover hooks unavailable"), true};
  }

  if (backend_.is_screen_locked()) {
    return {make_error(std::nullopt, "screen_locked", "screen is locked or on secure desktop"), true};
  }

  // Prepare ack payload before acquiring lease so allocation failures do not leak the lease.
  JsonObject ack;
  ack["ok"] = true;
  ack["type"] = "ack";
  ack["session_id"] = session_id;
  ack["watchdog_ms"] = watchdog_ms;
  ack["ax_mode"] = negotiated_ax_mode;

  auto gen = leases_.acquire(session_id);
  if (!gen) {
    return {make_error(std::nullopt, "lease_lost", "physical screen lease already held"), true};
  }
  // Bind lease_generation_ immediately so SessionHandler::~SessionHandler() always releases on exception.
  lease_generation_ = *gen;

  // Re-check lock after acquiring lease to close any TOCTOU window.
  if (backend_.is_screen_locked()) {
    leases_.release(lease_generation_);
    lease_generation_ = 0;
    return {make_error(std::nullopt, "screen_locked", "screen is locked or on secure desktop"), true};
  }

  session_id_ = std::move(session_id);
  default_crop_ = std::move(crop);
  default_max_width_ = max_width;
  default_quality_ = quality;
  watchdog_ms_ = watchdog_ms;
  ax_mode_ = std::move(negotiated_ax_mode);
  authenticated_.store(true);
  renew_watchdog();

  return {JsonValue(std::move(ack)), false};
}

DispatchResult SessionHandler::handle_heartbeat_parsed(const JsonValue& msg) {
  auto id = extract_id(msg);
  if (user_takeover_.load()) {
    stopping_.store(true);
    return {make_error(id, "user_takeover", "the user took control of the screen"), true};
  }
  if (!is_lease_valid_and_alive()) {
    stopping_.store(true);
    // Follow the same rule as watchdog: never release while worker work is active or owner-managed.
    if (active_work_count_.load() == 0 && !owner_managed_lease_.load()) {
      leases_.release(lease_generation_);
    }
    return {make_error(id, "lease_lost", "live-control lease expired or lost"), true};
  }
  renew_watchdog();
  return {make_ack(id), false};
}

DispatchResult SessionHandler::handle_cancel_act_parsed(const JsonValue& msg) {
  auto id = extract_id(msg);
  const auto* aid = msg.get("action_id");
  // Validate non-blank using trim, but preserve the exact original string for matching.
  std::string raw_action_id = (aid && aid->is_string()) ? *aid->as_string() : "";
  if (!is_non_blank(raw_action_id)) {
    return {make_error(id, "invalid_params", "missing action_id"), false};
  }
  if (!is_lease_valid_and_alive()) {
    return {make_error(id, "lease_lost", "live-control lease expired or lost"), false};
  }
  renew_watchdog();
  cancel_ring_.record(raw_action_id);
  // Never close pipe, never release lease.
  return {make_ack(id), false};
}

DispatchResult SessionHandler::make_stop_ack(const JsonValue& msg) {
  return {make_ack(extract_id(msg)), true};
}

DispatchResult SessionHandler::handle_message_line(std::string_view raw_line) {
  if (raw_line.empty() || raw_line.size() > kMaxLineBytes) {
    request_stop();
    if (active_work_count_.load() == 0 && !owner_managed_lease_.load()) on_disconnect();
    return {make_error(std::nullopt, "invalid_params", "message line empty or exceeds 8 MiB limit"), true};
  }
  auto parsed = json_parse(raw_line);
  if (!parsed || !parsed->is_object()) {
    request_stop();
    if (active_work_count_.load() == 0 && !owner_managed_lease_.load()) on_disconnect();
    return {make_error(std::nullopt, "invalid_params", "malformed JSON message"), true};
  }

  auto id = extract_id(*parsed);
  if (!authenticated_.load()) {
    return {make_error(id, "unauthorized", "session not authenticated"), true};
  }

  const auto* op_val = parsed->get("op");
  if (!op_val || !op_val->is_string()) {
    return {make_error(id, "unsupported_action", "missing op"), false};
  }
  const std::string op = to_lower_ascii(*op_val->as_string());

  if (op == "heartbeat") return handle_heartbeat_parsed(*parsed);
  if (op == "cancel_act") return handle_cancel_act_parsed(*parsed);
  if (op == "stop") {
    request_stop();
    if (active_work_count_.load() == 0 && !owner_managed_lease_.load()) {
      release_lease_on_stop();
    }
    return make_stop_ack(*parsed);
  }

  if (check_watchdog() || !leases_.is_active(lease_generation_)) {
    return {make_error(id, "lease_lost", "live-control lease expired or lost"), true};
  }
  renew_watchdog();

  if (op == "frame_req") return handle_frame_req(*parsed, id);
  if (op == "act") return handle_act(*parsed, id);

  return {make_error(id, "unsupported_action", "unsupported op: " + op), false};
}

std::optional<FrameSnapshot> SessionHandler::capture_meeting_bounds(
    const FrameRequest& req,
    std::optional<std::string_view> cancel_action_id,
    std::string& error_code) {
  const int64_t timeout_ms = std::clamp<int64_t>(req.wait_timeout_ms, 0, kMaxWaitMs);
  const int64_t deadline = backend_.now_ms() + timeout_ms;
  error_code = "capture_failed";

  const std::string_view cancel_sv = cancel_action_id.value_or(std::string_view{});

  while (true) {
    // RFD 414 priority: user_takeover > lease_lost/stopping > cancelled > screen_locked.
    if (is_action_aborted(cancel_sv, error_code)) {
      return std::nullopt;
    }

    const uint64_t obs_before = observation_epoch_.load();
    std::string cap_err = "capture_failed";
    auto frame = backend_.capture_frame(req, cap_err);
    // Re-check pure in-memory abort state after blocking capture_frame() returns so an abort
    // arriving mid-capture never commits last_frame_seq_ or returns a stale frame as success.
    if (is_action_aborted_in_memory(cancel_sv, error_code)) {
      return std::nullopt;
    }
    if (!frame) {
      if (cap_err == "screen_locked") {
        error_code = cap_err;
        return std::nullopt;
      }
    } else {
      const bool seq_ok = !req.min_frame_seq.has_value() || frame->frame_seq >= req.min_frame_seq.value();
      const bool ts_ok = !req.min_capture_ts_ms.has_value() || frame->capture_ts_ms >= req.min_capture_ts_ms.value();
      const bool obs_stable = (observation_epoch_.load() == obs_before);
      const bool geom_consistent = (frame->geom_gen == backend_.current_geom_gen());
      if (is_action_aborted_in_memory(cancel_sv, error_code)) {
        return std::nullopt;
      }
      if (seq_ok && ts_ok && obs_stable && geom_consistent) {
        std::lock_guard<std::mutex> lock(state_mu_);
        last_frame_seq_ = frame->frame_seq;
        last_geom_gen_ = frame->geom_gen;
        last_observation_epoch_ = obs_before;
        if (frame->active_window) {
          last_active_window_id_ = frame->active_window->window_id;
          last_active_window_pid_ = frame->active_window->pid;
        } else {
          last_active_window_id_ = std::nullopt;
          last_active_window_pid_ = std::nullopt;
        }
        return frame;
      }
    }

    const int64_t now = backend_.now_ms();
    if (now >= deadline) {
      error_code = "capture_failed";
      return std::nullopt;
    }
    backend_.sleep_ms(std::min<int64_t>(deadline - now, 5));
  }
}

DispatchResult SessionHandler::handle_frame_req(const JsonValue& msg, const std::optional<JsonValue>& id) {
  WorkScopeGuard work_guard(active_work_count_);

  if (user_takeover_.load()) {
    return {make_error(id, "user_takeover", "the user took control of the screen"), true};
  }
  if (!is_lease_valid_and_alive()) {
    return {make_error(id, "lease_lost", "live-control lease expired or lost"), true};
  }
  if (backend_.is_screen_locked()) {
    return {make_error(id, "screen_locked", "screen is locked or on secure desktop"), false};
  }

  // PR 1B does not implement zoom_rect yet; reject explicitly instead of silently ignoring.
  if (const auto* zr = msg.get("zoom_rect"); zr && !zr->is_null()) {
    return {make_error(id, "unsupported_action", "zoom_rect is not supported in Windows QCC PR 1B"), false};
  }

  FrameRequest req;
  req.crop = default_crop_;
  req.max_width = default_max_width_;
  req.quality = default_quality_;
  req.wait_timeout_ms = kDefaultFrameWaitTimeoutMs;

  if (const auto* v = msg.get("crop"); v && !v->is_null()) {
    auto s = v->as_string();
    if (!s || (*s != "active_window" && *s != "display")) {
      return {make_error(id, "invalid_params", "invalid crop"), false};
    }
    req.crop = *s;
  }
  if (const auto* v = msg.get("max_width"); v && !v->is_null()) {
    auto n = v->as_strict_int();
    if (!n) return {make_error(id, "invalid_params", "invalid max_width"), false};
    req.max_width = static_cast<int>(std::clamp<int64_t>(*n, kMinMaxWidth, kMaxMaxWidth));
  }
  if (const auto* v = msg.get("quality"); v && !v->is_null()) {
    auto d = v->as_finite_double();
    if (!d) return {make_error(id, "invalid_params", "invalid quality"), false};
    req.quality = std::clamp(*d, 0.1, 1.0);
  }
  if (const auto* v = msg.get("min_frame_seq"); v && !v->is_null()) {
    auto n = v->as_strict_int();
    if (!n || *n < 0) return {make_error(id, "invalid_params", "invalid min_frame_seq"), false};
    req.min_frame_seq = static_cast<uint64_t>(*n);
  }
  if (const auto* v = msg.get("min_capture_ts_ms"); v && !v->is_null()) {
    auto n = v->as_strict_int();
    if (!n || *n < 0) return {make_error(id, "invalid_params", "invalid min_capture_ts_ms"), false};
    req.min_capture_ts_ms = *n;
  }
  if (const auto* v = msg.get("wait_timeout_ms"); v && !v->is_null()) {
    auto n = v->as_strict_int();
    if (!n || *n < 0) return {make_error(id, "invalid_params", "invalid wait_timeout_ms"), false};
    req.wait_timeout_ms = std::clamp<int64_t>(*n, 0, kMaxWaitMs);
  }

  std::string err_code = "capture_failed";
  auto frame = capture_meeting_bounds(req, std::nullopt, err_code);
  if (!frame) {
    const bool close_conn = (err_code == "user_takeover" || err_code == "lease_lost");
    return {make_error(id, err_code.empty() ? "capture_failed" : err_code, "frame capture failed"), close_conn};
  }

  JsonValue out = make_frame_object(*frame);
  auto* obj = std::get_if<JsonObject>(&out.data);
  if (id) (*obj)["id"] = *id;
  (*obj)["ok"] = true;
  (*obj)["type"] = "frame";
  return {std::move(out), false};
}

bool SessionHandler::is_action_aborted_in_memory(std::string_view action_id, std::string& abort_reason) const {
  // Pure in-memory final gate (zero blocking OS calls).
  // RFD 414 priority: user_takeover > lease_lost/stopping > cancelled.
  if (user_takeover_.load()) {
    abort_reason = "user_takeover";
    return true;
  }
  if (stopping_.load() || !is_lease_valid_and_alive()) {
    abort_reason = "lease_lost";
    return true;
  }
  if (!action_id.empty() && cancel_ring_.contains(action_id)) {
    abort_reason = "cancelled";
    return true;
  }
  return false;
}

bool SessionHandler::is_action_aborted(std::string_view action_id, std::string& abort_reason) const {
  // Fast fail in memory before touching any potentially blocking OS desktop query.
  if (is_action_aborted_in_memory(action_id, abort_reason)) return true;
  const bool locked = backend_.is_screen_locked();
  // Immediately re-check pure in-memory abort state after is_screen_locked() returns:
  // any takeover / stop / watchdog / cancel arriving during the OS call MUST be caught
  // with higher priority than screen_locked and with zero further OS queries before commit.
  if (is_action_aborted_in_memory(action_id, abort_reason)) return true;
  if (locked) {
    abort_reason = "screen_locked";
    return true;
  }
  return false;
}

bool SessionHandler::verify_target_matches(
    uint64_t exp_fseq_val,
    int64_t exp_ggen_val,
    int64_t exp_awid_val,
    uint64_t last_fseq,
    int64_t last_ggen,
    uint64_t last_obs_epoch,
    const std::optional<int64_t>& last_awid,
    const std::optional<int64_t>& last_apid) const {
  if (observation_epoch_.load() != last_obs_epoch) return false;
  if (last_fseq == 0 || exp_fseq_val != last_fseq) return false;
  if (exp_ggen_val != last_ggen || exp_ggen_val != backend_.current_geom_gen()) return false;
  if (!last_awid.has_value() || exp_awid_val != last_awid.value()) return false;
  auto cur_win = backend_.current_active_window();
  if (!cur_win.has_value() || cur_win->window_id != exp_awid_val) return false;
  if (last_apid.has_value() && cur_win->pid != last_apid.value()) return false;
  return true;
}

DispatchResult SessionHandler::handle_act(const JsonValue& msg, const std::optional<JsonValue>& id) {
  WorkScopeGuard work_guard(active_work_count_);

  const int64_t start_ms = backend_.now_ms();
  auto elapsed = [&]() -> int64_t {
    int64_t d = backend_.now_ms() - start_ms;
    return d < 0 ? 0 : d;
  };

  // Preserve exact raw action_id (including leading/trailing whitespace) while checking non-blank.
  std::string action_id;
  if (const auto* v = msg.get("action_id"); v && v->is_string()) {
    action_id = *v->as_string();
  }
  if (!is_non_blank(action_id)) {
    return {make_error(id, "invalid_params", "missing action_id"), false};
  }

  bool include_next_frame = false;
  int64_t return_frame_after_ms = 0;
  if (const auto* v = msg.get("return_frame_after_ms"); v && !v->is_null()) {
    auto n = v->as_strict_int();
    if (!n || *n < 0) {
      return {make_error(id, "invalid_params", "invalid return_frame_after_ms"), false};
    }
    include_next_frame = true;
    return_frame_after_ms = std::min<int64_t>(*n, kMaxReturnFrameAfterMs);
  }

  // 1. 64-slot action_id idempotency check (never replay).
  if (idempotency_ring_.contains(action_id)) {
    return {make_act_receipt(id, action_id, "rejected", "duplicate_action_id",
                             std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
            false};
  }
  idempotency_ring_.record(action_id);

  // 2. Pre-execution abort checks (user_takeover > lease/watchdog/stop > cancel_act > screen_locked).
  std::string abort_reason;
  if (is_action_aborted(action_id, abort_reason)) {
    return {make_act_receipt(id, action_id, "rejected", abort_reason,
                             std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
            false};
  }

  // 3. Action object & type dispatch.
  const auto* action = msg.get("action");
  if (!action || !action->is_object()) {
    return {make_act_receipt(id, action_id, "rejected", "unsupported_action",
                             std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
            false};
  }
  const auto* type_val = action->get("type");
  if (!type_val || !type_val->is_string()) {
    return {make_act_receipt(id, action_id, "rejected", "unsupported_action",
                             std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
            false};
  }
  const std::string action_type = to_lower_ascii(*type_val->as_string());

  // PR 2 actions return canonical act_receipt with outcome="rejected", reason="unsupported_action".
  if (action_type == "batch" || action_type == "drag" || action_type == "scroll" ||
      action_type == "type" || action_type == "open_app" || action_type == "open_url" ||
      action_type == "system" || action_type == "point") {
    return {make_act_receipt(id, action_id, "rejected", "unsupported_action",
                             std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
            false};
  }

  const bool is_click = (action_type == "click" || action_type == "double_click" || action_type == "right_click");
  const bool is_key = (action_type == "key");
  const bool is_wait = (action_type == "wait");
  if (!is_click && !is_key && !is_wait) {
    return {make_act_receipt(id, action_id, "rejected", "unsupported_action",
                             std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
            false};
  }

  // Validate action-specific parameters before stale/UIPI checks.
  double click_x = 0.0;
  double click_y = 0.0;
  std::string key_combo;
  int key_repeat = 1;
  int64_t wait_ms = 0;

  if (is_click) {
    const auto* vx = action->get("x");
    const auto* vy = action->get("y");
    auto x = vx ? vx->as_finite_double() : std::nullopt;
    auto y = vy ? vy->as_finite_double() : std::nullopt;
    if (!x || !y) {
      return {make_act_receipt(id, action_id, "rejected", "unsupported_action",
                               std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
              false};
    }
    click_x = *x;
    click_y = *y;
  } else if (is_key) {
    const auto* vk = action->get("key");
    if (!vk || !vk->is_string() || !is_non_blank(*vk->as_string())) {
      return {make_act_receipt(id, action_id, "rejected", "unsupported_action",
                               std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
              false};
    }
    key_combo = *vk->as_string();
    if (const auto* vr = action->get("repeat"); vr && !vr->is_null()) {
      auto r = vr->as_strict_int();
      if (!r || *r < 1 || *r > kMaxKeyRepeat) {
        return {make_act_receipt(id, action_id, "rejected", "unsupported_action",
                                 std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
                false};
      }
      key_repeat = static_cast<int>(*r);
    }
  } else if (is_wait) {
    // PR 1B supports pure ms wait (0..2000ms); wait.until is PR 2.
    if (action->get("until") != nullptr || action->get("timeout_ms") != nullptr || action->get("text") != nullptr) {
      return {make_act_receipt(id, action_id, "rejected", "unsupported_action",
                               std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
              false};
    }
    const auto* vms = action->get("ms");
    auto ms = vms ? vms->as_strict_int() : std::nullopt;
    if (!ms) {
      return {make_act_receipt(id, action_id, "rejected", "unsupported_action",
                               std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
              false};
    }
    wait_ms = std::clamp<int64_t>(*ms, 0, kMaxWaitMs);
  }

  // 4. Strict stale target validation (expected_frame_seq, expected_geom_gen, anchor_window_id + pid + observation epoch).
  const auto* v_fseq = msg.get("expected_frame_seq");
  const auto* v_ggen = msg.get("expected_geom_gen");
  const auto* v_awid = msg.get("anchor_window_id");
  auto exp_fseq = v_fseq ? v_fseq->as_strict_int() : std::nullopt;
  auto exp_ggen = v_ggen ? v_ggen->as_strict_int() : std::nullopt;
  auto exp_awid = v_awid ? v_awid->as_strict_int() : std::nullopt;

  uint64_t last_fseq = 0;
  int64_t last_ggen = 0;
  uint64_t last_obs_epoch = 0;
  std::optional<int64_t> last_awid;
  std::optional<int64_t> last_apid;
  {
    std::lock_guard<std::mutex> lock(state_mu_);
    last_fseq = last_frame_seq_;
    last_ggen = last_geom_gen_;
    last_obs_epoch = last_observation_epoch_;
    last_awid = last_active_window_id_;
    last_apid = last_active_window_pid_;
  }

  if (!exp_fseq.has_value() || !exp_ggen.has_value() || !exp_awid.has_value()) {
    return {make_act_receipt(id, action_id, "rejected", "stale_target",
                             std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
            false};
  }
  const uint64_t exp_fseq_val = static_cast<uint64_t>(exp_fseq.value());
  const int64_t exp_ggen_val = exp_ggen.value();
  const int64_t exp_awid_val = exp_awid.value();

  if (!verify_target_matches(exp_fseq_val, exp_ggen_val, exp_awid_val,
                             last_fseq, last_ggen, last_obs_epoch, last_awid, last_apid)) {
    return {make_act_receipt(id, action_id, "rejected", "stale_target",
                             std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
            false};
  }

  // 5. UIPI / integrity level guard before any input injection.
  if ((is_click || is_key) && backend_.is_uipi_blocked(exp_awid)) {
    return {make_act_receipt(id, action_id, "rejected", "permission_denied",
                             std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
            false};
  }

  // 6. Execute action.
  std::optional<Point> cursor_pt;

  if (is_click) {
    DispatchGuard guard(in_action_dispatch_);
    // Final TOCTOU gate AFTER current_active_window()/is_uipi_blocked() and AFTER DispatchGuard is active:
    // if cancel, stop, takeover, watchdog expiry, or observation invalidation arrived during pre-check,
    // reject strictly with 0 clicks injected.
    if (is_action_aborted(action_id, abort_reason)) {
      return {make_act_receipt(id, action_id, "rejected", abort_reason,
                               std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
              false};
    }
    if (observation_epoch_.load() != last_obs_epoch) {
      return {make_act_receipt(id, action_id, "rejected", "stale_target",
                               std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
              false};
    }
    MouseButton btn = (action_type == "right_click") ? MouseButton::kRight : MouseButton::kLeft;
    int clicks = (action_type == "double_click") ? 2 : 1;
    InputResult res = backend_.execute_click(click_x, click_y, btn, clicks);
    if (!res.ok) {
      std::string reason = res.error_code.empty() ? "input_failed" : res.error_code;
      if (res.partial) {
        return {make_act_receipt(id, action_id, "unknown", reason,
                                 std::nullopt, backend_.now_ms(), elapsed(), std::nullopt, include_next_frame),
                false};
      }
      return {make_act_receipt(id, action_id, "rejected", reason,
                               std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
              false};
    }
    cursor_pt = Point{click_x, click_y};
  } else if (is_key) {
    DispatchGuard guard(in_action_dispatch_);
    int completed = 0;
    for (int i = 0; i < key_repeat; ++i) {
      // Re-verify abort conditions AND target window/PID/geom_gen before EVERY key iteration.
      if (i == 0) {
        if (is_action_aborted(action_id, abort_reason)) {
          return {make_act_receipt(id, action_id, "rejected", abort_reason,
                                   std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
                  false};
        }
        if (observation_epoch_.load() != last_obs_epoch) {
          return {make_act_receipt(id, action_id, "rejected", "stale_target",
                                   std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
                  false};
        }
      } else {
        if (is_action_aborted_in_memory(action_id, abort_reason)) {
          return {make_act_receipt(id, action_id, "unknown", abort_reason,
                                   std::nullopt, backend_.now_ms(), elapsed(), std::nullopt, include_next_frame),
                  false};
        }
        if (!verify_target_matches(exp_fseq_val, exp_ggen_val, exp_awid_val,
                                   last_fseq, last_ggen, last_obs_epoch, last_awid, last_apid)) {
          return {make_act_receipt(id, action_id, "unknown", "stale_target",
                                   std::nullopt, backend_.now_ms(), elapsed(), std::nullopt, include_next_frame),
                  false};
        }
        // Final gate after current_active_window() inside loop: is_action_aborted() ends with
        // pure in-memory re-check after is_screen_locked(), followed only by observation_epoch_.
        if (is_action_aborted(action_id, abort_reason)) {
          return {make_act_receipt(id, action_id, "unknown", abort_reason,
                                   std::nullopt, backend_.now_ms(), elapsed(), std::nullopt, include_next_frame),
                  false};
        }
        if (observation_epoch_.load() != last_obs_epoch) {
          return {make_act_receipt(id, action_id, "unknown", "stale_target",
                                   std::nullopt, backend_.now_ms(), elapsed(), std::nullopt, include_next_frame),
                  false};
        }
      }
      InputResult res = backend_.execute_key(key_combo);
      if (!res.ok) {
        std::string reason = res.error_code.empty() ? "input_failed" : res.error_code;
        if (completed == 0 && !res.partial) {
          return {make_act_receipt(id, action_id, "rejected", reason,
                                   std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
                  false};
        }
        return {make_act_receipt(id, action_id, "unknown", reason,
                                 std::nullopt, backend_.now_ms(), elapsed(), std::nullopt, include_next_frame),
                false};
      }
      ++completed;
    }
  } else if (is_wait) {
    const int64_t target_end = backend_.now_ms() + wait_ms;
    while (backend_.now_ms() < target_end) {
      if (is_action_aborted(action_id, abort_reason)) {
        return {make_act_receipt(id, action_id, "rejected", abort_reason,
                                 std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
                false};
      }
      int64_t remaining = target_end - backend_.now_ms();
      if (remaining <= 0) break;
      backend_.sleep_ms(std::min<int64_t>(remaining, 5));
    }
    if (is_action_aborted(action_id, abort_reason)) {
      return {make_act_receipt(id, action_id, "rejected", abort_reason,
                               std::nullopt, std::nullopt, elapsed(), std::nullopt, include_next_frame),
              false};
    }
  }

  const int64_t post_action_ts = backend_.now_ms();

  // 7. Optional return_frame_after_ms post-action capture.
  // Action itself is already fully posted; cancellation during post-frame wait returns
  // outcome="posted", reason=null, next_frame=null.
  std::optional<FrameSnapshot> next_frame;
  if (include_next_frame) {
    const int64_t wait_until = post_action_ts + return_frame_after_ms;
    bool aborted_wait = false;
    while (backend_.now_ms() < wait_until) {
      if (is_action_aborted(action_id, abort_reason)) {
        aborted_wait = true;
        break;
      }
      int64_t remaining = wait_until - backend_.now_ms();
      if (remaining <= 0) break;
      backend_.sleep_ms(std::min<int64_t>(remaining, 5));
    }
    if (!aborted_wait && !is_action_aborted(action_id, abort_reason)) {
      FrameRequest freq;
      freq.crop = default_crop_;
      freq.max_width = default_max_width_;
      freq.quality = default_quality_;
      freq.min_frame_seq = last_fseq + 1;
      freq.min_capture_ts_ms = post_action_ts;
      freq.wait_timeout_ms = kDefaultFrameWaitTimeoutMs;
      std::string err_code;
      next_frame = capture_meeting_bounds(freq, action_id, err_code);
    }
  }

  return {make_act_receipt(id, action_id, "posted", std::nullopt, cursor_pt,
                           post_action_ts, elapsed(), next_frame, include_next_frame),
          false};
}

}  // namespace comma::qcc
