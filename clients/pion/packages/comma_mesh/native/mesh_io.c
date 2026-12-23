/* What the mesh in Pion (src/driver.pion) asks of the system besides its UDP socket and the network's changes
 * (pion-native's `udp`, `netwatch`):
 *   comma_mio_spawn    a thread of the Pion runtime's for the mesh, whose opener holds no `World`;
 *   comma_mio_random   the system's randomness, and its date, for TLS and the endpoint;
 *   comma_mio_open     one set of sockets waited on together, and what ends that wait from any thread (`ring`);
 *   its slots          the mesh's UDP socket, TCP connections (names resolved and dialled aside), name lookups, and the
 *                      multicast sockets of mDNS, each read and written without blocking.
 * A set and its slots belong to the mesh's own thread; `ring` alone may be called from another, and only before
 * `free` (the caller's lock says so). The threads that look names up and dial run C alone: no thread made outside the
 * Pion runtime ever runs Pion code. */
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
typedef SOCKET sock_t;
typedef CRITICAL_SECTION lock_t;
typedef WSAPOLLFD pollfd_t;
#define NO_SOCK INVALID_SOCKET
#define lock_init(l) InitializeCriticalSection(l)
#define lock_free(l) DeleteCriticalSection(l)
#define lock_in(l) EnterCriticalSection(l)
#define lock_out(l) LeaveCriticalSection(l)
#define close_sock closesocket
#define SEND_FLAGS 0
static int no_room(void) { int e = WSAGetLastError(); return e == WSAEWOULDBLOCK || e == WSAEINPROGRESS; }
static int cut_in(void) { return 0; }
static int refused_before(void) { return WSAGetLastError() == WSAECONNRESET; }
static int unblock(sock_t s) { u_long on = 1; return ioctlsocket(s, FIONBIO, &on) == 0; }
#else
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/random.h>
#endif
typedef int sock_t;
typedef pthread_mutex_t lock_t;
typedef struct pollfd pollfd_t;
#define NO_SOCK (-1)
#define lock_init(l) pthread_mutex_init(l, NULL)
#define lock_free(l) pthread_mutex_destroy(l)
#define lock_in(l) pthread_mutex_lock(l)
#define lock_out(l) pthread_mutex_unlock(l)
#define close_sock close
#ifdef MSG_NOSIGNAL
#define SEND_FLAGS MSG_NOSIGNAL
#else
#define SEND_FLAGS 0
#endif
static int no_room(void) { return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINPROGRESS; }
static int cut_in(void) { return errno == EINTR; }
static int refused_before(void) { return errno == ECONNREFUSED; }
static int unblock(sock_t s) {
  int fl = fcntl(s, F_GETFL, 0);
  return fl >= 0 && fcntl(s, F_SETFL, fl | O_NONBLOCK) == 0 && fcntl(s, F_SETFD, FD_CLOEXEC) == 0;
}
#endif

extern void *pion_scope_begin(void);
extern void pion_scope_spawn(void *scope, void (*fn)(void *env), void *env);
/* `driver.pion`: does the next of the jobs kept there. */
extern void pion_comma_mesh_thread(void);

/* ── Threads, randomness, time ── */

/* What the environment's COMMA_MESH_BACKEND says, its first `cap` bytes to `dst`: how many, or -1 where it is not set. */
int32_t comma_mio_backend(char *dst, int32_t cap) {
#ifdef _WIN32
  char v[256];
  DWORD n = GetEnvironmentVariableA("COMMA_MESH_BACKEND", v, sizeof(v));
  if (n == 0) return -1;
  /* (one longer than `v` is not in it: said as `cap` bytes that name nothing) */
  if (n >= sizeof(v)) memset(v, '?', n = sizeof(v));
#else
  const char *v = getenv("COMMA_MESH_BACKEND");
  if (!v) return -1;
  size_t n = strlen(v);
#endif
  if (n > (size_t)cap) n = (size_t)cap;
  memcpy(dst, v, n);
  return (int32_t)n;
}

