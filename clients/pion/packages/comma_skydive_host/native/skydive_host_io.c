/* Cross-platform minimal I/O helpers for SkydiveHost:
 * clocks, CSPRNG bytes, non-blocking threaded stdin queue, stdout writer,
 * path canonicalization, loopback TCP listener for OAuth callback on 127.0.0.1:1455, and the system's HTTP proxy
 * settings for the HTTPS client (http_client.pion). */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <bcrypt.h>
#include <io.h>
static int g_wsa_init = 0;
static void ensure_wsa(void) {
  if (!g_wsa_init) {
    WSADATA d;
    if (WSAStartup(MAKEWORD(2, 2), &d) == 0) g_wsa_init = 1;
  }
}
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#endif

int64_t sd_now_ms(void) {
#ifdef _WIN32
  FILETIME ft;
  GetSystemTimeAsFileTime(&ft);
  uint64_t t = ((uint64_t)ft.dwHighDateTime << 32) | ft.dwLowDateTime;
  return (int64_t)((t - 116444736000000000ULL) / 10000ULL);
#else
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
#endif
}

int64_t sd_mono_us(void) {
#ifdef _WIN32
  LARGE_INTEGER freq, cnt;
  QueryPerformanceFrequency(&freq);
  QueryPerformanceCounter(&cnt);
  int64_t hz = freq.QuadPart ? freq.QuadPart : 1;
  return (cnt.QuadPart / hz) * 1000000LL + (cnt.QuadPart % hz) * 1000000LL / hz;
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000LL + (int64_t)(ts.tv_nsec / 1000L);
#endif
}

void sd_sleep_ms(int32_t ms) {
  if (ms <= 0) return;
#ifdef _WIN32
  Sleep((DWORD)ms);
#else
  struct timespec ts;
  ts.tv_sec = ms / 1000;
  ts.tv_nsec = (long)(ms % 1000) * 1000000L;
  nanosleep(&ts, NULL);
#endif
}

