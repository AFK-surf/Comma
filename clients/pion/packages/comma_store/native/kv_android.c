// The client cache on Android: the same single-writer key/value table as comma_kv.c (same symbols), kept in one
// append-only file. The NDK has no SQLite for apps (the system's libsqlite is not an app's to link) and the cache does
// not need one: the core writes in order from one thread and reads everything once at start.
//
// The file: "CKV1", then records [op u8][key length u32][value length u32][key][value][crc32 u32] (little-endian; op
// 1 put, 2 delete, 3 delete every key with the prefix `key`, 5 atomic batch frame with kn=0 and vn=payload containing
// sequential [op u8][kn u32][vn u32][key][value] entries where op 4 is PutIfExists). Opening replays it into a sorted
// in-memory table and cuts a torn or corrupt tail off at the last whole record (a truncated op=5 batch frame fails its
// length or CRC-32 check and is dropped whole, never replaying half a batch). When the file has grown past twice what it
// holds (and 1 MiB), it is rewritten whole to a temporary file, synced and renamed over it. Handles are slots with a
// generation, as in comma_kv.c.
// Keys and values are NUL-free UTF-8 (JSON text and ids).
#include <errno.h>
#include <fcntl.h>
#include <jni.h>

// The NDK's AttachCurrentThread takes JNIEnv**, the JDK's (host tests) void**.
#ifdef __ANDROID__
#define JNI_ENV_OUT(p) (p)
#else
#define JNI_ENV_OUT(p) ((void **)(p))
#endif
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define KV_MAX 64u
#define KV_COMPACT_MIN (1 << 20)
static const char KV_MAGIC[4] = {'C', 'K', 'V', '1'};

typedef struct {
  char *k;
  char *v;
  uint32_t kn, vn;
} kv_ent;

typedef struct {
  int fd;
  char *path;
  kv_ent *ents;
  size_t n, cap;
  uint64_t file_bytes;  // the log's length
  uint64_t live_bytes;  // what a rewrite would take
} kv_db;

typedef struct {
  kv_db *db;
  uint32_t gen;
} kv_slot;
static kv_slot g_slots[KV_MAX];
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

// The CRC-32 table, made once whichever thread asks first (`pthread_once`: two caches opened at once on two threads
// never read a table another is still filling).
static uint32_t g_crc_table[256];
static pthread_once_t g_crc_once = PTHREAD_ONCE_INIT;

static void crc32_make_table(void) {
  for (uint32_t i = 0; i < 256; i++) {
    uint32_t x = i;
    for (int j = 0; j < 8; j++) x = (x & 1) ? 0xEDB88320u ^ (x >> 1) : x >> 1;
    g_crc_table[i] = x;
  }
}

static uint32_t crc32_update(uint32_t c, const uint8_t *p, size_t n) {
  pthread_once(&g_crc_once, crc32_make_table);
  c = ~c;
  for (size_t i = 0; i < n; i++) c = g_crc_table[(c ^ p[i]) & 0xff] ^ (c >> 8);
  return ~c;
}

static void put_u32(uint8_t *p, uint32_t v) {
  p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}