static void run_job(void *env) {
  (void)env;
  pion_comma_mesh_thread();
}

/* Called under the caller's lock. One scope for the process, never ended: a mesh waits for its threads itself. */
void comma_mio_spawn(void) {
  static void *scope;
  if (!scope) scope = pion_scope_begin();
  pion_scope_spawn(scope, run_job, NULL);
}

int32_t comma_mio_random(uint8_t *dst, int64_t len) {
  if (len <= 0) return 1;
#ifdef _WIN32
  /* (advapi32's RtlGenRandom, looked up: no import library for it) */
  typedef BOOLEAN(APIENTRY * gen_fn)(PVOID, ULONG);
  static gen_fn gen;
  if (!gen) {
    HMODULE h = LoadLibraryExW(L"advapi32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    FARPROC p = h ? GetProcAddress(h, "SystemFunction036") : NULL;
    memcpy(&gen, &p, sizeof(gen));
  }
  return gen && gen(dst, (ULONG)len) ? 1 : 0;
#elif defined(__linux__) && !defined(__ANDROID__)
  int64_t done = 0;
  while (done < len) {
    ssize_t got = getrandom(dst + done, (size_t)(len - done), 0);
    if (got < 0) {
      if (errno == EINTR) continue;
      return 0;
    }
    done += got;
  }
  return 1;
#else
  arc4random_buf(dst, (size_t)len);
  return 1;
#endif
}

/* The date, in µs since 1970. */
int64_t comma_mio_wall_us(void) {
#ifdef _WIN32
  FILETIME f;
  GetSystemTimeAsFileTime(&f);
  return (int64_t)((((uint64_t)f.dwHighDateTime << 32) | f.dwLowDateTime) / 10) - 11644473600000000LL;
#else
  struct timespec t;
  clock_gettime(CLOCK_REALTIME, &t);
  return (int64_t)t.tv_sec * 1000000 + t.tv_nsec / 1000;
#endif
}

static int64_t now_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
#endif
}

/* ── What ends a wait ── */

/* A pipe; on Windows, whose poll takes sockets alone, a UDP socket connected to itself on the loopback. */
typedef struct bell {
  sock_t in, out;
} bell_t;

static int bell_open(bell_t *b) {
#ifdef _WIN32
  struct sockaddr_in a;
  int len = sizeof(a);
  memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  sock_t s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (s == NO_SOCK) return 0;
  if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0 || getsockname(s, (struct sockaddr *)&a, &len) != 0 ||
      connect(s, (struct sockaddr *)&a, sizeof(a)) != 0 || !unblock(s)) {
    close_sock(s);
    return 0;
  }
  b->in = b->out = s;
  return 1;
#else
  int p[2];
  if (pipe(p) != 0) return 0;
  if (!unblock(p[0]) || !unblock(p[1])) {
    close(p[0]);
    close(p[1]);
    return 0;
  }
  b->in = p[0];
  b->out = p[1];
  return 1;
#endif
}

/* Whether the other end will wake: one that is full wakes it already. */
static int bell_ring(sock_t out) {
#ifdef _WIN32
  return send(out, "w", 1, 0) == 1 || no_room();
#else
  ssize_t n;
  do n = write(out, "w", 1);
  while (n < 0 && errno == EINTR);
  return n == 1 || no_room();
#endif
}

static void bell_drain(sock_t in) {
  char sink[256];
#ifdef _WIN32
  while (recv(in, sink, sizeof(sink), 0) > 0) {
  }
#else
  ssize_t n;
  do n = read(in, sink, sizeof(sink));
  while (n == (ssize_t)sizeof(sink) || (n < 0 && errno == EINTR));
#endif
}

static void bell_close(bell_t *b) {
  close_sock(b->in);
#ifndef _WIN32
  close_sock(b->out);
#endif
}

/* ── Names looked up and connections dialled, aside ── */

enum { MAX_ADDRS = 8, STAGGER_MS = 250, MAX_DIALS = 32 };

