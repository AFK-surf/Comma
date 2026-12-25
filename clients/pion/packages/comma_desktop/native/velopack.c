/* Velopack's C library (velopack_libc 1.2.0, include/Velopack.h), loaded at run time on Windows: an inheriting build
 * updates through the Velopack install it lives in (src/velopack.pion). The library is taken from the program's own
 * folder only, and its own dependencies from that folder and System32; a program without it has no updater, and says
 * so, rather than failing to start. Elsewhere nothing is loaded. */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define COMMA_VELO_ENTRIES 14

static const char *const comma_velo_names[COMMA_VELO_ENTRIES] = {
    "vpkc_new_source_custom_callback",
    "vpkc_source_report_progress",
    "vpkc_free_source",
    "vpkc_new_update_manager_with_source",
    "vpkc_get_current_version",
    "vpkc_get_app_id",
    "vpkc_update_pending_restart",
    "vpkc_check_for_updates",
    "vpkc_download_updates",
    "vpkc_wait_exit_then_apply_updates",
    "vpkc_free_update_manager",
    "vpkc_free_update_info",
    "vpkc_free_asset",
    "vpkc_get_last_error",
};

static void *comma_velo_fns[COMMA_VELO_ENTRIES];
static int32_t comma_velo_state; /* 0 not tried, 1 loaded with every entry point, -1 not loadable */

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <stdlib.h>
#include <string.h>
#include <windows.h>
#include <tlhelp32.h>

static wchar_t *comma_velo_wide(const char *s) {
  int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
  if (!w) return NULL;
  if (MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n) <= 0) {
    free(w);
    return NULL;
  }
  return w;
}

/* Load the library at `dll_path` (absolute, UTF-8) once and bind every entry point the updater calls: 1 when all are
 * there, 0 when the file is missing, is not a library, or lacks one (nothing is called then). */
