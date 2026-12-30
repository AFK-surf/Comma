// Direct C11 FFI bridge to the `sqlite3_*` symbols exported by `libstillfail_shell.a`
// (matching station/mb/src/sql/sql.c without JSON serialization overhead).
// Uses generation-validated private handle tables so Pion value copies cannot cause
// use-after-free or double-free on `close` / `finalize`.
//
// A handle is looked up with no lock (`lookup_db`, `lookup_stmt`: every step, bind and column read); only what changes
// a table takes `g_table_lock` (`stq_open`, `stq_close`, `stq_let_go`, `stq_take_over`, `stq_prepare`, `stq_finalize`,
// and `stq_table_use` reading its counts). What makes that safe: a connection and its statements are used, finalized and closed only by the thread
// holding them (sql_db's `Db`, which is not `Send` and crosses threads only by `move`), so no other thread writes the
// slot of a live handle; and a slot's generation only grows (bumped as it is closed and again as it is taken), so a
// handle closed by its holder, looked up again while another thread takes the slot, reads a generation not its own and
// gets NULL, never the new pointer. The slots' fields are atomics, so those unlocked reads are no data race
// (`station_sqlite_test.c` runs both races under TSan; `scripts/sqlite-table-lock.py` keeps the lock off the lookups).
// An idle connection changes holder one way: `stq_let_go`, which ends its handle and gives a new one, then
// `stq_take_over` on the next holder's thread, the new handle passed between them under a lock (sql_db's `reuse.pion`).
// At this layer a handle is a plain integer any thread can copy, so the one holder thread is the callers' to keep: the
// test builds (`-DSTQ_OWNER_CHECK`, every build of `station_sqlite_test.c`) note the thread that opened or prepared each
// slot and stop any other thread looking it up.

#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE) && !defined(__APPLE__)
#define _POSIX_C_SOURCE 200809L // clock_gettime under -std=c11
#endif

#include "station_sqlite.h"

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
typedef SRWLOCK stq_lock_t;
#define STQ_LOCK_INIT SRWLOCK_INIT
static void stq_lock(stq_lock_t *l) { AcquireSRWLockExclusive(l); }
static void stq_unlock(stq_lock_t *l) { ReleaseSRWLockExclusive(l); }
#else
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
typedef pthread_mutex_t stq_lock_t;
#define STQ_LOCK_INIT PTHREAD_MUTEX_INITIALIZER
static void stq_lock(stq_lock_t *l) { pthread_mutex_lock(l); }
static void stq_unlock(stq_lock_t *l) { pthread_mutex_unlock(l); }
#endif

int32_t stq_file_id(const char *path, int64_t *out_dev, int64_t *out_ino) {
#ifdef _WIN32
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!n) return 0;
    WCHAR *wide = malloc((size_t)n * sizeof(*wide));
    if (!wide) return 0;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, n)) {
        free(wide);
        return 0;
    }
    HANDLE h = CreateFileW(wide, FILE_READ_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    free(wide);
    if (h == INVALID_HANDLE_VALUE) return 0;
    BY_HANDLE_FILE_INFORMATION info;
    BOOL ok = GetFileInformationByHandle(h, &info);
    CloseHandle(h);
    if (!ok || (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) return 0;
    uint64_t ino = ((uint64_t)info.nFileIndexHigh << 32) | info.nFileIndexLow;
    if (!ino) return 0;
    *out_dev = info.dwVolumeSerialNumber;
    *out_ino = (int64_t)ino;
#else
    struct stat st;
    if (stat(path, &st) || !S_ISREG(st.st_mode) || !st.st_ino) return 0;
    *out_dev = (int64_t)st.st_dev;
    *out_ino = (int64_t)st.st_ino;
#endif
    return 1;
}

int32_t stq_file_stat(const char *path, int64_t *out_dev, int64_t *out_ino, int64_t *out_size, int64_t *out_mtime_ns) {
    if (!path || !path[0] || !out_dev || !out_ino || !out_size || !out_mtime_ns) return 0;
#ifdef _WIN32
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!n) return 0;
    WCHAR *wide = malloc((size_t)n * sizeof(*wide));
    if (!wide) return 0;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, n)) {
        free(wide);
        return 0;
    }
    HANDLE h = CreateFileW(wide, FILE_READ_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    free(wide);
    if (h == INVALID_HANDLE_VALUE) return 0;
    BY_HANDLE_FILE_INFORMATION info;
    BOOL ok = GetFileInformationByHandle(h, &info);
    CloseHandle(h);
    if (!ok || (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) return 0;
    uint64_t ino = ((uint64_t)info.nFileIndexHigh << 32) | info.nFileIndexLow;
    if (!ino) return 0;
    uint64_t sz = ((uint64_t)info.nFileSizeHigh << 32) | info.nFileSizeLow;
    uint64_t ft = ((uint64_t)info.ftLastWriteTime.dwHighDateTime << 32) | info.ftLastWriteTime.dwLowDateTime;
    /* Windows FILETIME is 100ns ticks since 1601-01-01; convert to Unix ns. */
    const uint64_t k_epoch_diff = 116444736000000000ULL;
    int64_t mtime_ns = (ft >= k_epoch_diff) ? (int64_t)((ft - k_epoch_diff) * 100ULL) : 0;
    *out_dev = (int64_t)info.dwVolumeSerialNumber;
    *out_ino = (int64_t)ino;
    *out_size = (int64_t)sz;
    *out_mtime_ns = mtime_ns;
#else
    struct stat st;
    if (stat(path, &st) || !S_ISREG(st.st_mode) || !st.st_ino) return 0;
    *out_dev = (int64_t)st.st_dev;
    *out_ino = (int64_t)st.st_ino;
    *out_size = (int64_t)st.st_size;
#if defined(__APPLE__)
    *out_mtime_ns = (int64_t)st.st_mtimespec.tv_sec * 1000000000LL + (int64_t)st.st_mtimespec.tv_nsec;
#else
    *out_mtime_ns = (int64_t)st.st_mtim.tv_sec * 1000000000LL + (int64_t)st.st_mtim.tv_nsec;
#endif
#endif
    return 1;
}

int32_t stq_unlink_file(const char *path) {
    if (!path || !path[0]) return 0;
#ifdef _WIN32
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!n) return 0;
    WCHAR *wide = malloc((size_t)n * sizeof(*wide));
    if (!wide) return 0;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, n)) {
        free(wide);
        return 0;
    }
    BOOL ok = DeleteFileW(wide);
    DWORD err = ok ? 0 : GetLastError();
    free(wide);
    return (ok || err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? 1 : 0;
#else
    if (unlink(path) == 0 || errno == ENOENT) return 1;
    return 0;
#endif
}

int32_t stq_fsync_file(const char *path) {
    if (!path || !path[0]) return 0;
#ifdef _WIN32
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!n) return 0;
    WCHAR *wide = (WCHAR *)malloc((size_t)n * sizeof(*wide));
    if (!wide) return 0;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, n)) {
        free(wide);
        return 0;
    }
    HANDLE h = CreateFileW(wide, GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    free(wide);
    if (h == INVALID_HANDLE_VALUE) return 0;
    BOOL ok = FlushFileBuffers(h);
    CloseHandle(h);
    return ok ? 1 : 0;
#else
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    int ok = (fsync(fd) == 0) ? 1 : 0;
    if (close(fd) != 0) ok = 0;
    return ok;
#endif
}

int32_t stq_read_small_file(const char *path, uint8_t *buf, int32_t cap) {
    if (!path || !path[0] || !buf || cap <= 0) return -1;
#ifdef _WIN32
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!n) return -1;
    WCHAR *wide = malloc((size_t)n * sizeof(*wide));
    if (!wide) return -1;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, n)) {
        free(wide);
        return -1;
    }
    HANDLE h = CreateFileW(wide, GENERIC_READ,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    free(wide);
    if (h == INVALID_HANDLE_VALUE) return -1;
    int32_t total = 0;
    for (;;) {
        DWORD want = (DWORD)(cap - total);
        if (want == 0) {
            uint8_t extra = 0;
            DWORD got = 0;
            BOOL ok = ReadFile(h, &extra, 1, &got, NULL);
            CloseHandle(h);
            return (ok && got == 0) ? total : -1;
        }
        DWORD got = 0;
        if (!ReadFile(h, buf + total, want, &got, NULL)) {
            CloseHandle(h);
            return -1;
        }
        if (got == 0) {
            CloseHandle(h);
            return total;
        }
        total += (int32_t)got;
    }
#else
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size > (off_t)cap) {
        close(fd);
        return -1;
    }
    int32_t total = 0;
    while (total < cap) {
        ssize_t r = read(fd, buf + total, (size_t)(cap - total));
        if (r < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (r == 0) {
            close(fd);
            return total;
        }
        total += (int32_t)r;
    }
    uint8_t extra = 0;
    ssize_t r = read(fd, &extra, 1);
    close(fd);
    return (r == 0) ? total : -1;
#endif
}

int32_t stq_write_file_atomic(const char *path, const uint8_t *buf, int32_t len) {
    if (!path || !path[0] || (!buf && len > 0) || len < 0) return 0;
    static uint64_t s_seq = 0;
    uint64_t seq = 0;
    static stq_lock_t s_lock = STQ_LOCK_INIT;
    stq_lock(&s_lock);
    seq = ++s_seq;
    stq_unlock(&s_lock);
    size_t plen = strlen(path);
    size_t tcap = plen + 64;
    char *tmp = (char *)malloc(tcap);
    if (!tmp) return 0;
#ifdef _WIN32
    snprintf(tmp, tcap, "%s.tmp.%lu.%llu", path, (unsigned long)GetCurrentProcessId(), (unsigned long long)seq);
    int nw = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, tmp, -1, NULL, 0);
    int np = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!nw || !np) { free(tmp); return 0; }
    WCHAR *wtmp = (WCHAR *)malloc((size_t)nw * sizeof(*wtmp));
    WCHAR *wpath = (WCHAR *)malloc((size_t)np * sizeof(*wpath));
    if (!wtmp || !wpath) { free(wtmp); free(wpath); free(tmp); return 0; }
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, tmp, -1, wtmp, nw);
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wpath, np);
    HANDLE h = CreateFileW(wtmp, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) { free(wtmp); free(wpath); free(tmp); return 0; }
    int32_t written = 0;
    int ok = 1;
    while (written < len) {
        DWORD put = 0;
        if (!WriteFile(h, buf + written, (DWORD)(len - written), &put, NULL) || put == 0) {
            ok = 0;
            break;
        }
        written += (int32_t)put;
    }
    if (ok && !FlushFileBuffers(h)) ok = 0;
    CloseHandle(h);
    if (ok) ok = MoveFileExW(wtmp, wpath, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) ? 1 : 0;
    if (!ok) DeleteFileW(wtmp);
    free(wtmp); free(wpath); free(tmp);
    return ok;
#else
    snprintf(tmp, tcap, "%s.tmp.%ld.%llu", path, (long)getpid(), (unsigned long long)seq);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) { free(tmp); return 0; } /* nosem: c.lang.security.double-free -- #else branch of #ifdef _WIN32; Windows frees are mutually exclusive */
    int32_t written = 0;
    int ok = 1;
    while (written < len) {
        ssize_t w = write(fd, buf + written, (size_t)(len - written));
        if (w < 0) {
            if (errno == EINTR) continue;
            ok = 0;
            break;
        }
        written += (int32_t)w;
    }
    if (ok && fsync(fd) != 0) ok = 0;
    if (close(fd) != 0) ok = 0;
    if (ok && rename(tmp, path) != 0) ok = 0;
    if (!ok) unlink(tmp);
    free(tmp); /* nosem: c.lang.security.double-free -- #else branch of #ifdef _WIN32; early return on fd < 0 prevents double free */
    return ok;
#endif
}

static int stq_read_head_exact(const char *path, uint8_t *buf, size_t len) {
#ifdef _WIN32
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!n) return 0;
    WCHAR *wide = malloc((size_t)n * sizeof(*wide));
    if (!wide) return 0;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, n)) {
        free(wide);
        return 0;
    }
    HANDLE h = CreateFileW(wide, GENERIC_READ,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    free(wide);
    if (h == INVALID_HANDLE_VALUE) return 0;
    size_t got = 0;
    while (got < len) {
        DWORD chunk = 0;
        if (!ReadFile(h, buf + got, (DWORD)(len - got), &chunk, NULL) || chunk == 0) {
            CloseHandle(h);
            return 0;
        }
        got += (size_t)chunk;
    }
    CloseHandle(h);
    return 1;
#else
    int flags = O_RDONLY;
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    int fd = open(path, flags);
    if (fd < 0) return 0;
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, buf + got, len - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return 0;
        }
        if (n == 0) {
            close(fd);
            return 0;
        }
        got += (size_t)n;
    }
    close(fd);
    return 1;
#endif
}

static uint32_t stq_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

#ifndef _WIN32
// POSIX fcntl(F_SETLK) locks are process-wide per inode: closing ANY fd to an inode
// drops every lock SQLite holds on that inode (.db or .db-shm), causing SIGBUS in
// walFindFrame when another connection truncates -shm. Track open stq_open() handles
// per (dev, ino) under a leaf mutex (never nested with g_table_lock) and read via
// cached O_RDONLY fds + pread(), closing them only after open_dbs reaches 0.
typedef struct stq_stamp_inode {
    dev_t dev;
    ino_t ino;
    uint32_t open_dbs;
    int db_fd;
    int shm_fd;
    dev_t shm_dev;
    ino_t shm_ino;
    int *retired_fds;
    size_t retired_len;
    size_t retired_cap;
} stq_stamp_inode_t;

static stq_lock_t g_stamp_lock = STQ_LOCK_INIT;
static int32_t g_stamp_opening = 0;
static stq_stamp_inode_t *g_stamp_inodes = NULL;
static size_t g_stamp_len = 0;
static size_t g_stamp_cap = 0;

static int stq_stamp_path_eligible(const char *path) {
    return path != NULL && path[0] != '\0' && strcmp(path, ":memory:") != 0 && strncmp(path, "file:", 5u) != 0;
}

static int stq_stamp_stat_reg(const char *path, dev_t *out_dev, ino_t *out_ino) {
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_ino == 0) {
        return 0;
    }
    *out_dev = st.st_dev;
    *out_ino = st.st_ino;
    return 1;
}

static size_t stq_stamp_find_locked(dev_t dev, ino_t ino) {
    for (size_t i = 0; i < g_stamp_len; i++) {
        if (g_stamp_inodes[i].dev == dev && g_stamp_inodes[i].ino == ino) {
            return i;
        }
    }
    return (size_t)-1;
}

static int stq_stamp_acquire_locked(dev_t dev, ino_t ino) {
    size_t idx = stq_stamp_find_locked(dev, ino);
    if (idx != (size_t)-1) {
        g_stamp_inodes[idx].open_dbs++;
        return 1;
    }
    if (g_stamp_len == g_stamp_cap) {
        size_t next_cap = g_stamp_cap == 0u ? 16u : g_stamp_cap * 2u;
        stq_stamp_inode_t *next = (stq_stamp_inode_t *)realloc(g_stamp_inodes, next_cap * sizeof(*next));
        if (next == NULL) {
            return 0;
        }
        g_stamp_inodes = next;
        g_stamp_cap = next_cap;
    }
    stq_stamp_inode_t *e = &g_stamp_inodes[g_stamp_len++];
    e->dev = dev;
    e->ino = ino;
    e->open_dbs = 1u;
    e->db_fd = -1;
    e->shm_fd = -1;
    e->shm_dev = 0;
    e->shm_ino = 0;
    e->retired_fds = NULL;
    e->retired_len = 0u;
    e->retired_cap = 0u;
    return 1;
}

