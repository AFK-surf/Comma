// Standalone Windows regression test. No audio endpoint or display is required.
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <winsock2.h>
#include <windows.h>
#include <assert.h>

static INPUT recorded[8];
static UINT recorded_count;
static WORD reject_vk;
static HKL test_layout(DWORD thread) {
  return thread ? NULL : (HKL)(UINT_PTR)1;
}
#define GetForegroundWindow() ((HWND)(UINT_PTR)1)
static DWORD test_pid = 33, test_cloak;
static BOOL test_visible = TRUE, test_iconic;
static RECT test_rect = {10,10,100,100};
static const WCHAR *test_title = L"Quick Control Computer";
static BOOL with_overlay;
static const WCHAR *test_class = L"CommaSkydiveOverlay";
static DWORD test_thread(HWND window,DWORD *pid) {
  if (pid) *pid = (UINT_PTR)window == 2 ? GetCurrentProcessId() : test_pid;
  return 7;
}
static HRESULT WINAPI test_attribute(HWND hwnd,DWORD attr,PVOID value,DWORD size) {
  assert(hwnd && attr == 14 && size == sizeof(DWORD));
  *(DWORD *)value = test_cloak;
  return S_OK;
}
#define GetWindowThreadProcessId(window,pid) test_thread(window,pid)
static void enumerate_test_windows(WNDENUMPROC callback,LPARAM data) {
  if (callback((HWND)(UINT_PTR)1,data) && with_overlay) callback((HWND)(UINT_PTR)2,data);
}
#define EnumWindows(callback,data) enumerate_test_windows(callback,data)
#define GetClassNameW(hwnd,name,n) ((void)(hwnd),lstrcpynW(name,test_class,n),lstrlenW(name))
#define IsWindowVisible(hwnd) ((void)(hwnd),test_visible)
#define IsIconic(hwnd) ((void)(hwnd),test_iconic)
#define GetWindowRect(hwnd,r) ((void)(hwnd),*(r)=test_rect,TRUE)
#define GetWindowTextW(hwnd,title,n) ((void)(hwnd),lstrcpynW(title,test_title,n),lstrlenW(title))
#define GetKeyboardLayout(thread) test_layout(thread)
#define VkKeyScanExW(ch,layout) ((ch)=='/' && (layout) ? 0x137 : -1)
#define MapVirtualKeyExW(vk,mode,layout) ((UINT)0)
static UINT record_input(UINT count, INPUT *events) {
  if (reject_vk && events[0].ki.wVk == reject_vk) return 0;
  assert(recorded_count + count <= 8);
  memcpy(recorded + recorded_count, events, count * sizeof(INPUT));
  recorded_count += count;
  return count;
}
#define SendInput(count,events,size) ((void)(size),record_input(count,events))
#define GetAsyncKeyState(key) ((SHORT)0)
static int denied_key;
static LSTATUS consent(HKEY root,const wchar_t *key,wchar_t *value) {
  int index=(root==HKEY_LOCAL_MACHINE ? 2 : 0)+(wcsstr(key,L"\\NonPackaged")!=NULL);
  if (index!=denied_key) return ERROR_FILE_NOT_FOUND;
  memcpy(value,L"dEnY",sizeof L"dEnY");
  return ERROR_SUCCESS;
}
#define RegGetValueW(root,key,name,flags,type,value,size) ((void)(size),consent(root,key,value))
#include "skydive_os_win.c"
#undef RegGetValueW

static int attempts;
static int fake_wave(const char *name) {
  assert(!was.thread && !was.stop && !was.ready);
  assert(!strcmp(name,"selected microphone"));
  ++attempts;
  return -1;
}

static int32_t test_send(void *session,const uint8_t *au,size_t n) {
  assert(n==15 && sd_first_slice(au,n)==10);
  return *(int32_t *)session;
}

static void test_delivery(int32_t result) {
  static const BYTE frame[]={0,0,1,103,11,0,0,1,104,22,0,0,1,101,33};
  mf.au=malloc(sizeof frame);
  assert(mf.au);
  memcpy(mf.au,frame,sizeof frame);
  mf.length=sizeof frame;
  request_idr=result==0;
  retry_hw=0;
  gpu_frame=TRUE;
  assert(sd_os_submit_h264(&result,NULL,0,test_send)==result);
  assert(!mf.au && gpu_frame && request_idr==(result!=0));
  assert(mf_reset==(result==-1) && (retry_hw!=0)==(result==-1));
  finish_frame();
  assert(!gpu_frame);
  close_hw_enc();
  retry_hw=0;
}

static int device_checks, device_releases;
static HRESULT STDMETHODCALLTYPE device_status(ID3D11Device *device) {
  assert(device == dx.device);
  return ++device_checks == 1 ? S_OK : DXGI_ERROR_DEVICE_REMOVED;
}
static ULONG STDMETHODCALLTYPE device_release(ID3D11Device *device) {
  assert(device == dx.device);
  ++device_releases;
  return 0;
}

