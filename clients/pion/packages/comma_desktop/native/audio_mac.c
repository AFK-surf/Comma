/* macOS:
 * - Microphone input: AudioQueue input on the queue's own thread, its buffers copied into a ring the reader drains.
 * - System audio loopback: CoreAudio Process Tap (macOS 14.2+ `CATapDescription` + `AudioHardwareCreateProcessTap` +
 *   private Aggregate Device + IOProc), excluding this app's own PID, resolved dynamically so older SDKs still compile.
 * - OS meeting presence: CoreAudio Process Object List (`kAudioHardwarePropertyProcessObjectList` +
 *   `kAudioProcessPropertyIsRunningInput`) reporting processes currently holding an active microphone input.
 * - Speaker output: AudioQueue output (`comma_audio_out_*`) with sample-time span tracking.
 * - Route changes: a microphone queue whose default input device changes or whose queue stops by itself (device gone)
 *   is made anew by its next `comma_audio_read`, on the same handle and ring; the listeners only mark it.
 * Slot allocation and close lifetime are protected by module-level mutexes + reference counts so concurrent meeting
 * recording (`audio_host.pion`) and voice calls (`voice_call_host.pion`) never collide on handle slots or race close
 * against in-flight read/write. */
#include "audio_common.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <time.h>
#include <unistd.h>

#define COMMA_AUDIO_MAX 16
#define COMMA_AUDIO_BUFFERS 3
#define SLOT_FREE 0
#define SLOT_OPENING 1
#define SLOT_READY 2
#define SLOT_CLOSING 3

/* CoreAudio 14.0+ process/tap 4CC property selectors (use SDK constants where defined; fallback constants for older SDKs). */
#ifdef kAudioHardwarePropertyProcessObjectList
#define COMMA_CA_PROP_PROCESS_LIST kAudioHardwarePropertyProcessObjectList
#else
#define COMMA_CA_PROP_PROCESS_LIST 0x70727323u       /* 'prs#' */
#endif
#ifdef kAudioHardwarePropertyTranslatePIDToProcessObject
#define COMMA_CA_PROP_TRANSLATE_PID kAudioHardwarePropertyTranslatePIDToProcessObject
#else
#define COMMA_CA_PROP_TRANSLATE_PID 0x69643270u      /* 'id2p' */
#endif
#ifdef kAudioProcessPropertyPID
#define COMMA_CA_PROP_PROC_PID kAudioProcessPropertyPID
#else
#define COMMA_CA_PROP_PROC_PID 0x70706964u           /* 'ppid' */
#endif
#ifdef kAudioProcessPropertyBundleID
#define COMMA_CA_PROP_PROC_BUNDLE_ID kAudioProcessPropertyBundleID
#else
#define COMMA_CA_PROP_PROC_BUNDLE_ID 0x70626964u     /* 'pbid' */
#endif
#ifdef kAudioProcessPropertyIsRunningInput
#define COMMA_CA_PROP_PROC_RUNNING_INPUT kAudioProcessPropertyIsRunningInput
#else
#define COMMA_CA_PROP_PROC_RUNNING_INPUT 0x70697269u /* 'piri' */
#endif
#ifdef kAudioTapPropertyUID
#define COMMA_CA_PROP_TAP_UID kAudioTapPropertyUID
#else
#define COMMA_CA_PROP_TAP_UID 0x74756964u            /* 'tuid' */
#endif
#ifdef kAudioTapPropertyFormat
#define COMMA_CA_PROP_TAP_FORMAT kAudioTapPropertyFormat
#else
#define COMMA_CA_PROP_TAP_FORMAT 0x74666D74u         /* 'tfmt' */
#endif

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

/* Resolve this process's CoreAudio AudioObjectID so the global tap excludes Comma's own audio.
 * Returns 1 if resolved (self_obj != kAudioObjectUnknown), 0 if process has no CoreAudio object yet,
 * or -1 on CoreAudio query error. */
static int find_self_process_object(pid_t self_pid, AudioObjectID *out_obj) {
  *out_obj = kAudioObjectUnknown;
  AudioObjectID obj = kAudioObjectUnknown;
  AudioObjectPropertyAddress trans = {COMMA_CA_PROP_TRANSLATE_PID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  UInt32 trans_sz = sizeof(obj);
  OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &trans, sizeof(self_pid), &self_pid, &trans_sz, &obj);
  if (st == noErr && obj != kAudioObjectUnknown) {
    *out_obj = obj;
    return 1;
  }
  /* Fallback: scan kAudioHardwarePropertyProcessObjectList matching kAudioProcessPropertyPID. */
  AudioObjectPropertyAddress list_addr = {COMMA_CA_PROP_PROCESS_LIST, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  OSStatus lst = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &list_addr, 0, NULL, &size);
  if (lst != noErr) return (st == noErr) ? 0 : -1;
  if (size == 0) return (st == noErr) ? 0 : -1;
  AudioObjectID *objs = (AudioObjectID *)malloc(size);
  if (!objs) return -1;
  int found = 0;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &list_addr, 0, NULL, &size, objs) == noErr) {
    UInt32 n = size / sizeof(AudioObjectID);
    for (UInt32 i = 0; i < n; i++) {
      pid_t p = 0;
      UInt32 psz = sizeof(p);
      AudioObjectPropertyAddress pid_addr = {COMMA_CA_PROP_PROC_PID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
      if (AudioObjectGetPropertyData(objs[i], &pid_addr, 0, NULL, &psz, &p) == noErr && p == self_pid) {
        *out_obj = objs[i];
        found = 1;
        break;
      }
    }
  } else if (st != noErr) {
    found = -1;
  }
  free(objs);
  return found;
}

typedef OSStatus (*comma_create_tap_fn)(id, AudioObjectID *);
typedef OSStatus (*comma_destroy_tap_fn)(AudioObjectID);

typedef struct {
  AudioQueueRef queue;
  int is_tap;
  AudioObjectID tap_id;
  AudioObjectID agg_id;
  AudioDeviceIOProcID io_proc;
  int tap_sample_fmt; /* 1 = float32 LE, 2 = int16 LE, 3 = int32 LE */
  int tap_non_interleaved;
  int tap_in_channels;
  int rate;
  int channels;
  short *ring;
  size_t cap; /* samples */
  size_t head, count;
  int ending;
  pthread_mutex_t mu;
  pthread_cond_t cv;
  /* (microphone only) Its slot and device; under `mu`: `qtok`, the current queue's listener token (slot and a
   * process-wide count); `route_dirty`, a new queue wanted, `route_seq` counting the routes that asked for one;
   * `check_running`, the queue's running state changed; `reconfig_err`, the remaking failed for good. `reconfig_mu`
   * lets one reader remake it at a time, and guards `consec_fails`, the failed makings in a row for the route
   * `fail_seq`. `bound_uid`, the named device's UID its open bound, is the only device its queues are bound to. */
  int h;
  int follow_default;
  char device[256];
  CFStringRef bound_uid;
  uintptr_t qtok;
  int route_dirty;
  unsigned route_seq;
  int check_running;
  int reconfig_err;
  int consec_fails;
  unsigned fail_seq;
  pthread_mutex_t reconfig_mu;
} comma_stream;

typedef struct {
  int state;
  int refs;
  comma_stream *st;
} comma_in_slot;

static pthread_mutex_t in_table_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t in_table_cv = PTHREAD_COND_INITIALIZER;
static comma_in_slot in_slots[COMMA_AUDIO_MAX + 1];

static inline short comma_f32_to_i16(float x) {
  if (!(x == x)) return 0;
  if (x >= 1.0f) return 32767;
  if (x <= -1.0f) return -32768;
  float v = x >= 0.0f ? x * 32767.0f : x * 32768.0f;
  return (short)(v >= 0.0f ? (int)(v + 0.5f) : (int)(v - 0.5f));
}

static void ring_push_locked(comma_stream *s, short sample) {
  if (s->count == s->cap) {
    /* (the reader fell behind: the oldest goes) */
    s->head = (s->head + 1) % s->cap;
    s->count--;
  }
  s->ring[(s->head + s->count) % s->cap] = sample;
  s->count++;
}

static void in_push(comma_stream *s, const short *in, size_t samples) {
  pthread_mutex_lock(&s->mu);
  if (!s->ending) {
    for (size_t i = 0; i < samples; i++) {
      ring_push_locked(s, in[i]);
    }
    pthread_cond_signal(&s->cv);
  }
  pthread_mutex_unlock(&s->mu);
}

static void on_input(void *ctx, AudioQueueRef q, AudioQueueBufferRef buf, const AudioTimeStamp *t, UInt32 n, const AudioStreamPacketDescription *d) {
  (void)t;
  (void)n;
  (void)d;
  in_push((comma_stream *)ctx, (const short *)buf->mAudioData, buf->mAudioDataByteSize / sizeof(short));
  AudioQueueEnqueueBuffer(q, buf, 0, NULL);
}

/* Validates macOS process tap ASBD before creating aggregate device/IOProc.
 * Sets *out_fmt: 1 = float32 LE, 2 = int16 LE, 3 = int32 LE. Returns 1 if supported, 0 otherwise. */
