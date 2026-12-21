// Capture-worker only. Use the SDK's image ABI, but resolve all calls at runtime.
// MinGW supplies the structures without the entry point declarations.
#include <magnification.h>
#include <stddef.h>

_Static_assert(MW_FILTERMODE_EXCLUDE == 0 && offsetof(MAGIMAGEHEADER,width) == 0 &&
    offsetof(MAGIMAGEHEADER,height) == 4 && offsetof(MAGIMAGEHEADER,format) == 8 &&
    offsetof(MAGIMAGEHEADER,stride) == 24 && offsetof(MAGIMAGEHEADER,offset) == 28 &&
    offsetof(MAGIMAGEHEADER,cbSize) == 32 && sizeof(MAGIMAGEHEADER) == 32 + sizeof(SIZE_T),
    "Magnification image ABI");

typedef BOOL (CALLBACK *SdScaleFn)(HWND,void *,MAGIMAGEHEADER,void *,MAGIMAGEHEADER,RECT,RECT,HRGN);
static struct {
  HMODULE dll;
  BOOL (WINAPI *init)(void);
  BOOL (WINAPI *uninit)(void);
  BOOL (WINAPI *source)(HWND,RECT);
  BOOL (WINAPI *filter)(HWND,DWORD,int,HWND *);
  BOOL (WINAPI *callback)(HWND,SdScaleFn);
  DWORD thread;
  HWND host, window, excluded[SD_MAX_EXCLUDED];
  int count;
  // Borrowed only during the synchronous MagSetWindowSource call.
  HDC dc;
  int w, h;
  BOOL copied;
} mag;
static int64_t mag_retry;

enum { SD_DXGI = 1, SD_MAG, SD_GDI };
int sd_win_last_capture_backend;
DWORD sd_win_last_mag_error;
char sd_win_last_mag_diag[160];

// High byte identifies the failed step even when the API sets no last error.
enum { MAG_LOAD = 1, MAG_EXPORT, MAG_INIT, MAG_CLASS, MAG_HOST, MAG_CHILD, MAG_CALLBACK,
       MAG_THREAD, MAG_FILTER, MAG_POSITION, MAG_SOURCE, MAG_NO_FRAME, MAG_HEADER, MAG_COPY,
       MAG_CB_MISMATCH = 15 };
static BOOL mag_error(unsigned step) {
  sd_win_last_mag_error = (step << 24) | (GetLastError() & 0xffffff);
  return FALSE;
}

static BOOL mag_valid_image(const void *data,MAGIMAGEHEADER s) {
  // The callback supplies the first pixel directly. Treat offset as diagnostic only.
  return data && s.width && s.height && s.width <= INT_MAX && s.height <= INT_MAX &&
      s.stride >= 4 && !(s.stride % 4) && s.stride/4 <= LONG_MAX &&
      s.width <= s.stride/4 && (size_t)s.height <= s.cbSize/s.stride &&
      (IsEqualGUID(&s.format,&GUID_WICPixelFormat32bppRGBA) ||
       IsEqualGUID(&s.format,&GUID_WICPixelFormat32bppBGRA) ||
       IsEqualGUID(&s.format,&GUID_WICPixelFormat32bppBGR) ||
       IsEqualGUID(&s.format,&GUID_WICPixelFormat32bppPBGRA) ||
       IsEqualGUID(&s.format,&GUID_WICPixelFormat32bppPRGBA));
}

static BOOL CALLBACK mag_scale_cb(HWND hwnd,void *data,MAGIMAGEHEADER s,void *dest,
                                  MAGIMAGEHEADER d,RECT full,RECT clip,HRGN dirty) {
  (void)hwnd; (void)dest; (void)d; (void)full; (void)clip; (void)dirty;
  if (!mag.dc) return FALSE; // Ignore redraws outside MagSetWindowSource.
  if (GetCurrentThreadId() != mag.thread) return mag_error(MAG_CB_MISMATCH);
  if (!mag_valid_image(data,s)) {
    DWORD error = GetLastError();
    const BYTE *tail = s.format.Data4;
    snprintf(sd_win_last_mag_diag,sizeof sd_win_last_mag_diag,
             "data=%d w=%u h=%u stride=%u offset=%u cb=%llu "
             "fmt=%08lx-%04x-%04x-%02x%02x-%02x%02x%02x%02x%02x%02x",
             data != NULL,s.width,s.height,s.stride,s.offset,(unsigned long long)s.cbSize,
             (unsigned long)s.format.Data1,s.format.Data2,s.format.Data3,
             tail[0],tail[1],tail[2],tail[3],tail[4],tail[5],tail[6],tail[7]);
    SetLastError(error);
    return mag_error(MAG_HEADER);
  }
  // Magnification labels its native BGRA bytes as RGBA on some systems.
  BITMAPINFO bi = {0};
  bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bi.bmiHeader.biWidth = (LONG)(s.stride/4);
  bi.bmiHeader.biHeight = -(LONG)s.height;
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  bi.bmiHeader.biCompression = BI_RGB;
  if (StretchDIBits(mag.dc,0,0,mag.w,mag.h,0,0,(int)s.width,(int)s.height,
                    data,&bi,DIB_RGB_COLORS,SRCCOPY) <= 0)
    return mag_error(MAG_COPY);
  mag.copied = TRUE;
  return TRUE;
}

