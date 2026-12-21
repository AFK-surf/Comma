#pragma once
// One worker, one outstanding request. The consumer borrows pixels until finish;
// keep just the last accepted luma grid for motion detection.
#include "skydive_native.h"
#include <stdlib.h>
#ifdef _WIN32
static SRWLOCK cap_mu = SRWLOCK_INIT;
static HANDLE cap_wake;
static HANDLE cap_thread;
#define cap_lock() AcquireSRWLockExclusive(&cap_mu)
#define cap_unlock() ReleaseSRWLockExclusive(&cap_mu)
#define cap_wait() cap_wait_win()
#define cap_notify() SetEvent(cap_wake)

// The hidden Magnifier host receives synchronous broadcasts even between frames.
// Dispatch outside the lock and bound each batch so requests and stop get a turn.
static void cap_wait_win(void) {
  cap_unlock();
  // Paint and timer activity on the hidden child must not wake an idle worker.
  DWORD r = MsgWaitForMultipleObjectsEx(1, &cap_wake, INFINITE,
                                       QS_SENDMESSAGE | QS_POSTMESSAGE, MWMO_INPUTAVAILABLE);
  if (r == WAIT_OBJECT_0 + 1) {
    MSG msg;
    for (int i = 0; i < 64 && PeekMessageW(&msg, NULL, 0, 0,
                                         PM_REMOVE | PM_QS_SENDMESSAGE | PM_QS_POSTMESSAGE); ++i) {
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }
  } else if (r == WAIT_FAILED) {
    Sleep(1);
  }
  cap_lock();
}
#else
#include <pthread.h>
static pthread_mutex_t cap_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cap_cv = PTHREAD_COND_INITIALIZER;
static pthread_t cap_thread;
#define cap_lock() pthread_mutex_lock(&cap_mu)
#define cap_unlock() pthread_mutex_unlock(&cap_mu)
#define cap_wait() pthread_cond_wait(&cap_cv, &cap_mu)
#define cap_notify() pthread_cond_signal(&cap_cv)
#endif
static struct {
  int running, quit, pending, ready, w, h, last_w, last_h, diff;
  int64_t requested, wall, mono, seq;
  uint8_t *pixels;
  size_t capacity;
  sd_grid current, last;
} cap;

