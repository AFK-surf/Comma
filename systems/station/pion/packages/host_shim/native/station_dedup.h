// Included once from station_host.c. No Pion pointers survive a call. Only
// submission and cancellation cross threads, never the walk or hash state.
#include <stdatomic.h>
typedef struct sd_token {
    struct sd_token *next;
    atomic_int stopped;
    size_t len;
    char key[];
} sd_token;
static sth_lock_t sd_lock = STH_LOCK_INIT;
static sd_token *sd_active;

int64_t sth_dd_register(const char *key, int len) {
    sd_token *t = malloc(sizeof(*t) + (size_t)len);
    if (!t) abort();
    atomic_init(&t->stopped, 0);
    t->len = (size_t)len;
    memcpy(t->key, key, t->len);
    sth_lock(&sd_lock);
    t->next = sd_active;
    sd_active = t;
    sth_unlock(&sd_lock);
    return (intptr_t)t;
}

int sth_dd_cancel(const char *key, int len, int all) {
    int n = 0;
    sth_lock(&sd_lock);
    for (sd_token *t = sd_active; t; t = t->next) {
        if (all || (t->len == (size_t)len && !memcmp(t->key, key, t->len))) {
            atomic_store_explicit(&t->stopped, 1, memory_order_release);
            n++;
        }
    }
    sth_unlock(&sd_lock);
    return n;
}

int sth_dd_stopped(int64_t id) {
    return atomic_load_explicit(&((sd_token *)(intptr_t)id)->stopped, memory_order_acquire);
}

void sth_dd_finish(int64_t id) {
    sd_token *t = (sd_token *)(intptr_t)id;
    sth_lock(&sd_lock);
    sd_token **slot = &sd_active;
    while (*slot != t) slot = &(*slot)->next;
    *slot = t->next;
    sth_unlock(&sd_lock);
    free(t);
}

void sth_dd_reply(int64_t id, const uint8_t *json, int len) {
    // Workers join before shell shutdown. Reuse the normal completion lane.
    shell_completed(NULL, id, json, (size_t)len, NULL, 0, NULL, 0, 0);
}

#ifdef __linux__
#include <linux/fs.h>
#include <sys/ioctl.h>
#include <sys/statvfs.h>
#include <sys/random.h>
int sth_dd_platform(void) { return 0; }

#include <limits.h>

// A trailing slash or /. would make the kernel follow a final symlink.
static int sd_trim_root(const char *path, char trimmed[PATH_MAX]) {
    if (!path || !*path) { errno = EINVAL; return -1; }
    size_t n = strnlen(path, PATH_MAX);
    if (n == PATH_MAX) { errno = ENAMETOOLONG; return -1; }
    while (n > 1) {
        if (path[n - 1] == '/') --n;
        else if (path[n - 1] == '.' && path[n - 2] == '/') --n;
        else break;
    }
    memcpy(trimmed, path, n);
    trimmed[n] = 0;
    return 0;
}

static int sd_open_root(const char *path) {
    char trimmed[PATH_MAX];
    if (sd_trim_root(path, trimmed)) return -1;
    int fd = open(trimmed, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0 && (errno == ENOTDIR || errno == ELOOP)) {
        int err = errno;
        struct stat lst;
        errno = !lstat(trimmed, &lst) && S_ISLNK(lst.st_mode) ? ELOOP : err;
    }
    return fd;
}

