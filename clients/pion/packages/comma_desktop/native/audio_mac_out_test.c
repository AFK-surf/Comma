/* Native macOS test of the speaker output (`comma_audio_out_*`, audio_mac.c) on the machine's real default output
 * device: the AudioQueue is not running after open (it never plays empty), the first write of 80 ms starts it with
 * that write's buffers already queued, a 0.6 s 440 Hz tone kept 80 ms ahead of the play position completes
 * monotonically up to every frame written, `clear` stops it again, and the next write, even a single 20 ms one,
 * starts it again and completes. Real time: about 2 s; an alarm ends the process if a wait never ends.
 *
 * Build & run on macOS:
 *   cc -std=gnu11 -Wall -Wextra -Werror audio_mac_out_test.c -framework AudioToolbox -framework CoreAudio \
 *     -framework CoreFoundation -lobjc -o <dir>/audio_mac_out_test
 *   <dir>/audio_mac_out_test
 */
#include "audio_mac.c"

#include <math.h>
#include <mach/mach_time.h>
#include <pthread/qos.h>
#include <stdio.h>

#define RATE 24000
#define FRAME 480        /* 20 ms */
#define LEAD (4 * FRAME) /* 80 ms */

static int g_failed;
static int64_t g_t0;

#define CHECK(cond, ...)                         \
  do {                                           \
    if (cond) {                                  \
      printf("ok   ");                           \
    } else {                                     \
      printf("FAIL ");                           \
      g_failed++;                                \
    }                                            \
    printf(__VA_ARGS__);                         \
    printf("\n");                                \
  } while (0)

static void sleep_ms(int ms) {
  mach_timebase_info_data_t tb;
  mach_timebase_info(&tb);
  mach_wait_until(mach_absolute_time() + (uint64_t)ms * 1000000 * tb.denom / tb.numer);
}

static int64_t now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static int is_running(comma_out_stream *s) {
  UInt32 running = 0;
  UInt32 size = sizeof(running);
  if (AudioQueueGetProperty(s->queue, kAudioQueueProperty_IsRunning, &running, &size) != noErr) return -1;
  return running ? 1 : 0;
}

/* (IsRunning follows a start or stop asynchronously: wait up to 500 ms for `want`) */
static int wait_running(comma_out_stream *s, int want) {
  int64_t until = now_ms() + 500;
  int r = is_running(s);
  while (r != want && now_ms() < until) {
    sleep_ms(5);
    r = is_running(s);
  }
  return r;
}

static int free_buffers(comma_out_stream *s) {
  pthread_mutex_lock(&s->mu);
  int n = s->free_count;
  pthread_mutex_unlock(&s->mu);
  return n;
}

static short g_tone[RATE];
static int64_t g_phase;

static int write_tone(int h, int frames) {
  short buf[LEAD];
  for (int i = 0; i < frames; i++) buf[i] = g_tone[(g_phase + i) % RATE];
  int n = comma_audio_out_write(h, buf, frames);
  if (n > 0) g_phase += n;
  return n;
}

/* Waits up to `ms` for `completed` to reach `target`, checking it never goes back nor past `target`. */
static int64_t settle(int h, int64_t target, int ms, int *monotonic) {
  int64_t until = now_ms() + ms;
  int64_t last = comma_audio_out_completed(h);
  while (last < target && now_ms() < until) {
    sleep_ms(10);
    int64_t c = comma_audio_out_completed(h);
    if (c < last || c > target) *monotonic = 0;
    last = c;
  }
  return last;
}

