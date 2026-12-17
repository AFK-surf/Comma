/* Linux: PulseAudio's async API (`libpulse.so.0`, which PipeWire's pulse server answers too), loaded at run time so
 * the program starts and runs without it:
 * - Microphone input, hot-switch, and system audio loopback all share one non-blocking `pa_mainloop` + `pa_context` +
 *   `pa_stream` lifecycle bounded by a 500 ms `CLOCK_MONOTONIC` hard deadline, cancellable within <= 20 ms via
 *   `comma_audio_abort_open()`, and read in 20 ms cancellable poll slices so `Stop` / logout never blocks.
 * - OS meeting presence: queries active non-corked `pa_source_output_info` streams via `libpulse.so.0` (excluding
 *   `.monitor` loopback sources, and treating `eol < 0` or timeout as probe error).
 * - Speaker playback (`comma_audio_out_*`): PulseAudio's simple playback API (`libpulse-simple.so.0`), loaded on demand.
 * Slot allocation and close lifetime are protected by module-level mutexes + reference counts + single-owner
 * `pthread_join` teardown so concurrent meeting recording (`audio_host.pion`) and voice calls (`voice_call_host.pion`)
 * never collide on a handle slot or race close against in-flight read/write. */
#include "audio_common.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>

/* (PulseAudio's own ABI-stable declarations: pulse/simple.h, pulse/sample.h, pulse/def.h, pulse/introspect.h) */
typedef struct {
  int format;
  uint32_t rate;
  uint8_t channels;
} comma_pa_sample_spec;

typedef struct {
  uint32_t maxlength;
  uint32_t tlength;
  uint32_t prebuf;
  uint32_t minreq;
  uint32_t fragsize;
} comma_pa_buffer_attr;

typedef struct {
  uint8_t channels;
  int map[32];
} comma_pa_channel_map;

typedef struct {
  uint8_t channels;
  uint32_t values[32];
} comma_pa_cvolume;

typedef struct {
  const char *user_name;
  const char *host_name;
  const char *server_version;
  const char *server_name;
  comma_pa_sample_spec sample_spec;
  const char *default_sink_name;
  const char *default_source_name;
  uint32_t cookie;
  comma_pa_channel_map channel_map;
} comma_pa_server_info;

typedef struct {
  uint32_t index;
  const char *name;
  uint32_t owner_module;
  uint32_t client;
  uint32_t source;
  comma_pa_sample_spec sample_spec;
  comma_pa_channel_map channel_map;
  uint64_t buffer_usec;
  uint64_t source_usec;
  const char *resample_method;
  const char *driver;
  void *proplist;
  int corked;
  comma_pa_cvolume volume;
  int mute;
  int has_volume;
  int volume_writable;
  void *format;
} comma_pa_source_output_info;

typedef struct {
  const char *name;
  uint32_t index;
  const char *description;
  comma_pa_sample_spec sample_spec;
  comma_pa_channel_map channel_map;
  uint32_t owner_module;
  comma_pa_cvolume volume;
  int mute;
  uint32_t monitor_of_sink;
  const char *monitor_of_sink_name;
} comma_pa_source_info;

#define COMMA_PA_SAMPLE_S16LE 3
#define COMMA_PA_STREAM_PLAYBACK 1
#define COMMA_PA_STREAM_RECORD 2
#define COMMA_PA_ERR_ACCESS 1
#define COMMA_PA_CONTEXT_READY 4
#define COMMA_PA_CONTEXT_FAILED 5
#define COMMA_PA_CONTEXT_TERMINATED 6
#define COMMA_PA_CONTEXT_NOAUTOSPAWN 1
#define COMMA_PA_OPERATION_RUNNING 0
#define COMMA_PA_STREAM_READY 2
#define COMMA_PA_STREAM_FAILED 3
#define COMMA_PA_STREAM_TERMINATED 4
#define COMMA_PA_STREAM_ADJUST_LATENCY 0x2000
#define COMMA_PA_INVALID_INDEX 0xFFFFFFFFu
#define COMMA_PA_PROBE_DEADLINE_MS 500LL

typedef int (*pa_context_errno_fn)(void *);
typedef void *(*pa_mainloop_new_fn)(void);
typedef void (*pa_mainloop_free_fn)(void *);
typedef void *(*pa_mainloop_get_api_fn)(void *);
typedef int (*pa_mainloop_prepare_fn)(void *, int);
typedef int (*pa_mainloop_poll_fn)(void *);
typedef int (*pa_mainloop_dispatch_fn)(void *);
typedef void *(*pa_context_new_fn)(void *, const char *);
typedef void (*pa_context_unref_fn)(void *);
typedef int (*pa_context_connect_fn)(void *, const char *, int, const void *);
typedef void (*pa_context_disconnect_fn)(void *);
typedef int (*pa_context_get_state_fn)(void *);
typedef void (*pa_server_info_cb_t)(void *, const comma_pa_server_info *, void *);
typedef void (*pa_source_info_cb_t)(void *, const comma_pa_source_info *, int, void *);
typedef void (*pa_source_output_cb_t)(void *, const comma_pa_source_output_info *, int, void *);
typedef void *(*pa_context_get_server_info_fn)(void *, pa_server_info_cb_t, void *);
typedef void *(*pa_context_get_source_info_list_fn)(void *, pa_source_info_cb_t, void *);
typedef void *(*pa_context_get_source_output_info_list_fn)(void *, pa_source_output_cb_t, void *);
typedef int (*pa_operation_get_state_fn)(void *);
typedef void (*pa_operation_cancel_fn)(void *);
typedef void (*pa_operation_unref_fn)(void *);
typedef const char *(*pa_proplist_gets_fn)(const void *, const char *);
typedef void *(*pa_stream_new_fn)(void *, const char *, const comma_pa_sample_spec *, const void *);
typedef int (*pa_stream_connect_record_fn)(void *, const char *, const comma_pa_buffer_attr *, int);
typedef int (*pa_stream_get_state_fn)(void *);
typedef int (*pa_stream_peek_fn)(void *, const void **, size_t *);
typedef int (*pa_stream_drop_fn)(void *);
typedef int (*pa_stream_disconnect_fn)(void *);
typedef void (*pa_stream_unref_fn)(void *);

