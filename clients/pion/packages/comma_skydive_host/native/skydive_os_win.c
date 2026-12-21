/* Windows thin native OS + audio layer for SkydiveHost:
 * - Screen capture: DXGI, Magnification for window exclusion, GDI fallback
 * - Input injection: SendInput for mouse, scroll, VK keys, KEYEVENTF_UNICODE typing, release_all
 * - Audio: WinMM waveIn (48kHz mono PCM16) + waveOut playback */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <iphlpapi.h>
#include <tlhelp32.h>
#include <mmsystem.h>
#include <initguid.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <time.h>
#include <wchar.h>
#include "skydive_native.h"

static HANDLE net_registration;
static volatile LONG64 net_epoch;
static VOID CALLBACK path_changed(PVOID ctx, PMIB_IPINTERFACE_ROW row, MIB_NOTIFICATION_TYPE type) {
  (void)ctx; (void)row; (void)type;
  InterlockedIncrement64(&net_epoch);
}
int64_t sd_os_network_epoch(void) {
  static ULONGLONG next_attempt;
  if (!net_registration && GetTickCount64() >= next_attempt) {
    next_attempt = GetTickCount64() + 5000;
    HANDLE registration = NULL;
    if (NotifyIpInterfaceChange(AF_UNSPEC,path_changed,NULL,FALSE,&registration) == NO_ERROR)
      net_registration = registration;
  }
  return InterlockedCompareExchange64(&net_epoch,0,0);
}
void sd_os_network_close(void) {
  if (net_registration) CancelMibChangeNotify2(net_registration);
  net_registration = NULL;
}
void sd_os_stub_network_change(void) {}


static UINT send_model_input(UINT count, INPUT *events, int size) {
  for (UINT i = 0; i < count; i++) {
    if (events[i].type == INPUT_MOUSE) events[i].mi.dwExtraInfo = (ULONG_PTR)SD_INJECTED_EVENT_MAGIC;
    else events[i].ki.dwExtraInfo = (ULONG_PTR)SD_INJECTED_EVENT_MAGIC;
  }
  return SendInput(count, events, size);
}
static HANDLE monitor_thread, monitor_ready;
static DWORD monitor_tid;
static volatile LONG installed, stopping;
static volatile LONG input_bits;
static volatile LONG64 input_time;
static void observe_input(LONG bit) {
  InterlockedExchange64(&input_time, sd_mono_us() / 1000);
  InterlockedOr(&input_bits, bit);
}
static LRESULT CALLBACK observe_mouse(int code, WPARAM w, LPARAM l) {
  if (code == HC_ACTION && (w == WM_MOUSEMOVE || w == WM_LBUTTONDOWN || w == WM_RBUTTONDOWN ||
                            w == WM_MBUTTONDOWN || w == WM_XBUTTONDOWN ||
                            w == WM_MOUSEWHEEL || w == WM_MOUSEHWHEEL)) {
    const MSLLHOOKSTRUCT *m = (const MSLLHOOKSTRUCT *)l;
    if (!(m->flags & LLMHF_INJECTED) && m->dwExtraInfo != (ULONG_PTR)SD_INJECTED_EVENT_MAGIC)
      observe_input(w == WM_MOUSEMOVE ? SD_USER_INPUT_POINTER : SD_USER_INPUT_CLICK);
  }
  return CallNextHookEx(NULL, code, w, l);
}
static volatile LONG g_escape_stop;
static int64_t escape_us;
static BOOL escape_down;
int32_t sd_os_take_escape_stop(void) { return InterlockedExchange(&g_escape_stop,0); }
void sd_os_stub_trigger_escape_stop(void) {}
static LRESULT CALLBACK observe_key(int code, WPARAM w, LPARAM l) {
  if (code == HC_ACTION && (w == WM_KEYDOWN || w == WM_SYSKEYDOWN || w == WM_KEYUP || w == WM_SYSKEYUP)) {
    const KBDLLHOOKSTRUCT *k = (const KBDLLHOOKSTRUCT *)l;
    if (!(k->flags & LLKHF_INJECTED) && k->dwExtraInfo != (ULONG_PTR)SD_INJECTED_EVENT_MAGIC) {
      BOOL down = w == WM_KEYDOWN || w == WM_SYSKEYDOWN;
      if (k->vkCode == VK_ESCAPE) {
        // WH_KEYBOARD_LL runs before Windows updates the asynchronous state.
        if (down && !(GetAsyncKeyState(VK_ESCAPE) & 0x8000)) escape_down = FALSE;
        if (down && ((GetAsyncKeyState(VK_SHIFT) | GetAsyncKeyState(VK_CONTROL) |
                      GetAsyncKeyState(VK_MENU) | GetAsyncKeyState(VK_LWIN) |
                      GetAsyncKeyState(VK_RWIN)) & 0x8000)) escape_us = 0;
        else if (w == WM_KEYDOWN && !escape_down && sd_escape_press(&escape_us,sd_mono_us()))
          InterlockedExchange(&g_escape_stop,1);
        escape_down = down;
      } else if (down) escape_us = 0;
      if (down) observe_input(SD_USER_INPUT_KEY);
    }
  }
  return CallNextHookEx(NULL, code, w, l);
}
static DWORD WINAPI monitor_main(void *ctx) {
  (void)ctx;
  MSG msg;
  PeekMessageW(&msg, NULL, 0, 0, PM_NOREMOVE);
  HHOOK mouse = SetWindowsHookExW(WH_MOUSE_LL, observe_mouse, GetModuleHandleW(NULL), 0);
  HHOOK key = SetWindowsHookExW(WH_KEYBOARD_LL, observe_key, GetModuleHandleW(NULL), 0);
  InterlockedExchange(&installed, mouse && key);
  SetEvent(monitor_ready);
  if (InterlockedCompareExchange(&installed,0,0)) while (GetMessageW(&msg, NULL, 0, 0) > 0) DispatchMessageW(&msg);
  if (InterlockedExchange(&installed, 0) && !InterlockedCompareExchange(&stopping, 0, 0))
    observe_input(SD_USER_INPUT_LOST);
  if (key) UnhookWindowsHookEx(key);
  if (mouse) UnhookWindowsHookEx(mouse);
  return 0;
}
void sd_os_input_monitor_stop(void) {
  if (!monitor_thread) return;
  InterlockedExchange(&stopping, 1);
  if (InterlockedCompareExchange(&installed, 0, 0)) PostThreadMessageW(monitor_tid, WM_QUIT, 0, 0);
  WaitForSingleObject(monitor_thread, INFINITE);
  CloseHandle(monitor_thread);
  monitor_thread = NULL;
}
int32_t sd_os_input_monitor_start(void) {
  if (monitor_thread) {
    if (WaitForSingleObject(monitor_thread, 0) == WAIT_TIMEOUT &&
        InterlockedCompareExchange(&installed, 0, 0)) return 0;
    sd_os_input_monitor_stop();
  }
  InterlockedExchange(&input_bits, 0);
  InterlockedExchange(&stopping, 0);
  escape_down = FALSE;
  escape_us = 0;
  InterlockedExchange(&g_escape_stop,0);
  monitor_ready = CreateEventW(NULL, TRUE, FALSE, NULL);
  if (!monitor_ready) return -1;
  monitor_thread = CreateThread(NULL, 0, monitor_main, NULL, 0, &monitor_tid);
  if (monitor_thread) WaitForSingleObject(monitor_ready, INFINITE);
  CloseHandle(monitor_ready);
  if (!monitor_thread) return -1;
  if (InterlockedCompareExchange(&installed, 0, 0)) return 0;
  sd_os_input_monitor_stop();
  return -1;
}
uint32_t sd_os_poll_user_input(int64_t *last_ms) {
  LONG bits = InterlockedExchange(&input_bits, 0);
  *last_ms = InterlockedCompareExchange64(&input_time, 0, 0);
  return (uint32_t)bits;
}
int64_t sd_os_frontmost_window_id(void) { return (int64_t)(intptr_t)GetForegroundWindow(); }

void sd_os_diag_log(const char *line) {
  static int started;
  wchar_t path[MAX_PATH];
  DWORD len = GetEnvironmentVariableW(L"LOCALAPPDATA", path, MAX_PATH);
  if (!len || len >= MAX_PATH - sizeof(L"\\Comma\\logs\\skydive-host.log") / sizeof(wchar_t)) return;
  wcscat(path, L"\\Comma");
  CreateDirectoryW(path, NULL);
  wcscat(path, L"\\logs");
  CreateDirectoryW(path, NULL);
  wcscat(path, L"\\skydive-host.log");
  FILE *file = _wfopen(path, L"ab");
  if (!file) return;
  if (!started || (fseek(file, 0, SEEK_END) == 0 && ftell(file) > 512 * 1024)) {
    fclose(file);
    file = _wfopen(path, L"wb");
    if (!file) return;
  }
  started = 1;
  fprintf(file, "%lld %s\n", (long long)time(NULL), line);
  fclose(file);
}

static uint32_t g_held_buttons = 0;
static WORD g_held_vks[64];
static int32_t g_held_vk_count = 0;

static BOOL CALLBACK sd_init_dpi(PINIT_ONCE once, PVOID param, PVOID *context) {
  (void)once;
  (void)param;
  (void)context;
  HMODULE user = GetModuleHandleA("user32.dll");
  typedef BOOL (WINAPI *SetDpiContext)(DPI_AWARENESS_CONTEXT);
  FARPROC proc = user ? GetProcAddress(user, "SetProcessDpiAwarenessContext") : NULL;
  SetDpiContext set_context = NULL;
  memcpy(&set_context, &proc, sizeof(set_context));
  if (!set_context || !set_context((DPI_AWARENESS_CONTEXT)-4)) SetProcessDPIAware();
  return TRUE;
}

static void sd_ensure_dpi_aware(void) {
  static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
  InitOnceExecuteOnce(&once, sd_init_dpi, NULL, NULL);
}

#include "skydive_win_display.h"
// Only the capture worker uses these caches.
static DWORD capture_parent;
static DWORD parent_process_id(void) {
  if (capture_parent) return capture_parent;
  HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS,0);
  if (snapshot == INVALID_HANDLE_VALUE) return 0;
  PROCESSENTRY32W entry = {0};
  entry.dwSize = sizeof entry;
  DWORD self = GetCurrentProcessId();
  if (Process32FirstW(snapshot,&entry)) {
    do {
      if (entry.th32ProcessID == self) {
        capture_parent = entry.th32ParentProcessID;
        break;
      }
    } while (Process32NextW(snapshot,&entry));
  }
  CloseHandle(snapshot);
  return capture_parent;
}

