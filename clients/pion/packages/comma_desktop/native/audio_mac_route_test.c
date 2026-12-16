/* Native macOS test of the microphone's route changes (audio_mac.c): a stream whose default input device changes, or
 * whose queue stops by itself, gets a new queue from its next read on the same handle and ring. The queue's system
 * calls are stood in for (`in_ops`: create, the device's UID, bind, prime, listen, start, dispose, running, the default listener); the
 * making, the listeners' callbacks and the reader are the real ones. A started stand-in queue pushes a running count of
 * samples through the real `in_push`, so a sample lost, repeated or left in the ring breaks the count the reader checks.
 *
 * Checked: one change, two back to back and one during a making keep every buffered sample; a named device is never
 * swapped for another (gone, or failing to bind, it fails as unavailable; back within the retry window, it recovers;
 * failing to bind at its open, the open fails; another device with its name is never bound);
 * a stop or a default change while the stream opens is not lost; an old queue's callback never reaches that queue; a
 * failed listener or buffer rolls the queue back; the default listener's failed registration is retried; successes
 * spend no failure budget, a new route during the last failure is tried, a new route during a backoff gets its own
 * budget, and a storm of wake-ups never cuts the
 * backoff short; makings that always fail end the stream as denied or unavailable once its ring is read to the last
 * sample; two readers of one handle share one ring; and close racing changes never deadlocks or touches freed memory
 * (with ASan and UBSan). No audio device is used. An alarm ends a hang at 120 s.
 *
 * Build & run on macOS:
 *   clang -std=gnu11 -Wall -Wextra -Werror -g -fsanitize=address,undefined audio_mac_route_test.c \
 *     -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -framework Foundation -lobjc \
 *     -o <dir>/audio_mac_route_test
 *   <dir>/audio_mac_route_test
 */
#define COMMA_AUDIO_ROUTE_TEST 1
#include "audio_mac.c"

#include <signal.h>
#include <stdio.h>

static int g_failed;

#define CHECK(cond, ...)    \
  do {                      \
    if (cond) {             \
      printf("ok   ");      \
    } else {                \
      printf("FAIL ");      \
      g_failed++;           \
    }                       \
    printf(__VA_ARGS__);    \
    printf("\n");           \
    fflush(stdout);         \
  } while (0)

static void sleep_ms(int ms) { usleep((useconds_t)ms * 1000); }

static int64_t now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

/* --- Stand-in queues ------------------------------------------------------------------------------------------------ */

typedef struct {
  comma_stream *s;
  uintptr_t tok;
  int running;   /* (atomic) */
  int stop;      /* (atomic) */
  int started;
  int listening; /* (atomic) */
  int ended;     /* (atomic) */
  char bound[16]; /* (the device UID it was bound to) */
  pthread_t th;
} fake_q;

#define MAX_FAKES 8192
static fake_q *g_fakes[MAX_FAKES];
static int g_nfakes;
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
/* creates: makings tried; made: queues started; ends: started queues disposed; disposed: every queue disposed */
static int g_creates, g_made, g_ends, g_disposed, g_live, g_max_live, g_in_make, g_binds;
static int g_fail_left;        /* creates that fail next, with g_fail_status */
static OSStatus g_fail_status;
static int g_make_delay_ms;
static int g_device_present = 1; /* (the named device "USB Mic", UID usb-A) */
static int g_twin_present;      /* (another device named "USB Mic", UID usb-B) */
static int g_bind_fail_left, g_prime_fail_left, g_listen_fail_left, g_ld_fail_left, g_ld_calls;
static int g_bad_running;      /* a running state asked of a disposed queue */
static OSStatus (*g_create_hook)(int n); /* (the n-th create of the test, before it makes the queue) */
static void (*g_start_hook)(fake_q *q);   /* (a started queue, before its start returns) */
static unsigned g_seq; /* (atomic) the next sample's value, across every queue */

static int get(int *p) {
  pthread_mutex_lock(&g_mu);
  int v = *p;
  pthread_mutex_unlock(&g_mu);
  return v;
}

static int take(int *left) {
  pthread_mutex_lock(&g_mu);
  int fail = *left > 0;
  if (fail) (*left)--;
  pthread_mutex_unlock(&g_mu);
  return fail;
}

static void *fake_produce(void *arg) {
  fake_q *q = (fake_q *)arg;
  while (!__atomic_load_n(&q->stop, __ATOMIC_SEQ_CST)) {
    short buf[80]; /* (one queue runs at a time: the count runs on across queues) */
    for (int i = 0; i < 80; i++) buf[i] = (short)(__atomic_fetch_add(&g_seq, 1, __ATOMIC_SEQ_CST) & 0x7fff);
    in_push(q->s, buf, 80);
    sleep_ms(2);
  }
  return NULL;
}