typedef void *(*pa_simple_new_fn)(const char *, const char *, int, const char *, const char *, const comma_pa_sample_spec *, const void *, const comma_pa_buffer_attr *, int *);
typedef int (*pa_simple_write_fn)(void *, const void *, size_t, int *);
typedef int (*pa_simple_flush_fn)(void *, int *);
typedef uint64_t (*pa_simple_get_latency_fn)(void *, int *);
typedef void (*pa_simple_free_fn)(void *);

static void *pa_core_lib;
static pa_mainloop_new_fn pa_ml_new;
static pa_mainloop_free_fn pa_ml_free;
static pa_mainloop_get_api_fn pa_ml_api;
static pa_mainloop_prepare_fn pa_ml_prepare;
static pa_mainloop_poll_fn pa_ml_poll;
static pa_mainloop_dispatch_fn pa_ml_dispatch;
static pa_context_new_fn pa_ctx_new;
static pa_context_unref_fn pa_ctx_unref;
static pa_context_connect_fn pa_ctx_connect;
static pa_context_disconnect_fn pa_ctx_disconnect;
static pa_context_get_state_fn pa_ctx_state;
static pa_context_errno_fn pa_ctx_errno;
static pa_context_get_server_info_fn pa_ctx_server_info;
static pa_context_get_source_info_list_fn pa_ctx_sources;
static pa_context_get_source_output_info_list_fn pa_ctx_source_outputs;
static pa_operation_get_state_fn pa_op_state;
static pa_operation_cancel_fn pa_op_cancel;
static pa_operation_unref_fn pa_op_unref;
static pa_proplist_gets_fn pa_pl_gets;
static pa_stream_new_fn pa_st_new;
static pa_stream_connect_record_fn pa_st_connect_record;
static pa_stream_get_state_fn pa_st_state;
static pa_stream_peek_fn pa_st_peek;
static pa_stream_drop_fn pa_st_drop;
static pa_stream_disconnect_fn pa_st_disconnect;
static pa_stream_unref_fn pa_st_unref;

static void *pa_lib;
static pa_simple_new_fn pa_new;
static pa_simple_write_fn pa_write;
static pa_simple_flush_fn pa_flush;
static pa_simple_get_latency_fn pa_get_latency;
static pa_simple_free_fn pa_free;
static pthread_mutex_t load_mu = PTHREAD_MUTEX_INITIALIZER;
/* Scoped open-cancel generations: 0 = meeting/dictation (`comma_audio_open*`), 1 = voice call (`comma_audio_open_voice`).
 * Stopping a meeting recording NEVER aborts a concurrent Router voice call's microphone open, and vice versa. */
#define COMMA_AUDIO_OPEN_SCOPE_MEETING 0
#define COMMA_AUDIO_OPEN_SCOPE_VOICE 1
static int open_cancel_gen[2] = {0, 0};

void comma_audio_abort_open(void) {
  __atomic_add_fetch(&open_cancel_gen[COMMA_AUDIO_OPEN_SCOPE_MEETING], 1, __ATOMIC_SEQ_CST);
}

void comma_audio_abort_voice_open(void) {
  __atomic_add_fetch(&open_cancel_gen[COMMA_AUDIO_OPEN_SCOPE_VOICE], 1, __ATOMIC_SEQ_CST);
}

#define COMMA_AUDIO_MAX 16
#define SLOT_FREE 0
#define SLOT_OPENING 1
#define SLOT_READY 2
#define SLOT_CLOSING 3

typedef struct {
  void *ml;     /* pa_mainloop handle */
  void *ctx;    /* pa_context handle */
  void *stream; /* pa_stream handle */
  int rate;
  int channels;
  short *ring;
  size_t cap, head, count;
  int ending;
  int failed;
  int has_thread;
  pthread_t thread;
  pthread_mutex_t mu;
  pthread_cond_t cv;
} comma_stream;

typedef struct {
  int state;
  int refs;
  comma_stream *st;
} comma_in_slot;

static pthread_mutex_t in_table_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t in_table_cv = PTHREAD_COND_INITIALIZER;
static comma_in_slot in_slots[COMMA_AUDIO_MAX + 1];

