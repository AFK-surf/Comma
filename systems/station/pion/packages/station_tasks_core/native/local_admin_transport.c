// Cross-platform OS transport for LocalAdmin HTTP/1.1:
// - POSIX (Linux/macOS): Unix domain socket (`chmod 0600`, atomic handoff + owner cleanup,
//   self-pipe wakeup for safe concurrent stop -> join -> close, `MSG_NOSIGNAL` / `SO_NOSIGPIPE`,
//   10s `SO_RCVTIMEO`/`SO_SNDTIMEO`).
// - Windows: Named Pipe (`PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED`,
//   `PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS`,
//   `ConnectNamedPipe` + `CancelIoEx` clean stop -> join -> close, 10s overlapped I/O timeout).

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LA_IO_TIMEOUT_MS 10000

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>
#endif

static int ascii_ci_starts_with(const char *s, size_t len, const char *prefix) {
  size_t plen = strlen(prefix);
  if (len < plen) return 0;
  for (size_t i = 0; i < plen; i++) {
    unsigned char a = (unsigned char)s[i];
    unsigned char b = (unsigned char)prefix[i];
    if (a >= 'A' && a <= 'Z') a = (unsigned char)(a + 32);
    if (b >= 'A' && b <= 'Z') b = (unsigned char)(b + 32);
    if (a != b) return 0;
  }
  return 1;
}

static int64_t find_header_end(const char *buf, size_t len) {
  if (len < 4) return -1;
  for (size_t i = 0; i + 3 < len; i++) {
    if (buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n') {
      return (int64_t)i;
    }
  }
  return -1;
}

// Strict Content-Length parser:
// - returns >= 0 if absent (0) or valid non-negative decimal integer
// - returns -1 on empty, negative, non-digit, or conflicting duplicate Content-Length headers
static int64_t parse_content_length(const char *buf, size_t head_len) {
  int found = 0;
  int64_t result = 0;
  size_t i = 0;
  while (i < head_len) {
    size_t line_start = i;
    while (i < head_len && buf[i] != '\n') i++;
    size_t line_end = i;
    if (line_end > line_start && buf[line_end - 1] == '\r') line_end--;
    if (i < head_len && buf[i] == '\n') i++;
    size_t line_len = line_end - line_start;
    if (ascii_ci_starts_with(buf + line_start, line_len, "content-length:")) {
      const char *p = buf + line_start + 15;
      const char *end = buf + line_end;
      while (p < end && (*p == ' ' || *p == '\t')) p++;
      while (end > p && (end[-1] == ' ' || end[-1] == '\t')) end--;
      if (p >= end) return -1;
      int64_t val = 0;
      while (p < end) {
        if (*p < '0' || *p > '9') return -1;
        if (val <= 1000000000LL) {
          val = val * 10 + (*p - '0');
        } else {
          val = 1000000001LL;
        }
        p++;
      }
      if (found && val != result) return -1;
      found = 1;
      result = val;
    }
  }
  return found ? result : 0;
}

void la_transport_free(void *ptr) {
  free(ptr);
}

#ifdef _WIN32

typedef struct {
  char *address;
  HANDLE stop_event;
  HANDLE pending_pipe;
  CRITICAL_SECTION mu;
  int closed;
} LaListener;

typedef struct {
  HANDLE pipe;
} LaConn;

static HANDLE create_pipe_instance(const char *address) {
  return CreateNamedPipeA(
      address,
      PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
      PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
      PIPE_UNLIMITED_INSTANCES,
      65536,
      65536,
      0,
      NULL);
}

int64_t la_transport_listen(const char *address) {
  if (!address || !*address) return 0;
  HANDLE first = create_pipe_instance(address);
  if (first == INVALID_HANDLE_VALUE) return 0;
  HANDLE stop_ev = CreateEventA(NULL, TRUE, FALSE, NULL);
  if (!stop_ev) {
    CloseHandle(first);
    return 0;
  }
  LaListener *l = (LaListener *)calloc(1, sizeof(LaListener));
  if (!l) {
    CloseHandle(stop_ev);
    CloseHandle(first);
    return 0;
  }
  size_t alen = strlen(address);
  l->address = (char *)malloc(alen + 1);
  if (!l->address) {
    free(l);
    CloseHandle(stop_ev);
    CloseHandle(first);
    return 0;
  }
  memcpy(l->address, address, alen + 1);
  l->stop_event = stop_ev;
  l->pending_pipe = first;
  l->closed = 0;
  InitializeCriticalSection(&l->mu);
  return (int64_t)(intptr_t)l;
}