/* One lookup, and the dial after it: shared by its thread and the slot that asked; the last of the two frees it. */
typedef struct dial {
  lock_t lock;
  int refs, over, done, limit_ms, look;
  sock_t fd, bell; /* the connected socket; its own descriptor of the set's bell (the bell itself on Windows) */
  uint32_t found[MAX_ADDRS];
  int n_found;
  char port[8], host[256];
} dial_t;

#ifdef _WIN32
static volatile LONG dials;
#define dials_add(n) InterlockedExchangeAdd(&dials, n)
#else
static int dials;
#define dials_add(n) __atomic_fetch_add(&dials, n, __ATOMIC_SEQ_CST)
#endif

static void dial_unref(dial_t *d) {
  lock_in(&d->lock);
  int left = --d->refs;
  lock_out(&d->lock);
  if (left) return;
  if (d->fd != NO_SOCK) close_sock(d->fd);
#ifndef _WIN32
  if (d->bell != NO_SOCK) close_sock(d->bell);
#endif
  lock_free(&d->lock);
  free(d);
}

static sock_t start_connect(const struct addrinfo *a) {
  sock_t s = socket(a->ai_family, SOCK_STREAM, 0);
  if (s == NO_SOCK) return NO_SOCK;
  int one = 1;
  if (!unblock(s)) {
    close_sock(s);
    return NO_SOCK;
  }
  (void)setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, sizeof(one));
#ifdef SO_NOSIGPIPE
  (void)setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
  if (connect(s, a->ai_addr, (socklen_t)a->ai_addrlen) == 0 || no_room()) return s;
  close_sock(s);
  return NO_SOCK;
}

/* Waits for `n` connections under way up to `ms`: each that is decided has `hit` set. */
static int wait_connects(const sock_t *s, int *hit, int n, int64_t ms) {
  if (n < 0 || n > MAX_ADDRS) return 0;
#ifdef _WIN32
  fd_set out, bad;
  FD_ZERO(&out);
  FD_ZERO(&bad);
  for (int i = 0; i < n; i++) {
    FD_SET(s[i], &out);
    FD_SET(s[i], &bad);
  }
  struct timeval t = {(long)(ms / 1000), (long)(ms % 1000) * 1000};
  int got = select(0, NULL, &out, &bad, &t);
  for (int i = 0; i < n; i++) hit[i] = got > 0 && (FD_ISSET(s[i], &out) || FD_ISSET(s[i], &bad));
  return got >= 0;
#else
  struct pollfd p[MAX_ADDRS];
  for (int i = 0; i < n; i++) p[i] = (struct pollfd){s[i], POLLOUT, 0};
  int got = poll(p, (nfds_t)n, (int)ms);
  for (int i = 0; i < n; i++) hit[i] = got > 0 && p[i].revents != 0;
  return got >= 0 || errno == EINTR;
#endif
}

static int gave_up(dial_t *d) {
  lock_in(&d->lock);
  int over = d->over;
  lock_out(&d->lock);
  return over;
}

/* The addresses tried in the resolver's order, each STAGGER_MS after the last or at once when it failed; the first
 * that connects is kept (RFC 8305, without its sorting). */
