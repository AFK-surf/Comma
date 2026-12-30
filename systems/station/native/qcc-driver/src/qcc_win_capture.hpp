#pragma once

#ifdef _WIN32

#include <windows.h>
#include <objidl.h>
#include <psapi.h>
#include <wincodec.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "qcc_input_plan.hpp"
#include "qcc_protocol.hpp"
#include "qcc_win_security.hpp"

#ifndef WS_EX_NOACTIVATE
#define WS_EX_NOACTIVATE 0x08000000L
#endif
#ifndef GA_ROOT
#define GA_ROOT 2
#endif

namespace comma::qcc::win {

// Shared monotonic millisecond clock used for both `capture_ts_ms` and `post_action_ts_ms`
// so lower-bound comparisons are always on the exact same monotonic timebase.
inline int64_t monotonic_now_ms() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

// Enables Per-Monitor DPI Awareness v2 dynamically so virtual desktop and window coordinates
// are reported consistently across multi-DPI displays (including negative-origin monitors).
inline void enable_per_monitor_dpi_awareness() {
  HMODULE user32 = GetModuleHandleW(L"user32.dll");
  if (user32) {
    using SetDpiCtxFn = BOOL(WINAPI*)(HANDLE);
    auto fn = reinterpret_cast<SetDpiCtxFn>(
        reinterpret_cast<void*>(GetProcAddress(user32, "SetProcessDpiAwarenessContext")));
    if (fn) {
      // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 == (DPI_AWARENESS_CONTEXT)-4
      if (fn(reinterpret_cast<HANDLE>(static_cast<intptr_t>(-4)))) {
        return;
      }
    }
  }
  SetProcessDPIAware();
}

// Queries physical monitor effective DPI for a capture rect using MonitorFromRect + GetDpiForMonitor
// (independent of the target window's own DPI awareness mode), falling back to LOGPIXELSX / 96.
inline int query_dpi_for_rect(int x, int y, int w, int h) {
  RECT rc{x, y, x + std::max(1, w), y + std::max(1, h)};
  HMONITOR mon = MonitorFromRect(&rc, MONITOR_DEFAULTTONEAREST);
  if (!mon) {
    mon = MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  }
  if (mon) {
    if (HMODULE shcore = LoadLibraryW(L"shcore.dll")) {
      using GetDpiForMonitorFn = HRESULT(WINAPI*)(HMONITOR, int, UINT*, UINT*);
      auto fn = reinterpret_cast<GetDpiForMonitorFn>(
          reinterpret_cast<void*>(GetProcAddress(shcore, "GetDpiForMonitor")));
      UINT dpi_x = 0, dpi_y = 0;
      if (fn && SUCCEEDED(fn(mon, 0 /* MDT_EFFECTIVE_DPI */, &dpi_x, &dpi_y)) && dpi_x > 0) {
        FreeLibrary(shcore);
        return static_cast<int>(dpi_x);
      }
      FreeLibrary(shcore);
    }
  }
  if (HDC dc = GetDC(nullptr)) {
    int dpi = GetDeviceCaps(dc, LOGPIXELSX);
    ReleaseDC(nullptr, dc);
    if (dpi > 0) return dpi;
  }
  return 96;
}

// Computes display_id for the actual captured rect.
// When capturing the full virtual desktop across multiple monitors, returns 0 (virtual multi-monitor desktop).
// For a single monitor or active window crop, returns a deterministic positive FNV-1a hash of szDevice (0 on failure).
inline int64_t display_id_for_crop(int x, int y, int w, int h, bool is_full_virtual_desktop) {
  RECT rc{x, y, x + std::max(1, w), y + std::max(1, h)};
  HMONITOR mon = MonitorFromRect(&rc, MONITOR_DEFAULTTONEAREST);
  if (!mon) return 0;
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(mon, &mi)) return 0;
  if (is_full_virtual_desktop) {
    const int mon_w = mi.rcMonitor.right - mi.rcMonitor.left;
    const int mon_h = mi.rcMonitor.bottom - mi.rcMonitor.top;
    if (w > mon_w || h > mon_h || x < mi.rcMonitor.left || y < mi.rcMonitor.top) {
      return 0;  // Explicit virtual multi-monitor desktop identifier.
    }
  }
  uint32_t hash = 2166136261u;
  for (const wchar_t* p = mi.szDevice; *p != L'\0'; ++p) {
    hash ^= static_cast<uint32_t>(*p);
    hash *= 16777619u;
  }
  int64_t id = static_cast<int64_t>(hash & 0x7FFFFFFFu);
  return id > 0 ? id : 1;
}