// Thread-safe shutdown signal: wakes any concurrent la_transport_accept() without freeing
// listener resources. Caller must join the accept thread before calling la_transport_close().
void la_transport_stop(int64_t handle) {
  LaListener *l = (LaListener *)(intptr_t)handle;
  if (!l) return;
  EnterCriticalSection(&l->mu);
  l->closed = 1;
  SetEvent(l->stop_event);
  HANDLE p = l->pending_pipe;
  LeaveCriticalSection(&l->mu);
  if (p != INVALID_HANDLE_VALUE) {
    CancelIoEx(p, NULL);
  }
}

void *la_transport_accept(int64_t handle, int timeout_ms) {
  LaListener *l = (LaListener *)(intptr_t)handle;
  if (!l) return NULL;
  EnterCriticalSection(&l->mu);
  if (l->closed) {
    LeaveCriticalSection(&l->mu);
    return NULL;
  }
  HANDLE pipe = l->pending_pipe;
  if (pipe == INVALID_HANDLE_VALUE) {
    pipe = create_pipe_instance(l->address);
    l->pending_pipe = pipe;
  }
  LeaveCriticalSection(&l->mu);
  if (pipe == INVALID_HANDLE_VALUE) return NULL;

  OVERLAPPED ov;
  memset(&ov, 0, sizeof(ov));
  ov.hEvent = CreateEventA(NULL, TRUE, FALSE, NULL);
  if (!ov.hEvent) return NULL;

  BOOL ok = ConnectNamedPipe(pipe, &ov);
  DWORD err = ok ? ERROR_SUCCESS : GetLastError();
  int connected = 0;
  if (ok || err == ERROR_PIPE_CONNECTED) {
    connected = 1;
  } else if (err == ERROR_IO_PENDING) {
    HANDLE waits[2] = {ov.hEvent, l->stop_event};
    DWORD wait_ms = timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms;
    DWORD wres = WaitForMultipleObjects(2, waits, FALSE, wait_ms);
    if (wres == WAIT_OBJECT_0) {
      DWORD dummy = 0;
      if (GetOverlappedResult(pipe, &ov, &dummy, FALSE)) {
        connected = 1;
      }
    } else {
      CancelIoEx(pipe, &ov);
      DWORD dummy = 0;
      GetOverlappedResult(pipe, &ov, &dummy, TRUE);
    }
  }
  CloseHandle(ov.hEvent);
  if (!connected) return NULL;

  EnterCriticalSection(&l->mu);
  if (l->closed) {
    l->pending_pipe = INVALID_HANDLE_VALUE;
    LeaveCriticalSection(&l->mu);
    DisconnectNamedPipe(pipe);
    CloseHandle(pipe);
    return NULL;
  }
  l->pending_pipe = create_pipe_instance(l->address);
  LeaveCriticalSection(&l->mu);

  LaConn *c = (LaConn *)malloc(sizeof(LaConn));
  if (!c) {
    DisconnectNamedPipe(pipe);
    CloseHandle(pipe);
    return NULL;
  }
  c->pipe = pipe;
  return (void *)c;
}

static int win_read_overlapped(HANDLE pipe, char *dst, DWORD cap, DWORD *out_n) {
  OVERLAPPED ov;
  memset(&ov, 0, sizeof(ov));
  ov.hEvent = CreateEventA(NULL, TRUE, FALSE, NULL);
  if (!ov.hEvent) return 0;
  DWORD n = 0;
  BOOL ok = ReadFile(pipe, dst, cap, &n, &ov);
  if (!ok) {
    DWORD err = GetLastError();
    if (err == ERROR_IO_PENDING) {
      DWORD wres = WaitForSingleObject(ov.hEvent, LA_IO_TIMEOUT_MS);
      if (wres == WAIT_OBJECT_0) {
        ok = GetOverlappedResult(pipe, &ov, &n, FALSE);
      } else {
        CancelIoEx(pipe, &ov);
        DWORD dummy = 0;
        GetOverlappedResult(pipe, &ov, &dummy, TRUE);
        ok = FALSE;
        n = 0;
      }
    }
  }
  CloseHandle(ov.hEvent);
  *out_n = n;
  return ok ? 1 : 0;
}