#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
typedef HRESULT (WINAPI *WindowAttributeFn)(HWND,DWORD,PVOID,DWORD);
static WindowAttributeFn window_attribute;
static BOOL window_cloaked(HWND hwnd) {
  static BOOL resolved;
  if (!resolved && !window_attribute) {
    resolved = TRUE;
    HMODULE dwm = LoadLibraryExW(L"dwmapi.dll",NULL,LOAD_LIBRARY_SEARCH_SYSTEM32);
    FARPROC fn = dwm ? GetProcAddress(dwm,"DwmGetWindowAttribute") : NULL;
    memcpy(&window_attribute,&fn,sizeof fn);
  }
  DWORD cloaked = 0;
  return window_attribute && SUCCEEDED(window_attribute(hwnd,14 /* DWMWA_CLOAKED */,
                                                        &cloaked,sizeof cloaked)) && cloaked;
}

enum { SD_MAX_EXCLUDED = 24 };
static PVOID volatile overlay_hwnd;
static volatile LONG overlay_active;

typedef struct {
  DWORD parent;
  const int32_t *bounds;
  HWND *out; // NULL for the DXGI parent-only recheck.
  int count, cap;
} QccSearch;

static BOOL CALLBACK find_excluded(HWND hwnd, LPARAM data) {
  QccSearch *ctx = (QccSearch *)data;
  DWORD owner = 0;
  if (!IsWindowVisible(hwnd) || IsIconic(hwnd) || !GetWindowThreadProcessId(hwnd,&owner))
    return TRUE;
  WCHAR name[64];
  if (owner && owner == ctx->parent) {
    if (!GetWindowTextW(hwnd,name,64) || wcscmp(name,L"Quick Control Computer")) return TRUE;
  } else if (!ctx->out || owner != GetCurrentProcessId() ||
             !GetClassNameW(hwnd,name,64) || wcscmp(name,L"CommaSkydiveOverlay")) {
    return TRUE;
  }
  RECT r;
  const int32_t *b = ctx->bounds;
  if (!GetWindowRect(hwnd,&r) ||
      !sd_rects_intersect(r.left,r.top,r.right,r.bottom,b[0],b[1],b[0]+b[2],b[1]+b[3]) ||
      window_cloaked(hwnd)) return TRUE;
  if (ctx->out) ctx->out[ctx->count] = hwnd;
  return ++ctx->count < ctx->cap;
}

BOOL parent_qcc_on_monitor(const int32_t *bounds) {
  QccSearch search = {parent_process_id(),bounds,NULL,0,1};
  if (search.parent) EnumWindows(find_excluded,(LPARAM)&search);
  return search.count != 0;
}

static int collect_excluded_windows(const int32_t *bounds,HWND *out,int cap) {
  if (cap <= 0) return 0;
  QccSearch search = {parent_process_id(),bounds,out,0,cap};
  EnumWindows(find_excluded,(LPARAM)&search);
  // Paint can be queued before the overlay becomes visible to EnumWindows.
  if (search.count < cap && InterlockedCompareExchange(&overlay_active,0,0)) {
    HWND panel = InterlockedCompareExchangePointer(&overlay_hwnd,NULL,NULL);
    for (int i=0; i<search.count; ++i) if (out[i] == panel) return search.count;
    if (panel) out[search.count++] = panel;
  }
  return search.count;
}

static void close_mag(void);
#include "skydive_dxgi.h"
#include "skydive_mag.h"

int32_t sd_os_cursor_pos(int32_t *out_xy) {
  sd_ensure_dpi_aware();
  if (!out_xy) return -1;
  POINT pt;
  if (!GetCursorPos(&pt)) return -1;
  out_xy[0] = (int32_t)pt.x;
  out_xy[1] = (int32_t)pt.y;
  return 0;
}

typedef struct {
  HBITMAP bitmap;
  DWORD *pixels;
  int w, h;
} DibCache;

static DibCache capture_cache, overlay_cache, dismiss_cache;
static HBITMAP overlay_dib(HDC dc, int w, int h, DWORD **pixels);

static void free_dib(DibCache *cache) {
  if (cache->bitmap) DeleteObject(cache->bitmap);
  memset(cache, 0, sizeof(*cache));
}

// Each cache belongs to one thread and is deselected between draws.
static HBITMAP cached_dib(DibCache *cache, HDC dc, int w, int h) {
  if (cache->w != w || cache->h != h) {
    free_dib(cache);
    cache->bitmap = overlay_dib(dc, w, h, &cache->pixels);
    if (!cache->bitmap) return NULL;
    cache->w = w;
    cache->h = h;
  }
  return cache->bitmap;
}

void sd_os_capture_reset(void) { InterlockedExchange(&dx_reset,1); }

int32_t sd_os_capture_bgra(uint8_t *buf, int32_t w, int32_t h) {
  int64_t wall, mono, seq;
  return sd_os_capture_bgra_meta(buf, w, h, &wall, &mono, &seq);
}

static int32_t capture_after(uint8_t *buf, int32_t w, int32_t h,
                             int64_t *wall, int64_t *mono, int64_t *seq, int64_t fence, sd_grid *grid) {
  if (!buf || w <= 0 || h <= 0) return -1;
  RECT r;
  HMONITOR monitor = active_monitor(&r);
  int32_t b[4] = {r.left, r.top, r.right - r.left, r.bottom - r.top};
  if (b[2] <= 0 || b[3] <= 0) return -1;
  HDC screen = GetDC(NULL);
  if (!screen) return -1;
  HDC mem = CreateCompatibleDC(screen);
  if (!mem) { ReleaseDC(NULL, screen); return -1; }

  HBITMAP bmp = cached_dib(&capture_cache, mem, w, h);
  if (!bmp) {
    DeleteDC(mem);
    ReleaseDC(NULL, screen);
    return -1;
  }
  HGDIOBJ old = SelectObject(mem, bmp);
  if (!old || old == HGDI_ERROR) {
    DeleteDC(mem);
    ReleaseDC(NULL, screen);
    return -1;
  }
  SetStretchBltMode(mem, HALFTONE);
  SetBrushOrgEx(mem, 0, 0, NULL);
  HWND excluded[SD_MAX_EXCLUDED];
  int count = collect_excluded_windows(b,excluded,SD_MAX_EXCLUDED);
  sd_win_last_mag_error = 0;
  sd_win_last_capture_backend = SD_DXGI;
  static int64_t frame_seq = 1;
  BOOL draw_pointer = TRUE;
  BOOL ok = copy_dx(monitor,mem,w,h,b,mono,wall,fence,&draw_pointer,grid,(BYTE *)capture_cache.pixels,count);
  if (!ok) {
    // DXGI may have declined a frame because a panel opened mid-capture.
    if (!count) count = collect_excluded_windows(b,excluded,SD_MAX_EXCLUDED);
    if (count) {
      ok = copy_mag(mem,w,h,b,excluded,count,mono,wall);
      if (ok) sd_win_last_capture_backend = SD_MAG;
    }
  }
  if (!ok) {
    // Keep streaming on failure. GDI can include panels on a composited desktop.
    sd_win_last_capture_backend = SD_GDI;
    *wall = sd_now_ms();
    *mono = sd_mono_us();
    ok = StretchBlt(mem, 0, 0, w, h, screen, b[0], b[1], b[2], b[3], SRCCOPY);
  }
  if (ok) {
    *seq = frame_seq++;
    CURSORINFO ci;
    ci.cbSize = sizeof(ci);
    if (draw_pointer && GetCursorInfo(&ci) && (ci.flags & CURSOR_SHOWING)) {
      int cx = (int)((double)(ci.ptScreenPos.x - b[0]) * (double)w / (double)b[2]);
      int cy = (int)((double)(ci.ptScreenPos.y - b[1]) * (double)h / (double)b[3]);
      int iw = 0, ih = 0;
      ICONINFO ii;
      if (GetIconInfo(ci.hCursor, &ii)) {
        BITMAP icon;
        if (GetObjectW(ii.hbmColor ? ii.hbmColor : ii.hbmMask, sizeof icon, &icon)) {
          iw = MulDiv(icon.bmWidth, w, b[2]);
          ih = MulDiv(ii.hbmColor ? icon.bmHeight : icon.bmHeight/2, h, b[3]);
        }
        cx -= MulDiv((int)ii.xHotspot, w, b[2]);
        cy -= MulDiv((int)ii.yHotspot, h, b[3]);
        if (ii.hbmMask) DeleteObject(ii.hbmMask);
        if (ii.hbmColor) DeleteObject(ii.hbmColor);
      }
      DrawIconEx(mem, cx, cy, ci.hCursor, iw, ih, 0, NULL, DI_NORMAL);
    }
    GdiFlush();
    if (!grid || !gpu_frame) memcpy(buf, capture_cache.pixels, (size_t)w * (size_t)h * 4);
  }
  SelectObject(mem, old);
  DeleteDC(mem);
  ReleaseDC(NULL, screen);
  return ok ? (w * h * 4) : -1;
}

int32_t sd_os_capture_bgra_meta(uint8_t *buf, int32_t w, int32_t h,
                                int64_t *wall, int64_t *mono, int64_t *seq) {
  return capture_after(buf, w, h, wall, mono, seq, 0, NULL);
}

static LONG sd_absolute_axis(int32_t pos, int origin, int size) {
  double value = ((double)pos - origin) * 65535.0 / (double)(size > 1 ? size - 1 : 1);
  return value <= 0.0 ? 0 : value >= 65535.0 ? 65535 : (LONG)(value + 0.5);
}

int32_t sd_os_mouse_move(int32_t x, int32_t y) {
  sd_ensure_dpi_aware();
  INPUT inp;
  memset(&inp, 0, sizeof(inp));
  inp.type = INPUT_MOUSE;
  inp.mi.dx = sd_absolute_axis(x, GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_CXVIRTUALSCREEN));
  inp.mi.dy = sd_absolute_axis(y, GetSystemMetrics(SM_YVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN));
  inp.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
  return send_model_input(1, &inp, sizeof(INPUT)) == 1 ? 0 : -1;
}