static sock_t connect_any(dial_t *d, const struct addrinfo *list, int64_t deadline) {
  sock_t live[MAX_ADDRS], won = NO_SOCK;
  int hit[MAX_ADDRS], n = 0, tried = 0;
  const struct addrinfo *next = list;
  int64_t next_at = now_ms();
  while (won == NO_SOCK && !gave_up(d)) {
    int64_t now = now_ms();
    if (now >= deadline) break;
    if (next && tried < MAX_ADDRS && (now >= next_at || n == 0)) {
      sock_t s = start_connect(next);
      next = next->ai_next;
      tried++;
      if (s == NO_SOCK) continue;
      live[n++] = s;
      next_at = now + STAGGER_MS;
    }
    if (n == 0) {
      if (!next || tried >= MAX_ADDRS) break;
      continue;
    }
    int64_t until = next && tried < MAX_ADDRS && next_at < deadline ? next_at : deadline;
    int64_t left = until - now;
    if (!wait_connects(live, hit, n, left < 0 ? 0 : left > 1000 ? 1000 : left)) break;
    for (int i = 0; i < n;) {
      if (!hit[i]) {
        i++;
        continue;
      }
      int err = 0;
      socklen_t len = sizeof(err);
      sock_t s = live[i];
      live[i] = live[--n];
      hit[i] = hit[n];
      if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&err, &len) == 0 && err == 0) {
        won = s;
        break;
      }
      close_sock(s);
      next_at = 0;
    }
  }
  for (int i = 0; i < n; i++) close_sock(live[i]);
  return won;
}

static void run_dial(dial_t *d) {
  int64_t deadline = now_ms() + d->limit_ms;
  struct addrinfo hints, *list = NULL;
  memset(&hints, 0, sizeof(hints));
  hints.ai_socktype = SOCK_STREAM;
  sock_t fd = NO_SOCK;
  uint32_t found[MAX_ADDRS];
  int n = 0;
  if (getaddrinfo(d->host, d->port, &hints, &list) == 0) {
    if (d->look) {
      for (const struct addrinfo *a = list; a && n < MAX_ADDRS; a = a->ai_next)
        if (a->ai_family == AF_INET) found[n++] = ntohl(((const struct sockaddr_in *)a->ai_addr)->sin_addr.s_addr);
    } else {
      fd = connect_any(d, list, deadline);
    }
    freeaddrinfo(list);
  }
  lock_in(&d->lock);
  d->done = 1;
  d->n_found = n;
  memcpy(d->found, found, sizeof(uint32_t) * (size_t)n);
  if (d->over) {
    if (fd != NO_SOCK) close_sock(fd);
  } else {
    d->fd = fd;
    (void)bell_ring(d->bell);
  }
  lock_out(&d->lock);
  dial_unref(d);
  dials_add(-1);
}

#ifdef _WIN32
static DWORD WINAPI dial_thread(LPVOID arg) {
  run_dial((dial_t *)arg);
  return 0;
}
static int start_thread(dial_t *d) {
  HANDLE h = CreateThread(NULL, 0, dial_thread, d, 0, NULL);
  if (h) CloseHandle(h);
  return h != NULL;
}
#else
static void *dial_thread(void *arg) {
  run_dial((dial_t *)arg);
  return NULL;
}
static int start_thread(dial_t *d) {
  pthread_attr_t attr;
  pthread_t th;
  if (pthread_attr_init(&attr) != 0) return 0;
  int ok = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED) == 0 && pthread_create(&th, &attr, dial_thread, d) == 0;
  (void)pthread_attr_destroy(&attr);
  return ok;
}
#endif

/* ── The set ── */

enum { READABLE = 1, WRITABLE = 2 };
enum { FREE = 0, UDP, TCP, LOOK, CAST };
enum { MAX_SLOTS = 128 };

typedef struct slot {
  int kind;
  int borrowed; /* the socket is `udp`'s, never closed here */
  int want, ready, state;
  int v6;
  sock_t fd;
  dial_t *dial;
} slot_t;

typedef struct set {
  bell_t bell;
  slot_t slots[MAX_SLOTS];
} set_t;

int64_t comma_mio_open(void) {
#ifdef _WIN32
  WSADATA w;
  if (WSAStartup(MAKEWORD(2, 2), &w) != 0) return 0;
#endif
  set_t *s = (set_t *)calloc(1, sizeof(*s));
  if (!s) return 0;
  if (!bell_open(&s->bell)) {
    free(s);
    return 0;
  }
  return (int64_t)(uintptr_t)s;
}

int32_t comma_mio_ring(int64_t h) {
  set_t *s = (set_t *)(uintptr_t)h;
  return s ? bell_ring(s->bell.out) : 0;
}