static int win_write_overlapped(HANDLE pipe, const char *src, DWORD len) {
  DWORD off = 0;
  while (off < len) {
    OVERLAPPED ov;
    memset(&ov, 0, sizeof(ov));
    ov.hEvent = CreateEventA(NULL, TRUE, FALSE, NULL);
    if (!ov.hEvent) return 0;
    DWORD n = 0;
    BOOL ok = WriteFile(pipe, src + off, len - off, &n, &ov);
    if (!ok) {
      DWORD err = GetLastError();
      if (err == ERROR_IO_PENDING) {
        DWORD wres = WaitForSingleObject(ov.hEvent, LA_IO_TIMEOUT_MS);
        if (wres == WAIT_OBJECT_0) {
          ok = GetOverlappedResult(pipe, &ov, &n, FALSE);
        } else {
          CancelIoEx(pipe, &ov);
          DWORD dummy = 0;
          GetOverlappedResult(pipe, &ov, &dummy, TRUE);
          ok = FALSE;
          n = 0;
        }
      }
    }
    CloseHandle(ov.hEvent);
    if (!ok || n == 0) return 0;
    off += n;
  }
  return 1;
}

// out_err: 0 = ok, 1 = 413 payload_too_large, 2 = 400 bad_request (invalid Content-Length)
void *la_transport_read_request(void *conn, int max_body_bytes, int64_t *out_len, int *out_err) {
  *out_len = 0;
  *out_err = 0;
  LaConn *c = (LaConn *)conn;
  if (!c) return NULL;
  const size_t max_head = 16384;
  const size_t max_total = max_head + (size_t)(max_body_bytes > 0 ? max_body_bytes : 65536) + 16;
  size_t cap = 4096;
  size_t len = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) return NULL;

  int64_t head_end = -1;
  int64_t content_len = 0;
  for (;;) {
    if (head_end >= 0) {
      size_t need = (size_t)head_end + 4 + (size_t)content_len;
      if (len >= need) {
        *out_len = (int64_t)need;
        return (void *)buf;
      }
    }
    if (len + 4096 > cap) {
      size_t next_cap = cap * 2;
      if (next_cap > max_total + 4096) next_cap = max_total + 4096;
      if (next_cap <= cap) {
        *out_err = 1;
        free(buf);
        return NULL;
      }
      char *nb = (char *)realloc(buf, next_cap);
      if (!nb) {
        free(buf);
        return NULL;
      }
      buf = nb;
      cap = next_cap;
    }
    DWORD got = 0;
    if (!win_read_overlapped(c->pipe, buf + len, (DWORD)(cap - len), &got) || got == 0) {
      break;
    }
    len += (size_t)got;
    if (head_end < 0) {
      head_end = find_header_end(buf, len);
      if (head_end >= 0) {
        content_len = parse_content_length(buf, (size_t)head_end);
        if (content_len < 0) {
          *out_err = 2;
          free(buf);
          return NULL;
        }
        if (content_len > (int64_t)max_body_bytes) {
          *out_err = 1;
          free(buf);
          return NULL;
        }
      } else if (len > max_head) {
        *out_err = 1;
        free(buf);
        return NULL;
      }
    }
  }
  if (head_end >= 0 && content_len >= 0 && len >= (size_t)head_end + 4 + (size_t)content_len) {
    *out_len = (int64_t)((size_t)head_end + 4 + (size_t)content_len);
    return (void *)buf;
  }
  free(buf);
  return NULL;
}

int la_transport_write_all(void *conn, const char *data, int64_t len) {
  LaConn *c = (LaConn *)conn;
  if (!c || !data || len < 0) return 0;
  return win_write_overlapped(c->pipe, data, (DWORD)len);
}

void la_transport_close_conn(void *conn) {
  LaConn *c = (LaConn *)conn;
  if (!c) return;
  FlushFileBuffers(c->pipe);
  DisconnectNamedPipe(c->pipe);
  CloseHandle(c->pipe);
  free(c);
}