static uint32_t get_u32(const uint8_t *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static int key_cmp(const char *a, uint32_t an, const char *b, uint32_t bn) {
  uint32_t m = an < bn ? an : bn;
  int c = memcmp(a, b, m);
  if (c) return c;
  return an < bn ? -1 : an > bn ? 1 : 0;
}

// The index of `k`, or of where it would go (*found 0).
static size_t find(kv_db *db, const char *k, uint32_t kn, int *found) {
  size_t lo = 0, hi = db->n;
  while (lo < hi) {
    size_t mid = (lo + hi) / 2;
    int c = key_cmp(db->ents[mid].k, db->ents[mid].kn, k, kn);
    if (c == 0) {
      *found = 1;
      return mid;
    }
    if (c < 0) lo = mid + 1; else hi = mid;
  }
  *found = 0;
  return lo;
}

static uint64_t rec_bytes(uint32_t kn, uint32_t vn) { return 13ull + kn + vn; }

static int mem_put(kv_db *db, const char *k, uint32_t kn, const char *v, uint32_t vn) {
  int found;
  size_t i = find(db, k, kn, &found);
  char *nv = malloc(vn + 1u);
  if (!nv) return -1;
  memcpy(nv, v, vn);
  nv[vn] = 0;
  if (found) {
    db->live_bytes -= db->ents[i].vn;
    db->live_bytes += vn;
    free(db->ents[i].v);
    db->ents[i].v = nv;
    db->ents[i].vn = vn;
    return 0;
  }
  char *nk = malloc(kn + 1u);
  if (!nk) { free(nv); return -1; }
  memcpy(nk, k, kn);
  nk[kn] = 0;
  if (db->n == db->cap) {
    size_t nc = db->cap ? db->cap * 2 : 64;
    kv_ent *ne = realloc(db->ents, nc * sizeof(kv_ent));
    if (!ne) { free(nk); free(nv); return -1; }
    db->ents = ne;
    db->cap = nc;
  }
  memmove(db->ents + i + 1, db->ents + i, (db->n - i) * sizeof(kv_ent));
  db->ents[i] = (kv_ent){nk, nv, kn, vn};
  db->n++;
  db->live_bytes += rec_bytes(kn, vn);
  return 0;
}

static void mem_drop(kv_db *db, size_t i, size_t count) {
  for (size_t j = i; j < i + count; j++) {
    db->live_bytes -= rec_bytes(db->ents[j].kn, db->ents[j].vn);
    free(db->ents[j].k);
    free(db->ents[j].v);
  }
  memmove(db->ents + i, db->ents + i + count, (db->n - i - count) * sizeof(kv_ent));
  db->n -= count;
}

static void mem_delete(kv_db *db, const char *k, uint32_t kn) {
  int found;
  size_t i = find(db, k, kn, &found);
  if (found) mem_drop(db, i, 1);
}

// Keys sharing a prefix are contiguous in the sorted table.
static void mem_delete_prefix(kv_db *db, const char *p, uint32_t pn) {
  int found;
  size_t i = find(db, p, pn, &found), j = i;
  while (j < db->n && db->ents[j].kn >= pn && memcmp(db->ents[j].k, p, pn) == 0) j++;
  if (j > i) mem_drop(db, i, j - i);
}

static int write_all(int fd, const uint8_t *p, size_t n) {
  while (n > 0) {
    ssize_t w = write(fd, p, n);
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) return -1;
    p += w;
    n -= (size_t)w;
  }
  return 0;
}

static int append_rec(int fd, uint8_t op, const char *k, uint32_t kn, const char *v, uint32_t vn) {
  size_t n = (size_t)rec_bytes(kn, vn);
  uint8_t *b = malloc(n);
  if (!b) return -1;
  b[0] = op;
  put_u32(b + 1, kn);
  put_u32(b + 5, vn);
  memcpy(b + 9, k, kn);
  if (vn) memcpy(b + 9 + kn, v, vn);
  put_u32(b + 9 + kn + vn, crc32_update(0, b, 9 + kn + vn));
  int rc = write_all(fd, b, n);
  free(b);
  return rc;
}

static void sync_dir_of(const char *path) {
  char *d = strdup(path);
  if (!d) return;
  char *slash = strrchr(d, '/');
  if (slash && slash != d) {
    *slash = 0;
    int fd = open(d, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd >= 0) { fsync(fd); close(fd); }
  }
  free(d);
}

// Rewrites the log with only what the table holds: temporary file, synced, renamed over the log.
static int compact(kv_db *db) {
  size_t pl = strlen(db->path);
  char *tmp = malloc(pl + 5);
  if (!tmp) return -1;
  memcpy(tmp, db->path, pl);
  memcpy(tmp + pl, ".tmp", 5);
  int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
  if (fd < 0) { free(tmp); return -1; }
  int rc = write_all(fd, (const uint8_t *)KV_MAGIC, 4);
  for (size_t i = 0; rc == 0 && i < db->n; i++)
    rc = append_rec(fd, 1, db->ents[i].k, db->ents[i].kn, db->ents[i].v, db->ents[i].vn);
  if (rc == 0) rc = fsync(fd);
  if (rc == 0 && rename(tmp, db->path) != 0) rc = -1;
  if (rc != 0) {
    close(fd);
    unlink(tmp);
    free(tmp);
    return -1;
  }
  free(tmp);
  sync_dir_of(db->path);
  close(db->fd);
  db->fd = fd;  // the renamed file, still open for writing at its end
  db->file_bytes = 4 + db->live_bytes;
  return 0;
}

static void maybe_compact(kv_db *db) {
  if (db->file_bytes > KV_COMPACT_MIN && db->file_bytes > 2 * (4 + db->live_bytes)) (void)compact(db);
}

