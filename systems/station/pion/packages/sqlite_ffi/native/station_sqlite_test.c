// Unit tests for `station_sqlite.c` (plain -DNDEBUG, ASan+UBSan, TSan).
// Uses self-contained mock `sqlite3_*` symbols so `c-shims` runs with zero external library
// dependencies while thoroughly exercising handle tables, generation UAF guards,
// `stq_stmt_readonly`, `stq_bind_parameter_count`, `stq_reset` vs `stq_clear_bindings`,
// and concurrent table access.

#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#endif
#if !defined(_WIN32) && !defined(__APPLE__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#include <unistd.h>
#include "station_sqlite.h"

#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <sys/stat.h>
#include <sys/wait.h>
#endif

#define REQUIRE(cond)                                                            \
    do {                                                                         \
        if (!(cond)) {                                                           \
            fprintf(stderr, "station_sqlite_test FAIL at %s:%d: %s\n", __FILE__, \
                    __LINE__, #cond);                                            \
            exit(1);                                                             \
        }                                                                        \
    } while (0)

typedef struct sqlite3_stmt sqlite3_stmt;

struct sqlite3 {
    int flags;
    int no_ckpt;
    int qpsg;
    int busy_timeout;
    int changes;
    int autocommit;
    int progress_every;
    int (*progress)(void *);
    void *progress_arg;
    int (*busy)(void *, int);
    void *busy_arg;
    int cache_misses;
    int cache_writes;
    int write_status;
    int errcode;
    int64_t cached; // bytes its page cache keeps (`sqlite3_db_release_memory` frees them)
    int released;
    int schema_grown; // bytes its schema holds past 2 KiB
    int schema_gone; // its schema let go of, till the test says it was read again
    int schema_reads; // `SQLITE_DBSTATUS_SCHEMA_USED` asked (SQLite walks the whole schema to answer it)
    int stmt_bytes; // what its statements hold
    int stmt_reads; // `SQLITE_DBSTATUS_STMT_USED` asked (SQLite walks every statement kept to answer it)
    sqlite3_stmt *beside; // a statement on it no handle of the table names
};

struct sqlite3_stmt {
    int readonly;
    int param_count;
    int bound_mask;
    int reset_count;
    int clear_count;
    int vm_steps;
    struct sqlite3 *db;
    int pragma_busy; // `PRAGMA busy_timeout`: one row, the connection's busy timeout
};

typedef struct sqlite3 sqlite3;

// The connection the mock opened last.
static sqlite3 *g_last_opened;

int sqlite3_config(int op, ...) {
    REQUIRE(op == 9); // SQLITE_CONFIG_MEMSTATUS
    va_list args;
    va_start(args, op);
    int enabled = va_arg(args, int);
    va_end(args);
    REQUIRE(enabled == 0);
    return 0;
}

int sqlite3_open_v2(const char *filename, sqlite3 **db, int flags, const char *vfs) {
    (void)vfs;
    if (filename == NULL || strcmp(filename, "fail_open") == 0) {
        *db = NULL;
        return 14; // SQLITE_CANTOPEN
    }
    sqlite3 *conn = (sqlite3 *)calloc(1, sizeof(sqlite3));
    if (conn == NULL) {
        return 7; // SQLITE_NOMEM
    }
    conn->flags = flags;
    conn->autocommit = 1;
    *db = conn;
    __atomic_store_n(&g_last_opened, conn, __ATOMIC_RELAXED);
    return 0;
}

void sqlite3_progress_handler(sqlite3 *db, int n, int (*cb)(void *), void *arg) {
    db->progress_every = n;
    db->progress = n > 0 ? cb : NULL;
    db->progress_arg = n > 0 ? arg : NULL;
}

int sqlite3_db_status(sqlite3 *db, int op, int *cur, int *hiwtr, int resetFlg) {
    (void)resetFlg;
    // (what it holds: its page cache, a schema of 2 KiB and what it grew by, its statements as the test says)
    if (op == 2) {
        db->schema_reads++;
    }
    if (op == 3) {
        db->stmt_reads++;
    }
    if (op == 9) {
        *cur = db->cache_writes;
        *hiwtr = 0;
        return db->write_status;
    }
    *cur = op == 8 ? db->cache_misses : op == 1 ? (int)db->cached : op == 2 ? (db->schema_gone ? 0 : 2048 + db->schema_grown) : op == 3 ? db->stmt_bytes : 0;
    *hiwtr = 0;
    return 0;
}

// SQLite's allocator as the mock keeps it: bytes held now and the most held, the whole process's.
static int64_t g_mem_used = 1024, g_mem_high = 1024;

int64_t sqlite3_memory_used(void) { return g_mem_used; }

int64_t sqlite3_memory_highwater(int reset) {
    int64_t hi = g_mem_high;
    if (reset) {
        g_mem_high = g_mem_used;
    }
    return hi;
}

// A read that fills the connection's page cache with `pages` pages of 4 KiB.
static void mock_fill_cache(sqlite3 *db, int pages) {
    db->cached += (int64_t)pages * 4096;
    g_mem_used += (int64_t)pages * 4096;
    if (g_mem_used > g_mem_high) {
        g_mem_high = g_mem_used;
    }
}

int sqlite3_db_release_memory(sqlite3 *db) {
    g_mem_used -= db->cached;
    db->cached = 0;
    db->released++;
    return 0;
}

// Runs the VM `steps` steps as SQLite would, its progress handler looked at every `progress_every`: the step it was
// interrupted at, or -1.
static int run_steps(sqlite3 *db, int steps) {
    for (int i = 1; i <= steps; i++) {
        if (db->progress != NULL && db->progress_every > 0 && i % db->progress_every == 0 && db->progress(db->progress_arg)) {
            return i;
        }
    }
    return -1;
}

// A backup as SQLite's: refused while `dst` has a transaction open; otherwise each page in one step.
struct sqlite3_backup {
    sqlite3 *dst;
    sqlite3 *src;
    int rc;
};
typedef struct sqlite3_backup sqlite3_backup;
static int g_backups_done;

sqlite3_backup *sqlite3_backup_init(sqlite3 *dst, const char *dst_name, sqlite3 *src, const char *src_name) {
    if (dst == NULL || src == NULL || strcmp(dst_name, "main") != 0 || strcmp(src_name, "main") != 0 || !dst->autocommit) {
        return NULL;
    }
    sqlite3_backup *b = (sqlite3_backup *)calloc(1, sizeof(sqlite3_backup));
    REQUIRE(b != NULL);
    b->dst = dst;
    b->src = src;
    return b;
}

int sqlite3_backup_step(sqlite3_backup *b, int pages) {
    b->rc = pages < 0 && b->src->autocommit ? 101 : 5; // SQLITE_DONE, else SQLITE_BUSY
    return b->rc;
}

int sqlite3_backup_finish(sqlite3_backup *b) {
    int rc = b->rc == 101 ? 0 : b->rc;
    if (rc == 0) {
        g_backups_done++;
    }
    free(b);
    return rc;
}

typedef struct sqlite3_context { int result; } sqlite3_context;
typedef struct sqlite3_value { int type, len; const char *text; int64_t number; } sqlite3_value;
typedef void (*stq_scalar)(sqlite3_context *, int, sqlite3_value **);
static _Thread_local stq_scalar scalar;
static _Thread_local int reg_error, closed;

int sqlite3_create_function_v2(sqlite3 *db, const char *name, int argc, int flags, void *data,
                               stq_scalar fn, stq_scalar step, void (*last)(sqlite3_context *), void (*drop)(void *)) {
    REQUIRE(db && !strcmp(name, "stq_search_match") && argc == -1 && flags == 0x200801);
    REQUIRE(fn && !data && !step && !last && !drop);
    scalar = fn;
    return reg_error;
}

int sqlite3_value_type(sqlite3_value *v) { return v->type; }
int64_t sqlite3_value_int64(sqlite3_value *v) { return v->number; }
const unsigned char *sqlite3_value_text(sqlite3_value *v) { return (const unsigned char *)v->text; }
int sqlite3_value_bytes(sqlite3_value *v) { return v->len; }
void sqlite3_result_int(sqlite3_context *ctx, int result) { ctx->result = result; }

static int candidate(int argc, sqlite3_value **args) {
    sqlite3_context ctx = {-1};
    scalar(&ctx, argc, args);
    return ctx.result;
}

#define TEXT(s) ((sqlite3_value){3, (int)sizeof(s) - 1, (s), 0})
static void test_search_match(void) {
    REQUIRE(stq_has_search_match() == 1);
    int64_t h = stq_open(":memory:", 6, 0);
    REQUIRE(h > 0 && scalar);
    sqlite3_value spec = TEXT("E6:中文A3:kit"), mask = {.type = 1, .number = 2};
    sqlite3_value a = TEXT("中文"), b = TEXT("x\0KiT"), nil = {.type = 5};
    sqlite3_value *args[] = {&spec, &mask, &a, &b, &nil, &nil, &nil, &nil, &nil, &nil};
    REQUIRE(candidate(4, args) == 1);
    REQUIRE(candidate(3, args) == 0);
    REQUIRE(candidate(2, args) == 1 && candidate(11, args) == 1);
    spec = TEXT("E3:KiT");
    REQUIRE(candidate(4, args) == 1);
    spec = TEXT("E3:kit");
    REQUIRE(candidate(10, args) == 0);
    spec = TEXT("A2::x");
    a = TEXT("::X");
    REQUIRE(candidate(3, args) == 1);
    a = TEXT("İ");
    spec = TEXT("I1:i");
    REQUIRE(candidate(3, args) == 1);
    spec = TEXT("K1:k");
    REQUIRE(candidate(3, args) == 0);
    a = TEXT("K");
    REQUIRE(candidate(3, args) == 1);
    spec = TEXT("B2:ik");
    REQUIRE(candidate(3, args) == 1);
    a = TEXT("İ");
    REQUIRE(candidate(3, args) == 1);
    spec = TEXT("A1:z");
    a = TEXT("\\");
    b = TEXT("\\");
    REQUIRE(candidate(3, args) == 0);
    REQUIRE(candidate(4, args) == 1);
    b = nil;
    REQUIRE(candidate(4, args) == 0);
    for (int type = 1; type <= 4; type++) {
        if (type == 3) continue;
        b.type = type;
        REQUIRE(candidate(4, args) == 1);
    }
    mask.type = 3;
    REQUIRE(candidate(3, args) == 1);
    mask.type = 1;
    spec.type = 4;
    REQUIRE(candidate(3, args) == 1);
    sqlite3_value bad[] = {TEXT(""), TEXT("A"), TEXT("A:x"), TEXT("A0:"), TEXT("E1."),
        TEXT("E2:x"), TEXT("A1:z?"), TEXT("Q1:x"), TEXT("E1:\0"), TEXT("E18446744073709551617:x")};
    for (size_t j = 0; j < sizeof(bad) / sizeof(bad[0]); j++) {
        spec = bad[j];
        REQUIRE(candidate(3, args) == 1);
    }
    REQUIRE(stq_close(h) == 0);
}
#undef TEXT

static _Thread_local int no_ckpt_at_close;

int sqlite3_close_v2(sqlite3 *db) {
    no_ckpt_at_close = db != NULL ? db->no_ckpt : -1;
    closed++;
    free(db);
    return 0;
}

static int config_rc, config_mismatch;
int sqlite3_db_config(sqlite3 *db, int op, ...) {
    if (op != 1006 && op != 1007) return 1;
    va_list args;
    va_start(args, op);
    int v = va_arg(args, int);
    if (op == 1006) db->no_ckpt = v;
    else db->qpsg = v;
    *va_arg(args, int *) = v ^ config_mismatch;
    va_end(args);
    return config_rc;
}

int sqlite3_busy_timeout(sqlite3 *db, int ms) {
    if (db != NULL) {
        db->busy_timeout = ms;
        db->busy = NULL;
        db->busy_arg = NULL;
    }
    return 0;
}

int sqlite3_busy_handler(sqlite3 *db, int (*cb)(void *, int), void *arg) {
    db->busy = cb;
    db->busy_arg = arg;
    db->busy_timeout = -1;
    return 0;
}

int sqlite3_exec(sqlite3 *db, const char *sql, void *callback, void *arg, char **errmsg) {
    (void)callback;
    (void)arg;
    (void)errmsg;
    if (db == NULL || sql == NULL) {
        return 21;
    }
    if (strcmp(sql, "PRAGMA writable_schema=RESET") == 0) {
        db->schema_gone = 1;
    }
    return 0;
}

int sqlite3_errcode(sqlite3 *db) {
    return db != NULL ? db->errcode : 0;
}

const char *sqlite3_errmsg(sqlite3 *db) {
    return db != NULL ? "mock errmsg" : "out of memory";
}

const char *sqlite3_errstr(int rc) {
    return rc == 14 ? "unable to open database file" : "mock errstr";
}

int sqlite3_changes(sqlite3 *db) {
    return db != NULL ? db->changes : 0;
}

int64_t sqlite3_total_changes64(sqlite3 *db) {
    return db != NULL ? (int64_t)db->changes : 0;
}

int sqlite3_get_autocommit(sqlite3 *db) {
    return db != NULL ? db->autocommit : 1;
}

static int g_threadsafe = 1;
int sqlite3_threadsafe(void) {
    return __atomic_load_n(&g_threadsafe, __ATOMIC_RELAXED);
}

sqlite3_stmt *sqlite3_next_stmt(sqlite3 *db, sqlite3_stmt *stmt) {
    return stmt == NULL ? db->beside : NULL;
}

int sqlite3_wal_checkpoint_v2(sqlite3 *db, const char *zDb, int eMode, int *pnLog, int *pnCkpt) {
    (void)db;
    (void)zDb;
    (void)eMode;
    if (pnLog != NULL) *pnLog = 0;
    if (pnCkpt != NULL) *pnCkpt = 0;
    return 0;
}

int sqlite3_libversion_number(void) {
    return 3051003;
}

void *sqlite3_vfs_find(const char *name) {
    static int vfs;
    return name != NULL && strcmp(name, "unix-excl") == 0 ? &vfs : NULL;
}

// (the hook a connection was last given, and its argument)
typedef int (*wal_hook_fn)(void *, sqlite3 *, const char *, int);
static wal_hook_fn g_wal_hook_cb;
static void *g_wal_hook_arg;
void *sqlite3_wal_hook(sqlite3 *db, wal_hook_fn cb, void *arg) {
    (void)db;
    void *was = g_wal_hook_arg;
    g_wal_hook_cb = cb;
    g_wal_hook_arg = arg;
    return was;
}

int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int bytes, sqlite3_stmt **stmt, const char **tail) {
    (void)tail;
    if (sql != NULL && bytes < 0) {
        bytes = (int)strlen(sql); // as SQLite reads -1: to its NUL
    }
    if (sql == NULL || bytes <= 0) {
        *stmt = NULL;
        return 1;
    }
    sqlite3_stmt *s = (sqlite3_stmt *)calloc(1, sizeof(sqlite3_stmt));
    if (s == NULL) {
        return 7;
    }
    s->readonly = (bytes >= 6 && memcmp(sql, "SELECT", 6) == 0) ? 1 : 0;
    int qmarks = 0;
    for (int i = 0; i < bytes; i++) {
        if (sql[i] == '?') {
            qmarks++;
        }
    }
    s->param_count = qmarks;
    s->db = db;
    s->pragma_busy = sql != NULL && strcmp(sql, "PRAGMA busy_timeout") == 0;
    *stmt = s;
    return 0;
}

