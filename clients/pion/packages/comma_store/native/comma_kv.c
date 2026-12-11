// The client cache's single-writer key/value table on the system SQLite (`comma_store` SqliteStore): libsqlite3 on
// macOS and Linux, Windows' own winsqlite3.dll (System32, Windows 10 and later) on Windows. Handles are
// slots with a generation, so a stale Pion copy of a closed handle can never reach a freed `sqlite3*`.
// Keys and values are NUL-free UTF-8 (JSON text and ids).

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
typedef SRWLOCK kv_lock_t;
#define KV_LOCK_INIT SRWLOCK_INIT
#define kv_lock(l) AcquireSRWLockExclusive(l)
#define kv_unlock(l) ReleaseSRWLockExclusive(l)
#else
#include <pthread.h>
typedef pthread_mutex_t kv_lock_t;
#define KV_LOCK_INIT PTHREAD_MUTEX_INITIALIZER
#define kv_lock(l) pthread_mutex_lock(l)
#define kv_unlock(l) pthread_mutex_unlock(l)
#endif

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
extern int sqlite3_open_v2(const char *filename, sqlite3 **db, int flags, const char *vfs);
extern int sqlite3_close_v2(sqlite3 *db);
extern int sqlite3_busy_timeout(sqlite3 *db, int ms);
extern const char *sqlite3_db_filename(sqlite3 *db, const char *name);
extern int sqlite3_exec(sqlite3 *db, const char *sql, void *cb, void *arg, char **err);
extern int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int n, sqlite3_stmt **st, const char **tail);
extern int sqlite3_finalize(sqlite3_stmt *st);
extern int sqlite3_step(sqlite3_stmt *st);
extern int sqlite3_bind_text(sqlite3_stmt *st, int i, const char *v, int n, void (*d)(void *));
extern const unsigned char *sqlite3_column_text(sqlite3_stmt *st, int i);
extern int sqlite3_column_bytes(sqlite3_stmt *st, int i);

#define KV_TRANSIENT ((void (*)(void *))-1)
#define KV_ROW 100
#define KV_DONE 101
#define KV_MAX 64u

typedef struct { sqlite3 *db; uint32_t gen; } kv_slot;
static kv_slot g_slots[KV_MAX];
static kv_lock_t g_lock = KV_LOCK_INIT;

static sqlite3 *kv_db(int64_t h) {
    uint32_t idx = (uint32_t)(h & 0xffffffff), gen = (uint32_t)(h >> 32);
    if (h <= 0 || idx == 0 || idx >= KV_MAX) return NULL;
    kv_lock(&g_lock);
    sqlite3 *db = g_slots[idx].gen == gen ? g_slots[idx].db : NULL;
    kv_unlock(&g_lock);
    return db;
}

int64_t comma_kv_open(const char *path) {
    sqlite3 *db = NULL;
    // SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    if (sqlite3_open_v2(path, &db, 0x2 | 0x4 | 0x10000, NULL) != 0) {
        if (db) sqlite3_close_v2(db);
        return -1;
    }
    sqlite3_busy_timeout(db, 5000);
    if (sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"
                         "CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY NOT NULL, v TEXT NOT NULL) WITHOUT ROWID;",
                     NULL, NULL, NULL) != 0) {
        sqlite3_close_v2(db);
        return -2;
    }
    kv_lock(&g_lock);
    for (uint32_t i = 1; i < KV_MAX; i++) {
        if (!g_slots[i].db) {
            g_slots[i].db = db;
            g_slots[i].gen += 1;
            int64_t h = ((int64_t)g_slots[i].gen << 32) | i;
            kv_unlock(&g_lock);
            return h;
        }
    }
    kv_unlock(&g_lock);
    sqlite3_close_v2(db);
    return -3;
}

// Whether the open database is a file on disk: SQLite names no file for an in-memory (`:memory:`, `mode=memory`) or
// temporary (empty name) database. 1 yes, 0 no, -1 no such handle.
int32_t comma_kv_on_disk(int64_t h) {
    sqlite3 *db = kv_db(h);
    if (!db) return -1;
    const char *f = sqlite3_db_filename(db, "main");
    return (f && f[0]) ? 1 : 0;
}