int32_t comma_velo_load(const char *dll_path) {
  if (comma_velo_state != 0) return comma_velo_state > 0 ? 1 : 0;
  comma_velo_state = -1;
  if (!dll_path || !*dll_path) return 0;
  wchar_t *w = comma_velo_wide(dll_path);
  if (!w) return 0;
  HMODULE m = LoadLibraryExW(w, NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
  free(w);
  if (!m) return 0;
  for (int i = 0; i < COMMA_VELO_ENTRIES; i++) {
    FARPROC f = GetProcAddress(m, comma_velo_names[i]);
    if (!f) {
      FreeLibrary(m);
      for (int j = 0; j < COMMA_VELO_ENTRIES; j++) comma_velo_fns[j] = NULL;
      return 0;
    }
    comma_velo_fns[i] = (void *)f;
  }
  comma_velo_state = 1;
  return 1;
}

/* ---- Velopack 1.2.0's C ABI (include/Velopack.h), the parts called here */
typedef struct comma_vpkc_asset_t {
  char *PackageId;
  char *Version;
  char *Type;
  char *FileName;
  char *SHA1;
  char *SHA256;
  uint64_t Size;
  char *NotesMarkdown;
  char *NotesHtml;
} comma_vpkc_asset_t;
typedef struct comma_vpkc_update_options_t {
  bool AllowVersionDowngrade;
  char *ExplicitChannel;
  int32_t MaximumDeltasBeforeFallback;
} comma_vpkc_update_options_t;
typedef char *(*comma_vpkc_feed_cb)(void *, const char *);
typedef void (*comma_vpkc_free_feed_cb)(void *, char *);
typedef bool (*comma_vpkc_download_cb)(void *, const comma_vpkc_asset_t *, const char *, size_t);
typedef void *(*fn_new_source_custom)(comma_vpkc_feed_cb, comma_vpkc_free_feed_cb, comma_vpkc_download_cb, void *);
typedef void (*fn_free_source)(void *);
typedef bool (*fn_new_manager_with_source)(void *, comma_vpkc_update_options_t *, void *, void **);
typedef int8_t (*fn_check)(void *, void **);
typedef bool (*fn_download)(void *, void *, void *, void *);
typedef bool (*fn_apply)(void *, comma_vpkc_asset_t *, bool, bool, char **, size_t);
typedef void (*fn_free_manager)(void *);
typedef void (*fn_free_info)(void *);
typedef size_t (*fn_last_error)(char *, size_t);

/* What the custom source hands the SDK: the feed the app read and checked (one asset), and the package the app
 * downloaded and checked, moved into the SDK's `.partial` path when it asks for it. */
static char *comma_velo_feed_text;
static wchar_t *comma_velo_staged;

static char *comma_velo_feed(void *u, const char *name) {
  (void)u;
  (void)name;
  if (!comma_velo_feed_text) return NULL;
  size_t n = strlen(comma_velo_feed_text);
  char *c = (char *)malloc(n + 1);
  if (c) memcpy(c, comma_velo_feed_text, n + 1);
  return c;
}

static void comma_velo_free_feed(void *u, char *p) {
  (void)u;
  free(p);
}

static bool comma_velo_fetch(void *u, const comma_vpkc_asset_t *a, const char *local, size_t progress_id) {
  (void)u;
  (void)a;
  (void)progress_id;
  if (!comma_velo_staged || !local) return false;
  wchar_t *dst = comma_velo_wide(local);
  if (!dst) return false;
  BOOL ok = MoveFileExW(comma_velo_staged, dst, MOVEFILE_REPLACE_EXISTING | MOVEFILE_COPY_ALLOWED);
  free(dst);
  return ok ? true : false;
}

static char comma_velo_err[512];

static void comma_velo_take_error(void) {
  comma_velo_err[0] = 0;
  if (comma_velo_state > 0) ((fn_last_error)comma_velo_fns[13])(comma_velo_err, sizeof comma_velo_err);
}

/* The last error the library or this file said (UTF-8, "" none). */
const char *comma_velo_error(void) { return comma_velo_err; }
int32_t comma_velo_error_len(void) { return (int32_t)strlen(comma_velo_err); }

static void *comma_velo_manager(void **out_source) {
  comma_vpkc_update_options_t opts = {false, NULL, -1};
  void *src = ((fn_new_source_custom)comma_velo_fns[0])(comma_velo_feed, comma_velo_free_feed, comma_velo_fetch, NULL);
  if (!src) return NULL;
  void *m = NULL;
  if (!((fn_new_manager_with_source)comma_velo_fns[3])(src, &opts, NULL, &m) || !m) {
    ((fn_free_source)comma_velo_fns[2])(src);
    return NULL;
  }
  *out_source = src;
  return m;
}

static void comma_velo_done(void *m, void *src) {
  if (m) ((fn_free_manager)comma_velo_fns[10])(m);
  if (src) ((fn_free_source)comma_velo_fns[2])(src);
}

/* Have the SDK take the package the app downloaded and checked (`staged`, UTF-8 path) as the release `feed_json`
 * offers (one Full asset): it checks it, puts it under `packages\` (its lock held), puts its updater in the root and
 * removes older packages. 1 done, 0 not (comma_velo_error says why). */
int32_t comma_velo_take(const char *feed_json, const char *staged) {
  comma_velo_err[0] = 0;
  if (comma_velo_state <= 0) {
    strcpy(comma_velo_err, "the Velopack library is not loaded");
    return 0;
  }
  free(comma_velo_feed_text);
  free(comma_velo_staged);
  size_t n = strlen(feed_json);
  comma_velo_feed_text = (char *)malloc(n + 1);
  if (comma_velo_feed_text) memcpy(comma_velo_feed_text, feed_json, n + 1);
  comma_velo_staged = comma_velo_wide(staged);
  void *src = NULL;
  void *m = comma_velo_manager(&src);
  int32_t ok = 0;
  if (m) {
    void *info = NULL;
    int8_t c = ((fn_check)comma_velo_fns[7])(m, &info);
    if (c == 0 && info) {
      ok = ((fn_download)comma_velo_fns[8])(m, info, NULL, NULL) ? 1 : 0;
      ((fn_free_info)comma_velo_fns[11])(info);
    } else if (c != 0) {
      strcpy(comma_velo_err, c == -1 ? "the Velopack library could not read the release" : "the Velopack library found nothing newer");
    }
  }
  if (!ok && !comma_velo_err[0]) comma_velo_take_error();
  comma_velo_done(m, src);
  free(comma_velo_feed_text);
  comma_velo_feed_text = NULL;
  // nosem: c.lang.security.double-free -- comma_velo_wide gave this pointer a new allocation after the free above
  free(comma_velo_staged);
  comma_velo_staged = NULL;
  return ok;
}

/* Hand the package `file` under `packages\` (as the ledger says it: id, version, SHA-256, size) to Update.exe: it waits
 * for this process to end, puts it in place and starts the new program. 1 when Update.exe was started. */
int32_t comma_velo_apply(const char *id, const char *version, const char *file, const char *sha256, int64_t size) {
  comma_velo_err[0] = 0;
  if (comma_velo_state <= 0) {
    strcpy(comma_velo_err, "the Velopack library is not loaded");
    return 0;
  }
  void *src = NULL;
  void *m = comma_velo_manager(&src);
  if (!m) {
    comma_velo_take_error();
    return 0;
  }
  comma_vpkc_asset_t a;
  memset(&a, 0, sizeof a);
  a.PackageId = (char *)id;
  a.Version = (char *)version;
  a.Type = (char *)"Full";
  a.FileName = (char *)file;
  a.SHA1 = (char *)"";
  a.SHA256 = (char *)sha256;
  a.Size = (uint64_t)size;
  a.NotesMarkdown = (char *)"";
  a.NotesHtml = (char *)"";
  int32_t ok = ((fn_apply)comma_velo_fns[9])(m, &a, false, true, NULL, 0) ? 1 : 0;
  if (!ok) comma_velo_take_error();
  comma_velo_done(m, src);
  return ok;
}

/* Velopack's install lock (`packages\.velopack_lock`) taken as its lockfile.rs takes it on Windows (opened for no
 * sharing): a handle, or 0 when someone else holds it. */
int64_t comma_velo_lock(const char *packages_dir) {
  size_t n = strlen(packages_dir);
  char *p = (char *)malloc(n + 20);
  if (!p) return 0;
  memcpy(p, packages_dir, n);
  strcpy(p + n, "\\.velopack_lock");
  wchar_t *w = comma_velo_wide(p);
  free(p);
  if (!w) return 0;
  HANDLE h = CreateFileW(w, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
  free(w);
  if (h == INVALID_HANDLE_VALUE) return 0;
  return (int64_t)(intptr_t)h;
}

void comma_velo_unlock(int64_t h) {
  if (h) CloseHandle((HANDLE)(intptr_t)h);
}

/* How many Update.exe processes run from under `root` (UTF-8, no trailing backslash); -1 when that cannot be said. */
int32_t comma_velo_helpers(const char *root) {
  wchar_t *w = comma_velo_wide(root);
  if (!w) return -1;
  size_t rn = wcslen(w);
  int32_t n = 0;
  HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snap == INVALID_HANDLE_VALUE) {
    free(w);
    return -1;
  }
  {
    PROCESSENTRY32W pe;
    pe.dwSize = sizeof pe;
    BOOL more = Process32FirstW(snap, &pe);
    if (!more) n = -1;
    for (; more; more = Process32NextW(snap, &pe)) {
      if (_wcsicmp(pe.szExeFile, L"Update.exe") != 0) continue;
      HANDLE ph = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pe.th32ProcessID);
      /* (an Update.exe that cannot be opened, or whose path cannot be read: counted, so nothing is judged while it may
       * be ours) */
      if (!ph) {
        n++;
        continue;
      }
      wchar_t img[1024];
      DWORD len = 1024;
      if (!QueryFullProcessImageNameW(ph, 0, img, &len)) {
        n++;
      } else if (len > rn && _wcsnicmp(img, w, rn) == 0 && img[rn] == L'\\') {
        n++;
      }
      CloseHandle(ph);
    }
    /* (a list cut short by anything but its end cannot be read as "none") */
    if (n >= 0 && GetLastError() != ERROR_NO_MORE_FILES) n = -1;
    CloseHandle(snap);
  }
  free(w);
  return n;
}