int sqlite3_finalize(sqlite3_stmt *stmt) {
    free(stmt);
    return 0;
}

int sqlite3_reset(sqlite3_stmt *stmt) {
    if (stmt == NULL) return 21;
    stmt->reset_count++;
    return 0;
}

int sqlite3_clear_bindings(sqlite3_stmt *stmt) {
    if (stmt == NULL) return 21;
    stmt->bound_mask = 0;
    stmt->clear_count++;
    return 0;
}

int sqlite3_step(sqlite3_stmt *stmt) {
    if (stmt == NULL) return 21;
    stmt->vm_steps++;
    if (stmt->pragma_busy && stmt->vm_steps == 1) return 100; // SQLITE_ROW
    return 101; // SQLITE_DONE
}

int sqlite3_stmt_readonly(sqlite3_stmt *stmt) {
    return stmt != NULL ? stmt->readonly : 0;
}

int sqlite3_stmt_status(sqlite3_stmt *stmt, int op, int resetFlg) {
    if (stmt == NULL) return 0;
    int val = (op == 4) ? stmt->vm_steps : 0;
    if (resetFlg && op == 4) {
        stmt->vm_steps = 0;
    }
    return val;
}

int sqlite3_bind_parameter_count(sqlite3_stmt *stmt) {
    return stmt != NULL ? stmt->param_count : 0;
}

int sqlite3_bind_null(sqlite3_stmt *stmt, int i) {
    if (stmt == NULL || i < 1 || i > 30) return 21;
    stmt->bound_mask |= (1 << i);
    return 0;
}

int sqlite3_bind_int64(sqlite3_stmt *stmt, int i, int64_t v) {
    (void)v;
    return sqlite3_bind_null(stmt, i);
}

int sqlite3_bind_double(sqlite3_stmt *stmt, int i, double v) {
    (void)v;
    return sqlite3_bind_null(stmt, i);
}

int sqlite3_bind_text(sqlite3_stmt *stmt, int i, const char *v, int n, void (*destructor)(void *)) {
    (void)v;
    (void)n;
    (void)destructor;
    return sqlite3_bind_null(stmt, i);
}

int sqlite3_bind_blob(sqlite3_stmt *stmt, int i, const void *v, int n, void (*destructor)(void *)) {
    (void)v;
    (void)n;
    (void)destructor;
    return sqlite3_bind_null(stmt, i);
}

int sqlite3_column_count(sqlite3_stmt *stmt) {
    (void)stmt;
    return 0;
}

const char *sqlite3_column_name(sqlite3_stmt *stmt, int i) {
    (void)stmt;
    (void)i;
    return "";
}

int sqlite3_column_type(sqlite3_stmt *stmt, int i) {
    (void)stmt;
    (void)i;
    return 5;
}

int64_t sqlite3_column_int64(sqlite3_stmt *stmt, int i) {
    (void)i;
    return stmt != NULL && stmt->pragma_busy ? stmt->db->busy_timeout : 0;
}

double sqlite3_column_double(sqlite3_stmt *stmt, int i) {
    (void)stmt;
    (void)i;
    return 0.0;
}

// A column's value as the text and blob mocks answer it (`test_borrowed_columns`): "" and 0 else; a NULL value as
// SQLite answers a SQL NULL; the order they were asked in (a column's bytes are asked after its pointer).
static const char *g_col_value;
static int g_col_len;
static int g_col_null;
static char g_col_asked[8];
static int g_col_asks;

static void col_asked(char c) {
    if (g_col_asks < (int)sizeof(g_col_asked)) {
        g_col_asked[g_col_asks] = c;
    }
    g_col_asks++;
}

const unsigned char *sqlite3_column_text(sqlite3_stmt *stmt, int i) {
    (void)stmt;
    (void)i;
    col_asked('t');
    if (g_col_null) return NULL;
    return (const unsigned char *)(g_col_value != NULL ? g_col_value : "");
}

const void *sqlite3_column_blob(sqlite3_stmt *stmt, int i) {
    (void)stmt;
    (void)i;
    col_asked('b');
    if (g_col_null) return NULL;
    return g_col_value != NULL ? g_col_value : "";
}

int sqlite3_column_bytes(sqlite3_stmt *stmt, int i) {
    (void)stmt;
    (void)i;
    col_asked('n');
    return g_col_null ? 0 : g_col_len;
}

static void *worker_thread(void *arg) {
    int id = *(int *)arg;
    for (int iter = 0; iter < 50; iter++) {
        int64_t db = stq_open("ok.db", 2 | 64 | 32768, 250);
        REQUIRE(db > 0);
        int32_t rc = 0;
        const char *sql = (id % 2 == 0) ? "SELECT ? + ? + ?" : "INSERT INTO t VALUES (?, ?)";
        int64_t st = stq_prepare(db, sql, (int32_t)strlen(sql), &rc);
        REQUIRE(st > 0 && rc == 0);
        REQUIRE(stq_stmt_readonly(st) == (id % 2 == 0 ? 1 : 0));
        REQUIRE(stq_bind_parameter_count(st) == (id % 2 == 0 ? 3 : 2));
        REQUIRE(stq_reset(st) == 0);
        REQUIRE(stq_clear_bindings(st) == 0);
        REQUIRE(stq_finalize(st) == 0);
        REQUIRE(stq_stmt_readonly(st) == 0);
        REQUIRE(stq_bind_parameter_count(st) == 0);
        REQUIRE(stq_close(db) == 0);
    }
    return NULL;
}

// The two races of the unlocked lookups (the head of station_sqlite.c): a handle closed by its holder and looked up
// again while another thread takes its slot (`stale_churn`), and a live handle stepped, bound and read while other
// threads open, prepare, finalize and close beside it (`held_live`). Under TSan neither may report; in any build a
// stale handle never reaches what took its slot.
#define CHURN_ROUNDS 2000
static int g_held_done = 0;

static void *stale_churn(void *arg) {
    int id = *(int *)arg;
    for (int i = 0; i < CHURN_ROUNDS; i++) {
        int64_t db = stq_open("churn.db", 2 | 64 | 32768, 0);
        REQUIRE(db > 0);
        int32_t rc = 0;
        const char *sql = "SELECT ? + ? + ?";
        int64_t st = stq_prepare(db, sql, (int32_t)strlen(sql), &rc);
        REQUIRE(st > 0 && rc == 0);
        REQUIRE(stq_bind_int64(st, 1, (int64_t)(id * CHURN_ROUNDS + i)) == 0);
        REQUIRE(stq_bind_parameter_count(st) == 3);
        REQUIRE(stq_reset(st) == 0);
        REQUIRE(stq_finalize(st) == 0);
        REQUIRE(stq_close(db) == 0);
        // (its slots free now, maybe taken by another thread this moment: the stale handles reach nothing)
        REQUIRE(stq_bind_int64(st, 1, 1) == 21);
        REQUIRE(stq_bind_parameter_count(st) == 0);
        REQUIRE(stq_stmt_readonly(st) == 0);
        REQUIRE(stq_column_int64(st, 0) == 0);
        REQUIRE(stq_changes(db) == 0);
        REQUIRE(stq_meter_entry(db, 1, (const uint8_t *)"x", 1) == -1);
        REQUIRE(stq_finalize(st) == 21);
        REQUIRE(stq_close(db) == 21);
    }
    return NULL;
}