int32_t sd_random_bytes(uint8_t *buf, int32_t len) {
  if (!buf || len <= 0) return 0;
#ifdef _WIN32
  if (BCryptGenRandom(NULL, buf, (ULONG)len, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
    return -1;
  }
  return len;
#else
  int fd = open("/dev/urandom", O_RDONLY);
  if (fd < 0) return -1;
  int32_t got = 0;
  while (got < len) {
    ssize_t n = read(fd, buf + got, (size_t)(len - got));
    if (n <= 0) break;
    got += (int32_t)n;
  }
  close(fd);
  return got;
#endif
}

/* --- Non-blocking threaded stdin line queue --- */

#define SD_STDIN_Q_CAP 256
#define SD_STDIN_LINE_MAX 65536

typedef struct {
  char *data;
  int32_t len;
} sd_stdin_item;

static sd_stdin_item g_in_q[SD_STDIN_Q_CAP];
static int32_t g_in_head = 0;
static int32_t g_in_count = 0;
static int32_t g_in_eof = 0;

#ifdef _WIN32
static INIT_ONCE g_in_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_in_cs;
static CONDITION_VARIABLE g_in_cv;

static DWORD WINAPI stdin_reader_thread(LPVOID arg) {
  (void)arg;
  char *tmp = (char *)malloc(SD_STDIN_LINE_MAX);
  if (!tmp) {
    EnterCriticalSection(&g_in_cs);
    g_in_eof = 1;
    WakeAllConditionVariable(&g_in_cv);
    LeaveCriticalSection(&g_in_cs);
    return 0;
  }
  while (fgets(tmp, SD_STDIN_LINE_MAX, stdin) != NULL) {
    size_t n = strlen(tmp);
    while (n > 0 && (tmp[n - 1] == '\n' || tmp[n - 1] == '\r')) n--;
    char *copy = (char *)malloc(n + 1);
    if (!copy) continue;
    if (n > 0) memcpy(copy, tmp, n);
    copy[n] = 0;
    EnterCriticalSection(&g_in_cs);
    while (g_in_count >= SD_STDIN_Q_CAP) {
      SleepConditionVariableCS(&g_in_cv, &g_in_cs, 50);
    }
    int32_t tail = (g_in_head + g_in_count) % SD_STDIN_Q_CAP;
    g_in_q[tail].data = copy;
    g_in_q[tail].len = (int32_t)n;
    g_in_count++;
    WakeAllConditionVariable(&g_in_cv);
    LeaveCriticalSection(&g_in_cs);
  }
  free(tmp);
  EnterCriticalSection(&g_in_cs);
  g_in_eof = 1;
  WakeAllConditionVariable(&g_in_cv);
  LeaveCriticalSection(&g_in_cs);
  return 0;
}

static BOOL CALLBACK stdin_init_cb(PINIT_ONCE o, PVOID p, PVOID *c) {
  (void)o; (void)p; (void)c;
  InitializeCriticalSection(&g_in_cs);
  InitializeConditionVariable(&g_in_cv);
  HANDLE th = CreateThread(NULL, 0, stdin_reader_thread, NULL, 0, NULL);
  if (th) CloseHandle(th);
  return TRUE;
}

static void ensure_stdin_reader(void) {
  InitOnceExecuteOnce(&g_in_once, stdin_init_cb, NULL, NULL);
}

int32_t sd_stdin_poll_line(uint8_t *buf, int32_t cap, int32_t timeout_ms) {
  if (!buf || cap <= 1) return -1;
  ensure_stdin_reader();
  EnterCriticalSection(&g_in_cs);
  if (g_in_count == 0 && !g_in_eof && timeout_ms > 0) {
    SleepConditionVariableCS(&g_in_cv, &g_in_cs, (DWORD)timeout_ms);
  }
  while (g_in_count > 0) {
    sd_stdin_item it = g_in_q[g_in_head];
    g_in_head = (g_in_head + 1) % SD_STDIN_Q_CAP;
    g_in_count--;
    WakeAllConditionVariable(&g_in_cv);
    if (it.len == 0) {
      free(it.data);
      continue;
    }
    LeaveCriticalSection(&g_in_cs);
    int32_t n = it.len < (cap - 1) ? it.len : (cap - 1);
    memcpy(buf, it.data, (size_t)n);
    buf[n] = 0;
    free(it.data);
    return n;
  }
  int32_t eof = g_in_eof;
  LeaveCriticalSection(&g_in_cs);
  return eof ? -1 : 0;
}
#else
static pthread_once_t g_in_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t g_in_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_in_cv;

static void *stdin_reader_thread(void *arg) {
  (void)arg;
  char *tmp = (char *)malloc(SD_STDIN_LINE_MAX);
  if (!tmp) {
    pthread_mutex_lock(&g_in_mu);
    g_in_eof = 1;
    pthread_cond_broadcast(&g_in_cv);
    pthread_mutex_unlock(&g_in_mu);
    return NULL;
  }
  while (fgets(tmp, SD_STDIN_LINE_MAX, stdin) != NULL) {
    size_t n = strlen(tmp);
    while (n > 0 && (tmp[n - 1] == '\n' || tmp[n - 1] == '\r')) n--;
    char *copy = (char *)malloc(n + 1);
    if (!copy) continue;
    if (n > 0) memcpy(copy, tmp, n);
    copy[n] = 0;
    pthread_mutex_lock(&g_in_mu);
    while (g_in_count >= SD_STDIN_Q_CAP) {
      pthread_cond_wait(&g_in_cv, &g_in_mu);
    }
    int32_t tail = (g_in_head + g_in_count) % SD_STDIN_Q_CAP;
    g_in_q[tail].data = copy;
    g_in_q[tail].len = (int32_t)n;
    g_in_count++;
    pthread_cond_broadcast(&g_in_cv);
    pthread_mutex_unlock(&g_in_mu);
  }
  free(tmp);
  pthread_mutex_lock(&g_in_mu);
  g_in_eof = 1;
  pthread_cond_broadcast(&g_in_cv);
  pthread_mutex_unlock(&g_in_mu);
  return NULL;
}

static void stdin_init_posix(void) {
#ifdef __APPLE__
  pthread_cond_init(&g_in_cv, NULL);
#else
  pthread_condattr_t attr;
  pthread_condattr_init(&attr);
  pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
  pthread_cond_init(&g_in_cv, &attr);
  pthread_condattr_destroy(&attr);
#endif
  pthread_t th;
  if (pthread_create(&th, NULL, stdin_reader_thread, NULL) == 0) {
    pthread_detach(th);
  } else {
    g_in_eof = 1;
  }
}

static void ensure_stdin_reader(void) {
  pthread_once(&g_in_once, stdin_init_posix);
}

/* Returns: >0 line length (bytes), 0 timeout / empty line (if timeout_ms >= 0), -1 EOF.
 * Note: empty non-EOF lines are skipped so 0 unambiguously means "no line ready". */
int32_t sd_stdin_poll_line(uint8_t *buf, int32_t cap, int32_t timeout_ms) {
  if (!buf || cap <= 1) return -1;
  ensure_stdin_reader();
  pthread_mutex_lock(&g_in_mu);
  if (g_in_count == 0 && !g_in_eof && timeout_ms > 0) {
    struct timespec ts;
#ifdef __APPLE__
    ts.tv_sec = timeout_ms / 1000;
    ts.tv_nsec = (long)(timeout_ms % 1000) * 1000000L;
    pthread_cond_timedwait_relative_np(&g_in_cv, &g_in_mu, &ts);
#else
    clock_gettime(CLOCK_MONOTONIC, &ts);
    ts.tv_sec += timeout_ms / 1000;
    ts.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) {
      ts.tv_sec += 1;
      ts.tv_nsec -= 1000000000L;
    }
    pthread_cond_timedwait(&g_in_cv, &g_in_mu, &ts);
#endif
  }
  while (g_in_count > 0) {
    sd_stdin_item it = g_in_q[g_in_head];
    g_in_head = (g_in_head + 1) % SD_STDIN_Q_CAP;
    g_in_count--;
    pthread_cond_broadcast(&g_in_cv);
    if (it.len == 0) {
      free(it.data);
      continue;
    }
    pthread_mutex_unlock(&g_in_mu);
    int32_t n = it.len < (cap - 1) ? it.len : (cap - 1);
    memcpy(buf, it.data, (size_t)n);
    buf[n] = 0;
    free(it.data);
    return n;
  }
  int32_t eof = g_in_eof;
  pthread_mutex_unlock(&g_in_mu);
  return eof ? -1 : 0;
}
#endif

