/* Linux: PulseAudio's simple API (libpulse-simple.so.0, which PipeWire's pulse server answers too), loaded at run time
 * so the program starts and runs without it: then the microphone is unavailable, said, never faked.
 *
 * A simple stream's read blocks until its chunk is there, with no timeout of its own, and a source that stops giving
 * (suspended, unplugged) would hold it for good. So a thread of the stream's own reads (20 ms fragments: the server is
 * asked for them, pa_buffer_attr's fragsize) into a ring the caller drains with a timeout, and closing never waits on
 * that thread: it is told to end, and the thread frees the stream itself once its read returns. */
#include "audio_common.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <time.h>

/* (PulseAudio's own declarations, of the few calls used: pulse/simple.h, pulse/sample.h, pulse/def.h) */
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

#define COMMA_PA_SAMPLE_S16LE 3
#define COMMA_PA_STREAM_RECORD 2
#define COMMA_PA_ERR_ACCESS 1

typedef void *(*pa_simple_new_fn)(const char *, const char *, int, const char *, const char *, const comma_pa_sample_spec *, const void *, const comma_pa_buffer_attr *, int *);
typedef int (*pa_simple_read_fn)(void *, void *, size_t, int *);
typedef void (*pa_simple_free_fn)(void *);

static void *pa_lib;
static pa_simple_new_fn pa_new;
static pa_simple_read_fn pa_read;
static pa_simple_free_fn pa_free;
static pthread_mutex_t load_mu = PTHREAD_MUTEX_INITIALIZER;

#define COMMA_AUDIO_MAX 8

typedef struct {
  void *s;
  int rate;
  int channels;
  short *ring;
  size_t cap, head, count;
  int ending; /* the caller closed it: the reader frees it */
  int failed; /* a read failed: the caller is told */
  pthread_mutex_t mu;
  pthread_cond_t cv;
} comma_stream;

/* (the open streams by handle; a closed one's slot is free at once, its stream the reader's to free) */
static comma_stream *streams[COMMA_AUDIO_MAX + 1];

static int load(void) {
  pthread_mutex_lock(&load_mu);
  int ok = 1;
  if (!pa_lib) {
    ok = 0;
    if (!getenv("COMMA_AUDIO_NONE")) {
      pa_lib = dlopen("libpulse-simple.so.0", RTLD_NOW | RTLD_LOCAL);
      if (pa_lib) {
        pa_new = (pa_simple_new_fn)dlsym(pa_lib, "pa_simple_new");
        pa_read = (pa_simple_read_fn)dlsym(pa_lib, "pa_simple_read");
        pa_free = (pa_simple_free_fn)dlsym(pa_lib, "pa_simple_free");
        if (pa_new && pa_read && pa_free) {
          ok = 1;
        } else {
          dlclose(pa_lib);
          pa_lib = NULL;
        }
      }
    }
  }
  pthread_mutex_unlock(&load_mu);
  return ok;
}

static void release(comma_stream *st) {
  pa_free(st->s);
  pthread_mutex_destroy(&st->mu);
  pthread_cond_destroy(&st->cv);
  free(st->ring);
  free(st);
}

static void *reader(void *arg) {
  comma_stream *st = (comma_stream *)arg;
  size_t frag = (size_t)(st->rate / 50) * (size_t)st->channels;
  short *buf = (short *)malloc(frag * sizeof(short));
  for (;;) {
    pthread_mutex_lock(&st->mu);
    int ending = st->ending;
    pthread_mutex_unlock(&st->mu);
    if (ending || !buf) break;
    int err = 0;
    int r = pa_read(st->s, buf, frag * sizeof(short), &err);
    pthread_mutex_lock(&st->mu);
    if (r < 0) {
      st->failed = 1;
      pthread_cond_signal(&st->cv);
      pthread_mutex_unlock(&st->mu);
      break;
    }
    for (size_t i = 0; i < frag; i++) {
      if (st->count == st->cap) {
        /* (the reader of the ring fell behind: the oldest goes) */
        st->head = (st->head + 1) % st->cap;
        st->count--;
      }
      st->ring[(st->head + st->count) % st->cap] = buf[i];
      st->count++;
    }
    pthread_cond_signal(&st->cv);
    pthread_mutex_unlock(&st->mu);
  }
  free(buf);
  /* (closed meanwhile, or failed: wait for the close, then free it here, never on the caller's thread) */
  pthread_mutex_lock(&st->mu);
  while (!st->ending) pthread_cond_wait(&st->cv, &st->mu);
  pthread_mutex_unlock(&st->mu);
  release(st);
  return NULL;
}

