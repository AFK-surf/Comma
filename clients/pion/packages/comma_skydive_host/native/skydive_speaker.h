#pragma once
#include <stdatomic.h>
#include <stdint.h>

// One pump producer, one VPIO consumer. Wrap at twice capacity so the
// distance stays unambiguous even though capacity isn't a power of two.
enum { SD_SAMPLES = 960 * 24, SD_WRAP = SD_SAMPLES * 2 };
typedef struct {
  _Atomic uint32_t head, tail, flush;
  int16_t pcm[SD_SAMPLES];
} SdSpeaker;

static inline int sd_write(SdSpeaker *q, const int16_t *pcm, uint32_t n) {
  uint32_t t = atomic_load_explicit(&q->tail, memory_order_relaxed);
  uint32_t h = atomic_load_explicit(&q->head, memory_order_acquire);
  if (n > SD_SAMPLES - (t + SD_WRAP - h) % SD_WRAP) return -2;
  for (uint32_t i = 0; i < n; ++i) q->pcm[(t+i)%SD_SAMPLES] = pcm[i];
  atomic_store_explicit(&q->tail, (t+n)%SD_WRAP, memory_order_release);
  return (int)n;
}

// Only after the consumer stops. A live renderer owns head until then.
static inline void sd_clear(SdSpeaker *q) {
  atomic_store(&q->head, 0);
  atomic_store(&q->tail, 0);
  atomic_store(&q->flush, 0);
}

static inline void sd_flush(SdSpeaker *q) {
  atomic_store(&q->flush, atomic_load(&q->tail) + 1);
}

static inline void sd_render(SdSpeaker *q, int16_t *pcm, uint32_t n) {
  uint32_t h = atomic_load_explicit(&q->head, memory_order_relaxed);
  uint32_t t = atomic_load_explicit(&q->tail, memory_order_acquire);
  uint32_t skip = atomic_exchange(&q->flush, 0);
  if (skip) {
    h = skip - 1;
    t = atomic_load_explicit(&q->tail, memory_order_acquire);
  }
  for (uint32_t i = 0; i < n; ++i) {
    pcm[i] = h == t ? 0 : q->pcm[h%SD_SAMPLES];
    if (h != t) h = (h+1)%SD_WRAP;
  }
  atomic_store_explicit(&q->head, h, memory_order_release);
}