static int load_core(void) {
  pthread_mutex_lock(&load_mu);
  int ok = pa_core_lib != NULL;
  if (!ok && !getenv("COMMA_AUDIO_NONE")) {
    pa_core_lib = dlopen("libpulse.so.0", RTLD_NOW | RTLD_LOCAL);
    if (pa_core_lib) {
      pa_ml_new = (pa_mainloop_new_fn)dlsym(pa_core_lib, "pa_mainloop_new");
      pa_ml_free = (pa_mainloop_free_fn)dlsym(pa_core_lib, "pa_mainloop_free");
      pa_ml_api = (pa_mainloop_get_api_fn)dlsym(pa_core_lib, "pa_mainloop_get_api");
      pa_ml_prepare = (pa_mainloop_prepare_fn)dlsym(pa_core_lib, "pa_mainloop_prepare");
      pa_ml_poll = (pa_mainloop_poll_fn)dlsym(pa_core_lib, "pa_mainloop_poll");
      pa_ml_dispatch = (pa_mainloop_dispatch_fn)dlsym(pa_core_lib, "pa_mainloop_dispatch");
      pa_ctx_new = (pa_context_new_fn)dlsym(pa_core_lib, "pa_context_new");
      pa_ctx_unref = (pa_context_unref_fn)dlsym(pa_core_lib, "pa_context_unref");
      pa_ctx_connect = (pa_context_connect_fn)dlsym(pa_core_lib, "pa_context_connect");
      pa_ctx_disconnect = (pa_context_disconnect_fn)dlsym(pa_core_lib, "pa_context_disconnect");
      pa_ctx_state = (pa_context_get_state_fn)dlsym(pa_core_lib, "pa_context_get_state");
      pa_ctx_errno = (pa_context_errno_fn)dlsym(pa_core_lib, "pa_context_errno");
      pa_ctx_server_info = (pa_context_get_server_info_fn)dlsym(pa_core_lib, "pa_context_get_server_info");
      pa_ctx_sources = (pa_context_get_source_info_list_fn)dlsym(pa_core_lib, "pa_context_get_source_info_list");
      pa_ctx_source_outputs = (pa_context_get_source_output_info_list_fn)dlsym(pa_core_lib, "pa_context_get_source_output_info_list");
      pa_op_state = (pa_operation_get_state_fn)dlsym(pa_core_lib, "pa_operation_get_state");
      pa_op_cancel = (pa_operation_cancel_fn)dlsym(pa_core_lib, "pa_operation_cancel");
      pa_op_unref = (pa_operation_unref_fn)dlsym(pa_core_lib, "pa_operation_unref");
      pa_pl_gets = (pa_proplist_gets_fn)dlsym(pa_core_lib, "pa_proplist_gets");
      pa_st_new = (pa_stream_new_fn)dlsym(pa_core_lib, "pa_stream_new");
      pa_st_connect_record = (pa_stream_connect_record_fn)dlsym(pa_core_lib, "pa_stream_connect_record");
      pa_st_state = (pa_stream_get_state_fn)dlsym(pa_core_lib, "pa_stream_get_state");
      pa_st_peek = (pa_stream_peek_fn)dlsym(pa_core_lib, "pa_stream_peek");
      pa_st_drop = (pa_stream_drop_fn)dlsym(pa_core_lib, "pa_stream_drop");
      pa_st_disconnect = (pa_stream_disconnect_fn)dlsym(pa_core_lib, "pa_stream_disconnect");
      pa_st_unref = (pa_stream_unref_fn)dlsym(pa_core_lib, "pa_stream_unref");
      if (pa_ml_new && pa_ml_free && pa_ml_api && pa_ml_prepare && pa_ml_poll && pa_ml_dispatch &&
          pa_ctx_new && pa_ctx_unref && pa_ctx_connect && pa_ctx_disconnect && pa_ctx_state &&
          pa_ctx_server_info && pa_ctx_sources && pa_ctx_source_outputs &&
          pa_op_state && pa_op_cancel && pa_op_unref && pa_pl_gets &&
          pa_st_new && pa_st_connect_record && pa_st_state && pa_st_peek && pa_st_drop &&
          pa_st_disconnect && pa_st_unref) {
        ok = 1;
      } else {
        dlclose(pa_core_lib);
        pa_core_lib = NULL;
      }
    }
  }
  pthread_mutex_unlock(&load_mu);
  return ok;
}

static int load_simple(void) {
  pthread_mutex_lock(&load_mu);
  int ok = pa_lib != NULL;
  if (!ok && !getenv("COMMA_AUDIO_NONE")) {
    pa_lib = dlopen("libpulse-simple.so.0", RTLD_NOW | RTLD_LOCAL);
    if (pa_lib) {
      pa_new = (pa_simple_new_fn)dlsym(pa_lib, "pa_simple_new");
      pa_write = (pa_simple_write_fn)dlsym(pa_lib, "pa_simple_write");
      pa_flush = (pa_simple_flush_fn)dlsym(pa_lib, "pa_simple_flush");
      pa_get_latency = (pa_simple_get_latency_fn)dlsym(pa_lib, "pa_simple_get_latency");
      pa_free = (pa_simple_free_fn)dlsym(pa_lib, "pa_simple_free");
      if (pa_new && pa_write && pa_free) {
        ok = 1;
      } else {
        dlclose(pa_lib);
        pa_lib = NULL;
      }
    }
  }
  pthread_mutex_unlock(&load_mu);
  return ok;
}

static void release(comma_stream *st) {
  if (st->stream) {
    pa_st_disconnect(st->stream);
    pa_st_unref(st->stream);
  }
  if (st->ctx) {
    pa_ctx_disconnect(st->ctx);
    pa_ctx_unref(st->ctx);
  }
  if (st->ml) {
    pa_ml_free(st->ml);
  }
  pthread_mutex_destroy(&st->mu);
  pthread_cond_destroy(&st->cv);
  free(st->ring);
  free(st);
}

static int64_t mono_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static int open_is_cancelled(int scope, int cancel_gen) {
  if (scope < 0 || scope > COMMA_AUDIO_OPEN_SCOPE_VOICE || cancel_gen < 0) return 0;
  return __atomic_load_n(&open_cancel_gen[scope], __ATOMIC_SEQ_CST) != cancel_gen;
}

/* One wall-clock-bounded, cancellable PulseAudio mainloop step using prepare(timeout_us)+poll+dispatch.
 * Uses <= 20 ms slices so `comma_audio_abort_open()` / `comma_audio_abort_voice_open()` aborts slow opens
 * promptly within its own scope without waiting the full 500 ms.
 * Returns 1 if still before deadline_ms and not cancelled, 0 on timeout/cancel, -1 on mainloop error. */
static int pa_step_until(void *ml, int64_t deadline_ms, int scope, int cancel_gen) {
  if (open_is_cancelled(scope, cancel_gen)) return 0;
  int64_t now = mono_ms();
  if (now >= deadline_ms) return 0;
  int64_t rem_ms = deadline_ms - now;
  if (rem_ms > 20LL) rem_ms = 20LL;
  if (pa_ml_prepare(ml, (int)(rem_ms * 1000LL)) < 0) return -1;
  if (pa_ml_poll(ml) < 0) return -1;
  if (pa_ml_dispatch(ml) < 0) return -1;
  if (open_is_cancelled(scope, cancel_gen)) return 0;
  return mono_ms() < deadline_ms ? 1 : 0;
}

static int pa_wait_ready(void *ml, void *ctx, int64_t deadline_ms, int scope, int cancel_gen) {
  while (1) {
    if (open_is_cancelled(scope, cancel_gen)) return 0;
    int st = pa_ctx_state(ctx);
    if (st == COMMA_PA_CONTEXT_READY) return 1;
    if (st == COMMA_PA_CONTEXT_FAILED || st == COMMA_PA_CONTEXT_TERMINATED) return 0;
    if (pa_step_until(ml, deadline_ms, scope, cancel_gen) <= 0) return 0;
  }
}

