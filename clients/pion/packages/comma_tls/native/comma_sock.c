// Client sockets and full-duplex non-blocking TLS/TCP streams for Comma:
// - `comma_sock_connect_timeout`: system resolver (IPv6 + IPv4) with optional bounded connect timeout so a blackhole
//   host cannot stall a voice call handshake past the 15 s deadline.
// - `comma_cancel_*`: ends a name lookup or a connect under way at once, from another thread. A socket not connected
//   yet cannot be shut down (macOS and Windows refuse it), so both wait for this beside their own answer.
// - `comma_sock_shutdown`: shuts down a descriptor from another thread to unblock any pending connect/read/write.
// - `comma_duplex_*`: single-thread-owned non-blocking full-duplex stream with an independent thread-safe wakeup pipe
//   (POSIX) or loopback TCP wake pair (Windows).
//   * Plain TCP (`ws://127.0.0.1`): supported on all platforms.
//   * Linux OpenSSL (`__linux__ && !__ANDROID__`): verified TLS 1.2+ handshake + O_NONBLOCK SSL_read/SSL_write.
//     `comma_duplex_wait` checks `SSL_pending()` before `poll()` so consecutive TLS records buffered inside OpenSSL
//     never stall; partial TLS records return 0 (WOULD_BLOCK) immediately so outbound voice frames never stall.
//   * Windows Schannel (`_WIN32`): verified Schannel handshake + FIONBIO DecryptMessage/EncryptMessage with buffered
//     plaintext (`dec_buf`), ciphertext (`enc_buf` preserving `SECBUFFER_EXTRA`), and outbound ciphertext (`out_buf`).
//     `comma_duplex_wait` checks buffered TLS records before `select()` so consecutive records never stall.
//   * macOS / iOS (`__APPLE__`): `comma_duplex_tls_supported()` returns 0; WSS uses `std/tls`'s `Network.framework`
//     connection directly with dedicated reader + writer threads (thread-safe on `nw_connection_t`).

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "tls_abi.h"

/* The most name lookups under way at once. One given up goes on till the system answers it, so a resolver that hangs
 * would otherwise gather a thread (and a pipe or an event) for each ask; past this one, a name does not resolve. Names
 * resolve again only as the system lets the stuck lookups go: nothing here ends one. */
#define COMMA_GAI_MOST 64

int32_t comma_cstr_len(const char *s, int32_t cap) {
    if (!s || cap <= 0) return 0;
    int32_t n = 0;
    while (n < cap && s[n] != '\0') n++;
    return n;
}

#ifdef _WIN32
#define SECURITY_WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <sddl.h>
#include <wchar.h>
#include <security.h>
#include <schannel.h>
#include <wincrypt.h>

static uint64_t comma_now_ms(void) { return (uint64_t)GetTickCount64(); }

int32_t comma_sock_shutdown(int32_t fd);
static void comma_tls_wake_fd(int32_t fd);

/* For tests: how long every name lookup takes at the least, in ms (0: as long as it does). */
static volatile LONG comma_test_gai_ms = 0;
void comma_test_resolver_hold(int32_t ms) { InterlockedExchange(&comma_test_gai_ms, (LONG)ms); }

static volatile LONG comma_gai_live = 0; /* the lookups' threads not ended */

typedef struct {
    CRITICAL_SECTION cs;
    HANDLE ev;
    char *host;
    char service[16];
    struct addrinfo *res;
    int rc;
    int done;
    int flags; /* getaddrinfo's ai_flags */
    LONG refs;
} CommaGaiWin;

static void comma_gai_win_release(CommaGaiWin *req) {
    if (InterlockedDecrement(&req->refs) == 0) {
        if (req->res) freeaddrinfo(req->res);
        free(req->host);
        if (req->ev) CloseHandle(req->ev);
        DeleteCriticalSection(&req->cs);
        free(req);
    }
}

static DWORD WINAPI comma_gai_win_thread(LPVOID arg) {
    CommaGaiWin *req = (CommaGaiWin *)arg;
    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = req->flags;
    LONG held = InterlockedCompareExchange(&comma_test_gai_ms, 0, 0);
    if (held > 0) Sleep((DWORD)held);
    struct addrinfo *res = NULL;
    int rc = getaddrinfo(req->host, req->service, &hints, &res);
    EnterCriticalSection(&req->cs);
    req->res = res;
    req->rc = rc;
    req->done = 1;
    SetEvent(req->ev);
    LeaveCriticalSection(&req->cs);
    comma_gai_win_release(req);
    InterlockedDecrement(&comma_gai_live);
    return 0;
}

/* A cancel the waits below end on: a manual-reset event, never reset, so one fired before a wait ends that wait too.
 * 0: none could be made. The caller keeps it from being fired once it is freed (comma_tls.pion `Interrupt`). */
int64_t comma_cancel_new(void) { return (int64_t)(intptr_t)CreateEventA(NULL, TRUE, FALSE, NULL); }

void comma_cancel_fire(int64_t cancel) {
    if (cancel) SetEvent((HANDLE)(intptr_t)cancel);
}

void comma_cancel_free(int64_t cancel) {
    if (cancel) CloseHandle((HANDLE)(intptr_t)cancel);
}

/* Until `ev` is set (1), `cancel` is fired (-1; 0: none) or `deadline` is past (0; a `deadline` of 0 is none). */
static int comma_wait_event(HANDLE ev, int64_t cancel, uint64_t deadline) {
    HANDLE on[2];
    DWORD n = 0;
    if (cancel) on[n++] = (HANDLE)(intptr_t)cancel;
    on[n++] = ev;
    for (;;) {
        DWORD ms = INFINITE;
        if (deadline) {
            uint64_t now = comma_now_ms();
            if (now >= deadline) return 0;
            ms = deadline - now > 0x7fffffff ? 0x7fffffff : (DWORD)(deadline - now);
        }
        DWORD got = WaitForMultipleObjects(n, on, FALSE, ms);
        if (got == WAIT_TIMEOUT) continue;
        if (got == WAIT_OBJECT_0 + (n - 1)) return 1;
        return got == WAIT_OBJECT_0 ? -1 : 0;
    }
}

/* `ai_flags`: what getaddrinfo is asked with (AI_ADDRCONFIG to dial; 0 for every address there is, both families,
 * whatever this machine's own interfaces). 0, or -1: it does not resolve, or not before `deadline` (0: none) or
 * `cancel`. A lookup cannot be stopped, so it has a thread of its own, which ends with it and drops an answer nobody
 * waits for any more. */
static int comma_resolve_timeout(const char *host, const char *service, uint64_t deadline, int ai_flags, int64_t cancel, struct addrinfo **out_res) {
    *out_res = NULL;
    struct addrinfo num_hints;
    memset(&num_hints, 0, sizeof num_hints);
    num_hints.ai_family = AF_UNSPEC;
    num_hints.ai_socktype = SOCK_STREAM;
    num_hints.ai_flags = AI_NUMERICHOST;
    if (getaddrinfo(host, service, &num_hints, out_res) == 0 && *out_res) return 0;

    if (deadline && comma_now_ms() >= deadline) return -1;
    CommaGaiWin *req = (CommaGaiWin *)calloc(1, sizeof *req);
    if (!req) return -1;
    size_t hlen = strlen(host) + 1;
    req->host = (char *)malloc(hlen);
    if (!req->host) { free(req); return -1; }
    memcpy(req->host, host, hlen);
    snprintf(req->service, sizeof req->service, "%s", service);
    InitializeCriticalSection(&req->cs);
    req->ev = CreateEventA(NULL, TRUE, FALSE, NULL);
    if (!req->ev) {
        DeleteCriticalSection(&req->cs);
        free(req->host);
        free(req);
        return -1;
    }
    req->flags = ai_flags;
    req->refs = 2;
    HANDLE th = InterlockedIncrement(&comma_gai_live) <= COMMA_GAI_MOST ? CreateThread(NULL, 0, comma_gai_win_thread, req, 0, NULL) : NULL;
    if (!th) {
        InterlockedDecrement(&comma_gai_live);
        req->refs = 1;
        comma_gai_win_release(req);
        return -1;
    }
    CloseHandle(th);

    int came = comma_wait_event(req->ev, cancel, deadline);
    int ok = -1;
    EnterCriticalSection(&req->cs);
    if (came > 0 && req->done && req->rc == 0 && req->res) {
        *out_res = req->res;
        req->res = NULL;
        ok = 0;
    }
    LeaveCriticalSection(&req->cs);
    comma_gai_win_release(req);
    return ok;
}

typedef struct {
    CRITICAL_SECTION cs;
    HANDLE ev;
    int32_t fd;
    uint64_t deadline;
    int cancelled;
    int fired;
    LONG refs;
} CommaDeadlineWin;

static void comma_deadline_win_release(CommaDeadlineWin *d) {
    if (InterlockedDecrement(&d->refs) == 0) {
        if (d->ev) CloseHandle(d->ev);
        DeleteCriticalSection(&d->cs);
        free(d);
    }
}

static DWORD WINAPI comma_deadline_win_thread(LPVOID arg) {
    CommaDeadlineWin *d = (CommaDeadlineWin *)arg;
    for (;;) {
        uint64_t now = comma_now_ms();
        if (now >= d->deadline) break;
        DWORD rem = (DWORD)(d->deadline - now);
        if (WaitForSingleObject(d->ev, rem) == WAIT_OBJECT_0) break;
    }
    EnterCriticalSection(&d->cs);
    if (!d->cancelled && d->fd >= 0) {
        comma_sock_shutdown(d->fd);
        d->fired = 1;
    }
    LeaveCriticalSection(&d->cs);
    comma_deadline_win_release(d);
    return 0;
}

int64_t comma_sock_deadline_arm(int32_t fd, int32_t timeout_ms) {
    if (fd < 0 || timeout_ms <= 0) return 0;
    CommaDeadlineWin *d = (CommaDeadlineWin *)calloc(1, sizeof *d);
    if (!d) return 0;
    d->fd = fd;
    d->deadline = comma_now_ms() + (uint64_t)timeout_ms;
    InitializeCriticalSection(&d->cs);
    d->ev = CreateEventA(NULL, TRUE, FALSE, NULL);
    if (!d->ev) {
        DeleteCriticalSection(&d->cs);
        free(d);
        return 0;
    }
    d->refs = 2;
    HANDLE th = CreateThread(NULL, 0, comma_deadline_win_thread, d, 0, NULL);
    if (!th) {
        d->refs = 1;
        comma_deadline_win_release(d);
        return 0;
    }
    CloseHandle(th);
    return (int64_t)(uintptr_t)d;
}

int32_t comma_sock_deadline_disarm(int64_t handle) {
    if (handle == 0) return 0;
    CommaDeadlineWin *d = (CommaDeadlineWin *)(uintptr_t)handle;
    EnterCriticalSection(&d->cs);
    d->cancelled = 1;
    int32_t did_fire = d->fired ? 1 : 0;
    SetEvent(d->ev);
    LeaveCriticalSection(&d->cs);
    comma_deadline_win_release(d);
    return did_fire;
}

/* A `shutdown` here refuses the reads and writes begun after it, but leaves one already blocked as it is (until the peer
 * closes, or Windows lets the half-closed connection go, 2 minutes later): that one is cancelled by itself. In this order,
 * so one begun in between is either refused or cancelled, never missed. A TLS connection past its handshake waits on
 * events of its own, which neither reaches: it is woken by itself, and what it then asks of the socket is refused. */
int32_t comma_sock_shutdown(int32_t fd) {
    if (fd < 0) return -1;
    int32_t rc = shutdown((SOCKET)fd, SD_BOTH) == 0 ? 0 : -1;
    CancelIoEx((HANDLE)(SOCKET)fd, NULL);
    comma_tls_wake_fd(fd);
    return rc;
}

int32_t comma_sock_readable(int32_t fd, int32_t timeout_ms) {
    if (fd < 0) return 0;
    fd_set rfds;
    FD_ZERO(&rfds);
    FD_SET((SOCKET)fd, &rfds);
    struct timeval tv;
    int32_t ms = timeout_ms < 0 ? 0 : timeout_ms;
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    int rc = select(0, &rfds, NULL, NULL, &tv);
    return rc > 0 ? 1 : 0;
}

int32_t comma_sock_set_write_timeout(int32_t fd, int32_t timeout_ms) {
    if (fd < 0) return -1;
    DWORD ms = timeout_ms > 0 ? (DWORD)timeout_ms : 0;
    return setsockopt((SOCKET)fd, SOL_SOCKET, SO_SNDTIMEO, (const char *)&ms, (int)sizeof ms) == 0 ? 0 : -1;
}

int32_t comma_sock_set_read_timeout(int32_t fd, int32_t timeout_ms) {
    if (fd < 0) return -1;
    DWORD ms = timeout_ms > 0 ? (DWORD)timeout_ms : 0;
    return setsockopt((SOCKET)fd, SOL_SOCKET, SO_RCVTIMEO, (const char *)&ms, (int)sizeof ms) == 0 ? 0 : -1;
}

static INIT_ONCE comma_wsa_once = INIT_ONCE_STATIC_INIT;
static BOOL CALLBACK comma_wsa_start(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    WSADATA d;
    return WSAStartup(MAKEWORD(2, 2), &d) == 0;
}

static void comma_set_sock_timeouts(SOCKET s, int32_t timeout_ms) {
    DWORD tv = timeout_ms > 0 ? (DWORD)timeout_ms : 0;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char *)&tv, sizeof tv);
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, (const char *)&tv, sizeof tv);
}

int32_t comma_sock_set_timeout(int32_t fd, int32_t timeout_ms) {
    if (fd < 0) return -1;
    comma_set_sock_timeouts((SOCKET)fd, timeout_ms);
    return 0;
}

static void comma_set_nonblock(SOCKET s, int nb) {
    u_long mode = nb ? 1 : 0;
    ioctlsocket(s, FIONBIO, &mode);
}

static void comma_set_nodelay(SOCKET s) {
    int one = 1;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, sizeof one);
}

/* A connected socket (blocking) to `host`:`port`, by the first of its addresses that takes the connection, within
 * `timeout_ms` (<= 0: as long as the system tries), or until `cancel` is fired (0: none). -2 when the name does not
 * resolve, or not in time, else -1. */
int32_t comma_sock_connect_timeout(const char *host, int32_t port, int32_t timeout_ms, int64_t cancel) {
    if (!host || !*host) return -2;
    if (!InitOnceExecuteOnce(&comma_wsa_once, comma_wsa_start, NULL, NULL)) return -1;
    char service[16];
    snprintf(service, sizeof service, "%d", (int)port);
    struct addrinfo *res = NULL;
    uint64_t deadline = timeout_ms > 0 ? comma_now_ms() + (uint64_t)timeout_ms : 0;
    if (comma_resolve_timeout(host, service, deadline, AI_ADDRCONFIG, cancel, &res) != 0 || !res) return -2;
    int32_t out = -1;
    WSAEVENT ev = WSACreateEvent();
    if (ev == WSA_INVALID_EVENT) {
        freeaddrinfo(res);
        return -1;
    }
    for (struct addrinfo *a = res; a; a = a->ai_next) {
        if (deadline && comma_now_ms() >= deadline) break;
        SOCKET s = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        /* (the event the last address left set is not this one's; asked for before the connect, whose end sets it) */
        WSAResetEvent(ev);
        int waited = 1;
        int took = 0;
        if (WSAEventSelect(s, ev, FD_CONNECT) == 0) {
            if (connect(s, a->ai_addr, (int)a->ai_addrlen) == 0) {
                took = 1;
            } else if (WSAGetLastError() == WSAEWOULDBLOCK) {
                waited = comma_wait_event(ev, cancel, deadline);
                WSANETWORKEVENTS ended;
                memset(&ended, 0, sizeof ended);
                took = waited > 0 && WSAEnumNetworkEvents(s, ev, &ended) == 0 && (ended.lNetworkEvents & FD_CONNECT) != 0 &&
                       ended.iErrorCode[FD_CONNECT_BIT] == 0;
            }
        }
        if (took) {
            /* (a socket tied to an event cannot be made blocking) */
            WSAEventSelect(s, NULL, 0);
            comma_set_nonblock(s, 0);
            comma_set_nodelay(s);
            out = (int32_t)s;
            break;
        }
        closesocket(s);
        if (waited < 0) break;
    }
    WSACloseEvent(ev);
    freeaddrinfo(res);
    return out;
}

/* Every address `host` resolves to (the system resolver, as `comma_sock_connect_timeout` asks it), within `timeout_ms`
 * (<= 0: 5 s), one per line as "4 <IPv4>" or "6 <IPv6>" into `out` (NUL-terminated), for a caller that checks them all
 * and then connects to one by its number. Returns how many; -2 when it does not resolve, or not in time or before
 * `cancel` is fired (0: none) (an answer that comes later is dropped, never used); -3 when they do not all fit in `cap`
 * (never a part of them); -4 for an address of another family. */
int32_t comma_sock_resolve(const char *host, int32_t timeout_ms, char *out, int32_t cap, int64_t cancel) {
    if (!host || !*host || !out || cap <= 0) return -3;
    out[0] = '\0';
    if (!InitOnceExecuteOnce(&comma_wsa_once, comma_wsa_start, NULL, NULL)) return -2;
    uint64_t deadline = comma_now_ms() + (uint64_t)(timeout_ms > 0 ? timeout_ms : 5000);
    struct addrinfo *res = NULL;
    if (comma_resolve_timeout(host, "443", deadline, 0, cancel, &res) != 0 || !res) return -2;
    int32_t n = 0;
    int32_t used = 0;
    int32_t rc = 0;
    for (struct addrinfo *a = res; a; a = a->ai_next) {
        char buf[64];
        const char *text = NULL;
        int family = 0;
        if (a->ai_family == AF_INET && a->ai_addr) {
            family = 4;
            text = inet_ntop(AF_INET, &((struct sockaddr_in *)a->ai_addr)->sin_addr, buf, sizeof buf);
        } else if (a->ai_family == AF_INET6 && a->ai_addr) {
            family = 6;
            text = inet_ntop(AF_INET6, &((struct sockaddr_in6 *)a->ai_addr)->sin6_addr, buf, sizeof buf);
        }
        if (!text) {
            rc = -4;
            break;
        }
        int w = snprintf(out + used, (size_t)(cap - used), "%d %s\n", family, text);
        if (w < 0 || w >= cap - used) {
            rc = -3;
            break;
        }
        used += w;
        n++;
    }
    freeaddrinfo(res);
    if (rc != 0) {
        out[0] = '\0';
        return rc;
    }
    return n;
}

/* --- Windows full-duplex stream (Plain TCP + Schannel TLS, slot-table handle 1..64) --- */

#define COMMA_DUPLEX_MAX 64

typedef struct {
    SOCKET sock;
    SOCKET wake_r;
    SOCKET wake_w;
    CRITICAL_SECTION wake_cs;
    int is_tls;
    int verify_cert;
    int renegotiating;
    int reneg_init;
    char host[256];
    wchar_t *whost;
    int eof;
    int has_cred;
    int has_ctxt;
    CredHandle cred;
    CtxtHandle ctxt;
    SecPkgContext_StreamSizes sizes;
    uint8_t *enc_buf;
    size_t enc_cap;
    size_t enc_len;
    int enc_need_more;
    uint8_t *dec_buf;
    size_t dec_cap;
    size_t dec_pos;
    size_t dec_len;
    uint8_t *out_buf;
    size_t out_cap;
    size_t out_pos;
    size_t out_len;
} comma_duplex_t;

static INIT_ONCE comma_duplex_cs_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION comma_duplex_cs;
static comma_duplex_t *comma_duplex_slots[COMMA_DUPLEX_MAX + 1];

static BOOL CALLBACK comma_duplex_cs_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    InitializeCriticalSection(&comma_duplex_cs);
    return TRUE;
}

