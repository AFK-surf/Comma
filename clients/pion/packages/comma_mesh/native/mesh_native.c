/* The clients' iroh (clients/packages/mesh/native, its C ABI: comma_mesh_start, _call, _abort, _stop), loaded at run
 * time from where the app carries it (dlopen / LoadLibraryW): the Pion program links nothing of Rust's, and an app or
 * a test without the library says the mesh is unavailable. The mesh answers each operation on its own threads; the
 * answers are copied here into a queue that one Pion thread takes them from (comma_mesh_next), so no Pion code runs
 * on a thread Pion did not start.
 *
 * One mesh per process at a time (closed, another may be opened: an answer of the closed one is dropped). An answer is a block of eight 64-bit words: id, json pointer, json length, error pointer,
 * error length, bytes pointer, bytes length, has bytes; the pointers point inside the same allocation, which
 * comma_mesh_answer_free releases. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
typedef HMODULE lib_t;
static CRITICAL_SECTION q_lock;
static CONDITION_VARIABLE q_cond;
static INIT_ONCE q_once = INIT_ONCE_STATIC_INIT;
static BOOL CALLBACK q_init_win(PINIT_ONCE o, PVOID p, PVOID *c) {
  (void)o; (void)p; (void)c;
  InitializeCriticalSection(&q_lock);
  InitializeConditionVariable(&q_cond);
  return TRUE;
}
static void q_init(void) { InitOnceExecuteOnce(&q_once, q_init_win, NULL, NULL); }
static void q_enter(void) { EnterCriticalSection(&q_lock); }
static void q_leave(void) { LeaveCriticalSection(&q_lock); }
static void q_signal(void) { WakeAllConditionVariable(&q_cond); }
static void q_wait(int ms) { SleepConditionVariableCS(&q_cond, &q_lock, ms < 0 ? INFINITE : (DWORD)ms); }
static lib_t lib_open(const char *path) {
  int n = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc(sizeof(wchar_t) * (size_t)n);
  if (!w) return NULL;
  MultiByteToWideChar(CP_UTF8, 0, path, -1, w, n);
  HMODULE h = LoadLibraryExW(w, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
  free(w);
  return h;
}
static void *lib_sym(lib_t h, const char *name) { return (void *)GetProcAddress(h, name); }
#else
#include <dlfcn.h>
#include <pthread.h>
#include <time.h>
typedef void *lib_t;
static pthread_mutex_t q_lock_m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t q_cond_c = PTHREAD_COND_INITIALIZER;
static void q_init(void) {}
static void q_enter(void) { pthread_mutex_lock(&q_lock_m); }
static void q_leave(void) { pthread_mutex_unlock(&q_lock_m); }
static void q_signal(void) { pthread_cond_broadcast(&q_cond_c); }
static void q_wait(int ms) {
  if (ms < 0) {
    pthread_cond_wait(&q_cond_c, &q_lock_m);
    return;
  }
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  ts.tv_sec += ms / 1000;
  ts.tv_nsec += (long)(ms % 1000) * 1000000L;
  if (ts.tv_nsec >= 1000000000L) {
    ts.tv_sec += 1;
    ts.tv_nsec -= 1000000000L;
  }
  pthread_cond_timedwait(&q_cond_c, &q_lock_m, &ts);
}
static lib_t lib_open(const char *path) { return dlopen(path, RTLD_NOW | RTLD_LOCAL); }
static void *lib_sym(lib_t h, const char *name) { return dlsym(h, name); }
#endif

typedef void (*complete_fn)(void *, uint64_t, const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t, uint8_t);
typedef void *(*start_fn)(complete_fn, void *);
typedef void (*call_fn)(const void *, uint64_t, const char *, const uint8_t *, size_t, const uint8_t *, size_t, uint8_t);
typedef void (*abort_fn)(const void *, uint64_t);
typedef void (*stop_fn)(void *);

typedef struct answer {
  int64_t words[8];
  struct answer *next;
} answer;

static lib_t lib;
static start_fn f_start;
static call_fn f_call;
static abort_fn f_abort;
static stop_fn f_stop;
/* All below under the queue's lock. `mesh` is the running instance and `gen` its generation, the context its answers
 * come back with: an answer of an instance stopped (the mesh's threads may still be finishing one when
 * comma_mesh_stop returns) is dropped. `inflight` counts the calls into the library under way: closing waits for them
 * before it stops the instance, so none uses it after. */
static void *mesh;
static uint64_t gen;
static int inflight;
static int closing;
static answer *head, *tail;

