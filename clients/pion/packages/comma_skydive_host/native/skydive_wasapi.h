#include <mmdeviceapi.h>
#include <audioclient.h>
// The Windows SDK declares these as external symbols in C. Keep local GUIDs
// so linking does not depend on the SDK version of uuid.lib.
static const CLSID sd_enumerator_class = {0xbcde0395,0xe52f,0x467c,{0x8e,0x3d,0xc4,0x57,0x92,0x91,0x69,0x2e}};
static const IID sd_enumerator = {0xa95664d2,0x9614,0x4f35,{0xa7,0x46,0xde,0x8d,0xb6,0x36,0x17,0xe6}};
static const IID sd_audio_client = {0x1cb9ad4c,0xdbfa,0x4c32,{0xb1,0x78,0xc2,0xf5,0x68,0xa7,0x03,0xb2}};
static const IID sd_capture_client = {0xc8adbd64,0xe71e,0x48a0,{0xa4,0xde,0x18,0x5c,0x39,0x5c,0xd3,0x17}};
#include <functiondiscoverykeys_devpkey.h>
// The COM callback runs on arbitrary threads. Only publish flags here.
// The pump owns registration, stream teardown and all capture retries.
static const IID sd_unknown = {0,0,0,{0xc0,0,0,0,0,0,0,0x46}};
static const IID sd_notification = {0x7991eec9,0x7e89,0x4d85,{0x83,0x90,0x6c,0x70,0x3c,0xec,0x60,0xc0}};
static volatile LONG route_flags, route_refs = 1;
static IMMDeviceEnumerator *route_devices;
static int route_com;
static ULONG STDMETHODCALLTYPE route_addref(IMMNotificationClient *self) {
  (void)self;
  return (ULONG)InterlockedIncrement(&route_refs);
}
static ULONG STDMETHODCALLTYPE route_release(IMMNotificationClient *self) {
  (void)self;
  return (ULONG)InterlockedDecrement(&route_refs);
}
static HRESULT STDMETHODCALLTYPE route_query(IMMNotificationClient *self, REFIID iid, void **out) {
  if (!out) return E_POINTER;
  *out = NULL;
  if (!IsEqualIID(iid,&sd_unknown) && !IsEqualIID(iid,&sd_notification)) return E_NOINTERFACE;
  *out = self;
  route_addref(self);
  return S_OK;
}
static HRESULT STDMETHODCALLTYPE route_state(IMMNotificationClient *self, LPCWSTR id, DWORD state) {
  (void)self; (void)id; (void)state;
  InterlockedOr(&route_flags, SD_ENDPOINT);
  return S_OK;
}
static HRESULT STDMETHODCALLTYPE route_endpoint(IMMNotificationClient *self, LPCWSTR id) {
  return route_state(self,id,0);
}
static HRESULT STDMETHODCALLTYPE route_default(IMMNotificationClient *self, EDataFlow flow, ERole role, LPCWSTR id) {
  (void)self; (void)id;
  if (role == eCommunications) {
    if (flow == eCapture) InterlockedOr(&route_flags, SD_CAPTURE);
    if (flow == eRender) InterlockedOr(&route_flags, SD_RENDER);
  }
  return S_OK;
}
static HRESULT STDMETHODCALLTYPE route_property(IMMNotificationClient *self, LPCWSTR id, const PROPERTYKEY key) {
  (void)self; (void)id; (void)key;
  return S_OK;
}
static IMMNotificationClientVtbl route_vtable = {
  route_query, route_addref, route_release, route_state, route_endpoint,
  route_endpoint, route_default, route_property
};
static IMMNotificationClient route_listener = { &route_vtable };
static void unwatch_routes(void) {
  if (route_devices) {
    IMMDeviceEnumerator_UnregisterEndpointNotificationCallback(route_devices,&route_listener);
    IMMDeviceEnumerator_Release(route_devices);
    route_devices = NULL;
  }
  if (route_com) CoUninitialize();
  route_com = 0;
  InterlockedExchange(&route_flags,0);
}
static void watch_routes(void) {
  static ULONGLONG retry;
  if (route_devices || GetTickCount64() < retry) return;
  retry = GetTickCount64() + 5000;
  HRESULT hr = CoInitializeEx(NULL,COINIT_MULTITHREADED);
  if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return;
  route_com = SUCCEEDED(hr);
  if (FAILED(CoCreateInstance(&sd_enumerator_class,NULL,CLSCTX_ALL,
          &sd_enumerator,(void **)&route_devices)) ||
      FAILED(IMMDeviceEnumerator_RegisterEndpointNotificationCallback(route_devices,&route_listener))) {
    unwatch_routes();
    return;
  }
  retry = 0;
}