static int validate_tap_asbd(const AudioStreamBasicDescription *asbd, int *out_fmt, int *out_non_interleaved) {
  if (!asbd || asbd->mFormatID != kAudioFormatLinearPCM) return 0;
  if (!(asbd->mSampleRate > 0.0) || asbd->mChannelsPerFrame == 0) return 0;
  if ((asbd->mFormatFlags & kAudioFormatFlagIsBigEndian) != 0) return 0;
  if (asbd->mFramesPerPacket != 1) return 0;
  int is_float = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
  int is_signed = (asbd->mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;
  int non_interleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
  int fmt = 0;
  UInt32 elem_bytes = 0;
  if (is_float && asbd->mBitsPerChannel == 32) {
    fmt = 1;
    elem_bytes = 4;
  } else if (!is_float && is_signed && asbd->mBitsPerChannel == 16) {
    fmt = 2;
    elem_bytes = 2;
  } else if (!is_float && is_signed && asbd->mBitsPerChannel == 32) {
    fmt = 3;
    elem_bytes = 4;
  } else {
    return 0;
  }
  UInt32 expected_bpf = non_interleaved ? elem_bytes : (elem_bytes * asbd->mChannelsPerFrame);
  if (asbd->mBytesPerFrame != expected_bpf || asbd->mBytesPerPacket != expected_bpf) return 0;
  *out_fmt = fmt;
  *out_non_interleaved = non_interleaved;
  return 1;
}

static inline short comma_i32_to_i16(int32_t x) {
  uint32_t hi16 = ((uint32_t)x) >> 16;
  return (hi16 >= 0x8000u) ? (short)((int32_t)hi16 - 0x10000) : (short)hi16;
}

static OSStatus on_tap_io(
    AudioObjectID dev,
    const AudioTimeStamp *now,
    const AudioBufferList *in_data,
    const AudioTimeStamp *in_time,
    AudioBufferList *out_data,
    const AudioTimeStamp *out_time,
    void *ctx) {
  (void)dev;
  (void)now;
  (void)in_time;
  (void)out_data;
  (void)out_time;
  comma_stream *s = (comma_stream *)ctx;
  if (!in_data || in_data->mNumberBuffers == 0 || !s || !s->ring) return noErr;
  size_t elem_bytes = (s->tap_sample_fmt == 2) ? sizeof(short) : sizeof(int32_t);
  pthread_mutex_lock(&s->mu);
  if (s->ending) {
    pthread_mutex_unlock(&s->mu);
    return noErr;
  }
  if (s->tap_non_interleaved && in_data->mNumberBuffers >= (UInt32)s->channels) {
    /* Validate EVERY accessed plane's mData and mDataByteSize so a shorter plane is never read out of bounds. */
    UInt32 used_planes = (s->channels == 1) ? in_data->mNumberBuffers : 2u;
    if (used_planes > (UInt32)s->tap_in_channels && s->tap_in_channels > 0) {
      used_planes = (UInt32)s->tap_in_channels;
    }
    if (used_planes == 0) {
      pthread_mutex_unlock(&s->mu);
      return noErr;
    }
    size_t frames = (size_t)-1;
    for (UInt32 p = 0; p < used_planes; p++) {
      if (!in_data->mBuffers[p].mData) {
        frames = 0;
        break;
      }
      size_t pf = in_data->mBuffers[p].mDataByteSize / elem_bytes;
      if (pf < frames) frames = pf;
    }
    if (frames > 0 && frames != (size_t)-1) {
      if (s->tap_sample_fmt == 1) {
        for (size_t f = 0; f < frames; f++) {
          if (s->channels == 1) {
            float acc = 0.0f;
            for (UInt32 p = 0; p < used_planes; p++) acc += ((const float *)in_data->mBuffers[p].mData)[f];
            ring_push_locked(s, comma_f32_to_i16(acc / (float)used_planes));
          } else {
            const float *c0 = (const float *)in_data->mBuffers[0].mData;
            const float *c1 = (const float *)in_data->mBuffers[1].mData;
            ring_push_locked(s, comma_f32_to_i16(c0[f]));
            ring_push_locked(s, comma_f32_to_i16(c1[f]));
          }
        }
      } else if (s->tap_sample_fmt == 2) {
        for (size_t f = 0; f < frames; f++) {
          if (s->channels == 1) {
            int acc = 0;
            for (UInt32 p = 0; p < used_planes; p++) acc += (int)((const short *)in_data->mBuffers[p].mData)[f];
            ring_push_locked(s, (short)(acc / (int)used_planes));
          } else {
            const short *c0 = (const short *)in_data->mBuffers[0].mData;
            const short *c1 = (const short *)in_data->mBuffers[1].mData;
            ring_push_locked(s, c0[f]);
            ring_push_locked(s, c1[f]);
          }
        }
      } else if (s->tap_sample_fmt == 3) {
        for (size_t f = 0; f < frames; f++) {
          if (s->channels == 1) {
            int64_t acc = 0;
            for (UInt32 p = 0; p < used_planes; p++) acc += (int64_t)comma_i32_to_i16(((const int32_t *)in_data->mBuffers[p].mData)[f]);
            ring_push_locked(s, (short)(acc / (int64_t)used_planes));
          } else {
            const int32_t *c0 = (const int32_t *)in_data->mBuffers[0].mData;
            const int32_t *c1 = (const int32_t *)in_data->mBuffers[1].mData;
            ring_push_locked(s, comma_i32_to_i16(c0[f]));
            ring_push_locked(s, comma_i32_to_i16(c1[f]));
          }
        }
      }
    }
  } else if (!s->tap_non_interleaved) {
    const AudioBuffer *b = &in_data->mBuffers[0];
    int in_ch = b->mNumberChannels > 0 ? (int)b->mNumberChannels : s->tap_in_channels;
    if (b->mData && in_ch > 0) {
      size_t frames = b->mDataByteSize / (elem_bytes * (size_t)in_ch);
      if (s->tap_sample_fmt == 1) {
        const float *in = (const float *)b->mData;
        for (size_t f = 0; f < frames; f++) {
          if (s->channels == 1) {
            float acc = 0.0f;
            for (int k = 0; k < in_ch; k++) acc += in[f * (size_t)in_ch + (size_t)k];
            ring_push_locked(s, comma_f32_to_i16(acc / (float)in_ch));
          } else {
            float l = in[f * (size_t)in_ch];
            float r = in_ch >= 2 ? in[f * (size_t)in_ch + 1] : l;
            ring_push_locked(s, comma_f32_to_i16(l));
            ring_push_locked(s, comma_f32_to_i16(r));
          }
        }
      } else if (s->tap_sample_fmt == 2) {
        const short *in = (const short *)b->mData;
        for (size_t f = 0; f < frames; f++) {
          if (s->channels == 1) {
            int acc = 0;
            for (int k = 0; k < in_ch; k++) acc += (int)in[f * (size_t)in_ch + (size_t)k];
            ring_push_locked(s, (short)(acc / in_ch));
          } else {
            short l = in[f * (size_t)in_ch];
            short r = in_ch >= 2 ? in[f * (size_t)in_ch + 1] : l;
            ring_push_locked(s, l);
            ring_push_locked(s, r);
          }
        }
      } else if (s->tap_sample_fmt == 3) {
        const int32_t *in = (const int32_t *)b->mData;
        for (size_t f = 0; f < frames; f++) {
          if (s->channels == 1) {
            int64_t acc = 0;
            for (int k = 0; k < in_ch; k++) acc += (int64_t)comma_i32_to_i16(in[f * (size_t)in_ch + (size_t)k]);
            ring_push_locked(s, (short)(acc / (int64_t)in_ch));
          } else {
            short l = comma_i32_to_i16(in[f * (size_t)in_ch]);
            short r = in_ch >= 2 ? comma_i32_to_i16(in[f * (size_t)in_ch + 1]) : l;
            ring_push_locked(s, l);
            ring_push_locked(s, r);
          }
        }
      }
    }
  }
  pthread_cond_signal(&s->cv);
  pthread_mutex_unlock(&s->mu);
  return noErr;
}

/* (the input device whose name is `name`: its UID, for the queue's current device) */
static CFStringRef device_uid(const char *name) {
  AudioObjectPropertyAddress all = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &all, 0, NULL, &size) != noErr || size == 0) return NULL;
  AudioDeviceID *ids = (AudioDeviceID *)malloc(size);
  if (!ids) return NULL;
  CFStringRef found = NULL;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &all, 0, NULL, &size, ids) == noErr) {
    UInt32 n = size / sizeof(AudioDeviceID);
    for (UInt32 i = 0; i < n && !found; i++) {
      AudioObjectPropertyAddress nm = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
      CFStringRef cf = NULL;
      UInt32 sz = sizeof(cf);
      if (AudioObjectGetPropertyData(ids[i], &nm, 0, NULL, &sz, &cf) != noErr || !cf) continue;
      char buf[256];
      if (CFStringGetCString(cf, buf, sizeof(buf), kCFStringEncodingUTF8) && strcmp(buf, name) == 0) {
        AudioObjectPropertyAddress ua = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        CFStringRef uid = NULL;
        UInt32 us = sizeof(uid);
        if (AudioObjectGetPropertyData(ids[i], &ua, 0, NULL, &us, &uid) == noErr) found = uid;
      }
      CFRelease(cf);
    }
  }
  free(ids);
  return found;
}

static comma_stream *in_acquire(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return NULL;
  pthread_mutex_lock(&in_table_mu);
  comma_stream *s = NULL;
  if (in_slots[h].state == SLOT_READY && in_slots[h].st) {
    in_slots[h].refs++;
    s = in_slots[h].st;
  }
  pthread_mutex_unlock(&in_table_mu);
  return s;
}

