// Windows: the device's secrets, its randomness and the program's own path.
// A secret is one file per key, as on Linux (secret_posix.c), but its bytes are sealed with DPAPI for the signed-in
// user (CryptProtectData, CRYPTPROTECT_UI_FORBIDDEN): another account, or the file taken to another machine, cannot open
// it. Written atomically (a temp file beside it, flushed, then moved over it). Paths are UTF-8 (`/` or `\`).
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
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

// The secret (malloc'ed) and its length; -1 when there is none, -2 when it cannot be read or does not open (another
// user's, another machine's, or damaged): the caller treats that as an unreadable store, never as an empty one.
void *comma_secret_file_read(const char *path, int64_t *out_len) {
    int64_t n = 0;
    unsigned char *sealed = (unsigned char *)read_all(path, &n);
    if (!sealed) { *out_len = n; return NULL; }
    *out_len = -2;
    DATA_BLOB in = { (DWORD)n, sealed };
    DATA_BLOB ent = { (DWORD)(sizeof COMMA_DPAPI_ENTROPY - 1), (BYTE *)COMMA_DPAPI_ENTROPY };
    DATA_BLOB out = { 0, NULL };
    BOOL ok = CryptUnprotectData(&in, NULL, &ent, NULL, NULL, CRYPTPROTECT_UI_FORBIDDEN, &out);
    free(sealed);
    if (!ok) return NULL;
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

// The signed-in user's proxy settings (Internet Options, WinHttpGetIEProxyConfigForCurrentUser; winhttp.dll loaded
// when asked, so nothing more is linked): "proxy\t<ProxyServer>\nbypass\t<ProxyOverride>\n", UTF-8, malloc'ed;
// *out_len -1 when no proxy is set (or the settings cannot be read). An automatic configuration script (PAC) is not
// read here.
typedef struct {
    BOOL fAutoDetect;
    LPWSTR lpszAutoConfigUrl;
    LPWSTR lpszProxy;
    LPWSTR lpszProxyBypass;
} comma_ie_proxy_config;
typedef BOOL(WINAPI *comma_ie_proxy_fn)(comma_ie_proxy_config *);

void *comma_system_proxy(int64_t *out_len) {
    *out_len = -1;
    HMODULE lib = LoadLibraryW(L"winhttp.dll");
    if (!lib) return NULL;
    comma_ie_proxy_fn get = (comma_ie_proxy_fn)(void *)GetProcAddress(lib, "WinHttpGetIEProxyConfigForCurrentUser");
    comma_ie_proxy_config c;
    memset(&c, 0, sizeof c);
    char *out = NULL;
    if (get && get(&c) && c.lpszProxy && c.lpszProxy[0]) {
        int64_t pl = 0, bl = 0;
        char *proxy = narrow(c.lpszProxy, &pl);
        char *bypass = c.lpszProxyBypass ? narrow(c.lpszProxyBypass, &bl) : NULL;
        if (proxy) {
            size_t cap = (size_t)pl + (size_t)bl + 32;
            out = (char *)malloc(cap);
            if (out) {
                int n = snprintf(out, cap, "proxy\t%s\nbypass\t%s\n", proxy, bypass ? bypass : "");
                if (n > 0) *out_len = (int64_t)n; else { free(out); out = NULL; }
            }
        }
        free(proxy);
        free(bypass);
    }
    if (c.lpszAutoConfigUrl) GlobalFree(c.lpszAutoConfigUrl);
    if (c.lpszProxy) GlobalFree(c.lpszProxy);
    if (c.lpszProxyBypass) GlobalFree(c.lpszProxyBypass);
    FreeLibrary(lib);
    return out;
}
#endif