static void *held_live(void *arg) {
    (void)arg;
    int64_t db = stq_open("held.db", 2 | 64 | 32768, 0);
    REQUIRE(db > 0);
    int32_t rc = 0;
    const char *sql = "SELECT ? + ?";
    int64_t st = stq_prepare(db, sql, (int32_t)strlen(sql), &rc);
    REQUIRE(st > 0 && rc == 0);
    while (!__atomic_load_n(&g_held_done, __ATOMIC_ACQUIRE)) {
        REQUIRE(stq_bind_int64(st, 1, 7) == 0);
        REQUIRE(stq_bind_parameter_count(st) == 2);
        REQUIRE(stq_stmt_readonly(st) == 1);
        REQUIRE(stq_reset(st) == 0);
        REQUIRE(stq_autocommit(db) == 1);
    }
    REQUIRE(stq_finalize(st) == 0);
    REQUIRE(stq_close(db) == 0);
    return NULL;
}

// The one holder thread a handle has (the head of station_sqlite.c), which this layer cannot type: every build of this
// test notes each slot's thread (`-DSTQ_OWNER_CHECK`) and another thread's use of a handle is caught.
void stq_test_on_owner_violation(void (*on)(int64_t));
static int64_t g_owner_caught = 0;
static void owner_caught(int64_t h) {
    (void)h;
    __atomic_add_fetch(&g_owner_caught, 1, __ATOMIC_RELAXED);
}

typedef struct {
    int64_t db;
    int64_t st;
    int64_t st2;
} owner_handles_t;

static void *off_owner(void *arg) {
    owner_handles_t *hs = (owner_handles_t *)arg;
    (void)stq_stmt_readonly(hs->st);
    (void)stq_bind_int64(hs->st, 1, 1);
    (void)stq_changes(hs->db);
    (void)stq_finalize(hs->st2);
    return NULL;
}

// An idle connection handed on: its new holder's thread uses and closes it, waiting as it asked.
static void *next_holder(void *arg) {
    int64_t db = *(int64_t *)arg;
    REQUIRE(stq_take_over(db, 700) == 0);
    REQUIRE(stq_changes(db) == 0);
    REQUIRE(stq_close(db) == 0);
    // (what could not be taken over is closed all the same: refused as a stale handle, no owner asked after)
    REQUIRE(stq_take_over(db, 700) == 21 && stq_close(db) == 21);
    return NULL;
}

static void test_owner_thread(void) {
    stq_test_on_owner_violation(owner_caught);
    int64_t db = stq_open("owner.db", 2 | 64 | 32768, 0);
    REQUIRE(db > 0);
    int32_t rc = 0;
    const char *sql = "SELECT ? + ?";
    int64_t st = stq_prepare(db, sql, (int32_t)strlen(sql), &rc);
    int64_t st2 = stq_prepare(db, sql, (int32_t)strlen(sql), &rc);
    REQUIRE(st > 0 && st2 > 0 && rc == 0);
    // (its own thread: never caught)
    REQUIRE(stq_stmt_readonly(st) == 1 && stq_changes(db) == 0);
    REQUIRE(__atomic_load_n(&g_owner_caught, __ATOMIC_RELAXED) == 0);
    owner_handles_t hs = {db, st, st2};
    pthread_t other;
    REQUIRE(pthread_create(&other, NULL, off_owner, &hs) == 0);
    REQUIRE(pthread_join(other, NULL) == 0);
    // (each of the four calls from the other thread caught: a statement read, bound, its connection read, one finalized)
    REQUIRE(__atomic_load_n(&g_owner_caught, __ATOMIC_RELAXED) == 4);
    REQUIRE(stq_finalize(st) == 0);
    REQUIRE(stq_close(db) == 0);
    db = stq_open("owner.db", 2 | 64 | 32768, 0);
    static int64_t word = 0;
    st = stq_prepare(db, sql, (int32_t)strlen(sql), &rc);
    sqlite3 *conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    REQUIRE(db > 0 && st > 0 && stq_finalize(st) == 0);
    sqlite3_stmt *beside = NULL;
    REQUIRE(sqlite3_prepare_v2(conn, sql, -1, &beside, NULL) == 0);
    conn->beside = beside;
    REQUIRE(stq_let_go(db) == 0); // (a statement still on it, whoever prepared it)
    conn->beside = NULL;
    REQUIRE(sqlite3_finalize(beside) == 0);
    REQUIRE(stq_stop_on(db, &word) == 0 && stq_let_go(db) == 0 && stq_stop_on(db, NULL) == 0);
    conn->autocommit = 0;
    REQUIRE(stq_let_go(db) == 0);
    conn->autocommit = 1;
    __atomic_store_n(&g_threadsafe, 0, __ATOMIC_RELAXED);
    REQUIRE(stq_let_go(db) == 0);
    __atomic_store_n(&g_threadsafe, 1, __ATOMIC_RELAXED);
    int64_t held = stq_db_memory_used();
    int64_t next = stq_let_go(db);
    REQUIRE(stq_db_memory_used() == held && held > 0); // (kept, its memory still counted)
    REQUIRE(next > 0 && next != db && stq_close(db) == 21 && stq_let_go(db) == 0);
    db = next;
    REQUIRE(pthread_create(&other, NULL, next_holder, &db) == 0);
    REQUIRE(pthread_join(other, NULL) == 0);
    REQUIRE(stq_take_over(0, 0) == 21);
    REQUIRE(__atomic_load_n(&g_owner_caught, __ATOMIC_RELAXED) == 4);
    stq_test_on_owner_violation(NULL);
}

static void test_unlocked_lookups(void) {
    // (one slot closed and taken again: the old handle is refused, the new one works)
    int64_t a = stq_open("reuse.db", 2 | 64 | 32768, 0);
    REQUIRE(a > 0);
    REQUIRE(stq_close(a) == 0);
    int64_t b = stq_open("reuse.db", 2 | 64 | 32768, 0);
    REQUIRE(b > 0 && (b & 0xFFFF) == (a & 0xFFFF) && b != a);
    REQUIRE(stq_budget_arm(a, 1, -1, 0) == 21 && stq_budget_arm(b, 1, -1, 0) == 0 && stq_budget_disarm(b) == 0);
    REQUIRE(stq_close(a) == 21 && stq_close(b) == 0);
    int64_t before_dbs = stq_table_use(0), before_stmts = stq_table_use(2);
    pthread_t held;
    REQUIRE(pthread_create(&held, NULL, held_live, NULL) == 0);
    pthread_t threads[4];
    int ids[4] = {0, 1, 2, 3};
    for (int i = 0; i < 4; i++) {
        REQUIRE(pthread_create(&threads[i], NULL, stale_churn, &ids[i]) == 0);
    }
    for (int i = 0; i < 4; i++) {
        REQUIRE(pthread_join(threads[i], NULL) == 0);
    }
    __atomic_store_n(&g_held_done, 1, __ATOMIC_RELEASE);
    REQUIRE(pthread_join(held, NULL) == 0);
    REQUIRE(stq_table_use(0) == before_dbs && stq_table_use(2) == before_stmts);
    REQUIRE(stq_table_use(1) >= 2 && stq_table_use(3) >= 2);
}

