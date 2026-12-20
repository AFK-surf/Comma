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
#define GetWindowThreadProcessId(window,pid) ((void)(window), (DWORD)7)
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

int main(void) {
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