static int stq_stamp_retire_fd_locked(stq_stamp_inode_t *e, int fd) {
    if (fd < 0) {
        return 1;
    }
    if (e->retired_len == e->retired_cap) {
        size_t next_cap = e->retired_cap == 0u ? 4u : e->retired_cap * 2u;
        int *next = (int *)realloc(e->retired_fds, next_cap * sizeof(*next));
        if (next == NULL) {
            return 0;
        }
        e->retired_fds = next;
        e->retired_cap = next_cap;
    }
    e->retired_fds[e->retired_len++] = fd;
    return 1;
}

static void stq_stamp_release_locked(dev_t dev, ino_t ino) {
    size_t idx = stq_stamp_find_locked(dev, ino);
    if (idx == (size_t)-1) {
        return;
    }
    stq_stamp_inode_t *e = &g_stamp_inodes[idx];
    if (e->open_dbs > 1u) {
        e->open_dbs--;
        return;
    }
    if (e->db_fd >= 0) {
        close(e->db_fd);
    }
    if (e->shm_fd >= 0) {
        close(e->shm_fd);
    }
    for (size_t i = 0; i < e->retired_len; i++) {
        if (e->retired_fds[i] >= 0) {
            close(e->retired_fds[i]);
        }
    }
    free(e->retired_fds);
    g_stamp_len--;
    if (idx < g_stamp_len) {
        g_stamp_inodes[idx] = g_stamp_inodes[g_stamp_len];
    }
}

static int stq_open_ro_cloexec(const char *path) {
    int flags = O_RDONLY;
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    return open(path, flags);
}

static int stq_pread_head_exact(int fd, uint8_t *buf, size_t len) {
    size_t got = 0u;
    while (got < len) {
        ssize_t n = pread(fd, buf + got, len - got, (off_t)got);
        if (n < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (n == 0) {
            return 0;
        }
        got += (size_t)n;
    }
    return 1;
}
#endif

static int stq_decode_file_stamp(
    int mode,
    const uint8_t hdr[100],
    const uint8_t shm[96],
    int64_t *out_w0,
    int64_t *out_w1,
    int64_t *out_w2,
    int64_t *out_w3
) {
    if (mode == 1) {
        uint32_t change = stq_be32(hdr + 24);
        uint32_t db_size = stq_be32(hdr + 28);
        uint32_t fl_trunk = stq_be32(hdr + 32);
        uint32_t fl_cnt = stq_be32(hdr + 36);
        uint32_t schema_cookie = stq_be32(hdr + 40);
        *out_w0 = (int64_t)((1ULL << 32) | (uint64_t)change);
        *out_w1 = (int64_t)(((uint64_t)db_size << 32) | (uint64_t)schema_cookie);
        *out_w2 = (int64_t)(((uint64_t)fl_trunk << 32) | (uint64_t)fl_cnt);
        *out_w3 = 0;
        return 1;
    }
    if (mode == 2) {
        if (memcmp(shm, shm + 48, 48u) != 0) return 0;
        uint32_t i_version = 0, i_change = 0, mx_frame = 0, n_page = 0;
        uint32_t f_cksum0 = 0, f_cksum1 = 0, salt0 = 0, salt1 = 0;
        uint16_t sz_page = 0;
        memcpy(&i_version, shm + 0, 4u);
        memcpy(&i_change, shm + 8, 4u);
        uint8_t is_init = shm[12];
        uint8_t big_end_cksum = shm[13];
        memcpy(&sz_page, shm + 14, 2u);
        memcpy(&mx_frame, shm + 16, 4u);
        memcpy(&n_page, shm + 20, 4u);
        memcpy(&f_cksum0, shm + 24, 4u);
        memcpy(&f_cksum1, shm + 28, 4u);
        memcpy(&salt0, shm + 32, 4u);
        memcpy(&salt1, shm + 36, 4u);
        if (i_version != 3007000u || is_init != 1u || big_end_cksum > 1u || sz_page == 0u) {
            return 0;
        }
        *out_w0 = (int64_t)((2ULL << 32) | (uint64_t)i_change);
        *out_w1 = (int64_t)(((uint64_t)mx_frame << 32) | (uint64_t)n_page);
        *out_w2 = (int64_t)(((uint64_t)f_cksum0 << 32) | (uint64_t)f_cksum1);
        *out_w3 = (int64_t)(((uint64_t)salt0 << 32) | (uint64_t)salt1);
        return 1;
    }
    return 0;
}

int32_t stq_file_stamp(const char *path, int64_t *out_w0, int64_t *out_w1, int64_t *out_w2, int64_t *out_w3) {
    if (path == NULL || path[0] == '\0' || out_w0 == NULL || out_w1 == NULL || out_w2 == NULL || out_w3 == NULL) {
        return 0;
    }
    static const char k_magic[16] = "SQLite format 3";
    uint8_t hdr[100];
    uint8_t shm[96];
    int mode = 0;

#ifdef _WIN32
    if (!stq_read_head_exact(path, hdr, sizeof(hdr))) {
        return 0;
    }
    if (memcmp(hdr, k_magic, sizeof(k_magic)) != 0) {
        return 0;
    }
    uint8_t write_ver = hdr[18];
    uint8_t read_ver = hdr[19];
    if (write_ver == 1u && read_ver == 1u) {
        mode = 1;
    } else if (write_ver == 2u && read_ver == 2u) {
        size_t plen = strlen(path);
        char stack_shm[512];
        char *shm_path = stack_shm;
        int heap_shm = 0;
        if (plen + 5u > sizeof(stack_shm)) {
            shm_path = (char *)malloc(plen + 5u);
            if (shm_path == NULL) return 0;
            heap_shm = 1;
        }
        memcpy(shm_path, path, plen);
        memcpy(shm_path + plen, "-shm", 5u);
        int ok = stq_read_head_exact(shm_path, shm, sizeof(shm));
        if (heap_shm) free(shm_path);
        if (!ok) return 0;
        mode = 2;
    } else {
        return 0;
    }
#else
    dev_t db_dev = 0;
    ino_t db_ino = 0;
    if (!stq_stamp_stat_reg(path, &db_dev, &db_ino)) {
        return 0;
    }
    size_t plen = strlen(path);
    char stack_shm[512];
    char *shm_path = stack_shm;
    int heap_shm = 0;
    if (plen + 5u > sizeof(stack_shm)) {
        shm_path = (char *)malloc(plen + 5u);
        if (shm_path == NULL) return 0;
        heap_shm = 1;
    }
    memcpy(shm_path, path, plen);
    memcpy(shm_path + plen, "-shm", 5u);

    stq_lock(&g_stamp_lock);
    size_t idx = stq_stamp_find_locked(db_dev, db_ino);
    if (idx != (size_t)-1 && g_stamp_inodes[idx].open_dbs > 0u) {
        stq_stamp_inode_t *e = &g_stamp_inodes[idx];
        if (e->db_fd < 0) {
            int fd = stq_open_ro_cloexec(path);
            if (fd >= 0) {
                struct stat fst;
                if (fstat(fd, &fst) == 0 && S_ISREG(fst.st_mode) && fst.st_dev == db_dev && fst.st_ino == db_ino) {
                    e->db_fd = fd;
                } else {
                    (void)stq_stamp_retire_fd_locked(e, fd);
                }
            }
        }
        if (e->db_fd >= 0 && stq_pread_head_exact(e->db_fd, hdr, sizeof(hdr)) &&
            memcmp(hdr, k_magic, sizeof(k_magic)) == 0) {
            uint8_t write_ver = hdr[18];
            uint8_t read_ver = hdr[19];
            if (write_ver == 1u && read_ver == 1u) {
                mode = 1;
            } else if (write_ver == 2u && read_ver == 2u) {
                dev_t s_dev = 0;
                ino_t s_ino = 0;
                if (stq_stamp_stat_reg(shm_path, &s_dev, &s_ino)) {
                    int shm_ready = 1;
                    if (e->shm_fd < 0 || e->shm_dev != s_dev || e->shm_ino != s_ino) {
                        if (e->shm_fd >= 0) {
                            if (!stq_stamp_retire_fd_locked(e, e->shm_fd)) {
                                shm_ready = 0;
                            } else {
                                e->shm_fd = -1;
                                e->shm_dev = 0;
                                e->shm_ino = 0;
                            }
                        }
                        if (shm_ready) {
                            int sfd = stq_open_ro_cloexec(shm_path);
                            if (sfd >= 0) {
                                struct stat sfst;
                                if (fstat(sfd, &sfst) == 0 && S_ISREG(sfst.st_mode) &&
                                    sfst.st_dev == s_dev && sfst.st_ino == s_ino) {
                                    e->shm_fd = sfd;
                                    e->shm_dev = s_dev;
                                    e->shm_ino = s_ino;
                                } else {
                                    (void)stq_stamp_retire_fd_locked(e, sfd);
                                    shm_ready = 0;
                                }
                            } else {
                                shm_ready = 0;
                            }
                        }
                    }
                    if (shm_ready && e->shm_fd >= 0 && stq_pread_head_exact(e->shm_fd, shm, sizeof(shm))) {
                        mode = 2;
                    }
                }
            }
        }
    } else if (g_stamp_opening == 0) {
        if (stq_read_head_exact(path, hdr, sizeof(hdr)) && memcmp(hdr, k_magic, sizeof(k_magic)) == 0) {
            uint8_t write_ver = hdr[18];
            uint8_t read_ver = hdr[19];
            if (write_ver == 1u && read_ver == 1u) {
                mode = 1;
            } else if (write_ver == 2u && read_ver == 2u) {
                if (stq_read_head_exact(shm_path, shm, sizeof(shm))) {
                    mode = 2;
                }
            }
        }
    }
    stq_unlock(&g_stamp_lock);
    if (heap_shm) free(shm_path);
#endif
    return stq_decode_file_stamp(mode, hdr, shm, out_w0, out_w1, out_w2, out_w3);
}

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;

// An app (`sql_native`, `-DSTQ_USE_SF_SQLITE3`) calls the bundled SQLite under the names `libstillfail_shell` exports
// it by (client/shell/src/sqlite_ffi.rs): its `cdylib` exports no `sqlite3_*`, and a system `libsqlite3` in the same
// process never answers for these.
#ifdef STQ_USE_SF_SQLITE3
#define sqlite3_open_v2 sf_sqlite3_open_v2
#define sqlite3_close_v2 sf_sqlite3_close_v2
#define sqlite3_busy_timeout sf_sqlite3_busy_timeout
#define sqlite3_exec sf_sqlite3_exec
#define sqlite3_errmsg sf_sqlite3_errmsg
#define sqlite3_errcode sf_sqlite3_errcode
#define sqlite3_errstr sf_sqlite3_errstr
#define sqlite3_changes sf_sqlite3_changes
#define sqlite3_total_changes64 sf_sqlite3_total_changes64
#define sqlite3_get_autocommit sf_sqlite3_get_autocommit
#define sqlite3_wal_checkpoint_v2 sf_sqlite3_wal_checkpoint_v2
#define sqlite3_backup_init sf_sqlite3_backup_init
#define sqlite3_backup_step sf_sqlite3_backup_step
#define sqlite3_backup_finish sf_sqlite3_backup_finish
#define sqlite3_prepare_v2 sf_sqlite3_prepare_v2
#define sqlite3_finalize sf_sqlite3_finalize
#define sqlite3_reset sf_sqlite3_reset
#define sqlite3_clear_bindings sf_sqlite3_clear_bindings
#define sqlite3_step sf_sqlite3_step
#define sqlite3_stmt_readonly sf_sqlite3_stmt_readonly
#define sqlite3_stmt_status sf_sqlite3_stmt_status
#define sqlite3_progress_handler sf_sqlite3_progress_handler
#define sqlite3_busy_handler sf_sqlite3_busy_handler
#define sqlite3_db_status sf_sqlite3_db_status
#define sqlite3_bind_parameter_count sf_sqlite3_bind_parameter_count
#define sqlite3_bind_null sf_sqlite3_bind_null
#define sqlite3_bind_int64 sf_sqlite3_bind_int64
#define sqlite3_bind_double sf_sqlite3_bind_double
#define sqlite3_bind_text sf_sqlite3_bind_text
#define sqlite3_bind_blob sf_sqlite3_bind_blob
#define sqlite3_column_count sf_sqlite3_column_count
#define sqlite3_column_name sf_sqlite3_column_name
#define sqlite3_column_type sf_sqlite3_column_type
#define sqlite3_column_int64 sf_sqlite3_column_int64
#define sqlite3_column_double sf_sqlite3_column_double
#define sqlite3_column_text sf_sqlite3_column_text
#define sqlite3_column_blob sf_sqlite3_column_blob
#define sqlite3_column_bytes sf_sqlite3_column_bytes
#define sqlite3_libversion_number sf_sqlite3_libversion_number
#define sqlite3_vfs_find sf_sqlite3_vfs_find
#define sqlite3_wal_hook sf_sqlite3_wal_hook
#endif

extern int sqlite3_open_v2(const char *filename, sqlite3 **db, int flags, const char *vfs);
extern int sqlite3_close_v2(sqlite3 *db);
#ifndef STQ_USE_SF_SQLITE3
extern int sqlite3_db_config(sqlite3 *db, int op, ...);
#define STQ_SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE 1006
#define STQ_SQLITE_DBCONFIG_ENABLE_QPSG 1007
#endif
extern int sqlite3_busy_timeout(sqlite3 *db, int ms);
extern int sqlite3_exec(sqlite3 *db, const char *sql, void *callback, void *arg, char **errmsg);
extern const char *sqlite3_errmsg(sqlite3 *db);
extern int sqlite3_errcode(sqlite3 *db);
extern const char *sqlite3_errstr(int rc);
extern int sqlite3_changes(sqlite3 *db);
extern int64_t sqlite3_total_changes64(sqlite3 *db);
extern int sqlite3_get_autocommit(sqlite3 *db);
extern int sqlite3_wal_checkpoint_v2(sqlite3 *db, const char *zDb, int eMode, int *pnLog, int *pnCkpt);
typedef struct sqlite3_backup sqlite3_backup;
extern sqlite3_backup *sqlite3_backup_init(sqlite3 *dst, const char *dst_name, sqlite3 *src, const char *src_name);
extern int sqlite3_backup_step(sqlite3_backup *b, int pages);
extern int sqlite3_backup_finish(sqlite3_backup *b);
extern int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int bytes, sqlite3_stmt **stmt, const char **tail);
extern int sqlite3_finalize(sqlite3_stmt *stmt);
extern int sqlite3_reset(sqlite3_stmt *stmt);
extern int sqlite3_clear_bindings(sqlite3_stmt *stmt);
extern int sqlite3_step(sqlite3_stmt *stmt);
extern int sqlite3_stmt_readonly(sqlite3_stmt *stmt);
extern int sqlite3_stmt_status(sqlite3_stmt *stmt, int op, int resetFlg);
extern void sqlite3_progress_handler(sqlite3 *db, int n, int (*cb)(void *), void *arg);
extern int sqlite3_busy_handler(sqlite3 *db, int (*cb)(void *, int), void *arg);
extern int sqlite3_db_status(sqlite3 *db, int op, int *cur, int *hiwtr, int resetFlg);
#ifndef STQ_USE_SF_SQLITE3
// (an app's shell exports none of these: `stq_memory_*` sum the connections' own there (`stq_db_memory_used`), and a
// release runs `PRAGMA shrink_memory`)
extern int sqlite3_config(int, ...);
extern int64_t sqlite3_memory_used(void);
extern int64_t sqlite3_memory_highwater(int resetFlag);
extern int sqlite3_threadsafe(void);
extern sqlite3_stmt *sqlite3_next_stmt(sqlite3 *db, sqlite3_stmt *stmt);
extern int sqlite3_db_release_memory(sqlite3 *db);
#endif
extern int sqlite3_bind_parameter_count(sqlite3_stmt *stmt);
extern int sqlite3_bind_null(sqlite3_stmt *stmt, int i);
extern int sqlite3_bind_int64(sqlite3_stmt *stmt, int i, int64_t v);
extern int sqlite3_bind_double(sqlite3_stmt *stmt, int i, double v);
extern int sqlite3_bind_text(sqlite3_stmt *stmt, int i, const char *v, int n, void (*destructor)(void *));
extern int sqlite3_bind_blob(sqlite3_stmt *stmt, int i, const void *v, int n, void (*destructor)(void *));
extern int sqlite3_column_count(sqlite3_stmt *stmt);
extern const char *sqlite3_column_name(sqlite3_stmt *stmt, int i);
extern int sqlite3_column_type(sqlite3_stmt *stmt, int i);
extern int64_t sqlite3_column_int64(sqlite3_stmt *stmt, int i);
extern double sqlite3_column_double(sqlite3_stmt *stmt, int i);
extern const unsigned char *sqlite3_column_text(sqlite3_stmt *stmt, int i);
extern const void *sqlite3_column_blob(sqlite3_stmt *stmt, int i);
extern int sqlite3_column_bytes(sqlite3_stmt *stmt, int i);
extern int sqlite3_libversion_number(void);
extern void *sqlite3_vfs_find(const char *zVfsName);
extern void *sqlite3_wal_hook(sqlite3 *db, int (*cb)(void *, sqlite3 *, const char *, int), void *arg);