static void test_budgets(void) {
    int64_t db = stq_open("budget.db", 2 | 64 | 32768, 0);
    REQUIRE(db > 0);
    sqlite3 *conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    REQUIRE(conn != NULL && conn->progress == NULL);
    // No budget armed: no handler, nothing interrupted.
    REQUIRE(run_steps(conn, 100000) == -1);
    // Steps: 100, looked at every 12 (an eighth of it): interrupted at the first look past 100.
    REQUIRE(stq_budget_arm(db, 100, -1, 0) == 0);
    REQUIRE(conn->progress != NULL && conn->progress_every == 12);
    REQUIRE(run_steps(conn, 100000) == 108);
    REQUIRE(stq_budget_by(db) == 1);
    REQUIRE(stq_budget_steps(db) == 108);
    REQUIRE(stq_budget_disarm(db) == 1);
    REQUIRE(conn->progress == NULL);
    // A deadline already passed: the first look.
    REQUIRE(stq_budget_arm(db, -1, 0, 0) == 0);
    REQUIRE(conn->progress_every == 1000);
    REQUIRE(run_steps(conn, 100000) == 1000);
    REQUIRE(stq_budget_disarm(db) == 2);
    // Giving way alone: not while nothing waits, within 50 steps once something does.
    static int64_t waiting = 0;
    stq_set_waiting(&waiting);
    REQUIRE(stq_budget_arm(db, -1, -1, 1) == 0);
    REQUIRE(conn->progress_every == 50);
    REQUIRE(run_steps(conn, 5000) == -1);
    __atomic_store_n(&waiting, 1, __ATOMIC_RELEASE);
    REQUIRE(run_steps(conn, 5000) == 50);
    REQUIRE(stq_budget_disarm(db) == 3);
    REQUIRE(stq_waiting_now() == 1);
    // A budget that did not run out says so.
    REQUIRE(stq_budget_arm(db, 1000000, 60000, 0) == 0);
    REQUIRE(run_steps(conn, 5000) == -1);
    REQUIRE(stq_budget_disarm(db) == 0);
    stq_set_waiting(NULL);
    REQUIRE(stq_waiting_now() == 0);
    // A budget of time bounds waiting on another's lock: given up at once past its deadline (by ms), the connection's
    // own busy timeout put back as it is let go of; one of steps alone leaves the busy timeout as it is.
    int64_t waits = stq_open("busy.db", 2 | 64 | 32768, 250);
    sqlite3 *wconn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    REQUIRE(waits > 0 && wconn->busy_timeout == 250);
    REQUIRE(stq_budget_arm(waits, -1, 0, 0) == 0);
    REQUIRE(wconn->busy != NULL && wconn->busy(wconn->busy_arg, 0) == 0);
    REQUIRE(stq_budget_disarm(waits) == 2);
    REQUIRE(wconn->busy == NULL && wconn->busy_timeout == 250);
    REQUIRE(stq_budget_arm(waits, -1, 60000, 0) == 0);
    REQUIRE(wconn->busy(wconn->busy_arg, 0) == 1);
    REQUIRE(stq_budget_disarm(waits) == 0);
    REQUIRE(stq_budget_arm(waits, 100, -1, 0) == 0);
    REQUIRE(wconn->busy == NULL && wconn->busy_timeout == 250);
    REQUIRE(stq_budget_disarm(waits) == 0);
    // (a busy timeout set since the open, as `PRAGMA busy_timeout` sets it: the one put back)
    wconn->busy_timeout = 400;
    REQUIRE(stq_budget_arm(waits, -1, 0, 0) == 0);
    REQUIRE(stq_budget_disarm(waits) == 0);
    REQUIRE(wconn->busy == NULL && wconn->busy_timeout == 400);
    REQUIRE(stq_close(waits) == 0);
    conn->cache_writes = 42;
    REQUIRE(stq_cache_writes(db) == 42);
    conn->write_status = 1;
    REQUIRE(stq_cache_writes(db) == -1);
    conn->write_status = 0;
    conn->cache_misses = 7;
    REQUIRE(stq_cache_misses(db) == 7);
    // The meter: a fingerprint's entry, statements counted to it (the connection's cache misses from its open: the
    // first statement's too), the sums taken (the table and its last statements emptied, a generation begun: an entry
    // looked up before is stale, looked up again), one connection's last statements, and a closed connection's sums
    // kept for the next take.
    int32_t prc = 0;
    int64_t st = stq_prepare(db, "SELECT 1", 8, &prc);
    REQUIRE(st > 0);
    int32_t e1 = stq_meter_entry(db, 0x1234, (const uint8_t *)"SELECT \"q\" ?", 13);
    REQUIRE(e1 == 0 && stq_meter_entry(db, 0x1234, (const uint8_t *)"x", 1) == 0);
    int64_t noted0 = stq_meter_noted(db);
    REQUIRE(noted0 >= 0);
    REQUIRE(stq_meter_note(st, db, e1, 40, 1000, 0) >= 0);
    conn->cache_misses = 9;
    REQUIRE(stq_meter_note(st, db, e1, 60, 2000, 1) >= 0);
    int64_t len = 0;
    char *j = (char *)stq_meter_turn(db, 1500, 3, &len);
    REQUIRE(strstr(j, "\"calls\":1") && strstr(j, "\"us\":60") && strstr(j, "\"lost\":false"));
    stq_free(j);
    // The last statements by count (`stq_meter_noted` before and after): the newest one, both, and more than were kept.
    REQUIRE(stq_meter_noted(db) == noted0 + 2);
    j = (char *)stq_meter_last(db, 1, 3, &len);
    REQUIRE(strstr(j, "\"calls\":1") && strstr(j, "\"us\":60") && strstr(j, "\"lost\":false"));
    stq_free(j);
    j = (char *)stq_meter_last(db, 2, 3, &len);
    REQUIRE(strstr(j, "\"calls\":2") && strstr(j, "\"us\":100") && strstr(j, "\"lost\":false"));
    stq_free(j);
    j = (char *)stq_meter_last(db, 0, 3, &len);
    REQUIRE(strstr(j, "\"top\":[]") && strstr(j, "\"lost\":false"));
    stq_free(j);
    j = (char *)stq_meter_last(db, 1025, 3, &len);
    REQUIRE(strstr(j, "\"lost\":true"));
    stq_free(j);
    j = (char *)stq_meter_take(1, &len);
    REQUIRE(j != NULL && strstr(j, "\"fp\":\"0000000000001234\"") && strstr(j, "\"text\":\"SELECT \\\"q\\\" ?\"") && strstr(j, "\"calls\":2") && strstr(j, "\"us\":100") && strstr(j, "\"preempted\":1") && strstr(j, "\"misses\":9"));
    stq_free(j);
    j = (char *)stq_meter_take(1, &len);
    REQUIRE(strstr(j, "\"entries\":[]") != NULL);
    stq_free(j);
    j = (char *)stq_meter_turn(db, 0, 3, &len);
    REQUIRE(strstr(j, "\"top\":[]") != NULL);
    stq_free(j);
    // (taken: the statements named by count before it are no longer kept, the count left be)
    REQUIRE(stq_meter_noted(db) == noted0 + 2);
    j = (char *)stq_meter_last(db, 1, 3, &len);
    REQUIRE(strstr(j, "\"top\":[]") && strstr(j, "\"lost\":true"));
    stq_free(j);
    REQUIRE(stq_meter_note(st, db, e1, 5, 3000, 0) == -2);
    int32_t e2 = stq_meter_entry(db, 0x1234, (const uint8_t *)"SELECT \"q\" ?", 13);
    REQUIRE(e2 != e1 && e2 >= 0);
    REQUIRE(stq_meter_note(st, db, e2, 5, 3000, 0) >= 0);
    // A table full and never taken: it spills (its sums to `other`, the last statements keeping their own
    // fingerprints), and the fingerprint past it has an entry of its own at once.
    for (int64_t h = 0; h < 511; h++) {
        REQUIRE(stq_meter_entry(db, 0x5000 + h, (const uint8_t *)"f", 1) >= 0);
    }
    int32_t past = stq_meter_entry(db, 0x9999, (const uint8_t *)"new", 3);
    REQUIRE(past % 1024 == 0 && past / 1024 != e2 / 1024);
    REQUIRE(stq_meter_note(st, db, e2, 5, 3100, 0) == -2);
    REQUIRE(stq_meter_note(st, db, past, 7, 3200, 0) >= 0);
    j = (char *)stq_meter_turn(db, 2900, 3, &len);
    REQUIRE(strstr(j, "\"fp\":\"0000000000009999\"") && strstr(j, "\"text\":\"new\"") && strstr(j, "\"fp\":\"0000000000001234\"") && strstr(j, "\"text\":\"SELECT \\\"q\\\" ?\""));
    stq_free(j);
    j = (char *)stq_meter_take(1, &len);
    REQUIRE(strstr(j, "\"fp\":\"0000000000009999\"") && strstr(j, "\"other\":{\"calls\":1,"));
    stq_free(j);
    e2 = stq_meter_entry(db, 0x1234, (const uint8_t *)"SELECT \"q\" ?", 13);
    REQUIRE(stq_meter_note(st, db, e2, 5, 3000, 0) >= 0);
    REQUIRE(stq_finalize(st) == 0);
    REQUIRE(stq_meter_note(st, db, e2, 5, 3000, 0) == -1);
    // Handed on again and again: SQLite's count of misses runs on, and each miss is told once, by the holder that had it.
    // What the last holder's budget counted is no next one's either.
    stq_free(stq_meter_take(1, &len));
    for (int k = 1; k <= 5; k++) {
        REQUIRE(stq_budget_arm(db, 100, -1, 0) == 0 && run_steps(conn, 100000) == 108 && stq_budget_disarm(db) == 1);
        REQUIRE(stq_budget_steps(db) == 108 && stq_budget_by(db) == 1);
        int64_t handed = stq_let_go(db);
        REQUIRE(handed > 0 && stq_take_over(handed, 250) == 0);
        db = handed;
        REQUIRE(stq_budget_steps(db) == 0 && stq_budget_by(db) == 0);
        st = stq_prepare(db, "SELECT 1", 8, &prc);
        e2 = stq_meter_entry(db, 0x1234, (const uint8_t *)"SELECT 1", 8);
        conn->cache_misses += 3;
        REQUIRE(st > 0 && stq_meter_note(st, db, e2, 5, 3000 + k, 0) >= 0 && stq_finalize(st) == 0);
    }
    j = (char *)stq_meter_take(1, &len);
    REQUIRE(strstr(j, "\"calls\":5") && strstr(j, "\"misses\":15"));
    stq_free(j);
    st = stq_prepare(db, "SELECT 1", 8, &prc);
    e2 = stq_meter_entry(db, 0x1234, (const uint8_t *)"SELECT \"q\" ?", 13);
    REQUIRE(st > 0 && stq_meter_note(st, db, e2, 5, 3000, 0) >= 0 && stq_finalize(st) == 0);
    // Closed: its budget and handle gone; a stale handle arms nothing; its sums kept for the next take.
    REQUIRE(stq_close(db) == 0);
    j = (char *)stq_meter_take(1, &len);
    REQUIRE(strstr(j, "\"calls\":1") && strstr(j, "\"us\":5"));
    stq_free(j);
    REQUIRE(stq_meter_entry(db, 1, (const uint8_t *)"x", 1) == -1);
    REQUIRE(stq_budget_arm(db, 1, -1, 0) == 21);
    REQUIRE(stq_budget_disarm(db) == 0);
    REQUIRE(stq_cache_misses(db) == 0);
    REQUIRE(stq_cache_writes(db) == 0);
}

// A stop word (`stq_stop_on`): looked at as a budget is, armed or not, every statement and every wait for a lock given
// up once it is said; a budget armed and let go of since leaves it watched, and the busy timeout it read kept.
static void test_stop_word(void) {
    static int64_t word = 0;
    int64_t db = stq_open("stop.db", 2 | 64 | 32768, 250);
    sqlite3 *conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    REQUIRE(db > 0 && conn->busy_timeout == 250 && conn->progress == NULL);
    REQUIRE(stq_set_no_ckpt_on_close(0, 1) == 21);
    REQUIRE(stq_set_no_ckpt_on_close(db, 7) == 0 && conn->no_ckpt == 1);
    REQUIRE(stq_set_no_ckpt_on_close(db, 0) == 0 && conn->no_ckpt == 0);
    config_mismatch = 1;
    REQUIRE(stq_set_no_ckpt_on_close(db, 1) == 1);
    config_rc = 5;
    REQUIRE(stq_set_no_ckpt_on_close(db, 0) == 5);
    config_rc = config_mismatch = 0;
    REQUIRE(stq_stop_on(db, &word) == 0);
    REQUIRE(conn->progress != NULL && conn->progress_every == 1000 && conn->busy != NULL);
    // Not said: nothing given up; a wait for a lock waits as the busy timeout would.
    REQUIRE(run_steps(conn, 5000) == -1);
    REQUIRE(conn->busy(conn->busy_arg, 0) == 1);
    // Said (as by another thread): the running statement at its next look, a wait at once.
    stq_word_store(&word, 1);
    REQUIRE(stq_word_load(&word) == 1);
    REQUIRE(run_steps(conn, 100000) == 1000);
    REQUIRE(stq_budget_by(db) == 4);
    REQUIRE(conn->busy(conn->busy_arg, 0) == 0);
    // A budget armed and let go of: its own runs out as before, the word watched again after it, said or not.
    stq_word_store(&word, 0);
    REQUIRE(stq_budget_arm(db, 100, -1, 0) == 0);
    REQUIRE(run_steps(conn, 100000) == 108);
    REQUIRE(stq_budget_disarm(db) == 1);
    REQUIRE(conn->progress != NULL && conn->progress_every == 1000 && conn->busy != NULL);
    REQUIRE(run_steps(conn, 5000) == -1);
    // (said while a budget of time is armed: given up by the word, the budget saying why)
    REQUIRE(stq_budget_arm(db, -1, 60000, 0) == 0);
    stq_word_store(&word, 1);
    REQUIRE(run_steps(conn, 100000) == 1000);
    REQUIRE(conn->busy(conn->busy_arg, 0) == 0);
    REQUIRE(stq_budget_disarm(db) == 4);
    // (the busy timeout the word read kept through a budget of time: a wait not given up still waits)
    stq_word_store(&word, 0);
    REQUIRE(conn->busy != NULL && conn->busy(conn->busy_arg, 0) == 1);
    // No word: the connection as it was, its own busy timeout back.
    REQUIRE(stq_stop_on(db, NULL) == 0);
    REQUIRE(conn->progress == NULL && conn->busy == NULL && conn->busy_timeout == 250);
    REQUIRE(run_steps(conn, 100000) == -1);
    // Closed: a stale handle takes no word.
    REQUIRE(stq_close(db) == 0);
    REQUIRE(stq_stop_on(db, &word) == 21);
}

// The allocator's bytes and its most, the whole process's, and one connection's clean pages let go on its thread: a
// handle closed or never opened is refused, nothing freed.
static void test_release_memory(void) {
    int64_t db = stq_open("release.db", 2 | 64 | 32768, 250);
    REQUIRE(db > 0);
    sqlite3 *conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    int64_t base = stq_memory_used();
    REQUIRE(base > 0);
    REQUIRE(stq_memory_highwater(0) >= base);
    // (a table written and scanned whole: its pages kept by the connection's cache)
    mock_fill_cache(conn, 256);
    int64_t full = stq_memory_used();
    REQUIRE(full == base + 256 * 4096);
    REQUIRE(stq_memory_highwater(0) >= full);
    REQUIRE(stq_db_release_memory(db) == 0);
    REQUIRE(conn->released == 1 && conn->cached == 0);
    int64_t after = stq_memory_used();
    REQUIRE(after < full && after == base);
    // (the most stays till it is reset, then it is what is held now)
    REQUIRE(stq_memory_highwater(1) >= full);
    REQUIRE(stq_memory_highwater(0) == after);
    // (nothing kept: let go again, nothing more freed)
    REQUIRE(stq_db_release_memory(db) == 0 && stq_memory_used() == after);
    REQUIRE(stq_close(db) == 0);
    REQUIRE(stq_db_release_memory(db) == 21);
    REQUIRE(stq_db_release_memory(0) == 21);
    REQUIRE(stq_db_release_memory(-1) == 21);
}

