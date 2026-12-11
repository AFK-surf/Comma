/* Native Linux regression test: the 500 ms hard deadline (`COMMA_PA_PROBE_DEADLINE_MS`) of system audio's open
 * (`comma_audio_open_system`) and of meeting presence's probe (`comma_meeting_audio_processes`) against a PulseAudio
 * server that is slow at each step, stood in for by libpulse's entry points, on a monotonic clock of the test's own:
 * the mainloop's poll moves that clock on by the timeout it was prepared with (as a server that answers nothing makes
 * a real poll wait it out), so the times below are exact and the test takes no real time. The context, the server-info
 * query, the source and source-output list queries and the record stream can each be made never to finish or to
 * finish at a set time. Every slow step fails at the deadline (within the one step of at most 20 ms that crosses it),
 * the probe's two queries share one deadline, a server slow but within the deadline still opens, and a meeting Stop
 * during a poll ends the open when that poll returns, with no poll after it. No real audio device or server is used;
 * a real-time alarm ends the process if a loop never ends.
 *
 * Build & run on Linux:
 *   cc -std=gnu11 -Wall -Wextra -Werror -pthread audio_linux_deadline_test.c -ldl -o <dir>/audio_linux_deadline_test
 *   <dir>/audio_linux_deadline_test
 */
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>

/* (the test's monotonic clock, in ms, moved only by the opener's own polls on this thread; any other clock is real) */
static int64_t g_now_ms;
static int fake_clock_gettime(clockid_t id, struct timespec *ts) {
  if (id != CLOCK_MONOTONIC) return clock_gettime(id, ts);
  int64_t now = __atomic_load_n(&g_now_ms, __ATOMIC_SEQ_CST);
  ts->tv_sec = (time_t)(now / 1000);
  ts->tv_nsec = (long)(now % 1000) * 1000000L;
  return 0;
}
#define clock_gettime fake_clock_gettime
#include "audio_linux.c"
#undef clock_gettime

/* (when each part finishes, in ms from the start of the call under test; -1 = never) */
static int64_t g_t0;
static int64_t g_ctx_ready_at;
static int64_t g_server_done_at;
static int64_t g_sources_done_at;
static int64_t g_outputs_done_at;
static int64_t g_stream_ready_at;
static int64_t g_stop_in_poll_at; /* a meeting Stop made inside the first poll entered at or after this time; -1 = none */
static int g_polls_after_stop;
static int g_stopped;
static int g_outputs_asked;
static int g_prepared_us;
static int g_token;
static pthread_t g_test_thread;

static int64_t since(void) { return __atomic_load_n(&g_now_ms, __ATOMIC_SEQ_CST) - g_t0; }
static int due(int64_t at) { return at >= 0 && since() >= at; }

static void *fake_obj(void) { return &g_token; }
static void *fake_id(void *x) { return x; }
static void *fake_ctx(void *x, const char *n) { (void)n; return x; }
static int fake_connect(void *x, const char *n, int f, const void *v) {
  (void)x; (void)n; (void)f; (void)v;
  return 0;
}
static void fake_noop(void *x) { (void)x; }
static int fake_zero(void *x) { (void)x; return 0; }
static int fake_prepare(void *x, int timeout_us) {
  (void)x;
  if (pthread_equal(pthread_self(), g_test_thread)) g_prepared_us = timeout_us;
  return 0;
}
/* (a server that answers nothing: the poll returns once its prepared timeout has passed on the test's clock. An open
 * stream's reader thread polls too; it does not move the clock.) */
static int fake_poll(void *x) {
  (void)x;
  if (!pthread_equal(pthread_self(), g_test_thread)) {
    usleep(1000);
    return 0;
  }
  if (g_stopped) g_polls_after_stop++;
  if (!g_stopped && g_stop_in_poll_at >= 0 && since() >= g_stop_in_poll_at) {
    g_stopped = 1;
    comma_audio_abort_open();
  }
  __atomic_add_fetch(&g_now_ms, (int64_t)(g_prepared_us / 1000), __ATOMIC_SEQ_CST);
  return 0;
}
static int fake_ctx_state(void *x) { (void)x; return due(g_ctx_ready_at) ? COMMA_PA_CONTEXT_READY : 1; }
static int fake_st_state(void *x) { (void)x; return due(g_stream_ready_at) ? COMMA_PA_STREAM_READY : 1; }