static OSStatus fake_create(comma_stream *s, AudioQueueRef *out) {
  pthread_mutex_lock(&g_mu);
  int n = ++g_creates;
  g_in_make = 1;
  int delay = g_make_delay_ms;
  int fail = g_fail_left > 0;
  if (fail) g_fail_left--;
  OSStatus why = g_fail_status;
  OSStatus (*hook)(int) = g_create_hook;
  pthread_mutex_unlock(&g_mu);
  if (delay) sleep_ms(delay);
  OSStatus hooked = hook ? hook(n) : noErr;
  pthread_mutex_lock(&g_mu);
  g_in_make = 0;
  pthread_mutex_unlock(&g_mu);
  if (fail) return why;
  if (hooked != noErr) return hooked;
  fake_q *q = (fake_q *)calloc(1, sizeof(fake_q));
  q->s = s;
  pthread_mutex_lock(&g_mu);
  if (g_nfakes < MAX_FAKES) g_fakes[g_nfakes++] = q;
  pthread_mutex_unlock(&g_mu);
  *out = (AudioQueueRef)(void *)q;
  return noErr;
}

static CFStringRef fake_uid(const char *name) {
  pthread_mutex_lock(&g_mu);
  const char *uid = strcmp(name, "USB Mic") != 0 ? NULL : g_device_present ? "usb-A" : g_twin_present ? "usb-B" : NULL;
  pthread_mutex_unlock(&g_mu);
  return uid ? CFStringCreateWithCString(NULL, uid, kCFStringEncodingUTF8) : NULL;
}

static OSStatus fake_bind(AudioQueueRef ref, CFStringRef uid) {
  fake_q *q = (fake_q *)(void *)ref;
  char want[16] = "";
  CFStringGetCString(uid, want, sizeof(want), kCFStringEncodingUTF8);
  pthread_mutex_lock(&g_mu);
  g_binds++;
  int present = strcmp(want, "usb-A") == 0 ? g_device_present : strcmp(want, "usb-B") == 0 ? g_twin_present : 0;
  pthread_mutex_unlock(&g_mu);
  if (!present) return kAudioHardwareBadDeviceError;
  if (take(&g_bind_fail_left)) return kAudioHardwareUnspecifiedError;
  snprintf(q->bound, sizeof(q->bound), "%s", want);
  return noErr;
}

static OSStatus fake_prime(comma_stream *s, AudioQueueRef ref) {
  (void)s;
  (void)ref;
  return take(&g_prime_fail_left) ? kAudioQueueErr_BufferEmpty : noErr;
}

static OSStatus fake_listen(AudioQueueRef ref, uintptr_t tok) {
  if (take(&g_listen_fail_left)) return kAudioQueueErr_InvalidProperty;
  fake_q *q = (fake_q *)(void *)ref;
  q->tok = tok;
  __atomic_store_n(&q->listening, 1, __ATOMIC_SEQ_CST);
  return noErr;
}

static void fake_unlisten(AudioQueueRef ref, uintptr_t tok) {
  fake_q *q = (fake_q *)(void *)ref;
  if (q->tok != tok) g_bad_running++;
  __atomic_store_n(&q->listening, 0, __ATOMIC_SEQ_CST);
}

static OSStatus fake_start(AudioQueueRef ref) {
  fake_q *q = (fake_q *)(void *)ref;
  pthread_mutex_lock(&g_mu);
  __atomic_store_n(&q->running, 1, __ATOMIC_SEQ_CST);
  g_made++;
  g_live++;
  if (g_live > g_max_live) g_max_live = g_live;
  void (*hook)(fake_q *) = g_start_hook;
  g_start_hook = NULL;
  pthread_create(&q->th, NULL, fake_produce, q);
  q->started = 1; /* (published last, under g_mu, to `last_started`) */
  pthread_mutex_unlock(&g_mu);
  if (hook) hook(q);
  return noErr;
}

static void fake_dispose(AudioQueueRef ref) {
  fake_q *q = (fake_q *)(void *)ref;
  int started = get(&q->started);
  if (started) {
    __atomic_store_n(&q->stop, 1, __ATOMIC_SEQ_CST);
    pthread_join(q->th, NULL);
  }
  __atomic_store_n(&q->running, 0, __ATOMIC_SEQ_CST);
  __atomic_store_n(&q->ended, 1, __ATOMIC_SEQ_CST);
  pthread_mutex_lock(&g_mu);
  g_disposed++;
  if (started) {
    g_ends++;
    g_live--;
  }
  pthread_mutex_unlock(&g_mu);
}

