// Private CoW staging. No fallback to a byte copy, even on a volume that
// supported cloning when probed. Published files still use sts_clone_file_only.
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include "station_sys.h"
#if defined(__linux__) || defined(__APPLE__)
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __linux__
#include <linux/fs.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#else
#include <sys/clonefile.h>
#include <sys/time.h>
#endif

int32_t sts_entry_info(const char *path, int64_t *info) {
    struct stat st;
    if (lstat(path, &st)) return errno == ENOENT ? 0 : -1;
    info[0] = st.st_dev;
    info[1] = st.st_size;
#ifdef __APPLE__
    struct timespec t = st.st_mtimespec;
#else
    struct timespec t = st.st_mtim;
#endif
    info[2] = (int64_t)((uint64_t)t.tv_sec * 1000000000u + t.tv_nsec);
    return S_ISREG(st.st_mode) ? 1 : S_ISDIR(st.st_mode) ? 2 : S_ISLNK(st.st_mode) ? 3 : 4;
}

int32_t sts_stage_clone(const char *src, const char *dst) {
    int in = open(src, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (in < 0) return -1;
    struct stat st;
    if (fstat(in, &st) || !S_ISREG(st.st_mode)) {
        close(in);
        return -5;
    }
#ifdef __APPLE__
    // The standalone C host does not link the Rust shell. Clone the open file,
    // and keep its per-file sync because APFS has no syncfs equivalent here.
    if (fclonefileat(in, AT_FDCWD, dst, CLONE_NOFOLLOW)) {
        int rc = errno == EEXIST ? -7 : errno == ENOTSUP || errno == EXDEV ? -8 : -1;
        close(in);
        return rc;
    }
    close(in);
    int out = open(dst, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    int rc = -1;
    if (out >= 0) {
        if (futimes(out, NULL) == 0) {
            int status;
            do { status = fsync(out); } while (status && errno == EINTR);
            if (!status) rc = 1;
        }
        if (close(out)) rc = -1;
    }
    if (rc < 0) unlink(dst);
    return rc;
#else
    int out = open(dst, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (out < 0) {
        int rc = errno == EEXIST ? -7 : -1;
        close(in);
        return rc;
    }
    int rc = 1;
    if (ioctl(out, FICLONE, in)) {
        rc = errno == EXDEV || errno == EOPNOTSUPP || errno == EINVAL || errno == ENOSYS ||
             errno == ENOTTY || errno == EPERM ? -8 : -1;
    } else if (fchmod(out, st.st_mode & 0777)) rc = -1;
    if (close(out)) rc = -1;
    close(in);
    if (rc < 0) unlink(dst);
    return rc;
#endif
}

int32_t sts_sync_dir(const char *path, int32_t batch) {
    int fd = open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return 0;
    int rc;
    do {
#ifdef __linux__
        rc = batch ? syncfs(fd) : fsync(fd);
#else
        (void)batch;
        rc = fsync(fd);
#endif
    } while (rc < 0 && errno == EINTR);
    return close(fd) == 0 && rc == 0;
}

int32_t sts_rename_excl(const char *src, const char *dst) {
#ifdef __linux__
    if (!syscall(SYS_renameat2, AT_FDCWD, src, AT_FDCWD, dst, RENAME_NOREPLACE)) return 1;
    if (errno != EINVAL && errno != ENOSYS && errno != EOPNOTSUPP) return 0;
    struct stat st;
    if (lstat(src, &st) || !S_ISREG(st.st_mode) || link(src, dst)) return 0;
    (void)unlink(src);
    return 1;
#else
    return renamex_np(src, dst, RENAME_EXCL) == 0;
#endif
}
#elif defined(_WIN32)
// Windows has no directory fsync here. Check the directory without following links.
int32_t sts_sync_dir(const char *path, int32_t batch) {
    (void)batch;
    if (path == NULL || path[0] == '\0') return 0;
    wchar_t *w = utf8_to_wide(path);
    if (w == NULL) return 0;
    HANDLE h = CreateFileW(w, FILE_READ_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING,
                           FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    free(w);
    if (h == INVALID_HANDLE_VALUE) return 0;
    FILE_ATTRIBUTE_TAG_INFO info;
    BOOL ok = GetFileInformationByHandleEx(h, FileAttributeTagInfo, &info, (DWORD)sizeof(info));
    CloseHandle(h);
    if (!ok || !(info.FileAttributes & FILE_ATTRIBUTE_DIRECTORY)) return 0;
    // Reject name surrogates (symlinks and junctions), but allow cloud directories.
    if ((info.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) && (info.ReparseTag & 0x20000000u)) return 0;
    return 1;
}
#else
int32_t sts_sync_dir(const char *p, int32_t b) { (void)p; (void)b; return 0; }
#endif

#if !defined(__linux__) && !defined(__APPLE__)
int32_t sts_entry_info(const char *p, int64_t *v) { (void)p; (void)v; return -1; }
int32_t sts_stage_clone(const char *s, const char *d) { (void)s; (void)d; return -8; }
int32_t sts_rename_excl(const char *s, const char *d) { (void)s; (void)d; return 0; }
#endif
