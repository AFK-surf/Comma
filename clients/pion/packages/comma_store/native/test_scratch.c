// Test-only filesystem helpers for comma_store unit tests (`[link.test]`, never linked into production binaries).
#include <stdint.h>
#include <stdlib.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

static wchar_t *test_wide(const char *s) {
    if (!s || !*s) return NULL;
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (n <= 0) return NULL;
    wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
    if (w && MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) != n) {
        free(w);
        return NULL;
    }
    return w;
}

int64_t comma_store_test_pid(void) {
    return (int64_t)GetCurrentProcessId();
}

int32_t comma_store_test_mkdir_exclusive(const char *path) {
    wchar_t *w = test_wide(path);
    if (!w) return -1;
    BOOL ok = CreateDirectoryW(w, NULL);
    DWORD e = ok ? 0 : GetLastError();
    free(w);
    if (ok) return 0;
    return e == ERROR_ALREADY_EXISTS ? 1 : -1;
}

int32_t comma_store_test_unlink(const char *path) {
    wchar_t *w = test_wide(path);
    if (!w) return -1;
    BOOL ok = DeleteFileW(w);
    DWORD e = ok ? 0 : GetLastError();
    free(w);
    return (ok || e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) ? 0 : -1;
}

int32_t comma_store_test_rmdir(const char *path) {
    wchar_t *w = test_wide(path);
    if (!w) return -1;
    BOOL ok = RemoveDirectoryW(w);
    DWORD e = ok ? 0 : GetLastError();
    free(w);
    return (ok || e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) ? 0 : -1;
}
#else
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>

int64_t comma_store_test_pid(void) {
    return (int64_t)getpid();
}

int32_t comma_store_test_mkdir_exclusive(const char *path) {
    if (!path || !*path) return -1;
    if (mkdir(path, 0700) == 0) return 0;
    return errno == EEXIST ? 1 : -1;
}

int32_t comma_store_test_unlink(const char *path) {
    if (!path || !*path) return -1;
    return (unlink(path) == 0 || errno == ENOENT) ? 0 : -1;
}

int32_t comma_store_test_rmdir(const char *path) {
    if (!path || !*path) return -1;
    return (rmdir(path) == 0 || errno == ENOENT) ? 0 : -1;
}
#endif