#define STQ_SQLITE_TRANSIENT ((void (*)(void *))-1)
#define STQ_SQLITE_NOMEM  7
#define STQ_SQLITE_MISUSE 21

#define STQ_MAX_DBS   256u
#define STQ_MAX_STMTS 4096u

#ifdef STQ_OWNER_CHECK
// (test builds: the thread holding a slot, and what is called where another one looks it up)
#ifdef _WIN32
typedef DWORD stq_tid_t;
static stq_tid_t stq_tid(void) { return GetCurrentThreadId(); }
static int stq_tid_same(stq_tid_t a, stq_tid_t b) { return a == b; }
#else
typedef pthread_t stq_tid_t;
static stq_tid_t stq_tid(void) { return pthread_self(); }
static int stq_tid_same(stq_tid_t a, stq_tid_t b) { return pthread_equal(a, b); }
#endif
static void stq_owner_abort(int64_t h) {
    fprintf(stderr, "station_sqlite: handle %lld used off the thread holding it\n", (long long)h);
    abort();
}
static void (*volatile g_owner_violation)(int64_t) = stq_owner_abort;
void stq_test_on_owner_violation(void (*on)(int64_t)) { g_owner_violation = on != NULL ? on : stq_owner_abort; }
// (the owner an atomic of its own, as the slot's other fields: a lookup off the owner thread reads it beside a holder
// writing the slot, which would otherwise be a data race of the check itself)
#define STQ_OWNER_FIELD stq_tid_t owner;
#define STQ_OWNER_SET(slot) __atomic_store_n(&(slot).owner, stq_tid(), __ATOMIC_RELAXED)
#define STQ_OWNER_CHECK_AT(slot, h) do { if (!stq_tid_same(__atomic_load_n(&(slot).owner, __ATOMIC_RELAXED), stq_tid())) g_owner_violation(h); } while (0)
#else
#define STQ_OWNER_FIELD
#define STQ_OWNER_SET(slot) ((void)0)
#define STQ_OWNER_CHECK_AT(slot, h) ((void)0)
#endif

typedef struct stq_db_slot {
    sqlite3 *ptr; // atomic (relaxed), written under g_table_lock
    uint32_t gen; // atomic (relaxed), written under g_table_lock
    int32_t busy_timeout_ms; // atomic (relaxed), written under g_table_lock
#ifndef _WIN32
    int stamp_tracked; // written/read only under g_table_lock
    dev_t stamp_dev;
    ino_t stamp_ino;
#endif
    STQ_OWNER_FIELD
} stq_db_slot_t;

typedef struct stq_stmt_slot {
    sqlite3_stmt *ptr; // atomic (relaxed), written under g_table_lock
    uint32_t gen; // atomic (relaxed), written under g_table_lock
    int64_t db; // atomic (relaxed), written under g_table_lock: the connection's handle it was prepared on
    uint32_t ddl; // atomic (relaxed), written under g_table_lock: it may change the schema (`stq_sql_ddl`)
    STQ_OWNER_FIELD
} stq_stmt_slot_t;

#define STQ_LOAD(p) __atomic_load_n(&(p), __ATOMIC_RELAXED)
#define STQ_STORE(p, v) __atomic_store_n(&(p), (v), __ATOMIC_RELAXED)

// A budget armed on a connection (`stq_budget_arm`), as its progress handler reads it: on the connection's owner
// thread alone, like the connection itself.
typedef struct stq_budget {
    int armed;
    int64_t steps_most; // < 0: none
    int64_t deadline_ns; // < 0: none
    int give_way;
    int64_t every;
    int64_t looks;
    int32_t by;
    // (a budget of time or giving way also bounds waiting on another's lock: its busy handler, the connection's own
    // busy timeout put back as it is let go of)
    int busy_held;
    int32_t busy_ms;
    int64_t busy_since_ns;
    // The word that stops this connection (`stq_stop_on`): above 0, every statement and every wait for a lock is given
    // up (`STQ_BY_STOP`), armed or not. Set by the owner thread; the word itself is written by any (`stq_word_store`).
    const int64_t *stop;
} stq_budget_t;

#define STQ_BY_STEPS 1
#define STQ_BY_MS    2
#define STQ_BY_YIELD 3
#define STQ_BY_STOP  4
#define STQ_EVERY    1000
// How often a budget that only gives way is looked at (a whole index build, a VACUUM): each row such a statement passes
// may be a page read of the disk, so 1000 steps, some 300 rows, can keep who waits for hundreds of milliseconds.
#define STQ_YIELD_EVERY 50
#define STQ_DBSTATUS_CACHE_USED  1
#define STQ_DBSTATUS_SCHEMA_USED 2
#define STQ_DBSTATUS_STMT_USED   3
#define STQ_DBSTATUS_CACHE_MISS  8
#define STQ_DBSTATUS_CACHE_WRITE 9

static stq_lock_t g_table_lock = STQ_LOCK_INIT;
static stq_budget_t g_budgets[STQ_MAX_DBS];
// Where the process counts what waits for it (`stq_set_waiting`): a budget that gives way runs out while above 0.
static const int64_t *volatile g_waiting = NULL;
static stq_db_slot_t g_dbs[STQ_MAX_DBS];
static stq_stmt_slot_t g_stmts[STQ_MAX_STMTS];
// The slots taken now and the most ever taken at once (under g_table_lock): `stq_table_use`.
static int64_t g_dbs_used = 0, g_dbs_peak = 0, g_stmts_used = 0, g_stmts_peak = 0;

// What each connection holds (its page cache, schema and statements: `SQLITE_DBSTATUS_{CACHE,SCHEMA,STMT}_USED`, which
// SQLite counts with or without its allocator's statistics, so the bundled SQLite an app or release links answers
// too), as its holder thread last read it (`stq_refresh_db_mem`); any thread sums them with no lock
// (`stq_db_memory_used`), never calling into a connection it does not hold. The slot's ticks pace those reads on
// statements run (the first and every `STQ_DB_MEM_EVERY`th), its holder's alone; the most summed, raised as summed.
// Its schema's bytes are read again only where they may have changed: SQLite counts them by walking every table,
// index and trigger as if freeing it, which costs as much as all the statements between two reads on a store with
// many triggers. A statement on this connection that may change its schema (`stq_sql_ddl`) marks them stale; another
// connection's change is read at the latest every `STQ_DB_SCHEMA_EVERY`th paced read. Its statements' bytes, which it
// counts by walking every one kept, are read again so too: marked stale by one prepared or finalized, and what one
// kept grows by as it runs (a long value bound, a plan made again) read at the latest with the schema.
#define STQ_DB_MEM_EVERY 64u
#define STQ_DB_SCHEMA_EVERY 64u
static int64_t g_db_mem_bytes[STQ_MAX_DBS];
static uint32_t g_db_mem_ticks[STQ_MAX_DBS];
static int64_t g_db_schema_bytes[STQ_MAX_DBS];
static uint32_t g_db_schema_stale[STQ_MAX_DBS];
// Set while its schema was let go of and not seen read again (`stq_db_rest`).
static uint32_t g_db_rested[STQ_MAX_DBS];
static int64_t g_db_stmt_bytes[STQ_MAX_DBS];
static uint32_t g_db_stmt_stale[STQ_MAX_DBS];
static int64_t g_db_mem_peak_bytes = 0;

static int64_t encode_handle(uint32_t slot, uint32_t gen) {
    return ((int64_t)gen << 16) | (int64_t)(slot + 1u);
}

static int decode_handle(int64_t h, uint32_t max_slots, uint32_t *out_slot, uint32_t *out_gen) {
    if (h <= 0) {
        return 0;
    }
    uint64_t u = (uint64_t)h;
    uint32_t raw_slot = (uint32_t)(u & 0xFFFFu);
    uint32_t gen = (uint32_t)(u >> 16);
    if (raw_slot == 0 || raw_slot > max_slots || gen == 0) {
        return 0;
    }
    *out_slot = raw_slot - 1u;
    *out_gen = gen;
    return 1;
}

static uint32_t bump_gen(uint32_t gen) {
    gen += 1u;
    if (gen == 0) {
        gen = 1u;
    }
    return gen;
}

static sqlite3 *lookup_db(int64_t h, int32_t *out_busy_ms) {
    uint32_t slot = 0, gen = 0;
    if (!decode_handle(h, STQ_MAX_DBS, &slot, &gen)) {
        return NULL;
    }
    // (no lock: the file's head says why)
    if (STQ_LOAD(g_dbs[slot].gen) != gen) {
        return NULL;
    }
    STQ_OWNER_CHECK_AT(g_dbs[slot], h);
    sqlite3 *db = STQ_LOAD(g_dbs[slot].ptr);
    if (db != NULL && out_busy_ms != NULL) {
        *out_busy_ms = STQ_LOAD(g_dbs[slot].busy_timeout_ms);
    }
    return db;
}

static sqlite3_stmt *lookup_stmt(int64_t h) {
    uint32_t slot = 0, gen = 0;
    if (!decode_handle(h, STQ_MAX_STMTS, &slot, &gen)) {
        return NULL;
    }
    // (no lock: the file's head says why)
    if (STQ_LOAD(g_stmts[slot].gen) != gen) {
        return NULL;
    }
    STQ_OWNER_CHECK_AT(g_stmts[slot], h);
    return STQ_LOAD(g_stmts[slot].ptr);
}

static int64_t stq_db_bytes(sqlite3 *db, int op) {
    int cur = 0, hi = 0;
    return sqlite3_db_status(db, op, &cur, &hi, 0) == 0 && cur > 0 ? cur : 0;
}

// What `db` (in `slot`, held by the calling thread) holds now, kept for `stq_db_memory_used`: its schema's and its
// statements' bytes read again where `whole` is set or they were marked stale, else as last read.
static void stq_refresh_db_mem(int32_t slot, sqlite3 *db, int whole) {
    if (whole || STQ_LOAD(g_db_schema_stale[slot]) != 0u) {
        STQ_STORE(g_db_schema_stale[slot], 0u);
        STQ_STORE(g_db_schema_bytes[slot], stq_db_bytes(db, STQ_DBSTATUS_SCHEMA_USED));
    }
    if (whole || STQ_LOAD(g_db_stmt_stale[slot]) != 0u) {
        STQ_STORE(g_db_stmt_stale[slot], 0u);
        STQ_STORE(g_db_stmt_bytes[slot], stq_db_bytes(db, STQ_DBSTATUS_STMT_USED));
    }
    STQ_STORE(g_db_mem_bytes[slot], STQ_LOAD(g_db_schema_bytes[slot]) + STQ_LOAD(g_db_stmt_bytes[slot]) + stq_db_bytes(db, STQ_DBSTATUS_CACHE_USED));
}

// A statement run on `db` (in `slot`, the calling thread's): its bytes read again on the first and every
// `STQ_DB_MEM_EVERY`th (its schema's and statements': above, the schema's marked stale where `ddl` says the statement
// may have changed it).
static void stq_tick_db_mem(int32_t slot, sqlite3 *db, int ddl) {
    if (ddl) {
        STQ_STORE(g_db_schema_stale[slot], 1u);
    }
    uint32_t t = STQ_LOAD(g_db_mem_ticks[slot]);
    STQ_STORE(g_db_mem_ticks[slot], t + 1u);
    if (STQ_LOAD(g_db_rested[slot]) != 0u) {
        // (let go of: read at each statement till one brought it back, which walks next to nothing until then)
        int64_t none = STQ_LOAD(g_db_schema_bytes[slot]);
        stq_refresh_db_mem(slot, db, 1);
        if (STQ_LOAD(g_db_schema_bytes[slot]) > none) {
            STQ_STORE(g_db_rested[slot], 0u);
        }
        return;
    }
    if (t % STQ_DB_MEM_EVERY == 0u) {
        stq_refresh_db_mem(slot, db, (t / STQ_DB_MEM_EVERY) % STQ_DB_SCHEMA_EVERY == 0u);
    }
}

// Whether `sql` may change a connection's schema: a statement of it (its first word, after blanks and comments, at
// its head or after a `;`) begins CREATE, DROP, ALTER, ATTACH, DETACH or VACUUM. A `;` inside a literal or a
// trigger's body may only mark more than it must, which costs a read and never a stale count.
static int stq_sql_ddl(const char *sql, int64_t len) {
    static const char *const words[6] = {"CREATE", "DROP", "ALTER", "ATTACH", "DETACH", "VACUUM"};
    int64_t i = 0;
    while (i < len) {
        char c = sql[i];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v' || c == ';' || c == '(') {
            i++;
        } else if (c == '-' && i + 1 < len && sql[i + 1] == '-') {
            while (i < len && sql[i] != '\n') i++;
        } else if (c == '/' && i + 1 < len && sql[i + 1] == '*') {
            i += 2;
            while (i + 1 < len && !(sql[i] == '*' && sql[i + 1] == '/')) i++;
            i += 2;
        } else {
            for (int w = 0; w < 6; w++) {
                int64_t n = (int64_t)strlen(words[w]), k = 0;
                while (k < n && i + k < len && (sql[i + k] & ~0x20) == words[w][k]) k++;
                if (k == n) {
                    return 1;
                }
            }
            while (i < len && sql[i] != ';') i++;
        }
    }
    return 0;
}