static void close_mag(void) {
  if (mag.thread && mag.thread != GetCurrentThreadId()) return;
  if (mag.host) DestroyWindow(mag.host); // Also destroys the child.
  if (mag.thread) mag.uninit();
  if (mag.dll) FreeLibrary(mag.dll);
  ZeroMemory(&mag,sizeof mag);
  mag_retry = 0;
}

static BOOL open_mag(void) {
  mag.dll = LoadLibraryExW(L"Magnification.dll",NULL,LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!mag.dll) return mag_error(MAG_LOAD);
#define SD_MAG_PROC(field,name) do { \
  FARPROC proc = GetProcAddress(mag.dll,name); \
  if (!proc) return mag_error(MAG_EXPORT); \
  memcpy(&mag.field,&proc,sizeof proc); \
} while (0)
  SD_MAG_PROC(init,"MagInitialize");
  SD_MAG_PROC(uninit,"MagUninitialize");
  SD_MAG_PROC(source,"MagSetWindowSource");
  SD_MAG_PROC(filter,"MagSetWindowFilterList");
  SD_MAG_PROC(callback,"MagSetImageScalingCallback");
#undef SD_MAG_PROC
  if (!mag.init()) return mag_error(MAG_INIT);
  mag.thread = GetCurrentThreadId();
  // FROM_ADDRESS takes a code address through a string-typed parameter.
  WNDPROC proc = DefWindowProcW;
  LPCWSTR address;
  memcpy(&address,&proc,sizeof address);
  HMODULE hinst;
  if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                          GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,address,&hinst))
    hinst = GetModuleHandleW(NULL);
  WNDCLASSEXW wc = {0};
  wc.cbSize = sizeof wc;
  wc.lpfnWndProc = proc;
  wc.hInstance = hinst;
  wc.hCursor = LoadCursorW(NULL,(LPCWSTR)IDC_ARROW);
  wc.lpszClassName = L"CommaSkydiveMagHost";
  if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
    return mag_error(MAG_CLASS);
  mag.host = CreateWindowExW(WS_EX_LAYERED,wc.lpszClassName,L"MagnifierHost",0,
                             0,0,0,0,NULL,NULL,hinst,NULL);
  if (!mag.host) return mag_error(MAG_HOST);
  mag.window = CreateWindowExW(0,L"Magnifier",L"MagnifierWindow",WS_CHILD | WS_VISIBLE,
                               0,0,0,0,mag.host,NULL,hinst,NULL);
  if (!mag.window) return mag_error(MAG_CHILD);
  ShowWindow(mag.host,SW_HIDE);
  return mag.callback(mag.window,mag_scale_cb) || mag_error(MAG_CALLBACK);
}

static BOOL mag_filter(HWND *excluded,int count) {
  if (count <= 0 || count > SD_MAX_EXCLUDED) return FALSE;
  size_t bytes = (size_t)count*sizeof(HWND);
  if (count == mag.count && !memcmp(mag.excluded,excluded,bytes)) return TRUE;
  if (!mag.filter(mag.window,MW_FILTERMODE_EXCLUDE,count,excluded)) return mag_error(MAG_FILTER);
  memcpy(mag.excluded,excluded,bytes);
  mag.count = count;
  return TRUE;
}

static void pump_mag(void) {
  // Service broadcasts to the hidden host without starving the next frame.
  MSG msg;
  for (int i=0; i<32 && PeekMessageW(&msg,NULL,0,0,PM_REMOVE); ++i) DispatchMessageW(&msg);
}

static BOOL copy_mag(HDC mem,int w,int h,const int32_t *b,HWND *excluded,int count,
                     int64_t *mono,int64_t *wall) {
  sd_win_last_mag_diag[0] = 0;
  if (!count) return FALSE;
  if (mag.thread && mag.thread != GetCurrentThreadId()) return mag_error(MAG_THREAD);
  if (!mag.window && sd_mono_us() < mag_retry) return FALSE;
  if (!mag.window && !open_mag()) {
    close_mag();
    mag_retry = sd_mono_us() + 5000000;
    return FALSE;
  }
  if (!mag_filter(excluded,count)) return FALSE;
  // Keep the layered host hidden at zero size. Position only the magnifier.
  if (!SetWindowPos(mag.window,NULL,b[0],b[1],b[2],b[3],0))
    return mag_error(MAG_POSITION);
  pump_mag();
  RECT src = {b[0],b[1],b[0]+b[2],b[1]+b[3]};
  mag.w = w;
  mag.h = h;
  mag.copied = FALSE;
  mag.dc = mem;
  SetLastError(0);
  BOOL ok = mag.source(mag.window,src);
  mag.dc = NULL;
  if (!sd_win_last_mag_error && (!ok || !mag.copied)) mag_error(ok ? MAG_NO_FRAME : MAG_SOURCE);
  BOOL failed = sd_win_last_mag_error != 0;
  if (!failed) {
    *wall = sd_now_ms();
    *mono = sd_mono_us();
  }
  pump_mag();
  return !failed;
}