static void test_parent_qcc(void) {
  const int32_t bounds[] = {0,0,800,600};
  HWND windows[2];
  capture_parent = 33;
  window_attribute = test_attribute;
  assert(parent_qcc_on_monitor(bounds));
  test_pid++;
  assert(!parent_qcc_on_monitor(bounds));
  assert(!collect_excluded_windows(bounds,windows,2));
  test_pid--;
  test_title = L"Comma";
  assert(!parent_qcc_on_monitor(bounds));
  assert(!collect_excluded_windows(bounds,windows,2));
  test_title = L"Quick Control Computer";
  test_visible = FALSE;
  assert(!parent_qcc_on_monitor(bounds));
  assert(!collect_excluded_windows(bounds,windows,2));
  test_visible = TRUE;
  test_iconic = TRUE;
  assert(!parent_qcc_on_monitor(bounds));
  assert(!collect_excluded_windows(bounds,windows,2));
  test_iconic = FALSE;
  test_cloak = 1;
  assert(!parent_qcc_on_monitor(bounds));
  assert(!collect_excluded_windows(bounds,windows,2));
  test_cloak = 0;
  assert(!parent_qcc_on_monitor((int32_t[]){-800,0,800,600}));

  const int32_t other[] = {-800,0,800,600};
  assert(!collect_excluded_windows(other,windows,2));
  with_overlay = TRUE;
  assert(collect_excluded_windows(bounds,windows,2)==2);
  assert((UINT_PTR)windows[0]==1 && (UINT_PTR)windows[1]==2);
  InterlockedExchangePointer(&overlay_hwnd,windows[1]);
  InterlockedExchange(&overlay_active,1);
  test_title = L"Comma";
  assert(collect_excluded_windows(bounds,windows,2)==1 && (UINT_PTR)windows[0]==2);
  test_visible = FALSE;
  assert(collect_excluded_windows(bounds,windows,2)==1 && (UINT_PTR)windows[0]==2);
  InterlockedExchange(&overlay_active,0);
  InterlockedExchangePointer(&overlay_hwnd,NULL);
  test_visible = TRUE;
  test_class = L"CommaSkydiveMagHost";
  assert(!collect_excluded_windows(bounds,windows,2));
  with_overlay = FALSE;
  test_title = L"Quick Control Computer";
  int count = collect_excluded_windows(bounds,windows,2);
  assert(count==1);
  ID3D11DeviceVtbl methods = {0};
  methods.GetDeviceRemovedReason = device_status;
  methods.Release = device_release;
  ID3D11Device device = {&methods};
  dx.device = &device;
  assert(!copy_dx(NULL,NULL,0,0,bounds,NULL,NULL,0,NULL,NULL,NULL,count));
  assert(device_checks == 1 && !device_releases && dx.device == &device);
  assert(!copy_dx(NULL,NULL,0,0,bounds,NULL,NULL,0,NULL,NULL,NULL,count));
  assert(device_checks == 2 && device_releases == 1 && !dx.device);
}

static int filter_calls;
static BOOL WINAPI test_filter(HWND window,DWORD mode,int count,HWND *list) {
  assert(window == mag.window && mode == MW_FILTERMODE_EXCLUDE && count > 0 && list[0]);
  return ++filter_calls != 2;
}

static BOOL WINAPI test_mag_uninit(void) {
  assert(mag.thread == GetCurrentThreadId());
  return TRUE;
}