static int32_t comma_duplex_alloc_slot(comma_duplex_t *d) {
    InitOnceExecuteOnce(&comma_duplex_cs_once, comma_duplex_cs_init, NULL, NULL);
    EnterCriticalSection(&comma_duplex_cs);
    int32_t h = -1;
    for (int32_t i = 1; i <= COMMA_DUPLEX_MAX; i++) {
        if (!comma_duplex_slots[i]) {
            comma_duplex_slots[i] = d;
            h = i;
            break;
        }
    }
    LeaveCriticalSection(&comma_duplex_cs);
    return h;
}

static comma_duplex_t *comma_duplex_get(int32_t h) {
    if (h <= 0 || h > COMMA_DUPLEX_MAX) return NULL;
    return comma_duplex_slots[h];
}

static void comma_set_err(char *buf, int32_t cap, const char *msg) {
    if (!buf || cap <= 0) return;
    snprintf(buf, (size_t)cap, "%s", msg ? msg : "error");
}

static int comma_make_wake_pair(SOCKET *out_r, SOCKET *out_w) {
    *out_r = INVALID_SOCKET;
    *out_w = INVALID_SOCKET;
    SOCKET l = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (l == INVALID_SOCKET) return -1;
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (bind(l, (struct sockaddr *)&addr, sizeof addr) != 0 || listen(l, 1) != 0) {
        closesocket(l);
        return -1;
    }
    int alen = sizeof addr;
    if (getsockname(l, (struct sockaddr *)&addr, &alen) != 0) {
        closesocket(l);
        return -1;
    }
    SOCKET w = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (w == INVALID_SOCKET) {
        closesocket(l);
        return -1;
    }
    if (connect(w, (struct sockaddr *)&addr, sizeof addr) != 0) {
        closesocket(w);
        closesocket(l);
        return -1;
    }
    SOCKET r = accept(l, NULL, NULL);
    closesocket(l);
    if (r == INVALID_SOCKET) {
        closesocket(w);
        return -1;
    }
    comma_set_nonblock(r, 1);
    comma_set_nonblock(w, 1);
    comma_set_nodelay(w);
    *out_r = r;
    *out_w = w;
    return 0;
}

static int comma_grow_buf(uint8_t **buf, size_t *cap, size_t need) {
    if (*cap >= need) return 1;
    size_t ncap = *cap > 0 ? *cap : 16384;
    while (ncap < need) ncap *= 2;
    uint8_t *nb = (uint8_t *)realloc(*buf, ncap);
    if (!nb) return 0;
    *buf = nb;
    *cap = ncap;
    return 1;
}

static int comma_win_send_all_blocking(SOCKET s, const uint8_t *data, size_t len) {
    size_t off = 0;
    while (off < len) {
        int n = send(s, (const char *)(data + off), (int)(len - off), 0);
        if (n <= 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

static int comma_win_verify_cert(CtxtHandle *ctxt, const char *host, char *err_buf, int32_t err_cap) {
    PCCERT_CONTEXT cert = NULL;
    SECURITY_STATUS ss = QueryContextAttributesW(ctxt, SECPKG_ATTR_REMOTE_CERT_CONTEXT, &cert);
    if (ss != SEC_E_OK || !cert) {
        comma_set_err(err_buf, err_cap, "no peer certificate");
        return 0;
    }
    int wlen = MultiByteToWideChar(CP_UTF8, 0, host, -1, NULL, 0);
    wchar_t *whost = (wlen > 0) ? (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t)) : NULL;
    if (!whost) {
        CertFreeCertificateContext(cert);
        comma_set_err(err_buf, err_cap, "oom host");
        return 0;
    }
    MultiByteToWideChar(CP_UTF8, 0, host, -1, whost, wlen);

    CERT_CHAIN_PARA cpara;
    memset(&cpara, 0, sizeof cpara);
    cpara.cbSize = sizeof cpara;
    PCCERT_CHAIN_CONTEXT chain = NULL;
    int ok = 0;
    if (CertGetCertificateChain(NULL, cert, NULL, cert->hCertStore, &cpara, 0, NULL, &chain) && chain) {
        SSL_EXTRA_CERT_CHAIN_POLICY_PARA spara;
        memset(&spara, 0, sizeof spara);
        spara.cbStruct = sizeof spara;
        spara.dwAuthType = AUTHTYPE_SERVER;
        spara.pwszServerName = whost;
        CERT_CHAIN_POLICY_PARA ppara;
        memset(&ppara, 0, sizeof ppara);
        ppara.cbSize = sizeof ppara;
        ppara.pvExtraPolicyPara = &spara;
        CERT_CHAIN_POLICY_STATUS pstat;
        memset(&pstat, 0, sizeof pstat);
        pstat.cbSize = sizeof pstat;
        if (CertVerifyCertificateChainPolicy(CERT_CHAIN_POLICY_SSL, chain, &ppara, &pstat) && pstat.dwError == 0) {
            ok = 1;
        } else {
            comma_set_err(err_buf, err_cap, "certificate verification failed");
        }
        CertFreeCertificateChain(chain);
    } else {
        comma_set_err(err_buf, err_cap, "certificate chain failed");
    }
    free(whost);
    CertFreeCertificateContext(cert);
    return ok;
}

static int comma_win_handshake_loop(comma_duplex_t *d, SECURITY_STATUS ss, wchar_t *whost, char *err_buf, int32_t err_cap) {
    DWORD flags = ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY |
                  ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM | ISC_REQ_MANUAL_CRED_VALIDATION;
    DWORD out_flags = 0;
    while (ss == SEC_I_CONTINUE_NEEDED || ss == SEC_E_INCOMPLETE_MESSAGE || ss == SEC_I_INCOMPLETE_CREDENTIALS) {
        if (d->enc_len == 0 || ss == SEC_E_INCOMPLETE_MESSAGE) {
            if (!comma_grow_buf(&d->enc_buf, &d->enc_cap, d->enc_len + 16384)) {
                comma_set_err(err_buf, err_cap, "oom handshake");
                return 0;
            }
            int n = recv(d->sock, (char *)(d->enc_buf + d->enc_len), (int)(d->enc_cap - d->enc_len), 0);
            if (n <= 0) {
                comma_set_err(err_buf, err_cap, "tls handshake eof");
                return 0;
            }
            d->enc_len += (size_t)n;
        }
        SecBuffer in_bufs[2];
        in_bufs[0].pvBuffer = d->enc_buf;
        in_bufs[0].cbBuffer = (unsigned long)d->enc_len;
        in_bufs[0].BufferType = SECBUFFER_TOKEN;
        in_bufs[1].pvBuffer = NULL;
        in_bufs[1].cbBuffer = 0;
        in_bufs[1].BufferType = SECBUFFER_EMPTY;
        SecBufferDesc in_desc = { SECBUFFER_VERSION, 2, in_bufs };

        SecBuffer out_bufs[1];
        out_bufs[0].pvBuffer = NULL;
        out_bufs[0].cbBuffer = 0;
        out_bufs[0].BufferType = SECBUFFER_TOKEN;
        SecBufferDesc out_desc = { SECBUFFER_VERSION, 1, out_bufs };

        ss = InitializeSecurityContextW(
            &d->cred, &d->ctxt, whost, flags, 0, 0, &in_desc, 0, NULL, &out_desc, &out_flags, NULL);
        if (out_bufs[0].cbBuffer > 0 && out_bufs[0].pvBuffer) {
            int wr = comma_win_send_all_blocking(d->sock, (const uint8_t *)out_bufs[0].pvBuffer, out_bufs[0].cbBuffer);
            FreeContextBuffer(out_bufs[0].pvBuffer);
            if (wr != 0) {
                comma_set_err(err_buf, err_cap, "tls handshake write failed");
                return 0;
            }
        }
        if (ss == SEC_E_INCOMPLETE_MESSAGE) continue;
        if (ss == SEC_E_OK || ss == SEC_I_CONTINUE_NEEDED) {
            if (in_bufs[1].BufferType == SECBUFFER_EXTRA && in_bufs[1].cbBuffer > 0) {
                size_t ex = (size_t)in_bufs[1].cbBuffer;
                memmove(d->enc_buf, d->enc_buf + (d->enc_len - ex), ex);
                d->enc_len = ex;
            } else {
                d->enc_len = 0;
            }
            if (ss == SEC_E_OK) return 1;
            continue;
        }
        comma_set_err(err_buf, err_cap, "tls handshake failed");
        return 0;
    }
    return ss == SEC_E_OK;
}

int32_t comma_duplex_tls_supported(void) { return 1; }

int32_t comma_duplex_plain(int32_t fd) {
    if (fd < 0) return -1;
    comma_duplex_t *d = (comma_duplex_t *)calloc(1, sizeof *d);
    if (!d) return -1;
    d->sock = (SOCKET)fd;
    if (comma_make_wake_pair(&d->wake_r, &d->wake_w) != 0) {
        free(d);
        return -1;
    }
    InitializeCriticalSection(&d->wake_cs);
    comma_set_sock_timeouts(d->sock, 0);
    comma_set_nodelay(d->sock);
    comma_set_nonblock(d->sock, 1);
    int32_t h = comma_duplex_alloc_slot(d);
    if (h < 0) {
        closesocket(d->wake_r);
        closesocket(d->wake_w);
        DeleteCriticalSection(&d->wake_cs);
        free(d);
    }
    return h;
}

int32_t comma_duplex_tls_wrap(
    int32_t fd, const char *host, int32_t verify_cert, int32_t timeout_ms, char *err_buf, int32_t err_cap) {
    if (fd < 0 || !host || !host[0]) {
        comma_set_err(err_buf, err_cap, "invalid arguments");
        return -1;
    }
    comma_duplex_t *d = (comma_duplex_t *)calloc(1, sizeof *d);
    if (!d) {
        comma_set_err(err_buf, err_cap, "oom");
        return -1;
    }
    d->sock = (SOCKET)fd;
    d->is_tls = 1;
    d->verify_cert = verify_cert ? 1 : 0;
    snprintf(d->host, sizeof d->host, "%s", host);
    if (comma_make_wake_pair(&d->wake_r, &d->wake_w) != 0) {
        free(d);
        comma_set_err(err_buf, err_cap, "wake pair failed");
        return -1;
    }
    InitializeCriticalSection(&d->wake_cs);
    comma_set_sock_timeouts(d->sock, timeout_ms > 0 ? timeout_ms : 15000);
    comma_set_nonblock(d->sock, 0);

    SCHANNEL_CRED sc;
    memset(&sc, 0, sizeof sc);
    sc.dwVersion = SCHANNEL_CRED_VERSION;
    sc.dwFlags = SCH_CRED_NO_DEFAULT_CREDS | SCH_CRED_MANUAL_CRED_VALIDATION |
                 SCH_CRED_IGNORE_NO_REVOCATION_CHECK | SCH_CRED_IGNORE_REVOCATION_OFFLINE;
    TimeStamp exp;
    SECURITY_STATUS ss = AcquireCredentialsHandleW(
        NULL, UNISP_NAME_W, SECPKG_CRED_OUTBOUND, NULL, &sc, NULL, NULL, &d->cred, &exp);
    if (ss != SEC_E_OK) {
        comma_set_err(err_buf, err_cap, "AcquireCredentialsHandle failed");
        goto fail;
    }
    d->has_cred = 1;

    int wlen = MultiByteToWideChar(CP_UTF8, 0, host, -1, NULL, 0);
    d->whost = (wlen > 0) ? (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t)) : NULL;
    if (!d->whost) {
        comma_set_err(err_buf, err_cap, "oom host");
        goto fail;
    }
    MultiByteToWideChar(CP_UTF8, 0, host, -1, d->whost, wlen);

    DWORD flags = ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY |
                  ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM | ISC_REQ_MANUAL_CRED_VALIDATION;
    DWORD out_flags = 0;
    SecBuffer out_bufs[1];
    out_bufs[0].pvBuffer = NULL;
    out_bufs[0].cbBuffer = 0;
    out_bufs[0].BufferType = SECBUFFER_TOKEN;
    SecBufferDesc out_desc = { SECBUFFER_VERSION, 1, out_bufs };
    ss = InitializeSecurityContextW(
        &d->cred, NULL, d->whost, flags, 0, 0, NULL, 0, &d->ctxt, &out_desc, &out_flags, NULL);
    if (ss != SEC_I_CONTINUE_NEEDED) {
        comma_set_err(err_buf, err_cap, "tls client hello failed");
        goto fail;
    }
    d->has_ctxt = 1;
    if (out_bufs[0].cbBuffer > 0 && out_bufs[0].pvBuffer) {
        int wr = comma_win_send_all_blocking(d->sock, (const uint8_t *)out_bufs[0].pvBuffer, out_bufs[0].cbBuffer);
        FreeContextBuffer(out_bufs[0].pvBuffer);
        if (wr != 0) {
            comma_set_err(err_buf, err_cap, "tls client hello write failed");
            goto fail;
        }
    }
    int ok = comma_win_handshake_loop(d, SEC_I_CONTINUE_NEEDED, d->whost, err_buf, err_cap);
    if (!ok) goto fail;
    if (verify_cert && !comma_win_verify_cert(&d->ctxt, host, err_buf, err_cap)) goto fail;
    if (QueryContextAttributesW(&d->ctxt, SECPKG_ATTR_STREAM_SIZES, &d->sizes) != SEC_E_OK) {
        comma_set_err(err_buf, err_cap, "stream sizes failed");
        goto fail;
    }
    comma_set_sock_timeouts(d->sock, 0);
    comma_set_nodelay(d->sock);
    comma_set_nonblock(d->sock, 1);
    d->enc_need_more = 0;
    int32_t h = comma_duplex_alloc_slot(d);
    if (h < 0) {
        comma_set_err(err_buf, err_cap, "too many duplex streams");
        goto fail;
    }
    return h;

fail:
    if (d->has_ctxt) DeleteSecurityContext(&d->ctxt);
    if (d->has_cred) FreeCredentialsHandle(&d->cred);
    free(d->whost);
    free(d->enc_buf);
    free(d->dec_buf);
    free(d->out_buf);
    closesocket(d->wake_r);
    closesocket(d->wake_w);
    DeleteCriticalSection(&d->wake_cs);
    free(d);
    return -1;
}

int32_t comma_duplex_flush(int32_t h) {
    comma_duplex_t *d = comma_duplex_get(h);
    if (!d) return -1;
    while (d->out_pos < d->out_len) {
        int n = send(d->sock, (const char *)(d->out_buf + d->out_pos), (int)(d->out_len - d->out_pos), 0);
        if (n > 0) {
            d->out_pos += (size_t)n;
            continue;
        }
        int err = WSAGetLastError();
        if (n < 0 && err == WSAEWOULDBLOCK) return 1;
        return -1;
    }
    d->out_pos = 0;
    d->out_len = 0;
    return 0;
}

int32_t comma_duplex_write(int32_t h, const uint8_t *buf, int32_t len) {
    comma_duplex_t *d = comma_duplex_get(h);
    if (!d) return -1;
    if (!buf || len <= 0) return 0;
    if (!d->is_tls) {
        int n = send(d->sock, (const char *)buf, len, 0);
        if (n > 0) return n;
        if (n < 0 && WSAGetLastError() == WSAEWOULDBLOCK) return 0;
        return -1;
    }
    int fl = comma_duplex_flush(h);
    if (fl < 0) return -1;
    if (fl > 0 || d->renegotiating) return 0;
    size_t max_msg = d->sizes.cbMaximumMessage > 0 ? (size_t)d->sizes.cbMaximumMessage : 16384;
    size_t chunk = (size_t)len < max_msg ? (size_t)len : max_msg;
    size_t need = (size_t)d->sizes.cbHeader + chunk + (size_t)d->sizes.cbTrailer;
    if (!comma_grow_buf(&d->out_buf, &d->out_cap, need)) return -1;
    memcpy(d->out_buf + d->sizes.cbHeader, buf, chunk);
    SecBuffer bufs[4];
    bufs[0].pvBuffer = d->out_buf;
    bufs[0].cbBuffer = d->sizes.cbHeader;
    bufs[0].BufferType = SECBUFFER_STREAM_HEADER;
    bufs[1].pvBuffer = d->out_buf + d->sizes.cbHeader;
    bufs[1].cbBuffer = (unsigned long)chunk;
    bufs[1].BufferType = SECBUFFER_DATA;
    bufs[2].pvBuffer = d->out_buf + d->sizes.cbHeader + chunk;
    bufs[2].cbBuffer = d->sizes.cbTrailer;
    bufs[2].BufferType = SECBUFFER_STREAM_TRAILER;
    bufs[3].pvBuffer = NULL;
    bufs[3].cbBuffer = 0;
    bufs[3].BufferType = SECBUFFER_EMPTY;
    SecBufferDesc desc = { SECBUFFER_VERSION, 4, bufs };
    if (EncryptMessage(&d->ctxt, 0, &desc, 0) != SEC_E_OK) return -1;
    d->out_pos = 0;
    d->out_len = (size_t)bufs[0].cbBuffer + (size_t)bufs[1].cbBuffer + (size_t)bufs[2].cbBuffer;
    if (comma_duplex_flush(h) < 0) return -1;
    return (int32_t)chunk;
}

int32_t comma_duplex_read(int32_t h, uint8_t *buf, int32_t cap) {
    comma_duplex_t *d = comma_duplex_get(h);
    if (!d || !buf || cap <= 0) return -1;
    if (!d->is_tls) {
        int n = recv(d->sock, (char *)buf, cap, 0);
        if (n > 0) return n;
        if (n == 0) return -1;
        if (WSAGetLastError() == WSAEWOULDBLOCK) return 0;
        return -1;
    }
    if (d->dec_pos < d->dec_len) {
        size_t avail = d->dec_len - d->dec_pos;
        size_t take = avail < (size_t)cap ? avail : (size_t)cap;
        memcpy(buf, d->dec_buf + d->dec_pos, take);
        d->dec_pos += take;
        if (d->dec_pos >= d->dec_len) { d->dec_pos = 0; d->dec_len = 0; }
        return (int32_t)take;
    }
    for (;;) {
        /* Non-blocking Schannel renegotiation / TLS 1.3 post-handshake step: preserves target hostname (`d->whost`),
         * keeps socket non-blocking, and re-runs manual certificate chain + hostname verification on completion. */
        if (d->renegotiating) {
            int fl = comma_duplex_flush(h);
            if (fl < 0) { d->eof = 1; return -1; }
            if (fl > 0) return 0;
            if (d->reneg_init || (d->enc_len > 0 && !d->enc_need_more)) {
                DWORD flags = ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY |
                              ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM | ISC_REQ_MANUAL_CRED_VALIDATION;
                DWORD out_flags = 0;
                SecBuffer in_bufs[2];
                in_bufs[0].pvBuffer = d->enc_len > 0 ? d->enc_buf : NULL;
                in_bufs[0].cbBuffer = (unsigned long)d->enc_len;
                in_bufs[0].BufferType = SECBUFFER_TOKEN;
                in_bufs[1].pvBuffer = NULL;
                in_bufs[1].cbBuffer = 0;
                in_bufs[1].BufferType = SECBUFFER_EMPTY;
                SecBufferDesc in_desc = { SECBUFFER_VERSION, 2, in_bufs };
                SecBufferDesc *in_ptr = (d->reneg_init && d->enc_len == 0) ? NULL : &in_desc;
                d->reneg_init = 0;
                SecBuffer out_bufs[1];
                out_bufs[0].pvBuffer = NULL;
                out_bufs[0].cbBuffer = 0;
                out_bufs[0].BufferType = SECBUFFER_TOKEN;
                SecBufferDesc out_desc = { SECBUFFER_VERSION, 1, out_bufs };
                SECURITY_STATUS rss = InitializeSecurityContextW(
                    &d->cred, &d->ctxt, d->whost, flags, 0, 0, in_ptr, 0, NULL, &out_desc, &out_flags, NULL);
                if (out_bufs[0].cbBuffer > 0 && out_bufs[0].pvBuffer) {
                    if (!comma_grow_buf(&d->out_buf, &d->out_cap, (size_t)out_bufs[0].cbBuffer)) {
                        FreeContextBuffer(out_bufs[0].pvBuffer);
                        d->eof = 1;
                        return -1;
                    }
                    memcpy(d->out_buf, out_bufs[0].pvBuffer, (size_t)out_bufs[0].cbBuffer);
                    d->out_pos = 0;
                    d->out_len = (size_t)out_bufs[0].cbBuffer;
                    FreeContextBuffer(out_bufs[0].pvBuffer);
                    if (comma_duplex_flush(h) < 0) { d->eof = 1; return -1; }
                }
                if (rss == SEC_E_INCOMPLETE_MESSAGE) {
                    d->enc_need_more = 1;
                } else if (rss == SEC_E_OK || rss == SEC_I_CONTINUE_NEEDED) {
                    if (in_bufs[1].BufferType == SECBUFFER_EXTRA && in_bufs[1].cbBuffer > 0) {
                        size_t extra = (size_t)in_bufs[1].cbBuffer;
                        memmove(d->enc_buf, d->enc_buf + (d->enc_len - extra), extra);
                        d->enc_len = extra;
                    } else {
                        d->enc_len = 0;
                    }
                    d->enc_need_more = 0;
                    if (rss == SEC_E_OK) {
                        /* Always re-validate peer cert chain & target hostname before delivering any application data. */
                        if (d->verify_cert && !comma_win_verify_cert(&d->ctxt, d->host, NULL, 0)) {
                            d->eof = 1;
                            return -1;
                        }
                        if (QueryContextAttributesW(&d->ctxt, SECPKG_ATTR_STREAM_SIZES, &d->sizes) != SEC_E_OK) {
                            d->eof = 1;
                            return -1;
                        }
                        d->renegotiating = 0;
                        continue;
                    }
                    if (d->out_pos < d->out_len) return 0;
                    if (d->enc_len > 0) continue;
                } else {
                    /* Fail-closed on unsupported renegotiation, client-cert demand, or handshake error. */
                    d->eof = 1;
                    return -1;
                }
            }
        } else if (d->enc_len > 0 && !d->enc_need_more) {
            SecBuffer bufs[4];
            bufs[0].pvBuffer = d->enc_buf;
            bufs[0].cbBuffer = (unsigned long)d->enc_len;
            bufs[0].BufferType = SECBUFFER_DATA;
            for (int i = 1; i < 4; i++) {
                bufs[i].pvBuffer = NULL;
                bufs[i].cbBuffer = 0;
                bufs[i].BufferType = SECBUFFER_EMPTY;
            }
            SecBufferDesc desc = { SECBUFFER_VERSION, 4, bufs };
            SECURITY_STATUS ss = DecryptMessage(&d->ctxt, &desc, 0, NULL);
            if (ss == SEC_E_OK || ss == SEC_I_CONTEXT_EXPIRED) {
                SecBuffer *data_b = NULL, *extra_b = NULL;
                for (int i = 0; i < 4; i++) {
                    if (bufs[i].BufferType == SECBUFFER_DATA) data_b = &bufs[i];
                    else if (bufs[i].BufferType == SECBUFFER_EXTRA) extra_b = &bufs[i];
                }
                if (data_b && data_b->cbBuffer > 0) {
                    if (!comma_grow_buf(&d->dec_buf, &d->dec_cap, (size_t)data_b->cbBuffer)) return -1;
                    memcpy(d->dec_buf, data_b->pvBuffer, (size_t)data_b->cbBuffer);
                    d->dec_pos = 0;
                    d->dec_len = (size_t)data_b->cbBuffer;
                }
                if (extra_b && extra_b->cbBuffer > 0) {
                    memmove(d->enc_buf, extra_b->pvBuffer, (size_t)extra_b->cbBuffer);
                    d->enc_len = (size_t)extra_b->cbBuffer;
                } else {
                    d->enc_len = 0;
                }
                d->enc_need_more = 0;
                if (ss == SEC_I_CONTEXT_EXPIRED) d->eof = 1;
                if (d->dec_len > 0) {
                    size_t take = d->dec_len < (size_t)cap ? d->dec_len : (size_t)cap;
                    memcpy(buf, d->dec_buf, take);
                    d->dec_pos = take;
                    if (d->dec_pos >= d->dec_len) { d->dec_pos = 0; d->dec_len = 0; }
                    return (int32_t)take;
                }
                if (d->eof) return -1;
                continue;
            }
            if (ss == SEC_I_RENEGOTIATE) {
                SecBuffer *extra_b = NULL;
                for (int i = 0; i < 4; i++) {
                    if (bufs[i].BufferType == SECBUFFER_EXTRA) { extra_b = &bufs[i]; break; }
                }
                if (extra_b && extra_b->cbBuffer > 0) {
                    memmove(d->enc_buf, extra_b->pvBuffer, (size_t)extra_b->cbBuffer);
                    d->enc_len = (size_t)extra_b->cbBuffer;
                } else {
                    d->enc_len = 0;
                }
                d->renegotiating = 1;
                d->reneg_init = 1;
                d->enc_need_more = 0;
                continue;
            }
            if (ss == SEC_E_INCOMPLETE_MESSAGE) {
                d->enc_need_more = 1;
            } else {
                d->eof = 1;
                return -1;
            }
        }
        if (d->eof) return -1;
        if (!comma_grow_buf(&d->enc_buf, &d->enc_cap, d->enc_len + 16384)) return -1;
        int n = recv(d->sock, (char *)(d->enc_buf + d->enc_len), (int)(d->enc_cap - d->enc_len), 0);
        if (n > 0) {
            d->enc_len += (size_t)n;
            d->enc_need_more = 0;
            continue;
        }
        if (n == 0) { d->eof = 1; return -1; }
        if (WSAGetLastError() == WSAEWOULDBLOCK) return 0;
        d->eof = 1;
        return -1;
    }
}

int32_t comma_duplex_wait(int32_t h, int32_t want_write, int32_t timeout_ms) {
    comma_duplex_t *d = comma_duplex_get(h);
    if (!d) return -1;
    if (d->is_tls && (d->dec_pos < d->dec_len || d->reneg_init || (d->enc_len > 0 && !d->enc_need_more))) {
        return 1;
    }
    fd_set rfds, wfds;
    FD_ZERO(&rfds);
    FD_ZERO(&wfds);
    FD_SET(d->sock, &rfds);
    FD_SET(d->wake_r, &rfds);
    int need_w = d->renegotiating ? (d->out_pos < d->out_len) : (want_write || (d->out_pos < d->out_len));
    if (need_w) FD_SET(d->sock, &wfds);
    struct timeval tv;
    int ms = timeout_ms < 0 ? 0 : timeout_ms;
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    int rc = select(0, &rfds, need_w ? &wfds : NULL, NULL, &tv);
    if (rc > 0 && FD_ISSET(d->wake_r, &rfds)) {
        char drain[64];
        while (recv(d->wake_r, drain, sizeof drain, 0) > 0) {}
    }
    return rc < 0 ? -1 : rc;
}

void comma_duplex_wake(int32_t h) {
    if (h <= 0 || h > COMMA_DUPLEX_MAX) return;
    InitOnceExecuteOnce(&comma_duplex_cs_once, comma_duplex_cs_init, NULL, NULL);
    EnterCriticalSection(&comma_duplex_cs);
    comma_duplex_t *d = comma_duplex_slots[h];
    if (d && d->wake_w != INVALID_SOCKET) {
        char b = 1;
        send(d->wake_w, &b, 1, 0);
    }
    LeaveCriticalSection(&comma_duplex_cs);
}

void comma_duplex_close(int32_t h) {
    if (h <= 0 || h > COMMA_DUPLEX_MAX) return;
    InitOnceExecuteOnce(&comma_duplex_cs_once, comma_duplex_cs_init, NULL, NULL);
    EnterCriticalSection(&comma_duplex_cs);
    comma_duplex_t *d = comma_duplex_slots[h];
    comma_duplex_slots[h] = NULL;
    if (d && d->wake_w != INVALID_SOCKET) {
        closesocket(d->wake_w);
        d->wake_w = INVALID_SOCKET;
    }
    LeaveCriticalSection(&comma_duplex_cs);
    if (!d) return;
    if (d->wake_r != INVALID_SOCKET) closesocket(d->wake_r);
    if (d->has_ctxt) DeleteSecurityContext(&d->ctxt);
    if (d->has_cred) FreeCredentialsHandle(&d->cred);
    if (d->sock != INVALID_SOCKET) closesocket(d->sock);
    free(d->whost);
    free(d->enc_buf);
    free(d->dec_buf);
    free(d->out_buf);
    DeleteCriticalSection(&d->wake_cs);
    free(d);
}

#else

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#if defined(__linux__) && !defined(__ANDROID__)
#define COMMA_DUPLEX_OPENSSL 1
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#else
#define COMMA_DUPLEX_OPENSSL 0
#endif

static uint64_t comma_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

int32_t comma_sock_shutdown(int32_t fd);

/* A pipe neither end of which blocks or goes to a child process. */
static int comma_wake_pipe(int p[2]) {
    if (pipe(p) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        if (fcntl(p[i], F_SETFD, FD_CLOEXEC) != 0) goto fail;
        int fl = fcntl(p[i], F_GETFL, 0);
        if (fl < 0 || fcntl(p[i], F_SETFL, fl | O_NONBLOCK) != 0) goto fail;
    }
    return 0;
fail:
    close(p[0]);
    close(p[1]);
    p[0] = -1;
    p[1] = -1;
    return -1;
}

static void comma_wake_pipe_tell(int w) {
    ssize_t n;
    do { n = write(w, "x", 1); } while (n < 0 && errno == EINTR);
}

/* A cancel the waits below end on: a pipe written once and never read, so one fired before a wait ends that wait too.
 * The handle is both its ends (the read end + 1 above, the write end below); 0: none could be made. The caller keeps it
 * from being fired once it is freed (comma_tls.pion `Interrupt`). */
int64_t comma_cancel_new(void) {
    int p[2];
    if (comma_wake_pipe(p) != 0) return 0;
    return ((int64_t)(p[0] + 1) << 32) | (int64_t)(uint32_t)p[1];
}

static int comma_cancel_fd(int64_t cancel) { return (int)(cancel >> 32) - 1; }

void comma_cancel_fire(int64_t cancel) {
    if (cancel) comma_wake_pipe_tell((int)(cancel & 0xffffffff));
}

void comma_cancel_free(int64_t cancel) {
    if (!cancel) return;
    close(comma_cancel_fd(cancel));
    close((int)(cancel & 0xffffffff));
}

/* Until `fd` is ready for `events` or failed (1), `cancel` is fired (-1; 0: none) or `deadline` is past (0; a
 * `deadline` of 0 is none). */
static int comma_wait_fd(int fd, short events, int64_t cancel, uint64_t deadline) {
    for (;;) {
        int ms = -1;
        if (deadline) {
            uint64_t now = comma_now_ms();
            if (now >= deadline) return 0;
            ms = deadline - now > 0x7fffffff ? 0x7fffffff : (int)(deadline - now);
        }
        struct pollfd on[2];
        on[0].fd = fd;
        on[0].events = events;
        on[0].revents = 0;
        on[1].fd = comma_cancel_fd(cancel); /* (-1 for none: poll passes it over) */
        on[1].events = POLLIN;
        on[1].revents = 0;
        int n = poll(on, 2, ms);
        if (n < 0 && errno != EINTR) return 0;
        if (n <= 0) continue;
        return on[1].revents ? -1 : 1;
    }
}

/* For tests: how long every name lookup takes at the least, in ms (0: as long as it does). */
static int32_t comma_test_gai_ms = 0;
void comma_test_resolver_hold(int32_t ms) { __atomic_store_n(&comma_test_gai_ms, ms, __ATOMIC_RELEASE); }

static int comma_gai_live = 0; /* the lookups' threads not ended */

typedef struct {
    pthread_mutex_t mu;
    int answered[2]; /* a pipe: written once the answer is there */
    char *host;
    char service[16];
    struct addrinfo *res;
    int rc;
    int done;
    int flags; /* getaddrinfo's ai_flags */
    int refs;
} CommaGaiPosix;

static void comma_gai_posix_release(CommaGaiPosix *req) {
    if (__atomic_sub_fetch(&req->refs, 1, __ATOMIC_ACQ_REL) == 0) {
        if (req->res) freeaddrinfo(req->res);
        free(req->host);
        close(req->answered[0]);
        close(req->answered[1]);
        pthread_mutex_destroy(&req->mu);
        free(req);
    }
}

static void *comma_gai_posix_thread(void *arg) {
    CommaGaiPosix *req = (CommaGaiPosix *)arg;
    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = req->flags;
    int32_t held = __atomic_load_n(&comma_test_gai_ms, __ATOMIC_ACQUIRE);
    if (held > 0) (void)poll(NULL, 0, held);
    struct addrinfo *res = NULL;
    int rc = getaddrinfo(req->host, req->service, &hints, &res);
    pthread_mutex_lock(&req->mu);
    req->res = res;
    req->rc = rc;
    req->done = 1;
    pthread_mutex_unlock(&req->mu);
    comma_wake_pipe_tell(req->answered[1]);
    comma_gai_posix_release(req);
    __atomic_sub_fetch(&comma_gai_live, 1, __ATOMIC_ACQ_REL);
    return NULL;
}

/* `ai_flags`: what getaddrinfo is asked with (AI_ADDRCONFIG to dial; 0 for every address there is, both families,
 * whatever this machine's own interfaces). 0, or -1: it does not resolve, or not before `deadline` (0: none) or
 * `cancel`. A lookup cannot be stopped, so it has a thread of its own, which ends with it and drops an answer nobody
 * waits for any more. */
static int comma_resolve_timeout(const char *host, const char *service, uint64_t deadline, int ai_flags, int64_t cancel, struct addrinfo **out_res) {
    *out_res = NULL;
    struct addrinfo num_hints;
    memset(&num_hints, 0, sizeof num_hints);
    num_hints.ai_family = AF_UNSPEC;
    num_hints.ai_socktype = SOCK_STREAM;
    num_hints.ai_flags = AI_NUMERICHOST;
    if (getaddrinfo(host, service, &num_hints, out_res) == 0 && *out_res) return 0;

    if (deadline && comma_now_ms() >= deadline) return -1;
    CommaGaiPosix *req = (CommaGaiPosix *)calloc(1, sizeof *req);
    if (!req) return -1;
    size_t hlen = strlen(host) + 1;
    req->host = (char *)malloc(hlen);
    if (!req->host) { free(req); return -1; }
    memcpy(req->host, host, hlen);
    snprintf(req->service, sizeof req->service, "%s", service);
    if (pthread_mutex_init(&req->mu, NULL) != 0) {
        free(req->host);
        free(req);
        return -1;
    }
    if (comma_wake_pipe(req->answered) != 0) {
        pthread_mutex_destroy(&req->mu);
        free(req->host);
        free(req);
        return -1;
    }
    req->flags = ai_flags;
    req->refs = 2;
    pthread_t th;
    if (__atomic_add_fetch(&comma_gai_live, 1, __ATOMIC_ACQ_REL) > COMMA_GAI_MOST || pthread_create(&th, NULL, comma_gai_posix_thread, req) != 0) {
        __atomic_sub_fetch(&comma_gai_live, 1, __ATOMIC_ACQ_REL);
        req->refs = 1;
        comma_gai_posix_release(req);
        return -1;
    }
    pthread_detach(th);

    int came = comma_wait_fd(req->answered[0], POLLIN, cancel, deadline);
    int ok = -1;
    pthread_mutex_lock(&req->mu);
    if (came > 0 && req->done && req->rc == 0 && req->res) {
        *out_res = req->res;
        req->res = NULL;
        ok = 0;
    }
    pthread_mutex_unlock(&req->mu);
    comma_gai_posix_release(req);
    return ok;
}

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int32_t fd;
    uint64_t deadline;
    int cancelled;
    int fired;
    int refs;
} CommaDeadlinePosix;