static void in_release(int h) {
  pthread_mutex_lock(&in_table_mu);
  if (in_slots[h].refs > 0) in_slots[h].refs--;
  if (in_slots[h].refs == 0 && in_slots[h].state == SLOT_CLOSING) {
    pthread_cond_broadcast(&in_table_cv);
  }
  pthread_mutex_unlock(&in_table_mu);
}

/* --- Microphone route changes ---------------------------------------------------------------------------------------
 * Two listeners only mark a stream and wake its reader: the system's default input device changed (one process-wide
 * listener, for the streams that follow the default: `route_dirty`), or a stream's own queue changed its running state
 * (`check_running`). Neither touches a queue: a queue's calls from a CoreAudio callback can deadlock on the HAL's lock,
 * and an old callback's queue may be gone. The reader (`comma_audio_read`, holding its reference so `close` waits)
 * asks its own queue whether it still runs and makes the queue anew on the same handle and ring. */
static uintptr_t in_tok_seq;
static unsigned in_default_gen;     /* (under in_table_mu) default input changes seen */
static int in_default_listening;    /* (under in_listen_mu) */
static pthread_mutex_t in_listen_mu = PTHREAD_MUTEX_INITIALIZER;

static OSStatus on_default_input(AudioObjectID obj, UInt32 n, const AudioObjectPropertyAddress *addrs, void *ctx);
static void on_queue_running(void *ctx, AudioQueueRef q, AudioQueuePropertyID id);

static OSStatus in_q_create(comma_stream *s, AudioQueueRef *out) {
  AudioStreamBasicDescription fmt;
  memset(&fmt, 0, sizeof(fmt));
  fmt.mSampleRate = s->rate;
  fmt.mFormatID = kAudioFormatLinearPCM;
  fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
  fmt.mChannelsPerFrame = (UInt32)s->channels;
  fmt.mBitsPerChannel = 16;
  fmt.mBytesPerFrame = (UInt32)(2 * s->channels);
  fmt.mFramesPerPacket = 1;
  fmt.mBytesPerPacket = fmt.mBytesPerFrame;
  return AudioQueueNewInput(&fmt, on_input, s, NULL, kCFRunLoopCommonModes, 0, out);
}

static OSStatus in_q_bind(AudioQueueRef q, CFStringRef uid) {
  return AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
}

static OSStatus in_q_prime(comma_stream *s, AudioQueueRef q) {
  UInt32 bytes = (UInt32)(s->rate / 50) * (UInt32)(2 * s->channels); /* 20 ms a buffer */
  for (int i = 0; i < COMMA_AUDIO_BUFFERS; i++) {
    AudioQueueBufferRef b = NULL;
    OSStatus st = AudioQueueAllocateBuffer(q, bytes, &b);
    if (st == noErr) st = AudioQueueEnqueueBuffer(q, b, 0, NULL);
    if (st != noErr) return st;
  }
  return noErr;
}

static OSStatus in_q_listen(AudioQueueRef q, uintptr_t tok) {
  return AudioQueueAddPropertyListener(q, kAudioQueueProperty_IsRunning, on_queue_running, (void *)tok);
}

static void in_q_unlisten(AudioQueueRef q, uintptr_t tok) {
  AudioQueueRemovePropertyListener(q, kAudioQueueProperty_IsRunning, on_queue_running, (void *)tok);
}

static OSStatus in_q_start(AudioQueueRef q) { return AudioQueueStart(q, NULL); }

static void in_q_dispose(AudioQueueRef q) {
  AudioQueueStop(q, true);
  AudioQueueDispose(q, true);
}

/* (1 running, 0 stopped, -1 not known) */
static int in_q_running(AudioQueueRef q) {
  UInt32 running = 0;
  UInt32 size = sizeof(running);
  if (AudioQueueGetProperty(q, kAudioQueueProperty_IsRunning, &running, &size) != noErr) return -1;
  return running != 0;
}

static OSStatus in_listen_default_real(void) {
  AudioObjectPropertyAddress a = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  return AudioObjectAddPropertyListener(kAudioObjectSystemObject, &a, on_default_input, NULL);
}

typedef struct {
  OSStatus (*create)(comma_stream *s, AudioQueueRef *out);
  CFStringRef (*uid)(const char *name);              /* the named device's UID, owned, or NULL if none has the name */
  OSStatus (*bind)(AudioQueueRef q, CFStringRef uid); /* that UID as the queue's device */
  OSStatus (*prime)(comma_stream *s, AudioQueueRef q);
  OSStatus (*listen)(AudioQueueRef q, uintptr_t tok);
  void (*unlisten)(AudioQueueRef q, uintptr_t tok);
  OSStatus (*start)(AudioQueueRef q);
  void (*dispose)(AudioQueueRef q);
  int (*running)(AudioQueueRef q);
  OSStatus (*listen_default)(void);
} in_queue_ops;
#ifdef COMMA_AUDIO_ROUTE_TEST
static in_queue_ops
#else
static const in_queue_ops
#endif
    in_ops = {in_q_create, device_uid, in_q_bind, in_q_prime, in_q_listen, in_q_unlisten, in_q_start, in_q_dispose, in_q_running, in_listen_default_real};

/* (a token for a stream's next queue: its slot in the low 5 bits; never one an earlier queue had) */
static uintptr_t in_next_tok(int h) {
  return (__atomic_add_fetch(&in_tok_seq, 1, __ATOMIC_RELAXED) << 5) | (uintptr_t)h;
}

/* (once per process, retried by the next open while it fails) */
static void in_listen_default(void) {
  pthread_mutex_lock(&in_listen_mu);
  if (!in_default_listening && in_ops.listen_default() == noErr) in_default_listening = 1;
  pthread_mutex_unlock(&in_listen_mu);
}

/* (under `s->mu`: a new route to follow) */
static void in_mark_route_locked(comma_stream *s) {
  if (s->ending) return;
  s->route_dirty = 1;
  s->route_seq++;
  pthread_cond_broadcast(&s->cv);
}

static OSStatus on_default_input(AudioObjectID obj, UInt32 n, const AudioObjectPropertyAddress *addrs, void *ctx) {
  (void)obj;
  (void)n;
  (void)addrs;
  (void)ctx;
  pthread_mutex_lock(&in_table_mu);
  in_default_gen++;
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    comma_stream *s = in_slots[i].st;
    if (in_slots[i].state == SLOT_READY && s && !s->is_tap && s->follow_default) {
      pthread_mutex_lock(&s->mu);
      in_mark_route_locked(s);
      pthread_mutex_unlock(&s->mu);
    }
  }
  pthread_mutex_unlock(&in_table_mu);
  return noErr;
}

static void on_queue_running(void *ctx, AudioQueueRef q, AudioQueuePropertyID id) {
  (void)q; /* (maybe an old queue's: never touched here) */
  if (id != kAudioQueueProperty_IsRunning) return;
  uintptr_t tok = (uintptr_t)ctx;
  int h = (int)(tok & 31u);
  if (h <= 0 || h > COMMA_AUDIO_MAX) return;
  pthread_mutex_lock(&in_table_mu);
  int state = in_slots[h].state;
  comma_stream *s = (state == SLOT_READY || state == SLOT_OPENING) ? in_slots[h].st : NULL;
  if (s && !s->is_tap) {
    pthread_mutex_lock(&s->mu);
    if (!s->ending && s->qtok == tok) {
      s->check_running = 1;
      pthread_cond_broadcast(&s->cv);
    }
    pthread_mutex_unlock(&s->mu);
  }
  pthread_mutex_unlock(&in_table_mu);
}

static void in_queue_end(AudioQueueRef q, uintptr_t tok) {
  in_ops.unlisten(q, tok);
  in_ops.dispose(q);
}

/* (a queue made, listened to and started for `tok`. A named device no device has at the open (`first`) is the default,
 * as an open always did, and followed. Otherwise its UID found at the open is kept, and every queue is bound to that
 * UID only: failing to bind fails the making, never falls back to another device, nor to another with the same name) */
static OSStatus in_queue_make(comma_stream *s, uintptr_t tok, int first, AudioQueueRef *out) {
  AudioQueueRef q = NULL;
  OSStatus st = in_ops.create(s, &q);
  if (st != noErr) return st;
  if (!s->follow_default && first) {
    CFStringRef uid = in_ops.uid(s->device);
    if (!uid) {
      pthread_mutex_lock(&s->mu);
      s->follow_default = 1;
      pthread_mutex_unlock(&s->mu);
    } else {
      st = in_ops.bind(q, uid);
      if (st == noErr) {
        s->bound_uid = uid; /* (released at close, or by the failed open) */
      } else {
        CFRelease(uid);
      }
    }
  } else if (!s->follow_default) {
    st = s->bound_uid ? in_ops.bind(q, s->bound_uid) : kAudioHardwareBadDeviceError;
  }
  if (st == noErr) st = in_ops.prime(s, q);
  if (st != noErr) {
    in_ops.dispose(q);
    return st;
  }
  st = in_ops.listen(q, tok);
  if (st != noErr) {
    in_ops.dispose(q);
    return st;
  }
  st = in_ops.start(q);
  if (st != noErr) {
    in_queue_end(q, tok);
    return st;
  }
  *out = q;
  return noErr;
}

#define IN_REOPEN_TRIES 5      /* failed makings in a row for one route before the stream fails */
#define IN_REOPEN_BACKOFF_MS 50
#define IN_REOPEN_ROUNDS 16    /* makings at most in one read; a route still marked waits for the next */

