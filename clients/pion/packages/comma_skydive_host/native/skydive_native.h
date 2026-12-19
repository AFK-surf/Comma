#pragma once

// WinMM can complete the four input slots out of order.
static inline int mic_ready_slot(int next, unsigned ready) {
  for (int offset = 0; offset < 4; ++offset) {
    int slot = (next + offset) % 4;
    if (ready & (1u << slot)) return slot;
  }
  return -1;
}

// Pure card placement in top-left screen coordinates. Both hosts place the
// measured card (including padding), never the glyph bounds.

typedef struct { int left, top, right, bottom; } OverlayRect;

#if defined(__APPLE__) && defined(__OBJC__)
typedef NSRect PlacedRect;
static inline OverlayRect overlay_bounds(NSRect r) {
  OverlayRect bounds = {(int)NSMinX(r), (int)NSMinY(r), (int)NSMaxX(r), (int)NSMaxY(r)};
  return bounds;
}
#else
typedef OverlayRect PlacedRect;
static inline OverlayRect overlay_bounds(OverlayRect r) { return r; }
#endif

// Try each direction monotonically so cards near an edge cannot bounce
// between the same two neighbours. Never paint through an earlier label.
static inline int overlay_place(int x, int y, int w, int h, int sw, int sh, int gap,
                                const PlacedRect *placed, int count, OverlayRect *out) {
  if (count >= 64 || w > sw - 32 || h > sh - 32) return 0;
  if (x < 16) x = 16;
  if (y < 16) y = 16;
  if (x > sw - w - 16) x = sw - w - 16;
  if (y > sh - h - 16) y = sh - h - 16;
  int left = x, top = y, direction = 0;
  for (int round = 0; round < 16; ++round) {
    int j = 0;
    for (; j < count; ++j) {
      OverlayRect r = overlay_bounds(placed[j]);
      if (left + w <= r.left || left >= r.right || top + h <= r.top || top >= r.bottom) continue;
      if (direction == 0 && r.bottom + gap + h <= sh - 16) {
        top = r.bottom + gap;
      } else if (direction <= 1 && r.top - gap - h >= 16) {
        direction = 1;
        top = r.top - gap - h;
      } else if (direction <= 2 && r.right + gap + w <= sw - 16) {
        direction = 2;
        left = r.right + gap;
        top = y;
      } else if (r.left - gap - w >= 16) {
        direction = 3;
        left = r.left - gap - w;
        top = y;
      } else {
        return 0;
      }
      break;
    }
    if (j == count) {
      OverlayRect card = {left, top, left + w, top + h};
      *out = card;
      return 1;
    }
  }
  return 0;
}