static int pa_wait_op(void *ml, void *ctx, void *op, const int *done_flag, int64_t deadline_ms, int scope, int cancel_gen) {
  while (!(*done_flag) && pa_op_state(op) == COMMA_PA_OPERATION_RUNNING) {
    if (open_is_cancelled(scope, cancel_gen)) {
      pa_op_cancel(op);
      return 0;
    }
    int st = pa_ctx_state(ctx);
    if (st == COMMA_PA_CONTEXT_FAILED || st == COMMA_PA_CONTEXT_TERMINATED) {
      pa_op_cancel(op);
      return 0;
    }
    if (pa_step_until(ml, deadline_ms, scope, cancel_gen) <= 0) {
      pa_op_cancel(op);
      return 0;
    }
  }
  return *done_flag ? 1 : 0;
}

static void sanitize_tsv_field(const char *src, char *dst, size_t dst_cap) {
  if (!dst || dst_cap == 0) return;
  if (!src) { dst[0] = 0; return; }
  size_t out = 0;
  for (size_t i = 0; src[i] && out + 1 < dst_cap; i++) {
    unsigned char ch = (unsigned char)src[i];
    dst[out++] = (ch < 0x20 || ch == '\t' || ch == '\r' || ch == '\n') ? ' ' : (char)ch;
  }
  dst[out] = 0;
}

static int str_ends_with(const char *s, const char *suffix) {
  if (!s || !suffix) return 0;
  size_t sl = strlen(s);
  size_t sufl = strlen(suffix);
  return sl >= sufl && memcmp(s + sl - sufl, suffix, sufl) == 0;
}

typedef struct {
  char monitor[512];
  int done;
} sink_query_ctx;

static void on_server_info(void *ctx, const comma_pa_server_info *info, void *ud) {
  (void)ctx;
  sink_query_ctx *q = (sink_query_ctx *)ud;
  if (info && info->default_sink_name && info->default_sink_name[0]) {
    snprintf(q->monitor, sizeof(q->monitor), "%s.monitor", info->default_sink_name);
  }
  q->done = 1;
}

static void *async_reader(void *arg) {
  comma_stream *st = (comma_stream *)arg;
  for (;;) {
    pthread_mutex_lock(&st->mu);
    int ending = st->ending;
    pthread_mutex_unlock(&st->mu);
    if (ending) break;

    int cst = pa_ctx_state(st->ctx);
    int sst = pa_st_state(st->stream);
    if (cst == COMMA_PA_CONTEXT_FAILED || cst == COMMA_PA_CONTEXT_TERMINATED ||
        sst == COMMA_PA_STREAM_FAILED || sst == COMMA_PA_STREAM_TERMINATED) {
      pthread_mutex_lock(&st->mu);
      st->failed = 1;
      pthread_cond_signal(&st->cv);
      pthread_mutex_unlock(&st->mu);
      break;
    }
    /* 20 ms bounded poll slice: never blocks indefinitely, so Stop / logout exits promptly. */
    if (pa_ml_prepare(st->ml, 20000) < 0 || pa_ml_poll(st->ml) < 0 || pa_ml_dispatch(st->ml) < 0) {
      pthread_mutex_lock(&st->mu);
      st->failed = 1;
      pthread_cond_signal(&st->cv);
      pthread_mutex_unlock(&st->mu);
      break;
    }

    for (;;) {
      const void *data = NULL;
      size_t nbytes = 0;
      if (pa_st_peek(st->stream, &data, &nbytes) < 0) {
        pthread_mutex_lock(&st->mu);
        st->failed = 1;
        pthread_cond_signal(&st->cv);
        pthread_mutex_unlock(&st->mu);
        goto done;
      }
      if (nbytes == 0) break;
      size_t nsamples = nbytes / sizeof(short);
      if (nsamples > 0) {
        pthread_mutex_lock(&st->mu);
        if (data) {
          const short *samples = (const short *)data;
          for (size_t i = 0; i < nsamples; i++) {
            if (st->count == st->cap) {
              st->head = (st->head + 1) % st->cap;
              st->count--;
            }
            st->ring[(st->head + st->count) % st->cap] = samples[i];
            st->count++;
          }
        } else {
          /* Hole in PulseAudio stream: preserve timeline alignment with silence. */
          for (size_t i = 0; i < nsamples; i++) {
            if (st->count == st->cap) {
              st->head = (st->head + 1) % st->cap;
              st->count--;
            }
            st->ring[(st->head + st->count) % st->cap] = 0;
            st->count++;
          }
        }
        pthread_cond_signal(&st->cv);
        pthread_mutex_unlock(&st->mu);
      }
      if (pa_st_drop(st->stream) < 0) break;
    }
  }
done:
  /* Single-owner teardown: `comma_audio_close` joins this thread and calls `release(st)`. */
  return NULL;
}

static comma_stream *in_acquire(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return NULL;
  pthread_mutex_lock(&in_table_mu);
  comma_stream *st = NULL;
  if (in_slots[h].state == SLOT_READY && in_slots[h].st) {
    in_slots[h].refs++;
    st = in_slots[h].st;
  }
  pthread_mutex_unlock(&in_table_mu);
  return st;
}

static void in_release(int h) {
  pthread_mutex_lock(&in_table_mu);
  if (in_slots[h].refs > 0) in_slots[h].refs--;
  if (in_slots[h].refs == 0 && in_slots[h].state == SLOT_CLOSING) {
    pthread_cond_broadcast(&in_table_cv);
  }
  pthread_mutex_unlock(&in_table_mu);
}