// RAII guards so GDI / Win32 HANDLE / GlobalLock / COM / WIC resources are always released even on exception.
struct ScopedHandle {
  HANDLE h = nullptr;
  explicit ScopedHandle(HANDLE handle) : h(handle) {}
  ~ScopedHandle() {
    if (h && h != INVALID_HANDLE_VALUE) CloseHandle(h);
  }
  ScopedHandle(const ScopedHandle&) = delete;
  ScopedHandle& operator=(const ScopedHandle&) = delete;
};

struct ScopedGlobalLock {
  HGLOBAL hmem = nullptr;
  const void* ptr = nullptr;
  explicit ScopedGlobalLock(HGLOBAL h) : hmem(h), ptr(h ? GlobalLock(h) : nullptr) {}
  ~ScopedGlobalLock() {
    if (hmem && ptr) GlobalUnlock(hmem);
  }
  ScopedGlobalLock(const ScopedGlobalLock&) = delete;
  ScopedGlobalLock& operator=(const ScopedGlobalLock&) = delete;
};

struct ScopedScreenDC {
  HDC dc = nullptr;
  explicit ScopedScreenDC(HDC h) : dc(h) {}
  ~ScopedScreenDC() {
    if (dc) ReleaseDC(nullptr, dc);
  }
  ScopedScreenDC(const ScopedScreenDC&) = delete;
  ScopedScreenDC& operator=(const ScopedScreenDC&) = delete;
};

struct ScopedMemDC {
  HDC dc = nullptr;
  explicit ScopedMemDC(HDC h) : dc(h) {}
  ~ScopedMemDC() {
    if (dc) DeleteDC(dc);
  }
  ScopedMemDC(const ScopedMemDC&) = delete;
  ScopedMemDC& operator=(const ScopedMemDC&) = delete;
};

struct ScopedBitmap {
  HBITMAP bmp = nullptr;
  explicit ScopedBitmap(HBITMAP h) : bmp(h) {}
  ~ScopedBitmap() {
    if (bmp) DeleteObject(bmp);
  }
  ScopedBitmap(const ScopedBitmap&) = delete;
  ScopedBitmap& operator=(const ScopedBitmap&) = delete;
};

struct ScopedSelectObject {
  HDC dc = nullptr;
  HGDIOBJ prev = nullptr;
  bool ok = false;
  ScopedSelectObject(HDC d, HGDIOBJ obj) : dc(d) {
    prev = SelectObject(dc, obj);
    ok = (prev != nullptr && prev != HGDI_ERROR);
  }
  ~ScopedSelectObject() {
    if (ok && dc && prev) SelectObject(dc, prev);
  }
  ScopedSelectObject(const ScopedSelectObject&) = delete;
  ScopedSelectObject& operator=(const ScopedSelectObject&) = delete;
};

template <typename T>
struct ComRelease {
  T* ptr = nullptr;
  ~ComRelease() {
    if (ptr) ptr->Release();
  }
  ComRelease() = default;
  ComRelease(const ComRelease&) = delete;
  ComRelease& operator=(const ComRelease&) = delete;
};

struct ScopedComInit {
  bool initialized = false;
  ScopedComInit() { initialized = SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED)); }
  ~ScopedComInit() {
    if (initialized) CoUninitialize();
  }
  ScopedComInit(const ScopedComInit&) = delete;
  ScopedComInit& operator=(const ScopedComInit&) = delete;
};

// PR 1B minimal SDR capture path using in-memory GDI BitBlt + WIC JPEG encoding to IStream.
// PR 2 will replace this capture implementation with the shared `point_win.cpp`
// Windows.Graphics.Capture (R16G16B16A16Float HDR) + UIA + OCR pipeline.
class WinCaptureEngine {
 public:
  WinCaptureEngine() = default;

  std::optional<ActiveWindowInfo> query_active_window() const {
    HWND fg = GetForegroundWindow();
    if (!fg || !IsWindow(fg)) return std::nullopt;
    RECT rc{};
    if (!GetWindowRect(fg, &rc)) return std::nullopt;
    DWORD pid = 0;
    GetWindowThreadProcessId(fg, &pid);
    if (pid == 0) return std::nullopt;
    return build_active_window_info(fg, rc, pid);
  }