// Destroys listener resources. Must be called only after any accept thread has stopped and joined.
int la_transport_close(int64_t handle) {
  LaListener *l = (LaListener *)(intptr_t)handle;
  if (!l) return 0;
  la_transport_stop(handle);
  EnterCriticalSection(&l->mu);
  HANDLE p = l->pending_pipe;
  l->pending_pipe = INVALID_HANDLE_VALUE;
  LeaveCriticalSection(&l->mu);
  if (p != INVALID_HANDLE_VALUE) {
    CloseHandle(p);
  }
  CloseHandle(l->stop_event);
  DeleteCriticalSection(&l->mu);
  free(l->address);
  free(l);
  return 1;
}

void *la_transport_client_request(const char *address, const char *req, int64_t req_len, int64_t *out_len) {
  *out_len = 0;
  if (!address || !req || req_len <= 0) return NULL;
  HANDLE h = CreateFileA(
      address, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
  if (h == INVALID_HANDLE_VALUE) return NULL;
  if (!win_write_overlapped(h, req, (DWORD)req_len)) {
    CloseHandle(h);
    return NULL;
  }
  size_t cap = 4096;
  size_t len = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) {
    CloseHandle(h);
    return NULL;
  }
  for (;;) {
    if (len + 4096 > cap) {
      cap *= 2;
      char *nb = (char *)realloc(buf, cap);
      if (!nb) {
        free(buf);
        CloseHandle(h);
        return NULL;
      }
      buf = nb;
    }
    DWORD got = 0;
    if (!win_read_overlapped(h, buf + len, (DWORD)(cap - len), &got) || got == 0) break;
    len += (size_t)got;
  }
  CloseHandle(h);
  *out_len = (int64_t)len;
  return (void *)buf;
}

#else

typedef struct {
  int listen_fd;
  int wake_r;
  int wake_w;
  int stopped;
  char *path;
  dev_t dev;
  ino_t ino;
  int has_stat;
} LaListener;

typedef struct {
  int fd;
} LaConn;

static void posix_configure_conn_socket(int fd) {
  int flags = fcntl(fd, F_GETFD);
  if (flags >= 0) fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
  struct timeval tv;
  tv.tv_sec = LA_IO_TIMEOUT_MS / 1000;
  tv.tv_usec = (LA_IO_TIMEOUT_MS % 1000) * 1000;
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
}

static int posix_send_flags(void) {
#ifdef MSG_NOSIGNAL
  return MSG_NOSIGNAL;
#else
  return 0;
#endif
}

int64_t la_transport_listen(const char *address) {
  if (!address || !*address) return 0;
  struct sockaddr_un addr;
  memset(&addr, 0, sizeof(addr));
  if (strlen(address) >= sizeof(addr.sun_path)) return 0;
  addr.sun_family = AF_UNIX;
  // SIGUSR2 starts the successor while the old listener is still serving.
  struct stat st;
  if (lstat(address, &st) == 0 && !S_ISSOCK(st.st_mode)) return 0;
  static unsigned sequence;
  const char *slash = strrchr(address, '/');
  int dir_len = slash ? (int)(slash + 1 - address) : 0;
  char *tmp = addr.sun_path;
  int n = snprintf(tmp, sizeof(addr.sun_path), "%.*s.a%x.%u", dir_len, address,
                   (unsigned)getpid() & 0xffffu, __atomic_add_fetch(&sequence, 1, __ATOMIC_RELAXED) % 1000u);
  if (n < 0 || (size_t)n >= sizeof(addr.sun_path)) return 0;

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return 0;
  int flags = fcntl(fd, F_GETFD);
  if (flags >= 0) fcntl(fd, F_SETFD, flags | FD_CLOEXEC);

  // Parent directory `<data>/run/` is already 0700; avoid non-thread-safe process-global umask().
  unlink(tmp);
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    close(fd);
    return 0;
  }
  if (chmod(tmp, 0600) != 0 || listen(fd, 32) != 0) {
    close(fd);
    unlink(tmp);
    return 0;
  }

  int pfd[2] = {-1, -1};
  if (pipe(pfd) != 0) {
    close(fd);
    unlink(tmp);
    return 0;
  }
  for (int i = 0; i < 2; i++) {
    int f = fcntl(pfd[i], F_GETFD);
    if (f >= 0) fcntl(pfd[i], F_SETFD, f | FD_CLOEXEC);
    int fl = fcntl(pfd[i], F_GETFL);
    if (fl >= 0) fcntl(pfd[i], F_SETFL, fl | O_NONBLOCK);
  }

  LaListener *l = (LaListener *)calloc(1, sizeof(LaListener));
  if (!l) {
    close(pfd[0]);
    close(pfd[1]);
    close(fd);
    unlink(tmp);
    return 0;
  }
  l->listen_fd = fd;
  l->wake_r = pfd[0];
  l->wake_w = pfd[1];
  l->stopped = 0;
  l->path = strdup(address);
  // Publish only after all listener resources have been allocated.
  if (!l->path || rename(tmp, address) != 0) {
    free(l->path);
    close(pfd[0]);
    close(pfd[1]);
    close(fd);
    unlink(tmp);
    free(l);
    return 0;
  }
  if (lstat(address, &st) == 0) {
    l->dev = st.st_dev;
    l->ino = st.st_ino;
    l->has_stat = 1;
  }
  return (int64_t)(intptr_t)l;
}