int32_t sd_os_mouse_button(int32_t button, int32_t down, int32_t x, int32_t y) {
  if (sd_os_mouse_move(x, y) != 0 && down) return -1;
  DWORD flag = 0;
  uint32_t bit = 1u;
  if (button == 1) {
    flag = down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP;
    bit = 2u;
  } else if (button == 2) {
    flag = down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP;
    bit = 4u;
  } else {
    flag = down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP;
    bit = 1u;
  }
  INPUT inp;
  memset(&inp, 0, sizeof(inp));
  inp.type = INPUT_MOUSE;
  inp.mi.dwFlags = flag;
  if (send_model_input(1, &inp, sizeof(INPUT)) != 1) return -1;
  if (down) g_held_buttons |= bit;
  else g_held_buttons &= ~bit;
  return 0;
}

int32_t sd_os_mouse_button_clicks(int32_t button, int32_t down, int32_t x, int32_t y, int32_t count) {
  (void)count;
  return sd_os_mouse_button(button, down, x, y);
}

int32_t sd_os_mouse_scroll(int32_t dx_100, int32_t dy_100) {
  double dx = (double)dx_100 / 100.0;
  double dy = (double)dy_100 / 100.0;
  INPUT list[2];
  UINT count = 0;
  if (dy != 0) {
    memset(&list[count], 0, sizeof(INPUT));
    list[count].type = INPUT_MOUSE;
    list[count].mi.dwFlags = MOUSEEVENTF_WHEEL;
    list[count].mi.mouseData = (DWORD)sd_wheel_units(-dy, WHEEL_DELTA);
    count++;
  }
  if (dx != 0) {
    memset(&list[count], 0, sizeof(INPUT));
    list[count].type = INPUT_MOUSE;
    list[count].mi.dwFlags = MOUSEEVENTF_HWHEEL;
    list[count].mi.mouseData = (DWORD)sd_wheel_units(dx, WHEEL_DELTA);
    count++;
  }
  if (count == 0) return 0;
  return send_model_input(count, list, sizeof(INPUT)) == count ? 0 : -1;
}

static int is_extended_vk(WORD vk) {
  return (vk >= 0x21 && vk <= 0x28) ||
         (vk >= 0x2C && vk <= 0x2E) ||
         vk == VK_RCONTROL || vk == VK_RMENU || vk == 0x5B || vk == 0x5C || vk == 0x5D;
}

static sd_layout held_chars;
static int auto_shift;

static int held_shift(void) {
  for (int i = 0; i < g_held_vk_count; ++i) {
    WORD vk = g_held_vks[i];
    if (vk == VK_SHIFT || vk == VK_LSHIFT || vk == VK_RSHIFT) return 1;
  }
  return 0;
}

static WORD lookup_win_vk(const char *key) {
  if (!key || !key[0]) return 0;
  if (!key[1]) {
    char c = key[0];
    if (c >= 'a' && c <= 'z') return (WORD)('A' + (c - 'a'));
    if (c >= 'A' && c <= 'Z') return (WORD)c;
    if (c >= '0' && c <= '9') return (WORD)c;
    switch (c) {
      case '-': return 0xBD;
      case '=': case '+': return 0xBB;
      case '[': return 0xDB;
      case ']': return 0xDD;
      case '\\': return 0xDC;
      case ';': return 0xBA;
      case '\'': return 0xDE;
      case ',': return 0xBC;
      case '.': return 0xBE;
      case '/': return 0xBF;
      case '`': return 0xC0;
      case ' ': return VK_SPACE;
      default: break;
    }
  }
  struct { const char *name; WORD vk; } tbl[] = {
    {"right_ctrl", VK_RCONTROL}, {"right_alt", VK_RMENU}, {"right_cmd", VK_RWIN}, {"right_shift", VK_RSHIFT},
    {"plus", 0xBB},
    {"insert", 0x2D}, {"ins", 0x2D},
    {"capslock", 0x14},
    {"printscreen", 0x2C}, {"prtsc", 0x2C},
    {"enter", VK_RETURN}, {"return", VK_RETURN}, {"tab", VK_TAB},
    {"space", VK_SPACE}, {"backspace", VK_BACK}, {"escape", VK_ESCAPE},
    {"esc", VK_ESCAPE}, {"delete", VK_DELETE}, {"del", VK_DELETE},
    {"left", VK_LEFT}, {"arrowleft", VK_LEFT},
    {"right", VK_RIGHT}, {"arrowright", VK_RIGHT},
    {"up", VK_UP}, {"arrowup", VK_UP},
    {"down", VK_DOWN}, {"arrowdown", VK_DOWN},
    {"home", VK_HOME}, {"end", VK_END},
    {"pageup", VK_PRIOR}, {"page_up", VK_PRIOR},
    {"pagedown", VK_NEXT}, {"page_down", VK_NEXT},
    {"shift", VK_SHIFT}, {"ctrl", VK_CONTROL}, {"control", VK_CONTROL},
    {"alt", VK_MENU}, {"option", VK_MENU},
    {"win", VK_LWIN}, {"cmd", VK_LWIN}, {"command", VK_LWIN},
    {"meta", VK_LWIN}, {"super", VK_LWIN},
    {"apps", 0x5D}, {"menu", 0x5D},
    {"f1", VK_F1}, {"f2", VK_F2}, {"f3", VK_F3}, {"f4", VK_F4},
    {"f5", VK_F5}, {"f6", VK_F6}, {"f7", VK_F7}, {"f8", VK_F8},
    {"f9", VK_F9}, {"f10", VK_F10}, {"f11", VK_F11}, {"f12", VK_F12},
  };
  for (size_t i = 0; i < sizeof(tbl) / sizeof(tbl[0]); i++) {
    if (_stricmp(key, tbl[i].name) == 0) return tbl[i].vk;
  }
  return 0;
}

int32_t sd_os_key_event(const char *key, int32_t down) {
  unsigned c = key && key[0] && !key[1] ? sd_key_char((unsigned char)key[0]) : 0;
  sd_key mapped = held_chars.keys[c];
  if (c && !mapped.code_plus_one) {
    HWND window = GetForegroundWindow();
    DWORD thread = window ? GetWindowThreadProcessId(window,NULL) : 0;
    HKL layout = thread ? GetKeyboardLayout(thread) : NULL;
    if (!layout) layout = GetKeyboardLayout(0);
    if (layout) mapped = sd_scan_key(VkKeyScanExW((WCHAR)c,layout));
    if (!mapped.code_plus_one ||
        (MapVirtualKeyExW(mapped.code_plus_one-1,MAPVK_VK_TO_CHAR,layout) & 0x80000000u))
      return -1;
  }
  WORD vk = mapped.code_plus_one ? (WORD)(mapped.code_plus_one-1) : lookup_win_vk(key);
  if (vk == 0) return -1;
  if (down == 2) return 0;
  INPUT inp;
  memset(&inp, 0, sizeof(inp));
  inp.type = INPUT_KEYBOARD;
  inp.ki.wVk = vk;
  inp.ki.dwFlags = (is_extended_vk(vk) ? KEYEVENTF_EXTENDEDKEY : 0) | (down ? 0 : KEYEVENTF_KEYUP);
  int added_shift = down && sd_auto_shift(mapped,c,held_shift()) && !(GetAsyncKeyState(VK_SHIFT) & 0x8000);
  if (added_shift) {
    if (sd_os_key_event("shift",1)) return -1;
    auto_shift = 1;
  }
  if (send_model_input(1, &inp, sizeof(INPUT)) != 1) {
    if (added_shift) sd_os_key_event("shift",0);
    return -1;
  }
  if (!c && !strcmp(key,"shift")) auto_shift = 0;
  if (c) held_chars.keys[c] = down ? (sd_key){(uint16_t)(vk+1),mapped.shift} : (sd_key){0};
  if (down) {
    for (int i = 0; i < g_held_vk_count; ++i) if (g_held_vks[i] == vk) return 0;
    if (g_held_vk_count < 64) g_held_vks[g_held_vk_count++] = vk;
  } else {
    for (int32_t i = 0; i < g_held_vk_count; i++) {
      if (g_held_vks[i] == vk) {
        g_held_vks[i] = g_held_vks[--g_held_vk_count];
        break;
      }
    }
  }
  if (!down && c && auto_shift) {
    for (int i=32; i<127; ++i) if (held_chars.keys[i].shift) return 0;
    return sd_os_key_event("shift",0);
  }
  return 0;
}

int32_t sd_os_type_utf8(const char *utf8) {
  if (!utf8 || !utf8[0]) return 0;
  int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, NULL, 0);
  if (n <= 1) return -1;
  wchar_t *w = (wchar_t *)malloc(sizeof(wchar_t) * (size_t)n);
  if (!w) return -1;
  if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, w, n)) { free(w); return -1; }
  int prev_cr = 0;
  for (int i = 0; i < n - 1; i++) {
    WORD u = (WORD)w[i];
    if (prev_cr && u == 10) {
      prev_cr = 0;
      continue;
    }
    prev_cr = (u == 13);
    INPUT pair[4];
    memset(pair, 0, sizeof(pair));
    pair[0].type = INPUT_KEYBOARD;
    pair[1].type = INPUT_KEYBOARD;
    if (u == 10 || u == 13) {
      pair[0].ki.wVk = VK_RETURN;
      pair[1].ki.wVk = VK_RETURN;
      pair[1].ki.dwFlags = KEYEVENTF_KEYUP;
    } else if (u == 9) {
      pair[0].ki.wVk = VK_TAB;
      pair[1].ki.wVk = VK_TAB;
      pair[1].ki.dwFlags = KEYEVENTF_KEYUP;
    } else {
      pair[0].ki.wScan = u;
      pair[0].ki.dwFlags = KEYEVENTF_UNICODE;
      pair[1].ki.wScan = u;
      pair[1].ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
    }
    UINT count = 2;
    if (u >= 0xd800 && u <= 0xdbff && w[i+1] >= 0xdc00 && w[i+1] <= 0xdfff) {
      pair[2] = pair[0];
      pair[3] = pair[1];
      pair[2].ki.wScan = pair[3].ki.wScan = w[++i];
      count = 4;
    }
    if (sd_os_check_input_guardrail(NULL, 0)) { free(w); return -1; }
    UINT sent = send_model_input(count, pair, sizeof(INPUT));
    if (sent != count) {
      // An odd partial write leaves the last key down. Only send its release.
      if (sent < count && (sent & 1u)) send_model_input(1, &pair[sent], sizeof(INPUT));
      free(w);
      return -1;
    }
  }
  free(w);
  return 0;
}