// COM interfaces and endpoint property stores stay on the initializing thread.
static IMMDevice *input_device(const char *wanted, uint8_t *names, int cap, int *used) {
  IMMDeviceEnumerator *enumerator = NULL;
  IMMDeviceCollection *all = NULL;
  IMMDevice *selected = NULL;
  UINT count = 0;
  if (FAILED(CoCreateInstance(&sd_enumerator_class,NULL,CLSCTX_ALL,
       &sd_enumerator,(void **)&enumerator))) return NULL;
  if (!names && (!wanted || !*wanted)) {
    IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator,eCapture,eCommunications,&selected);
  } else if (SUCCEEDED(IMMDeviceEnumerator_EnumAudioEndpoints(enumerator,eCapture,DEVICE_STATE_ACTIVE,&all))) {
    IMMDeviceCollection_GetCount(all,&count);
    for (UINT i=0; i<count && !selected; i++) {
      IMMDevice *device = NULL;
      IPropertyStore *props = NULL;
      if (FAILED(IMMDeviceCollection_Item(all,i,&device))) continue;
      if (SUCCEEDED(IMMDevice_OpenPropertyStore(device,STGM_READ,&props))) {
        PROPVARIANT value = {0};
        if (SUCCEEDED(IPropertyStore_GetValue(props,&PKEY_Device_FriendlyName,&value)) && value.vt==VT_LPWSTR) {
          char name[1024];
          int n=WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,value.pwszVal,-1,name,sizeof name,NULL,NULL);
          if (n>1 && names && *used+n < cap) {
            if (*used) names[(*used)++]='\n';
            memcpy(names+*used,name,n-1);
            *used+=n-1;
          } else if (n>1 && !names && mic_name_matches(name,wanted)) selected=device;
        }
        PropVariantClear(&value);
        IPropertyStore_Release(props);
      }
      if (!selected) IMMDevice_Release(device);
    }
    IMMDeviceCollection_Release(all);
  }
  IMMDeviceEnumerator_Release(enumerator);
  return selected;
}

enum { WAS_CAP = 960 * 12 };
static struct {
  HANDLE thread, ready, stop;
  char name[1024]; // The Pion C string is only borrowed for the open call.
  volatile LONG failed;
  int started, head, count;
  int16_t pcm[WAS_CAP];
} was;
static SRWLOCK was_lock = SRWLOCK_INIT;
static DWORD WINAPI record_wasapi(void *arg) {
  HRESULT init = CoInitializeEx(NULL,COINIT_MULTITHREADED);
  IMMDevice *device = NULL;
  IAudioClient *client = NULL;
  IAudioCaptureClient *input = NULL;
  WAVEFORMATEX fmt = {WAVE_FORMAT_PCM,1,48000,96000,2,16,0};
  if (FAILED(init)) goto done;
  device = input_device(was.name,NULL,0,NULL);
  if (!device || FAILED(IMMDevice_Activate(device,&sd_audio_client,CLSCTX_ALL,NULL,(void **)&client))) goto done;
  if (FAILED(IAudioClient_Initialize(client,AUDCLNT_SHAREMODE_SHARED,
      AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
      1000000,0,&fmt,NULL)) ||
      FAILED(IAudioClient_GetService(client,&sd_capture_client,(void **)&input)) ||
      FAILED(IAudioClient_Start(client))) goto done;
  was.started = 1;
  SetEvent(was.ready);
  while (WaitForSingleObject(was.stop,5)==WAIT_TIMEOUT) {
    for (;;) {
      BYTE *bytes = NULL;
      UINT32 n = 0;
      DWORD flags = 0;
      HRESULT rc = IAudioCaptureClient_GetBuffer(input,&bytes,&n,&flags,NULL,NULL);
      if (FAILED(rc)) goto done;
      if (rc==AUDCLNT_S_BUFFER_EMPTY) break;
      AcquireSRWLockExclusive(&was_lock);
      for (UINT32 i=0; i<n; i++) {
        if (was.count==WAS_CAP) { was.head=(was.head+1)%WAS_CAP; --was.count; }
        was.pcm[(was.head+was.count++)%WAS_CAP] =
          (flags & AUDCLNT_BUFFERFLAGS_SILENT) ? 0 : ((int16_t *)bytes)[i];
      }
      ReleaseSRWLockExclusive(&was_lock);
      if (FAILED(IAudioCaptureClient_ReleaseBuffer(input,n))) goto done;
    }
  }
done:
  if (!was.started) SetEvent(was.ready);
  else if (WaitForSingleObject(was.stop,0) != WAIT_OBJECT_0)
    InterlockedExchange(&was.failed,1);
  if (was.started) IAudioClient_Stop(client);
  if (input) IAudioCaptureClient_Release(input);
  if (client) IAudioClient_Release(client);
  if (device) IMMDevice_Release(device);
  if (SUCCEEDED(init)) CoUninitialize();
  return 0;
}

