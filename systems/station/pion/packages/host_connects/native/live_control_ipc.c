// Cross-platform local IPC client for live_control:
// - Windows (_WIN32): local Named Pipe (\\.\pipe\<name>) using FILE_FLAG_OVERLAPPED + CancelIoEx +
//   atomic refcounted handles so shutdown never blocks on writers and handles are never closed while in use.
// - POSIX (!_WIN32): non-blocking AF_UNIX SOCK_STREAM with FD_CLOEXEC, SIGPIPE suppression, poll-bounded
//   connect/read/write deadlines, EINTR retry, and atomic refcounted handles.
#if !defined(_WIN32) && !defined(__APPLE__)
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static int lc_is_valid_win_pipe(const char *path) {
  static const char prefix[] = "\\\\.\\pipe\\";
  if (!path) return 0;
  size_t len = strlen(path);
  if (len < 10 || len > 250 || memcmp(path, prefix, 9) != 0) return 0;
  for (size_t i = 9; i < len; i++) {
    unsigned char c = (unsigned char)path[i];
    int ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
             (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
    if (!ok) return 0;
  }
  return 1;
}

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

typedef struct LcIpcHandle {
  HANDLE h;
  volatile LONG refcnt;
  volatile LONG cancelled;
} LcIpcHandle;

static LcIpcHandle *lc_from_handle(int64_t handle) {
  if (handle <= 0) return NULL;
  return (LcIpcHandle *)(uintptr_t)handle;
}

static int64_t lc_alloc_handle(HANDLE h) {
  LcIpcHandle *ctx = (LcIpcHandle *)malloc(sizeof(LcIpcHandle));
  if (!ctx) {
    (void)CloseHandle(h);
    return -1;
  }
  ctx->h = h;
  ctx->refcnt = 1;
  ctx->cancelled = 0;
  return (int64_t)(uintptr_t)ctx;
}

static int lc_utf8_to_wide(const char *src, wchar_t *dst, int cap) {
  if (!src || !dst || cap <= 0) return 0;
  int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, src, -1, dst, cap);
  return n > 0 && n <= cap;
}

static int32_t lc_wide_to_utf8(const wchar_t *src, char *dst, int32_t cap) {
  if (!src || !dst || cap <= 0) return -1;
  int n = WideCharToMultiByte(CP_UTF8, 0, src, -1, dst, (int)cap, NULL, NULL);
  if (n <= 0 || n > (int)cap) return -1;
  return (int32_t)(n - 1);
}

void lc_ipc_retain(int64_t handle) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (ctx) (void)InterlockedIncrement(&ctx->refcnt);
}

void lc_ipc_release(int64_t handle) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (!ctx) return;
  if (InterlockedDecrement(&ctx->refcnt) == 0) {
    if (ctx->h != INVALID_HANDLE_VALUE) (void)CloseHandle(ctx->h);
    free(ctx);
  }
}

void lc_ipc_shutdown(int64_t handle) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (!ctx) return;
  (void)InterlockedExchange(&ctx->cancelled, 1);
  if (ctx->h != INVALID_HANDLE_VALUE) (void)CancelIoEx(ctx->h, NULL);
}

void lc_ipc_close(int64_t handle) {
  lc_ipc_release(handle);
}