static void comma_deadline_posix_release(CommaDeadlinePosix *d) {
    if (__atomic_sub_fetch(&d->refs, 1, __ATOMIC_ACQ_REL) == 0) {
        pthread_cond_destroy(&d->cv);
        pthread_mutex_destroy(&d->mu);
        free(d);
    }
}

static void *comma_deadline_posix_thread(void *arg) {
    CommaDeadlinePosix *d = (CommaDeadlinePosix *)arg;
    pthread_mutex_lock(&d->mu);
    while (!d->cancelled) {
        uint64_t now = comma_now_ms();
        if (now >= d->deadline) break;
        uint64_t rem = d->deadline - now;
        uint64_t step = rem > 50 ? 50 : rem;
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_sec += (time_t)(step / 1000);
        ts.tv_nsec += (long)((step % 1000) * 1000000ULL);
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec += 1;
            ts.tv_nsec -= 1000000000L;
        }
        pthread_cond_timedwait(&d->cv, &d->mu, &ts);
    }
    if (!d->cancelled && d->fd >= 0) {
        comma_sock_shutdown(d->fd);
        d->fired = 1;
    }
    pthread_mutex_unlock(&d->mu);
    comma_deadline_posix_release(d);
    return NULL;
}

int64_t comma_sock_deadline_arm(int32_t fd, int32_t timeout_ms) {
    if (fd < 0 || timeout_ms <= 0) return 0;
    CommaDeadlinePosix *d = (CommaDeadlinePosix *)calloc(1, sizeof *d);
    if (!d) return 0;
    d->fd = fd;
    d->deadline = comma_now_ms() + (uint64_t)timeout_ms;
    if (pthread_mutex_init(&d->mu, NULL) != 0) {
        free(d);
        return 0;
    }
    if (pthread_cond_init(&d->cv, NULL) != 0) {
        pthread_mutex_destroy(&d->mu);
        free(d);
        return 0;
    }
    d->refs = 2;
    pthread_t th;
    if (pthread_create(&th, NULL, comma_deadline_posix_thread, d) != 0) {
        d->refs = 1;
        comma_deadline_posix_release(d);
        return 0;
    }
    pthread_detach(th);
    return (int64_t)(uintptr_t)d;
}

int32_t comma_sock_deadline_disarm(int64_t handle) {
    if (handle == 0) return 0;
    CommaDeadlinePosix *d = (CommaDeadlinePosix *)(uintptr_t)handle;
    pthread_mutex_lock(&d->mu);
    d->cancelled = 1;
    int32_t did_fire = d->fired ? 1 : 0;
    pthread_cond_signal(&d->cv);
    pthread_mutex_unlock(&d->mu);
    comma_deadline_posix_release(d);
    return did_fire;
}

int32_t comma_sock_shutdown(int32_t fd) {
    return fd >= 0 && shutdown(fd, SHUT_RDWR) == 0 ? 0 : -1;
}

int32_t comma_sock_readable(int32_t fd, int32_t timeout_ms) {
    if (fd < 0) return 0;
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int rc = poll(&pfd, 1, timeout_ms < 0 ? 0 : timeout_ms);
    return (rc > 0 && (pfd.revents & (POLLIN | POLLHUP | POLLERR))) ? 1 : 0;
}

int32_t comma_sock_set_write_timeout(int32_t fd, int32_t timeout_ms) {
    if (fd < 0) return -1;
    struct timeval tv;
    int32_t ms = timeout_ms > 0 ? timeout_ms : 0;
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    return setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv) == 0 ? 0 : -1;
}

int32_t comma_sock_set_read_timeout(int32_t fd, int32_t timeout_ms) {
    if (fd < 0) return -1;
    struct timeval tv;
    int32_t ms = timeout_ms > 0 ? timeout_ms : 0;
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    return setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv) == 0 ? 0 : -1;
}

int32_t comma_sock_set_timeout(int32_t fd, int32_t timeout_ms) {
    if (fd < 0) return -1;
    struct timeval tv;
    tv.tv_sec = timeout_ms > 0 ? timeout_ms / 1000 : 0;
    tv.tv_usec = timeout_ms > 0 ? (timeout_ms % 1000) * 1000 : 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    return 0;
}

static void comma_set_nonblock_fd(int fd, int nb) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0) return;
    if (nb) fl |= O_NONBLOCK;
    else fl &= ~O_NONBLOCK;
    (void)fcntl(fd, F_SETFL, fl);
}