static int fake_running(AudioQueueRef ref) {
  fake_q *q = (fake_q *)(void *)ref;
  if (__atomic_load_n(&q->ended, __ATOMIC_SEQ_CST)) {
    pthread_mutex_lock(&g_mu);
    g_bad_running++;
    pthread_mutex_unlock(&g_mu);
  }
  return __atomic_load_n(&q->running, __ATOMIC_SEQ_CST);
}

static OSStatus fake_listen_default(void) {
  pthread_mutex_lock(&g_mu);
  g_ld_calls++;
  pthread_mutex_unlock(&g_mu);
  return take(&g_ld_fail_left) ? kAudioHardwareUnspecifiedError : noErr;
}

static fake_q *last_started(void) {
  pthread_mutex_lock(&g_mu);
  fake_q *q = NULL;
  for (int i = g_nfakes - 1; i >= 0 && !q; i--) {
    if (g_fakes[i]->started) q = g_fakes[i];
  }
  pthread_mutex_unlock(&g_mu);
  return q;
}

static void reset(void) {
  pthread_mutex_lock(&g_mu);
  g_creates = g_made = g_ends = g_disposed = g_live = g_max_live = g_binds = 0;
  g_fail_left = g_bind_fail_left = g_prime_fail_left = g_listen_fail_left = 0;
  g_fail_status = noErr;
  g_make_delay_ms = 0;
  g_device_present = 1;
  g_twin_present = 0;
  g_create_hook = NULL;
  g_start_hook = NULL;
  pthread_mutex_unlock(&g_mu);
}

/* (what CoreAudio would call) */
static void default_changed(void) {
  AudioObjectPropertyAddress a = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  on_default_input(kAudioObjectSystemObject, 1, &a, NULL);
}

static void queue_says(fake_q *q, int running) {
  __atomic_store_n(&q->running, running, __ATOMIC_SEQ_CST);
  on_queue_running((void *)q->tok, (AudioQueueRef)(void *)q, kAudioQueueProperty_IsRunning);
}

/* --- The reader ----------------------------------------------------------------------------------------------------- */

typedef struct {
  int h;
  int have_last;
  unsigned last;
  long samples;
  int gaps;
  int err;
} reader;

static void reader_take(reader *r, const short *buf, int got) {
  for (int i = 0; i < got; i++) {
    unsigned v = (unsigned)(unsigned short)buf[i];
    if (r->have_last && v != ((r->last + 1) & 0x7fff)) r->gaps++;
    r->last = v;
    r->have_last = 1;
  }
  r->samples += got;
}

/* (reads for `ms` or until `stop_after` more samples or an error; every sample must follow the one before) */
static void read_for(reader *r, int ms, long stop_after) {
  short buf[1024];
  int64_t until = now_ms() + ms;
  long start = r->samples;
  while (now_ms() < until && (stop_after <= 0 || r->samples - start < stop_after)) {
    int got = comma_audio_read(r->h, buf, 1024, 20);
    if (got < 0) {
      r->err = got;
      return;
    }
    reader_take(r, buf, got);
  }
}

/* (reads until `made` queues were started, then `more` samples) */
static void read_until_made(reader *r, int made, long more) {
  int64_t until = now_ms() + 3000;
  while (get(&g_made) < made && now_ms() < until && !r->err) read_for(r, 20, 0);
  read_for(r, 2000, more);
}

/* (another thread: one change while a queue is being made) */
static void *change_mid_make(void *arg) {
  (void)arg;
  for (int i = 0; i < 2000; i++) {
    if (get(&g_in_make)) {
      default_changed();
      return (void *)1;
    }
    sleep_ms(1);
  }
  return NULL;
}