int64_t lc_ipc_connect(const char *path, int32_t timeout_ms) {
  if (!lc_is_valid_win_pipe(path)) return -1;
  wchar_t wpath[260];
  if (!lc_utf8_to_wide(path, wpath, 260)) return -1;
  ULONGLONG deadline = GetTickCount64() + (ULONGLONG)(timeout_ms > 0 ? timeout_ms : 0);
  for (;;) {
    HANDLE h = CreateFileW(
        wpath, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
    if (h != INVALID_HANDLE_VALUE) return lc_alloc_handle(h);
    DWORD err = GetLastError();
    if (err != ERROR_PIPE_BUSY) return -1;
    ULONGLONG now = GetTickCount64();
    if (now >= deadline) return -2;
    ULONGLONG rem = deadline - now;
    DWORD slice = (DWORD)(rem > 50 ? 50 : rem);
    if (!WaitNamedPipeW(wpath, slice)) {
      DWORD werr = GetLastError();
      if (werr != ERROR_SEM_TIMEOUT) return -1;
      if (GetTickCount64() >= deadline) return -2;
    }
  }
}

int32_t lc_ipc_probe(const char *path, int32_t timeout_ms) {
  if (!lc_is_valid_win_pipe(path)) return 0;
  int64_t h = lc_ipc_connect(path, timeout_ms > 0 ? timeout_ms : 50);
  if (h <= 0) return 0;
  lc_ipc_release(h);
  return 1;
}

int32_t lc_ipc_write_all(int64_t handle, const uint8_t *buf, int32_t len, int32_t timeout_ms) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (!ctx || len < 0 || (len > 0 && !buf)) return -1;
  if (len == 0) return InterlockedCompareExchange(&ctx->cancelled, 0, 0) ? -1 : 0;
  ULONGLONG deadline = GetTickCount64() + (ULONGLONG)(timeout_ms > 0 ? timeout_ms : 0);
  int32_t off = 0;
  while (off < len) {
    if (InterlockedCompareExchange(&ctx->cancelled, 0, 0) != 0) return -1;
    OVERLAPPED ov;
    memset(&ov, 0, sizeof(ov));
    ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ov.hEvent) return -1;
    DWORD wrote = 0;
    BOOL ok = WriteFile(ctx->h, buf + off, (DWORD)(len - off), &wrote, &ov);
    if (!ok) {
      DWORD err = GetLastError();
      if (err != ERROR_IO_PENDING) {
        (void)CloseHandle(ov.hEvent);
        return -1;
      }
      int rc = 0;
      for (;;) {
        if (InterlockedCompareExchange(&ctx->cancelled, 0, 0) != 0) {
          (void)CancelIoEx(ctx->h, &ov);
          (void)GetOverlappedResult(ctx->h, &ov, &wrote, TRUE);
          rc = -1;
          break;
        }
        ULONGLONG now = GetTickCount64();
        DWORD wait_ms = 0;
        if (now < deadline) {
          ULONGLONG rem = deadline - now;
          wait_ms = (DWORD)(rem > 25 ? 25 : rem);
        }
        DWORD wr = WaitForSingleObject(ov.hEvent, wait_ms);
        if (wr == WAIT_OBJECT_0) {
          if (!GetOverlappedResult(ctx->h, &ov, &wrote, FALSE)) rc = -1;
          break;
        }
        if (wr != WAIT_TIMEOUT) {
          (void)CancelIoEx(ctx->h, &ov);
          (void)GetOverlappedResult(ctx->h, &ov, &wrote, TRUE);
          rc = -1;
          break;
        }
        if (GetTickCount64() >= deadline) {
          (void)CancelIoEx(ctx->h, &ov);
          BOOL done = GetOverlappedResult(ctx->h, &ov, &wrote, TRUE);
          if (!done) rc = InterlockedCompareExchange(&ctx->cancelled, 0, 0) ? -1 : -2;
          break;
        }
      }
      (void)CloseHandle(ov.hEvent);
      if (rc != 0) return rc;
    } else {
      if (wrote == 0) (void)GetOverlappedResult(ctx->h, &ov, &wrote, FALSE);
      (void)CloseHandle(ov.hEvent);
    }
    if (wrote == 0) return -1;
    off += (int32_t)wrote;
  }
  return 0;
}