  static std::vector<WindowIdentity> enumerate_visible_windows() {
    std::vector<WindowIdentity> out;
    auto proc = [](HWND hwnd, LPARAM lparam) -> BOOL {
      auto* list = reinterpret_cast<std::vector<WindowIdentity>*>(lparam);
      if (list->size() >= 128) return FALSE;
      if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) return TRUE;
      RECT rc{};
      if (!GetWindowRect(hwnd, &rc)) return TRUE;
      const LONG w = rc.right - rc.left;
      const LONG h = rc.bottom - rc.top;
      if (w <= 0 || h <= 0) return TRUE;
      DWORD pid = 0;
      GetWindowThreadProcessId(hwnd, &pid);
      if (pid == 0) return TRUE;
      const LONG_PTR ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
      WindowIdentity id{};
      id.window_id = static_cast<int64_t>(reinterpret_cast<uintptr_t>(hwnd));
      id.pid = static_cast<int64_t>(pid);
      id.bounds_pt = Rect{
          static_cast<double>(rc.left),
          static_cast<double>(rc.top),
          static_cast<double>(w),
          static_cast<double>(h),
      };
      id.no_activate = (ex & WS_EX_NOACTIVATE) != 0;
      list->push_back(id);
      return TRUE;
    };
    EnumWindows(proc, reinterpret_cast<LPARAM>(&out));
    return out;
  }

  int64_t current_geom_gen() {
    std::string crop;
    int max_width = kDefaultMaxWidth;
    {
      std::lock_guard<std::mutex> lock(mu_);
      crop = last_crop_;
      max_width = last_max_width_;
    }
    CapturePlan plan = sample_capture_plan(crop, max_width);
    return update_geom_gen_for_sig(plan.sig);
  }

  // Captures screen or active window purely in memory (never writes frames to disk).
  // Derives crop rect, output dimensions, monitor DPI, display_id, and active_window
  // from ONE atomic snapshot and re-verifies after BitBlt+GdiFlush and after WIC encode.
  std::optional<FrameSnapshot> capture(const FrameRequest& req, std::string& error_code) {
    if (ProcessSecurity::is_screen_locked_or_secure_desktop()) {
      error_code = "screen_locked";
      return std::nullopt;
    }

    const int clamped_max_w = std::clamp(req.max_width, kMinMaxWidth, kMaxMaxWidth);
    CapturePlan plan_before = sample_capture_plan(req.crop, clamped_max_w);
    auto visible_before = enumerate_visible_windows();
    if (plan_before.src_w <= 0 || plan_before.src_h <= 0 ||
        plan_before.dst_w <= 0 || plan_before.dst_h <= 0) {
      error_code = "capture_failed";
      return std::nullopt;
    }

    {
      std::lock_guard<std::mutex> lock(mu_);
      last_crop_ = req.crop;
      last_max_width_ = clamped_max_w;
    }
    const int64_t geom_gen_before = update_geom_gen_for_sig(plan_before.sig);

    ScopedScreenDC screen_dc(GetDC(nullptr));
    if (!screen_dc.dc) {
      error_code = "capture_failed";
      return std::nullopt;
    }
    ScopedMemDC mem_dc(CreateCompatibleDC(screen_dc.dc));
    if (!mem_dc.dc) {
      error_code = "capture_failed";
      return std::nullopt;
    }

    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = plan_before.dst_w;
    bmi.bmiHeader.biHeight = -plan_before.dst_h;  // top-down DIB
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    void* dib_bits = nullptr;
    ScopedBitmap dib(CreateDIBSection(mem_dc.dc, &bmi, DIB_RGB_COLORS, &dib_bits, nullptr, 0));
    if (!dib.bmp || !dib_bits) {
      error_code = "capture_failed";
      return std::nullopt;
    }

    ScopedSelectObject selected(mem_dc.dc, dib.bmp);
    if (!selected.ok) {
      error_code = "capture_failed";
      return std::nullopt;
    }

    // Record monotonic capture timestamp at the actual BitBlt capture point.
    const int64_t capture_ts_ms = monotonic_now_ms();
    BOOL blt_ok = FALSE;
    if (plan_before.dst_w == plan_before.src_w && plan_before.dst_h == plan_before.src_h) {
      blt_ok = BitBlt(mem_dc.dc, 0, 0, plan_before.dst_w, plan_before.dst_h,
                      screen_dc.dc, plan_before.src_x, plan_before.src_y, SRCCOPY | CAPTUREBLT);
    } else {
      SetStretchBltMode(mem_dc.dc, HALFTONE);
      SetBrushOrgEx(mem_dc.dc, 0, 0, nullptr);
      blt_ok = StretchBlt(mem_dc.dc, 0, 0, plan_before.dst_w, plan_before.dst_h,
                          screen_dc.dc, plan_before.src_x, plan_before.src_y,
                          plan_before.src_w, plan_before.src_h, SRCCOPY | CAPTUREBLT);
    }
    if (!blt_ok || !GdiFlush()) {
      error_code = "capture_failed";
      return std::nullopt;
    }

    const Rect crop_rect{
        static_cast<double>(plan_before.src_x),
        static_cast<double>(plan_before.src_y),
        static_cast<double>(plan_before.src_w),
        static_cast<double>(plan_before.src_h),
    };

    // Verify full snapshot signature & overlapping crop visible windows (Z-order + bounds) after BitBlt.
    CapturePlan plan_after_blt = sample_capture_plan(req.crop, clamped_max_w);
    auto visible_after_blt = enumerate_visible_windows();
    if (plan_after_blt.sig != plan_before.sig ||
        !visible_windows_match_in_crop(visible_before, visible_after_blt, crop_rect)) {
      update_geom_gen_for_sig(plan_after_blt.sig);
      error_code = "capture_failed";
      return std::nullopt;
    }

    const size_t bgr_stride = static_cast<size_t>(plan_before.dst_w) * 3;
    std::vector<uint8_t> bgr(bgr_stride * static_cast<size_t>(plan_before.dst_h));
    const auto* src_bytes = static_cast<const uint8_t*>(dib_bits);
    for (int row = 0; row < plan_before.dst_h; ++row) {
      const uint8_t* srow = src_bytes + static_cast<size_t>(row) * static_cast<size_t>(plan_before.dst_w) * 4;
      uint8_t* drow = bgr.data() + static_cast<size_t>(row) * bgr_stride;
      for (int col = 0; col < plan_before.dst_w; ++col) {
        drow[col * 3 + 0] = srow[col * 4 + 0];
        drow[col * 3 + 1] = srow[col * 4 + 1];
        drow[col * 3 + 2] = srow[col * 4 + 2];
      }
    }

    std::vector<uint8_t> jpeg_bytes;
    if (!encode_bgr24_to_jpeg_wic(
            bgr.data(), plan_before.dst_w, plan_before.dst_h, static_cast<float>(req.quality), jpeg_bytes) ||
        jpeg_bytes.empty()) {
      error_code = "capture_failed";
      return std::nullopt;
    }

    // Re-verify full snapshot signature & overlapping crop visible windows after encoding before committing.
    CapturePlan plan_after_enc = sample_capture_plan(req.crop, clamped_max_w);
    auto visible_after_enc = enumerate_visible_windows();
    if (plan_after_enc.sig != plan_before.sig ||
        !visible_windows_match_in_crop(visible_before, visible_after_enc, crop_rect)) {
      update_geom_gen_for_sig(plan_after_enc.sig);
      error_code = "capture_failed";
      return std::nullopt;
    }

    const uint64_t seq = ++frame_seq_;

    FrameSnapshot snap;
    snap.frame_seq = seq;
    snap.capture_ts_ms = capture_ts_ms;
    snap.display_id = plan_before.display_id;
    snap.geom_gen = geom_gen_before;
    snap.crop_origin_pt = Point{static_cast<double>(plan_before.src_x), static_cast<double>(plan_before.src_y)};
    snap.crop_width_pt = static_cast<double>(plan_before.src_w);
    snap.crop_height_pt = static_cast<double>(plan_before.src_h);
    snap.image_width = plan_before.dst_w;
    snap.image_height = plan_before.dst_h;
    snap.active_window = plan_before.active_win;
    snap.visible_windows = std::move(visible_before);
    snap.secure_input = false;
    snap.jpeg_base64 = base64_encode(jpeg_bytes.data(), jpeg_bytes.size());
    return snap;
  }

 private:
  struct GeomSignature {
    int vx = 0, vy = 0, vw = 0, vh = 0;
    int crop_x = 0, crop_y = 0, crop_w = 0, crop_h = 0;
    int dst_w = 0, dst_h = 0;
    int64_t display_id = 0;
    int dpi = 96;
    uintptr_t fg_hwnd = 0;
    DWORD fg_pid = 0;
    RECT fg_rect{};
    bool operator==(const GeomSignature& o) const {
      return vx == o.vx && vy == o.vy && vw == o.vw && vh == o.vh &&
             crop_x == o.crop_x && crop_y == o.crop_y && crop_w == o.crop_w && crop_h == o.crop_h &&
             dst_w == o.dst_w && dst_h == o.dst_h &&
             display_id == o.display_id && dpi == o.dpi &&
             fg_hwnd == o.fg_hwnd && fg_pid == o.fg_pid &&
             fg_rect.left == o.fg_rect.left && fg_rect.top == o.fg_rect.top &&
             fg_rect.right == o.fg_rect.right && fg_rect.bottom == o.fg_rect.bottom;
    }
    bool operator!=(const GeomSignature& o) const { return !(*this == o); }
  };

  struct CapturePlan {
    int src_x = 0, src_y = 0, src_w = 0, src_h = 0;
    int dst_w = 0, dst_h = 0;
    int64_t display_id = 0;
    std::optional<ActiveWindowInfo> active_win;
    GeomSignature sig{};
  };

  static ActiveWindowInfo build_active_window_info(HWND fg, const RECT& rc, DWORD pid) {
    ActiveWindowInfo info;
    info.window_id = static_cast<int64_t>(reinterpret_cast<uintptr_t>(fg));
    info.pid = static_cast<int64_t>(pid);
    info.bounds_pt = Rect{
        static_cast<double>(rc.left),
        static_cast<double>(rc.top),
        static_cast<double>(std::max<LONG>(0, rc.right - rc.left)),
        static_cast<double>(std::max<LONG>(0, rc.bottom - rc.top)),
    };

    ScopedHandle proc(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid));
    if (proc.h) {
      wchar_t exe_path[MAX_PATH] = {};
      DWORD exe_len = MAX_PATH;
      if (QueryFullProcessImageNameW(proc.h, 0, exe_path, &exe_len) && exe_len > 0) {
        std::wstring_view sv(exe_path, exe_len);
        size_t slash = sv.find_last_of(L"\\/");
        std::wstring_view base = (slash == std::wstring_view::npos) ? sv : sv.substr(slash + 1);
        info.bundle_id = wide_to_utf8(base);
        size_t dot = base.find_last_of(L'.');
        std::wstring_view stem = (dot == std::wstring_view::npos) ? base : base.substr(0, dot);
        info.app_name = wide_to_utf8(stem);
      }
    }
    // Never fall back to mutable window title when process image name cannot be queried.
    return info;
  }

  CapturePlan sample_capture_plan(const std::string& crop, int clamped_max_w) const {
    CapturePlan plan;
    const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
    const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
    const int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    const int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);

    HWND fg = GetForegroundWindow();
    RECT fg_rect{};
    DWORD fg_pid = 0;
    if (fg && IsWindow(fg) && GetWindowRect(fg, &fg_rect)) {
      GetWindowThreadProcessId(fg, &fg_pid);
      if (fg_pid != 0) {
        plan.active_win = build_active_window_info(fg, fg_rect, fg_pid);
      }
    }

    int src_x = vx, src_y = vy, src_w = vw, src_h = vh;
    bool is_full_virtual = true;
    if (crop == "active_window" && plan.active_win &&
        plan.active_win->bounds_pt.width >= 8.0 && plan.active_win->bounds_pt.height >= 8.0) {
      int wx0 = std::max(vx, static_cast<int>(std::floor(plan.active_win->bounds_pt.x)));
      int wy0 = std::max(vy, static_cast<int>(std::floor(plan.active_win->bounds_pt.y)));
      int wx1 = std::min(vx + vw, static_cast<int>(std::ceil(plan.active_win->bounds_pt.x + plan.active_win->bounds_pt.width)));
      int wy1 = std::min(vy + vh, static_cast<int>(std::ceil(plan.active_win->bounds_pt.y + plan.active_win->bounds_pt.height)));
      if (wx1 - wx0 >= 8 && wy1 - wy0 >= 8) {
        src_x = wx0;
        src_y = wy0;
        src_w = wx1 - wx0;
        src_h = wy1 - wy0;
        is_full_virtual = false;
      }
    }

    int dst_w = src_w;
    int dst_h = src_h;
    if (src_w > 0 && dst_w > clamped_max_w) {
      dst_h = std::max(1, static_cast<int>(std::llround(static_cast<double>(src_h) * clamped_max_w / src_w)));
      dst_w = clamped_max_w;
    }

    plan.src_x = src_x;
    plan.src_y = src_y;
    plan.src_w = src_w;
    plan.src_h = src_h;
    plan.dst_w = dst_w;
    plan.dst_h = dst_h;
    plan.display_id = display_id_for_crop(src_x, src_y, src_w, src_h, is_full_virtual);

    plan.sig.vx = vx;
    plan.sig.vy = vy;
    plan.sig.vw = vw;
    plan.sig.vh = vh;
    plan.sig.crop_x = src_x;
    plan.sig.crop_y = src_y;
    plan.sig.crop_w = src_w;
    plan.sig.crop_h = src_h;
    plan.sig.dst_w = dst_w;
    plan.sig.dst_h = dst_h;
    plan.sig.display_id = plan.display_id;
    plan.sig.dpi = query_dpi_for_rect(src_x, src_y, src_w, src_h);
    plan.sig.fg_hwnd = reinterpret_cast<uintptr_t>(fg);
    plan.sig.fg_pid = fg_pid;
    plan.sig.fg_rect = fg_rect;
    return plan;
  }

  int64_t update_geom_gen_for_sig(const GeomSignature& sig) {
    std::lock_guard<std::mutex> lock(mu_);
    if (!has_sig_ || sig != last_sig_) {
      has_sig_ = true;
      last_sig_ = sig;
      ++geom_gen_;
    }
    return geom_gen_;
  }

  static bool encode_bgr24_to_jpeg_wic(
      const uint8_t* bgr, int width, int height, float quality, std::vector<uint8_t>& out_jpeg) {
    ScopedComInit com;
    ComRelease<IWICImagingFactory> factory;
    ComRelease<IStream> stream;
    ComRelease<IWICBitmapEncoder> encoder;
    ComRelease<IWICBitmapFrameEncode> frame;
    ComRelease<IPropertyBag2> props;

    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                                IID_IWICImagingFactory, reinterpret_cast<void**>(&factory.ptr)))) {
      return false;
    }
    if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream.ptr))) return false;
    if (FAILED(factory.ptr->CreateEncoder(GUID_ContainerFormatJpeg, nullptr, &encoder.ptr))) return false;
    if (FAILED(encoder.ptr->Initialize(stream.ptr, WICBitmapEncoderNoCache))) return false;
    if (FAILED(encoder.ptr->CreateNewFrame(&frame.ptr, &props.ptr))) return false;

    if (props.ptr) {
      PROPBAG2 opt{};
      wchar_t prop_name[] = L"ImageQuality";
      opt.pstrName = prop_name;
      VARIANT var;
      VariantInit(&var);
      var.vt = VT_R4;
      var.fltVal = std::clamp(quality, 0.1f, 1.0f);
      props.ptr->Write(1, &opt, &var);
    }

    if (FAILED(frame.ptr->Initialize(props.ptr))) return false;
    if (FAILED(frame.ptr->SetSize(static_cast<UINT>(width), static_cast<UINT>(height)))) return false;
    WICPixelFormatGUID fmt = GUID_WICPixelFormat24bppBGR;
    if (FAILED(frame.ptr->SetPixelFormat(&fmt))) return false;

    const UINT stride = static_cast<UINT>(width) * 3;
    const UINT buf_size = stride * static_cast<UINT>(height);
    if (FAILED(frame.ptr->WritePixels(static_cast<UINT>(height), stride, buf_size, const_cast<BYTE*>(bgr)))) {
      return false;
    }
    if (FAILED(frame.ptr->Commit())) return false;
    if (FAILED(encoder.ptr->Commit())) return false;

    STATSTG stat{};
    if (FAILED(stream.ptr->Stat(&stat, STATFLAG_NONAME))) return false;
    const size_t total = static_cast<size_t>(stat.cbSize.QuadPart);
    if (total == 0) return false;

    HGLOBAL hmem = nullptr;
    if (FAILED(GetHGlobalFromStream(stream.ptr, &hmem)) || !hmem) return false;
    ScopedGlobalLock locked(hmem);
    if (!locked.ptr) return false;
    out_jpeg.assign(static_cast<const uint8_t*>(locked.ptr),
                    static_cast<const uint8_t*>(locked.ptr) + total);
    return true;
  }

  std::atomic<uint64_t> frame_seq_{0};
  std::mutex mu_;
  bool has_sig_ = false;
  GeomSignature last_sig_{};
  int64_t geom_gen_ = 1;
  std::string last_crop_ = "active_window";
  int last_max_width_ = kDefaultMaxWidth;
};

}  // namespace comma::qcc::win

#endif  // _WIN32
