// Run the desktop's actual geometry code with three displays and no cursor API.
// cc -std=gnu11 -Wall -Wextra -Werror point_physical_win_test.c -lm
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef int32_t LONG;
typedef struct { LONG x, y; } POINT;
typedef struct { LONG left, top, right, bottom; } RECT;
typedef struct { size_t cbSize; RECT rcMonitor, rcWork; } MONITORINFO;
typedef struct { RECT bounds; double scale; } Display;
typedef const Display *HMONITOR;
enum { MONITOR_DEFAULTTONULL = 0 };

static const Display screens[] = {
  {{0, 0, 1920, 1080}, 1.0},
  {{1920, 0, 3840, 1080}, 1.5},
  {{-2560, -360, 0, 1080}, 2.0},
};
static HMONITOR MonitorFromPoint(POINT p, int option) {
  assert(option == MONITOR_DEFAULTTONULL);
  for (size_t i = 0; i < sizeof(screens) / sizeof(screens[0]); ++i) {
    RECT r = screens[i].bounds;
    if (p.x >= r.left && p.x < r.right && p.y >= r.top && p.y < r.bottom) return &screens[i];
  }
  return NULL;
}
static double pt_monitor_scale(HMONITOR m) { return m->scale; }
static int GetMonitorInfoW(HMONITOR m, MONITORINFO *mi) {
  assert(mi->cbSize == sizeof(*mi));
  mi->rcMonitor = mi->rcWork = m->bounds;
  mi->rcWork.bottom -= 60;
  return 1;
}

#include "point_physical_win.h"

int main(void) {
  POINT p;
  HMONITOR mon;
  double k, x, y, out[8];
  // 1950 physical on the right and 1300 physical on the primary both show up
  // as x=1300 DIP. Pixel selection must never reverse-map through this overlap.
  assert(pt_resolve_physical_point(1950, 75, &p, &mon, &k));
  assert(mon == &screens[1] && k == 1.5 && p.x == 1950 && p.y == 75);
  assert(pt_display_for_monitor(mon, k, out));
  assert(out[0] == 1280 && out[2] == 1280 && out[3] == 720 && out[4] == 1280 && out[7] == 680);
  assert(pt_physical_to_dip(1950, 75, &x, &y) == 1.5 && x == 1300 && y == 50);
  assert(pt_resolve_physical_point(1300, 50, &p, &mon, &k));
  assert(mon == &screens[0] && k == 1 && p.x == 1300 && p.y == 50);
  assert(pt_resolve_physical_point(-2500, -200, &p, &mon, &k));
  assert(mon == &screens[2] && k == 2.0 && p.x == -2500 && p.y == -200);
  assert(pt_display_for_monitor(mon, k, out));
  assert(out[0] == -1280 && out[1] == -180 && out[6] == 1280 && out[7] == 690);
  assert(pt_physical_to_dip(-2500.5, -200.5, &x, &y) == 2.0 && x == -1250.25 && y == -100.25);
  assert(!pt_resolve_physical_point(3840, 0, &p, &mon, &k));
  assert(!pt_resolve_physical_point(NAN, 0, &p, &mon, &k));
  assert(!pt_resolve_physical_point(1e80, 0, &p, &mon, &k));

  PtMonInfo display;
  RECT rect;
  assert(pt_resolve_physical_region(1920, 90, 60, 30, &display, &rect, &p));
  assert(display.mon == &screens[1] && display.scale == 1.5 && p.x == 1950 && p.y == 105);
  assert(rect.left == 1920 && rect.top == 90 && rect.right == 1980 && rect.bottom == 120);
  assert(pt_resolve_physical_region(3822, 1062, 18, 18, &display, &rect, &p));
  assert(!pt_resolve_physical_region(1920, 0, 17.9, 18, &display, &rect, &p));
  assert(!pt_resolve_physical_region(1920, 0, 18, 17, &display, &rect, &p));
  assert(pt_resolve_physical_region(-2560, -360, 24, 24, &display, &rect, &p));
  assert(display.mon == &screens[2] && display.scale == 2.0 && p.x == -2548 && p.y == -348);
  assert(!pt_resolve_physical_region(-2560, -360, 23, 24, &display, &rect, &p));
  assert(!pt_resolve_physical_region(1919, 10, 42, 20, &display, &rect, &p));
  assert(!pt_resolve_physical_region(3800, 0, 41, 24, &display, &rect, &p));
  assert(!pt_resolve_physical_region(-60, 10, 90, 30, &display, &rect, &p));
  assert(!pt_resolve_physical_region(0, 0, INFINITY, 24, &display, &rect, &p));
  puts("PASS physical point, preview and region on overlapping 100%, 150% and 200% displays");
  return 0;
}
