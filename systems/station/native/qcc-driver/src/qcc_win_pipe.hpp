#pragma once

#ifdef _WIN32

#include <windows.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <vector>

#include "qcc_protocol.hpp"
#include "qcc_win_capture.hpp"
#include "qcc_win_hooks.hpp"
#include "qcc_win_security.hpp"

namespace comma::qcc::win {

inline constexpr int64_t kDefaultPipeWriteTimeoutMs = 250;

// Thread-safe overlapped writer for a single Named Pipe connection with a shared deadline
// covering BOTH write-lock acquisition and overlapped WriteFile completion.
class OverlappedPipeWriter {
 public:
  explicit OverlappedPipeWriter(HANDLE pipe) : pipe_(pipe) {}

  bool is_broken() const { return broken_.load(); }

  bool write_line(const std::string& json_line, int64_t timeout_ms = kDefaultPipeWriteTimeoutMs) {
    return write_line_until(json_line, monotonic_now_ms() + std::max<int64_t>(1, timeout_ms));
  }

  bool write_line_until(const std::string& json_line, int64_t deadline_ms) {
    const int64_t lock_rem = deadline_ms - monotonic_now_ms();
    if (lock_rem <= 0) {
      broken_.store(true);
      return false;
    }
    std::unique_lock<std::timed_mutex> lock(
        mu_, std::chrono::steady_clock::now() + std::chrono::milliseconds(lock_rem));
    if (!lock.owns_lock()) {
      broken_.store(true);
      return false;
    }
    if (closed_ || broken_.load()) return false;

    std::string data = json_line;
    data.push_back('\n');

    HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!ev) {
      broken_.store(true);
      return false;
    }

    size_t offset = 0;
    bool ok = true;
    while (offset < data.size()) {
      ResetEvent(ev);
      OVERLAPPED ov{};
      ov.hEvent = ev;
      DWORD written = 0;
      const DWORD chunk = static_cast<DWORD>(data.size() - offset);
      if (!WriteFile(pipe_, data.data() + offset, chunk, &written, &ov)) {
        DWORD err = GetLastError();
        if (err != ERROR_IO_PENDING) {
          ok = false;
          break;
        }
        const int64_t rem = deadline_ms - monotonic_now_ms();
        DWORD wait_ms = rem > 0 ? static_cast<DWORD>(rem) : 0;
        DWORD w = WaitForSingleObject(ev, wait_ms);
        if (w == WAIT_OBJECT_0) {
          if (!GetOverlappedResult(pipe_, &ov, &written, FALSE)) {
            ok = false;
            break;
          }
        } else {
          // Cancel and wait for kernel completion before freeing `ov`, `ev`, and `data`.
          CancelIoEx(pipe_, &ov);
          DWORD ignored = 0;
          GetOverlappedResult(pipe_, &ov, &ignored, TRUE);
          ok = false;
          break;
        }
      }
      if (written == 0) {
        ok = false;
        break;
      }
      offset += written;
    }
    CloseHandle(ev);
    if (!ok) broken_.store(true);
    return ok;
  }

  void mark_closed() {
    std::lock_guard<std::timed_mutex> lock(mu_);
    closed_ = true;
  }

 private:
  HANDLE pipe_;
  std::timed_mutex mu_;
  bool closed_ = false;
  std::atomic<bool> broken_{false};
};

// Waits up to `deadline_ms` for the peer to finish reading the final reply and close its side
// of the Named Pipe before DisconnectNamedPipe discards any unread bytes in the pipe buffer.
// Always waits for cancelled overlapped I/O completion before returning.
inline void wait_client_drain_until(HANDLE pipe, int64_t deadline_ms) {
  const int64_t rem_initial = deadline_ms - monotonic_now_ms();
  if (rem_initial <= 0) return;

  HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (!ev) return;

  char sink[64];
  OVERLAPPED ov{};
  ov.hEvent = ev;
  DWORD got = 0;
  if (!ReadFile(pipe, sink, sizeof(sink), &got, &ov)) {
    DWORD err = GetLastError();
    if (err == ERROR_IO_PENDING) {
      const int64_t rem = deadline_ms - monotonic_now_ms();
      DWORD wait_ms = rem > 0 ? static_cast<DWORD>(rem) : 0;
      DWORD w = WaitForSingleObject(ev, wait_ms);
      if (w == WAIT_OBJECT_0) {
        (void)GetOverlappedResult(pipe, &ov, &got, FALSE);
      } else {
        CancelIoEx(pipe, &ov);
        DWORD ignored = 0;
        (void)GetOverlappedResult(pipe, &ov, &ignored, TRUE);
      }
    }
  }
  CloseHandle(ev);
}

// Bounded async worker for a single authenticated session so reader-thread control ops
// (heartbeat, cancel_act, stop) and watchdog checks are never blocked by frame_req or act.
class SessionWorkQueue {
 public:
  SessionWorkQueue(SessionHandler& session, OverlappedPipeWriter& writer)
      : session_(session), writer_(writer) {
    worker_ = std::thread([this]() { run(); });
  }

  ~SessionWorkQueue() {
    shutdown_and_drain(kStopDrainTimeoutMs);
    join();
  }

  bool enqueue(std::string line) {
    std::lock_guard<std::mutex> lock(mu_);
    if (stopped_ || queue_.size() >= 64) return false;
    queue_.push_back(std::move(line));
    cv_.notify_one();
    return true;
  }