static void comma_set_nodelay_fd(int fd) {
    int one = 1;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
}

static void comma_set_timeouts_fd(int fd, int32_t timeout_ms) {
    struct timeval tv;
    if (timeout_ms > 0) {
        tv.tv_sec = timeout_ms / 1000;
        tv.tv_usec = (timeout_ms % 1000) * 1000;
    } else {
        tv.tv_sec = 0;
        tv.tv_usec = 0;
    }
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
}

/* A connected socket (blocking) to `host`:`port`, by the first of its addresses that takes the connection, within
 * `timeout_ms` (<= 0: as long as the system tries), or until `cancel` is fired (0: none). -2 when the name does not
 * resolve, or not in time, else -1. */
int32_t comma_sock_connect_timeout(const char *host, int32_t port, int32_t timeout_ms, int64_t cancel) {
    if (!host || !*host) return -2;
    char service[16];
    snprintf(service, sizeof service, "%d", (int)port);
    struct addrinfo *res = NULL;
    uint64_t deadline = timeout_ms > 0 ? comma_now_ms() + (uint64_t)timeout_ms : 0;
    if (comma_resolve_timeout(host, service, deadline, AI_ADDRCONFIG, cancel, &res) != 0 || !res) return -2;
    int32_t out = -1;
    for (struct addrinfo *a = res; a; a = a->ai_next) {
        if (deadline && comma_now_ms() >= deadline) break;
        int fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd < 0) continue;
#ifdef SO_NOSIGPIPE
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
        comma_set_nonblock_fd(fd, 1);
        int waited = 1;
        int took = connect(fd, a->ai_addr, a->ai_addrlen) == 0;
        /* (interrupted by a signal, it goes on by itself as one in progress does) */
        if (!took && (errno == EINPROGRESS || errno == EINTR)) {
            waited = comma_wait_fd(fd, POLLOUT, cancel, deadline);
            int so_err = 0;
            socklen_t slen = sizeof so_err;
            took = waited > 0 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) == 0 && so_err == 0;
        }
        if (took) {
            comma_set_nonblock_fd(fd, 0);
            comma_set_nodelay_fd(fd);
            out = fd;
            break;
        }
        close(fd);
        if (waited < 0) break;
    }
    freeaddrinfo(res);
    return out;
}

/* Every address `host` resolves to (the system resolver, as `comma_sock_connect_timeout` asks it), within `timeout_ms`
 * (<= 0: 5 s), one per line as "4 <IPv4>" or "6 <IPv6>" into `out` (NUL-terminated), for a caller that checks them all
 * and then connects to one by its number. Returns how many; -2 when it does not resolve, or not in time or before
 * `cancel` is fired (0: none) (an answer that comes later is dropped, never used); -3 when they do not all fit in `cap`
 * (never a part of them); -4 for an address of another family. */
int32_t comma_sock_resolve(const char *host, int32_t timeout_ms, char *out, int32_t cap, int64_t cancel) {
    if (!host || !*host || !out || cap <= 0) return -3;
    out[0] = '\0';
    uint64_t deadline = comma_now_ms() + (uint64_t)(timeout_ms > 0 ? timeout_ms : 5000);
    struct addrinfo *res = NULL;
    if (comma_resolve_timeout(host, "443", deadline, 0, cancel, &res) != 0 || !res) return -2;
    int32_t n = 0;
    int32_t used = 0;
    int32_t rc = 0;
    for (struct addrinfo *a = res; a; a = a->ai_next) {
        char buf[64];
        const char *text = NULL;
        int family = 0;
        if (a->ai_family == AF_INET && a->ai_addr) {
            family = 4;
            text = inet_ntop(AF_INET, &((struct sockaddr_in *)a->ai_addr)->sin_addr, buf, sizeof buf);
        } else if (a->ai_family == AF_INET6 && a->ai_addr) {
            family = 6;
            text = inet_ntop(AF_INET6, &((struct sockaddr_in6 *)a->ai_addr)->sin6_addr, buf, sizeof buf);
        }
        if (!text) {
            rc = -4;
            break;
        }
        int w = snprintf(out + used, (size_t)(cap - used), "%d %s\n", family, text);
        if (w < 0 || w >= cap - used) {
            rc = -3;
            break;
        }
        used += w;
        n++;
    }
    freeaddrinfo(res);
    if (rc != 0) {
        out[0] = '\0';
        return rc;
    }
    return n;
}

/* --- POSIX full-duplex stream (Plain TCP everywhere + OpenSSL TLS on Linux, slot-table handle 1..64) --- */

#define COMMA_DUPLEX_MAX 64

typedef struct {
    int fd;
    int wake_r;
    int wake_w;
    int is_tls;
    int read_wants_write;
    int write_wants_read;
#if COMMA_DUPLEX_OPENSSL
    SSL_CTX *ctx;
    SSL *ssl;
#endif
} comma_duplex_t;

static pthread_mutex_t comma_duplex_mu = PTHREAD_MUTEX_INITIALIZER;
static comma_duplex_t *comma_duplex_slots[COMMA_DUPLEX_MAX + 1];

static int32_t comma_duplex_alloc_slot(comma_duplex_t *d) {
    pthread_mutex_lock(&comma_duplex_mu);
    int32_t h = -1;
    for (int32_t i = 1; i <= COMMA_DUPLEX_MAX; i++) {
        if (!comma_duplex_slots[i]) {
            comma_duplex_slots[i] = d;
            h = i;
            break;
        }
    }
    pthread_mutex_unlock(&comma_duplex_mu);
    return h;
}

static comma_duplex_t *comma_duplex_get(int32_t h) {
    if (h <= 0 || h > COMMA_DUPLEX_MAX) return NULL;
    return comma_duplex_slots[h];
}

static void comma_set_err(char *buf, int32_t cap, const char *msg) {
    if (!buf || cap <= 0) return;
    snprintf(buf, (size_t)cap, "%s", msg ? msg : "error");
}

static int comma_init_wake_pipe(comma_duplex_t *d) {
    int fds[2] = { -1, -1 };
    if (pipe(fds) != 0) return -1;
    comma_set_nonblock_fd(fds[0], 1);
    comma_set_nonblock_fd(fds[1], 1);
    d->wake_r = fds[0];
    d->wake_w = fds[1];
    return 0;
}

int32_t comma_duplex_tls_supported(void) {
#if COMMA_DUPLEX_OPENSSL
    return 1;
#else
    return 0;
#endif
}

int32_t comma_duplex_plain(int32_t fd) {
    if (fd < 0) return -1;
    comma_duplex_t *d = (comma_duplex_t *)calloc(1, sizeof *d);
    if (!d) return -1;
    d->fd = fd;
    d->wake_r = -1;
    d->wake_w = -1;
    if (comma_init_wake_pipe(d) != 0) {
        free(d);
        return -1;
    }
    comma_set_timeouts_fd(fd, 0);
    comma_set_nodelay_fd(fd);
    comma_set_nonblock_fd(fd, 1);
    int32_t h = comma_duplex_alloc_slot(d);
    if (h < 0) {
        close(d->wake_r);
        close(d->wake_w);
        free(d);
    }
    return h;
}

#if COMMA_DUPLEX_OPENSSL
static pthread_once_t comma_sigpipe_once = PTHREAD_ONCE_INIT;
static void comma_ignore_sigpipe(void) { (void)signal(SIGPIPE, SIG_IGN); }

static int comma_is_ip_literal(const char *host) {
    struct in_addr a4;
    struct in6_addr a6;
    return inet_pton(AF_INET, host, &a4) == 1 || inet_pton(AF_INET6, host, &a6) == 1;
}
#endif

int32_t comma_duplex_tls_wrap(
    int32_t fd, const char *host, int32_t verify_cert, int32_t timeout_ms, char *err_buf, int32_t err_cap) {
#if COMMA_DUPLEX_OPENSSL
    pthread_once(&comma_sigpipe_once, comma_ignore_sigpipe);
    if (fd < 0 || !host || !host[0]) {
        comma_set_err(err_buf, err_cap, "invalid arguments");
        return -1;
    }
    comma_duplex_t *d = (comma_duplex_t *)calloc(1, sizeof *d);
    if (!d) {
        comma_set_err(err_buf, err_cap, "oom");
        return -1;
    }
    d->fd = fd;
    d->is_tls = 1;
    if (comma_init_wake_pipe(d) != 0) {
        free(d);
        comma_set_err(err_buf, err_cap, "wake pipe failed");
        return -1;
    }
    comma_set_nonblock_fd(fd, 0);
    comma_set_timeouts_fd(fd, timeout_ms > 0 ? timeout_ms : 15000);

    d->ctx = SSL_CTX_new(TLS_client_method());
    if (!d->ctx) {
        comma_set_err(err_buf, err_cap, "SSL_CTX_new failed");
        goto fail;
    }
    SSL_CTX_set_min_proto_version(d->ctx, TLS1_2_VERSION);
    if (verify_cert) {
        if (SSL_CTX_set_default_verify_paths(d->ctx) != 1) {
            comma_set_err(err_buf, err_cap, "default CA paths failed");
            goto fail;
        }
        SSL_CTX_set_verify(d->ctx, SSL_VERIFY_PEER, NULL);
    } else {
        SSL_CTX_set_verify(d->ctx, SSL_VERIFY_NONE, NULL);
    }
    d->ssl = SSL_new(d->ctx);
    if (!d->ssl) {
        comma_set_err(err_buf, err_cap, "SSL_new failed");
        goto fail;
    }
    if (!comma_is_ip_literal(host)) {
        SSL_set_tlsext_host_name(d->ssl, host);
    }
    if (verify_cert) {
        if (comma_is_ip_literal(host)) {
            X509_VERIFY_PARAM *param = SSL_get0_param(d->ssl);
            if (!param || X509_VERIFY_PARAM_set1_ip_asc(param, host) != 1) {
                comma_set_err(err_buf, err_cap, "ip verify param failed");
                goto fail;
            }
        } else {
            if (SSL_set1_host(d->ssl, host) != 1) {
                comma_set_err(err_buf, err_cap, "host verify param failed");
                goto fail;
            }
        }
    }
    SSL_set_mode(d->ssl, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER | SSL_MODE_AUTO_RETRY);
    if (SSL_set_fd(d->ssl, fd) != 1) {
        comma_set_err(err_buf, err_cap, "SSL_set_fd failed");
        goto fail;
    }
    if (SSL_connect(d->ssl) != 1) {
        unsigned long e = ERR_get_error();
        char eb[256];
        if (e != 0) {
            ERR_error_string_n(e, eb, sizeof eb);
            comma_set_err(err_buf, err_cap, eb);
        } else {
            comma_set_err(err_buf, err_cap, "SSL_connect failed");
        }
        goto fail;
    }
    SSL_clear_mode(d->ssl, SSL_MODE_AUTO_RETRY);
    comma_set_timeouts_fd(fd, 0);
    comma_set_nodelay_fd(fd);
    comma_set_nonblock_fd(fd, 1);
    int32_t h = comma_duplex_alloc_slot(d);
    if (h < 0) {
        comma_set_err(err_buf, err_cap, "too many duplex streams");
        goto fail;
    }
    return h;

fail:
    if (d->ssl) SSL_free(d->ssl);
    if (d->ctx) SSL_CTX_free(d->ctx);
    close(d->wake_r);
    close(d->wake_w);
    free(d);
    return -1;
#else
    (void)fd; (void)host; (void)verify_cert; (void)timeout_ms;
    comma_set_err(err_buf, err_cap, "duplex tls not compiled on this platform");
    return -1;
#endif
}

int32_t comma_duplex_flush(int32_t h) {
    (void)h;
    return 0;
}

int32_t comma_duplex_write(int32_t h, const uint8_t *buf, int32_t len) {
    comma_duplex_t *d = comma_duplex_get(h);
    if (!d) return -1;
    if (!buf || len <= 0) return 0;
#if COMMA_DUPLEX_OPENSSL
    if (d->is_tls) {
        int rc = SSL_write(d->ssl, buf, len);
        if (rc > 0) {
            d->write_wants_read = 0;
            return rc;
        }
        int err = SSL_get_error(d->ssl, rc);
        if (err == SSL_ERROR_WANT_WRITE) return 0;
        if (err == SSL_ERROR_WANT_READ) {
            d->write_wants_read = 1;
            return 0;
        }
        return -1;
    }
#endif
    ssize_t n;
#ifdef MSG_NOSIGNAL
    do { n = send(d->fd, buf, (size_t)len, MSG_NOSIGNAL); } while (n < 0 && errno == EINTR);
#else
    do { n = write(d->fd, buf, (size_t)len); } while (n < 0 && errno == EINTR);
#endif
    if (n > 0) return (int32_t)n;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
    return -1;
}

int32_t comma_duplex_read(int32_t h, uint8_t *buf, int32_t cap) {
    comma_duplex_t *d = comma_duplex_get(h);
    if (!d || !buf || cap <= 0) return -1;
#if COMMA_DUPLEX_OPENSSL
    if (d->is_tls) {
        int rc = SSL_read(d->ssl, buf, cap);
        if (rc > 0) {
            d->read_wants_write = 0;
            return rc;
        }
        int err = SSL_get_error(d->ssl, rc);
        if (err == SSL_ERROR_WANT_READ) {
            d->read_wants_write = 0;
            return 0;
        }
        if (err == SSL_ERROR_WANT_WRITE) {
            d->read_wants_write = 1;
            return 0;
        }
        return -1;
    }
#endif
    ssize_t n;
    do { n = read(d->fd, buf, (size_t)cap); } while (n < 0 && errno == EINTR);
    if (n > 0) return (int32_t)n;
    if (n == 0) return -1;
    if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
    return -1;
}

int32_t comma_duplex_wait(int32_t h, int32_t want_write, int32_t timeout_ms) {
    comma_duplex_t *d = comma_duplex_get(h);
    if (!d) return -1;
#if COMMA_DUPLEX_OPENSSL
    if (d->is_tls && SSL_pending(d->ssl) > 0) {
        return 1;
    }
#endif
    struct pollfd pfds[2];
    pfds[0].fd = d->fd;
    pfds[0].events = POLLIN | ((want_write || d->read_wants_write) ? POLLOUT : 0);
    pfds[0].revents = 0;
    pfds[1].fd = d->wake_r;
    pfds[1].events = POLLIN;
    pfds[1].revents = 0;
    int rc;
    do { rc = poll(pfds, 2, timeout_ms < 0 ? 0 : timeout_ms); } while (rc < 0 && errno == EINTR);
    if (rc > 0 && (pfds[1].revents & POLLIN)) {
        char drain[64];
        while (read(d->wake_r, drain, sizeof drain) > 0) {}
    }
    return rc < 0 ? -1 : rc;
}

void comma_duplex_wake(int32_t h) {
    if (h <= 0 || h > COMMA_DUPLEX_MAX) return;
    pthread_mutex_lock(&comma_duplex_mu);
    comma_duplex_t *d = comma_duplex_slots[h];
    if (d && d->wake_w >= 0) {
        char b = 1;
        ssize_t r = write(d->wake_w, &b, 1);
        (void)r;
    }
    pthread_mutex_unlock(&comma_duplex_mu);
}

void comma_duplex_close(int32_t h) {
    if (h <= 0 || h > COMMA_DUPLEX_MAX) return;
    pthread_mutex_lock(&comma_duplex_mu);
    comma_duplex_t *d = comma_duplex_slots[h];
    comma_duplex_slots[h] = NULL;
    if (d && d->wake_w >= 0) {
        close(d->wake_w);
        d->wake_w = -1;
    }
    pthread_mutex_unlock(&comma_duplex_mu);
    if (!d) return;
    if (d->wake_r >= 0) close(d->wake_r);
#if COMMA_DUPLEX_OPENSSL
    if (d->ssl) {
        SSL_shutdown(d->ssl);
        SSL_free(d->ssl);
    }
    if (d->ctx) SSL_CTX_free(d->ctx);
#endif
    if (d->fd >= 0) close(d->fd);
    free(d);
}

#endif

/* --- Send-safe integer handle tables wrapping std/tls (`pion_tls_*`) for macOS concurrent TLS & test TLS server --- */

#define COMMA_TLS_SLOT_MAX 256
static void *comma_tls_conn_slots[COMMA_TLS_SLOT_MAX + 1];
static void *comma_tls_list_slots[COMMA_TLS_SLOT_MAX + 1];
static int32_t comma_tls_conn_fds[COMMA_TLS_SLOT_MAX + 1]; /* each connection's socket (-1: not known) */
/* How long each one's read, and each piece of its write, may wait (0: as long as it takes). */
static int32_t comma_tls_conn_read_ms[COMMA_TLS_SLOT_MAX + 1];
static int32_t comma_tls_conn_write_ms[COMMA_TLS_SLOT_MAX + 1];
static int32_t comma_tls_conn_cut[COMMA_TLS_SLOT_MAX + 1]; /* a write of it ended part way: nothing more may follow */

#ifdef _WIN32
static INIT_ONCE comma_tls_slot_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION comma_tls_slot_cs;
static BOOL CALLBACK comma_tls_slot_init(PINIT_ONCE once, PVOID p, PVOID *c) {
    (void)once; (void)p; (void)c;
    InitializeCriticalSection(&comma_tls_slot_cs);
    return TRUE;
}
static void comma_tls_slot_lock(void) {
    InitOnceExecuteOnce(&comma_tls_slot_once, comma_tls_slot_init, NULL, NULL);
    EnterCriticalSection(&comma_tls_slot_cs);
}
static void comma_tls_slot_unlock(void) { LeaveCriticalSection(&comma_tls_slot_cs); }
#else
static pthread_mutex_t comma_tls_slot_mu = PTHREAD_MUTEX_INITIALIZER;
static void comma_tls_slot_lock(void) { pthread_mutex_lock(&comma_tls_slot_mu); }
static void comma_tls_slot_unlock(void) { pthread_mutex_unlock(&comma_tls_slot_mu); }
#endif

#define COMMA_TLS_SLOT_RESERVED ((void *)(uintptr_t)1)

static int32_t comma_tls_conn_reserve(void) {
    comma_tls_slot_lock();
    int32_t h = -1;
    for (int32_t i = 1; i <= COMMA_TLS_SLOT_MAX; i++) {
        if (!comma_tls_conn_slots[i]) {
            comma_tls_conn_slots[i] = COMMA_TLS_SLOT_RESERVED;
            h = i;
            break;
        }
    }
    comma_tls_slot_unlock();
    return h;
}

static void comma_tls_conn_commit(int32_t h, void *p, int32_t fd) {
    comma_tls_slot_lock();
    if (h > 0 && h <= COMMA_TLS_SLOT_MAX) {
        comma_tls_conn_slots[h] = p;
        comma_tls_conn_fds[h] = fd;
        comma_tls_conn_read_ms[h] = comma_tls_conn_write_ms[h] = comma_tls_conn_cut[h] = 0;
    }
    comma_tls_slot_unlock();
}

static void *comma_tls_conn_get(int32_t h) {
    if (h <= 0 || h > COMMA_TLS_SLOT_MAX) return NULL;
    comma_tls_slot_lock();
    void *p = comma_tls_conn_slots[h];
    comma_tls_slot_unlock();
    return (p == COMMA_TLS_SLOT_RESERVED) ? NULL : p;
}

#ifdef _WIN32
/* Ends the wait of the TLS connection over `fd`, if there is one, or the next it begins. Under the lock its slot is
 * emptied with before it is closed, so never one already closed. */
static void comma_tls_wake_fd(int32_t fd) {
    comma_tls_slot_lock();
    for (int32_t i = 1; i <= COMMA_TLS_SLOT_MAX; i++) {
        void *c = comma_tls_conn_slots[i];
        if (c && c != COMMA_TLS_SLOT_RESERVED && comma_tls_conn_fds[i] == fd) (void)pion_tls_wake(c);
    }
    comma_tls_slot_unlock();
}
#endif

