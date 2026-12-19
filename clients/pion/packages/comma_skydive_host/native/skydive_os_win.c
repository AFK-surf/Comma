/* Windows thin native OS + audio layer for SkydiveHost:
 * - Screen capture: Win32 GDI StretchBlt to top-down 32bpp BGRA DIBSection + cursor overlay
 * - Input injection: SendInput for mouse, scroll, VK keys, KEYEVENTF_UNICODE typing, release_all
 * - Audio: WinMM waveIn (48kHz mono PCM16) + waveOut playback */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <time.h>
#include <wchar.h>
#include "skydive_native.h"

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

void sd_os_screen_bounds(int32_t *out_xywh) {
  sd_ensure_dpi_aware();
  if (!out_xywh) return;
  int w = GetSystemMetrics(SM_CXSCREEN);
  int h = GetSystemMetrics(SM_CYSCREEN);
  out_xywh[0] = 0;
  out_xywh[1] = 0;
  out_xywh[2] = w > 1 ? w : 1920;
  out_xywh[3] = h > 1 ? h : 1080;
}

int32_t sd_os_cursor_pos(int32_t *out_xy) {
  sd_ensure_dpi_aware();
  if (!out_xy) return -1;
  POINT pt;
  if (!GetCursorPos(&pt)) return -1;
  out_xy[0] = (int32_t)pt.x;
  out_xy[1] = (int32_t)pt.y;
  return 0;
}

int32_t sd_os_capture_bgra(uint8_t *buf, int32_t w, int32_t h) {
  if (!buf || w <= 0 || h <= 0) return -1;
  int32_t b[4] = {0, 0, 1920, 1080};
  sd_os_screen_bounds(b);
  HDC screen = GetDC(NULL);
  if (!screen) return -1;
  HDC mem = CreateCompatibleDC(screen);
  if (!mem) { ReleaseDC(NULL, screen); return -1; }

  BITMAPINFO bi;
  memset(&bi, 0, sizeof(bi));
  bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bi.bmiHeader.biWidth = w;
  bi.bmiHeader.biHeight = -h;
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  bi.bmiHeader.biCompression = BI_RGB;

  void *bits = NULL;
  HBITMAP bmp = CreateDIBSection(mem, &bi, DIB_RGB_COLORS, &bits, NULL, 0);
  if (!bmp || !bits) {
    if (bmp) DeleteObject(bmp);
    DeleteDC(mem);
    ReleaseDC(NULL, screen);
    return -1;
  }
  HGDIOBJ old = SelectObject(mem, bmp);
  SetStretchBltMode(mem, HALFTONE);
  SetBrushOrgEx(mem, 0, 0, NULL);
  // Omit CAPTUREBLT to leave layered windows out of this capture only.
  BOOL ok = StretchBlt(mem, 0, 0, w, h, screen, b[0], b[1], b[2], b[3], SRCCOPY);
  if (ok) {
    CURSORINFO ci;
    ci.cbSize = sizeof(ci);
    if (GetCursorInfo(&ci) && (ci.flags & CURSOR_SHOWING)) {
      int cx = (int)((double)(ci.ptScreenPos.x - b[0]) * (double)w / (double)b[2]);
      int cy = (int)((double)(ci.ptScreenPos.y - b[1]) * (double)h / (double)b[3]);
      DrawIconEx(mem, cx, cy, ci.hCursor, 0, 0, 0, NULL, DI_NORMAL);
    }
    GdiFlush();
    memcpy(buf, bits, (size_t)w * (size_t)h * 4);
  }
  SelectObject(mem, old);
  DeleteObject(bmp);
  DeleteDC(mem);
  ReleaseDC(NULL, screen);
  return ok ? (w * h * 4) : -1;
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
  return SendInput(1, &inp, sizeof(INPUT)) == 1 ? 0 : -1;
}

int32_t sd_os_mouse_button(int32_t button, int32_t down, int32_t x, int32_t y) {
  sd_os_mouse_move(x, y);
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
  if (SendInput(1, &inp, sizeof(INPUT)) != 1) return -1;
  if (down) g_held_buttons |= bit;
  else g_held_buttons &= ~bit;
  return 0;
}