int32_t sd_os_has_held_input(void) { return g_held_buttons || g_held_vk_count; }

int32_t sd_os_release_all(void) {
  int32_t cur[2] = {0, 0};
  sd_os_cursor_pos(cur);
  if (g_held_buttons & 1u) sd_os_mouse_button(0, 0, cur[0], cur[1]);
  if (g_held_buttons & 2u) sd_os_mouse_button(1, 0, cur[0], cur[1]);
  if (g_held_buttons & 4u) sd_os_mouse_button(2, 0, cur[0], cur[1]);
  auto_shift = 0;
  memset(&held_chars,0,sizeof held_chars);
  while (g_held_vk_count > 0) {
    WORD vk = g_held_vks[--g_held_vk_count];
    INPUT inp;
    memset(&inp, 0, sizeof(inp));
    inp.type = INPUT_KEYBOARD;
    inp.ki.wVk = vk;
    inp.ki.dwFlags = (is_extended_vk(vk) ? KEYEVENTF_EXTENDEDKEY : 0) | KEYEVENTF_KEYUP;
    send_model_input(1, &inp, sizeof(INPUT));
  }
  return 0;
}

#include "skydive_wasapi.h"

/* --- WinMM waveIn / waveOut --- */

static HWAVEIN g_win_in = NULL;
static ULONGLONG wave_progress, capture_retry;
static LONG deferred_route;
static WAVEHDR g_in_hdr[4];
static int16_t g_in_buf[4][960];
static int g_in_next = 0;
static HWAVEOUT g_win_out = NULL;

enum { MIC_NAME_BYTES = MAXPNAMELEN * 4 };

static int mic_name_utf8(UINT index, char name[MIC_NAME_BYTES]) {
  WAVEINCAPSW caps;
  if (waveInGetDevCapsW(index, &caps, sizeof(caps)) != MMSYSERR_NOERROR) return 0;
  caps.szPname[MAXPNAMELEN - 1] = L'\0';
  int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, caps.szPname, -1,
                                  name, MIC_NAME_BYTES, NULL, NULL);
  return bytes > 1 ? bytes - 1 : 0;
}

int32_t sd_os_list_mics(uint8_t *out_buf, int32_t out_cap) {
  if (!out_buf || out_cap <= 1) return 0;
  HRESULT init = CoInitializeEx(NULL,COINIT_MULTITHREADED);
  int bytes = 0;
  if (SUCCEEDED(init) || init == RPC_E_CHANGED_MODE)
    input_device(NULL,out_buf,out_cap,&bytes);
  if (SUCCEEDED(init)) CoUninitialize();
  if (bytes) return bytes;
  UINT n = waveInGetNumDevs();
  int32_t written = 0;
  for (UINT i = 0; i < n; i++) {
    char name[MIC_NAME_BYTES];
    int len = mic_name_utf8(i, name);
    if (!len || len + (written > 0) >= out_cap - written) continue;
    if (written > 0) out_buf[written++] = '\n';
    memcpy(out_buf + written, name, (size_t)len);
    written += len;
  }
  return written;
}

void sd_os_mic_close(void) {
  stop_wasapi();
  if (g_win_in) {
    waveInReset(g_win_in);
    for (int i = 0; i < 4; i++) {
      waveInUnprepareHeader(g_win_in, &g_in_hdr[i], sizeof(WAVEHDR));
    }
    waveInClose(g_win_in);
    g_win_in = NULL;
  }
}