  // Stops accepting new work, clears queued items, and waits up to `timeout_ms` for any
  // in-flight item to finish. Returns true iff the worker is idle (drained).
  bool shutdown_and_drain(int64_t timeout_ms) {
    std::unique_lock<std::mutex> lock(mu_);
    stopped_ = true;
    queue_.clear();
    cv_.notify_all();
    return idle_cv_.wait_for(
        lock, std::chrono::milliseconds(std::max<int64_t>(0, timeout_ms)), [this]() { return !busy_; });
  }

  void join() {
    if (worker_.joinable()) worker_.join();
  }

 private:
  void run() {
    try {
      while (true) {
        std::string line;
        {
          std::unique_lock<std::mutex> lock(mu_);
          cv_.wait(lock, [this]() { return stopped_ || !queue_.empty(); });
          if (stopped_ || queue_.empty()) {
            busy_ = false;
            idle_cv_.notify_all();
            return;
          }
          line = std::move(queue_.front());
          queue_.pop_front();
          busy_ = true;
        }

        DispatchResult res = session_.handle_message_line(line);
        if (!session_.is_stopping() && !writer_.is_broken()) {
          if (!writer_.write_line(json_stringify(res.reply))) {
            session_.request_stop();
          }
        }
        if (res.should_close) {
          session_.request_stop();
        }

        {
          std::lock_guard<std::mutex> lock(mu_);
          busy_ = false;
          if (stopped_) {
            idle_cv_.notify_all();
            return;
          }
        }
      }
    } catch (const std::bad_alloc&) {
      session_.request_stop();
    } catch (...) {
      session_.request_stop();
    }
    std::lock_guard<std::mutex> lock(mu_);
    busy_ = false;
    idle_cv_.notify_all();
  }

  SessionHandler& session_;
  OverlappedPipeWriter& writer_;
  std::mutex mu_;
  std::condition_variable cv_;
  std::condition_variable idle_cv_;
  std::deque<std::string> queue_;
  bool stopped_ = false;
  bool busy_ = false;
  std::thread worker_;
};

// Reads NDJSON lines from an overlapped Named Pipe while periodically polling watchdog/stop.
// Enforces kMaxLineBytes strictly per individual line (up to the first '\n'), allowing 1 trailing
// '\r' byte at the exact 8 MiB boundary when CRLF is split across two ReadFile chunks.
class OverlappedLineReader {
 public:
  explicit OverlappedLineReader(HANDLE pipe) : pipe_(pipe) {
    event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  }
  ~OverlappedLineReader() {
    if (event_) CloseHandle(event_);
  }

  enum class Status { kLine, kClosed, kLineTooLong, kWatchdogOrStop };

  Status next_line(
      std::string& out_line,
      SessionHandler& session,
      const OverlappedPipeWriter& writer,
      const std::atomic<bool>& shutdown_flag) {
    if (!event_) return Status::kClosed;
    while (true) {
      auto nl = pending_.find('\n');
      if (nl != std::string::npos) {
        size_t line_len = nl;
        if (line_len > 0 && pending_[line_len - 1] == '\r') --line_len;
        if (line_len > kMaxLineBytes) {
          return Status::kLineTooLong;
        }
        out_line.assign(pending_.data(), line_len);
        pending_.erase(0, nl + 1);
        return Status::kLine;
      }
      // No '\n' yet: allow at most kMaxLineBytes, plus 1 trailing '\r' when CRLF splits across chunks.
      const bool split_cr = (pending_.size() == kMaxLineBytes + 1 && pending_.back() == '\r');
      if (pending_.size() > kMaxLineBytes && !split_cr) {
        return Status::kLineTooLong;
      }
      if (shutdown_flag.load() || writer.is_broken() || session.is_stopping() || session.check_watchdog()) {
        return Status::kWatchdogOrStop;
      }

      ResetEvent(event_);
      OVERLAPPED ov{};
      ov.hEvent = event_;
      char buf[8192];
      DWORD got = 0;
      BOOL ok = ReadFile(pipe_, buf, sizeof(buf), &got, &ov);
      if (!ok) {
        DWORD err = GetLastError();
        if (err != ERROR_IO_PENDING) {
          return Status::kClosed;
        }
        while (true) {
          DWORD w = WaitForSingleObject(event_, 50);
          if (w == WAIT_OBJECT_0) {
            if (!GetOverlappedResult(pipe_, &ov, &got, FALSE)) {
              return Status::kClosed;
            }
            break;
          }
          if (w == WAIT_TIMEOUT) {
            if (shutdown_flag.load() || writer.is_broken() || session.is_stopping() || session.check_watchdog()) {
              CancelIoEx(pipe_, &ov);
              DWORD ignored = 0;
              GetOverlappedResult(pipe_, &ov, &ignored, TRUE);
              return Status::kWatchdogOrStop;
            }
            continue;
          }
          CancelIoEx(pipe_, &ov);
          DWORD ignored = 0;
          GetOverlappedResult(pipe_, &ov, &ignored, TRUE);
          return Status::kClosed;
        }
      }
      if (got == 0) return Status::kClosed;
      pending_.append(buf, got);
    }
  }

 private:
  HANDLE pipe_;
  HANDLE event_ = nullptr;
  std::string pending_;
};

}  // namespace comma::qcc::win

#endif  // _WIN32