static void test_mag(void) {
  BYTE pixels[24] = {0};
  MAGIMAGEHEADER s = {0};
  s.width=2; s.height=2; s.stride=12; s.cbSize=sizeof pixels;
  assert(!mag_valid_image(pixels,s));
  s.format.Data1=1;
  assert(!mag_valid_image(pixels,s));
  s.format=GUID_WICPixelFormat32bppRGBA;
  assert(mag_valid_image(pixels,s));
  s.format=GUID_WICPixelFormat32bppBGRA;
  assert(mag_valid_image(pixels,s));
  s.format=GUID_WICPixelFormat32bppBGR;
  assert(mag_valid_image(pixels,s) && !mag_valid_image(NULL,s));
  s.format=GUID_WICPixelFormat32bppPBGRA;
  assert(mag_valid_image(pixels,s));
  s.format=GUID_WICPixelFormat32bppPRGBA;
  assert(mag_valid_image(pixels,s));
  s.offset=0xdeadbeef;
  assert(mag_valid_image(pixels,s));
  s.width=0; assert(!mag_valid_image(pixels,s));
  s.width=4; assert(!mag_valid_image(pixels,s));
  s.width=2; s.height=0; assert(!mag_valid_image(pixels,s));
  s.height=2; s.stride=0; assert(!mag_valid_image(pixels,s));
  s.stride=9; assert(!mag_valid_image(pixels,s));
  s.stride=12; s.cbSize=sizeof pixels-1; assert(!mag_valid_image(pixels,s));
  HWND list[] = {(HWND)(UINT_PTR)1,(HWND)(UINT_PTR)2};
  mag.filter=test_filter;
  assert(!mag_filter(list,0) && filter_calls==0);
  assert(mag_filter(list,1) && mag_filter(list,1) && filter_calls==1);
  assert(!mag_filter(list,2) && mag.count==1);
  assert(mag_filter(list,2) && filter_calls==3);
  assert(mag_filter(list+1,1) && filter_calls==4);
  assert(mag_filter(list,1) && filter_calls==5);
  mag_retry = sd_mono_us()+5000000;
  assert(!copy_mag(NULL,0,0,NULL,list,1,NULL,NULL) && !mag.dll && mag_retry);
  mag.thread = GetCurrentThreadId();
  mag.window = list[0];
  mag.uninit = test_mag_uninit;
  close_mag();
  assert(!mag.thread && !mag.window && !mag.count && !mag_retry);
  sd_win_last_mag_error=0;
}

int main(void) {
  test_mag();
  test_parent_qcc();
  test_delivery(0);
  test_delivery(-3);
  test_delivery(-1);
  for (denied_key=0;denied_key<4;denied_key++) assert(sd_os_check_permissions()==3);
  assert(sd_os_check_permissions()==7);
  request_idr=0;
  mf.au=malloc(1);
  assert(mf.au);
  finish_frame();
  assert(request_idr && !mf.au);
  g_held_vks[0] = 'A';
  g_held_vk_count = 1;
  assert(sd_auto_shift(sd_scan_key(0x1ba),';',held_shift()));
  WORD mods[] = {VK_SHIFT,VK_LSHIFT,VK_RSHIFT,VK_CONTROL,VK_LCONTROL,VK_RCONTROL,
                 VK_MENU,VK_LMENU,VK_RMENU,VK_LWIN,VK_RWIN};
  for (size_t i=0; i<sizeof mods/sizeof *mods; ++i) {
    g_held_vks[1] = mods[i];
    g_held_vk_count = 2;
    assert(sd_auto_shift(sd_scan_key(0x1ba),';',held_shift()) == (i >= 3));
  }
  g_held_vk_count = 0;

  for (int release_all=0; release_all<=1; ++release_all) {
    recorded_count = 0;
    held_chars.keys['/'] = sd_scan_key(0x137);
    assert(!sd_os_key_event("/",1));
    assert(recorded_count == 2 && recorded[0].ki.wVk == VK_SHIFT && recorded[1].ki.wVk == '7');
    assert(auto_shift && held_shift());
    assert(!(release_all ? sd_os_release_all() : sd_os_key_event("/",0)));
    assert(!held_shift() && !auto_shift && recorded_count == 4);
    assert(recorded[2].ki.wVk == '7' && (recorded[2].ki.dwFlags & KEYEVENTF_KEYUP));
    assert(recorded[3].ki.wVk == VK_SHIFT && (recorded[3].ki.dwFlags & KEYEVENTF_KEYUP));
  }

  // The foreground thread has disappeared. Resolve '/' using the local layout.
  recorded_count = 0;
  reject_vk = '7';
  assert(sd_os_key_event("/",1) == -1);
  assert(recorded_count == 2 && recorded[0].ki.wVk == VK_SHIFT &&
         recorded[1].ki.wVk == VK_SHIFT && (recorded[1].ki.dwFlags & KEYEVENTF_KEYUP));
  assert(!held_shift() && !auto_shift);
  reject_vk = 0;
  recorded_count = 0;
  assert(!sd_os_key_event("/",1) && auto_shift);
  assert(!sd_os_key_event("shift",1) && !auto_shift);
  assert(!sd_os_key_event("/",0) && held_shift());
  assert(!sd_os_key_event("shift",0) && !held_shift());

  // Simulate an already-exited worker. Both the read and availability paths
  // must observe the same one-shot transition, even if WinMM also fails.
  was.thread = CreateEventW(NULL,TRUE,TRUE,NULL);
  was.stop = CreateEventW(NULL,TRUE,FALSE,NULL);
  assert(was.thread && was.stop);
  memcpy(was.name,"selected microphone",sizeof "selected microphone");
  assert(!recover_wasapi(fake_wave) && attempts == 0);
  InterlockedExchange(&was.failed,1);
  assert(recover_wasapi(fake_wave) == -1 && attempts == 1);
  assert(!recover_wasapi(fake_wave) && attempts == 1);
  return 0;
}