/* The main instance: `Local\comma-main-<app id>` created and held until exit. 1 won, 0 another process holds it. */
int32_t comma_velo_main_instance(const char *app_id) {
  static HANDLE held;
  if (held) return 1;
  size_t n = strlen(app_id);
  char *p = (char *)malloc(n + 32);
  if (!p) return 0;
  strcpy(p, "Local\\comma-main-");
  strcat(p, app_id);
  wchar_t *w = comma_velo_wide(p);
  free(p);
  if (!w) return 0;
  HANDLE h = CreateMutexW(NULL, TRUE, w);
  DWORD e = GetLastError();
  free(w);
  if (!h) return 0;
  if (e == ERROR_ALREADY_EXISTS) {
    CloseHandle(h);
    return 0;
  }
  held = h;
  return 1;
}

/* Let the main instance go (before exiting into Update.exe, so a start after it can qualify). */
void comma_velo_main_release(void) {
  /* (closed with the process; nothing earlier) */
}

/* Whether the running app's window (Invar's single-instance class `mbui <app id>`) exists. */
int32_t comma_velo_window(const char *app_id) {
  size_t n = strlen(app_id);
  char *p = (char *)malloc(n + 8);
  if (!p) return 0;
  strcpy(p, "mbui ");
  strcat(p, app_id);
  wchar_t *w = comma_velo_wide(p);
  free(p);
  if (!w) return 0;
  HWND h = FindWindowW(w, NULL);
  free(w);
  return h ? 1 : 0;
}
/* The directory `path` (UTF-8) as the system resolves it (aliases, short names and links followed): a malloc'd wide
 * string, or NULL. */