int32_t comma_kv_close(int64_t h) {
    uint32_t idx = (uint32_t)(h & 0xffffffff), gen = (uint32_t)(h >> 32);
    if (h <= 0 || idx == 0 || idx >= KV_MAX) return -1;
    kv_lock(&g_lock);
    sqlite3 *db = NULL;
    if (g_slots[idx].gen == gen) { db = g_slots[idx].db; g_slots[idx].db = NULL; }
    kv_unlock(&g_lock);
    if (!db) return -1;
    sqlite3_close_v2(db);
    return 0;
}

static int32_t kv_run_db(sqlite3 *db, const char *sql, const char *a, int an, const char *b, int bn) {
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) != 0) return -2;
    if (a) sqlite3_bind_text(st, 1, a, an, KV_TRANSIENT);
    if (b) sqlite3_bind_text(st, 2, b, bn, KV_TRANSIENT);
    int rc = sqlite3_step(st);
    sqlite3_finalize(st);
    return rc == KV_DONE ? 0 : -3;
}

static int32_t kv_run(int64_t h, const char *sql, const char *a, const char *b) {
    sqlite3 *db = kv_db(h);
    if (!db) return -1;
    return kv_run_db(db, sql, a, -1, b, -1);
}

int32_t comma_kv_put(int64_t h, const char *k, const char *v) {
    return kv_run(h, "INSERT INTO kv(k, v) VALUES(?1, ?2) ON CONFLICT(k) DO UPDATE SET v = excluded.v", k, v);
}

int32_t comma_kv_delete(int64_t h, const char *k) {
    return kv_run(h, "DELETE FROM kv WHERE k = ?1", k, NULL);
}

// Deletes every key starting with `prefix` (substr compare: no LIKE wildcards to escape).
int32_t comma_kv_delete_prefix(int64_t h, const char *prefix) {
    return kv_run(h, "DELETE FROM kv WHERE substr(k, 1, length(?1)) = ?1", prefix, NULL);
}

static uint32_t kv_read_u32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// Runs a batch of [op u8][klen u32][vlen u32][key][value] records (1=put, 2=delete, 3=delete_prefix, 4=put_if_exists)
// inside one SQLite IMMEDIATE transaction; any failure rolls back the entire batch.
int32_t comma_kv_batch(int64_t h, const uint8_t *buf, int64_t len) {
    if (len < 0) return -1;
    if (len == 0) return 0;
    if (!buf) return -1;
    sqlite3 *db = kv_db(h);
    if (!db) return -1;
    size_t n = (size_t)len, at = 0;
    while (at < n) {
        if (n - at < 9) return -2;
        uint8_t op = buf[at];
        uint32_t kn = kv_read_u32(buf + at + 1);
        uint32_t vn = kv_read_u32(buf + at + 5);
        if (op < 1 || op > 4 || (size_t)kn > n - at - 9 || (size_t)vn > n - at - 9 - (size_t)kn) return -2;
        at += 9 + (size_t)kn + (size_t)vn;
    }
    if (sqlite3_exec(db, "BEGIN IMMEDIATE", NULL, NULL, NULL) != 0) return -3;
    at = 0;
    while (at < n) {
        uint8_t op = buf[at];
        uint32_t kn = kv_read_u32(buf + at + 1);
        uint32_t vn = kv_read_u32(buf + at + 5);
        const char *k = kn > 0 ? (const char *)(buf + at + 9) : "";
        const char *v = vn > 0 ? (const char *)(buf + at + 9 + kn) : "";
        int32_t rc = 0;
        if (op == 1) {
            rc = kv_run_db(db, "INSERT INTO kv(k, v) VALUES(?1, ?2) ON CONFLICT(k) DO UPDATE SET v = excluded.v", k, (int)kn, v, (int)vn);
        } else if (op == 2) {
            rc = kv_run_db(db, "DELETE FROM kv WHERE k = ?1", k, (int)kn, NULL, 0);
        } else if (op == 3) {
            rc = kv_run_db(db, "DELETE FROM kv WHERE substr(k, 1, length(?1)) = ?1", k, (int)kn, NULL, 0);
        } else {
            rc = kv_run_db(db, "UPDATE kv SET v = ?2 WHERE k = ?1", k, (int)kn, v, (int)vn);
        }
        if (rc != 0) {
            sqlite3_exec(db, "ROLLBACK", NULL, NULL, NULL);
            return rc;
        }
        at += 9 + (size_t)kn + (size_t)vn;
    }
    if (sqlite3_exec(db, "COMMIT", NULL, NULL, NULL) != 0) {
        sqlite3_exec(db, "ROLLBACK", NULL, NULL, NULL);
        return -3;
    }
    return 0;
}