int32_t sd_stdout_writeline(const uint8_t *buf, int32_t len) {
  if (buf && len > 0) {
    fwrite(buf, 1, (size_t)len, stdout);
  }
  fputc('\n', stdout);
  fflush(stdout);
  return 0;
}

int32_t sd_cstr_len(const char *s, int32_t cap) {
  if (!s || cap <= 0) return 0;
  int32_t n = 0;
  while (n < cap && s[n] != 0) n++;
  return n;
}

int32_t sd_canonicalize_path(const char *in_path, uint8_t *out_buf, int32_t out_cap) {
  if (!in_path || !out_buf || out_cap <= 1) return -1;
#ifdef _WIN32
  if (!_fullpath((char *)out_buf, in_path, (size_t)out_cap)) return -1;
  return (int32_t)strlen((char *)out_buf);
#else
  char *res = realpath(in_path, NULL);
  if (!res) return -1;
  size_t n = strlen(res);
  if ((int32_t)n >= out_cap) {
    free(res);
    return -1;
  }
  memcpy(out_buf, res, n + 1);
  free(res);
  return (int32_t)n;
#endif
}

/* Returns fd >= 0 on success, -2 on EADDRINUSE, -1 on other error. */
int32_t sd_loopback_listen(int32_t port) {
#ifdef _WIN32
  ensure_wsa();
  SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (s == INVALID_SOCKET) return -1;
  int yes = 1;
#ifdef SO_EXCLUSIVEADDRUSE
  setsockopt(s, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char *)&yes, sizeof(yes));
#endif
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = htons((uint16_t)port);
  if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) == SOCKET_ERROR) {
    int err = WSAGetLastError();
    closesocket(s);
    return (err == WSAEADDRINUSE) ? -2 : -1;
  }
  if (listen(s, 8) == SOCKET_ERROR) {
    closesocket(s);
    return -1;
  }
  return (int32_t)s;