static slot_t *slot_of(int64_t h, int32_t i) {
  set_t *s = (set_t *)(uintptr_t)h;
  return s && i >= 0 && i < MAX_SLOTS && s->slots[i].kind != FREE ? &s->slots[i] : NULL;
}

static int32_t take_slot(set_t *s, int kind) {
  for (int32_t i = 0; s && i < MAX_SLOTS; i++) {
    if (s->slots[i].kind != FREE) continue;
    memset(&s->slots[i], 0, sizeof(slot_t));
    s->slots[i].kind = kind;
    s->slots[i].fd = NO_SOCK;
    return i;
  }
  return -1;
}

void comma_mio_drop(int64_t h, int32_t i) {
  slot_t *t = slot_of(h, i);
  if (!t) return;
  if (t->dial) {
    lock_in(&t->dial->lock);
    t->dial->over = 1;
    lock_out(&t->dial->lock);
    dial_unref(t->dial);
  }
  if (t->fd != NO_SOCK && !t->borrowed) close_sock(t->fd);
  t->kind = FREE;
}

void comma_mio_free(int64_t h) {
  set_t *s = (set_t *)(uintptr_t)h;
  if (!s) return;
  for (int32_t i = 0; i < MAX_SLOTS; i++) comma_mio_drop(h, i);
  bell_close(&s->bell);
  free(s);
}

void comma_mio_want(int64_t h, int32_t i, int32_t want_write) {
  slot_t *t = slot_of(h, i);
  if (t) t->want = want_write;
}

/* What the last wait said of the slot (READABLE, WRITABLE), once. */
int32_t comma_mio_ready(int64_t h, int32_t i) {
  slot_t *t = slot_of(h, i);
  if (!t) return 0;
  int r = t->ready;
  t->ready = 0;
  return r;
}

/* 0 while a dial or a lookup is under way, 1 once it is done, -1 when it failed. */
int32_t comma_mio_state(int64_t h, int32_t i) {
  slot_t *t = slot_of(h, i);
  return t ? t->state : -1;
}

/* A dial that is over, taken into its slot. */
static void settle(slot_t *t) {
  dial_t *d = t->dial;
  if (!d || t->state != 0) return;
  lock_in(&d->lock);
  int done = d->done, n = d->n_found;
  if (done) {
    t->fd = d->fd;
    d->fd = NO_SOCK;
  }
  lock_out(&d->lock);
  if (!done) return;
  if (t->kind == LOOK) {
    t->state = n > 0 ? 1 : -1; /* (what it found is read from the dial until the slot goes) */
    return;
  }
  t->state = t->fd != NO_SOCK ? 1 : -1;
  t->ready |= WRITABLE;
  t->dial = NULL;
  dial_unref(d);
}

/* `poll` whose wait is in µs (-1: for good), where the system has one: the engine spreads a burst by µs. */
static int wait_us(pollfd_t *p, int n, int64_t us) {
#ifdef _WIN32
  return WSAPoll(p, (ULONG)n, us < 0 ? -1 : (INT)((us + 999) / 1000));
#elif defined(__linux__)
  struct timespec t = {(time_t)(us / 1000000), (long)(us % 1000000) * 1000};
  return ppoll(p, (nfds_t)n, us < 0 ? NULL : &t, NULL);
#else
  int whole = us < 0 || us >= 20000;
  for (int i = 0; i < n; i++) whole |= p[i].fd >= FD_SETSIZE;
  if (whole) return poll(p, (nfds_t)n, us < 0 ? -1 : (int)((us + 999) / 1000));
  fd_set in, out;
  FD_ZERO(&in);
  FD_ZERO(&out);
  int top = -1;
  for (int i = 0; i < n; i++) {
    if (p[i].events & POLLIN) FD_SET(p[i].fd, &in);
    if (p[i].events & POLLOUT) FD_SET(p[i].fd, &out);
    if (p[i].fd > top) top = p[i].fd;
  }
  struct timeval t = {0, (suseconds_t)us};
  int got = select(top + 1, &in, &out, NULL, &t);
  for (int i = 0; got > 0 && i < n; i++)
    p[i].revents = (short)((FD_ISSET(p[i].fd, &in) ? POLLIN : 0) | (FD_ISSET(p[i].fd, &out) ? POLLOUT : 0));
  return got;
#endif
}