// A connection gone idle keeps no schema: counted so at once, its own settings untouched, and counted again at the first
// statement that brought it back; in a transaction only its pages go.
static void test_rest(void) {
    int64_t before = stq_db_memory_used();
    int64_t db = stq_open("rest.db", 2 | 64 | 32768, 250);
    REQUIRE(db > 0);
    sqlite3 *conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    int32_t rc = 0;
    int64_t sel = stq_prepare(db, "SELECT a FROM t", -1, &rc);
    REQUIRE(sel > 0 && rc == 0);
    REQUIRE(stq_step(sel) == 101 && stq_reset(sel) == 0);
    int64_t word = 0;
    REQUIRE(stq_stop_on(db, &word) == 0);
    mock_fill_cache(conn, 4);
    conn->autocommit = 0;
    REQUIRE(stq_db_rest(db) == 0);
    REQUIRE(!conn->schema_gone && conn->cached == 0 && stq_db_memory_used() == before + 2048);
    conn->autocommit = 1;
    mock_fill_cache(conn, 4);
    REQUIRE(stq_db_rest(db) == 0);
    REQUIRE(conn->schema_gone && conn->cached == 0 && stq_db_memory_used() == before);
    REQUIRE(conn->progress != NULL && conn->busy != NULL);
    // (a statement that needs no schema leaves it gone, the next one is counted at once)
    REQUIRE(stq_step(sel) == 101 && stq_reset(sel) == 0);
    REQUIRE(stq_db_memory_used() == before);
    conn->schema_gone = 0;
    REQUIRE(stq_step(sel) == 101 && stq_reset(sel) == 0);
    REQUIRE(stq_db_memory_used() == before + 2048);
    int reads = conn->schema_reads;
    REQUIRE(stq_step(sel) == 101 && stq_reset(sel) == 0);
    REQUIRE(conn->schema_reads == reads);
    REQUIRE(stq_finalize(sel) == 0 && stq_close(db) == 0);
    REQUIRE(stq_db_rest(db) == 21 && stq_db_rest(0) == 21);
}

static void *sum_db_memory(void *arg) {
    int64_t most = 0;
    for (int i = 0; i < 2000; i++) {
        int64_t n = stq_db_memory_used();
        most = n > most ? n : most;
    }
    *(int64_t *)arg = most;
    return NULL;
}

// What each connection holds, read by its holder thread on open, on a statement run (the first and every 64th) and
// at once on a release, summed by any thread with no lock; a closed one counts nothing.
static void test_db_memory(void) {
    int64_t before = stq_db_memory_used();
    int64_t db = stq_open("dbmem.db", 2 | 64 | 32768, 0);
    REQUIRE(db > 0);
    sqlite3 *conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    REQUIRE(stq_db_memory_used() == before + 2048);
    mock_fill_cache(conn, 16);
    // (not read till a statement runs)
    REQUIRE(stq_db_memory_used() == before + 2048);
    REQUIRE(stq_exec(db, "CREATE TABLE t(a)") == 0);
    int64_t filled = before + 2048 + 16 * 4096;
    REQUIRE(stq_db_memory_used() == filled);
    REQUIRE(stq_db_memory_highwater(0) >= filled);
    // (statements run whole read it again every 64th: 63 more leave it, the 64th reads the cache grown)
    mock_fill_cache(conn, 16);
    int32_t rc = 0;
    int64_t st = stq_prepare(db, "SELECT a FROM t", -1, &rc);
    REQUIRE(st > 0 && rc == 0);
    pthread_t reader;
    int64_t seen = 0;
    REQUIRE(pthread_create(&reader, NULL, sum_db_memory, &seen) == 0);
    for (int i = 0; i < 63; i++) {
        REQUIRE(stq_step(st) == 101);
        REQUIRE(stq_reset(st) == 0);
    }
    REQUIRE(stq_db_memory_used() == filled);
    REQUIRE(stq_step(st) == 101);
    int64_t grown = filled + 16 * 4096;
    REQUIRE(stq_db_memory_used() == grown);
    REQUIRE(pthread_join(reader, NULL) == 0);
    REQUIRE(seen >= filled && seen <= grown);
    REQUIRE(stq_finalize(st) == 0);
    // (a release shown at once; the most stays till reset)
    REQUIRE(stq_db_release_memory(db) == 0);
    REQUIRE(stq_db_memory_used() == before + 2048);
    REQUIRE(stq_db_memory_highwater(1) >= grown);
    REQUIRE(stq_db_memory_highwater(0) == before + 2048);
    REQUIRE(stq_close(db) == 0);
    REQUIRE(stq_db_memory_used() == before);
    // (the allocator's own count kept where it answers)
    REQUIRE(stq_memory_used() > 0);
}

// Text and blobs borrowed where SQLite holds them: its own pointer, its length after it, nothing for a stale handle or
// an empty or NULL value; the copying readers still answer the same bytes.
static void test_borrowed_columns(void) {
    int64_t db = stq_open("borrow.db", 2 | 64 | 32768, 250);
    REQUIRE(db > 0);
    int32_t rc = 0;
    const char *sql = "SELECT v FROM t";
    int64_t st = stq_prepare(db, sql, (int32_t)strlen(sql), &rc);
    REQUIRE(st > 0 && rc == 0);
    static const char value[] = "h\xc3\xa9llo\0tail";
    g_col_value = value;
    g_col_len = (int)sizeof(value) - 1;
    for (int blob = 0; blob < 2; blob++) {
        int64_t n = -7;
        g_col_asks = 0;
        const void *p = blob ? stq_column_blob_borrowed(st, 0, &n) : stq_column_text_borrowed(st, 0, &n);
        REQUIRE(p == (const void *)value && n == g_col_len);
        REQUIRE(g_col_asks == 2 && g_col_asked[0] == (blob ? 'b' : 't') && g_col_asked[1] == 'n');
        int64_t cn = 0;
        void *c = blob ? stq_column_blob(st, 0, &cn) : stq_column_text(st, 0, &cn);
        REQUIRE(c != NULL && c != (void *)value && cn == n && memcmp(c, p, (size_t)n) == 0);
        stq_free(c);
        // (no length asked for: still the pointer)
        REQUIRE((blob ? stq_column_blob_borrowed(st, 0, NULL) : stq_column_text_borrowed(st, 0, NULL)) == (const void *)value);
    }
    // (an empty value and a SQL NULL: nothing, 0)
    g_col_len = 0;
    int64_t n = -7;
    REQUIRE(stq_column_text_borrowed(st, 0, &n) == NULL && n == 0);
    n = -7;
    REQUIRE(stq_column_blob_borrowed(st, 0, &n) == NULL && n == 0);
    g_col_len = 5;
    g_col_null = 1;
    n = -7;
    REQUIRE(stq_column_text_borrowed(st, 0, &n) == NULL && n == 0);
    n = -7;
    REQUIRE(stq_column_blob_borrowed(st, 0, &n) == NULL && n == 0);
    g_col_null = 0;
    // (a stale or unknown handle: nothing, SQLite not asked)
    REQUIRE(stq_finalize(st) == 0);
    g_col_asks = 0;
    n = -7;
    REQUIRE(stq_column_text_borrowed(st, 0, &n) == NULL && n == 0);
    n = -7;
    REQUIRE(stq_column_blob_borrowed(st, 0, &n) == NULL && n == 0);
    n = -7;
    REQUIRE(stq_column_text_borrowed(0, 0, &n) == NULL && n == 0);
    n = -7;
    REQUIRE(stq_column_blob_borrowed(-1, 0, &n) == NULL && n == 0);
    REQUIRE(g_col_asks == 0);
    g_col_value = NULL;
    g_col_len = 0;
    REQUIRE(stq_close(db) == 0);
}

// Runs `st` whole `n` times.
static void run_whole(int64_t st, int n) {
    for (int i = 0; i < n; i++) {
        REQUIRE(stq_step(st) == 101);
        REQUIRE(stq_reset(st) == 0);
    }
}

// A connection's schema is walked again only where a statement of its own may have changed it (one beginning
// CREATE, DROP, ALTER, ATTACH, DETACH or VACUUM, after blanks and comments), or every 64th paced read for another's;
// its cache on every paced read as before.
static void test_db_memory_schema(void) {
    int64_t before = stq_db_memory_used();
    int64_t db = stq_open("dbschema.db", 2 | 64 | 32768, 0);
    REQUIRE(db > 0);
    sqlite3 *conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    REQUIRE(conn->schema_reads == 1);
    REQUIRE(stq_exec(db, "CREATE TABLE t(a)") == 0); // tick 0: read whole
    REQUIRE(conn->schema_reads == 2 && stq_db_memory_used() == before + 2048);
    int32_t rc = 0;
    int64_t sel = stq_prepare(db, "SELECT a FROM t", -1, &rc);
    REQUIRE(sel > 0 && rc == 0);
    // (grown by another connection: the cache read at tick 64, the schema as it was)
    conn->schema_grown = 1024;
    mock_fill_cache(conn, 1);
    run_whole(sel, 64);
    REQUIRE(conn->schema_reads == 2 && stq_db_memory_used() == before + 2048 + 4096);
    // (statements that change no schema mark none: a savepoint, a write, a column named created_at)
    REQUIRE(stq_exec(db, "SAVEPOINT s; INSERT INTO t(a) VALUES('drop'); RELEASE s") == 0);
    int64_t ins = stq_prepare(db, " UPDATE t SET a = created_at", -1, &rc);
    REQUIRE(ins > 0 && rc == 0);
    run_whole(ins, 1);
    // (its own index made, in lower case after a comment: read again at the next paced read, tick 128)
    int64_t idx = stq_prepare(db, "  /* an index */ -- of a\n create index i on t(a)", -1, &rc);
    REQUIRE(idx > 0 && rc == 0);
    run_whole(idx, 1);
    REQUIRE(conn->schema_reads == 2);
    run_whole(sel, 60);
    REQUIRE(conn->schema_reads == 2 && stq_db_memory_used() == before + 2048 + 4096);
    run_whole(sel, 1);
    REQUIRE(conn->schema_reads == 3 && stq_db_memory_used() == before + 3072 + 4096);
    // (a script's second statement dropping a table marks it too: read at tick 192)
    conn->schema_grown = 0;
    REQUIRE(stq_exec(db, "SELECT 1;\n\tDrop TABLE t") == 0);
    run_whole(sel, 62);
    REQUIRE(conn->schema_reads == 3);
    run_whole(sel, 1);
    REQUIRE(conn->schema_reads == 4 && stq_db_memory_used() == before + 2048 + 4096);
    // (another's change read at the latest every 64th paced read: tick 64 * 64)
    conn->schema_grown = 512;
    run_whole(sel, 64 * 64 - 193);
    REQUIRE(conn->schema_reads == 4 && stq_db_memory_used() == before + 2048 + 4096);
    run_whole(sel, 1);
    REQUIRE(conn->schema_reads == 5 && stq_db_memory_used() == before + 2560 + 4096);
    // (a release reads it whole at once)
    conn->schema_grown = 0;
    REQUIRE(stq_db_release_memory(db) == 0);
    REQUIRE(conn->schema_reads == 6 && stq_db_memory_used() == before + 2048);
    REQUIRE(stq_finalize(sel) == 0 && stq_finalize(ins) == 0 && stq_finalize(idx) == 0);
    REQUIRE(stq_close(db) == 0);
    REQUIRE(stq_db_memory_used() == before);
}