/* (one query at a time: answered once it is due, else left running; `pa_operation_get_state` says DONE = 1 once
 * answered) */
static int64_t g_op_done_at;
static int g_op_answered;
static pa_server_info_cb_t g_server_cb;
static pa_source_info_cb_t g_sources_cb;
static pa_source_output_cb_t g_outputs_cb;
static void *g_cb_ud;
static void answer_if_due(void) {
  if (g_op_answered || !due(g_op_done_at)) return;
  g_op_answered = 1;
  if (g_server_cb) {
    comma_pa_server_info info;
    memset(&info, 0, sizeof(info));
    info.default_sink_name = "fake_sink";
    g_server_cb(&g_token, &info, g_cb_ud);
  }
  if (g_sources_cb) g_sources_cb(&g_token, NULL, 1, g_cb_ud);
  if (g_outputs_cb) g_outputs_cb(&g_token, NULL, 1, g_cb_ud);
}
static void *start_op(int64_t done_at, void *ud) {
  g_op_done_at = done_at;
  g_op_answered = 0;
  g_server_cb = NULL;
  g_sources_cb = NULL;
  g_outputs_cb = NULL;
  g_cb_ud = ud;
  return &g_token;
}
static void *fake_server_info(void *c, pa_server_info_cb_t cb, void *ud) {
  (void)c;
  void *op = start_op(g_server_done_at, ud);
  g_server_cb = cb;
  answer_if_due();
  return op;
}
static void *fake_sources(void *c, pa_source_info_cb_t cb, void *ud) {
  (void)c;
  void *op = start_op(g_sources_done_at, ud);
  g_sources_cb = cb;
  answer_if_due();
  return op;
}
static void *fake_outputs(void *c, pa_source_output_cb_t cb, void *ud) {
  (void)c;
  g_outputs_asked = 1;
  void *op = start_op(g_outputs_done_at, ud);
  g_outputs_cb = cb;
  answer_if_due();
  return op;
}
static int fake_dispatch(void *x) {
  (void)x;
  if (pthread_equal(pthread_self(), g_test_thread)) answer_if_due();
  return 0;
}
static int fake_op_state(void *x) { (void)x; return g_op_answered ? 1 : COMMA_PA_OPERATION_RUNNING; }
static const char *fake_gets(const void *p, const char *k) { (void)p; (void)k; return NULL; }
static void *fake_stream(void *x, const char *n, const comma_pa_sample_spec *s, const void *m) {
  (void)n; (void)s; (void)m;
  return x;
}
static int fake_connect_record(void *x, const char *n, const comma_pa_buffer_attr *a, int f) {
  (void)x; (void)n; (void)a; (void)f;
  return 0;
}
static int fake_peek(void *x, const void **p, size_t *n) {
  (void)x;
  *p = NULL;
  *n = 0;
  return 0;
}

/* (a server: when the context, the server-info query and the stream are ready; the probe's queries are set apart) */
static void server(int64_t ctx_at, int64_t info_at, int64_t stream_at) {
  g_ctx_ready_at = ctx_at;
  g_server_done_at = info_at;
  g_sources_done_at = 0;
  g_outputs_done_at = 0;
  g_stream_ready_at = stream_at;
  g_stop_in_poll_at = -1;
  g_stopped = 0;
  g_polls_after_stop = 0;
  g_outputs_asked = 0;
  g_t0 = __atomic_load_n(&g_now_ms, __ATOMIC_SEQ_CST);
}

/* (failed at the deadline: not before it, and within the step of at most 20 ms that crosses it. The 500 ms is the
 * contract, written here on its own, not read from the code under test.) */
#define DEADLINE_MS 500
static void at_deadline(const char *what, int64_t took) {
  printf("%s: ended at %lld ms\n", what, (long long)took);
  assert(took >= DEADLINE_MS);
  assert(took <= DEADLINE_MS + 20);
}

