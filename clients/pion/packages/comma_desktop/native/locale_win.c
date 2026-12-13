/* Windows native OS bridges (os.pion):
 * - Preferred UI languages & locale (`GetUserPreferredUILanguages`, `GetUserDefaultLocaleName`)
 * - Location consent status (CapabilityAccessManager ConsentStore registry) & coordinate read (COM ILocation)
 * - Calendar permission status (not gated by OS on Windows: returns 0 Unsupported) */
#include <windows.h>
#include <objbase.h>
#include <stdlib.h>
#include <string.h>

static void comma_os_put(char *out, size_t cap, size_t *used, const wchar_t *w) {
  char buf[LOCALE_NAME_MAX_LENGTH * 4];
  int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, buf, (int)sizeof(buf), NULL, NULL);
  if (n <= 1) return;
  size_t bl = (size_t)(n - 1);
  if (*used + bl + 2 >= cap) return;
  if (*used > 0) out[(*used)++] = '\n';
  memcpy(out + *used, buf, bl);
  *used += bl;
  out[*used] = 0;
}

char *comma_os_languages(long long *len) {
  size_t cap = 1024, used = 0;
  char *out = (char *)malloc(cap);
  if (!out) {
    *len = -1;
    return NULL;
  }
  out[0] = 0;
  ULONG count = 0, size = 0;
  if (GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &count, NULL, &size) && size > 0) {
    wchar_t *names = (wchar_t *)malloc(size * sizeof(wchar_t));
    if (names && GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &count, names, &size)) {
      for (const wchar_t *p = names; *p; p += wcslen(p) + 1) comma_os_put(out, cap, &used, p);
    }
    free(names);
  }
  wchar_t loc[LOCALE_NAME_MAX_LENGTH];
  if (GetUserDefaultLocaleName(loc, LOCALE_NAME_MAX_LENGTH) > 0) comma_os_put(out, cap, &used, loc);
  *len = (long long)used;
  return out;
}

void comma_os_free(void *p) { free(p); }

typedef LONG (WINAPI *CommaBCryptGenRandomFn)(void *, PUCHAR, ULONG, ULONG);

int comma_os_random_bytes(unsigned char *buf, int len) {
  if (!buf || len <= 0) return 0;
  HMODULE mod = LoadLibraryA("bcrypt.dll");
  if (!mod) return 0;
  CommaBCryptGenRandomFn fn = (CommaBCryptGenRandomFn)GetProcAddress(mod, "BCryptGenRandom");
  int ok = 0;
  if (fn) {
    /* BCRYPT_USE_SYSTEM_PREFERRED_RNG = 0x00000002 */
    ok = (fn(NULL, buf, (ULONG)len, 2UL) == 0) ? 1 : 0;
  }
  FreeLibrary(mod);
  return ok;
}

static int comma_win_consent_read(HKEY root, const wchar_t *subkey) {
  HKEY hk = NULL;
  if (RegOpenKeyExW(root, subkey, 0, KEY_READ, &hk) != ERROR_SUCCESS) return 0;
  wchar_t val[32];
  DWORD cb = sizeof(val);
  DWORD type = 0;
  int res = 0;
  if (RegQueryValueExW(hk, L"Value", NULL, &type, (LPBYTE)val, &cb) == ERROR_SUCCESS && type == REG_SZ) {
    if (_wcsicmp(val, L"Allow") == 0) res = 4;
    else if (_wcsicmp(val, L"Deny") == 0) res = 2;
  }
  RegCloseKey(hk);
  return res;
}

int comma_os_location_status(void) {
  const wchar_t *k_user = L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\location";
  const wchar_t *k_nonpkg = L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\location\\NonPackaged";
  int machine = comma_win_consent_read(HKEY_LOCAL_MACHINE, k_user);
  int user = comma_win_consent_read(HKEY_CURRENT_USER, k_user);
  if (machine == 2 || user == 2) return 2;
  int desktop = comma_win_consent_read(HKEY_CURRENT_USER, k_nonpkg);
  if (desktop != 0) return desktop;
  return user == 4 || machine == 4 ? 4 : 1; /* Granted or NotDetermined */
}

int comma_os_location_request(void) {
  return comma_os_location_status() == 4 ? 1 : 0;
}

/* Minimal COM vtables for Windows Location API (locationapi.h) so we need no extra SDK headers. */
typedef struct CommaILatLongReportVtbl {
  HRESULT (STDMETHODCALLTYPE *QueryInterface)(void *This, REFIID riid, void **ppv);
  ULONG (STDMETHODCALLTYPE *AddRef)(void *This);
  ULONG (STDMETHODCALLTYPE *Release)(void *This);
  HRESULT (STDMETHODCALLTYPE *GetSensorID)(void *This, GUID *pSensorID);
  HRESULT (STDMETHODCALLTYPE *GetTimestamp)(void *This, SYSTEMTIME *pCreationTime);
  HRESULT (STDMETHODCALLTYPE *GetValue)(void *This, const void *pKey, void *pValue);
  HRESULT (STDMETHODCALLTYPE *GetLatitude)(void *This, DOUBLE *pLatitude);
  HRESULT (STDMETHODCALLTYPE *GetLongitude)(void *This, DOUBLE *pLongitude);
  HRESULT (STDMETHODCALLTYPE *GetErrorRadius)(void *This, DOUBLE *pErrorRadius);
} CommaILatLongReportVtbl;

typedef struct { CommaILatLongReportVtbl *lpVtbl; } CommaILatLongReport;