static void *dup_bytes(const unsigned char *p, int n) {
    void *out = malloc((size_t)(n > 0 ? n : 1));
    if (out && n > 0) memcpy(out, p, (size_t)n);
    return out;
}

// The value of `k`, malloc'ed (free with comma_kv_free), and its length in *out_len; NULL and -1 when absent.
void *comma_kv_get(int64_t h, const char *k, int64_t *out_len) {
    *out_len = -1;
    sqlite3 *db = kv_db(h);
    if (!db) return NULL;
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, "SELECT v FROM kv WHERE k = ?1", -1, &st, NULL) != 0) return NULL;
    sqlite3_bind_text(st, 1, k, -1, KV_TRANSIENT);
    void *out = NULL;
    if (sqlite3_step(st) == KV_ROW) {
        int n = sqlite3_column_bytes(st, 0);
        out = dup_bytes(sqlite3_column_text(st, 0), n);
        *out_len = n;
    }
    sqlite3_finalize(st);
    return out;
}

// Every entry, serialized as repeated [u32 key length][key][u32 value length][value] (little-endian).
void *comma_kv_dump(int64_t h, int64_t *out_len) {
    *out_len = -1;
    sqlite3 *db = kv_db(h);
    if (!db) return NULL;
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, "SELECT k, v FROM kv ORDER BY k", -1, &st, NULL) != 0) return NULL;
    size_t cap = 1024, len = 0;
    unsigned char *buf = malloc(cap);
    int rc = KV_DONE;
    while (buf && (rc = sqlite3_step(st)) == KV_ROW) {
        for (int col = 0; col < 2; col++) {
            int n = sqlite3_column_bytes(st, col);
            const unsigned char *p = sqlite3_column_text(st, col);
            while (len + 4 + (size_t)n > cap) {
                cap *= 2;
                unsigned char *nb = realloc(buf, cap);
                if (!nb) { free(buf); buf = NULL; break; }
                buf = nb;
            }
            if (!buf) break;
            buf[len] = (unsigned char)(n & 0xff); buf[len + 1] = (unsigned char)((n >> 8) & 0xff);
            buf[len + 2] = (unsigned char)((n >> 16) & 0xff); buf[len + 3] = (unsigned char)((n >> 24) & 0xff);
            len += 4;
            if (n > 0) memcpy(buf + len, p, (size_t)n);
            len += (size_t)n;
        }
    }
    sqlite3_finalize(st);
    // (a read that stopped before the table's end, an error and not its last row: no dump, never a short one)
    if (buf && rc != KV_DONE) {
        free(buf);
        buf = NULL;
    }
    if (buf) *out_len = (int64_t)len;
    return buf;
}

void comma_kv_free(void *p) { free(p); }

// The directory for scratch files (tests), UTF-8 with `/` separators and no trailing one, malloc'ed: Windows' temp
// folder (GetTempPathW), else $TMPDIR or /tmp.
void *comma_kv_temp_dir(int64_t *out_len) {
    char *out = NULL;
#ifdef _WIN32
    wchar_t w[MAX_PATH + 1];
    DWORD n = GetTempPathW(MAX_PATH + 1, w);
    if (n > 0 && n <= MAX_PATH) {
        int m = WideCharToMultiByte(CP_UTF8, 0, w, (int)n, NULL, 0, NULL, NULL);
        out = m > 0 ? malloc((size_t)m + 1) : NULL;
        if (out) { WideCharToMultiByte(CP_UTF8, 0, w, (int)n, out, m, NULL, NULL); out[m] = 0; }
    }
#else
    const char *t = getenv("TMPDIR");
    if (!t || !*t) t = "/tmp";
    out = malloc(strlen(t) + 1);
    if (out) strcpy(out, t);
#endif
    if (!out) { *out_len = -1; return NULL; }
    size_t len = strlen(out);
    for (size_t i = 0; i < len; i++) if (out[i] == '\\') out[i] = '/';
    while (len > 1 && out[len - 1] == '/') out[--len] = 0;
    *out_len = (int64_t)len;
    return out;
}