static void db_free(kv_db *db) {
  if (!db) return;
  for (size_t i = 0; i < db->n; i++) { free(db->ents[i].k); free(db->ents[i].v); }
  free(db->ents);
  if (db->fd >= 0) close(db->fd);
  free(db->path);
  free(db);
}

static int validate_batch_buf(const uint8_t *buf, size_t n) {
  size_t at = 0;
  while (at < n) {
    if (n - at < 9) return -2;
    uint8_t op = buf[at];
    uint32_t kn = get_u32(buf + at + 1), vn = get_u32(buf + at + 5);
    if (op < 1 || op > 4 || (size_t)kn > n - at - 9 || (size_t)vn > n - at - 9 - (size_t)kn) return -2;
    at += 9 + (size_t)kn + (size_t)vn;
  }
  return 0;
}

static int apply_batch_mem(kv_db *db, const uint8_t *buf, size_t n) {
  size_t at = 0;
  while (at < n) {
    uint8_t op = buf[at];
    uint32_t kn = get_u32(buf + at + 1), vn = get_u32(buf + at + 5);
    const char *k = (const char *)(buf + at + 9);
    const char *v = (const char *)(buf + at + 9 + kn);
    if (op == 1) {
      if (mem_put(db, k, kn, v, vn) != 0) return -3;
    } else if (op == 2) {
      mem_delete(db, k, kn);
    } else if (op == 3) {
      mem_delete_prefix(db, k, kn);
    } else {
      int found = 0;
      (void)find(db, k, kn, &found);
      if (found && mem_put(db, k, kn, v, vn) != 0) return -3;
    }
    at += 9 + (size_t)kn + (size_t)vn;
  }
  return 0;
}

// Replays the log; returns the length of its whole records (where to cut a torn tail), or -1.
static int64_t replay(kv_db *db, int fd) {
  struct stat st;
  if (fstat(fd, &st) != 0) return -1;
  if (st.st_size == 0) {
    if (write_all(fd, (const uint8_t *)KV_MAGIC, 4) != 0) return -1;
    return 4;
  }
  uint8_t *b = malloc((size_t)st.st_size);
  if (!b) return -1;
  size_t got = 0;
  while (got < (size_t)st.st_size) {
    ssize_t r = pread(fd, b + got, (size_t)st.st_size - got, (off_t)got);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) break;
    got += (size_t)r;
  }
  if (got < 4 || memcmp(b, KV_MAGIC, 4) != 0) {
    // Not ours (or empty of records): start over.
    free(b);
    if (ftruncate(fd, 0) != 0 || pwrite(fd, KV_MAGIC, 4, 0) != 4) return -1;
    return 4;
  }
  size_t at = 4;
  while (at + 13 <= got) {
    uint8_t op = b[at];
    uint32_t kn = get_u32(b + at + 1), vn = get_u32(b + at + 5);
    if ((uint64_t)at + rec_bytes(kn, vn) > got || (op != 1 && op != 2 && op != 3 && op != 5)) break;
    if (crc32_update(0, b + at, 9 + (size_t)kn + vn) != get_u32(b + at + 9 + kn + vn)) break;
    const char *k = (const char *)b + at + 9, *v = k + kn;
    int rc = 0;
    if (op == 1) rc = mem_put(db, k, kn, v, vn);
    else if (op == 2) mem_delete(db, k, kn);
    else if (op == 3) mem_delete_prefix(db, k, kn);
    else {
      if (kn != 0 || validate_batch_buf((const uint8_t *)v, vn) != 0) break;
      rc = apply_batch_mem(db, (const uint8_t *)v, vn);
    }
    if (rc != 0) { free(b); return -1; }
    at += (size_t)rec_bytes(kn, vn);
  }
  free(b);
  return (int64_t)at;
}

static kv_db *db_of(int64_t h) {
  uint32_t idx = (uint32_t)(h & 0xffffffff), gen = (uint32_t)(h >> 32);
  if (h <= 0 || idx == 0 || idx >= KV_MAX) return NULL;
  return g_slots[idx].gen == gen ? g_slots[idx].db : NULL;
}