static void *copy_bytes(const void *src, int n, int64_t *out_len) {
    if (n <= 0 || src == NULL) {
        if (out_len != NULL) {
            *out_len = 0;
        }
        return NULL;
    }
    void *out = malloc((size_t)n);
    if (out == NULL) {
        abort();
    }
    memcpy(out, src, (size_t)n);
    if (out_len != NULL) {
        *out_len = (int64_t)n;
    }
    return out;
}

static void *copy_cstr(const char *s, int64_t *out_len) {
    if (s == NULL) {
        return copy_bytes(NULL, 0, out_len);
    }
    return copy_bytes(s, (int)strlen(s), out_len);
}

static int64_t now_ns(void) {
#ifdef _WIN32
    static LARGE_INTEGER freq;
    LARGE_INTEGER t;
    if (freq.QuadPart == 0) {
        QueryPerformanceFrequency(&freq);
    }
    QueryPerformanceCounter(&t);
    return (int64_t)((double)t.QuadPart * 1e9 / (double)freq.QuadPart);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000 + (int64_t)ts.tv_nsec;
#endif
}

static int stop_said(const stq_budget_t *b) {
    return b->stop != NULL && __atomic_load_n(b->stop, __ATOMIC_ACQUIRE) > 0;
}

static int budget_look(void *arg) {
    stq_budget_t *b = (stq_budget_t *)arg;
    b->looks += 1;
    int32_t by = 0;
    if (stop_said(b)) {
        by = STQ_BY_STOP;
    } else if (b->steps_most >= 0 && b->looks * b->every > b->steps_most) {
        by = STQ_BY_STEPS;
    } else if (b->deadline_ns >= 0 && now_ns() >= b->deadline_ns) {
        by = STQ_BY_MS;
    } else if (b->give_way) {
        const int64_t *w = g_waiting;
        if (w != NULL && __atomic_load_n(w, __ATOMIC_ACQUIRE) > 0) {
            by = STQ_BY_YIELD;
        }
    }
    if (by == 0) {
        return 0;
    }
    b->by = by;
    return 1;
}

static int query_busy_timeout_ms(sqlite3 *db, int fallback_ms);

// Waiting on another's lock under a budget: given up (SQLITE_BUSY, `by` the budget's) once its time is out or the app
// waits for a budget that gives way, else as the connection's own busy timeout would, a few ms at a time.
static int budget_busy(void *arg, int count) {
    stq_budget_t *b = (stq_budget_t *)arg;
    int64_t now = now_ns();
    if (count == 0) b->busy_since_ns = now;
    if (stop_said(b)) {
        b->by = STQ_BY_STOP;
        return 0;
    }
    if (b->deadline_ns >= 0 && now >= b->deadline_ns) {
        b->by = STQ_BY_MS;
        return 0;
    }
    if (b->give_way) {
        const int64_t *w = g_waiting;
        if (w != NULL && __atomic_load_n(w, __ATOMIC_ACQUIRE) > 0) {
            b->by = STQ_BY_YIELD;
            return 0;
        }
    }
    int64_t left = (int64_t)b->busy_ms * 1000000 - (now - b->busy_since_ns);
    if (left <= 0) return 0;
    int64_t nap = left < 2000000 ? left : 2000000;
    if (b->deadline_ns >= 0 && b->deadline_ns - now < nap) nap = b->deadline_ns - now;
#ifdef _WIN32
    Sleep((DWORD)(nap / 1000000 > 0 ? nap / 1000000 : 1));
#else
    struct timespec ts = {0, (long)nap};
    nanosleep(&ts, NULL);
#endif
    return 1;
}

static stq_budget_t *budget_of(int64_t db_h, sqlite3 **out_db) {
    uint32_t slot = 0, gen = 0;
    if (!decode_handle(db_h, STQ_MAX_DBS, &slot, &gen)) {
        return NULL;
    }
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return NULL;
    }
    *out_db = db;
    return &g_budgets[slot];
}