static void test_default_change(void) {
  reset();
  int h = comma_audio_open("", 16000, 1);
  CHECK(h > 0 && get(&g_made) == 1, "default device: opened (%d), one queue", h);
  reader r = {.h = h};
  read_for(&r, 2000, 1600);
  sleep_ms(40); /* (samples wait unread in the ring as the route changes) */
  default_changed();
  read_until_made(&r, 2, 1600);
  CHECK(get(&g_made) == 2 && get(&g_ends) == 1 && get(&g_max_live) == 1, "one change: a new queue after the old one ended (made %d, ended %d, at most %d live)",
        get(&g_made), get(&g_ends), get(&g_max_live));
  CHECK(r.err == 0 && r.gaps == 0, "one change: same handle, %ld samples, none lost or repeated (gaps %d, err %d)", r.samples, r.gaps, r.err);

  /* Two back to back before the reader wakes: one new queue. Then one more while that queue is being made: another. */
  sleep_ms(20);
  default_changed();
  default_changed();
  read_until_made(&r, 3, 1600);
  read_for(&r, 100, 0);
  CHECK(get(&g_made) == 3, "two changes back to back: one new queue (made %d)", get(&g_made));
  pthread_mutex_lock(&g_mu);
  g_make_delay_ms = 60;
  pthread_mutex_unlock(&g_mu);
  pthread_t mid;
  pthread_create(&mid, NULL, change_mid_make, NULL);
  default_changed();
  read_until_made(&r, 5, 1600);
  void *fired = NULL;
  pthread_join(mid, &fired);
  pthread_mutex_lock(&g_mu);
  g_make_delay_ms = 0;
  pthread_mutex_unlock(&g_mu);
  CHECK(fired && get(&g_made) == 5 && get(&g_live) == 1, "a change while the new queue is made: made again (made %d, live %d)", get(&g_made), get(&g_live));
  CHECK(r.err == 0 && r.gaps == 0, "back to back: no sample lost or repeated (%ld samples, gaps %d, err %d)", r.samples, r.gaps, r.err);
  comma_audio_close(h);
  CHECK(get(&g_live) == 0 && get(&g_disposed) == get(&g_creates), "closed: no queue left (%d live, %d of %d disposed)", get(&g_live), get(&g_disposed), get(&g_creates));
}

static void test_named_device(void) {
  reset();
  int h = comma_audio_open("USB Mic", 16000, 1);
  reader r = {.h = h};
  read_for(&r, 2000, 800);
  default_changed();
  read_for(&r, 120, 0);
  CHECK(get(&g_made) == 1, "named device: a default device change keeps its queue (made %d)", get(&g_made));
  fake_q *first = last_started();
  queue_says(first, 1);
  read_for(&r, 120, 0);
  CHECK(get(&g_made) == 1, "named device: its queue saying it runs changes nothing (made %d)", get(&g_made));
  queue_says(first, 0);
  read_until_made(&r, 2, 1600);
  CHECK(get(&g_made) == 2 && get(&g_ends) == 1, "named device: its queue stopping by itself makes a new one (made %d)", get(&g_made));
  int bad = get(&g_bad_running);
  on_queue_running((void *)first->tok, (AudioQueueRef)(void *)first, kAudioQueueProperty_IsRunning); /* (late, from the ended queue) */
  read_for(&r, 120, 0);
  CHECK(get(&g_made) == 2 && get(&g_bad_running) == bad, "an ended queue's late callback is ignored and never reaches that queue (made %d)", get(&g_made));
  CHECK(r.err == 0 && r.gaps == 0, "named device: no sample lost or repeated (%ld samples, gaps %d)", r.samples, r.gaps);
  comma_audio_close(h);
}

/* (P1-1) A named device gone, or failing to bind, is never swapped for the built-in microphone. */
static void *plug_back(void *arg) {
  sleep_ms((int)(intptr_t)arg);
  pthread_mutex_lock(&g_mu);
  g_device_present = 1;
  pthread_mutex_unlock(&g_mu);
  return NULL;
}

