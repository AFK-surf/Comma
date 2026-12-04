// A secret kept in a file only its user can read: created 0600 (O_EXCL temp file, fsync, rename), never widened.
// Windows has its own (secret_win.c: the same file, sealed with DPAPI). Android builds this file inside
// secret_android.c, which seals the bytes with a key of the Android Keystore: it renames the plain file functions
// (`COMMA_SECRET_PLAIN`) and defines the store's own (`COMMA_SECRET_SEALS`).
#ifndef _WIN32
#ifndef COMMA_SECRET_PLAIN
#define COMMA_SECRET_PLAIN(name) name
#endif
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// `n` bytes of `data` put in the file at `path` whole or not at all (0600, temp file, fsync, rename).
static int32_t secret_write_bytes(const char *path, const void *bytes, size_t n) {
    const char *data = (const char *)bytes;
    char tmp[4096];
    if (snprintf(tmp, sizeof tmp, "%s.tmp.%ld", path, (long)getpid()) >= (int)sizeof tmp) return -1;
    unlink(tmp);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0) return -2;
    size_t off = 0;
    while (off < n) {
        ssize_t w = write(fd, data + off, n - off);
        if (w < 0) { if (errno == EINTR) continue; close(fd); unlink(tmp); return -3; }
        off += (size_t)w;
    }
    if (fsync(fd) != 0 || close(fd) != 0) { unlink(tmp); return -4; }
    if (rename(tmp, path) != 0) { unlink(tmp); return -5; }
    return 0;
}

int32_t COMMA_SECRET_PLAIN(comma_secret_file_write)(const char *path, const char *data) {
    return secret_write_bytes(path, data, strlen(data));
}

// The file's bytes (malloc'ed) and length; length -1 when the file is not there, -2 on any other failure.
void *COMMA_SECRET_PLAIN(comma_secret_file_read)(const char *path, int64_t *out_len) {
    *out_len = -2;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) { if (errno == ENOENT) *out_len = -1; return NULL; }
    struct stat st;
    // Refuse a file others can read or write: it was not written by this store.
    if (fstat(fd, &st) != 0 || (st.st_mode & 077) != 0 || st.st_uid != getuid()) { close(fd); return NULL; }
    size_t cap = (size_t)st.st_size + 1, len = 0;
    char *buf = malloc(cap);
    if (!buf) { close(fd); return NULL; }
    for (;;) {
        ssize_t r = read(fd, buf + len, cap - len);
        if (r < 0) { if (errno == EINTR) continue; free(buf); close(fd); return NULL; }
        if (r == 0) break;
        len += (size_t)r;
        if (len == cap) { cap *= 2; char *nb = realloc(buf, cap); if (!nb) { free(buf); close(fd); return NULL; } buf = nb; }
    }
    close(fd);
    *out_len = (int64_t)len;
    return buf;
}

int32_t comma_secret_file_mode(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
    return (int32_t)(st.st_mode & 0777);
}

// The file's bytes as they are on disk: here the secret itself (nothing seals it; its mode keeps others out).
#ifndef COMMA_SECRET_SEALS
void *comma_secret_raw_read(const char *path, int64_t *out_len) { return comma_secret_file_read(path, out_len); }
int32_t comma_secret_raw_write(const char *path, const char *data) { return comma_secret_file_write(path, data); }
int32_t comma_secret_sealed(void) { return 0; }
#endif

int32_t comma_secret_unlink(const char *path) {
    return (unlink(path) == 0 || errno == ENOENT) ? 0 : -1;
}

void comma_secret_free(void *p) { free(p); }

// OS randomness for PKCE verifiers, OAuth state and the core's id seed.
#if defined(__APPLE__) || defined(__ANDROID__)
#include <stdlib.h>
int32_t comma_random(unsigned char *buf, int32_t n) { arc4random_buf(buf, (size_t)n); return 0; }
#else
#include <sys/random.h>
int32_t comma_random(unsigned char *buf, int32_t n) {
    int32_t off = 0;
    while (off < n) {
        ssize_t r = getrandom(buf + off, (size_t)(n - off), 0);
        if (r < 0) { if (errno == EINTR) continue; return -1; }
        off += (int32_t)r;
    }
    return 0;
}
#endif

// The running program's own path: Windows answers it (secret_win.c); here the caller finds it itself (/proc/self/exe,
// argv[0]), so none.
void *comma_exe_path(int64_t *out_len) { *out_len = -1; return NULL; }

// The login Keychain is macOS's (secret_apple.c). Elsewhere these answer "not here" so one build of the Pion code
// links on every platform and picks its store at run time (`keychain_available`).
#if defined(__APPLE__)
int32_t comma_keychain_here(void) { return 1; }
#else
int32_t comma_keychain_here(void) { return 0; }
// errSecUnimplemented
int32_t comma_keychain_set(const char *service, const char *account, const char *data) { (void)service; (void)account; (void)data; return -4; }
void *comma_keychain_get(const char *service, const char *account, int64_t *out_len) { (void)service; (void)account; if (out_len) *out_len = -2; return NULL; }
int32_t comma_keychain_delete(const char *service, const char *account) { (void)service; (void)account; return -4; }
#endif
#endif