static int pa_wait_stream_ready(void *ml, void *ctx, void *stream, int64_t deadline_ms, int scope, int cancel_gen) {
  while (1) {
    if (open_is_cancelled(scope, cancel_gen)) return 0;
    int cst = pa_ctx_state(ctx);
    if (cst == COMMA_PA_CONTEXT_FAILED || cst == COMMA_PA_CONTEXT_TERMINATED) return 0;
    int sst = pa_st_state(stream);
    if (sst == COMMA_PA_STREAM_READY) return 1;
    if (sst == COMMA_PA_STREAM_FAILED || sst == COMMA_PA_STREAM_TERMINATED) return 0;
    if (pa_step_until(ml, deadline_ms, scope, cancel_gen) <= 0) return 0;
  }
}

static int pa_fail_code(void *ctx) {
  if (ctx && pa_ctx_errno && pa_ctx_errno(ctx) == COMMA_PA_ERR_ACCESS) {
    return COMMA_AUDIO_DENIED;
  }
  return COMMA_AUDIO_UNAVAILABLE;
}

/* Unified non-blocking, deadline-bounded (500 ms), scope-isolated cancellable async PulseAudio stream opener shared by
 * meeting microphone, voice call microphone, microphone hot-switch, and system audio loopback. */
static int open_pulse_async(const char *dev, int resolve_default_monitor, int scope, const char *client_name, const char *stream_name, int rate, int channels) {
  if (!load_core()) return COMMA_AUDIO_UNAVAILABLE;
  int cancel_gen = (scope >= 0 && scope <= COMMA_AUDIO_OPEN_SCOPE_VOICE)
                       ? __atomic_load_n(&open_cancel_gen[scope], __ATOMIC_SEQ_CST)
                       : -1;
  int64_t deadline = mono_ms() + COMMA_PA_PROBE_DEADLINE_MS;

  void *ml = pa_ml_new();
  if (!ml) return COMMA_AUDIO_UNAVAILABLE;
  void *ctx = pa_ctx_new(pa_ml_api(ml), client_name);
  if (!ctx) {
    pa_ml_free(ml);
    return COMMA_AUDIO_UNAVAILABLE;
  }
  if (pa_ctx_connect(ctx, NULL, COMMA_PA_CONTEXT_NOAUTOSPAWN, NULL) != 0 || !pa_wait_ready(ml, ctx, deadline, scope, cancel_gen)) {
    int rc = pa_fail_code(ctx);
    pa_ctx_disconnect(ctx);
    pa_ctx_unref(ctx);
    pa_ml_free(ml);
    return rc;
  }

  sink_query_ctx q;
  memset(&q, 0, sizeof(q));
  const char *target_dev = dev;
  if (resolve_default_monitor) {
    void *op = pa_ctx_server_info(ctx, on_server_info, &q);
    int info_ok = 0;
    if (op) {
      info_ok = pa_wait_op(ml, ctx, op, &q.done, deadline, scope, cancel_gen);
      pa_op_unref(op);
    }
    if (!info_ok || mono_ms() >= deadline || open_is_cancelled(scope, cancel_gen)) {
      int rc = pa_fail_code(ctx);
      pa_ctx_disconnect(ctx);
      pa_ctx_unref(ctx);
      pa_ml_free(ml);
      return rc;
    }
    target_dev = q.monitor[0] ? q.monitor : "@DEFAULT_MONITOR@";
  }

  comma_pa_sample_spec spec;
  spec.format = COMMA_PA_SAMPLE_S16LE;
  spec.rate = (uint32_t)(rate > 0 ? rate : 48000);
  spec.channels = (uint8_t)(channels > 0 && channels <= 2 ? channels : (resolve_default_monitor ? 2 : 1));
  comma_pa_buffer_attr attr;
  attr.maxlength = (uint32_t)-1;
  attr.tlength = (uint32_t)-1;
  attr.prebuf = (uint32_t)-1;
  attr.minreq = (uint32_t)-1;
  attr.fragsize = (spec.rate / 50) * spec.channels * (uint32_t)sizeof(short); /* 20 ms */

  void *stream = pa_st_new(ctx, stream_name, &spec, NULL);
  if (!stream) {
    int rc = pa_fail_code(ctx);
    pa_ctx_disconnect(ctx);
    pa_ctx_unref(ctx);
    pa_ml_free(ml);
    return rc;
  }
  if (pa_st_connect_record(stream, target_dev, &attr, COMMA_PA_STREAM_ADJUST_LATENCY) != 0 ||
      !pa_wait_stream_ready(ml, ctx, stream, deadline, scope, cancel_gen)) {
    int rc = pa_fail_code(ctx);
    pa_st_disconnect(stream);
    pa_st_unref(stream);
    pa_ctx_disconnect(ctx);
    pa_ctx_unref(ctx);
    pa_ml_free(ml);
    return rc;
  }

  int h = 0;
  pthread_mutex_lock(&in_table_mu);
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (in_slots[i].state == SLOT_FREE) {
      in_slots[i].state = SLOT_OPENING;
      in_slots[i].refs = 0;
      in_slots[i].st = NULL;
      h = i;
      break;
    }
  }
  pthread_mutex_unlock(&in_table_mu);
  if (!h) {
    pa_st_disconnect(stream);
    pa_st_unref(stream);
    pa_ctx_disconnect(ctx);
    pa_ctx_unref(ctx);
    pa_ml_free(ml);
    return COMMA_AUDIO_FAILED;
  }

  comma_stream *st = (comma_stream *)calloc(1, sizeof(comma_stream));
  if (!st) {
    pa_st_disconnect(stream);
    pa_st_unref(stream);
    pa_ctx_disconnect(ctx);
    pa_ctx_unref(ctx);
    pa_ml_free(ml);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_FAILED;
  }
  st->ml = ml;
  st->ctx = ctx;
  st->stream = stream;
  st->rate = (int)spec.rate;
  st->channels = spec.channels;
  st->cap = (size_t)st->rate * (size_t)st->channels * COMMA_AUDIO_RING_SECONDS;
  st->ring = (short *)malloc(st->cap * sizeof(short));
  pthread_mutex_init(&st->mu, NULL);
  pthread_cond_init(&st->cv, NULL);
  if (!st->ring || pthread_create(&st->thread, NULL, async_reader, st) != 0) {
    release(st);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_FAILED;
  }
  st->has_thread = 1;
  pthread_mutex_lock(&in_table_mu);
  in_slots[h].st = st;
  in_slots[h].state = SLOT_READY;
  pthread_mutex_unlock(&in_table_mu);
  return h;
}

