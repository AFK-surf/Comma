// Build as a standalone C test on Linux.
#include <assert.h>
#include "skydive_native.h"

int main(void) {
  OverlayRect cards[64] = {0}, next;
  assert(overlay_place(0, 0, 100, 40, 400, 144, 8, cards, 0, &cards[0]));
  assert(cards[0].left == 16 && cards[0].top == 16);
  assert(overlay_place(16, 16, 100, 40, 400, 144, 8, cards, 1, &cards[1]));
  assert(cards[1].top == 64);
  assert(overlay_place(16, 16, 100, 40, 400, 144, 8, cards, 2, &next));
  assert(next.left == 124 && next.top == 16);
  assert(overlay_place(16, 64, 100, 40, 400, 144, 8, cards + 1, 1, &next));
  assert(next.top == 16);
  OverlayRect right = {284, 16, 384, 128};
  assert(overlay_place(400, 16, 100, 40, 400, 144, 12, &right, 1, &next));
  assert(next.left == 172);
  assert(!overlay_place(16, 16, 100, 40, 132, 72, 8, cards, 1, &next));
  assert(!overlay_place(16, 16, 100, 40, 400, 144, 8, cards, 64, &next));
  assert(mic_ready_slot(0, 0) == -1);
  assert(mic_ready_slot(1, 1u << 3) == 3);
  assert(mic_ready_slot(3, (1u << 2) | (1u << 0)) == 0);
  assert(mic_ready_slot(1, (1u << 1) | (1u << 3)) == 1);
  return 0;
}