static int64_t in_mono_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

/* (under `s->mu`: wait out `ms` of backoff, a wake-up for nothing included, unless the stream ends or a new route comes) */
static void in_backoff_locked(comma_stream *s, unsigned seq, int ms) {
  int64_t until = in_mono_ms() + ms;
  for (;;) {
    int64_t left = until - in_mono_ms();
    if (left <= 0 || s->ending || s->route_seq != seq) return;
    struct timespec at;
    clock_gettime(CLOCK_REALTIME, &at);
    at.tv_sec += (time_t)(left / 1000);
    at.tv_nsec += (long)(left % 1000) * 1000000L;
    if (at.tv_nsec >= 1000000000L) {
      at.tv_sec += 1;
      at.tv_nsec -= 1000000000L;
    }
    pthread_cond_timedwait(&s->cv, &s->mu, &at);
  }
}

/* (the reader's: its queue asked whether it still runs, and a new queue for a marked stream, the ring and what it holds
 * kept; a route whose makings fail IN_REOPEN_TRIES times in a row, a backoff between, fails the stream with why) */
static void in_reopen(comma_stream *s) {
  pthread_mutex_lock(&s->reconfig_mu);
  pthread_mutex_lock(&s->mu);
  int check = s->check_running;
  s->check_running = 0;
  AudioQueueRef cur = s->queue;
  pthread_mutex_unlock(&s->mu);
  if (check && cur && in_ops.running(cur) != 1) {
    pthread_mutex_lock(&s->mu);
    in_mark_route_locked(s);
    pthread_mutex_unlock(&s->mu);
  }
  for (int rounds = 0; rounds < IN_REOPEN_ROUNDS; rounds++) {
    pthread_mutex_lock(&s->mu);
    if (s->ending || !s->route_dirty || s->reconfig_err) {
      pthread_mutex_unlock(&s->mu);
      break;
    }
    s->route_dirty = 0;
    unsigned seq = s->route_seq;
    if (seq != s->fail_seq) {
      s->consec_fails = 0; /* (a new route, come in a backoff, between rounds or between reads: its own budget) */
      s->fail_seq = seq;
    }
    AudioQueueRef old = s->queue;
    uintptr_t old_tok = s->qtok;
    s->queue = NULL;
    uintptr_t tok = in_next_tok(s->h);
    s->qtok = tok;
    pthread_mutex_unlock(&s->mu);
    if (old) in_queue_end(old, old_tok);
    AudioQueueRef q = NULL;
    OSStatus st = in_queue_make(s, tok, 0, &q);
    pthread_mutex_lock(&s->mu);
    if (st == noErr) {
      s->queue = q; /* (`close` ends it if it came meanwhile) */
      s->consec_fails = 0;
    } else if (s->route_seq != seq) {
      /* (a newer route came while this one failed: that one is tried, with its own budget) */
    } else if (++s->consec_fails >= IN_REOPEN_TRIES) {
      if (!s->ending) {
        s->reconfig_err = st == kAudioQueueErr_Permissions ? COMMA_AUDIO_DENIED : COMMA_AUDIO_UNAVAILABLE;
        pthread_cond_broadcast(&s->cv);
      }
    } else {
      s->route_dirty = 1;
      in_backoff_locked(s, seq, IN_REOPEN_BACKOFF_MS);
    }
    pthread_mutex_unlock(&s->mu);
  }
  pthread_mutex_unlock(&s->reconfig_mu);
}

int comma_audio_open(const char *device, int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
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
  if (!h) return COMMA_AUDIO_FAILED;

  comma_stream *s = (comma_stream *)calloc(1, sizeof(comma_stream));
  if (!s) {
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_FAILED;
  }
  s->rate = rate > 0 ? rate : 48000;
  s->channels = channels == 2 ? 2 : 1;
  s->h = h;
  s->follow_default = !(device && device[0] && strcmp(device, "default") != 0);
  if (!s->follow_default) snprintf(s->device, sizeof(s->device), "%s", device);
  s->cap = (size_t)s->rate * (size_t)s->channels * COMMA_AUDIO_RING_SECONDS;
  s->ring = (short *)malloc(s->cap * sizeof(short));
  if (!s->ring) {
    free(s);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_FAILED;
  }
  pthread_mutex_init(&s->mu, NULL);
  pthread_cond_init(&s->cv, NULL);
  pthread_mutex_init(&s->reconfig_mu, NULL);
  in_listen_default();
  /* (the slot holds the stream while it opens: its queue's stop is marked, and a default change is counted) */
  s->qtok = in_next_tok(h);
  pthread_mutex_lock(&in_table_mu);
  in_slots[h].st = s;
  unsigned gen = in_default_gen;
  pthread_mutex_unlock(&in_table_mu);
  OSStatus made = in_queue_make(s, s->qtok, 1, &s->queue);
  if (made != noErr) {
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].st = NULL;
    pthread_mutex_unlock(&in_table_mu);
    if (s->bound_uid) CFRelease(s->bound_uid);
    pthread_mutex_destroy(&s->mu);
    pthread_cond_destroy(&s->cv);
    pthread_mutex_destroy(&s->reconfig_mu);
    free(s->ring);
    free(s);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return made == kAudioQueueErr_Permissions ? COMMA_AUDIO_DENIED : COMMA_AUDIO_UNAVAILABLE;
  }
  pthread_mutex_lock(&in_table_mu);
  if (in_default_gen != gen) {
    pthread_mutex_lock(&s->mu);
    if (s->follow_default) in_mark_route_locked(s);
    pthread_mutex_unlock(&s->mu);
  }
  in_slots[h].state = SLOT_READY;
  pthread_mutex_unlock(&in_table_mu);
  return h;
}

/* macOS's answer for "System Audio Recording Only" (TCC kTCCServiceAudioCapture), read without asking: the process
 * tap needs this grant, Screen Recording does not give it, and a tap without it gives no error, only silence (and the
 * default microphone's frames). No public call reads it: TCC's `TCCAccessPreflight` answers 0 granted, 1 denied,
 * 2 it would ask (the Electron app's notification_authorization.mm reads it the same way). */
typedef int (*comma_tcc_preflight_fn)(CFStringRef, CFDictionaryRef);

/* (set only by audio_mac_access_test.c, which includes this file: the system's answer without the machine's own) */
static comma_tcc_preflight_fn comma_tcc_preflight_override;

static int comma_system_access_of_preflight(int answer) {
  switch (answer) {
    case 0: return COMMA_SYSTEM_ACCESS_GRANTED;
    case 1: return COMMA_SYSTEM_ACCESS_DENIED;
    case 2: return COMMA_SYSTEM_ACCESS_UNDECIDED;
    default: return COMMA_SYSTEM_ACCESS_UNKNOWN;
  }
}

static pthread_once_t comma_tcc_once = PTHREAD_ONCE_INIT;
static comma_tcc_preflight_fn comma_tcc_preflight;

static void comma_tcc_resolve(void) {
  void *tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW);
  if (tcc) comma_tcc_preflight = (comma_tcc_preflight_fn)dlsym(tcc, "TCCAccessPreflight");
}

/* The grant is tracked per bundle: a process without a bundle id (a bare binary from a build) has no answer of its own.
 * The query waits on tccd, so it is read on the recording's thread, never the window's. */
int comma_audio_system_access(void) {
  if (getenv("COMMA_AUDIO_NONE") || getenv("COMMA_SYSTEM_AUDIO_NONE")) return COMMA_SYSTEM_ACCESS_UNKNOWN;
  comma_tcc_preflight_fn preflight = comma_tcc_preflight_override;
  if (!preflight) {
    /* Process taps, and their grant, start with macOS 14.2: before it, or where the tap's call is missing, there is no
     * grant to read. */
    if (!__builtin_available(macOS 14.2, *)) return COMMA_SYSTEM_ACCESS_UNKNOWN;
    if (!dlsym(RTLD_DEFAULT, "AudioHardwareCreateProcessTap")) return COMMA_SYSTEM_ACCESS_UNKNOWN;
    CFBundleRef bundle = CFBundleGetMainBundle();
    if (!bundle || !CFBundleGetIdentifier(bundle)) return COMMA_SYSTEM_ACCESS_UNKNOWN;
    pthread_once(&comma_tcc_once, comma_tcc_resolve);
    preflight = comma_tcc_preflight;
  }
  if (!preflight) return COMMA_SYSTEM_ACCESS_UNKNOWN;
  return comma_system_access_of_preflight(preflight(CFSTR("kTCCServiceAudioCapture"), NULL));
}