/* 1 when the library at `path` has the mesh's four functions (loaded once: a later call says whether it is). */
int comma_mesh_load(const char *path) {
  q_init();
  q_enter();
  int done = lib != NULL;
  q_leave();
  if (done) return 1;
  lib_t h = lib_open(path);
  if (!h) return 0;
  start_fn s = (start_fn)lib_sym(h, "comma_mesh_start");
  call_fn c = (call_fn)lib_sym(h, "comma_mesh_call");
  abort_fn a = (abort_fn)lib_sym(h, "comma_mesh_abort");
  stop_fn t = (stop_fn)lib_sym(h, "comma_mesh_stop");
  if (!s || !c || !a || !t) {
#ifdef _WIN32
    FreeLibrary(h);
#else
    dlclose(h);
#endif
    return 0;
  }
  q_enter();
  if (lib) {
    /* (another thread loaded it meanwhile) */
    q_leave();
#ifdef _WIN32
    FreeLibrary(h);
#else
    dlclose(h);
#endif
    return 1;
  }
  lib = h;
  f_start = s;
  f_call = c;
  f_abort = a;
  f_stop = t;
  q_leave();
  return 1;
}

static void complete(void *ctx, uint64_t id, const uint8_t *json, size_t jl, const uint8_t *err, size_t el, const uint8_t *bytes, size_t bl, uint8_t has) {
  answer *a = (answer *)malloc(sizeof(answer) + jl + el + bl + 3);
  if (!a) return;
  char *p = (char *)(a + 1);
  a->words[0] = (int64_t)id;
  a->words[1] = (int64_t)(intptr_t)p;
  a->words[2] = (int64_t)jl;
  if (jl) memcpy(p, json, jl);
  p[jl] = 0;
  p += jl + 1;
  a->words[3] = (int64_t)(intptr_t)p;
  a->words[4] = (int64_t)el;
  if (el) memcpy(p, err, el);
  p[el] = 0;
  p += el + 1;
  a->words[5] = (int64_t)(intptr_t)p;
  a->words[6] = (int64_t)bl;
  if (bl) memcpy(p, bytes, bl);
  p[bl] = 0;
  a->words[7] = has ? 1 : 0;
  a->next = NULL;
  q_enter();
  if (!mesh || closing || (uint64_t)(uintptr_t)ctx != gen) {
    q_leave();
    free(a);
    return;
  }
  if (tail) tail->next = a; else head = a;
  tail = a;
  q_signal();
  q_leave();
}

/* Starts the mesh once the library is loaded: 1 when it runs. */
int comma_mesh_open(void) {
  q_enter();
  /* (one closing is not running: it waits for its calls under way, then stops) */
  int ok = mesh != NULL && !closing;
  if (!ok && !mesh && lib && !closing) {
    gen += 1;
    mesh = f_start(complete, (void *)(uintptr_t)gen);
    ok = mesh != NULL;
  }
  q_leave();
  return ok;
}

/* The running instance, counted as in use until `release`: NULL when there is none or it is closing. */
static void *enter(void) {
  q_enter();
  void *m = closing ? NULL : mesh;
  if (m) inflight += 1;
  q_leave();
  return m;
}

static void release(void) {
  q_enter();
  inflight -= 1;
  if (closing && inflight == 0) q_signal();
  q_leave();
}

/* Starts operation `id`: `op` NUL-terminated, `json` its arguments, `bytes` read only when `has_bytes`. Without a
 * running mesh it is never answered. */
void comma_mesh_send(int64_t id, const char *op, const uint8_t *json, int64_t json_len, const uint8_t *bytes, int64_t bytes_len, int has_bytes) {
  static const uint8_t none = 0;
  void *m = enter();
  if (!m) return;
  f_call(m, (uint64_t)id, op, json_len > 0 ? json : &none, (size_t)(json_len > 0 ? json_len : 0),
         has_bytes && bytes_len > 0 ? bytes : &none, (size_t)(bytes_len > 0 ? bytes_len : 0), has_bytes ? 1 : 0);
  release();
}

/* Gives operation `id` up: it is never answered. */
void comma_mesh_cancel(int64_t id) {
  void *m = enter();
  if (!m) return;
  f_abort(m, (uint64_t)id);
  release();
}

/* The next answer, waiting up to `timeout_ms` (-1: until one comes or the mesh is closed): NULL when none came. */
void *comma_mesh_next(int timeout_ms) {
  q_enter();
  if (!head && mesh && !closing && timeout_ms != 0) q_wait(timeout_ms);
  answer *a = head;
  if (a) {
    head = a->next;
    if (!head) tail = NULL;
  }
  q_leave();
  return a;
}

void comma_mesh_answer_free(void *a) { free(a); }

/* Stops the mesh: once the calls into it under way returned, what is under way is dropped, a waiting comma_mesh_next
 * returns, and the answers not taken go. comma_mesh_open starts another. */
void comma_mesh_close(void) {
  q_enter();
  if (!mesh || closing) {
    q_leave();
    return;
  }
  closing = 1;
  q_signal();
  while (inflight > 0) q_wait(-1);
  void *m = mesh;
  mesh = NULL;
  answer *list = head;
  head = tail = NULL;
  q_leave();
  f_stop(m);
  while (list) {
    answer *n = list->next;
    free(list);
    list = n;
  }
  q_enter();
  closing = 0;
  q_leave();
}