// A connection's statements are walked again only at the paced read after one was prepared or finalized. What the ones
// kept grow by as they run, none prepared since, is read with the schema: every 64th paced read.
static void test_db_memory_stmts(void) {
    int64_t before = stq_db_memory_used();
    int64_t db = stq_open("dbstmts.db", 2 | 64 | 32768, 0);
    REQUIRE(db > 0);
    sqlite3 *conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    int64_t base = before + 2048;
    REQUIRE(conn->stmt_reads == 1 && stq_db_memory_used() == base);
    int32_t rc = 0;
    int64_t a = stq_prepare(db, "SELECT a FROM t", -1, &rc);
    REQUIRE(a > 0 && rc == 0);
    conn->stmt_bytes = 1000;
    run_whole(a, 1); // tick 0: read whole
    REQUIRE(conn->stmt_reads == 2 && stq_db_memory_used() == base + 1000);
    // (none prepared since: the cache read at tick 64, the statements not walked)
    mock_fill_cache(conn, 1);
    run_whole(a, 64);
    REQUIRE(conn->stmt_reads == 2 && stq_db_memory_used() == base + 1000 + 4096);
    // (another prepared: read at tick 128, once)
    int64_t b = stq_prepare(db, "SELECT b FROM t", -1, &rc);
    REQUIRE(b > 0 && rc == 0);
    conn->stmt_bytes = 1700;
    run_whole(b, 63);
    REQUIRE(conn->stmt_reads == 2 && stq_db_memory_used() == base + 1000 + 4096);
    run_whole(b, 1);
    REQUIRE(conn->stmt_reads == 3 && stq_db_memory_used() == base + 1700 + 4096);
    // (one refused marks nothing; one finalized is let go of at tick 192)
    REQUIRE(stq_prepare(db, NULL, -1, &rc) == 0);
    REQUIRE(stq_finalize(b) == 0);
    conn->stmt_bytes = 1000;
    run_whole(a, 64);
    REQUIRE(conn->stmt_reads == 4 && stq_db_memory_used() == base + 1000 + 4096);
    // (the one kept grown, a long value bound to it, none prepared or finalized: read by tick 64 * 64 and not before)
    conn->stmt_bytes = 900000;
    run_whole(a, 64 * 64 - 193);
    REQUIRE(conn->stmt_reads == 4 && stq_db_memory_used() == base + 1000 + 4096);
    run_whole(a, 1);
    REQUIRE(conn->stmt_reads == 5 && stq_db_memory_used() == base + 900000 + 4096);
    REQUIRE(stq_db_memory_highwater(0) >= base + 900000 + 4096);
    // (grown again and a release: read at once)
    conn->stmt_bytes = 950000;
    REQUIRE(stq_db_release_memory(db) == 0);
    REQUIRE(conn->stmt_reads == 6 && stq_db_memory_used() == base + 950000);
    // (a statement outliving its connection: its slot, another's by then, is not marked)
    REQUIRE(stq_close(db) == 0 && stq_db_memory_used() == before);
    int64_t next = stq_open("dbstmts2.db", 2 | 64 | 32768, 0);
    REQUIRE(next > 0);
    conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
    REQUIRE(stq_exec(next, "SELECT 1") == 0);
    REQUIRE(conn->stmt_reads == 2 && stq_finalize(a) == 0);
    for (int i = 0; i < 64; i++) {
        REQUIRE(stq_exec(next, "SELECT 1") == 0);
    }
    REQUIRE(conn->stmt_reads == 2);
    REQUIRE(stq_close(next) == 0 && stq_db_memory_used() == before);
}

static void test_file_id(void) {
    char path[] = "stq-file-XXXXXX";
    int fd = mkstemp(path);
    REQUIRE(fd >= 0);
    int64_t dev = 0, ino = 0;
    REQUIRE(stq_file_id(path, &dev, &ino) == 1 && ino != 0);
    REQUIRE(close(fd) == 0);
    REQUIRE(unlink(path) == 0);
    REQUIRE(stq_file_id(path, &dev, &ino) == 0);
    REQUIRE(stq_file_id(".", &dev, &ino) == 0);
}

// The WAL hook set and let go of on a connection held, never on one closed; the version and VFS as SQLite says them.
static int test_hook_cb(void *arg, sqlite3 *db, const char *name, int frames) {
    (void)arg, (void)db, (void)name, (void)frames;
    return 0;
}

static void test_wal_hook(void) {
    REQUIRE(stq_libversion_number() == 3051003);
    REQUIRE(stq_has_vfs("unix-excl") == 1 && stq_has_vfs("nope") == 0 && stq_has_vfs(NULL) == 0);
    int64_t db = stq_open("ok.db", 2 | 64 | 32768, 250);
    REQUIRE(db > 0);
    int arg = 7;
    REQUIRE(stq_wal_hook_set(db, test_hook_cb, &arg) == 0);
    REQUIRE(g_wal_hook_cb == test_hook_cb && g_wal_hook_arg == &arg);
    REQUIRE(stq_wal_hook_set(db, NULL, &arg) == 0);
    REQUIRE(g_wal_hook_cb == NULL && g_wal_hook_arg == NULL);
    REQUIRE(stq_close(db) == 0);
    g_wal_hook_cb = NULL;
    REQUIRE(stq_wal_hook_set(db, test_hook_cb, &arg) == 21);
    REQUIRE(g_wal_hook_cb == NULL);
}

#ifndef _WIN32
static void *stq_stamp_tsan_worker(void *arg) {
    const char *db_path = (const char *)arg;
    int64_t w0 = 0, w1 = 0, w2 = 0, w3 = 0;
    for (int i = 0; i < 40; i++) {
        int64_t h = stq_open(db_path, 6, 0);
        REQUIRE(h > 0);
        (void)stq_file_stamp(db_path, &w0, &w1, &w2, &w3);
        REQUIRE(stq_close(h) == 0);
    }
    return NULL;
}
#endif

static void test_handover_close(void) {
    int64_t first = stq_open("first.db", 6, 0);
    int64_t second = stq_open("second.db", 6, 0);
    REQUIRE(first > 0 && second > 0);
    stq_set_no_ckpt_on_close_all(1);
    REQUIRE(stq_close(first) == 0 && no_ckpt_at_close == 1);
    stq_set_no_ckpt_on_close_all(0);
    REQUIRE(stq_close(second) == 0 && no_ckpt_at_close == 0);
}