int32_t sd_os_mouse_scroll(int32_t dx_100, int32_t dy_100) {
  double dx = (double)dx_100 / 100.0;
  double dy = (double)dy_100 / 100.0;
  INPUT list[2];
  UINT count = 0;
  if (fabs(dy) > 0.01) {
    memset(&list[count], 0, sizeof(INPUT));
    list[count].type = INPUT_MOUSE;
    list[count].mi.dwFlags = MOUSEEVENTF_WHEEL;
    list[count].mi.mouseData = (DWORD)(int32_t)llround((-dy) * (double)WHEEL_DELTA);
    count++;
  }
  if (fabs(dx) > 0.01) {
    memset(&list[count], 0, sizeof(INPUT));
    list[count].type = INPUT_MOUSE;
    list[count].mi.dwFlags = MOUSEEVENTF_HWHEEL;
    list[count].mi.mouseData = (DWORD)(int32_t)llround(dx * (double)WHEEL_DELTA);
    count++;
  }
  if (count == 0) return 0;
  return SendInput(count, list, sizeof(INPUT)) == count ? 0 : -1;
}

static int is_extended_vk(WORD vk) {
  return (vk >= 0x21 && vk <= 0x28) ||
         (vk >= 0x2C && vk <= 0x2E) ||
         vk == 0x5B || vk == 0x5C || vk == 0x5D;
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
  WORD vk = lookup_win_vk(key);
  if (vk == 0) return -1;
  INPUT inp;
  memset(&inp, 0, sizeof(inp));
  inp.type = INPUT_KEYBOARD;
  inp.ki.wVk = vk;
  inp.ki.dwFlags = (is_extended_vk(vk) ? KEYEVENTF_EXTENDEDKEY : 0) | (down ? 0 : KEYEVENTF_KEYUP);
  if (SendInput(1, &inp, sizeof(INPUT)) != 1) return -1;
  if (down) {
    if (g_held_vk_count < 64) g_held_vks[g_held_vk_count++] = vk;
  } else {
    for (int32_t i = 0; i < g_held_vk_count; i++) {
      if (g_held_vks[i] == vk) {
        g_held_vks[i] = g_held_vks[--g_held_vk_count];
        break;
      }
    }
  }
  return 0;
}

int32_t sd_os_type_utf8(const char *utf8) {
  if (!utf8 || !utf8[0]) return 0;
  int n = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
  if (n <= 1) return 0;
  wchar_t *w = (wchar_t *)malloc(sizeof(wchar_t) * (size_t)n);
  if (!w) return -1;
  MultiByteToWideChar(CP_UTF8, 0, utf8, -1, w, n);
  int prev_cr = 0;
  for (int i = 0; i < n - 1; i++) {
    WORD u = (WORD)w[i];
    if (prev_cr && u == 10) {
      prev_cr = 0;
      continue;
    }
    prev_cr = (u == 13);
    INPUT pair[2];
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
    SendInput(2, pair, sizeof(INPUT));
  }
  free(w);
  return 0;
}

int32_t sd_os_release_all(void) {
  int32_t cur[2] = {0, 0};
  sd_os_cursor_pos(cur);
  if (g_held_buttons & 1u) sd_os_mouse_button(0, 0, cur[0], cur[1]);
  if (g_held_buttons & 2u) sd_os_mouse_button(1, 0, cur[0], cur[1]);
  if (g_held_buttons & 4u) sd_os_mouse_button(2, 0, cur[0], cur[1]);
  while (g_held_vk_count > 0) {
    WORD vk = g_held_vks[--g_held_vk_count];
    INPUT inp;
    memset(&inp, 0, sizeof(inp));
    inp.type = INPUT_KEYBOARD;
    inp.ki.wVk = vk;
    inp.ki.dwFlags = (is_extended_vk(vk) ? KEYEVENTF_EXTENDEDKEY : 0) | KEYEVENTF_KEYUP;
    SendInput(1, &inp, sizeof(INPUT));
  }
  return 0;
}

/* --- WinMM waveIn / waveOut --- */

static HWAVEIN g_win_in = NULL;
static WAVEHDR g_in_hdr[4];
static int16_t g_in_buf[4][960];
static int g_in_next = 0;
static HWAVEOUT g_win_out = NULL;

int32_t sd_os_list_mics(uint8_t *out_buf, int32_t out_cap) {
  if (!out_buf || out_cap <= 1) return 0;
  UINT n = waveInGetNumDevs();
  int32_t written = 0;
  for (UINT i = 0; i < n; i++) {
    WAVEINCAPSA caps;
    if (waveInGetDevCapsA(i, &caps, sizeof(caps)) == MMSYSERR_NOERROR) {
      int32_t len = (int32_t)strlen(caps.szPname);
      if (written + len + 2 < out_cap) {
        if (written > 0) out_buf[written++] = '\n';
        memcpy(out_buf + written, caps.szPname, (size_t)len);
        written += len;
      }
    }
  }
  return written;
}