int comma_audio_open_system(int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE") || getenv("COMMA_SYSTEM_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
  comma_create_tap_fn create_tap = (comma_create_tap_fn)dlsym(RTLD_DEFAULT, "AudioHardwareCreateProcessTap");
  comma_destroy_tap_fn destroy_tap = (comma_destroy_tap_fn)dlsym(RTLD_DEFAULT, "AudioHardwareDestroyProcessTap");
  Class tap_cls = objc_getClass("CATapDescription");
  Class arr_cls = objc_getClass("NSArray");
  Class num_cls = objc_getClass("NSNumber");
  Class uuid_cls = objc_getClass("NSUUID");
  if (!create_tap || !destroy_tap || !tap_cls || !arr_cls || !num_cls || !uuid_cls) {
    return COMMA_AUDIO_UNAVAILABLE;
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
  if (!h) return COMMA_AUDIO_FAILED;

  /* Exclude this app's own PID from the global system tap so Comma never records its own alerts.
   * If our CoreAudio process object cannot be resolved yet, degrade cleanly instead of silently
   * creating an unfiltered tap with an empty exclusion list. */
  pid_t self_pid = getpid();
  AudioObjectID self_obj = kAudioObjectUnknown;
  int self_rc = find_self_process_object(self_pid, &self_obj);
  if (self_rc <= 0 || self_obj == kAudioObjectUnknown) {
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_UNAVAILABLE;
  }

  typedef id (*msg_id_0)(id, SEL);
  typedef id (*msg_id_1)(id, SEL, id);
  typedef id (*msg_id_u32)(id, SEL, unsigned int);
  typedef void (*msg_void_id)(id, SEL, id);
  typedef void (*msg_void_long)(id, SEL, long);
  typedef void (*msg_void_bool)(id, SEL, signed char);
  typedef signed char (*msg_bool_sel)(id, SEL, SEL);
  typedef void (*msg_void_0)(id, SEL);

  SEL init_sel = channels == 1
      ? sel_registerName("initMonoGlobalTapButExcludeProcesses:")
      : sel_registerName("initStereoGlobalTapButExcludeProcesses:");
  SEL inst_resp = sel_registerName("instancesRespondToSelector:");
  if (!((msg_bool_sel)objc_msgSend)((id)tap_cls, inst_resp, init_sel)) {
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_UNAVAILABLE;
  }

  id num = ((msg_id_u32)objc_msgSend)((id)num_cls, sel_registerName("numberWithUnsignedInt:"), (unsigned int)self_obj);
  id excluded = ((msg_id_1)objc_msgSend)((id)arr_cls, sel_registerName("arrayWithObject:"), num);
  id tap_desc = ((msg_id_0)objc_msgSend)((id)tap_cls, sel_registerName("alloc"));
  tap_desc = ((msg_id_1)objc_msgSend)(tap_desc, init_sel, excluded);
  if (!tap_desc) {
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_UNAVAILABLE;
  }

  SEL resp = sel_registerName("respondsToSelector:");
  SEL set_name = sel_registerName("setName:");
  SEL set_uuid = sel_registerName("setUUID:");
  SEL set_mute = sel_registerName("setMuteBehavior:");
  /* CATapDescription declares `@property (getter=isPrivate, setter=setPrivate:) BOOL privateTap;` */
  SEL set_priv = sel_registerName("setPrivate:");
  id tap_uuid = ((msg_id_0)objc_msgSend)((id)uuid_cls, sel_registerName("UUID"));
  if (((msg_bool_sel)objc_msgSend)(tap_desc, resp, set_name)) {
    ((msg_void_id)objc_msgSend)(tap_desc, set_name, (id)CFSTR("Comma System Audio"));
  }
  if (tap_uuid && ((msg_bool_sel)objc_msgSend)(tap_desc, resp, set_uuid)) {
    ((msg_void_id)objc_msgSend)(tap_desc, set_uuid, tap_uuid);
  }
  if (((msg_bool_sel)objc_msgSend)(tap_desc, resp, set_mute)) {
    ((msg_void_long)objc_msgSend)(tap_desc, set_mute, 0L);
  }
  if (((msg_bool_sel)objc_msgSend)(tap_desc, resp, set_priv)) {
    ((msg_void_bool)objc_msgSend)(tap_desc, set_priv, (signed char)1);
  }

  AudioObjectID tap_id = 0;
  OSStatus st = create_tap(tap_desc, &tap_id);
  ((msg_void_0)objc_msgSend)(tap_desc, sel_registerName("release"));
  if (st != noErr || tap_id == 0) {
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return (st == kAudioQueueErr_Permissions || st == -54) ? COMMA_AUDIO_DENIED : COMMA_AUDIO_UNAVAILABLE;
  }

  CFStringRef tap_uid = NULL;
  UInt32 uid_sz = sizeof(tap_uid);
  AudioObjectPropertyAddress uid_addr = {COMMA_CA_PROP_TAP_UID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  if (AudioObjectGetPropertyData(tap_id, &uid_addr, 0, NULL, &uid_sz, &tap_uid) != noErr || !tap_uid) {
    destroy_tap(tap_id);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_FAILED;
  }

  AudioStreamBasicDescription tap_fmt;
  memset(&tap_fmt, 0, sizeof(tap_fmt));
  UInt32 fmt_sz = sizeof(tap_fmt);
  AudioObjectPropertyAddress fmt_addr = {COMMA_CA_PROP_TAP_FORMAT, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  int sample_fmt = 0;
  int non_interleaved = 0;
  if (AudioObjectGetPropertyData(tap_id, &fmt_addr, 0, NULL, &fmt_sz, &tap_fmt) != noErr ||
      !validate_tap_asbd(&tap_fmt, &sample_fmt, &non_interleaved)) {
    CFRelease(tap_uid);
    destroy_tap(tap_id);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_UNAVAILABLE;
  }

  /* Build private aggregate device hosting this process tap. */
  CFMutableDictionaryRef sub_tap = CFDictionaryCreateMutable(kCFAllocatorDefault, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFDictionarySetValue(sub_tap, CFSTR("uid"), tap_uid);
  CFDictionarySetValue(sub_tap, CFSTR("drift"), kCFBooleanTrue);
  CFArrayRef tap_list = CFArrayCreate(kCFAllocatorDefault, (const void **)&sub_tap, 1, &kCFTypeArrayCallBacks);
  char agg_uid_buf[96];
  snprintf(agg_uid_buf, sizeof(agg_uid_buf), "surf.comma.system-tap.%d.%d", (int)self_pid, h);
  CFStringRef agg_uid = CFStringCreateWithCString(kCFAllocatorDefault, agg_uid_buf, kCFStringEncodingUTF8);
  CFMutableDictionaryRef agg_desc = CFDictionaryCreateMutable(kCFAllocatorDefault, 6, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFDictionarySetValue(agg_desc, CFSTR("uid"), agg_uid);
  CFDictionarySetValue(agg_desc, CFSTR("name"), CFSTR("Comma System Tap"));
  CFDictionarySetValue(agg_desc, CFSTR("private"), kCFBooleanTrue);
  CFDictionarySetValue(agg_desc, CFSTR("stacked"), kCFBooleanFalse);
  CFDictionarySetValue(agg_desc, CFSTR("tapautostart"), kCFBooleanTrue);
  CFDictionarySetValue(agg_desc, CFSTR("taps"), tap_list);

  AudioObjectID agg_id = 0;
  OSStatus agg_st = AudioHardwareCreateAggregateDevice(agg_desc, &agg_id);
  CFRelease(agg_desc);
  CFRelease(agg_uid);
  CFRelease(tap_list);
  CFRelease(sub_tap);
  CFRelease(tap_uid);
  if (agg_st != noErr || agg_id == 0) {
    destroy_tap(tap_id);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_FAILED;
  }

  comma_stream *s = (comma_stream *)calloc(1, sizeof(comma_stream));
  if (!s) {
    AudioHardwareDestroyAggregateDevice(agg_id);
    destroy_tap(tap_id);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_FAILED;
  }
  s->is_tap = 1;
  s->tap_id = tap_id;
  s->agg_id = agg_id;
  (void)rate;
  s->rate = (int)tap_fmt.mSampleRate;
  s->tap_in_channels = (int)tap_fmt.mChannelsPerFrame;
  s->channels = (channels == 1 || s->tap_in_channels == 1) ? 1 : 2;
  s->tap_sample_fmt = sample_fmt;
  s->tap_non_interleaved = non_interleaved;
  s->cap = (size_t)s->rate * (size_t)s->channels * COMMA_AUDIO_RING_SECONDS;
  s->ring = (short *)malloc(s->cap * sizeof(short));
  if (!s->ring) {
    free(s);
    AudioHardwareDestroyAggregateDevice(agg_id);
    destroy_tap(tap_id);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return COMMA_AUDIO_FAILED;
  }
  pthread_mutex_init(&s->mu, NULL);
  pthread_cond_init(&s->cv, NULL);

  OSStatus io_st = AudioDeviceCreateIOProcID(agg_id, on_tap_io, s, &s->io_proc);
  if (io_st == noErr) io_st = AudioDeviceStart(agg_id, s->io_proc);
  if (io_st != noErr) {
    if (s->io_proc) AudioDeviceDestroyIOProcID(agg_id, s->io_proc);
    AudioHardwareDestroyAggregateDevice(agg_id);
    destroy_tap(tap_id);
    pthread_mutex_destroy(&s->mu);
    pthread_cond_destroy(&s->cv);
    free(s->ring);
    free(s);
    pthread_mutex_lock(&in_table_mu);
    in_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&in_table_mu);
    return (io_st == kAudioQueueErr_Permissions || io_st == -54) ? COMMA_AUDIO_DENIED : COMMA_AUDIO_UNAVAILABLE;
  }
  pthread_mutex_lock(&in_table_mu);
  in_slots[h].st = s;
  in_slots[h].state = SLOT_READY;
  pthread_mutex_unlock(&in_table_mu);
  return h;
}

int comma_audio_read(int h, short *out, int max_frames, int timeout_ms) {
  if (max_frames <= 0 || !out) return COMMA_AUDIO_FAILED;
  comma_stream *s = in_acquire(h);
  if (!s) return COMMA_AUDIO_FAILED;
  size_t want = (size_t)max_frames * (size_t)s->channels;
  pthread_mutex_lock(&s->mu);
  if (s->count < (size_t)s->channels && !s->ending && !s->route_dirty && !s->check_running && !s->reconfig_err && timeout_ms > 0) {
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    until.tv_sec += timeout_ms / 1000;
    until.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (until.tv_nsec >= 1000000000L) {
      until.tv_sec += 1;
      until.tv_nsec -= 1000000000L;
    }
    pthread_cond_timedwait(&s->cv, &s->mu, &until);
  }
  if (!s->is_tap && (s->route_dirty || s->check_running) && !s->ending && !s->reconfig_err) {
    pthread_mutex_unlock(&s->mu);
    in_reopen(s);
    pthread_mutex_lock(&s->mu);
  }
  if ((s->ending || s->reconfig_err) && s->count < (size_t)s->channels) {
    int err = s->ending ? COMMA_AUDIO_FAILED : s->reconfig_err;
    pthread_mutex_unlock(&s->mu);
    in_release(h);
    return err;
  }
  size_t take = s->count < want ? s->count : want;
  take -= take % (size_t)s->channels;
  for (size_t i = 0; i < take; i++) {
    out[i] = s->ring[(s->head + i) % s->cap];
  }
  s->head = (s->head + take) % s->cap;
  s->count -= take;
  int ch = s->channels;
  pthread_mutex_unlock(&s->mu);
  in_release(h);
  return (int)(take / (size_t)ch);
}

int comma_audio_rate(int h) {
  comma_stream *s = in_acquire(h);
  if (!s) return 0;
  int r = s->rate;
  in_release(h);
  return r;
}

int comma_audio_channels(int h) {
  comma_stream *s = in_acquire(h);
  if (!s) return 0;
  int c = s->channels;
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
  comma_stream *s = in_slots[h].st;
  in_slots[h].state = SLOT_CLOSING;
  pthread_mutex_lock(&s->mu);
  s->ending = 1;
  pthread_cond_broadcast(&s->cv);
  pthread_mutex_unlock(&s->mu);
  while (in_slots[h].refs > 0) {
    pthread_cond_wait(&in_table_cv, &in_table_mu);
  }
  in_slots[h].st = NULL;
  pthread_mutex_unlock(&in_table_mu);

  if (s->is_tap) {
    if (s->agg_id && s->io_proc) {
      AudioDeviceStop(s->agg_id, s->io_proc);
      AudioDeviceDestroyIOProcID(s->agg_id, s->io_proc);
    }
    if (s->agg_id) AudioHardwareDestroyAggregateDevice(s->agg_id);
    if (s->tap_id) {
      comma_destroy_tap_fn destroy_tap = (comma_destroy_tap_fn)dlsym(RTLD_DEFAULT, "AudioHardwareDestroyProcessTap");
      if (destroy_tap) destroy_tap(s->tap_id);
    }
  } else {
    if (s->queue) in_queue_end(s->queue, s->qtok);
    if (s->bound_uid) CFRelease(s->bound_uid);
    pthread_mutex_destroy(&s->reconfig_mu);
  }
  pthread_mutex_destroy(&s->mu);
  pthread_cond_destroy(&s->cv);
  free(s->ring);
  free(s);

  pthread_mutex_lock(&in_table_mu);
  in_slots[h].state = SLOT_FREE;
  pthread_mutex_unlock(&in_table_mu);
}

char *comma_audio_devices(long long *len) {
  AudioObjectPropertyAddress all = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &all, 0, NULL, &size) != noErr || size == 0) return comma_audio_dup("", len);
  AudioDeviceID *ids = (AudioDeviceID *)malloc(size);
  size_t cap = 4096, used = 0;
  char *out = (char *)malloc(cap);
  if (!ids || !out) {
    free(ids);
    free(out);
    *len = -1;
    return NULL;
  }
  out[0] = 0;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &all, 0, NULL, &size, ids) == noErr) {
    UInt32 n = size / sizeof(AudioDeviceID);
    for (UInt32 i = 0; i < n; i++) {
      AudioObjectPropertyAddress in = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain};
      UInt32 ss = 0;
      if (AudioObjectGetPropertyDataSize(ids[i], &in, 0, NULL, &ss) != noErr || ss == 0) continue;
      AudioObjectPropertyAddress nm = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
      CFStringRef cf = NULL;
      UInt32 sz = sizeof(cf);
      if (AudioObjectGetPropertyData(ids[i], &nm, 0, NULL, &sz, &cf) != noErr || !cf) continue;
      char buf[256];
      if (CFStringGetCString(cf, buf, sizeof(buf), kCFStringEncodingUTF8)) {
        size_t bl = strlen(buf);
        if (used + bl + 2 < cap) {
          if (used > 0) out[used++] = '\n';
          memcpy(out + used, buf, bl);
          used += bl;
          out[used] = 0;
        }
      }
      CFRelease(cf);
    }
  }
  free(ids);
  *len = (long long)used;
  return out;
}