int comma_audio_open(const char *device, int rate, int channels) {
  if (!load()) return COMMA_AUDIO_UNAVAILABLE;
  int h = 0;
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (!streams[i]) {
      h = i;
      break;
    }
  }
  if (!h) return COMMA_AUDIO_FAILED;
  comma_pa_sample_spec spec;
  spec.format = COMMA_PA_SAMPLE_S16LE;
  spec.rate = (uint32_t)(rate > 0 ? rate : 48000);
  spec.channels = (uint8_t)(channels > 0 && channels <= 2 ? channels : 1);
  comma_pa_buffer_attr attr;
  attr.maxlength = (uint32_t)-1;
  attr.tlength = (uint32_t)-1;
  attr.prebuf = (uint32_t)-1;
  attr.minreq = (uint32_t)-1;
  attr.fragsize = (spec.rate / 50) * spec.channels * (uint32_t)sizeof(short); /* 20 ms */
  int err = 0;
  const char *dev = (device && device[0] && strcmp(device, "default") != 0) ? device : NULL;
  void *s = pa_new(NULL, "Comma", COMMA_PA_STREAM_RECORD, dev, "Comma recording", &spec, NULL, &attr, &err);
  if (!s) return err == COMMA_PA_ERR_ACCESS ? COMMA_AUDIO_DENIED : COMMA_AUDIO_UNAVAILABLE;
  comma_stream *st = (comma_stream *)calloc(1, sizeof(comma_stream));
  if (!st) {
    pa_free(s);
    return COMMA_AUDIO_FAILED;
  }
  st->s = s;
  st->rate = (int)spec.rate;
  st->channels = spec.channels;
  st->cap = (size_t)st->rate * (size_t)st->channels * COMMA_AUDIO_RING_SECONDS;
  st->ring = (short *)malloc(st->cap * sizeof(short));
  pthread_mutex_init(&st->mu, NULL);
  pthread_cond_init(&st->cv, NULL);
  pthread_t t;
  if (!st->ring || pthread_create(&t, NULL, reader, st) != 0) {
    release(st);
    return COMMA_AUDIO_FAILED;
  }
  pthread_detach(t);
  streams[h] = st;
  return h;
}

int comma_audio_read(int h, short *out, int max_frames, int timeout_ms) {
  if (h <= 0 || h > COMMA_AUDIO_MAX || !streams[h] || max_frames <= 0) return COMMA_AUDIO_FAILED;
  comma_stream *st = streams[h];
  size_t want = (size_t)max_frames * (size_t)st->channels;
  pthread_mutex_lock(&st->mu);
  if (st->count < (size_t)st->channels && !st->failed && timeout_ms > 0) {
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
  if (st->failed && st->count == 0) {
    pthread_mutex_unlock(&st->mu);
    return COMMA_AUDIO_FAILED;
  }
  size_t take = st->count < want ? st->count : want;
  take -= take % (size_t)st->channels;
  for (size_t i = 0; i < take; i++) {
    out[i] = st->ring[(st->head + i) % st->cap];
  }
  st->head = (st->head + take) % st->cap;
  st->count -= take;
  pthread_mutex_unlock(&st->mu);
  return (int)(take / (size_t)st->channels);
}

int comma_audio_rate(int h) { return (h > 0 && h <= COMMA_AUDIO_MAX && streams[h]) ? streams[h]->rate : 0; }

int comma_audio_channels(int h) { return (h > 0 && h <= COMMA_AUDIO_MAX && streams[h]) ? streams[h]->channels : 0; }

void comma_audio_close(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX || !streams[h]) return;
  comma_stream *st = streams[h];
  streams[h] = NULL;
  /* (never waits on the reader: it frees the stream once its read returns) */
  pthread_mutex_lock(&st->mu);
  st->ending = 1;
  pthread_cond_broadcast(&st->cv);
  pthread_mutex_unlock(&st->mu);
}

char *comma_audio_devices(long long *len) {
  /* (the simple API names no devices: the server's default input is the one, where there is a server) */
  return comma_audio_dup(load() ? "default" : "", len);
}

void comma_audio_free(void *p) { free(p); }
