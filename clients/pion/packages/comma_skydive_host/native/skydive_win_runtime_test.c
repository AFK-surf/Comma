// Run on a Windows desktop with the real capture, overlay and audio backends.
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <string.h>
#include <wchar.h>
#include "skydive_native.h"

void sd_os_overlay_update(const char *json, int32_t visible, double x, double y);
void sd_os_overlay_clear(void);
int32_t sd_os_mic_open(const char *device_name);
void sd_os_mic_close(void);

static BOOL overlay_visible(void) {
  HWND hwnd = NULL;
  while ((hwnd = FindWindowExW(NULL,hwnd,L"CommaSkydiveOverlay",NULL))) {
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd,&pid);
    if (pid == GetCurrentProcessId() && IsWindowVisible(hwnd)) return TRUE;
  }
  return FALSE;
}

// Check the real predicate too. A runner without DXGI can fall back to GDI
// even if the capture worker never recognizes the parent window.
BOOL parent_qcc_on_monitor(const int32_t *bounds);

enum { half_width = 120, height = 180 };

// dcomp.h declares overloaded C++ methods. Mirror only the vtable prefixes
// used here, including the three inherited IUnknown entries.
typedef struct CompDevice CompDevice;
typedef struct CompTarget CompTarget;
typedef struct CompVisual CompVisual;
typedef struct {
  IUnknownVtbl base;
  HRESULT (STDMETHODCALLTYPE *Commit)(CompDevice *);
  FARPROC unused[2];
  HRESULT (STDMETHODCALLTYPE *CreateTargetForHwnd)(CompDevice *,HWND,BOOL,CompTarget **);
  HRESULT (STDMETHODCALLTYPE *CreateVisual)(CompDevice *,CompVisual **);
} DeviceMethods;
typedef struct {
  IUnknownVtbl base;
  HRESULT (STDMETHODCALLTYPE *SetRoot)(CompTarget *,CompVisual *);
} TargetMethods;
typedef struct {
  IUnknownVtbl base;
  FARPROC unused[12];
  HRESULT (STDMETHODCALLTYPE *SetContent)(CompVisual *,IUnknown *);
} VisualMethods;
struct CompDevice { const DeviceMethods *lpVtbl; };
struct CompTarget { const TargetMethods *lpVtbl; };
struct CompVisual { const VisualMethods *lpVtbl; };