int32_t stq_budget_arm(int64_t db_h, int64_t steps, int64_t ms, int32_t give_way) {
    sqlite3 *db = NULL;
    stq_budget_t *b = budget_of(db_h, &db);
    if (b == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    b->armed = 1;
    b->steps_most = steps;
    b->deadline_ns = ms >= 0 ? now_ns() + ms * 1000000 : -1;
    b->give_way = give_way != 0;
    // A small step budget is looked at more often, so it is kept to within an eighth of itself.
    b->every = steps >= 0 ? (steps / 8 < 1 ? 1 : (steps / 8 > STQ_EVERY ? STQ_EVERY : steps / 8)) : STQ_EVERY;
    if (steps < 0 && ms < 0 && give_way != 0) {
        b->every = STQ_YIELD_EVERY;
    }
    b->looks = 0;
    b->by = 0;
    sqlite3_progress_handler(db, (int)b->every, budget_look, b);
    if (ms >= 0 || b->give_way) {
        // (the connection's busy timeout as it is now, `PRAGMA busy_timeout` too, put back as the budget is let go of)
        int32_t own = 0;
        (void)lookup_db(db_h, &own);
        // (with a stop word its handler is `budget_busy` already, which `PRAGMA busy_timeout` reads as 0: kept as
        // `stq_stop_on` read it)
        if (b->stop == NULL) {
            sqlite3_progress_handler(db, 0, NULL, NULL);
            b->busy_ms = query_busy_timeout_ms(db, (int)own);
            sqlite3_progress_handler(db, (int)b->every, budget_look, b);
        }
        b->busy_held = 1;
        sqlite3_busy_handler(db, budget_busy, b);
    }
    return 0;
}

// A connection with a stop word and no budget armed: a budget of nothing but the word, looked at as an armed one's is
// (`budget_look`, `budget_busy` waiting as the connection's own busy timeout would).
static void stop_watch(sqlite3 *db, stq_budget_t *b) {
    if (b->stop == NULL) {
        return;
    }
    b->steps_most = -1;
    b->deadline_ns = -1;
    b->give_way = 0;
    b->every = STQ_EVERY;
    sqlite3_progress_handler(db, (int)b->every, budget_look, b);
    sqlite3_busy_handler(db, budget_busy, b);
}

int32_t stq_budget_disarm(int64_t db_h) {
    sqlite3 *db = NULL;
    stq_budget_t *b = budget_of(db_h, &db);
    if (b == NULL) {
        return 0;
    }
    if (b->armed) {
        sqlite3_progress_handler(db, 0, NULL, NULL);
    }
    if (b->busy_held) {
        sqlite3_busy_timeout(db, (int)b->busy_ms);
        b->busy_held = 0;
    }
    b->armed = 0;
    stop_watch(db, b);
    return b->by;
}

int32_t stq_stop_on(int64_t db_h, const int64_t *word) {
    sqlite3 *db = NULL;
    stq_budget_t *b = budget_of(db_h, &db);
    if (b == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    if (b->armed) {
        return STQ_SQLITE_MISUSE;
    }
    sqlite3_progress_handler(db, 0, NULL, NULL);
    if (b->stop == NULL) {
        int32_t own = 0;
        (void)lookup_db(db_h, &own);
        b->busy_ms = query_busy_timeout_ms(db, (int)own);
    }
    b->stop = word;
    b->looks = 0;
    b->by = 0;
    if (word == NULL) {
        sqlite3_busy_timeout(db, (int)b->busy_ms);
    }
    stop_watch(db, b);
    return 0;
}

void stq_word_store(int64_t *word, int64_t v) {
    __atomic_store_n(word, v, __ATOMIC_RELEASE);
}

int64_t stq_word_load(const int64_t *word) {
    return __atomic_load_n(word, __ATOMIC_ACQUIRE);
}

int32_t stq_budget_by(int64_t db_h) {
    sqlite3 *db = NULL;
    stq_budget_t *b = budget_of(db_h, &db);
    return b == NULL ? 0 : b->by;
}

int64_t stq_budget_steps(int64_t db_h) {
    sqlite3 *db = NULL;
    stq_budget_t *b = budget_of(db_h, &db);
    return b == NULL ? 0 : b->looks * b->every;
}

// A test's ceiling on every statement's steps outside a budget of its own (0: none), read as each statement starts.
static int64_t g_strict = 0;

void stq_set_strict(int64_t steps) {
    __atomic_store_n(&g_strict, steps, __ATOMIC_RELEASE);
}

int64_t stq_strict(void) {
    return __atomic_load_n(&g_strict, __ATOMIC_ACQUIRE);
}

// The meter off, for a benchmark's baseline alone (`station-readops-harness --bench-sql-meter`).
static int32_t g_meter_off = 0;

void stq_set_meter_off(int32_t off) {
    __atomic_store_n(&g_meter_off, off, __ATOMIC_RELEASE);
}

int32_t stq_meter_off(void) {
    return __atomic_load_n(&g_meter_off, __ATOMIC_ACQUIRE);
}

void stq_set_waiting(const int64_t *word) {
    g_waiting = word;
}

// Whether the app's messages wait now (the word `stq_set_waiting` gave above 0): a budget that gives way is spent.
int32_t stq_waiting_now(void) {
    const int64_t *w = g_waiting;
    return w != NULL && __atomic_load_n(w, __ATOMIC_ACQUIRE) > 0;
}


// ---- The meter: what each statement cost, by its fingerprint, on its own connection ----
//
// Each connection slot has a table of its own (fingerprints' sums, and a ring of the last statements run), behind a
// lock of its own: a statement takes its connection's lock alone, never one another connection's statements take, and
// a reader of the sums (`stq_meter_take`, `stq_meter_turn`) takes each connection's in turn, never waiting on a
// statement (the lock is held for the sums' few additions, never while SQLite runs). A table is made as its slot's
// first fingerprint is, kept for the slot's life (never freed: a reader never meets one freed), and merged into the
// closed connections' (`g_closed`) as its connection closes, so a short-lived connection's statements are still told.
// A statement names its entry by an id (`stq_meter_entry`): the table's generation and the entry's index. A take
// (and a close) empties the table and its last statements and begins a generation, so STQ_ENTRIES_MOST fingerprints
// bound a take, never a connection's life; a statement holding an id of a generation before is told so
// (`STQ_METER_STALE`) and looks its entry up again. A table full where nobody takes it (a reader asks only for its last
// statements) spills: its sums go to `other`, the last statements keep their fingerprints and texts of their own, and
// a generation begins, so a new fingerprint always has its entry and the last statements always say theirs.
// Fingerprints and their texts are the caller's (pion's `print_of`): a value given never comes here.

#define STQ_ENTRIES_MOST 512
#define STQ_RECENT 1024
#define STQ_BUCKETS 12
// An entry's id: its table's generation times STQ_GEN_UNIT, and its index (STQ_ENTRIES_MOST for `other`).
#define STQ_GEN_UNIT 1024
#define STQ_GEN_MOST (1 << 20)
#define STQ_METER_STALE (-2)
#define STQ_RING_DETACHED (-3)

typedef struct stq_entry {
    uint64_t hash;
    char *text;
    int64_t calls, steps, steps_max, fullscan, sorts, autoindex, misses, us, us_max, preempted;
    int64_t hist[STQ_BUCKETS];
} stq_entry_t;

typedef struct stq_meter {
    stq_lock_t lock;
    int32_t gen;
    stq_entry_t entries[STQ_ENTRIES_MOST];
    int32_t n;
    stq_entry_t other; // past STQ_ENTRIES_MOST fingerprints
    int64_t misses_seen;
    int64_t r_ended[STQ_RECENT];
    int32_t r_idx[STQ_RECENT]; // an entry's index; STQ_RING_DETACHED: its fingerprint kept in r_hash/r_text
    uint64_t r_hash[STQ_RECENT];
    char *r_text[STQ_RECENT];
    int64_t r_steps[STQ_RECENT];
    int64_t r_us[STQ_RECENT];
    int32_t r_next;
    int64_t noted; // statements counted on the slot ever (`stq_meter_noted`), a take or close leaving it be
} stq_meter_t;

static stq_meter_t *g_meters[STQ_MAX_DBS];
static stq_meter_t g_closed = {.lock = STQ_LOCK_INIT};
static stq_lock_t g_closed_lock = STQ_LOCK_INIT;

static void meter_lock_init(stq_lock_t *l) {
#ifdef _WIN32
    InitializeSRWLock(l);
#else
    pthread_mutex_init(l, NULL);
#endif
}

static int32_t slot_of(int64_t db_h) {
    uint32_t slot = 0, gen = 0;
    if (!decode_handle(db_h, STQ_MAX_DBS, &slot, &gen)) {
        return -1;
    }
    return (int32_t)slot;
}

// The slot's table, made the first time (under the table lock: two of its owner's calls never race, a reader only
// reads the pointer).
static stq_meter_t *meter_of(int32_t slot) {
    stq_meter_t *m = __atomic_load_n(&g_meters[slot], __ATOMIC_ACQUIRE);
    if (m != NULL) {
        return m;
    }
    m = (stq_meter_t *)calloc(1, sizeof(stq_meter_t));
    if (m == NULL) {
        abort();
    }
    meter_lock_init(&m->lock);
    // (a connection's cache misses count from its open: none before its first statement)
    m->misses_seen = 0;
    for (int i = 0; i < STQ_RECENT; i++) {
        m->r_ended[i] = -1;
    }
    __atomic_store_n(&g_meters[slot], m, __ATOMIC_RELEASE);
    return m;
}

static void entry_add(stq_entry_t *e, int64_t steps, int64_t fullscan, int64_t sorts, int64_t autoindex, int64_t misses,
                      int64_t us, int32_t preempted) {
    e->calls += 1;
    e->steps += steps;
    if (steps > e->steps_max) e->steps_max = steps;
    e->fullscan += fullscan;
    e->sorts += sorts;
    e->autoindex += autoindex;
    e->misses += misses;
    e->us += us;
    if (us > e->us_max) e->us_max = us;
    if (preempted) e->preempted += 1;
    int64_t ms = us / 1000;
    int b = 0;
    while (ms > 0 && b < STQ_BUCKETS - 1) {
        ms >>= 1;
        b++;
    }
    e->hist[b] += 1;
}

static void entry_merge(stq_entry_t *into, const stq_entry_t *e) {
    into->calls += e->calls;
    into->steps += e->steps;
    if (e->steps_max > into->steps_max) into->steps_max = e->steps_max;
    into->fullscan += e->fullscan;
    into->sorts += e->sorts;
    into->autoindex += e->autoindex;
    into->misses += e->misses;
    into->us += e->us;
    if (e->us_max > into->us_max) into->us_max = e->us_max;
    into->preempted += e->preempted;
    for (int b = 0; b < STQ_BUCKETS; b++) into->hist[b] += e->hist[b];
}

static void meter_spill(stq_meter_t *m);

// The id of fingerprint `hash`'s entry (its text `text`, `len` bytes) in `db`'s table, made where it is not: what a
// statement's `stq_meter_note` names it by (a full table spilled first: `meter_spill`), -1 for a stale handle.
int32_t stq_meter_entry(int64_t db_h, int64_t hash, const uint8_t *text, int32_t len) {
    int32_t slot = slot_of(db_h);
    if (slot < 0 || lookup_db(db_h, NULL) == NULL) {
        return -1;
    }
    stq_meter_t *m = meter_of(slot);
    stq_lock(&m->lock);
    int32_t at = -1;
    for (int32_t i = 0; i < m->n; i++) {
        if (m->entries[i].hash == (uint64_t)hash) {
            at = i;
            break;
        }
    }
    if (at < 0) {
        if (m->n >= STQ_ENTRIES_MOST) {
            meter_spill(m);
        }
        at = m->n++;
        stq_entry_t *e = &m->entries[at];
        memset(e, 0, sizeof *e);
        e->hash = (uint64_t)hash;
        e->text = (char *)malloc((size_t)len + 1);
        if (e->text == NULL) abort();
        if (len > 0) memcpy(e->text, text, (size_t)len);
        e->text[len] = 0;
    }
    int32_t id = m->gen * STQ_GEN_UNIT + at;
    stq_unlock(&m->lock);
    return id;
}

// A table emptied (its texts let go of) and its last statements, a generation begun: every id given before is stale.
static void meter_restart(stq_meter_t *m) {
    for (int32_t i = 0; i < m->n; i++) {
        free(m->entries[i].text);
        m->entries[i].text = NULL;
    }
    m->n = 0;
    memset(&m->other, 0, sizeof m->other);
    for (int i = 0; i < STQ_RECENT; i++) {
        m->r_ended[i] = -1;
        free(m->r_text[i]);
        m->r_text[i] = NULL;
    }
    m->r_next = 0;
    __atomic_store_n(&m->gen, (m->gen + 1) % STQ_GEN_MOST, __ATOMIC_RELEASE);
}

// A full table spilled (under its lock): its sums into `other`, each of its last statements given its fingerprint and
// text of its own, the table emptied and a generation begun.
static void meter_spill(stq_meter_t *m) {
    for (int32_t i = 0; i < m->n; i++) {
        entry_merge(&m->other, &m->entries[i]);
    }
    for (int k = 0; k < STQ_RECENT; k++) {
        int32_t idx = m->r_idx[k];
        if (m->r_ended[k] < 0 || idx < 0 || idx >= m->n) continue;
        const char *text = m->entries[idx].text ? m->entries[idx].text : "";
        size_t tl = strlen(text);
        m->r_text[k] = (char *)malloc(tl + 1);
        if (m->r_text[k] == NULL) abort();
        memcpy(m->r_text[k], text, tl + 1);
        m->r_hash[k] = m->entries[idx].hash;
        m->r_idx[k] = STQ_RING_DETACHED;
    }
    for (int32_t i = 0; i < m->n; i++) {
        free(m->entries[i].text);
        m->entries[i].text = NULL;
    }
    m->n = 0;
    __atomic_store_n(&m->gen, (m->gen + 1) % STQ_GEN_MOST, __ATOMIC_RELEASE);
}

static void meter_count(stq_meter_t *m, int32_t id, int64_t steps, int64_t fullscan, int64_t sorts, int64_t autoindex,
                        int64_t misses_now, int64_t us, int64_t ended_us, int32_t preempted) {
    stq_lock(&m->lock);
    int64_t misses = misses_now < m->misses_seen ? 0 : misses_now - m->misses_seen;
    m->misses_seen = misses_now;
    // (a take between its look at the generation and here: counted in `other`)
    int32_t idx = id >= 0 && id / STQ_GEN_UNIT == m->gen ? id % STQ_GEN_UNIT : -1;
    stq_entry_t *e = idx >= 0 && idx < m->n ? &m->entries[idx] : &m->other;
    entry_add(e, steps, fullscan, sorts, autoindex, misses, us, preempted);
    int32_t k = m->r_next;
    free(m->r_text[k]);
    m->r_text[k] = NULL;
    m->r_ended[k] = ended_us;
    m->r_idx[k] = idx;
    m->r_steps[k] = steps;
    m->r_us[k] = us;
    m->r_next = k + 1 >= STQ_RECENT ? 0 : k + 1;
    __atomic_store_n(&m->noted, m->noted + 1, __ATOMIC_RELEASE);
    stq_unlock(&m->lock);
}

// Whether entry id `id` is of `m`'s generation now.
static int meter_current(int32_t slot, int32_t id) {
    stq_meter_t *m = __atomic_load_n(&g_meters[slot], __ATOMIC_ACQUIRE);
    return m != NULL && id >= 0 && id / STQ_GEN_UNIT == __atomic_load_n(&m->gen, __ATOMIC_ACQUIRE);
}

// What statement `stmt` on `db` cost, counted to its entry `id` (`stq_meter_entry`): its counters read and reset,
// the connection's cache misses since the last statement, `us` and when it ended (`ended_us`, the caller's monotonic
// clock). Its VM steps; -1 for a stale handle; STQ_METER_STALE, nothing read or counted, where `id` is of a
// generation before (the caller looks its entry up again and notes it).
int64_t stq_meter_note(int64_t stmt_h, int64_t db_h, int32_t idx, int64_t us, int64_t ended_us, int32_t preempted) {
    uint32_t ss = 0, sg = 0, ds = 0, dg = 0;
    if (!decode_handle(stmt_h, STQ_MAX_STMTS, &ss, &sg) || !decode_handle(db_h, STQ_MAX_DBS, &ds, &dg)) {
        return -1;
    }
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    sqlite3 *db = lookup_db(db_h, NULL);
    if (stmt == NULL || db == NULL) {
        return -1;
    }
    if (!meter_current((int32_t)ds, idx)) {
        return STQ_METER_STALE;
    }
    int64_t steps = sqlite3_stmt_status(stmt, 4, 1);
    int64_t fullscan = sqlite3_stmt_status(stmt, 1, 1);
    int64_t sorts = sqlite3_stmt_status(stmt, 2, 1);
    int64_t autoindex = sqlite3_stmt_status(stmt, 3, 1);
    int cur = 0, hi = 0;
    sqlite3_db_status(db, STQ_DBSTATUS_CACHE_MISS, &cur, &hi, 0);
    meter_count(meter_of((int32_t)ds), idx, steps, fullscan, sorts, autoindex, cur < 0 ? 0 : cur, us, ended_us, preempted);
    stq_tick_db_mem((int32_t)ds, db, 0);
    return steps;
}

// `stq_meter_note` of what `sqlite3_exec` ran (its statements SQLite's own): `steps` as an armed budget saw them.
// STQ_METER_STALE as `stq_meter_note` says it.
int32_t stq_meter_note_exec(int64_t db_h, int32_t idx, int64_t steps, int64_t us, int64_t ended_us, int32_t preempted) {
    int32_t slot = slot_of(db_h);
    sqlite3 *db = lookup_db(db_h, NULL);
    if (slot < 0 || db == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    if (!meter_current(slot, idx)) {
        return STQ_METER_STALE;
    }
    int cur = 0, hi = 0;
    sqlite3_db_status(db, STQ_DBSTATUS_CACHE_MISS, &cur, &hi, 0);
    meter_count(meter_of(slot), idx, steps, 0, 0, 0, cur < 0 ? 0 : cur, us, ended_us, preempted);
    stq_tick_db_mem(slot, db, 0);
    return 0;
}

// A table's sums merged into the closed connections' and zeroed (the connection closing, or let go of: `closed` 0, where
// SQLite counts on in the misses it said, so those seen stay seen).
static void meter_close(int32_t slot, int closed) {
    stq_meter_t *m = __atomic_load_n(&g_meters[slot], __ATOMIC_ACQUIRE);
    if (m == NULL) {
        return;
    }
    stq_lock(&g_closed_lock);
    stq_lock(&m->lock);
    for (int32_t i = 0; i < m->n; i++) {
        stq_entry_t *e = &m->entries[i];
        if (e->calls > 0) {
            int32_t at = -1;
            for (int32_t j = 0; j < g_closed.n; j++) {
                if (g_closed.entries[j].hash == e->hash) {
                    at = j;
                    break;
                }
            }
            if (at < 0 && g_closed.n < STQ_ENTRIES_MOST) {
                at = g_closed.n++;
                memset(&g_closed.entries[at], 0, sizeof g_closed.entries[at]);
                g_closed.entries[at].hash = e->hash;
                g_closed.entries[at].text = e->text;
                e->text = NULL;
            }
            entry_merge(at >= 0 ? &g_closed.entries[at] : &g_closed.other, e);
        }
    }
    entry_merge(&g_closed.other, &m->other);
    meter_restart(m);
    if (closed) m->misses_seen = 0;
    stq_unlock(&m->lock);
    stq_unlock(&g_closed_lock);
}

// ---- What a reader of the sums is given, as JSON ----

typedef struct {
    char *buf;
    size_t len, cap;
} stq_out_t;

static void out_put(stq_out_t *o, const char *s, size_t n) {
    if (o->len + n + 1 > o->cap) {
        size_t cap = o->cap ? o->cap * 2 : 4096;
        while (cap < o->len + n + 1) cap *= 2;
        char *b = (char *)realloc(o->buf, cap);
        if (b == NULL) abort();
        o->buf = b;
        o->cap = cap;
    }
    memcpy(o->buf + o->len, s, n);
    o->len += n;
    o->buf[o->len] = 0;
}

static void out_str(stq_out_t *o, const char *s) {
    out_put(o, s, strlen(s));
}

static void out_i64(stq_out_t *o, int64_t v) {
    char b[32];
    int n = snprintf(b, sizeof b, "%lld", (long long)v);
    out_put(o, b, (size_t)n);
}

static void out_text(stq_out_t *o, const char *s) {
    out_put(o, "\"", 1);
    for (const unsigned char *p = (const unsigned char *)(s ? s : ""); *p; p++) {
        if (*p == '"' || *p == '\\') {
            char b[2] = {'\\', (char)*p};
            out_put(o, b, 2);
        } else if (*p < 0x20) {
            char b[8];
            int n = snprintf(b, sizeof b, "\\u%04x", *p);
            out_put(o, b, (size_t)n);
        } else {
            out_put(o, (const char *)p, 1);
        }
    }
    out_put(o, "\"", 1);
}

static void out_entry(stq_out_t *o, const stq_entry_t *e, int named) {
    out_str(o, "{");
    if (named) {
        char b[24];
        snprintf(b, sizeof b, "%016llx", (unsigned long long)e->hash);
        out_str(o, "\"fp\":\"");
        out_str(o, b);
        out_str(o, "\",\"text\":");
        out_text(o, e->text);
        out_str(o, ",");
    }
    out_str(o, "\"calls\":"); out_i64(o, e->calls);
    out_str(o, ",\"steps\":"); out_i64(o, e->steps);
    out_str(o, ",\"stepsMax\":"); out_i64(o, e->steps_max);
    out_str(o, ",\"fullscan\":"); out_i64(o, e->fullscan);
    out_str(o, ",\"sorts\":"); out_i64(o, e->sorts);
    out_str(o, ",\"autoindex\":"); out_i64(o, e->autoindex);
    out_str(o, ",\"misses\":"); out_i64(o, e->misses);
    out_str(o, ",\"us\":"); out_i64(o, e->us);
    out_str(o, ",\"usMax\":"); out_i64(o, e->us_max);
    out_str(o, ",\"preempted\":"); out_i64(o, e->preempted);
    out_str(o, ",\"hist\":[");
    for (int b = 0; b < STQ_BUCKETS; b++) {
        if (b) out_str(o, ",");
        out_i64(o, e->hist[b]);
    }
    out_str(o, "]}");
}

typedef struct {
    stq_entry_t *v;
    int32_t n, cap;
} stq_merged_t;

static void merged_add(stq_merged_t *mg, const stq_entry_t *e) {
    for (int32_t i = 0; i < mg->n; i++) {
        if (mg->v[i].hash == e->hash) {
            entry_merge(&mg->v[i], e);
            return;
        }
    }
    if (mg->n >= mg->cap) {
        mg->cap = mg->cap ? mg->cap * 2 : 64;
        stq_entry_t *v = (stq_entry_t *)realloc(mg->v, (size_t)mg->cap * sizeof(stq_entry_t));
        if (v == NULL) abort();
        mg->v = v;
    }
    stq_entry_t *d = &mg->v[mg->n++];
    *d = *e;
    size_t tl = e->text ? strlen(e->text) : 0;
    d->text = (char *)malloc(tl + 1);
    if (d->text == NULL) abort();
    if (tl) memcpy(d->text, e->text, tl);
    d->text[tl] = 0;
}

// A table's sums into `mg` and `other`; `take` empties it and begins a generation (`meter_restart`).
static void meter_collect(stq_meter_t *m, stq_merged_t *mg, stq_entry_t *other, int take) {
    stq_lock(&m->lock);
    for (int32_t i = 0; i < m->n; i++) {
        if (m->entries[i].calls > 0) {
            merged_add(mg, &m->entries[i]);
        }
    }
    entry_merge(other, &m->other);
    if (take) meter_restart(m);
    stq_unlock(&m->lock);
}

static int by_steps(const void *a, const void *b) {
    const stq_entry_t *x = (const stq_entry_t *)a, *y = (const stq_entry_t *)b;
    if (x->steps != y->steps) return x->steps > y->steps ? -1 : 1;
    return x->hash < y->hash ? -1 : x->hash > y->hash ? 1 : 0;
}

// The process's sums since last taken, every connection's and the closed ones' merged by fingerprint, the most steps
// first: `{"entries": [{fp, text, calls, steps, ...}], "other": {...}}`; `take` zeroes them. Fingerprints with no call
// since are left out.
void *stq_meter_take(int32_t take, int64_t *out_len) {
    stq_merged_t mg = {0};
    stq_entry_t other;
    memset(&other, 0, sizeof other);
    for (int32_t s = 0; s < (int32_t)STQ_MAX_DBS; s++) {
        stq_meter_t *m = __atomic_load_n(&g_meters[s], __ATOMIC_ACQUIRE);
        if (m != NULL) meter_collect(m, &mg, &other, take);
    }
    stq_lock(&g_closed_lock);
    meter_collect(&g_closed, &mg, &other, take);
    stq_unlock(&g_closed_lock);
    if (mg.n > 1) qsort(mg.v, (size_t)mg.n, sizeof(stq_entry_t), by_steps);
    stq_out_t o = {0};
    out_str(&o, "{\"entries\":[");
    for (int32_t i = 0; i < mg.n; i++) {
        if (i) out_str(&o, ",");
        out_entry(&o, &mg.v[i], 1);
        free(mg.v[i].text);
    }
    free(mg.v);
    out_str(&o, "],\"other\":");
    out_entry(&o, &other, 0);
    out_str(&o, "}");
    *out_len = (int64_t)o.len;
    return o.buf;
}

static void *meter_turn_of(int64_t db_h, int64_t since_us, int64_t last, int32_t most, int64_t *out_len);

// The `most` fingerprints of the most steps among the statements on `db` that ended at or after `since_us`, each with
// its calls, steps and µs summed: `{"top": [{fp, text, calls, steps, us}], "lost": bool}` (`lost`: older statements
// of that time let go of).
void *stq_meter_turn(int64_t db_h, int64_t since_us, int32_t most, int64_t *out_len) {
    return meter_turn_of(db_h, since_us, -1, most, out_len);
}

// As `stq_meter_turn`, of `db`'s last `n` statements (`stq_meter_noted` now less as it was): `lost` where any of them
// is no longer kept (more than STQ_RECENT, or the sums taken since some ran).
void *stq_meter_last(int64_t db_h, int64_t n, int32_t most, int64_t *out_len) {
    return meter_turn_of(db_h, 0, n < 0 ? 0 : n, most, out_len);
}

// How many statements were counted on `db`'s slot ever: what a caller reads before and after to name its own
// (`stq_meter_last`). 0 for a slot nothing was counted on, -1 for no handle. Read with no lock.
int64_t stq_meter_noted(int64_t db_h) {
    int32_t slot = slot_of(db_h);
    if (slot < 0) return -1;
    stq_meter_t *m = __atomic_load_n(&g_meters[slot], __ATOMIC_ACQUIRE);
    return m == NULL ? 0 : __atomic_load_n(&m->noted, __ATOMIC_ACQUIRE);
}

// The last statements' sums by fingerprint: those that ended at or after `since_us` (`last` -1), or the `last` ones.
static void *meter_turn_of(int64_t db_h, int64_t since_us, int64_t last, int32_t most, int64_t *out_len) {
    stq_out_t o = {0};
    int32_t slot = slot_of(db_h);
    stq_meter_t *m = slot < 0 ? NULL : __atomic_load_n(&g_meters[slot], __ATOMIC_ACQUIRE);
    stq_merged_t mg = {0};
    int seen = 0, held = 0, missing = 0;
    if (m != NULL) {
        stq_lock(&m->lock);
        int64_t span = last < 0 ? STQ_RECENT : last < STQ_RECENT ? last : STQ_RECENT;
        if (last > STQ_RECENT) missing = 1;
        for (int64_t i = 0; i < span; i++) {
            // (`last`: from the newest back, r_next the next to be written)
            int k = last < 0 ? (int)i : (int)((m->r_next - 1 - i + 2 * STQ_RECENT) % STQ_RECENT);
            if (m->r_ended[k] < 0) {
                missing++;
                continue;
            }
            held++;
            if (last < 0 && m->r_ended[k] < since_us) continue;
            seen++;
            int32_t idx = m->r_idx[k];
            stq_entry_t e;
            memset(&e, 0, sizeof e);
            const stq_entry_t *src = idx >= 0 && idx < m->n ? &m->entries[idx] : NULL;
            e.hash = src ? src->hash : idx == STQ_RING_DETACHED ? m->r_hash[k] : 0;
            e.text = src ? src->text : idx == STQ_RING_DETACHED && m->r_text[k] ? m->r_text[k] : (char *)"";
            e.calls = 1;
            e.steps = m->r_steps[k];
            e.us = m->r_us[k];
            merged_add(&mg, &e);
        }
        stq_unlock(&m->lock);
    } else if (last > 0) {
        missing = 1;
    }
    if (mg.n > 1) qsort(mg.v, (size_t)mg.n, sizeof(stq_entry_t), by_steps);
    out_str(&o, "{\"top\":[");
    for (int32_t i = 0; i < mg.n; i++) {
        if (i < most) {
            if (i) out_str(&o, ",");
            char b[24];
            snprintf(b, sizeof b, "%016llx", (unsigned long long)mg.v[i].hash);
            out_str(&o, "{\"fp\":\"");
            out_str(&o, b);
            out_str(&o, "\",\"text\":");
            out_text(&o, mg.v[i].text);
            out_str(&o, ",\"calls\":"); out_i64(&o, mg.v[i].calls);
            out_str(&o, ",\"steps\":"); out_i64(&o, mg.v[i].steps);
            out_str(&o, ",\"us\":"); out_i64(&o, mg.v[i].us);
            out_str(&o, "}");
        }
        free(mg.v[i].text);
    }
    free(mg.v);
    out_str(&o, "],\"lost\":");
    out_str(&o, (last < 0 ? held >= STQ_RECENT && seen == held : missing > 0) ? "true" : "false");
    out_str(&o, "}");
    *out_len = (int64_t)o.len;
    return o.buf;
}

// The calling thread's CPU time (ns): for a benchmark's measure alone.
int64_t stq_thread_cpu_ns(void) {
#ifdef _WIN32
    FILETIME c, e, k, u;
    if (!GetThreadTimes(GetCurrentThread(), &c, &e, &k, &u)) return 0;
    ULARGE_INTEGER ku, uu;
    ku.LowPart = k.dwLowDateTime; ku.HighPart = k.dwHighDateTime;
    uu.LowPart = u.dwLowDateTime; uu.HighPart = u.dwHighDateTime;
    return (int64_t)((ku.QuadPart + uu.QuadPart) * 100);
#else
    struct timespec ts;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts);
    return (int64_t)ts.tv_sec * 1000000000 + (int64_t)ts.tv_nsec;
#endif
}

int64_t stq_cache_writes(int64_t db_h) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return 0;
    }
    int cur = 0, hi = 0;
    return sqlite3_db_status(db, STQ_DBSTATUS_CACHE_WRITE, &cur, &hi, 0) == 0 ? (int64_t)cur : -1;
}

