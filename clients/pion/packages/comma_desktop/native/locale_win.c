/* Windows native OS bridges (os.pion):
 * - Location consent status (CapabilityAccessManager ConsentStore registry) & coordinate read (COM ILocation)
 * - Calendar permission status (not gated by OS on Windows: returns 0 Unsupported) */
#include <windows.h>
#include <objbase.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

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

int comma_os_bonjour_start(const char *name, const char *regtype, int port, const char *lan_id, const char *airdrop) {
  (void)name;
  (void)regtype;
  (void)port;
  (void)lan_id;
  (void)airdrop;
  return 0;
}

int comma_os_bonjour_stop(void) { return 1; }

/* Dynamic ICU C API from Windows 10 1903+/11 system icu.dll (no extra link lib in pion.toml). */
typedef void *CommaUCalendar;
typedef int32_t (*CommaUcalGetCanonicalFn)(const wchar_t *id, int32_t len, wchar_t *result, int32_t cap, int8_t *is_system, int32_t *status);
typedef CommaUCalendar (*CommaUcalOpenFn)(const wchar_t *zone_id, int32_t len, const char *locale, int32_t type, int32_t *status);
typedef void (*CommaUcalSetMillisFn)(CommaUCalendar cal, double date_time, int32_t *status);
typedef int32_t (*CommaUcalGetFn)(const CommaUCalendar cal, int32_t field, int32_t *status);
typedef void (*CommaUcalCloseFn)(CommaUCalendar cal);

int comma_os_tz_offset_sec(const char *tz, int64_t instant_ms, int *out_sec) {
  if (!tz || !tz[0] || !out_sec) return 0;
  if (strcmp(tz, "UTC") == 0 || strcmp(tz, "Etc/UTC") == 0 || strcmp(tz, "Etc/GMT") == 0) {
    *out_sec = 0;
    return 1;
  }
  wchar_t tz_w[129];
  size_t len = 0;
  for (const unsigned char *p = (const unsigned char *)tz; *p; p++) {
    unsigned char c = *p;
    if (len >= 128) return 0;
    if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
          c == '_' || c == '+' || c == '-' || c == '.' || c == '/')) {
      return 0;
    }
    tz_w[len++] = (wchar_t)c;
  }
  tz_w[len] = L'\0';

  HMODULE icu = LoadLibraryW(L"icu.dll");
  if (!icu) return 0;
  CommaUcalGetCanonicalFn fn_canon = (CommaUcalGetCanonicalFn)GetProcAddress(icu, "ucal_getCanonicalTimeZoneID");
  CommaUcalOpenFn fn_open = (CommaUcalOpenFn)GetProcAddress(icu, "ucal_open");
  CommaUcalSetMillisFn fn_set = (CommaUcalSetMillisFn)GetProcAddress(icu, "ucal_setMillis");
  CommaUcalGetFn fn_get = (CommaUcalGetFn)GetProcAddress(icu, "ucal_get");
  CommaUcalCloseFn fn_close = (CommaUcalCloseFn)GetProcAddress(icu, "ucal_close");

  int ok = 0;
  if (fn_canon && fn_open && fn_set && fn_get && fn_close) {
    wchar_t canon[129];
    int8_t is_system = 0;
    int32_t status = 0;
    int32_t clen = fn_canon(tz_w, -1, canon, 128, &is_system, &status);
    if (status <= 0 && clen > 0 && clen < 129 && is_system != 0) {
      canon[clen] = L'\0';
      if (_wcsicmp(canon, L"Etc/Unknown") != 0) {
        status = 0;
        /* UCAL_GREGORIAN = 1 */
        CommaUCalendar cal = fn_open(tz_w, -1, "en_US", 1, &status);
        if (status <= 0 && cal) {
          fn_set(cal, (double)instant_ms, &status);
          if (status <= 0) {
            /* UCAL_ZONE_OFFSET = 15, UCAL_DST_OFFSET = 16 */
            int32_t zone_ms = fn_get(cal, 15, &status);
            int32_t dst_ms = fn_get(cal, 16, &status);
            if (status <= 0) {
              *out_sec = (int)((zone_ms + dst_ms) / 1000);
              ok = 1;
            }
          }
          fn_close(cal);
        }
      }
    }
  }
  FreeLibrary(icu);
  return ok;
}
