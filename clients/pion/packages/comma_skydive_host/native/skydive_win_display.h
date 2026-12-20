// HMONITOR identifies the output for this desktop session. Zero follows the foreground window.
static PVOID volatile selected_monitor, automatic_monitor;
typedef HRESULT (WINAPI *DpiFn)(HMONITOR,int,UINT *,UINT *);
static DpiFn get_dpi;
static BOOL CALLBACK load_dpi(PINIT_ONCE once, PVOID arg, PVOID *out) {
  HMODULE dll = LoadLibraryW(L"shcore.dll");
  FARPROC proc = dll ? GetProcAddress(dll, "GetDpiForMonitor") : NULL;
  memcpy(&get_dpi, &proc, sizeof get_dpi);
  return TRUE;
}

static UINT monitor_dpi(HMONITOR monitor) {
  static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
  InitOnceExecuteOnce(&once, load_dpi, NULL, NULL);
  UINT x, y;
  return get_dpi && SUCCEEDED(get_dpi(monitor, 0, &x, &y)) && x ? x : 96;
}

static HMONITOR active_monitor(RECT *r) {
  sd_ensure_dpi_aware();
  HMONITOR m = (HMONITOR)InterlockedCompareExchangePointer(&selected_monitor, NULL, NULL);
  MONITORINFO info = {sizeof info};
  if (!m || !GetMonitorInfoW(m, &info)) {
    POINT origin = {0,0};
    if (m) InterlockedCompareExchangePointer(&selected_monitor,NULL,m);
    m = (HMONITOR)InterlockedCompareExchangePointer(&automatic_monitor,NULL,NULL);
    if (!m || !GetMonitorInfoW(m,&info)) m = MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
    if (!GetMonitorInfoW(m,&info)) SetRect(&info.rcMonitor,0,0,1920,1080);
  }
  *r = info.rcMonitor;
  return m;
}

int32_t sd_os_screen_geometry_ex(int32_t *x,int32_t *y,int32_t *w,int32_t *h,int32_t *scale,int64_t *id) {
  // Publish the same monitor to capture and overlay until the next geometry check.
  sd_ensure_dpi_aware();
  HWND foreground = GetForegroundWindow();
  HMONITOR focus = foreground ? MonitorFromWindow(foreground,MONITOR_DEFAULTTOPRIMARY) : NULL;
  InterlockedExchangePointer(&automatic_monitor,focus);
  RECT r;
  HMONITOR m = active_monitor(&r);
  *x = r.left; *y = r.top; *w = r.right-r.left; *h = r.bottom-r.top;
  *scale = MulDiv(monitor_dpi(m),100,96);
  *id = (int64_t)(intptr_t)m;
  return 0;
}

int32_t sd_os_set_display(int64_t id) {
  sd_ensure_dpi_aware();
  HMONITOR m = (HMONITOR)(intptr_t)id;
  MONITORINFO info = {sizeof info};
  BOOL valid = !id || GetMonitorInfoW(m,&info);
  if (valid) InterlockedExchangePointer(&selected_monitor,m);
  return valid ? 0 : -1;
}

typedef struct { char *buf; int cap, used; } DisplayList;
static BOOL CALLBACK append_monitor(HMONITOR m, HDC dc, LPRECT rect, LPARAM data) {
  DisplayList *list = (DisplayList *)data;
  MONITORINFOEXW info = {sizeof info};
  if (!GetMonitorInfoW(m,(MONITORINFO *)&info)) return TRUE;
  char name[CCHDEVICENAME * 8 + 1], raw[CCHDEVICENAME * 4];
  if (!WideCharToMultiByte(CP_UTF8,0,info.szDevice,-1,raw,sizeof raw,NULL,NULL)) return TRUE;
  int j = 0;
  for (int i=0; raw[i]; ++i) {
    if (raw[i]=='\\' || raw[i]=='"') name[j++]='\\';
    name[j++]=raw[i];
  }
  name[j]=0;
  RECT r=info.rcMonitor;
  int scale=MulDiv(monitor_dpi(m),100,96);
  int n=snprintf(list->buf+list->used,list->cap-list->used,
    "%s{\"id\":%lld,\"name\":\"%s\",\"x\":%ld,\"y\":%ld,\"w\":%ld,\"h\":%ld,\"scale\":%d.%02d,\"primary\":%s}",
    list->used>1?",":"",(long long)(intptr_t)m,name,r.left,r.top,r.right-r.left,r.bottom-r.top,
    scale/100,scale%100,info.dwFlags & MONITORINFOF_PRIMARY?"true":"false");
  if (n<0 || n+2>list->cap-list->used) return FALSE;
  list->used+=n;
  return TRUE;
}

int32_t sd_os_list_displays(char *buf,int32_t cap) {
  if (!buf || cap<3) return -1;
  sd_ensure_dpi_aware();
  DisplayList list={buf,cap,1};
  buf[0]='[';
  if (!EnumDisplayMonitors(NULL,NULL,append_monitor,(LPARAM)&list)) return -1;
  buf[list.used++]=']';
  buf[list.used]=0;
  return list.used;
}

void sd_os_screen_bounds(int32_t *b) {
  RECT r;
  active_monitor(&r);
  b[0]=r.left; b[1]=r.top; b[2]=r.right-r.left; b[3]=r.bottom-r.top;
}