int32_t comma_mactls_wrap(int32_t fd, const char *host, int32_t verify_cert, char *err_buf, int32_t err_cap) {
    /* Reserve the handle slot BEFORE handing `fd` to `pion_tls_wrap_fd` so slot exhaustion NEVER double-closes `fd`. */
    int32_t h = comma_tls_conn_reserve();
    if (h < 0) {
        comma_set_err(err_buf, err_cap, "too many tls connections");
        return -1;
    }
    void *c = pion_tls_wrap_fd(fd, host, verify_cert, err_buf, err_cap);
    if (!c) {
        comma_tls_conn_commit(h, NULL, -1);
        return -1;
    }
    comma_tls_conn_commit(h, c, fd);
    return h;
}

int32_t comma_mactls_read(int32_t h, uint8_t *buf, int32_t cap) {
    void *c = comma_tls_conn_get(h);
    if (!c || !buf || cap <= 0) return -1;
    return pion_tls_read(c, buf, cap);
}

int32_t comma_mactls_write(int32_t h, const uint8_t *buf, int32_t len, char *err_buf, int32_t err_cap) {
    if (h <= 0 || h > COMMA_TLS_SLOT_MAX || len < 0 || (!buf && len > 0)) return -1;
    comma_tls_slot_lock();
    void *c = comma_tls_conn_slots[h];
    int32_t ms = comma_tls_conn_write_ms[h], cut = comma_tls_conn_cut[h];
    comma_tls_slot_unlock();
    if (!c || c == COMMA_TLS_SLOT_RESERVED) return -1;
    if (cut) {
        comma_set_err(err_buf, err_cap, "TLS write: an earlier one ended part way");
        return -1;
    }
    /* Held to a time, a record's worth at a time: a long message over a slow line is not late while it still goes. (One
     * thread writes a connection: two at once would have their pieces mixed.) */
    int32_t most = ms > 0 ? 16384 : len, off = 0;
    while (off < len) {
        int32_t n = len - off < most ? len - off : most;
        if (pion_tls_write(c, buf + off, n, err_buf, err_cap) != n) {
            comma_tls_slot_lock();
            if (comma_tls_conn_slots[h] == c) comma_tls_conn_cut[h] = 1;
            comma_tls_slot_unlock();
            return -1;
        }
        off += n;
    }
    return len;
}

/* How long a read (`write` 0) or each piece of a write (1) of `h` may wait, the other's as it was: past the handshake the
 * TLS stack waits by its own clock, not by the socket's SO_RCVTIMEO and SO_SNDTIMEO. */
int32_t comma_mactls_set_timeout(int32_t h, int32_t write, int32_t timeout_ms) {
    if (h <= 0 || h > COMMA_TLS_SLOT_MAX) return -1;
    int32_t rc = -1;
    comma_tls_slot_lock();
    void *c = comma_tls_conn_slots[h];
    if (c && c != COMMA_TLS_SLOT_RESERVED) {
        (write ? comma_tls_conn_write_ms : comma_tls_conn_read_ms)[h] = timeout_ms > 0 ? timeout_ms : 0;
        rc = pion_tls_set_timeout(c, comma_tls_conn_read_ms[h], comma_tls_conn_write_ms[h]);
    }
    comma_tls_slot_unlock();
    return rc;
}

int32_t comma_mactls_protocol(int32_t h, char *buf, int32_t cap) {
    void *c = comma_tls_conn_get(h);
    if (!c || !buf || cap <= 0) return -1;
    return pion_tls_protocol(c, buf, cap);
}

void comma_mactls_close(int32_t h) {
    if (h <= 0 || h > COMMA_TLS_SLOT_MAX) return;
    comma_tls_slot_lock();
    void *c = comma_tls_conn_slots[h];
    if (c == COMMA_TLS_SLOT_RESERVED) c = NULL;
    else comma_tls_conn_slots[h] = NULL;
    comma_tls_slot_unlock();
    if (c) pion_tls_close(c);
}

int32_t comma_test_tls_listen(const char *host, int32_t port, const char *cert, const char *key, int32_t *out_port, char *err_buf, int32_t err_cap) {
    int32_t fd = -1;
    void *lh = pion_tls_listen(host, port, cert, key, &fd, out_port, err_buf, err_cap);
    if (!lh) return -1;
    comma_tls_slot_lock();
    int32_t h = -1;
    for (int32_t i = 1; i <= COMMA_TLS_SLOT_MAX; i++) {
        if (!comma_tls_list_slots[i]) {
            comma_tls_list_slots[i] = lh;
            h = i;
            break;
        }
    }
    comma_tls_slot_unlock();
    if (h < 0) pion_tls_listener_close(lh);
    return h;
}

int32_t comma_test_tls_accept(int32_t lh_id, char *err_buf, int32_t err_cap) {
    if (lh_id <= 0 || lh_id > COMMA_TLS_SLOT_MAX) return -1;
    comma_tls_slot_lock();
    void *lh = comma_tls_list_slots[lh_id];
    comma_tls_slot_unlock();
    if (!lh) return -1;
    int32_t h = comma_tls_conn_reserve();
    if (h < 0) {
        comma_set_err(err_buf, err_cap, "too many tls connections");
        return -1;
    }
    int32_t fd = -1;
    char sni[256];
    sni[0] = '\0';
    void *c = pion_tls_accept(lh, &fd, sni, (int32_t)sizeof sni, err_buf, err_cap);
    if (!c) {
        comma_tls_conn_commit(h, NULL, -1);
        return -1;
    }
    comma_tls_conn_commit(h, c, -1);
    return h;
}

void comma_test_tls_listener_close(int32_t lh_id) {
    if (lh_id <= 0 || lh_id > COMMA_TLS_SLOT_MAX) return;
    comma_tls_slot_lock();
    void *lh = comma_tls_list_slots[lh_id];
    comma_tls_list_slots[lh_id] = NULL;
    comma_tls_slot_unlock();
    if (lh) pion_tls_listener_close(lh);
}

/* --- TLS inside TLS (an HTTPS proxy's CONNECT tunnel): a loopback TCP pair and the pump between it and the proxy --- */

#ifdef _WIN32
typedef SOCKET comma_lp_sock;
typedef int comma_lp_len;
#define COMMA_LP_BAD INVALID_SOCKET
#define comma_lp_close closesocket
#define COMMA_LP_NOSIG 0
#else
typedef int comma_lp_sock;
typedef socklen_t comma_lp_len;
#define COMMA_LP_BAD (-1)
#define comma_lp_close close
#ifdef MSG_NOSIGNAL
#define COMMA_LP_NOSIG MSG_NOSIGNAL
#else
#define COMMA_LP_NOSIG 0
#endif
#endif

/* Two connected TCP sockets on 127.0.0.1, out[0] the one that connected and out[1] the one accepted: the listener
 * (port 0) takes only the connection from out[0]'s own port (another process's is closed) and is closed at once.
 * 0, or -1 with nothing left open. */
int32_t comma_sock_loop_pair(int32_t *out) {
#ifdef _WIN32
    if (!InitOnceExecuteOnce(&comma_wsa_once, comma_wsa_start, NULL, NULL)) return -1;
#endif
    struct sockaddr_in la, ca, pa;
    memset(&la, 0, sizeof la);
    la.sin_family = AF_INET;
    la.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    comma_lp_len n = sizeof la;
    comma_lp_sock l = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP), c = COMMA_LP_BAD, a = COMMA_LP_BAD;
    if (l == COMMA_LP_BAD) return -1;
    if (bind(l, (struct sockaddr *)&la, sizeof la) != 0 || listen(l, 4) != 0 || getsockname(l, (struct sockaddr *)&la, &n) != 0) goto fail;
    c = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    n = sizeof ca;
    if (c == COMMA_LP_BAD || connect(c, (struct sockaddr *)&la, sizeof la) != 0 || getsockname(c, (struct sockaddr *)&ca, &n) != 0) goto fail;
    for (int i = 0; i < 8 && a == COMMA_LP_BAD; i++) {
        n = sizeof pa;
        comma_lp_sock x = accept(l, (struct sockaddr *)&pa, &n);
        if (x == COMMA_LP_BAD) goto fail;
        if (pa.sin_family == AF_INET && pa.sin_addr.s_addr == ca.sin_addr.s_addr && pa.sin_port == ca.sin_port) a = x;
        else comma_lp_close(x);
    }
    if (a == COMMA_LP_BAD) goto fail;
    comma_lp_close(l);
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    setsockopt(a, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
#ifdef _WIN32
    comma_set_nodelay(c);
    comma_set_nodelay(a);
#else
    comma_set_nodelay_fd(c);
    comma_set_nodelay_fd(a);
#endif
    out[0] = (int32_t)c;
    out[1] = (int32_t)a;
    return 0;
fail:
    if (c != COMMA_LP_BAD) comma_lp_close(c);
    comma_lp_close(l);
    return -1;
}

/* For tests: a port on 127.0.0.1 whose connects do not end soon, its sockets put into `out` (`cap` of them; -1 past the
 * last) for comma_test_sock_stall_close; the port, or -1. Elsewhere its listener's queue is full, so a connect waits as
 * for a host that drops what it is sent; Windows refuses then, so there nothing listens, which it takes about 2 s to
 * say. */
int32_t comma_test_sock_stall_open(int32_t *out, int32_t cap) {
    for (int32_t i = 0; i < cap; i++) out[i] = -1;
    if (cap < 1) return -1;
#ifdef _WIN32
    if (!InitOnceExecuteOnce(&comma_wsa_once, comma_wsa_start, NULL, NULL)) return -1;
#endif
    struct sockaddr_in la;
    memset(&la, 0, sizeof la);
    la.sin_family = AF_INET;
    la.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    comma_lp_len n = sizeof la;
    comma_lp_sock l = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (l == COMMA_LP_BAD) return -1;
    if (bind(l, (struct sockaddr *)&la, sizeof la) != 0 || getsockname(l, (struct sockaddr *)&la, &n) != 0) {
        comma_lp_close(l);
        return -1;
    }
    out[0] = (int32_t)l;
#ifndef _WIN32
    if (listen(l, 1) != 0) return -1;
    for (int32_t i = 1; i < cap; i++) {
        int c = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (c < 0) return -1;
        out[i] = c;
        comma_set_nonblock_fd(c, 1);
        if (connect(c, (struct sockaddr *)&la, sizeof la) == 0) continue;
        if (errno != EINPROGRESS) return -1;
        if (comma_wait_fd(c, POLLOUT, 0, comma_now_ms() + 300) == 0) return (int32_t)ntohs(la.sin_port);
    }
    return -1;
#else
    return (int32_t)ntohs(la.sin_port);
#endif
}

void comma_test_sock_stall_close(int32_t *socks, int32_t cap) {
    for (int32_t i = 0; i < cap; i++) {
        if (socks[i] >= 0) comma_lp_close((comma_lp_sock)socks[i]);
        socks[i] = -1;
    }
}

#ifdef _WIN32
static int comma_lp_blocked(void) { return WSAGetLastError() == WSAEWOULDBLOCK; }
static void comma_lp_nonblock(int32_t fd) { comma_set_nonblock((SOCKET)fd, 1); }
/* (`fd` readable or writable, or `ms` gone) */
static void comma_lp_wait(int32_t fd, int32_t ms, int eof) {
    fd_set r, w;
    FD_ZERO(&r);
    FD_ZERO(&w);
    FD_SET((SOCKET)fd, &r);
    FD_SET((SOCKET)fd, &w);
    struct timeval tv = {0, ms * 1000};
    select(0, eof ? NULL : &r, &w, NULL, &tv);
}
#else
static int comma_lp_blocked(void) { return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR; }
static void comma_lp_nonblock(int32_t fd) { comma_set_nonblock_fd(fd, 1); }
static void comma_lp_wait(int32_t fd, int32_t ms, int eof) {
    struct pollfd p = {fd, eof ? POLLOUT : POLLIN | POLLOUT, 0};
    (void)poll(&p, 1, ms);
}
#endif

#ifdef __APPLE__
/* What the TLS connection `c` gives, read ahead on a thread of its own. Over a socket std/tls has one thread carry
 * both ways between it and Network.framework, and that thread waits until what came in is taken: with nobody reading
 * `c` while its peer sends much, what is written to `c` stops too, until the write's timeout. So `c` is always read
 * while a pump runs, up to COMMA_AHEAD_MAX held (past it, as without this). Not needed once the pinned Pion has
 * 3c90845b, "keep a wrapped macOS socket moving both ways". */
#define COMMA_AHEAD_MAX (16 * 1024 * 1024)
typedef struct {
    void *c;
    pthread_t th;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    uint8_t *buf;
    size_t off, len, cap;
    int32_t end; /* (the read that ended it: 0 or less; 1 while it goes on) */
    int stop;
} comma_ahead_t;

/* (room for `n` more after what is held; called with `mu`) */
static int comma_ahead_room(comma_ahead_t *a, size_t n) {
    if (a->cap - a->len >= n) return 1;
    size_t held = a->len - a->off;
    if (a->off >= held && a->cap - held >= n) {
        memcpy(a->buf, a->buf + a->off, held);
    } else {
        size_t cap = a->cap ? a->cap * 2 : 65536;
        while (cap - held < n) cap *= 2;
        uint8_t *b = (uint8_t *)malloc(cap);
        if (!b) return 0;
        if (held) memcpy(b, a->buf + a->off, held);
        free(a->buf);
        a->buf = b;
        a->cap = cap;
    }
    a->off = 0;
    a->len = held;
    return 1;
}

static void *comma_ahead_main(void *arg) {
    comma_ahead_t *a = (comma_ahead_t *)arg;
    uint8_t got[16384];
    char err[128];
    pthread_mutex_lock(&a->mu);
    while (!a->stop && a->end > 0) {
        if (a->len - a->off >= COMMA_AHEAD_MAX) {
            pthread_cond_wait(&a->cv, &a->mu);
            continue;
        }
        pthread_mutex_unlock(&a->mu);
        int32_t n = pion_tls_read_ex(a->c, got, (int32_t)sizeof got, -1, err, (int32_t)sizeof err);
        pthread_mutex_lock(&a->mu);
        if (n > 0 && comma_ahead_room(a, (size_t)n)) {
            memcpy(a->buf + a->len, got, (size_t)n);
            a->len += (size_t)n;
        } else if (n != -3) {
            a->end = n > 0 ? -1 : n;
        }
        pthread_cond_broadcast(&a->cv);
    }
    pthread_mutex_unlock(&a->mu);
    return NULL;
}

static comma_ahead_t *comma_ahead_open(void *c) {
    comma_ahead_t *a = (comma_ahead_t *)calloc(1, sizeof *a);
    if (!a) return NULL;
    a->c = c;
    a->end = 1;
    pthread_mutex_init(&a->mu, NULL);
    pthread_cond_init(&a->cv, NULL);
    if (pthread_create(&a->th, NULL, comma_ahead_main, a) == 0) return a;
    pthread_cond_destroy(&a->cv);
    pthread_mutex_destroy(&a->mu);
    free(a);
    return NULL;
}

/* (as `pion_tls_read_ex`: its end only after all that was held) */
static int32_t comma_ahead_take(comma_ahead_t *a, uint8_t *buf, int32_t cap, int32_t ms) {
    struct timespec ts = {ms / 1000, (long)(ms % 1000) * 1000000L};
    pthread_mutex_lock(&a->mu);
    if (a->off == a->len && a->end > 0) (void)pthread_cond_timedwait_relative_np(&a->cv, &a->mu, &ts);
    size_t n = a->len - a->off;
    int32_t r = a->end > 0 ? -2 : a->end;
    if (n > 0) {
        if (n > (size_t)cap) n = (size_t)cap;
        memcpy(buf, a->buf + a->off, n);
        a->off += n;
        r = (int32_t)n;
        pthread_cond_broadcast(&a->cv);
    }
    pthread_mutex_unlock(&a->mu);
    return r;
}

static void comma_ahead_close(comma_ahead_t *a) {
    pthread_mutex_lock(&a->mu);
    a->stop = 1;
    int going = a->end > 0;
    pthread_cond_broadcast(&a->cv);
    pthread_mutex_unlock(&a->mu);
    if (going) (void)pion_tls_wake(a->c);
    pthread_join(a->th, NULL);
    pthread_cond_destroy(&a->cv);
    pthread_mutex_destroy(&a->mu);
    free(a->buf);
    free(a);
}
#endif

/* Carries bytes both ways, on the calling thread, between the TLS connection `h` (std/tls's) and the socket `fd`
 * (made non-blocking), until either ends or fails; then shuts `fd` down, so its peer reads the end. `fd` never holds
 * it up: what `h` gave waits in `to_far` (and `h` is not read meanwhile, but on Apple's: `comma_ahead_t`) while
 * `fd`'s bytes keep going to `h`, so both ways move whatever one side's reader does. A write to `fd` with no progress
 * for 10 s, or to `h` (timed out by std/tls, or cut by the caller's interrupt shutting `h`'s socket down), ends it.
 * Both stay the caller's to close. */
int32_t comma_tls_pump(int32_t h, int32_t fd) {
    void *c = comma_tls_conn_get(h);
    uint8_t to_far[16384], buf[16384];
    char err[128];
    int32_t off = 0, len = 0, eof = 0;
    uint64_t due = 0;
#ifdef __APPLE__
    comma_ahead_t *ahead = NULL;
#endif
    if (!c) goto done;
    comma_lp_nonblock(fd);
#ifdef __APPLE__
    ahead = comma_ahead_open(c);
    if (!ahead) goto done;
#endif
    for (;;) {
        int moved = 0;
        if (off < len) {
            int r = send((comma_lp_sock)fd, (const char *)to_far + off, (int)(len - off), COMMA_LP_NOSIG);
            if (r > 0) {
                off += r;
                moved = 1;
                due = comma_now_ms() + 10000;
            } else if (!comma_lp_blocked() || comma_now_ms() >= due) {
                goto done;
            }
        }
        /* (what the near end wrote, a bounded share a turn) */
        for (int i = 0; !eof && i < 16; i++) {
            int r = recv((comma_lp_sock)fd, (char *)buf, (int)sizeof buf, 0);
            if (r < 0 && comma_lp_blocked()) break;
            /* A half-close ends input. Flush the pending record under the same write deadline. */
            if (r == 0) { eof = 1; break; }
            if (r < 0 || pion_tls_write_ex(c, buf, r, 10000, err, (int32_t)sizeof err) != r) goto done;
            moved = 1;
        }
        if (off >= len) {
            if (eof) goto done;
            /* (a 10 ms deadline, so std/tls's buffered records come first and the near end is not kept waiting) */
#ifdef __APPLE__
            int32_t n = comma_ahead_take(ahead, to_far, (int32_t)sizeof to_far, 10);
#else
            int32_t n = pion_tls_read_ex(c, to_far, (int32_t)sizeof to_far, 10, err, (int32_t)sizeof err);
#endif
            if (n > 0) {
                off = 0;
                len = n;
                due = comma_now_ms() + 10000;
            } else if (n != -2) {
                goto done;
            }
        } else if (!moved) {
            comma_lp_wait(fd, 10, eof);
        }
    }
done:
#ifdef __APPLE__
    if (ahead) comma_ahead_close(ahead);
#endif
    comma_sock_shutdown(fd);
    return 0;
}

/* A read of the TLS connection `h` within `timeout_ms`: > 0 bytes, 0 the end, -2 nothing in time, -1 an error. */
int32_t comma_mactls_read_timeout(int32_t h, uint8_t *buf, int32_t cap, int32_t timeout_ms) {
    void *c = comma_tls_conn_get(h);
    char err[128];
    if (!c || !buf || cap <= 0) return -1;
    int32_t n = pion_tls_read_ex(c, buf, cap, timeout_ms, err, (int32_t)sizeof err);
    return n == -3 ? -2 : n;
}

/* --- Cross-platform local IPC (POSIX Unix Domain Socket / Windows Named Pipe) for LocalStationAdmin --- */

#define COMMA_LOCAL_IPC_MAX 64

static uint64_t comma_local_ipc_next_gen = 1;