/* Waits up to `timeout_us` (-1: for good) for a ring, a dial's end or any of the slots. */
void comma_mio_wait(int64_t h, int64_t timeout_us) {
  set_t *s = (set_t *)(uintptr_t)h;
  if (!s) return;
  pollfd_t p[MAX_SLOTS + 1];
  int at[MAX_SLOTS + 1], n = 1;
  memset(p, 0, sizeof(p[0]));
  p[0].fd = s->bell.in;
  p[0].events = POLLIN;
  for (int i = 0; i < MAX_SLOTS; i++) {
    slot_t *t = &s->slots[i];
    if (t->kind == FREE || t->fd == NO_SOCK) continue;
    memset(&p[n], 0, sizeof(p[n]));
    p[n].fd = t->fd;
    p[n].events = (short)(POLLIN | (t->want ? POLLOUT : 0));
    at[n++] = i;
  }
  if (wait_us(p, n, timeout_us) < 0) return;
  if (p[0].revents) bell_drain(s->bell.in);
  for (int i = 1; i < n; i++) {
    if (p[i].revents & ~POLLOUT) s->slots[at[i]].ready |= READABLE;
    if (p[i].revents & POLLOUT) s->slots[at[i]].ready |= WRITABLE;
  }
  for (int i = 0; i < MAX_SLOTS; i++)
    if (s->slots[i].kind != FREE) settle(&s->slots[i]);
}

/* ── UDP ── */

/* `udp::UdpSocket` keeps its descriptor to itself and waits on nothing beside it. It is this process's UDP socket bound
 * to `port` at the any-address of its family (`v6`): its descriptor, which stays the socket's, or -1. */
int32_t comma_mio_udp(int64_t h, int32_t port, int32_t v6) {
  /* (a socket not bound yet says port 0) */
  if (port <= 0 || port > 65535) return -1;
#ifdef _WIN32
  /* A SOCKET is a kernel handle: a multiple of 4, low while the process has few. The lowest are looked at first, and
   * past 65536 only where it is not among them; a process has at most 2^24 handles. */
  const intptr_t most = (intptr_t)1 << 24, step = 4;
#else
  long open_max = sysconf(_SC_OPEN_MAX);
  const intptr_t most = open_max < 0 || open_max > 1048576 ? 1048576 : (intptr_t)open_max, step = 1;
#endif
  for (intptr_t f = 0; f < most; f += step) {
    sock_t fd = (sock_t)f;
    struct sockaddr_storage a;
    socklen_t len = sizeof(a);
    int type = 0;
    socklen_t type_len = sizeof(type);
    if (getsockname(fd, (struct sockaddr *)&a, &len) != 0) continue;
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, (char *)&type, &type_len) != 0 || type != SOCK_DGRAM) continue;
    int is = 0;
    if (v6 && a.ss_family == AF_INET6) {
      const struct sockaddr_in6 *x = (const struct sockaddr_in6 *)&a;
      is = ntohs(x->sin6_port) == port && IN6_IS_ADDR_UNSPECIFIED(&x->sin6_addr);
    } else if (!v6 && a.ss_family == AF_INET) {
      const struct sockaddr_in *x = (const struct sockaddr_in *)&a;
      is = ntohs(x->sin_port) == port && x->sin_addr.s_addr == htonl(INADDR_ANY);
    }
    if (!is) continue;
    int32_t i = take_slot((set_t *)(uintptr_t)h, UDP);
    if (i < 0) return -1;
    slot_t *t = slot_of(h, i);
    t->fd = fd;
    t->borrowed = 1;
    t->state = 1;
    return i;
  }
  return -1;
}