void sd_os_mic_close(void) {
  if (g_win_in) {
    waveInReset(g_win_in);
    for (int i = 0; i < 4; i++) {
      waveInUnprepareHeader(g_win_in, &g_in_hdr[i], sizeof(WAVEHDR));
    }
    waveInClose(g_win_in);
    g_win_in = NULL;
  }
}

int32_t sd_os_mic_open(const char *device_name) {
  (void)device_name;
  sd_os_mic_close();
  WAVEFORMATEX wf;
  memset(&wf, 0, sizeof(wf));
  wf.wFormatTag = WAVE_FORMAT_PCM;
  wf.nChannels = 1;
  wf.nSamplesPerSec = 48000;
  wf.wBitsPerSample = 16;
  wf.nBlockAlign = 2;
  wf.nAvgBytesPerSec = 96000;
  if (waveInOpen(&g_win_in, WAVE_MAPPER, &wf, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) {
    g_win_in = NULL;
    return -1;
  }
  for (int i = 0; i < 4; i++) {
    memset(&g_in_hdr[i], 0, sizeof(WAVEHDR));
    g_in_hdr[i].lpData = (LPSTR)g_in_buf[i];
    g_in_hdr[i].dwBufferLength = sizeof(g_in_buf[i]);
    waveInPrepareHeader(g_win_in, &g_in_hdr[i], sizeof(WAVEHDR));
    waveInAddBuffer(g_win_in, &g_in_hdr[i], sizeof(WAVEHDR));
  }
  g_in_next = 0;
  waveInStart(g_win_in);
  return 0;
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
  int32_t available = 0;
  for (unsigned ready = recording_mask(); ready; ready &= ready - 1) available += 960;
  return available;
}

int32_t sd_os_mic_read_pcm(int16_t *out_pcm, int32_t samples) {
  if (!out_pcm || samples <= 0) return 0;
  memset(out_pcm, 0, (size_t)samples * sizeof(int16_t));
  int slot = mic_ready_slot(g_in_next, recording_mask());
  if (slot < 0) return samples;
  WAVEHDR *hdr = &g_in_hdr[slot];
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

int32_t sd_os_audio_play_pcm(const int16_t *pcm, int32_t samples) {
  if (!pcm || samples <= 0) return 0;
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
      waveOutUnprepareHeader(g_win_out, &g_out_hdr[i], sizeof(WAVEHDR));
      g_out_in_use[i] = 0;
    }
    if (!g_out_in_use[i] && slot < 0) {
      slot = i;
    }
  }
  if (slot < 0) {
    return 0;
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
  return 0;
}

void sd_os_audio_close(void) {
  if (g_win_out) {
    waveOutReset(g_win_out);
    for (int i = 0; i < SD_WIN_OUT_SLOTS; i++) {
      if (g_out_in_use[i]) {
        waveOutUnprepareHeader(g_win_out, &g_out_hdr[i], sizeof(WAVEHDR));
        g_out_in_use[i] = 0;
      }
    }
    waveOutClose(g_win_out);
    g_win_out = NULL;
  }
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
  Ok = 0, FillModeWinding = 1, UnitPixel = 2, LineCapRound = 2, LineJoinRound = 2,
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

// Only the flat array produced by encode_annotations_json crosses this boundary.
// Decode the entire string once, then unescape in place without a label size limit.
typedef struct {
  WCHAR *kind, *color, *text;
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
    } else {
      WCHAR *end;
      double n = wcstod(p, &end);
      if (end == p || !isfinite(n)) return FALSE;
      p = end;
      if (!wcscmp(key, L"x")) a->x = n;
      else if (!wcscmp(key, L"y")) a->y = n;
      else if (!wcscmp(key, L"w")) a->w = n;
      else if (!wcscmp(key, L"h")) a->h = n;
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

static ARGB overlay_rgb(const WCHAR *name) {
  if (!wcscmp(name, L"purple")) return 0xffa78bfa;
  if (!wcscmp(name, L"amber") || !wcscmp(name, L"yellow")) return 0xfff59e0b;
  if (!wcscmp(name, L"red")) return 0xffef4444;
  if (!wcscmp(name, L"green")) return 0xff22c55e;
  if (!wcscmp(name, L"white")) return 0xfff8fafc;
  if (!wcscmp(name, L"blue")) return 0xff1040f2;
  return 0xff38bdf8;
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

static void overlay_card(GpGraphics *g, int x, int y, int w, int h) {
  GpPath *path = NULL;
  GpSolidFill *fill = NULL;
  GpPen *pen = NULL;
  if (GdipCreatePath(FillModeWinding, &path) != Ok) return;
  int d = min(20, min(w, h));
  GdipAddPathArcI(path, x, y, d, d, 180, 90);
  GdipAddPathArcI(path, x+w-d, y, d, d, 270, 90);
  GdipAddPathArcI(path, x+w-d, y+h-d, d, d, 0, 90);
  GdipAddPathArcI(path, x, y+h-d, d, d, 90, 90);
  GdipClosePathFigure(path);
  if (GdipCreateSolidFill(0xeb141820, &fill) == Ok) {
    GdipFillPath(g, fill, path);
    GdipDeleteBrush(fill);
  }
  if (GdipCreatePen1(0x47ffffff, 1, UnitPixel, &pen) == Ok) {
    GdipDrawPath(g, pen, path);
    GdipDeletePen(pen);
  }
  GdipDeletePath(path);
}

static void overlay_text(GpGraphics *g, HDC dc, WCHAR *text, int x, int y, int sw, int sh, int dpi,
                         OverlayRect *placed, int *placed_count) {
  if (!*text || sw <= 56 || sh <= 48) return;
  UINT flags = DT_WORDBREAK | DT_NOPREFIX | DT_EDITCONTROL | DT_EXPANDTABS;
  int limit = min(MulDiv(420, dpi, 96), sw - 56);
  for (int pt = 14; pt >= 6; --pt) {
    HFONT font = CreateFontW(-MulDiv(pt, dpi, 72), 0, 0, 0, FW_SEMIBOLD, 0, 0, 0,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
        DEFAULT_PITCH | FF_SWISS, L"Segoe UI");
    if (!font) return;
    HGDIOBJ old = SelectObject(dc, font);
    RECT r = {0, 0, limit, 0};
    DrawTextW(dc, text, -1, &r, flags | DT_CALCRECT);
    if (r.bottom <= sh - 48 || pt == 6) {
      int w = min(limit, max(1, r.right)), h = min(sh - 48, max(1, r.bottom));
      int card_w = w + 24, card_h = h + 16;
      OverlayRect card;
      if (!overlay_place(x, y, card_w, card_h, sw, sh, MulDiv(8, dpi, 96), placed, *placed_count, &card)) {
        SelectObject(dc, old);
        DeleteObject(font);
        return;
      }
      placed[(*placed_count)++] = card;
      x = card.left;
      y = card.top;
      overlay_card(g, x, y, card_w, card_h);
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
          GdipDrawImageRectI(g, glyphs, x+12, y+8, w, h);
          GdipDisposeImage(glyphs);
        }
        DeleteObject(mask);
      }
    }
    SelectObject(dc, old);
    DeleteObject(font);
    if (r.bottom <= sh - 48) break;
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
  WCHAR json[];
} OverlayFrame;

static void overlay_draw(GpGraphics *g, HDC dc, OverlayFrame *frame, int sw, int sh, int dpi) {
  GdipSetSmoothingMode(g, SmoothingModeAntiAlias);
  // overlay_shape unescapes in place. Keep pointers into this frame for pass two.
  OverlayShape labels[512];
  int label_count = 0;
  WCHAR *p = frame->json;
  if (*p++ != '[') return;
  for (int i = 0; i < 512 && *p != ']'; ++i) {
    OverlayShape a = {0};
    if (!overlay_shape(&p, &a)) break;
    REAL x = a.x*sw, y = a.y*sh, w = a.w*sw, h = a.h*sh;
    if (!wcscmp(a.kind, L"label")) {
      labels[label_count++] = a;
    } else {
      GpPen *pen = NULL;
      ARGB rgb = overlay_rgb(a.color);
      if (GdipCreatePen1(rgb, 3, UnitPixel, &pen) != Ok) break;
      if (!wcscmp(a.kind, L"box")) {
        GpSolidFill *fill = NULL;
        if (GdipCreateSolidFill((rgb & 0xffffff) | 0x1a000000, &fill) == Ok) {
          GdipFillRectangle(g, fill, x, y, w, h);
          GdipDeleteBrush(fill);
        }
        GdipDrawRectangle(g, pen, x, y, w, h);
      } else if (!wcscmp(a.kind, L"circle")) {
        GdipDrawEllipse(g, pen, x-w, y-h, 2*w, 2*h);
      } else if (!wcscmp(a.kind, L"line")) {
        GdipSetPenStartCap(pen, LineCapRound);
        GdipSetPenEndCap(pen, LineCapRound);
        GdipDrawLine(g, pen, x, y, a.x2*sw, a.y2*sh);
      }
      GdipDeletePen(pen);
    }
    if (*p != ',') break;
    ++p;
  }
  OverlayRect placed[64];
  int placed_count = 0;
  for (int i = 0; i < label_count; ++i) {
    OverlayShape *a = &labels[i];
    overlay_text(g, dc, a->text, (int)(a->x*sw), (int)(a->y*sh), sw, sh, dpi, placed, &placed_count);
  }
  if (frame->visible) overlay_pointer(g, frame->x*sw, frame->y*sh, dpi);
}

// One pending frame, replaced in place when commands arrive faster than paint.
// The producer never lends the window thread a Pion string.
static SRWLOCK overlay_lock = SRWLOCK_INIT;
static OverlayFrame *overlay_pending;
static HWND overlay_hwnd;
static BOOL overlay_failed = FALSE;
enum { SD_PAINT = WM_APP + 1, SD_CLEAR };

static OverlayFrame *overlay_exchange(OverlayFrame *next) {
  AcquireSRWLockExclusive(&overlay_lock);
  OverlayFrame *old = overlay_pending;
  overlay_pending = next;
  ReleaseSRWLockExclusive(&overlay_lock);
  return old;
}

static void overlay_present(HWND hwnd, OverlayFrame *frame) {
  int sw = frame ? GetSystemMetrics(SM_CXSCREEN) : 1;
  int sh = frame ? GetSystemMetrics(SM_CYSCREEN) : 1;
  HDC dc = CreateCompatibleDC(NULL);
  if (!dc) return;
  DWORD *bits = NULL;
  HBITMAP dib = overlay_dib(dc, sw, sh, &bits);
  if (dib) {
    GpBitmap *bitmap = NULL;
    memset(bits, 0, (size_t)sw*sh*4);
    if (GdipCreateBitmapFromScan0(sw, sh, sw*4, PixelFormat32bppPARGB, (BYTE *)bits, &bitmap) == Ok) {
      GpGraphics *g = NULL;
      if (GdipGetImageGraphicsContext(bitmap, &g) == Ok) {
        if (frame) overlay_draw(g, dc, frame, sw, sh, GetDpiForWindow(hwnd));
        GdipDeleteGraphics(g);
      }
      GdipDisposeImage(bitmap);
      HGDIOBJ prev = SelectObject(dc, dib);
      POINT origin = {0, 0};
      SIZE size = {sw, sh};
      BLENDFUNCTION blend = {AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
      if (UpdateLayeredWindow(hwnd, NULL, &origin, &size, dc, &origin, 0, &blend, ULW_ALPHA) && frame)
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
      SelectObject(dc, prev);
    }
    DeleteObject(dib);
  }
  DeleteDC(dc);
}

static LRESULT CALLBACK overlay_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  if (msg == SD_PAINT) {
    OverlayFrame *frame = overlay_exchange(NULL);
    if (frame) overlay_present(hwnd, frame);
    free(frame);
    return 0;
  }
  if (msg == SD_CLEAR) {
    ShowWindow(hwnd, SW_HIDE);
    // Replace the old backing surface with a single transparent pixel.
    overlay_present(hwnd, NULL);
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
  overlay_hwnd = hwnd;
  SetEvent(ready);
  if (hwnd) {
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }
  }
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
  OverlayFrame *frame = malloc(sizeof(*frame) + (size_t)count * sizeof(WCHAR));
  if (!frame) return;
  frame->visible = visible;
  frame->x = x;
  frame->y = y;
  if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, json, -1, frame->json, count)) {
    free(frame);
    return;
  }
  OverlayFrame *old = overlay_exchange(frame);
  if (old) free(old);
  else if (!PostMessageW(overlay_hwnd, SD_PAINT, 0, 0)) free(overlay_exchange(NULL));
}

void sd_os_overlay_pump(void) {}
