// Holds an open directory descriptor on Claude Code's mkdir refresh lock so
// the OS cannot reuse the inode while the previous owner still holds it, and
// verifies (dev, ino) before touching mtime or removing the directory.
// Ported from AFK-surf/monoid@23b5d2bc9d8927dc2e229cc7159868c3426313c6
// (pion/station-host/host_sessions/native/refresh_lock.c).
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <stdint.h>
#include <stdlib.h>
#include <wchar.h>

static wchar_t *rl_utf8_to_wide(const char *s) {
    if (!s || !s[0]) return NULL;
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (n <= 0) return NULL;
    wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) <= 0) {
        free(w);
        return NULL;
    }
    return w;
}

static int rl_same_handle_path(HANDLE h, const wchar_t *wpath) {
    BY_HANDLE_FILE_INFORMATION held, cur;
    if (!GetFileInformationByHandle(h, &held)) return 0;
    HANDLE ch = CreateFileW(
        wpath,
        FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
        NULL);
    if (ch == INVALID_HANDLE_VALUE) return 0;
    int same = GetFileInformationByHandle(ch, &cur) &&
        held.dwVolumeSerialNumber == cur.dwVolumeSerialNumber &&
        held.nFileIndexHigh == cur.nFileIndexHigh &&
        held.nFileIndexLow == cur.nFileIndexLow;
    CloseHandle(ch);
    return same;
}

int64_t host_refresh_lock_open(const char *path) {
    wchar_t *wpath = rl_utf8_to_wide(path);
    if (!wpath) return -1;
    HANDLE h = CreateFileW(
        wpath,
        FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
        NULL);
    free(wpath);
    if (h == INVALID_HANDLE_VALUE) return -1;
    BY_HANDLE_FILE_INFORMATION info;
    if (!GetFileInformationByHandle(h, &info) ||
        (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
        (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
        CloseHandle(h);
        return -1;
    }
    return (int64_t)(intptr_t)h;
}

int host_refresh_lock_touch(int64_t handle, const char *path) {
    if (handle < 0) return 0;
    wchar_t *wpath = rl_utf8_to_wide(path);
    if (!wpath) return 0;
    HANDLE h = (HANDLE)(intptr_t)handle;
    int ok = 0;
    if (rl_same_handle_path(h, wpath)) {
        FILETIME ft;
        GetSystemTimeAsFileTime(&ft);
        ok = SetFileTime(h, NULL, NULL, &ft) ? 1 : 0;
    }
    free(wpath);
    return ok;
}

int host_refresh_lock_release(int64_t handle, const char *path) {
    if (handle < 0) return 0;
    HANDLE h = (HANDLE)(intptr_t)handle;
    int removed = 0;
    wchar_t *wpath = rl_utf8_to_wide(path);
    if (wpath) {
        if (rl_same_handle_path(h, wpath)) {
            removed = RemoveDirectoryW(wpath) ? 1 : 0;
        }
        free(wpath);
    }
    CloseHandle(h);
    return removed;
}
#else
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#elif !defined(__APPLE__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#include <fcntl.h>
#include <stdint.h>
#include <sys/stat.h>
#include <unistd.h>

static int rl_same_fd_path(int fd, const char *path) {
    struct stat held, cur;
    if (fstat(fd, &held) != 0) return 0;
    if (lstat(path, &cur) != 0) return 0;
    return held.st_dev == cur.st_dev && held.st_ino == cur.st_ino;
}

int64_t host_refresh_lock_open(const char *path) {
    if (!path || !path[0]) return -1;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    return fd < 0 ? -1 : (int64_t)fd;
}

int host_refresh_lock_touch(int64_t handle, const char *path) {
    if (handle < 0 || !path || !path[0]) return 0;
    int fd = (int)handle;
    if (!rl_same_fd_path(fd, path)) return 0;
    return futimens(fd, NULL) == 0 ? 1 : 0;
}

int host_refresh_lock_release(int64_t handle, const char *path) {
    if (handle < 0) return 0;
    int fd = (int)handle;
    int removed = 0;
    if (path && path[0] && rl_same_fd_path(fd, path)) {
        removed = (rmdir(path) == 0) ? 1 : 0;
    }
    close(fd);
    return removed;
}
#endif