static void test_named_device_gone(void) {
  const char *ways[] = {"unplugged", "fails to bind", "plugged back in time"};
  for (int w = 0; w < 3; w++) {
    reset();
    int h = comma_audio_open("USB Mic", 16000, 1);
    reader r = {.h = h};
    read_for(&r, 2000, 800);
    pthread_mutex_lock(&g_mu);
    if (w == 1) {
      g_bind_fail_left = 1000;
    } else {
      g_device_present = 0;
    }
    pthread_mutex_unlock(&g_mu);
    pthread_t pb;
    if (w == 2) pthread_create(&pb, NULL, plug_back, (void *)(intptr_t)120);
    queue_says(last_started(), 0);
    if (w == 2) {
      read_until_made(&r, 2, 1600);
      pthread_join(pb, NULL);
      CHECK(r.err == 0 && get(&g_made) == 2 && r.gaps == 0, "named device %s: recovered on it (made %d, err %d)", ways[w], get(&g_made), r.err);
    } else {
      read_for(&r, 3000, 0);
      CHECK(r.err == COMMA_AUDIO_UNAVAILABLE && get(&g_made) == 1 && get(&g_binds) == 1 + IN_REOPEN_TRIES,
            "named device %s: unavailable, no other device started (err %d, made %d, binds %d)", ways[w], r.err, get(&g_made), get(&g_binds));
    }
    comma_audio_close(h);
    CHECK(get(&g_live) == 0 && get(&g_disposed) == get(&g_creates), "named device %s: every queue made was disposed", ways[w]);
  }
  /* (an open whose named device is not there records from the default, as an open always did, and follows it) */
  reset();
  pthread_mutex_lock(&g_mu);
  g_device_present = 0;
  pthread_mutex_unlock(&g_mu);
  int h = comma_audio_open("Gone Mic", 16000, 1);
  reader r = {.h = h};
  read_for(&r, 2000, 400);
  default_changed();
  read_until_made(&r, 2, 400);
  CHECK(h > 0 && get(&g_made) == 2 && r.err == 0, "a named device absent at open: the default, followed (made %d)", get(&g_made));
  comma_audio_close(h);

  /* (a named device there at the open but failing to bind fails the open: it never records from the default) */
  reset();
  pthread_mutex_lock(&g_mu);
  g_bind_fail_left = 1;
  pthread_mutex_unlock(&g_mu);
  h = comma_audio_open("USB Mic", 16000, 1);
  CHECK(h == COMMA_AUDIO_UNAVAILABLE && get(&g_made) == 0 && get(&g_disposed) == get(&g_creates),
        "a named device failing to bind at open: the open fails as unavailable, nothing started (%d, made %d)", h, get(&g_made));
  if (h > 0) comma_audio_close(h);

  /* (two devices with one name: the one unplugged is never replaced by the other) */
  reset();
  pthread_mutex_lock(&g_mu);
  g_twin_present = 1;
  pthread_mutex_unlock(&g_mu);
  h = comma_audio_open("USB Mic", 16000, 1);
  r = (reader){.h = h};
  read_for(&r, 2000, 400);
  fake_q *a = last_started();
  pthread_mutex_lock(&g_mu);
  g_device_present = 0;
  pthread_mutex_unlock(&g_mu);
  queue_says(a, 0);
  read_for(&r, 3000, 0);
  int twin = 0;
  pthread_mutex_lock(&g_mu);
  for (int i = 0; i < g_nfakes; i++) twin += strcmp(g_fakes[i]->bound, "usb-B") == 0;
  pthread_mutex_unlock(&g_mu);
  CHECK(h > 0 && strcmp(a->bound, "usb-A") == 0 && r.err == COMMA_AUDIO_UNAVAILABLE && get(&g_made) == 1 && twin == 0,
        "two devices named alike, the bound one unplugged: unavailable, the other never bound (err %d, made %d, bound to the other %d)", r.err, get(&g_made), twin);
  comma_audio_close(h);
}

/* (P1-2) A stop or a default change while the stream opens is not lost. */
static void stop_while_opening(fake_q *q) { queue_says(q, 0); }
static void change_while_opening(fake_q *q) {
  (void)q;
  default_changed();
}

static void test_opening_window(void) {
  for (int w = 0; w < 2; w++) {
    reset();
    pthread_mutex_lock(&g_mu);
    g_start_hook = w == 0 ? stop_while_opening : change_while_opening;
    pthread_mutex_unlock(&g_mu);
    int h = comma_audio_open(w == 0 ? "USB Mic" : "", 16000, 1);
    reader r = {.h = h};
    read_until_made(&r, 2, 800);
    CHECK(h > 0 && get(&g_made) == 2 && r.err == 0 && r.gaps == 0, "%s while opening: a new queue at the first read (made %d)",
          w == 0 ? "a stop" : "a default change", get(&g_made));
    comma_audio_close(h);
  }
}

/* (P1-3) A failed listener or buffer rolls the queue back and is retried; the default listener's failure is retried. */
static void test_rollback(void) {
  const char *ways[] = {"the listener", "a buffer"};
  for (int w = 0; w < 2; w++) {
    reset();
    int h = comma_audio_open("", 16000, 1);
    reader r = {.h = h};
    read_for(&r, 2000, 400);
    pthread_mutex_lock(&g_mu);
    if (w == 0) {
      g_listen_fail_left = 2;
    } else {
      g_prime_fail_left = 2;
    }
    pthread_mutex_unlock(&g_mu);
    default_changed();
    read_until_made(&r, 2, 800);
    CHECK(r.err == 0 && get(&g_made) == 2 && get(&g_creates) == 4, "%s failing twice: rolled back, then made (creates %d, made %d)", ways[w], get(&g_creates), get(&g_made));
    comma_audio_close(h);
    int listening = 0;
    pthread_mutex_lock(&g_mu);
    for (int i = 0; i < g_nfakes; i++) listening += __atomic_load_n(&g_fakes[i]->listening, __ATOMIC_SEQ_CST);
    pthread_mutex_unlock(&g_mu);
    CHECK(get(&g_disposed) == get(&g_creates) && listening == 0, "%s: every queue disposed, no listener left", ways[w]);
  }
}