int64_t stq_cache_misses(int64_t db_h) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return 0;
    }
    int cur = 0, hi = 0;
    sqlite3_db_status(db, STQ_DBSTATUS_CACHE_MISS, &cur, &hi, 0);
    return cur < 0 ? 0 : (int64_t)cur;
}

// The most summed raised to `n` (a CAS loop: any thread sums).
static void raise_db_mem_peak(int64_t n) {
    int64_t peak = __atomic_load_n(&g_db_mem_peak_bytes, __ATOMIC_RELAXED);
    while (n > peak && !__atomic_compare_exchange_n(&g_db_mem_peak_bytes, &peak, n, 1, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
    }
}

int64_t stq_db_memory_used(void) {
    int64_t sum = 0;
    for (uint32_t i = 0; i < STQ_MAX_DBS; i++) {
        sum += STQ_LOAD(g_db_mem_bytes[i]);
    }
    raise_db_mem_peak(sum);
    return sum;
}

int64_t stq_db_memory_highwater(int32_t reset) {
    int64_t now = stq_db_memory_used();
    int64_t peak = __atomic_load_n(&g_db_mem_peak_bytes, __ATOMIC_RELAXED);
    if (reset != 0) {
        __atomic_store_n(&g_db_mem_peak_bytes, now, __ATOMIC_RELAXED);
    }
    return peak;
}

// SQLite takes a global lock to count allocations across connections.
int32_t stq_disable_memstatus(void) {
#ifdef STQ_USE_SF_SQLITE3
    return STQ_SQLITE_MISUSE;
#else
    enum { SQLITE_CONFIG_MEMSTATUS = 9 };
    return sqlite3_config(SQLITE_CONFIG_MEMSTATUS, 0);
#endif
}

int64_t stq_memory_used(void) {
#ifdef STQ_USE_SF_SQLITE3
    return stq_db_memory_used();
#else
    // (a system SQLite built without its allocator's statistics answers 0: the connections' own sum then)
    int64_t n = sqlite3_memory_used();
    return n > 0 ? n : stq_db_memory_used();
#endif
}

int64_t stq_memory_highwater(int32_t reset) {
#ifdef STQ_USE_SF_SQLITE3
    return stq_db_memory_highwater(reset);
#else
    int64_t n = sqlite3_memory_highwater(reset != 0);
    return n > 0 ? n : stq_db_memory_highwater(reset);
#endif
}

int32_t stq_db_release_memory(int64_t db_h) {
    // (looked up with no lock, as every call on a connection: only the thread holding it calls this)
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return STQ_SQLITE_MISUSE;
    }
#ifdef STQ_USE_SF_SQLITE3
    int32_t rc = (int32_t)sqlite3_exec(db, "PRAGMA shrink_memory", NULL, NULL, NULL);
#else
    int32_t rc = (int32_t)sqlite3_db_release_memory(db);
#endif
    // (what was let go of shown at once, not at the next statement read)
    stq_refresh_db_mem(slot_of(db_h), db, 1);
    return rc;
}

int32_t stq_db_rest(int64_t db_h) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    if (sqlite3_get_autocommit(db) == 0) {
        return stq_db_release_memory(db_h);
    }
    // (SQLite's documented way to drop a connection's parsed schema: read again by the next statement that needs it)
    int32_t rc = (int32_t)sqlite3_exec(db, "PRAGMA writable_schema=RESET", NULL, NULL, NULL);
    int32_t freed = stq_db_release_memory(db_h);
    if (rc == 0) {
        STQ_STORE(g_db_rested[slot_of(db_h)], 1u);
    }
    return rc != 0 ? rc : freed;
}

int32_t stq_has_search_match(void) {
#ifndef STQ_USE_SF_SQLITE3
    return 1;
#else
    return 0;
#endif
}

#ifndef STQ_USE_SF_SQLITE3
typedef struct sqlite3_context sqlite3_context;
typedef struct sqlite3_value sqlite3_value;
typedef void (*stq_scalar)(sqlite3_context *, int, sqlite3_value **);
extern int sqlite3_create_function_v2(sqlite3 *, const char *, int, int, void *, stq_scalar,
                                      stq_scalar, void (*)(sqlite3_context *), void (*)(void *));
extern int sqlite3_value_type(sqlite3_value *);
extern int64_t sqlite3_value_int64(sqlite3_value *);
extern const unsigned char *sqlite3_value_text(sqlite3_value *);
extern int sqlite3_value_bytes(sqlite3_value *);
extern void sqlite3_result_int(sqlite3_context *, int);

enum {
    STQ_SQLITE_INTEGER = 1, STQ_SQLITE_TEXT = 3, STQ_SQLITE_NULL = 5,
    STQ_SQLITE_UTF8 = 1, STQ_SQLITE_DETERMINISTIC = 0x800, STQ_SQLITE_INNOCUOUS = 0x200000
};

static int stq_memmem(const unsigned char *p, size_t len, const unsigned char *word, size_t n) {
    if (len < n) return 0;
    const unsigned char *end = p + (len - n + 1);
    while (p < end && (p = memchr(p, word[0], (size_t)(end - p))) != NULL) {
        if (memcmp(p, word, n) == 0) return 1;
        p++;
    }
    return 0;
}

static int stq_ascii_match(const unsigned char *p, size_t len, const unsigned char *word, size_t n) {
    const unsigned char *end = p + (len - n + 1);
    unsigned b0 = word[0];
    while (p < end) {
        if (b0 >= 'a' && b0 <= 'z') {
            while (p < end && (*p | 0x20u) != b0) p++;
            if (p == end) return 0;
        } else {
            p = memchr(p, b0, (size_t)(end - p));
            if (!p) return 0;
        }
        size_t j = 1;
        for (; j < n; j++) {
            unsigned b = word[j];
            if ((b >= 'a' && b <= 'z' ? (p[j] | 0x20u) : p[j]) != b) break;
        }
        if (j == n) return 1;
        p++;
    }
    return 0;
}

// Each record is a mode, decimal byte length, ':' and that many bytes. A miss
// skips the remaining searches but still validates the tail before rejecting a row.
static int stq_candidate(int argc, sqlite3_value **argv) {
    if (argc < 3 || argc > 10 || sqlite3_value_type(argv[0]) != STQ_SQLITE_TEXT ||
        sqlite3_value_type(argv[1]) != STQ_SQLITE_INTEGER) return 1;
    const unsigned char *p = sqlite3_value_text(argv[0]);
    int bytes = sqlite3_value_bytes(argv[0]);
    if (!p || bytes <= 0 || memchr(p, 0, (size_t)bytes)) return 1;
    const unsigned char *end = p + bytes;
    int64_t mask = sqlite3_value_int64(argv[1]);
    const unsigned char *cols[8] = {0};
    size_t lens[8] = {0};
    int count = argc - 2;
    for (int k = 0; k < count; k++) {
        sqlite3_value *v = argv[k + 2];
        int type = sqlite3_value_type(v);
        if (type == STQ_SQLITE_NULL) continue;
        if (type != STQ_SQLITE_TEXT) return 1;
        cols[k] = sqlite3_value_text(v);
        int len = sqlite3_value_bytes(v);
        if (!cols[k] || len < 0) return 1;
        lens[k] = (size_t)len;
        // A JSON escape can hide any part of an attachment name.
        if ((mask & (1LL << k)) && len && memchr(cols[k], '\\', lens[k])) return 1;
    }
    int hit = 1;
    while (p < end) {
        unsigned mode = *p++;
        int exact = mode == 'E';
        int dotted = mode == 'I' || mode == 'B';
        int kelvin = mode == 'K' || mode == 'B';
        if (!exact && !dotted && !kelvin && mode != 'A') return 1;
        size_t n = 0;
        while (p < end && *p >= '0' && *p <= '9') {
            unsigned digit = *p++ - '0';
            if (n > (SIZE_MAX - digit) / 10) return 1;
            n = 10 * n + digit;
        }
        if (!n || p == end || *p++ != ':' || n > (size_t)(end - p)) return 1;
        if (hit) {
            hit = 0;
            for (int k = 0; k < count; k++) {
                if (lens[k] < n) continue;
                const unsigned char *s = cols[k];
                size_t len = lens[k];
                if (exact ? stq_memmem(s, len, p, n) :
                    stq_ascii_match(s, len, p, n) ||
                    (dotted && stq_memmem(s, len, (const unsigned char *)"\xc4\xb0", 2)) ||
                    (kelvin && stq_memmem(s, len, (const unsigned char *)"\xe2\x84\xaa", 3))) {
                    hit = 1;
                    break;
                }
            }
        }
        p += n;
    }
    return hit;
}

static void stq_search_match(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    sqlite3_result_int(ctx, stq_candidate(argc, argv));
}
#endif