#else
  int s = socket(AF_INET, SOCK_STREAM, 0);
  if (s < 0) return -1;
  int yes = 1;
  setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = htons((uint16_t)port);
  if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
    int e = errno;
    close(s);
    return (e == EADDRINUSE) ? -2 : -1;
  }
  if (listen(s, 8) < 0) {
    close(s);
    return -1;
  }
  return s;
#endif
}

int32_t sd_loopback_accept(int32_t lh, int32_t timeout_ms) {
  if (lh < 0) return -1;
#ifdef _WIN32
  fd_set rfds;
  FD_ZERO(&rfds);
  FD_SET((SOCKET)lh, &rfds);
  struct timeval tv;
  tv.tv_sec = timeout_ms / 1000;
  tv.tv_usec = (timeout_ms % 1000) * 1000;
  int r = select(0, &rfds, NULL, NULL, timeout_ms >= 0 ? &tv : NULL);
  if (r <= 0) return -1;
  SOCKET c = accept((SOCKET)lh, NULL, NULL);
  return (c == INVALID_SOCKET) ? -1 : (int32_t)c;
#else
  struct pollfd pfd;
  pfd.fd = lh;
  pfd.events = POLLIN;
  pfd.revents = 0;
  int r = poll(&pfd, 1, timeout_ms);
  if (r <= 0) return -1;
  int c = accept(lh, NULL, NULL);
  return c;
#endif
}

int32_t sd_loopback_read(int32_t fd, uint8_t *buf, int32_t cap, int32_t timeout_ms) {
  if (fd < 0 || !buf || cap <= 0) return -1;
#ifdef _WIN32
  fd_set rfds;
  FD_ZERO(&rfds);
  FD_SET((SOCKET)fd, &rfds);
  struct timeval tv;
  tv.tv_sec = timeout_ms / 1000;
  tv.tv_usec = (timeout_ms % 1000) * 1000;
  int r = select(0, &rfds, NULL, NULL, timeout_ms >= 0 ? &tv : NULL);
  if (r <= 0) return r == 0 ? -2 : -1;
  return recv((SOCKET)fd, (char *)buf, cap, 0);
#else
  struct pollfd pfd;
  pfd.fd = fd;
  pfd.events = POLLIN;
  pfd.revents = 0;
  int r = poll(&pfd, 1, timeout_ms);
  if (r <= 0) return r == 0 ? -2 : -1;
  return (int32_t)read(fd, buf, (size_t)cap);
#endif
}

int32_t sd_loopback_write(int32_t fd, const uint8_t *buf, int32_t len) {
  if (fd < 0 || !buf || len <= 0) return -1;
#ifdef _WIN32
  return send((SOCKET)fd, (const char *)buf, len, 0);
#else
  return (int32_t)write(fd, buf, (size_t)len);
#endif
}

void sd_loopback_close(int32_t fd) {
  if (fd < 0) return;
#ifdef _WIN32
  closesocket((SOCKET)fd);
#else
  close(fd);
#endif
}

int32_t sd_platform_code(void) {
#ifdef __APPLE__
  return 1;
#elif defined(_WIN32)
  return 2;
#else
  return 0;
#endif
}

void sd_exit(int32_t code) {
  fflush(stdout);
  fflush(stderr);
#ifdef _WIN32
  ExitProcess((UINT)code);
#else
  _exit(code);
#endif
}

int32_t sd_read_file(const char *path, uint8_t *out_buf, int32_t out_cap) {
  if (!path || !out_buf || out_cap <= 0) return -1;
  FILE *f = fopen(path, "rb");
  if (!f) return -1;
  size_t n = fread(out_buf, 1, (size_t)out_cap, f);
  fclose(f);
  return (int32_t)n;
}

/* The signed-in user's proxy settings, as text for http_client.pion to parse; the byte count written to out_buf, 0 when
 * none is set or they cannot be read (never more than out_cap).
 * Windows: Internet Options (WinHttpGetIEProxyConfigForCurrentUser, winhttp.dll loaded when asked, so nothing more is
 * linked), as "proxy\t<ProxyServer>\nbypass\t<ProxyOverride>\n" in UTF-8; an automatic configuration script (PAC) is
 * not read. macOS: the output of `scutil --proxy`. Elsewhere: 0 (the environment's variables only). */