static int open_wave_input(const char *device_name) {
  UINT device = WAVE_MAPPER;
  if (device_name && *device_name) {
    WCHAR wanted[1024];
    if (!MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,device_name,-1,wanted,1024)) return -1;
    UINT total = waveInGetNumDevs();
    int best = 0, matches = 0;
    for (UINT i = 0; i < total; ++i) {
      WAVEINCAPSW caps;
      if (waveInGetDevCapsW(i,&caps,sizeof caps) != MMSYSERR_NOERROR) continue;
      caps.szPname[MAXPNAMELEN-1] = 0;
      int rank = sd_wave_match(caps.szPname,wanted,MAXPNAMELEN-1);
      if (!rank || rank < best) continue;
      if (rank > best) { best = rank; matches = 0; }
      device = i;
      ++matches;
    }
    if (matches != 1) return -1;
  }
  WAVEFORMATEX wf;
  memset(&wf, 0, sizeof(wf));
  wf.wFormatTag = WAVE_FORMAT_PCM;
  wf.nChannels = 1;
  wf.nSamplesPerSec = 48000;
  wf.wBitsPerSample = 16;
  wf.nBlockAlign = 2;
  wf.nAvgBytesPerSec = 96000;
  if (waveInOpen(&g_win_in, device, &wf, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) {
    g_win_in = NULL;
    return -1;
  }
  for (int i = 0; i < 4; i++) {
    memset(&g_in_hdr[i], 0, sizeof(WAVEHDR));
    g_in_hdr[i].lpData = (LPSTR)g_in_buf[i];
    g_in_hdr[i].dwBufferLength = sizeof(g_in_buf[i]);
    if (waveInPrepareHeader(g_win_in, &g_in_hdr[i], sizeof(WAVEHDR)) != MMSYSERR_NOERROR ||
        waveInAddBuffer(g_win_in, &g_in_hdr[i], sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      sd_os_mic_close();
      return -1;
    }
  }
  g_in_next = 0;
  wave_progress = GetTickCount64();
  if (waveInStart(g_win_in) != MMSYSERR_NOERROR) { sd_os_mic_close(); return -1; }
  return 0;
}

int32_t sd_os_mic_open(const char *device_name) {
  sd_os_mic_close();
  if (start_wasapi(device_name)) return 0;
  return open_wave_input(device_name);
}

static unsigned recording_mask(void) {
  if (!g_win_in) return 0;
  unsigned ready = 0;
  for (int i = 0; i < 4; ++i) {
    if (g_in_hdr[i].dwFlags & WHDR_DONE) ready |= 1u << i;
  }
  return ready;
}

int32_t sd_os_mic_available_samples(void) {
  if (recover_wasapi(open_wave_input)) return -1;
  if (was.thread) {
    AcquireSRWLockShared(&was_lock);
    int n = was.count;
    ReleaseSRWLockShared(&was_lock);
    return n;
  }
  int32_t available = 0;
  for (unsigned ready = recording_mask(); ready; ready &= ready - 1) available += 960;
  return available;
}

int32_t sd_os_mic_read_pcm(int16_t *out_pcm, int32_t samples) {
  if (!out_pcm || samples <= 0) return 0;
  memset(out_pcm, 0, (size_t)samples * sizeof(int16_t));
  if (recover_wasapi(open_wave_input)) return -1;
  if (was.thread) {
    AcquireSRWLockExclusive(&was_lock);
    for (int i=0; i<samples && was.count; i++, was.count--) {
      out_pcm[i]=was.pcm[was.head];
      was.head=(was.head+1)%WAS_CAP;
    }
    ReleaseSRWLockExclusive(&was_lock);
    return samples;
  }
  int slot = mic_ready_slot(g_in_next, recording_mask());
  if (slot < 0) return samples;
  WAVEHDR *hdr = &g_in_hdr[slot];
  if (hdr->dwBytesRecorded) wave_progress = GetTickCount64();
  size_t bytes = (size_t)samples * sizeof(int16_t);
  if (bytes > hdr->dwBytesRecorded) bytes = hdr->dwBytesRecorded;
  if (bytes > sizeof(g_in_buf[slot])) bytes = sizeof(g_in_buf[slot]);
  memcpy(out_pcm, g_in_buf[slot], bytes);
  g_in_next = (slot + 1) % 4;
  hdr->dwBytesRecorded = 0;
  hdr->dwFlags &= ~WHDR_DONE;
  if (waveInAddBuffer(g_win_in, hdr, sizeof(*hdr)) != MMSYSERR_NOERROR) {
    hdr->dwFlags &= ~WHDR_DONE;
    sd_os_diag_log("mic_requeue_failed");
  }
  return samples;
}

#define SD_WIN_OUT_SLOTS 16
static WAVEHDR g_out_hdr[SD_WIN_OUT_SLOTS];
static int16_t g_out_buf[SD_WIN_OUT_SLOTS][960];
static int g_out_in_use[SD_WIN_OUT_SLOTS];

int32_t sd_os_voice_processed(void) { return output.render ? 2 : 0; }
static int play_pcm(const int16_t *pcm, int32_t samples, int cue) {
  if (samples > 960) return -1;
  if (!pcm || samples <= 0) return 0;
  if (!g_win_out && (output.render || open_render())) return write_render(pcm,(UINT32)samples,cue);
  if (!g_win_out) {
    WAVEFORMATEX wf;
    memset(&wf, 0, sizeof(wf));
    wf.wFormatTag = WAVE_FORMAT_PCM;
    wf.nChannels = 1;
    wf.nSamplesPerSec = 48000;
    wf.wBitsPerSample = 16;
    wf.nBlockAlign = 2;
    wf.nAvgBytesPerSec = 96000;
    if (waveOutOpen(&g_win_out, WAVE_MAPPER, &wf, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) {
      g_win_out = NULL;
      return -1;
    }
    memset(g_out_hdr, 0, sizeof(g_out_hdr));
    memset(g_out_in_use, 0, sizeof(g_out_in_use));
  }
  int slot = -1;
  for (int i = 0; i < SD_WIN_OUT_SLOTS; i++) {
    if (g_out_in_use[i] && (g_out_hdr[i].dwFlags & WHDR_DONE)) {
      if (waveOutUnprepareHeader(g_win_out, &g_out_hdr[i], sizeof(WAVEHDR)) != MMSYSERR_NOERROR)
        return -1;
      g_out_in_use[i] = 0;
    }
    if (!g_out_in_use[i] && slot < 0) {
      slot = i;
    }
  }
  if (slot < 0) {
    return -2;
  }
  int32_t n = samples > 960 ? 960 : samples;
  DWORD bytes = (DWORD)n * (DWORD)sizeof(int16_t);
  memcpy(g_out_buf[slot], pcm, bytes);
  memset(&g_out_hdr[slot], 0, sizeof(WAVEHDR));
  g_out_hdr[slot].lpData = (LPSTR)g_out_buf[slot];
  g_out_hdr[slot].dwBufferLength = bytes;
  if (waveOutPrepareHeader(g_win_out, &g_out_hdr[slot], sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
    return -1;
  }
  if (waveOutWrite(g_win_out, &g_out_hdr[slot], sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
    waveOutUnprepareHeader(g_win_out, &g_out_hdr[slot], sizeof(WAVEHDR));
    return -1;
  }
  g_out_in_use[slot] = 1;
  return n;
}

int32_t sd_os_audio_play_pcm(const int16_t *pcm, int32_t samples) {
  return play_pcm(pcm,samples,0);
}

int32_t sd_os_audio_reset(void) {
  int rc = 0;
  if (output.client) {
    if (FAILED(IAudioClient_Stop(output.client)) || FAILED(IAudioClient_Reset(output.client))) {
      close_render();
      return -1;
    }
    output.playing = 0;
  }
  if (g_win_out) {
    if (waveOutReset(g_win_out) != MMSYSERR_NOERROR) rc = -1;
    for (int i = 0; i < SD_WIN_OUT_SLOTS; i++) {
      if (g_out_in_use[i]) {
        if (waveOutUnprepareHeader(g_win_out,&g_out_hdr[i],sizeof(WAVEHDR)) != MMSYSERR_NOERROR) rc = -1;
        else g_out_in_use[i] = 0;
      }
    }
  }
  return rc;
}

static int close_output(void) {
  int rc = close_render();
  if (g_win_out) {
    rc = sd_os_audio_reset();
    if (waveOutClose(g_win_out) != MMSYSERR_NOERROR) return -1;
    g_win_out = NULL;
  }
  return rc;
}

void sd_os_audio_unwatch(void) {
  unwatch_routes();
  deferred_route = 0;
  capture_retry = 0;
  capture_recovered = 0;
}

int32_t sd_os_audio_close(void) {
  return close_output();
}

int32_t sd_os_route_changed(void) {
  watch_routes();
  LONG flags = InterlockedExchange(&route_flags,0) | deferred_route;
  deferred_route = 0;
  // State/removal notifications have no flow. Probe only the live stream,
  // so an unrelated endpoint does not interrupt playback.
  UINT32 queued;
  if ((flags & SD_ENDPOINT) && output.client &&
      FAILED(IAudioClient_GetCurrentPadding(output.client,&queued))) flags |= SD_RENDER;
  if ((flags & SD_RENDER) && close_output() < 0) sd_os_diag_log("audio_route_close_failed");

  // waveIn can stop completing buffers without reporting an error. Give queued
  // buffers priority, including after a long pause in the host's pump.
  ULONGLONG now = GetTickCount64();
  // Report a backend switch without reopening the recovered input.
  int reset_echo = capture_recovered ? SD_RESET_ECHO : 0;
  capture_recovered = 0;
  if (!g_win_in && !was.thread) return flags & (SD_CAPTURE | SD_RENDER);
  ULONGLONG grace = flags & (SD_ENDPOINT | SD_CAPTURE) ? 500 : 1500;
  int stalled = g_win_in && now - wave_progress >= grace && !recording_mask();
  if (now < capture_retry) deferred_route = flags & (SD_CAPTURE | SD_ENDPOINT);
  if (!sd_reopen_capture(flags,was.name[0] != 0,g_win_in != NULL,stalled,now,capture_retry))
    return (flags & SD_RENDER) | reset_echo;
  capture_retry = now + 2000;
  return SD_CAPTURE | (flags & SD_RENDER);
}

// Microsoft's gdiplus.h requires C++. Use the system DLL's flat C ABI on
// both toolchains so the MinGW gate checks the same calls as the MSVC build.
typedef float REAL;
typedef UINT32 ARGB;
typedef struct { REAL x, y; } GpPointF;
typedef struct { UINT32 version; void *callback; BOOL no_thread, no_codecs; } GdiplusStartupInput;
typedef struct GpImage GpImage, GpBitmap;
typedef struct GpBrush GpBrush, GpSolidFill;
typedef struct GpGraphics GpGraphics;
typedef struct GpPen GpPen;
typedef struct GpPath GpPath;
enum {
  Ok = 0, FillModeWinding = 1, UnitPixel = 2, LineCapFlat = 0, LineCapRound = 2, LineJoinRound = 2,
  SmoothingModeAntiAlias = 4, PixelFormat32bppPARGB = 0x000e200b
};
int WINAPI GdiplusStartup(ULONG_PTR *, const GdiplusStartupInput *, void *);
void WINAPI GdiplusShutdown(ULONG_PTR);
int WINAPI GdipCreateBitmapFromScan0(int, int, int, int, BYTE *, GpBitmap **);
int WINAPI GdipGetImageGraphicsContext(GpImage *, GpGraphics **);
int WINAPI GdipDisposeImage(GpImage *);
int WINAPI GdipDeleteGraphics(GpGraphics *);
int WINAPI GdipSetSmoothingMode(GpGraphics *, int);
int WINAPI GdipCreatePath(int, GpPath **);
int WINAPI GdipAddPathArcI(GpPath *, int, int, int, int, REAL, REAL);
int WINAPI GdipClosePathFigure(GpPath *);
int WINAPI GdipDeletePath(GpPath *);
int WINAPI GdipCreateSolidFill(ARGB, GpSolidFill **);
int WINAPI GdipSetSolidFillColor(GpSolidFill *, ARGB);
int WINAPI GdipDeleteBrush(GpBrush *);
int WINAPI GdipCreatePen1(ARGB, REAL, int, GpPen **);
int WINAPI GdipSetPenColor(GpPen *, ARGB);
int WINAPI GdipSetPenWidth(GpPen *, REAL);
int WINAPI GdipSetPenLineJoin(GpPen *, int);
int WINAPI GdipSetPenStartCap(GpPen *, int);
int WINAPI GdipSetPenEndCap(GpPen *, int);
int WINAPI GdipDeletePen(GpPen *);
int WINAPI GdipFillPath(GpGraphics *, GpBrush *, GpPath *);
int WINAPI GdipDrawPath(GpGraphics *, GpPen *, GpPath *);
int WINAPI GdipDrawImageRectI(GpGraphics *, GpImage *, int, int, int, int);
int WINAPI GdipFillEllipse(GpGraphics *, GpBrush *, REAL, REAL, REAL, REAL);
int WINAPI GdipDrawEllipse(GpGraphics *, GpPen *, REAL, REAL, REAL, REAL);
int WINAPI GdipDrawPolygon(GpGraphics *, GpPen *, const GpPointF *, int);
int WINAPI GdipFillPolygon(GpGraphics *, GpBrush *, const GpPointF *, int, int);
int WINAPI GdipFillRectangle(GpGraphics *, GpBrush *, REAL, REAL, REAL, REAL);
int WINAPI GdipDrawRectangle(GpGraphics *, GpPen *, REAL, REAL, REAL, REAL);
int WINAPI GdipDrawLine(GpGraphics *, GpPen *, REAL, REAL, REAL, REAL);

int WINAPI GdipAddPathBezier(GpPath *, REAL, REAL, REAL, REAL, REAL, REAL, REAL, REAL);
int WINAPI GdipAddPathLine(GpPath *, REAL, REAL, REAL, REAL);

// Only the array produced by encode_annotations_json crosses this boundary.
// Decode the entire string once, then unescape in place without a label size limit.
typedef struct {
  WCHAR *kind, *color, *text, *style, *id;
  double stroke, opacity;
  int count;
  GpPointF *points;
  double x, y, w, h, x2, y2;
} OverlayShape;

static WCHAR *overlay_string(WCHAR **cursor) {
  WCHAR *p = *cursor;
  if (*p++ != L'"') return NULL;
  WCHAR *start = p, *dst = p;
  while (*p && *p != L'"') {
    WCHAR c = *p++;
    if (c == L'\\') {
      c = *p++;
      switch (c) {
        case L'"': case L'\\': case L'/': break;
        case L'b': c = L'\b'; break;
        case L'f': c = L'\f'; break;
        case L'n': c = L'\n'; break;
        case L'r': c = L'\r'; break;
        case L't': c = L'\t'; break;
        case L'u':
          c = 0;
          for (int i = 0; i < 4; ++i) {
            WCHAR d = *p++;
            c <<= 4;
            if (d >= '0' && d <= '9') c |= d - '0';
            else if (d >= 'a' && d <= 'f') c |= d - 'a' + 10;
            else if (d >= 'A' && d <= 'F') c |= d - 'A' + 10;
            else return NULL;
          }
          if (!c) c = 0xfffd;
          break;
        default: return NULL;
      }
    }
    *dst++ = c;
  }
  if (!*p) return NULL;
  *dst = 0;
  *cursor = p + 1;
  return start;
}

static BOOL overlay_shape(WCHAR **cursor, OverlayShape *a) {
  a->opacity = 1;
  a->stroke = 3;
  WCHAR *p = *cursor;
  if (*p++ != '{') return FALSE;
  do {
    WCHAR *key = overlay_string(&p);
    if (!key || *p++ != ':') return FALSE;
    if (*p == '"') {
      WCHAR *value = overlay_string(&p);
      if (!value) return FALSE;
      if (!wcscmp(key, L"kind")) a->kind = value;
      else if (!wcscmp(key, L"color")) a->color = value;
      else if (!wcscmp(key, L"text")) a->text = value;
      else if (!wcscmp(key, L"id")) a->id = value;
      else if (!wcscmp(key, L"style")) a->style = value;
    } else if (!wcscmp(key, L"points") && *p == '[') {
      ++p;
      if (*p != ']') {
        a->points = calloc(2048, sizeof(GpPointF));
        if (!a->points) return FALSE;
        for (;;) {
          if (a->count >= 2048 || *p++ != '[') return FALSE;
          WCHAR *end;
          double x = wcstod(p,&end);
          if (end == p || *end != ',' || !isfinite(x)) return FALSE;
          p = end + 1;
          double y = wcstod(p,&end);
          if (end == p || *end != ']' || !isfinite(y)) return FALSE;
          a->points[a->count].x = (REAL)x;
          a->points[a->count++].y = (REAL)y;
          p = end + 1;
          if (*p != ',') break;
          ++p;
        }
      }
      if (*p++ != ']') return FALSE;
    } else {
      WCHAR *end;
      double n = wcstod(p, &end);
      if (end == p || !isfinite(n)) return FALSE;
      p = end;
      if (!wcscmp(key, L"x")) a->x = n;
      else if (!wcscmp(key, L"y")) a->y = n;
      else if (!wcscmp(key, L"w")) a->w = n;
      else if (!wcscmp(key, L"h")) a->h = n;
      else if (!wcscmp(key, L"stroke_w")) a->stroke = n;
      else if (!wcscmp(key, L"opacity")) a->opacity = n;
      else if (!wcscmp(key, L"x2")) a->x2 = n;
      else if (!wcscmp(key, L"y2")) a->y2 = n;
    }
    if (*p != ',') break;
    ++p;
  } while (TRUE);
  if (*p != '}') return FALSE;
  *cursor = p + 1;
  return a->kind && a->color && a->text;
}

static ARGB overlay_rgb(const WCHAR *name, double opacity) {
  char ascii[10];
  uint8_t rgba[4];
  int n = WideCharToMultiByte(CP_UTF8,0,name,-1,ascii,sizeof ascii,NULL,NULL);
  sd_parse_color(n ? ascii : NULL,rgba);
  return ((ARGB)(rgba[3]*fmin(1,fmax(0,opacity)))<<24) |
         ((ARGB)rgba[0]<<16) | ((ARGB)rgba[1]<<8) | rgba[2];
}

static HBITMAP overlay_dib(HDC dc, int w, int h, DWORD **pixels) {
  BITMAPINFO info = {0};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = w;
  info.bmiHeader.biHeight = -h;
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  return CreateDIBSection(dc, &info, DIB_RGB_COLORS, (void **)pixels, NULL, 0);
}

static void overlay_card(GpGraphics *g, int x, int y, int w, int h, int dpi) {
  GpPath *path = NULL;
  GpSolidFill *fill = NULL;
  GpPen *pen = NULL;
  if (GdipCreatePath(FillModeWinding, &path) != Ok) return;
  int d = max(2, min(MulDiv(20,dpi,96), min(w, h)));
  GdipAddPathArcI(path, x, y, d, d, 180, 90);
  GdipAddPathArcI(path, x+w-d, y, d, d, 270, 90);
  GdipAddPathArcI(path, x+w-d, y+h-d, d, d, 0, 90);
  GdipAddPathArcI(path, x, y+h-d, d, d, 90, 90);
  GdipClosePathFigure(path);
  if (GdipCreateSolidFill(0xeb141820, &fill) == Ok) {
    GdipFillPath(g, fill, path);
    GdipDeleteBrush(fill);
  }
  if (GdipCreatePen1(0x47ffffff, max(1.0f, dpi / 96.0f), UnitPixel, &pen) == Ok) {
    GdipDrawPath(g, pen, path);
    GdipDeletePen(pen);
  }
  GdipDeletePath(path);
}

static void overlay_text(GpGraphics *g, HDC dc, WCHAR *text, int x, int y, int sw, int sh, int dpi,
                         OverlayRect *placed, int *placed_count) {
  int px = MulDiv(12,dpi,96), py = MulDiv(8,dpi,96);
  int max_w = sw - 32 - 2*px, max_h = sh - 32 - 2*py;
  if (!*text || max_w <= 0 || max_h <= 0) return;
  UINT flags = DT_WORDBREAK | DT_NOPREFIX | DT_EDITCONTROL | DT_EXPANDTABS;
  int limit = min(MulDiv(420, dpi, 96), max_w);
  for (int pt = 14; pt >= 6; --pt) {
    HFONT font = CreateFontW(-MulDiv(pt, dpi, 72), 0, 0, 0, FW_SEMIBOLD, 0, 0, 0,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
        DEFAULT_PITCH | FF_SWISS, L"Segoe UI");
    if (!font) return;
    HGDIOBJ old = SelectObject(dc, font);
    RECT r = {0, 0, limit, 0};
    DrawTextW(dc, text, -1, &r, flags | DT_CALCRECT);
    if (r.bottom <= max_h || pt == 6) {
      int w = min(limit, max(1, r.right)), h = min(max_h, max(1, r.bottom));
      int card_w = w + 2*px, card_h = h + 2*py;
      OverlayRect card;
      if (!overlay_place(x, y, card_w, card_h, sw, sh, MulDiv(8, dpi, 96), placed, *placed_count, &card)) {
        SelectObject(dc, old);
        DeleteObject(font);
        return;
      }
      placed[(*placed_count)++] = card;
      x = card.left;
      y = card.top;
      overlay_card(g, x, y, card_w, card_h, dpi);
      // GDI clears alpha. Render only glyph coverage into a separate black
      // mask, then premultiply the foreground and composite over the card.
      DWORD *bits = NULL;
      HBITMAP mask = overlay_dib(dc, w, h, &bits);
      if (mask) {
        HGDIOBJ prev = SelectObject(dc, mask);
        memset(bits, 0, (size_t)w*h*4);
        SetBkMode(dc, TRANSPARENT);
        SetTextColor(dc, RGB(255,255,255));
        RECT area = {0, 0, w, h};
        DrawTextW(dc, text, -1, &area, flags);
        GdiFlush();
        SelectObject(dc, prev);
        for (int i = 0; i < w*h; ++i) {
          DWORD a = bits[i] & 255;
          bits[i] = (a<<24) | ((248*a/255)<<16) | ((250*a/255)<<8) | (252*a/255);
        }
        GpBitmap *glyphs = NULL;
        if (GdipCreateBitmapFromScan0(w, h, w*4, PixelFormat32bppPARGB, (BYTE *)bits, &glyphs) == Ok) {
          GdipDrawImageRectI(g, glyphs, x+px, y+py, w, h);
          GdipDisposeImage(glyphs);
        }
        DeleteObject(mask);
      }
    }
    SelectObject(dc, old);
    DeleteObject(font);
    if (r.bottom <= max_h) break;
  }
}

static void overlay_pointer(GpGraphics *g, REAL x, REAL y, int dpi) {
  REAL scale = (dpi > 0 ? (REAL)dpi : 96.0f) / 96.0f;
  REAL r = 14 * scale;
  REAL u = 30.8f * scale / 101;
  GpPointF arrow[] = {{x,y}, {x+58*u,y+23*u}, {x+30*u,y+33*u}, {x+21*u,y+62*u}};
  GpSolidFill *fill = NULL;
  GpPen *pen = NULL;
  if (GdipCreateSolidFill(0x141040f2, &fill) != Ok) return;
  GdipFillEllipse(g, fill, x-r, y-r, 2*r, 2*r);
  if (GdipCreatePen1(0x731040f2, scale, UnitPixel, &pen) == Ok) {
    GdipDrawEllipse(g, pen, x-r, y-r, 2*r, 2*r);
    GdipSetPenColor(pen, 0xffffffff);
    GdipSetPenWidth(pen, 4 * scale);
    GdipSetPenLineJoin(pen, LineJoinRound);
    GdipDrawPolygon(g, pen, arrow, 4);
    GdipDeletePen(pen);
  }
  GdipSetSolidFillColor(fill, 0xff1040f2);
  GdipFillPolygon(g, fill, arrow, 4, FillModeWinding);
  GdipDeleteBrush(fill);
}

typedef struct {
  BOOL visible;
  double x, y;
  int count;
  OverlayShape shapes[512];
  WCHAR json[1];
} OverlayFrame;

static SdHits hits;
static SdMotion motion;
static OverlayFrame *current;
static HWND dismiss_hwnd;
static char hovered[SD_ID_CAP], dismissed[SD_ID_CAP];
static SRWLOCK dismiss_lock = SRWLOCK_INIT;

static void record_hit(WCHAR *id, OverlayRect r) {
  char value[SD_ID_CAP];
  if (id && WideCharToMultiByte(CP_UTF8,0,id,-1,value,sizeof value,NULL,NULL))
    sd_hit_add(&hits,value,r);
}

static void free_current(void) {
  if (!current) return;
  for (int i=0; i<current->count; i++) free(current->shapes[i].points);
  free(current);
  current = NULL;
}

static void overlay_draw(GpGraphics *g, HDC dc, OverlayFrame *frame, int sw, int sh, int dpi) {
  GdipSetSmoothingMode(g, SmoothingModeAntiAlias);
  hits.count = 0;
  OverlayShape labels[512];
  int label_count = 0;
  for (int i=0; i<frame->count; ++i) {
    OverlayShape a = frame->shapes[i];
    REAL x = a.x*sw, y = a.y*sh, w = a.w*sw, h = a.h*sh;
    if (!wcscmp(a.kind, L"label")) {
      labels[label_count++] = a;
    } else {
      GpPen *pen = NULL;
      ARGB rgb = overlay_rgb(a.color,a.opacity);
      OverlayRect bounds = {(int)x,(int)y,(int)(x+w),(int)(y+h)};
      BOOL platter = a.style && !wcscmp(a.style,L"platter");
      if (!platter && GdipCreatePen1(rgb, max(1.0f, (REAL)a.stroke * dpi / 96.0f), UnitPixel, &pen) != Ok) continue;
      if (platter) {
        overlay_card(g,(int)x,(int)y,(int)w,(int)h,dpi);
      } else if (a.count >= 2 && !wcscmp(a.kind,L"ink")) {
        BOOL marker = a.style && !wcscmp(a.style,L"marker");
        GdipSetPenStartCap(pen, marker ? LineCapFlat : LineCapRound);
        GdipSetPenEndCap(pen, marker ? LineCapFlat : LineCapRound);
        GdipSetPenLineJoin(pen, LineJoinRound);
        GpPath *path = NULL;
        if (GdipCreatePath(FillModeWinding,&path)==Ok) {
          REAL px=x, py=y, qx=x, qy=y;
          for (int j=1; j<a.count; ++j) {
            REAL nx=(REAL)(a.points[j].x*sw), ny=(REAL)(a.points[j].y*sh);
            REAL mx=(qx+nx)/2, my=(qy+ny)/2;
            bounds.left = min(bounds.left,(int)floor(nx)); bounds.right = max(bounds.right,(int)ceil(nx));
            bounds.top = min(bounds.top,(int)floor(ny)); bounds.bottom = max(bounds.bottom,(int)ceil(ny));
            // Same midpoint quadratics as Core Graphics, elevated to cubics.
            GdipAddPathBezier(path,px,py,px+(qx-px)*2/3,py+(qy-py)*2/3,
                              mx+(qx-mx)*2/3,my+(qy-my)*2/3,mx,my);
            px=mx; py=my; qx=nx; qy=ny;
          }
          GdipAddPathLine(path,px,py,qx,qy);
          GdipDrawPath(g,pen,path);
          GdipDeletePath(path);
        }
      } else if (!wcscmp(a.kind, L"box") || !wcscmp(a.kind,L"fill")) {
        BOOL solid = !wcscmp(a.kind,L"fill");
        GpSolidFill *fill = NULL;
        if (GdipCreateSolidFill(solid ? rgb : overlay_rgb(a.color,a.opacity*.1), &fill) == Ok) {
          GdipFillRectangle(g, fill, x, y, w, h);
          GdipDeleteBrush(fill);
        }
        if (!solid) GdipDrawRectangle(g, pen, x, y, w, h);
      } else if (!wcscmp(a.kind, L"circle")) {
        bounds.left = (int)(x-w); bounds.top = (int)(y-h);
        GdipDrawEllipse(g, pen, x-w, y-h, 2*w, 2*h);
      } else if (!wcscmp(a.kind, L"line")) {
        GdipSetPenStartCap(pen, LineCapRound);
        GdipSetPenEndCap(pen, LineCapRound);
        double u = a.x2*sw, v = a.y2*sh;
        BOOL arrow = a.style && !wcscmp(a.style,L"arrow");
        SdLine line = sd_line_geometry(x,y,u,v,arrow ? dpi/8.0 : 0);
        bounds = line.bounds;
        GdipDrawLine(g, pen, x, y, u, v);
        if (arrow) {
          for (int j=0; j<2; ++j)
            GdipDrawLine(g,pen,u,v,line.wing_x[j],line.wing_y[j]);
        }
      }
      record_hit(a.id,bounds);
      if (pen) GdipDeletePen(pen);
    }
  }
  OverlayRect placed[64];
  int placed_count = 0;
  for (int i = 0; i < label_count; ++i) {
    OverlayShape *a = &labels[i];
    int old = placed_count;
    overlay_text(g, dc, a->text, (int)(a->x*sw), (int)(a->y*sh), sw, sh, dpi, placed, &placed_count);
    if (old < placed_count) record_hit(a->id,placed[old]);
  }
  for (int i=0; i<4; ++i) {
    if (!motion.ripple_end[i]) continue;
    double t = fmax(0,(motion.ripple_end[i]-sd_mono_us())/220000.0);
    REAL r = (REAL)((28-20*t)*dpi/96.0);
    GpPen *pen = NULL;
    if (GdipCreatePen1(((ARGB)(180*t)<<24)|0x777777,dpi/48.f,UnitPixel,&pen)==Ok) {
      GdipDrawEllipse(g,pen,motion.rx[i]*sw-r,motion.ry[i]*sh-r,2*r,2*r);
      GdipDeletePen(pen);
    }
  }
  if (frame->visible) overlay_pointer(g, motion.x*sw, motion.y*sh, dpi);
}

// One pending frame, replaced in place when commands arrive faster than paint.
// The producer never lends the window thread a Pion string.
static SRWLOCK overlay_lock = SRWLOCK_INIT;
static OverlayFrame *overlay_pending;

static BOOL overlay_failed = FALSE;
enum { SD_PAINT = WM_APP + 1, SD_CLEAR, SD_HOVER, SD_RIPPLE };

static OverlayFrame *overlay_exchange(OverlayFrame *next) {
  AcquireSRWLockExclusive(&overlay_lock);
  OverlayFrame *old = overlay_pending;
  overlay_pending = next;
  ReleaseSRWLockExclusive(&overlay_lock);
  return old;
}

static void draw_dismiss(GpGraphics *g, REAL d) {
  GdipSetSmoothingMode(g,SmoothingModeAntiAlias);
  GpSolidFill *fill = NULL;
  GpPen *pen = NULL;
  if (GdipCreateSolidFill(0xf0333333,&fill)==Ok) {
    GdipFillEllipse(g,fill,.5f,.5f,d-1,d-1);
    GdipDeleteBrush(fill);
  }
  if (GdipCreatePen1(0xffffffff,d/12,UnitPixel,&pen)==Ok) {
    REAL a=d/3, b=d-a;
    GdipSetPenStartCap(pen,LineCapRound);
    GdipSetPenEndCap(pen,LineCapRound);
    GdipDrawLine(g,pen,a,a,b,b);
    GdipDrawLine(g,pen,b,a,a,b);
    GdipDeletePen(pen);
  }
}

static void present_layer(HWND hwnd, OverlayFrame *frame, DibCache *cache,
                          POINT dest, int sw, int sh, int dpi) {
  HDC dc = CreateCompatibleDC(NULL);
  if (!dc) return;
  HBITMAP dib = cached_dib(cache, dc, sw, sh);
  DWORD *bits = cache->pixels;
  if (dib) {
    GpBitmap *bitmap = NULL;
    memset(bits, 0, (size_t)sw*sh*4);
    if (GdipCreateBitmapFromScan0(sw, sh, sw*4, PixelFormat32bppPARGB, (BYTE *)bits, &bitmap) == Ok) {
      GpGraphics *g = NULL;
      if (GdipGetImageGraphicsContext(bitmap, &g) == Ok) {
        if (hwnd == dismiss_hwnd) draw_dismiss(g,(REAL)sw);
        else if (frame) overlay_draw(g, dc, frame, sw, sh, dpi);
        GdipDeleteGraphics(g);
      }
      GdipDisposeImage(bitmap);
      HGDIOBJ prev = SelectObject(dc, dib);
      POINT origin = {0, 0};
      SIZE size = {sw, sh};
      BLENDFUNCTION blend = {AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
      if (UpdateLayeredWindow(hwnd, NULL, &dest, &size, dc, &origin, 0, &blend, ULW_ALPHA) && (frame || hwnd == dismiss_hwnd))
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
      SelectObject(dc, prev);
    }
  }
  DeleteDC(dc);
}

static void overlay_present(HWND hwnd, OverlayFrame *frame) {
  RECT r;
  HMONITOR monitor = active_monitor(&r);
  POINT dest = {r.left,r.top};
  present_layer(hwnd,frame,&overlay_cache,dest,r.right-r.left,r.bottom-r.top,monitor_dpi(monitor));
}

static volatile LONG hover_pending;
static void hover_dismiss(HWND hwnd) {
  POINT point;
  RECT rect;
  AcquireSRWLockShared(&dismiss_lock);
  BOOL pending = dismissed[0] != 0;
  ReleaseSRWLockShared(&dismiss_lock);
  if (pending || !hits.count || !GetWindowRect(hwnd,&rect) || !GetCursorPos(&point)) {
    if (dismiss_hwnd && IsWindowVisible(dismiss_hwnd)) ShowWindow(dismiss_hwnd,SW_HIDE);
    return;
  }
  int radius = MulDiv(10,monitor_dpi(MonitorFromWindow(hwnd,MONITOR_DEFAULTTOPRIMARY)),96);
  RECT old;
  BOOL visible = dismiss_hwnd && IsWindowVisible(dismiss_hwnd) && GetWindowRect(dismiss_hwnd,&old);
  const SdHit *hit = NULL;
  if (visible && hypot(point.x - (old.left+old.right)*.5, point.y - (old.top+old.bottom)*.5)
      <= (old.right-old.left)*.5)
    hit = sd_visible_hit(&hits,hovered);
  if (!hit) hit = sd_hit_at(&hits,point.x-rect.left,point.y-rect.top,radius);
  if (!hit) {
    if (dismiss_hwnd && IsWindowVisible(dismiss_hwnd)) ShowWindow(dismiss_hwnd,SW_HIDE);
    return;
  }
  int d = 2*radius;
  int x = max(rect.left,min(rect.right-d,rect.left+hit->rect.right-radius));
  int y = max(rect.top,min(rect.bottom-d,rect.top+hit->rect.top-radius));
  if (!dismiss_hwnd) {
    dismiss_hwnd = CreateWindowExW(WS_EX_LAYERED|WS_EX_TOPMOST|WS_EX_TOOLWINDOW|WS_EX_NOACTIVATE,
      L"CommaSkydiveOverlay",L"",WS_POPUP,x,y,d,d,hwnd,NULL,GetModuleHandleW(NULL),NULL);
    if (!dismiss_hwnd) return;
  }
  strcpy(hovered,hit->id);
  if (!visible || old.left!=x || old.top!=y || old.right-old.left!=d) {
    POINT dest = {x,y};
    present_layer(dismiss_hwnd,NULL,&dismiss_cache,dest,d,d,0);
  }
}

static LRESULT CALLBACK overlay_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  if (hwnd == dismiss_hwnd) {
    if (msg == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
    if (msg == WM_LBUTTONDOWN) {
      AcquireSRWLockExclusive(&dismiss_lock);
      if (!dismissed[0]) strcpy(dismissed,hovered);
      ReleaseSRWLockExclusive(&dismiss_lock);
      ShowWindow(hwnd,SW_HIDE);
      return 0;
    }
    return DefWindowProcW(hwnd,msg,wp,lp);
  }
  if (msg == SD_HOVER) {
    InterlockedExchange(&hover_pending,0);
    hover_dismiss(hwnd);
    return 0;
  }
  if (msg == SD_RIPPLE && current) {
    int start = !sd_animating(&motion);
    sd_ripple(&motion,wp/1000000.0,lp/1000000.0,sd_mono_us());
    if (start) SetTimer(hwnd,1,16,NULL);
    return 0;
  }
  if (msg == WM_TIMER && wp == 1 && current && sd_animating(&motion)) {
    RECT r;
    GetClientRect(hwnd,&r);
    sd_step(&motion,r.right,r.bottom,sd_mono_us());
    if (!sd_animating(&motion)) KillTimer(hwnd,1);
    overlay_present(hwnd,current);
    return 0;
  }
  if (msg == SD_PAINT) {
    OverlayFrame *frame = overlay_exchange(NULL);
    if (!frame) return 0;
    int was_animating = sd_animating(&motion);
    sd_target(&motion,current && current->visible && frame->visible,frame->x,frame->y);
    free_current();
    current = frame;
    WCHAR *p = frame->json;
    if (*p++ == '[') {
      while (frame->count < 512 && *p != ']') {
        OverlayShape *a = &frame->shapes[frame->count];
        if (!overlay_shape(&p,a)) { free(a->points); break; }
        frame->count++;
        if (*p != ',') break;
        ++p;
      }
    }
    overlay_present(hwnd,frame);
    hover_dismiss(hwnd);
    if (!sd_animating(&motion)) KillTimer(hwnd,1);
    else if (!was_animating) {
      motion.last_us = sd_mono_us();
      SetTimer(hwnd,1,16,NULL);
    }
    return 0;
  }
  if (msg == SD_CLEAR) {
    KillTimer(hwnd,1);
    free_current();
    memset(&motion,0,sizeof motion);
    hits.count = 0;
    hover_dismiss(hwnd);
    AcquireSRWLockExclusive(&dismiss_lock);
    dismissed[0] = 0;
    ReleaseSRWLockExclusive(&dismiss_lock);
    ShowWindow(hwnd, SW_HIDE);
    InterlockedExchange(&overlay_active,0);
    // Keep the deselected bitmap for the next paint at this resolution.
    return 0;
  }
  if (msg == WM_CLOSE) return 0;
  return DefWindowProcW(hwnd, msg, wp, lp);
}

static DWORD WINAPI overlay_thread(void *ready) {
  sd_ensure_dpi_aware();
  ULONG_PTR token = 0;
  GdiplusStartupInput input = {1, NULL, FALSE, FALSE};
  WNDCLASSW wc = {0};
  wc.hInstance = GetModuleHandleW(NULL);
  wc.lpfnWndProc = overlay_proc;
  wc.lpszClassName = L"CommaSkydiveOverlay";
  HWND hwnd = NULL;
  if (GdiplusStartup(&token, &input, NULL) == Ok &&
      (RegisterClassW(&wc) || GetLastError() == ERROR_CLASS_ALREADY_EXISTS)) {
    hwnd = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED |
        WS_EX_TRANSPARENT | WS_EX_NOACTIVATE, wc.lpszClassName, L"", WS_POPUP,
        0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN),
        NULL, NULL, wc.hInstance, NULL);
  }
  InterlockedExchangePointer(&overlay_hwnd,hwnd);
  SetEvent(ready);
  if (hwnd) {
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }
  }
  free_dib(&overlay_cache);
  free_dib(&dismiss_cache);
  if (token) GdiplusShutdown(token);
  return 0;
}

void sd_os_overlay_clear(void) {
  free(overlay_exchange(NULL));
  // Wait for an already dequeued paint to finish before returning to teardown.
  if (overlay_hwnd) SendMessageW(overlay_hwnd, SD_CLEAR, 0, 0);
}

void sd_os_overlay_update(const char *json, int32_t visible, double x, double y) {
  if (!visible && !strcmp(json, "[]")) { sd_os_overlay_clear(); return; }
  if (overlay_failed) return;
  if (!overlay_hwnd) {
    HANDLE ready = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ready) return;
    HANDLE thread = CreateThread(NULL, 0, overlay_thread, ready, 0, NULL);
    if (thread) {
      WaitForSingleObject(ready, INFINITE);
      CloseHandle(thread);
    }
    CloseHandle(ready);
    if (!overlay_hwnd) {
      // A display that cannot exclude the overlay from capture will keep rejecting it.
      overlay_failed = TRUE;
      return;
    }
  }
  int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, json, -1, NULL, 0);
  if (count <= 0) return;
  OverlayFrame *frame = calloc(1, sizeof(*frame) + (size_t)count * sizeof(WCHAR));
  if (!frame) return;
  frame->visible = visible;
  frame->x = x;
  frame->y = y;
  if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, json, -1, frame->json, count)) {
    free(frame);
    return;
  }
  LONG previous = InterlockedExchange(&overlay_active,1);
  OverlayFrame *old = overlay_exchange(frame);
  if (old) free(old);
  else if (!PostMessageW(overlay_hwnd, SD_PAINT, 0, 0)) {
    free(overlay_exchange(NULL));
    InterlockedExchange(&overlay_active,previous);
  }
}