static wchar_t *comma_velo_real_dir(const char *path) {
  wchar_t *w = comma_velo_wide(path);
  if (!w) return NULL;
  HANDLE h = CreateFileW(w, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                         FILE_FLAG_BACKUP_SEMANTICS, NULL);
  free(w);
  if (h == INVALID_HANDLE_VALUE) return NULL;
  DWORD n = GetFinalPathNameByHandleW(h, NULL, 0, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
  wchar_t *out = n ? (wchar_t *)malloc(((size_t)n + 1) * sizeof(wchar_t)) : NULL;
  if (out) {
    /* (the whole path or none: a result of 0, or one not shorter than the buffer (the path grew meanwhile, and the
     * call says the length it now needs), is "cannot tell") */
    DWORD got = GetFinalPathNameByHandleW(h, out, n + 1, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    if (got == 0 || got > n) {
      free(out);
      out = NULL;
    }
  }
  CloseHandle(h);
  return out;
}

/* The length of `p` up to and including its first `\comma-velopack-drill\` folder (ASCII, any case), 0 for none. */
static size_t comma_velo_drill_len(const wchar_t *p) {
  static const wchar_t seg[] = L"\\comma-velopack-drill\\";
  size_t sn = wcslen(seg), n = wcslen(p);
  for (size_t i = 0; i + sn <= n; i++) {
    if (_wcsnicmp(p + i, seg, sn) == 0) return i + sn;
  }
  return 0;
}

/* Whether the install root and the data folder (UTF-8) both lie in one and the same drill folder, as the system
 * resolves them (Unicode kept; compared without regard to case, as NTFS names are). 1 yes, 0 no or not resolvable. */
int32_t comma_velo_same_drill(const char *install_root, const char *data_dir) {
  wchar_t *a = comma_velo_real_dir(install_root);
  wchar_t *b = comma_velo_real_dir(data_dir);
  int32_t same = 0;
  if (a && b) {
    size_t la = comma_velo_drill_len(a), lb = comma_velo_drill_len(b);
    if (la > 0 && la == lb && CompareStringOrdinal(a, (int)la, b, (int)lb, TRUE) == CSTR_EQUAL) same = 1;
  }
  free(a);
  free(b);
  return same;
}
#else
/* No Velopack install outside Windows: nothing is loaded. */
int32_t comma_velo_load(const char *dll_path) {
  (void)dll_path;
  comma_velo_state = -1;
  return 0;
}

const char *comma_velo_error(void) { return "the Velopack library is only on Windows"; }
int32_t comma_velo_error_len(void) { return 39; }
int32_t comma_velo_take(const char *feed_json, const char *staged) {
  (void)feed_json;
  (void)staged;
  return 0;
}
int32_t comma_velo_apply(const char *id, const char *version, const char *file, const char *sha256, int64_t size) {
  (void)id;
  (void)version;
  (void)file;
  (void)sha256;
  (void)size;
  return 0;
}
int64_t comma_velo_lock(const char *packages_dir) {
  (void)packages_dir;
  return 0;
}
void comma_velo_unlock(int64_t h) { (void)h; }
int32_t comma_velo_helpers(const char *root) {
  (void)root;
  return 0;
}
int32_t comma_velo_main_instance(const char *app_id) {
  (void)app_id;
  return 1;
}
void comma_velo_main_release(void) {}
int32_t comma_velo_window(const char *app_id) {
  (void)app_id;
  return 0;
}
int32_t comma_velo_same_drill(const char *install_root, const char *data_dir) {
  (void)install_root;
  (void)data_dir;
  return 0;
}
#endif

/* How many entry points the updater binds (the library is usable only with all of them). */
int32_t comma_velo_entry_count(void) { return COMMA_VELO_ENTRIES; }

/* Whether entry point `i` was bound (tests and diagnostics). */
int32_t comma_velo_bound(int32_t i) {
  if (i < 0 || i >= COMMA_VELO_ENTRIES) return 0;
  return comma_velo_fns[i] != NULL ? 1 : 0;
}
