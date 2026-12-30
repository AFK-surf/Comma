/* Windows Point-to-Ask native layer: selection-scoped preview, bounded UIA probing,
 * mixed-DPI coordinate alignment, lock/unlock revocation, password-manager fail-closed,
 * external foreground HWND restore, 32x32 WIC PNG app icons, and WGC per-window HDR->SDR
 * crop screenshots with Z-order occlusion and UIA subtree safety verification (<=16KiB JSON). */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_6.h>
#include <dwmapi.h>
#include <objbase.h>
#include <oleauto.h>
#include <roapi.h>
#include <shellapi.h>
#include <shlwapi.h>
#include <tlhelp32.h>
#include <uiautomation.h>
#include <wincodec.h>
#include <windows.foundation.h>
#include <windows.graphics.capture.h>
#include <windows.graphics.capture.interop.h>
#include <windows.graphics.directx.direct3d11.h>
#include <windows.graphics.directx.direct3d11.interop.h>
#include <wtsapi32.h>
#include <ctype.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "point_cua_overlay_win.h"

static_assert(PT_WS_POPUP == WS_POPUP && PT_WS_CAPTION == WS_CAPTION && PT_WS_THICKFRAME == WS_THICKFRAME &&
              PT_WS_EX_LAYERED == WS_EX_LAYERED && PT_WS_EX_TRANSPARENT == WS_EX_TRANSPARENT &&
              PT_WS_EX_NOACTIVATE == WS_EX_NOACTIVATE && PT_WS_EX_TOOLWINDOW == WS_EX_TOOLWINDOW,
              "Point to Ask cursor styles must match the Windows SDK");
static_assert(PT_CUA_EXE_BYTES >= 3 * MAX_PATH * 2, "CUA path buffer must hold the full UTF-8 path");

#ifndef DWMWA_EXTENDED_FRAME_BOUNDS
#define DWMWA_EXTENDED_FRAME_BOUNDS 9
#endif
#ifndef DWMWA_CLOAKED
#define DWMWA_CLOAKED 14
#endif
#ifndef WTS_CONSOLE_DISCONNECT
#define WTS_CONSOLE_DISCONNECT 0x2
#endif
#ifndef WTS_REMOTE_DISCONNECT
#define WTS_REMOTE_DISCONNECT 0x4
#endif
#ifndef WTS_SESSION_LOCK
#define WTS_SESSION_LOCK 0x7
#endif
#ifndef WTS_SESSION_UNLOCK
#define WTS_SESSION_UNLOCK 0x8
#endif
#ifndef NOTIFY_FOR_THIS_SESSION
#define NOTIFY_FOR_THIS_SESSION 0
#endif

// ---- Pure geometry, climb, identifier, and JSON helpers (unit-tested directly) ----

typedef struct { double x, y, w, h; } PtRect;
typedef struct { double x, y; } PtPoint;
typedef struct { PtRect bounds; double alpha; int is_self_overlay; } PtWinLayer;
typedef struct { int climbing; int has_bounds; PtRect bounds; } PtClimbState;

static int pt_rect_valid(PtRect r) {
  return isfinite(r.x) && isfinite(r.y) && isfinite(r.w) && isfinite(r.h) && r.w > 1.0 && r.h > 1.0;
}

static int pt_rect_contains(PtRect r, PtPoint pt) {
  return isfinite(pt.x) && isfinite(pt.y) && pt_rect_valid(r) &&
         pt.x >= r.x && pt.x < r.x + r.w && pt.y >= r.y && pt.y < r.y + r.h;
}

static int pt_rect_contains_tol(PtRect r, PtPoint pt, double tol) {
  return isfinite(pt.x) && isfinite(pt.y) && pt_rect_valid(r) &&
         pt.x >= r.x - tol && pt.x <= r.x + r.w + tol &&
         pt.y >= r.y - tol && pt.y <= r.y + r.h + tol;
}

static int pt_rect_intersect(PtRect a, PtRect b, PtRect *out) {
  if (!pt_rect_valid(a) || !pt_rect_valid(b)) return 0;
  double x0 = a.x > b.x ? a.x : b.x;
  double y0 = a.y > b.y ? a.y : b.y;
  double x1 = (a.x + a.w) < (b.x + b.w) ? (a.x + a.w) : (b.x + b.w);
  double y1 = (a.y + a.h) < (b.y + b.h) ? (a.y + a.h) : (b.y + b.h);
  if (x1 <= x0 || y1 <= y0) return 0;
  if (out) {
    out->x = x0;
    out->y = y0;
    out->w = x1 - x0;
    out->h = y1 - y0;
  }
  return 1;
}

static int pt_same_rect(PtRect a, PtRect b) {
  return a.w > 0.0 && a.h > 0.0 && b.w > 0.0 && b.h > 0.0 &&
         fabs(a.x - b.x) <= 3.0 && fabs(a.y - b.y) <= 3.0 &&
         fabs(a.w - b.w) <= 3.0 && fabs(a.h - b.h) <= 3.0;
}

static int pt_is_visible_window(PtRect b, double alpha) {
  return pt_rect_valid(b) && alpha > 0.01;
}

[[maybe_unused]] static int pt_pick_top_window(const PtWinLayer *wins, size_t n, PtPoint pt) {
  for (size_t i = 0; i < n; ++i) {
    if (wins[i].is_self_overlay) continue;
    if (pt_is_visible_window(wins[i].bounds, wins[i].alpha) && pt_rect_contains(wins[i].bounds, pt)) {
      return (int)i;
    }
  }
  return -1;
}

static int pt_clip_region_bounds(PtRect d, PtRect winB, PtRect *out) {
  if (!out || !isfinite(d.x) || !isfinite(d.y) || !isfinite(d.w) || !isfinite(d.h) ||
      d.w < 12.0 || d.h < 12.0 || !pt_rect_valid(winB)) {
    return 0;
  }
  PtRect c = {0, 0, 0, 0};
  if (!pt_rect_intersect(d, winB, &c) || c.w < 12.0 || c.h < 12.0) return 0;
  *out = c;
  return 1;
}

static int pt_click_focus_bounds(PtPoint clickPt, PtRect winB, PtRect *out, double maxW, double maxH) {
  if (!out || !isfinite(clickPt.x) || !isfinite(clickPt.y) ||
      !pt_rect_valid(winB) || !isfinite(maxW) || !isfinite(maxH) ||
      winB.w < 12.0 || winB.h < 12.0 || maxW < 12.0 || maxH < 12.0 ||
      !pt_rect_contains(winB, clickPt)) {
    return 0;
  }
  double w = fmin(maxW, winB.w);
  double h = fmin(maxH, winB.h);
  double x = fmin(fmax(clickPt.x - w * 0.5, winB.x), winB.x + winB.w - w);
  double y = fmin(fmax(clickPt.y - h * 0.5, winB.y), winB.y + winB.h - h);
  out->x = x;
  out->y = y;
  out->w = w;
  out->h = h;
  return 1;
}

typedef struct {
  int is_visible;
  int is_iconic;
  int is_cloaked;
  DWORD style;
  DWORD ex_style;
  int lwa_ok;
  DWORD lwa_flags;
  BYTE lwa_alpha;
  int is_self_pid;
  int is_bound_point_ask;
  int is_desktop_bg;
  int has_rect;
  RECT phys_rect;
  int is_password_manager;
  int is_trusted_cua_overlay;
} PtWinVisInfo;

// Separates mouse hit-testing (`for_occlusion == 0`) from visual occlusion (`for_occlusion == 1`).
// Click-through alone does not rule out visual occlusion. Exclude the bound Point to Ask
// overlay/panel and the bundled driver's cursor. Other visible windows still fail closed
// when their bounds are unknown.
static int pt_window_visible_for_role(const PtWinVisInfo *v, int for_occlusion) {
  if (!v || !v->is_visible || v->is_iconic || v->is_cloaked || v->is_desktop_bg) return 0;
  if ((v->ex_style & WS_EX_LAYERED) != 0 && v->lwa_ok && (v->lwa_flags & LWA_ALPHA) != 0 && v->lwa_alpha <= 3) {
    return 0;
  }
  if (!for_occlusion) {
    if ((v->ex_style & WS_EX_LAYERED) != 0 && (v->ex_style & WS_EX_TRANSPARENT) != 0) return 0;
    if (v->is_self_pid && (v->is_bound_point_ask ||
                           ((v->ex_style & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT)) != 0 ||
                            ((v->style & WS_POPUP) != 0 && (v->style & WS_THICKFRAME) == 0 && (v->style & WS_CAPTION) == 0)))) {
      return 0;
    }
    return v->has_rect ? 1 : 0;
  }
  if (v->is_self_pid && v->is_bound_point_ask) return 0;
  if (v->is_trusted_cua_overlay) return 0;
  return 1;
}

static int pt_phys_rects_intersect(RECT a, RECT b, RECT *out);

static int pt_phys_rect_contained_in(RECT inner, RECT outer) {
  return inner.right > inner.left && inner.bottom > inner.top &&
         outer.right > outer.left && outer.bottom > outer.top &&
         inner.left >= outer.left && inner.top >= outer.top &&
         inner.right <= outer.right && inner.bottom <= outer.bottom;
}

// Single-layer visual occlusion step shared 1:1 between production EnumWindows (`pt_enum_occlusion`)
// and unit tests (`pt_eval_occlusion_layers`).
// Returns: 0 = continue walking, 1 = stop walk (target reached or confirmed protected occluder),
//          2 = visible intersecting higher window whose password-manager status still needs resolving.
static int pt_occlusion_step(const PtWinVisInfo *vis, int has_pid, RECT clip_phys, int is_target,
                             int *found_target, int *occluded, int *occ_protected) {
  if (is_target) {
    if (has_pid && pt_window_visible_for_role(vis, 1) && vis->has_rect) {
      *found_target = 1;
    }
    return 1;
  }
  if (!pt_window_visible_for_role(vis, 1)) return 0;
  // Visible higher window whose bounds or PID cannot be read -> fail-closed protected occluder.
  if (!has_pid || !vis->has_rect) {
    *occluded = 1;
    *occ_protected = 1;
    return 1;
  }
  if (pt_phys_rects_intersect(vis->phys_rect, clip_phys, NULL)) {
    *occluded = 1;
    if (vis->is_password_manager) {
      *occ_protected = 1;
      return 1;
    }
    return 2;
  }
  return 0;
}

// Evaluates visual occlusion across Z-ordered layers [0..target_idx] using the exact same
// per-layer step as production `pt_enum_occlusion`.
// Returns 1 if occluded (or target itself is not visibly present), 0 if exposed.
[[maybe_unused]] static int pt_eval_occlusion_layers(const PtWinVisInfo *layers, size_t count, size_t target_idx,
                                    RECT clip_phys, int *out_occ_protected) {
  if (out_occ_protected) *out_occ_protected = 0;
  if (!layers || target_idx >= count) return 1;
  int found_target = 0;
  int occluded = 0;
  int occ_prot = 0;
  for (size_t i = 0; i <= target_idx; ++i) {
    int rc = pt_occlusion_step(&layers[i], 1, clip_phys, i == target_idx,
                               &found_target, &occluded, &occ_prot);
    if (rc == 1) break;
  }
  if (occluded) {
    if (out_occ_protected) *out_occ_protected = occ_prot;
    return 1;
  }
  return found_target ? 0 : 1;
}

// Strict 1:1 physical pixel crop mapping: rejects truncated frames (content > pool or tex)
// and rejects any size mismatch between WGC frame content, pool, and verified window bounds.
static int pt_compute_exact_pixel_crop_rect(RECT win_phys, RECT crop_phys,
                                            UINT pool_w, UINT pool_h,
                                            UINT content_w, UINT content_h,
                                            UINT tex_w, UINT tex_h,
                                            RECT *out_px) {
  if (!out_px || pool_w == 0 || pool_h == 0 || content_w == 0 || content_h == 0 || tex_w == 0 || tex_h == 0) {
    return 0;
  }
  LONG win_w = win_phys.right - win_phys.left;
  LONG win_h = win_phys.bottom - win_phys.top;
  if (win_w <= 1 || win_h <= 1) return 0;
  if (content_w > tex_w || content_h > tex_h || content_w > pool_w || content_h > pool_h) return 0;
  if (content_w != pool_w || content_h != pool_h) return 0;
  if (content_w != (UINT)win_w || content_h != (UINT)win_h) return 0;
  if (crop_phys.left < win_phys.left || crop_phys.top < win_phys.top ||
      crop_phys.right > win_phys.right || crop_phys.bottom > win_phys.bottom ||
      crop_phys.right <= crop_phys.left || crop_phys.bottom <= crop_phys.top) {
    return 0;
  }
  out_px->left = crop_phys.left - win_phys.left;
  out_px->top = crop_phys.top - win_phys.top;
  out_px->right = crop_phys.right - win_phys.left;
  out_px->bottom = crop_phys.bottom - win_phys.top;
  if (out_px->left < 0 || out_px->top < 0 ||
      out_px->right > (LONG)content_w || out_px->bottom > (LONG)content_h ||
      out_px->right <= out_px->left || out_px->bottom <= out_px->top) {
    return 0;
  }
  return 1;
}

static double pt_monitor_scale(HMONITOR mon);
#include "point_physical_win.h"
#include "point_app_name_win.h"

static int pt_mon_matches_overlay_dip(PtMonInfo m, PtRect ov_dip) {
  if (!m.mon || m.scale <= 0.0 || !pt_rect_valid(ov_dip)) return 0;
  double mx = (double)m.rc_phys.left / m.scale;
  double my = (double)m.rc_phys.top / m.scale;
  double mw = (double)(m.rc_phys.right - m.rc_phys.left) / m.scale;
  double mh = (double)(m.rc_phys.bottom - m.rc_phys.top) / m.scale;
  if (fabs(ov_dip.x - mx) > 2.5 || fabs(ov_dip.w - mw) > 2.5) return 0;
  int exact_full = fabs(ov_dip.y - my) <= 2.5 && fabs(ov_dip.h - mh) <= 2.5;
  int inset_full = fabs(ov_dip.y - (my + 2.0)) <= 2.5 && fabs(ov_dip.h - (mh - 2.0)) <= 2.5;
  return exact_full || inset_full;
}

static int pt_match_monitor_for_overlay(const PtMonInfo *mons, size_t n, PtRect ov_dip,
                                        HMONITOR hint_mon, size_t *out_idx) {
  if (!mons || n == 0 || !pt_rect_valid(ov_dip)) return 0;
  if (hint_mon) {
    for (size_t i = 0; i < n; ++i) {
      if (mons[i].mon == hint_mon && pt_mon_matches_overlay_dip(mons[i], ov_dip)) {
        if (out_idx) *out_idx = i;
        return 1;
      }
    }
  }
  size_t found = 0;
  size_t last = 0;
  for (size_t i = 0; i < n; ++i) {
    if (pt_mon_matches_overlay_dip(mons[i], ov_dip)) {
      ++found;
      last = i;
    }
  }
  if (found == 1) {
    if (out_idx) *out_idx = last;
    return 1;
  }
  return 0;
}

enum {
  PT_BIND_NONE = 0,
  PT_BIND_OK = 1,
  PT_BIND_FAILED = -1,
};

typedef struct {
  int bind_state; // PT_BIND_NONE / PT_BIND_OK / PT_BIND_FAILED
  PtMonInfo mon;
  int has_overlay_client;
  PtRect overlay_dip;
  RECT overlay_client_phys;
} PtOverlayBind;

// Resolves a drag-select DIP rectangle to an exact monitor and physical rectangle.
// When bound via the overlay window's client area, maps local endpoints (`drag_dip - overlay_dip`)
// from `overlay_client_phys` with `llround` (matching Invar `win_app.c:2302,6577` at fractional
// 125%/175% DPI scales) and rejects any pixel outside `overlay_client_phys ∩ bound.rc_phys`.
// Explicit bind failures (`PT_BIND_FAILED`) always fail closed instead of falling back to unbound.
static int pt_resolve_region_on_monitors(const PtMonInfo *mons, size_t n,
                                         const PtOverlayBind *bind,
                                         PtRect drag_dip,
                                         PtMonInfo *out_mon, RECT *out_drag_phys,
                                         const char **out_err) {
  if (out_err) *out_err = "bounds_invalid";
  if (!mons || n == 0 || !isfinite(drag_dip.x) || !isfinite(drag_dip.y) ||
      !isfinite(drag_dip.w) || !isfinite(drag_dip.h) || drag_dip.w < 12.0 || drag_dip.h < 12.0) {
    return 0;
  }
  if (bind && bind->bind_state == PT_BIND_FAILED) {
    if (out_err) *out_err = "target_changed";
    return 0;
  }
  if (bind && bind->bind_state == PT_BIND_OK) {
    if (!bind->mon.mon || bind->mon.scale <= 0.0) {
      if (out_err) *out_err = "target_changed";
      return 0;
    }
    int matched = 0;
    for (size_t i = 0; i < n; ++i) {
      if (mons[i].mon == bind->mon.mon) {
        if (mons[i].rc_phys.left == bind->mon.rc_phys.left &&
            mons[i].rc_phys.top == bind->mon.rc_phys.top &&
            mons[i].rc_phys.right == bind->mon.rc_phys.right &&
            mons[i].rc_phys.bottom == bind->mon.rc_phys.bottom &&
            fabs(mons[i].scale - bind->mon.scale) <= 1e-4) {
          matched = 1;
        }
        break;
      }
    }
    if (!matched) {
      if (out_err) *out_err = "target_changed";
      return 0;
    }
    double k = bind->mon.scale;
    RECT visible_limit = bind->mon.rc_phys;
    RECT dp = {0, 0, 0, 0};
    if (bind->has_overlay_client) {
      if (!pt_rect_valid(bind->overlay_dip) ||
          !pt_phys_rects_intersect(bind->mon.rc_phys, bind->overlay_client_phys, &visible_limit)) {
        if (out_err) *out_err = "target_changed";
        return 0;
      }
      double lx0 = drag_dip.x - bind->overlay_dip.x;
      double ly0 = drag_dip.y - bind->overlay_dip.y;
      double lx1 = (drag_dip.x + drag_dip.w) - bind->overlay_dip.x;
      double ly1 = (drag_dip.y + drag_dip.h) - bind->overlay_dip.y;
      dp.left = bind->overlay_client_phys.left + (LONG)llround(lx0 * k);
      dp.top = bind->overlay_client_phys.top + (LONG)llround(ly0 * k);
      dp.right = bind->overlay_client_phys.left + (LONG)llround(lx1 * k);
      dp.bottom = bind->overlay_client_phys.top + (LONG)llround(ly1 * k);
    } else {
      double ox = (double)bind->mon.rc_phys.left / k;
      double oy = (double)bind->mon.rc_phys.top / k;
      dp.left = bind->mon.rc_phys.left + (LONG)llround((drag_dip.x - ox) * k);
      dp.top = bind->mon.rc_phys.top + (LONG)llround((drag_dip.y - oy) * k);
      dp.right = bind->mon.rc_phys.left + (LONG)llround((drag_dip.x + drag_dip.w - ox) * k);
      dp.bottom = bind->mon.rc_phys.top + (LONG)llround((drag_dip.y + drag_dip.h - oy) * k);
    }
    if (!pt_phys_rect_contained_in(dp, visible_limit)) {
      if (out_err) *out_err = "bounds_invalid";
      return 0;
    }
    if (out_mon) *out_mon = bind->mon;
    if (out_drag_phys) *out_drag_phys = dp;
    if (out_err) *out_err = NULL;
    return 1;
  }

  double cx_dip = drag_dip.x + drag_dip.w * 0.5;
  double cy_dip = drag_dip.y + drag_dip.h * 0.5;
  size_t found = 0;
  size_t match_idx = 0;
  for (size_t i = 0; i < n; ++i) {
    if (mons[i].scale <= 0.0) continue;
    LONG px = (LONG)llround(cx_dip * mons[i].scale);
    LONG py = (LONG)llround(cy_dip * mons[i].scale);
    if (px >= mons[i].rc_phys.left && px < mons[i].rc_phys.right &&
        py >= mons[i].rc_phys.top && py < mons[i].rc_phys.bottom) {
      ++found;
      match_idx = i;
    }
  }
  if (found == 0) {
    if (out_err) *out_err = "no_window";
    return 0;
  }
  if (found > 1) {
    if (out_err) *out_err = "bounds_invalid";
    return 0;
  }
  double k = mons[match_idx].scale;
  double ox = (double)mons[match_idx].rc_phys.left / k;
  double oy = (double)mons[match_idx].rc_phys.top / k;
  RECT dp = {
      mons[match_idx].rc_phys.left + (LONG)llround((drag_dip.x - ox) * k),
      mons[match_idx].rc_phys.top + (LONG)llround((drag_dip.y - oy) * k),
      mons[match_idx].rc_phys.left + (LONG)llround((drag_dip.x + drag_dip.w - ox) * k),
      mons[match_idx].rc_phys.top + (LONG)llround((drag_dip.y + drag_dip.h - oy) * k),
  };
  if (!pt_phys_rect_contained_in(dp, mons[match_idx].rc_phys)) {
    if (out_err) *out_err = "bounds_invalid";
    return 0;
  }
  if (out_mon) *out_mon = mons[match_idx];
  if (out_drag_phys) *out_drag_phys = dp;
  if (out_err) *out_err = NULL;
  return 1;
}

static int pt_read_entry_allowed(int mode, int is_current, int session_active) {
  if (!is_current) return 0;
  if (mode != 0 && !session_active) return 0;
  return 1;
}

static void pt_finalize_read_output(int mode, int is_current, int session_active,
                                    char **out_json, long long *len) {
  if (!out_json || !*out_json) return;
  if (!pt_read_entry_allowed(mode, is_current, session_active)) {
    free(*out_json);
    *out_json = NULL;
    if (len) *len = 0;
  }
}

// Clips a local-click or window-only click crop rectangle against the target window and
// ensures every pixel lies inside `mon_rc` (zero off-screen pixels enter WGC).
static int pt_visible_click_crop_phys(RECT win_phys, RECT mon_rc, RECT raw_crop_phys,
                                      RECT *out_clipped_phys) {
  if (!out_clipped_phys) return 0;
  RECT win_crop = {0, 0, 0, 0};
  if (!pt_phys_rects_intersect(raw_crop_phys, win_phys, &win_crop)) return 0;
  if (!pt_phys_rect_contained_in(win_crop, mon_rc)) return 0;
  *out_clipped_phys = win_crop;
  return 1;
}

static int pt_compute_half_size(UINT imgW, UINT imgH, UINT *outW, UINT *outH) {
  if (!outW || !outH || (imgW <= 1 && imgH <= 1)) return 0;
  UINT nw = imgW / 2;
  if (nw < 1) nw = 1;
  UINT nh = imgH / 2;
  if (nh < 1) nh = 1;
  *outW = nw;
  *outH = nh;
  return (nw < imgW || nh < imgH) ? 1 : 0;
}

static int pt_rects_close_phys(RECT a, RECT b, LONG tol) {
  return labs(a.left - b.left) <= tol && labs(a.top - b.top) <= tol &&
         labs(a.right - b.right) <= tol && labs(a.bottom - b.bottom) <= tol;
}

static int pt_phys_rects_intersect(RECT a, RECT b, RECT *out) {
  LONG x0 = a.left > b.left ? a.left : b.left;
  LONG y0 = a.top > b.top ? a.top : b.top;
  LONG x1 = a.right < b.right ? a.right : b.right;
  LONG y1 = a.bottom < b.bottom ? a.bottom : b.bottom;
  if (x1 <= x0 || y1 <= y0) return 0;
  if (out) {
    out->left = x0;
    out->top = y0;
    out->right = x1;
    out->bottom = y1;
  }
  return 1;
}

static int pt_is_chromium_d3d_child_class(const wchar_t *cls) {
  return cls && _wcsicmp(cls, L"Intermediate D3D Window") == 0;
}

static float pt_f16_to_f32(uint16_t h) {
  uint32_t sign = ((uint32_t)(h & 0x8000u)) << 16;
  uint32_t exp = (uint32_t)((h >> 10) & 0x1Fu);
  uint32_t mant = (uint32_t)(h & 0x03FFu);
  uint32_t bits = 0;
  if (exp == 0) {
    if (mant == 0) {
      bits = sign;
    } else {
      exp = 1;
      while ((mant & 0x0400u) == 0) {
        mant <<= 1;
        --exp;
      }
      mant &= 0x03FFu;
      bits = sign | ((exp + 112u) << 23) | (mant << 13);
    }
  } else if (exp == 31u) {
    bits = sign | 0x7F800000u | (mant << 13);
  } else {
    bits = sign | ((exp + 112u) << 23) | (mant << 13);
  }
  float f = 0.0f;
  memcpy(&f, &bits, sizeof(f));
  return f;
}

static uint8_t pt_linear_to_srgb_u8(float lin) {
  if (isnan(lin) || lin <= 0.0f) return 0;
  if (isinf(lin) || lin >= 1.0f) return 255;
  float s = (lin <= 0.0031308f) ? (lin * 12.92f) : (1.055f * powf(lin, 1.0f / 2.4f) - 0.055f);
  if (s <= 0.0f) return 0;
  if (s >= 1.0f) return 255;
  long q = lroundf(s * 255.0f);
  if (q < 0) q = 0;
  if (q > 255) q = 255;
  return (uint8_t)q;
}

static void pt_hdr_build_lut(float white, uint8_t lut[65536]) {
  if (!isfinite(white) || white < 1.0f) white = 1.0f;
  float inv_white = 1.0f / white;
  for (uint32_t i = 0; i < 65536u; ++i) {
    float v = pt_f16_to_f32((uint16_t)i);
    if (isnan(v) || v <= 0.0f) {
      lut[i] = 0;
    } else if (isinf(v)) {
      lut[i] = 255;
    } else {
      lut[i] = pt_linear_to_srgb_u8(v * inv_white);
    }
  }
}

static void pt_convert_fp16_row_to_bgra8(const uint16_t *src_rgba16f, uint8_t *dst_bgra8, UINT width,
                                         const uint8_t lut[65536]) {
  for (UINT x = 0; x < width; ++x) {
    const uint16_t *s = src_rgba16f + (size_t)x * 4;
    uint8_t *d = dst_bgra8 + (size_t)x * 4;
    d[0] = lut[s[2]];
    d[1] = lut[s[1]];
    d[2] = lut[s[0]];
    d[3] = 255;
  }
}

static int pt_contains_icase(const char *hay, const char *needle) {
  if (!hay || !needle || !*needle) return 0;
  size_t nlen = strlen(needle);
  for (const char *p = hay; *p; ++p) {
    size_t i = 0;
    while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) ++i;
    if (i == nlen) return 1;
  }
  return 0;
}

static int pt_is_password_manager_id(const char *id) {
  static const char *const kManagers[] = {
      "1password",          "bitwarden", "keepass",   "dashlane",      "lastpass",
      "roboform",           "enpass",    "nordpass",  "protonpass",    "keeper",
      "credentialuibroker", "lockapp",   "consent",   "keychainaccess", "com.apple.passwords",
  };
  if (!id || !*id) return 0;
  for (size_t i = 0; i < sizeof(kManagers) / sizeof(kManagers[0]); ++i) {
    if (pt_contains_icase(id, kManagers[i])) return 1;
  }
  return 0;
}

static int pt_is_password_class(const char *cls) {
  if (!cls || !*cls) return 0;
  return pt_contains_icase(cls, "passwordbox") ||
         pt_contains_icase(cls, "passwordedit") ||
         pt_contains_icase(cls, "axsecuretextfield");
}

static int pt_is_password_window_class(const wchar_t *cls) {
  if (!cls || !*cls) return 0;
  return _wcsicmp(cls, L"Credential Dialog Xaml Host") == 0;
}

typedef enum {
  PT_SAFETY_PROTECTED = -1,
  PT_SAFETY_UNKNOWN = 0,
  PT_SAFETY_SAFE = 1,
  PT_SAFETY_OTHER_WINDOW = 2,
} PtSafety;

static PtSafety pt_classify_uia_safety(int is_pw_ok, int is_pw, int cls_ok, const char *cls) {
  if (is_pw_ok && is_pw) return PT_SAFETY_PROTECTED;
  if (cls_ok && cls && pt_is_password_class(cls)) return PT_SAFETY_PROTECTED;
  if (!is_pw_ok || !cls_ok) return PT_SAFETY_UNKNOWN;
  return PT_SAFETY_SAFE;
}

static int pt_pid_matches_bound(int pid_ok, DWORD node_pid, DWORD real_pid, DWORD host_pid) {
  if (!pid_ok || node_pid == 0) return 0;
  return node_pid == real_pid || node_pid == host_pid;
}

static const wchar_t *pt_wide_basename(const wchar_t *path) {
  if (!path) return L"";
  const wchar_t *base = path;
  for (const wchar_t *p = path; *p; ++p) {
    if (*p == L'\\' || *p == L'/') base = p + 1;
  }
  return base;
}

static int pt_wts_event_revokes(WPARAM wp) {
  return wp == WTS_SESSION_LOCK || wp == WTS_SESSION_UNLOCK ||
         wp == WTS_CONSOLE_DISCONNECT || wp == WTS_REMOTE_DISCONNECT;
}

static int pt_eval_session_begin(int wts_ready, int sys_locked) {
  return (wts_ready && !sys_locked) ? 0 : 1;
}

static int pt_eval_revoked_state(LONG session_locked, int wts_registered, int sys_locked) {
  if (session_locked == 1 || sys_locked) return 1;
  if (session_locked == 0 && !wts_registered) return 1;
  return 0;
}

static int pt_should_restore_fg(int cur_is_self_overlay, HWND cur, HWND target, int target_valid,
                                DWORD now_pid, DWORD target_pid, int ct_match) {
  if (!cur_is_self_overlay || !cur || !target || cur == target) return 0;
  if (!target_valid || now_pid == 0 || now_pid != target_pid || !ct_match) return 0;
  return 1;
}

static int pt_focus_belongs_to_window(HWND focus_root, HWND expected_top, DWORD focus_pid,
                                      DWORD real_pid, DWORD host_pid) {
  if (!focus_root || !expected_top || focus_root != expected_top) return 0;
  return focus_pid != 0 && (focus_pid == real_pid || focus_pid == host_pid);
}

static int pt_valid_bundle_id(const char *s) {
  if (!s || !*s) return 0;
  if (!isalnum((unsigned char)s[0])) return 0;
  size_t n = 0;
  for (; s[n]; ++n) {
    if (n >= 128) return 0;
    unsigned char c = (unsigned char)s[n];
    if (!isalnum(c) && c != '.' && c != '_' && c != '-') return 0;
  }
  return n > 0;
}

static int pt_make_win_bundle_id(const char *exe_name, char *out, size_t cap) {
  if (!out || cap < 8) return 0;
  if (!exe_name || !*exe_name) {
    snprintf(out, cap, "win.unknown");
    return 1;
  }
  const char *base = exe_name;
  for (const char *p = exe_name; *p; ++p) {
    if (*p == '\\' || *p == '/') base = p + 1;
  }
  size_t len = strlen(base);
  if (len > 4 && _stricmp(base + len - 4, ".exe") == 0) len -= 4;
  size_t pos = 0;
  const char *prefix = "win.";
  while (*prefix && pos + 1 < cap) out[pos++] = *prefix++;
  size_t stem_start = pos;
  for (size_t i = 0; i < len && pos + 1 < cap && pos < 127; ++i) {
    unsigned char c = (unsigned char)base[i];
    if (isalnum(c) || c == '.' || c == '_') {
      out[pos++] = (char)tolower(c);
    } else if (pos > stem_start && out[pos - 1] != '-') {
      out[pos++] = '-';
    }
  }
  while (pos > stem_start && (out[pos - 1] == '-' || out[pos - 1] == '.')) --pos;
  out[pos] = '\0';
  if (pos == stem_start || !pt_valid_bundle_id(out)) {
    snprintf(out, cap, "win.unknown");
  }
  return 1;
}

static int pt_clip_local_bounds(PtRect b, PtRect winB, PtPoint pt, PtRect *out) {
  if (!pt_rect_valid(winB) || !pt_rect_contains(b, pt)) return 0;
  PtRect c = {0, 0, 0, 0};
  if (!pt_rect_intersect(b, winB, &c) || !pt_rect_contains(c, pt) || c.w <= 1.0 || c.h <= 1.0) return 0;
  if (c.w * c.h >= winB.w * winB.h * 0.8) return 0;
  *out = c;
  return 1;
}

static int pt_eval_climb_step(int depth, const char *role, int bounded, PtRect rawB,
                              PtRect winB, PtPoint pt, PtClimbState *st) {
  if (!role) role = "";
  PtRect c = {0, 0, 0, 0};
  int valid = bounded && pt_clip_local_bounds(rawB, winB, pt, &c);
  if (depth == 0) {
    st->has_bounds = valid;
    if (valid) {
      st->bounds = c;
      st->climbing = (strcmp(role, "AXStaticText") == 0 || strcmp(role, "AXImage") == 0 ||
                      strcmp(role, "AXLink") == 0 || c.h < 28.0);
    } else {
      st->climbing = !bounded;
    }
    return valid;
  }
  if (!st->climbing || !valid || strcmp(role, "AXScrollArea") == 0 ||
      strcmp(role, "AXSplitGroup") == 0 || strcmp(role, "AXWebArea") == 0 ||
      strcmp(role, "AXWindow") == 0) {
    st->climbing = 0;
    return 0;
  }
  double winArea = winB.w * winB.h;
  int ok = 0;
  if (strcmp(role, "AXGroup") == 0) {
    double maxW = winB.w * 0.7;
    if (900.0 < maxW) maxW = 900.0;
    double maxH = winB.h * 0.7;
    if (500.0 < maxH) maxH = 500.0;
    ok = (c.w <= maxW && c.h <= maxH);
  } else if (strcmp(role, "AXRow") == 0 || strcmp(role, "AXCell") == 0 || strcmp(role, "AXListItem") == 0) {
    ok = (c.h <= 400.0 && c.w * c.h < winArea * 0.6);
  }
  if (ok) {
    st->has_bounds = 1;
    st->bounds = c;
    if (depth >= 4 || strcmp(role, "AXGroup") != 0 || c.h >= 28.0) st->climbing = 0;
    return 1;
  }
  st->climbing = 0;
  return 0;
}

static const char *pt_uia_role_name(CONTROLTYPEID ct, double h_dip) {
  switch (ct) {
    case UIA_TextControlTypeId: return "AXStaticText";
    case UIA_ImageControlTypeId: return "AXImage";
    case UIA_HyperlinkControlTypeId: return "AXLink";
    case UIA_ButtonControlTypeId:
    case UIA_SplitButtonControlTypeId: return "AXButton";
    case UIA_CheckBoxControlTypeId: return "AXCheckBox";
    case UIA_RadioButtonControlTypeId: return "AXRadioButton";
    case UIA_EditControlTypeId: return h_dip >= 48.0 ? "AXTextArea" : "AXTextField";
    case UIA_DocumentControlTypeId: return "AXWebArea";
    case UIA_ComboBoxControlTypeId: return "AXComboBox";
    case UIA_ListItemControlTypeId:
    case UIA_TreeItemControlTypeId:
    case UIA_DataItemControlTypeId: return "AXListItem";
    case UIA_DataGridControlTypeId:
    case UIA_TableControlTypeId:
    case UIA_ListControlTypeId:
    case UIA_TreeControlTypeId: return "AXScrollArea";
    case UIA_HeaderItemControlTypeId: return "AXCell";
    case UIA_MenuItemControlTypeId: return "AXMenuItem";
    case UIA_TabItemControlTypeId: return "AXTab";
    case UIA_SliderControlTypeId: return "AXSlider";
    case UIA_ProgressBarControlTypeId: return "AXProgressIndicator";
    case UIA_WindowControlTypeId: return "AXWindow";
    default: return "AXGroup";
  }
}

static int pt_is_self_overlay_style(DWORD style, DWORD ex_style) {
  if ((ex_style & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT)) != 0) return 1;
  if ((style & WS_POPUP) != 0 && (style & WS_THICKFRAME) == 0 && (style & WS_CAPTION) == 0) return 1;
  return 0;
}

static int pt_is_secure_desktop_name(const wchar_t *name) {
  if (!name || !*name) return 1;
  return _wcsicmp(name, L"Winlogon") == 0 || _wcsicmp(name, L"Screen-saver") == 0;
}

// ---- Dynamic UTF-8 buffer & JSON writer ----

struct PtBuf {
  char *data;
  size_t len;
  size_t cap;
  int oom;
};

static void pt_buf_init(PtBuf *b) {
  b->data = NULL;
  b->len = 0;
  b->cap = 0;
  b->oom = 0;
}

static void pt_buf_free(PtBuf *b) {
  free(b->data);
  b->data = NULL;
  b->len = 0;
  b->cap = 0;
}

static int pt_buf_reserve(PtBuf *b, size_t extra) {
  if (b->oom) return 0;
  if (extra > SIZE_MAX - b->len - 1) {
    b->oom = 1;
    return 0;
  }
  size_t need = b->len + extra + 1;
  if (need <= b->cap) return 1;
  size_t next = b->cap ? b->cap * 2 : 256;
  while (next < need) {
    if (next > SIZE_MAX / 2) {
      next = need;
      break;
    }
    next *= 2;
  }
  char *p = (char *)realloc(b->data, next);
  if (!p) {
    b->oom = 1;
    return 0;
  }
  b->data = p;
  b->cap = next;
  return 1;
}

static void pt_buf_put(PtBuf *b, const char *s, size_t n) {
  if (!n || !pt_buf_reserve(b, n)) return;
  memcpy(b->data + b->len, s, n);
  b->len += n;
  b->data[b->len] = '\0';
}

static void pt_buf_puts(PtBuf *b, const char *s) {
  if (s) pt_buf_put(b, s, strlen(s));
}

static void pt_buf_putc(PtBuf *b, char c) {
  pt_buf_put(b, &c, 1);
}

static char *pt_wide_to_utf8_checked(const wchar_t *w, int wlen, size_t max_bytes,
                                     int *out_lossless) {
  if (out_lossless) *out_lossless = 1;
  if (!w) {
    return (char *)calloc(1, 1);
  }
  int n = wlen >= 0 ? wlen : (int)wcslen(w);
  if (n <= 0) {
    return (char *)calloc(1, 1);
  }
  DWORD wflags = out_lossless ? WC_ERR_INVALID_CHARS : 0;
  int need = WideCharToMultiByte(CP_UTF8, wflags, w, n, NULL, 0, NULL, NULL);
  if (need <= 0 && wflags != 0) {
    *out_lossless = 0;
    wflags = 0;
    need = WideCharToMultiByte(CP_UTF8, 0, w, n, NULL, 0, NULL, NULL);
  }
  if (need <= 0) {
    if (out_lossless) *out_lossless = 0;
    return (char *)calloc(1, 1);
  }
  char *buf = (char *)malloc((size_t)need + 1);
  if (!buf) {
    if (out_lossless) *out_lossless = 0;
    return NULL;
  }
  int written = WideCharToMultiByte(CP_UTF8, wflags, w, n, buf, need, NULL, NULL);
  if (written != need) {
    if (out_lossless) *out_lossless = 0;
    if (written < 0) written = 0;
  }
  // Strip embedded NUL bytes to satisfy ScreenContext::validate().
  size_t out_len = 0;
  int had_nul = 0;
  for (int i = 0; i < written; ++i) {
    if (buf[i] != '\0') buf[out_len++] = buf[i];
    else had_nul = 1;
  }
  size_t capped_len = pt_utf8_truncate_len(buf, out_len, max_bytes);
  int truncated = (capped_len != out_len) ? 1 : 0;
  if (out_lossless && (had_nul || truncated)) *out_lossless = 0;
  buf[capped_len] = '\0';
  return buf;
}

static char *pt_wide_to_utf8_cap(const wchar_t *w, int wlen, size_t max_bytes) {
  return pt_wide_to_utf8_checked(w, wlen, max_bytes, NULL);
}

static void pt_json_str(PtBuf *b, const char *s) {
  pt_buf_putc(b, '"');
  if (s) {
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
      unsigned char c = *p;
      switch (c) {
        case '"': pt_buf_put(b, "\\\"", 2); break;
        case '\\': pt_buf_put(b, "\\\\", 2); break;
        case '\b': pt_buf_put(b, "\\b", 2); break;
        case '\f': pt_buf_put(b, "\\f", 2); break;
        case '\n': pt_buf_put(b, "\\n", 2); break;
        case '\r': pt_buf_put(b, "\\r", 2); break;
        case '\t': pt_buf_put(b, "\\t", 2); break;
        default:
          if (c < 0x20) {
            char esc[8];
            int n = snprintf(esc, sizeof(esc), "%cu%04x", '\\', (unsigned)c);
            if (n > 0) pt_buf_put(b, esc, (size_t)n);
          } else {
            pt_buf_putc(b, (char)c);
          }
          break;
      }
    }
  }
  pt_buf_putc(b, '"');
}

static void pt_json_num(PtBuf *b, double v) {
  if (!isfinite(v)) v = 0.0;
  char tmp[64];
  int n = snprintf(tmp, sizeof(tmp), "%.4f", v);
  if (n <= 0) {
    pt_buf_putc(b, '0');
    return;
  }
  // Trim trailing fractional zeros for compact JSON.
  while (n > 1 && tmp[n - 1] == '0') --n;
  if (n > 1 && tmp[n - 1] == '.') --n;
  pt_buf_put(b, tmp, (size_t)n);
}

static void pt_json_i64(PtBuf *b, long long v) {
  char tmp[32];
  int n = snprintf(tmp, sizeof(tmp), "%lld", v);
  if (n > 0) pt_buf_put(b, tmp, (size_t)n);
}

static void pt_json_bounds(PtBuf *b, PtRect r) {
  pt_buf_puts(b, "{\"x\":");
  pt_json_num(b, r.x);
  pt_buf_puts(b, ",\"y\":");
  pt_json_num(b, r.y);
  pt_buf_puts(b, ",\"w\":");
  pt_json_num(b, r.w);
  pt_buf_puts(b, ",\"h\":");
  pt_json_num(b, r.h);
  pt_buf_putc(b, '}');
}

static char *pt_base64_encode(const uint8_t *in, size_t len, size_t *out_len) {
  static const char kTab[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  if (out_len) *out_len = 0;
  if (!in || len == 0) return NULL;
  size_t olen = ((len + 2) / 3) * 4;
  char *out = (char *)malloc(olen + 1);
  if (!out) return NULL;
  size_t j = 0;
  for (size_t i = 0; i < len; i += 3) {
    uint32_t v = ((uint32_t)in[i]) << 16;
    if (i + 1 < len) v |= ((uint32_t)in[i + 1]) << 8;
    if (i + 2 < len) v |= (uint32_t)in[i + 2];
    out[j++] = kTab[(v >> 18) & 0x3F];
    out[j++] = kTab[(v >> 12) & 0x3F];
    out[j++] = (i + 1 < len) ? kTab[(v >> 6) & 0x3F] : '=';
    out[j++] = (i + 2 < len) ? kTab[v & 0x3F] : '=';
  }
  out[j] = '\0';
  if (out_len) *out_len = j;
  return out;
}

// Payload builder for ScreenContext with <= 16384 byte enforcement matching point_mac.m pt_limited.
struct PtPickPayload {
  char *bundle_id;
  char *app_name;
  char *window_title;
  char *target_role;
  char *target_title;
  char *target_value;
  char *target_selected;
  PtRect bounds;
  int has_role;
  int has_title;
  int has_value;
  int has_selected;
  char **siblings;
  size_t sibling_count;
};

static void pt_pick_payload_free(PtPickPayload *p) {
  if (!p) return;
  free(p->bundle_id);
  free(p->app_name);
  free(p->window_title);
  free(p->target_role);
  free(p->target_title);
  free(p->target_value);
  free(p->target_selected);
  for (size_t i = 0; i < p->sibling_count; ++i) free(p->siblings[i]);
  free(p->siblings);
  memset(p, 0, sizeof(*p));
}

static char *pt_encode_pick_json(const PtPickPayload *p, int editable, int has_sel, long long *out_len) {
  PtBuf b;
  pt_buf_init(&b);
  pt_buf_puts(&b, "{\"app\":{\"bundle_id\":");
  pt_json_str(&b, p->bundle_id ? p->bundle_id : "win.unknown");
  pt_buf_puts(&b, ",\"name\":");
  pt_json_str(&b, p->app_name ? p->app_name : "App");
  pt_buf_puts(&b, "},\"window\":{\"title\":");
  pt_json_str(&b, p->window_title ? p->window_title : "");
  pt_buf_puts(&b, "},\"target\":{\"bounds\":");
  pt_json_bounds(&b, p->bounds);
  if (p->has_role && p->target_role && *p->target_role) {
    pt_buf_puts(&b, ",\"role\":");
    pt_json_str(&b, p->target_role);
  }
  if (p->has_title && p->target_title) {
    pt_buf_puts(&b, ",\"title\":");
    pt_json_str(&b, p->target_title);
  }
  if (p->has_value && p->target_value) {
    pt_buf_puts(&b, ",\"value\":");
    pt_json_str(&b, p->target_value);
  }
  if (p->has_selected && p->target_selected) {
    pt_buf_puts(&b, ",\"selected_text\":");
    pt_json_str(&b, p->target_selected);
  }
  pt_buf_puts(&b, "},\"siblings\":[");
  for (size_t i = 0; i < p->sibling_count; ++i) {
    if (i > 0) pt_buf_putc(&b, ',');
    pt_json_str(&b, p->siblings[i]);
  }
  pt_buf_puts(&b, "],\"editable\":");
  pt_buf_puts(&b, editable ? "true" : "false");
  pt_buf_puts(&b, ",\"has_selection\":");
  pt_buf_puts(&b, (has_sel && p->has_selected) ? "true" : "false");
  pt_buf_putc(&b, '}');
  if (b.oom || !b.data) {
    pt_buf_free(&b);
    if (out_len) *out_len = 0;
    return NULL;
  }
  if (out_len) *out_len = (long long)b.len;
  return b.data;
}

static char *pt_encode_pick_limited_checked(PtPickPayload *p, int *io_editable, int *io_has_sel,
                                            const char *screenshot_b64, long long *out_len) {
  static const size_t kMaxPayloadBytes = 16384;
  int editable = (io_editable && *io_editable) ? 1 : 0;
  int has_sel = (io_has_sel && *io_has_sel) ? 1 : 0;
  char *base = NULL;
  long long base_len = 0;
  for (;;) {
    long long n = 0;
    char *s = pt_encode_pick_json(p, editable, has_sel, &n);
    if (!s) {
      if (out_len) *out_len = 0;
      return NULL;
    }
    if ((size_t)n <= kMaxPayloadBytes) {
      base = s;
      base_len = n;
      break;
    }
    free(s);
    if (p->sibling_count > 0) {
      free(p->siblings[--p->sibling_count]);
      continue;
    }
    char **field = NULL;
    int *present = NULL;
    int trimming_selected = 0;
    // Trim non-selection context before selected_text; if selected_text must be trimmed, disable replace fill-back.
    if (p->has_value && p->target_value) {
      field = &p->target_value;
      present = &p->has_value;
    } else if (p->has_title && p->target_title) {
      field = &p->target_title;
      present = &p->has_title;
    } else if (p->has_selected && p->target_selected) {
      field = &p->target_selected;
      present = &p->has_selected;
      trimming_selected = 1;
    } else {
      if (out_len) *out_len = 0;
      return NULL;
    }
    if (trimming_selected && has_sel) {
      editable = 0;
      has_sel = 0;
    }
    size_t cur = strlen(*field);
    size_t half = cur / 2;
    if (half > 0) {
      size_t cut = pt_utf8_truncate_len(*field, cur, half);
      (*field)[cut] = '\0';
    } else {
      free(*field);
      *field = NULL;
      *present = 0;
    }
  }
  if (io_editable) *io_editable = editable;
  if (io_has_sel) *io_has_sel = (editable && has_sel && p->has_selected) ? 1 : 0;
  if (!screenshot_b64 || !*screenshot_b64) {
    if (out_len) *out_len = base_len;
    return base;
  }
  if (base_len <= 1 || base[base_len - 1] != '}') {
    free(base);
    if (out_len) *out_len = 0;
    return NULL;
  }
  PtBuf b;
  pt_buf_init(&b);
  pt_buf_put(&b, base, (size_t)(base_len - 1));
  free(base);
  pt_buf_puts(&b, ",\"screenshot_png_base64\":");
  pt_json_str(&b, screenshot_b64);
  pt_buf_putc(&b, '}');
  if (b.oom || !b.data) {
    pt_buf_free(&b);
    if (out_len) *out_len = 0;
    return NULL;
  }
  if (out_len) *out_len = (long long)b.len;
  return b.data;
}

static char *pt_encode_pick_limited_ex(PtPickPayload *p, int editable, int has_sel,
                                       const char *screenshot_b64, long long *out_len) {
  return pt_encode_pick_limited_checked(p, &editable, &has_sel, screenshot_b64, out_len);
}

[[maybe_unused]] static char *pt_encode_pick_limited(PtPickPayload *p, int editable, int has_sel, long long *out_len) {
  return pt_encode_pick_limited_ex(p, editable, has_sel, NULL, out_len);
}

static char *pt_encode_region_abort_json(int prot, const char *reason, long long *out_len) {
  PtBuf b;
  pt_buf_init(&b);
  pt_buf_puts(&b, "{\"aborted\":true,\"protected\":");
  pt_buf_puts(&b, prot ? "true" : "false");
  if (reason && *reason) {
    pt_buf_puts(&b, ",\"abortReason\":");
    pt_json_str(&b, reason);
  }
  pt_buf_putc(&b, '}');
  if (b.oom || !b.data) {
    pt_buf_free(&b);
    if (out_len) *out_len = 0;
    return NULL;
  }
  if (out_len) *out_len = (long long)b.len;
  return b.data;
}

static char *pt_encode_region_ok_json(uint32_t wid, const char *bundle_id, const char *app_name,
                                      const char *title, PtRect bounds, const char *png_b64,
                                      const char *icon_b64, long long *out_len) {
  PtBuf b;
  pt_buf_init(&b);
  pt_buf_puts(&b, "{\"aborted\":false,\"protected\":false,\"window_id\":");
  pt_json_i64(&b, (long long)wid);
  pt_buf_puts(&b, ",\"screen_context\":{\"app\":{\"bundle_id\":");
  pt_json_str(&b, (bundle_id && *bundle_id) ? bundle_id : "win.unknown");
  pt_buf_puts(&b, ",\"name\":");
  pt_json_str(&b, (app_name && *app_name) ? app_name : "App");
  pt_buf_puts(&b, "},\"window\":{\"title\":");
  pt_json_str(&b, (title && *title) ? title : ((app_name && *app_name) ? app_name : "App"));
  pt_buf_puts(&b, "},\"target\":{\"role\":\"AXRegion\",\"bounds\":");
  pt_json_bounds(&b, bounds);
  pt_buf_puts(&b, "},\"siblings\":[]},\"screenshot_png_base64\":");
  pt_json_str(&b, png_b64 ? png_b64 : "");
  pt_buf_puts(&b, ",\"icon\":");
  pt_json_str(&b, icon_b64 ? icon_b64 : "");
  pt_buf_putc(&b, '}');
  if (b.oom || !b.data) {
    pt_buf_free(&b);
    if (out_len) *out_len = 0;
    return NULL;
  }
  if (out_len) *out_len = (long long)b.len;
  return b.data;
}

#ifndef UIA_RuntimeIdPropertyId
#define UIA_RuntimeIdPropertyId 30000
#endif
#ifndef UIA_IsTextEditPatternAvailablePropertyId
#define UIA_IsTextEditPatternAvailablePropertyId 30149
#endif
#ifndef UIA_IsLegacyIAccessiblePatternAvailablePropertyId
#define UIA_IsLegacyIAccessiblePatternAvailablePropertyId 30090
#endif
#ifndef UIA_LegacyIAccessibleStatePropertyId
#define UIA_LegacyIAccessibleStatePropertyId 30096
#endif
#ifndef UIA_E_ELEMENTNOTAVAILABLE
#define UIA_E_ELEMENTNOTAVAILABLE 0x80040201L
#endif
static const HRESULT PT_HR_ELEMENT_NOT_AVAILABLE = (HRESULT)UIA_E_ELEMENTNOTAVAILABLE;
#ifndef STATE_SYSTEM_UNAVAILABLE
#define STATE_SYSTEM_UNAVAILABLE 0x00000001
#endif
#ifndef STATE_SYSTEM_READONLY
#define STATE_SYSTEM_READONLY 0x00000040
#endif
#ifndef STATE_SYSTEM_PROTECTED
#define STATE_SYSTEM_PROTECTED 0x20000000
#endif

// ---- Pure fill-back helpers, clipboard policy, UIPI/IME guards, and testable state machine ----

typedef struct {
  CONTROLTYPEID ct;
  int is_enabled;
  int is_focusable;
  int has_value_pattern;
  int value_read_only;
  int has_text_pattern;
  int has_text_edit;
  int has_legacy_state;
  DWORD legacy_state;
  int props_incomplete;
  int protected_target;
  int window_only;
  int is_password_manager;
} PtWinEditableProps;

typedef enum {
  PT_NODE_TRANSPARENT_CHILD = 0, // Non-focusable, non-input inline child (e.g. Text/Span inside Document A)
  PT_NODE_EDITABLE_TARGET   = 1, // Provably writable editable control
  PT_NODE_OPAQUE_BOUNDARY   = 2, // Window or any independent/focusable/input/unknown-prop control (STOP!)
} PtFocusNodeRole;

static int pt_is_win_editable_target(const PtWinEditableProps *p) {
  if (!p || p->props_incomplete || p->protected_target || p->window_only || p->is_password_manager) return 0;
  if (!p->is_enabled) return 0;
  if (p->has_legacy_state &&
      (p->legacy_state & (STATE_SYSTEM_READONLY | STATE_SYSTEM_UNAVAILABLE | STATE_SYSTEM_PROTECTED)) != 0) {
    return 0;
  }
  if (p->has_value_pattern && p->value_read_only) return 0;
  if (p->ct == UIA_EditControlTypeId) {
    return (p->has_value_pattern && !p->value_read_only) ||
           (p->has_text_edit && p->is_focusable);
  }
  if (p->ct == UIA_ComboBoxControlTypeId) {
    return p->has_value_pattern && !p->value_read_only;
  }
  if (p->ct == UIA_DocumentControlTypeId) {
    return (p->has_value_pattern && !p->value_read_only) ||
           (p->has_text_edit && p->is_focusable);
  }
  return p->has_text_edit && p->is_focusable && (!p->has_value_pattern || !p->value_read_only);
}

static PtFocusNodeRole pt_classify_win_focus_node(int props_ok, const PtWinEditableProps *p) {
  if (!props_ok || !p) return PT_NODE_OPAQUE_BOUNDARY;
  if (p->ct == UIA_WindowControlTypeId) return PT_NODE_OPAQUE_BOUNDARY;
  // Incomplete read-only/protection queries and known protection flags reject BEFORE editable/transparent paths.
  if (p->props_incomplete || p->protected_target || p->window_only || p->is_password_manager) {
    return PT_NODE_OPAQUE_BOUNDARY;
  }
  if (p->has_legacy_state && (p->legacy_state & STATE_SYSTEM_PROTECTED) != 0) {
    return PT_NODE_OPAQUE_BOUNDARY;
  }
  if (pt_is_win_editable_target(p)) return PT_NODE_EDITABLE_TARGET;
  if (p->ct == UIA_EditControlTypeId || p->ct == UIA_ComboBoxControlTypeId ||
      p->ct == UIA_DocumentControlTypeId || p->is_focusable ||
      p->has_value_pattern || p->has_text_pattern || p->has_text_edit) {
    return PT_NODE_OPAQUE_BOUNDARY;
  }
  return PT_NODE_TRANSPARENT_CHILD;
}

static int pt_uipi_blocks_input(DWORD self_il, int self_uiaccess,
                                int target_il_ok, DWORD target_il, int target_uiaccess) {
  if (!target_il_ok) return 1;
  if (target_il > self_il) return self_uiaccess ? 0 : 1;
  if (target_il == self_il && target_uiaccess && !self_uiaccess) return 1;
  return 0;
}

static int pt_wcontains_icase(const wchar_t *hay, const wchar_t *needle) {
  if (!hay || !needle || !*needle) return 0;
  size_t nlen = wcslen(needle);
  for (const wchar_t *p = hay; *p; ++p) {
    size_t i = 0;
    while (i < nlen && p[i] && towlower(p[i]) == towlower(needle[i])) ++i;
    if (i == nlen) return 1;
  }
  return 0;
}

// Detects active IME candidate/composition popup classes without matching idle floating IME toolbars.
static int pt_is_ime_candidate_class(const wchar_t *cls) {
  if (!cls || !*cls) return 0;
  return pt_wcontains_icase(cls, L"CandidateWindow") ||
         pt_wcontains_icase(cls, L"MSIME_Candidate") ||
         pt_wcontains_icase(cls, L"IME_Candidate") ||
         pt_wcontains_icase(cls, L"Sogou_Candidate") ||
         pt_wcontains_icase(cls, L"SoPY_Comp") ||
         pt_wcontains_icase(cls, L"TSF_Comp") ||
         pt_wcontains_icase(cls, L"IME_Comp");
}

static const char *const PT_INTERNAL_CLIPBOARD_RESTORE_TYPE = "surf.comma.proactivity.clipboard-restore";

enum {
  PT_MAX_CLIPBOARD_SNAPSHOT_BYTES = 8 * 1024 * 1024,
  PT_MAX_CLIPBOARD_FORMATS = 64,
  PT_MAX_FILL_TEXT_BYTES = 512 * 1024,
};

typedef enum {
  PT_CLIP_FMT_SKIP = 0,
  PT_CLIP_FMT_COPY = 1,
  PT_CLIP_FMT_SENSITIVE = 2,
  PT_CLIP_FMT_UNSUPPORTED = 3,
} PtClipFmtClass;

static int pt_is_internal_clipboard_restore_type(const char *name) {
  return name && _stricmp(name, PT_INTERNAL_CLIPBOARD_RESTORE_TYPE) == 0;
}

static int pt_is_sensitive_win_clip_name(const char *name) {
  if (!name || !*name) return 0;
  if (_stricmp(name, "Clipboard Viewer Ignore") == 0 ||
      _stricmp(name, "org.nspasteboard.ConcealedType") == 0 ||
      _stricmp(name, "org.nspasteboard.TransientType") == 0 ||
      _stricmp(name, "org.nspasteboard.AutoGeneratedType") == 0 ||
      _stricmp(name, "com.agilebits.onepassword") == 0) {
    return 1;
  }
  return pt_contains_icase(name, "password") ||
         pt_contains_icase(name, "keepass") ||
         pt_contains_icase(name, "bitwarden") ||
         pt_contains_icase(name, "1password") ||
         pt_contains_icase(name, "lastpass") ||
         pt_contains_icase(name, "dashlane") ||
         pt_contains_icase(name, "concealed") ||
         pt_contains_icase(name, "transient");
}

static PtClipFmtClass pt_classify_win_clip_format(UINT fmt, const char *fmt_name,
                                                  int has_internal_restore, int has_dib,
                                                  const uint8_t *data, size_t data_len) {
  if (fmt == 0) return PT_CLIP_FMT_SKIP;
  if (fmt_name && *fmt_name) {
    if (pt_is_internal_clipboard_restore_type(fmt_name)) return PT_CLIP_FMT_SKIP;
    if (_stricmp(fmt_name, "ExcludeClipboardContentFromMonitorProcessing") == 0) {
      return has_internal_restore ? PT_CLIP_FMT_SKIP : PT_CLIP_FMT_SENSITIVE;
    }
    if (_stricmp(fmt_name, "CanIncludeInClipboardHistory") == 0 ||
        _stricmp(fmt_name, "CanUploadClipboardToCloudClipboard") == 0) {
      if (has_internal_restore) return PT_CLIP_FMT_SKIP;
      if (data && data_len == sizeof(DWORD)) {
        DWORD v = 0;
        memcpy(&v, data, sizeof(DWORD));
        if (v == 1) return PT_CLIP_FMT_COPY;
      }
      return PT_CLIP_FMT_SENSITIVE;
    }
    if (pt_is_sensitive_win_clip_name(fmt_name)) return PT_CLIP_FMT_SENSITIVE;
  }
  if (fmt == CF_BITMAP || fmt == CF_PALETTE) {
    return has_dib ? PT_CLIP_FMT_SKIP : PT_CLIP_FMT_UNSUPPORTED;
  }
  if (fmt == CF_OWNERDISPLAY || fmt == CF_METAFILEPICT || fmt == CF_ENHMETAFILE ||
      (fmt >= CF_DSPTEXT && fmt <= CF_DSPENHMETAFILE) ||
      (fmt >= CF_PRIVATEFIRST && fmt <= CF_PRIVATELAST) ||
      (fmt >= CF_GDIOBJFIRST && fmt <= CF_GDIOBJLAST)) {
    return PT_CLIP_FMT_UNSUPPORTED;
  }
  return PT_CLIP_FMT_COPY;
}

static int pt_can_restore_clipboard_seq(int has_owned, DWORD owned_seq, DWORD current_seq) {
  return has_owned && current_seq == owned_seq;
}

static int pt_focused_bounds_matches_target(PtRect focused_rect, PtRect expected_bounds) {
  if (!pt_rect_valid(focused_rect) || !pt_rect_valid(expected_bounds)) return 0;
  PtRect inter = {0, 0, 0, 0};
  return pt_rect_intersect(focused_rect, expected_bounds, &inter) && inter.w > 0.0 && inter.h > 0.0;
}

static uint64_t pt_fnv1a_64(const void *data, size_t len) {
  const uint8_t *p = (const uint8_t *)data;
  uint64_t h = 14695981039346656037ULL;
  for (size_t i = 0; i < len; ++i) {
    h ^= p[i];
    h *= 1099511628211ULL;
  }
  return h;
}

typedef struct {
  int readable;
  int has_value;
  size_t value_len;
  uint64_t value_hash;
  int has_legacy_value;
  size_t legacy_value_len;
  uint64_t legacy_value_hash;
  int has_doc_text;
  int doc_text_truncated;
  size_t doc_text_len;
  uint64_t doc_text_hash;
  int has_doc_tail;
  size_t doc_tail_len;
  uint64_t doc_tail_hash;
  int has_sel_info;
  int sel_range_count;
  int sel_truncated;
  int sel_empty;
  size_t sel_len;
  uint64_t sel_hash;
  int has_sel_pos;
  long long sel_start;
  long long sel_end;
} PtWinEditableSnapshot;

static int pt_did_paste_mutate_target_win(const PtWinEditableSnapshot *before,
                                          const PtWinEditableSnapshot *after) {
  if (!before || !after || !before->readable || !after->readable) return 0;
  int before_had_content = (before->has_value || before->has_legacy_value ||
                            before->has_doc_text || before->has_doc_tail) ? 1 : 0;
  if (before_had_content) {
    if (before->has_value && after->has_value &&
        (before->value_len != after->value_len || before->value_hash != after->value_hash)) {
      return 1;
    }
    if (before->has_legacy_value && after->has_legacy_value &&
        (before->legacy_value_len != after->legacy_value_len ||
         before->legacy_value_hash != after->legacy_value_hash)) {
      return 1;
    }
    if (before->has_doc_text && after->has_doc_text &&
        (before->doc_text_len != after->doc_text_len || before->doc_text_hash != after->doc_text_hash)) {
      return 1;
    }
    if (before->has_doc_tail && after->has_doc_tail &&
        (before->doc_tail_len != after->doc_tail_len || before->doc_tail_hash != after->doc_tail_hash)) {
      return 1;
    }
    // Never cross-compare degraded sources or downgrade to caret-only; keep holding clipboard.
    return 0;
  }
  if (before->has_sel_info && after->has_sel_info &&
      (before->sel_empty != after->sel_empty || before->sel_len != after->sel_len ||
       before->sel_hash != after->sel_hash)) {
    return 1;
  }
  if (before->has_sel_pos && after->has_sel_pos &&
      (before->sel_start != after->sel_start || before->sel_end != after->sel_end)) {
    return 1;
  }
  return 0;
}

static int pt_refocused_selection_safe_win(int had_selection,
                                           const PtWinEditableSnapshot *expected,
                                           const PtWinEditableSnapshot *actual) {
  if (!actual || !actual->readable) return 0;
  if (!had_selection) {
    if (actual->has_sel_info) {
      return actual->sel_range_count == 1 && actual->sel_empty == 1 && !actual->sel_truncated;
    }
    // Value-only control without TextPattern selection info: only safe if provably empty
    // so Win32 focus auto-select-all can never overwrite existing text.
    if (actual->has_value && actual->value_len == 0 &&
        (!actual->has_legacy_value || actual->legacy_value_len == 0) &&
        (!actual->has_doc_text || actual->doc_text_len == 0)) {
      return 1;
    }
    if (actual->has_legacy_value && actual->legacy_value_len == 0 &&
        !actual->has_value && (!actual->has_doc_text || actual->doc_text_len == 0)) {
      return 1;
    }
    if (actual->has_doc_text && actual->doc_text_len == 0 &&
        !actual->has_value && !actual->has_legacy_value) {
      return 1;
    }
    return 0;
  }
  if (!expected || !expected->has_sel_info || expected->sel_empty || expected->sel_truncated ||
      expected->sel_range_count != 1 || !expected->has_sel_pos) {
    return 0;
  }
  if (!actual->has_sel_info || actual->sel_empty || actual->sel_truncated ||
      actual->sel_range_count != 1 || !actual->has_sel_pos) {
    return 0;
  }
  if (actual->sel_len != expected->sel_len || actual->sel_hash != expected->sel_hash) return 0;
  if (actual->sel_start != expected->sel_start || actual->sel_end != expected->sel_end) return 0;
  return 1;
}

static void pt_apply_editable_pick_decision(const PtWinEditableSnapshot *pick_snap,
                                            char **io_ed_sel_utf8,
                                            char **io_target_selected,
                                            int *io_has_selected,
                                            int *out_editable,
                                            int *out_has_selection) {
  if (out_editable) *out_editable = 0;
  if (out_has_selection) *out_has_selection = 0;
  if (!pick_snap || !pick_snap->readable) return;
  int has_any_sel = (pick_snap->has_sel_info && !pick_snap->sel_empty) ? 1 : 0;
  const char *ed_sel = (io_ed_sel_utf8 && *io_ed_sel_utf8) ? *io_ed_sel_utf8 : NULL;
  int valid_replace = (has_any_sel &&
                       pt_refocused_selection_safe_win(1, pick_snap, pick_snap) &&
                       ed_sel && *ed_sel) ? 1 : 0;
  int valid_insert = (!has_any_sel &&
                      pt_refocused_selection_safe_win(0, pick_snap, pick_snap)) ? 1 : 0;
  if (valid_replace) {
    if (io_target_selected) {
      free(*io_target_selected);
      *io_target_selected = *io_ed_sel_utf8;
      *io_ed_sel_utf8 = NULL;
    }
    if (io_has_selected) *io_has_selected = 1;
    if (out_editable) *out_editable = 1;
    if (out_has_selection) *out_has_selection = 1;
  } else if (valid_insert) {
    // Clear any stale leaf/block selection so insert mode never ships selected_text with has_selection=false.
    if (io_target_selected) {
      free(*io_target_selected);
      *io_target_selected = NULL;
    }
    if (io_has_selected) *io_has_selected = 0;
    if (out_editable) *out_editable = 1;
    if (out_has_selection) *out_has_selection = 0;
  }
}

#define PT_MAX_RUNTIME_ID 32

typedef struct {
  int len;
  int ids[PT_MAX_RUNTIME_ID];
} PtRuntimeId;

static int pt_runtime_id_eq(const PtRuntimeId *a, const PtRuntimeId *b) {
  if (!a || !b || a->len <= 0 || b->len <= 0 || a->len != b->len || a->len > PT_MAX_RUNTIME_ID) return 0;
  return memcmp(a->ids, b->ids, (size_t)a->len * sizeof(int)) == 0;
}

typedef struct {
  PtFocusNodeRole role;
  PtRuntimeId rid;
  int direct_ref_match;
} PtFocusChainNode;

// Strict 3-state nearest-editable identity verdict:
// Walks focused -> ancestors and returns the index of the nearest provably writable control
// ONLY if it matches ref_rid/direct_ref_match and no opaque control boundary intervenes.
static int pt_resolve_nearest_editable_in_chain(const PtFocusChainNode *nodes, int count,
                                                const PtRuntimeId *ref_rid) {
  if (!nodes || count <= 0 || !ref_rid || ref_rid->len <= 0) return -1;
  for (int i = 0; i < count; ++i) {
    if (nodes[i].role == PT_NODE_OPAQUE_BOUNDARY) return -1;
    if (nodes[i].role == PT_NODE_EDITABLE_TARGET) {
      if (nodes[i].direct_ref_match || pt_runtime_id_eq(&nodes[i].rid, ref_rid)) {
        return i;
      }
      return -1;
    }
  }
  return -1;
}

static void pt_eval_send_ctrl_v_result(UINT sent, int *out_need_v_up,
                                       int *out_need_ctrl_up, int *out_maybe_committed) {
  if (out_need_v_up) *out_need_v_up = (sent == 2) ? 1 : 0;
  if (out_need_ctrl_up) *out_need_ctrl_up = (sent >= 1 && sent < 4) ? 1 : 0;
  if (out_maybe_committed) *out_maybe_committed = (sent >= 2) ? 1 : 0;
}

static int pt_utf8_to_wide_strict(const char *utf8, size_t len, wchar_t **out_w, size_t *out_wlen) {
  if (out_w) *out_w = NULL;
  if (out_wlen) *out_wlen = 0;
  if (!utf8 || len == 0 || len > (size_t)PT_MAX_FILL_TEXT_BYTES) return 0;
  if (memchr(utf8, 0, len) != NULL) return 0;
  int need = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, (int)len, NULL, 0);
  if (need <= 0) return 0;
  wchar_t *w = (wchar_t *)malloc(((size_t)need + 1) * sizeof(wchar_t));
  if (!w) return 0;
  int wrote = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, (int)len, w, need);
  if (wrote != need) {
    free(w);
    return 0;
  }
  w[need] = L'\0';
  if (out_w) *out_w = w;
  else free(w);
  if (out_wlen) *out_wlen = (size_t)need;
  return 1;
}

static char *pt_fill_json(int ok, int restored, const char *err, long long *len) {
  PtBuf b;
  pt_buf_init(&b);
  pt_buf_puts(&b, "{\"ok\":");
  pt_buf_puts(&b, ok ? "true" : "false");
  pt_buf_puts(&b, ",\"clipboard_restored\":");
  pt_buf_puts(&b, restored ? "true" : "false");
  if (!ok) {
    pt_buf_puts(&b, ",\"error\":");
    pt_json_str(&b, (err && *err) ? err : "paste_failed");
  }
  pt_buf_putc(&b, '}');
  if (b.oom || !b.data) {
    pt_buf_free(&b);
    if (len) *len = 0;
    return NULL;
  }
  if (len) *len = (long long)b.len;
  return b.data;
}

typedef struct {
  UINT fmt;
  uint8_t *data;
  size_t len;
} PtClipFmtBlob;

typedef struct {
  DWORD initial_seq;
  PtClipFmtBlob *items;
  size_t count;
} PtClipSnapshot;

static void pt_clip_snapshot_free(PtClipSnapshot *s) {
  if (!s) return;
  for (size_t i = 0; i < s->count; ++i) free(s->items[i].data);
  free(s->items);
  memset(s, 0, sizeof(*s));
}

typedef struct {
  UINT comma_restore;
  UINT exclude_monitor;
  UINT can_history;
  UINT can_cloud;
} PtWinClipFormats;

// Thin Win32 clipboard API vtable so real 3-pass snapshot, flag-first write with in-lock rollback,
// and sequence-bound restore execute identically in production and deterministic headless tests.
typedef struct {
  void *ctx;
  int (*open_clip)(void *ctx, HWND owner);
  void (*close_clip)(void *ctx);
  DWORD (*get_seq)(void *ctx);
  int (*empty_clip)(void *ctx);
  UINT (*enum_fmt)(void *ctx, UINT prev, DWORD *out_err);
  int (*get_fmt_name)(void *ctx, UINT fmt, char *out_utf8, size_t cap);
  int (*read_fmt_bytes)(void *ctx, UINT fmt, size_t max_bytes, uint8_t **out_data, size_t *out_len,
                        const char **err_out);
  int (*write_fmt_bytes)(void *ctx, UINT fmt, const void *data, size_t len);
  PtWinClipFormats (*get_formats)(void *ctx);
  int (*matches_last_restore_seq)(void *ctx, DWORD seq);
  void (*record_last_restore_seq)(void *ctx, int valid, DWORD seq);
} PtWin32ClipApi;

static int pt_win_clip_formats_ready(PtWinClipFormats cf) {
  return cf.comma_restore != 0 && cf.exclude_monitor != 0 &&
         cf.can_history != 0 && cf.can_cloud != 0;
}

static int pt_win_clip_write_restore_locked(const PtWin32ClipApi *api, PtWinClipFormats cf,
                                            const PtClipSnapshot *snap) {
  if (!api || !snap || !api->empty_clip(api->ctx)) return 0;
  int ok = 1;
  if (snap->count > 0) {
    if (!pt_win_clip_formats_ready(cf)) return 0;
    DWORD zero = 0;
    if (!api->write_fmt_bytes(api->ctx, cf.comma_restore, &zero, sizeof(DWORD))) ok = 0;
    if (!api->write_fmt_bytes(api->ctx, cf.exclude_monitor, &zero, sizeof(DWORD))) ok = 0;
    if (!api->write_fmt_bytes(api->ctx, cf.can_history, &zero, sizeof(DWORD))) ok = 0;
    if (!api->write_fmt_bytes(api->ctx, cf.can_cloud, &zero, sizeof(DWORD))) ok = 0;
    for (size_t i = 0; i < snap->count; ++i) {
      if (!api->write_fmt_bytes(api->ctx, snap->items[i].fmt, snap->items[i].data, snap->items[i].len)) {
        ok = 0;
      }
    }
    if (ok) {
      api->record_last_restore_seq(api->ctx, 1, api->get_seq(api->ctx));
    } else {
      api->record_last_restore_seq(api->ctx, 0, 0);
    }
  } else {
    api->record_last_restore_seq(api->ctx, 0, 0);
  }
  return ok;
}

static int pt_win_clip_snapshot_ops(const PtWin32ClipApi *api, HWND owner,
                                    PtClipSnapshot *out, const char **err_out) {
  memset(out, 0, sizeof(*out));
  if (!api || !owner) {
    if (err_out) *err_out = "clipboard_changed";
    return 0;
  }
  PtWinClipFormats cf = api->get_formats(api->ctx);
  if (!pt_win_clip_formats_ready(cf)) {
    if (err_out) *err_out = "write_failed";
    return 0;
  }
  if (!api->open_clip(api->ctx, owner)) {
    if (err_out) *err_out = "clipboard_changed";
    return 0;
  }
  DWORD initial_seq = api->get_seq(api->ctx);

  // Pass 1: enumerate ALL format IDs and format names (ZERO GetClipboardData calls yet!).
  UINT fmts[PT_MAX_CLIPBOARD_FORMATS];
  char names[PT_MAX_CLIPBOARD_FORMATS][256];
  size_t fmt_count = 0;
  int has_restore_marker = 0;
  int has_dib = 0;
  const char *fail_err = NULL;

  UINT prev = 0;
  for (;;) {
    DWORD enum_err = ERROR_SUCCESS;
    UINT f = api->enum_fmt(api->ctx, prev, &enum_err);
    if (f == 0) {
      if (enum_err != ERROR_SUCCESS) fail_err = "clipboard_changed";
      break;
    }
    if (fmt_count >= PT_MAX_CLIPBOARD_FORMATS) {
      fail_err = "clipboard_too_large";
      break;
    }
    fmts[fmt_count] = f;
    names[fmt_count][0] = '\0';
    if (f >= 0xC000) {
      if (!api->get_fmt_name(api->ctx, f, names[fmt_count], sizeof(names[fmt_count]))) {
        fail_err = "clipboard_sensitive";
        break;
      }
    }
    if (f == cf.comma_restore) has_restore_marker = 1;
    if (f == CF_DIB || f == CF_DIBV5) has_dib = 1;
    fmt_count++;
    prev = f;
  }

  // Only exempt our own suppression flags when BOTH marker format AND this process's last restore seq match!
  int trusted_internal_restore =
      (has_restore_marker && api->matches_last_restore_seq(api->ctx, initial_seq)) ? 1 : 0;

  // Pass 2: classify EVERY format BEFORE reading any user payload (prevents delayed-render side effects).
  PtClipFmtClass classes[PT_MAX_CLIPBOARD_FORMATS];
  if (!fail_err) {
    for (size_t i = 0; i < fmt_count; ++i) {
      int need_dword = (!trusted_internal_restore &&
                        (_stricmp(names[i], "CanIncludeInClipboardHistory") == 0 ||
                         _stricmp(names[i], "CanUploadClipboardToCloudClipboard") == 0));
      classes[i] = need_dword
                       ? PT_CLIP_FMT_COPY
                       : pt_classify_win_clip_format(fmts[i], names[i], trusted_internal_restore, has_dib, NULL, 0);
      if (classes[i] == PT_CLIP_FMT_SENSITIVE) {
        fail_err = "clipboard_sensitive";
        break;
      }
      if (classes[i] == PT_CLIP_FMT_UNSUPPORTED) {
        fail_err = "clipboard_too_large";
        break;
      }
    }
  }
  // Pass 2b: check history/cloud DWORD flags before reading any user payload.
  if (!fail_err && !trusted_internal_restore) {
    for (size_t i = 0; i < fmt_count; ++i) {
      if (_stricmp(names[i], "CanIncludeInClipboardHistory") == 0 ||
          _stricmp(names[i], "CanUploadClipboardToCloudClipboard") == 0) {
        uint8_t *dbuf = NULL;
        size_t dlen = 0;
        const char *rerr = NULL;
        int rok = api->read_fmt_bytes(api->ctx, fmts[i], sizeof(DWORD), &dbuf, &dlen, &rerr);
        classes[i] = pt_classify_win_clip_format(fmts[i], names[i], 0, has_dib, rok ? dbuf : NULL, rok ? dlen : 0);
        free(dbuf);
        if (classes[i] == PT_CLIP_FMT_SENSITIVE) {
          fail_err = "clipboard_sensitive";
          break;
        }
      }
    }
  }

  // Pass 3: read HGLOBAL payloads ONLY after all formats passed classification.
  PtClipFmtBlob *items = (!fail_err && fmt_count > 0)
                             ? (PtClipFmtBlob *)calloc(fmt_count, sizeof(PtClipFmtBlob))
                             : NULL;
  if (!fail_err && fmt_count > 0 && !items) fail_err = "clipboard_too_large";
  size_t kept = 0;
  size_t total_bytes = 0;
  if (!fail_err) {
    for (size_t i = 0; i < fmt_count; ++i) {
      if (classes[i] != PT_CLIP_FMT_COPY) continue;
      uint8_t *buf = NULL;
      size_t blen = 0;
      const char *rerr = NULL;
      size_t rem = (size_t)PT_MAX_CLIPBOARD_SNAPSHOT_BYTES - total_bytes;
      if (!api->read_fmt_bytes(api->ctx, fmts[i], rem, &buf, &blen, &rerr)) {
        fail_err = rerr ? rerr : "clipboard_changed";
        break;
      }
      if (blen == 0 || !buf || blen > rem) {
        free(buf);
        fail_err = (blen > rem) ? "clipboard_too_large" : "clipboard_changed";
        break;
      }
      total_bytes += blen;
      items[kept].fmt = fmts[i];
      items[kept].data = buf;
      items[kept].len = blen;
      kept++;
    }
  }

  DWORD end_seq = api->get_seq(api->ctx);
  api->close_clip(api->ctx);
  if (fail_err || end_seq != initial_seq) {
    for (size_t i = 0; i < kept; ++i) free(items[i].data);
    free(items);
    if (err_out) *err_out = fail_err ? fail_err : "clipboard_changed";
    return 0;
  }
  out->initial_seq = initial_seq;
  out->items = items;
  out->count = kept;
  return 1;
}

static int pt_win_clip_write_temp_ops(const PtWin32ClipApi *api, HWND owner,
                                      const PtClipSnapshot *rollback_snap,
                                      const wchar_t *wtext, size_t wlen,
                                      int *out_has_owned, DWORD *out_owned_seq,
                                      int *out_rolled_back, const char **err_out) {
  if (out_has_owned) *out_has_owned = 0;
  if (out_owned_seq) *out_owned_seq = 0;
  if (out_rolled_back) *out_rolled_back = 0;
  if (!api || !owner || !rollback_snap || !wtext) {
    if (err_out) *err_out = "clipboard_changed";
    return 0;
  }
  PtWinClipFormats cf = api->get_formats(api->ctx);
  if (!pt_win_clip_formats_ready(cf)) {
    if (err_out) *err_out = "write_failed";
    return 0;
  }
  if (!api->open_clip(api->ctx, owner)) {
    if (err_out) *err_out = "clipboard_changed";
    return 0;
  }
  if (api->get_seq(api->ctx) != rollback_snap->initial_seq) {
    api->close_clip(api->ctx);
    if (err_out) *err_out = "clipboard_changed";
    return 0;
  }
  if (!api->empty_clip(api->ctx)) {
    api->close_clip(api->ctx);
    if (err_out) *err_out = "write_failed";
    return 0;
  }
  // Write all suppression flags BEFORE publishing CF_UNICODETEXT; rollback IN-LOCK on any failure!
  DWORD zero = 0;
  int ok = api->write_fmt_bytes(api->ctx, cf.exclude_monitor, &zero, sizeof(DWORD)) &&
           api->write_fmt_bytes(api->ctx, cf.can_history, &zero, sizeof(DWORD)) &&
           api->write_fmt_bytes(api->ctx, cf.can_cloud, &zero, sizeof(DWORD)) &&
           api->write_fmt_bytes(api->ctx, CF_UNICODETEXT, wtext, (wlen + 1) * sizeof(wchar_t));
  if (!ok) {
    int rb = pt_win_clip_write_restore_locked(api, cf, rollback_snap);
    api->close_clip(api->ctx);
    if (out_rolled_back) *out_rolled_back = rb;
    if (err_out) *err_out = "write_failed";
    return 0;
  }
  DWORD owned_seq = api->get_seq(api->ctx);
  api->close_clip(api->ctx);
  if (out_has_owned) *out_has_owned = 1;
  if (out_owned_seq) *out_owned_seq = owned_seq;
  return 1;
}

static int pt_win_clip_restore_ops(const PtWin32ClipApi *api, HWND owner,
                                   const PtClipSnapshot *snap, DWORD owned_seq) {
  if (!api || !owner || !snap) return 0;
  PtWinClipFormats cf = api->get_formats(api->ctx);
  if (snap->count > 0 && !pt_win_clip_formats_ready(cf)) return 0;
  if (!api->open_clip(api->ctx, owner)) return 0;
  if (api->get_seq(api->ctx) != owned_seq) {
    api->close_clip(api->ctx);
    return 0;
  }
  int ok = pt_win_clip_write_restore_locked(api, cf, snap);
  api->close_clip(api->ctx);
  return ok;
}

typedef struct {
  int has_saved;
  LONG saved_seq;
  HWND hwnd;
  HWND content_hwnd;
  uint32_t wid;
  DWORD real_pid;
  DWORD host_pid;
  FILETIME real_create_time;
  FILETIME host_create_time;
  int has_real_ct;
  int has_host_ct;
  HMONITOR mon;
  RECT mon_rc;
  double scale;
  PtRect bounds_dip;
  PtRuntimeId saved_rid;
  int had_selection;
  PtWinEditableSnapshot pick_snap;
} PtFillTargetInfo;

typedef struct {
  void *ctx;
  ULONGLONG (*now_ms)(void *ctx);
  void (*sleep_ms)(void *ctx, DWORD ms);
  int (*is_screen_locked)(void *ctx);
  const char *(*abort_reason)(void *ctx, int gen);
  int (*resolve_target)(void *ctx, int pid, unsigned int wid, PtFillTargetInfo *out, const char **err_out);
  int (*recheck_target)(void *ctx, const PtFillTargetInfo *target, const char **err_out);
  int (*is_foreground)(void *ctx, const PtFillTargetInfo *target);
  int (*handoff_foreground)(void *ctx, const PtFillTargetInfo *target, int gen, const char **err_out);
  int (*ime_composing)(void *ctx, const PtFillTargetInfo *target);
  int (*modifiers_clear)(void *ctx);
  int (*snapshot_clipboard)(void *ctx, PtClipSnapshot *out, const char **err_out);
  DWORD (*clipboard_seq)(void *ctx);
  int (*write_temp_clipboard)(void *ctx, const PtClipSnapshot *rollback_snap, const wchar_t *wtext, size_t wlen,
                              int *out_has_owned, DWORD *out_owned_seq, int *out_rolled_back,
                              const char **err_out);
  int (*restore_clipboard)(void *ctx, const PtClipSnapshot *snap, DWORD owned_seq);
  int (*validate_focused)(void *ctx, const PtFillTargetInfo *target, PtRect expected_bounds,
                          void *ref_el, const PtRuntimeId *ref_rid, int is_final_check,
                          ULONGLONG walk_deadline_ms, void **out_el, PtRuntimeId *out_rid,
                          const char **err_out);
  int (*confirm_focused_fast)(void *ctx, const PtFillTargetInfo *target, void *expected_el,
                              const PtRuntimeId *expected_rid);
  int (*try_refocus_saved)(void *ctx, const PtFillTargetInfo *target, PtRect expected_bounds,
                           int gen, ULONGLONG deadline_ms);
  PtWinEditableSnapshot (*capture_snapshot)(void *ctx, void *el, int post_paste);
  void (*release_el)(void *ctx, void *el);
  UINT (*send_ctrl_v)(void *ctx);
} PtFillOps;

static int pt_fill_poll_editable_ops(const PtFillOps *ops, const PtFillTargetInfo *target,
                                     PtRect expected_bounds, int gen, ULONGLONG deadline_ms,
                                     void **out_el, PtRuntimeId *out_rid, const char **err_out) {
  *out_el = NULL;
  memset(out_rid, 0, sizeof(*out_rid));
  const char *focus_err = "target_not_editable";
  for (;;) {
    const char *ab = ops->abort_reason(ops->ctx, gen);
    if (ab) {
      if (err_out) *err_out = ab;
      return 0;
    }
    if (!ops->is_foreground(ops->ctx, target)) {
      if (err_out) *err_out = "app_not_frontmost";
      return 0;
    }
    const char *win_err = NULL;
    if (!ops->recheck_target(ops->ctx, target, &win_err)) {
      if (err_out) *err_out = win_err ? win_err : "window_changed";
      return 0;
    }
    ULONGLONG walk_deadline = ops->now_ms(ops->ctx) + 250ULL;
    if (ops->validate_focused(ops->ctx, target, expected_bounds, NULL, &target->saved_rid, 0,
                              walk_deadline, out_el, out_rid, &focus_err) && *out_el) {
      return 1;
    }
    if (!focus_err || (strcmp(focus_err, "target_not_editable") != 0 &&
                       strcmp(focus_err, "transient_ax") != 0)) {
      if (err_out) *err_out = focus_err ? focus_err : "target_not_editable";
      return 0;
    }
    if (ops->now_ms(ops->ctx) >= deadline_ms) {
      if (err_out) {
        *err_out = (focus_err && strcmp(focus_err, "transient_ax") == 0)
                       ? "protected_target"
                       : (focus_err ? focus_err : "target_not_editable");
      }
      return 0;
    }
    ops->sleep_ms(ops->ctx, 20);
  }
}

static char *pt_fill_back_core_ops(const PtFillOps *ops, int gen, int pid, unsigned int wid,
                                   PtRect expected_bounds, const char *text, long long text_len,
                                   long long *len) {
  if (len) *len = 0;
  if (!ops) return pt_fill_json(0, 0, "paste_failed", len);
  const char *ab = ops->abort_reason(ops->ctx, gen);
  if (ab) return pt_fill_json(0, 0, ab, len);
  if (pid <= 0 || wid == 0 || !text || text_len <= 0 || text_len > PT_MAX_FILL_TEXT_BYTES ||
      !pt_rect_valid(expected_bounds)) {
    return pt_fill_json(0, 0, "target_not_editable", len);
  }
  wchar_t *wtext = NULL;
  size_t wlen = 0;
  if (!pt_utf8_to_wide_strict(text, (size_t)text_len, &wtext, &wlen)) {
    return pt_fill_json(0, 0, "write_failed", len);
  }

  PtFillTargetInfo target;
  memset(&target, 0, sizeof(target));
  const char *err = NULL;
  if (!ops->resolve_target(ops->ctx, pid, wid, &target, &err) || !target.has_saved || target.saved_rid.len <= 0) {
    free(wtext);
    return pt_fill_json(0, 0, err ? err : "window_changed", len);
  }

  PtClipSnapshot clip_snap;
  memset(&clip_snap, 0, sizeof(clip_snap));
  if (!ops->snapshot_clipboard(ops->ctx, &clip_snap, &err)) {
    free(wtext);
    return pt_fill_json(0, 0, err ? err : "clipboard_changed", len);
  }

  if (!ops->handoff_foreground(ops->ctx, &target, gen, &err)) {
    pt_clip_snapshot_free(&clip_snap);
    free(wtext);
    return pt_fill_json(0, 0, err ? err : "app_not_frontmost", len);
  }

  // Phase A: bounded native focus settle (250 ms).
  void *verified_el = NULL;
  PtRuntimeId verified_rid;
  memset(&verified_rid, 0, sizeof(verified_rid));
  ULONGLONG phase_a_deadline = ops->now_ms(ops->ctx) + 250ULL;
  int converged = pt_fill_poll_editable_ops(ops, &target, expected_bounds, gen, phase_a_deadline,
                                            &verified_el, &verified_rid, &err);

  // Phase B: explicit UIA SetFocus fallback (200 ms) bound strictly to original target identity.
  if (!converged && err && strcmp(err, "target_not_editable") == 0 &&
      ops->is_foreground(ops->ctx, &target)) {
    ULONGLONG phase_b_deadline = ops->now_ms(ops->ctx) + 200ULL;
    if (ops->try_refocus_saved(ops->ctx, &target, expected_bounds, gen, phase_b_deadline)) {
      ops->sleep_ms(ops->ctx, 20);
      converged = pt_fill_poll_editable_ops(ops, &target, expected_bounds, gen, phase_b_deadline,
                                            &verified_el, &verified_rid, &err);
    }
  }

  if (!converged || !verified_el) {
    if (verified_el) ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    free(wtext);
    return pt_fill_json(0, 0, err ? err : "target_not_editable", len);
  }

  // Pre-write checks (avoid unnecessary clipboard churn when IME/selection/modifiers already block paste).
  ab = ops->abort_reason(ops->ctx, gen);
  if (ab || !ops->is_foreground(ops->ctx, &target)) {
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    free(wtext);
    return pt_fill_json(0, 0, ab ? ab : "app_not_frontmost", len);
  }
  if (ops->ime_composing(ops->ctx, &target)) {
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    free(wtext);
    return pt_fill_json(0, 0, "paste_failed", len);
  }
  PtWinEditableSnapshot pre_check = ops->capture_snapshot(ops->ctx, verified_el, 0);
  if (!pre_check.readable ||
      !pt_refocused_selection_safe_win(target.had_selection, &target.pick_snap, &pre_check)) {
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    free(wtext);
    return pt_fill_json(0, 0, "target_not_editable", len);
  }
  ULONGLONG mod_deadline = ops->now_ms(ops->ctx) + 150ULL;
  while (!ops->modifiers_clear(ops->ctx)) {
    if (ops->now_ms(ops->ctx) >= mod_deadline || ops->abort_reason(ops->ctx, gen) != NULL ||
        !ops->is_foreground(ops->ctx, &target)) {
      const char *merr = ops->abort_reason(ops->ctx, gen);
      ops->release_el(ops->ctx, verified_el);
      pt_clip_snapshot_free(&clip_snap);
      free(wtext);
      return pt_fill_json(0, 0, merr ? merr : "paste_failed", len);
    }
    ops->sleep_ms(ops->ctx, 15);
  }

  int has_owned = 0;
  DWORD owned_seq = 0;
  int rolled_back = 0;
  const char *write_err = NULL;
  int wrote = ops->write_temp_clipboard(ops->ctx, &clip_snap, wtext, wlen,
                                        &has_owned, &owned_seq, &rolled_back, &write_err);
  free(wtext);
  wtext = NULL;
  if (!wrote) {
    int restored = rolled_back;
    if (!restored && pt_can_restore_clipboard_seq(has_owned, owned_seq, ops->clipboard_seq(ops->ctx))) {
      restored = ops->restore_clipboard(ops->ctx, &clip_snap, owned_seq);
    }
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, write_err ? write_err : "write_failed", len);
  }

  auto restore_if_owned = [&]() -> int {
    if (!pt_can_restore_clipboard_seq(has_owned, owned_seq, ops->clipboard_seq(ops->ctx))) return 0;
    return ops->restore_clipboard(ops->ctx, &clip_snap, owned_seq);
  };

  // Slow UIA re-validation and fresh pre-paste snapshot happen BEFORE the tight final gate.
  void *final_el = NULL;
  PtRuntimeId final_rid;
  memset(&final_rid, 0, sizeof(final_rid));
  const char *final_focus_err = NULL;
  ULONGLONG final_deadline = ops->now_ms(ops->ctx) + 250ULL;
  if (!ops->validate_focused(ops->ctx, &target, expected_bounds, verified_el, &verified_rid, 1,
                             final_deadline, &final_el, &final_rid, &final_focus_err) || !final_el) {
    if (final_el) ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    const char *ferr = (final_focus_err && strcmp(final_focus_err, "transient_ax") == 0)
                           ? "protected_target"
                           : (final_focus_err ? final_focus_err : "window_changed");
    return pt_fill_json(0, restored, ferr, len);
  }

  PtWinEditableSnapshot before_snap = ops->capture_snapshot(ops->ctx, final_el, 0);
  if (!before_snap.readable ||
      !pt_refocused_selection_safe_win(target.had_selection, &target.pick_snap, &before_snap)) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, "target_not_editable", len);
  }

  // Tight final TOCTOU gate immediately before global SendInput(Ctrl+V):
  // Run desktop-wide IME enumeration and target recheck BEFORE bounded focus confirmation,
  // then perform non-blocking foreground, modifier, abort, and clipboard-seq checks right before SendInput.
  ab = ops->abort_reason(ops->ctx, gen);
  if (ab) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, ab, len);
  }
  if (ops->ime_composing(ops->ctx, &target)) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, "paste_failed", len);
  }
  const char *recheck_err = NULL;
  if (!ops->recheck_target(ops->ctx, &target, &recheck_err)) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, recheck_err ? recheck_err : "window_changed", len);
  }
  if (!ops->is_foreground(ops->ctx, &target)) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, "app_not_frontmost", len);
  }
  ULONGLONG fast_t0 = ops->now_ms(ops->ctx);
  int fast_ok = ops->confirm_focused_fast(ops->ctx, &target, final_el, &final_rid);
  ULONGLONG fast_t1 = ops->now_ms(ops->ctx);
  if (!fast_ok || fast_t1 < fast_t0 || (fast_t1 - fast_t0) > 50ULL) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, "window_changed", len);
  }
  if (!ops->is_foreground(ops->ctx, &target)) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, "app_not_frontmost", len);
  }
  if (!ops->modifiers_clear(ops->ctx)) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, "paste_failed", len);
  }
  ab = ops->abort_reason(ops->ctx, gen);
  if (ab) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, ab, len);
  }
  if (!pt_can_restore_clipboard_seq(has_owned, owned_seq, ops->clipboard_seq(ops->ctx))) {
    ops->release_el(ops->ctx, final_el);
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, 0, "clipboard_changed", len);
  }

  // Commit point: once V-down (sent >= 2) may have been queued, hold clipboard up to 1500 ms until
  // UIA content mutation or screen lock (never shorten on session cancel).
  UINT sent = ops->send_ctrl_v(ops->ctx);
  int maybe_committed = 0;
  pt_eval_send_ctrl_v_result(sent, NULL, NULL, &maybe_committed);
  if (!maybe_committed) {
    ops->release_el(ops->ctx, final_el);
    int restored = restore_if_owned();
    ops->release_el(ops->ctx, verified_el);
    pt_clip_snapshot_free(&clip_snap);
    return pt_fill_json(0, restored, "paste_failed", len);
  }

  ULONGLONG poll_deadline = ops->now_ms(ops->ctx) + 1500ULL;
  int mutated = 0;
  int hit_lock = 0;
  while (ops->now_ms(ops->ctx) < poll_deadline) {
    ops->sleep_ms(ops->ctx, 30);
    PtWinEditableSnapshot after_snap = ops->capture_snapshot(ops->ctx, final_el, 1);
    if (pt_did_paste_mutate_target_win(&before_snap, &after_snap)) {
      mutated = 1;
      ops->sleep_ms(ops->ctx, 45);
      break;
    }
    if (!pt_can_restore_clipboard_seq(has_owned, owned_seq, ops->clipboard_seq(ops->ctx))) {
      break;
    }
    if (ops->is_screen_locked(ops->ctx)) {
      hit_lock = 1;
      break;
    }
  }

  ops->release_el(ops->ctx, final_el);
  ops->release_el(ops->ctx, verified_el);
  int restored = restore_if_owned();
  pt_clip_snapshot_free(&clip_snap);
  if (!mutated) {
    return pt_fill_json(0, restored, hit_lock ? "locked" : "paste_failed", len);
  }
  return pt_fill_json(1, restored, "", len);
}

#ifndef COMMA_POINT_WIN_PURE_ONLY

// ---- COM RAII helper (zero STL dependencies) ----

template <typename T>
struct PtComPtr {
  T *p;
  PtComPtr() : p(NULL) {}
  ~PtComPtr() { reset(); }
  PtComPtr(const PtComPtr &) = delete;
  PtComPtr &operator=(const PtComPtr &) = delete;
  void reset(T *n = NULL) {
    if (p) p->Release();
    p = n;
  }
  T *detach() {
    T *r = p;
    p = NULL;
    return r;
  }
  T **put() {
    reset();
    return &p;
  }
  T *operator->() const { return p; }
  operator bool() const { return p != NULL; }
};

// ---- Session lock latch & WTS session notification listener ----

extern "C" int comma_point_is_screen_locked(void);
extern "C" int comma_point_revoked(void);

static volatile LONG pt_session_locked = -1;
static volatile LONG pt_generation = 0;
static SRWLOCK pt_wts_lock = SRWLOCK_INIT;
static volatile LONG pt_wts_registered = 0;
static volatile LONG pt_wts_shutting_down = 0;
static volatile LONG pt_wts_atexit_added = 0;
static HWND pt_wts_hwnd = NULL;
static HANDLE pt_wts_thread = NULL;

struct PtWtsInit {
  HANDLE ready_ev;
  volatile LONG ok;
  volatile LONG cancel;
  volatile LONG refs;
};

static PtWtsInit *pt_wts_init_create(void) {
  PtWtsInit *init = (PtWtsInit *)calloc(1, sizeof(PtWtsInit));
  if (!init) return NULL;
  init->ready_ev = CreateEventW(NULL, TRUE, FALSE, NULL);
  if (!init->ready_ev) {
    free(init);
    return NULL;
  }
  init->refs = 2; // 1 for caller, 1 for worker thread
  return init;
}

static int pt_wts_init_release(PtWtsInit *init) {
  if (!init) return 0;
  if (InterlockedDecrement(&init->refs) == 0) {
    if (init->ready_ev) CloseHandle(init->ready_ev);
    free(init);
    return 1;
  }
  return 0;
}

static void pt_revoke_session(void) {
  InterlockedCompareExchange(&pt_session_locked, 1, 0);
}

static LRESULT CALLBACK pt_wts_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  if (msg == WM_WTSSESSION_CHANGE) {
    if (pt_wts_event_revokes(wp)) {
      pt_revoke_session();
    }
    return 0;
  }
  if (msg == WM_CLOSE) {
    WTSUnRegisterSessionNotification(hwnd);
    DestroyWindow(hwnd);
    return 0;
  }
  if (msg == WM_DESTROY) {
    PostQuitMessage(0);
    return 0;
  }
  return DefWindowProcW(hwnd, msg, wp, lp);
}

static DWORD WINAPI pt_wts_thread_proc(LPVOID lp) {
  PtWtsInit *init = (PtWtsInit *)lp;
  WNDCLASSEXW wc;
  memset(&wc, 0, sizeof(wc));
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = pt_wts_wndproc;
  wc.hInstance = GetModuleHandleW(NULL);
  wc.lpszClassName = L"CommaPointWtsWatch";
  RegisterClassExW(&wc);
  HWND h = CreateWindowExW(0, wc.lpszClassName, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, NULL, wc.hInstance, NULL);
  if (!h) {
    if (init) {
      if (init->ready_ev) SetEvent(init->ready_ev);
      pt_wts_init_release(init);
    }
    return 0;
  }
  if (init && InterlockedCompareExchange(&init->cancel, 0, 0) != 0) {
    DestroyWindow(h);
    if (init->ready_ev) SetEvent(init->ready_ev);
    pt_wts_init_release(init);
    return 0;
  }
  if (!WTSRegisterSessionNotification(h, NOTIFY_FOR_THIS_SESSION)) {
    DestroyWindow(h);
    if (init) {
      if (init->ready_ev) SetEvent(init->ready_ev);
      pt_wts_init_release(init);
    }
    return 0;
  }
  if (init && InterlockedCompareExchange(&init->cancel, 0, 0) != 0) {
    WTSUnRegisterSessionNotification(h);
    DestroyWindow(h);
    if (init->ready_ev) SetEvent(init->ready_ev);
    pt_wts_init_release(init);
    return 0;
  }
  InterlockedExchangePointer((PVOID *)&pt_wts_hwnd, (PVOID)h);
  InterlockedExchange(&pt_wts_registered, 1);
  if (init) {
    InterlockedExchange(&init->ok, 1);
    if (init->ready_ev) SetEvent(init->ready_ev);
    pt_wts_init_release(init);
  }
  MSG m;
  while (GetMessageW(&m, NULL, 0, 0) > 0) {
    TranslateMessage(&m);
    DispatchMessageW(&m);
  }
  InterlockedExchange(&pt_wts_registered, 0);
  InterlockedExchangePointer((PVOID *)&pt_wts_hwnd, NULL);
  if (InterlockedCompareExchange(&pt_wts_shutting_down, 0, 0) == 0) {
    pt_revoke_session();
  }
  return 0;
}

static void pt_wts_shutdown(void) {
  AcquireSRWLockExclusive(&pt_wts_lock);
  InterlockedExchange(&pt_wts_shutting_down, 1);
  HWND h = (HWND)InterlockedCompareExchangePointer((PVOID *)&pt_wts_hwnd, NULL, NULL);
  if (h) PostMessageW(h, WM_CLOSE, 0, 0);
  if (pt_wts_thread) {
    if (WaitForSingleObject(pt_wts_thread, 250) == WAIT_OBJECT_0) {
      CloseHandle(pt_wts_thread);
      pt_wts_thread = NULL;
    }
  }
  InterlockedExchange(&pt_wts_registered, 0);
  ReleaseSRWLockExclusive(&pt_wts_lock);
}

static int pt_ensure_wts_watch(void) {
  AcquireSRWLockExclusive(&pt_wts_lock);
  if (InterlockedCompareExchange(&pt_wts_registered, 0, 0) == 1 &&
      pt_wts_thread && WaitForSingleObject(pt_wts_thread, 0) == WAIT_TIMEOUT) {
    ReleaseSRWLockExclusive(&pt_wts_lock);
    return 1;
  }
  if (pt_wts_thread) {
    HWND old_h = (HWND)InterlockedCompareExchangePointer((PVOID *)&pt_wts_hwnd, NULL, NULL);
    if (old_h) PostMessageW(old_h, WM_CLOSE, 0, 0);
    if (WaitForSingleObject(pt_wts_thread, 250) != WAIT_OBJECT_0) {
      // Never spawn a second listener thread while the previous one is still alive.
      InterlockedExchange(&pt_wts_registered, 0);
      ReleaseSRWLockExclusive(&pt_wts_lock);
      return 0;
    }
    CloseHandle(pt_wts_thread);
    pt_wts_thread = NULL;
  }
  InterlockedExchange(&pt_wts_registered, 0);
  InterlockedExchange(&pt_wts_shutting_down, 0);

  PtWtsInit *init = pt_wts_init_create();
  if (!init) {
    ReleaseSRWLockExclusive(&pt_wts_lock);
    return 0;
  }
  HANDLE th = CreateThread(NULL, 0, pt_wts_thread_proc, init, 0, NULL);
  if (!th) {
    pt_wts_init_release(init);
    pt_wts_init_release(init);
    ReleaseSRWLockExclusive(&pt_wts_lock);
    return 0;
  }
  pt_wts_thread = th;
  if (InterlockedCompareExchange(&pt_wts_atexit_added, 1, 0) == 0) {
    atexit(pt_wts_shutdown);
  }
  DWORD wr = WaitForSingleObject(init->ready_ev, 500);
  int ready = (wr == WAIT_OBJECT_0 && InterlockedCompareExchange(&init->ok, 0, 0) == 1 &&
               InterlockedCompareExchange(&pt_wts_registered, 0, 0) == 1);
  if (wr != WAIT_OBJECT_0) {
    InterlockedExchange(&init->cancel, 1);
    HWND late_h = (HWND)InterlockedCompareExchangePointer((PVOID *)&pt_wts_hwnd, NULL, NULL);
    if (late_h) PostMessageW(late_h, WM_CLOSE, 0, 0);
    if (WaitForSingleObject(pt_wts_thread, 250) == WAIT_OBJECT_0) {
      CloseHandle(pt_wts_thread);
      pt_wts_thread = NULL;
    }
    InterlockedExchange(&pt_wts_registered, 0);
    pt_wts_init_release(init);
    ReleaseSRWLockExclusive(&pt_wts_lock);
    return 0;
  }
  pt_wts_init_release(init);
  if (!ready) {
    if (WaitForSingleObject(pt_wts_thread, 250) == WAIT_OBJECT_0) {
      CloseHandle(pt_wts_thread);
      pt_wts_thread = NULL;
    }
    InterlockedExchange(&pt_wts_registered, 0);
  }
  ReleaseSRWLockExclusive(&pt_wts_lock);
  return ready;
}

static int pt_system_locked(void) {
  HDESK desk = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
  if (!desk) return 1;
  wchar_t name[64];
  DWORD needed = 0;
  int locked = 1;
  if (GetUserObjectInformationW(desk, UOI_NAME, name, sizeof(name) - sizeof(wchar_t), &needed)) {
    name[63] = L'\0';
    if (!pt_is_secure_desktop_name(name)) locked = 0;
  }
  CloseDesktop(desk);
  return locked;
}

static int pt_current(int gen) {
  return gen == (int)InterlockedCompareExchange(&pt_generation, 0, 0) &&
         comma_point_revoked() == 0;
}

static int pt_session_active(void) {
  return InterlockedCompareExchange(&pt_session_locked, 0, 0) == 0 &&
         comma_point_revoked() == 0;
}

// ---- Bound overlay/panel HWND (via Invar mb_app_hwnd_of) & initiating display snapshot ----

extern "C" void *mb_app_hwnd_of(int wid);

static SRWLOCK pt_screen_lock = SRWLOCK_INIT;
static struct {
  PtOverlayBind overlay;
  int overlay_wid;
  HWND overlay_hwnd;
  int panel_wid;
  HWND panel_hwnd;
} pt_session_screen;

static struct {
  int has_entry;
  int gen;
  int valid;
  PtOverlayBind overlay;
  PtRect drag_dip;
  RECT drag_phys;
  const char *reason;
} pt_pending_region;

static int pt_get_window_client_phys_rect(HWND h, RECT *out) {
  if (!h || !out) return 0;
  RECT cr = {0, 0, 0, 0};
  if (!GetClientRect(h, &cr) || cr.right <= cr.left || cr.bottom <= cr.top) return 0;
  POINT tl = {cr.left, cr.top};
  POINT br = {cr.right, cr.bottom};
  if (!ClientToScreen(h, &tl) || !ClientToScreen(h, &br) || br.x <= tl.x || br.y <= tl.y) return 0;
  out->left = tl.x;
  out->top = tl.y;
  out->right = br.x;
  out->bottom = br.y;
  return 1;
}

static void pt_reset_session_screen(void) {
  AcquireSRWLockExclusive(&pt_screen_lock);
  memset(&pt_session_screen, 0, sizeof(pt_session_screen));
  memset(&pt_pending_region, 0, sizeof(pt_pending_region));
  ReleaseSRWLockExclusive(&pt_screen_lock);
}

static int pt_is_bound_point_ask_hwnd(HWND h) {
  if (!h) return 0;
  AcquireSRWLockShared(&pt_screen_lock);
  int match = (h == pt_session_screen.overlay_hwnd || h == pt_session_screen.panel_hwnd);
  ReleaseSRWLockShared(&pt_screen_lock);
  return match;
}

typedef HWND (*PtWidLookupFn)(int wid);
typedef int (*PtHwndOwnerCheckFn)(HWND h, DWORD self_pid);

static HWND pt_default_wid_lookup(int wid) {
  return wid > 0 ? (HWND)mb_app_hwnd_of(wid) : NULL;
}

static int pt_default_hwnd_owner_check(HWND h, DWORD self_pid) {
  if (!h || !IsWindow(h)) return 0;
  DWORD pid = 0;
  GetWindowThreadProcessId(h, &pid);
  return pid != 0 && pid == self_pid;
}

// Resolves the exact native HWND for a Point to Ask window slot (`wid`) using `mb_app_hwnd_of`
// rather than guessing by geometry/title, validating that the HWND is live and owned by us.
static HWND pt_resolve_slot_hwnd_ex(int wid, PtWidLookupFn lookup, DWORD self_pid, PtHwndOwnerCheckFn check_owner) {
  if (wid <= 0 || !lookup || !check_owner) return NULL;
  HWND h = lookup(wid);
  if (!h || !check_owner(h, self_pid)) return NULL;
  return h;
}

static HWND pt_resolve_slot_hwnd(int wid) {
  return pt_resolve_slot_hwnd_ex(wid, pt_default_wid_lookup, GetCurrentProcessId(), pt_default_hwnd_owner_check);
}

struct PtMonListCtx {
  PtMonInfo mons[32];
  size_t count;
};

static BOOL CALLBACK pt_enum_all_monitors(HMONITOR mon, HDC, LPRECT, LPARAM lp) {
  PtMonListCtx *c = (PtMonListCtx *)lp;
  if (c->count >= 32) return FALSE;
  MONITORINFO mi;
  memset(&mi, 0, sizeof(mi));
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(mon, &mi)) return TRUE;
  double k = pt_monitor_scale(mon);
  if (k <= 0.0) k = 1.0;
  c->mons[c->count].mon = mon;
  c->mons[c->count].rc_phys = mi.rcMonitor;
  c->mons[c->count].scale = k;
  c->count++;
  return TRUE;
}

static size_t pt_snapshot_monitors(PtMonInfo out[32]) {
  PtMonListCtx c;
  memset(&c, 0, sizeof(c));
  EnumDisplayMonitors(NULL, NULL, pt_enum_all_monitors, (LPARAM)&c);
  if (c.count > 0) memcpy(out, c.mons, c.count * sizeof(PtMonInfo));
  return c.count;
}

// ---- Monitor DPI scale & mixed-DPI cursor pairing ----

typedef HRESULT (WINAPI *PtGetDpiForMonitorFn)(HMONITOR, int, UINT *, UINT *);

// Display selection and capture may be the first callers on different threads.
static BOOL CALLBACK pt_load_monitor_dpi(PINIT_ONCE, PVOID param, PVOID *) {
  HMODULE shcore = LoadLibraryExW(L"shcore.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (shcore) {
    FARPROC symbol = GetProcAddress(shcore, "GetDpiForMonitor");
    static_assert(sizeof(symbol) == sizeof(PtGetDpiForMonitorFn), "unexpected Win32 function pointer size");
    memcpy(param, &symbol, sizeof(symbol));
  }
  return TRUE;
}

static double pt_monitor_scale(HMONITOR mon) {
  if (!mon) return 1.0;
  static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
  static PtGetDpiForMonitorFn fn = NULL;
  InitOnceExecuteOnce(&once, pt_load_monitor_dpi, &fn, NULL);
  if (fn) {
    UINT dx = 96, dy = 96;
    if (SUCCEEDED(fn(mon, 0 /* MDT_EFFECTIVE_DPI */, &dx, &dy)) && dx > 0) {
      return (double)dx / 96.0;
    }
  }
  HDC dc = GetDC(NULL);
  double k = 1.0;
  if (dc) {
    int dpi = GetDeviceCaps(dc, LOGPIXELSX);
    if (dpi > 0) k = (double)dpi / 96.0;
    ReleaseDC(NULL, dc);
  }
  return k;
}

static SRWLOCK pt_cursor_lock = SRWLOCK_INIT;
static struct {
  int valid;
  double dip_x, dip_y;
  LONG phys_x, phys_y;
  HMONITOR mon;
  double scale;
} pt_last_cursor = {0, 0.0, 0.0, 0, 0, NULL, 1.0};

struct PtMonSearch {
  double dip_x, dip_y;
  int found;
  HMONITOR mon;
  double scale;
  POINT phys;
};

static BOOL CALLBACK pt_enum_mon_for_dip(HMONITOR mon, HDC, LPRECT, LPARAM lp) {
  PtMonSearch *s = (PtMonSearch *)lp;
  MONITORINFO mi;
  memset(&mi, 0, sizeof(mi));
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(mon, &mi)) return TRUE;
  double k = pt_monitor_scale(mon);
  if (k <= 0.0) k = 1.0;
  LONG px = (LONG)llround(s->dip_x * k);
  LONG py = (LONG)llround(s->dip_y * k);
  if (px >= mi.rcMonitor.left && px < mi.rcMonitor.right &&
      py >= mi.rcMonitor.top && py < mi.rcMonitor.bottom) {
    s->found = 1;
    s->mon = mon;
    s->scale = k;
    s->phys.x = px;
    s->phys.y = py;
    return FALSE;
  }
  return TRUE;
}

static int pt_resolve_point(double dip_x, double dip_y, POINT *out_phys, HMONITOR *out_mon, double *out_scale) {
  if (!isfinite(dip_x) || !isfinite(dip_y)) return 0;
  // 1. Exact pairing from last comma_point_cursor() avoids mixed-DPI DIP overlap ambiguity.
  AcquireSRWLockShared(&pt_cursor_lock);
  int matched_last = pt_last_cursor.valid &&
                     fabs(dip_x - pt_last_cursor.dip_x) <= 0.5 &&
                     fabs(dip_y - pt_last_cursor.dip_y) <= 0.5;
  HMONITOR last_mon = pt_last_cursor.mon;
  double last_scale = pt_last_cursor.scale;
  ReleaseSRWLockShared(&pt_cursor_lock);
  if (matched_last && last_mon && last_scale > 0.0) {
    POINT p = {(LONG)llround(dip_x * last_scale), (LONG)llround(dip_y * last_scale)};
    if (MonitorFromPoint(p, MONITOR_DEFAULTTONULL) == last_mon) {
      if (out_phys) *out_phys = p;
      if (out_mon) *out_mon = last_mon;
      if (out_scale) *out_scale = last_scale;
      return 1;
    }
  }
  // 2. Prefer the monitor currently containing the live cursor if DIP maps inside it.
  POINT cur = {0, 0};
  if (GetCursorPos(&cur)) {
    HMONITOR cm = MonitorFromPoint(cur, MONITOR_DEFAULTTONULL);
    if (cm) {
      MONITORINFO mi;
      memset(&mi, 0, sizeof(mi));
      mi.cbSize = sizeof(mi);
      if (GetMonitorInfoW(cm, &mi)) {
        double k = pt_monitor_scale(cm);
        if (k <= 0.0) k = 1.0;
        POINT p = {(LONG)llround(dip_x * k), (LONG)llround(dip_y * k)};
        if (p.x >= mi.rcMonitor.left && p.x < mi.rcMonitor.right &&
            p.y >= mi.rcMonitor.top && p.y < mi.rcMonitor.bottom) {
          if (out_phys) *out_phys = p;
          if (out_mon) *out_mon = cm;
          if (out_scale) *out_scale = k;
          return 1;
        }
      }
    }
  }
  // 3. Scan all monitors.
  PtMonSearch search = {dip_x, dip_y, 0, NULL, 1.0, {0, 0}};
  EnumDisplayMonitors(NULL, NULL, pt_enum_mon_for_dip, (LPARAM)&search);
  if (search.found) {
    if (out_phys) *out_phys = search.phys;
    if (out_mon) *out_mon = search.mon;
    if (out_scale) *out_scale = search.scale;
    return 1;
  }
  // 4. Primary monitor fallback.
  HMONITOR prim = MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  double k = pt_monitor_scale(prim);
  if (k <= 0.0) k = 1.0;
  if (out_phys) {
    out_phys->x = (LONG)llround(dip_x * k);
    out_phys->y = (LONG)llround(dip_y * k);
  }
  if (out_mon) *out_mon = prim;
  if (out_scale) *out_scale = k;
  return prim != NULL;
}

// ---- External foreground HWND save & conditional restore ----

static SRWLOCK pt_fg_lock = SRWLOCK_INIT;
static struct {
  HWND hwnd;
  HWND focus_hwnd;
  DWORD pid;
  DWORD focus_pid;
  FILETIME create_time;
  FILETIME focus_create_time;
  int has_create_time;
  int has_focus_create_time;
} pt_saved_fg = {NULL, NULL, 0, 0, {0, 0}, {0, 0}, 0, 0};

static int pt_read_process_create_time(DWORD pid, FILETIME *out) {
  HANDLE hp = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!hp) return 0;
  FILETIME ct, et, kt, ut;
  int ok = GetProcessTimes(hp, &ct, &et, &kt, &ut) ? 1 : 0;
  CloseHandle(hp);
  if (ok && out) *out = ct;
  return ok;
}

static int pt_is_self_overlay_hwnd(HWND h) {
  if (!h) return 0;
  DWORD pid = 0;
  GetWindowThreadProcessId(h, &pid);
  if (pid != GetCurrentProcessId()) return 0;
  DWORD style = (DWORD)GetWindowLongW(h, GWL_STYLE);
  DWORD ex = (DWORD)GetWindowLongW(h, GWL_EXSTYLE);
  return pt_is_self_overlay_style(style, ex);
}

static void pt_save_external_fg(void) {
  HWND fg = GetForegroundWindow();
  AcquireSRWLockExclusive(&pt_fg_lock);
  memset(&pt_saved_fg, 0, sizeof(pt_saved_fg));
  if (fg && IsWindow(fg) && !pt_is_self_overlay_hwnd(fg)) {
    DWORD pid = 0;
    DWORD tid = GetWindowThreadProcessId(fg, &pid);
    if (pid != 0) {
      pt_saved_fg.hwnd = fg;
      pt_saved_fg.pid = pid;
      pt_saved_fg.has_create_time = pt_read_process_create_time(pid, &pt_saved_fg.create_time);
      GUITHREADINFO gti;
      memset(&gti, 0, sizeof(gti));
      gti.cbSize = sizeof(gti);
      if (tid != 0 && GetGUIThreadInfo(tid, &gti) && gti.hwndFocus && IsWindow(gti.hwndFocus)) {
        HWND root_f = GetAncestor(gti.hwndFocus, GA_ROOT);
        if (root_f == fg) {
          DWORD fpid = 0;
          GetWindowThreadProcessId(gti.hwndFocus, &fpid);
          if (fpid != 0) {
            pt_saved_fg.focus_hwnd = gti.hwndFocus;
            pt_saved_fg.focus_pid = fpid;
            pt_saved_fg.has_focus_create_time = pt_read_process_create_time(fpid, &pt_saved_fg.focus_create_time);
          }
        }
      }
    }
  }
  ReleaseSRWLockExclusive(&pt_fg_lock);
}

static void pt_clear_saved_fg(void) {
  AcquireSRWLockExclusive(&pt_fg_lock);
  memset(&pt_saved_fg, 0, sizeof(pt_saved_fg));
  ReleaseSRWLockExclusive(&pt_fg_lock);
}

static void pt_restore_external_fg_if_ours(void) {
  HWND target = NULL;
  DWORD target_pid = 0;
  FILETIME target_ct = {0, 0};
  int has_ct = 0;
  AcquireSRWLockExclusive(&pt_fg_lock);
  target = pt_saved_fg.hwnd;
  target_pid = pt_saved_fg.pid;
  target_ct = pt_saved_fg.create_time;
  has_ct = pt_saved_fg.has_create_time;
  memset(&pt_saved_fg, 0, sizeof(pt_saved_fg));
  ReleaseSRWLockExclusive(&pt_fg_lock);

  if (!target || target_pid == 0) return;
  HWND cur = GetForegroundWindow();
  int has_bound_hwnds = 0;
  AcquireSRWLockShared(&pt_screen_lock);
  has_bound_hwnds = (pt_session_screen.overlay_hwnd != NULL || pt_session_screen.panel_hwnd != NULL);
  ReleaseSRWLockShared(&pt_screen_lock);
  int cur_is_overlay = has_bound_hwnds ? pt_is_bound_point_ask_hwnd(cur) : pt_is_self_overlay_hwnd(cur);
  int target_valid = IsWindow(target) && IsWindowVisible(target) && !IsIconic(target);
  DWORD now_pid = 0;
  if (target_valid) GetWindowThreadProcessId(target, &now_pid);
  int ct_match = 1;
  if (target_valid && has_ct) {
    FILETIME now_ct = {0, 0};
    ct_match = pt_read_process_create_time(now_pid, &now_ct) &&
               now_ct.dwLowDateTime == target_ct.dwLowDateTime &&
               now_ct.dwHighDateTime == target_ct.dwHighDateTime;
  }
  if (pt_should_restore_fg(cur_is_overlay, cur, target, target_valid, now_pid, target_pid, ct_match)) {
    SetForegroundWindow(target);
  }
}

// ---- Process metadata & icon cache (bounded to 128 entries) ----

#define PT_ICON_CACHE_CAP 128

struct PtIconEntry {
  char bundle_id[132];
  wchar_t exe_path[MAX_PATH * 2];
  char *png_b64;
  int attempted;
};

static SRWLOCK pt_icon_lock = SRWLOCK_INIT;
static PtIconEntry pt_icon_cache[PT_ICON_CACHE_CAP];
static size_t pt_icon_count = 0;

static int pt_query_process_exe(DWORD pid, wchar_t *out, DWORD cap) {
  if (!out || cap < 2 || pid == 0) return 0;
  out[0] = L'\0';
  HANDLE hp = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!hp) return 0;
  DWORD len = cap;
  int ok = QueryFullProcessImageNameW(hp, 0, out, &len) && len > 0;
  CloseHandle(hp);
  return ok;
}

static void pt_read_exe_friendly_name(const wchar_t *exe_path, const char *fallback_stem,
                                      char out[PT_APP_NAME_BYTES + 1]) {
  DWORD dummy = 0;
  DWORD sz = exe_path && *exe_path ? GetFileVersionInfoSizeW(exe_path, &dummy) : 0;
  void *buf = sz && sz <= 2 * 1024 * 1024 ? malloc(sz) : NULL;
  char *names[4] = {};
  if (buf && GetFileVersionInfoW(exe_path, 0, sz, buf)) {
    struct LangCodePage { WORD lang; WORD cp; };
    LangCodePage *lcp = NULL;
    UINT lcp_len = 0;
    LangCodePage table = {0x0409, 0x04b0};
    if (VerQueryValueW(buf, L"\\VarFileInfo\\Translation", (LPVOID *)&lcp, &lcp_len) &&
        lcp && lcp_len >= sizeof(*lcp)) table = lcp[0];
    const wchar_t *keys[] = {L"FileDescription", L"ProductName"};
    for (int i = 0; i < 4; ++i) {
      if (i == 2) {
        if (table.lang == 0x0409 && table.cp == 0x04b0) break;
        table = {0x0409, 0x04b0};
      }
      wchar_t sub[96];
      swprintf(sub, 96, L"\\StringFileInfo\\%04x%04x\\%ls", table.lang, table.cp, keys[i % 2]);
      wchar_t *val = NULL;
      UINT vlen = 0;
      if (VerQueryValueW(buf, sub, (LPVOID *)&val, &vlen) && val && vlen > 1 && vlen <= sz / sizeof(*val)) {
        names[i] = pt_wide_to_utf8_cap(val, (int)vlen - 1, SIZE_MAX);
        if (pt_app_name_start(names[i])) break;
      }
    }
  }
  free(buf);
  pt_pick_app_name(out, names[0], names[1], names[2], names[3], fallback_stem);
  for (char *name : names) free(name);
}

// Copies exact logical stream bytes using IStream::Stat rather than GlobalSize allocation capacity.
static int pt_stream_copy_bytes(IStream *stream, size_t max_bytes, uint8_t **out_bytes, size_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!stream) return 0;
  STATSTG stg;
  memset(&stg, 0, sizeof(stg));
  if (FAILED(stream->Stat(&stg, STATFLAG_NONAME))) return 0;
  ULONGLONG logical_u64 = stg.cbSize.QuadPart;
  if (logical_u64 == 0 || logical_u64 > (ULONGLONG)SIZE_MAX) return 0;
  size_t logical_len = (size_t)logical_u64;
  if (max_bytes > 0 && logical_len > max_bytes) return 0;
  HGLOBAL hg = NULL;
  if (FAILED(GetHGlobalFromStream(stream, &hg)) || !hg) return 0;
  SIZE_T alloc_sz = GlobalSize(hg);
  if (alloc_sz < logical_len) return 0;
  const uint8_t *raw = (const uint8_t *)GlobalLock(hg);
  if (!raw) return 0;
  uint8_t *copy = (uint8_t *)malloc(logical_len);
  if (copy) memcpy(copy, raw, logical_len);
  GlobalUnlock(hg);
  if (!copy) return 0;
  if (out_bytes) *out_bytes = copy;
  else free(copy);
  if (out_len) *out_len = logical_len;
  return 1;
}

static char *pt_encode_bgra32_to_png_b64(const uint8_t *bgra, UINT w, UINT h) {
  HRESULT hr_init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  int did_init = SUCCEEDED(hr_init);
  char *result = NULL;
  {
    PtComPtr<IWICImagingFactory> factory;
    if (SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
                                   IID_PPV_ARGS(factory.put()))) && factory) {
      PtComPtr<IStream> stream;
      if (SUCCEEDED(CreateStreamOnHGlobal(NULL, TRUE, stream.put())) && stream) {
        PtComPtr<IWICBitmapEncoder> enc;
        if (SUCCEEDED(factory->CreateEncoder(GUID_ContainerFormatPng, NULL, enc.put())) && enc &&
            SUCCEEDED(enc->Initialize(stream.p, WICBitmapEncoderNoCache))) {
          PtComPtr<IWICBitmapFrameEncode> frame;
          if (SUCCEEDED(enc->CreateNewFrame(frame.put(), NULL)) && frame &&
              SUCCEEDED(frame->Initialize(NULL)) &&
              SUCCEEDED(frame->SetSize(w, h))) {
            WICPixelFormatGUID fmt = GUID_WICPixelFormat32bppBGRA;
            if (SUCCEEDED(frame->SetPixelFormat(&fmt)) &&
                IsEqualGUID(fmt, GUID_WICPixelFormat32bppBGRA) &&
                SUCCEEDED(frame->WritePixels(h, w * 4, w * h * 4, (BYTE *)bgra)) &&
                SUCCEEDED(frame->Commit()) &&
                SUCCEEDED(enc->Commit())) {
              uint8_t *bytes = NULL;
              size_t len = 0;
              if (pt_stream_copy_bytes(stream.p, 6144, &bytes, &len) && bytes && len > 0) {
                result = pt_base64_encode(bytes, len, NULL);
              }
              free(bytes);
            }
          }
        }
      }
    }
  }
  if (did_init) CoUninitialize();
  return result;
}

static char *pt_extract_exe_icon_png_b64(const wchar_t *exe_path) {
  if (!exe_path || !*exe_path) return NULL;
  HRESULT hr_init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  int did_init = SUCCEEDED(hr_init);
  SHFILEINFOW sfi;
  memset(&sfi, 0, sizeof(sfi));
  if (!SHGetFileInfoW(exe_path, 0, &sfi, sizeof(sfi), SHGFI_ICON | SHGFI_LARGEICON) || !sfi.hIcon) {
    if (did_init) CoUninitialize();
    return NULL;
  }
  const int kSize = 32;
  BITMAPINFO bi;
  memset(&bi, 0, sizeof(bi));
  bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bi.bmiHeader.biWidth = kSize;
  bi.bmiHeader.biHeight = -kSize; // top-down
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  bi.bmiHeader.biCompression = BI_RGB;

  uint8_t *pixels = NULL;
  HDC screen_dc = GetDC(NULL);
  HDC mem_dc = screen_dc ? CreateCompatibleDC(screen_dc) : NULL;
  HBITMAP dib = mem_dc ? CreateDIBSection(mem_dc, &bi, DIB_RGB_COLORS, (void **)&pixels, NULL, 0) : NULL;
  char *b64 = NULL;
  if (mem_dc && dib && pixels) {
    memset(pixels, 0, (size_t)kSize * kSize * 4);
    HGDIOBJ old = SelectObject(mem_dc, dib);
    DrawIconEx(mem_dc, 0, 0, sfi.hIcon, kSize, kSize, 0, NULL, DI_NORMAL);
    SelectObject(mem_dc, old);
    // Some legacy Win32 icons leave alpha=0 on opaque RGB pixels; promote non-zero RGB pixels if entire alpha channel is 0.
    int any_alpha = 0;
    for (int i = 0; i < kSize * kSize; ++i) {
      if (pixels[i * 4 + 3] != 0) {
        any_alpha = 1;
        break;
      }
    }
    if (!any_alpha) {
      for (int i = 0; i < kSize * kSize; ++i) {
        if (pixels[i * 4] || pixels[i * 4 + 1] || pixels[i * 4 + 2]) pixels[i * 4 + 3] = 255;
      }
    }
    b64 = pt_encode_bgra32_to_png_b64(pixels, (UINT)kSize, (UINT)kSize);
  }
  if (dib) DeleteObject(dib);
  if (mem_dc) DeleteDC(mem_dc);
  if (screen_dc) ReleaseDC(NULL, screen_dc);
  DestroyIcon(sfi.hIcon);
  if (did_init) CoUninitialize();
  return b64;
}

static void pt_cache_remember_exe(const char *bundle_id, const wchar_t *exe_path) {
  if (!bundle_id || !*bundle_id || !exe_path || !*exe_path) return;
  AcquireSRWLockExclusive(&pt_icon_lock);
  for (size_t i = 0; i < pt_icon_count; ++i) {
    if (strcmp(pt_icon_cache[i].bundle_id, bundle_id) == 0) {
      if (pt_icon_cache[i].exe_path[0] == L'\0') {
        wcsncpy_s(pt_icon_cache[i].exe_path, MAX_PATH * 2, exe_path, _TRUNCATE);
      }
      ReleaseSRWLockExclusive(&pt_icon_lock);
      return;
    }
  }
  if (pt_icon_count < PT_ICON_CACHE_CAP) {
    PtIconEntry *e = &pt_icon_cache[pt_icon_count++];
    memset(e, 0, sizeof(*e));
    snprintf(e->bundle_id, sizeof(e->bundle_id), "%s", bundle_id);
    wcsncpy_s(e->exe_path, MAX_PATH * 2, exe_path, _TRUNCATE);
  }
  ReleaseSRWLockExclusive(&pt_icon_lock);
}

static int pt_find_exe_by_basename(const wchar_t *exe_name, wchar_t *out, DWORD cap) {
  if (!exe_name || !*exe_name || !out || cap < 2) return 0;
  // 1. Running process snapshot (zero registry probing when app is already open).
  HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snap != INVALID_HANDLE_VALUE) {
    PROCESSENTRY32W pe;
    pe.dwSize = sizeof(pe);
    if (Process32FirstW(snap, &pe)) {
      do {
        if (_wcsicmp(pe.szExeFile, exe_name) == 0) {
          if (pt_query_process_exe(pe.th32ProcessID, out, cap)) {
            CloseHandle(snap);
            return 1;
          }
        }
      } while (Process32NextW(snap, &pe));
    }
    CloseHandle(snap);
  }
  // 2. Registered App Paths in HKCU / HKLM.
  wchar_t sub[256];
  if (swprintf(sub, 256, L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\%ls", exe_name) > 0) {
    HKEY roots[2] = {HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
    for (int r = 0; r < 2; ++r) {
      HKEY hk = NULL;
      if (RegOpenKeyExW(roots[r], sub, 0, KEY_READ, &hk) == ERROR_SUCCESS) {
        DWORD type = 0;
        DWORD cb = cap * sizeof(wchar_t);
        LONG qr = RegQueryValueExW(hk, NULL, NULL, &type, (LPBYTE)out, &cb);
        RegCloseKey(hk);
        if (qr == ERROR_SUCCESS && (type == REG_SZ || type == REG_EXPAND_SZ) && out[0]) {
          out[cap - 1] = L'\0';
          if (type == REG_EXPAND_SZ) {
            wchar_t expanded[MAX_PATH * 2];
            if (ExpandEnvironmentStringsW(out, expanded, MAX_PATH * 2) > 0) {
              wcsncpy_s(out, cap, expanded, _TRUNCATE);
            }
          }
          // Strip surrounding quotes if present.
          if (out[0] == L'"') {
            size_t l = wcslen(out);
            if (l >= 2 && out[l - 1] == L'"') {
              memmove(out, out + 1, (l - 2) * sizeof(wchar_t));
              out[l - 2] = L'\0';
            }
          }
          if (GetFileAttributesW(out) != INVALID_FILE_ATTRIBUTES) return 1;
        }
      }
    }
  }
  return 0;
}

static int pt_resolve_bundle_exe(const char *bundle_id, wchar_t *out, DWORD cap) {
  static const struct { const char *bid; const wchar_t *exe; } kKnown[] = {
      {"us.zoom.xos", L"Zoom.exe"},
      {"com.microsoft.teams2", L"ms-teams.exe"},
      {"com.microsoft.teams", L"Teams.exe"},
      {"com.tinyspeck.slackmacgap", L"slack.exe"},
      {"com.hnc.Discord", L"Discord.exe"},
      {"Cisco-Systems.Spark", L"CiscoCollabHost.exe"},
      {"com.tencent.meeting", L"WeMeetApp.exe"},
      {"com.electron.lark", L"Feishu.exe"},
      {"com.bytedance.macos.feishu", L"Feishu.exe"},
      {"com.larksuite.larkApp", L"Lark.exe"},
      {"com.tencent.WeWorkMac", L"WXWork.exe"},
      {"com.google.Chrome", L"chrome.exe"},
      {"com.microsoft.edgemac", L"msedge.exe"},
      {"org.mozilla.firefox", L"firefox.exe"},
      {"com.figma.Desktop", L"Figma.exe"},
      {"com.microsoft.VSCode", L"Code.exe"},
      {"ru.keepcoder.Telegram", L"Telegram.exe"},
      {"com.tencent.xinWeChat", L"WeChat.exe"},
      {"com.tencent.xinWeChat", L"Weixin.exe"},
      {"notion.id", L"Notion.exe"},
      {"com.linear", L"Linear.exe"},
      {"org.whispersystems.signal-desktop", L"Signal.exe"},
      {"com.microsoft.Outlook", L"olk.exe"},
      {"com.microsoft.Outlook", L"OUTLOOK.EXE"},
  };
  if (strncmp(bundle_id, "win.", 4) == 0 && bundle_id[4] != '\0') {
    const char *stem = bundle_id + 4;
    if (strcmp(stem, "unknown") == 0) return 0;
    wchar_t wexe[140];
    int n = MultiByteToWideChar(CP_UTF8, 0, stem, -1, wexe, 132);
    if (n > 1) {
      wcsncat_s(wexe, 140, L".exe", _TRUNCATE);
      if (pt_find_exe_by_basename(wexe, out, cap)) return 1;
    }
    return 0;
  }
  for (size_t i = 0; i < sizeof(kKnown) / sizeof(kKnown[0]); ++i) {
    if (_stricmp(bundle_id, kKnown[i].bid) == 0) {
      if (pt_find_exe_by_basename(kKnown[i].exe, out, cap)) return 1;
    }
  }
  return 0;
}

static char *pt_get_or_load_icon_b64(const char *bundle_id, const wchar_t *known_exe_path) {
  if (!pt_valid_bundle_id(bundle_id) || strcmp(bundle_id, "win.unknown") == 0) return NULL;
  wchar_t path_buf[MAX_PATH * 2];
  path_buf[0] = L'\0';
  AcquireSRWLockShared(&pt_icon_lock);
  for (size_t i = 0; i < pt_icon_count; ++i) {
    if (strcmp(pt_icon_cache[i].bundle_id, bundle_id) == 0) {
      if (pt_icon_cache[i].attempted) {
        char *copy = pt_icon_cache[i].png_b64 ? _strdup(pt_icon_cache[i].png_b64) : NULL;
        ReleaseSRWLockShared(&pt_icon_lock);
        return copy;
      }
      if (pt_icon_cache[i].exe_path[0]) {
        wcsncpy_s(path_buf, MAX_PATH * 2, pt_icon_cache[i].exe_path, _TRUNCATE);
      }
      break;
    }
  }
  ReleaseSRWLockShared(&pt_icon_lock);

  if (known_exe_path && *known_exe_path) {
    wcsncpy_s(path_buf, MAX_PATH * 2, known_exe_path, _TRUNCATE);
  }
  if (!path_buf[0]) {
    pt_resolve_bundle_exe(bundle_id, path_buf, MAX_PATH * 2);
  }
  char *b64 = path_buf[0] ? pt_extract_exe_icon_png_b64(path_buf) : NULL;

  AcquireSRWLockExclusive(&pt_icon_lock);
  PtIconEntry *slot = NULL;
  for (size_t i = 0; i < pt_icon_count; ++i) {
    if (strcmp(pt_icon_cache[i].bundle_id, bundle_id) == 0) {
      slot = &pt_icon_cache[i];
      break;
    }
  }
  if (!slot && pt_icon_count < PT_ICON_CACHE_CAP) {
    slot = &pt_icon_cache[pt_icon_count++];
    memset(slot, 0, sizeof(*slot));
    snprintf(slot->bundle_id, sizeof(slot->bundle_id), "%s", bundle_id);
  }
  if (slot) {
    if (path_buf[0] && !slot->exe_path[0]) {
      wcsncpy_s(slot->exe_path, MAX_PATH * 2, path_buf, _TRUNCATE);
    }
    if (!slot->attempted) {
      slot->attempted = 1;
      slot->png_b64 = b64 ? _strdup(b64) : NULL;
    }
  }
  ReleaseSRWLockExclusive(&pt_icon_lock);
  return b64;
}

// ---- Window enumeration, DWM frame bounds, UWP ApplicationFrameHost resolution ----

struct PtTopWin {
  HWND hwnd;
  HWND content_hwnd;
  DWORD host_pid;
  DWORD real_pid;
  FILETIME host_create_time;
  FILETIME real_create_time;
  int has_host_create_time;
  int has_real_create_time;
  uint32_t wid;
  RECT phys_rect;
  wchar_t host_exe_path[MAX_PATH * 2];
  wchar_t exe_path[MAX_PATH * 2];
  char bundle_id[132];
  char app_name[132];
  char title[260];
  int is_password_manager;
};

static int pt_get_window_phys_rect(HWND h, RECT *out) {
  if (!h || !out) return 0;
  RECT r = {0, 0, 0, 0};
  if (FAILED(DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS, &r, sizeof(r))) ||
      r.right - r.left <= 1 || r.bottom - r.top <= 1) {
    if (!GetWindowRect(h, &r)) return 0;
  }
  if (r.right - r.left <= 1 || r.bottom - r.top <= 1) return 0;
  *out = r;
  return 1;
}

struct PtChildFind {
  POINT pt;
  HWND best;
  double best_area;
};

static BOOL CALLBACK pt_enum_child_at(HWND ch, LPARAM lp) {
  PtChildFind *f = (PtChildFind *)lp;
  if (!IsWindowVisible(ch)) return TRUE;
  wchar_t cls[64];
  int clen = GetClassNameW(ch, cls, 64);
  if (clen > 0 && pt_is_chromium_d3d_child_class(cls)) return TRUE;
  RECT r = {0, 0, 0, 0};
  if (!GetWindowRect(ch, &r)) return TRUE;
  if (f->pt.x < r.left || f->pt.x >= r.right || f->pt.y < r.top || f->pt.y >= r.bottom) return TRUE;
  double area = (double)(r.right - r.left) * (double)(r.bottom - r.top);
  if (area > 1.0 && (!f->best || area <= f->best_area)) {
    f->best = ch;
    f->best_area = area;
  }
  return TRUE;
}

static HWND pt_deepest_child_hwnd(HWND top, POINT pt) {
  PtChildFind f = {pt, NULL, 0.0};
  EnumChildWindows(top, pt_enum_child_at, (LPARAM)&f);
  return f.best ? f.best : top;
}

struct PtUwpFind {
  DWORD host_pid;
  POINT pt;
  HWND found_hwnd;
  DWORD found_pid;
  double best_area;
};

static BOOL CALLBACK pt_enum_uwp_child(HWND child, LPARAM lp) {
  PtUwpFind *f = (PtUwpFind *)lp;
  if (!IsWindowVisible(child)) return TRUE;
  wchar_t cls[64];
  int clen = GetClassNameW(child, cls, 64);
  if (clen > 0 && pt_is_chromium_d3d_child_class(cls)) return TRUE;
  RECT r = {0, 0, 0, 0};
  if (!GetWindowRect(child, &r)) return TRUE;
  if (f->pt.x < r.left || f->pt.x >= r.right || f->pt.y < r.top || f->pt.y >= r.bottom) return TRUE;
  DWORD cpid = 0;
  GetWindowThreadProcessId(child, &cpid);
  if (cpid != 0 && cpid != f->host_pid) {
    double area = (double)(r.right - r.left) * (double)(r.bottom - r.top);
    if (area > 1.0 && (f->found_pid == 0 || area <= f->best_area)) {
      f->found_hwnd = child;
      f->found_pid = cpid;
      f->best_area = area;
    }
  }
  return TRUE;
}

static int pt_is_desktop_background_window(HWND h, const wchar_t *cls) {
  if (wcscmp(cls, L"Progman") == 0) return 1;
  if (wcscmp(cls, L"WorkerW") == 0) {
    if (FindWindowExW(h, NULL, L"SHELLDLL_DefView", NULL) != NULL) return 1;
    if (GetWindowTextLengthW(h) == 0 && GetWindow(h, GW_OWNER) == NULL) return 1;
  }
  return 0;
}

static BOOL CALLBACK pt_load_self_exe_utf8(PINIT_ONCE, PVOID param, PVOID *) {
  wchar_t path[MAX_PATH * 2];
  DWORD n = GetModuleFileNameW(NULL, path, MAX_PATH * 2);
  if (n > 0 && n < MAX_PATH * 2 &&
      WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, path, (int)n, NULL, 0, NULL, NULL) > 0) {
    *static_cast<char **>(param) = pt_wide_to_utf8_cap(path, (int)n, SIZE_MAX);
  }
  return TRUE;
}

// UpdateLayeredWindow cursors may have no readable global alpha. Verify the actual
// owner on each inspection. A missing or unreadable path keeps the layer occluding.
static int pt_is_cua_cursor_window(const wchar_t *cls, DWORD pid, const PtWinVisInfo *vis) {
  char name[sizeof(PT_CUA_CURSOR_CLASS)];
  if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, cls, -1, name, (int)sizeof(name), NULL, NULL) ||
      strcmp(name, PT_CUA_CURSOR_CLASS) != 0) return 0;

  static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
  static char *self_exe = NULL;
  if (!InitOnceExecuteOnce(&once, pt_load_self_exe_utf8, &self_exe, NULL) || !self_exe || !*self_exe) return 0;
  wchar_t path[MAX_PATH * 2];
  if (!pt_query_process_exe(pid, path, MAX_PATH * 2)) return 0;
  int lossless = 0;
  char *owner_exe = pt_wide_to_utf8_checked(path, -1, SIZE_MAX, &lossless);
  int trusted = lossless && pt_is_trusted_cua_cursor_overlay_utf8(name, vis->style, vis->ex_style,
                                                                 self_exe, owner_exe);
  free(owner_exe);
  return trusted;
}

static int pt_inspect_window_vis(HWND h, PtWinVisInfo *out, DWORD *out_pid) {
  memset(out, 0, sizeof(*out));
  if (out_pid) *out_pid = 0;
  if (!h) return 0;
  out->is_visible = IsWindowVisible(h) ? 1 : 0;
  out->is_iconic = IsIconic(h) ? 1 : 0;
  DWORD cloaked = 0;
  if (SUCCEEDED(DwmGetWindowAttribute(h, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) && cloaked != 0) {
    out->is_cloaked = 1;
  }
  out->style = (DWORD)GetWindowLongW(h, GWL_STYLE);
  out->ex_style = (DWORD)GetWindowLongW(h, GWL_EXSTYLE);
  if ((out->ex_style & WS_EX_LAYERED) != 0) {
    BYTE alpha = 255;
    DWORD flags = 0;
    if (GetLayeredWindowAttributes(h, NULL, &alpha, &flags)) {
      out->lwa_ok = 1;
      out->lwa_flags = flags;
      out->lwa_alpha = alpha;
    }
  }
  DWORD pid = 0;
  GetWindowThreadProcessId(h, &pid);
  if (out_pid) *out_pid = pid;
  out->is_self_pid = (pid != 0 && pid == GetCurrentProcessId()) ? 1 : 0;
  out->is_bound_point_ask = out->is_self_pid && pt_is_bound_point_ask_hwnd(h);
  // Reuse the desktop background check's class lookup for cursor candidates.
  wchar_t cls[64];
  if (GetClassNameW(h, cls, 64) > 0) {
    out->is_desktop_bg = pt_is_desktop_background_window(h, cls);
    if (!out->is_self_pid && pid != 0 && out->is_visible && !out->is_iconic && !out->is_cloaked &&
        pt_is_cua_cursor_style(out->style, out->ex_style)) {
      out->is_trusted_cua_overlay = pt_is_cua_cursor_window(cls, pid, out);
    }
  }
  out->has_rect = pt_get_window_phys_rect(h, &out->phys_rect);
  return pid != 0;
}

static int pt_is_window_visible_candidate(HWND h, RECT *out_rect, DWORD *out_pid) {
  PtWinVisInfo vis;
  DWORD pid = 0;
  if (!pt_inspect_window_vis(h, &vis, &pid)) return 0;
  if (!pt_window_visible_for_role(&vis, 0)) return 0;
  if (out_rect) *out_rect = vis.phys_rect;
  if (out_pid) *out_pid = pid;
  return 1;
}

static void pt_resolve_window_identity(HWND h, RECT r, DWORD pid, POINT probe_pt, PtTopWin *w) {
  memset(w, 0, sizeof(*w));
  w->hwnd = h;
  w->content_hwnd = pt_deepest_child_hwnd(h, probe_pt);
  w->host_pid = pid;
  w->real_pid = pid;
  w->wid = (uint32_t)(uintptr_t)h;
  w->phys_rect = r;

  DWORD content_pid = 0;
  GetWindowThreadProcessId(w->content_hwnd, &content_pid);

  wchar_t host_exe[MAX_PATH * 2];
  host_exe[0] = L'\0';
  int host_ok = pt_query_process_exe(pid, host_exe, MAX_PATH * 2);
  w->has_host_create_time = pt_read_process_create_time(pid, &w->host_create_time);
  int identity_ok = 0;
  int host_is_pw = 0;
  if (host_ok) {
    wcsncpy_s(w->host_exe_path, MAX_PATH * 2, host_exe, _TRUNCATE);
    const wchar_t *host_base = pt_wide_basename(host_exe);
    char *host_base_u = pt_wide_to_utf8_cap(host_base, -1, 256);
    char host_bid[132];
    pt_make_win_bundle_id(host_base_u, host_bid, sizeof(host_bid));
    host_is_pw = pt_is_password_manager_id(host_bid) || pt_is_password_manager_id(host_base_u);
    free(host_base_u);

    if (_wcsicmp(host_base, L"ApplicationFrameHost.exe") == 0) {
      if (content_pid != 0 && content_pid != pid) {
        w->real_pid = content_pid;
        identity_ok = pt_query_process_exe(w->real_pid, w->exe_path, MAX_PATH * 2);
      } else {
        PtUwpFind uf = {pid, probe_pt, NULL, 0, 0.0};
        EnumChildWindows(h, pt_enum_uwp_child, (LPARAM)&uf);
        if (uf.found_pid != 0 && uf.found_hwnd) {
          w->content_hwnd = uf.found_hwnd;
          w->real_pid = uf.found_pid;
          identity_ok = pt_query_process_exe(w->real_pid, w->exe_path, MAX_PATH * 2);
        }
      }
    } else if (content_pid != 0 && content_pid != pid) {
      // Cross-process embedded child HWND: independently verify the actual content process.
      w->real_pid = content_pid;
      identity_ok = pt_query_process_exe(w->real_pid, w->exe_path, MAX_PATH * 2);
    } else if (content_pid == pid) {
      wcsncpy_s(w->exe_path, MAX_PATH * 2, host_exe, _TRUNCATE);
      identity_ok = 1;
    }
  }
  if (w->real_pid == w->host_pid) {
    w->real_create_time = w->host_create_time;
    w->has_real_create_time = w->has_host_create_time;
  } else if (w->real_pid != 0) {
    w->has_real_create_time = pt_read_process_create_time(w->real_pid, &w->real_create_time);
  }
  const wchar_t *exe_base_w = identity_ok ? pt_wide_basename(w->exe_path) : L"";
  char *exe_base_utf8 = pt_wide_to_utf8_cap(exe_base_w, -1, 256);
  pt_make_win_bundle_id(exe_base_utf8, w->bundle_id, sizeof(w->bundle_id));
  const char *stem = (strncmp(w->bundle_id, "win.", 4) == 0) ? (w->bundle_id + 4) : w->bundle_id;
  pt_read_exe_friendly_name(identity_ok ? w->exe_path : NULL, identity_ok ? stem : NULL, w->app_name);

  wchar_t wtitle[256];
  int tlen = GetWindowTextW(h, wtitle, 255);
  wtitle[tlen > 0 ? tlen : 0] = L'\0';
  char *tutf8 = pt_wide_to_utf8_cap(wtitle, tlen, 256);
  snprintf(w->title, sizeof(w->title), "%s", tutf8 ? tutf8 : "");
  free(tutf8);

  wchar_t wcls[128];
  int clen = GetClassNameW(h, wcls, 128);
  wcls[clen > 0 ? clen : 0] = L'\0';
  wchar_t ccls[128];
  int cclen = (w->content_hwnd && w->content_hwnd != h) ? GetClassNameW(w->content_hwnd, ccls, 128) : 0;
  ccls[cclen > 0 ? cclen : 0] = L'\0';
  int unverified_identity = (!identity_ok || !w->has_host_create_time || !w->has_real_create_time ||
                             strcmp(w->bundle_id, "win.unknown") == 0);
  w->is_password_manager = unverified_identity || host_is_pw ||
                           pt_is_password_manager_id(w->bundle_id) ||
                           pt_is_password_manager_id(exe_base_utf8) ||
                           pt_is_password_manager_id(w->app_name) ||
                           pt_is_password_window_class(wcls) ||
                           pt_is_password_window_class(ccls);
  free(exe_base_utf8);
  if (identity_ok && w->exe_path[0]) pt_cache_remember_exe(w->bundle_id, w->exe_path);
}

struct PtTopWinEnum {
  POINT pt;
  int found;
  PtTopWin win;
};

static BOOL CALLBACK pt_enum_top_win_at(HWND h, LPARAM lp) {
  PtTopWinEnum *st = (PtTopWinEnum *)lp;
  RECT r = {0, 0, 0, 0};
  DWORD pid = 0;
  if (!pt_is_window_visible_candidate(h, &r, &pid)) return TRUE;
  if (st->pt.x < r.left || st->pt.x >= r.right || st->pt.y < r.top || st->pt.y >= r.bottom) {
    return TRUE;
  }
  pt_resolve_window_identity(h, r, pid, st->pt, &st->win);
  st->found = 1;
  return FALSE;
}

static int pt_find_top_window_at(POINT phys_pt, PtTopWin *out) {
  PtTopWinEnum st;
  memset(&st, 0, sizeof(st));
  st.pt = phys_pt;
  EnumWindows(pt_enum_top_win_at, (LPARAM)&st);
  if (!st.found) return 0;
  *out = st.win;
  return 1;
}

struct PtOcclusionEnum {
  HWND target_hwnd;
  RECT clip_phys;
  int found_target;
  int occluded;
  int occ_protected;
};

static BOOL CALLBACK pt_enum_occlusion(HWND h, LPARAM lp) {
  PtOcclusionEnum *st = (PtOcclusionEnum *)lp;
  PtWinVisInfo vis;
  DWORD pid = 0;
  int has_pid = pt_inspect_window_vis(h, &vis, &pid);
  int step = pt_occlusion_step(&vis, has_pid, st->clip_phys, h == st->target_hwnd,
                               &st->found_target, &st->occluded, &st->occ_protected);
  if (step == 1) return FALSE;
  if (step == 2) {
    RECT inter = {0, 0, 0, 0};
    if (pt_phys_rects_intersect(vis.phys_rect, st->clip_phys, &inter)) {
      POINT ic = {(inter.left + inter.right) / 2, (inter.top + inter.bottom) / 2};
      PtTopWin occ;
      pt_resolve_window_identity(h, vis.phys_rect, pid, ic, &occ);
      if (occ.is_password_manager) {
        st->occ_protected = 1;
        return FALSE;
      }
    }
  }
  return TRUE;
}

// Returns 1 if `clip_phys` on `target_hwnd` is visually occluded by any higher Z-order visible
// window (including click-through opaque WS_EX_LAYERED|WS_EX_TRANSPARENT overlays) or if
// `target_hwnd` is no longer visible.
static int pt_check_region_occlusion(HWND target_hwnd, RECT clip_phys, int *out_occ_protected) {
  if (out_occ_protected) *out_occ_protected = 0;
  if (!target_hwnd) return 1;
  PtOcclusionEnum st;
  memset(&st, 0, sizeof(st));
  st.target_hwnd = target_hwnd;
  st.clip_phys = clip_phys;
  EnumWindows(pt_enum_occlusion, (LPARAM)&st);
  if (st.occluded) {
    if (out_occ_protected) *out_occ_protected = st.occ_protected;
    return 1;
  }
  return st.found_target ? 0 : 1;
}

#define PT_MAX_REQUIRED_CHILD_HWNDS 32

struct PtChildSafeEnum {
  HWND top_hwnd;
  DWORD real_pid;
  DWORD host_pid;
  const wchar_t *real_exe;
  const wchar_t *host_exe;
  RECT clip_phys;
  HWND extra_hwnds[PT_MAX_REQUIRED_CHILD_HWNDS];
  size_t extra_count;
  int unsafe;
  int prot;
  const char *reason;
};

static BOOL CALLBACK pt_enum_child_safety(HWND ch, LPARAM lp) {
  PtChildSafeEnum *st = (PtChildSafeEnum *)lp;
  if (!IsWindowVisible(ch)) return TRUE;
  RECT r = {0, 0, 0, 0};
  if (!GetWindowRect(ch, &r)) {
    st->unsafe = 1;
    st->prot = 1;
    st->reason = "ax_protected";
    return FALSE;
  }
  if (!pt_phys_rects_intersect(r, st->clip_phys, NULL)) return TRUE;
  wchar_t ccls[128];
  int clen = GetClassNameW(ch, ccls, 128);
  if (clen <= 0) {
    st->unsafe = 1;
    st->prot = 1;
    st->reason = "ax_protected";
    return FALSE;
  }
  ccls[clen < 128 ? clen : 127] = L'\0';
  if (pt_is_password_window_class(ccls)) {
    st->unsafe = 1;
    st->prot = 1;
    st->reason = "password_manager";
    return FALSE;
  }
  DWORD cpid = 0;
  GetWindowThreadProcessId(ch, &cpid);
  if (cpid == 0) {
    st->unsafe = 1;
    st->prot = 1;
    st->reason = "ax_protected";
    return FALSE;
  }
  if (cpid == st->real_pid || cpid == st->host_pid) {
    if (ch != st->top_hwnd && !pt_is_chromium_d3d_child_class(ccls)) {
      int dup = 0;
      for (size_t i = 0; i < st->extra_count; ++i) {
        if (st->extra_hwnds[i] == ch) {
          dup = 1;
          break;
        }
      }
      if (!dup) {
        if (st->extra_count >= PT_MAX_REQUIRED_CHILD_HWNDS) {
          st->unsafe = 1;
          st->prot = 0;
          st->reason = "subtree_budget";
          return FALSE;
        }
        st->extra_hwnds[st->extra_count++] = ch;
      }
    }
    return TRUE;
  }
  wchar_t cexe[MAX_PATH * 2];
  cexe[0] = L'\0';
  int ok = pt_query_process_exe(cpid, cexe, MAX_PATH * 2);
  if (!ok) {
    st->unsafe = 1;
    st->prot = 1;
    st->reason = "password_manager";
    return FALSE;
  }
  const wchar_t *base_w = pt_wide_basename(cexe);
  char *base_u = pt_wide_to_utf8_cap(base_w, -1, 256);
  char cbid[132];
  pt_make_win_bundle_id(base_u, cbid, sizeof(cbid));
  int is_pw = strcmp(cbid, "win.unknown") == 0 ||
              pt_is_password_manager_id(cbid) ||
              pt_is_password_manager_id(base_u);
  free(base_u);
  if (is_pw) {
    st->unsafe = 1;
    st->prot = 1;
    st->reason = "password_manager";
    return FALSE;
  }
  // Allow Chromium's own GPU swapchain child surface only when its executable matches the bound app.
  if (pt_is_chromium_d3d_child_class(ccls) &&
      ((st->real_exe && st->real_exe[0] && _wcsicmp(cexe, st->real_exe) == 0) ||
       (st->host_exe && st->host_exe[0] && _wcsicmp(cexe, st->host_exe) == 0))) {
    return TRUE;
  }
  st->unsafe = 1;
  st->prot = 1;
  st->reason = "ax_protected";
  return FALSE;
}

static int pt_check_embedded_children_safe(HWND top_hwnd, HWND content_hwnd, DWORD real_pid, DWORD host_pid,
                                           const wchar_t *real_exe, const wchar_t *host_exe,
                                           RECT clip_phys, HWND *out_required_hwnds,
                                           size_t required_cap, size_t *out_required_count,
                                           int *out_prot, const char **out_reason) {
  if (out_required_count) *out_required_count = 0;
  PtChildSafeEnum st;
  memset(&st, 0, sizeof(st));
  st.top_hwnd = top_hwnd;
  st.real_pid = real_pid;
  st.host_pid = host_pid;
  st.real_exe = real_exe;
  st.host_exe = host_exe;
  st.clip_phys = clip_phys;
  if (content_hwnd && content_hwnd != top_hwnd) {
    st.extra_hwnds[st.extra_count++] = content_hwnd;
  }
  EnumChildWindows(top_hwnd, pt_enum_child_safety, (LPARAM)&st);
  if (st.unsafe) {
    if (out_prot) *out_prot = st.prot;
    if (out_reason) *out_reason = st.reason;
    return 0;
  }
  if (out_required_hwnds && out_required_count) {
    size_t n = st.extra_count < required_cap ? st.extra_count : required_cap;
    if (n > 0) memcpy(out_required_hwnds, st.extra_hwnds, n * sizeof(HWND));
    *out_required_count = n;
  }
  return 1;
}

// ---- Session preview cache & Chromium/Electron UIA wake tracker ----

static SRWLOCK pt_preview_lock = SRWLOCK_INIT;
static HWND pt_poked_hwnds[64];
static size_t pt_poked_count = 0;

static void pt_reset_preview_state(void) {
  AcquireSRWLockExclusive(&pt_preview_lock);
  pt_poked_count = 0;
  ReleaseSRWLockExclusive(&pt_preview_lock);
}

static void pt_maybe_wake_uia(HWND h, DWORD real_pid, int is_password_manager) {
  if (!h || is_password_manager || real_pid == GetCurrentProcessId()) return;
  AcquireSRWLockExclusive(&pt_preview_lock);
  for (size_t i = 0; i < pt_poked_count; ++i) {
    if (pt_poked_hwnds[i] == h) {
      ReleaseSRWLockExclusive(&pt_preview_lock);
      return;
    }
  }
  if (pt_poked_count < 64) pt_poked_hwnds[pt_poked_count++] = h;
  ReleaseSRWLockExclusive(&pt_preview_lock);
  DWORD_PTR res = 0;
  SendMessageTimeoutW(h, WM_GETOBJECT, 0, (LPARAM)OBJID_CLIENT, SMTO_ABORTIFHUNG | SMTO_BLOCK, 80, &res);
}

// ---- Bounded UIA tree hit-test on worker thread (never hits our own overlay) ----

struct PtUiaThread {
  int com_ready;
  int com_owned;
  IUIAutomation *uia;
  IUIAutomationCacheRequest *req;
  IUIAutomationCacheRequest *edit_req;
  IUIAutomationCondition *true_cond;
  IUIAutomationElement *fill_el;
  LONG fill_seq;
  PtUiaThread()
      : com_ready(0), com_owned(0), uia(NULL), req(NULL), edit_req(NULL), true_cond(NULL),
        fill_el(NULL), fill_seq(0) {}
  ~PtUiaThread() {
    if (fill_el) { fill_el->Release(); fill_el = NULL; }
    fill_seq = 0;
    if (true_cond) { true_cond->Release(); true_cond = NULL; }
    if (edit_req) { edit_req->Release(); edit_req = NULL; }
    if (req) { req->Release(); req = NULL; }
    if (uia) { uia->Release(); uia = NULL; }
    if (com_owned) { CoUninitialize(); com_owned = 0; }
    com_ready = 0;
  }
};

static thread_local PtUiaThread pt_tls_uia;

static int pt_ensure_uia(void) {
  if (pt_tls_uia.uia && pt_tls_uia.req && pt_tls_uia.edit_req && pt_tls_uia.true_cond) return 1;
  if (!pt_tls_uia.com_ready) {
    HRESULT hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (SUCCEEDED(hr)) {
      pt_tls_uia.com_ready = 1;
      pt_tls_uia.com_owned = 1;
    } else if (hr == RPC_E_CHANGED_MODE) {
      pt_tls_uia.com_ready = 1;
      pt_tls_uia.com_owned = 0;
    } else {
      return 0;
    }
  }
  if (!pt_tls_uia.uia) {
    HRESULT hr = CoCreateInstance(__uuidof(CUIAutomation8), NULL, CLSCTX_INPROC_SERVER,
                                  __uuidof(IUIAutomation), (void **)&pt_tls_uia.uia);
    if (FAILED(hr) || !pt_tls_uia.uia) {
      hr = CoCreateInstance(__uuidof(CUIAutomation), NULL, CLSCTX_INPROC_SERVER,
                            __uuidof(IUIAutomation), (void **)&pt_tls_uia.uia);
    }
    if (FAILED(hr) || !pt_tls_uia.uia) return 0;
    PtComPtr<IUIAutomation2> u2;
    if (SUCCEEDED(pt_tls_uia.uia->QueryInterface(__uuidof(IUIAutomation2), (void **)u2.put())) && u2) {
      u2->put_ConnectionTimeout(150);
      u2->put_TransactionTimeout(250);
    }
  }
  if (!pt_tls_uia.req) {
    if (FAILED(pt_tls_uia.uia->CreateCacheRequest(&pt_tls_uia.req)) || !pt_tls_uia.req) return 0;
    pt_tls_uia.req->AddProperty(UIA_ControlTypePropertyId);
    pt_tls_uia.req->AddProperty(UIA_BoundingRectanglePropertyId);
    pt_tls_uia.req->AddProperty(UIA_NamePropertyId);
    pt_tls_uia.req->AddProperty(UIA_IsPasswordPropertyId);
    pt_tls_uia.req->AddProperty(UIA_ClassNamePropertyId);
    pt_tls_uia.req->AddProperty(UIA_ProcessIdPropertyId);
    pt_tls_uia.req->AddProperty(UIA_NativeWindowHandlePropertyId);
    pt_tls_uia.req->put_TreeScope(TreeScope_Element);
  }
  if (!pt_tls_uia.edit_req) {
    if (FAILED(pt_tls_uia.uia->CreateCacheRequest(&pt_tls_uia.edit_req)) || !pt_tls_uia.edit_req) return 0;
    pt_tls_uia.edit_req->AddProperty(UIA_ControlTypePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_BoundingRectanglePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_NamePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_IsPasswordPropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_ClassNamePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_ProcessIdPropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_NativeWindowHandlePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_IsEnabledPropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_IsKeyboardFocusablePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_IsValuePatternAvailablePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_ValueIsReadOnlyPropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_IsTextPatternAvailablePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_IsTextEditPatternAvailablePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_IsLegacyIAccessiblePatternAvailablePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_LegacyIAccessibleStatePropertyId);
    pt_tls_uia.edit_req->AddProperty(UIA_RuntimeIdPropertyId);
    pt_tls_uia.edit_req->put_TreeScope(TreeScope_Element);
  }
  if (!pt_tls_uia.true_cond) {
    if (FAILED(pt_tls_uia.uia->CreateTrueCondition(&pt_tls_uia.true_cond)) || !pt_tls_uia.true_cond) return 0;
  }
  return 1;
}

static PtSafety pt_element_cached_safety(IUIAutomationElement *el) {
  if (!el) return PT_SAFETY_UNKNOWN;
  BOOL is_pw = FALSE;
  int pw_ok = SUCCEEDED(el->get_CachedIsPassword(&is_pw)) ? 1 : 0;
  BSTR cls = NULL;
  int cls_ok = SUCCEEDED(el->get_CachedClassName(&cls)) ? 1 : 0;
  char *cu = (cls_ok && cls) ? pt_wide_to_utf8_cap(cls, (int)SysStringLen(cls), 128) : NULL;
  if (cls) SysFreeString(cls);
  PtSafety res = pt_classify_uia_safety(pw_ok, is_pw ? 1 : 0, cls_ok, cu);
  free(cu);
  return res;
}

// Thin vtable separating UIA tree traversal/safety/focus logic from COM calls so unit tests
// exercise the exact production algorithms deterministically.
struct PtUiaNodeMeta {
  int ok;
  CONTROLTYPEID ct;
  PtRect dip_rect;
  int has_rect;
  PtSafety safety;
  int pid_ok;
  DWORD pid;
  int nwh_ok;
  HWND nwh;
  char *name; // owned; caller frees
};

struct PtUiaOps {
  void *ctx;
  void (*retain)(void *ctx, void *node);
  void (*release)(void *ctx, void *node);
  int (*element_from_hwnd)(void *ctx, HWND h, void **out_el);
  int (*read_meta)(void *ctx, void *node, double scale, PtUiaNodeMeta *out);
  int (*list_children)(void *ctx, void *node, int max_kids, void ***out_kids, int *out_count, int *out_truncated);
  int (*get_parent)(void *ctx, void *node, void **out_parent);
  HWND (*root_of_hwnd)(void *ctx, HWND h);
  HWND (*desktop_hwnd)(void *ctx);
  char *(*read_selection)(void *ctx, void *node, size_t max_bytes, int gen, ULONGLONG deadline_ms);
  ULONGLONG (*now_ms)(void *ctx);
  int (*is_current)(void *ctx, int gen);
  int (*is_screen_locked)(void *ctx);
};

enum {
  PT_HIT_TIMEOUT = -2,
  PT_HIT_FAIL = -1,
  PT_HIT_WINDOW_ONLY = 0,
  PT_HIT_LOCAL = 1,
};

struct PtUiaNode {
  void *el; // owned ref via ops->retain / ops->release
  CONTROLTYPEID ct;
  PtRect dip_rect;
  int has_rect;
  PtSafety safety;
  char *name;
};

static void pt_uia_node_free(const PtUiaOps *ops, PtUiaNode *n) {
  if (!n) return;
  if (n->el && ops && ops->release) ops->release(ops->ctx, n->el);
  free(n->name);
  memset(n, 0, sizeof(*n));
}

static int pt_is_atomic_uia_leaf(CONTROLTYPEID ct) {
  return ct == UIA_TextControlTypeId || ct == UIA_ImageControlTypeId ||
         ct == UIA_CheckBoxControlTypeId || ct == UIA_RadioButtonControlTypeId ||
         ct == UIA_SliderControlTypeId || ct == UIA_ProgressBarControlTypeId ||
         ct == UIA_ScrollBarControlTypeId || ct == UIA_SeparatorControlTypeId ||
         ct == UIA_ThumbControlTypeId;
}

#define PT_MAX_CHAIN 64
#define PT_MAX_DIRECT_CHILDREN 4096

struct PtHitResult {
  PtUiaNode chain[PT_MAX_CHAIN];
  int depth; // number of nodes in chain (leaf is chain[depth-1])
  int best_depth;
  double best_area;
  int min_accept_depth;
  int protected_hit;
  int unknown_hit;
  int truncated;
  int timed_out;
  size_t visited;
  ULONGLONG deadline_ms;
  size_t max_visited;
  int max_direct_children;
  DWORD real_pid;
  DWORD host_pid;
  int gen;
  PtPoint pt_dip;
  double scale;
};

static void pt_hit_result_free(const PtUiaOps *ops, PtHitResult *r) {
  for (int i = 0; i < r->depth; ++i) pt_uia_node_free(ops, &r->chain[i]);
  r->depth = 0;
}

static void pt_dfs_uia_ops(const PtUiaOps *ops, void *cur, PtUiaNode *path, int depth, PtHitResult *res) {
  if (res->protected_hit || res->unknown_hit || !ops->is_current(ops->ctx, res->gen)) return;
  if (ops->now_ms(ops->ctx) >= res->deadline_ms) {
    res->timed_out = 1;
    res->truncated = 1;
    return;
  }

  PtUiaNodeMeta meta;
  memset(&meta, 0, sizeof(meta));
  if (!ops->read_meta(ops->ctx, cur, res->scale, &meta) || !meta.ok) {
    free(meta.name);
    res->unknown_hit = 1;
    return;
  }

  if (meta.safety != PT_SAFETY_SAFE) {
    if (!meta.has_rect || pt_rect_contains_tol(meta.dip_rect, res->pt_dip, 1.0)) {
      if (meta.safety == PT_SAFETY_PROTECTED) res->protected_hit = 1;
      else res->unknown_hit = 1;
      pt_hit_result_free(ops, res);
      ops->retain(ops->ctx, cur);
      res->chain[0].el = cur;
      res->chain[0].ct = meta.ct;
      res->chain[0].dip_rect = meta.dip_rect;
      res->chain[0].has_rect = meta.has_rect;
      res->chain[0].safety = meta.safety;
      res->chain[0].name = NULL;
      res->depth = 1;
    }
    free(meta.name);
    return;
  }

  // Skip out-of-bounds siblings in memory without spending visited budget.
  if (meta.has_rect && !pt_rect_contains_tol(meta.dip_rect, res->pt_dip, 1.0)) {
    free(meta.name);
    return;
  }

  // Every node along the cursor path must belong to the verified real_pid or host_pid.
  if (!pt_pid_matches_bound(meta.pid_ok, meta.pid, res->real_pid, res->host_pid)) {
    free(meta.name);
    res->unknown_hit = 1;
    return;
  }

  if (++res->visited > res->max_visited) {
    free(meta.name);
    res->truncated = 1;
    return;
  }

  ops->retain(ops->ctx, cur);
  path[depth].el = cur;
  path[depth].ct = meta.ct;
  path[depth].dip_rect = meta.dip_rect;
  path[depth].has_rect = meta.has_rect;
  path[depth].safety = meta.safety;
  path[depth].name = meta.name; // ownership transferred
  int cur_depth = depth + 1;

  if (depth >= res->min_accept_depth && path[depth].has_rect && pt_rect_contains(path[depth].dip_rect, res->pt_dip)) {
    double area = path[depth].dip_rect.w * path[depth].dip_rect.h;
    if (cur_depth > res->best_depth || (cur_depth == res->best_depth && area < res->best_area)) {
      pt_hit_result_free(ops, res);
      for (int i = 0; i < cur_depth; ++i) {
        res->chain[i].el = path[i].el;
        if (res->chain[i].el) ops->retain(ops->ctx, res->chain[i].el);
        res->chain[i].ct = path[i].ct;
        res->chain[i].dip_rect = path[i].dip_rect;
        res->chain[i].has_rect = path[i].has_rect;
        res->chain[i].safety = path[i].safety;
        res->chain[i].name = path[i].name ? _strdup(path[i].name) : NULL;
      }
      res->depth = cur_depth;
      res->best_depth = cur_depth;
      res->best_area = area;
    }
  }

  if (cur_depth < PT_MAX_CHAIN && !pt_is_atomic_uia_leaf(path[depth].ct)) {
    if (ops->now_ms(ops->ctx) >= res->deadline_ms) {
      res->timed_out = 1;
      res->truncated = 1;
    } else if (res->visited >= res->max_visited) {
      res->truncated = 1;
    } else if (ops->is_current(ops->ctx, res->gen)) {
      void **kids = NULL;
      int n = 0;
      int kids_trunc = 0;
      int cap = res->max_direct_children > 0 ? res->max_direct_children : PT_MAX_DIRECT_CHILDREN;
      if (!ops->list_children(ops->ctx, cur, cap, &kids, &n, &kids_trunc)) {
        if (ops->now_ms(ops->ctx) >= res->deadline_ms) {
          res->timed_out = 1;
          res->truncated = 1;
        } else {
          res->unknown_hit = 1;
        }
      } else {
        if (kids_trunc) res->truncated = 1;
        if (!ops->is_current(ops->ctx, res->gen)) {
          res->unknown_hit = 1;
        } else if (ops->now_ms(ops->ctx) >= res->deadline_ms) {
          res->timed_out = 1;
          res->truncated = 1;
        } else {
          for (int i = 0; i < n; ++i) {
            if (res->protected_hit || res->unknown_hit || !ops->is_current(ops->ctx, res->gen)) break;
            if (ops->now_ms(ops->ctx) >= res->deadline_ms) {
              res->timed_out = 1;
              res->truncated = 1;
              break;
            }
            if (!kids[i]) {
              res->unknown_hit = 1;
              break;
            }
            pt_dfs_uia_ops(ops, kids[i], path, cur_depth, res);
          }
        }
        for (int i = 0; i < n; ++i) {
          if (kids[i]) ops->release(ops->ctx, kids[i]);
        }
        free(kids);
      }
    }
  } else if (cur_depth >= PT_MAX_CHAIN && !pt_is_atomic_uia_leaf(path[depth].ct)) {
    res->truncated = 1;
  }

  pt_uia_node_free(ops, &path[depth]);
}

// Walks `from_node` up to `expected_top` requiring EVERY node to be PT_SAFETY_SAFE and bound to
// `real_pid`/`host_pid`, and requiring the UIA ancestor walk to actually visit `expected_top`.
static PtSafety pt_uia_ancestors_safe_ops(const PtUiaOps *ops, void *from_node, HWND expected_top,
                                          DWORD real_pid, DWORD host_pid, int gen, ULONGLONG deadline_ms) {
  if (!ops || !from_node || !expected_top) return PT_SAFETY_UNKNOWN;
  HWND desktop = ops->desktop_hwnd(ops->ctx);
  void *cur = from_node;
  ops->retain(ops->ctx, cur);
  PtSafety result = PT_SAFETY_UNKNOWN;
  for (int hops = 0; hops < 64 && cur; ++hops) {
    if (!ops->is_current(ops->ctx, gen) || ops->now_ms(ops->ctx) >= deadline_ms) {
      result = PT_SAFETY_UNKNOWN;
      break;
    }
    PtUiaNodeMeta meta;
    memset(&meta, 0, sizeof(meta));
    int ok = ops->read_meta(ops->ctx, cur, 1.0, &meta);
    free(meta.name);
    if (!ok || !meta.ok) {
      result = PT_SAFETY_UNKNOWN;
      break;
    }
    if (meta.safety != PT_SAFETY_SAFE) {
      result = meta.safety;
      break;
    }
    if (meta.nwh_ok && meta.nwh != NULL) {
      HWND nh = meta.nwh;
      if (nh == desktop) {
        // Reached desktop without ever visiting expected_top.
        result = PT_SAFETY_UNKNOWN;
        break;
      }
      HWND root_h = ops->root_of_hwnd(ops->ctx, nh);
      if (!root_h) root_h = nh;
      if (root_h != expected_top) {
        result = PT_SAFETY_OTHER_WINDOW;
        break;
      }
      if (!pt_pid_matches_bound(meta.pid_ok, meta.pid, real_pid, host_pid)) {
        result = PT_SAFETY_UNKNOWN;
        break;
      }
      if (nh == expected_top) {
        result = PT_SAFETY_SAFE;
        break;
      }
    } else if (!pt_pid_matches_bound(meta.pid_ok, meta.pid, real_pid, host_pid)) {
      result = PT_SAFETY_UNKNOWN;
      break;
    }

    void *parent = NULL;
    if (!ops->get_parent(ops->ctx, cur, &parent) || !parent) {
      result = PT_SAFETY_UNKNOWN;
      break;
    }
    ops->release(ops->ctx, cur);
    cur = parent;
  }
  if (cur) ops->release(ops->ctx, cur);
  return result;
}

// Runs bounded DFS from `root_node`; returns PT_HIT_LOCAL (1), PT_HIT_WINDOW_ONLY (0),
// PT_HIT_FAIL (-1), or PT_HIT_TIMEOUT (-2) — symmetric across hover and pick.
static int pt_uia_hit_root_ops(const PtUiaOps *ops, void *root_node, int is_child, HWND top_hwnd,
                               DWORD real_pid, DWORD host_pid, PtPoint pt_dip, double scale,
                               int gen, int is_pick, ULONGLONG deadline_ms, int max_direct_children,
                               PtHitResult *out) {
  memset(out, 0, sizeof(*out));
  out->best_depth = -1;
  out->best_area = HUGE_VAL;
  out->deadline_ms = deadline_ms;
  out->max_visited = is_pick ? 1024 : 512;
  out->max_direct_children = max_direct_children > 0 ? max_direct_children : PT_MAX_DIRECT_CHILDREN;
  out->real_pid = real_pid;
  out->host_pid = host_pid;
  out->gen = gen;
  out->pt_dip = pt_dip;
  out->scale = scale;

  if (!ops || !root_node || !ops->is_current(ops->ctx, gen)) {
    return PT_HIT_FAIL;
  }
  if (ops->now_ms(ops->ctx) >= deadline_ms) {
    out->timed_out = 1;
    return PT_HIT_TIMEOUT;
  }
  if (is_child) {
    PtSafety anc = pt_uia_ancestors_safe_ops(ops, root_node, top_hwnd, real_pid, host_pid, gen, deadline_ms);
    if (anc != PT_SAFETY_SAFE) {
      if (anc == PT_SAFETY_PROTECTED) {
        out->protected_hit = 1;
        return PT_HIT_FAIL;
      }
      if (ops->now_ms(ops->ctx) >= deadline_ms) {
        out->timed_out = 1;
        return PT_HIT_TIMEOUT;
      }
      out->unknown_hit = 1;
      return PT_HIT_FAIL;
    }
  }
  out->min_accept_depth = is_child ? 0 : 1;
  PtUiaNode path[PT_MAX_CHAIN];
  memset(path, 0, sizeof(path));
  pt_dfs_uia_ops(ops, root_node, path, 0, out);
  if (out->protected_hit) return PT_HIT_FAIL;
  if (out->unknown_hit) {
    pt_hit_result_free(ops, out);
    return PT_HIT_FAIL;
  }
  if (out->timed_out) {
    pt_hit_result_free(ops, out);
    return PT_HIT_TIMEOUT;
  }
  if (out->truncated) {
    pt_hit_result_free(ops, out);
    return PT_HIT_FAIL;
  }
  if (!ops->is_current(ops->ctx, gen)) {
    pt_hit_result_free(ops, out);
    return PT_HIT_FAIL;
  }
  if (ops->now_ms(ops->ctx) >= deadline_ms) {
    pt_hit_result_free(ops, out);
    out->timed_out = 1;
    return PT_HIT_TIMEOUT;
  }
  return out->depth > 0 ? PT_HIT_LOCAL : PT_HIT_WINDOW_ONLY;
}

// Acquires UIA root(s) for content_hwnd/top_hwnd and runs bounded DFS. Distinguishes root-acquire
// timeouts (PT_HIT_TIMEOUT) and unreadable roots (PT_HIT_FAIL) from confirmed-empty self-drawn
// windows (PT_HIT_WINDOW_ONLY).
static int pt_uia_hit_window_ops(const PtUiaOps *ops, HWND content_hwnd, HWND top_hwnd,
                                 DWORD real_pid, DWORD host_pid, PtPoint pt_dip, double scale,
                                 int gen, int is_pick, ULONGLONG deadline_ms,
                                 int max_direct_children, PtHitResult *out) {
  memset(out, 0, sizeof(*out));
  if (!ops || !ops->element_from_hwnd || !top_hwnd || !ops->is_current(ops->ctx, gen)) {
    return PT_HIT_FAIL;
  }
  if (ops->now_ms(ops->ctx) >= deadline_ms) {
    out->timed_out = 1;
    return PT_HIT_TIMEOUT;
  }
  HWND first = content_hwnd ? content_hwnd : top_hwnd;
  HWND targets[2] = {first, (first != top_hwnd) ? top_hwnd : NULL};
  int probed_any = 0;
  for (int t = 0; t < 2; ++t) {
    if (!targets[t]) continue;
    if (!ops->is_current(ops->ctx, gen)) return PT_HIT_FAIL;
    if (ops->now_ms(ops->ctx) >= deadline_ms) {
      out->timed_out = 1;
      return PT_HIT_TIMEOUT;
    }
    void *root = NULL;
    int got = ops->element_from_hwnd(ops->ctx, targets[t], &root);
    if (!ops->is_current(ops->ctx, gen)) {
      if (root) ops->release(ops->ctx, root);
      return PT_HIT_FAIL;
    }
    if (ops->now_ms(ops->ctx) >= deadline_ms) {
      if (root) ops->release(ops->ctx, root);
      out->timed_out = 1;
      return PT_HIT_TIMEOUT;
    }
    if (!got || !root) {
      return PT_HIT_FAIL;
    }
    probed_any = 1;
    int is_child = (targets[t] != top_hwnd);
    int rc = pt_uia_hit_root_ops(ops, root, is_child, top_hwnd, real_pid, host_pid,
                                 pt_dip, scale, gen, is_pick, deadline_ms, max_direct_children, out);
    ops->release(ops->ctx, root);
    if (rc != PT_HIT_WINDOW_ONLY) return rc;
  }
  return probed_any ? PT_HIT_WINDOW_ONLY : PT_HIT_FAIL;
}

// Verifies that no UIA node intersecting `clip_dip` inside `root` is protected, unknown,
// foreign-PID, or unreadable (fail-closed; mirrors point_mac.m pt_verify_safe_subtree).
// Marks `seen_mask[i] = 1` ONLY for tracked HWNDs that were actually intersecting, verified safe,
// and descended into.
static int pt_verify_safe_subtree_ops(const PtUiaOps *ops, void *root, PtRect clip_dip, double scale,
                                      DWORD real_pid, DWORD host_pid, int gen, ULONGLONG deadline_ms,
                                      size_t max_visited, int max_direct_children,
                                      const HWND *track_hwnds, uint8_t *seen_mask, size_t track_count,
                                      int *out_prot, const char **out_reason) {
  if (out_prot) *out_prot = 0;
  if (out_reason) *out_reason = NULL;
  if (!ops || !root || !pt_rect_valid(clip_dip)) {
    if (out_prot) *out_prot = 1;
    if (out_reason) *out_reason = "ax_window_missing";
    return 0;
  }
  if (!ops->is_current(ops->ctx, gen) || (ops->is_screen_locked && ops->is_screen_locked(ops->ctx))) {
    if (out_prot) *out_prot = 1;
    if (out_reason) *out_reason = "locked";
    return 0;
  }

  size_t stack_cap = 64;
  size_t stack_len = 0;
  void **stack = (void **)malloc(stack_cap * sizeof(void *));
  if (!stack) {
    if (out_reason) *out_reason = "subtree_budget";
    return 0;
  }
  ops->retain(ops->ctx, root);
  stack[stack_len++] = root;

  size_t visited = 0;
  size_t visit_cap = max_visited > 0 ? max_visited : 4096;
  int child_cap = max_direct_children > 0 ? max_direct_children : PT_MAX_DIRECT_CHILDREN;
  int safe = 1;

  while (stack_len > 0) {
    void *cur = stack[--stack_len];
    if (!ops->is_current(ops->ctx, gen) || (ops->is_screen_locked && ops->is_screen_locked(ops->ctx))) {
      ops->release(ops->ctx, cur);
      if (out_prot) *out_prot = 1;
      if (out_reason) *out_reason = "locked";
      safe = 0;
      break;
    }
    if (++visited > visit_cap || ops->now_ms(ops->ctx) >= deadline_ms) {
      ops->release(ops->ctx, cur);
      if (out_reason) *out_reason = "subtree_budget";
      safe = 0;
      break;
    }

    PtUiaNodeMeta meta;
    memset(&meta, 0, sizeof(meta));
    int ok = ops->read_meta(ops->ctx, cur, scale, &meta);
    free(meta.name);
    if (!ok || !meta.ok) {
      ops->release(ops->ctx, cur);
      if (out_prot) *out_prot = 1;
      if (out_reason) *out_reason = "ax_protected";
      safe = 0;
      break;
    }

    // Prune non-root disjoint subtrees BEFORE safety check (mirrors point_mac.m VerifySafeSubtree).
    if (visited > 1 && meta.has_rect && !pt_rect_intersect(meta.dip_rect, clip_dip, NULL)) {
      ops->release(ops->ctx, cur);
      continue;
    }

    if (meta.safety != PT_SAFETY_SAFE ||
        !pt_pid_matches_bound(meta.pid_ok, meta.pid, real_pid, host_pid)) {
      ops->release(ops->ctx, cur);
      if (out_prot) *out_prot = 1;
      if (out_reason) *out_reason = "ax_protected";
      safe = 0;
      break;
    }

    if (track_hwnds && seen_mask && meta.nwh_ok && meta.nwh) {
      for (size_t ti = 0; ti < track_count; ++ti) {
        if (track_hwnds[ti] == meta.nwh) seen_mask[ti] = 1;
      }
    }

    if (pt_is_atomic_uia_leaf(meta.ct)) {
      ops->release(ops->ctx, cur);
      continue;
    }

    void **kids = NULL;
    int n = 0;
    int kids_trunc = 0;
    int listed = ops->list_children(ops->ctx, cur, child_cap, &kids, &n, &kids_trunc);
    ops->release(ops->ctx, cur);
    if (!listed) {
      if (ops->now_ms(ops->ctx) >= deadline_ms) {
        if (out_reason) *out_reason = "subtree_budget";
      } else {
        if (out_prot) *out_prot = 1;
        if (out_reason) *out_reason = "ax_protected";
      }
      safe = 0;
      break;
    }
    if (!ops->is_current(ops->ctx, gen) || (ops->is_screen_locked && ops->is_screen_locked(ops->ctx))) {
      for (int i = 0; i < n; ++i) {
        if (kids[i]) ops->release(ops->ctx, kids[i]);
      }
      free(kids);
      if (out_prot) *out_prot = 1;
      if (out_reason) *out_reason = "locked";
      safe = 0;
      break;
    }
    if (ops->now_ms(ops->ctx) >= deadline_ms) {
      for (int i = 0; i < n; ++i) {
        if (kids[i]) ops->release(ops->ctx, kids[i]);
      }
      free(kids);
      if (out_reason) *out_reason = "subtree_budget";
      safe = 0;
      break;
    }
    if (kids_trunc) {
      for (int i = 0; i < n; ++i) {
        if (kids[i]) ops->release(ops->ctx, kids[i]);
      }
      free(kids);
      if (out_reason) *out_reason = "subtree_budget";
      safe = 0;
      break;
    }
    if (n > 0) {
      if (stack_len + (size_t)n > stack_cap) {
        size_t next_cap = stack_cap * 2;
        while (next_cap < stack_len + (size_t)n) next_cap *= 2;
        void **grown = (void **)realloc(stack, next_cap * sizeof(void *));
        if (!grown) {
          for (int i = 0; i < n; ++i) {
            if (kids[i]) ops->release(ops->ctx, kids[i]);
          }
          free(kids);
          if (out_reason) *out_reason = "subtree_budget";
          safe = 0;
          break;
        }
        stack = grown;
        stack_cap = next_cap;
      }
      int null_child = 0;
      for (int i = 0; i < n; ++i) {
        if (!kids[i]) {
          null_child = 1;
          break;
        }
      }
      if (null_child) {
        for (int i = 0; i < n; ++i) {
          if (kids[i]) ops->release(ops->ctx, kids[i]);
        }
        free(kids);
        if (out_prot) *out_prot = 1;
        if (out_reason) *out_reason = "ax_protected";
        safe = 0;
        break;
      }
      for (int i = n - 1; i >= 0; --i) {
        stack[stack_len++] = kids[i];
      }
    }
    free(kids);
  }

  for (size_t i = 0; i < stack_len; ++i) {
    if (stack[i]) ops->release(ops->ctx, stack[i]);
  }
  free(stack);
  if (safe) {
    if (!ops->is_current(ops->ctx, gen) || (ops->is_screen_locked && ops->is_screen_locked(ops->ctx))) {
      if (out_prot) *out_prot = 1;
      if (out_reason) *out_reason = "locked";
      return 0;
    }
    if (ops->now_ms(ops->ctx) >= deadline_ms) {
      if (out_reason) *out_reason = "subtree_budget";
      return 0;
    }
  }
  return safe;
}

// Verifies UIA safety over `clip_dip` on `top_hwnd` AND every intersecting visible child HWND in
// `required_hwnds` that was not already visited and descended into under `top_hwnd`.
static int pt_verify_safe_window_region_ops(const PtUiaOps *ops, HWND top_hwnd,
                                            const HWND *required_hwnds, size_t required_count,
                                            DWORD real_pid, DWORD host_pid, PtRect clip_dip,
                                            double scale, int gen, ULONGLONG deadline_ms,
                                            size_t max_visited, int max_direct_children,
                                            int *out_prot, const char **out_reason) {
  if (out_prot) *out_prot = 0;
  if (out_reason) *out_reason = NULL;
  if (!ops || !ops->element_from_hwnd || !top_hwnd) {
    if (out_prot) *out_prot = 1;
    if (out_reason) *out_reason = "ax_window_missing";
    return 0;
  }
  if (!ops->is_current(ops->ctx, gen) || (ops->is_screen_locked && ops->is_screen_locked(ops->ctx))) {
    if (out_prot) *out_prot = 1;
    if (out_reason) *out_reason = "locked";
    return 0;
  }
  if (ops->now_ms(ops->ctx) >= deadline_ms) {
    if (out_reason) *out_reason = "subtree_budget";
    return 0;
  }

  HWND tracks[PT_MAX_REQUIRED_CHILD_HWNDS];
  uint8_t seen[PT_MAX_REQUIRED_CHILD_HWNDS];
  size_t track_count = 0;
  memset(seen, 0, sizeof(seen));
  if (required_hwnds) {
    for (size_t i = 0; i < required_count; ++i) {
      HWND ch = required_hwnds[i];
      if (!ch || ch == top_hwnd) continue;
      int dup = 0;
      for (size_t j = 0; j < track_count; ++j) {
        if (tracks[j] == ch) {
          dup = 1;
          break;
        }
      }
      if (!dup) {
        if (track_count >= PT_MAX_REQUIRED_CHILD_HWNDS) {
          if (out_reason) *out_reason = "subtree_budget";
          return 0;
        }
        tracks[track_count++] = ch;
      }
    }
  }

  void *top_root = NULL;
  if (!ops->element_from_hwnd(ops->ctx, top_hwnd, &top_root) || !top_root) {
    if (top_root) ops->release(ops->ctx, top_root);
    if (ops->now_ms(ops->ctx) >= deadline_ms) {
      if (out_reason) *out_reason = "subtree_budget";
    } else {
      if (out_prot) *out_prot = 1;
      if (out_reason) *out_reason = "ax_window_missing";
    }
    return 0;
  }

  int top_ok = pt_verify_safe_subtree_ops(ops, top_root, clip_dip, scale, real_pid, host_pid,
                                          gen, deadline_ms, max_visited, max_direct_children,
                                          track_count ? tracks : NULL, track_count ? seen : NULL, track_count,
                                          out_prot, out_reason);
  ops->release(ops->ctx, top_root);
  if (!top_ok) return 0;

  for (size_t i = 0; i < track_count; ++i) {
    if (seen[i]) continue;
    if (!ops->is_current(ops->ctx, gen) || (ops->is_screen_locked && ops->is_screen_locked(ops->ctx))) {
      if (out_prot) *out_prot = 1;
      if (out_reason) *out_reason = "locked";
      return 0;
    }
    if (ops->now_ms(ops->ctx) >= deadline_ms) {
      if (out_reason) *out_reason = "subtree_budget";
      return 0;
    }
    void *child_root = NULL;
    if (!ops->element_from_hwnd(ops->ctx, tracks[i], &child_root) || !child_root) {
      if (child_root) ops->release(ops->ctx, child_root);
      if (ops->now_ms(ops->ctx) >= deadline_ms) {
        if (out_reason) *out_reason = "subtree_budget";
      } else {
        if (out_prot) *out_prot = 1;
        if (out_reason) *out_reason = "ax_window_missing";
      }
      return 0;
    }
    PtSafety anc = pt_uia_ancestors_safe_ops(ops, child_root, top_hwnd, real_pid, host_pid, gen, deadline_ms);
    if (anc != PT_SAFETY_SAFE) {
      ops->release(ops->ctx, child_root);
      if (out_prot) *out_prot = 1;
      if (out_reason) *out_reason = "ax_protected";
      return 0;
    }
    int child_ok = pt_verify_safe_subtree_ops(ops, child_root, clip_dip, scale, real_pid, host_pid,
                                              gen, deadline_ms, max_visited, max_direct_children,
                                              tracks, seen, track_count, out_prot, out_reason);
    ops->release(ops->ctx, child_root);
    if (!child_ok) return 0;
  }
  if (!ops->is_current(ops->ctx, gen) || (ops->is_screen_locked && ops->is_screen_locked(ops->ctx))) {
    if (out_prot) *out_prot = 1;
    if (out_reason) *out_reason = "locked";
    return 0;
  }
  if (ops->now_ms(ops->ctx) >= deadline_ms) {
    if (out_reason) *out_reason = "subtree_budget";
    return 0;
  }
  return 1;
}

// Verifies post-capture UIA invariants over the exact captured region (and re-probes the local
// clicked element when `verify_local_click != 0`) using a fresh UIA root acquisition.
static int pt_verify_post_capture_uia_ops(const PtUiaOps *ops, HWND top_hwnd, HWND content_hwnd,
                                          const HWND *required_hwnds, size_t required_count,
                                          DWORD real_pid, DWORD host_pid,
                                          PtRect win_dip, PtRect crop_dip, double scale,
                                          int verify_local_click, PtPoint click_dip, PtRect expected_local_dip,
                                          int gen, ULONGLONG deadline_ms,
                                          size_t max_visited, int max_direct_children,
                                          int *out_prot, const char **out_reason) {
  if (!pt_verify_safe_window_region_ops(ops, top_hwnd, required_hwnds, required_count,
                                        real_pid, host_pid, crop_dip, scale, gen, deadline_ms,
                                        max_visited, max_direct_children, out_prot, out_reason)) {
    return 0;
  }
  if (!verify_local_click) return 1;

  PtHitResult after_hit;
  int rc = pt_uia_hit_window_ops(ops, content_hwnd, top_hwnd, real_pid, host_pid,
                                 click_dip, scale, gen, 1, deadline_ms, max_direct_children, &after_hit);
  if (rc != PT_HIT_LOCAL || after_hit.depth <= 0) {
    pt_hit_result_free(ops, &after_hit);
    if (out_prot) *out_prot = (rc == PT_HIT_FAIL) ? 1 : 0;
    if (out_reason) *out_reason = (rc == PT_HIT_FAIL) ? "ax_protected" : "target_changed";
    return 0;
  }
  PtClimbState climb = {1, 0, {0, 0, 0, 0}};
  int block_idx = -1;
  const char *block_role = "";
  for (int step = 0; step < after_hit.depth; ++step) {
    int idx = after_hit.depth - 1 - step;
    const PtUiaNode *n = &after_hit.chain[idx];
    const char *role = pt_uia_role_name(n->ct, n->dip_rect.h);
    if (strcmp(role, "AXWindow") == 0 && step > 0) break;
    if (climb.climbing) {
      if (pt_eval_climb_step(step, role, n->has_rect, n->dip_rect, win_dip, click_dip, &climb)) {
        block_idx = idx;
        block_role = role;
      }
    }
    if (!climb.climbing) break;
  }
  int same_local = block_idx >= 0 && climb.has_bounds && block_role[0] != '\0' &&
                   strcmp(block_role, "AXWindow") != 0 &&
                   pt_same_rect(expected_local_dip, climb.bounds);
  pt_hit_result_free(ops, &after_hit);
  if (!same_local) {
    if (out_prot) *out_prot = 0;
    if (out_reason) *out_reason = "target_changed";
    return 0;
  }
  return 1;
}

// Reads selection ONLY from the verified focused element itself (never scans sibling/child controls).
static char *pt_pick_focus_selection_ops(const PtUiaOps *ops, void *live_focus, void *saved_focus,
                                         HWND target_top, DWORD real_pid, DWORD host_pid,
                                         int gen, ULONGLONG deadline_ms, int *prot_out) {
  if (prot_out) *prot_out = 0;
  if (!ops || !target_top || !ops->is_current(ops->ctx, gen) || ops->now_ms(ops->ctx) >= deadline_ms) {
    return NULL;
  }
  if (live_focus) {
    PtUiaNodeMeta meta;
    memset(&meta, 0, sizeof(meta));
    int ok = ops->read_meta(ops->ctx, live_focus, 1.0, &meta);
    free(meta.name);
    if (ok && meta.ok && pt_pid_matches_bound(meta.pid_ok, meta.pid, real_pid, host_pid)) {
      PtSafety anc = pt_uia_ancestors_safe_ops(ops, live_focus, target_top, real_pid, host_pid, gen, deadline_ms);
      if (anc == PT_SAFETY_SAFE) {
        return ops->read_selection(ops->ctx, live_focus, 2048, gen, deadline_ms);
      }
      if (anc != PT_SAFETY_OTHER_WINDOW) {
        if (prot_out) *prot_out = 1;
        return NULL;
      }
    }
  }
  if (saved_focus) {
    PtSafety anc = pt_uia_ancestors_safe_ops(ops, saved_focus, target_top, real_pid, host_pid, gen, deadline_ms);
    if (anc != PT_SAFETY_SAFE) {
      if (anc != PT_SAFETY_OTHER_WINDOW && prot_out) *prot_out = 1;
      return NULL;
    }
    return ops->read_selection(ops->ctx, saved_focus, 2048, gen, deadline_ms);
  }
  return NULL;
}

static char *pt_read_uia_value(IUIAutomationElement *el, size_t max_bytes, int gen, ULONGLONG deadline_ms) {
  if (!el || !pt_current(gen) || GetTickCount64() >= deadline_ms) return NULL;
  PtComPtr<IUIAutomationValuePattern> vp;
  if (SUCCEEDED(el->GetCurrentPatternAs(UIA_ValuePatternId, __uuidof(IUIAutomationValuePattern), (void **)vp.put())) && vp) {
    BSTR v = NULL;
    if (SUCCEEDED(vp->get_CurrentValue(&v)) && v) {
      char *u = pt_wide_to_utf8_cap(v, (int)SysStringLen(v), max_bytes);
      SysFreeString(v);
      return u;
    }
  }
  if (!pt_current(gen) || GetTickCount64() >= deadline_ms) return NULL;
  PtComPtr<IUIAutomationTextPattern> tp;
  if (SUCCEEDED(el->GetCurrentPatternAs(UIA_TextPatternId, __uuidof(IUIAutomationTextPattern), (void **)tp.put())) && tp) {
    PtComPtr<IUIAutomationTextRange> doc;
    if (SUCCEEDED(tp->get_DocumentRange(doc.put())) && doc) {
      BSTR txt = NULL;
      if (SUCCEEDED(doc->GetText((int)max_bytes, &txt)) && txt) {
        char *u = pt_wide_to_utf8_cap(txt, (int)SysStringLen(txt), max_bytes);
        SysFreeString(txt);
        return u;
      }
    }
  }
  if (!pt_current(gen) || GetTickCount64() >= deadline_ms) return NULL;
  PtComPtr<IUIAutomationLegacyIAccessiblePattern> lp;
  if (SUCCEEDED(el->GetCurrentPatternAs(UIA_LegacyIAccessiblePatternId, __uuidof(IUIAutomationLegacyIAccessiblePattern), (void **)lp.put())) && lp) {
    BSTR v = NULL;
    if (SUCCEEDED(lp->get_CurrentValue(&v)) && v) {
      char *u = pt_wide_to_utf8_cap(v, (int)SysStringLen(v), max_bytes);
      SysFreeString(v);
      return u;
    }
  }
  return NULL;
}

static char *pt_read_uia_selection(IUIAutomationElement *el, size_t max_bytes, int gen, ULONGLONG deadline_ms) {
  if (!el || !pt_current(gen) || GetTickCount64() >= deadline_ms) return NULL;
  PtComPtr<IUIAutomationTextPattern> tp;
  if (FAILED(el->GetCurrentPatternAs(UIA_TextPatternId, __uuidof(IUIAutomationTextPattern), (void **)tp.put())) || !tp) {
    return NULL;
  }
  PtComPtr<IUIAutomationTextRangeArray> ranges;
  if (FAILED(tp->GetSelection(ranges.put())) || !ranges) return NULL;
  int n = 0;
  ranges->get_Length(&n);
  if (n <= 0) return NULL;
  if (n > 16) n = 16;
  PtBuf b;
  pt_buf_init(&b);
  for (int i = 0; i < n && b.len < max_bytes && pt_current(gen) && GetTickCount64() < deadline_ms; ++i) {
    PtComPtr<IUIAutomationTextRange> r;
    if (FAILED(ranges->GetElement(i, r.put())) || !r) continue;
    BSTR txt = NULL;
    if (SUCCEEDED(r->GetText((int)(max_bytes - b.len), &txt)) && txt) {
      char *u = pt_wide_to_utf8_cap(txt, (int)SysStringLen(txt), max_bytes - b.len);
      SysFreeString(txt);
      if (u && *u) {
        if (b.len > 0) pt_buf_putc(&b, '\n');
        pt_buf_puts(&b, u);
      }
      free(u);
    }
  }
  if (b.oom || !b.data || b.len == 0) {
    pt_buf_free(&b);
    return NULL;
  }
  return b.data;
}

// ---- Production COM UIA implementation of PtUiaOps ----

static void pt_com_retain(void *, void *node) {
  if (node) ((IUIAutomationElement *)node)->AddRef();
}

static void pt_com_release(void *, void *node) {
  if (node) ((IUIAutomationElement *)node)->Release();
}

static int pt_com_read_meta(void *, void *node, double scale, PtUiaNodeMeta *out) {
  memset(out, 0, sizeof(*out));
  IUIAutomationElement *el = (IUIAutomationElement *)node;
  if (!el) return 0;
  CONTROLTYPEID ct = 0;
  if (FAILED(el->get_CachedControlType(&ct))) return 0;
  out->ct = ct;
  out->safety = pt_element_cached_safety(el);
  int pid_val = 0;
  if (SUCCEEDED(el->get_CachedProcessId(&pid_val)) && pid_val > 0) {
    out->pid_ok = 1;
    out->pid = (DWORD)pid_val;
  }
  UIA_HWND nwh = NULL;
  if (SUCCEEDED(el->get_CachedNativeWindowHandle(&nwh))) {
    out->nwh_ok = 1;
    out->nwh = (HWND)nwh;
  }
  RECT r = {0, 0, 0, 0};
  if (scale > 0.0 && SUCCEEDED(el->get_CachedBoundingRectangle(&r)) && r.right > r.left && r.bottom > r.top) {
    out->dip_rect.x = (double)r.left / scale;
    out->dip_rect.y = (double)r.top / scale;
    out->dip_rect.w = (double)(r.right - r.left) / scale;
    out->dip_rect.h = (double)(r.bottom - r.top) / scale;
    out->has_rect = pt_rect_valid(out->dip_rect);
  }
  BSTR nm = NULL;
  if (out->safety == PT_SAFETY_SAFE && SUCCEEDED(el->get_CachedName(&nm)) && nm) {
    out->name = pt_wide_to_utf8_cap(nm, (int)SysStringLen(nm), 1024);
    SysFreeString(nm);
  } else if (nm) {
    SysFreeString(nm);
  }
  out->ok = 1;
  return 1;
}

static int pt_com_list_children(void *, void *node, int max_kids, void ***out_kids, int *out_count, int *out_truncated) {
  *out_kids = NULL;
  *out_count = 0;
  *out_truncated = 0;
  IUIAutomationElement *el = (IUIAutomationElement *)node;
  if (!el || !pt_tls_uia.true_cond || !pt_tls_uia.req) return 0;
  PtComPtr<IUIAutomationElementArray> arr;
  if (FAILED(el->FindAllBuildCache(TreeScope_Children, pt_tls_uia.true_cond, pt_tls_uia.req, arr.put()))) {
    return 0;
  }
  if (!arr) return 1;
  int n = 0;
  if (FAILED(arr->get_Length(&n)) || n < 0) return 0;
  if (n == 0) return 1;
  if (n > max_kids) {
    n = max_kids;
    *out_truncated = 1;
  }
  void **list = (void **)calloc((size_t)n, sizeof(void *));
  if (!list) return 0;
  for (int i = 0; i < n; ++i) {
    IUIAutomationElement *ch = NULL;
    if (FAILED(arr->GetElement(i, &ch)) || !ch) {
      for (int j = 0; j < i; ++j) ((IUIAutomationElement *)list[j])->Release();
      free(list);
      return 0;
    }
    list[i] = ch;
  }
  *out_kids = list;
  *out_count = n;
  return 1;
}

static int pt_com_get_parent(void *, void *node, void **out_parent) {
  *out_parent = NULL;
  IUIAutomationElement *el = (IUIAutomationElement *)node;
  if (!el || !pt_tls_uia.uia || !pt_tls_uia.req) return 0;
  PtComPtr<IUIAutomationTreeWalker> walker;
  if (FAILED(pt_tls_uia.uia->get_ControlViewWalker(walker.put())) || !walker) return 0;
  IUIAutomationElement *par = NULL;
  if (FAILED(walker->GetParentElementBuildCache(el, pt_tls_uia.req, &par))) return 0;
  *out_parent = par;
  return 1;
}

static HWND pt_com_root_of_hwnd(void *, HWND h) {
  return h ? GetAncestor(h, GA_ROOT) : NULL;
}

static HWND pt_com_desktop_hwnd(void *) {
  return GetDesktopWindow();
}

static char *pt_com_read_selection(void *, void *node, size_t max_bytes, int gen, ULONGLONG deadline_ms) {
  return pt_read_uia_selection((IUIAutomationElement *)node, max_bytes, gen, deadline_ms);
}

static ULONGLONG pt_com_now_ms(void *) {
  return GetTickCount64();
}

static int pt_com_is_current(void *, int gen) {
  return pt_current(gen);
}

static int pt_com_element_from_hwnd(void *, HWND h, void **out_el) {
  *out_el = NULL;
  if (!h || !pt_tls_uia.uia || !pt_tls_uia.req) return 0;
  IUIAutomationElement *el = NULL;
  if (FAILED(pt_tls_uia.uia->ElementFromHandleBuildCache(h, pt_tls_uia.req, &el)) || !el) return 0;
  *out_el = el;
  return 1;
}

static int pt_com_is_screen_locked(void *) {
  return comma_point_revoked();
}

static const PtUiaOps pt_com_uia_ops = {
    NULL,
    pt_com_retain,
    pt_com_release,
    pt_com_element_from_hwnd,
    pt_com_read_meta,
    pt_com_list_children,
    pt_com_get_parent,
    pt_com_root_of_hwnd,
    pt_com_desktop_hwnd,
    pt_com_read_selection,
    pt_com_now_ms,
    pt_com_is_current,
    pt_com_is_screen_locked,
};

static int pt_uia_hit_window(HWND content_hwnd, HWND top_hwnd, DWORD real_pid, DWORD host_pid,
                             PtPoint pt_dip, double scale, int gen, int is_pick,
                             ULONGLONG deadline_ms, PtHitResult *out) {
  memset(out, 0, sizeof(*out));
  if (!pt_ensure_uia()) return PT_HIT_FAIL;
  return pt_uia_hit_window_ops(&pt_com_uia_ops, content_hwnd, top_hwnd, real_pid, host_pid,
                               pt_dip, scale, gen, is_pick, deadline_ms, PT_MAX_DIRECT_CHILDREN, out);
}

// ---- Monitor HDR / ACM detection, one-shot WGC per-window capture, and WIC PNG <= 4 MiB ----

enum {
  PT_COLOR_SDR = 0,
  PT_COLOR_WCG = 1,
  PT_COLOR_HDR = 2,
};

#define PT_DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO_2 ((DISPLAYCONFIG_DEVICE_INFO_TYPE)15)

struct PtAdvancedColorInfo2 {
  DISPLAYCONFIG_DEVICE_INFO_HEADER header;
  UINT32 value;
  DISPLAYCONFIG_COLOR_ENCODING colorEncoding;
  UINT32 bitsPerColorChannel;
  UINT32 activeColorMode; // 0 = SDR, 1 = WCG (ACM), 2 = HDR
};

static int pt_dxgi_output_color_space(HMONITOR mon, DXGI_COLOR_SPACE_TYPE *out_cs) {
  if (!mon || !out_cs) return 0;
  PtComPtr<IDXGIFactory1> fac;
  if (FAILED(CreateDXGIFactory1(__uuidof(IDXGIFactory1), (void **)fac.put())) || !fac) return 0;
  for (UINT ai = 0;; ++ai) {
    PtComPtr<IDXGIAdapter1> adap;
    if (fac->EnumAdapters1(ai, adap.put()) == DXGI_ERROR_NOT_FOUND) break;
    if (!adap) continue;
    for (UINT oi = 0;; ++oi) {
      PtComPtr<IDXGIOutput> out;
      if (adap->EnumOutputs(oi, out.put()) == DXGI_ERROR_NOT_FOUND) break;
      if (!out) continue;
      DXGI_OUTPUT_DESC od;
      memset(&od, 0, sizeof(od));
      if (SUCCEEDED(out->GetDesc(&od)) && od.Monitor == mon) {
        PtComPtr<IDXGIOutput6> out6;
        if (SUCCEEDED(out->QueryInterface(__uuidof(IDXGIOutput6), (void **)out6.put())) && out6) {
          DXGI_OUTPUT_DESC1 desc1;
          memset(&desc1, 0, sizeof(desc1));
          if (SUCCEEDED(out6->GetDesc1(&desc1))) {
            *out_cs = desc1.ColorSpace;
            return 1;
          }
        }
        return 0;
      }
    }
  }
  return 0;
}

static int pt_path_color_mode(HMONITOR mon, LUID adapter_id, UINT32 target_id,
                              int *dxgi_checked, int *dxgi_ok, DXGI_COLOR_SPACE_TYPE *dxgi_cs) {
  PtAdvancedColorInfo2 ai2;
  memset(&ai2, 0, sizeof(ai2));
  ai2.header.type = PT_DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO_2;
  ai2.header.size = sizeof(ai2);
  ai2.header.adapterId = adapter_id;
  ai2.header.id = target_id;
  if (DisplayConfigGetDeviceInfo(&ai2.header) == ERROR_SUCCESS) {
    if (ai2.activeColorMode == 2) return PT_COLOR_HDR;
    if (ai2.activeColorMode == 1) return PT_COLOR_WCG;
    return PT_COLOR_SDR;
  }
  DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO ai;
  memset(&ai, 0, sizeof(ai));
  ai.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO;
  ai.header.size = sizeof(ai);
  ai.header.adapterId = adapter_id;
  ai.header.id = target_id;
  if (DisplayConfigGetDeviceInfo(&ai.header) != ERROR_SUCCESS || !ai.advancedColorEnabled) {
    return PT_COLOR_SDR;
  }
  if (!*dxgi_checked) {
    *dxgi_checked = 1;
    *dxgi_ok = pt_dxgi_output_color_space(mon, dxgi_cs);
  }
  if (*dxgi_ok) {
    return (*dxgi_cs == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020) ? PT_COLOR_HDR : PT_COLOR_WCG;
  }
  return PT_COLOR_HDR;
}

static int pt_monitor_hdr_mode(HMONITOR mon, float *out_white) {
  if (out_white) *out_white = 1.0f;
  if (!mon) return PT_COLOR_SDR;
  MONITORINFOEXW mi;
  memset(&mi, 0, sizeof(mi));
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(mon, &mi)) return PT_COLOR_SDR;
  UINT32 np = 0, nm = 0;
  if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &np, &nm) != ERROR_SUCCESS || np == 0) {
    return PT_COLOR_SDR;
  }
  DISPLAYCONFIG_PATH_INFO *paths = (DISPLAYCONFIG_PATH_INFO *)calloc(np, sizeof(*paths));
  DISPLAYCONFIG_MODE_INFO *modes = (DISPLAYCONFIG_MODE_INFO *)calloc(nm ? nm : 1, sizeof(*modes));
  int best_mode = PT_COLOR_SDR;
  LUID best_adapter = {0, 0};
  UINT32 best_target = 0;
  int have_target = 0;
  int dxgi_checked = 0, dxgi_ok = 0;
  DXGI_COLOR_SPACE_TYPE dxgi_cs = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
  if (paths && modes && QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &np, paths, &nm, modes, NULL) == ERROR_SUCCESS) {
    for (UINT32 i = 0; i < np; ++i) {
      DISPLAYCONFIG_SOURCE_DEVICE_NAME sn;
      memset(&sn, 0, sizeof(sn));
      sn.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
      sn.header.size = sizeof(sn);
      sn.header.adapterId = paths[i].sourceInfo.adapterId;
      sn.header.id = paths[i].sourceInfo.id;
      if (DisplayConfigGetDeviceInfo(&sn.header) != ERROR_SUCCESS ||
          wcscmp(sn.viewGdiDeviceName, mi.szDevice) != 0) {
        continue;
      }
      int mode = pt_path_color_mode(mon, paths[i].targetInfo.adapterId, paths[i].targetInfo.id,
                                    &dxgi_checked, &dxgi_ok, &dxgi_cs);
      if (!have_target || mode > best_mode) {
        best_mode = mode;
        best_adapter = paths[i].targetInfo.adapterId;
        best_target = paths[i].targetInfo.id;
        have_target = 1;
      }
    }
  }
  if (best_mode == PT_COLOR_HDR && have_target) {
    DISPLAYCONFIG_SDR_WHITE_LEVEL wl;
    memset(&wl, 0, sizeof(wl));
    wl.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL;
    wl.header.size = sizeof(wl);
    wl.header.adapterId = best_adapter;
    wl.header.id = best_target;
    if (DisplayConfigGetDeviceInfo(&wl.header) == ERROR_SUCCESS && wl.SDRWhiteLevel >= 1000) {
      if (out_white) *out_white = (float)wl.SDRWhiteLevel / 1000.0f;
    }
  }
  free(paths);
  free(modes);
  return best_mode;
}

static SRWLOCK pt_hdr_lut_lock = SRWLOCK_INIT;
static float pt_hdr_lut_white = 0.0f;
static uint8_t *pt_hdr_lut_cache = NULL;

static int pt_copy_hdr_lut(float white, uint8_t out_lut[65536]) {
  if (!isfinite(white) || white < 1.0f) white = 1.0f;
  AcquireSRWLockShared(&pt_hdr_lut_lock);
  if (pt_hdr_lut_cache && fabsf(pt_hdr_lut_white - white) <= 0.0005f) {
    memcpy(out_lut, pt_hdr_lut_cache, 65536);
    ReleaseSRWLockShared(&pt_hdr_lut_lock);
    return 1;
  }
  ReleaseSRWLockShared(&pt_hdr_lut_lock);

  pt_hdr_build_lut(white, out_lut);
  AcquireSRWLockExclusive(&pt_hdr_lut_lock);
  if (!pt_hdr_lut_cache) pt_hdr_lut_cache = (uint8_t *)malloc(65536);
  if (pt_hdr_lut_cache) {
    memcpy(pt_hdr_lut_cache, out_lut, 65536);
    pt_hdr_lut_white = white;
  }
  ReleaseSRWLockExclusive(&pt_hdr_lut_lock);
  return 1;
}

typedef ABI::Windows::Foundation::ITypedEventHandler<
    ABI::Windows::Graphics::Capture::Direct3D11CaptureFramePool *, IInspectable *>
    PtWgcFrameHandlerBase;

struct PtWgcWaitState {
  CRITICAL_SECTION cs;
  HANDLE ev;
  ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame *frame;
  int done;
  volatile LONG refs;
};

static PtWgcWaitState *pt_wgc_wait_create(void) {
  PtWgcWaitState *st = (PtWgcWaitState *)calloc(1, sizeof(PtWgcWaitState));
  if (!st) return NULL;
  st->ev = CreateEventW(NULL, TRUE, FALSE, NULL);
  if (!st->ev) {
    free(st);
    return NULL;
  }
  InitializeCriticalSection(&st->cs);
  st->refs = 1;
  return st;
}

static void pt_wgc_wait_addref(PtWgcWaitState *st) {
  if (st) InterlockedIncrement(&st->refs);
}

static void pt_wgc_close_obj(IUnknown *obj) {
  if (!obj) return;
  PtComPtr<ABI::Windows::Foundation::IClosable> c;
  if (SUCCEEDED(obj->QueryInterface(__uuidof(ABI::Windows::Foundation::IClosable), (void **)c.put())) && c) {
    c->Close();
  }
}

static void pt_wgc_wait_release(PtWgcWaitState *st) {
  if (!st) return;
  if (InterlockedDecrement(&st->refs) == 0) {
    if (st->frame) {
      pt_wgc_close_obj(st->frame);
      st->frame->Release();
      st->frame = NULL;
    }
    DeleteCriticalSection(&st->cs);
    if (st->ev) CloseHandle(st->ev);
    free(st);
  }
}

// Agile free-threaded FrameArrived COM handler (implements IAgileObject + FTM, zero WRL dependency).
struct PtWgcFrameHandler final : public PtWgcFrameHandlerBase, public IAgileObject {
  volatile LONG ref_count;
  PtWgcWaitState *state;
  IUnknown *ftm;

  explicit PtWgcFrameHandler(PtWgcWaitState *st) : ref_count(1), state(st), ftm(NULL) {
    pt_wgc_wait_addref(state);
    CoCreateFreeThreadedMarshaler(static_cast<PtWgcFrameHandlerBase *>(this), &ftm);
  }
  ~PtWgcFrameHandler() {
    if (ftm) {
      ftm->Release();
      ftm = NULL;
    }
    pt_wgc_wait_release(state);
    state = NULL;
  }
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **ppv) override {
    if (!ppv) return E_POINTER;
    *ppv = NULL;
    if (riid == IID_IUnknown || riid == __uuidof(PtWgcFrameHandlerBase)) {
      *ppv = static_cast<PtWgcFrameHandlerBase *>(this);
      AddRef();
      return S_OK;
    }
    if (riid == __uuidof(IAgileObject)) {
      *ppv = static_cast<IAgileObject *>(this);
      AddRef();
      return S_OK;
    }
    if (riid == IID_IMarshal && ftm) {
      return ftm->QueryInterface(riid, ppv);
    }
    return E_NOINTERFACE;
  }
  ULONG STDMETHODCALLTYPE AddRef(void) override {
    return (ULONG)InterlockedIncrement(&ref_count);
  }
  ULONG STDMETHODCALLTYPE Release(void) override {
    LONG n = InterlockedDecrement(&ref_count);
    if (n == 0) delete this;
    return (ULONG)n;
  }
  HRESULT STDMETHODCALLTYPE Invoke(ABI::Windows::Graphics::Capture::IDirect3D11CaptureFramePool *sender,
                                   IInspectable *) override {
    if (!sender || !state) return S_OK;
    PtComPtr<ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame> f;
    if (FAILED(sender->TryGetNextFrame(f.put())) || !f) return S_OK;
    ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame *extra = NULL;
    EnterCriticalSection(&state->cs);
    if (!state->done && !state->frame) {
      state->frame = f.detach();
      SetEvent(state->ev);
    } else {
      extra = f.detach();
    }
    LeaveCriticalSection(&state->cs);
    if (extra) {
      pt_wgc_close_obj(extra);
      extra->Release();
    }
    return S_OK;
  }
};

// One-shot WGC per-window capture (`CreateForWindow`): captures a single frame, copies only the
// cropped sub-rect into staging, converts FP16 linear scRGB -> sRGB BGRA8 under HDR, and tears
// down all D3D11/WGC objects immediately (zero resident VRAM).
static int pt_wgc_capture_window_bgra(HWND hwnd, RECT win_phys, RECT crop_phys, HMONITOR mon, int gen,
                                      uint8_t **out_bgra, UINT *out_w, UINT *out_h,
                                      const char **out_reason) {
  if (out_bgra) *out_bgra = NULL;
  if (out_w) *out_w = 0;
  if (out_h) *out_h = 0;
  if (out_reason) *out_reason = "crop_failed";
  if (!hwnd || !pt_current(gen) || !pt_session_active()) {
    if (out_reason) *out_reason = comma_point_revoked() ? "locked" : "target_changed";
    return 0;
  }

  HRESULT ro_hr = RoInitialize(RO_INIT_MULTITHREADED);
  int ro_owned = SUCCEEDED(ro_hr);

  int ok = 0;
  {
    PtComPtr<ID3D11Device> d3d_dev;
    PtComPtr<ID3D11DeviceContext> d3d_ctx;
    PtComPtr<ABI::Windows::Graphics::DirectX::Direct3D11::IDirect3DDevice> rt_dev;
    PtComPtr<ABI::Windows::Graphics::Capture::IDirect3D11CaptureFramePool> pool;
    PtComPtr<ABI::Windows::Graphics::Capture::IGraphicsCaptureSession> session;
    EventRegistrationToken token = {0};
    int token_added = 0;
    PtWgcWaitState *wait_st = NULL;
    PtComPtr<ABI::Windows::Graphics::Capture::IDirect3D11CaptureFrame> frame;

    do {
      D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1};
      HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                                     levels, 2, D3D11_SDK_VERSION, d3d_dev.put(), NULL, d3d_ctx.put());
      if (FAILED(hr) || !d3d_dev || !d3d_ctx) {
        hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_WARP, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                               levels, 2, D3D11_SDK_VERSION, d3d_dev.put(), NULL, d3d_ctx.put());
        if (FAILED(hr) || !d3d_dev || !d3d_ctx) break;
      }
      PtComPtr<ID3D10Multithread> mt;
      if (SUCCEEDED(d3d_dev->QueryInterface(__uuidof(ID3D10Multithread), (void **)mt.put())) && mt) {
        mt->SetMultithreadProtected(TRUE);
      }
      PtComPtr<IDXGIDevice> dxgi_dev;
      PtComPtr<IInspectable> insp;
      if (FAILED(d3d_dev->QueryInterface(__uuidof(IDXGIDevice), (void **)dxgi_dev.put())) || !dxgi_dev ||
          FAILED(CreateDirect3D11DeviceFromDXGIDevice(dxgi_dev.p, insp.put())) || !insp ||
          FAILED(insp->QueryInterface(__uuidof(ABI::Windows::Graphics::DirectX::Direct3D11::IDirect3DDevice),
                                      (void **)rt_dev.put())) || !rt_dev) {
        break;
      }

      HSTRING_HEADER item_hdr;
      HSTRING item_hs = NULL;
      const wchar_t *item_rc = RuntimeClass_Windows_Graphics_Capture_GraphicsCaptureItem;
      if (FAILED(WindowsCreateStringReference(item_rc, (UINT32)wcslen(item_rc), &item_hdr, &item_hs))) break;
      PtComPtr<IGraphicsCaptureItemInterop> item_interop;
      if (FAILED(RoGetActivationFactory(item_hs, __uuidof(IGraphicsCaptureItemInterop),
                                        (void **)item_interop.put())) || !item_interop) {
        break;
      }
      PtComPtr<ABI::Windows::Graphics::Capture::IGraphicsCaptureItem> item;
      if (FAILED(item_interop->CreateForWindow(hwnd,
                                               __uuidof(ABI::Windows::Graphics::Capture::IGraphicsCaptureItem),
                                               (void **)item.put())) || !item) {
        break;
      }
      ABI::Windows::Graphics::SizeInt32 item_sz = {0, 0};
      if (FAILED(item->get_Size(&item_sz)) || item_sz.Width <= 0 || item_sz.Height <= 0) break;
      if ((LONG)item_sz.Width != (win_phys.right - win_phys.left) ||
          (LONG)item_sz.Height != (win_phys.bottom - win_phys.top)) {
        if (out_reason) *out_reason = "target_changed";
        break;
      }

      HSTRING_HEADER pool_hdr;
      HSTRING pool_hs = NULL;
      const wchar_t *pool_rc = RuntimeClass_Windows_Graphics_Capture_Direct3D11CaptureFramePool;
      if (FAILED(WindowsCreateStringReference(pool_rc, (UINT32)wcslen(pool_rc), &pool_hdr, &pool_hs))) break;
      PtComPtr<ABI::Windows::Graphics::Capture::IDirect3D11CaptureFramePoolStatics2> pool_statics;
      if (FAILED(RoGetActivationFactory(
              pool_hs, __uuidof(ABI::Windows::Graphics::Capture::IDirect3D11CaptureFramePoolStatics2),
              (void **)pool_statics.put())) || !pool_statics) {
        break;
      }

      HMONITOR cap_mon = mon ? mon : MonitorFromRect(&crop_phys, MONITOR_DEFAULTTONEAREST);
      float sdr_white = 1.0f;
      int color_mode = pt_monitor_hdr_mode(cap_mon, &sdr_white);
      ABI::Windows::Graphics::DirectX::DirectXPixelFormat px_fmt =
          (color_mode == PT_COLOR_HDR)
              ? ABI::Windows::Graphics::DirectX::DirectXPixelFormat_R16G16B16A16Float
              : ABI::Windows::Graphics::DirectX::DirectXPixelFormat_B8G8R8A8UIntNormalized;

      if (FAILED(pool_statics->CreateFreeThreaded(rt_dev.p, px_fmt, 1, item_sz, pool.put())) || !pool) {
        break;
      }

      wait_st = pt_wgc_wait_create();
      if (!wait_st) break;
      PtComPtr<PtWgcFrameHandlerBase> handler;
      handler.reset(new PtWgcFrameHandler(wait_st));
      if (FAILED(pool->add_FrameArrived(handler.p, &token))) break;
      token_added = 1;

      if (FAILED(pool->CreateCaptureSession(item.p, session.put())) || !session) break;
      PtComPtr<ABI::Windows::Graphics::Capture::IGraphicsCaptureSession2> s2;
      if (SUCCEEDED(session->QueryInterface(
              __uuidof(ABI::Windows::Graphics::Capture::IGraphicsCaptureSession2), (void **)s2.put())) && s2) {
        s2->put_IsCursorCaptureEnabled(FALSE);
      }
      PtComPtr<ABI::Windows::Graphics::Capture::IGraphicsCaptureSession3> s3;
      if (SUCCEEDED(session->QueryInterface(
              __uuidof(ABI::Windows::Graphics::Capture::IGraphicsCaptureSession3), (void **)s3.put())) && s3) {
        // Best-effort borderless capture (succeeds on Win11 22H2+ unpackaged apps; harmless on older Win10).
        s3->put_IsBorderRequired(FALSE);
      }
      if (FAILED(session->StartCapture())) break;

      ULONGLONG wait_deadline = GetTickCount64() + 450ULL;
      for (;;) {
        if (!pt_current(gen) || !pt_session_active()) {
          if (out_reason) *out_reason = comma_point_revoked() ? "locked" : "target_changed";
          break;
        }
        ULONGLONG now = GetTickCount64();
        if (now >= wait_deadline) break;
        DWORD slice = (DWORD)((wait_deadline - now) < 50ULL ? (wait_deadline - now) : 50ULL);
        DWORD wr = WaitForSingleObject(wait_st->ev, slice);
        if (wr == WAIT_OBJECT_0) break;
      }

      EnterCriticalSection(&wait_st->cs);
      wait_st->done = 1;
      frame.reset(wait_st->frame);
      wait_st->frame = NULL;
      LeaveCriticalSection(&wait_st->cs);

      if (!frame || !pt_current(gen) || !pt_session_active()) {
        if (comma_point_revoked() && out_reason) *out_reason = "locked";
        break;
      }

      PtComPtr<ABI::Windows::Graphics::DirectX::Direct3D11::IDirect3DSurface> surf;
      if (FAILED(frame->get_Surface(surf.put())) || !surf) break;
      PtComPtr<Windows::Graphics::DirectX::Direct3D11::IDirect3DDxgiInterfaceAccess> access;
      if (FAILED(surf->QueryInterface(
              __uuidof(Windows::Graphics::DirectX::Direct3D11::IDirect3DDxgiInterfaceAccess),
              (void **)access.put())) || !access) {
        break;
      }
      PtComPtr<ID3D11Texture2D> src_tex;
      if (FAILED(access->GetInterface(__uuidof(ID3D11Texture2D), (void **)src_tex.put())) || !src_tex) break;

      D3D11_TEXTURE2D_DESC td;
      memset(&td, 0, sizeof(td));
      src_tex->GetDesc(&td);
      ABI::Windows::Graphics::SizeInt32 csz = {0, 0};
      if (FAILED(frame->get_ContentSize(&csz)) || csz.Width <= 0 || csz.Height <= 0) break;

      RECT px_crop = {0, 0, 0, 0};
      if (!pt_compute_exact_pixel_crop_rect(win_phys, crop_phys,
                                            (UINT)item_sz.Width, (UINT)item_sz.Height,
                                            (UINT)csz.Width, (UINT)csz.Height,
                                            td.Width, td.Height, &px_crop)) {
        if (out_reason) *out_reason = "target_changed";
        break;
      }
      UINT cw = (UINT)(px_crop.right - px_crop.left);
      UINT ch = (UINT)(px_crop.bottom - px_crop.top);
      if (cw == 0 || ch == 0 || cw > 16384 || ch > 16384 ||
          (uint64_t)cw * (uint64_t)ch > 64ULL * 1024ULL * 1024ULL) {
        break;
      }

      D3D11_TEXTURE2D_DESC sd;
      memset(&sd, 0, sizeof(sd));
      sd.Width = cw;
      sd.Height = ch;
      sd.MipLevels = 1;
      sd.ArraySize = 1;
      sd.Format = td.Format;
      sd.SampleDesc.Count = 1;
      sd.Usage = D3D11_USAGE_STAGING;
      sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
      PtComPtr<ID3D11Texture2D> staging;
      if (FAILED(d3d_dev->CreateTexture2D(&sd, NULL, staging.put())) || !staging) break;

      D3D11_BOX box = {(UINT)px_crop.left, (UINT)px_crop.top, 0, (UINT)px_crop.right, (UINT)px_crop.bottom, 1};
      d3d_ctx->CopySubresourceRegion(staging.p, 0, 0, 0, 0, src_tex.p, 0, &box);

      D3D11_MAPPED_SUBRESOURCE mapped;
      memset(&mapped, 0, sizeof(mapped));
      if (FAILED(d3d_ctx->Map(staging.p, 0, D3D11_MAP_READ, 0, &mapped)) || !mapped.pData) break;

      uint8_t *bgra = (uint8_t *)malloc((size_t)cw * (size_t)ch * 4);
      if (!bgra) {
        d3d_ctx->Unmap(staging.p, 0);
        break;
      }

      int converted = 0;
      if (td.Format == DXGI_FORMAT_R16G16B16A16_FLOAT && mapped.RowPitch >= cw * 8) {
        uint8_t *lut = (uint8_t *)malloc(65536);
        if (lut) {
          pt_copy_hdr_lut(sdr_white, lut);
          for (UINT y = 0; y < ch; ++y) {
            const uint16_t *src_row = (const uint16_t *)((const uint8_t *)mapped.pData + (size_t)y * mapped.RowPitch);
            uint8_t *dst_row = bgra + (size_t)y * cw * 4;
            pt_convert_fp16_row_to_bgra8(src_row, dst_row, cw, lut);
          }
          free(lut);
          converted = 1;
        }
      } else if (td.Format == DXGI_FORMAT_B8G8R8A8_UNORM && mapped.RowPitch >= cw * 4) {
        for (UINT y = 0; y < ch; ++y) {
          const uint8_t *src_row = (const uint8_t *)mapped.pData + (size_t)y * mapped.RowPitch;
          uint8_t *dst_row = bgra + (size_t)y * cw * 4;
          memcpy(dst_row, src_row, (size_t)cw * 4);
          for (UINT x = 0; x < cw; ++x) dst_row[(size_t)x * 4 + 3] = 255;
        }
        converted = 1;
      }
      d3d_ctx->Unmap(staging.p, 0);

      if (!converted) {
        free(bgra);
        break;
      }
      if (out_bgra) *out_bgra = bgra;
      else free(bgra);
      if (out_w) *out_w = cw;
      if (out_h) *out_h = ch;
      ok = 1;
    } while (0);

    if (token_added && pool) pool->remove_FrameArrived(token);
    if (wait_st) {
      EnterCriticalSection(&wait_st->cs);
      wait_st->done = 1;
      LeaveCriticalSection(&wait_st->cs);
      pt_wgc_wait_release(wait_st);
    }
    if (frame) pt_wgc_close_obj(frame.p);
    frame.reset();
    if (session) pt_wgc_close_obj(session.p);
    session.reset();
    if (pool) pt_wgc_close_obj(pool.p);
    pool.reset();
    if (rt_dev) pt_wgc_close_obj(rt_dev.p);
    rt_dev.reset();
    if (d3d_ctx) {
      d3d_ctx->ClearState();
      d3d_ctx->Flush();
    }
    if (d3d_dev) {
      PtComPtr<IDXGIDevice3> d3;
      if (SUCCEEDED(d3d_dev->QueryInterface(__uuidof(IDXGIDevice3), (void **)d3.put())) && d3) {
        d3->Trim();
      }
    }
  }
  if (ro_owned) RoUninitialize();
  return ok;
}

static int pt_wic_encode_source_png(IWICImagingFactory *factory, IWICBitmapSource *src,
                                    uint8_t **out_bytes, size_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!factory || !src) return 0;
  UINT w = 0, h = 0;
  if (FAILED(src->GetSize(&w, &h)) || w == 0 || h == 0) return 0;
  PtComPtr<IStream> stream;
  if (FAILED(CreateStreamOnHGlobal(NULL, TRUE, stream.put())) || !stream) return 0;
  PtComPtr<IWICBitmapEncoder> enc;
  if (FAILED(factory->CreateEncoder(GUID_ContainerFormatPng, NULL, enc.put())) || !enc ||
      FAILED(enc->Initialize(stream.p, WICBitmapEncoderNoCache))) {
    return 0;
  }
  PtComPtr<IWICBitmapFrameEncode> frame;
  if (FAILED(enc->CreateNewFrame(frame.put(), NULL)) || !frame ||
      FAILED(frame->Initialize(NULL)) ||
      FAILED(frame->SetSize(w, h))) {
    return 0;
  }
  WICPixelFormatGUID fmt = GUID_WICPixelFormat32bppBGRA;
  if (FAILED(frame->SetPixelFormat(&fmt)) ||
      FAILED(frame->WriteSource(src, NULL)) ||
      FAILED(frame->Commit()) ||
      FAILED(enc->Commit())) {
    return 0;
  }
  return pt_stream_copy_bytes(stream.p, 0, out_bytes, out_len);
}

// Encodes BGRA32 pixels to base64 PNG <= max_png_bytes, halving dimensions via WIC Fant scaler up
// to 3x if the encoded PNG exceeds max_png_bytes (1:1 with point_mac.m pt_crop_png).
static char *pt_encode_screenshot_bgra_png_b64_cap(const uint8_t *bgra, UINT w, UINT h, int gen,
                                                   size_t max_png_bytes, const char **out_reason) {
  if (out_reason) *out_reason = "crop_failed";
  if (!bgra || w == 0 || h == 0 || max_png_bytes == 0 || !pt_current(gen) || !pt_session_active()) {
    if (comma_point_revoked() && out_reason) *out_reason = "locked";
    return NULL;
  }
  HRESULT hr_init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  int did_init = SUCCEEDED(hr_init);
  char *b64 = NULL;

  {
    PtComPtr<IWICImagingFactory> factory;
    if (SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
                                   IID_PPV_ARGS(factory.put()))) && factory) {
      PtComPtr<IWICBitmap> cur_bmp;
      if (SUCCEEDED(factory->CreateBitmapFromMemory(w, h, GUID_WICPixelFormat32bppBGRA,
                                                    w * 4, w * h * 4, (BYTE *)bgra, cur_bmp.put())) && cur_bmp) {
        uint8_t *png_bytes = NULL;
        size_t png_len = 0;
        pt_wic_encode_source_png(factory.p, cur_bmp.p, &png_bytes, &png_len);
        UINT cur_w = w, cur_h = h;
        for (int attempt = 0;
             png_bytes && png_len > max_png_bytes && attempt < 3 &&
             pt_current(gen) && pt_session_active();
             ++attempt) {
          UINT nw = 0, nh = 0;
          if (!pt_compute_half_size(cur_w, cur_h, &nw, &nh)) break;
          PtComPtr<IWICBitmapScaler> scaler;
          PtComPtr<IWICBitmap> next_bmp;
          if (FAILED(factory->CreateBitmapScaler(scaler.put())) || !scaler ||
              FAILED(scaler->Initialize(cur_bmp.p, nw, nh, WICBitmapInterpolationModeFant)) ||
              FAILED(factory->CreateBitmapFromSource(scaler.p, WICBitmapCacheOnLoad, next_bmp.put())) ||
              !next_bmp) {
            break;
          }
          cur_bmp.reset(next_bmp.detach());
          cur_w = nw;
          cur_h = nh;
          free(png_bytes);
          png_bytes = NULL;
          png_len = 0;
          pt_wic_encode_source_png(factory.p, cur_bmp.p, &png_bytes, &png_len);
        }
        if (!pt_current(gen) || !pt_session_active()) {
          if (comma_point_revoked() && out_reason) *out_reason = "locked";
        } else if (png_bytes && png_len > 0 && png_len <= max_png_bytes) {
          b64 = pt_base64_encode(png_bytes, png_len, NULL);
        }
        free(png_bytes);
      }
    }
  }
  if (did_init) CoUninitialize();
  return b64;
}

static char *pt_encode_screenshot_bgra_png_b64(const uint8_t *bgra, UINT w, UINT h, int gen,
                                               const char **out_reason) {
  return pt_encode_screenshot_bgra_png_b64_cap(bgra, w, h, gen, 4 * 1024 * 1024, out_reason);
}

static int pt_verify_window_process_instances(const PtTopWin *win) {
  if (!win || !win->hwnd || !win->has_host_create_time || !win->has_real_create_time) return 0;
  DWORD pid_after = 0;
  GetWindowThreadProcessId(win->hwnd, &pid_after);
  if (pid_after != win->host_pid) return 0;
  FILETIME hct = {0, 0};
  if (!pt_read_process_create_time(pid_after, &hct) ||
      hct.dwLowDateTime != win->host_create_time.dwLowDateTime ||
      hct.dwHighDateTime != win->host_create_time.dwHighDateTime) {
    return 0;
  }
  if (win->content_hwnd && win->content_hwnd != win->hwnd) {
    if (!IsWindow(win->content_hwnd) || GetAncestor(win->content_hwnd, GA_ROOT) != win->hwnd) return 0;
    DWORD cpid_after = 0;
    GetWindowThreadProcessId(win->content_hwnd, &cpid_after);
    if (cpid_after != win->real_pid) return 0;
    FILETIME rct = {0, 0};
    if (!pt_read_process_create_time(cpid_after, &rct) ||
        rct.dwLowDateTime != win->real_create_time.dwLowDateTime ||
        rct.dwHighDateTime != win->real_create_time.dwHighDateTime) {
      return 0;
    }
  } else if (win->real_pid != win->host_pid) {
    return 0;
  }
  return 1;
}

static char *pt_wgc_crop_window_png_b64(const PtTopWin *win, RECT crop_phys, PtRect win_dip, PtRect crop_dip,
                                        HMONITOR mon, RECT expected_mon_rc, double scale, int verify_local_click,
                                        PtPoint click_dip, PtRect expected_local_dip, int gen,
                                        const char **out_reason) {
  if (out_reason) *out_reason = "crop_failed";
  if (!win || !win->hwnd || !pt_session_active()) {
    if (out_reason) *out_reason = comma_point_revoked() ? "locked" : "target_changed";
    return NULL;
  }
  uint8_t *bgra = NULL;
  UINT cw = 0, ch = 0;
  const char *cap_reason = NULL;
  if (!pt_wgc_capture_window_bgra(win->hwnd, win->phys_rect, crop_phys, mon, gen, &bgra, &cw, &ch, &cap_reason)) {
    if (out_reason) *out_reason = cap_reason ? cap_reason : "crop_failed";
    return NULL;
  }
  // Post-capture TOCTOU guard: re-verify session, monitor geometry/DPI, exact 0 px window bounds,
  // host & content process instances, visual occlusion, embedded children, and fresh UIA safety.
  if (!pt_current(gen) || !pt_session_active()) {
    free(bgra);
    if (out_reason) *out_reason = comma_point_revoked() ? "locked" : "target_changed";
    return NULL;
  }
  MONITORINFO mi_after;
  memset(&mi_after, 0, sizeof(mi_after));
  mi_after.cbSize = sizeof(mi_after);
  if (!mon || !GetMonitorInfoW(mon, &mi_after) ||
      !pt_rects_close_phys(expected_mon_rc, mi_after.rcMonitor, 0) ||
      fabs(pt_monitor_scale(mon) - scale) > 1e-4) {
    free(bgra);
    if (out_reason) *out_reason = "target_changed";
    return NULL;
  }
  PtWinVisInfo vis_after;
  DWORD vis_pid = 0;
  if (!pt_inspect_window_vis(win->hwnd, &vis_after, &vis_pid) ||
      !pt_window_visible_for_role(&vis_after, 1) || !vis_after.has_rect ||
      !pt_rects_close_phys(win->phys_rect, vis_after.phys_rect, 0) ||
      !pt_verify_window_process_instances(win)) {
    free(bgra);
    if (out_reason) *out_reason = "target_changed";
    return NULL;
  }
  int occ_prot = 0;
  if (pt_check_region_occlusion(win->hwnd, crop_phys, &occ_prot)) {
    free(bgra);
    if (out_reason) *out_reason = occ_prot ? "password_manager" : "occluded";
    return NULL;
  }
  HWND post_req[PT_MAX_REQUIRED_CHILD_HWNDS];
  size_t post_req_count = 0;
  int child_prot = 0;
  const char *child_reason = NULL;
  if (!pt_check_embedded_children_safe(win->hwnd, win->content_hwnd, win->real_pid, win->host_pid,
                                       win->exe_path, win->host_exe_path, crop_phys,
                                       post_req, PT_MAX_REQUIRED_CHILD_HWNDS, &post_req_count,
                                       &child_prot, &child_reason)) {
    free(bgra);
    if (out_reason) *out_reason = child_reason ? child_reason : "ax_protected";
    return NULL;
  }
  if (!pt_ensure_uia()) {
    free(bgra);
    if (out_reason) *out_reason = "ax_window_missing";
    return NULL;
  }
  int uia_prot = 0;
  const char *uia_reason = NULL;
  ULONGLONG post_deadline = GetTickCount64() + 500ULL;
  if (!pt_verify_post_capture_uia_ops(&pt_com_uia_ops, win->hwnd, win->content_hwnd,
                                      post_req, post_req_count, win->real_pid, win->host_pid,
                                      win_dip, crop_dip, scale, verify_local_click, click_dip,
                                      expected_local_dip, gen, post_deadline, 4096,
                                      PT_MAX_DIRECT_CHILDREN, &uia_prot, &uia_reason)) {
    free(bgra);
    if (out_reason) *out_reason = uia_reason ? uia_reason : "ax_protected";
    return NULL;
  }
  char *b64 = pt_encode_screenshot_bgra_png_b64(bgra, cw, ch, gen, out_reason);
  free(bgra);
  if (!b64 || !pt_current(gen) || !pt_session_active()) {
    free(b64);
    if (out_reason && comma_point_revoked()) *out_reason = "locked";
    return NULL;
  }
  return b64;
}

static void pt_collect_uia_siblings(IUIAutomationElement *block_el, IUIAutomationElement *parent_el,
                                    DWORD real_pid, DWORD host_pid, int gen, ULONGLONG deadline_ms,
                                    PtPickPayload *out) {
  if (!parent_el || !pt_current(gen) || GetTickCount64() >= deadline_ms || !pt_ensure_uia()) return;
  PtComPtr<IUIAutomationElementArray> kids;
  if (FAILED(parent_el->FindAllBuildCache(TreeScope_Children, pt_tls_uia.true_cond, pt_tls_uia.req, kids.put())) || !kids) {
    return;
  }
  int n = 0;
  kids->get_Length(&n);
  if (n > 64) n = 64;
  out->siblings = (char **)calloc(20, sizeof(char *));
  if (!out->siblings) return;
  for (int i = 0; i < n && out->sibling_count < 20 && pt_current(gen) && GetTickCount64() < deadline_ms; ++i) {
    PtComPtr<IUIAutomationElement> ch;
    if (FAILED(kids->GetElement(i, ch.put())) || !ch) continue;
    BOOL same = FALSE;
    if (block_el && SUCCEEDED(pt_tls_uia.uia->CompareElements(block_el, ch.p, &same)) && same) continue;
    if (pt_element_cached_safety(ch.p) != PT_SAFETY_SAFE) continue;
    int cpid = 0;
    if (FAILED(ch->get_CachedProcessId(&cpid)) || !pt_pid_matches_bound(1, (DWORD)cpid, real_pid, host_pid)) continue;
    char *text = NULL;
    BSTR nm = NULL;
    if (SUCCEEDED(ch->get_CachedName(&nm)) && nm) {
      text = pt_wide_to_utf8_cap(nm, (int)SysStringLen(nm), 512);
      SysFreeString(nm);
    }
    if ((!text || !*text) && pt_current(gen) && GetTickCount64() < deadline_ms) {
      free(text);
      text = pt_read_uia_value(ch.p, 512, gen, deadline_ms);
    }
    if (text && *text) {
      out->siblings[out->sibling_count++] = text;
    } else {
      free(text);
    }
  }
}

static char *pt_read_focused_selection_if_safe(HWND target_top, DWORD real_pid, DWORD host_pid,
                                               int is_password_manager, int gen, ULONGLONG deadline_ms,
                                               int *prot_out) {
  if (prot_out) *prot_out = 0;
  if (is_password_manager || !target_top || comma_point_is_screen_locked() ||
      !pt_current(gen) || GetTickCount64() >= deadline_ms || !pt_ensure_uia()) {
    return NULL;
  }

  PtComPtr<IUIAutomationElement> live_el;
  pt_tls_uia.uia->GetFocusedElementBuildCache(pt_tls_uia.req, live_el.put());

  PtComPtr<IUIAutomationElement> saved_el;
  HWND saved_top = NULL;
  HWND saved_focus = NULL;
  DWORD saved_fpid = 0;
  FILETIME saved_fct = {0, 0};
  int saved_has_fct = 0;
  AcquireSRWLockShared(&pt_fg_lock);
  saved_top = pt_saved_fg.hwnd;
  saved_focus = pt_saved_fg.focus_hwnd;
  saved_fpid = pt_saved_fg.focus_pid;
  saved_fct = pt_saved_fg.focus_create_time;
  saved_has_fct = pt_saved_fg.has_focus_create_time;
  ReleaseSRWLockShared(&pt_fg_lock);

  if (saved_top == target_top && saved_focus && saved_has_fct && IsWindow(saved_focus)) {
    HWND root_now = GetAncestor(saved_focus, GA_ROOT);
    DWORD fpid_now = 0;
    GetWindowThreadProcessId(saved_focus, &fpid_now);
    if (pt_focus_belongs_to_window(root_now, target_top, fpid_now, real_pid, host_pid) &&
        fpid_now == saved_fpid) {
      FILETIME now_ct = {0, 0};
      if (pt_read_process_create_time(fpid_now, &now_ct) &&
          now_ct.dwLowDateTime == saved_fct.dwLowDateTime &&
          now_ct.dwHighDateTime == saved_fct.dwHighDateTime) {
        pt_tls_uia.uia->ElementFromHandleBuildCache(saved_focus, pt_tls_uia.req, saved_el.put());
      }
    }
  }

  char *sel = pt_pick_focus_selection_ops(&pt_com_uia_ops, live_el.p, saved_el.p,
                                          target_top, real_pid, host_pid, gen, deadline_ms, prot_out);
  if (comma_point_is_screen_locked()) {
    free(sel);
    if (prot_out) *prot_out = 1;
    return NULL;
  }
  return sel;
}

// ---- Exported C ABI (1:1 with point_stub.c / point_mac.m) ----

extern "C" {

int comma_point_is_screen_locked(void) {
  if (pt_system_locked()) {
    pt_revoke_session();
    return 1;
  }
  return InterlockedCompareExchange(&pt_session_locked, 0, 0) == 1 ? 1 : 0;
}

int comma_point_revoked(void) {
  LONG state = InterlockedCompareExchange(&pt_session_locked, 0, 0);
  int wts_ok = InterlockedCompareExchange(&pt_wts_registered, 0, 0) == 1 ? 1 : 0;
  int sys_locked = pt_system_locked();
  int revoked = pt_eval_revoked_state(state, wts_ok, sys_locked);
  if (revoked && state == 0) pt_revoke_session();
  return revoked;
}

int comma_point_request_permissions(void) {
  return 0;
}

void comma_point_drop_preview(void) {
  pt_reset_preview_state();
}

static SRWLOCK pt_fill_lock = SRWLOCK_INIT;
static volatile LONG pt_fill_seq = 0;
static PtFillTargetInfo pt_fill_target;

static void pt_clear_fill_target(void) {
  InterlockedIncrement(&pt_fill_seq);
  AcquireSRWLockExclusive(&pt_fill_lock);
  memset(&pt_fill_target, 0, sizeof(pt_fill_target));
  ReleaseSRWLockExclusive(&pt_fill_lock);
}

static void pt_save_fill_target_worker(const PtFillTargetInfo *info, IUIAutomationElement *el) {
  LONG seq = InterlockedIncrement(&pt_fill_seq);
  if (pt_tls_uia.fill_el) {
    pt_tls_uia.fill_el->Release();
    pt_tls_uia.fill_el = NULL;
  }
  pt_tls_uia.fill_seq = 0;
  if (!info || !el) {
    AcquireSRWLockExclusive(&pt_fill_lock);
    memset(&pt_fill_target, 0, sizeof(pt_fill_target));
    ReleaseSRWLockExclusive(&pt_fill_lock);
    return;
  }
  el->AddRef();
  pt_tls_uia.fill_el = el;
  pt_tls_uia.fill_seq = seq;
  AcquireSRWLockExclusive(&pt_fill_lock);
  pt_fill_target = *info;
  pt_fill_target.has_saved = 1;
  pt_fill_target.saved_seq = seq;
  ReleaseSRWLockExclusive(&pt_fill_lock);
}

static IUIAutomationElement *pt_worker_saved_fill_el(LONG expected_seq) {
  if (pt_tls_uia.fill_el && pt_tls_uia.fill_seq != expected_seq) {
    pt_tls_uia.fill_el->Release();
    pt_tls_uia.fill_el = NULL;
    pt_tls_uia.fill_seq = 0;
  }
  return (pt_tls_uia.fill_el && expected_seq != 0 && pt_tls_uia.fill_seq == expected_seq)
             ? pt_tls_uia.fill_el
             : NULL;
}

static int pt_query_process_integrity(DWORD pid, DWORD *out_il, int *out_uiaccess) {
  if (out_il) *out_il = 0;
  if (out_uiaccess) *out_uiaccess = 0;
  if (pid == 0) return 0;
  HANDLE hp = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!hp) return 0;
  HANDLE tok = NULL;
  int ok = OpenProcessToken(hp, TOKEN_QUERY, &tok) ? 1 : 0;
  CloseHandle(hp);
  if (!ok || !tok) return 0;
  DWORD need = 0;
  GetTokenInformation(tok, TokenIntegrityLevel, NULL, 0, &need);
  int got_il = 0;
  if (need > 0 && need <= 4096) {
    uint8_t *buf = (uint8_t *)malloc(need);
    if (buf) {
      if (GetTokenInformation(tok, TokenIntegrityLevel, buf, need, &need)) {
        TOKEN_MANDATORY_LABEL *tml = (TOKEN_MANDATORY_LABEL *)buf;
        if (tml->Label.Sid) {
          PUCHAR cnt = GetSidSubAuthorityCount(tml->Label.Sid);
          if (cnt && *cnt > 0) {
            PDWORD rid = GetSidSubAuthority(tml->Label.Sid, (DWORD)(*cnt - 1));
            if (rid) {
              if (out_il) *out_il = *rid;
              got_il = 1;
            }
          }
        }
      }
      free(buf);
    }
  }
  DWORD uia = 0;
  DWORD uia_len = sizeof(uia);
  int got_uia = GetTokenInformation(tok, TokenUIAccess, &uia, sizeof(uia), &uia_len) ? 1 : 0;
  if (got_uia && out_uiaccess) *out_uiaccess = uia ? 1 : 0;
  CloseHandle(tok);
  return (got_il && got_uia) ? 1 : 0;
}

static int pt_uipi_blocks_target(DWORD host_pid, DWORD real_pid) {
  static volatile LONG self_loaded = 0;
  static DWORD self_il = 0;
  static int self_uia = 0;
  if (InterlockedCompareExchange(&self_loaded, 0, 0) == 0) {
    DWORD il = 0;
    int uia = 0;
    if (!pt_query_process_integrity(GetCurrentProcessId(), &il, &uia)) {
      return 1; // Fail closed when own token integrity/UIAccess cannot be confirmed.
    }
    self_il = il;
    self_uia = uia;
    InterlockedExchange(&self_loaded, 1);
  }
  DWORD hil = 0;
  int huia = 0;
  int hok = pt_query_process_integrity(host_pid, &hil, &huia);
  if (pt_uipi_blocks_input(self_il, self_uia, hok, hil, huia)) return 1;
  if (real_pid != 0 && real_pid != host_pid) {
    DWORD ril = 0;
    int ruia = 0;
    int rok = pt_query_process_integrity(real_pid, &ril, &ruia);
    if (pt_uipi_blocks_input(self_il, self_uia, rok, ril, ruia)) return 1;
  }
  return 0;
}

static BOOL CALLBACK pt_enum_ime_candidate(HWND h, LPARAM lp) {
  int *found = (int *)lp;
  if (!IsWindowVisible(h) || IsIconic(h)) return TRUE;
  DWORD cloaked = 0;
  if (SUCCEEDED(DwmGetWindowAttribute(h, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) && cloaked != 0) {
    return TRUE;
  }
  RECT r = {0, 0, 0, 0};
  if (!GetWindowRect(h, &r) || r.right - r.left <= 1 || r.bottom - r.top <= 1) return TRUE;
  wchar_t cls[128];
  int n = GetClassNameW(h, cls, 128);
  if (n > 0) {
    cls[n < 128 ? n : 127] = L'\0';
    if (pt_is_ime_candidate_class(cls)) {
      *found = 1;
      return FALSE;
    }
  }
  return TRUE;
}

static int pt_ime_candidate_window_active(void) {
  int found = 0;
  EnumWindows(pt_enum_ime_candidate, (LPARAM)&found);
  return found;
}

static int pt_variant_bool(const VARIANT *v, int *out) {
  if (!v || v->vt != VT_BOOL) return 0;
  if (out) *out = (v->boolVal == VARIANT_TRUE) ? 1 : 0;
  return 1;
}

static int pt_variant_i4(const VARIANT *v, int *out) {
  if (!v) return 0;
  if (v->vt == VT_I4) {
    if (out) *out = (int)v->lVal;
    return 1;
  }
  if (v->vt == VT_INT) {
    if (out) *out = v->intVal;
    return 1;
  }
  return 0;
}

static int pt_read_runtime_id_from_safearray(SAFEARRAY *psa, PtRuntimeId *out) {
  if (out) memset(out, 0, sizeof(*out));
  if (!psa || !out) return 0;
  LONG lb = 0, ub = -1;
  if (FAILED(SafeArrayGetLBound(psa, 1, &lb)) || FAILED(SafeArrayGetUBound(psa, 1, &ub)) || ub < lb) {
    return 0;
  }
  LONG count = ub - lb + 1;
  if (count <= 0 || count > PT_MAX_RUNTIME_ID) return 0;
  int *data = NULL;
  if (FAILED(SafeArrayAccessData(psa, (void **)&data)) || !data) return 0;
  memcpy(out->ids, data, (size_t)count * sizeof(int));
  out->len = (int)count;
  SafeArrayUnaccessData(psa);
  return 1;
}

static int pt_read_runtime_id(IUIAutomationElement *el, int cached, PtRuntimeId *out) {
  if (out) memset(out, 0, sizeof(*out));
  if (!el || !out) return 0;
  if (cached) {
    VARIANT v;
    VariantInit(&v);
    if (SUCCEEDED(el->GetCachedPropertyValue(UIA_RuntimeIdPropertyId, &v))) {
      int ok = ((v.vt == (VT_ARRAY | VT_I4)) && v.parray)
                   ? pt_read_runtime_id_from_safearray(v.parray, out)
                   : 0;
      VariantClear(&v);
      if (ok) return 1;
    }
  }
  SAFEARRAY *psa = NULL;
  if (SUCCEEDED(el->GetRuntimeId(&psa)) && psa) {
    int ok = pt_read_runtime_id_from_safearray(psa, out);
    SafeArrayDestroy(psa);
    return ok;
  }
  return 0;
}

static int pt_read_win_editable_props(IUIAutomationElement *el, int cached,
                                      int prot, int win_only, int is_pw_mgr,
                                      PtWinEditableProps *out) {
  if (!out) return 0;
  memset(out, 0, sizeof(*out));
  out->protected_target = prot;
  out->window_only = win_only;
  out->is_password_manager = is_pw_mgr;
  if (!el || prot || win_only || is_pw_mgr) return 0;

  auto get_prop = [&](PROPERTYID pid, VARIANT *v) -> HRESULT {
    VariantInit(v);
    return cached ? el->GetCachedPropertyValue(pid, v) : el->GetCurrentPropertyValue(pid, v);
  };

  CONTROLTYPEID ct = 0;
  HRESULT hr_ct = cached ? el->get_CachedControlType(&ct) : el->get_CurrentControlType(&ct);
  if (FAILED(hr_ct)) return 0;
  out->ct = ct;

  VARIANT v;
  int b = 0;
  if (SUCCEEDED(get_prop(UIA_IsEnabledPropertyId, &v)) && pt_variant_bool(&v, &b)) {
    out->is_enabled = b;
  } else {
    out->props_incomplete = 1;
  }
  VariantClear(&v);
  if (SUCCEEDED(get_prop(UIA_IsKeyboardFocusablePropertyId, &v)) && pt_variant_bool(&v, &b)) {
    out->is_focusable = b;
  } else {
    out->props_incomplete = 1;
  }
  VariantClear(&v);
  if (SUCCEEDED(get_prop(UIA_IsValuePatternAvailablePropertyId, &v)) && pt_variant_bool(&v, &b)) {
    out->has_value_pattern = b;
  } else {
    out->props_incomplete = 1;
  }
  VariantClear(&v);
  if (out->has_value_pattern) {
    out->value_read_only = 1; // fail closed if IsReadOnly cannot be read
    if (SUCCEEDED(get_prop(UIA_ValueIsReadOnlyPropertyId, &v)) && pt_variant_bool(&v, &b)) {
      out->value_read_only = b;
    } else {
      out->props_incomplete = 1;
    }
    VariantClear(&v);
  }
  if (SUCCEEDED(get_prop(UIA_IsTextPatternAvailablePropertyId, &v)) && pt_variant_bool(&v, &b)) {
    out->has_text_pattern = b;
  } else {
    out->props_incomplete = 1;
  }
  VariantClear(&v);
  if (SUCCEEDED(get_prop(UIA_IsTextEditPatternAvailablePropertyId, &v)) && pt_variant_bool(&v, &b)) {
    out->has_text_edit = b;
  } else {
    out->props_incomplete = 1;
  }
  VariantClear(&v);
  int has_leg = 0;
  if (SUCCEEDED(get_prop(UIA_IsLegacyIAccessiblePatternAvailablePropertyId, &v)) && pt_variant_bool(&v, &b)) {
    has_leg = b;
  } else {
    out->props_incomplete = 1;
  }
  VariantClear(&v);
  if (has_leg) {
    int st_i = 0;
    if (SUCCEEDED(get_prop(UIA_LegacyIAccessibleStatePropertyId, &v)) && pt_variant_i4(&v, &st_i)) {
      out->has_legacy_state = 1;
      out->legacy_state = (DWORD)st_i;
    } else {
      out->props_incomplete = 1;
    }
    VariantClear(&v);
  }
  return 1;
}

static PtWinEditableSnapshot pt_capture_win_editable_snapshot(IUIAutomationElement *el,
                                                              int post_paste,
                                                              char **out_sel_utf8) {
  if (out_sel_utf8) *out_sel_utf8 = NULL;
  PtWinEditableSnapshot snap;
  memset(&snap, 0, sizeof(snap));
  if (!el) return snap;
  if (!post_paste && comma_point_revoked()) return snap;
  if (post_paste && comma_point_is_screen_locked()) return snap;

  PtComPtr<IUIAutomationValuePattern> vp;
  if (SUCCEEDED(el->GetCurrentPatternAs(UIA_ValuePatternId, __uuidof(IUIAutomationValuePattern), (void **)vp.put())) && vp) {
    BSTR bv = NULL;
    if (SUCCEEDED(vp->get_CurrentValue(&bv))) {
      UINT wlen = bv ? SysStringLen(bv) : 0;
      snap.has_value = 1;
      snap.value_len = (size_t)wlen;
      snap.value_hash = pt_fnv1a_64(bv ? (const void *)bv : (const void *)"", (size_t)wlen * sizeof(wchar_t));
      if (bv) SysFreeString(bv);
    }
  }

  PtComPtr<IUIAutomationTextPattern> tp;
  if (SUCCEEDED(el->GetCurrentPatternAs(UIA_TextPatternId, __uuidof(IUIAutomationTextPattern), (void **)tp.put())) && tp) {
    PtComPtr<IUIAutomationTextRange> doc;
    if (SUCCEEDED(tp->get_DocumentRange(doc.put())) && doc) {
      BSTR dtxt = NULL;
      if (SUCCEEDED(doc->GetText(65536, &dtxt))) {
        UINT dwlen = dtxt ? SysStringLen(dtxt) : 0;
        snap.has_doc_text = 1;
        snap.doc_text_truncated = (dwlen >= 65536) ? 1 : 0;
        snap.doc_text_len = (size_t)dwlen;
        snap.doc_text_hash = pt_fnv1a_64(dtxt ? (const void *)dtxt : (const void *)"", (size_t)dwlen * sizeof(wchar_t));
        if (dtxt) SysFreeString(dtxt);
      }
      if (snap.doc_text_truncated) {
        // Anchor tail hash strictly to Document End (NEVER caret) so caret movement never causes false mutation.
        PtComPtr<IUIAutomationTextRange> tail;
        if (SUCCEEDED(doc->Clone(tail.put())) && tail &&
            SUCCEEDED(tail->MoveEndpointByRange(TextPatternRangeEndpoint_Start, doc.p, TextPatternRangeEndpoint_End))) {
          int moved = 0;
          if (SUCCEEDED(tail->MoveEndpointByUnit(TextPatternRangeEndpoint_Start, TextUnit_Character, -256, &moved)) &&
              moved < 0) {
            BSTR ttxt = NULL;
            if (SUCCEEDED(tail->GetText(256, &ttxt))) {
              UINT twlen = ttxt ? SysStringLen(ttxt) : 0;
              snap.has_doc_tail = 1;
              snap.doc_tail_len = (size_t)twlen;
              snap.doc_tail_hash = pt_fnv1a_64(ttxt ? (const void *)ttxt : (const void *)"",
                                               (size_t)twlen * sizeof(wchar_t));
              if (ttxt) SysFreeString(ttxt);
            }
          }
        }
      }
    }
    PtComPtr<IUIAutomationTextRangeArray> ranges;
    if (SUCCEEDED(tp->GetSelection(ranges.put())) && ranges) {
      int n = 0;
      if (SUCCEEDED(ranges->get_Length(&n)) && n >= 1) {
        if (n > 1) {
          // Multi-range selection cannot be verified as a single contiguous replace/insert span.
          snap.has_sel_info = 1;
          snap.sel_range_count = n;
          snap.sel_truncated = 1;
          snap.sel_empty = 0;
        } else {
          PtComPtr<IUIAutomationTextRange> r0;
          if (SUCCEEDED(ranges->GetElement(0, r0.put())) && r0) {
            BSTR stxt = NULL;
            if (SUCCEEDED(r0->GetText(8192, &stxt))) {
              UINT swlen = stxt ? SysStringLen(stxt) : 0;
              snap.has_sel_info = 1;
              snap.sel_range_count = 1;
              snap.sel_empty = (swlen == 0) ? 1 : 0;
              snap.sel_len = (size_t)swlen;
              snap.sel_hash = pt_fnv1a_64(stxt ? (const void *)stxt : (const void *)"", (size_t)swlen * sizeof(wchar_t));
              if (swlen >= 8192) snap.sel_truncated = 1;
              if (stxt && swlen > 0 && !snap.sel_truncated) {
                int sel_lossless = 0;
                char *sel_u = pt_wide_to_utf8_checked(stxt, (int)swlen, 2048, &sel_lossless);
                if (!sel_lossless || !sel_u) {
                  snap.sel_truncated = 1;
                  free(sel_u);
                } else if (out_sel_utf8) {
                  *out_sel_utf8 = sel_u;
                } else {
                  free(sel_u);
                }
              }
              if (stxt) SysFreeString(stxt);
              if (doc && !snap.sel_truncated) {
                PtComPtr<IUIAutomationTextRange> pre;
                if (SUCCEEDED(doc->Clone(pre.put())) && pre &&
                    SUCCEEDED(pre->MoveEndpointByRange(TextPatternRangeEndpoint_End, r0.p, TextPatternRangeEndpoint_Start))) {
                  BSTR ptxt = NULL;
                  if (SUCCEEDED(pre->GetText(65536, &ptxt))) {
                    UINT pwlen = ptxt ? SysStringLen(ptxt) : 0;
                    if (ptxt) SysFreeString(ptxt);
                    if (pwlen < 65536) {
                      snap.has_sel_pos = 1;
                      snap.sel_start = (long long)pwlen;
                      snap.sel_end = (long long)pwlen + (long long)swlen;
                    }
                  }
                }
              }
              if (!snap.sel_empty && !snap.has_sel_pos) {
                snap.sel_truncated = 1;
              }
            }
          }
        }
      }
    }
  }

  if (!snap.has_value && !snap.has_doc_text) {
    PtComPtr<IUIAutomationLegacyIAccessiblePattern> lp;
    if (SUCCEEDED(el->GetCurrentPatternAs(UIA_LegacyIAccessiblePatternId, __uuidof(IUIAutomationLegacyIAccessiblePattern), (void **)lp.put())) && lp) {
      BSTR lv = NULL;
      if (SUCCEEDED(lp->get_CurrentValue(&lv))) {
        UINT wlen = lv ? SysStringLen(lv) : 0;
        snap.has_legacy_value = 1;
        snap.legacy_value_len = (size_t)wlen;
        snap.legacy_value_hash = pt_fnv1a_64(lv ? (const void *)lv : (const void *)"", (size_t)wlen * sizeof(wchar_t));
        if (lv) SysFreeString(lv);
      }
    }
  }

  snap.readable = (snap.has_value || snap.has_legacy_value || snap.has_doc_text ||
                   snap.has_doc_tail || snap.has_sel_info) ? 1 : 0;
  return snap;
}

void comma_point_end_session(void) {
  InterlockedExchange(&pt_session_locked, -1);
  pt_reset_preview_state();
  pt_reset_session_screen();
  pt_clear_saved_fg();
  pt_clear_fill_target();
}

void comma_point_begin_session(void) {
  int wts_ready = pt_ensure_wts_watch();
  pt_reset_preview_state();
  pt_reset_session_screen();
  pt_clear_fill_target();
  pt_save_external_fg();
  int locked = pt_eval_session_begin(wts_ready, pt_system_locked());
  InterlockedExchange(&pt_session_locked, locked);
}

void comma_point_bind_screen(int kind, int wid, double x, double y, double w, double h) {
  PtRect dip = {x, y, w, h};
  if (kind == 0) {
    AcquireSRWLockExclusive(&pt_screen_lock);
    memset(&pt_session_screen, 0, sizeof(pt_session_screen));
    pt_session_screen.overlay.bind_state = PT_BIND_FAILED;
    ReleaseSRWLockExclusive(&pt_screen_lock);
    if (!pt_rect_valid(dip)) return;
    PtMonInfo mons[32];
    size_t n = pt_snapshot_monitors(mons);
    HWND ov_hwnd = NULL;
    HMONITOR hint = NULL;
    RECT ov_client = {0, 0, 0, 0};
    int has_client = 0;
    if (wid > 0) {
      // Positive overlay slot MUST resolve to a live self-owned HWND with valid monitor & client area.
      ov_hwnd = pt_resolve_slot_hwnd(wid);
      if (!ov_hwnd) return;
      hint = MonitorFromWindow(ov_hwnd, MONITOR_DEFAULTTONULL);
      if (!hint) return;
      if (!pt_get_window_client_phys_rect(ov_hwnd, &ov_client)) return;
      has_client = 1;
    } else {
      POINT cur = {0, 0};
      if (GetCursorPos(&cur)) hint = MonitorFromPoint(cur, MONITOR_DEFAULTTONULL);
    }
    size_t idx = 0;
    int ok = pt_match_monitor_for_overlay(mons, n, dip, hint, &idx);
    if (ok && wid > 0 && mons[idx].mon != hint) ok = 0;
    if (!ok) return;
    AcquireSRWLockExclusive(&pt_screen_lock);
    memset(&pt_session_screen, 0, sizeof(pt_session_screen));
    pt_session_screen.overlay.bind_state = PT_BIND_OK;
    pt_session_screen.overlay.mon = mons[idx];
    pt_session_screen.overlay.has_overlay_client = has_client;
    pt_session_screen.overlay.overlay_dip = dip;
    if (has_client) pt_session_screen.overlay.overlay_client_phys = ov_client;
    pt_session_screen.overlay_wid = wid;
    pt_session_screen.overlay_hwnd = ov_hwnd;
    ReleaseSRWLockExclusive(&pt_screen_lock);
  } else if (kind == 1) {
    HWND pn_hwnd = pt_resolve_slot_hwnd(wid);
    HMONITOR pn_mon = pn_hwnd ? MonitorFromWindow(pn_hwnd, MONITOR_DEFAULTTONULL) : NULL;
    AcquireSRWLockExclusive(&pt_screen_lock);
    if (pn_hwnd && pn_mon) {
      pt_session_screen.panel_wid = wid;
      pt_session_screen.panel_hwnd = pn_hwnd;
    } else {
      pt_session_screen.panel_wid = 0;
      pt_session_screen.panel_hwnd = NULL;
    }
    ReleaseSRWLockExclusive(&pt_screen_lock);
  }
}

static void pt_revalidate_overlay_bind(PtOverlayBind *bind, HWND ov_hwnd) {
  if (!bind || bind->bind_state != PT_BIND_OK || !ov_hwnd) return;
  RECT live_client = {0, 0, 0, 0};
  HMONITOR live_mon = MonitorFromWindow(ov_hwnd, MONITOR_DEFAULTTONULL);
  if (!IsWindow(ov_hwnd) || !live_mon || live_mon != bind->mon.mon ||
      !pt_get_window_client_phys_rect(ov_hwnd, &live_client) ||
      !pt_rects_close_phys(bind->overlay_client_phys, live_client, 0)) {
    bind->bind_state = PT_BIND_FAILED;
  }
}

void comma_point_prepare_region(int gen, double x, double y, double w, double h) {
  PtMonInfo mons[32];
  size_t n = pt_snapshot_monitors(mons);
  PtOverlayBind bind;
  HWND ov_hwnd = NULL;
  memset(&bind, 0, sizeof(bind));
  AcquireSRWLockShared(&pt_screen_lock);
  bind = pt_session_screen.overlay;
  ov_hwnd = pt_session_screen.overlay_hwnd;
  ReleaseSRWLockShared(&pt_screen_lock);

  // Re-verify live overlay client bounds & monitor at submission time when an overlay HWND is bound.
  pt_revalidate_overlay_bind(&bind, ov_hwnd);

  PtRect drag_dip = {x, y, w, h};
  PtMonInfo resolved;
  memset(&resolved, 0, sizeof(resolved));
  RECT drag_phys = {0, 0, 0, 0};
  const char *err = NULL;
  int ok = pt_resolve_region_on_monitors(mons, n, &bind, drag_dip, &resolved, &drag_phys, &err);

  AcquireSRWLockExclusive(&pt_screen_lock);
  memset(&pt_pending_region, 0, sizeof(pt_pending_region));
  pt_pending_region.has_entry = 1;
  pt_pending_region.gen = gen;
  pt_pending_region.valid = ok;
  if (ok) {
    pt_pending_region.overlay = bind;
    pt_pending_region.overlay.bind_state = PT_BIND_OK;
    pt_pending_region.overlay.mon = resolved;
    pt_pending_region.drag_dip = drag_dip;
    pt_pending_region.drag_phys = drag_phys;
  } else {
    pt_pending_region.reason = err ? err : "bounds_invalid";
  }
  ReleaseSRWLockExclusive(&pt_screen_lock);
}

void comma_point_generation(int gen) {
  InterlockedExchange(&pt_generation, (LONG)gen);
}

int comma_point_cursor(double *out_x, double *out_y) {
  POINT pt = {0, 0};
  if (!GetCursorPos(&pt)) return 0;
  HMONITOR mon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
  double k = pt_monitor_scale(mon);
  if (k <= 0.0) k = 1.0;
  double dx = (double)pt.x / k;
  double dy = (double)pt.y / k;
  AcquireSRWLockExclusive(&pt_cursor_lock);
  pt_last_cursor.valid = 1;
  pt_last_cursor.dip_x = dx;
  pt_last_cursor.dip_y = dy;
  pt_last_cursor.phys_x = pt.x;
  pt_last_cursor.phys_y = pt.y;
  pt_last_cursor.mon = mon;
  pt_last_cursor.scale = k;
  ReleaseSRWLockExclusive(&pt_cursor_lock);
  if (out_x) *out_x = dx;
  if (out_y) *out_y = dy;
  return 1;
}

static char *pt_read_at(int gen, double x, double y, int mode, int ep, unsigned int ew,
                        double bx, double by, double bw, double bh, long long *len, bool physical) {
  if (len) *len = 0;
  if (!pt_read_entry_allowed(mode, pt_current(gen), pt_session_active())) return NULL;
  if (mode != 0) pt_clear_fill_target();

  POINT phys_pt = {0, 0};
  HMONITOR mon = NULL;
  double scale = 1.0;
  auto resolve = physical ? pt_resolve_physical_point : pt_resolve_point;
  if (!resolve(x, y, &phys_pt, &mon, &scale) || scale <= 0.0) return NULL;

  PtTopWin win;
  if (!pt_find_top_window_at(phys_pt, &win)) return NULL;
  if (mode != 0 && ((int)win.real_pid != ep || win.wid != ew)) return NULL;

  PtRect win_dip = {
      (double)win.phys_rect.left / scale,
      (double)win.phys_rect.top / scale,
      (double)(win.phys_rect.right - win.phys_rect.left) / scale,
      (double)(win.phys_rect.bottom - win.phys_rect.top) / scale,
  };
  if (!pt_rect_valid(win_dip)) return NULL;

  if (win.is_password_manager) {
    if (mode != 0 || !pt_current(gen)) return NULL;
    char *icon_b64 = pt_get_or_load_icon_b64(win.bundle_id, win.exe_path);
    PtBuf b;
    pt_buf_init(&b);
    pt_buf_puts(&b, "{\"pid\":");
    pt_json_i64(&b, (long long)win.real_pid);
    pt_buf_puts(&b, ",\"window_id\":");
    pt_json_i64(&b, (long long)win.wid);
    pt_buf_puts(&b, ",\"bundle_id\":");
    pt_json_str(&b, win.bundle_id);
    pt_buf_puts(&b, ",\"app_name\":");
    pt_json_str(&b, win.app_name);
    pt_buf_puts(&b, ",\"summary\":\"\",\"window_only\":false,\"protected\":true,\"bounds\":");
    pt_json_bounds(&b, win_dip);
    pt_buf_puts(&b, ",\"icon\":");
    pt_json_str(&b, icon_b64 ? icon_b64 : "");
    pt_buf_putc(&b, '}');
    free(icon_b64);
    if (b.oom || !b.data || !pt_current(gen)) {
      pt_buf_free(&b);
      return NULL;
    }
    if (len) *len = (long long)b.len;
    return b.data;
  }

  if (mode == 0) pt_maybe_wake_uia(win.content_hwnd, win.real_pid, win.is_password_manager);

  // Best-effort traversal deadline (individual COM RPCs are bounded by IUIAutomation2 timeouts).
  ULONGLONG deadline_ms = GetTickCount64() + (mode != 0 ? 180ULL : 70ULL);
  PtPoint pt_dip = {(double)phys_pt.x / scale, (double)phys_pt.y / scale};
  PtHitResult hit;
  int hit_rc = pt_uia_hit_window(win.content_hwnd, win.hwnd, win.real_pid, win.host_pid,
                                 pt_dip, scale, gen, mode != 0, deadline_ms, &hit);

  if (hit_rc == PT_HIT_TIMEOUT) {
    // Distinguish transient UIA timeout from confirmed-empty self-drawn window: leave target
    // unselectable until next hover instead of presenting a clickable window_only preview.
    pt_hit_result_free(&pt_com_uia_ops, &hit);
    return NULL;
  }

  int is_protected = (hit_rc < 0) || comma_point_revoked();
  PtClimbState climb = {1, 0, {0, 0, 0, 0}};
  int block_idx = -1;
  int parent_idx = -1;
  int editable_idx = -1;
  int editable_blocked = 0;
  const char *block_role = "";

  if (!is_protected && hit_rc > 0 && hit.depth > 0) {
    // Walk leaf -> root along the in-memory chain (identical semantics to point_mac.m pt_climb_element_ex).
    for (int step = 0; step < hit.depth; ++step) {
      int idx = hit.depth - 1 - step;
      const PtUiaNode *n = &hit.chain[idx];
      const char *role = pt_uia_role_name(n->ct, n->dip_rect.h);
      if (strcmp(role, "AXWindow") == 0 && step > 0) break;
      if (climb.climbing) {
        if (pt_eval_climb_step(step, role, n->has_rect, n->dip_rect, win_dip, pt_dip, &climb)) {
          block_idx = idx;
          parent_idx = idx > 0 ? idx - 1 : -1;
          block_role = role;
        }
      }
      if (mode == 1 && editable_idx < 0 && !editable_blocked && !win.is_password_manager) {
        if (GetTickCount64() >= deadline_ms) {
          editable_blocked = 1;
        } else {
          PtWinEditableProps eprops;
          int eok = pt_read_win_editable_props((IUIAutomationElement *)n->el, 0, 0, 0,
                                               win.is_password_manager, &eprops);
          PtFocusNodeRole nrole = pt_classify_win_focus_node(eok, &eprops);
          if (nrole == PT_NODE_EDITABLE_TARGET) {
            editable_idx = idx;
          } else if (nrole == PT_NODE_OPAQUE_BOUNDARY) {
            editable_blocked = 1;
          }
        }
      }
      if (!climb.climbing && (mode != 1 || editable_idx >= 0 || editable_blocked)) break;
    }
  } else if (is_protected && hit.depth > 0 && hit.chain[0].has_rect) {
    PtRect clipped = {0, 0, 0, 0};
    if (pt_rect_intersect(hit.chain[0].dip_rect, win_dip, &clipped)) {
      climb.has_bounds = 1;
      climb.bounds = clipped;
    }
  }

  int local = !is_protected && block_idx >= 0 && climb.has_bounds &&
              block_role[0] != '\0' && strcmp(block_role, "AXWindow") != 0;
  PtRect rect = (local || (is_protected && climb.has_bounds)) ? climb.bounds : win_dip;

  char *out_json = NULL;
  if (mode == 0 && pt_current(gen) && !comma_point_is_screen_locked()) {
    char *summary = NULL;
    if (local && block_idx >= 0) {
      if (hit.chain[block_idx].name && *hit.chain[block_idx].name) {
        size_t sl = pt_utf8_truncate_len(hit.chain[block_idx].name, strlen(hit.chain[block_idx].name), 120);
        summary = (char *)malloc(sl + 1);
        if (summary) {
          memcpy(summary, hit.chain[block_idx].name, sl);
          summary[sl] = '\0';
        }
      }
      if (!summary || !*summary) {
        free(summary);
        summary = pt_read_uia_value((IUIAutomationElement *)hit.chain[block_idx].el, 120, gen, deadline_ms);
      }
    }
    const char *final_summary = "";
    if (is_protected) {
      final_summary = "";
    } else if (local) {
      final_summary = (summary && *summary) ? summary : block_role;
    } else {
      final_summary = win.title[0] ? win.title : win.app_name;
    }
    char *icon_b64 = pt_get_or_load_icon_b64(win.bundle_id, win.exe_path);
    PtBuf b;
    pt_buf_init(&b);
    pt_buf_puts(&b, "{\"pid\":");
    pt_json_i64(&b, (long long)win.real_pid);
    pt_buf_puts(&b, ",\"window_id\":");
    pt_json_i64(&b, (long long)win.wid);
    pt_buf_puts(&b, ",\"bundle_id\":");
    pt_json_str(&b, win.bundle_id);
    pt_buf_puts(&b, ",\"app_name\":");
    pt_json_str(&b, win.app_name);
    pt_buf_puts(&b, ",\"summary\":");
    pt_json_str(&b, final_summary);
    pt_buf_puts(&b, ",\"window_only\":");
    pt_buf_puts(&b, (is_protected || local) ? "false" : "true");
    pt_buf_puts(&b, ",\"protected\":");
    pt_buf_puts(&b, is_protected ? "true" : "false");
    pt_buf_puts(&b, ",\"bounds\":");
    pt_json_bounds(&b, rect);
    pt_buf_puts(&b, ",\"icon\":");
    pt_json_str(&b, icon_b64 ? icon_b64 : "");
    pt_buf_putc(&b, '}');
    free(summary);
    free(icon_b64);
    if (!b.oom && b.data) {
      out_json = b.data;
      if (len) *len = (long long)b.len;
    } else {
      pt_buf_free(&b);
    }
  } else if (mode != 0 && !is_protected && local == (mode == 1) &&
             pt_same_rect(PtRect{bx, by, bw, bh}, rect) && pt_current(gen)) {
    PtPickPayload pay;
    memset(&pay, 0, sizeof(pay));
    pay.bundle_id = _strdup(win.bundle_id);
    pay.app_name = _strdup(win.app_name);
    pay.window_title = _strdup(win.title[0] ? win.title : win.app_name);
    pay.bounds = rect;
    int abort_pick = 0;

    int pick_editable = 0;
    int pick_has_sel = 0;
    PtFillTargetInfo pending_fill;
    memset(&pending_fill, 0, sizeof(pending_fill));
    IUIAutomationElement *pending_fill_el = NULL;

    if (local && block_idx >= 0) {
      pay.target_role = _strdup(block_role);
      pay.has_role = 1;
      if (hit.chain[block_idx].name && *hit.chain[block_idx].name) {
        pay.target_title = _strdup(hit.chain[block_idx].name);
        pay.has_title = 1;
      }
      IUIAutomationElement *block_el = (IUIAutomationElement *)hit.chain[block_idx].el;
      pay.target_value = pt_read_uia_value(block_el, 4096, gen, deadline_ms);
      if (pay.target_value && *pay.target_value) pay.has_value = 1;
      IUIAutomationElement *leaf_el = (IUIAutomationElement *)hit.chain[hit.depth - 1].el;
      pay.target_selected = pt_read_uia_selection(leaf_el, 2048, gen, deadline_ms);
      if ((!pay.target_selected || !*pay.target_selected) && block_el != leaf_el) {
        free(pay.target_selected);
        pay.target_selected = pt_read_uia_selection(block_el, 2048, gen, deadline_ms);
      }
      if (pay.target_selected && *pay.target_selected) pay.has_selected = 1;
      if (parent_idx >= 0) {
        pt_collect_uia_siblings(block_el, (IUIAutomationElement *)hit.chain[parent_idx].el,
                                win.real_pid, win.host_pid, gen, deadline_ms, &pay);
      }
      if (editable_idx >= 0 && !win.is_password_manager && !pt_uipi_blocks_target(win.host_pid, win.real_pid) &&
          hit.chain[editable_idx].has_rect && pt_focused_bounds_matches_target(hit.chain[editable_idx].dip_rect, rect)) {
        MONITORINFO pick_mi;
        memset(&pick_mi, 0, sizeof(pick_mi));
        pick_mi.cbSize = sizeof(pick_mi);
        int have_pick_mon = (mon && GetMonitorInfoW(mon, &pick_mi)) ? 1 : 0;
        IUIAutomationElement *ed_el = (IUIAutomationElement *)hit.chain[editable_idx].el;
        PtRuntimeId ed_rid;
        int have_rid = pt_read_runtime_id(ed_el, 0, &ed_rid) && ed_rid.len > 0;
        char *ed_sel_utf8 = NULL;
        PtWinEditableSnapshot pick_snap = (have_pick_mon && have_rid)
                                              ? pt_capture_win_editable_snapshot(ed_el, 0, &ed_sel_utf8)
                                              : PtWinEditableSnapshot{};
        if (have_pick_mon && have_rid && pick_snap.readable) {
          // Single editable snapshot is the sole source of truth for fill mode and selected_text.
          pt_apply_editable_pick_decision(&pick_snap, &ed_sel_utf8, &pay.target_selected,
                                          &pay.has_selected, &pick_editable, &pick_has_sel);
          if (pick_editable) {
            pending_fill.hwnd = win.hwnd;
            pending_fill.content_hwnd = win.content_hwnd;
            pending_fill.wid = win.wid;
            pending_fill.real_pid = win.real_pid;
            pending_fill.host_pid = win.host_pid;
            pending_fill.real_create_time = win.real_create_time;
            pending_fill.host_create_time = win.host_create_time;
            pending_fill.has_real_ct = win.has_real_create_time;
            pending_fill.has_host_ct = win.has_host_create_time;
            pending_fill.mon = mon;
            pending_fill.mon_rc = pick_mi.rcMonitor;
            pending_fill.scale = scale;
            pending_fill.bounds_dip = rect;
            pending_fill.saved_rid = ed_rid;
            pending_fill.had_selection = pick_has_sel;
            pending_fill.pick_snap = pick_snap;
            pending_fill_el = ed_el;
          }
        }
        free(ed_sel_utf8);
      }
    } else {
      int focused_prot = 0;
      char *sel = pt_read_focused_selection_if_safe(win.hwnd, win.real_pid, win.host_pid, win.is_password_manager,
                                                    gen, deadline_ms, &focused_prot);
      if (focused_prot) {
        free(sel);
        abort_pick = 1;
      } else if (sel && *sel) {
        pay.target_selected = sel;
        pay.has_selected = 1;
      } else {
        free(sel);
      }
    }

    if (!abort_pick && pt_current(gen) && pt_session_active()) {
      char *shot_b64 = NULL;
      MONITORINFO click_mi;
      memset(&click_mi, 0, sizeof(click_mi));
      click_mi.cbSize = sizeof(click_mi);
      int have_mon_rc = mon && GetMonitorInfoW(mon, &click_mi);
      if (!win.is_password_manager && have_mon_rc && pt_session_active() && pt_ensure_uia()) {
        if (local && block_idx >= 0) {
          RECT crop_phys = {
              (LONG)floor(rect.x * scale),
              (LONG)floor(rect.y * scale),
              (LONG)ceil((rect.x + rect.w) * scale),
              (LONG)ceil((rect.y + rect.h) * scale),
          };
          RECT clipped_phys = {0, 0, 0, 0};
          HWND req_hwnds[PT_MAX_REQUIRED_CHILD_HWNDS];
          size_t req_count = 0;
          if (pt_visible_click_crop_phys(win.phys_rect, click_mi.rcMonitor, crop_phys, &clipped_phys) &&
              !pt_check_region_occlusion(win.hwnd, clipped_phys, NULL) &&
              pt_check_embedded_children_safe(win.hwnd, win.content_hwnd, win.real_pid, win.host_pid,
                                              win.exe_path, win.host_exe_path, clipped_phys,
                                              req_hwnds, PT_MAX_REQUIRED_CHILD_HWNDS, &req_count,
                                              NULL, NULL)) {
            PtRect final_crop_dip = {
                (double)clipped_phys.left / scale,
                (double)clipped_phys.top / scale,
                (double)(clipped_phys.right - clipped_phys.left) / scale,
                (double)(clipped_phys.bottom - clipped_phys.top) / scale,
            };
            int subtree_prot = 0;
            int region_prot = 0;
            ULONGLONG safe_deadline = GetTickCount64() + 800ULL;
            if (pt_verify_safe_subtree_ops(&pt_com_uia_ops, hit.chain[block_idx].el, final_crop_dip, scale,
                                           win.real_pid, win.host_pid, gen, safe_deadline, 4096,
                                           PT_MAX_DIRECT_CHILDREN, NULL, NULL, 0, &subtree_prot, NULL) &&
                !subtree_prot &&
                pt_verify_safe_window_region_ops(&pt_com_uia_ops, win.hwnd, req_hwnds, req_count,
                                                 win.real_pid, win.host_pid, final_crop_dip, scale, gen,
                                                 safe_deadline, 4096, PT_MAX_DIRECT_CHILDREN,
                                                 &region_prot, NULL) &&
                !region_prot && pt_current(gen) && pt_session_active()) {
              shot_b64 = pt_wgc_crop_window_png_b64(&win, clipped_phys, win_dip, final_crop_dip,
                                                    mon, click_mi.rcMonitor, scale, 1, pt_dip, rect, gen, NULL);
            }
          }
        } else if (!local) {
          // Window-only click: 640x480 DIP focus crop clamped strictly inside the visible on-screen window area.
          RECT vis_win_phys = {0, 0, 0, 0};
          PtRect focus_dip = {0, 0, 0, 0};
          if (pt_phys_rects_intersect(win.phys_rect, click_mi.rcMonitor, &vis_win_phys)) {
            PtRect vis_win_dip = {
                (double)vis_win_phys.left / scale,
                (double)vis_win_phys.top / scale,
                (double)(vis_win_phys.right - vis_win_phys.left) / scale,
                (double)(vis_win_phys.bottom - vis_win_phys.top) / scale,
            };
            if (pt_click_focus_bounds(pt_dip, vis_win_dip, &focus_dip, 640.0, 480.0)) {
              RECT crop_phys = {
                  (LONG)floor(focus_dip.x * scale),
                  (LONG)floor(focus_dip.y * scale),
                  (LONG)ceil((focus_dip.x + focus_dip.w) * scale),
                  (LONG)ceil((focus_dip.y + focus_dip.h) * scale),
              };
              RECT clipped_phys = {0, 0, 0, 0};
              HWND req_hwnds[PT_MAX_REQUIRED_CHILD_HWNDS];
              size_t req_count = 0;
              if (pt_visible_click_crop_phys(vis_win_phys, click_mi.rcMonitor, crop_phys, &clipped_phys) &&
                  !pt_check_region_occlusion(win.hwnd, clipped_phys, NULL) &&
                  pt_check_embedded_children_safe(win.hwnd, win.content_hwnd, win.real_pid, win.host_pid,
                                                  win.exe_path, win.host_exe_path, clipped_phys,
                                                  req_hwnds, PT_MAX_REQUIRED_CHILD_HWNDS, &req_count,
                                                  NULL, NULL)) {
                PtRect final_crop_dip = {
                    (double)clipped_phys.left / scale,
                    (double)clipped_phys.top / scale,
                    (double)(clipped_phys.right - clipped_phys.left) / scale,
                    (double)(clipped_phys.bottom - clipped_phys.top) / scale,
                };
                int region_prot = 0;
                ULONGLONG safe_deadline = GetTickCount64() + 800ULL;
                if (pt_verify_safe_window_region_ops(&pt_com_uia_ops, win.hwnd, req_hwnds, req_count,
                                                     win.real_pid, win.host_pid, final_crop_dip, scale, gen,
                                                     safe_deadline, 4096, PT_MAX_DIRECT_CHILDREN,
                                                     &region_prot, NULL) &&
                    !region_prot && pt_current(gen) && pt_session_active()) {
                  shot_b64 = pt_wgc_crop_window_png_b64(&win, clipped_phys, win_dip, final_crop_dip,
                                                        mon, click_mi.rcMonitor, scale, 0, pt_dip, final_crop_dip, gen, NULL);
                }
              }
            }
          }
        }
      }
      if (pt_read_entry_allowed(mode, pt_current(gen), pt_session_active())) {
        out_json = pt_encode_pick_limited_checked(&pay, &pick_editable, &pick_has_sel, shot_b64, len);
      }
      if (out_json && pick_editable && pending_fill_el &&
          pt_read_entry_allowed(mode, pt_current(gen), pt_session_active())) {
        pending_fill.had_selection = (pick_has_sel && pay.has_selected) ? 1 : 0;
        pt_save_fill_target_worker(&pending_fill, pending_fill_el);
      } else {
        pt_clear_fill_target();
      }
      free(shot_b64);
    } else {
      pt_clear_fill_target();
    }
    pt_pick_payload_free(&pay);
  }

  pt_hit_result_free(&pt_com_uia_ops, &hit);
  pt_finalize_read_output(mode, pt_current(gen), pt_session_active(), &out_json, len);
  if (mode != 0 && !out_json) pt_clear_fill_target();
  return out_json;
}

char *comma_point_read(int gen, double x, double y, int mode, int ep, unsigned int ew,
                       double bx, double by, double bw, double bh, long long *len) {
  return pt_read_at(gen, x, y, mode, ep, ew, bx, by, bw, bh, len, false);
}

char *comma_point_read_physical(int gen, double x, double y, int mode, int ep, unsigned int ew,
                                double bx, double by, double bw, double bh, long long *len) {
  return pt_read_at(gen, x, y, mode, ep, ew, bx, by, bw, bh, len, true);
}

// Only local and logical selections use the DIP overlay binding.
static const char *pt_resolve_logical_region(int gen, PtRect drag_dip, PtMonInfo *resolved_mon, RECT *drag_phys) {
  PtMonInfo mons[32];
  size_t mon_count = pt_snapshot_monitors(mons);
  int use_prepared = 0;
  int prepared_valid = 0;
  PtOverlayBind prepared_bind;
  RECT prepared_phys = {0, 0, 0, 0};
  const char *prepared_reason = NULL;
  PtOverlayBind session_bind;
  HWND session_ov_hwnd = NULL;
  memset(&prepared_bind, 0, sizeof(prepared_bind));
  memset(&session_bind, 0, sizeof(session_bind));

  AcquireSRWLockShared(&pt_screen_lock);
  if (pt_pending_region.has_entry && pt_pending_region.gen == gen) {
    use_prepared = 1;
    prepared_valid = pt_pending_region.valid;
    if (prepared_valid) {
      prepared_bind = pt_pending_region.overlay;
      prepared_phys = pt_pending_region.drag_phys;
    } else {
      prepared_reason = pt_pending_region.reason;
    }
  }
  session_bind = pt_session_screen.overlay;
  session_ov_hwnd = pt_session_screen.overlay_hwnd;
  ReleaseSRWLockShared(&pt_screen_lock);

  if (use_prepared && !prepared_valid) {
    return prepared_reason ? prepared_reason : "bounds_invalid";
  }
  if (!use_prepared) {
    pt_revalidate_overlay_bind(&session_bind, session_ov_hwnd);
  }

  const char *res_err = NULL;
  const PtOverlayBind *active_bind = use_prepared ? &prepared_bind : &session_bind;
  if (!pt_resolve_region_on_monitors(mons, mon_count, active_bind, drag_dip,
                                     resolved_mon, drag_phys, &res_err)) {
    return res_err ? res_err : "bounds_invalid";
  }
  if (use_prepared && !pt_rects_close_phys(prepared_phys, *drag_phys, 0)) {
    return "target_changed";
  }
  return NULL;
}

static char *pt_read_region(int gen, unsigned int expected, double rx, double ry, double rw, double rh,
                            long long *len, bool physical) {
  if (len) *len = 0;
  pt_clear_fill_target();
  if (comma_point_revoked()) return pt_encode_region_abort_json(0, "locked", len);
  if (!pt_current(gen)) return NULL;
  if (!pt_session_active()) return pt_encode_region_abort_json(0, "session_closed", len);
  if (!isfinite(rx) || !isfinite(ry) || !isfinite(rw) || !isfinite(rh) || rw < 12.0 || rh < 12.0) {
    return pt_encode_region_abort_json(0, "bounds_invalid", len);
  }

  PtMonInfo resolved_mon = {};
  RECT drag_phys = {};
  POINT phys_center = {};
  if (physical) {
    if (!pt_resolve_physical_region(rx, ry, rw, rh, &resolved_mon, &drag_phys, &phys_center)) {
      return pt_encode_region_abort_json(0, "bounds_invalid", len);
    }
  } else {
    const char *err = pt_resolve_logical_region(gen, PtRect{rx, ry, rw, rh}, &resolved_mon, &drag_phys);
    if (err) return pt_encode_region_abort_json(0, err, len);
    phys_center = POINT{(drag_phys.left + drag_phys.right) / 2, (drag_phys.top + drag_phys.bottom) / 2};
  }
  HMONITOR mon = resolved_mon.mon;
  double scale = resolved_mon.scale;

  PtTopWin win;
  if (!pt_find_top_window_at(phys_center, &win)) {
    return pt_encode_region_abort_json(0, "no_window", len);
  }
  if (expected != 0 && win.wid != expected) {
    return pt_encode_region_abort_json(0, "target_changed", len);
  }
  if (win.is_password_manager) {
    return pt_encode_region_abort_json(1, "password_manager", len);
  }

  PtRect win_dip = {
      (double)win.phys_rect.left / scale,
      (double)win.phys_rect.top / scale,
      (double)(win.phys_rect.right - win.phys_rect.left) / scale,
      (double)(win.phys_rect.bottom - win.phys_rect.top) / scale,
  };
  PtRect drag_phys_dip = {
      (double)drag_phys.left / scale,
      (double)drag_phys.top / scale,
      (double)(drag_phys.right - drag_phys.left) / scale,
      (double)(drag_phys.bottom - drag_phys.top) / scale,
  };
  PtRect clipped_check = {0, 0, 0, 0};
  if (!pt_clip_region_bounds(drag_phys_dip, win_dip, &clipped_check)) {
    return pt_encode_region_abort_json(0, "bounds_invalid", len);
  }

  RECT clipped_phys = {0, 0, 0, 0};
  if (!pt_phys_rects_intersect(drag_phys, win.phys_rect, &clipped_phys)) {
    return pt_encode_region_abort_json(0, "bounds_invalid", len);
  }
  // Use ONE unified final physical rect for UIA, occlusion, embedded children, and pixel copy.
  PtRect clipped_dip = {
      (double)clipped_phys.left / scale,
      (double)clipped_phys.top / scale,
      (double)(clipped_phys.right - clipped_phys.left) / scale,
      (double)(clipped_phys.bottom - clipped_phys.top) / scale,
  };
  if (clipped_dip.w < 12.0 || clipped_dip.h < 12.0) {
    return pt_encode_region_abort_json(0, "bounds_invalid", len);
  }

  int occ_prot = 0;
  if (pt_check_region_occlusion(win.hwnd, clipped_phys, &occ_prot)) {
    return pt_encode_region_abort_json(occ_prot, occ_prot ? "password_manager" : "occluded", len);
  }

  HWND req_hwnds[PT_MAX_REQUIRED_CHILD_HWNDS];
  size_t req_count = 0;
  int child_prot = 0;
  const char *child_reason = NULL;
  if (!pt_check_embedded_children_safe(win.hwnd, win.content_hwnd, win.real_pid, win.host_pid,
                                       win.exe_path, win.host_exe_path, clipped_phys,
                                       req_hwnds, PT_MAX_REQUIRED_CHILD_HWNDS, &req_count,
                                       &child_prot, &child_reason)) {
    return pt_encode_region_abort_json(child_prot, child_reason ? child_reason : "ax_protected", len);
  }

  if (!pt_ensure_uia()) {
    return pt_encode_region_abort_json(1, "ax_window_missing", len);
  }
  pt_maybe_wake_uia(win.content_hwnd, win.real_pid, win.is_password_manager);

  int region_prot = 0;
  const char *abort_reason = NULL;
  ULONGLONG safe_deadline = GetTickCount64() + 1000ULL;
  int safe = pt_verify_safe_window_region_ops(&pt_com_uia_ops, win.hwnd, req_hwnds, req_count,
                                              win.real_pid, win.host_pid, clipped_dip, scale, gen,
                                              safe_deadline, 4096, PT_MAX_DIRECT_CHILDREN,
                                              &region_prot, &abort_reason);
  if (comma_point_revoked()) {
    return pt_encode_region_abort_json(0, "locked", len);
  }
  if (!pt_current(gen)) return NULL;
  if (!pt_session_active()) return pt_encode_region_abort_json(0, "session_closed", len);
  if (!safe) {
    return pt_encode_region_abort_json(region_prot, abort_reason ? abort_reason : "ax_protected", len);
  }

  const char *crop_reason = NULL;
  PtPoint zero_pt = {0.0, 0.0};
  char *png_b64 = pt_wgc_crop_window_png_b64(&win, clipped_phys, win_dip, clipped_dip,
                                             mon, resolved_mon.rc_phys, scale, 0, zero_pt, clipped_dip, gen, &crop_reason);
  if (comma_point_revoked()) {
    free(png_b64);
    return pt_encode_region_abort_json(0, "locked", len);
  }
  if (!pt_current(gen)) {
    free(png_b64);
    return NULL;
  }
  if (!pt_session_active()) {
    free(png_b64);
    return pt_encode_region_abort_json(0, "session_closed", len);
  }
  if (!png_b64 || !*png_b64) {
    free(png_b64);
    const char *final_reason = crop_reason ? crop_reason : "crop_failed";
    int prot = (strcmp(final_reason, "password_manager") == 0 ||
                strcmp(final_reason, "ax_protected") == 0) ? 1 : 0;
    return pt_encode_region_abort_json(prot, final_reason, len);
  }

  char *icon_b64 = pt_get_or_load_icon_b64(win.bundle_id, win.exe_path);
  if (comma_point_revoked()) {
    free(png_b64);
    free(icon_b64);
    return pt_encode_region_abort_json(0, "locked", len);
  }
  if (!pt_current(gen) || !pt_session_active()) {
    free(png_b64);
    free(icon_b64);
    if (!pt_current(gen)) return NULL;
    return pt_encode_region_abort_json(0, "session_closed", len);
  }
  char *out = pt_encode_region_ok_json(win.wid, win.bundle_id, win.app_name, win.title,
                                       clipped_dip, png_b64, icon_b64 ? icon_b64 : "", len);
  free(png_b64);
  free(icon_b64);
  if (out && (!pt_current(gen) || !pt_session_active())) {
    free(out);
    if (len) *len = 0;
    if (comma_point_revoked()) return pt_encode_region_abort_json(0, "locked", len);
    return NULL;
  }
  return out;
}

char *comma_point_read_region(int gen, unsigned int expected, double rx, double ry, double rw, double rh, long long *len) {
  return pt_read_region(gen, expected, rx, ry, rw, rh, len, false);
}

char *comma_point_read_region_physical(int gen, unsigned int expected, double rx, double ry, double rw, double rh, long long *len) {
  return pt_read_region(gen, expected, rx, ry, rw, rh, len, true);
}

// ---- Production Win32 PtFillOps implementation (clipboard, UIA validation/refocus, SendInput Ctrl+V) ----

static SRWLOCK pt_clip_restore_lock = SRWLOCK_INIT;
static int pt_last_restore_valid = 0;
static DWORD pt_last_restore_seq = 0;

static PtWinClipFormats pt_get_win_clip_formats(void) {
  static SRWLOCK fmt_lock = SRWLOCK_INIT;
  static PtWinClipFormats f = {0, 0, 0, 0};
  AcquireSRWLockExclusive(&fmt_lock);
  if (f.comma_restore == 0) f.comma_restore = RegisterClipboardFormatW(L"surf.comma.proactivity.clipboard-restore");
  if (f.exclude_monitor == 0) f.exclude_monitor = RegisterClipboardFormatW(L"ExcludeClipboardContentFromMonitorProcessing");
  if (f.can_history == 0) f.can_history = RegisterClipboardFormatW(L"CanIncludeInClipboardHistory");
  if (f.can_cloud == 0) f.can_cloud = RegisterClipboardFormatW(L"CanUploadClipboardToCloudClipboard");
  PtWinClipFormats copy = f;
  ReleaseSRWLockExclusive(&fmt_lock);
  return copy;
}

static int pt_win32_clip_open(void *, HWND owner) {
  if (!owner || !IsWindow(owner)) return 0;
  for (int i = 0; i < 10; ++i) {
    if (OpenClipboard(owner)) return 1;
    Sleep(10);
  }
  return 0;
}

static void pt_win32_clip_close(void *) {
  CloseClipboard();
}

static DWORD pt_win32_clip_seq(void *) {
  return GetClipboardSequenceNumber();
}

static int pt_win32_clip_empty(void *) {
  return EmptyClipboard() ? 1 : 0;
}

static UINT pt_win32_clip_enum(void *, UINT prev, DWORD *out_err) {
  SetLastError(ERROR_SUCCESS);
  UINT next = EnumClipboardFormats(prev);
  if (out_err) *out_err = (next == 0) ? GetLastError() : ERROR_SUCCESS;
  return next;
}

static int pt_win32_clip_get_name(void *, UINT fmt, char *out_utf8, size_t cap) {
  if (!out_utf8 || cap < 2) return 0;
  out_utf8[0] = '\0';
  wchar_t wname[256];
  int n = GetClipboardFormatNameW(fmt, wname, 256);
  if (n <= 0 || n >= 255) return 0;
  wname[n] = L'\0';
  int lossless = 0;
  char *u = pt_wide_to_utf8_checked(wname, n, cap - 1, &lossless);
  if (!u || !*u || !lossless) {
    free(u);
    return 0;
  }
  snprintf(out_utf8, cap, "%s", u);
  free(u);
  return 1;
}

static int pt_win32_clip_read_bytes(void *, UINT fmt, size_t max_bytes,
                                    uint8_t **out_data, size_t *out_len, const char **err_out) {
  if (out_data) *out_data = NULL;
  if (out_len) *out_len = 0;
  SetLastError(ERROR_SUCCESS);
  HANDLE h = GetClipboardData(fmt);
  if (!h) {
    if (err_out) *err_out = "clipboard_changed";
    return 0;
  }
  SetLastError(ERROR_SUCCESS);
  SIZE_T sz = GlobalSize(h);
  DWORD gerr = GetLastError();
  if (sz == 0 || gerr != ERROR_SUCCESS) {
    if (err_out) *err_out = "clipboard_changed";
    return 0;
  }
  if ((size_t)sz > max_bytes) {
    if (err_out) *err_out = "clipboard_too_large";
    return 0;
  }
  void *p = GlobalLock(h);
  if (!p) {
    if (err_out) *err_out = "clipboard_changed";
    return 0;
  }
  uint8_t *copy = (uint8_t *)malloc((size_t)sz);
  if (!copy) {
    GlobalUnlock(h);
    if (err_out) *err_out = "clipboard_too_large";
    return 0;
  }
  memcpy(copy, p, (size_t)sz);
  GlobalUnlock(h);
  if (out_data) *out_data = copy;
  else free(copy);
  if (out_len) *out_len = (size_t)sz;
  return 1;
}

static int pt_win32_clip_write_bytes(void *, UINT fmt, const void *data, size_t len) {
  if (fmt == 0 || len == 0 || !data) return 0;
  HGLOBAL hmem = GlobalAlloc(GMEM_MOVEABLE, len);
  if (!hmem) return 0;
  void *p = GlobalLock(hmem);
  if (!p) {
    GlobalFree(hmem);
    return 0;
  }
  memcpy(p, data, len);
  GlobalUnlock(hmem);
  if (!SetClipboardData(fmt, hmem)) {
    GlobalFree(hmem);
    return 0;
  }
  return 1;
}

static PtWinClipFormats pt_win32_clip_get_formats(void *) {
  return pt_get_win_clip_formats();
}

static int pt_win32_clip_matches_last_restore(void *, DWORD seq) {
  AcquireSRWLockShared(&pt_clip_restore_lock);
  int m = (pt_last_restore_valid && pt_last_restore_seq == seq) ? 1 : 0;
  ReleaseSRWLockShared(&pt_clip_restore_lock);
  return m;
}

static void pt_win32_clip_record_last_restore(void *, int valid, DWORD seq) {
  AcquireSRWLockExclusive(&pt_clip_restore_lock);
  pt_last_restore_valid = valid ? 1 : 0;
  pt_last_restore_seq = valid ? seq : 0;
  ReleaseSRWLockExclusive(&pt_clip_restore_lock);
}

static const PtWin32ClipApi pt_prod_win32_clip_api = {
    NULL,
    pt_win32_clip_open,
    pt_win32_clip_close,
    pt_win32_clip_seq,
    pt_win32_clip_empty,
    pt_win32_clip_enum,
    pt_win32_clip_get_name,
    pt_win32_clip_read_bytes,
    pt_win32_clip_write_bytes,
    pt_win32_clip_get_formats,
    pt_win32_clip_matches_last_restore,
    pt_win32_clip_record_last_restore,
};

struct PtWinFillCtx {
  HWND clip_owner;
};

static ULONGLONG pt_win_fill_now_ms(void *) {
  return GetTickCount64();
}

static void pt_win_fill_sleep_ms(void *, DWORD ms) {
  Sleep(ms);
}

static int pt_win_fill_is_screen_locked(void *) {
  return comma_point_is_screen_locked();
}

static const char *pt_win_fill_abort_reason(void *, int gen) {
  if (comma_point_is_screen_locked()) return "locked";
  if (comma_point_revoked()) return "locked";
  if (!pt_current(gen) || !pt_session_active()) return "window_changed";
  return NULL;
}

static int pt_win_fill_recheck_target(void *, const PtFillTargetInfo *target, const char **err_out) {
  if (!target || !target->hwnd || !target->mon || target->scale <= 0.0 || !IsWindow(target->hwnd)) {
    if (err_out) *err_out = "window_changed";
    return 0;
  }
  PtWinVisInfo vis;
  DWORD live_host_pid = 0;
  if (!pt_inspect_window_vis(target->hwnd, &vis, &live_host_pid) ||
      !pt_window_visible_for_role(&vis, 0) ||
      live_host_pid != target->host_pid) {
    if (err_out) *err_out = "window_changed";
    return 0;
  }
  FILETIME now_host_ct = {0, 0};
  if (!target->has_host_ct || !pt_read_process_create_time(target->host_pid, &now_host_ct) ||
      now_host_ct.dwLowDateTime != target->host_create_time.dwLowDateTime ||
      now_host_ct.dwHighDateTime != target->host_create_time.dwHighDateTime) {
    if (err_out) *err_out = "window_changed";
    return 0;
  }
  if (target->real_pid != target->host_pid) {
    FILETIME now_real_ct = {0, 0};
    if (!target->has_real_ct || !pt_read_process_create_time(target->real_pid, &now_real_ct) ||
        now_real_ct.dwLowDateTime != target->real_create_time.dwLowDateTime ||
        now_real_ct.dwHighDateTime != target->real_create_time.dwHighDateTime) {
      if (err_out) *err_out = "window_changed";
      return 0;
    }
  }
  MONITORINFO mi;
  memset(&mi, 0, sizeof(mi));
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(target->mon, &mi) ||
      !pt_rects_close_phys(target->mon_rc, mi.rcMonitor, 0) ||
      fabs(pt_monitor_scale(target->mon) - target->scale) > 1e-4) {
    if (err_out) *err_out = "window_changed";
    return 0;
  }
  // Confirm both window and expected target bounds still intersect the original monitor.
  RECT win_on_mon = {0, 0, 0, 0};
  if (!pt_phys_rects_intersect(vis.phys_rect, target->mon_rc, &win_on_mon)) {
    if (err_out) *err_out = "window_changed";
    return 0;
  }
  if (pt_rect_valid(target->bounds_dip)) {
    RECT exp_phys = {
        (LONG)floor(target->bounds_dip.x * target->scale),
        (LONG)floor(target->bounds_dip.y * target->scale),
        (LONG)ceil((target->bounds_dip.x + target->bounds_dip.w) * target->scale),
        (LONG)ceil((target->bounds_dip.y + target->bounds_dip.h) * target->scale),
    };
    RECT exp_on_win = {0, 0, 0, 0};
    if (!pt_phys_rects_intersect(exp_phys, win_on_mon, &exp_on_win)) {
      if (err_out) *err_out = "window_changed";
      return 0;
    }
  }
  if (pt_uipi_blocks_target(target->host_pid, target->real_pid)) {
    if (err_out) *err_out = "paste_failed";
    return 0;
  }
  if (target->content_hwnd && target->content_hwnd != target->hwnd) {
    DWORD cpid = 0;
    HWND croot = IsWindow(target->content_hwnd) ? GetAncestor(target->content_hwnd, GA_ROOT) : NULL;
    if (croot != target->hwnd || GetWindowThreadProcessId(target->content_hwnd, &cpid) == 0 ||
        cpid != target->real_pid) {
      if (err_out) *err_out = "window_changed";
      return 0;
    }
  }
  wchar_t host_exe[MAX_PATH * 2];
  wchar_t real_exe[MAX_PATH * 2];
  if (!pt_query_process_exe(target->host_pid, host_exe, MAX_PATH * 2)) {
    if (err_out) *err_out = "protected_target";
    return 0;
  }
  if (target->real_pid == target->host_pid) {
    wcsncpy_s(real_exe, MAX_PATH * 2, host_exe, _TRUNCATE);
  } else if (!pt_query_process_exe(target->real_pid, real_exe, MAX_PATH * 2)) {
    if (err_out) *err_out = "protected_target";
    return 0;
  }
  char *hbase_u = pt_wide_to_utf8_cap(pt_wide_basename(host_exe), -1, 256);
  char *rbase_u = pt_wide_to_utf8_cap(pt_wide_basename(real_exe), -1, 256);
  char hbid[132], rbid[132];
  pt_make_win_bundle_id(hbase_u, hbid, sizeof(hbid));
  pt_make_win_bundle_id(rbase_u, rbid, sizeof(rbid));
  wchar_t wcls[128], ccls[128];
  int wn = GetClassNameW(target->hwnd, wcls, 128);
  wcls[wn > 0 ? (wn < 128 ? wn : 127) : 0] = L'\0';
  int cn = (target->content_hwnd && target->content_hwnd != target->hwnd)
               ? GetClassNameW(target->content_hwnd, ccls, 128)
               : 0;
  ccls[cn > 0 ? (cn < 128 ? cn : 127) : 0] = L'\0';
  int pw_target = strcmp(hbid, "win.unknown") == 0 || strcmp(rbid, "win.unknown") == 0 ||
                  pt_is_password_manager_id(hbid) || pt_is_password_manager_id(hbase_u) ||
                  pt_is_password_manager_id(rbid) || pt_is_password_manager_id(rbase_u) ||
                  pt_is_password_window_class(wcls) || pt_is_password_window_class(ccls);
  free(hbase_u);
  free(rbase_u);
  if (pw_target) {
    if (err_out) *err_out = "protected_target";
    return 0;
  }
  return 1;
}

static int pt_win_fill_resolve_target(void *vctx, int pid, unsigned int wid,
                                      PtFillTargetInfo *out, const char **err_out) {
  memset(out, 0, sizeof(*out));
  PtFillTargetInfo saved;
  memset(&saved, 0, sizeof(saved));
  AcquireSRWLockShared(&pt_fill_lock);
  saved = pt_fill_target;
  ReleaseSRWLockShared(&pt_fill_lock);

  // Strictly require the saved pick target with exact real_pid, wid, RuntimeId, and monitor binding.
  if (!saved.has_saved || saved.wid != (uint32_t)wid || saved.real_pid != (DWORD)pid ||
      saved.saved_rid.len <= 0 || !saved.mon) {
    if (err_out) *err_out = "window_changed";
    return 0;
  }
  *out = saved;
  return pt_win_fill_recheck_target(vctx, out, err_out);
}

static int pt_win_fill_is_foreground(void *, const PtFillTargetInfo *target) {
  return target && target->hwnd && GetForegroundWindow() == target->hwnd ? 1 : 0;
}

static int pt_win_fill_handoff_foreground(void *vctx, const PtFillTargetInfo *target,
                                          int gen, const char **err_out) {
  if (!target || !target->hwnd) {
    if (err_out) *err_out = "window_changed";
    return 0;
  }
  const char *ab = pt_win_fill_abort_reason(vctx, gen);
  if (ab) {
    if (err_out) *err_out = ab;
    return 0;
  }
  if (GetForegroundWindow() != target->hwnd) {
    SetForegroundWindow(target->hwnd);
    ULONGLONG deadline = GetTickCount64() + 400ULL;
    while (GetForegroundWindow() != target->hwnd && GetTickCount64() < deadline) {
      ab = pt_win_fill_abort_reason(vctx, gen);
      if (ab) {
        if (err_out) *err_out = ab;
        return 0;
      }
      Sleep(20);
    }
  }
  ab = pt_win_fill_abort_reason(vctx, gen);
  if (ab) {
    if (err_out) *err_out = ab;
    return 0;
  }
  if (GetForegroundWindow() != target->hwnd) {
    if (err_out) *err_out = "app_not_frontmost";
    return 0;
  }
  return 1;
}

static int pt_win_fill_ime_composing(void *, const PtFillTargetInfo *) {
  return pt_ime_candidate_window_active();
}

static int pt_win_fill_modifiers_clear(void *) {
  static const int kMods[] = {
      VK_LSHIFT, VK_RSHIFT, VK_LMENU, VK_RMENU, VK_LWIN, VK_RWIN, VK_LCONTROL, VK_RCONTROL,
  };
  for (size_t i = 0; i < sizeof(kMods) / sizeof(kMods[0]); ++i) {
    if ((GetAsyncKeyState(kMods[i]) & 0x8000) != 0) return 0;
  }
  return 1;
}

static DWORD pt_win_fill_clipboard_seq(void *) {
  return GetClipboardSequenceNumber();
}

static int pt_win_fill_snapshot_clipboard(void *vctx, PtClipSnapshot *out, const char **err_out) {
  PtWinFillCtx *ctx = (PtWinFillCtx *)vctx;
  return pt_win_clip_snapshot_ops(&pt_prod_win32_clip_api, ctx ? ctx->clip_owner : NULL, out, err_out);
}

static int pt_win_fill_write_temp_clipboard(void *vctx, const PtClipSnapshot *rollback_snap,
                                            const wchar_t *wtext, size_t wlen,
                                            int *out_has_owned, DWORD *out_owned_seq,
                                            int *out_rolled_back, const char **err_out) {
  PtWinFillCtx *ctx = (PtWinFillCtx *)vctx;
  return pt_win_clip_write_temp_ops(&pt_prod_win32_clip_api, ctx ? ctx->clip_owner : NULL,
                                    rollback_snap, wtext, wlen, out_has_owned, out_owned_seq,
                                    out_rolled_back, err_out);
}

static int pt_win_fill_restore_clipboard(void *vctx, const PtClipSnapshot *snap, DWORD owned_seq) {
  PtWinFillCtx *ctx = (PtWinFillCtx *)vctx;
  return pt_win_clip_restore_ops(&pt_prod_win32_clip_api, ctx ? ctx->clip_owner : NULL, snap, owned_seq);
}

static int pt_com_elements_equal(IUIAutomationElement *a, IUIAutomationElement *b) {
  if (!a || !b) return 0;
  if (a == b) return 1;
  if (!pt_tls_uia.uia) return 0;
  BOOL eq = FALSE;
  return SUCCEEDED(pt_tls_uia.uia->CompareElements(a, b, &eq)) && eq ? 1 : 0;
}

static int pt_validate_editable_element_com(IUIAutomationElement *el, const PtFillTargetInfo *target,
                                            PtRect expected_bounds, IUIAutomationElement *ref_el,
                                            const PtRuntimeId *ref_rid, int is_final_check,
                                            ULONGLONG deadline_ms, IUIAutomationElement **out_ed,
                                            PtRuntimeId *out_rid, const char **err_out, HRESULT *hr_out) {
  if (out_ed) *out_ed = NULL;
  if (out_rid) memset(out_rid, 0, sizeof(*out_rid));
  if (hr_out) *hr_out = S_OK;
  if (!el || !target || !target->hwnd || !ref_rid || ref_rid->len <= 0 || comma_point_revoked()) {
    if (err_out) *err_out = comma_point_is_screen_locked() ? "locked" : "target_not_editable";
    return 0;
  }
  if (!pt_ensure_uia()) {
    if (err_out) *err_out = "target_not_editable";
    return 0;
  }
  PtComPtr<IUIAutomationTreeWalker> walker;
  if (FAILED(pt_tls_uia.uia->get_ControlViewWalker(walker.put())) || !walker) {
    if (err_out) *err_out = "transient_ax";
    return 0;
  }

  HWND desktop = GetDesktopWindow();
  IUIAutomationElement *cur = el;
  cur->AddRef();
  IUIAutomationElement *ed_el = NULL;
  PtRect focused_rect = {0, 0, 0, 0};
  int focused_has_rect = 0;
  PtRect ed_rect = {0, 0, 0, 0};
  int ed_has_rect = 0;
  PtRuntimeId ed_rid;
  memset(&ed_rid, 0, sizeof(ed_rid));
  int ed_hop = -1;

  PtFocusChainNode chain[64];
  int chain_len = 0;
  int seen_expected_top = 0;
  int hit_window = 0;
  const char *fail_err = NULL;

  for (int hop = 0; hop < 64 && cur; ++hop) {
    if (comma_point_revoked()) {
      fail_err = comma_point_is_screen_locked() ? "locked" : "window_changed";
      break;
    }
    if (GetTickCount64() >= deadline_ms) {
      fail_err = "transient_ax";
      break;
    }
    PtUiaNodeMeta meta;
    memset(&meta, 0, sizeof(meta));
    int ok = pt_com_read_meta(NULL, cur, target->scale, &meta);
    free(meta.name);
    if (!ok || !meta.ok) {
      CONTROLTYPEID probe = 0;
      HRESULT phr = cur->get_CurrentControlType(&probe);
      if (hop == 0 && hr_out) *hr_out = phr;
      fail_err = (phr == PT_HR_ELEMENT_NOT_AVAILABLE) ? "target_not_editable" : "transient_ax";
      break;
    }
    if (meta.safety != PT_SAFETY_SAFE) {
      fail_err = "protected_target";
      break;
    }
    if (!pt_pid_matches_bound(meta.pid_ok, meta.pid, target->real_pid, target->host_pid)) {
      fail_err = "window_changed";
      break;
    }
    if (meta.nwh_ok && meta.nwh != NULL) {
      HWND nh = meta.nwh;
      if (nh == desktop) {
        fail_err = "window_changed";
        break;
      }
      HWND root_h = GetAncestor(nh, GA_ROOT);
      if (!root_h) root_h = nh;
      if (root_h != target->hwnd) {
        fail_err = "window_changed";
        break;
      }
      if (nh == target->hwnd) seen_expected_top = 1;
    }
    PtRuntimeId cur_rid;
    pt_read_runtime_id(cur, 1, &cur_rid);
    if (hop == 0) {
      focused_rect = meta.dip_rect;
      focused_has_rect = meta.has_rect;
    }
    if (meta.ct == UIA_WindowControlTypeId) hit_window = 1;
    if (chain_len < 64) {
      PtFocusChainNode node;
      memset(&node, 0, sizeof(node));
      node.rid = cur_rid;
      if (hit_window) {
        node.role = PT_NODE_OPAQUE_BOUNDARY;
      } else {
        PtWinEditableProps eprops;
        int eok = pt_read_win_editable_props(cur, 1, 0, 0, 0, &eprops);
        node.role = pt_classify_win_focus_node(eok, &eprops);
        if (node.role == PT_NODE_EDITABLE_TARGET) {
          node.direct_ref_match = (ref_el && pt_com_elements_equal(cur, ref_el)) ? 1 : 0;
          if (!ed_el) {
            cur->AddRef();
            ed_el = cur;
            ed_rect = meta.dip_rect;
            ed_has_rect = meta.has_rect;
            ed_rid = cur_rid;
            ed_hop = chain_len;
          }
        }
      }
      chain[chain_len++] = node;
    }
    if (seen_expected_top) break;
    IUIAutomationElement *par = NULL;
    HRESULT phr = walker->GetParentElementBuildCache(cur, pt_tls_uia.edit_req, &par);
    cur->Release();
    cur = par;
    if (FAILED(phr) || !cur) {
      if (hop == 0 && hr_out && phr == PT_HR_ELEMENT_NOT_AVAILABLE) *hr_out = phr;
      fail_err = (phr == PT_HR_ELEMENT_NOT_AVAILABLE) ? "target_not_editable" : "window_changed";
      break;
    }
  }
  if (cur) cur->Release();

  if (fail_err || !seen_expected_top) {
    if (ed_el) ed_el->Release();
    if (err_out) *err_out = fail_err ? fail_err : "window_changed";
    return 0;
  }
  if (!ed_el) {
    if (err_out) *err_out = "target_not_editable";
    return 0;
  }
  int bounds_ok = (focused_has_rect && pt_focused_bounds_matches_target(focused_rect, expected_bounds)) ||
                  (ed_has_rect && pt_focused_bounds_matches_target(ed_rect, expected_bounds));
  if (!bounds_ok) {
    ed_el->Release();
    if (err_out) *err_out = "target_not_editable";
    return 0;
  }
  // Nearest independent editable control MUST itself match ref_rid/ref_el (never climb past nested edits).
  int matched_hop = pt_resolve_nearest_editable_in_chain(chain, chain_len, ref_rid);
  if (matched_hop < 0 || matched_hop != ed_hop) {
    ed_el->Release();
    if (err_out) *err_out = is_final_check ? "window_changed" : "target_not_editable";
    return 0;
  }
  if (out_ed) *out_ed = ed_el;
  else ed_el->Release();
  if (out_rid) *out_rid = ed_rid;
  return 1;
}

static int pt_win_fill_validate_focused(void *, const PtFillTargetInfo *target,
                                        PtRect expected_bounds, void *ref_el_in,
                                        const PtRuntimeId *ref_rid, int is_final_check,
                                        ULONGLONG walk_deadline_ms, void **out_el,
                                        PtRuntimeId *out_rid, const char **err_out) {
  if (out_el) *out_el = NULL;
  if (out_rid) memset(out_rid, 0, sizeof(*out_rid));
  if (!pt_ensure_uia()) {
    if (err_out) *err_out = "target_not_editable";
    return 0;
  }
  PtComPtr<IUIAutomationElement> focused;
  HRESULT hr = pt_tls_uia.uia->GetFocusedElementBuildCache(pt_tls_uia.edit_req, focused.put());
  if (FAILED(hr) || !focused) {
    if (err_out) *err_out = (hr == PT_HR_ELEMENT_NOT_AVAILABLE) ? "target_not_editable" : "transient_ax";
    return 0;
  }
  IUIAutomationElement *ref_el = (IUIAutomationElement *)ref_el_in;
  if (!ref_el && target && target->has_saved) {
    ref_el = pt_worker_saved_fill_el(target->saved_seq);
  }
  IUIAutomationElement *ed = NULL;
  int ok = pt_validate_editable_element_com(focused.p, target, expected_bounds, ref_el, ref_rid,
                                            is_final_check, walk_deadline_ms, &ed, out_rid, err_out, NULL);
  if (ok && out_el) *out_el = ed;
  else if (ed) ed->Release();
  return ok;
}

// Fast bounded focus identity confirmation right before SendInput(Ctrl+V):
// Stops at the nearest independent editable boundary and enforces a tight 50 ms budget.
static int pt_win_fill_confirm_focused_fast(void *, const PtFillTargetInfo *target,
                                            void *expected_el_in, const PtRuntimeId *expected_rid) {
  if (!target || !target->hwnd || !expected_rid || expected_rid->len <= 0 ||
      !pt_ensure_uia() || comma_point_revoked()) {
    return 0;
  }
  ULONGLONG deadline_ms = GetTickCount64() + 50ULL;
  PtComPtr<IUIAutomationElement> focused;
  if (FAILED(pt_tls_uia.uia->GetFocusedElementBuildCache(pt_tls_uia.edit_req, focused.put())) || !focused) {
    return 0;
  }
  HWND desktop = GetDesktopWindow();
  IUIAutomationElement *expected_el = (IUIAutomationElement *)expected_el_in;
  PtComPtr<IUIAutomationTreeWalker> walker;
  IUIAutomationElement *cur = focused.p;
  cur->AddRef();
  PtFocusChainNode chain[8];
  int chain_len = 0;
  for (int hop = 0; hop < 8 && cur; ++hop) {
    if (GetTickCount64() >= deadline_ms || comma_point_revoked()) break;
    PtUiaNodeMeta meta;
    memset(&meta, 0, sizeof(meta));
    int ok = pt_com_read_meta(NULL, cur, target->scale, &meta);
    free(meta.name);
    if (!ok || !meta.ok || meta.safety != PT_SAFETY_SAFE ||
        !pt_pid_matches_bound(meta.pid_ok, meta.pid, target->real_pid, target->host_pid)) {
      break;
    }
    if (meta.nwh_ok && meta.nwh != NULL) {
      if (meta.nwh == desktop) break;
      HWND root_h = GetAncestor(meta.nwh, GA_ROOT);
      if (!root_h) root_h = meta.nwh;
      if (root_h != target->hwnd) break;
    }
    PtFocusChainNode node;
    memset(&node, 0, sizeof(node));
    pt_read_runtime_id(cur, 1, &node.rid);
    if (meta.ct == UIA_WindowControlTypeId) {
      node.role = PT_NODE_OPAQUE_BOUNDARY;
    } else {
      PtWinEditableProps eprops;
      int eok = pt_read_win_editable_props(cur, 1, 0, 0, 0, &eprops);
      node.role = pt_classify_win_focus_node(eok, &eprops);
      if (node.role == PT_NODE_EDITABLE_TARGET) {
        node.direct_ref_match = (expected_el && pt_com_elements_equal(cur, expected_el)) ? 1 : 0;
      }
    }
    chain[chain_len++] = node;
    if (node.role != PT_NODE_TRANSPARENT_CHILD) break;
    if (!walker && (FAILED(pt_tls_uia.uia->get_ControlViewWalker(walker.put())) || !walker)) break;
    IUIAutomationElement *par = NULL;
    HRESULT hr = walker->GetParentElementBuildCache(cur, pt_tls_uia.edit_req, &par);
    cur->Release();
    cur = par;
    if (FAILED(hr) || !cur) break;
  }
  if (cur) cur->Release();
  if (GetTickCount64() > deadline_ms || comma_point_revoked()) return 0;
  return pt_resolve_nearest_editable_in_chain(chain, chain_len, expected_rid) >= 0 ? 1 : 0;
}

static int pt_win_fill_try_refocus_saved(void *, const PtFillTargetInfo *target,
                                         PtRect expected_bounds, int gen, ULONGLONG deadline_ms) {
  if (!target || !target->has_saved || target->saved_rid.len <= 0 ||
      !pt_ensure_uia() || comma_point_revoked() || !pt_current(gen)) {
    return 0;
  }
  IUIAutomationElement *saved = pt_worker_saved_fill_el(target->saved_seq);
  int stale = 0;
  if (saved) {
    PtComPtr<IUIAutomationElement> updated;
    HRESULT uhr = saved->BuildUpdatedCache(pt_tls_uia.edit_req, updated.put());
    if (SUCCEEDED(uhr) && updated) {
      HRESULT vhr = S_OK;
      const char *verr = NULL;
      IUIAutomationElement *ed = NULL;
      if (pt_validate_editable_element_com(updated.p, target, expected_bounds, saved, &target->saved_rid, 0,
                                           deadline_ms, &ed, NULL, &verr, &vhr)) {
        HRESULT shr = ed->SetFocus();
        ed->Release();
        if (SUCCEEDED(shr)) return 1;
        if (shr == PT_HR_ELEMENT_NOT_AVAILABLE) stale = 1;
        else return 0;
      } else if (vhr == PT_HR_ELEMENT_NOT_AVAILABLE) {
        stale = 1;
      } else {
        return 0;
      }
    } else if (uhr == PT_HR_ELEMENT_NOT_AVAILABLE) {
      stale = 1;
    } else {
      return 0;
    }
  } else {
    stale = 1;
  }
  if (!stale || !pt_rect_valid(expected_bounds) || !pt_current(gen)) return 0;
  // Saved COM proxy went stale: center hit-test is accepted ONLY if it matches the exact saved RuntimeId!
  PtPoint center = {expected_bounds.x + expected_bounds.w * 0.5, expected_bounds.y + expected_bounds.h * 0.5};
  PtHitResult hit;
  int hrc = pt_uia_hit_window(target->content_hwnd, target->hwnd, target->real_pid, target->host_pid,
                              center, target->scale, gen, 1, deadline_ms, &hit);
  int focused = 0;
  if (hrc > 0 && hit.depth > 0) {
    IUIAutomationElement *leaf = (IUIAutomationElement *)hit.chain[hit.depth - 1].el;
    PtComPtr<IUIAutomationElement> updated;
    if (leaf && SUCCEEDED(leaf->BuildUpdatedCache(pt_tls_uia.edit_req, updated.put())) && updated) {
      IUIAutomationElement *ed = NULL;
      if (pt_validate_editable_element_com(updated.p, target, expected_bounds, NULL, &target->saved_rid, 0,
                                           deadline_ms, &ed, NULL, NULL, NULL) && ed) {
        focused = SUCCEEDED(ed->SetFocus()) ? 1 : 0;
        ed->Release();
      }
    }
  }
  pt_hit_result_free(&pt_com_uia_ops, &hit);
  return focused;
}

static PtWinEditableSnapshot pt_win_fill_capture_snapshot(void *, void *el, int post_paste) {
  return pt_capture_win_editable_snapshot((IUIAutomationElement *)el, post_paste, NULL);
}

static void pt_win_fill_release_el(void *, void *el) {
  if (el) ((IUIAutomationElement *)el)->Release();
}

static UINT pt_win_fill_send_ctrl_v(void *) {
  WORD sc_ctrl = (WORD)MapVirtualKeyW(VK_CONTROL, MAPVK_VK_TO_VSC);
  WORD sc_v = (WORD)MapVirtualKeyW('V', MAPVK_VK_TO_VSC);
  INPUT in[4];
  memset(in, 0, sizeof(in));
  in[0].type = INPUT_KEYBOARD;
  in[0].ki.wVk = VK_CONTROL;
  in[0].ki.wScan = sc_ctrl;
  in[1].type = INPUT_KEYBOARD;
  in[1].ki.wVk = 'V';
  in[1].ki.wScan = sc_v;
  in[2].type = INPUT_KEYBOARD;
  in[2].ki.wVk = 'V';
  in[2].ki.wScan = sc_v;
  in[2].ki.dwFlags = KEYEVENTF_KEYUP;
  in[3].type = INPUT_KEYBOARD;
  in[3].ki.wVk = VK_CONTROL;
  in[3].ki.wScan = sc_ctrl;
  in[3].ki.dwFlags = KEYEVENTF_KEYUP;
  UINT sent = SendInput(4, in, sizeof(INPUT));
  int need_v_up = 0, need_ctrl_up = 0, maybe_committed = 0;
  pt_eval_send_ctrl_v_result(sent, &need_v_up, &need_ctrl_up, &maybe_committed);
  if (need_v_up || need_ctrl_up) {
    INPUT rel[2];
    UINT rc = 0;
    if (need_v_up) rel[rc++] = in[2];
    if (need_ctrl_up) rel[rc++] = in[3];
    if (rc > 0) SendInput(rc, rel, sizeof(INPUT));
  }
  return sent;
}

char *comma_point_fill_back(int gen, int pid, unsigned int wid,
                            double bx, double by, double bw, double bh,
                            const char *text, long long text_len, long long *len) {
  PtWinFillCtx ctx;
  ctx.clip_owner = CreateWindowExW(0, L"STATIC", NULL, 0, 0, 0, 0, 0,
                                   HWND_MESSAGE, NULL, GetModuleHandleW(NULL), NULL);
  if (!ctx.clip_owner) {
    return pt_fill_json(0, 0, "clipboard_changed", len);
  }
  PtFillOps ops = {
      &ctx,
      pt_win_fill_now_ms,
      pt_win_fill_sleep_ms,
      pt_win_fill_is_screen_locked,
      pt_win_fill_abort_reason,
      pt_win_fill_resolve_target,
      pt_win_fill_recheck_target,
      pt_win_fill_is_foreground,
      pt_win_fill_handoff_foreground,
      pt_win_fill_ime_composing,
      pt_win_fill_modifiers_clear,
      pt_win_fill_snapshot_clipboard,
      pt_win_fill_clipboard_seq,
      pt_win_fill_write_temp_clipboard,
      pt_win_fill_restore_clipboard,
      pt_win_fill_validate_focused,
      pt_win_fill_confirm_focused_fast,
      pt_win_fill_try_refocus_saved,
      pt_win_fill_capture_snapshot,
      pt_win_fill_release_el,
      pt_win_fill_send_ctrl_v,
  };
  char *out = pt_fill_back_core_ops(&ops, gen, pid, wid, PtRect{bx, by, bw, bh}, text, text_len, len);
  DestroyWindow(ctx.clip_owner);
  return out;
}

char *comma_point_app_icon(const char *bundle_id, long long *len) {
  if (len) *len = 0;
  char *b64 = pt_get_or_load_icon_b64(bundle_id, NULL);
  if (!b64) return NULL;
  if (len) *len = (long long)strlen(b64);
  return b64;
}

void comma_point_free(void *p) {
  free(p);
}

void comma_point_release_key(void) {
  pt_restore_external_fg_if_ours();
}

int comma_point_display(double x, double y, double *out) {
  POINT phys;
  HMONITOR mon;
  double k;
  return pt_resolve_point(x, y, &phys, &mon, &k) && pt_display_for_monitor(mon, k, out);
}

double comma_point_display_physical(double x, double y, double *out) {
  POINT phys;
  HMONITOR mon;
  double k;
  if (!pt_resolve_physical_point(x, y, &phys, &mon, &k) || !pt_display_for_monitor(mon, k, out)) return 0.0;
  return k;
}

double comma_point_window_scale(int wid) {
  HWND h = pt_resolve_slot_hwnd(wid);
  return h ? GetDpiForWindow(h) / 96.0 : 0.0;
}

double comma_point_physical_to_dip(double x, double y, double *dx, double *dy) {
  return pt_physical_to_dip(x, y, dx, dy);
}

struct PtSelfWinFind {
  DWORD self_pid;
  HWND best;
};

static BOOL CALLBACK pt_enum_self_main_win(HWND h, LPARAM lp) {
  PtSelfWinFind *f = (PtSelfWinFind *)lp;
  if (!IsWindowVisible(h) || IsIconic(h)) return TRUE;
  DWORD pid = 0;
  GetWindowThreadProcessId(h, &pid);
  if (pid != f->self_pid) return TRUE;
  DWORD style = (DWORD)GetWindowLongW(h, GWL_STYLE);
  DWORD ex = (DWORD)GetWindowLongW(h, GWL_EXSTYLE);
  if (pt_is_self_overlay_style(style, ex)) return TRUE;
  f->best = h;
  return FALSE;
}

int comma_app_window_frame(double *out) {
  if (!out) return 0;
  DWORD self_pid = GetCurrentProcessId();
  HWND target = GetActiveWindow();
  if (target) {
    DWORD pid = 0;
    GetWindowThreadProcessId(target, &pid);
    if (pid != self_pid || !IsWindowVisible(target) || IsIconic(target) || pt_is_self_overlay_hwnd(target)) {
      target = NULL;
    }
  }
  if (!target) {
    PtSelfWinFind f = {self_pid, NULL};
    EnumWindows(pt_enum_self_main_win, (LPARAM)&f);
    target = f.best;
  }
  if (!target) return 0;
  RECT fr = {0, 0, 0, 0};
  if (!pt_get_window_phys_rect(target, &fr)) return 0;
  RECT cr = {0, 0, 0, 0};
  if (!GetClientRect(target, &cr)) return 0;
  POINT tl = {cr.left, cr.top};
  POINT br = {cr.right, cr.bottom};
  if (!ClientToScreen(target, &tl) || !ClientToScreen(target, &br)) return 0;
  HMONITOR mon = MonitorFromWindow(target, MONITOR_DEFAULTTONEAREST);
  double k = pt_monitor_scale(mon);
  if (k <= 0.0) k = 1.0;
  out[0] = (double)fr.left / k;
  out[1] = (double)fr.top / k;
  out[2] = (double)(fr.right - fr.left) / k;
  out[3] = (double)(fr.bottom - fr.top) / k;
  out[4] = (double)tl.x / k;
  out[5] = (double)tl.y / k;
  out[6] = (double)(br.x - tl.x) / k;
  out[7] = (double)(br.y - tl.y) / k;
  return 1;
}

} // extern "C"

#endif // COMMA_POINT_WIN_PURE_ONLY