/* (P1-4) Successes spend no failure budget; a new route during the last failure is tried; wake-ups never cut a backoff. */
static OSStatus routes_during_successes(int n) {
  if (n >= 2 && n <= 5) default_changed(); /* (four makings that succeed, each with a new route arriving) */
  if (n == 6) return kAudioHardwareUnspecifiedError;
  return noErr;
}
static OSStatus route_during_last_failure(int n) {
  if (n == 2 + IN_REOPEN_TRIES - 1) default_changed();
  return n >= 2 && n < 2 + IN_REOPEN_TRIES ? kAudioHardwareUnspecifiedError : noErr;
}
static int g_route_b; /* (atomic) the second route came */
static OSStatus a_fails_then_b_once(int n) {
  if (n >= 2 && n <= 5) return kAudioHardwareUnspecifiedError; /* (route A: four failures) */
  if (n == 6) return __atomic_load_n(&g_route_b, __ATOMIC_SEQ_CST) ? kAudioHardwareUnspecifiedError : noErr; /* (B: once) */
  return noErr;
}
/* (route B marked while the reader waits in the fourth failure's backoff: its `mu` is free only in that wait once the
 * fourth failure is counted) */
static void *route_b_in_fourth_backoff(void *arg) {
  comma_stream *s = (comma_stream *)arg;
  int64_t until = now_ms() + 3000;
  while (now_ms() < until) {
    pthread_mutex_lock(&s->mu);
    int in_backoff = s->consec_fails == 4 && get(&g_creates) == 5;
    if (in_backoff) {
      __atomic_store_n(&g_route_b, 1, __ATOMIC_SEQ_CST);
      in_mark_route_locked(s);
    }
    pthread_mutex_unlock(&s->mu);
    if (in_backoff) return NULL;
    usleep(100);
  }
  return NULL;
}
static int g_storm;
static void *storm(void *arg) {
  comma_stream *s = (comma_stream *)arg;
  while (!__atomic_load_n(&g_storm, __ATOMIC_SEQ_CST)) {
    pthread_mutex_lock(&s->mu);
    pthread_cond_broadcast(&s->cv);
    pthread_mutex_unlock(&s->mu);
    usleep(100);
  }
  return NULL;
}

static void test_budget(void) {
  reset();
  int h = comma_audio_open("", 16000, 1);
  reader r = {.h = h};
  read_for(&r, 2000, 400);
  pthread_mutex_lock(&g_mu);
  g_create_hook = routes_during_successes;
  pthread_mutex_unlock(&g_mu);
  default_changed();
  read_until_made(&r, 6, 800);
  CHECK(r.err == 0 && get(&g_made) == 6, "four successes each marked again, then one failure: recovered (made %d, err %d)", get(&g_made), r.err);
  comma_audio_close(h);

  reset();
  h = comma_audio_open("", 16000, 1);
  r = (reader){.h = h};
  read_for(&r, 2000, 400);
  pthread_mutex_lock(&g_mu);
  g_create_hook = route_during_last_failure;
  pthread_mutex_unlock(&g_mu);
  default_changed();
  read_until_made(&r, 2, 800);
  CHECK(r.err == 0 && get(&g_made) == 2, "a new route during the last failure is tried, not failed (made %d, err %d)", get(&g_made), r.err);
  comma_audio_close(h);

  reset();
  __atomic_store_n(&g_route_b, 0, __ATOMIC_SEQ_CST);
  h = comma_audio_open("", 16000, 1);
  r = (reader){.h = h};
  read_for(&r, 2000, 400);
  pthread_mutex_lock(&g_mu);
  g_create_hook = a_fails_then_b_once;
  pthread_mutex_unlock(&g_mu);
  pthread_t rb;
  pthread_create(&rb, NULL, route_b_in_fourth_backoff, in_slots[h].st);
  default_changed();
  read_until_made(&r, 2, 800);
  pthread_join(rb, NULL);
  CHECK(__atomic_load_n(&g_route_b, __ATOMIC_SEQ_CST) && r.err == 0 && r.gaps == 0 && get(&g_made) == 2 && get(&g_creates) == 7,
        "route A failing four times, B coming in the fourth backoff and failing once: B recovers (creates %d, made %d, err %d, gaps %d)",
        get(&g_creates), get(&g_made), r.err, r.gaps);
  comma_audio_close(h);

  reset();
  h = comma_audio_open("", 16000, 1);
  r = (reader){.h = h};
  read_for(&r, 2000, 400);
  pthread_mutex_lock(&g_mu);
  g_fail_left = 3;
  g_fail_status = kAudioHardwareUnspecifiedError;
  pthread_mutex_unlock(&g_mu);
  __atomic_store_n(&g_storm, 0, __ATOMIC_SEQ_CST);
  pthread_t st;
  pthread_create(&st, NULL, storm, in_slots[h].st);
  int64_t t0 = now_ms();
  default_changed();
  int64_t until = now_ms() + 3000;
  while (get(&g_made) < 2 && now_ms() < until && !r.err) read_for(&r, 5, 0);
  int64_t took = now_ms() - t0;
  __atomic_store_n(&g_storm, 1, __ATOMIC_SEQ_CST);
  pthread_join(st, NULL);
  CHECK(r.err == 0 && get(&g_made) == 2 && took >= 3 * IN_REOPEN_BACKOFF_MS, "a storm of wake-ups: three full backoffs kept (%lld ms, made %d)", (long long)took, get(&g_made));
  comma_audio_close(h);
}