/* ── TCP, and names ── */

/* Starts dialling `host:port` (`look`: only finds its IPv4 addresses): its slot, or -1. */
int32_t comma_mio_dial(int64_t h, const char *host, int64_t host_len, int32_t port, int32_t limit_ms, int32_t look) {
  set_t *s = (set_t *)(uintptr_t)h;
  if (!s || host_len <= 0 || host_len >= 256 || port <= 0 || port > 65535) return -1;
  int32_t i = take_slot(s, look ? LOOK : TCP);
  if (i < 0) return -1;
  dial_t *d = (dial_t *)calloc(1, sizeof(*d));
  if (!d) {
    s->slots[i].kind = FREE;
    return -1;
  }
  lock_init(&d->lock);
  d->refs = 2;
  d->fd = NO_SOCK;
  d->limit_ms = limit_ms;
  d->look = look;
  memcpy(d->host, host, (size_t)host_len);
  snprintf(d->port, sizeof(d->port), "%d", (int)port);
#ifdef _WIN32
  /* The bell may be closed before a lookup given up ends: it rings only while `over` is not set, under its lock. */
  d->bell = s->bell.out;
#else
  d->bell = fcntl(s->bell.out, F_DUPFD_CLOEXEC, 0);
#endif
  int counted = (int)dials_add(1);
  if (d->bell == NO_SOCK || counted >= MAX_DIALS || !start_thread(d)) {
    dials_add(-1);
    d->refs = 1;
    dial_unref(d);
    s->slots[i].kind = FREE;
    return -1;
  }
  s->slots[i].dial = d;
  return i;
}

/* The `n`th IPv4 address a lookup found, or -1. */
int64_t comma_mio_found(int64_t h, int32_t i, int32_t n) {
  slot_t *t = slot_of(h, i);
  if (!t || t->kind != LOOK || t->state != 1 || n < 0 || n >= t->dial->n_found) return -1;
  return (int64_t)t->dial->found[n];
}

/* Whether the address the connection goes out by is no longer this machine's: it carries nothing more. */
int32_t comma_mio_homeless(int64_t h, int32_t i) {
  slot_t *t = slot_of(h, i);
  struct sockaddr_storage a;
  socklen_t len = sizeof(a);
  if (!t || t->fd == NO_SOCK || getsockname(t->fd, (struct sockaddr *)&a, &len) != 0) return 0;
  if (a.ss_family == AF_INET6) ((struct sockaddr_in6 *)&a)->sin6_port = 0;
  else ((struct sockaddr_in *)&a)->sin_port = 0;
  sock_t s = socket(a.ss_family, SOCK_DGRAM, 0);
  if (s == NO_SOCK) return 0;
#ifdef _WIN32
  int gone = bind(s, (struct sockaddr *)&a, len) != 0 && WSAGetLastError() == WSAEADDRNOTAVAIL;
#else
  int gone = bind(s, (struct sockaddr *)&a, len) != 0 && errno == EADDRNOTAVAIL;
#endif
  close_sock(s);
  return gone;
}

/* Bytes read, 0 at the end, -1 when nothing waits, -2 when the connection broke. */
int64_t comma_mio_read(int64_t h, int32_t i, uint8_t *dst, int64_t cap) {
  slot_t *t = slot_of(h, i);
  if (!t || t->fd == NO_SOCK) return -2;
  int64_t n;
  do n = recv(t->fd, (char *)dst, (size_t)cap, 0);
  while (n < 0 && cut_in());
  return n >= 0 ? n : no_room() ? -1 : -2;
}

/* Bytes written, -1 when the system takes none now, -2 when the connection broke. */
int64_t comma_mio_write(int64_t h, int32_t i, const uint8_t *src, int64_t off, int64_t len) {
  slot_t *t = slot_of(h, i);
  if (!t || t->fd == NO_SOCK) return -2;
  int64_t n;
  do n = send(t->fd, (const char *)src + off, (size_t)len, SEND_FLAGS);
  while (n < 0 && cut_in());
  return n >= 0 ? n : no_room() ? -1 : -2;
}