static void stop_wasapi(void) {
  if (was.thread) {
    SetEvent(was.stop);
    WaitForSingleObject(was.thread,INFINITE);
    CloseHandle(was.thread);
  }
  if (was.ready) CloseHandle(was.ready);
  if (was.stop) CloseHandle(was.stop);
  memset(&was,0,sizeof was);
}

static int start_wasapi(const char *name) {
  if (name) {
    size_t length = strlen(name);
    if (length >= sizeof was.name) return 0;
    memcpy(was.name,name,length+1);
  }
  was.ready=CreateEventW(NULL,TRUE,FALSE,NULL);
  was.stop=CreateEventW(NULL,TRUE,FALSE,NULL);
  if (was.ready && was.stop) was.thread=CreateThread(NULL,0,record_wasapi,NULL,0,NULL);
  if (was.thread && WaitForSingleObject(was.ready,INFINITE)==WAIT_OBJECT_0 && was.started) return 1;
  stop_wasapi();
  return 0;
}

// Only the host pump closes the thread and switches backends. Do not silently
// switch a named input to an unrelated microphone when the device disappears.
static int capture_recovered;
static int recover_wasapi(int (*open_wave)(const char *)) {
  if (!was.thread || !InterlockedCompareExchange(&was.failed,0,0)) return 0;
  char name[sizeof was.name];
  memcpy(name,was.name,sizeof name);
  stop_wasapi();
  static ULONGLONG retry_after;
  ULONGLONG now = GetTickCount64();
  if (now >= retry_after) {
    retry_after = now + 2000;
    if (start_wasapi(name)) { capture_recovered = 1; return 0; }
  }
  int rc = open_wave(name);
  if (!rc) capture_recovered = 1;
  sd_os_diag_log(rc ? "wasapi_lost_wavein_failed" : "wasapi_lost_wavein_started");
  return rc;
}

// Pump-owned shared stream. The audio engine converts 48 kHz mono PCM to
// the endpoint mix format, including float stereo and other sample rates.
static const IID sd_render_client = {0xf294acfc,0x3146,0x4483,{0xa7,0xbf,0xad,0xdc,0xa7,0xc2,0x60,0xe2}};
static struct {
  IAudioClient *client;
  IAudioRenderClient *render;
  UINT32 capacity;
  int com, playing;
} output;

static int close_render(void) {
  int rc = 0;
  if (output.playing && FAILED(IAudioClient_Stop(output.client))) rc = -1;
  if (output.render) IAudioRenderClient_Release(output.render);
  if (output.client) IAudioClient_Release(output.client);
  if (output.com) CoUninitialize();
  memset(&output,0,sizeof output);
  return rc;
}

static int open_render(void) {
  IMMDeviceEnumerator *devices = NULL;
  IMMDevice *device = NULL;
  WAVEFORMATEX fmt = {WAVE_FORMAT_PCM,1,48000,96000,2,16,0};
  HRESULT hr = CoInitializeEx(NULL,COINIT_MULTITHREADED);
  if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return 0;
  output.com = SUCCEEDED(hr);
  // Allow 60 ms of speech plus a 120 ms earcon in the 200 ms buffer.
  int ok = SUCCEEDED(CoCreateInstance(&sd_enumerator_class,NULL,CLSCTX_ALL,
      &sd_enumerator,(void **)&devices)) &&
    SUCCEEDED(IMMDeviceEnumerator_GetDefaultAudioEndpoint(devices,eRender,eCommunications,&device)) &&
    SUCCEEDED(IMMDevice_Activate(device,&sd_audio_client,CLSCTX_ALL,NULL,(void **)&output.client)) &&
    SUCCEEDED(IAudioClient_Initialize(output.client,AUDCLNT_SHAREMODE_SHARED,
      AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
      2000000,0,&fmt,NULL)) &&
    SUCCEEDED(IAudioClient_GetBufferSize(output.client,&output.capacity)) &&
    SUCCEEDED(IAudioClient_GetService(output.client,&sd_render_client,(void **)&output.render));
  if (device) IMMDevice_Release(device);
  if (devices) IMMDeviceEnumerator_Release(devices);
  if (!ok) close_render();
  return ok;
}

static int write_render(const int16_t *pcm, UINT32 n, int cue) {
  UINT32 pending = 0;
  BYTE *dst = NULL;
  if (FAILED(IAudioClient_GetCurrentPadding(output.client,&pending))) goto failed;
  if (pending+n > output.capacity || (!cue && pending+n > 2880)) return -2;
  if (FAILED(IAudioRenderClient_GetBuffer(output.render,n,&dst))) goto failed;
  memcpy(dst,pcm,n*sizeof(*pcm));
  if (FAILED(IAudioRenderClient_ReleaseBuffer(output.render,n,0))) goto failed;
  if (!output.playing && FAILED(IAudioClient_Start(output.client))) goto failed;
  output.playing = 1;
  return (int)n;
failed:
  close_render();
  return -1;
}