int32_t lc_ipc_read_chunk(int64_t handle, uint8_t *buf, int32_t cap, int32_t timeout_ms) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (!ctx || !buf || cap <= 0) return -1;
  if (InterlockedCompareExchange(&ctx->cancelled, 0, 0) != 0) return -1;
  ULONGLONG deadline = GetTickCount64() + (ULONGLONG)(timeout_ms > 0 ? timeout_ms : 0);
  OVERLAPPED ov;
  memset(&ov, 0, sizeof(ov));
  ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
  if (!ov.hEvent) return -1;
  DWORD got = 0;
  BOOL ok = ReadFile(ctx->h, buf, (DWORD)cap, &got, &ov);
  if (ok) {
    if (got == 0) (void)GetOverlappedResult(ctx->h, &ov, &got, FALSE);
    (void)CloseHandle(ov.hEvent);
    return (int32_t)got;
  }
  DWORD err = GetLastError();
  if (err == ERROR_BROKEN_PIPE || err == ERROR_PIPE_NOT_CONNECTED) {
    (void)CloseHandle(ov.hEvent);
    return 0;
  }
  if (err != ERROR_IO_PENDING) {
    (void)CloseHandle(ov.hEvent);
    return -1;
  }
  for (;;) {
    if (InterlockedCompareExchange(&ctx->cancelled, 0, 0) != 0) {
      (void)CancelIoEx(ctx->h, &ov);
      (void)GetOverlappedResult(ctx->h, &ov, &got, TRUE);
      (void)CloseHandle(ov.hEvent);
      return -1;
    }
    ULONGLONG now = GetTickCount64();
    DWORD wait_ms = 0;
    if (now < deadline) {
      ULONGLONG rem = deadline - now;
      wait_ms = (DWORD)(rem > 25 ? 25 : rem);
    }
    DWORD wr = WaitForSingleObject(ov.hEvent, wait_ms);
    if (wr == WAIT_OBJECT_0) {
      BOOL done = GetOverlappedResult(ctx->h, &ov, &got, FALSE);
      DWORD oerr = done ? 0 : GetLastError();
      (void)CloseHandle(ov.hEvent);
      if (done) return (int32_t)got;
      return (oerr == ERROR_BROKEN_PIPE || oerr == ERROR_PIPE_NOT_CONNECTED) ? 0 : -1;
    }
    if (wr != WAIT_TIMEOUT) {
      (void)CancelIoEx(ctx->h, &ov);
      (void)GetOverlappedResult(ctx->h, &ov, &got, TRUE);
      (void)CloseHandle(ov.hEvent);
      return -1;
    }
    if (GetTickCount64() >= deadline) {
      (void)CancelIoEx(ctx->h, &ov);
      BOOL done = GetOverlappedResult(ctx->h, &ov, &got, TRUE);
      DWORD oerr = done ? 0 : GetLastError();
      (void)CloseHandle(ov.hEvent);
      if (InterlockedCompareExchange(&ctx->cancelled, 0, 0) != 0) return -1;
      if (done && got > 0) return (int32_t)got;
      if (oerr == ERROR_BROKEN_PIPE || oerr == ERROR_PIPE_NOT_CONNECTED) return 0;
      return -2;
    }
  }
}

int32_t lc_host_env(const char *name, char *out, int32_t cap) {
  if (!name || !out || cap <= 0) return -1;
  wchar_t wname[256];
  wchar_t wval[2048];
  if (!lc_utf8_to_wide(name, wname, 256)) return -1;
  DWORD n = GetEnvironmentVariableW(wname, wval, 2048);
  if (n == 0 || n >= 2048) return -1;
  return lc_wide_to_utf8(wval, out, cap);
}

int32_t lc_host_exe_path(char *out, int32_t cap) {
  if (!out || cap <= 0) return -1;
  wchar_t wbuf[1024];
  DWORD n = GetModuleFileNameW(NULL, wbuf, 1024);
  if (n == 0 || n >= 1024) return -1;
  return lc_wide_to_utf8(wbuf, out, cap);
}

int32_t lc_host_path_kind(const char *path) {
  if (!path || !*path) return 0;
  wchar_t wpath[2048];
  if (!lc_utf8_to_wide(path, wpath, 2048)) return 0;
  DWORD attr = GetFileAttributesW(wpath);
  if (attr == INVALID_FILE_ATTRIBUTES) return 0;
  return (attr & FILE_ATTRIBUTE_DIRECTORY) ? 2 : 1;
}

int64_t lc_ipc_unix_listen(const char *path) { (void)path; return -1; }
int64_t lc_ipc_unix_accept(int64_t server_fd, int32_t timeout_ms) { (void)server_fd; (void)timeout_ms; return -1; }
int32_t lc_ipc_set_sndbuf(int64_t handle, int32_t bytes) { (void)handle; (void)bytes; return -1; }

#else
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

typedef struct LcIpcHandle {
  int fd;
  _Atomic int refcnt;
  _Atomic int cancelled;
} LcIpcHandle;

static LcIpcHandle *lc_from_handle(int64_t handle) {
  if (handle <= 0) return NULL;
  return (LcIpcHandle *)(uintptr_t)handle;
}

static int64_t lc_alloc_handle(int fd) {
  LcIpcHandle *ctx = (LcIpcHandle *)malloc(sizeof(LcIpcHandle));
  if (!ctx) {
    (void)close(fd);
    return -1;
  }
  ctx->fd = fd;
  atomic_init(&ctx->refcnt, 1);
  atomic_init(&ctx->cancelled, 0);
  return (int64_t)(uintptr_t)ctx;
}