static int64_t comma_local_ipc_pack_listener(int32_t slot, uint64_t gen) {
    return (int64_t)((gen << 8) | (uint64_t)(uint32_t)slot);
}

static int comma_local_ipc_unpack_listener(int64_t tok, int32_t *out_slot, uint64_t *out_gen) {
    if (tok <= 0) return 0;
    int32_t slot = (int32_t)((uint64_t)tok & 0xFFu);
    uint64_t gen = (uint64_t)tok >> 8;
    if (slot <= 0 || slot > COMMA_LOCAL_IPC_MAX || gen == 0) return 0;
    *out_slot = slot;
    *out_gen = gen;
    return 1;
}

#ifdef _WIN32
#ifndef PIPE_REJECT_REMOTE_CLIENTS
#define PIPE_REJECT_REMOTE_CLIENTS 0x00000008
#endif
#ifndef FILE_FLAG_FIRST_PIPE_INSTANCE
#define FILE_FLAG_FIRST_PIPE_INSTANCE 0x00080000
#endif

typedef struct {
    HANDLE handle;
    int is_server;
} comma_local_ipc_conn_t;

typedef struct {
    wchar_t *waddr;
    int private_ipc;
    wchar_t *sddl;
    HANDLE prebound_pipe;
    HANDLE stop_ev;
    volatile LONG stopped;
    uint64_t gen;
    LONG refs;
    CRITICAL_SECTION wait_cs;
    CONDITION_VARIABLE wait_cv;
    int32_t wait_seq;
} comma_local_ipc_listener_t;

static comma_local_ipc_conn_t *comma_local_ipc_conns[COMMA_LOCAL_IPC_MAX + 1];
static comma_local_ipc_listener_t *comma_local_ipc_listeners[COMMA_LOCAL_IPC_MAX + 1];

static void comma_local_ipc_listener_release(comma_local_ipc_listener_t *l) {
    if (!l) return;
    if (InterlockedDecrement(&l->refs) == 0) {
        if (l->prebound_pipe != INVALID_HANDLE_VALUE) CloseHandle(l->prebound_pipe);
        if (l->stop_ev) CloseHandle(l->stop_ev);
        DeleteCriticalSection(&l->wait_cs);
        free(l->sddl);
        free(l->waddr);
        free(l);
    }
}

/* Protected DACL granting Generic All only to the current process's user SID (no inherited ACEs,
 * no Everyone or Anonymous access), matching Station's Windows launcher/runner Security::this_user. */
static wchar_t *comma_ipc_current_user_sddl(void) {
    HANDLE token = NULL;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return NULL;
    DWORD size = 0;
    GetTokenInformation(token, TokenUser, NULL, 0, &size);
    if (size == 0 || GetLastError() != ERROR_INSUFFICIENT_BUFFER) {
        CloseHandle(token);
        return NULL;
    }
    TOKEN_USER *user = (TOKEN_USER *)malloc(size);
    if (!user) {
        CloseHandle(token);
        return NULL;
    }
    if (!GetTokenInformation(token, TokenUser, user, size, &size)) {
        free(user);
        CloseHandle(token);
        return NULL;
    }
    CloseHandle(token);
    LPWSTR sid_str = NULL;
    if (!ConvertSidToStringSidW(user->User.Sid, &sid_str) || !sid_str) {
        free(user);
        return NULL;
    }
    free(user);
    const wchar_t *prefix = L"D:P(A;;GA;;;";
    const wchar_t *suffix = L")";
    size_t plen = wcslen(prefix);
    size_t slen = wcslen(sid_str);
    size_t ulen = wcslen(suffix);
    wchar_t *sddl = (wchar_t *)malloc((plen + slen + ulen + 1) * sizeof(wchar_t));
    if (sddl) {
        memcpy(sddl, prefix, plen * sizeof(wchar_t));
        memcpy(sddl + plen, sid_str, slen * sizeof(wchar_t));
        memcpy(sddl + plen + slen, suffix, (ulen + 1) * sizeof(wchar_t));
    }
    LocalFree(sid_str);
    return sddl;
}

static HANDLE comma_ipc_pipe_create_with_sddl(const wchar_t *waddr, const wchar_t *sddl, int first) {
    if (!waddr || !sddl) return INVALID_HANDLE_VALUE;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, SDDL_REVISION_1, &sd, NULL) || !sd) {
        return INVALID_HANDLE_VALUE;
    }
    SECURITY_ATTRIBUTES sa;
    memset(&sa, 0, sizeof sa);
    sa.nLength = (DWORD)sizeof(sa);
    sa.lpSecurityDescriptor = sd;
    sa.bInheritHandle = FALSE;
    DWORD open_mode = PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | (first ? FILE_FLAG_FIRST_PIPE_INSTANCE : 0);
    DWORD pipe_mode = PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS;
    HANDLE pipe = CreateNamedPipeW(
        waddr,
        open_mode,
        pipe_mode,
        PIPE_UNLIMITED_INSTANCES,
        65536,
        65536,
        0,
        &sa);
    LocalFree(sd);
    return pipe;
}

static wchar_t *comma_ipc_wide(const char *s) {
    if (!s || !*s) return NULL;
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    if (n <= 0) return NULL;
    wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n) != n) {
        free(w);
        return NULL;
    }
    return w;
}

static int32_t comma_local_ipc_alloc_conn(HANDLE pipe, int is_server) {
    comma_local_ipc_conn_t *c = (comma_local_ipc_conn_t *)calloc(1, sizeof *c);
    if (!c) return -1;
    c->handle = pipe;
    c->is_server = is_server;
    comma_tls_slot_lock();
    int32_t h = -1;
    for (int32_t i = 1; i <= COMMA_LOCAL_IPC_MAX; i++) {
        if (!comma_local_ipc_conns[i]) {
            comma_local_ipc_conns[i] = c;
            h = i;
            break;
        }
    }
    comma_tls_slot_unlock();
    if (h < 0) free(c);
    return h;
}

int32_t comma_local_ipc_connect(const char *addr, int32_t timeout_ms) {
    wchar_t *waddr = comma_ipc_wide(addr);
    if (!waddr) return -1;
    uint64_t deadline = GetTickCount64() + (uint64_t)(timeout_ms > 0 ? timeout_ms : 3000);
    HANDLE pipe = INVALID_HANDLE_VALUE;
    int timed_out = 0;
    for (;;) {
        pipe = CreateFileW(
            waddr, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
        if (pipe != INVALID_HANDLE_VALUE) break;
        DWORD err = GetLastError();
        if (err != ERROR_PIPE_BUSY) break;
        uint64_t now = GetTickCount64();
        if (now >= deadline) {
            timed_out = 1;
            break;
        }
        DWORD rem = (DWORD)(deadline - now);
        if (!WaitNamedPipeW(waddr, rem)) {
            if (GetTickCount64() >= deadline) timed_out = 1;
            break;
        }
    }
    free(waddr);
    if (pipe == INVALID_HANDLE_VALUE) return timed_out ? -2 : -1;
    int32_t h = comma_local_ipc_alloc_conn(pipe, 0);
    if (h < 0) {
        CloseHandle(pipe);
        return -1;
    }
    return h;
}

int32_t comma_local_ipc_write(int32_t h, const uint8_t *buf, int32_t len, int32_t timeout_ms) {
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX || !buf || len < 0) return -1;
    if (len == 0) return 0;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    HANDLE pipe = c ? c->handle : INVALID_HANDLE_VALUE;
    comma_tls_slot_unlock();
    if (pipe == INVALID_HANDLE_VALUE) return -1;
    HANDLE ev = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ev) return -1;
    uint64_t deadline = GetTickCount64() + (uint64_t)(timeout_ms > 0 ? timeout_ms : 3000);
    int32_t off = 0;
    int32_t rc = len;
    while (off < len) {
        ResetEvent(ev);
        OVERLAPPED ov;
        memset(&ov, 0, sizeof ov);
        ov.hEvent = ev;
        DWORD written = 0;
        BOOL ok = WriteFile(pipe, buf + off, (DWORD)(len - off), &written, &ov);
        if (!ok) {
            DWORD err = GetLastError();
            if (err != ERROR_IO_PENDING) {
                rc = -1;
                break;
            }
            uint64_t now = GetTickCount64();
            DWORD rem = (now < deadline) ? (DWORD)(deadline - now) : 0;
            DWORD w = WaitForSingleObject(ev, rem);
            if (w == WAIT_TIMEOUT) {
                CancelIoEx(pipe, &ov);
                if (GetOverlappedResult(pipe, &ov, &written, TRUE) && written > 0 && off + (int32_t)written == len) {
                    off += (int32_t)written;
                    continue;
                }
                rc = -2;
                break;
            }
            if (w != WAIT_OBJECT_0) {
                CancelIoEx(pipe, &ov);
                GetOverlappedResult(pipe, &ov, &written, TRUE);
                rc = -1;
                break;
            }
            if (!GetOverlappedResult(pipe, &ov, &written, FALSE)) {
                rc = -1;
                break;
            }
        }
        if (written == 0) {
            rc = -1;
            break;
        }
        off += (int32_t)written;
    }
    CloseHandle(ev);
    return rc;
}

int32_t comma_local_ipc_read(int32_t h, uint8_t *buf, int32_t cap, int32_t timeout_ms) {
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX || !buf || cap <= 0) return -1;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    HANDLE pipe = c ? c->handle : INVALID_HANDLE_VALUE;
    comma_tls_slot_unlock();
    if (pipe == INVALID_HANDLE_VALUE) return -1;
    HANDLE ev = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ev) return -1;
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    ov.hEvent = ev;
    DWORD got = 0;
    BOOL ok = ReadFile(pipe, buf, (DWORD)cap, &got, &ov);
    int32_t rc = -1;
    if (ok) {
        rc = (int32_t)got;
    } else {
        DWORD err = GetLastError();
        if (err == ERROR_BROKEN_PIPE || err == ERROR_PIPE_NOT_CONNECTED) {
            rc = 0;
        } else if (err == ERROR_IO_PENDING) {
            DWORD wait_ms = timeout_ms > 0 ? (DWORD)timeout_ms : 3000;
            DWORD w = WaitForSingleObject(ev, wait_ms);
            if (w == WAIT_TIMEOUT) {
                CancelIoEx(pipe, &ov);
                if (GetOverlappedResult(pipe, &ov, &got, TRUE)) {
                    rc = (int32_t)got;
                } else {
                    DWORD e2 = GetLastError();
                    rc = (e2 == ERROR_BROKEN_PIPE || e2 == ERROR_PIPE_NOT_CONNECTED) ? 0 : -2;
                }
            } else if (w == WAIT_OBJECT_0) {
                if (GetOverlappedResult(pipe, &ov, &got, FALSE)) {
                    rc = (int32_t)got;
                } else {
                    DWORD e2 = GetLastError();
                    rc = (e2 == ERROR_BROKEN_PIPE || e2 == ERROR_PIPE_NOT_CONNECTED) ? 0 : -1;
                }
            } else {
                CancelIoEx(pipe, &ov);
                GetOverlappedResult(pipe, &ov, &got, TRUE);
                rc = -1;
            }
        }
    }
    CloseHandle(ev);
    return rc;
}

typedef struct {
    CRITICAL_SECTION cs;
    HANDLE pipe;
    int done;
    int ticks;
    volatile LONG timed_out;
} comma_ipc_flush_guard_t;

static VOID CALLBACK comma_ipc_flush_timeout_cb(
    PTP_CALLBACK_INSTANCE inst,
    PVOID ctx,
    PTP_TIMER timer) {
    (void)inst;
    (void)timer;
    comma_ipc_flush_guard_t *g = (comma_ipc_flush_guard_t *)ctx;
    EnterCriticalSection(&g->cs);
    if (!g->done) {
        InterlockedExchange(&g->timed_out, 1);
        g->ticks++;
        CancelIoEx(g->pipe, NULL);
        if (g->ticks >= 2) {
            DisconnectNamedPipe(g->pipe);
        }
    }
    LeaveCriticalSection(&g->cs);
}

/* Flush a server named pipe with a wait budget of `timeout_ms` before triggering cancellation / disconnect,
 * preventing a stalled non-reading peer from blocking shutdown forever. Periodic re-cancellation closes any
 * preemption window before FlushFileBuffers. */
static void comma_local_ipc_flush_bounded(HANDLE pipe, int32_t timeout_ms) {
    if (pipe == INVALID_HANDLE_VALUE || timeout_ms <= 0) return;
    comma_ipc_flush_guard_t g;
    memset(&g, 0, sizeof g);
    InitializeCriticalSection(&g.cs);
    g.pipe = pipe;
    PTP_TIMER timer = CreateThreadpoolTimer(comma_ipc_flush_timeout_cb, &g, NULL);
    if (timer) {
        ULONGLONG urel = (ULONGLONG)(-(LONGLONG)timeout_ms * 10000LL);
        FILETIME due;
        due.dwLowDateTime = (DWORD)(urel & 0xFFFFFFFFULL);
        due.dwHighDateTime = (DWORD)(urel >> 32);
        SetThreadpoolTimer(timer, &due, 10, 0);
        if (!InterlockedCompareExchange(&g.timed_out, 0, 0)) {
            FlushFileBuffers(pipe);
        }
        EnterCriticalSection(&g.cs);
        g.done = 1;
        LeaveCriticalSection(&g.cs);
        SetThreadpoolTimer(timer, NULL, 0, 0);
        WaitForThreadpoolTimerCallbacks(timer, TRUE);
        CloseThreadpoolTimer(timer);
    }
    DeleteCriticalSection(&g.cs);
}

void comma_local_ipc_close(int32_t h) {
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX) return;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    comma_local_ipc_conns[h] = NULL;
    comma_tls_slot_unlock();
    if (!c) return;
    if (c->handle != INVALID_HANDLE_VALUE) {
        if (c->is_server) {
            FlushFileBuffers(c->handle);
            DisconnectNamedPipe(c->handle);
        }
        CloseHandle(c->handle);
    }
    free(c);
}

void comma_local_ipc_close_bounded(int32_t h, int32_t timeout_ms) {
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX) return;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    comma_local_ipc_conns[h] = NULL;
    comma_tls_slot_unlock();
    if (!c) return;
    if (c->handle != INVALID_HANDLE_VALUE) {
        if (c->is_server) {
            if (timeout_ms > 0) {
                comma_local_ipc_flush_bounded(c->handle, timeout_ms);
            }
            DisconnectNamedPipe(c->handle);
        }
        CloseHandle(c->handle);
    }
    free(c);
}

int64_t comma_local_ipc_listen(const char *addr) {
    wchar_t *waddr = comma_ipc_wide(addr);
    if (!waddr) return -1;
    HANDLE stop_ev = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!stop_ev) {
        free(waddr);
        return -1;
    }
    comma_local_ipc_listener_t *l = (comma_local_ipc_listener_t *)calloc(1, sizeof *l);
    if (!l) {
        CloseHandle(stop_ev);
        free(waddr);
        return -1;
    }
    l->waddr = waddr;
    l->private_ipc = 0;
    l->sddl = NULL;
    l->prebound_pipe = INVALID_HANDLE_VALUE;
    l->stop_ev = stop_ev;
    l->stopped = 0;
    l->refs = 1;
    InitializeCriticalSection(&l->wait_cs);
    InitializeConditionVariable(&l->wait_cv);
    l->wait_seq = 0;
    comma_tls_slot_lock();
    int64_t tok = -1;
    for (int32_t i = 1; i <= COMMA_LOCAL_IPC_MAX; i++) {
        if (!comma_local_ipc_listeners[i]) {
            l->gen = comma_local_ipc_next_gen++;
            comma_local_ipc_listeners[i] = l;
            tok = comma_local_ipc_pack_listener(i, l->gen);
            break;
        }
    }
    comma_tls_slot_unlock();
    if (tok < 0) {
        comma_local_ipc_listener_release(l);
    }
    return tok;
}

int64_t comma_local_ipc_listen_private(const char *addr) {
    wchar_t *waddr = comma_ipc_wide(addr);
    if (!waddr) return -1;
    wchar_t *sddl = comma_ipc_current_user_sddl();
    if (!sddl) {
        free(waddr);
        return -1;
    }
    HANDLE stop_ev = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!stop_ev) {
        free(sddl);
        free(waddr);
        return -1;
    }
    /* Create the first pipe instance immediately with FILE_FLAG_FIRST_PIPE_INSTANCE,
     * current-user SID DACL, and PIPE_REJECT_REMOTE_CLIENTS so pipe squatting fails closed. */
    HANDLE first_pipe = comma_ipc_pipe_create_with_sddl(waddr, sddl, 1);
    if (first_pipe == INVALID_HANDLE_VALUE) {
        CloseHandle(stop_ev);
        free(sddl);
        free(waddr);
        return -1;
    }
    comma_local_ipc_listener_t *l = (comma_local_ipc_listener_t *)calloc(1, sizeof *l);
    if (!l) {
        CloseHandle(first_pipe);
        CloseHandle(stop_ev);
        free(sddl);
        free(waddr);
        return -1;
    }
    l->waddr = waddr;
    l->private_ipc = 1;
    l->sddl = sddl;
    l->prebound_pipe = first_pipe;
    l->stop_ev = stop_ev;
    l->stopped = 0;
    l->refs = 1;
    InitializeCriticalSection(&l->wait_cs);
    InitializeConditionVariable(&l->wait_cv);
    l->wait_seq = 0;
    comma_tls_slot_lock();
    int64_t tok = -1;
    for (int32_t i = 1; i <= COMMA_LOCAL_IPC_MAX; i++) {
        if (!comma_local_ipc_listeners[i]) {
            l->gen = comma_local_ipc_next_gen++;
            comma_local_ipc_listeners[i] = l;
            tok = comma_local_ipc_pack_listener(i, l->gen);
            break;
        }
    }
    comma_tls_slot_unlock();
    if (tok < 0) {
        comma_local_ipc_listener_release(l);
    }
    return tok;
}

/* The listener's next pipe, there to be connected to from now on; INVALID_HANDLE_VALUE where it cannot be made.
 * Validates the generational handle `(gen << 8) | slot` and returns a retained listener reference in `*out_l`. */
static HANDLE comma_local_ipc_pipe_new(int64_t lh, int32_t *out_slot, uint64_t *out_gen, comma_local_ipc_listener_t **out_l) {
    if (out_slot) *out_slot = 0;
    if (out_gen) *out_gen = 0;
    if (out_l) *out_l = NULL;
    int32_t slot = 0;
    uint64_t gen = 0;
    if (!comma_local_ipc_unpack_listener(lh, &slot, &gen)) return INVALID_HANDLE_VALUE;
    comma_tls_slot_lock();
    comma_local_ipc_listener_t *l = comma_local_ipc_listeners[slot];
    if (!l || l->gen != gen || l->stopped) {
        comma_tls_slot_unlock();
        return INVALID_HANDLE_VALUE;
    }
    InterlockedIncrement(&l->refs);
    if (out_l) *out_l = l;
    if (out_slot) *out_slot = slot;
    if (out_gen) *out_gen = gen;
    if (l->private_ipc && l->prebound_pipe != INVALID_HANDLE_VALUE) {
        HANDLE prebound = l->prebound_pipe;
        l->prebound_pipe = INVALID_HANDLE_VALUE;
        comma_tls_slot_unlock();
        return prebound;
    }
    int is_private = l->private_ipc ? 1 : 0;
    wchar_t *waddr = l->waddr ? _wcsdup(l->waddr) : NULL;
    wchar_t *sddl = (l->private_ipc && l->sddl) ? _wcsdup(l->sddl) : NULL;
    comma_tls_slot_unlock();
    if (!waddr) {
        free(sddl);
        comma_local_ipc_listener_release(l);
        if (out_l) *out_l = NULL;
        return INVALID_HANDLE_VALUE;
    }
    HANDLE pipe = INVALID_HANDLE_VALUE;
    if (is_private) {
        pipe = comma_ipc_pipe_create_with_sddl(waddr, sddl, 0);
    } else {
        pipe = CreateNamedPipeW(
            waddr,
            PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
            PIPE_UNLIMITED_INSTANCES,
            65536,
            65536,
            0,
            NULL);
    }
    free(sddl);
    free(waddr);
    if (pipe == INVALID_HANDLE_VALUE) {
        comma_local_ipc_listener_release(l);
        if (out_l) *out_l = NULL;
    }
    return pipe;
}

