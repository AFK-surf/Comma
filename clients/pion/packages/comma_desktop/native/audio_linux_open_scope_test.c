/* Native Linux regression test: verifies that `comma_audio_abort_open()` (meeting Stop/logout)
 * cancels only meeting/dictation opens (`comma_audio_open` / `comma_audio_open_system`), never a
 * concurrent Router voice call microphone open (`comma_audio_open_voice`), and vice versa.
 *
 * Build & run on Linux:
 *   cc -std=gnu11 -Wall -Wextra -Werror -pthread audio_linux_open_scope_test.c -ldl -o /tmp/audio_linux_open_scope_test
 *   /tmp/audio_linux_open_scope_test
 */
#include <assert.h>
#include <stdio.h>

#include "audio_linux.c"

static int g_ready = 0;
static int g_abort_kind = 0; /* 0 = none, 1 = abort meeting, 2 = abort voice */
static int g_token = 0;

static void *fake_obj(void) { return &g_token; }
static void *fake_id(void *x) { return x; }
static void *fake_ctx(void *x, const char *n) { (void)n; return x; }
static int fake_connect(void *x, const char *n, int f, const void *v) {
  (void)x; (void)n; (void)f; (void)v;
  return 0;
}
static void fake_noop(void *x) { (void)x; }
static int fake_zero(void *x) { (void)x; return 0; }
static int fake_ctx_state(void *x) { (void)x; return g_ready ? COMMA_PA_CONTEXT_READY : 1; }
static int fake_st_state(void *x) { (void)x; return COMMA_PA_STREAM_READY; }
static int fake_prepare(void *x, int t) { (void)x; (void)t; return 0; }
static int fake_dispatch(void *x) {
  (void)x;
  if (!g_ready) {
    if (g_abort_kind == 1) {
      comma_audio_abort_open();
    } else if (g_abort_kind == 2) {
      comma_audio_abort_voice_open();
    }
    g_ready = 1;
  }
  return 0;
}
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

int main(void) {
  pa_core_lib = fake_obj();
  pa_ml_new = fake_obj;
  pa_ml_api = fake_id;
  pa_ml_free = fake_noop;
  pa_ctx_new = fake_ctx;
  pa_ctx_connect = fake_connect;
  pa_ctx_state = fake_ctx_state;
  pa_ctx_disconnect = fake_noop;
  pa_ctx_unref = fake_noop;
  pa_ml_prepare = fake_prepare;
  pa_ml_poll = fake_zero;
  pa_ml_dispatch = fake_dispatch;
  pa_st_new = fake_stream;
  pa_st_state = fake_st_state;
  pa_st_connect_record = fake_connect_record;
  pa_st_peek = fake_peek;
  pa_st_drop = fake_zero;
  pa_st_unref = fake_noop;
  pa_st_disconnect = fake_zero;

  /* 1. Meeting open cancelled by meeting Stop (`comma_audio_abort_open`) -> fails (< 0). */
  g_ready = 0;
  g_abort_kind = 1;
  int h_meet_aborted = comma_audio_open("default", 48000, 1);
  assert(h_meet_aborted < 0);

  /* 2. Concurrent voice call open during meeting Stop (`comma_audio_abort_open`) -> SUCCEEDS (> 0)! */
  g_ready = 0;
  g_abort_kind = 1;
  int h_voice_ok = comma_audio_open_voice("default", 48000, 1);
  assert(h_voice_ok > 0);
  comma_audio_close(h_voice_ok);

  /* 3. Voice call open cancelled by voice hangup (`comma_audio_abort_voice_open`) -> fails (< 0). */
  g_ready = 0;
  g_abort_kind = 2;
  int h_voice_aborted = comma_audio_open_voice("default", 48000, 1);
  assert(h_voice_aborted < 0);

  /* 4. Concurrent meeting open during voice hangup (`comma_audio_abort_voice_open`) -> SUCCEEDS (> 0)! */
  g_ready = 0;
  g_abort_kind = 2;
  int h_meet_ok = comma_audio_open("default", 48000, 1);
  assert(h_meet_ok > 0);
  comma_audio_close(h_meet_ok);

  printf("AUDIO_LINUX_OPEN_SCOPE_ISOLATION_OK\n");
  return 0;
}
