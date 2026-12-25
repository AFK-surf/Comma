// Windows: the device's secrets, its randomness and the program's own path.
// A secret is one file per key, as on Linux (secret_posix.c), but its bytes are sealed with DPAPI for the signed-in
// user (CryptProtectData, CRYPTPROTECT_UI_FORBIDDEN): another account, or the file taken to another machine, cannot open
// it. Written atomically (a temp file beside it, flushed, then moved over it). Paths are UTF-8 (`/` or `\`).
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <winhttp.h>
#include <bcrypt.h>
#include <wincrypt.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// What the seal is bound to besides the user: a blob sealed for something else does not open as a Comma secret.
static const char COMMA_DPAPI_ENTROPY[] = "surf.comma.desktop.secret.v1";

static wchar_t *wide(const char *s) {
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (n <= 0) return NULL;
    wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
    if (w && MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) != n) { free(w); return NULL; }
    return w;
}

static char *narrow(const wchar_t *w, int64_t *out_len) {
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    if (n <= 0) return NULL;
    char *s = (char *)malloc((size_t)n);
    if (s && WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL) != n) { free(s); return NULL; }
    if (s) *out_len = (int64_t)(n - 1);
    return s;
}

// The whole file (malloc'ed, length in *out_len); *out_len -1 when it is not there, -2 on any other failure.
static void *read_all(const char *path, int64_t *out_len) {
    *out_len = -2;
    wchar_t *wp = wide(path);
    if (!wp) return NULL;
    HANDLE h = CreateFileW(wp, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    free(wp);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) *out_len = -1;
        return NULL;
    }
    LARGE_INTEGER size;
    if (!GetFileSizeEx(h, &size) || size.QuadPart > (1 << 26)) { CloseHandle(h); return NULL; }
    DWORD n = (DWORD)size.QuadPart, got = 0;
    unsigned char *buf = (unsigned char *)malloc(n > 0 ? n : 1);
    if (!buf) { CloseHandle(h); return NULL; }
    while (got < n) {
        DWORD r = 0;
        if (!ReadFile(h, buf + got, n - got, &r, NULL) || r == 0) { free(buf); CloseHandle(h); return NULL; }
        got += r;
    }
    CloseHandle(h);
    *out_len = (int64_t)n;
    return buf;
}