static void test_transient_failure(void) {
  reset();
  int h = comma_audio_open("", 16000, 1);
  reader r = {.h = h};
  read_for(&r, 2000, 800);
  pthread_mutex_lock(&g_mu);
  g_fail_left = 2;
  g_fail_status = kAudioHardwareUnspecifiedError;
  pthread_mutex_unlock(&g_mu);
  default_changed();
  read_until_made(&r, 2, 1600);
  CHECK(get(&g_creates) == 4 && get(&g_made) == 2, "two failed makings then a good one (tries %d, made %d)", get(&g_creates), get(&g_made));
  CHECK(r.err == 0 && r.gaps == 0, "recovered: %ld samples, none lost (gaps %d, err %d)", r.samples, r.gaps, r.err);
  comma_audio_close(h);
}

static void test_permanent_failure(OSStatus why, int want, const char *name) {
  reset();
  unsigned seq0 = __atomic_load_n(&g_seq, __ATOMIC_SEQ_CST);
  int h = comma_audio_open("", 16000, 1);
  reader r = {.h = h};
  read_for(&r, 2000, 800);
  sleep_ms(40);
  pthread_mutex_lock(&g_mu);
  g_fail_left = 1000;
  g_fail_status = why;
  pthread_mutex_unlock(&g_mu);
  int64_t t0 = now_ms();
  default_changed();
  read_for(&r, 3000, 0);
  int64_t took = now_ms() - t0;
  unsigned pushed = __atomic_load_n(&g_seq, __ATOMIC_SEQ_CST) - seq0; /* (frozen: no queue runs) */
  CHECK(r.err == want, "%s: the read fails as %d (got %d) after %lld ms", name, want, r.err, (long long)took);
  CHECK(r.samples == (long)pushed && r.gaps == 0 && r.last == ((pushed + seq0 - 1) & 0x7fff),
        "%s: every one of the %u samples pushed was read before it, the last included (read %ld, gaps %d)", name, pushed, r.samples, r.gaps);
  CHECK(get(&g_creates) == 1 + IN_REOPEN_TRIES && took < 1000, "%s: %d tries in %lld ms", name, get(&g_creates) - 1, (long long)took);
  short buf[16];
  CHECK(comma_audio_read(h, buf, 16, 20) == want, "%s: and again on the next read", name);
  comma_audio_close(h);
  CHECK(get(&g_live) == 0, "%s: closed with no queue", name);
}

/* (P2-1) Two readers of one handle across changes share one ring: together they read every sample once. */
typedef struct {
  int h;
  long samples;
  int err;
} pair_reader;
static void *pair_read(void *arg) {
  pair_reader *p = (pair_reader *)arg;
  short buf[300];
  for (;;) {
    int got = comma_audio_read(p->h, buf, 300, 10);
    if (got < 0) {
      p->err = got;
      return NULL;
    }
    p->samples += got;
  }
}

static void test_two_readers(void) {
  reset();
  unsigned seq0 = __atomic_load_n(&g_seq, __ATOMIC_SEQ_CST);
  int h = comma_audio_open("", 16000, 1);
  pair_reader a = {.h = h}, b = {.h = h};
  pthread_t ta, tb;
  pthread_create(&ta, NULL, pair_read, &a);
  pthread_create(&tb, NULL, pair_read, &b);
  for (int i = 0; i < 6; i++) {
    sleep_ms(30);
    default_changed();
    if (i % 2) queue_says(last_started(), 0);
  }
  sleep_ms(60);
  pthread_mutex_lock(&g_mu);
  g_fail_left = 1000;
  g_fail_status = kAudioHardwareBadDeviceError;
  pthread_mutex_unlock(&g_mu);
  default_changed();
  pthread_join(ta, NULL);
  pthread_join(tb, NULL);
  unsigned pushed = __atomic_load_n(&g_seq, __ATOMIC_SEQ_CST) - seq0;
  CHECK(a.err == COMMA_AUDIO_UNAVAILABLE && b.err == COMMA_AUDIO_UNAVAILABLE && a.samples + b.samples == (long)pushed && get(&g_max_live) == 1,
        "two readers: one queue at a time (%d made), %ld + %ld of %u samples, both told unavailable", get(&g_made), a.samples, b.samples, pushed);
  comma_audio_close(h);
}

