// The bridge receives physical desktop pixels from a Windows snapshot. Resolve
// them without consulting the cursor or searching overlapping DIP rectangles.
#ifndef COMMA_POINT_PHYSICAL_WIN_H
#define COMMA_POINT_PHYSICAL_WIN_H

typedef struct {
  HMONITOR mon;
  RECT rc_phys;
  double scale;
} PtMonInfo;

static int pt_resolve_physical_point(double x, double y, POINT *point, HMONITOR *mon, double *scale) {
  if (!isfinite(x) || !isfinite(y) || x < INT32_MIN || x > INT32_MAX ||
      y < INT32_MIN || y > INT32_MAX) return 0;
  POINT p = {(LONG)llround(x), (LONG)llround(y)};
  HMONITOR m = MonitorFromPoint(p, MONITOR_DEFAULTTONULL);
  if (!m) return 0;
  double k = pt_monitor_scale(m);
  if (!isfinite(k) || k <= 0.0) return 0;
  *point = p;
  *mon = m;
  *scale = k;
  return 1;
}

static int pt_resolve_physical_region(double x, double y, double w, double h,
                                      PtMonInfo *display, RECT *rect, POINT *center) {
  if (!isfinite(w) || !isfinite(h) || w <= 0.0 || h <= 0.0 ||
      !pt_resolve_physical_point(x + w / 2.0, y + h / 2.0, center, &display->mon, &display->scale)) return 0;
  MONITORINFO mi;
  memset(&mi, 0, sizeof(mi));
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(display->mon, &mi)) return 0;
  display->rc_phys = mi.rcMonitor;
  if (w < 12.0 * display->scale || h < 12.0 * display->scale ||
      x < mi.rcMonitor.left || y < mi.rcMonitor.top ||
      x + w > mi.rcMonitor.right || y + h > mi.rcMonitor.bottom) return 0;
  rect->left = (LONG)llround(x);
  rect->top = (LONG)llround(y);
  rect->right = (LONG)llround(x + w);
  rect->bottom = (LONG)llround(y + h);
  return 1;
}

// This conversion is only for the logical preview. Preserve fractional centers.
static double pt_physical_to_dip(double x, double y, double *dx, double *dy) {
  POINT p;
  HMONITOR mon;
  double k;
  if (!dx || !dy || !pt_resolve_physical_point(x, y, &p, &mon, &k)) return 0.0;
  *dx = x / k;
  *dy = y / k;
  return k;
}

static int pt_display_for_monitor(HMONITOR mon, double k, double *out) {
  if (!out || !mon || k <= 0.0) return 0;
  MONITORINFO mi;
  memset(&mi, 0, sizeof(mi));
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(mon, &mi)) return 0;
  out[0] = (double)mi.rcMonitor.left / k;
  out[1] = (double)mi.rcMonitor.top / k;
  out[2] = (double)(mi.rcMonitor.right - mi.rcMonitor.left) / k;
  out[3] = (double)(mi.rcMonitor.bottom - mi.rcMonitor.top) / k;
  out[4] = (double)mi.rcWork.left / k;
  out[5] = (double)mi.rcWork.top / k;
  out[6] = (double)(mi.rcWork.right - mi.rcWork.left) / k;
  out[7] = (double)(mi.rcWork.bottom - mi.rcWork.top) / k;
  return 1;
}
#endif
