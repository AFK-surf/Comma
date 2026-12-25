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
// errSecUnimplemented
void *comma_keychain_read(const char *service, const char *account, int64_t *out_len, int32_t *out_status) { (void)service; (void)account; *out_len = -1; *out_status = -4; return NULL; }
void comma_keychain_free(void *p, int64_t n) { (void)p; (void)n; }
#endif

// The system's proxy settings as Windows keeps them (secret_win.c). Elsewhere the Pion code reads them itself
// (environment, `scutil --proxy`, GNOME's gsettings, KDE's kioslaverc): none here.
void *comma_system_proxy(int64_t *out_len) { *out_len = -1; return NULL; }

// The system's own run of a proxy script: Windows (secret_win.c) and Apple's (secret_apple.c) have one. None here.
#if !defined(__APPLE__)
void *comma_pac_proxies(const char *target, const char *script, int32_t timeout_ms, int64_t *out_len) {
    (void)target; (void)script; (void)timeout_ms;
    *out_len = -1;
    return NULL;
}
#endif

// The freedesktop Secret Service (org.freedesktop.secrets: GNOME Keyring, KWallet, KeePassXC) through libsecret,
// loaded when it is there (dlopen: a desktop without it still runs, its secrets kept in memory only). One item per
// (profile, account): profile is the app's data directory, so channels and profiles never share a bearer.
// `COMMA_SECRET_SERVICE=off` turns it off (the secrets stay in memory). Elsewhere (macOS and iOS: the Keychain;
// Android: the Keystore) it is not here.
#if defined(__linux__) && !defined(__ANDROID__)
#include <dlfcn.h>
#include <pthread.h>

typedef struct { const char *name; int type; } comma_ss_attribute;
// libsecret's SecretSchema, field for field (secret-schema.h).
typedef struct {
    const char *name;
    int flags;
    comma_ss_attribute attributes[32];
    int reserved;
    void *reserved1, *reserved2, *reserved3, *reserved4, *reserved5, *reserved6, *reserved7;
} comma_ss_schema;
typedef struct { uint32_t domain; int code; char *message; } comma_ss_error;

typedef int (*comma_ss_store_fn)(const comma_ss_schema *, const char *, const char *, const char *, void *, comma_ss_error **, ...);
typedef char *(*comma_ss_lookup_fn)(const comma_ss_schema *, void *, comma_ss_error **, ...);
typedef int (*comma_ss_clear_fn)(const comma_ss_schema *, void *, comma_ss_error **, ...);
typedef void (*comma_ss_free_fn)(char *);
typedef void (*comma_ss_error_free_fn)(comma_ss_error *);

static const comma_ss_schema COMMA_SS_SCHEMA = {
    "surf.comma.desktop", 0, { { "profile", 0 }, { "account", 0 }, { NULL, 0 } }, 0, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
};

static struct {
    int here;
    comma_ss_store_fn store;
    comma_ss_lookup_fn lookup;
    comma_ss_clear_fn clear;
    comma_ss_free_fn free_password;
    comma_ss_error_free_fn free_error;
} comma_ss;
static pthread_once_t comma_ss_once = PTHREAD_ONCE_INIT;

static void comma_ss_drop(comma_ss_error *e) {
    if (e && comma_ss.free_error) comma_ss.free_error(e);
}

static void comma_ss_load(void) {
    const char *off = getenv("COMMA_SECRET_SERVICE");
    if (off && strcmp(off, "off") == 0) return;
    // No session bus, no Secret Service (and libsecret would only fail after trying to start one).
    const char *bus = getenv("DBUS_SESSION_BUS_ADDRESS");
    if (!bus || !*bus) {
        const char *run = getenv("XDG_RUNTIME_DIR");
        char path[4096];
        struct stat st;
        if (!run || !*run || snprintf(path, sizeof path, "%s/bus", run) >= (int)sizeof path || stat(path, &st) != 0) return;
    }
    void *lib = dlopen("libsecret-1.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!lib) return;
    comma_ss.store = (comma_ss_store_fn)dlsym(lib, "secret_password_store_sync");
    comma_ss.lookup = (comma_ss_lookup_fn)dlsym(lib, "secret_password_lookup_sync");
    comma_ss.clear = (comma_ss_clear_fn)dlsym(lib, "secret_password_clear_sync");
    comma_ss.free_password = (comma_ss_free_fn)dlsym(lib, "secret_password_free");
    comma_ss.free_error = (comma_ss_error_free_fn)dlsym(lib, "g_error_free");
    if (!comma_ss.store || !comma_ss.lookup || !comma_ss.clear || !comma_ss.free_password || !comma_ss.free_error) return;
    // A lookup of an item that is never written: it answers (nothing, no error) only when a Secret Service runs.
    comma_ss_error *err = NULL;
    char *got = comma_ss.lookup(&COMMA_SS_SCHEMA, NULL, &err, "profile", "", "account", "comma.probe", (char *)NULL);
    if (got) comma_ss.free_password(got);
    if (err) { comma_ss_drop(err); return; }
    comma_ss.here = 1;
}

int32_t comma_secret_service_here(void) {
    pthread_once(&comma_ss_once, comma_ss_load);
    return comma_ss.here;
}

int32_t comma_secret_service_set(const char *profile, const char *account, const char *data) {
    if (!comma_secret_service_here()) return -4;
    char label[512];
    snprintf(label, sizeof label, "Comma (%s)", account);
    comma_ss_error *err = NULL;
    int ok = comma_ss.store(&COMMA_SS_SCHEMA, "default", label, data, NULL, &err, "profile", profile, "account", account, (char *)NULL);
    if (err) { comma_ss_drop(err); return -1; }
    return ok ? 0 : -1;
}

// The item's secret (malloc'ed) and length; length -1 when there is none, -2 when the Secret Service failed.
void *comma_secret_service_get(const char *profile, const char *account, int64_t *out_len) {
    *out_len = -2;
    if (!comma_secret_service_here()) return NULL;
    comma_ss_error *err = NULL;
    char *got = comma_ss.lookup(&COMMA_SS_SCHEMA, NULL, &err, "profile", profile, "account", account, (char *)NULL);
    if (err) { if (got) comma_ss.free_password(got); comma_ss_drop(err); return NULL; }
    if (!got) { *out_len = -1; return NULL; }
    size_t n = strlen(got);
    char *out = malloc(n + 1);
    if (out) { memcpy(out, got, n + 1); *out_len = (int64_t)n; }
    comma_ss.free_password(got);
    return out;
}

int32_t comma_secret_service_delete(const char *profile, const char *account) {
    if (!comma_secret_service_here()) return -4;
    comma_ss_error *err = NULL;
    (void)comma_ss.clear(&COMMA_SS_SCHEMA, NULL, &err, "profile", profile, "account", account, (char *)NULL);
    if (err) { comma_ss_drop(err); return -1; }
    return 0;
}
#else
int32_t comma_secret_service_here(void) { return 0; }
int32_t comma_secret_service_set(const char *profile, const char *account, const char *data) { (void)profile; (void)account; (void)data; return -4; }
void *comma_secret_service_get(const char *profile, const char *account, int64_t *out_len) { (void)profile; (void)account; *out_len = -2; return NULL; }
int32_t comma_secret_service_delete(const char *profile, const char *account) { (void)profile; (void)account; return -4; }
#endif
#endif