void sd_os_overlay_pump(void) {
  if (overlay_hwnd && overlay_active && !InterlockedExchange(&hover_pending,1)) {
    if (!PostMessageW(overlay_hwnd,SD_HOVER,0,0)) InterlockedExchange(&hover_pending,0);
  }
}
void sd_os_overlay_click_ripple(double nx, double ny) {
  if (overlay_hwnd) PostMessageW(overlay_hwnd,SD_RIPPLE,(WPARAM)sd_ripple_coord(nx),(LPARAM)sd_ripple_coord(ny));
}
void sd_os_stub_dismiss(const char *id) { (void)id; }
int32_t sd_os_overlay_poll_dismissed_id(char *buf, int32_t cap) {
  AcquireSRWLockExclusive(&dismiss_lock);
  int n = snprintf(buf,(size_t)cap,"%s",dismissed);
  dismissed[0] = 0;
  ReleaseSRWLockExclusive(&dismiss_lock);
  return n;
}

#include "skydive_capture.h"

// Linked by cross-platform host tests. Only the Linux stub simulates input.
void sd_os_stub_inject_user_input(uint32_t mask, int64_t now) { (void)mask; (void)now; }
void sd_os_stub_set_frontmost_window(int64_t id) { (void)id; }

#include <shellapi.h>
uint32_t sd_os_check_permissions(void) {
  static const wchar_t *keys[] = {
    L"Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\microphone",
    L"Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\microphone\\NonPackaged"
  };
  HKEY roots[] = {HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
  for (unsigned i=0;i<2;++i) for (unsigned j=0;j<2;++j) {
    wchar_t value[16];
    DWORD bytes=sizeof value;
    if (RegGetValueW(roots[i],keys[j],L"Value",RRF_RT_REG_SZ,NULL,value,&bytes)==ERROR_SUCCESS &&
        sd_win_mic_denied(value)) return 3;
  }
  return 7;
}
int32_t sd_os_open_permission_settings(const char *kind) {
  if (strcmp(kind, "microphone")) return -1;
  return (INT_PTR)ShellExecuteW(NULL, L"open", L"ms-settings:privacy-microphone", NULL, NULL, SW_SHOW) > 32 ? 0 : -1;
}
static BOOL integrity_rid(HANDLE process, DWORD *rid) {
  HANDLE token;
  if (!OpenProcessToken(process, TOKEN_QUERY, &token)) return FALSE;
  union { TOKEN_MANDATORY_LABEL label; BYTE bytes[sizeof(TOKEN_MANDATORY_LABEL) + SECURITY_MAX_SID_SIZE]; } data;
  DWORD size;
  BOOL ok = GetTokenInformation(token, TokenIntegrityLevel, &data, sizeof data, &size);
  CloseHandle(token);
  if (!ok || size < sizeof(TOKEN_MANDATORY_LABEL) || !data.label.Label.Sid ||
      !IsValidSid(data.label.Label.Sid)) return FALSE;
  PSID sid = data.label.Label.Sid;
  BYTE n = *GetSidSubAuthorityCount(sid);
  if (!n) return FALSE;
  *rid = *GetSidSubAuthority(sid, n - 1);
  return TRUE;
}
int32_t sd_os_check_input_guardrail(char *reason, int32_t cap) {
  HDESK desktop = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
  if (!desktop) return sd_block(reason, cap, "Blocked: cannot verify input desktop");
  WCHAR name[256];
  DWORD needed;
  BOOL standard = GetUserObjectInformationW(desktop, UOI_NAME, name, sizeof name, &needed)
                  && !_wcsicmp(name, L"Default");
  CloseDesktop(desktop);
  if (!standard) return sd_block(reason, cap, "Blocked: locked or secure desktop");
  if (sd_allow_forbidden()) return 0;
  DWORD pid = 0;
  HWND window = GetForegroundWindow();
  if (!window || !GetWindowThreadProcessId(window, &pid) || !pid)
    return sd_block(reason, cap, "Blocked: cannot verify foreground window");
  if (pid == GetCurrentProcessId()) return 0;
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!process) return sd_block(reason, cap, GetLastError() == ERROR_ACCESS_DENIED ?
    "Blocked: elevated window (UIPI)" : "Blocked: cannot verify foreground process");
  WCHAR path[32768];
  DWORD len = 32768, self, target;
  BOOL named = QueryFullProcessImageNameW(process, 0, path, &len);
  BOOL verified = integrity_rid(process, &target) && integrity_rid(GetCurrentProcess(), &self);
  CloseHandle(process);
  if (named) {
    const WCHAR *base = wcsrchr(path, L'\\');
    static const WCHAR *const protected_names[] = { L"1password.exe", L"bitwarden.exe", L"keepass.exe",
      L"keepassxc.exe", L"dashlane.exe", L"lastpass.exe", L"nordpass.exe", L"protonpass.exe",
      L"logonui.exe", L"winlogon.exe", L"lockapp.exe", L"taskmgr.exe", L"regedit.exe", L"mmc.exe",
      L"credentialuibroker.exe", L"consent.exe" };
    for (size_t i = 0; i < sizeof protected_names / sizeof *protected_names; ++i)
      if (!_wcsicmp(base ? base + 1 : path, protected_names[i])) return sd_block(reason, cap, SD_PASSWORD_BLOCK);
  }
  if (!verified || target > self) return sd_block(reason, cap, "Blocked: elevated window (UIPI)");
  return named ? 0 : sd_block(reason, cap, "Blocked: cannot verify foreground process");
}
void sd_os_stub_set_permissions(uint32_t mask) { (void)mask; }
void sd_os_stub_set_guardrail(const char *reason) { (void)reason; }
int32_t sd_os_stub_audio_events(void) { return 0; }
int32_t sd_os_earcon(int32_t up) {
  int16_t pcm[960];
  for (int i = 0; i < 5760; i += 960) {
    for (int j = 0; j < 960; j++) pcm[j] = sd_earcon_sample(i+j, up);
    if (play_pcm(pcm,960,1) < 0) return -1;
  }
  return 0;
}
void sd_os_overlay_wait(int32_t ms) { sd_sleep_ms(ms); }

int32_t sd_os_stub_held_keys(void) { return 0; }
int32_t sd_os_stub_typed_chunks(void) { return 0; }