/* Keep a standby pipe instance open for private listeners so the pipe name never has a 0-instance gap
 * where another process could squat it or a racing client could see ERROR_FILE_NOT_FOUND. */
static void comma_local_ipc_pipe_replenish(int32_t lh, uint64_t gen) {
    if (lh <= 0 || lh > COMMA_LOCAL_IPC_MAX || gen == 0) return;
    comma_tls_slot_lock();
    comma_local_ipc_listener_t *l = comma_local_ipc_listeners[lh];
    if (!l || l->gen != gen || l->stopped || !l->private_ipc || l->prebound_pipe != INVALID_HANDLE_VALUE || !l->waddr || !l->sddl) {
        comma_tls_slot_unlock();
        return;
    }
    wchar_t *waddr = _wcsdup(l->waddr);
    wchar_t *sddl = _wcsdup(l->sddl);
    comma_tls_slot_unlock();
    if (!waddr || !sddl) {
        free(sddl);
        free(waddr);
        return;
    }
    HANDLE next = comma_ipc_pipe_create_with_sddl(waddr, sddl, 0);
    free(sddl);
    free(waddr);
    if (next == INVALID_HANDLE_VALUE) return;
    comma_tls_slot_lock();
    l = comma_local_ipc_listeners[lh];
    if (l && l->gen == gen && !l->stopped && l->private_ipc && l->prebound_pipe == INVALID_HANDLE_VALUE) {
        l->prebound_pipe = next;
        next = INVALID_HANDLE_VALUE;
    }
    comma_tls_slot_unlock();
    if (next != INVALID_HANDLE_VALUE) CloseHandle(next);
}

/* The connection to `pipe` (its own from here on, closed or returned to standby where none comes):
 * as comma_local_ipc_accept. Wakes immediately when `l->stop_ev` is signaled. */
static int32_t comma_local_ipc_pipe_accept(
    comma_local_ipc_listener_t *l,
    HANDLE pipe,
    int32_t timeout_ms,
    int32_t replenish_lh,
    uint64_t replenish_gen) {
    if (pipe == INVALID_HANDLE_VALUE) return -1;
    HANDLE stop_ev = l ? l->stop_ev : NULL;
    if (stop_ev && WaitForSingleObject(stop_ev, 0) == WAIT_OBJECT_0) {
        DisconnectNamedPipe(pipe);
        CloseHandle(pipe);
        return -1;
    }
    HANDLE ev = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ev) {
        if (replenish_lh > 0) comma_local_ipc_pipe_replenish(replenish_lh, replenish_gen);
        CloseHandle(pipe);
        return -1;
    }
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    ov.hEvent = ev;
    BOOL ok = ConnectNamedPipe(pipe, &ov);
    int connected = 0;
    int timed_out = 0;
    int stopped = 0;
    int reuse_pipe = 0;
    if (ok) {
        connected = 1;
    } else {
        DWORD err = GetLastError();
        if (err == ERROR_PIPE_CONNECTED) {
            connected = 1;
        } else if (err == ERROR_IO_PENDING) {
            DWORD wait_ms = timeout_ms > 0 ? (DWORD)timeout_ms : 1000;
            HANDLE waits[2];
            DWORD nwaits = 0;
            if (stop_ev) waits[nwaits++] = stop_ev;
            waits[nwaits++] = ev;
            if (l) {
                EnterCriticalSection(&l->wait_cs);
                l->wait_seq++;
                WakeAllConditionVariable(&l->wait_cv);
                LeaveCriticalSection(&l->wait_cs);
            }
            DWORD w = WaitForMultipleObjects(nwaits, waits, FALSE, wait_ms);
            DWORD dummy = 0;
            if (stop_ev && w == WAIT_OBJECT_0) {
                stopped = 1;
                CancelIoEx(pipe, &ov);
                if (GetOverlappedResult(pipe, &ov, &dummy, TRUE)) {
                    DisconnectNamedPipe(pipe);
                }
            } else if (w == WAIT_OBJECT_0 + (nwaits - 1)) {
                if (GetOverlappedResult(pipe, &ov, &dummy, FALSE)) {
                    connected = 1;
                } else if (GetLastError() == ERROR_PIPE_CONNECTED) {
                    connected = 1;
                }
            } else if (w == WAIT_TIMEOUT) {
                CancelIoEx(pipe, &ov);
                if (GetOverlappedResult(pipe, &ov, &dummy, TRUE)) {
                    if (stop_ev && WaitForSingleObject(stop_ev, 0) == WAIT_OBJECT_0) {
                        stopped = 1;
                        DisconnectNamedPipe(pipe);
                    } else {
                        connected = 1;
                    }
                } else {
                    DWORD ce = GetLastError();
                    if (stop_ev && WaitForSingleObject(stop_ev, 0) == WAIT_OBJECT_0) {
                        stopped = 1;
                    } else {
                        timed_out = 1;
                        if (ce == ERROR_OPERATION_ABORTED) reuse_pipe = 1;
                    }
                }
            } else {
                CancelIoEx(pipe, &ov);
                if (GetOverlappedResult(pipe, &ov, &dummy, TRUE)) {
                    DisconnectNamedPipe(pipe);
                }
            }
        }
    }
    CloseHandle(ev);
    if (connected && stop_ev && WaitForSingleObject(stop_ev, 0) == WAIT_OBJECT_0) {
        DisconnectNamedPipe(pipe);
        connected = 0;
        stopped = 1;
    }
    if (!connected) {
        if (stopped) {
            CloseHandle(pipe);
            return -1;
        }
        if (reuse_pipe && l && l->private_ipc && replenish_lh > 0 && replenish_lh <= COMMA_LOCAL_IPC_MAX) {
            comma_tls_slot_lock();
            comma_local_ipc_listener_t *cur = comma_local_ipc_listeners[replenish_lh];
            if (cur == l && cur->gen == replenish_gen && !cur->stopped && cur->private_ipc && cur->prebound_pipe == INVALID_HANDLE_VALUE) {
                cur->prebound_pipe = pipe;
                pipe = INVALID_HANDLE_VALUE;
            }
            comma_tls_slot_unlock();
        }
        if (pipe != INVALID_HANDLE_VALUE) {
            if (replenish_lh > 0) comma_local_ipc_pipe_replenish(replenish_lh, replenish_gen);
            CloseHandle(pipe);
        }
        return timed_out ? 0 : -1;
    }
    if (replenish_lh > 0) comma_local_ipc_pipe_replenish(replenish_lh, replenish_gen);
    int32_t h = comma_local_ipc_alloc_conn(pipe, 1);
    if (h < 0) {
        DisconnectNamedPipe(pipe);
        CloseHandle(pipe);
        return -1;
    }
    return h;
}

int32_t comma_local_ipc_accept(int64_t lh, int32_t timeout_ms) {
    int32_t slot = 0;
    uint64_t gen = 0;
    comma_local_ipc_listener_t *l = NULL;
    HANDLE pipe = comma_local_ipc_pipe_new(lh, &slot, &gen, &l);
    int32_t h = comma_local_ipc_pipe_accept(l, pipe, timeout_ms, slot, gen);
    comma_local_ipc_listener_release(l);
    return h;
}

void comma_local_ipc_listener_close(int64_t lh) {
    int32_t slot = 0;
    uint64_t gen = 0;
    if (!comma_local_ipc_unpack_listener(lh, &slot, &gen)) return;
    HANDLE prebound = INVALID_HANDLE_VALUE;
    comma_tls_slot_lock();
    comma_local_ipc_listener_t *l = comma_local_ipc_listeners[slot];
    if (!l || l->gen != gen) {
        comma_tls_slot_unlock();
        return;
    }
    comma_local_ipc_listeners[slot] = NULL;
    int first_stop = (InterlockedExchange(&l->stopped, 1) == 0);
    if (first_stop && l->stop_ev) SetEvent(l->stop_ev);
    prebound = l->prebound_pipe;
    l->prebound_pipe = INVALID_HANDLE_VALUE;
    comma_tls_slot_unlock();
    if (first_stop) {
        EnterCriticalSection(&l->wait_cs);
        WakeAllConditionVariable(&l->wait_cv);
        LeaveCriticalSection(&l->wait_cs);
    }
    if (prebound != INVALID_HANDLE_VALUE) CloseHandle(prebound);
    comma_local_ipc_listener_release(l);
}
#else
typedef struct {
    int fd;
} comma_local_ipc_conn_t;

typedef struct {
    int fd;
    int cancel_pipe[2];
    char path[256];
    int check_inode;
    int stopped;
    dev_t dev;
    ino_t ino;
    uint64_t gen;
    int refs;
    pthread_mutex_t wait_mu;
    pthread_cond_t wait_cv;
    int32_t wait_seq;
} comma_local_ipc_listener_t;

static comma_local_ipc_conn_t *comma_local_ipc_conns[COMMA_LOCAL_IPC_MAX + 1];
static comma_local_ipc_listener_t *comma_local_ipc_listeners[COMMA_LOCAL_IPC_MAX + 1];

static void comma_local_ipc_listener_release(comma_local_ipc_listener_t *l) {
    if (!l) return;
    if (__atomic_sub_fetch(&l->refs, 1, __ATOMIC_ACQ_REL) == 0) {
        if (l->fd >= 0) close(l->fd);
        if (l->cancel_pipe[0] >= 0) close(l->cancel_pipe[0]);
        if (l->cancel_pipe[1] >= 0) close(l->cancel_pipe[1]);
        pthread_cond_destroy(&l->wait_cv);
        pthread_mutex_destroy(&l->wait_mu);
        free(l);
    }
}

static int64_t comma_ipc_mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static void comma_ipc_prep_fd(int fd) {
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    comma_set_nonblock_fd(fd, 1);
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
}

static int32_t comma_local_ipc_alloc_conn(int fd) {
    comma_local_ipc_conn_t *c = (comma_local_ipc_conn_t *)calloc(1, sizeof *c);
    if (!c) return -1;
    c->fd = fd;
    comma_tls_slot_lock();
    int32_t h = -1;
    for (int32_t i = 1; i <= COMMA_LOCAL_IPC_MAX; i++) {
        if (!comma_local_ipc_conns[i]) {
            comma_local_ipc_conns[i] = c;
            h = i;
            break;
        }
    }
    comma_tls_slot_unlock();
    if (h < 0) free(c);
    return h;
}

int32_t comma_local_ipc_connect(const char *addr, int32_t timeout_ms) {
    if (!addr || !*addr) return -1;
    struct sockaddr_un sun;
    memset(&sun, 0, sizeof sun);
    size_t alen = strlen(addr);
    if (alen >= sizeof(sun.sun_path)) return -1;
    sun.sun_family = AF_UNIX;
    memcpy(sun.sun_path, addr, alen + 1);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    comma_ipc_prep_fd(fd);
    int rc = connect(fd, (struct sockaddr *)&sun, (socklen_t)sizeof(sun));
    if (rc != 0) {
        if (errno != EINPROGRESS && errno != EAGAIN) {
            close(fd);
            return -1;
        }
        int64_t deadline = comma_ipc_mono_ms() + (int64_t)(timeout_ms > 0 ? timeout_ms : 3000);
        for (;;) {
            int64_t rem = deadline - comma_ipc_mono_ms();
            if (rem <= 0) {
                close(fd);
                return -2;
            }
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, (int)(rem > 60000 ? 60000 : rem));
            if (pr < 0 && errno == EINTR) continue;
            if (pr == 0) {
                close(fd);
                return -2;
            }
            if (pr < 0) {
                close(fd);
                return -1;
            }
            int so_err = 0;
            socklen_t slen = sizeof so_err;
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) != 0 || so_err != 0) {
                close(fd);
                return -1;
            }
            break;
        }
    }
    int32_t h = comma_local_ipc_alloc_conn(fd);
    if (h < 0) {
        close(fd);
        return -1;
    }
    return h;
}

int32_t comma_local_ipc_write(int32_t h, const uint8_t *buf, int32_t len, int32_t timeout_ms) {
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX || !buf || len < 0) return -1;
    if (len == 0) return 0;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    int fd = c ? c->fd : -1;
    comma_tls_slot_unlock();
    if (fd < 0) return -1;
    int64_t deadline = comma_ipc_mono_ms() + (int64_t)(timeout_ms > 0 ? timeout_ms : 3000);
    int32_t off = 0;
    while (off < len) {
#ifdef MSG_NOSIGNAL
        ssize_t n = send(fd, buf + off, (size_t)(len - off), MSG_NOSIGNAL);
#else
        ssize_t n = send(fd, buf + off, (size_t)(len - off), 0);
#endif
        if (n > 0) {
            off += (int32_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int64_t rem = deadline - comma_ipc_mono_ms();
            if (rem <= 0) return -2;
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, (int)(rem > 60000 ? 60000 : rem));
            if (pr < 0 && errno == EINTR) continue;
            if (pr == 0) return -2;
            if (pr < 0) return -1;
            continue;
        }
        return -1;
    }
    return len;
}

int32_t comma_local_ipc_read(int32_t h, uint8_t *buf, int32_t cap, int32_t timeout_ms) {
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX || !buf || cap <= 0) return -1;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    int fd = c ? c->fd : -1;
    comma_tls_slot_unlock();
    if (fd < 0) return -1;
    int64_t deadline = comma_ipc_mono_ms() + (int64_t)(timeout_ms > 0 ? timeout_ms : 3000);
    for (;;) {
        ssize_t n = read(fd, buf, (size_t)cap);
        if (n >= 0) return (int32_t)n;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            int64_t rem = deadline - comma_ipc_mono_ms();
            if (rem <= 0) return -2;
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, (int)(rem > 60000 ? 60000 : rem));
            if (pr < 0 && errno == EINTR) continue;
            if (pr == 0) return -2;
            if (pr < 0) return -1;
            continue;
        }
        return -1;
    }
}

void comma_local_ipc_close(int32_t h) {
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX) return;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    comma_local_ipc_conns[h] = NULL;
    comma_tls_slot_unlock();
    if (!c) return;
    if (c->fd >= 0) close(c->fd);
    free(c);
}

void comma_local_ipc_close_bounded(int32_t h, int32_t timeout_ms) {
    (void)timeout_ms;
    comma_local_ipc_close(h);
}