/* --- close against changes ------------------------------------------------------------------------------------------ */

static int g_race_stop;
static void *race_reader(void *arg) {
  int h = (int)(intptr_t)arg;
  short buf[512];
  for (;;) {
    int got = comma_audio_read(h, buf, 512, 5);
    if (got < 0) return (void *)(intptr_t)got;
  }
}
static void *race_marker(void *arg) {
  (void)arg;
  unsigned n = 0;
  while (!__atomic_load_n(&g_race_stop, __ATOMIC_SEQ_CST)) {
    default_changed();
    fake_q *q = last_started();
    if (q && (n++ % 3) == 0) queue_says(q, 0);
    usleep(200 + (n % 7) * 100);
  }
  return NULL;
}

static void test_close_race(void) {
  reset();
  int deadlocks = 0, bad = 0;
  for (int round = 0; round < 40; round++) {
    pthread_mutex_lock(&g_mu);
    g_make_delay_ms = round % 4;
    g_fail_left = 0; /* (a round's failures left unused never fail the next round's open) */
    g_fail_status = kAudioHardwareUnspecifiedError;
    pthread_mutex_unlock(&g_mu);
    int h = comma_audio_open("", 16000, round % 2 ? 2 : 1);
    if (h <= 0) {
      printf("     round %d: open failed %d\n", round, h);
      bad++;
      continue;
    }
    pthread_mutex_lock(&g_mu);
    g_fail_left = round % 5 == 0 ? 2 : 0;
    pthread_mutex_unlock(&g_mu);
    __atomic_store_n(&g_race_stop, 0, __ATOMIC_SEQ_CST);
    pthread_t rd, mk;
    pthread_create(&rd, NULL, race_reader, (void *)(intptr_t)h);
    pthread_create(&mk, NULL, race_marker, NULL);
    sleep_ms(5 + (round * 7) % 30);
    int64_t t0 = now_ms();
    comma_audio_close(h);
    void *rv = NULL;
    pthread_join(rd, &rv);
    if (now_ms() - t0 > 2000) deadlocks++;
    sleep_ms(3); /* (changes keep coming after the close: stale tokens, a free slot) */
    __atomic_store_n(&g_race_stop, 1, __ATOMIC_SEQ_CST);
    pthread_join(mk, NULL);
    if ((int)(intptr_t)rv != COMMA_AUDIO_FAILED) {
      printf("     round %d: the reader ended with %d\n", round, (int)(intptr_t)rv);
      bad++;
    }
  }
  CHECK(deadlocks == 0 && bad == 0, "close against changes, 40 rounds: no deadlock (%d slow), every reader ended (%d bad)", deadlocks, bad);
  CHECK(get(&g_live) == 0 && get(&g_made) == get(&g_ends),
        "every queue made was ended (made %d, ended %d, live %d)", get(&g_made), get(&g_ends), get(&g_live));
}

int main(void) {
  alarm(120);
  unsetenv("COMMA_AUDIO_NONE");
  in_ops.create = fake_create;
  in_ops.uid = fake_uid;
  in_ops.bind = fake_bind;
  in_ops.prime = fake_prime;
  in_ops.listen = fake_listen;
  in_ops.unlisten = fake_unlisten;
  in_ops.start = fake_start;
  in_ops.dispose = fake_dispose;
  in_ops.running = fake_running;
  in_ops.listen_default = fake_listen_default;
  g_ld_fail_left = 1;
  test_default_change();
  CHECK(get(&g_ld_calls) == 1 && !in_default_listening, "the default listener's registration failed once");
  test_named_device();
  CHECK(get(&g_ld_calls) == 2 && in_default_listening, "the next open registered it");
  test_named_device_gone();
  CHECK(get(&g_ld_calls) == 2, "and never again");
  test_opening_window();
  test_rollback();
  test_budget();
  test_transient_failure();
  test_permanent_failure(kAudioQueueErr_Permissions, COMMA_AUDIO_DENIED, "permission withdrawn");
  test_permanent_failure(kAudioHardwareBadDeviceError, COMMA_AUDIO_UNAVAILABLE, "no input device left");
  test_two_readers();
  test_close_race();
  CHECK(g_bad_running == 0, "no running state was ever asked of a disposed queue, no listener removed with another's token (%d)", g_bad_running);
  for (int i = 0; i < g_nfakes; i++) free(g_fakes[i]);
  printf(g_failed ? "FAILED: %d\n" : "all passed\n", g_failed);
  return g_failed ? 1 : 0;
}