int comma_audio_open(const char *device, int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
  const char *dev = (device && device[0] && strcmp(device, "default") != 0) ? device : NULL;
  return open_pulse_async(dev, 0, COMMA_AUDIO_OPEN_SCOPE_MEETING, "CommaMicAudio", "Comma recording", rate, channels);
}

int comma_audio_open_voice(const char *device, int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
  const char *dev = (device && device[0] && strcmp(device, "default") != 0) ? device : NULL;
  return open_pulse_async(dev, 0, COMMA_AUDIO_OPEN_SCOPE_VOICE, "CommaVoiceMic", "Comma voice call mic", rate, channels);
}

/* No system grant to read here: the capture's silence is left to guess it (audio_common.h). */
int comma_audio_system_access(void) { return COMMA_SYSTEM_ACCESS_UNKNOWN; }

int comma_audio_open_system(int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE") || getenv("COMMA_SYSTEM_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
  return open_pulse_async(NULL, 1, COMMA_AUDIO_OPEN_SCOPE_MEETING, "CommaSystemAudio", "Comma system audio", rate, channels);
}

int comma_audio_read(int h, short *out, int max_frames, int timeout_ms) {
  if (max_frames <= 0 || !out) return COMMA_AUDIO_FAILED;
  comma_stream *st = in_acquire(h);
  if (!st) return COMMA_AUDIO_FAILED;
  size_t want = (size_t)max_frames * (size_t)st->channels;
  pthread_mutex_lock(&st->mu);
  if (st->count < (size_t)st->channels && !st->failed && !st->ending && timeout_ms > 0) {
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    until.tv_sec += timeout_ms / 1000;
    until.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (until.tv_nsec >= 1000000000L) {
      until.tv_sec += 1;
      until.tv_nsec -= 1000000000L;
    }
    pthread_cond_timedwait(&st->cv, &st->mu, &until);
  }
  if ((st->failed || st->ending) && st->count == 0) {
    pthread_mutex_unlock(&st->mu);
    in_release(h);
    return COMMA_AUDIO_FAILED;
  }
  size_t take = st->count < want ? st->count : want;
  take -= take % (size_t)st->channels;
  for (size_t i = 0; i < take; i++) {
    out[i] = st->ring[(st->head + i) % st->cap];
  }
  st->head = (st->head + take) % st->cap;
  st->count -= take;
  int ch = st->channels;
  pthread_mutex_unlock(&st->mu);
  in_release(h);
  return (int)(take / (size_t)ch);
}

int comma_audio_rate(int h) {
  comma_stream *st = in_acquire(h);
  if (!st) return 0;
  int r = st->rate;
  in_release(h);
  return r;
}

int comma_audio_channels(int h) {
  comma_stream *st = in_acquire(h);
  if (!st) return 0;
  int c = st->channels;
  in_release(h);
  return c;
}

void comma_audio_close(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return;
  pthread_mutex_lock(&in_table_mu);
  if (in_slots[h].state != SLOT_READY || !in_slots[h].st) {
    pthread_mutex_unlock(&in_table_mu);
    return;
  }
  comma_stream *st = in_slots[h].st;
  in_slots[h].state = SLOT_CLOSING;
  /* Wake any in-flight `comma_audio_read` immediately before waiting for refs == 0. */
  pthread_mutex_lock(&st->mu);
  st->ending = 1;
  pthread_cond_broadcast(&st->cv);
  pthread_mutex_unlock(&st->mu);
  while (in_slots[h].refs > 0) {
    pthread_cond_wait(&in_table_cv, &in_table_mu);
  }
  in_slots[h].st = NULL;
  pthread_mutex_unlock(&in_table_mu);

  /* Single-owner teardown: only free `st` AFTER both external `refs == 0` AND the reader thread has exited. */
  if (st->has_thread) {
    pthread_join(st->thread, NULL);
    st->has_thread = 0;
  }
  release(st);

  pthread_mutex_lock(&in_table_mu);
  in_slots[h].state = SLOT_FREE;
  pthread_mutex_unlock(&in_table_mu);
}

char *comma_audio_devices(long long *len) {
  return comma_audio_dup(load_core() ? "default" : "", len);
}

#define COMMA_PA_MAX_MONITORS 128

typedef struct {
  uint32_t ids[COMMA_PA_MAX_MONITORS];
  size_t count;
  int done;
  int failed;
} monitor_list_ctx;

static void on_source_info(void *ctx, const comma_pa_source_info *info, int eol, void *ud) {
  (void)ctx;
  monitor_list_ctx *m = (monitor_list_ctx *)ud;
  if (eol != 0) {
    if (eol < 0) m->failed = 1;
    m->done = 1;
    return;
  }
  if (!info) return;
  int is_monitor = (info->monitor_of_sink != COMMA_PA_INVALID_INDEX) ||
                   (info->monitor_of_sink_name != NULL && info->monitor_of_sink_name[0] != 0) ||
                   str_ends_with(info->name, ".monitor");
  if (is_monitor && m->count < COMMA_PA_MAX_MONITORS) {
    m->ids[m->count++] = info->index;
  }
}

typedef struct {
  char *out;
  size_t used;
  size_t cap;
  pid_t self_pid;
  const uint32_t *monitors;
  size_t monitor_count;
  int done;
  int failed;
  int oom;
} proc_query_ctx;

static int is_monitor_source(const proc_query_ctx *q, uint32_t src_idx) {
  for (size_t i = 0; i < q->monitor_count; i++) {
    if (q->monitors[i] == src_idx) return 1;
  }
  return 0;
}

