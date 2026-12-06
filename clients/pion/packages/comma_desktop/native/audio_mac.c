/* macOS: an AudioQueue input on the queue's own thread, its buffers copied into a ring the reader drains (AudioToolbox
 * and CoreAudio, the system's own). The first open asks for the microphone as macOS's privacy settings say (the
 * bundle's NSMicrophoneUsageDescription); refused, the queue does not start and the open says so. */
#include "audio_common.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <pthread.h>
#include <time.h>

#define COMMA_AUDIO_MAX 8
#define COMMA_AUDIO_BUFFERS 3

typedef struct {
  AudioQueueRef queue;
  int rate;
  int channels;
  short *ring;
  size_t cap; /* samples */
  size_t head, count;
  pthread_mutex_t mu;
  pthread_cond_t cv;
  int used;
} comma_stream;

static comma_stream streams[COMMA_AUDIO_MAX + 1];

static void on_input(void *ctx, AudioQueueRef q, AudioQueueBufferRef buf, const AudioTimeStamp *t, UInt32 n, const AudioStreamPacketDescription *d) {
  (void)t;
  (void)n;
  (void)d;
  comma_stream *s = (comma_stream *)ctx;
  size_t samples = buf->mAudioDataByteSize / sizeof(short);
  const short *in = (const short *)buf->mAudioData;
  pthread_mutex_lock(&s->mu);
  for (size_t i = 0; i < samples; i++) {
    if (s->count == s->cap) {
      /* (the reader fell behind: the oldest goes) */
      s->head = (s->head + 1) % s->cap;
      s->count--;
    }
    s->ring[(s->head + s->count) % s->cap] = in[i];
    s->count++;
  }
  pthread_cond_signal(&s->cv);
  pthread_mutex_unlock(&s->mu);
  AudioQueueEnqueueBuffer(q, buf, 0, NULL);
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

int comma_audio_open(const char *device, int rate, int channels) {
  if (getenv("COMMA_AUDIO_NONE")) return COMMA_AUDIO_UNAVAILABLE;
  int h = 0;
  for (int i = 1; i <= COMMA_AUDIO_MAX; i++) {
    if (!streams[i].used) {
      h = i;
      break;
    }
  }
  if (!h) return COMMA_AUDIO_FAILED;
  comma_stream *s = &streams[h];
  memset(s, 0, sizeof(*s));
  s->rate = rate > 0 ? rate : 48000;
  s->channels = channels == 2 ? 2 : 1;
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
  s->cap = (size_t)s->rate * (size_t)s->channels * COMMA_AUDIO_RING_SECONDS;
  s->ring = (short *)malloc(s->cap * sizeof(short));
  if (!s->ring) return COMMA_AUDIO_FAILED;
  pthread_mutex_init(&s->mu, NULL);
  pthread_cond_init(&s->cv, NULL);
  OSStatus made = AudioQueueNewInput(&fmt, on_input, s, NULL, kCFRunLoopCommonModes, 0, &s->queue);
  if (made != noErr) {
    pthread_mutex_destroy(&s->mu);
    pthread_cond_destroy(&s->cv);
    free(s->ring);
    return made == kAudioQueueErr_Permissions ? COMMA_AUDIO_DENIED : COMMA_AUDIO_UNAVAILABLE;
  }
  if (device && device[0] && strcmp(device, "default") != 0) {
    CFStringRef uid = device_uid(device);
    if (uid) {
      AudioQueueSetProperty(s->queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
      CFRelease(uid);
    }
  }
  UInt32 bytes = (UInt32)(s->rate / 50) * fmt.mBytesPerFrame; /* 20 ms a buffer */
  for (int i = 0; i < COMMA_AUDIO_BUFFERS; i++) {
    AudioQueueBufferRef b = NULL;
    if (AudioQueueAllocateBuffer(s->queue, bytes, &b) == noErr) AudioQueueEnqueueBuffer(s->queue, b, 0, NULL);
  }
  OSStatus st = AudioQueueStart(s->queue, NULL);
  if (st != noErr) {
    AudioQueueDispose(s->queue, true);
    pthread_mutex_destroy(&s->mu);
    pthread_cond_destroy(&s->cv);
    free(s->ring);
    /* (the system's privacy settings refuse it, or a device that will not start) */
    return st == kAudioQueueErr_Permissions ? COMMA_AUDIO_DENIED : COMMA_AUDIO_UNAVAILABLE;
  }
  s->used = 1;
  return h;
}

int comma_audio_read(int h, short *out, int max_frames, int timeout_ms) {
  if (h <= 0 || h > COMMA_AUDIO_MAX || !streams[h].used || max_frames <= 0) return COMMA_AUDIO_FAILED;
  comma_stream *s = &streams[h];
  size_t want = (size_t)max_frames * (size_t)s->channels;
  pthread_mutex_lock(&s->mu);
  if (s->count < (size_t)s->channels && timeout_ms > 0) {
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
  size_t take = s->count < want ? s->count : want;
  take -= take % (size_t)s->channels;
  for (size_t i = 0; i < take; i++) {
    out[i] = s->ring[(s->head + i) % s->cap];
  }
  s->head = (s->head + take) % s->cap;
  s->count -= take;
  pthread_mutex_unlock(&s->mu);
  return (int)(take / (size_t)s->channels);
}

int comma_audio_rate(int h) { return (h > 0 && h <= COMMA_AUDIO_MAX && streams[h].used) ? streams[h].rate : 0; }

int comma_audio_channels(int h) { return (h > 0 && h <= COMMA_AUDIO_MAX && streams[h].used) ? streams[h].channels : 0; }

void comma_audio_close(int h) {
  if (h <= 0 || h > COMMA_AUDIO_MAX || !streams[h].used) return;
  comma_stream *s = &streams[h];
  AudioQueueStop(s->queue, true);
  AudioQueueDispose(s->queue, true);
  pthread_mutex_destroy(&s->mu);
  pthread_cond_destroy(&s->cv);
  free(s->ring);
  s->used = 0;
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
      /* (an input device: one with streams in the input scope) */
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

void comma_audio_free(void *p) { free(p); }