int64_t stq_open(const char *path, int32_t flags, int32_t busy_timeout_ms) {
#ifndef _WIN32
    int stamp_eligible = stq_stamp_path_eligible(path);
    int had_pre = 0;
    dev_t pre_dev = 0;
    ino_t pre_ino = 0;
    if (stamp_eligible) {
        had_pre = stq_stamp_stat_reg(path, &pre_dev, &pre_ino);
        stq_lock(&g_stamp_lock);
        g_stamp_opening++;
        if (had_pre) {
            had_pre = stq_stamp_acquire_locked(pre_dev, pre_ino);
        }
        stq_unlock(&g_stamp_lock);
    }
#endif
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(path != NULL ? path : "", &db, (int)flags, NULL);
    if (rc != 0) {
        if (db != NULL) {
            sqlite3_close_v2(db);
        }
#ifndef _WIN32
        if (stamp_eligible) {
            stq_lock(&g_stamp_lock);
            g_stamp_opening--;
            if (had_pre) {
                stq_stamp_release_locked(pre_dev, pre_ino);
            }
            stq_unlock(&g_stamp_lock);
        }
#endif
        return -(int64_t)rc;
    }
#ifndef _WIN32
    int stamp_tracked = 0;
    dev_t stamp_dev = 0;
    ino_t stamp_ino = 0;
    if (stamp_eligible) {
        dev_t post_dev = 0;
        ino_t post_ino = 0;
        int had_post = stq_stamp_stat_reg(path, &post_dev, &post_ino);
        stq_lock(&g_stamp_lock);
        g_stamp_opening--;
        if (had_post && had_pre && post_dev == pre_dev && post_ino == pre_ino) {
            stamp_tracked = 1;
            stamp_dev = pre_dev;
            stamp_ino = pre_ino;
        } else {
            if (had_post) {
                stamp_tracked = stq_stamp_acquire_locked(post_dev, post_ino);
                stamp_dev = post_dev;
                stamp_ino = post_ino;
            }
            if (had_pre) {
                stq_stamp_release_locked(pre_dev, pre_ino);
            }
        }
        stq_unlock(&g_stamp_lock);
    }
#endif
    if (busy_timeout_ms > 0) {
        sqlite3_busy_timeout(db, (int)busy_timeout_ms);
    }

#ifndef STQ_USE_SF_SQLITE3
    int reg_rc = sqlite3_create_function_v2(db, "stq_search_match", -1,
        STQ_SQLITE_UTF8 | STQ_SQLITE_DETERMINISTIC | STQ_SQLITE_INNOCUOUS,
        NULL, stq_search_match, NULL, NULL, NULL);
    if (reg_rc != 0) {
        sqlite3_close_v2(db);
#ifndef _WIN32
        if (stamp_tracked) {
            stq_lock(&g_stamp_lock);
            stq_stamp_release_locked(stamp_dev, stamp_ino);
            stq_unlock(&g_stamp_lock);
        }
#endif
        return -(int64_t)reg_rc;
    }
#endif
    int64_t handle = -(int64_t)STQ_SQLITE_NOMEM;
    stq_lock(&g_table_lock);
    for (uint32_t i = 0; i < STQ_MAX_DBS; i++) {
        if (STQ_LOAD(g_dbs[i].ptr) == NULL) {
            uint32_t gen = bump_gen(STQ_LOAD(g_dbs[i].gen));
            STQ_STORE(g_dbs[i].busy_timeout_ms, busy_timeout_ms > 0 ? busy_timeout_ms : 0);
#ifndef _WIN32
            g_dbs[i].stamp_tracked = stamp_tracked;
            g_dbs[i].stamp_dev = stamp_dev;
            g_dbs[i].stamp_ino = stamp_ino;
#endif
            STQ_OWNER_SET(g_dbs[i]);
            STQ_STORE(g_dbs[i].ptr, db);
            STQ_STORE(g_dbs[i].gen, gen);
            STQ_STORE(g_db_mem_ticks[i], 0u);
            STQ_STORE(g_db_schema_stale[i], 0u);
            STQ_STORE(g_db_rested[i], 0u);
            STQ_STORE(g_db_stmt_stale[i], 0u);
            handle = encode_handle(i, gen);
            if (++g_dbs_used > g_dbs_peak) g_dbs_peak = g_dbs_used;
            break;
        }
    }
    stq_unlock(&g_table_lock);

    if (handle <= 0) {
        sqlite3_close_v2(db);
#ifndef _WIN32
        if (stamp_tracked) {
            stq_lock(&g_stamp_lock);
            stq_stamp_release_locked(stamp_dev, stamp_ino);
            stq_unlock(&g_stamp_lock);
        }
#endif
    } else {
        stq_refresh_db_mem(slot_of(handle), db, 1);
    }
    return handle;
}

// An idle connection let go of by its holder, for another thread to take over (`stq_take_over`) instead of a close: its
// handle is refused from here on as a closed one's is, and what it is known by from now on is returned (0: not let go
// of, and its holder closes it: a statement still on it, a transaction open, a budget or stop word held, or an SQLite
// built for one thread). Its sums are told as a closed one's; what it holds of memory stays counted.
int64_t stq_let_go(int64_t db_h) {
#ifdef STQ_USE_SF_SQLITE3
    (void)db_h; // (an app's shell exports neither `sqlite3_threadsafe` nor `sqlite3_next_stmt`)
    return 0;
#else
    uint32_t slot = 0, gen = 0;
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL || !decode_handle(db_h, STQ_MAX_DBS, &slot, &gen) || !sqlite3_get_autocommit(db) ||
        g_budgets[slot].armed || g_budgets[slot].stop != NULL || sqlite3_threadsafe() == 0 ||
        sqlite3_next_stmt(db, NULL) != NULL) {
        return 0;
    }
    meter_close((int32_t)slot, 0);
    uint32_t next = bump_gen(gen);
    stq_lock(&g_table_lock);
    STQ_STORE(g_dbs[slot].gen, next);
    // (its next holder begins with no budget nor word of the last one's, as a connection just opened)
    memset(&g_budgets[slot], 0, sizeof g_budgets[slot]);
    stq_unlock(&g_table_lock);
    return encode_handle(slot, next);
#endif
}

// The calling thread is the holder from now on of a connection let go of (`stq_let_go`), its handle passed on under a
// lock both took, waiting `busy_timeout_ms` for another's lock.
int32_t stq_take_over(int64_t db_h, int32_t busy_timeout_ms) {
    uint32_t slot = 0, gen = 0;
    if (!decode_handle(db_h, STQ_MAX_DBS, &slot, &gen)) {
        return STQ_SQLITE_MISUSE;
    }
    int32_t ms = busy_timeout_ms > 0 ? busy_timeout_ms : 0;
    sqlite3 *db = NULL;
    stq_lock(&g_table_lock);
    if (STQ_LOAD(g_dbs[slot].ptr) != NULL && STQ_LOAD(g_dbs[slot].gen) == gen) {
        db = STQ_LOAD(g_dbs[slot].ptr);
        STQ_OWNER_SET(g_dbs[slot]);
        STQ_STORE(g_dbs[slot].busy_timeout_ms, ms);
    }
    stq_unlock(&g_table_lock);
    // (SQLite is called with the table's lock let go of)
    return db != NULL ? (int32_t)sqlite3_busy_timeout(db, (int)ms) : STQ_SQLITE_MISUSE;
}

// The handle tables' use (`what`: 0 connections now, 1 most at once, 2 statements now, 3 most at once): GET /status.
int64_t stq_table_use(int32_t what) {
    stq_lock(&g_table_lock);
    int64_t n = what == 0 ? g_dbs_used : what == 1 ? g_dbs_peak : what == 2 ? g_stmts_used : what == 3 ? g_stmts_peak : -1;
    stq_unlock(&g_table_lock);
    return n;
}

// During handover any actor may close the last connection. Apply this at close
// so the owner of each connection still makes all SQLite calls on its thread.
#ifndef STQ_USE_SF_SQLITE3
static int32_t g_no_ckpt_on_close_all = 0;
#endif

void stq_set_no_ckpt_on_close_all(int32_t enable) {
#ifdef STQ_USE_SF_SQLITE3
    (void)enable;
#else
    STQ_STORE(g_no_ckpt_on_close_all, enable ? 1 : 0);
#endif
}

int32_t stq_set_no_ckpt_on_close(int64_t db_h, int32_t enable) {
#ifdef STQ_USE_SF_SQLITE3
    (void)db_h;
    (void)enable;
    return 1; // The app does not expose sqlite3_db_config.
#else
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) return STQ_SQLITE_MISUSE;
    int mode = enable ? 1 : 0;
    int out = 0;
    int rc = sqlite3_db_config(db, STQ_SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, mode, &out);
    if (rc != 0) return (int32_t)rc;
    return out == mode ? 0 : 1; // SQLITE_ERROR
#endif
}

int32_t stq_set_qpsg(int64_t db_h, int32_t enable) {
#ifdef STQ_USE_SF_SQLITE3
    (void)db_h;
    return enable ? 0 : 1; // sf_sqlite3_open_v2 has it on for every connection, and nothing turns it off.
#else
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) return STQ_SQLITE_MISUSE;
    int mode = enable ? 1 : 0;
    int out = 0;
    int rc = sqlite3_db_config(db, STQ_SQLITE_DBCONFIG_ENABLE_QPSG, mode, &out);
    if (rc != 0) return (int32_t)rc;
    return out == mode ? 0 : 1; // SQLITE_ERROR
#endif
}

int32_t stq_close(int64_t db_h) {
    uint32_t slot = 0, gen = 0;
    if (!decode_handle(db_h, STQ_MAX_DBS, &slot, &gen)) {
        return STQ_SQLITE_MISUSE;
    }
    // (its sums told while the slot is still this connection's, so an open reusing the slot never meets them nor has
    // its own taken away, and outside the table's lock: a handle is closed by its holder alone, as every handle of
    // `sqlite_ffi` is; the closed sums' and the slot meter's locks are never held with the table's)
    if (lookup_db(db_h, NULL) == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    meter_close((int32_t)slot, 1);
    sqlite3 *db = NULL;
#ifndef _WIN32
    int stamp_tracked = 0;
    dev_t stamp_dev = 0;
    ino_t stamp_ino = 0;
#endif
    stq_lock(&g_table_lock);
    if (STQ_LOAD(g_dbs[slot].ptr) != NULL && STQ_LOAD(g_dbs[slot].gen) == gen) {
        db = STQ_LOAD(g_dbs[slot].ptr);
#ifndef _WIN32
        stamp_tracked = g_dbs[slot].stamp_tracked;
        stamp_dev = g_dbs[slot].stamp_dev;
        stamp_ino = g_dbs[slot].stamp_ino;
        g_dbs[slot].stamp_tracked = 0;
        g_dbs[slot].stamp_dev = 0;
        g_dbs[slot].stamp_ino = 0;
#endif
        // (the generation first: a stale lookup from here on fails before it could read the pointer)
        STQ_STORE(g_dbs[slot].gen, bump_gen(gen));
        STQ_STORE(g_dbs[slot].ptr, (sqlite3 *)NULL);
        STQ_STORE(g_dbs[slot].busy_timeout_ms, 0);
        STQ_STORE(g_db_mem_bytes[slot], (int64_t)0);
        STQ_STORE(g_db_schema_bytes[slot], (int64_t)0);
        STQ_STORE(g_db_stmt_bytes[slot], (int64_t)0);
        memset(&g_budgets[slot], 0, sizeof g_budgets[slot]);
        g_dbs_used--;
    }
    stq_unlock(&g_table_lock);
    if (db == NULL) {
        return STQ_SQLITE_MISUSE;
    }
#ifndef STQ_USE_SF_SQLITE3
    if (STQ_LOAD(g_no_ckpt_on_close_all) != 0) {
        int out = 0;
        (void)sqlite3_db_config(db, STQ_SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1, &out);
    }
#endif
    int32_t close_rc = (int32_t)sqlite3_close_v2(db);
#ifndef _WIN32
    if (stamp_tracked) {
        stq_lock(&g_stamp_lock);
        stq_stamp_release_locked(stamp_dev, stamp_ino);
        stq_unlock(&g_stamp_lock);
    }
#endif
    return close_rc;
}

void *stq_errmsg(int64_t db_h, int64_t *out_len) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return copy_cstr("invalid or closed db handle", out_len);
    }
    return copy_cstr(sqlite3_errmsg(db), out_len);
}

void *stq_errstr(int32_t rc, int64_t *out_len) {
    return copy_cstr(sqlite3_errstr((int)rc), out_len);
}

int32_t stq_exec(int64_t db_h, const char *sql) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL || sql == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    int32_t rc = (int32_t)sqlite3_exec(db, sql, NULL, NULL, NULL);
    stq_tick_db_mem(slot_of(db_h), db, stq_sql_ddl(sql, (int64_t)strlen(sql)));
    return rc;
}

int32_t stq_changes(int64_t db_h) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return 0;
    }
    return (int32_t)sqlite3_changes(db);
}

int64_t stq_total_changes(int64_t db_h) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return 0;
    }
    return sqlite3_total_changes64(db);
}

int32_t stq_autocommit(int64_t db_h) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return 1;
    }
    return (int32_t)sqlite3_get_autocommit(db);
}

int32_t stq_backup(int64_t dst_h, int64_t src_h) {
    sqlite3 *dst = lookup_db(dst_h, NULL);
    sqlite3 *src = lookup_db(src_h, NULL);
    if (dst == NULL || src == NULL || dst == src) {
        return STQ_SQLITE_MISUSE;
    }
    sqlite3_backup *b = sqlite3_backup_init(dst, "main", src, "main");
    if (b == NULL) {
        int err = sqlite3_errcode(dst);
        return (int32_t)(err != 0 ? err : 1);
    }
    int rc = sqlite3_backup_step(b, -1);
    int done = sqlite3_backup_finish(b);
    return (int32_t)(rc == 101 ? done : rc); // SQLITE_DONE: whatever finishing it said
}

int32_t stq_wal_checkpoint(int64_t db_h, int32_t mode, int32_t *out_log, int32_t *out_ckpt) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    int log_frames = -1;
    int ckpt_frames = -1;
    int rc = sqlite3_wal_checkpoint_v2(db, "main", (int)mode, &log_frames, &ckpt_frames);
    if (out_log != NULL) {
        *out_log = (int32_t)log_frames;
    }
    if (out_ckpt != NULL) {
        *out_ckpt = (int32_t)ckpt_frames;
    }
    return (int32_t)rc;
}

int32_t stq_libversion_number(void) {
    return (int32_t)sqlite3_libversion_number();
}

int32_t stq_has_vfs(const char *name) {
    return name != NULL && sqlite3_vfs_find(name) != NULL ? 1 : 0;
}

// (a lookup alone, never the table's lock: `scripts/sqlite-table-lock.py`)
int32_t stq_wal_hook_set(int64_t db_h, int (*cb)(void *, sqlite3 *, const char *, int), void *arg) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    (void)sqlite3_wal_hook(db, cb, cb != NULL ? arg : NULL);
    return 0;
}

static int query_busy_timeout_ms(sqlite3 *db, int fallback_ms) {
    sqlite3_stmt *stmt = NULL;
    int val = fallback_ms;
    if (sqlite3_prepare_v2(db, "PRAGMA busy_timeout", -1, &stmt, NULL) == 0 && stmt != NULL) {
        if (sqlite3_step(stmt) == 100) { // SQLITE_ROW
            val = (int)sqlite3_column_int64(stmt, 0);
        }
        sqlite3_finalize(stmt);
    }
    return val;
}