// Below the root, open each component without following links.
static int sd_openat(int root, const char *path, int flags) {
    if (root < 0 || !path || !*path || *path == '/') { errno = EINVAL; return -1; }
    const int dirs = O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_RDONLY;
    int fd = root;
    while (fd >= 0) {
        while (*path == '/') ++path;
        if (!*path) break;
        size_t n = strcspn(path, "/");
        if (path[0] == '.' && (n == 1 || (n == 2 && path[1] == '.'))) {
            if (fd != root) close(fd);
            errno = EINVAL;
            return -1;
        }
        char part[256];
        if (n >= sizeof(part)) { if (fd != root) close(fd); return -1; }
        memcpy(part, path, n);
        part[n] = 0;
        path += n;
        int child = openat(fd, part, *path ? dirs : flags | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (fd != root) close(fd);
        fd = child;
    }
    return fd == root ? -1 : fd;
}

int64_t sth_dd_free(const char *root) {
    struct statvfs fs;
    int fd = sd_open_root(root);
    if (fd < 0) return -1;
    int rc = fstatvfs(fd, &fs);
    close(fd);
    return rc ? -1 : (int64_t)(fs.f_bavail * fs.f_frsize);
}

// SAME returns bytes (including zero), DIFFERS returns -1, errors -2.
// Only the probe asks for the original errno.
static int64_t sd_range(int a, int b, int64_t off, int64_t n, int *err) {
    union {
        struct file_dedupe_range header;
        unsigned char storage[sizeof(struct file_dedupe_range) + sizeof(struct file_dedupe_range_info)];
    } req;
    memset(&req, 0, sizeof(req));
    struct file_dedupe_range *r = &req.header;
    r->src_offset = off;
    r->src_length = n;
    r->dest_count = 1;
    r->info[0].dest_fd = b;
    r->info[0].dest_offset = off;
    if (ioctl(a, FIDEDUPERANGE, r)) *err = errno;
    else if (r->info[0].status == FILE_DEDUPE_RANGE_SAME) return r->info[0].bytes_deduped;
    else if (r->info[0].status == FILE_DEDUPE_RANGE_DIFFERS) return -1;
    else *err = -r->info[0].status;
    return -2;
}

int64_t sth_dd_range(int a, int b, int64_t off, int64_t n) {
    int err;
    return sd_range(a, b, off, n, &err);
}

static int sd_tmp(int dir) {
    int fd = openat(dir, ".", O_TMPFILE | O_RDWR | O_CLOEXEC, 0600);
    if (fd >= 0) return fd;
    uint64_t salt;
    if (getrandom(&salt, sizeof(salt), 0) != sizeof(salt)) { errno = EIO; return -1; }
    char name[48];
    snprintf(name, sizeof(name), ".sf-dedup-probe.%llx", (unsigned long long)salt);
    fd = openat(dir, name, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd >= 0 && unlinkat(dir, name, 0)) { close(fd); return -1; }
    return fd;
}

int sth_dd_root(const char *path, int64_t *out) {
    out[0] = out[1] = 0;
    int fd = sd_open_root(path);
    struct stat st;
    if (fd < 0) {
        int err = errno;
        if (err == ELOOP) {
            char trimmed[PATH_MAX];
            if (!sd_trim_root(path, trimmed) && !stat(trimmed, &st) && S_ISDIR(st.st_mode))
                out[0] = err;
        } else if (err != ENOENT && err != ENOTDIR) {
            out[0] = err;
        }
        return -1;
    }
    struct statvfs fs;
    if (fstat(fd, &st)) { out[0] = errno; close(fd); return -1; }
    out[0] = st.st_dev;
    out[1] = fstatvfs(fd, &fs) || !fs.f_bsize ? 4096 : fs.f_bsize;
    return fd;
}

int sth_dd_probe(int dir, int64_t block) {
    unsigned char buf[65536];
    size_t n = block > 65536 ? 65536 : (size_t)block;
    memset(buf, 0x5a, n);
    int a = sd_tmp(dir);
    if (a < 0) return -errno;
    int b = sd_tmp(dir);
    int result = 1;
    if (b < 0) result = -errno;
    else {
        int err = 0;
        if (write(a, buf, n) != (ssize_t)n || write(b, buf, n) != (ssize_t)n)
            result = errno ? -errno : -EIO;
        else if (sd_range(a, b, 0, n, &err) == -2) {
            result = (err == EOPNOTSUPP || err == ENOSYS || err == EXDEV ||
                      err == EINVAL || err == ENOTTY) ? 0 : -err;
        }
        close(b);
    }
    close(a);
    return result;
}

void sth_dd_close(int fd) { if (fd >= 0) close(fd); }

DIR *sth_dd_dir(const char *root_path, const char *rel, int64_t dev, int64_t *cursor) {
    int rfd = sd_open_root(root_path);
    if (rfd < 0) return NULL;
    int fd = rfd;
    if (rel && *rel) {
        fd = sd_openat(rfd, rel, O_DIRECTORY);
        close(rfd);
        if (fd < 0) return NULL;
    }
    struct stat s;
    if (fstat(fd, &s) || s.st_dev != (dev_t)dev ||
        (cursor[0] && (s.st_ino != (ino_t)cursor[0] || lseek(fd, cursor[1], SEEK_SET) < 0))) {
        close(fd);
        return NULL;
    }
    cursor[0] = s.st_ino;
    DIR *dir = fdopendir(fd);
    if (!dir) close(fd);
    return dir;
}

void sth_dd_end(DIR *dir) { closedir(dir); }

// cursor = directory inode, d_off, entries seen. Only copy retained names.
int sth_dd_next(DIR *dir, int64_t dev, int64_t min, int64_t max,
                int64_t *cursor, int64_t *meta, char *name) {
    struct dirent *ent;
    while ((ent = readdir(dir))) {
        cursor[1] = ent->d_off;
        cursor[2]++;
        const char *p = ent->d_name;
        if (!strcmp(p, ".") || !strcmp(p, "..") || !strcmp(p, ".git")) continue;
        struct stat s;
        if (fstatat(dirfd(dir), p, &s, AT_SYMLINK_NOFOLLOW) || s.st_dev != (dev_t)dev) return 0;
        int is_dir = S_ISDIR(s.st_mode);
        if (!is_dir && (!S_ISREG(s.st_mode) || s.st_nlink != 1 || s.st_size < min || s.st_size > max)) return 0;
        size_t n = strlen(p);
        if (n > 255) return 0;
        memcpy(name, p, n);
        meta[0] = s.st_ino;
        meta[1] = is_dir ? -1 : s.st_size;
        meta[2] = s.st_mtim.tv_sec;
        meta[3] = s.st_mtim.tv_nsec;
        return (int)n;
    }
    return -1;
}

int sth_dd_file(int root, const char *path, int64_t dev, int64_t ino, int64_t size,
                int64_t sec, int64_t ns, int writeable, int64_t off) {
    if (root < 0) return -1;
    int fd = sd_openat(root, path, writeable ? O_RDWR : O_RDONLY);
    if (fd < 0 && writeable) fd = sd_openat(root, path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat s;
    if (fstat(fd, &s) || !S_ISREG(s.st_mode) || s.st_nlink != 1 ||
        s.st_dev != (dev_t)dev || s.st_ino != (ino_t)ino || s.st_size != size ||
        s.st_mtim.tv_sec != sec || s.st_mtim.tv_nsec != ns) {
        close(fd);
        return -1;
    }
    if (off && lseek(fd, off, SEEK_SET) != off) { close(fd); return -2; }
    return fd;
}

// The caller yields only at 256 KiB boundaries. The eight chaining words and
// offset therefore fully describe a partial hash, with no tail to retain.
int sth_dd_hash(int fd, uint8_t *buf, uint8_t *state, int64_t off, int64_t size) {
    uint32_t st[8] = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
                      0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
    if (off) memcpy(st, state, 32);
    size_t len = size - off > 262144 ? 262144 : (size_t)(size - off);
    for (size_t got = 0; got < len;) {
        ssize_t n = read(fd, buf + got, len - got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        got += (size_t)n;
    }
    sth_sha256_blocks(st, buf, len / 64);
    if (off + (int64_t)len == size) {
        uint8_t tail[128] = {0};
        size_t rem = len % 64, end = rem < 56 ? 64 : 128;
        memcpy(tail, buf + len - rem, rem);
        tail[rem] = 128;
        for (int i = 0; i < 8; ++i) tail[end-1-i] = (uint8_t)(((uint64_t)size << 3) >> (8*i));
        sth_sha256_block(st, tail);
        if (end > 64) sth_sha256_block(st, tail + 64);
        for (int i = 0; i < 8; ++i) st[i] = __builtin_bswap32(st[i]);
    }
    memcpy(state, st, 32);
    return (int)len;
}
#else
int sth_dd_platform(void) {
#ifdef __APPLE__
    return 1;
#else
    return 2;
#endif
}
// Unreachable on unsupported platforms, but required by the shared Pion object.
int64_t sth_dd_free(const char *p) { (void)p; return -1; }
int sth_dd_root(const char *p, int64_t *m) { (void)p; (void)m; return -1; }
int sth_dd_probe(int fd, int64_t n) { (void)fd; (void)n; return 0; }
void sth_dd_close(int fd) { (void)fd; }
void *sth_dd_dir(const char *p, const char *rel, int64_t d, int64_t *c) { (void)p; (void)rel; (void)d; (void)c; return NULL; }
void sth_dd_end(void *p) { (void)p; }
int sth_dd_next(void *p, int64_t d, int64_t l, int64_t h, int64_t *c, int64_t *m, char *s) {
    (void)p; (void)d; (void)l; (void)h; (void)c; (void)m; (void)s; return -1;
}
int sth_dd_file(int root, const char *p, int64_t d, int64_t i, int64_t n, int64_t t, int64_t ns, int w, int64_t o) {
    (void)root; (void)p; (void)d; (void)i; (void)n; (void)t; (void)ns; (void)w; (void)o; return -1;
}
int64_t sth_dd_range(int a, int b, int64_t o, int64_t n) {
    (void)a; (void)b; (void)o; (void)n; return -2;
}
int sth_dd_hash(int fd, uint8_t *b, uint8_t *s, int64_t o, int64_t n) {
    (void)fd; (void)b; (void)s; (void)o; (void)n; return -1;
}
#endif