/* ── Multicast: mDNS over IPv4 (224.0.0.251:5353) ── */

enum { MDNS_PORT = 5353 };
#define MDNS_GROUP 0xE00000FBu

/* A socket beside the system's own responder's, or -1 where there can be none. */
int32_t comma_mio_cast(int64_t h) {
  sock_t s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (s == NO_SOCK) return -1;
  int one = 1;
  unsigned char ttl = 255, loop = 1;
  struct sockaddr_in a;
  memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_port = htons(MDNS_PORT);
  a.sin_addr.s_addr = htonl(INADDR_ANY);
  int ok = setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char *)&one, sizeof(one)) == 0;
#ifdef SO_REUSEPORT
  (void)setsockopt(s, SOL_SOCKET, SO_REUSEPORT, (const char *)&one, sizeof(one));
#endif
  ok = ok && bind(s, (struct sockaddr *)&a, sizeof(a)) == 0 && unblock(s);
  (void)setsockopt(s, IPPROTO_IP, IP_MULTICAST_TTL, (const char *)&ttl, sizeof(ttl));
  (void)setsockopt(s, IPPROTO_IP, IP_MULTICAST_LOOP, (const char *)&loop, sizeof(loop));
  int32_t i = ok ? take_slot((set_t *)(uintptr_t)h, CAST) : -1;
  if (i < 0) {
    close_sock(s);
    return -1;
  }
  slot_t *t = slot_of(h, i);
  t->fd = s;
  t->state = 1;
  return i;
}

/* Joins (or leaves) the group on the interface with the address `via` (0: the system's choice). */
int32_t comma_mio_cast_join(int64_t h, int32_t i, int64_t via, int32_t join) {
  slot_t *t = slot_of(h, i);
  if (!t || t->kind != CAST) return 0;
  struct ip_mreq m;
  m.imr_multiaddr.s_addr = htonl(MDNS_GROUP);
  m.imr_interface.s_addr = htonl((uint32_t)via);
  return setsockopt(t->fd, IPPROTO_IP, join ? IP_ADD_MEMBERSHIP : IP_DROP_MEMBERSHIP, (const char *)&m, sizeof(m)) == 0;
}

int32_t comma_mio_cast_send(int64_t h, int32_t i, int64_t via, const uint8_t *src, int64_t len) {
  slot_t *t = slot_of(h, i);
  if (!t || t->kind != CAST) return 0;
  struct in_addr out;
  out.s_addr = htonl((uint32_t)via);
  if (setsockopt(t->fd, IPPROTO_IP, IP_MULTICAST_IF, (const char *)&out, sizeof(out)) != 0) return 0;
  struct sockaddr_in a;
  memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_port = htons(MDNS_PORT);
  a.sin_addr.s_addr = htonl(MDNS_GROUP);
  return sendto(t->fd, (const char *)src, (size_t)len, SEND_FLAGS, (struct sockaddr *)&a, sizeof(a)) == (int64_t)len;
}

/* The next datagram's length, or -1; who sent it (an IPv4 address) goes to `from`, 8 bytes, little-endian. */
int64_t comma_mio_cast_recv(int64_t h, int32_t i, uint8_t *dst, int64_t cap, uint8_t *from) {
  slot_t *t = slot_of(h, i);
  if (!t || t->kind != CAST) return -1;
  struct sockaddr_in a;
  int64_t n;
  for (;;) {
    socklen_t len = sizeof(a);
    n = recvfrom(t->fd, (char *)dst, (size_t)cap, 0, (struct sockaddr *)&a, &len);
    if (n >= 0) break;
    if (!cut_in() && !refused_before()) return -1;
  }
  uint32_t v = ntohl(a.sin_addr.s_addr);
  for (int k = 0; k < 8; k++) from[k] = k < 4 ? (uint8_t)(v >> (8 * k)) : 0;
  return n;
}