static void on_source_output(void *ctx, const comma_pa_source_output_info *info, int eol, void *ud) {
  (void)ctx;
  proc_query_ctx *q = (proc_query_ctx *)ud;
  if (eol != 0) {
    if (eol < 0) q->failed = 1;
    q->done = 1;
    return;
  }
  if (!info) return;
  if (info->corked || !info->proplist || q->oom) return;
  /* Exclude source outputs attached to sink `.monitor` loopback sources so desktop audio capture never triggers auto-record. */
  if (is_monitor_source(q, info->source)) return;
  const char *pid_s = pa_pl_gets(info->proplist, "application.process.id");
  const char *bin = pa_pl_gets(info->proplist, "application.process.binary");
  const char *app = pa_pl_gets(info->proplist, "application.name");
  if (!pid_s || !pid_s[0]) return;
  long pid = strtol(pid_s, NULL, 10);
  if (pid <= 0 || (pid_t)pid == q->self_pid) return;
  const char *raw_ident = (bin && bin[0]) ? bin : (app && app[0] ? app : "");
  const char *raw_label = (app && app[0]) ? app : raw_ident;
  if (!raw_ident[0]) return;
  char ident[256];
  char label[256];
  sanitize_tsv_field(raw_ident, ident, sizeof(ident));
  sanitize_tsv_field(raw_label, label, sizeof(label));
  if (!ident[0]) return;
  char line[600];
  int ln = snprintf(line, sizeof(line), "%ld\t%s\t%s\t1", pid, ident, label);
  if (ln <= 0) return;
  size_t wlen = (size_t)ln >= sizeof(line) ? (sizeof(line) - 1) : (size_t)ln;
  size_t need = q->used + wlen + 2;
  if (need > q->cap) {
    size_t ncap = q->cap * 2;
    while (ncap < need) ncap *= 2;
    char *grown = (char *)realloc(q->out, ncap);
    if (!grown) {
      q->oom = 1;
      return;
    }
    q->out = grown;
    q->cap = ncap;
  }
  if (q->used > 0) q->out[q->used++] = '\n';
  memcpy(q->out + q->used, line, wlen);
  q->used += wlen;
  q->out[q->used] = 0;
}

char *comma_meeting_audio_processes(long long *len) {
  if (getenv("COMMA_AUDIO_NONE")) return comma_audio_dup("", len);
  if (!load_core()) {
    *len = -1;
    return NULL;
  }
  void *ml = pa_ml_new();
  if (!ml) {
    *len = -1;
    return NULL;
  }
  void *ctx = pa_ctx_new(pa_ml_api(ml), "CommaMeetingProbe");
  if (!ctx) {
    pa_ml_free(ml);
    *len = -1;
    return NULL;
  }
  proc_query_ctx q;
  q.cap = 4096;
  q.used = 0;
  q.out = (char *)malloc(q.cap);
  q.self_pid = getpid();
  q.monitors = NULL;
  q.monitor_count = 0;
  q.done = 0;
  q.failed = 0;
  q.oom = 0;
  if (!q.out) {
    pa_ctx_unref(ctx);
    pa_ml_free(ml);
    *len = -1;
    return NULL;
  }
  q.out[0] = 0;
  int64_t deadline = mono_ms() + COMMA_PA_PROBE_DEADLINE_MS;
  int ok = 0;
  if (pa_ctx_connect(ctx, NULL, COMMA_PA_CONTEXT_NOAUTOSPAWN, NULL) == 0) {
    if (pa_wait_ready(ml, ctx, deadline, -1, -1)) {
      monitor_list_ctx mon;
      memset(&mon, 0, sizeof(mon));
      void *mop = pa_ctx_sources(ctx, on_source_info, &mon);
      int mon_ok = 0;
      if (mop) {
        mon_ok = pa_wait_op(ml, ctx, mop, &mon.done, deadline, -1, -1) && !mon.failed;
        pa_op_unref(mop);
      }
      if (mon_ok) {
        q.monitors = mon.ids;
        q.monitor_count = mon.count;
        void *op = pa_ctx_source_outputs(ctx, on_source_output, &q);
        if (op) {
          if (pa_wait_op(ml, ctx, op, &q.done, deadline, -1, -1) && !q.failed && !q.oom) {
            ok = 1;
          }
          pa_op_unref(op);
        }
      }
    }
    pa_ctx_disconnect(ctx);
  }
  pa_ctx_unref(ctx);
  pa_ml_free(ml);
  if (!ok) {
    free(q.out);
    *len = -1;
    return NULL;
  }
  *len = (long long)q.used;
  return q.out;
}

void comma_audio_free(void *p) { free(p); }

/* --- Speaker playback (PulseAudio simple playback stream) --------------------------------------------------------- */

typedef struct {
  void *s;
  int rate;
  int channels;
  int64_t written_frames;
  int64_t completed_frames;
  pthread_mutex_t mu;
} comma_out_stream;

typedef struct {
  int state;
  int refs;
  comma_out_stream *st;
} comma_out_slot;

static pthread_mutex_t out_table_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t out_table_cv = PTHREAD_COND_INITIALIZER;
static comma_out_slot out_slots[COMMA_AUDIO_MAX + 1];

static comma_out_stream *out_acquire(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return NULL;
  pthread_mutex_lock(&out_table_mu);
  comma_out_stream *st = NULL;
  if (out_slots[h].state == SLOT_READY && out_slots[h].st) {
    out_slots[h].refs++;
    st = out_slots[h].st;
  }
  pthread_mutex_unlock(&out_table_mu);
  return st;
}

static void out_release(int h) {
  pthread_mutex_lock(&out_table_mu);
  if (out_slots[h].refs > 0) out_slots[h].refs--;
  if (out_slots[h].refs == 0 && out_slots[h].state == SLOT_CLOSING) {
    pthread_cond_broadcast(&out_table_cv);
  }
  pthread_mutex_unlock(&out_table_mu);
}