int main(void) {
    test_handover_close();
    test_search_match();
    test_file_id();
    test_wal_hook();
    REQUIRE(stq_disable_memstatus() == 0);
    test_borrowed_columns();
    test_db_memory();
    test_db_memory_schema();
    test_db_memory_stmts();
    test_release_memory();
    test_rest();
    test_budgets();
    test_stop_word();
    test_unlocked_lookups();
    test_owner_thread();
    // 1. Open failure returns negative rc; errstr works.
    int64_t bad_db = stq_open("fail_open", 2 | 64 | 32768, 250);
    REQUIRE(bad_db == -14);
    int64_t elen = 0;
    void *estr = stq_errstr(14, &elen);
    REQUIRE(estr != NULL && elen > 0);
    stq_free(estr);

    // 2. Valid open, prepare SELECT (readonly=1, params=2) and INSERT (readonly=0, params=3).
    int64_t db = stq_open("test.db", 2 | 64 | 32768, 250);
    REQUIRE(db > 0);

    int32_t rc = 0;
    const char *sel_sql = "SELECT a, b FROM t WHERE x = ? AND y = ?";
    int64_t sel = stq_prepare(db, sel_sql, (int32_t)strlen(sel_sql), &rc);
    REQUIRE(sel > 0 && rc == 0);
    REQUIRE(stq_stmt_readonly(sel) == 1);
    REQUIRE(stq_bind_parameter_count(sel) == 2);

    const char *ins_sql = "INSERT INTO t VALUES (?, ?, ?)";
    int64_t ins = stq_prepare(db, ins_sql, (int32_t)strlen(ins_sql), &rc);
    REQUIRE(ins > 0 && rc == 0);
    REQUIRE(stq_stmt_readonly(ins) == 0);
    REQUIRE(stq_bind_parameter_count(ins) == 3);

    // 3. Finalize invalidates handles; post-finalize queries return 0 safely (no UAF).
    REQUIRE(stq_finalize(sel) == 0);
    REQUIRE(stq_finalize(sel) == 21); // SQLITE_MISUSE
    REQUIRE(stq_stmt_readonly(sel) == 0);
    REQUIRE(stq_bind_parameter_count(sel) == 0);

    REQUIRE(stq_finalize(ins) == 0);
    REQUIRE(stq_stmt_readonly(0) == 0);
    REQUIRE(stq_bind_parameter_count(0) == 0);
    REQUIRE(stq_stmt_readonly(-1) == 0);
    REQUIRE(stq_bind_parameter_count(-1) == 0);

    REQUIRE(stq_close(db) == 0);
    REQUIRE(stq_close(db) == 21);

    // 4. Multi-threaded handle table stress (TSan verification).
    pthread_t threads[4];
    int ids[4] = {0, 1, 2, 3};
    for (int i = 0; i < 4; i++) {
        REQUIRE(pthread_create(&threads[i], NULL, worker_thread, &ids[i]) == 0);
    }
    for (int i = 0; i < 4; i++) {
        REQUIRE(pthread_join(threads[i], NULL) == 0);
    }

    // 5. ECMAScript shortest-decimal double formatting (`stq_format_js_double`).
    struct {
        double v;
        const char *want;
    } fmt_cases[] = {
        {0.0, "0"},
        {-0.0, "0"},
        {1.0, "1"},
        {100.0, "100"},
        {1.5, "1.5"},
        {-1.5, "-1.5"},
        {0.00001, "0.00001"},
        {0.000001, "0.000001"},
        {1e-7, "1e-7"},
        {1.5e-7, "1.5e-7"},
        {1e20, "100000000000000000000"},
        {1e21, "1e+21"},
        {1.8531501765868567e21, "1.8531501765868567e+21"},
        {9007199254740992.0, "9007199254740992"},
        // Asymmetric rounding boundaries (powers of two where upper half-ULP is 2x lower).
        {5.960464477539063e-8, "5.960464477539063e-8"},   // 2^-24
        {-5.960464477539063e-8, "-5.960464477539063e-8"}, // -2^-24
        {2.9802322387695312e-8, "2.9802322387695312e-8"}, // 2^-25
        {2.220446049250313e-16, "2.220446049250313e-16"}, // 2^-52 (DBL_EPSILON)
        {1.1102230246251565e-16, "1.1102230246251565e-16"}, // 2^-53
        {2.2250738585072014e-308, "2.2250738585072014e-308"}, // 2^-1022 (DBL_MIN)
        {5e-324, "5e-324"},                               // 2^-1074 (DBL_TRUE_MIN)
    };
    for (size_t i = 0; i < sizeof(fmt_cases) / sizeof(fmt_cases[0]); i++) {
        int64_t flen = 0;
        char *fstr = (char *)stq_format_js_double(fmt_cases[i].v, &flen);
        REQUIRE(fstr != NULL);
        REQUIRE((size_t)flen == strlen(fmt_cases[i].want));
        REQUIRE(memcmp(fstr, fmt_cases[i].want, (size_t)flen) == 0);
        stq_free(fstr);
    }
    // Non-finite doubles -> "null".
    double zero_d = 0.0;
    double nonfinite[3] = {0.0 / zero_d, 1.0 / zero_d, -1.0 / zero_d};
    for (int i = 0; i < 3; i++) {
        int64_t flen = 0;
        char *fstr = (char *)stq_format_js_double(nonfinite[i], &flen);
        REQUIRE(fstr != NULL && flen == 4 && memcmp(fstr, "null", 4) == 0);
        stq_free(fstr);
    }

    // 6. Exhaustive equivalence verification of binary-search + fast-int stq_format_js_double
    //    against the original linear reference over powers of 2 (±1 ULP), realistic costs, and
    //    random IEEE-754 bit patterns.
    {
        uint64_t rng = 0x9e3779b97f4a7c15ULL;
        const int total_rand = 20000;
        for (int kind = 0; kind < 3; kind++) {
            int count = (kind == 0) ? 2098 * 3 : (kind == 1 ? 5000 : total_rand);
            for (int idx = 0; idx < count; idx++) {
                double v = 0.0;
                if (kind == 0) {
                    // Every power of 2 (subnormals + normals) and ±1 ULP around it.
                    int exp_idx = idx / 3;
                    int delta = (idx % 3) - 1;
                    uint64_t bits = 0;
                    if (exp_idx < 52) {
                        bits = 1ULL << exp_idx;
                    } else {
                        uint64_t e = (uint64_t)(exp_idx - 51);
                        if (e >= 2047ULL) {
                            continue;
                        }
                        bits = e << 52;
                    }
                    if (delta < 0 && bits > 0) {
                        bits -= 1ULL;
                    } else if (delta > 0 && bits < 0x7fefffffffffffffULL) {
                        bits += 1ULL;
                    }
                    if (idx & 1) {
                        bits |= (1ULL << 63);
                    }
                    memcpy(&v, &bits, sizeof(v));
                } else if (kind == 1) {
                    // Realistic token/cost doubles and integer boundaries.
                    rng ^= rng >> 12;
                    rng ^= rng << 25;
                    rng ^= rng >> 27;
                    uint64_t r = rng * 2685821657736338717ULL;
                    if (idx < 256) {
                        v = (double)((int64_t)(9007199254740991LL - idx));
                    } else if (idx < 512) {
                        v = -(double)((int64_t)(9007199254740991LL - (idx - 256)));
                    } else {
                        double tokens = (double)(r % 1000000000ULL);
                        double price = (double)((r >> 32) % 100ULL + 1ULL) * 0.25;
                        v = (tokens * price) / 1.0e6;
                    }
                } else {
                    rng ^= rng >> 12;
                    rng ^= rng << 25;
                    rng ^= rng >> 27;
                    uint64_t bits = rng * 2685821657736338717ULL;
                    memcpy(&v, &bits, sizeof(v));
                }
                int64_t got_len = 0;
                char *got = (char *)stq_format_js_double(v, &got_len);
                REQUIRE(got != NULL && got_len > 0 && got_len < 64);
                char got_z[64];
                memcpy(got_z, got, (size_t)got_len);
                got_z[got_len] = '\0';
                stq_free(got);

                if (v != v || (v - v) != 0.0) {
                    REQUIRE(strcmp(got_z, "null") == 0);
                } else if (v == 0.0) {
                    REQUIRE(strcmp(got_z, "0") == 0);
                } else {
                    // Must round-trip identically via strtod!
                    REQUIRE(strtod(got_z, NULL) == v);
                    // Verify shortest-precision match against linear reference for non-integers.
                    double ax = v < 0.0 ? -v : v;
                    if (!(ax <= 9007199254740991.0 && (double)(int64_t)ax == ax)) {
                        int ref_prec = -1;
                        for (int prec = 0; prec <= 16; prec++) {
                            char sci[64];
                            snprintf(sci, sizeof(sci), "%.*e", prec, ax);
                            if (strtod(sci, NULL) == ax) {
                                ref_prec = prec;
                                break;
                            }
                            char c0[32];
                            int ck = 0;
                            const char *p = sci;
                            while (*p != '\0' && *p != 'e' && *p != 'E') {
                                if (*p >= '0' && *p <= '9' && ck < 31) c0[ck++] = *p;
                                p++;
                            }
                            c0[ck] = '\0';
                            int cexp = (*p == 'e' || *p == 'E') ? atoi(p + 1) : 0;
                            char up[32];
                            memcpy(up, c0, (size_t)ck + 1);
                            int up_exp = cexp;
                            int carry = 1;
                            for (int j = ck - 1; j >= 0 && carry; j--) {
                                if (up[j] == '9') up[j] = '0';
                                else { up[j]++; carry = 0; }
                            }
                            if (carry) {
                                up[0] = '1';
                                for (int j = 1; j < ck; j++) up[j] = '0';
                                up_exp = cexp + 1;
                            }
                            char up_sci[64];
                            int up_p = 0;
                            up_sci[up_p++] = up[0];
                            if (ck > 1) {
                                up_sci[up_p++] = '.';
                                memcpy(up_sci + up_p, up + 1, (size_t)(ck - 1));
                                up_p += ck - 1;
                            }
                            snprintf(up_sci + up_p, sizeof(up_sci) - (size_t)up_p, "e%+03d", up_exp);
                            if (strtod(up_sci, NULL) == ax) {
                                ref_prec = prec;
                                break;
                            }
                            char dn[32];
                            memcpy(dn, c0, (size_t)ck + 1);
                            int dn_exp = cexp;
                            int all_zero = 1;
                            for (int j = 1; j < ck; j++) {
                                if (dn[j] != '0') { all_zero = 0; break; }
                            }
                            if (dn[0] == '1' && all_zero) {
                                for (int j = 0; j < ck; j++) dn[j] = '9';
                                dn_exp = cexp - 1;
                            } else {
                                int borrow = 1;
                                for (int j = ck - 1; j >= 0 && borrow; j--) {
                                    if (dn[j] == '0') dn[j] = '9';
                                    else { dn[j]--; borrow = 0; }
                                }
                            }
                            char dn_sci[64];
                            int dn_p = 0;
                            dn_sci[dn_p++] = dn[0];
                            if (ck > 1) {
                                dn_sci[dn_p++] = '.';
                                memcpy(dn_sci + dn_p, dn + 1, (size_t)(ck - 1));
                                dn_p += ck - 1;
                            }
                            snprintf(dn_sci + dn_p, sizeof(dn_sci) - (size_t)dn_p, "e%+03d", dn_exp);
                            if (strtod(dn_sci, NULL) == ax) {
                                ref_prec = prec;
                                break;
                            }
                        }
                        REQUIRE(ref_prec >= 0);
                        // Count significant digits in got_z (excluding sign, leading 0s, '.', exponent)
                        const char *q = got_z;
                        if (*q == '-') q++;
                        int sig = 0;
                        int seen_nz = 0;
                        int trailing_z = 0;
                        while (*q != '\0' && *q != 'e' && *q != 'E') {
                            if (*q >= '0' && *q <= '9') {
                                if (*q != '0') {
                                    seen_nz = 1;
                                    sig += trailing_z + 1;
                                    trailing_z = 0;
                                } else if (seen_nz) {
                                    trailing_z++;
                                }
                            }
                            q++;
                        }
                        REQUIRE(sig <= ref_prec + 1);
                    }
                }
            }
        }
    }

    // Verify stq_stmt_status count, reset, and invalid-handle safety.
    {
        int64_t sdb = stq_open(":memory:", 6, 0);
        REQUIRE(sdb > 0);
        int32_t prc = 0;
        const char *q = "SELECT 1";
        int64_t ss = stq_prepare(sdb, q, (int32_t)strlen(q), &prc);
        REQUIRE(ss > 0 && prc == 0);
        REQUIRE(stq_stmt_status(ss, 4, 0) == 0);
        REQUIRE(stq_step(ss) == 101);
        REQUIRE(stq_step(ss) == 101);
        REQUIRE(stq_stmt_status(ss, 4, 0) == 2);
        REQUIRE(stq_stmt_status(ss, 4, 1) == 2);
        REQUIRE(stq_stmt_status(ss, 4, 0) == 0);
        REQUIRE(stq_finalize(ss) == 0);
        REQUIRE(stq_stmt_status(ss, 4, 0) == 0);
        REQUIRE(stq_close(sdb) == 0);
    }

    // stq_backup: whole in one step; misuse on a bad, closed or same handle; SQLite's code where it refuses.
    {
        int64_t dst = stq_open("dst.db", 6, 0);
        sqlite3 *dst_conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
        int64_t src = stq_open(":memory:", 6, 0);
        sqlite3 *src_conn = __atomic_load_n(&g_last_opened, __ATOMIC_RELAXED);
        REQUIRE(dst > 0 && src > 0);
        REQUIRE(stq_backup(dst, src) == 0 && g_backups_done == 1);
        REQUIRE(stq_backup(dst, dst) == 21);
        REQUIRE(stq_backup(0, src) == 21 && stq_backup(dst, -1) == 21);
        dst_conn->autocommit = 0; // a transaction open on dst: refused at init
        dst_conn->errcode = 0;
        REQUIRE(stq_backup(dst, src) == 1);
        dst_conn->errcode = 8; // SQLITE_READONLY: exact errcode preserved
        REQUIRE(stq_backup(dst, src) == 8);
        dst_conn->errcode = 0;
        dst_conn->autocommit = 1;
        src_conn->autocommit = 0; // src writing: the step's code, not finish's
        REQUIRE(stq_backup(dst, src) == 5 && g_backups_done == 1);
        src_conn->autocommit = 1;
        REQUIRE(stq_close(src) == 0);
        REQUIRE(stq_backup(dst, src) == 21);
        REQUIRE(stq_close(dst) == 0);
    }

    // stq_file_stamp: Rollback mode, WAL mode, WAL missing -shm (no fallback), -shm mismatch, bad magic/version.
    {
        char dir_tmpl[] = "/tmp/stq_stamp_test_XXXXXX";
        char *dir = mkdtemp(dir_tmpl);
        REQUIRE(dir != NULL);
        char db_path[256];
        char shm_path[264];
        snprintf(db_path, sizeof(db_path), "%s/test.db", dir);
        snprintf(shm_path, sizeof(shm_path), "%s/test.db-shm", dir);

        int64_t w0 = 0, w1 = 0, w2 = 0, w3 = 0;
        REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 0);
        REQUIRE(stq_file_stamp("", &w0, &w1, &w2, &w3) == 0);
        REQUIRE(stq_file_stamp(NULL, &w0, &w1, &w2, &w3) == 0);

        // Bad magic
        uint8_t hdr[100];
        memset(hdr, 0, sizeof(hdr));
        memcpy(hdr, "Not SQLite hdr!", 16);
        hdr[18] = 1;
        hdr[19] = 1;
        FILE *fp = fopen(db_path, "wb");
        REQUIRE(fp != NULL && fwrite(hdr, 1, sizeof(hdr), fp) == sizeof(hdr));
        fclose(fp);
        REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 0);

        // Mode 1 (Rollback journal)
        memset(hdr, 0, sizeof(hdr));
        memcpy(hdr, "SQLite format 3", 16);
        hdr[18] = 1;
        hdr[19] = 1;
        // change=0x01020304, db_size=0x00000010, fl_trunk=0x00000005, fl_cnt=0x00000002, schema=0x00000007
        hdr[24] = 0x01; hdr[25] = 0x02; hdr[26] = 0x03; hdr[27] = 0x04;
        hdr[31] = 0x10;
        hdr[35] = 0x05;
        hdr[39] = 0x02;
        hdr[43] = 0x07;
        fp = fopen(db_path, "wb");
        REQUIRE(fp != NULL && fwrite(hdr, 1, sizeof(hdr), fp) == sizeof(hdr));
        fclose(fp);
        REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 1);
        REQUIRE(w0 == (int64_t)((1ULL << 32) | 0x01020304ULL));
        REQUIRE(w1 == (int64_t)((0x10ULL << 32) | 0x07ULL));
        REQUIRE(w2 == (int64_t)((0x05ULL << 32) | 0x02ULL));
        REQUIRE(w3 == 0);

        // Mode 2 (WAL) without -shm: MUST return 0, never fall back to Mode 1!
        hdr[18] = 2;
        hdr[19] = 2;
        fp = fopen(db_path, "wb");
        REQUIRE(fp != NULL && fwrite(hdr, 1, sizeof(hdr), fp) == sizeof(hdr));
        fclose(fp);
        REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 0);

        // Mode 2 (WAL) with valid -shm
        uint8_t shm[96];
        memset(shm, 0, sizeof(shm));
        uint32_t i_ver = 3007000u, i_chg = 42u, mx_fr = 7u, n_pg = 12u;
        uint32_t ck0 = 0x11223344u, ck1 = 0x55667788u, s0 = 0xAABBCCDDu, s1 = 0x13579BDFu;
        uint16_t sz_pg = 4096u;
        memcpy(shm + 0, &i_ver, 4);
        memcpy(shm + 8, &i_chg, 4);
        shm[12] = 1u;
        shm[13] = 0u;
        memcpy(shm + 14, &sz_pg, 2);
        memcpy(shm + 16, &mx_fr, 4);
        memcpy(shm + 20, &n_pg, 4);
        memcpy(shm + 24, &ck0, 4);
        memcpy(shm + 28, &ck1, 4);
        memcpy(shm + 32, &s0, 4);
        memcpy(shm + 36, &s1, 4);
        memcpy(shm + 48, shm, 48);
        fp = fopen(shm_path, "wb");
        REQUIRE(fp != NULL && fwrite(shm, 1, sizeof(shm), fp) == sizeof(shm));
        fclose(fp);
        REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 1);
        REQUIRE(w0 == (int64_t)((2ULL << 32) | 42ULL));
        REQUIRE(w1 == (int64_t)((7ULL << 32) | 12ULL));
        REQUIRE(w2 == (int64_t)(((uint64_t)ck0 << 32) | (uint64_t)ck1));
        REQUIRE(w3 == (int64_t)(((uint64_t)s0 << 32) | (uint64_t)s1));

        // -shm double-buffer mismatch -> 0
        shm[48 + 8] ^= 0xFF;
        fp = fopen(shm_path, "wb");
        REQUIRE(fp != NULL && fwrite(shm, 1, sizeof(shm), fp) == sizeof(shm));
        fclose(fp);
        REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 0);

        // -shm bad iVersion -> 0
        uint32_t bad_ver = 1234u;
        memcpy(shm + 0, &bad_ver, 4);
        memcpy(shm + 48, shm, 48);
        fp = fopen(shm_path, "wb");
        REQUIRE(fp != NULL && fwrite(shm, 1, sizeof(shm), fp) == sizeof(shm));
        fclose(fp);
        REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 0);

        // Unsupported header version -> 0
        hdr[18] = 3;
        hdr[19] = 3;
        fp = fopen(db_path, "wb");
        REQUIRE(fp != NULL && fwrite(hdr, 1, sizeof(hdr), fp) == sizeof(hdr));
        fclose(fp);
        REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 0);

        unlink(shm_path);
        unlink(db_path);
        rmdir(dir);
    }