// Thread-safe shutdown signal: wakes any concurrent poll() in la_transport_accept() without
// closing fds or freeing listener memory. Caller must join accept thread before la_transport_close().
void la_transport_stop(int64_t handle) {
  LaListener *l = (LaListener *)(intptr_t)handle;
  if (!l) return;
  __atomic_store_n(&l->stopped, 1, __ATOMIC_RELEASE);
  int wfd = __atomic_load_n(&l->wake_w, __ATOMIC_ACQUIRE);
  if (wfd >= 0) {
    char b = 1;
    ssize_t ignored = write(wfd, &b, 1);
    (void)ignored;
  }
}

void *la_transport_accept(int64_t handle, int timeout_ms) {
  LaListener *l = (LaListener *)(intptr_t)handle;
  if (!l || l->listen_fd < 0) return NULL;
  if (__atomic_load_n(&l->stopped, __ATOMIC_ACQUIRE)) return NULL;

  struct pollfd pfds[2];
  pfds[0].fd = l->listen_fd;
  pfds[0].events = POLLIN;
  pfds[0].revents = 0;
  pfds[1].fd = l->wake_r;
  pfds[1].events = POLLIN;
  pfds[1].revents = 0;

  int prc = poll(pfds, 2, timeout_ms);
  if (prc <= 0) return NULL;
  if (__atomic_load_n(&l->stopped, __ATOMIC_ACQUIRE)) return NULL;
  if (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)) return NULL;
  if (!(pfds[0].revents & POLLIN)) return NULL;

  int cfd = accept(l->listen_fd, NULL, NULL);
  if (cfd < 0) return NULL;
  posix_configure_conn_socket(cfd);

  LaConn *c = (LaConn *)malloc(sizeof(LaConn));
  if (!c) {
    close(cfd);
    return NULL;
  }
  c->fd = cfd;
  return (void *)c;
}