int64_t comma_local_ipc_listen(const char *addr) {
    if (!addr || !*addr) return -1;
    struct sockaddr_un sun;
    memset(&sun, 0, sizeof sun);
    size_t alen = strlen(addr);
    if (alen >= sizeof(sun.sun_path) || alen >= sizeof(((comma_local_ipc_listener_t *)0)->path)) return -1;
    (void)unlink(addr);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    comma_ipc_prep_fd(fd);
    sun.sun_family = AF_UNIX;
    memcpy(sun.sun_path, addr, alen + 1);
    if (bind(fd, (struct sockaddr *)&sun, (socklen_t)sizeof(sun)) != 0 || listen(fd, 16) != 0) {
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    int cpipe[2] = { -1, -1 };
    if (comma_wake_pipe(cpipe) != 0) {
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    comma_local_ipc_listener_t *l = (comma_local_ipc_listener_t *)calloc(1, sizeof *l);
    if (!l) {
        close(cpipe[0]);
        close(cpipe[1]);
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    if (pthread_mutex_init(&l->wait_mu, NULL) != 0) {
        free(l);
        close(cpipe[0]);
        close(cpipe[1]);
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    if (pthread_cond_init(&l->wait_cv, NULL) != 0) {
        pthread_mutex_destroy(&l->wait_mu);
        free(l);
        close(cpipe[0]);
        close(cpipe[1]);
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    l->fd = fd;
    l->cancel_pipe[0] = cpipe[0];
    l->cancel_pipe[1] = cpipe[1];
    l->refs = 1;
    l->wait_seq = 0;
    memcpy(l->path, addr, alen + 1);
    comma_tls_slot_lock();
    int64_t tok = -1;
    for (int32_t i = 1; i <= COMMA_LOCAL_IPC_MAX; i++) {
        if (!comma_local_ipc_listeners[i]) {
            l->gen = comma_local_ipc_next_gen++;
            comma_local_ipc_listeners[i] = l;
            tok = comma_local_ipc_pack_listener(i, l->gen);
            break;
        }
    }
    comma_tls_slot_unlock();
    if (tok < 0) {
        (void)unlink(addr);
        comma_local_ipc_listener_release(l);
    }
    return tok;
}

/* Probe an existing same-UID Unix socket with a short non-blocking connect.
 * Returns 0 ONLY when confirmed dead/stale (ECONNREFUSED or ENOENT); returns 1 if an active
 * listener responds or on any uncertain error (fail-closed: never unlink an active listener). */
static int comma_ipc_posix_socket_active(const char *addr, size_t alen) {
    int pfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (pfd < 0) return 1;
    comma_ipc_prep_fd(pfd);
    struct sockaddr_un sun;
    memset(&sun, 0, sizeof sun);
    sun.sun_family = AF_UNIX;
    memcpy(sun.sun_path, addr, alen + 1);
    int r = connect(pfd, (struct sockaddr *)&sun, (socklen_t)sizeof(sun));
    if (r == 0) {
        close(pfd);
        return 1;
    }
    int err = errno;
    if (err == ECONNREFUSED || err == ENOENT) {
        close(pfd);
        return 0;
    }
    if (err == EINPROGRESS || err == EAGAIN) {
        int64_t deadline = comma_ipc_mono_ms() + 100;
        for (;;) {
            int64_t rem = deadline - comma_ipc_mono_ms();
            if (rem <= 0) {
                close(pfd);
                return 1;
            }
            struct pollfd p;
            p.fd = pfd;
            p.events = POLLOUT;
            p.revents = 0;
            int pr = poll(&p, 1, (int)rem);
            if (pr < 0 && errno == EINTR) continue;
            if (pr > 0) {
                int so_err = 0;
                socklen_t slen = (socklen_t)sizeof(so_err);
                if (getsockopt(pfd, SOL_SOCKET, SO_ERROR, &so_err, &slen) == 0 &&
                    (so_err == ECONNREFUSED || so_err == ENOENT)) {
                    close(pfd);
                    return 0;
                }
            }
            close(pfd);
            return 1;
        }
    }
    close(pfd);
    return 1;
}

int64_t comma_local_ipc_listen_private(const char *addr) {
    if (!addr || !*addr) return -1;
    struct sockaddr_un sun;
    memset(&sun, 0, sizeof sun);
    size_t alen = strlen(addr);
    if (alen >= sizeof(sun.sun_path) || alen >= sizeof(((comma_local_ipc_listener_t *)0)->path)) return -1;
    struct stat st;
    if (lstat(addr, &st) == 0) {
        /* Never unlink a non-socket, symlink, another user's socket, or a live listener. */
        if (!S_ISSOCK(st.st_mode) || st.st_uid != geteuid()) return -1;
        if (comma_ipc_posix_socket_active(addr, alen)) return -1;
        if (unlink(addr) != 0 && errno != ENOENT) return -1;
    } else if (errno != ENOENT) {
        return -1;
    }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    comma_ipc_prep_fd(fd);
    (void)fchmod(fd, 0600);
    sun.sun_family = AF_UNIX;
    memcpy(sun.sun_path, addr, alen + 1);
    if (bind(fd, (struct sockaddr *)&sun, (socklen_t)sizeof(sun)) != 0) {
        close(fd);
        return -1;
    }
    /* Restrict permissions to owner-only 0600 and verify ownership/mode before listen()
     * so no peer can connect while the socket has broader permissions. */
    if (chmod(addr, 0600) != 0 ||
        lstat(addr, &st) != 0 ||
        !S_ISSOCK(st.st_mode) ||
        st.st_uid != geteuid() ||
        (st.st_mode & 0777) != 0600 ||
        listen(fd, 16) != 0) {
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    int cpipe[2] = { -1, -1 };
    if (comma_wake_pipe(cpipe) != 0) {
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    comma_local_ipc_listener_t *l = (comma_local_ipc_listener_t *)calloc(1, sizeof *l);
    if (!l) {
        close(cpipe[0]);
        close(cpipe[1]);
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    if (pthread_mutex_init(&l->wait_mu, NULL) != 0) {
        free(l);
        close(cpipe[0]);
        close(cpipe[1]);
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    if (pthread_cond_init(&l->wait_cv, NULL) != 0) {
        pthread_mutex_destroy(&l->wait_mu);
        free(l);
        close(cpipe[0]);
        close(cpipe[1]);
        close(fd);
        (void)unlink(addr);
        return -1;
    }
    l->fd = fd;
    l->cancel_pipe[0] = cpipe[0];
    l->cancel_pipe[1] = cpipe[1];
    l->check_inode = 1;
    l->dev = st.st_dev;
    l->ino = st.st_ino;
    l->refs = 1;
    l->wait_seq = 0;
    memcpy(l->path, addr, alen + 1);
    comma_tls_slot_lock();
    int64_t tok = -1;
    for (int32_t i = 1; i <= COMMA_LOCAL_IPC_MAX; i++) {
        if (!comma_local_ipc_listeners[i]) {
            l->gen = comma_local_ipc_next_gen++;
            comma_local_ipc_listeners[i] = l;
            tok = comma_local_ipc_pack_listener(i, l->gen);
            break;
        }
    }
    comma_tls_slot_unlock();
    if (tok < 0) {
        (void)unlink(addr);
        comma_local_ipc_listener_release(l);
    }
    return tok;
}

int32_t comma_local_ipc_accept(int64_t lh, int32_t timeout_ms) {
    int32_t slot = 0;
    uint64_t gen = 0;
    if (!comma_local_ipc_unpack_listener(lh, &slot, &gen)) return -1;
    comma_tls_slot_lock();
    comma_local_ipc_listener_t *l = comma_local_ipc_listeners[slot];
    if (!l || l->gen != gen || __atomic_load_n(&l->stopped, __ATOMIC_ACQUIRE)) {
        comma_tls_slot_unlock();
        return -1;
    }
    __atomic_add_fetch(&l->refs, 1, __ATOMIC_ACQUIRE);
    int lfd = l->fd;
    int cancel_rd = l->cancel_pipe[0];
    comma_tls_slot_unlock();
    if (lfd < 0) {
        comma_local_ipc_listener_release(l);
        return -1;
    }
    int64_t deadline = comma_ipc_mono_ms() + (int64_t)(timeout_ms > 0 ? timeout_ms : 1000);
    int32_t rc = -1;
    for (;;) {
        if (__atomic_load_n(&l->stopped, __ATOMIC_ACQUIRE)) {
            rc = -1;
            break;
        }
        int cfd = accept(lfd, NULL, NULL);
        if (cfd >= 0) {
            if (__atomic_load_n(&l->stopped, __ATOMIC_ACQUIRE)) {
                close(cfd);
                rc = -1;
                break;
            }
            comma_ipc_prep_fd(cfd);
            int32_t h = comma_local_ipc_alloc_conn(cfd);
            if (h < 0) {
                close(cfd);
                rc = -1;
                break;
            }
            rc = h;
            break;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            int64_t rem = deadline - comma_ipc_mono_ms();
            if (rem <= 0) {
                rc = 0;
                break;
            }
            struct pollfd pfds[2];
            pfds[0].fd = lfd;
            pfds[0].events = POLLIN;
            pfds[0].revents = 0;
            pfds[1].fd = cancel_rd;
            pfds[1].events = POLLIN;
            pfds[1].revents = 0;
            pthread_mutex_lock(&l->wait_mu);
            l->wait_seq++;
            pthread_cond_broadcast(&l->wait_cv);
            pthread_mutex_unlock(&l->wait_mu);
            int pr = poll(pfds, 2, (int)(rem > 60000 ? 60000 : rem));
            if (pr < 0 && errno == EINTR) continue;
            if (pr == 0) {
                rc = 0;
                break;
            }
            if (pr < 0) {
                rc = -1;
                break;
            }
            if (pfds[1].revents != 0) {
                rc = -1;
                break;
            }
            if (pfds[0].revents & (POLLHUP | POLLERR | POLLNVAL)) {
                rc = -1;
                break;
            }
            continue;
        }
        rc = -1;
        break;
    }
    comma_local_ipc_listener_release(l);
    return rc;
}

void comma_local_ipc_listener_close(int64_t lh) {
    int32_t slot = 0;
    uint64_t gen = 0;
    if (!comma_local_ipc_unpack_listener(lh, &slot, &gen)) return;
    comma_tls_slot_lock();
    comma_local_ipc_listener_t *l = comma_local_ipc_listeners[slot];
    if (!l || l->gen != gen) {
        comma_tls_slot_unlock();
        return;
    }
    comma_local_ipc_listeners[slot] = NULL;
    int first_stop = (__atomic_exchange_n(&l->stopped, 1, __ATOMIC_ACQ_REL) == 0);
    if (first_stop && l->cancel_pipe[1] >= 0) comma_wake_pipe_tell(l->cancel_pipe[1]);
    comma_tls_slot_unlock();
    if (first_stop) {
        pthread_mutex_lock(&l->wait_mu);
        pthread_cond_broadcast(&l->wait_cv);
        pthread_mutex_unlock(&l->wait_mu);
    }
    if (l->path[0] != '\0') {
        if (l->check_inode) {
            struct stat st;
            if (lstat(l->path, &st) == 0 && S_ISSOCK(st.st_mode) && st.st_dev == l->dev && st.st_ino == l->ino) {
                (void)unlink(l->path);
            }
        } else {
            (void)unlink(l->path);
        }
    }
    comma_local_ipc_listener_release(l);
}
#endif

int32_t comma_local_ipc_listener_alive(int64_t lh) {
    int32_t slot = 0;
    uint64_t gen = 0;
    if (!comma_local_ipc_unpack_listener(lh, &slot, &gen)) return 0;
    comma_tls_slot_lock();
    comma_local_ipc_listener_t *l = comma_local_ipc_listeners[slot];
#ifdef _WIN32
    int32_t ok = (l && l->gen == gen && !InterlockedCompareExchange(&l->stopped, 0, 0)) ? 1 : 0;
#else
    int32_t ok = (l && l->gen == gen && !__atomic_load_n(&l->stopped, __ATOMIC_ACQUIRE)) ? 1 : 0;
#endif
    comma_tls_slot_unlock();
    return ok;
}

void comma_local_ipc_listener_stop(int64_t lh) {
    int32_t slot = 0;
    uint64_t gen = 0;
    if (!comma_local_ipc_unpack_listener(lh, &slot, &gen)) return;
    comma_tls_slot_lock();
    comma_local_ipc_listener_t *l = comma_local_ipc_listeners[slot];
    int first_stop = 0;
    if (l && l->gen == gen) {
#ifdef _WIN32
        first_stop = (InterlockedExchange(&l->stopped, 1) == 0);
        if (first_stop) {
            if (l->stop_ev) SetEvent(l->stop_ev);
            InterlockedIncrement(&l->refs);
        }
#else
        first_stop = (__atomic_exchange_n(&l->stopped, 1, __ATOMIC_ACQ_REL) == 0);
        if (first_stop) {
            if (l->cancel_pipe[1] >= 0) comma_wake_pipe_tell(l->cancel_pipe[1]);
            __atomic_add_fetch(&l->refs, 1, __ATOMIC_ACQUIRE);
        }
#endif
    }
    comma_tls_slot_unlock();
    if (first_stop) {
#ifdef _WIN32
        EnterCriticalSection(&l->wait_cs);
        WakeAllConditionVariable(&l->wait_cv);
        LeaveCriticalSection(&l->wait_cs);
#else
        pthread_mutex_lock(&l->wait_mu);
        pthread_cond_broadcast(&l->wait_cv);
        pthread_mutex_unlock(&l->wait_mu);
#endif
        comma_local_ipc_listener_release(l);
    }
}

/* For tests: wait until `accept()` has entered its native blocking dual-wait (`WaitForMultipleObjects` / `poll`)
 * at least `min_seq` times (returns 1), or until stopped / `timeout_ms` safety net expires (returns 0). */
int32_t comma_test_local_ipc_listener_wait_accept(int64_t lh, int32_t min_seq, int32_t timeout_ms) {
    int32_t slot = 0;
    uint64_t gen = 0;
    if (!comma_local_ipc_unpack_listener(lh, &slot, &gen)) return 0;
    if (min_seq <= 0) min_seq = 1;
    comma_tls_slot_lock();
    comma_local_ipc_listener_t *l = comma_local_ipc_listeners[slot];
    if (!l || l->gen != gen) {
        comma_tls_slot_unlock();
        return 0;
    }
#ifdef _WIN32
    InterlockedIncrement(&l->refs);
    comma_tls_slot_unlock();
    uint64_t deadline = GetTickCount64() + (uint64_t)(timeout_ms > 0 ? timeout_ms : 2000);
    int32_t ok = 0;
    EnterCriticalSection(&l->wait_cs);
    while (l->wait_seq < min_seq && !InterlockedCompareExchange(&l->stopped, 0, 0)) {
        uint64_t now = GetTickCount64();
        if (now >= deadline) break;
        DWORD rem = (DWORD)(deadline - now);
        (void)SleepConditionVariableCS(&l->wait_cv, &l->wait_cs, rem);
    }
    ok = (l->wait_seq >= min_seq) ? 1 : 0;
    LeaveCriticalSection(&l->wait_cs);
    comma_local_ipc_listener_release(l);
    return ok;
#else
    __atomic_add_fetch(&l->refs, 1, __ATOMIC_ACQUIRE);
    comma_tls_slot_unlock();
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    int64_t add_ms = timeout_ms > 0 ? (int64_t)timeout_ms : 2000LL;
    ts.tv_sec += (time_t)(add_ms / 1000LL);
    ts.tv_nsec += (long)((add_ms % 1000LL) * 1000000L);
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec += 1;
        ts.tv_nsec -= 1000000000L;
    }
    int32_t ok = 0;
    pthread_mutex_lock(&l->wait_mu);
    while (l->wait_seq < min_seq && !__atomic_load_n(&l->stopped, __ATOMIC_ACQUIRE)) {
        if (pthread_cond_timedwait(&l->wait_cv, &l->wait_mu, &ts) != 0) break;
    }
    ok = (l->wait_seq >= min_seq) ? 1 : 0;
    pthread_mutex_unlock(&l->wait_mu);
    comma_local_ipc_listener_release(l);
    return ok;
#endif
}

/* For tests: extract the slot index encoded in a generational listener handle, or -1 if invalid. */
int32_t comma_test_local_ipc_listener_slot(int64_t lh) {
    int32_t slot = 0;
    uint64_t gen = 0;
    if (!comma_local_ipc_unpack_listener(lh, &slot, &gen)) return -1;
    return slot;
}

/* Full peer close, not a request-side shutdown(SHUT_WR). The Unix
 * request server may still need to answer a half-closed stream.
 * Darwin reports only what is asked for: nothing for `events = 0`, and for
 * POLLIN or POLLHUP a half-close as POLLHUP too. Its write side ends only when
 * the peer is gone. Linux reports POLLHUP for a full close alone, whatever is
 * asked. A writable socket (POLLOUT) is no hang-up.
 * On Windows, PeekNamedPipe(NULL, 0) checks pipe state without consuming bytes
 * and reports ERROR_BROKEN_PIPE / ERROR_PIPE_NOT_CONNECTED when the peer is gone. */
int32_t comma_local_ipc_hung_up(int32_t h) {
#ifdef _WIN32
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX) return 1;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    HANDLE pipe = c ? c->handle : INVALID_HANDLE_VALUE;
    comma_tls_slot_unlock();
    if (pipe == INVALID_HANDLE_VALUE) return 1;
    DWORD avail = 0;
    if (PeekNamedPipe(pipe, NULL, 0, NULL, &avail, NULL)) return 0;
    DWORD err = GetLastError();
    return (err == ERROR_BROKEN_PIPE ||
            err == ERROR_PIPE_NOT_CONNECTED ||
            err == ERROR_NO_DATA ||
            err == ERROR_BAD_PIPE ||
            err == ERROR_INVALID_HANDLE) ? 1 : 0;
#else
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX) return 1;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    struct pollfd p = { .fd = c ? c->fd : -1, .events = POLLOUT };
    comma_tls_slot_unlock();
    return p.fd < 0 || (poll(&p, 1, 0) > 0 && (p.revents & (POLLHUP | POLLERR | POLLNVAL)));
#endif
}

/* For tests: the caller has sent all it will and still reads. */
int32_t comma_test_local_ipc_finish_write(int32_t h) {
#ifdef _WIN32
    (void)h;
    return -1;
#else
    if (h <= 0 || h > COMMA_LOCAL_IPC_MAX) return -1;
    comma_tls_slot_lock();
    comma_local_ipc_conn_t *c = comma_local_ipc_conns[h];
    int fd = c ? c->fd : -1;
    comma_tls_slot_unlock();
    return shutdown(fd, SHUT_WR);
#endif
}

/* For tests, Unix only: return the socket file's permission bits (mode & 0777), or -1 on error/Windows. */
int32_t comma_test_local_ipc_path_mode(const char *addr) {
#ifdef _WIN32
    (void)addr;
    return -1;
#else
    if (!addr || !*addr) return -1;
    struct stat st;
    if (lstat(addr, &st) != 0 || !S_ISSOCK(st.st_mode)) return -1;
    return (int32_t)(st.st_mode & 0777);
#endif
}

/* For tests: create a private temp directory on POSIX (or return a per-PID pipe prefix on Windows). */
int32_t comma_test_local_ipc_temp_dir(char *out, int32_t cap) {
    if (!out || cap <= 16) return -1;
#ifdef _WIN32
    int n = snprintf(out, (size_t)cap, "\\\\.\\pipe\\comma-ipc-priv-%lu", (unsigned long)GetCurrentProcessId());
    return (n > 0 && n < cap) ? n : -1;
#else
    const char *base = getenv("TMPDIR");
    if (!base || !*base || strlen(base) > 64) base = "/tmp";
    size_t blen = strlen(base);
    while (blen > 1 && base[blen - 1] == '/') blen--;
    int n = snprintf(out, (size_t)cap, "%.*s/comma-ipc-XXXXXX", (int)blen, base);
    if (n <= 0 || n >= cap) return -1;
    if (!mkdtemp(out)) return -1;
    return (int32_t)strlen(out);
#endif
}

/* For tests, Unix only: create an empty regular file at `path` (0 for ok, -1 on error/Windows). */
int32_t comma_test_local_ipc_touch_file(const char *path) {
#ifdef _WIN32
    (void)path;
    return -1;
#else
    if (!path || !*path) return -1;
    int fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0600);
    if (fd < 0) return -1;
    close(fd);
    return 0;
#endif
}

/* For tests, Unix only: remove a file or empty directory created by comma_test_local_ipc_temp_dir. */
void comma_test_local_ipc_cleanup(const char *path) {
#ifdef _WIN32
    (void)path;
#else
    if (!path || !*path) return;
    if (unlink(path) != 0) (void)rmdir(path);
#endif
}

/* Cross-platform background one-shot loopback server helper for unit/E2E tests. */
typedef struct {
#ifdef _WIN32
    HANDLE pipe; /* made before its thread starts, so a caller that connects at once finds it */
    int32_t slot;
    uint64_t gen;
    comma_local_ipc_listener_t *listener;
#endif
    int64_t lh;
    char *resp;
    int32_t resp_len;
    int32_t delay_ms;
    char *out_req;
    int32_t out_cap;
    int32_t *out_len;
} comma_ipc_serve_arg_t;

static void comma_ipc_serve_run(comma_ipc_serve_arg_t *arg) {
#ifdef _WIN32
    int32_t ch = comma_local_ipc_pipe_accept(arg->listener, arg->pipe, 3000, arg->slot, arg->gen);
    comma_local_ipc_listener_release(arg->listener);
#else
    int32_t ch = comma_local_ipc_accept(arg->lh, 3000);
#endif
    if (ch > 0) {
        int32_t total = 0;
        if (arg->out_req && arg->out_cap > 0) {
            for (int iter = 0; iter < 16 && total < arg->out_cap - 1; iter++) {
                int32_t n = comma_local_ipc_read(ch, (uint8_t *)(arg->out_req + total), arg->out_cap - 1 - total, 500);
                if (n <= 0) break;
                total += n;
                arg->out_req[total] = '\0';
                char *sep = strstr(arg->out_req, "\r\n\r\n");
                if (sep) {
                    int32_t hdr_end = (int32_t)(sep - arg->out_req) + 4;
                    int32_t want = 0;
                    const char *cl = strstr(arg->out_req, "Content-Length:");
                    if (cl && cl < sep) want = atoi(cl + 15);
                    if (total - hdr_end >= want) break;
                }
            }
            if (arg->out_len) *arg->out_len = total;
        }
        if (arg->delay_ms > 0) {
#ifdef _WIN32
            Sleep((DWORD)arg->delay_ms);
#else
            struct timespec req;
            req.tv_sec = arg->delay_ms / 1000;
            req.tv_nsec = (long)(arg->delay_ms % 1000) * 1000000L;
            while (nanosleep(&req, &req) != 0 && errno == EINTR) {}
#endif
        }
        if (arg->resp && arg->resp_len > 0) {
            (void)comma_local_ipc_write(ch, (const uint8_t *)arg->resp, arg->resp_len, 1500);
        }
        comma_local_ipc_close(ch);
    }
    free(arg->resp);
    free(arg);
}

#ifdef _WIN32
static DWORD WINAPI comma_ipc_serve_win_thread(LPVOID p) {
    comma_ipc_serve_run((comma_ipc_serve_arg_t *)p);
    return 0;
}
#else
static void *comma_ipc_serve_posix_thread(void *p) {
    comma_ipc_serve_run((comma_ipc_serve_arg_t *)p);
    return NULL;
}
#endif

int32_t comma_local_ipc_serve_once_async(
    int64_t lh,
    const char *resp,
    int32_t resp_len,
    int32_t delay_ms,
    char *out_req,
    int32_t out_cap,
    int32_t *out_len) {
    if (!comma_local_ipc_listener_alive(lh)) return -1;
    comma_ipc_serve_arg_t *arg = (comma_ipc_serve_arg_t *)calloc(1, sizeof(comma_ipc_serve_arg_t));
    if (!arg) return -1;
    arg->lh = lh;
    arg->delay_ms = delay_ms;
    arg->out_req = out_req;
    arg->out_cap = out_cap;
    arg->out_len = out_len;
    if (resp && resp_len > 0) {
        arg->resp = (char *)malloc((size_t)resp_len);
        if (!arg->resp) {
            free(arg);
            return -1;
        }
        memcpy(arg->resp, resp, (size_t)resp_len);
        arg->resp_len = resp_len;
    }
#ifdef _WIN32
    arg->pipe = comma_local_ipc_pipe_new(lh, &arg->slot, &arg->gen, &arg->listener);
    HANDLE th = arg->pipe == INVALID_HANDLE_VALUE ? NULL : CreateThread(NULL, 0, comma_ipc_serve_win_thread, arg, 0, NULL);
    if (!th) {
        if (arg->pipe != INVALID_HANDLE_VALUE) {
            comma_local_ipc_pipe_replenish(arg->slot, arg->gen);
            CloseHandle(arg->pipe);
        }
        comma_local_ipc_listener_release(arg->listener);
        free(arg->resp);
        free(arg);
        return -1;
    }
    CloseHandle(th);
#else
    pthread_t th;
    if (pthread_create(&th, NULL, comma_ipc_serve_posix_thread, arg) != 0) {
        free(arg->resp);
        free(arg);
        return -1;
    }
    pthread_detach(th);
#endif
    return 0;
}