int32_t stq_wal_checkpoint_hard(
    int64_t db_h,
    int32_t mode,
    int32_t temp_busy_ms,
    int32_t *out_log,
    int32_t *out_ckpt) {
    int32_t open_busy = 0;
    sqlite3 *db = lookup_db(db_h, &open_busy);
    if (db == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    int prev_busy = query_busy_timeout_ms(db, (int)open_busy);
    sqlite3_busy_timeout(db, (int)(temp_busy_ms > 0 ? temp_busy_ms : 1000));
    int log_frames = -1;
    int ckpt_frames = -1;
    int rc = sqlite3_wal_checkpoint_v2(db, "main", (int)mode, &log_frames, &ckpt_frames);
    sqlite3_busy_timeout(db, prev_busy);
    if (out_log != NULL) {
        *out_log = (int32_t)log_frames;
    }
    if (out_ckpt != NULL) {
        *out_ckpt = (int32_t)ckpt_frames;
    }
    return (int32_t)rc;
}

int64_t stq_prepare(int64_t db_h, const char *sql, int32_t sql_len, int32_t *out_rc) {
    sqlite3 *db = lookup_db(db_h, NULL);
    if (db == NULL || sql == NULL) {
        if (out_rc != NULL) {
            *out_rc = STQ_SQLITE_MISUSE;
        }
        return 0;
    }
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(db, sql, (int)sql_len, &stmt, NULL);
    if (rc != 0 || stmt == NULL) {
        if (out_rc != NULL) {
            *out_rc = (int32_t)(rc != 0 ? rc : STQ_SQLITE_MISUSE);
        }
        return 0;
    }

    // (a length below 0 reads to the terminating NUL, as SQLite does)
    uint32_t ddl = (uint32_t)stq_sql_ddl(sql, sql_len >= 0 ? (int64_t)sql_len : (int64_t)strlen(sql));
    int64_t handle = 0;
    stq_lock(&g_table_lock);
    for (uint32_t i = 0; i < STQ_MAX_STMTS; i++) {
        if (STQ_LOAD(g_stmts[i].ptr) == NULL) {
            uint32_t gen = bump_gen(STQ_LOAD(g_stmts[i].gen));
            STQ_OWNER_SET(g_stmts[i]);
            STQ_STORE(g_stmts[i].db, db_h);
            STQ_STORE(g_stmts[i].ddl, ddl);
            STQ_STORE(g_stmts[i].ptr, stmt);
            STQ_STORE(g_stmts[i].gen, gen);
            handle = encode_handle(i, gen);
            if (++g_stmts_used > g_stmts_peak) g_stmts_peak = g_stmts_used;
            break;
        }
    }
    stq_unlock(&g_table_lock);

    if (handle == 0) {
        sqlite3_finalize(stmt);
        if (out_rc != NULL) {
            *out_rc = STQ_SQLITE_NOMEM;
        }
        return 0;
    }
    STQ_STORE(g_db_stmt_stale[slot_of(db_h)], 1u);
    if (out_rc != NULL) {
        *out_rc = 0;
    }
    return handle;
}

int32_t stq_finalize(int64_t stmt_h) {
    uint32_t slot = 0, gen = 0;
    if (!decode_handle(stmt_h, STQ_MAX_STMTS, &slot, &gen)) {
        return STQ_SQLITE_MISUSE;
    }
    sqlite3_stmt *stmt = NULL;
    int64_t db_h = 0;
    stq_lock(&g_table_lock);
    if (STQ_LOAD(g_stmts[slot].ptr) != NULL && STQ_LOAD(g_stmts[slot].gen) == gen) {
        STQ_OWNER_CHECK_AT(g_stmts[slot], stmt_h);
        stmt = STQ_LOAD(g_stmts[slot].ptr);
        db_h = STQ_LOAD(g_stmts[slot].db);
        STQ_STORE(g_stmts[slot].gen, bump_gen(gen));
        STQ_STORE(g_stmts[slot].ptr, (sqlite3_stmt *)NULL);
        g_stmts_used--;
    }
    stq_unlock(&g_table_lock);
    if (stmt == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    // (the connection it was prepared on, by its handle: one closed since, its slot another's, is not marked)
    if (decode_handle(db_h, STQ_MAX_DBS, &slot, &gen) && STQ_LOAD(g_dbs[slot].gen) == gen) {
        STQ_STORE(g_db_stmt_stale[slot], 1u);
    }
    return (int32_t)sqlite3_finalize(stmt);
}

int32_t stq_reset(int64_t stmt_h) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    return (int32_t)sqlite3_reset(stmt);
}

int32_t stq_clear_bindings(int64_t stmt_h) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    return (int32_t)sqlite3_clear_bindings(stmt);
}

int32_t stq_step(int64_t stmt_h) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    int32_t rc = (int32_t)sqlite3_step(stmt);
    if (rc == 101) { // SQLITE_DONE: a statement run whole, its connection's bytes paced as the meter's are
        uint32_t slot = 0, gen = 0;
        decode_handle(stmt_h, STQ_MAX_STMTS, &slot, &gen);
        // (the connection it was prepared on, by its handle: one closed since, its slot another's, is not looked at)
        int64_t db_h = STQ_LOAD(g_stmts[slot].db);
        sqlite3 *db = lookup_db(db_h, NULL);
        if (db != NULL) {
            stq_tick_db_mem(slot_of(db_h), db, STQ_LOAD(g_stmts[slot].ddl) != 0u);
        }
    }
    return rc;
}

// Single-owner thread contract (the file's head): only the thread holding a handle calls with it.
int32_t stq_stmt_readonly(int64_t stmt_h) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return 0;
    }
    return (int32_t)sqlite3_stmt_readonly(stmt);
}

int32_t stq_stmt_status(int64_t stmt_h, int32_t op, int32_t reset) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return 0;
    }
    return (int32_t)sqlite3_stmt_status(stmt, (int)op, (int)reset);
}

// Single-owner thread contract (the file's head): only the thread holding a handle calls with it.
int32_t stq_bind_parameter_count(int64_t stmt_h) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return 0;
    }
    return (int32_t)sqlite3_bind_parameter_count(stmt);
}

int32_t stq_bind_null(int64_t stmt_h, int32_t index) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    return (int32_t)sqlite3_bind_null(stmt, (int)index);
}

int32_t stq_bind_int64(int64_t stmt_h, int32_t index, int64_t value) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    return (int32_t)sqlite3_bind_int64(stmt, (int)index, value);
}

int32_t stq_bind_double(int64_t stmt_h, int32_t index, double value) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    return (int32_t)sqlite3_bind_double(stmt, (int)index, value);
}

int32_t stq_bind_text(int64_t stmt_h, int32_t index, const uint8_t *data, int32_t len) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    const char *p = (data != NULL) ? (const char *)data : "";
    return (int32_t)sqlite3_bind_text(stmt, (int)index, p, (int)len, STQ_SQLITE_TRANSIENT);
}

int32_t stq_bind_blob(int64_t stmt_h, int32_t index, const uint8_t *data, int32_t len) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return STQ_SQLITE_MISUSE;
    }
    const void *p = (data != NULL) ? (const void *)data : (const void *)"";
    return (int32_t)sqlite3_bind_blob(stmt, (int)index, p, (int)len, STQ_SQLITE_TRANSIENT);
}

int32_t stq_column_count(int64_t stmt_h) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return 0;
    }
    return (int32_t)sqlite3_column_count(stmt);
}

void *stq_column_name(int64_t stmt_h, int32_t index, int64_t *out_len) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return copy_bytes(NULL, 0, out_len);
    }
    return copy_cstr(sqlite3_column_name(stmt, (int)index), out_len);
}

int32_t stq_column_type(int64_t stmt_h, int32_t index) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return 5; // SQLITE_NULL
    }
    return (int32_t)sqlite3_column_type(stmt, (int)index);
}

int64_t stq_column_int64(int64_t stmt_h, int32_t index) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return 0;
    }
    return sqlite3_column_int64(stmt, (int)index);
}

double stq_column_double(int64_t stmt_h, int32_t index) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return 0.0;
    }
    return sqlite3_column_double(stmt, (int)index);
}

void *stq_column_text(int64_t stmt_h, int32_t index, int64_t *out_len) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return copy_bytes(NULL, 0, out_len);
    }
    const unsigned char *p = sqlite3_column_text(stmt, (int)index);
    int n = sqlite3_column_bytes(stmt, (int)index);
    return copy_bytes(p, n, out_len);
}

void *stq_column_blob(int64_t stmt_h, int32_t index, int64_t *out_len) {
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return copy_bytes(NULL, 0, out_len);
    }
    const void *p = sqlite3_column_blob(stmt, (int)index);
    int n = sqlite3_column_bytes(stmt, (int)index);
    return copy_bytes(p, n, out_len);
}

// Column `index`'s text (or blob) where SQLite holds it, `*out_len` its bytes: nothing allocated or copied. Good only
// till the statement steps, resets or is finalized, or the column is read as another kind; never `stq_free`d. NULL
// (and 0) for a stale handle, a SQL NULL or empty value, or SQLite out of memory, as `stq_column_text` answers them.
const void *stq_column_text_borrowed(int64_t stmt_h, int32_t index, int64_t *out_len) {
    if (out_len != NULL) {
        *out_len = 0;
    }
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return NULL;
    }
    const unsigned char *p = sqlite3_column_text(stmt, (int)index);
    int n = sqlite3_column_bytes(stmt, (int)index);
    if (p == NULL || n <= 0) {
        return NULL;
    }
    if (out_len != NULL) {
        *out_len = (int64_t)n;
    }
    return (const void *)p;
}

const void *stq_column_blob_borrowed(int64_t stmt_h, int32_t index, int64_t *out_len) {
    if (out_len != NULL) {
        *out_len = 0;
    }
    sqlite3_stmt *stmt = lookup_stmt(stmt_h);
    if (stmt == NULL) {
        return NULL;
    }
    const void *p = sqlite3_column_blob(stmt, (int)index);
    int n = sqlite3_column_bytes(stmt, (int)index);
    if (p == NULL || n <= 0) {
        return NULL;
    }
    if (out_len != NULL) {
        *out_len = (int64_t)n;
    }
    return p;
}

static void build_sci_candidate(char *buf, size_t cap, const char *digs, int k, int exp) {
    int p = 0;
    buf[p++] = digs[0];
    if (k > 1) {
        buf[p++] = '.';
        memcpy(buf + p, digs + 1, (size_t)(k - 1));
        p += k - 1;
    }
    snprintf(buf + p, cap - (size_t)p, "e%+03d", exp);
}

static int try_format_prec(double x, int prec, char digits[32], int *out_k, int *out_exp) {
    char sci[64];
    snprintf(sci, sizeof(sci), "%.*e", prec, x);

    char c0[32];
    int ck = 0;
    const char *p = sci;
    while (*p != '\0' && *p != 'e' && *p != 'E') {
        if (*p >= '0' && *p <= '9' && ck < (int)sizeof(c0) - 1) {
            c0[ck++] = *p;
        }
        p++;
    }
    c0[ck] = '\0';
    int cexp = (*p == 'e' || *p == 'E') ? atoi(p + 1) : 0;

    double p0 = strtod(sci, NULL);
    if (p0 == x) {
        memcpy(digits, c0, (size_t)ck + 1);
        *out_k = ck;
        *out_exp = cexp;
        return 1;
    }

    // At asymmetric rounding boundaries (e.g. powers of two where the upper half-ULP is
    // twice the lower half-ULP), c0 = round(x, k) can fall just outside x's rounding
    // interval while c0 + 1 (if p0 < x) or c0 - 1 (if p0 > x) lands inside and
    // round-trips to x. Monotonicity of strtod rules out the opposite direction.
    if (p0 < x) {
        char up[32];
        memcpy(up, c0, (size_t)ck + 1);
        int up_exp = cexp;
        int carry = 1;
        for (int i = ck - 1; i >= 0 && carry; i--) {
            if (up[i] == '9') {
                up[i] = '0';
            } else {
                up[i]++;
                carry = 0;
            }
        }
        if (carry) {
            up[0] = '1';
            for (int i = 1; i < ck; i++) {
                up[i] = '0';
            }
            up_exp = cexp + 1;
        }
        char up_sci[64];
        build_sci_candidate(up_sci, sizeof(up_sci), up, ck, up_exp);
        if (strtod(up_sci, NULL) == x) {
            memcpy(digits, up, (size_t)ck + 1);
            *out_k = ck;
            *out_exp = up_exp;
            return 1;
        }
        return 0;
    }

    char dn[32];
    memcpy(dn, c0, (size_t)ck + 1);
    int dn_exp = cexp;
    int all_zero_tail = 1;
    for (int i = 1; i < ck; i++) {
        if (dn[i] != '0') {
            all_zero_tail = 0;
            break;
        }
    }
    if (dn[0] == '1' && all_zero_tail) {
        for (int i = 0; i < ck; i++) {
            dn[i] = '9';
        }
        dn_exp = cexp - 1;
    } else {
        int borrow = 1;
        for (int i = ck - 1; i >= 0 && borrow; i--) {
            if (dn[i] == '0') {
                dn[i] = '9';
            } else {
                dn[i]--;
                borrow = 0;
            }
        }
    }
    char dn_sci[64];
    build_sci_candidate(dn_sci, sizeof(dn_sci), dn, ck, dn_exp);
    if (strtod(dn_sci, NULL) == x) {
        memcpy(digits, dn, (size_t)ck + 1);
        *out_k = ck;
        *out_exp = dn_exp;
        return 1;
    }
    return 0;
}

// Format a finite IEEE-754 double using ECMAScript Number::toString shortest-decimal rules
// (matching MoonBit/JS JSON.stringify: fixed notation for 1e-6 <= |d| < 1e21, otherwise
// shortest d[.ddd]e±exp with no leading zeros in exponent; -0.0 -> "0"; non-finite -> "null").
// Relies on the default "C" locale (LC_NUMERIC decimal point is '.'; stillfail-pion never
// calls setlocale).
void *stq_format_js_double(double value, int64_t *out_len) {
    if (value != value || (value - value) != 0.0) {
        return copy_cstr("null", out_len);
    }
    if (value == 0.0) {
        return copy_cstr("0", out_len);
    }
    int neg = value < 0.0;
    double x = neg ? -value : value;

    // Fast path for exact safe integers (|value| <= 2^53 - 1 < 1e21):
    // always plain decimal digits with zero snprintf/strtod calls.
    if (x <= 9007199254740991.0) {
        int64_t iv = (int64_t)x;
        if ((double)iv == x) {
            char out[32];
            char rev[24];
            int rlen = 0;
            uint64_t u = (uint64_t)iv;
            while (u > 0u) {
                rev[rlen++] = (char)('0' + (u % 10u));
                u /= 10u;
            }
            int pos = 0;
            if (neg) {
                out[pos++] = '-';
            }
            while (rlen > 0) {
                out[pos++] = rev[--rlen];
            }
            return copy_bytes(out, pos, out_len);
        }
    }

    char digits[32];
    int k = 0;
    int exp = 0;
    // Start from prec = 16 (17 significant digits, guaranteed round-trip for IEEE-754 binary64).
    // Stripping trailing zeros tightens the upper bound for short decimals (e.g. 0.5 -> hi = 0),
    // then binary search finds the exact minimum prec in at most 4 steps instead of 17.
    int hi = 16;
    if (try_format_prec(x, 16, digits, &k, &exp)) {
        while (k > 1 && digits[k - 1] == '0') {
            k--;
        }
        digits[k] = '\0';
        hi = k - 1;
    }
    int lo = 0;
    while (lo < hi) {
        int mid = lo + (hi - lo) / 2;
        char cand[32];
        int ck = 0;
        int cexp = 0;
        if (try_format_prec(x, mid, cand, &ck, &cexp)) {
            memcpy(digits, cand, (size_t)ck + 1);
            k = ck;
            exp = cexp;
            hi = mid;
        } else {
            lo = mid + 1;
        }
    }

    while (k > 1 && digits[k - 1] == '0') {
        k--;
    }
    digits[k] = '\0';

    int n = exp + 1;

    char out[64];
    int pos = 0;
    if (neg) {
        out[pos++] = '-';
    }
    if (k <= n && n <= 21) {
        memcpy(out + pos, digits, (size_t)k);
        pos += k;
        for (int i = 0; i < n - k; i++) {
            out[pos++] = '0';
        }
        out[pos] = '\0';
    } else if (0 < n && n <= 21) {
        memcpy(out + pos, digits, (size_t)n);
        pos += n;
        out[pos++] = '.';
        memcpy(out + pos, digits + n, (size_t)(k - n));
        pos += k - n;
        out[pos] = '\0';
    } else if (-6 < n && n <= 0) {
        out[pos++] = '0';
        out[pos++] = '.';
        for (int i = 0; i < -n; i++) {
            out[pos++] = '0';
        }
        memcpy(out + pos, digits, (size_t)k);
        pos += k;
        out[pos] = '\0';
    } else {
        out[pos++] = digits[0];
        if (k > 1) {
            out[pos++] = '.';
            memcpy(out + pos, digits + 1, (size_t)(k - 1));
            pos += k - 1;
        }
        int abs_exp = exp < 0 ? -exp : exp;
        pos += snprintf(out + pos, sizeof(out) - (size_t)pos, "e%c%d", exp >= 0 ? '+' : '-', abs_exp);
    }
    return copy_bytes(out, pos, out_len);
}

void stq_free(void *ptr) {
    free(ptr);
}