#define CHECK_SLOT(type,method,index) \
  _Static_assert(offsetof(type,method) == (index)*sizeof(FARPROC), #method " slot")
CHECK_SLOT(DeviceMethods,Commit,3);
CHECK_SLOT(DeviceMethods,CreateTargetForHwnd,6);
CHECK_SLOT(DeviceMethods,CreateVisual,7);
CHECK_SLOT(TargetMethods,SetRoot,3);
CHECK_SLOT(VisualMethods,SetContent,15);

static const IID comp_id = {0xc37ea93a,0xe7aa,0x450d,{0xb1,0x6f,0x97,0x46,0xcb,0x04,0x07,0xf3}};
static const IID dxgi_id = {0x54ec77fa,0x1377,0x44e6,{0x8c,0x32,0x88,0xfd,0x5f,0x44,0xc8,0x4c}};
static const IID factory_id = {0x50c83a1c,0xe072,0x4c48,{0x87,0xb0,0x36,0x30,0xfa,0x36,0xa6,0xd0}};
static const IID texture_id = {0x6f15aaf2,0xd208,0x4e89,{0x9a,0xb4,0x48,0x95,0x35,0xd3,0x4f,0x9c}};

typedef HRESULT (WINAPI *CreateD3D)(IDXGIAdapter *,D3D_DRIVER_TYPE,HMODULE,UINT,
    const D3D_FEATURE_LEVEL *,UINT,UINT,ID3D11Device **,D3D_FEATURE_LEVEL *,ID3D11DeviceContext **);
typedef HRESULT (WINAPI *CreateComposition)(IDXGIDevice *,REFIID,void **);

typedef struct {
  HMODULE d3d, dcomp;
  ID3D11Device *device;
  ID3D11DeviceContext *context;
  IDXGISwapChain1 *chain;
  ID3D11RenderTargetView *view;
  CompDevice *composition;
  CompTarget *target;
  CompVisual *visual;
} RedSurface;

static void check_hr(HRESULT hr, const char *call) {
  if (FAILED(hr)) {
    fprintf(stderr,"%s failed: 0x%08lx\n",call,(unsigned long)hr);
    exit(3);
  }
}
#define CHECK_HR(call) check_hr((call),#call)

static void attach_red_surface(HWND hwnd,RedSurface *s) {
  s->d3d = LoadLibraryExW(L"d3d11.dll",NULL,LOAD_LIBRARY_SEARCH_SYSTEM32);
  s->dcomp = LoadLibraryExW(L"dcomp.dll",NULL,LOAD_LIBRARY_SEARCH_SYSTEM32);
  assert(s->d3d && s->dcomp);
  CreateD3D create;
  CreateComposition compose;
  FARPROC fn = GetProcAddress(s->d3d,"D3D11CreateDevice");
  memcpy(&create,&fn,sizeof create);
  fn = GetProcAddress(s->dcomp,"DCompositionCreateDevice");
  memcpy(&compose,&fn,sizeof compose);
  assert(create && compose);
  HRESULT hr = create(NULL,D3D_DRIVER_TYPE_HARDWARE,NULL,D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                      NULL,0,D3D11_SDK_VERSION,&s->device,NULL,&s->context);
  if (FAILED(hr))
    CHECK_HR(create(NULL,D3D_DRIVER_TYPE_WARP,NULL,D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                    NULL,0,D3D11_SDK_VERSION,&s->device,NULL,&s->context));

  IDXGIDevice *dxgi = NULL;
  IDXGIAdapter *adapter = NULL;
  IDXGIFactory2 *factory = NULL;
  CHECK_HR(ID3D11Device_QueryInterface(s->device,&dxgi_id,(void **)&dxgi));
  CHECK_HR(IDXGIDevice_GetAdapter(dxgi,&adapter));
  CHECK_HR(IDXGIAdapter_GetParent(adapter,&factory_id,(void **)&factory));
  DXGI_SWAP_CHAIN_DESC1 desc = {0};
  desc.Width = half_width;
  desc.Height = height;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.SampleDesc.Count = 1;
  desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
  desc.BufferCount = 2;
  desc.Scaling = DXGI_SCALING_STRETCH;
  desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
  desc.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;
  CHECK_HR(IDXGIFactory2_CreateSwapChainForComposition(factory,(IUnknown *)s->device,&desc,NULL,&s->chain));
  IDXGIFactory2_Release(factory);
  IDXGIAdapter_Release(adapter);

  ID3D11Texture2D *buffer = NULL;
  CHECK_HR(IDXGISwapChain1_GetBuffer(s->chain,0,&texture_id,(void **)&buffer));
  CHECK_HR(ID3D11Device_CreateRenderTargetView(s->device,(ID3D11Resource *)buffer,NULL,&s->view));
  ID3D11Texture2D_Release(buffer);
  const FLOAT red[] = {1.0f,0.0f,0.0f,1.0f};
  ID3D11DeviceContext_ClearRenderTargetView(s->context,s->view,red);
  CHECK_HR(IDXGISwapChain1_Present(s->chain,0,0));

  CHECK_HR(compose(dxgi,&comp_id,(void **)&s->composition));
  IDXGIDevice_Release(dxgi);
  CompDevice *device = s->composition;
  CHECK_HR(device->lpVtbl->CreateTargetForHwnd(device,hwnd,TRUE,&s->target));
  CHECK_HR(device->lpVtbl->CreateVisual(device,&s->visual));
  CHECK_HR(s->visual->lpVtbl->SetContent(s->visual,(IUnknown *)s->chain));
  CHECK_HR(s->target->lpVtbl->SetRoot(s->target,s->visual));
  CHECK_HR(device->lpVtbl->Commit(device));
}

static void release_red_surface(RedSurface *s) {
  IUnknown_Release((IUnknown *)s->target);
  IUnknown_Release((IUnknown *)s->visual);
  IUnknown_Release((IUnknown *)s->composition);
  ID3D11RenderTargetView_Release(s->view);
  IDXGISwapChain1_Release(s->chain);
  ID3D11DeviceContext_Release(s->context);
  ID3D11Device_Release(s->device);
  FreeLibrary(s->dcomp);
  FreeLibrary(s->d3d);
}

static POINT origin(void) {
  RECT work;
  assert(SystemParametersInfoW(SPI_GETWORKAREA,0,&work,0));
  assert(work.right-work.left >= 2*half_width && work.bottom-work.top >= height);
  return (POINT){(work.left+work.right)/2-half_width,(work.top+work.bottom-height)/2};
}

static HWND panel(const WCHAR *cls,const WCHAR *title,DWORD style,int width,COLORREF color) {
  WNDCLASSW wc = {0};
  wc.lpfnWndProc = DefWindowProcW;
  wc.hInstance = GetModuleHandleW(NULL);
  wc.lpszClassName = cls;
  if (!(style & WS_EX_NOREDIRECTIONBITMAP)) {
    wc.hbrBackground = CreateSolidBrush(color);
    assert(wc.hbrBackground);
  }
  assert(RegisterClassW(&wc));
  POINT p = origin();
  HWND hwnd = CreateWindowExW(style|WS_EX_TOPMOST|WS_EX_TOOLWINDOW,cls,title,WS_POPUP,
                              p.x,p.y,width,height,NULL,NULL,wc.hInstance,NULL);
  assert(hwnd);
  if (style & WS_EX_LAYERED) assert(SetLayeredWindowAttributes(hwnd,0,255,LWA_ALPHA));
  assert(SetWindowPos(hwnd,HWND_TOPMOST,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_SHOWWINDOW));
  InvalidateRect(hwnd,NULL,TRUE);
  UpdateWindow(hwnd);
  return hwnd;
}

static void dispatch_pending(void) {
  MSG msg;
  for (int i=0; i<64 && PeekMessageW(&msg,NULL,0,0,PM_REMOVE); ++i) {
    TranslateMessage(&msg);
    DispatchMessageW(&msg);
  }
}

static DWORD run_child(BOOL noredir) {
  HWND qcc = panel(noredir ? L"SDDirect" : L"SDLayered",L"Quick Control Computer",
                   noredir ? WS_EX_NOREDIRECTIONBITMAP : WS_EX_LAYERED,half_width,RGB(255,0,0));
  RedSurface surface = {0};
  if (noredir) attach_red_surface(qcc,&surface);
  for (int i=0; i<4; ++i) {
    dispatch_pending();
    Sleep(10);
  }
  WCHAR exe[32768];
  DWORD n = GetModuleFileNameW(NULL,exe,32768);
  assert(n && n < 32768);
  WCHAR layered[] = L"runtime.exe --child", direct[] = L"runtime.exe --child-noredir";
  STARTUPINFOW start = {0};
  start.cb = sizeof start;
  PROCESS_INFORMATION proc = {0};
  assert(CreateProcessW(exe,noredir ? direct : layered,NULL,NULL,FALSE,0,NULL,NULL,&start,&proc));
  CloseHandle(proc.hThread);
  ULONGLONG deadline = GetTickCount64() + 60000;
  for (;;) {
    ULONGLONG now = GetTickCount64();
    DWORD remaining = now < deadline ? (DWORD)(deadline-now) : 0;
    DWORD result = MsgWaitForMultipleObjects(1,&proc.hProcess,FALSE,remaining,QS_ALLINPUT);
    if (result == WAIT_OBJECT_0) break;
    if (!remaining || result != WAIT_OBJECT_0+1) {
      TerminateProcess(proc.hProcess,124);
      WaitForSingleObject(proc.hProcess,1000);
      CloseHandle(proc.hProcess);
      assert(0 && "Windows capture child timed out or wait failed");
    }
    dispatch_pending();
  }
  DWORD code;
  assert(GetExitCodeProcess(proc.hProcess,&code));
  CloseHandle(proc.hProcess);
  if (noredir) release_red_surface(&surface);
  DestroyWindow(qcc);
  return code;
}

static COLORREF screen_pixel(POINT p) {
  HDC screen = GetDC(NULL);
  HDC dc = CreateCompatibleDC(screen);
  HBITMAP pixel = CreateCompatibleBitmap(screen,1,1);
  assert(screen && dc && pixel);
  HGDIOBJ old = SelectObject(dc,pixel);
  assert(old && BitBlt(dc,0,0,1,1,screen,p.x,p.y,SRCCOPY|CAPTUREBLT));
  COLORREF color = GetPixel(dc,0,0);
  SelectObject(dc,old);
  DeleteObject(pixel);
  DeleteDC(dc);
  ReleaseDC(NULL,screen);
  return color;
}

#define RGB_VALUES(c) (int)GetRValue(c),(int)GetGValue(c),(int)GetBValue(c)

static COLORREF expect_red(POINT p) {
  COLORREF c = CLR_INVALID;
  for (int i=0; i<40; ++i) {
    c = screen_pixel(p);
    if (GetRValue(c)>180 && GetGValue(c)<80) return c;
    Sleep(10);
  }
  fprintf(stderr,"Expected red at (%ld,%ld), got %d,%d,%d\n",p.x,p.y,RGB_VALUES(c));
  exit(2);
}

static COLORREF sample(const uint8_t *pixels,const int32_t *b,POINT p) {
  int x = p.x-b[0], y = p.y-b[1];
  assert(x>=0 && x<b[2] && y>=0 && y<b[3]);
  const uint8_t *bgra = pixels+4*((size_t)y*b[2]+x);
  return RGB(bgra[2],bgra[1],bgra[0]);
}

extern int sd_win_last_capture_backend;
extern DWORD sd_win_last_mag_error;
extern char sd_win_last_mag_diag[160];
static const char *backend(void) {
  switch (sd_win_last_capture_backend) {
    case 1: return "dxgi";
    case 2: return "mag";
    case 3: return "gdi";
    default: return "unknown";
  }
}

static int64_t capture_frame(const int32_t *b,POINT left,POINT right,
                             COLORREF *a,COLORREF *c) {
  int64_t wall = 0, mono = 0, seq = 0;
  assert(sd_os_capture_request(NULL,b[2],b[3],0) == 0);
  ULONGLONG deadline = GetTickCount64() + 5000;
  int32_t diff;
  uint8_t *pixels;
  while (!(pixels = sd_os_capture_poll(&wall,&mono,&seq,&diff))) {
    if (diff < 0) {
      fprintf(stderr,"capture_frame backend error: diff=%d backend=%s mag_err=0x%lx%s%s\n",
              diff,backend(),sd_win_last_mag_error,
              sd_win_last_mag_diag[0] ? " mag_diag=" : "",sd_win_last_mag_diag);
      exit(4);
    }
    if (GetTickCount64() >= deadline) {
      fprintf(stderr,"capture_frame timed out after 5000 ms (backend=%s mag_err=0x%lx%s%s)\n",
              backend(),sd_win_last_mag_error,
              sd_win_last_mag_diag[0] ? " mag_diag=" : "",sd_win_last_mag_diag);
      exit(5);
    }
    Sleep(1);
  }
  fprintf(stderr,"backend=%s mag_err=0x%lx seq=%lld%s%s\n",backend(),sd_win_last_mag_error,
          (long long)seq,sd_win_last_mag_diag[0] ? " mag_diag=" : "",sd_win_last_mag_diag);
  assert(wall > 0 && mono > 0 && seq > 0);
  *a = sample(pixels,b,left);
  *c = sample(pixels,b,right);
  fprintf(stderr,"Skydive left=%d,%d,%d right=%d,%d,%d\n",RGB_VALUES(*a),RGB_VALUES(*c));
  assert(sd_win_last_capture_backend == 2);
  assert(GetRValue(*a)<60 && GetGValue(*a)>150 && GetBValue(*a)>180);
  assert(GetRValue(*c)<60 && GetGValue(*c)>150 && GetBValue(*c)>180);
  sd_os_capture_finish(1);
  return seq;
}

static HWND find_own_mag_host(void) {
  HWND h = NULL;
  while ((h = FindWindowExW(NULL, h, L"CommaSkydiveMagHost", NULL)) != NULL) {
    DWORD pid = 0;
    if (GetWindowThreadProcessId(h, &pid) && pid == GetCurrentProcessId()) return h;
  }
  return NULL;
}

static ULONGLONG filetime_u64(FILETIME t) {
  return ((ULONGLONG)t.dwHighDateTime << 32) | t.dwLowDateTime;
}

static void check_child(BOOL noredir) {
  int32_t b[4], scale;
  int64_t id;
  HMONITOR primary = MonitorFromPoint((POINT){0,0},MONITOR_DEFAULTTOPRIMARY);
  assert(!sd_os_set_display((int64_t)(intptr_t)primary));
  assert(!sd_os_screen_geometry_ex(b,b+1,b+2,b+3,&scale,&id));
  assert(b[2]>0 && b[3]>0 && scale>0 && parent_qcc_on_monitor(b));
  POINT p = origin(), cursor;
  assert(GetCursorPos(&cursor));
  // Sample away from the real pointer that the host draws on its frames.
  int y = p.y + (cursor.y < p.y+height/2 ? 3*height/4 : height/4);
  POINT left = {p.x+half_width/2,y}, right = {p.x+3*half_width/2,y};
  COLORREF control = expect_red(left);
  COLORREF a, c;
  int64_t first = capture_frame(b,left,right,&a,&c);
  HWND host = find_own_mag_host();
  assert(host != NULL);
  DWORD tid = GetWindowThreadProcessId(host, NULL);
  assert(tid != 0);
  HANDLE worker = OpenThread(THREAD_QUERY_LIMITED_INFORMATION, FALSE, tid);
  assert(worker != NULL);
  FILETIME created, exited, k0, u0, k1, u1;
  assert(GetThreadTimes(worker, &created, &exited, &k0, &u0));
  Sleep(200);
  assert(GetThreadTimes(worker, &created, &exited, &k1, &u1));
  CloseHandle(worker);
  ULONGLONG idle_cpu_ms = ((filetime_u64(k1) - filetime_u64(k0)) +
                           (filetime_u64(u1) - filetime_u64(u0))) / 10000ULL;
  ULONGLONG t0 = GetTickCount64();
  DWORD_PTR res = 0;
  LRESULT ok = SendMessageTimeoutW(host, WM_NULL, 0, 0, SMTO_BLOCK, 1000, &res);
  ULONGLONG idle_ms = GetTickCount64() - t0;
  fprintf(stderr, "mag_host idle_ms=%llu idle_cpu_ms=%llu\n",
          (unsigned long long)idle_ms, (unsigned long long)idle_cpu_ms);
  assert(ok != 0 && idle_ms < 500 && idle_cpu_ms < 50);
  if (!noredir) {
    char json[256];
    int count = snprintf(json,sizeof json,
        "[{\"kind\":\"fill\",\"color\":\"#ff0000\",\"text\":\"\","
        "\"x\":%.8f,\"y\":%.8f,\"w\":%.8f,\"h\":%.8f}]",
        (double)(p.x+half_width-b[0])/b[2],(double)(p.y-b[1])/b[3],
        (double)half_width/b[2],(double)height/b[3]);
    assert(count>0 && (size_t)count<sizeof json);
    ULONGLONG overlay_t0 = GetTickCount64();
    sd_os_overlay_update(json,1,0.1,0.1);
    for (int i=0; i<40 && !overlay_visible(); ++i) Sleep(10);
    BOOL visible = overlay_visible();
    ULONGLONG overlay_ms = GetTickCount64() - overlay_t0;
    fprintf(stderr, "overlay_visible=%d overlay_ms=%llu\n", (int)visible, (unsigned long long)overlay_ms);
    assert(visible);
    COLORREF red = expect_red(right);
    COLORREF under_left, under_right;
    int64_t second = capture_frame(b,left,right,&under_left,&under_right);
    sd_os_overlay_clear();
    assert(second>first && !overlay_visible());
    printf("{\"overlay_rgb\":[%d,%d,%d],\"under_overlay_rgb\":[%d,%d,%d]}\n",
           RGB_VALUES(red),RGB_VALUES(under_right));
  }
  sd_os_capture_stop();
  assert(find_own_mag_host() == NULL);
  // The same QCC must remain excluded after a display change restarts capture.
  expect_red(left);
  assert(capture_frame(b,left,right,&a,&c) > first);
  sd_os_capture_stop();
  assert(find_own_mag_host() == NULL);
  uint32_t permissions = sd_os_check_permissions();
  assert(permissions == 3 || permissions == 7);
  int mic = sd_os_mic_open("");
  sd_os_mic_close();
  printf("{\"skydive_win_runtime\":\"ok\",\"mode\":\"%s\",\"width\":%d,\"height\":%d,"
         "\"scale\":%d,\"permissions\":%u,\"mic\":%d,\"control_rgb\":[%d,%d,%d],"
         "\"backend\":\"%s\",\"mag_err\":%lu,\"mag_host_idle_ms\":%llu,\"mag_host_idle_cpu_ms\":%llu,"
         "\"left_rgb\":[%d,%d,%d],\"right_rgb\":[%d,%d,%d]}\n",
         noredir ? "noredir" : "layered",b[2],b[3],scale,permissions,mic,
         RGB_VALUES(control),backend(),sd_win_last_mag_error,idle_ms,idle_cpu_ms,
         RGB_VALUES(a),RGB_VALUES(c));
}

int main(int argc,char **argv) {
  SetProcessDPIAware();
  if (argc == 2) {
    assert(!strcmp(argv[1],"--child") || !strcmp(argv[1],"--child-noredir"));
    check_child(!strcmp(argv[1],"--child-noredir"));
    return 0;
  }
  HWND main_window = panel(L"SDMain",L"Comma",0,2*half_width,RGB(0,200,255));
  DWORD code = run_child(FALSE);
  if (!code) code = run_child(TRUE);
  DestroyWindow(main_window);
  return (int)code;
}