char *comma_meeting_audio_processes(long long *len) {
  if (getenv("COMMA_AUDIO_NONE")) return comma_audio_dup("", len);
  AudioObjectPropertyAddress list_addr = {COMMA_CA_PROP_PROCESS_LIST, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  OSStatus sz_st = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &list_addr, 0, NULL, &size);
  if (sz_st != noErr) {
    *len = -1;
    return NULL;
  }
  if (size == 0) {
    return comma_audio_dup("", len);
  }
  AudioObjectID *objs = (AudioObjectID *)malloc(size);
  size_t cap = 4096, used = 0;
  char *out = (char *)malloc(cap);
  if (!objs || !out) {
    free(objs);
    free(out);
    *len = -1;
    return NULL;
  }
  out[0] = 0;
  pid_t self_pid = getpid();
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &list_addr, 0, NULL, &size, objs) != noErr) {
    free(objs);
    free(out);
    *len = -1;
    return NULL;
  }
  UInt32 n = size / sizeof(AudioObjectID);
  int has_unreadable = 0;
  int oom = 0;
  for (UInt32 i = 0; i < n; i++) {
    UInt32 running_in = 0;
    UInt32 rsz = sizeof(running_in);
    AudioObjectPropertyAddress rin_addr = {COMMA_CA_PROP_PROC_RUNNING_INPUT, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    OSStatus rin_st = AudioObjectGetPropertyData(objs[i], &rin_addr, 0, NULL, &rsz, &running_in);
    if (rin_st != noErr) {
      has_unreadable = 1;
      continue;
    }
    if (running_in == 0) continue;

    pid_t pid = 0;
    UInt32 psz = sizeof(pid);
    AudioObjectPropertyAddress pid_addr = {COMMA_CA_PROP_PROC_PID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    OSStatus pid_st = AudioObjectGetPropertyData(objs[i], &pid_addr, 0, NULL, &psz, &pid);
    if (pid_st != noErr) {
      has_unreadable = 1;
      continue;
    }
    if (pid <= 0 || pid == self_pid) continue;

    CFStringRef bid = NULL;
    UInt32 bsz = sizeof(bid);
    AudioObjectPropertyAddress bid_addr = {COMMA_CA_PROP_PROC_BUNDLE_ID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    OSStatus bid_st = AudioObjectGetPropertyData(objs[i], &bid_addr, 0, NULL, &bsz, &bid);
    if (bid_st != noErr || !bid) {
      has_unreadable = 1;
      continue;
    }
    char raw_bid[256];
    int got_bid = CFStringGetCString(bid, raw_bid, sizeof(raw_bid), kCFStringEncodingUTF8);
    CFRelease(bid);
    if (!got_bid || !raw_bid[0]) {
      has_unreadable = 1;
      continue;
    }
    char bbuf[256];
    sanitize_tsv_field(raw_bid, bbuf, sizeof(bbuf));
    if (!bbuf[0]) {
      has_unreadable = 1;
      continue;
    }

    char line[600];
    int ln = snprintf(line, sizeof(line), "%d\t%s\t%s\t1", (int)pid, bbuf, bbuf);
    if (ln <= 0 || (size_t)ln >= sizeof(line)) continue;
    size_t wlen = (size_t)ln;
    size_t need = used + wlen + 2;
    if (need > cap) {
      size_t ncap = cap * 2;
      while (ncap < need) ncap *= 2;
      char *grown = (char *)realloc(out, ncap);
      if (!grown) { oom = 1; break; }
      out = grown;
      cap = ncap;
    }
    if (used > 0) out[used++] = '\n';
    memcpy(out + used, line, wlen);
    used += wlen;
    out[used] = 0;
  }
  free(objs);
  if (!oom && has_unreadable) {
    static const char marker[] = "0\t__probe_incomplete__\t__probe_incomplete__\t0";
    size_t wlen = sizeof(marker) - 1;
    size_t need = used + wlen + 2;
    if (need > cap) {
      size_t ncap = cap * 2;
      while (ncap < need) ncap *= 2;
      char *grown = (char *)realloc(out, ncap);
      if (!grown) { oom = 1; } else { out = grown; cap = ncap; }
    }
    if (!oom) {
      if (used > 0) out[used++] = '\n';
      memcpy(out + used, marker, wlen);
      used += wlen;
      out[used] = 0;
    }
  }
  if (oom) {
    free(out);
    *len = -1;
    return NULL;
  }
  *len = (long long)used;
  return out;
}

int comma_audio_open_voice(const char *device, int rate, int channels) {
  return comma_audio_open(device, rate, channels);
}

void comma_audio_abort_open(void) {}

void comma_audio_abort_voice_open(void) {}

void comma_audio_free(void *p) { free(p); }

/* --- Speaker playback (AudioQueue output) ------------------------------------------------------------------------- */

#define COMMA_OUT_BUFFERS 12
#define COMMA_MAC_SPAN_MAX 64

typedef struct {
  double start_time;
  int64_t frames;
} comma_mac_span;

typedef struct {
  AudioQueueRef queue;
  AudioQueueBufferRef all_bufs[COMMA_OUT_BUFFERS];
  int total_bufs;
  AudioQueueBufferRef free_bufs[COMMA_OUT_BUFFERS];
  int free_count;
  int buf_frames;
  int rate;
  int channels;
  int closing;
  /* The queue starts on the first write that enqueues audio (primed with all of that write's buffers), never empty:
   * an empty running queue plays nothing and its timeline runs ahead of the first buffer. `clear` stops it again. */
  int started;
  /* Submitted playback spans on the AudioQueue sample timeline: excludes idle gaps, pauses, and resets even when
   * `comma_audio_out_completed` is not polled during silence between utterances.
   * Frames written while `AudioQueueGetCurrentTime` failed accumulate in `unanchored_frames` and are conservatively
   * anchored at `max(t_now, last_span_end)` on the next valid clock read so they NEVER backfill into past time. */
  comma_mac_span spans[COMMA_MAC_SPAN_MAX];
  int span_head;
  int span_count;
  int64_t unanchored_frames;
  int has_last_span;
  double last_span_end;
  int has_sample_time;
  double last_sample_time;
  int64_t settled_frames;
  int64_t written_frames;
  int64_t completed_frames;
  pthread_mutex_t mu;
  pthread_cond_t cv;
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
  comma_out_stream *s = NULL;
  if (out_slots[h].state == SLOT_READY && out_slots[h].st) {
    out_slots[h].refs++;
    s = out_slots[h].st;
  }
  pthread_mutex_unlock(&out_table_mu);
  return s;
}

static void out_release(int h) {
  pthread_mutex_lock(&out_table_mu);
  if (out_slots[h].refs > 0) out_slots[h].refs--;
  if (out_slots[h].refs == 0 && out_slots[h].state == SLOT_CLOSING) {
    pthread_cond_broadcast(&out_table_cv);
  }
  pthread_mutex_unlock(&out_table_mu);
}

/* Per Apple AudioQueueOutputCallback contract, callback only means the buffer is reusable — NEVER assume the audio
 * has finished playing here; completion position is derived strictly from `AudioQueueGetCurrentTime`. */
static void on_output(void *ctx, AudioQueueRef q, AudioQueueBufferRef buf) {
  (void)q;
  comma_out_stream *s = (comma_out_stream *)ctx;
  pthread_mutex_lock(&s->mu);
  if (s->free_count < COMMA_OUT_BUFFERS) {
    s->free_bufs[s->free_count++] = buf;
  }
  pthread_cond_signal(&s->cv);
  pthread_mutex_unlock(&s->mu);
}

int comma_audio_out_open(const char *device, int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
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

  comma_out_stream *s = (comma_out_stream *)calloc(1, sizeof(comma_out_stream));
  if (!s) {
    pthread_mutex_lock(&out_table_mu);
    out_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&out_table_mu);
    return COMMA_AUDIO_FAILED;
  }
  s->rate = rate > 0 ? rate : 24000;
  s->channels = channels == 2 ? 2 : 1;
  s->buf_frames = s->rate / 50; /* 20 ms per buffer */
  if (s->buf_frames < 128) s->buf_frames = 128;
  AudioStreamBasicDescription fmt;
  memset(&fmt, 0, sizeof(fmt));
  fmt.mSampleRate = s->rate;
  fmt.mFormatID = kAudioFormatLinearPCM;
  fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
  fmt.mChannelsPerFrame = (UInt32)s->channels;
  fmt.mBitsPerChannel = 16;
  fmt.mBytesPerFrame = (UInt32)(2 * s->channels);
  fmt.mFramesPerPacket = 1;
  fmt.mBytesPerPacket = fmt.mBytesPerFrame;
  pthread_mutex_init(&s->mu, NULL);
  pthread_cond_init(&s->cv, NULL);
  OSStatus made = AudioQueueNewOutput(&fmt, on_output, s, NULL, kCFRunLoopCommonModes, 0, &s->queue);
  if (made != noErr) {
    pthread_mutex_destroy(&s->mu);
    pthread_cond_destroy(&s->cv);
    free(s);
    pthread_mutex_lock(&out_table_mu);
    out_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&out_table_mu);
    return COMMA_AUDIO_UNAVAILABLE;
  }
  if (device && device[0] && strcmp(device, "default") != 0) {
    CFStringRef uid = device_uid(device);
    if (uid) {
      AudioQueueSetProperty(s->queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
      CFRelease(uid);
    }
  }
  UInt32 bytes = (UInt32)s->buf_frames * fmt.mBytesPerFrame;
  for (int i = 0; i < COMMA_OUT_BUFFERS; i++) {
    AudioQueueBufferRef b = NULL;
    if (AudioQueueAllocateBuffer(s->queue, bytes, &b) == noErr && b) {
      s->all_bufs[s->total_bufs] = b;
      s->total_bufs++;
      s->free_bufs[s->free_count++] = b;
    }
  }
  if (s->free_count == 0) {
    AudioQueueDispose(s->queue, true);
    pthread_mutex_destroy(&s->mu);
    pthread_cond_destroy(&s->cv);
    free(s);
    pthread_mutex_lock(&out_table_mu);
    out_slots[h].state = SLOT_FREE;
    pthread_mutex_unlock(&out_table_mu);
    return COMMA_AUDIO_UNAVAILABLE;
  }
  pthread_mutex_lock(&out_table_mu);
  out_slots[h].st = s;
  out_slots[h].state = SLOT_READY;
  pthread_mutex_unlock(&out_table_mu);
  return h;
}

#ifdef COMMA_MAC_TEST_INJECT_CLOCK_FAIL
static int g_mac_inject_clock_fail_count = 0;
void comma_mac_test_fail_next_clock(int count) {
  g_mac_inject_clock_fail_count = count;
}
#endif

static int mac_sample_time_now(AudioQueueRef q, double *out_t, int *out_disc) {
#ifdef COMMA_MAC_TEST_INJECT_CLOCK_FAIL
  if (g_mac_inject_clock_fail_count > 0) {
    g_mac_inject_clock_fail_count--;
    return 0;
  }
#endif
  AudioTimeStamp ts;
  memset(&ts, 0, sizeof(ts));
  Boolean disc = false;
  OSStatus rc = AudioQueueGetCurrentTime(q, NULL, &ts, &disc);
  if (rc == noErr && (ts.mFlags & kAudioTimeStampSampleTimeValid) && ts.mSampleTime >= 0.0) {
    *out_t = ts.mSampleTime;
    *out_disc = disc ? 1 : 0;
    return 1;
  }
  return 0;
}

static void mac_push_anchored_span_locked(comma_out_stream *s, double start_t, int64_t frames) {
  if (frames <= 0) return;
  if (s->span_count < COMMA_MAC_SPAN_MAX) {
    int tail = (s->span_head + s->span_count) % COMMA_MAC_SPAN_MAX;
    s->spans[tail].start_time = start_t;
    s->spans[tail].frames = frames;
    s->span_count++;
  } else {
    int last = (s->span_head + s->span_count - 1) % COMMA_MAC_SPAN_MAX;
    s->spans[last].frames += frames;
  }
  s->last_span_end = start_t + (double)frames;
  s->has_last_span = 1;
}

static void mac_settle_locked(comma_out_stream *s, double t_now, int disc) {
  if (s->has_sample_time && (disc || t_now < s->last_sample_time)) {
    /* Timeline discontinuity or backward jump: freeze already-completed frames and re-anchor remaining unplayed
     * spans (plus any unanchored frames) at `t_now` so unplayed audio never prematurely completes across a discontinuity. */
    int64_t already_in_spans = s->completed_frames - s->settled_frames;
    if (already_in_spans < 0) already_in_spans = 0;
    s->settled_frames = s->completed_frames;
    double cursor = t_now;
    int kept = 0;
    comma_mac_span next[COMMA_MAC_SPAN_MAX];
    for (int i = 0; i < s->span_count; i++) {
      comma_mac_span sp = s->spans[(s->span_head + i) % COMMA_MAC_SPAN_MAX];
      if (already_in_spans >= sp.frames) {
        already_in_spans -= sp.frames;
        continue;
      }
      int64_t rem = sp.frames - already_in_spans;
      already_in_spans = 0;
      next[kept].start_time = cursor;
      next[kept].frames = rem;
      cursor += (double)rem;
      kept++;
    }
    if (s->unanchored_frames > 0) {
      if (kept < COMMA_MAC_SPAN_MAX) {
        next[kept].start_time = cursor;
        next[kept].frames = s->unanchored_frames;
        kept++;
      } else {
        next[kept - 1].frames += s->unanchored_frames;
      }
      cursor += (double)s->unanchored_frames;
      s->unanchored_frames = 0;
    }
    for (int i = 0; i < kept; i++) s->spans[i] = next[i];
    s->span_head = 0;
    s->span_count = kept;
    s->last_span_end = cursor;
    s->has_last_span = kept > 0 ? 1 : 0;
    s->last_sample_time = t_now;
    return;
  }
  s->has_sample_time = 1;
  s->last_sample_time = t_now;
  /* Pop spans whose playback end is completely behind `t_now`. */
  while (s->span_count > 0) {
    comma_mac_span *sp = &s->spans[s->span_head];
    if (sp->start_time + (double)sp->frames <= t_now) {
      s->settled_frames += sp->frames;
      s->span_head = (s->span_head + 1) % COMMA_MAC_SPAN_MAX;
      s->span_count--;
    } else {
      break;
    }
  }
  /* Conservatively anchor any frames written while `AudioQueueGetCurrentTime` was unavailable at
   * `max(t_now, last_span_end)` so they never backfill into past timeline intervals. */
  if (s->unanchored_frames > 0) {
    double anchor = (s->has_last_span && s->last_span_end > t_now) ? s->last_span_end : t_now;
    mac_push_anchored_span_locked(s, anchor, s->unanchored_frames);
    s->unanchored_frames = 0;
  }
  int64_t est = s->settled_frames;
  for (int i = 0; i < s->span_count; i++) {
    comma_mac_span *sp = &s->spans[(s->span_head + i) % COMMA_MAC_SPAN_MAX];
    if (t_now <= sp->start_time) break;
    double elapsed = t_now - sp->start_time;
    int64_t done = (elapsed >= (double)sp->frames) ? sp->frames : (int64_t)elapsed;
    est += done;
  }
  if (est > s->written_frames) est = s->written_frames;
  if (est > s->completed_frames) s->completed_frames = est;
}

int comma_audio_out_write(int h, const short *samples, int frames) {
  if (!samples || frames <= 0) return COMMA_AUDIO_FAILED;
  comma_out_stream *s = out_acquire(h);
  if (!s) return COMMA_AUDIO_FAILED;
  int written = 0;
  while (written < frames) {
    int take = frames - written;
    if (take > s->buf_frames) take = s->buf_frames;
    pthread_mutex_lock(&s->mu);
    if (s->free_count == 0 && !s->closing) {
      struct timespec until;
      clock_gettime(CLOCK_REALTIME, &until);
      until.tv_nsec += 50000000L; /* 50 ms bounded wait */
      if (until.tv_nsec >= 1000000000L) {
        until.tv_sec += 1;
        until.tv_nsec -= 1000000000L;
      }
      pthread_cond_timedwait(&s->cv, &s->mu, &until);
    }
    if (s->closing || s->free_count == 0) {
      pthread_mutex_unlock(&s->mu);
      break;
    }
    AudioQueueBufferRef buf = s->free_bufs[--s->free_count];
    pthread_mutex_unlock(&s->mu);
    /* Sample hardware AudioQueue timeline right before enqueueing so any idle silence elapsed since the previous
     * chunk is excluded from this chunk's playback span (`start = max(t_now, last_span_end)`). */
    double t_now = 0.0;
    int disc = 0;
    int have_t = mac_sample_time_now(s->queue, &t_now, &disc);
    UInt32 bytes = (UInt32)(take * s->channels) * (UInt32)sizeof(short);
    memcpy(buf->mAudioData, samples + (written * s->channels), bytes);
    buf->mAudioDataByteSize = bytes;
    if (AudioQueueEnqueueBuffer(s->queue, buf, 0, NULL) != noErr) {
      pthread_mutex_lock(&s->mu);
      if (s->free_count < COMMA_OUT_BUFFERS) s->free_bufs[s->free_count++] = buf;
      pthread_mutex_unlock(&s->mu);
      /* An accepted prefix still needs to start, even if the next buffer failed. */
      if (written > 0) break;
      out_release(h);
      return COMMA_AUDIO_FAILED;
    }
    pthread_mutex_lock(&s->mu);
    if (have_t) {
      mac_settle_locked(s, t_now, disc);
      double prev_end = s->has_last_span ? s->last_span_end : 0.0;
      double start_t = (t_now > prev_end) ? t_now : prev_end;
      mac_push_anchored_span_locked(s, start_t, (int64_t)take);
    } else {
      /* Without a trustworthy clock reading, defer anchoring until the next valid `AudioQueueGetCurrentTime`
       * so this write NEVER backfills into an already-past `last_span_end`. */
      s->unanchored_frames += (int64_t)take;
    }
    s->written_frames += (int64_t)take;
    pthread_mutex_unlock(&s->mu);
    written += take;
  }
  if (written > 0 && !s->started) {
    /* Start with every buffer of this write already queued, so the device begins with this write's whole lead. */
    AudioQueuePrime(s->queue, 0, NULL);
    if (AudioQueueStart(s->queue, NULL) != noErr) {
      out_release(h);
      return COMMA_AUDIO_FAILED;
    }
    s->started = 1;
    /* Anchor the frames queued before the start (no clock then) at the started timeline's first reading. */
    double t_now = 0.0;
    int disc = 0;
    if (mac_sample_time_now(s->queue, &t_now, &disc)) {
      pthread_mutex_lock(&s->mu);
      mac_settle_locked(s, t_now, disc);
      pthread_mutex_unlock(&s->mu);
    }
  }
  out_release(h);
  return written;
}

int64_t comma_audio_out_completed(int h) {
  comma_out_stream *s = out_acquire(h);
  if (!s) return -1;
  double t_now = 0.0;
  int disc = 0;
  int have_t = mac_sample_time_now(s->queue, &t_now, &disc);
  pthread_mutex_lock(&s->mu);
  if (have_t) {
    mac_settle_locked(s, t_now, disc);
  }
  int64_t c = s->completed_frames;
  pthread_mutex_unlock(&s->mu);
  out_release(h);
  return c;
}

int comma_audio_out_clear(int h) {
  comma_out_stream *s = out_acquire(h);
  if (!s) return COMMA_AUDIO_FAILED;
  /* Stopped, not restarted: the next write that enqueues audio primes and starts it again. */
  OSStatus r1 = s->started ? AudioQueueStop(s->queue, true) : noErr;
  if (r1 == noErr) r1 = AudioQueueReset(s->queue);
  pthread_mutex_lock(&s->mu);
  s->started = 0;
  s->span_head = 0;
  s->span_count = 0;
  s->unanchored_frames = 0;
  s->has_last_span = 0;
  s->last_span_end = 0.0;
  s->has_sample_time = 0;
  s->last_sample_time = 0.0;
  s->settled_frames = 0;
  s->written_frames = 0;
  s->completed_frames = 0;
  pthread_mutex_unlock(&s->mu);
  out_release(h);
  return r1 == noErr ? 0 : COMMA_AUDIO_FAILED;
}

void comma_audio_out_close(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX) return;
  pthread_mutex_lock(&out_table_mu);
  if (out_slots[h].state != SLOT_READY || !out_slots[h].st) {
    pthread_mutex_unlock(&out_table_mu);
    return;
  }
  comma_out_stream *s = out_slots[h].st;
  out_slots[h].state = SLOT_CLOSING;
  pthread_mutex_lock(&s->mu);
  s->closing = 1;
  pthread_cond_broadcast(&s->cv);
  pthread_mutex_unlock(&s->mu);
  while (out_slots[h].refs > 0) {
    pthread_cond_wait(&out_table_cv, &out_table_mu);
  }
  out_slots[h].st = NULL;
  pthread_mutex_unlock(&out_table_mu);

  AudioQueueStop(s->queue, true);
  AudioQueueDispose(s->queue, true);
  pthread_mutex_destroy(&s->mu);
  pthread_cond_destroy(&s->cv);
  free(s);

  pthread_mutex_lock(&out_table_mu);
  out_slots[h].state = SLOT_FREE;
  pthread_mutex_unlock(&out_table_mu);
}