// Writes `n` bytes to `path` through a temp file beside it: 0, or a negative step that failed.
static int32_t write_all(const char *path, const void *data, DWORD n) {
    char tmp[4096];
    if (snprintf(tmp, sizeof tmp, "%s.tmp.%lu", path, (unsigned long)GetCurrentProcessId()) >= (int)sizeof tmp) return -1;
    wchar_t *wt = wide(tmp), *wp = wide(path);
    if (!wt || !wp) { free(wt); free(wp); return -1; }
    int32_t rc = 0;
    DWORD off = 0;
    HANDLE h = CreateFileW(wt, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) { rc = -2; goto out; }
    while (off < n) {
        DWORD w = 0;
        if (!WriteFile(h, (const unsigned char *)data + off, n - off, &w, NULL)) { rc = -3; break; }
        off += w;
    }
    if (rc == 0 && !FlushFileBuffers(h)) rc = -4;
    CloseHandle(h);
    if (rc == 0 && !MoveFileExW(wt, wp, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) rc = -5;
    if (rc != 0) DeleteFileW(wt);
out:
    free(wt);
    free(wp);
    return rc;
}

int32_t comma_secret_file_write(const char *path, const char *data) {
    DATA_BLOB in = { (DWORD)strlen(data), (BYTE *)data };
    DATA_BLOB ent = { (DWORD)(sizeof COMMA_DPAPI_ENTROPY - 1), (BYTE *)COMMA_DPAPI_ENTROPY };
    DATA_BLOB out = { 0, NULL };
    if (!CryptProtectData(&in, L"Comma", &ent, NULL, NULL, CRYPTPROTECT_UI_FORBIDDEN, &out)) return -6;
    int32_t rc = write_all(path, out.pbData, out.cbData);
    SecureZeroMemory(out.pbData, out.cbData);
    LocalFree(out.pbData);
    return rc;
}

// Whether DPAPI failed for want of memory or because the system's key service did not answer, not because of the bytes:
// the same file may open later.
static int dpapi_unavailable(DWORD e) {
    switch (e) {
    case ERROR_NOT_ENOUGH_MEMORY:
    case ERROR_OUTOFMEMORY:
    case RPC_S_SERVER_UNAVAILABLE:
    case RPC_S_SERVER_TOO_BUSY:
    case RPC_S_CALL_FAILED:
    case RPC_S_CALL_FAILED_DNE:
        return 1;
    default:
        return 0;
    }
}

// The secret (malloc'ed) and its length; -1 when there is none, -2 when it cannot be read now (the file, or the
// system's key service), -3 when its bytes do not open (another user's, another machine's, the password reset, or
// damaged) and never will.
void *comma_secret_file_read(const char *path, int64_t *out_len) {
    int64_t n = 0;
    unsigned char *sealed = (unsigned char *)read_all(path, &n);
    if (!sealed) { *out_len = n; return NULL; }
    *out_len = -2;
    DATA_BLOB in = { (DWORD)n, sealed };
    DATA_BLOB ent = { (DWORD)(sizeof COMMA_DPAPI_ENTROPY - 1), (BYTE *)COMMA_DPAPI_ENTROPY };
    DATA_BLOB out = { 0, NULL };
    BOOL ok = CryptUnprotectData(&in, NULL, &ent, NULL, NULL, CRYPTPROTECT_UI_FORBIDDEN, &out);
    DWORD e = ok ? 0 : GetLastError();
    free(sealed);
    if (!ok) {
        if (!dpapi_unavailable(e)) *out_len = -3;
        return NULL;
    }
    void *buf = malloc(out.cbData > 0 ? out.cbData : 1);
    if (buf) {
        if (out.cbData > 0) memcpy(buf, out.pbData, out.cbData);
        *out_len = (int64_t)out.cbData;
    }
    SecureZeroMemory(out.pbData, out.cbData);
    LocalFree(out.pbData);
    return buf;
}

// The file's bytes as they are on disk (the DPAPI blob), and a way to put bytes there as they are (tests: a damaged file).
void *comma_secret_raw_read(const char *path, int64_t *out_len) { return read_all(path, out_len); }
int32_t comma_secret_raw_write(const char *path, const char *data) { return write_all(path, data, (DWORD)strlen(data)); }
int32_t comma_secret_sealed(void) { return 1; }

// No POSIX mode bits here: the seal keeps others out. 0600 is what the file means to the caller.
int32_t comma_secret_file_mode(const char *path) {
    wchar_t *wp = wide(path);
    if (!wp) return -1;
    DWORD a = GetFileAttributesW(wp);
    free(wp);
    return a == INVALID_FILE_ATTRIBUTES ? -1 : 0600;
}

int32_t comma_secret_unlink(const char *path) {
    wchar_t *wp = wide(path);
    if (!wp) return -1;
    BOOL ok = DeleteFileW(wp);
    DWORD e = ok ? 0 : GetLastError();
    free(wp);
    return (ok || e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) ? 0 : -1;
}

void comma_secret_free(void *p) { free(p); }

// OS randomness (the system-preferred RNG) for PKCE verifiers, OAuth state and the core's id seed.
int32_t comma_random(unsigned char *buf, int32_t n) {
    return BCryptGenRandom(NULL, buf, (ULONG)n, BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0 ? 0 : -1;
}

// The running program's full path (GetModuleFileNameW), UTF-8, malloc'ed; *out_len -1 when it cannot be had.
void *comma_exe_path(int64_t *out_len) {
    *out_len = -1;
    DWORD cap = MAX_PATH;
    for (int i = 0; i < 6; i++, cap *= 2) {
        wchar_t *w = (wchar_t *)malloc((size_t)cap * sizeof(wchar_t));
        if (!w) return NULL;
        DWORD n = GetModuleFileNameW(NULL, w, cap);
        if (n == 0) { free(w); return NULL; }
        if (n < cap) {
            int64_t len = -1;
            char *s = narrow(w, &len);
            free(w);
            if (s) *out_len = len;
            return s;
        }
        free(w);
    }
    return NULL;
}

// The login Keychain is macOS's: not here (keychain.pion picks the sealed file instead).
int32_t comma_keychain_here(void) { return 0; }
int32_t comma_keychain_set(const char *service, const char *account, const char *data) { (void)service; (void)account; (void)data; return -4; }
void *comma_keychain_get(const char *service, const char *account, int64_t *out_len) { (void)service; (void)account; if (out_len) *out_len = -2; return NULL; }
int32_t comma_keychain_delete(const char *service, const char *account) { (void)service; (void)account; return -4; }
// errSecUnimplemented
void *comma_keychain_read(const char *service, const char *account, int64_t *out_len, int32_t *out_status) { (void)service; (void)account; *out_len = -1; *out_status = -4; return NULL; }
void comma_keychain_free(void *p, int64_t n) { (void)p; (void)n; }

// The freedesktop Secret Service is Linux's (secret_posix.c): not here (the sealed file is the store).
int32_t comma_secret_service_here(void) { return 0; }
int32_t comma_secret_service_set(const char *profile, const char *account, const char *data) { (void)profile; (void)account; (void)data; return -4; }
void *comma_secret_service_get(const char *profile, const char *account, int64_t *out_len) { (void)profile; (void)account; *out_len = -2; return NULL; }
int32_t comma_secret_service_delete(const char *profile, const char *account) { (void)profile; (void)account; return -4; }

// winhttp.dll, loaded when first asked and kept (nothing more is linked), with the calls used here; the session every
// proxy script is run in, so WinHTTP keeps the script it fetched.
typedef BOOL(WINAPI *comma_ie_proxy_fn)(WINHTTP_CURRENT_USER_IE_PROXY_CONFIG *);
typedef HINTERNET(WINAPI *comma_open_fn)(LPCWSTR, DWORD, LPCWSTR, LPCWSTR, DWORD);
typedef WINHTTP_STATUS_CALLBACK(WINAPI *comma_set_callback_fn)(HINTERNET, WINHTTP_STATUS_CALLBACK, DWORD, DWORD_PTR);
typedef DWORD(WINAPI *comma_create_resolver_fn)(HINTERNET, HINTERNET *);
typedef DWORD(WINAPI *comma_proxy_for_url_fn)(HINTERNET, PCWSTR, WINHTTP_AUTOPROXY_OPTIONS *, DWORD_PTR);
typedef DWORD(WINAPI *comma_proxy_result_fn)(HINTERNET, WINHTTP_PROXY_RESULT *);
typedef VOID(WINAPI *comma_free_result_fn)(WINHTTP_PROXY_RESULT *);
typedef BOOL(WINAPI *comma_close_fn)(HINTERNET);

static struct {
    comma_ie_proxy_fn ie_proxy;
    comma_create_resolver_fn create_resolver;
    comma_proxy_for_url_fn proxy_for_url;
    comma_proxy_result_fn result;
    comma_free_result_fn free_result;
    comma_close_fn close;
    HINTERNET session;
} comma_winhttp;
static INIT_ONCE comma_winhttp_once = INIT_ONCE_STATIC_INIT;

// One run of a proxy script. WinHTTP answers on a thread of its own, once; whoever comes second (the answer, or the
// caller giving up) frees it, so an answer after the time is up touches nothing freed.
typedef struct {
    HANDLE done;
    DWORD error;
    LONG left;
} comma_pac_run;

static void comma_pac_leave(comma_pac_run *run) {
    if (InterlockedDecrement(&run->left) == 0) {
        CloseHandle(run->done);
        free(run);
    }
}

static VOID CALLBACK comma_pac_status(HINTERNET h, DWORD_PTR context, DWORD status, LPVOID info, DWORD len) {
    (void)h;
    (void)len;
    comma_pac_run *run = (comma_pac_run *)context;
    if (!run) return;
    if (status == WINHTTP_CALLBACK_STATUS_GETPROXYFORURL_COMPLETE) {
        run->error = ERROR_SUCCESS;
    } else if (status == WINHTTP_CALLBACK_STATUS_REQUEST_ERROR) {
        run->error = info ? ((WINHTTP_ASYNC_RESULT *)info)->dwError : ERROR_WINHTTP_INTERNAL_ERROR;
    } else {
        return;
    }
    SetEvent(run->done);
    comma_pac_leave(run);
}

static BOOL CALLBACK comma_winhttp_load(PINIT_ONCE once, PVOID arg, PVOID *out) {
    (void)once;
    (void)arg;
    (void)out;
    HMODULE lib = LoadLibraryExW(L"winhttp.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!lib) return TRUE;
    comma_winhttp.ie_proxy = (comma_ie_proxy_fn)(void *)GetProcAddress(lib, "WinHttpGetIEProxyConfigForCurrentUser");
    comma_open_fn open = (comma_open_fn)(void *)GetProcAddress(lib, "WinHttpOpen");
    comma_set_callback_fn set_callback = (comma_set_callback_fn)(void *)GetProcAddress(lib, "WinHttpSetStatusCallback");
    comma_winhttp.create_resolver = (comma_create_resolver_fn)(void *)GetProcAddress(lib, "WinHttpCreateProxyResolver");
    comma_winhttp.proxy_for_url = (comma_proxy_for_url_fn)(void *)GetProcAddress(lib, "WinHttpGetProxyForUrlEx");
    comma_winhttp.result = (comma_proxy_result_fn)(void *)GetProcAddress(lib, "WinHttpGetProxyResult");
    comma_winhttp.free_result = (comma_free_result_fn)(void *)GetProcAddress(lib, "WinHttpFreeProxyResult");
    comma_winhttp.close = (comma_close_fn)(void *)GetProcAddress(lib, "WinHttpCloseHandle");
    if (!open || !set_callback || !comma_winhttp.create_resolver || !comma_winhttp.proxy_for_url || !comma_winhttp.result ||
        !comma_winhttp.free_result || !comma_winhttp.close)
        return TRUE;
    HINTERNET session = open(NULL, WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, WINHTTP_FLAG_ASYNC);
    if (!session) return TRUE;
    if (set_callback(session, comma_pac_status, WINHTTP_CALLBACK_FLAG_GETPROXYFORURL_COMPLETE | WINHTTP_CALLBACK_FLAG_REQUEST_ERROR, 0) ==
        WINHTTP_INVALID_STATUS_CALLBACK) {
        comma_winhttp.close(session);
        return TRUE;
    }
    comma_winhttp.session = session;
    return TRUE;
}

static void comma_winhttp_ready(void) { InitOnceExecuteOnce(&comma_winhttp_once, comma_winhttp_load, NULL, NULL); }

// The signed-in user's proxy settings (Internet Options): "proxy\t<ProxyServer>\nbypass\t<ProxyOverride>\n
// script\t<address>\ndetect\t<0 or 1>\n", UTF-8, malloc'ed; *out_len -1 when none is set (or they cannot be read).
void *comma_system_proxy(int64_t *out_len) {
    *out_len = -1;
    comma_winhttp_ready();
    WINHTTP_CURRENT_USER_IE_PROXY_CONFIG c;
    memset(&c, 0, sizeof c);
    char *out = NULL;
    if (comma_winhttp.ie_proxy && comma_winhttp.ie_proxy(&c) && ((c.lpszProxy && c.lpszProxy[0]) || (c.lpszAutoConfigUrl && c.lpszAutoConfigUrl[0]) || c.fAutoDetect)) {
        int64_t pl = 0, bl = 0, sl = 0;
        char *proxy = c.lpszProxy ? narrow(c.lpszProxy, &pl) : NULL;
        char *bypass = c.lpszProxyBypass ? narrow(c.lpszProxyBypass, &bl) : NULL;
        char *script = c.lpszAutoConfigUrl ? narrow(c.lpszAutoConfigUrl, &sl) : NULL;
        size_t cap = (size_t)pl + (size_t)bl + (size_t)sl + 64;
        out = (char *)malloc(cap);
        if (out) {
            int n = snprintf(out, cap, "proxy\t%s\nbypass\t%s\nscript\t%s\ndetect\t%d\n", proxy ? proxy : "", bypass ? bypass : "", script ? script : "", c.fAutoDetect ? 1 : 0);
            if (n > 0 && (size_t)n < cap) *out_len = (int64_t)n; else { free(out); out = NULL; }
        }
        free(proxy);
        free(bypass);
        free(script);
    }
    if (c.lpszAutoConfigUrl) GlobalFree(c.lpszAutoConfigUrl);
    if (c.lpszProxy) GlobalFree(c.lpszProxy);
    if (c.lpszProxyBypass) GlobalFree(c.lpszProxyBypass);
    return out;
}

// WinHTTP's answer as a proxy script writes it ("PROXY a:8080;SOCKS5 b:1080;DIRECT"), UTF-8, malloc'ed.
static char *comma_pac_text(const WINHTTP_PROXY_RESULT *r, int64_t *out_len) {
    size_t cap = 1;
    for (DWORD i = 0; i < r->cEntries; i++) cap += 32 + (r->pEntries[i].pwszProxy ? wcslen(r->pEntries[i].pwszProxy) * 3 : 0);
    char *out = (char *)malloc(cap);
    if (!out) return NULL;
    size_t at = 0;
    out[0] = 0;
    for (DWORD i = 0; i < r->cEntries; i++) {
        const WINHTTP_PROXY_RESULT_ENTRY *e = &r->pEntries[i];
        int n = 0;
        if (!e->fProxy || e->fBypass) {
            n = snprintf(out + at, cap - at, "DIRECT;");
        } else if (e->pwszProxy) {
            int64_t hl = 0;
            char *host = narrow(e->pwszProxy, &hl);
            if (!host) continue;
            const char *kind = e->ProxyScheme == INTERNET_SCHEME_SOCKS ? "SOCKS5" : e->ProxyScheme == INTERNET_SCHEME_HTTPS ? "HTTPS" : "PROXY";
            int bare6 = strchr(host, ':') != NULL && host[0] != '[';
            n = snprintf(out + at, cap - at, e->ProxyPort ? "%s %s%s%s:%u;" : "%s %s%s%s;", kind, bare6 ? "[" : "", host, bare6 ? "]" : "", (unsigned)e->ProxyPort);
            free(host);
        }
        if (n < 0 || (size_t)n >= cap - at) { free(out); return NULL; }
        at += (size_t)n;
    }
    *out_len = (int64_t)at;
    return out;
}

// Runs the proxy script at `script` ("" for the one the network names: WPAD by DHCP, then DNS) for `target`, within
// `timeout_ms`: its answer, or *out_len -2 when there is no such script to be had (none on this network, or its address
// does not give it), whatever the target, or -1 for any other failure: the script's own, for this target, or the time.
// A script that asks who is there gets the signed-in user's Windows credentials only after it refused a request without
// them (Microsoft's own order for WinHTTP).
void *comma_pac_proxies(const char *target, const char *script, int32_t timeout_ms, int64_t *out_len) {
    *out_len = -1;
    comma_winhttp_ready();
    if (!comma_winhttp.session || timeout_ms <= 0) return NULL;
    wchar_t *url = wide(target), *at = script[0] ? wide(script) : NULL;
    char *out = NULL;
    ULONGLONG until = GetTickCount64() + (ULONGLONG)timeout_ms;
    for (int login = 0; login < 2 && url && (at || !script[0]); login++) {
        ULONGLONG now = GetTickCount64();
        if (now >= until) break;
        WINHTTP_AUTOPROXY_OPTIONS opts;
        memset(&opts, 0, sizeof opts);
        if (at) {
            opts.dwFlags = WINHTTP_AUTOPROXY_CONFIG_URL;
            opts.lpszAutoConfigUrl = at;
        } else {
            opts.dwFlags = WINHTTP_AUTOPROXY_AUTO_DETECT;
            opts.dwAutoDetectFlags = WINHTTP_AUTO_DETECT_TYPE_DHCP | WINHTTP_AUTO_DETECT_TYPE_DNS_A;
        }
        opts.fAutoLogonIfChallenged = login ? TRUE : FALSE;
        comma_pac_run *run = (comma_pac_run *)calloc(1, sizeof *run);
        if (!run) break;
        run->left = 2;
        run->done = CreateEventW(NULL, TRUE, FALSE, NULL);
        HINTERNET resolver = NULL;
        if (!run->done || comma_winhttp.create_resolver(comma_winhttp.session, &resolver) != ERROR_SUCCESS) {
            if (run->done) CloseHandle(run->done);
            free(run);
            break;
        }
        DWORD error = comma_winhttp.proxy_for_url(resolver, url, &opts, (DWORD_PTR)run);
        if (error != ERROR_IO_PENDING) {
            // (refused at once: no answer comes for it)
            comma_pac_leave(run);
        } else if (WaitForSingleObject(run->done, (DWORD)(until - now)) == WAIT_OBJECT_0) {
            error = run->error;
            if (error == ERROR_SUCCESS) {
                WINHTTP_PROXY_RESULT r;
                memset(&r, 0, sizeof r);
                if (comma_winhttp.result(resolver, &r) == ERROR_SUCCESS) {
                    out = comma_pac_text(&r, out_len);
                    comma_winhttp.free_result(&r);
                }
            }
        }
        // (closing it ends a run still under way)
        comma_winhttp.close(resolver);
        comma_pac_leave(run);
        if (error == ERROR_WINHTTP_AUTODETECTION_FAILED || error == ERROR_WINHTTP_UNABLE_TO_DOWNLOAD_SCRIPT) *out_len = -2;
        if (error != ERROR_WINHTTP_LOGIN_FAILURE) break;
    }
    free(url);
    free(at);
    return out;
}
#endif