#ifndef _WIN32
    // POSIX fcntl(F_SETLK) lock survival across stq_file_stamp (verified from forked child
    // because same-process F_GETLK always returns F_UNLCK), plus bounded fd lifecycle and
    // concurrent open/stamp/close stress for TSan.
    {
        char dir[] = "/tmp/stq_fcntl_XXXXXX";
        REQUIRE(mkdtemp(dir) != NULL);
        char db_path[256], shm_path[256];
        snprintf(db_path, sizeof(db_path), "%s/wal.db", dir);
        snprintf(shm_path, sizeof(shm_path), "%s/wal.db-shm", dir);

        uint8_t hdr[100];
        memset(hdr, 0, sizeof(hdr));
        memcpy(hdr, "SQLite format 3", 16);
        hdr[18] = 2;
        hdr[19] = 2;
        FILE *fp = fopen(db_path, "wb");
        REQUIRE(fp != NULL && fwrite(hdr, 1, sizeof(hdr), fp) == sizeof(hdr));
        fclose(fp);

        uint8_t shm[96];
        memset(shm, 0, sizeof(shm));
        uint32_t i_ver = 3007000u, i_chg = 7u, mx_fr = 3u, n_pg = 5u;
        uint16_t sz_pg = 4096u;
        memcpy(shm + 0, &i_ver, 4);
        memcpy(shm + 8, &i_chg, 4);
        shm[12] = 1u;
        shm[13] = 0u;
        memcpy(shm + 14, &sz_pg, 2);
        memcpy(shm + 16, &mx_fr, 4);
        memcpy(shm + 20, &n_pg, 4);
        memcpy(shm + 48, shm, 48);
        fp = fopen(shm_path, "wb");
        REQUIRE(fp != NULL && fwrite(shm, 1, sizeof(shm), fp) == sizeof(shm));
        fclose(fp);

        // (a) Hold F_WRLCK on both .db and .db-shm while stq_open is active; 10x stq_file_stamp
        // must NOT release either lock (verified via fork() + F_GETLK).
        int lock_db_fd = open(db_path, O_RDWR);
        int lock_shm_fd = open(shm_path, O_RDWR);
        REQUIRE(lock_db_fd >= 0 && lock_shm_fd >= 0);
        struct flock fl;
        memset(&fl, 0, sizeof(fl));
        fl.l_type = F_WRLCK;
        fl.l_whence = SEEK_SET;
        fl.l_start = 1073741824; // SQLite PENDING_BYTE
        fl.l_len = 1;
        REQUIRE(fcntl(lock_db_fd, F_SETLK, &fl) == 0);
        fl.l_start = 120; // SQLite WAL_WRITE_LOCK
        fl.l_len = 1;
        REQUIRE(fcntl(lock_shm_fd, F_SETLK, &fl) == 0);

        int64_t h = stq_open(db_path, 6, 0);
        REQUIRE(h > 0);
        int64_t w0 = 0, w1 = 0, w2 = 0, w3 = 0;
        for (int i = 0; i < 10; i++) {
            REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 1);
            REQUIRE(w0 == (int64_t)((2ULL << 32) | 7ULL));
        }

        pid_t parent_pid = getpid();
        pid_t child = fork();
        REQUIRE(child >= 0);
        if (child == 0) {
            int cdb = open(db_path, O_RDWR);
            int cshm = open(shm_path, O_RDWR);
            if (cdb < 0 || cshm < 0) _exit(2);
            struct flock q;
            memset(&q, 0, sizeof(q));
            q.l_type = F_WRLCK;
            q.l_whence = SEEK_SET;
            q.l_start = 1073741824;
            q.l_len = 1;
            if (fcntl(cdb, F_GETLK, &q) != 0 || q.l_type != F_WRLCK || q.l_pid != parent_pid) _exit(3);
            memset(&q, 0, sizeof(q));
            q.l_type = F_WRLCK;
            q.l_whence = SEEK_SET;
            q.l_start = 120;
            q.l_len = 1;
            if (fcntl(cshm, F_GETLK, &q) != 0 || q.l_type != F_WRLCK || q.l_pid != parent_pid) _exit(4);
            close(cdb);
            close(cshm);
            _exit(0);
        }
        int status = 0;
        REQUIRE(waitpid(child, &status, 0) == child);
        REQUIRE(WIFEXITED(status) && WEXITSTATUS(status) == 0);

        REQUIRE(stq_close(h) == 0);
        close(lock_db_fd);
        close(lock_shm_fd);

        // (b) 50 rounds of stq_open + stq_file_stamp + stq_close must not leak fds.
        int probe0 = open("/dev/null", O_RDONLY);
        REQUIRE(probe0 >= 0);
        close(probe0);
        reg_error = 7;
        int before = closed;
        REQUIRE(stq_open(db_path, 6, 0) == -7 && closed == before + 1);
        reg_error = 0;
        // A leaked stamp reference would keep both descriptors open after this read.
        REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 1);
        int probe = open("/dev/null", O_RDONLY);
        REQUIRE(probe == probe0);
        close(probe);
        for (int r = 0; r < 50; r++) {
            int64_t rh = stq_open(db_path, 6, 0);
            REQUIRE(rh > 0);
            REQUIRE(stq_file_stamp(db_path, &w0, &w1, &w2, &w3) == 1);
            REQUIRE(stq_close(rh) == 0);
        }
        int probe1 = open("/dev/null", O_RDONLY);
        REQUIRE(probe1 >= 0);
        close(probe1);
        REQUIRE(probe1 <= probe0 + 2);

        // (c) Concurrent stq_open / stq_file_stamp / stq_close across 4 threads (for TSan).
        pthread_t threads[4];
        for (int t = 0; t < 4; t++) {
            REQUIRE(pthread_create(&threads[t], NULL, stq_stamp_tsan_worker, db_path) == 0);
        }
        for (int t = 0; t < 4; t++) {
            REQUIRE(pthread_join(threads[t], NULL) == 0);
        }
        int probe2 = open("/dev/null", O_RDONLY);
        REQUIRE(probe2 >= 0);
        close(probe2);
        REQUIRE(probe2 <= probe0 + 2);

        // (d) stq_fsync_file, stq_write_file_atomic, and O_NONBLOCK FIFO rejection in stq_read_small_file.
        {
            char fs_path[192];
            char fifo_path[192];
            char buf[64];
            const char *payload = "v=1\nmeta_crc=42\n";
            snprintf(fs_path, sizeof(fs_path), "%s/seal.tmpcheck", dir);
            snprintf(fifo_path, sizeof(fifo_path), "%s/fifo.seal", dir);
            REQUIRE(stq_fsync_file(fs_path) == 0);
            REQUIRE(stq_write_file_atomic(fs_path, (const uint8_t *)payload, (int32_t)strlen(payload)) == 1);
            REQUIRE(stq_fsync_file(fs_path) == 1);
            REQUIRE(stq_read_small_file(fs_path, (uint8_t *)buf, (int32_t)sizeof(buf)) == (int32_t)strlen(payload));
            REQUIRE(memcmp(buf, payload, strlen(payload)) == 0);
            REQUIRE(mkfifo(fifo_path, 0600) == 0);
            REQUIRE(stq_read_small_file(fifo_path, (uint8_t *)buf, (int32_t)sizeof(buf)) == -1);
            unlink(fifo_path);
            unlink(fs_path);
        }

        unlink(shm_path);
        unlink(db_path);
        rmdir(dir);
    }
#endif

    // stq_set_qpsg: enable, disable, mismatch, error, invalid handle.
    {
        int64_t qh = stq_open(":memory:", 6, 0);
        REQUIRE(qh > 0);
        REQUIRE(stq_set_qpsg(qh, 1) == 0);
        REQUIRE(stq_set_qpsg(qh, 0) == 0);
        config_mismatch = 1;
        REQUIRE(stq_set_qpsg(qh, 1) == 1);
        config_mismatch = 0;
        config_rc = 5;
        REQUIRE(stq_set_qpsg(qh, 1) == 5);
        config_rc = 0;
        REQUIRE(stq_close(qh) == 0);
        REQUIRE(stq_set_qpsg(qh, 1) == 21);
    }

    printf("station_sqlite_test: ALL PASSED\n");
    return 0;
}