// out_err: 0 = ok, 1 = 413 payload_too_large, 2 = 400 bad_request (invalid Content-Length)
void *la_transport_read_request(void *conn, int max_body_bytes, int64_t *out_len, int *out_err) {
  *out_len = 0;
  *out_err = 0;
  LaConn *c = (LaConn *)conn;
  if (!c || c->fd < 0) return NULL;
  const size_t max_head = 16384;
  const size_t max_total = max_head + (size_t)(max_body_bytes > 0 ? max_body_bytes : 65536) + 16;
  size_t cap = 4096;
  size_t len = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) return NULL;

  int64_t head_end = -1;
  int64_t content_len = 0;
  for (;;) {
    if (head_end >= 0) {
      size_t need = (size_t)head_end + 4 + (size_t)content_len;
      if (len >= need) {
        *out_len = (int64_t)need;
        return (void *)buf;
      }
    }
    if (len + 4096 > cap) {
      size_t next_cap = cap * 2;
      if (next_cap > max_total + 4096) next_cap = max_total + 4096;
      if (next_cap <= cap) {
        *out_err = 1;
        free(buf);
        return NULL;
      }
      char *nb = (char *)realloc(buf, next_cap);
      if (!nb) {
        free(buf);
        return NULL;
      }
      buf = nb;
      cap = next_cap;
    }
    ssize_t n = recv(c->fd, buf + len, cap - len, 0);
    if (n < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (n == 0) break;
    len += (size_t)n;
    if (head_end < 0) {
      head_end = find_header_end(buf, len);
      if (head_end >= 0) {
        content_len = parse_content_length(buf, (size_t)head_end);
        if (content_len < 0) {
          *out_err = 2;
          free(buf);
          return NULL;
        }
        if (content_len > (int64_t)max_body_bytes) {
          *out_err = 1;
          free(buf);
          return NULL;
        }
      } else if (len > max_head) {
        *out_err = 1;
        free(buf);
        return NULL;
      }
    }
  }
  if (head_end >= 0 && content_len >= 0 && len >= (size_t)head_end + 4 + (size_t)content_len) {
    *out_len = (int64_t)((size_t)head_end + 4 + (size_t)content_len);
    return (void *)buf;
  }
  free(buf);
  return NULL;
}

int la_transport_write_all(void *conn, const char *data, int64_t len) {
  LaConn *c = (LaConn *)conn;
  if (!c || c->fd < 0 || !data || len < 0) return 0;
  int flags = posix_send_flags();
  int64_t off = 0;
  while (off < len) {
    ssize_t n = send(c->fd, data + off, (size_t)(len - off), flags);
    if (n < 0) {
      if (errno == EINTR) continue;
      return 0;
    }
    if (n == 0) return 0;
    off += (int64_t)n;
  }
  return 1;
}

void la_transport_close_conn(void *conn) {
  LaConn *c = (LaConn *)conn;
  if (!c) return;
  if (c->fd >= 0) close(c->fd);
  free(c);
}

// Destroys listener resources. Must be called only after any accept thread has stopped and joined.
int la_transport_close(int64_t handle) {
  LaListener *l = (LaListener *)(intptr_t)handle;
  if (!l) return 0;
  la_transport_stop(handle);
  if (l->wake_w >= 0) {
    close(l->wake_w);
    l->wake_w = -1;
  }
  if (l->wake_r >= 0) {
    close(l->wake_r);
    l->wake_r = -1;
  }
  if (l->listen_fd >= 0) {
    close(l->listen_fd);
    l->listen_fd = -1;
  }
  struct stat st;
  int removed = l->has_stat && lstat(l->path, &st) == 0 &&
                st.st_dev == l->dev && st.st_ino == l->ino && unlink(l->path) == 0;
  free(l->path);
  free(l);
  return removed;
}

void *la_transport_client_request(const char *address, const char *req, int64_t req_len, int64_t *out_len) {
  *out_len = 0;
  if (!address || !req || req_len <= 0) return NULL;
  struct sockaddr_un addr;
  memset(&addr, 0, sizeof(addr));
  if (strlen(address) >= sizeof(addr.sun_path)) return NULL;
  addr.sun_family = AF_UNIX;
  memcpy(addr.sun_path, address, strlen(address) + 1);

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return NULL;
  posix_configure_conn_socket(fd);
  if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    close(fd);
    return NULL;
  }
  int flags = posix_send_flags();
  int64_t off = 0;
  while (off < req_len) {
    ssize_t n = send(fd, req + off, (size_t)(req_len - off), flags);
    if (n < 0) {
      if (errno == EINTR) continue;
      close(fd);
      return NULL;
    }
    if (n == 0) {
      close(fd);
      return NULL;
    }
    off += (int64_t)n;
  }
  size_t cap = 4096;
  size_t len = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) {
    close(fd);
    return NULL;
  }
  for (;;) {
    if (len + 4096 > cap) {
      cap *= 2;
      char *nb = (char *)realloc(buf, cap);
      if (!nb) {
        free(buf);
        close(fd);
        return NULL;
      }
      buf = nb;
    }
    ssize_t n = recv(fd, buf + len, cap - len, 0);
    if (n < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (n == 0) break;
    len += (size_t)n;
  }
  close(fd);
  *out_len = (int64_t)len;
  return (void *)buf;
}

#endif