int main(void) {
  pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
  alarm(20);
  for (int i = 0; i < RATE; i++) g_tone[i] = (short)(8000.0 * sin(2.0 * M_PI * 440.0 * (double)i / RATE));

  int h = comma_audio_out_open(NULL, RATE, 1);
  CHECK(h > 0, "open the default output device: handle %d", h);
  if (h <= 0) return 1;
  comma_out_stream *s = out_slots[h].st;
  int total = s->total_bufs;

  /* 1. Opened, not running: an empty running queue would play nothing while its clock runs ahead. */
  sleep_ms(50); /* Allow an erroneous asynchronous start to become visible. */
  CHECK(is_running(s) == 0, "after open the queue is not running (IsRunning %d)", is_running(s));

  /* 2. The first write of 80 ms: all 4 buffers are queued before the queue starts. */
  g_t0 = now_ms();
  int n = write_tone(h, LEAD);
  int free_after = free_buffers(s);
  CHECK(n == LEAD, "the first write takes all %d frames (%d)", LEAD, n);
  CHECK(free_after <= total - 3, "after the first write >= 3 buffers are in flight (free %d of %d)", free_after, total);
  CHECK(wait_running(s, 1) == 1, "the first write starts the queue (IsRunning %d)", is_running(s));

  /* 3. A 0.6 s tone kept 80 ms ahead of the play position, topped up every 20 ms. */
  int64_t written = n;
  int64_t last = 0;
  /* (a top-up later than 60 ms after the previous one is the test thread's own scheduling on a busy machine, not the
   * output's: only on-time top-ups are held to finding the device not empty) */
  int monotonic = 1, behind = 1, empty = 0, tops = 0, late = 0;
  int64_t min_ahead = LEAD;
  int64_t prev = now_ms();
  while (written >= 0 && written < (int64_t)RATE * 6 / 10 && now_ms() - g_t0 < 4000) {
    sleep_ms(20);
    int64_t c = comma_audio_out_completed(h);
    int64_t t0 = now_ms();
    int on_time = t0 - prev <= 60;
    if (c < last) monotonic = 0;
    if (c > written) behind = 0;
    last = c;
    int64_t ahead = written - c;
    if (on_time && ahead < LEAD) {
      tops++;
      if (ahead <= 0) empty++;
      if (ahead < min_ahead) min_ahead = ahead;
    } else if (!on_time) {
      late++;
    }
    int want = (int)(LEAD - ahead);
    int w = 0;
    if (want > 0) {
      if (written + want > (int64_t)RATE * 6 / 10) want = (int)((int64_t)RATE * 6 / 10 - written);
      w = write_tone(h, want);
      if (w > 0) written += w;
    }
    printf("  t=%lld ms (+%lld) completed=%lld ahead=%lld wrote=%d free=%d\n", (long long)(t0 - g_t0), (long long)(t0 - prev), (long long)c, (long long)ahead, w, free_buffers(s));
    prev = now_ms();
  }
  CHECK(written == RATE * 6 / 10, "wrote 0.6 s (%lld frames)", (long long)written);
  CHECK(monotonic && behind, "completed rose monotonically and never passed the frames written (%lld of %lld)", (long long)last, (long long)written);
  CHECK(tops > 0 && empty == 0, "no on-time top-up found the device empty (%d of %d on time, %d late; least ahead %lld frames)", empty, tops, late, (long long)min_ahead);
  int64_t done = settle(h, written, 1000, &monotonic);
  CHECK(done == written && monotonic, "completed settles at every frame written: %lld of %lld", (long long)done, (long long)written);

  /* Drain without a clear. The queue can stay running across idle silence,
   * but neither that silence nor a buffer-return callback completes new PCM. */
  sleep_ms(350);
  CHECK(comma_audio_out_completed(h) == written, "idle time adds no completed frames");
  n = write_tone(h, LEAD);
  CHECK(n == LEAD && wait_running(s, 1) == 1, "resumes after 350 ms idle without clear");
  written += n;
  done = settle(h, written, 1000, &monotonic);
  CHECK(done == written && monotonic, "post-idle completion %lld of %lld", (long long)done, (long long)written);

  /* 4. clear stops the queue; the next write starts it again and completes. */
  CHECK(comma_audio_out_clear(h) == 0, "clear succeeds");
  CHECK(wait_running(s, 0) == 0, "after clear the queue is not running (IsRunning %d)", is_running(s));
  CHECK(free_buffers(s) == total, "after clear every buffer is free (%d of %d)", free_buffers(s), total);
  CHECK(comma_audio_out_completed(h) == 0, "after clear completed is 0 (%lld)", (long long)comma_audio_out_completed(h));
  n = write_tone(h, LEAD);
  CHECK(n == LEAD && free_buffers(s) <= total - 3, "after clear a write of 80 ms queues >= 3 buffers (free %d)", free_buffers(s));
  CHECK(wait_running(s, 1) == 1, "after clear the next write starts the queue again (IsRunning %d)", is_running(s));
  monotonic = 1;
  done = settle(h, LEAD, 1000, &monotonic);
  CHECK(done == LEAD && monotonic, "after clear completed settles at %d: %lld", LEAD, (long long)done);

  /* 5. A single 20 ms utterance after clear starts the queue on its own and completes (it never waits for more). */
  CHECK(comma_audio_out_clear(h) == 0 && wait_running(s, 0) == 0, "clear again stops the queue");
  n = write_tone(h, FRAME);
  CHECK(n == FRAME && wait_running(s, 1) == 1, "a lone 20 ms write starts the queue (IsRunning %d)", is_running(s));
  monotonic = 1;
  done = settle(h, FRAME, 1000, &monotonic);
  CHECK(done == FRAME && monotonic, "the lone 20 ms write completes: %lld of %d", (long long)done, FRAME);

  comma_audio_out_close(h);
  printf("%s: %d failed\n", g_failed ? "FAIL" : "PASS", g_failed);
  return g_failed ? 1 : 0;
}