typedef struct CommaILocationVtbl {
  HRESULT (STDMETHODCALLTYPE *QueryInterface)(void *This, REFIID riid, void **ppv);
  ULONG (STDMETHODCALLTYPE *AddRef)(void *This);
  ULONG (STDMETHODCALLTYPE *Release)(void *This);
  HRESULT (STDMETHODCALLTYPE *RegisterForReport)(void *This, void *pEvents, REFIID reportType, DWORD dwRequestedReportInterval);
  HRESULT (STDMETHODCALLTYPE *UnregisterForReport)(void *This, REFIID reportType);
  HRESULT (STDMETHODCALLTYPE *GetReport)(void *This, REFIID reportType, void **ppLocationReport);
  HRESULT (STDMETHODCALLTYPE *GetReportStatus)(void *This, REFIID reportType, DWORD *pStatus);
  HRESULT (STDMETHODCALLTYPE *GetReportInterval)(void *This, REFIID reportType, DWORD *pMilliseconds);
  HRESULT (STDMETHODCALLTYPE *SetReportInterval)(void *This, REFIID reportType, DWORD millisecondsRequested);
  HRESULT (STDMETHODCALLTYPE *GetDesiredAccuracy)(void *This, REFIID reportType, DWORD *pDesiredAccuracy);
  HRESULT (STDMETHODCALLTYPE *SetDesiredAccuracy)(void *This, REFIID reportType, DWORD desiredAccuracy);
  HRESULT (STDMETHODCALLTYPE *RequestPermissions)(void *This, HWND hParent, IID pReportTypes[], ULONG count, BOOL fModal);
} CommaILocationVtbl;

typedef struct { CommaILocationVtbl *lpVtbl; } CommaILocation;

int comma_os_location_read(double *lat, double *lon, double *acc, long long *ts_ms, int timeout_ms, int prompt) {
  (void)timeout_ms;
  if (!lat || !lon || !acc || !ts_ms) return 0;
  int status = comma_os_location_status();
  if (status == 2) return -1;
  if (!prompt && status != 4) return 0;

  static const GUID clsid_loc = {0xE5B8E079, 0xEE6D, 0x4E33, {0xA4, 0x38, 0xC8, 0x7F, 0x2E, 0x95, 0x92, 0x54}};
  static const GUID iid_loc   = {0xAB2ECE69, 0x56D9, 0x4F28, {0xB5, 0x25, 0xDE, 0x1B, 0x0E, 0xE4, 0x42, 0x37}};
  static const GUID iid_ll    = {0x7FED806D, 0x0EF8, 0x4F07, {0x80, 0xAC, 0x36, 0xA0, 0xBE, 0xAE, 0x31, 0x34}};

  HRESULT hr_init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  int did_init = SUCCEEDED(hr_init);
  CommaILocation *loc = NULL;
  int result = 0;
  if (SUCCEEDED(CoCreateInstance(&clsid_loc, NULL, CLSCTX_INPROC_SERVER, &iid_loc, (void **)&loc)) && loc) {
    IID req_types[1] = { iid_ll };
    HRESULT permission = prompt ? loc->lpVtbl->RequestPermissions(loc, NULL, req_types, 1, FALSE) : S_OK;
    void *raw_rep = NULL;
    HRESULT hr = permission == E_ACCESSDENIED ? permission : loc->lpVtbl->GetReport(loc, &iid_ll, &raw_rep);
    if (hr == E_ACCESSDENIED) {
      result = -1;
    } else if (SUCCEEDED(hr) && raw_rep) {
      CommaILatLongReport *ll = NULL;
      CommaILatLongReport *base = (CommaILatLongReport *)raw_rep;
      if (SUCCEEDED(base->lpVtbl->QueryInterface(base, &iid_ll, (void **)&ll)) && ll) {
        double vlat = 0.0, vlon = 0.0, vacc = -1.0;
        if (SUCCEEDED(ll->lpVtbl->GetLatitude(ll, &vlat)) && SUCCEEDED(ll->lpVtbl->GetLongitude(ll, &vlon))) {
          ll->lpVtbl->GetErrorRadius(ll, &vacc);
          SYSTEMTIME st;
          FILETIME ft;
          long long sample_ms = 0;
          if (SUCCEEDED(ll->lpVtbl->GetTimestamp(ll, &st)) && SystemTimeToFileTime(&st, &ft)) {
            ULARGE_INTEGER uli;
            uli.LowPart = ft.dwLowDateTime;
            uli.HighPart = ft.dwHighDateTime;
            /* Windows FILETIME epoch (1601) -> Unix epoch (1970) in 100ns ticks: 116444736000000000ULL */
            if (uli.QuadPart >= 116444736000000000ULL) {
              sample_ms = (long long)((uli.QuadPart - 116444736000000000ULL) / 10000ULL);
            }
          }
          *lat = vlat;
          *lon = vlon;
          *acc = vacc;
          *ts_ms = sample_ms;
          result = 1;
        }
        ll->lpVtbl->Release(ll);
      }
      base->lpVtbl->Release(base);
    }
    loc->lpVtbl->Release(loc);
  }
  if (did_init) CoUninitialize();
  return result;
}

int comma_os_calendar_status(void) { return 0; }
int comma_os_calendar_request(void) { return 0; }
int comma_os_sleep_guard_status(void) { return 0; }
int comma_os_sleep_guard_register(void) { return 0; }
int comma_os_sleep_guard_open_login_items(void) { return 0; }
int comma_os_sleep_guard_set(int disable) { return disable ? 0 : 1; }
int comma_os_notch_send_bridge(const char *prog, const char *json_line) {
  (void)prog;
  (void)json_line;
  return 0;
}
int comma_os_notch_stop(void) { return 1; }

/* No dual-stack listener here: the caller listens on IPv4 (Windows has no local network receiver). */
int comma_os_listen_any(int *port_out) {
  (void)port_out;
  return -1;
}