static void open_fails_at_deadline(const char *what, int64_t ctx_at, int64_t info_at, int64_t stream_at) {
  server(ctx_at, info_at, stream_at);
  int h = comma_audio_open_system(48000, 2);
  assert(h < 0);
  at_deadline(what, since());
}

int main(void) {
  alarm(20);
  g_test_thread = pthread_self();
  g_now_ms = 1000000;
  pa_core_lib = fake_obj();
  pa_ml_new = fake_obj;
  pa_ml_api = fake_id;
  pa_ml_free = fake_noop;
  pa_ctx_new = fake_ctx;
  pa_ctx_connect = fake_connect;
  pa_ctx_state = fake_ctx_state;
  pa_ctx_disconnect = fake_noop;
  pa_ctx_unref = fake_noop;
  pa_ctx_server_info = fake_server_info;
  pa_ctx_sources = fake_sources;
  pa_ctx_source_outputs = fake_outputs;
  pa_op_state = fake_op_state;
  pa_op_cancel = fake_noop;
  pa_op_unref = fake_noop;
  pa_pl_gets = fake_gets;
  pa_ml_prepare = fake_prepare;
  pa_ml_poll = fake_poll;
  pa_ml_dispatch = fake_dispatch;
  pa_st_new = fake_stream;
  pa_st_state = fake_st_state;
  pa_st_connect_record = fake_connect_record;
  pa_st_peek = fake_peek;
  pa_st_drop = fake_zero;
  pa_st_unref = fake_noop;
  pa_st_disconnect = fake_zero;

  /* 1. System audio: a context never ready, a server-info query never answered, or a record stream never ready fails
   * at the deadline; so does one that would be ready only just past it, after slow earlier steps (one deadline for
   * the whole open). */
  open_fails_at_deadline("open: context never ready", -1, 0, 0);
  open_fails_at_deadline("open: server info never answered", 0, -1, 0);
  open_fails_at_deadline("open: stream never ready", 0, 0, -1);
  open_fails_at_deadline("open: stream ready at 530 ms after slow steps", 150, 300, 530);

  /* 2. Slow at every step but ready within the deadline: it opens. */
  server(150, 300, 480);
  int h = comma_audio_open_system(48000, 2);
  printf("open: ready at 480 ms -> %d at %lld ms\n", h, (long long)since());
  assert(h > 0);
  comma_audio_close(h);

  /* 3. Meeting presence: a context never ready, or a source list never answered (the source-output list then never
   * asked), is a probe failure at the deadline (never `Ok([])`, which would end a meeting); so is a source list
   * answered at 300 ms followed by a source-output list never answered: the second query is asked, and both share the
   * probe's one deadline. */
  long long n = 0;
  server(-1, 0, 0);
  char *p = comma_meeting_audio_processes(&n);
  assert(p == NULL && n == -1);
  at_deadline("probe: context never ready", since());

  server(0, 0, 0);
  g_sources_done_at = -1;
  n = 0;
  p = comma_meeting_audio_processes(&n);
  assert(!g_outputs_asked);
  assert(p == NULL && n == -1);
  at_deadline("probe: source list never answered", since());

  server(0, 0, 0);
  g_sources_done_at = 300;
  g_outputs_done_at = -1;
  n = 0;
  p = comma_meeting_audio_processes(&n);
  assert(g_outputs_asked);
  assert(p == NULL && n == -1);
  at_deadline("probe: sources at 300 ms, outputs never", since());

  /* 4. A meeting Stop made inside a poll of a slow open ends it when that poll returns: no poll after it, long before
   * the deadline. */
  server(-1, 0, 0);
  g_stop_in_poll_at = 100;
  int ha = comma_audio_open_system(48000, 2);
  printf("open: stopped in a poll at >= 100 ms -> %d at %lld ms, %d polls after\n", ha, (long long)since(), g_polls_after_stop);
  assert(ha < 0);
  assert(g_stopped);
  assert(g_polls_after_stop == 0);
  assert(since() <= 100 + 20);

  printf("AUDIO_LINUX_DEADLINE_OK\n");
  return 0;
}