static int64_t lc_monotonic_ms(void) {
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
  return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void lc_configure_fd(int fd) {
  (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
  int fl = fcntl(fd, F_GETFL, 0);
  if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
#ifdef __APPLE__
  int one = 1;
  (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
}

void lc_ipc_retain(int64_t handle) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (ctx) (void)atomic_fetch_add(&ctx->refcnt, 1);
}

void lc_ipc_release(int64_t handle) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (!ctx) return;
  if (atomic_fetch_sub(&ctx->refcnt, 1) == 1) {
    if (ctx->fd >= 0) (void)close(ctx->fd);
    free(ctx);
  }
}

void lc_ipc_shutdown(int64_t handle) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (!ctx) return;
  atomic_store(&ctx->cancelled, 1);
  if (ctx->fd >= 0) (void)shutdown(ctx->fd, SHUT_RDWR);
}

void lc_ipc_close(int64_t handle) {
  lc_ipc_release(handle);
}

int64_t lc_ipc_connect(const char *path, int32_t timeout_ms) {
  if (!path || !*path) return -1;
  struct sockaddr_un addr;
  size_t len = strlen(path);
  if (len >= sizeof(addr.sun_path)) return -1;
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  lc_configure_fd(fd);
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  memcpy(addr.sun_path, path, len + 1);
  int64_t deadline = lc_monotonic_ms() + (int64_t)(timeout_ms > 0 ? timeout_ms : 0);
  for (;;) {
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) return lc_alloc_handle(fd);
    int err = errno;
    if (err == EINTR) continue;
    if (err == EINPROGRESS) {
      for (;;) {
        int64_t now = lc_monotonic_ms();
        if (now >= deadline) {
          (void)close(fd);
          return -2;
        }
        int64_t rem = deadline - now;
        int wait_ms = (rem > 25) ? 25 : (int)rem;
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLOUT;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, wait_ms);
        if (pr < 0) {
          if (errno == EINTR) continue;
          (void)close(fd);
          return -1;
        }
        if (pr == 0) continue;
        int so_err = 0;
        socklen_t slen = (socklen_t)sizeof(so_err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) != 0 || so_err != 0) {
          (void)close(fd);
          return -1;
        }
        return lc_alloc_handle(fd);
      }
    }
    if (err == EAGAIN || err == EWOULDBLOCK) {
      int64_t now = lc_monotonic_ms();
      if (now >= deadline) {
        (void)close(fd);
        return -2;
      }
      int64_t rem = deadline - now;
      int wait_ms = (rem > 5) ? 5 : (int)rem;
      (void)poll(NULL, 0, wait_ms);
      continue;
    }
    (void)close(fd);
    return -1;
  }
}

int32_t lc_ipc_probe(const char *path, int32_t timeout_ms) {
  if (lc_is_valid_win_pipe(path)) return 0;
  int64_t h = lc_ipc_connect(path, timeout_ms > 0 ? timeout_ms : 50);
  if (h <= 0) return 0;
  lc_ipc_release(h);
  return 1;
}

int32_t lc_ipc_write_all(int64_t handle, const uint8_t *buf, int32_t len, int32_t timeout_ms) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (!ctx || len < 0 || (len > 0 && !buf)) return -1;
  if (len == 0) return atomic_load(&ctx->cancelled) ? -1 : 0;
  int flags = 0;
#ifdef MSG_NOSIGNAL
  flags = MSG_NOSIGNAL;
#endif
  int64_t deadline = lc_monotonic_ms() + (int64_t)(timeout_ms > 0 ? timeout_ms : 0);
  int32_t off = 0;
  while (off < len) {
    if (atomic_load(&ctx->cancelled) != 0) return -1;
    ssize_t n = send(ctx->fd, buf + off, (size_t)(len - off), flags);
    if (n > 0) {
      off += (int32_t)n;
      continue;
    }
    if (n == 0) return -1;
    int err = errno;
    if (err == EINTR) continue;
    if (err == EAGAIN || err == EWOULDBLOCK) {
      if (atomic_load(&ctx->cancelled) != 0) return -1;
      int64_t now = lc_monotonic_ms();
      if (now >= deadline) return -2;
      int64_t rem = deadline - now;
      int wait_ms = (rem > 25) ? 25 : (int)rem;
      struct pollfd pfd;
      pfd.fd = ctx->fd;
      pfd.events = POLLOUT;
      pfd.revents = 0;
      int pr = poll(&pfd, 1, wait_ms);
      if (pr < 0) {
        if (errno == EINTR) continue;
        return -1;
      }
      if (pr > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) return -1;
      continue;
    }
    return -1;
  }
  return 0;
}