int64_t comma_kv_open(const char *path) {
  int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
  if (fd < 0) return -1;
  kv_db *db = calloc(1, sizeof(kv_db));
  if (!db) { close(fd); return -1; }
  db->fd = fd;
  db->path = strdup(path);
  int64_t end = db->path ? replay(db, fd) : -1;
  if (end < 0) { db_free(db); return -2; }
  struct stat st;
  if (fstat(fd, &st) == 0 && st.st_size > end && ftruncate(fd, end) != 0) { db_free(db); return -2; }
  if (lseek(fd, end, SEEK_SET) < 0) { db_free(db); return -2; }
  db->file_bytes = (uint64_t)end;
  maybe_compact(db);
  pthread_mutex_lock(&g_lock);
  for (uint32_t i = 1; i < KV_MAX; i++) {
    if (!g_slots[i].db) {
      g_slots[i].db = db;
      g_slots[i].gen += 1;
      int64_t h = ((int64_t)g_slots[i].gen << 32) | i;
      pthread_mutex_unlock(&g_lock);
      return h;
    }
  }
  pthread_mutex_unlock(&g_lock);
  db_free(db);
  return -3;
}

// The Android store is always its file on disk (`comma_kv_open`): 1, or -1 for no such handle.
int32_t comma_kv_on_disk(int64_t h) {
    return db_of(h) ? 1 : -1;
}

int32_t comma_kv_close(int64_t h) {
  uint32_t idx = (uint32_t)(h & 0xffffffff);
  pthread_mutex_lock(&g_lock);
  kv_db *db = db_of(h);
  if (db) g_slots[idx].db = NULL;
  pthread_mutex_unlock(&g_lock);
  if (!db) return -1;
  db_free(db);
  return 0;
}

static int32_t kv_write(int64_t h, uint8_t op, const char *k, const char *v) {
  pthread_mutex_lock(&g_lock);
  kv_db *db = db_of(h);
  if (!db || !k) { pthread_mutex_unlock(&g_lock); return -1; }
  uint32_t kn = (uint32_t)strlen(k), vn = v ? (uint32_t)strlen(v) : 0;
  int32_t rc = 0;
  if (append_rec(db->fd, op, k, kn, v ? v : "", vn) != 0) {
    // A record half written would hide every later one from the next replay: cut it off.
    // (if that fails too, the whole file is written again from the table)
    if (ftruncate(db->fd, (off_t)db->file_bytes) != 0 || lseek(db->fd, (off_t)db->file_bytes, SEEK_SET) < 0)
      (void)compact(db);
    rc = -3;
  } else {
    db->file_bytes += rec_bytes(kn, vn);
    if (op == 1) rc = mem_put(db, k, kn, v, vn) == 0 ? 0 : -3;
    else if (op == 2) mem_delete(db, k, kn);
    else mem_delete_prefix(db, k, kn);
    maybe_compact(db);
  }
  pthread_mutex_unlock(&g_lock);
  return rc;
}

int32_t comma_kv_put(int64_t h, const char *k, const char *v) { return v ? kv_write(h, 1, k, v) : -1; }
int32_t comma_kv_delete(int64_t h, const char *k) { return kv_write(h, 2, k, NULL); }
int32_t comma_kv_delete_prefix(int64_t h, const char *prefix) { return kv_write(h, 3, prefix, NULL); }

// Runs a batch of [op u8][klen u32][vlen u32][key][value] records (1=put, 2=delete, 3=delete_prefix, 4=put_if_exists)
// as ONE atomic op=5 log frame (single outer length + CRC-32): any write error or truncated replay drops the whole batch,
// and in-memory + replay evaluation share `apply_batch_mem` so `PutIfExists` evaluates strictly sequentially within the batch.
int32_t comma_kv_batch(int64_t h, const uint8_t *buf, int64_t len) {
  if (len < 0) return -1;
  if (len == 0) return 0;
  if (!buf || (uint64_t)len > 0xffffffffull) return -2;
  size_t n = (size_t)len;
  if (validate_batch_buf(buf, n) != 0) return -2;
  pthread_mutex_lock(&g_lock);
  kv_db *db = db_of(h);
  if (!db) { pthread_mutex_unlock(&g_lock); return -1; }
  uint64_t orig_bytes = db->file_bytes;
  if (append_rec(db->fd, 5, "", 0, (const char *)buf, (uint32_t)n) != 0) {
    if (ftruncate(db->fd, (off_t)orig_bytes) != 0 || lseek(db->fd, (off_t)orig_bytes, SEEK_SET) < 0)
      (void)compact(db);
    pthread_mutex_unlock(&g_lock);
    return -3;
  }
  db->file_bytes = orig_bytes + rec_bytes(0, (uint32_t)n);
  int32_t rc = apply_batch_mem(db, buf, n);
  maybe_compact(db);
  pthread_mutex_unlock(&g_lock);
  return rc;
}