#ifdef _WIN32
static DWORD WINAPI capture_main(void *arg) {
#else
static void *capture_main(void *arg) {
#endif
  (void)arg;
#ifdef _WIN32
  HRESULT apt = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
#endif
  cap_lock();
  for (;;) {
    while (!cap.quit && (!cap.pending || cap.ready)) cap_wait();
    if (cap.quit) break;
    cap_unlock();
    size_t need = (size_t)cap.w * cap.h * 4;
    if (cap.capacity < need) {
      free(cap.pixels);
      cap.pixels = malloc(need);
      cap.capacity = cap.pixels ? need : 0;
    }
    int rc, sampled = 0;
#ifdef __APPLE__
    @autoreleasepool {
      rc = capture_after(cap.pixels, cap.w, cap.h, &cap.wall, &cap.mono, &cap.seq, cap.requested,
                         target_rate == UINT32_MAX ? NULL : &cap.current);
      sampled = borrowed_frame != NULL;
      if (rc > 0 && !sampled && target_rate != UINT32_MAX && sd_mono_us() >= retry_hw &&
          !sd_os_hw_encode_h264(cap.pixels,cap.w,cap.h,request_idr,target_rate,cap.mono)) {
        close_hw_enc();
        sd_hw_failure(&request_idr,&retry_hw,&hw_failures,sd_mono_us(),0);
      }
    }
#elif defined(_WIN32)
    if (FAILED(apt) && apt != RPC_E_CHANGED_MODE) target_rate = UINT32_MAX;
    if (mf_reset) close_hw_enc();
    rc = capture_after(cap.pixels, cap.w, cap.h, &cap.wall, &cap.mono, &cap.seq, cap.requested,
                       target_rate == UINT32_MAX ? NULL : &cap.current);
    sampled = gpu_frame;
    if (rc > 0 && !sampled && target_rate != UINT32_MAX && sd_mono_us() >= retry_hw)
      if (!mf.idr_miss || mf.last_frame != cap.mono) encode_upload(cap.pixels,cap.w,cap.h,cap.mono);
#else
      rc = sd_os_capture_bgra_meta(cap.pixels, cap.w, cap.h, &cap.wall, &cap.mono, &cap.seq);
      if (rc > 0 && cap.mono < cap.requested) rc = 0;
#endif
    if (!rc && sd_mono_us() - cap.requested > 1000000) rc = -1;
    if (!rc) sd_sleep_ms(4);
    if (rc > 0 && !sampled) sd_sample_grid(&cap.current,cap.pixels,(size_t)cap.w*4,cap.w,cap.h);
    cap.diff = rc > 0 && cap.w == cap.last_w && cap.h == cap.last_h ?
      sd_grid_diff(&cap.current,&cap.last) : 0;
    cap_lock();
    cap.ready = rc;
  }
  cap_unlock();
#ifdef _WIN32
  finish_frame();
  close_hw_enc();
  hw_failures = 0;
  retry_hw = 0;
  close_mag();
  release_dx();
  if (SUCCEEDED(apt)) CoUninitialize();
#endif
  return 0;
}

int32_t sd_os_capture_request(void *rtc, int32_t w, int32_t h, int64_t requested) {
  if (w <= 0 || h <= 0 || (int64_t)w*h > INT32_MAX/4) return -1;
  if (!cap.running) {
#ifdef _WIN32
    cap_wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!cap_wake) return -1;
    cap_thread = CreateThread(NULL, 0, capture_main, NULL, 0, NULL);
    if (!cap_thread) {
      CloseHandle(cap_wake);
      cap_wake = NULL;
      return -1;
    }
#else
    if (pthread_create(&cap_thread, NULL, capture_main, NULL)) return -1;
#endif
    cap.running = 1;
  }
  cap_lock();
  if (!cap.pending) {
#if defined(__APPLE__) || defined(_WIN32)
    extern int32_t sd_rtc_take_feedback(void *,int32_t *,uint32_t *);
    int32_t idr = 0;
    if (sd_mono_us() < retry_hw || sd_rtc_take_feedback(rtc,&idr,&target_rate))
      target_rate = UINT32_MAX;
    request_idr |= idr;
#else
    (void)rtc;
#endif
    cap.pending = 1;
    cap.w = w;
    cap.h = h;
    cap.requested = requested;
    cap_notify();
  }
  cap_unlock();
  return 0;
}

uint8_t *sd_os_capture_poll(int64_t *wall, int64_t *mono, int64_t *seq, int32_t *diff) {
  uint8_t *pixels = NULL;
  cap_lock();
  *diff = 0;
  if (cap.ready < 0) {
    *diff = -1;
    cap.pending = cap.ready = 0;
  } else if (cap.ready > 0) {
    pixels = cap.pixels;
    *wall = cap.wall;
    *mono = cap.mono;
    *seq = cap.seq;
    *diff = cap.diff;
  }
  cap_unlock();
  return pixels;
}

// Immutable while the pump borrows a successful poll result.
int64_t sd_os_capture_fence_us(void) { return cap.requested; }

void sd_os_capture_finish(int32_t sent) {
  cap_lock();
#if defined(__APPLE__) || defined(_WIN32)
  finish_frame();
#endif
  if (sent && cap.ready > 0) {
    cap.last = cap.current;
    cap.last_w = cap.w;
    cap.last_h = cap.h;
  }
  cap.pending = cap.ready = 0;
  cap_unlock();
}

void sd_os_capture_stop(void) {
  if (!cap.running) return;
  cap_lock();
  cap.quit = 1;
  cap_notify();
  cap_unlock();
#ifdef _WIN32
  WaitForSingleObject(cap_thread, INFINITE);
  CloseHandle(cap_thread);
  cap_thread = NULL;
  CloseHandle(cap_wake);
  cap_wake = NULL;
  free_dib(&capture_cache);
#else
  pthread_join(cap_thread, NULL);
#ifdef __APPLE__
  finish_frame();
  close_hw_enc();
  hw_failures = 0;
  retry_hw = 0;
#endif
#endif
  free(cap.pixels);
  memset(&cap, 0, sizeof(cap));
}