int32_t lc_ipc_read_chunk(int64_t handle, uint8_t *buf, int32_t cap, int32_t timeout_ms) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (!ctx || !buf || cap <= 0) return -1;
  int64_t deadline = lc_monotonic_ms() + (int64_t)(timeout_ms > 0 ? timeout_ms : 0);
  for (;;) {
    if (atomic_load(&ctx->cancelled) != 0) return -1;
    int64_t now = lc_monotonic_ms();
    int wait_ms = 0;
    if (now < deadline) {
      int64_t rem = deadline - now;
      wait_ms = (rem > 25) ? 25 : (int)rem;
    }
    struct pollfd pfd;
    pfd.fd = ctx->fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, wait_ms);
    if (pr < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    if (pr == 0) {
      if (atomic_load(&ctx->cancelled) != 0) return -1;
      if (lc_monotonic_ms() >= deadline) return -2;
      continue;
    }
    if (pfd.revents & POLLNVAL) return -1;
    ssize_t n = recv(ctx->fd, buf, (size_t)cap, 0);
    if (n < 0) {
      int err = errno;
      if (err == EINTR) continue;
      if (err == EAGAIN || err == EWOULDBLOCK) {
        if (lc_monotonic_ms() >= deadline) return -2;
        continue;
      }
      return -1;
    }
    return (int32_t)n;
  }
}

int32_t lc_host_env(const char *name, char *out, int32_t cap) {
  if (!name || !out || cap <= 0) return -1;
  const char *v = getenv(name);
  if (!v) return -1;
  size_t len = strlen(v);
  if (len >= (size_t)cap) return -1;
  memcpy(out, v, len + 1);
  return (int32_t)len;
}

int32_t lc_host_exe_path(char *out, int32_t cap) {
  if (!out || cap <= 1) return -1;
#ifdef __APPLE__
  uint32_t sz = (uint32_t)cap;
  if (_NSGetExecutablePath(out, &sz) != 0) return -1;
  return (int32_t)strlen(out);
#else
  ssize_t n = readlink("/proc/self/exe", out, (size_t)(cap - 1));
  if (n <= 0 || n >= (ssize_t)cap) return -1;
  out[n] = '\0';
  return (int32_t)n;
#endif
}

int32_t lc_host_path_kind(const char *path) {
  if (!path || !*path) return 0;
  struct stat st;
  if (stat(path, &st) != 0) return 0;
  if (S_ISREG(st.st_mode)) return 1;
  if (S_ISDIR(st.st_mode)) return 2;
  return 0;
}

int64_t lc_ipc_unix_listen(const char *path) {
  if (!path || !*path) return -1;
  struct sockaddr_un addr;
  size_t len = strlen(path);
  if (len >= sizeof(addr.sun_path)) return -1;
  (void)unlink(path);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  lc_configure_fd(fd);
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  memcpy(addr.sun_path, path, len + 1);
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 16) != 0) {
    (void)close(fd);
    return -1;
  }
  return lc_alloc_handle(fd);
}

int64_t lc_ipc_unix_accept(int64_t server_fd, int32_t timeout_ms) {
  LcIpcHandle *srv = lc_from_handle(server_fd);
  if (!srv) return -1;
  int64_t deadline = lc_monotonic_ms() + (int64_t)(timeout_ms > 0 ? timeout_ms : 0);
  for (;;) {
    if (atomic_load(&srv->cancelled) != 0) return -1;
    int64_t now = lc_monotonic_ms();
    int wait_ms = 0;
    if (now < deadline) {
      int64_t rem = deadline - now;
      wait_ms = (rem > 25) ? 25 : (int)rem;
    }
    struct pollfd pfd;
    pfd.fd = srv->fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, wait_ms);
    if (pr < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    if (pr == 0) {
      if (lc_monotonic_ms() >= deadline) return -2;
      continue;
    }
    int cfd = accept(srv->fd, NULL, NULL);
    if (cfd < 0) {
      if (errno == EINTR) continue;
      if (errno == EAGAIN || errno == EWOULDBLOCK) {
        if (lc_monotonic_ms() >= deadline) return -2;
        continue;
      }
      return -1;
    }
    lc_configure_fd(cfd);
    return lc_alloc_handle(cfd);
  }
}

int32_t lc_ipc_set_sndbuf(int64_t handle, int32_t bytes) {
  LcIpcHandle *ctx = lc_from_handle(handle);
  if (!ctx || bytes <= 0) return -1;
  int sz = (int)bytes;
  return setsockopt(ctx->fd, SOL_SOCKET, SO_SNDBUF, &sz, sizeof(sz)) == 0 ? 0 : -1;
}
#endif