// The value of `k`, malloc'ed (free with comma_kv_free), and its length in *out_len; NULL and -1 when absent.
void *comma_kv_get(int64_t h, const char *k, int64_t *out_len) {
  *out_len = -1;
  void *out = NULL;
  pthread_mutex_lock(&g_lock);
  kv_db *db = db_of(h);
  if (db && k) {
    int found;
    size_t i = find(db, k, (uint32_t)strlen(k), &found);
    if (found) {
      out = malloc(db->ents[i].vn ? db->ents[i].vn : 1);
      if (out) {
        memcpy(out, db->ents[i].v, db->ents[i].vn);
        *out_len = db->ents[i].vn;
      }
    }
  }
  pthread_mutex_unlock(&g_lock);
  return out;
}

// Every entry in key order, serialized as repeated [u32 key length][key][u32 value length][value] (little-endian).
void *comma_kv_dump(int64_t h, int64_t *out_len) {
  *out_len = -1;
  uint8_t *buf = NULL;
  pthread_mutex_lock(&g_lock);
  kv_db *db = db_of(h);
  if (db) {
    size_t len = 0;
    for (size_t i = 0; i < db->n; i++) len += 8 + db->ents[i].kn + db->ents[i].vn;
    buf = malloc(len ? len : 1);
    if (buf) {
      size_t at = 0;
      for (size_t i = 0; i < db->n; i++) {
        put_u32(buf + at, db->ents[i].kn);
        memcpy(buf + at + 4, db->ents[i].k, db->ents[i].kn);
        at += 4 + db->ents[i].kn;
        put_u32(buf + at, db->ents[i].vn);
        memcpy(buf + at + 4, db->ents[i].v, db->ents[i].vn);
        at += 4 + db->ents[i].vn;
      }
      *out_len = (int64_t)len;
    }
  }
  pthread_mutex_unlock(&g_lock);
  return buf;
}

void comma_kv_free(void *p) { free(p); }

// The app's cache directory (java.io.tmpdir: Context.getCacheDir(), set by the system for each app process), through
// the process's Java VM (Invar's Android host); else $TMPDIR, else /data/local/tmp. `/`-separated, no trailing `/`.
extern JavaVM *invar_android_vm(void) __attribute__((weak));

static char *java_tmpdir(void) {
  JavaVM *vm = invar_android_vm ? invar_android_vm() : NULL;
  if (!vm) return NULL;
  JNIEnv *env = NULL;
  int attached = 0;
  jint rc = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
  if (rc == JNI_EDETACHED) {
    if ((*vm)->AttachCurrentThread(vm, JNI_ENV_OUT(&env), NULL) != JNI_OK) return NULL;
    attached = 1;
  } else if (rc != JNI_OK) {
    return NULL;
  }
  char *out = NULL;
  if ((*env)->PushLocalFrame(env, 8) == 0) {
    jclass sys = (*env)->FindClass(env, "java/lang/System");
    jmethodID get = sys ? (*env)->GetStaticMethodID(env, sys, "getProperty", "(Ljava/lang/String;)Ljava/lang/String;") : NULL;
    jstring v = get ? (jstring)(*env)->CallStaticObjectMethod(env, sys, get, (*env)->NewStringUTF(env, "java.io.tmpdir")) : NULL;
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); v = NULL; }
    const char *s = v ? (*env)->GetStringUTFChars(env, v, NULL) : NULL;
    if (s && *s) out = strdup(s);
    if (s) (*env)->ReleaseStringUTFChars(env, v, s);
    (*env)->PopLocalFrame(env, NULL);
  } else {
    (*env)->ExceptionClear(env);
  }
  if (attached) (*vm)->DetachCurrentThread(vm);
  return out;
}

void *comma_kv_temp_dir(int64_t *out_len) {
  char *out = java_tmpdir();
  if (!out) {
    const char *t = getenv("TMPDIR");
    if (!t || !*t) t = "/data/local/tmp";
    out = strdup(t);
  }
  if (!out) { *out_len = -1; return NULL; }
  size_t len = strlen(out);
  while (len > 1 && out[len - 1] == '/') out[--len] = 0;
  *out_len = (int64_t)len;
  return out;
}