#ifdef _WIN32
typedef struct {
  BOOL fAutoDetect;
  LPWSTR lpszAutoConfigUrl;
  LPWSTR lpszProxy;
  LPWSTR lpszProxyBypass;
} sd_ie_proxy_config;
typedef BOOL(WINAPI *sd_ie_proxy_fn)(sd_ie_proxy_config *);

static int32_t sd_put_utf8(const wchar_t *ws, uint8_t *out, int32_t cap) {
  if (!ws || !ws[0] || cap <= 0) return 0;
  int n = WideCharToMultiByte(CP_UTF8, 0, ws, -1, (char *)out, (int)cap, NULL, NULL);
  return n > 0 ? (int32_t)(n - 1) : -1;
}

static int32_t sd_put_ascii(const char *s, uint8_t *out, int32_t cap) {
  int32_t n = (int32_t)strlen(s);
  if (n > cap) return -1;
  memcpy(out, s, (size_t)n);
  return n;
}

int32_t sd_system_proxy(uint8_t *out_buf, int32_t out_cap) {
  if (!out_buf || out_cap <= 0) return 0;
  HMODULE lib = LoadLibraryW(L"winhttp.dll");
  if (!lib) return 0;
  sd_ie_proxy_fn get = (sd_ie_proxy_fn)(void *)GetProcAddress(lib, "WinHttpGetIEProxyConfigForCurrentUser");
  sd_ie_proxy_config c;
  memset(&c, 0, sizeof c);
  int32_t len = 0;
  if (get && get(&c) && c.lpszProxy && c.lpszProxy[0]) {
    int32_t ok = 1, n;
    if (ok && (n = sd_put_ascii("proxy\t", out_buf + len, out_cap - len)) >= 0) len += n; else ok = 0;
    if (ok && (n = sd_put_utf8(c.lpszProxy, out_buf + len, out_cap - len)) >= 0) len += n; else ok = 0;
    if (ok && (n = sd_put_ascii("\nbypass\t", out_buf + len, out_cap - len)) >= 0) len += n; else ok = 0;
    if (ok && c.lpszProxyBypass && (n = sd_put_utf8(c.lpszProxyBypass, out_buf + len, out_cap - len)) >= 0) len += n;
    else if (ok && c.lpszProxyBypass) ok = 0;
    if (ok && (n = sd_put_ascii("\n", out_buf + len, out_cap - len)) >= 0) len += n; else ok = 0;
    if (!ok) len = 0;
  }
  if (c.lpszAutoConfigUrl) GlobalFree(c.lpszAutoConfigUrl);
  if (c.lpszProxy) GlobalFree(c.lpszProxy);
  if (c.lpszProxyBypass) GlobalFree(c.lpszProxyBypass);
  FreeLibrary(lib);
  return len;
}
#elif defined(__APPLE__)
int32_t sd_system_proxy(uint8_t *out_buf, int32_t out_cap) {
  if (!out_buf || out_cap <= 0) return 0;
  FILE *p = popen("/usr/sbin/scutil --proxy", "r");
  if (!p) return 0;
  size_t got = 0;
  while (got < (size_t)out_cap) {
    size_t n = fread(out_buf + got, 1, (size_t)out_cap - got, p);
    if (n == 0) break;
    got += n;
  }
  int rc = pclose(p);
  return rc == 0 ? (int32_t)got : 0;
}
#else
int32_t sd_system_proxy(uint8_t *out_buf, int32_t out_cap) {
  (void)out_buf;
  (void)out_cap;
  return 0;
}
#endif

#include "skydive_native.h"
// Keep the scalar ABI for native callers and use one aligned result for Pion.
void sd_os_screen_geometry(int32_t *p) {
  int64_t id = 0;
  sd_os_screen_geometry_ex(p, p+1, p+2, p+3, p+4, &id);
  memcpy(p+6, &id, sizeof id);
}
#if defined(__APPLE__) || defined(_WIN32)
int32_t sd_os_test_pane(const char *expected) { (void)expected; return -1; }
void sd_os_test_focus(int display) { (void)display; }
int32_t sd_os_test_display(int connected, int scale) { (void)connected; (void)scale; return -1; }
#endif