char *comma_audio_out_devices(long long *len) {
  AudioObjectPropertyAddress all = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &all, 0, NULL, &size) != noErr || size == 0) return comma_audio_dup("", len);
  AudioDeviceID *ids = (AudioDeviceID *)malloc(size);
  size_t cap = 4096, used = 0;
  char *out = (char *)malloc(cap);
  if (!ids || !out) {
    free(ids);
    free(out);
    *len = -1;
    return NULL;
  }
  out[0] = 0;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &all, 0, NULL, &size, ids) == noErr) {
    UInt32 n = size / sizeof(AudioDeviceID);
    for (UInt32 i = 0; i < n; i++) {
      AudioObjectPropertyAddress outp = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
      UInt32 ss = 0;
      if (AudioObjectGetPropertyDataSize(ids[i], &outp, 0, NULL, &ss) != noErr || ss == 0) continue;
      AudioObjectPropertyAddress nm = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
      CFStringRef cf = NULL;
      UInt32 sz = sizeof(cf);
      if (AudioObjectGetPropertyData(ids[i], &nm, 0, NULL, &sz, &cf) != noErr || !cf) continue;
      char buf[256];
      if (CFStringGetCString(cf, buf, sizeof(buf), kCFStringEncodingUTF8)) {
        size_t bl = strlen(buf);
        if (used + bl + 2 < cap) {
          if (used > 0) out[used++] = '\n';
          memcpy(out + used, buf, bl);
          used += bl;
          out[used] = 0;
        }
      }
      CFRelease(cf);
    }
  }
  free(ids);
  *len = (long long)used;
  return out;
}

int comma_audio_play_wav(const char *path) {
  (void)path;
  return 0;
}