int comma_audio_out_open(const char *device, int rate, int channels) {
  if (!load_simple() || !pa_write) return COMMA_AUDIO_UNAVAILABLE;
  int h = 0;
  pthread_mutex_lock(&out_table_mu);
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (out_slots[i].state == SLOT_FREE) {
      out_slots[i].state = SLOT_OPENING;
      out_slots[i].refs = 0;
      out_slots[i].st = NULL;
      h = i;
      break;
    }
  }
  pthread_mutex_unlock(&out_table_mu);
  if (!h) return COMMA_AUDIO_FAILED;

  comma_pa_sample_spec spec;
  spec.format = COMMA_PA_SAMPLE_S16LE;
  spec.rate = (uint32_t)(rate > 0 ? rate : 24000);
  spec.channels = (uint8_t)(channels > 0 && channels <= 2 ? channels : 1);
  comma_pa_buffer_attr attr;
  uint32_t frame_bytes = (spec.rate / 50) * spec.channels * (uint32_t)sizeof(short); /* 20 ms */
  attr.maxlength = frame_bytes * 8;
  attr.tlength = frame_bytes * 3; /* ~60 ms playback target */
  attr.prebuf = frame_bytes * 2;
  attr.minreq = frame_bytes;
  attr.fragsize = (uint32_t)-1;
  int err = 0;
  const char *dev = (device && device[0] && strcmp(device, "default") != 0) ? device : NULL;
  void *s = pa_new(NULL, "Comma", COMMA_PA_STREAM_PLAYBACK, dev, "Comma voice call", &spec, NULL, &attr, &err);
  if (!s) {
    pthread_mutex_lock(&out_table_mu);
    out_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&out_table_mu);
    return COMMA_AUDIO_UNAVAILABLE;
  }
  comma_out_stream *st = (comma_out_stream *)calloc(1, sizeof(comma_out_stream));
  if (!st) {
    pa_free(s);
    pthread_mutex_lock(&out_table_mu);
    out_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&out_table_mu);
    return COMMA_AUDIO_FAILED;
  }
  st->s = s;
  st->rate = (int)spec.rate;
  st->channels = spec.channels;
  pthread_mutex_init(&st->mu, NULL);
  pthread_mutex_lock(&out_table_mu);
  out_slots[h].st = st;
  out_slots[h].state = SLOT_READY;
  pthread_mutex_unlock(&out_table_mu);
  return h;
}

int comma_audio_out_write(int h, const short *samples, int frames) {
  if (!samples || frames <= 0) return COMMA_AUDIO_FAILED;
  comma_out_stream *st = out_acquire(h);
  if (!st) return COMMA_AUDIO_FAILED;
  pthread_mutex_lock(&st->mu);
  int err = 0;
  size_t bytes = (size_t)frames * (size_t)st->channels * sizeof(short);
  int r = pa_write(st->s, samples, bytes, &err);
  if (r >= 0) {
    st->written_frames += (int64_t)frames;
  }
  pthread_mutex_unlock(&st->mu);
  out_release(h);
  return r < 0 ? COMMA_AUDIO_FAILED : frames;
}

/* Pure helper shared by production `comma_audio_out_completed` and unit tests:
 * when PulseAudio latency is unavailable (`!has_latency`) or fails (`lat_us == (uint64_t)-1`), HOLD the last trusted
 * `prev_completed` position — NEVER advance to `written_frames`. */
int64_t comma_linux_est_completed(
    int64_t written_frames, int64_t prev_completed, int rate, int has_latency, uint64_t lat_us) {
  if (prev_completed < 0) prev_completed = 0;
  if (written_frames < 0) written_frames = 0;
  if (prev_completed > written_frames) prev_completed = written_frames;
  if (!has_latency || lat_us == (uint64_t)-1 || rate <= 0) {
    return prev_completed;
  }
  uint64_t lat_frames_u = (lat_us * (uint64_t)rate) / 1000000ULL;
  int64_t est = (lat_frames_u >= (uint64_t)written_frames) ? 0 : (written_frames - (int64_t)lat_frames_u);
  if (est > written_frames) est = written_frames;
  return est > prev_completed ? est : prev_completed;
}

int64_t comma_audio_out_completed(int h) {
  comma_out_stream *st = out_acquire(h);
  if (!st) return -1;
  pthread_mutex_lock(&st->mu);
  int has_lat = pa_get_latency != NULL;
  uint64_t lat_us = (uint64_t)-1;
  if (has_lat) {
    int err = 0;
    lat_us = pa_get_latency(st->s, &err);
    if (err != 0) lat_us = (uint64_t)-1;
  }
  st->completed_frames =
      comma_linux_est_completed(st->written_frames, st->completed_frames, st->rate, has_lat, lat_us);
  int64_t out = st->completed_frames;
  pthread_mutex_unlock(&st->mu);
  out_release(h);
  return out;
}

int comma_audio_out_clear(int h) {
  comma_out_stream *st = out_acquire(h);
  if (!st) return COMMA_AUDIO_FAILED;
  pthread_mutex_lock(&st->mu);
  int err = 0;
  int r = pa_flush ? pa_flush(st->s, &err) : 0;
  st->written_frames = 0;
  st->completed_frames = 0;
  pthread_mutex_unlock(&st->mu);
  out_release(h);
  return r < 0 ? COMMA_AUDIO_FAILED : 0;
}

void comma_audio_out_close(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return;
  pthread_mutex_lock(&out_table_mu);
  if (out_slots[h].state != SLOT_READY || !out_slots[h].st) {
    pthread_mutex_unlock(&out_table_mu);
    return;
  }
  comma_out_stream *st = out_slots[h].st;
  out_slots[h].state = SLOT_CLOSING;
  while (out_slots[h].refs > 0) {
    pthread_cond_wait(&out_table_cv, &out_table_mu);
  }
  out_slots[h].st = NULL;
  pthread_mutex_unlock(&out_table_mu);

  pthread_mutex_lock(&st->mu);
  int err = 0;
  if (pa_flush) pa_flush(st->s, &err);
  pa_free(st->s);
  pthread_mutex_unlock(&st->mu);
  pthread_mutex_destroy(&st->mu);
  free(st);

  pthread_mutex_lock(&out_table_mu);
  out_slots[h].state = SLOT_FREE;
  pthread_mutex_unlock(&out_table_mu);
}

char *comma_audio_out_devices(long long *len) {
  return comma_audio_dup((load_simple() && pa_write) ? "default" : "", len);
}

int comma_audio_play_wav(const char *path) {
  (void)path;
  return 0;
}
