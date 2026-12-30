/* The system's applications that open a file, and a file handed to one of them (open_with.pion; the Electron client's
 * FileApplications addon, native/macos/FileApplications/src/file_applications.mm):
 * - macOS: Launch Services' handlers for the name's content type (`LSCopyAllRoleHandlersForContentType`, the default
 *   `LSCopyDefaultRoleHandlerForContentType`) or for a saved file (`LSCopyApplicationURLsForURL`), opened by
 *   NSWorkspace (native/darwin/open_with_open_mac.m).
 * - Linux: GIO's applications for the guessed content type (`g_app_info_get_all_for_type`, the default
 *   `g_app_info_get_default_for_type`: the desktop entries and mimeapps.list), opened with `g_app_info_launch_uris`;
 *   libgio is loaded at run time (dlopen), as GTK has it in the process already.
 * - Windows: the shell's recommended handlers for the extension (`SHAssocEnumHandlers`, the default by
 *   `AssocQueryStringW`), opened with `IAssocHandler::Invoke` on the file's data object.
 * Each lists at most COMMA_OPEN_WITH_MAX applications as lines `id\tname\tdefault(0|1)\n`; an application is chosen by
 * the id it was listed with (its bundle path, desktop entry id or executable) and opens a saved file only while the
 * system still lists it for that file: never another application in its place, never a path searched for or run.
 *
 * An open is started (`comma_open_with_start`) and answered later (`comma_open_with_answer`), as the addon's promise is:
 * the system answers once the application is up, or never. Each one is on its own: one that never answers holds up
 * neither the others nor the app's exit, which waits for none of them. */

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#ifndef COBJMACROS
#define COBJMACROS
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#elif !defined(COMMA_OPEN_WITH_WIN_TEST)
#include <pthread.h>
#endif

#define COMMA_OPEN_WITH_MAX 32
/* (opens under way at once that each have a thread, on Linux and Windows) */
#define COMMA_OPEN_WITH_THREADS 32

/* What the system made of an open: taken; refused, or its application listed for the file no more; no application listed
 * for it at all (the default asked for). open_with.pion `OpenAnswer`. */
enum { OW_TAKEN = 1, OW_REFUSED = 2, OW_NONE_LISTED = 3 };

typedef struct {
  char *buf;
  size_t len;
  size_t cap;
  int count;
} ow_out;

static int ow_put(ow_out *o, const char *s, size_t n) {
  if (o->len + n + 1 > o->cap) {
    size_t cap = o->cap ? o->cap * 2 : 1024;
    while (cap < o->len + n + 1) cap *= 2;
    char *b = (char *)realloc(o->buf, cap);
    if (!b) return 0;
    o->buf = b;
    o->cap = cap;
  }
  memcpy(o->buf + o->len, s, n);
  o->len += n;
  o->buf[o->len] = 0;
  return 1;
}

/* (one application's line, whole or not at all; tabs and line breaks in a name or id would cut it, so such an
 * application is left out) */
static void ow_app(ow_out *o, const char *id, const char *name, int is_default) {
  if (!id || !*id || !name || !*name || o->count >= COMMA_OPEN_WITH_MAX) return;
  if (strpbrk(id, "\t\r\n") || strpbrk(name, "\t\r\n")) return;
  size_t from = o->len;
  if (ow_put(o, id, strlen(id)) && ow_put(o, "\t", 1) && ow_put(o, name, strlen(name)) &&
      ow_put(o, is_default ? "\t1\n" : "\t0\n", 3)) {
    o->count++;
  } else {
    o->len = from;
    if (o->buf) o->buf[from] = 0;
  }
}

static const char *ow_extension(const char *name) {
  const char *dot = strrchr(name, '.');
  const char *slash = strrchr(name, '/');
  if (!dot || dot[1] == 0 || (slash && slash > dot)) return NULL;
  return dot + 1;
}

void comma_open_with_free(void *p) { free(p); }

#if defined(__APPLE__) && !defined(COMMA_OPEN_WITH_WIN_TEST)

#include <CoreFoundation/CoreFoundation.h>
#include <CoreServices/CoreServices.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static int ow_cf_utf8(CFStringRef s, char *buf, size_t cap) {
  return s && CFStringGetCString(s, buf, (CFIndex)cap, kCFStringEncodingUTF8);
}

/* (an application's bundle path and the name Finder shows it by, without `.app`) */
static void ow_app_url(ow_out *o, CFURLRef url, CFURLRef default_url) {
  char path[4096];
  char name[1024];
  if (!url || !CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path))) return;
  CFStringRef shown = NULL;
  if (!CFURLCopyResourcePropertyForKey(url, kCFURLLocalizedNameKey, &shown, NULL) || !shown) {
    shown = CFURLCopyLastPathComponent(url);
  }
  if (!shown) return;
  int ok = ow_cf_utf8(shown, name, sizeof(name));
  CFRelease(shown);
  if (!ok) return;
  size_t n = strlen(name);
  if (n > 4 && strcmp(name + n - 4, ".app") == 0) name[n - 4] = 0;
  int is_default = default_url && CFEqual(url, default_url);
  ow_app(o, path, name, is_default);
}

static CFURLRef ow_path_url(const char *path) {
  return CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
}

/* (the applications for a saved file: Launch Services' own list for it, the default first among them as it says) */
static void ow_list_file(ow_out *o, const char *path) {
  CFURLRef file = ow_path_url(path);
  if (!file) return;
  CFArrayRef urls = LSCopyApplicationURLsForURL(file, kLSRolesAll);
  CFURLRef def = LSCopyDefaultApplicationURLForURL(file, kLSRolesAll, NULL);
  if (urls) {
    for (CFIndex i = 0; i < CFArrayGetCount(urls); i++) {
      ow_app_url(o, (CFURLRef)CFArrayGetValueAtIndex(urls, i), def);
    }
    CFRelease(urls);
  }
  if (def) CFRelease(def);
  CFRelease(file);
}

/* (the applications for a name: its extension's content type, each handler's installation) */
static void ow_list_name(ow_out *o, const char *name) {
  const char *ext = ow_extension(name);
  if (!ext) return;
  CFStringRef tag = CFStringCreateWithCString(NULL, ext, kCFStringEncodingUTF8);
  if (!tag) return;
  CFStringRef uti = UTTypeCreatePreferredIdentifierForTag(kUTTagClassFilenameExtension, tag, NULL);
  CFRelease(tag);
  if (!uti) return;
  CFArrayRef ids = LSCopyAllRoleHandlersForContentType(uti, kLSRolesAll);
  CFStringRef def_id = LSCopyDefaultRoleHandlerForContentType(uti, kLSRolesAll);
  CFURLRef def_url = NULL;
  if (def_id) {
    CFArrayRef d = LSCopyApplicationURLsForBundleIdentifier(def_id, NULL);
    if (d && CFArrayGetCount(d) > 0) def_url = (CFURLRef)CFRetain(CFArrayGetValueAtIndex(d, 0));
    if (d) CFRelease(d);
    CFRelease(def_id);
  }
  if (ids) {
    for (CFIndex i = 0; i < CFArrayGetCount(ids); i++) {
      CFArrayRef apps = LSCopyApplicationURLsForBundleIdentifier((CFStringRef)CFArrayGetValueAtIndex(ids, i), NULL);
      if (apps && CFArrayGetCount(apps) > 0) ow_app_url(o, (CFURLRef)CFArrayGetValueAtIndex(apps, 0), def_url);
      if (apps) CFRelease(apps);
    }
    CFRelease(ids);
  }
  if (def_url) CFRelease(def_url);
  CFRelease(uti);
}

#pragma clang diagnostic pop

#elif defined(__linux__) && !defined(COMMA_OPEN_WITH_WIN_TEST)

#include <dlfcn.h>

typedef struct ow_glist {
  void *data;
  struct ow_glist *next;
  struct ow_glist *prev;
} ow_glist;

static struct {
  int ok;
  char *(*content_type_guess)(const char *, const unsigned char *, size_t, int *);
  ow_glist *(*all_for_type)(const char *);
  void *(*default_for_type)(const char *, int);
  const char *(*app_id)(void *);
  const char *(*display_name)(void *);
  void *(*desktop_new)(const char *);
  int (*launch_uris)(void *, ow_glist *, void *, void **);
  char *(*filename_to_uri)(const char *, const char *, void **);
  void (*object_unref)(void *);
  void (*list_free)(ow_glist *);
  void (*gfree)(void *);
  void (*error_free)(void *);
} gio;

static void ow_gio_load(void) {
  void *h = dlopen("libgio-2.0.so.0", RTLD_NOW | RTLD_GLOBAL);
  if (!h) return;
  gio.content_type_guess = dlsym(h, "g_content_type_guess");
  gio.all_for_type = dlsym(h, "g_app_info_get_all_for_type");
  gio.default_for_type = dlsym(h, "g_app_info_get_default_for_type");
  gio.app_id = dlsym(h, "g_app_info_get_id");
  gio.display_name = dlsym(h, "g_app_info_get_display_name");
  gio.desktop_new = dlsym(h, "g_desktop_app_info_new");
  gio.launch_uris = dlsym(h, "g_app_info_launch_uris");
  gio.filename_to_uri = dlsym(h, "g_filename_to_uri");
  gio.object_unref = dlsym(h, "g_object_unref");
  gio.list_free = dlsym(h, "g_list_free");
  gio.gfree = dlsym(h, "g_free");
  gio.error_free = dlsym(h, "g_error_free");
  gio.ok = gio.content_type_guess && gio.all_for_type && gio.default_for_type && gio.app_id && gio.display_name &&
           gio.desktop_new && gio.launch_uris && gio.filename_to_uri && gio.object_unref && gio.list_free &&
           gio.gfree && gio.error_free;
}

/* (the pages list on one thread while a file is opened on another) */
static int ow_gio(void) {
  static pthread_once_t once = PTHREAD_ONCE_INIT;
  pthread_once(&once, ow_gio_load);
  return gio.ok;
}

/* (a name's or a saved file's applications: GIO guesses the content type from the name, and from the file's own bytes
 * where it is one) */
static void ow_list(ow_out *o, const char *name_or_path) {
  if (!ow_gio()) return;
  int uncertain = 0;
  char *type = gio.content_type_guess(name_or_path, NULL, 0, &uncertain);
  if (!type) return;
  void *def = gio.default_for_type(type, 0);
  const char *def_id = def ? gio.app_id(def) : NULL;
  ow_glist *apps = gio.all_for_type(type);
  for (ow_glist *l = apps; l; l = l->next) {
    const char *id = gio.app_id(l->data);
    ow_app(o, id, gio.display_name(l->data), def_id && id && strcmp(def_id, id) == 0);
    gio.object_unref(l->data);
  }
  if (apps) gio.list_free(apps);
  if (def) gio.object_unref(def);
  gio.gfree(type);
}

static void ow_list_file(ow_out *o, const char *path) { ow_list(o, path); }
static void ow_list_name(ow_out *o, const char *name) {
  if (ow_extension(name)) ow_list(o, name);
}

static int ow_open(const char *path, const char *app) {
  if (!ow_gio()) return 0;
  void *info = gio.desktop_new(app);
  if (!info) return 0;
  void *err = NULL;
  char *uri = gio.filename_to_uri(path, NULL, &err);
  int opened = 0;
  if (uri) {
    ow_glist one = {uri, NULL, NULL};
    opened = gio.launch_uris(info, &one, NULL, &err) != 0;
    gio.gfree(uri);
  }
  if (err) gio.error_free(err);
  gio.object_unref(info);
  return opened;
}

#elif defined(_WIN32) || defined(COMMA_OPEN_WITH_WIN_TEST)

#ifdef COMMA_OPEN_WITH_WIN_TEST
#define COMMA_WIN_SHELL_IMAGE_TEST
#endif
#include "win_shell_image.h"

#ifndef COMMA_OPEN_WITH_WIN_TEST
#include <objbase.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <shobjidl.h>
#endif

#define OW_ICON_SIZE COMMA_WIN_ICON_DEFAULT_SIZE
#define OW_ICON_MAX_BYTES COMMA_WIN_ICON_MAX_BYTES
#define OW_ICON_KEY_MAX_LEN 4096U
#define OW_ICON_CACHE_CAP 192
#define OW_ICON_LOC_CAP 192
#define OW_ICON_QUEUE_CAP 64
#define OW_ICON_WORKERS_MAX 2
#ifndef OW_ICON_WORKER_IDLE_MS
#define OW_ICON_WORKER_IDLE_MS 5000U
#endif

static int ow_valid_utf8(const char *s) {
  if (!s || !*s) return 0;
  const unsigned char *p = (const unsigned char *)s;
  size_t len = 0;
  while (*p) {
    if (len >= OW_ICON_KEY_MAX_LEN) return 0;
    unsigned char c = *p++;
    len++;
    if (c < 0x80) continue;
    if (c >= 0xC2 && c <= 0xDF) {
      if ((p[0] & 0xC0) != 0x80) return 0;
      p++;
      len++;
    } else if (c == 0xE0) {
      if (p[0] < 0xA0 || p[0] > 0xBF || (p[1] & 0xC0) != 0x80) return 0;
      p += 2;
      len += 2;
    } else if ((c >= 0xE1 && c <= 0xEC) || (c >= 0xEE && c <= 0xEF)) {
      if ((p[0] & 0xC0) != 0x80 || (p[1] & 0xC0) != 0x80) return 0;
      p += 2;
      len += 2;
    } else if (c == 0xED) {
      if (p[0] < 0x80 || p[0] > 0x9F || (p[1] & 0xC0) != 0x80) return 0;
      p += 2;
      len += 2;
    } else if (c == 0xF0) {
      if (p[0] < 0x90 || p[0] > 0xBF || (p[1] & 0xC0) != 0x80 || (p[2] & 0xC0) != 0x80) return 0;
      p += 3;
      len += 3;
    } else if (c >= 0xF1 && c <= 0xF3) {
      if ((p[0] & 0xC0) != 0x80 || (p[1] & 0xC0) != 0x80 || (p[2] & 0xC0) != 0x80) return 0;
      p += 3;
      len += 3;
    } else if (c == 0xF4) {
      if (p[0] < 0x80 || p[0] > 0x8F || (p[1] & 0xC0) != 0x80 || (p[2] & 0xC0) != 0x80) return 0;
      p += 3;
      len += 3;
    } else {
      return 0;
    }
    if (len > OW_ICON_KEY_MAX_LEN) return 0;
  }
  return 1;
}

static int ow_is_win_fs_path_n(const char *s, size_t n) {
  if (!s || n < 3) return 0;
  if (((s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z')) &&
      s[1] == ':' && (s[2] == '\\' || s[2] == '/')) {
    return 1;
  }
  if (s[0] == '\\' && s[1] == '\\' && s[2] != '\0') {
    return 1;
  }
  return 0;
}

static int ow_is_win_fs_path_w(const wchar_t *s) {
  if (!s) return 0;
  if (((s[0] >= L'A' && s[0] <= L'Z') || (s[0] >= L'a' && s[0] <= L'z')) &&
      s[1] == L':' && (s[2] == L'\\' || s[2] == L'/')) {
    return 1;
  }
  if (s[0] == L'\\' && s[1] == L'\\' && s[2] != L'\0') {
    return 1;
  }
  return 0;
}

/* Normalize case & path separators ONLY for explicit Windows filesystem paths (drive-letter or
 * UNC). Non-path opaque IDs (e.g. bare AUMIDs) are compared verbatim. */
static int ow_key_eq_n(const char *a, size_t alen, const char *b, size_t blen) {
  if (!a || !b || alen != blen) return 0;
  if (ow_is_win_fs_path_n(a, alen) && ow_is_win_fs_path_n(b, blen)) {
    for (size_t i = 0; i < alen; i++) {
      unsigned char ca = (unsigned char)a[i];
      unsigned char cb = (unsigned char)b[i];
      if (ca == '/') ca = '\\';
      if (cb == '/') cb = '\\';
      if (ca >= 'A' && ca <= 'Z') ca = (unsigned char)(ca - 'A' + 'a');
      if (cb >= 'A' && cb <= 'Z') cb = (unsigned char)(cb - 'A' + 'a');
      if (ca != cb) return 0;
    }
    return 1;
  }
  return memcmp(a, b, alen) == 0;
}

static int ow_key_eq(const char *a, const char *b) {
  if (!a || !b) return 0;
  return ow_key_eq_n(a, strlen(a), b, strlen(b));
}

static int ow_wide_key_eq(const wchar_t *a, const wchar_t *b) {
  if (!a || !b) return 0;
  if (ow_is_win_fs_path_w(a) && ow_is_win_fs_path_w(b)) {
    while (*a && *b) {
      wchar_t ca = *a++;
      wchar_t cb = *b++;
      if (ca == L'/') ca = L'\\';
      if (cb == L'/') cb = L'\\';
      if (ca >= L'A' && ca <= L'Z') ca = (wchar_t)(ca - L'A' + L'a');
      if (cb >= L'A' && cb <= L'Z') cb = (wchar_t)(cb - L'A' + L'a');
      if (ca != cb) return 0;
    }
    return *a == 0 && *b == 0;
  }
  return wcscmp(a, b) == 0;
}

static char *ow_strdup_local(const char *s) {
  size_t n = strlen(s) + 1;
  char *copy = (char *)malloc(n);
  if (copy) memcpy(copy, s, n);
  return copy;
}

static wchar_t *ow_wcsdup_local(const wchar_t *w) {
  size_t n = wcslen(w) + 1;
  wchar_t *copy = (wchar_t *)malloc(n * sizeof(wchar_t));
  if (copy) memcpy(copy, w, n * sizeof(wchar_t));
  return copy;
}

static wchar_t *ow_wide(const char *s) {
  int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
  if (w && MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n) <= 0) {
    free(w);
    return NULL;
  }
  return w;
}

static wchar_t *ow_wide_strict(const char *s) {
  if (!ow_valid_utf8(s)) return NULL;
  int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
  if (w && MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) <= 0) {
    free(w);
    return NULL;
  }
  return w;
}

static char *ow_narrow(const wchar_t *w) {
  int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
  if (n <= 0) return NULL;
  char *s = (char *)malloc((size_t)n);
  if (s && WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL) <= 0) {
    free(s);
    return NULL;
  }
  return s;
}

/* Bounded, thread-safe Windows icon cache + location map + dedicated STA worker queue.
 * UI threads ONLY inspect memory under ow_icon_lock and enqueue non-blocking work; all Shell COM,
 * GDI, WIC, and disk IO run strictly on dedicated STA worker threads outside every lock. */
typedef struct {
  char *app_id;
  uint8_t *png; /* NULL => negative cache entry */
  size_t len;
  int loc_checked; /* 1 once negative result already had ext/GetIconLocation checked */
  uint64_t last_used;
} ow_icon_entry;

typedef struct {
  char *app_id;
  wchar_t *icon_path;
  int icon_idx;
  uint64_t gen;
  uint64_t last_used;
} ow_icon_loc;

typedef struct {
  char *app_id;
  char *ext;          /* optional file extension (no leading dot) for background GetIconLocation */
  wchar_t *icon_path; /* optional explicit location override */
  int icon_idx;
  uint64_t loc_gen;
} ow_icon_req;

static SRWLOCK ow_icon_lock = SRWLOCK_INIT;
static CONDITION_VARIABLE ow_icon_cv = CONDITION_VARIABLE_INIT;
static CONDITION_VARIABLE ow_icon_done_cv = CONDITION_VARIABLE_INIT;
static HANDLE ow_icon_wake_ev = NULL;

static ow_icon_entry ow_icon_cache[OW_ICON_CACHE_CAP];
static ow_icon_loc ow_icon_locs[OW_ICON_LOC_CAP];
static ow_icon_req ow_icon_queue[OW_ICON_QUEUE_CAP];
static int ow_icon_q_head = 0;
static int ow_icon_q_count = 0;
static char *ow_icon_active[OW_ICON_WORKERS_MAX];
static int ow_icon_workers = 0;
static int ow_icon_live_threads = 0;
static int ow_icon_inflight = 0;
static int ow_icon_stopping = 0;
static uint64_t ow_icon_clock = 0;
static int64_t ow_icon_rev = 0;

static HANDLE ow_icon_ensure_wake_event_locked(void) {
  if (!ow_icon_wake_ev) {
    /* Manual-reset event controlled under ow_icon_lock so N workers & shutdown never miss wakes. */
    ow_icon_wake_ev = CreateEventW(NULL, TRUE, FALSE, NULL);
  }
  return ow_icon_wake_ev;
}

static void ow_icon_signal_wake_locked(void) {
  HANDLE ev = ow_icon_ensure_wake_event_locked();
  if (ev) SetEvent(ev);
  WakeConditionVariable(&ow_icon_cv);
}

static ow_icon_entry *ow_icon_cache_find_locked(const char *app_id) {
  for (int i = 0; i < OW_ICON_CACHE_CAP; i++) {
    if (ow_icon_cache[i].app_id && ow_key_eq(ow_icon_cache[i].app_id, app_id)) {
      return &ow_icon_cache[i];
    }
  }
  return NULL;
}

static ow_icon_loc *ow_icon_loc_find_locked(const char *app_id) {
  for (int i = 0; i < OW_ICON_LOC_CAP; i++) {
    if (ow_icon_locs[i].app_id && ow_key_eq(ow_icon_locs[i].app_id, app_id)) {
      return &ow_icon_locs[i];
    }
  }
  return NULL;
}

/* Returns 1 when a positive PNG payload was newly stored or changed compared to any prior entry. */
static int ow_icon_cache_put_locked(char *app_id_owned, uint8_t *png_owned, size_t len,
                                    int loc_checked, char **out_free_id, uint8_t **out_free_png) {
  *out_free_id = NULL;
  *out_free_png = NULL;
  int positive_changed = 0;
  ow_icon_entry *slot = ow_icon_cache_find_locked(app_id_owned);
  if (slot) {
    if (png_owned && len > 0) {
      positive_changed = (!slot->png || slot->len != len || memcmp(slot->png, png_owned, len) != 0);
    }
    *out_free_id = app_id_owned;
    *out_free_png = slot->png;
    slot->png = png_owned;
    slot->len = png_owned ? len : 0;
    slot->loc_checked = png_owned ? 1 : loc_checked;
    slot->last_used = ++ow_icon_clock;
    return positive_changed;
  }

  int pick = -1;
  uint64_t oldest = UINT64_MAX;
  for (int i = 0; i < OW_ICON_CACHE_CAP; i++) {
    if (!ow_icon_cache[i].app_id) {
      pick = i;
      break;
    }
    if (ow_icon_cache[i].last_used < oldest) {
      oldest = ow_icon_cache[i].last_used;
      pick = i;
    }
  }
  slot = &ow_icon_cache[pick];
  *out_free_id = slot->app_id;
  *out_free_png = slot->png;
  slot->app_id = app_id_owned;
  slot->png = png_owned;
  slot->len = png_owned ? len : 0;
  slot->loc_checked = png_owned ? 1 : loc_checked;
  slot->last_used = ++ow_icon_clock;
  return (png_owned != NULL && len > 0) ? 1 : 0;
}

static int ow_icon_extract_win(IWICImagingFactory *factory, const char *app_id,
                               const wchar_t *icon_path, int icon_idx,
                               void **out_bytes, int64_t *out_len) {
  *out_bytes = NULL;
  *out_len = 0;
  if (!factory || !app_id || !*app_id) return 0;

  if (icon_path && *icon_path) {
    if (icon_idx == 0 && icon_path[0] != L'@' && !comma_win_shell_has_image_ext(icon_path)) {
      if (comma_win_shell_item_icon_png(factory, icon_path, OW_ICON_SIZE, OW_ICON_MAX_BYTES,
                                        out_bytes, out_len)) {
        return 1;
      }
    }
    if (comma_win_icon_location_png(factory, icon_path, icon_idx, OW_ICON_SIZE, OW_ICON_MAX_BYTES,
                                    out_bytes, out_len)) {
      return 1;
    }
    if (icon_idx != 0 && icon_path[0] != L'@') {
      if (comma_win_shell_item_icon_png(factory, icon_path, OW_ICON_SIZE, OW_ICON_MAX_BYTES,
                                        out_bytes, out_len)) {
        return 1;
      }
    }
  }

  wchar_t *wapp = ow_wide_strict(app_id);
  if (!wapp) return 0;
  int ok = comma_win_file_icon_png(factory, wapp, OW_ICON_SIZE, OW_ICON_MAX_BYTES, out_bytes, out_len);
  free(wapp);
  return ok;
}

static int ow_icon_enqueue_locked(char *id_owned, char *ext_owned, wchar_t *path_owned, int icon_idx,
                                  int *need_spawn, char **out_free_id, char **out_free_ext,
                                  wchar_t **out_free_path) {
  *need_spawn = 0;
  *out_free_id = NULL;
  *out_free_ext = NULL;
  *out_free_path = NULL;

  if (ow_icon_stopping) {
    *out_free_id = id_owned;
    *out_free_ext = ext_owned;
    *out_free_path = path_owned;
    return 0;
  }
  ow_icon_entry *existing = ow_icon_cache_find_locked(id_owned);
  if (existing) {
    /* Allow one background extension lookup if a prior direct miss never checked GetIconLocation. */
    int upgrade_neg = (!existing->png && !existing->loc_checked && ext_owned && *ext_owned);
    if (!upgrade_neg) {
      *out_free_id = id_owned;
      *out_free_ext = ext_owned;
      *out_free_path = path_owned;
      return 0;
    }
  }

  for (int i = 0; i < OW_ICON_WORKERS_MAX; i++) {
    if (ow_icon_active[i] && ow_key_eq(ow_icon_active[i], id_owned)) {
      *out_free_id = id_owned;
      *out_free_ext = ext_owned;
      *out_free_path = path_owned;
      return 0;
    }
  }

  for (int i = 0; i < ow_icon_q_count; i++) {
    int idx = (ow_icon_q_head + i) % OW_ICON_QUEUE_CAP;
    if (ow_icon_queue[idx].app_id && ow_key_eq(ow_icon_queue[idx].app_id, id_owned)) {
      if (!ow_icon_queue[idx].icon_path && path_owned) {
        ow_icon_queue[idx].icon_path = path_owned;
        ow_icon_queue[idx].icon_idx = icon_idx;
        path_owned = NULL;
      }
      if (!ow_icon_queue[idx].ext && ext_owned) {
        ow_icon_queue[idx].ext = ext_owned;
        ext_owned = NULL;
      }
      if (ow_icon_workers == 0 && !ow_icon_stopping) {
        ow_icon_workers++;
        ow_icon_live_threads++;
        *need_spawn = 1;
        ow_icon_signal_wake_locked();
      }
      *out_free_id = id_owned;
      *out_free_ext = ext_owned;
      *out_free_path = path_owned;
      return 0;
    }
  }

  if (ow_icon_q_count >= OW_ICON_QUEUE_CAP) {
    *out_free_id = id_owned;
    *out_free_ext = ext_owned;
    *out_free_path = path_owned;
    return 0;
  }

  uint64_t loc_gen = 0;
  ow_icon_loc *loc = ow_icon_loc_find_locked(id_owned);
  if (loc) {
    loc_gen = loc->gen;
    if (!path_owned && loc->icon_path) {
      path_owned = ow_wcsdup_local(loc->icon_path);
      icon_idx = loc->icon_idx;
    }
  }

  int tail = (ow_icon_q_head + ow_icon_q_count) % OW_ICON_QUEUE_CAP;
  ow_icon_queue[tail].app_id = id_owned;
  ow_icon_queue[tail].ext = ext_owned;
  ow_icon_queue[tail].icon_path = path_owned;
  ow_icon_queue[tail].icon_idx = icon_idx;
  ow_icon_queue[tail].loc_gen = loc_gen;
  ow_icon_q_count++;

  if (ow_icon_workers < OW_ICON_WORKERS_MAX && ow_icon_workers < (ow_icon_q_count + ow_icon_inflight)) {
    ow_icon_workers++;
    ow_icon_live_threads++;
    *need_spawn = 1;
  }
  ow_icon_signal_wake_locked();
  return 1;
}

static DWORD WINAPI ow_icon_worker_proc(LPVOID arg);

static void ow_icon_spawn_worker(void) {
  HANDLE t = CreateThread(NULL, 0, ow_icon_worker_proc, NULL, 0, NULL);
  if (t) {
    CloseHandle(t);
    return;
  }
  ow_icon_req drop[OW_ICON_QUEUE_CAP];
  int drop_n = 0;
  AcquireSRWLockExclusive(&ow_icon_lock);
  if (ow_icon_workers > 0) ow_icon_workers--;
  if (ow_icon_live_threads > 0) ow_icon_live_threads--;
  /* If no workers remain alive, drain stranded queue entries so future lookups for the same
   * app_id can immediately retry spawning a worker instead of deduplicating against a dead queue. */
  if (ow_icon_workers == 0) {
    while (ow_icon_q_count > 0 && drop_n < OW_ICON_QUEUE_CAP) {
      drop[drop_n++] = ow_icon_queue[ow_icon_q_head];
      memset(&ow_icon_queue[ow_icon_q_head], 0, sizeof(ow_icon_req));
      ow_icon_q_head = (ow_icon_q_head + 1) % OW_ICON_QUEUE_CAP;
      ow_icon_q_count--;
    }
    if (ow_icon_wake_ev && !ow_icon_stopping) ResetEvent(ow_icon_wake_ev);
  }
  WakeAllConditionVariable(&ow_icon_done_cv);
  ReleaseSRWLockExclusive(&ow_icon_lock);
  for (int i = 0; i < drop_n; i++) {
    free(drop[i].app_id);
    free(drop[i].ext);
    free(drop[i].icon_path);
  }
}

/* Records `(app_id -> icon_path, icon_idx)` in the bounded location map. When the location changes,
 * bumps its generation and evicts BOTH positive and negative cached entries for `app_id`.
 * When `enqueue_now` is non-zero, also submits a background extraction request. */
static void ow_icon_record_loc(const char *app_id, const wchar_t *icon_path, int icon_idx,
                               int enqueue_now) {
  if (!app_id || !*app_id || !ow_valid_utf8(app_id)) return;

  char *loc_id = NULL;
  wchar_t *loc_path = NULL;
  if (icon_path && *icon_path) {
    loc_id = ow_strdup_local(app_id);
    loc_path = ow_wcsdup_local(icon_path);
  }

  char *q_id = enqueue_now ? ow_strdup_local(app_id) : NULL;
  wchar_t *q_path = (enqueue_now && icon_path && *icon_path) ? ow_wcsdup_local(icon_path) : NULL;
  if (enqueue_now && !q_id) {
    free(loc_id);
    free(loc_path);
    free(q_path);
    return;
  }

  char *free_loc_id = NULL;
  wchar_t *free_loc_path = NULL;
  char *free_cache_id = NULL;
  uint8_t *free_cache_png = NULL;
  char *free_q_id = NULL;
  char *free_q_ext = NULL;
  wchar_t *free_q_path = NULL;
  int need_spawn = 0;

  AcquireSRWLockExclusive(&ow_icon_lock);
  if (loc_id && loc_path) {
    ow_icon_loc *slot = ow_icon_loc_find_locked(loc_id);
    int changed = 0;
    if (slot) {
      free_loc_id = loc_id;
      if (!slot->icon_path || wcscmp(slot->icon_path, loc_path) != 0 || slot->icon_idx != icon_idx) {
        free_loc_path = slot->icon_path;
        slot->icon_path = loc_path;
        slot->icon_idx = icon_idx;
        slot->gen = ++ow_icon_clock;
        changed = 1;
      } else {
        free_loc_path = loc_path;
      }
      slot->last_used = ++ow_icon_clock;
    } else {
      int pick = -1;
      uint64_t oldest = UINT64_MAX;
      for (int i = 0; i < OW_ICON_LOC_CAP; i++) {
        if (!ow_icon_locs[i].app_id) {
          pick = i;
          break;
        }
        if (ow_icon_locs[i].last_used < oldest) {
          oldest = ow_icon_locs[i].last_used;
          pick = i;
        }
      }
      slot = &ow_icon_locs[pick];
      free_loc_id = slot->app_id;
      free_loc_path = slot->icon_path;
      slot->app_id = loc_id;
      slot->icon_path = loc_path;
      slot->icon_idx = icon_idx;
      slot->gen = ++ow_icon_clock;
      slot->last_used = slot->gen;
      changed = 1;
    }
    loc_id = NULL;
    loc_path = NULL;

    /* Evict BOTH positive and negative cached icons whenever the icon location changes. */
    if (changed) {
      ow_icon_entry *cached = ow_icon_cache_find_locked(app_id);
      if (cached) {
        free_cache_id = cached->app_id;
        free_cache_png = cached->png;
        cached->app_id = NULL;
        cached->png = NULL;
        cached->len = 0;
        cached->last_used = 0;
      }
    }
  }

  if (enqueue_now && q_id) {
    (void)ow_icon_enqueue_locked(q_id, NULL, q_path, icon_idx, &need_spawn,
                                 &free_q_id, &free_q_ext, &free_q_path);
  }
  ReleaseSRWLockExclusive(&ow_icon_lock);

  if (need_spawn) ow_icon_spawn_worker();
  free(loc_id);
  free(loc_path);
  free(free_loc_id);
  free(free_loc_path);
  free(free_cache_id);
  free(free_cache_png);
  free(free_q_id);
  free(free_q_ext);
  free(free_q_path);
}

static void ow_icon_prewarm_ext(const char *app_id, const char *ext) {
  if (!app_id || !*app_id || !ow_valid_utf8(app_id)) return;
  char *q_id = ow_strdup_local(app_id);
  char *q_ext = (ext && *ext) ? ow_strdup_local(ext) : NULL;
  if (!q_id) {
    free(q_ext);
    return;
  }
  char *free_id = NULL;
  char *free_ext = NULL;
  wchar_t *free_path = NULL;
  int need_spawn = 0;
  AcquireSRWLockExclusive(&ow_icon_lock);
  (void)ow_icon_enqueue_locked(q_id, q_ext, NULL, 0, &need_spawn, &free_id, &free_ext, &free_path);
  ReleaseSRWLockExclusive(&ow_icon_lock);
  if (need_spawn) ow_icon_spawn_worker();
  free(free_id);
  free(free_ext);
  free(free_path);
}

/* STA worker idle wait using MsgWaitForMultipleObjects + off-lock PeekMessageW/DispatchMessageW so
 * Shell COM extensions relying on STA message dispatch never stall while the worker is idle. */
static int ow_icon_wait_for_work(void) {
  ULONGLONG deadline = GetTickCount64() + (ULONGLONG)OW_ICON_WORKER_IDLE_MS;
  for (;;) {
    MSG msg;
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }

    AcquireSRWLockExclusive(&ow_icon_lock);
    if (ow_icon_q_count > 0 || ow_icon_stopping) {
      int has_work = (ow_icon_q_count > 0 && !ow_icon_stopping);
      ReleaseSRWLockExclusive(&ow_icon_lock);
      return has_work;
    }
    HANDLE ev = ow_icon_ensure_wake_event_locked();
    if (ev) ResetEvent(ev);
    ReleaseSRWLockExclusive(&ow_icon_lock);

    ULONGLONG now = GetTickCount64();
    if (now >= deadline) return 0;
    DWORD rem = (DWORD)(deadline - now);
    if (ev) {
      DWORD r = MsgWaitForMultipleObjects(1, &ev, FALSE, rem, QS_ALLINPUT);
      if (r == WAIT_OBJECT_0 + 1) continue;
      if (r == WAIT_TIMEOUT || r == WAIT_FAILED) return 0;
    } else {
      AcquireSRWLockExclusive(&ow_icon_lock);
      while (ow_icon_q_count == 0 && !ow_icon_stopping) {
        BOOL woke = SleepConditionVariableSRW(&ow_icon_cv, &ow_icon_lock, rem, 0);
        if (!woke) break;
      }
      int has_work = (ow_icon_q_count > 0 && !ow_icon_stopping);
      ReleaseSRWLockExclusive(&ow_icon_lock);
      return has_work;
    }
  }
}

/* Batch-populates IAssocHandler::GetIconLocation entries for `ext` strictly on the STA worker
 * thread (outside ow_icon_lock) so UI threads never call GetIconLocation. */
static void ow_icon_resolve_ext_bg(const char *ext) {
  if (!ext || !*ext) return;
  size_t n = strlen(ext);
  char *dotted = (char *)malloc(n + 2);
  if (!dotted) return;
  dotted[0] = '.';
  memcpy(dotted + 1, ext, n + 1);
  wchar_t *wext = ow_wide(dotted);
  free(dotted);
  if (!wext) return;

  IEnumAssocHandlers *e = NULL;
  if (SUCCEEDED(SHAssocEnumHandlers(wext, ASSOC_FILTER_RECOMMENDED, &e)) && e) {
    IAssocHandler *h = NULL;
    ULONG got = 0;
    int seen = 0;
    while (seen < COMMA_OPEN_WITH_MAX && IEnumAssocHandlers_Next(e, 1, &h, &got) == S_OK && got == 1) {
      LPWSTR exe = NULL;
      LPWSTR icon_path = NULL;
      int icon_idx = 0;
      if (SUCCEEDED(IAssocHandler_GetName(h, &exe)) && exe) {
        char *id = ow_narrow(exe);
        if (id && *id) {
          seen++;
          if (SUCCEEDED(IAssocHandler_GetIconLocation(h, &icon_path, &icon_idx)) && icon_path && *icon_path) {
            ow_icon_record_loc(id, icon_path, icon_idx, 0);
          }
        }
        free(id);
      }
      if (icon_path) CoTaskMemFree(icon_path);
      if (exe) CoTaskMemFree(exe);
      IAssocHandler_Release(h);
      h = NULL;
    }
    IEnumAssocHandlers_Release(e);
  }
  free(wext);
}

static DWORD WINAPI ow_icon_worker_proc(LPVOID arg) {
  (void)arg;
  comma_win_sta_guard com;
  IWICImagingFactory *factory = NULL;
  int ready = comma_win_sta_enter(&com) &&
              SUCCEEDED(comma_win_wic_create_factory(&factory)) &&
              factory != NULL;

  if (!ready) {
    if (factory) IWICImagingFactory_Release(factory);
    comma_win_sta_leave(&com);
    ow_icon_req drop[OW_ICON_QUEUE_CAP];
    int drop_n = 0;
    AcquireSRWLockExclusive(&ow_icon_lock);
    if (ow_icon_workers > 0) ow_icon_workers--;
    if (ow_icon_workers == 0) {
      while (ow_icon_q_count > 0 && drop_n < OW_ICON_QUEUE_CAP) {
        drop[drop_n++] = ow_icon_queue[ow_icon_q_head];
        memset(&ow_icon_queue[ow_icon_q_head], 0, sizeof(ow_icon_req));
        ow_icon_q_head = (ow_icon_q_head + 1) % OW_ICON_QUEUE_CAP;
        ow_icon_q_count--;
      }
      if (ow_icon_wake_ev && !ow_icon_stopping) ResetEvent(ow_icon_wake_ev);
    }
    if (ow_icon_live_threads > 0) ow_icon_live_threads--;
    WakeAllConditionVariable(&ow_icon_done_cv);
    ReleaseSRWLockExclusive(&ow_icon_lock);
    for (int i = 0; i < drop_n; i++) {
      free(drop[i].app_id);
      free(drop[i].ext);
      free(drop[i].icon_path);
    }
    return 0;
  }

  for (;;) {
    ow_icon_req req;
    memset(&req, 0, sizeof(req));
    int active_slot = -1;

    AcquireSRWLockExclusive(&ow_icon_lock);
    if (ow_icon_q_count == 0 && !ow_icon_stopping) {
      ReleaseSRWLockExclusive(&ow_icon_lock);
      (void)ow_icon_wait_for_work();
      AcquireSRWLockExclusive(&ow_icon_lock);
    }
    if (ow_icon_stopping || ow_icon_q_count == 0) {
      if (ow_icon_workers > 0) ow_icon_workers--;
      WakeAllConditionVariable(&ow_icon_done_cv);
      ReleaseSRWLockExclusive(&ow_icon_lock);
      break;
    }

    req = ow_icon_queue[ow_icon_q_head];
    memset(&ow_icon_queue[ow_icon_q_head], 0, sizeof(ow_icon_req));
    ow_icon_q_head = (ow_icon_q_head + 1) % OW_ICON_QUEUE_CAP;
    ow_icon_q_count--;
    if (ow_icon_q_count == 0 && !ow_icon_stopping && ow_icon_wake_ev) {
      ResetEvent(ow_icon_wake_ev);
    }

    for (int i = 0; i < OW_ICON_WORKERS_MAX; i++) {
      if (!ow_icon_active[i]) {
        ow_icon_active[i] = req.app_id;
        active_slot = i;
        break;
      }
    }
    ow_icon_inflight++;

    ow_icon_loc *loc = ow_icon_loc_find_locked(req.app_id);
    if (loc && (!req.icon_path || loc->gen > req.loc_gen)) {
      wchar_t *fresh = loc->icon_path ? ow_wcsdup_local(loc->icon_path) : NULL;
      if (fresh) {
        free(req.icon_path);
        req.icon_path = fresh;
        req.icon_idx = loc->icon_idx;
        req.loc_gen = loc->gen;
      }
    }
    ReleaseSRWLockExclusive(&ow_icon_lock);

    /* If we have a file extension from ow_list_any and no cached icon location yet, batch-resolve
     * IAssocHandler::GetIconLocation for the extension strictly on this STA worker thread. */
    int loc_checked = (req.icon_path != NULL);
    if (!req.icon_path && req.ext && *req.ext) {
      loc_checked = 1;
      ow_icon_resolve_ext_bg(req.ext);
      AcquireSRWLockExclusive(&ow_icon_lock);
      ow_icon_loc *resolved = ow_icon_loc_find_locked(req.app_id);
      if (resolved && resolved->icon_path) {
        wchar_t *fresh = ow_wcsdup_local(resolved->icon_path);
        if (fresh) {
          req.icon_path = fresh;
          req.icon_idx = resolved->icon_idx;
          req.loc_gen = resolved->gen;
        }
      }
      ReleaseSRWLockExclusive(&ow_icon_lock);
    }

    void *png = NULL;
    int64_t png_len = 0;
    int ok = ow_icon_extract_win(factory, req.app_id, req.icon_path, req.icon_idx, &png, &png_len);
    if (!ok || !png || png_len <= 0 || (uint64_t)png_len > (uint64_t)OW_ICON_MAX_BYTES) {
      free(png);
      png = NULL;
      png_len = 0;
    }

    char *free_id = NULL;
    uint8_t *free_png = NULL;
    char *free_ext = req.ext;
    wchar_t *free_path = req.icon_path;
    char *free_retry_ext = NULL;
    wchar_t *free_retry_path = NULL;
    int need_spawn = 0;
    AcquireSRWLockExclusive(&ow_icon_lock);
    if (active_slot >= 0) ow_icon_active[active_slot] = NULL;
    if (ow_icon_inflight > 0) ow_icon_inflight--;

    /* Unconditionally reject stale results (positive OR negative) if a newer icon location arrived
     * while extraction was in flight, and re-enqueue once with the latest location. */
    ow_icon_loc *cur_loc = ow_icon_loc_find_locked(req.app_id);
    if (cur_loc && cur_loc->gen > req.loc_gen && !ow_icon_stopping) {
      free_png = (uint8_t *)png;
      png = NULL;
      wchar_t *retry_path = cur_loc->icon_path ? ow_wcsdup_local(cur_loc->icon_path) : NULL;
      (void)ow_icon_enqueue_locked(req.app_id, NULL, retry_path, cur_loc->icon_idx,
                                   &need_spawn, &free_id, &free_retry_ext, &free_retry_path);
    } else {
      if (ow_icon_cache_put_locked(req.app_id, (uint8_t *)png, (size_t)png_len, loc_checked,
                                   &free_id, &free_png)) {
        ow_icon_rev++;
      }
    }
    WakeAllConditionVariable(&ow_icon_done_cv);
    ReleaseSRWLockExclusive(&ow_icon_lock);

    if (need_spawn) ow_icon_spawn_worker();
    free(free_id);
    free(free_png);
    free(free_ext);
    free(free_path);
    free(free_retry_ext);
    free(free_retry_path);
  }

  /* Release all COM interfaces strictly before leaving STA apartment. */
  IWICImagingFactory_Release(factory);
  comma_win_sta_leave(&com);

  AcquireSRWLockExclusive(&ow_icon_lock);
  if (ow_icon_live_threads > 0) ow_icon_live_threads--;
  WakeAllConditionVariable(&ow_icon_done_cv);
  ReleaseSRWLockExclusive(&ow_icon_lock);
  return 0;
}

#ifdef COMMA_OPEN_WITH_WIN_TEST
static void ow_icon_prewarm(const char *app_id, const wchar_t *icon_path, int icon_idx) {
  ow_icon_record_loc(app_id, icon_path, icon_idx, 1);
}
#endif

/* UI-safe Windows icon lookup: reads only the bounded in-memory cache (never touches disk, Shell
 * COM, or WIC on the caller thread). On cache miss, submits a deduplicated non-blocking prewarm
 * request to the dedicated STA worker and immediately returns NULL so the UI falls back cleanly. */
void *comma_open_with_icon(const char *app, int64_t *out_len) {
  if (!out_len) return NULL;
  *out_len = 0;
  if (!app || !*app || !ow_valid_utf8(app)) return NULL;

  void *copy = NULL;
  size_t copy_len = 0;
  int found = 0;
  int need_spawn = 0;
  char *free_id = NULL;
  char *free_ext = NULL;
  wchar_t *free_path = NULL;
  char *q_id = NULL;

  AcquireSRWLockExclusive(&ow_icon_lock);
  ow_icon_entry *e = ow_icon_cache_find_locked(app);
  if (e) {
    found = 1;
    e->last_used = ++ow_icon_clock;
    if (e->png && e->len > 0 && e->len <= OW_ICON_MAX_BYTES) {
      copy = malloc(e->len);
      if (copy) {
        memcpy(copy, e->png, e->len);
        copy_len = e->len;
      }
    }
  } else if (!ow_icon_stopping) {
    q_id = ow_strdup_local(app);
    if (q_id) {
      (void)ow_icon_enqueue_locked(q_id, NULL, NULL, 0, &need_spawn, &free_id, &free_ext, &free_path);
    }
  }
  ReleaseSRWLockExclusive(&ow_icon_lock);

  if (need_spawn) ow_icon_spawn_worker();
  free(free_id);
  free(free_ext);
  free(free_path);

  if (found && copy && copy_len > 0) {
    *out_len = (int64_t)copy_len;
    return copy;
  }
  free(copy);
  return NULL;
}

/* Atomic single-lock snapshot: bit 0 = pending (ow_icon_q_count > 0 || ow_icon_inflight > 0),
 * upper 63 bits = monotonic ow_icon_rev. Avoids dual-lock races where the last worker finishes
 * between separate rev() and pending() reads. */
int64_t comma_open_with_icon_state(void) {
  AcquireSRWLockExclusive(&ow_icon_lock);
  uint64_t rev = (uint64_t)ow_icon_rev;
  uint64_t pending = (ow_icon_q_count > 0 || ow_icon_inflight > 0) ? 1ULL : 0ULL;
  ReleaseSRWLockExclusive(&ow_icon_lock);
  return (int64_t)((rev << 1) | pending);
}

int64_t comma_open_with_icon_rev(void) {
  return (int64_t)((uint64_t)comma_open_with_icon_state() >> 1);
}

int comma_open_with_icon_pending(void) {
  return (int)(comma_open_with_icon_state() & 1LL);
}

/* (COM on this thread for the call: 1 to be let go of after it, 0 where the thread has it already in its own way, -1
 * where there is none) */
static int ow_com_begin(void) {
  HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
  if (SUCCEEDED(hr)) return 1;
  return hr == RPC_E_CHANGED_MODE ? 0 : -1;
}

static const char *ow_ext_of(const char *name_or_path) {
  const char *ext = ow_extension(name_or_path);
  const char *bs = strrchr(name_or_path, '\\');
  if (ext && bs && bs > ext) return NULL;
  return ext;
}

/* (the shell's recommended handlers for the extension: each by its executable, the one `open` runs the default) */
static IEnumAssocHandlers *ow_handlers(const char *name_or_path, wchar_t *def, DWORD def_cap) {
  const char *ext = ow_ext_of(name_or_path);
  if (!ext) return NULL;
  size_t n = strlen(ext);
  char *dotted = (char *)malloc(n + 2);
  if (!dotted) return NULL;
  dotted[0] = '.';
  memcpy(dotted + 1, ext, n + 1);
  wchar_t *wext = ow_wide(dotted);
  free(dotted);
  if (!wext) return NULL;
  def[0] = 0;
  if (AssocQueryStringW(ASSOCF_NONE, ASSOCSTR_EXECUTABLE, wext, L"open", def, &def_cap) != S_OK) def[0] = 0;
  IEnumAssocHandlers *e = NULL;
  if (FAILED(SHAssocEnumHandlers(wext, ASSOC_FILTER_RECOMMENDED, &e))) e = NULL;
  free(wext);
  return e;
}

static void ow_list_any(ow_out *o, const char *name_or_path, int prewarm) {
  int com = ow_com_begin();
  if (com < 0) return;
  const char *ext = ow_ext_of(name_or_path);
  wchar_t def[MAX_PATH * 2];
  IEnumAssocHandlers *e = ow_handlers(name_or_path, def, MAX_PATH * 2);
  if (e) {
    IAssocHandler *h = NULL;
    ULONG got = 0;
    while (o->count < COMMA_OPEN_WITH_MAX && IEnumAssocHandlers_Next(e, 1, &h, &got) == S_OK && got == 1) {
      LPWSTR exe = NULL, ui = NULL;
      if (SUCCEEDED(IAssocHandler_GetName(h, &exe)) && SUCCEEDED(IAssocHandler_GetUIName(h, &ui)) && exe && ui) {
        char *id = ow_narrow(exe);
        char *name = ow_narrow(ui);
        int prev_count = o->count;
        ow_app(o, id, name, def[0] && ow_wide_key_eq(def, exe));
        /* Never invoke IAssocHandler::GetIconLocation on the caller/UI thread; enqueue (app_id, ext)
         * for background STA worker resolution only when prewarm is requested (not for ow_open validation). */
        if (prewarm && o->count > prev_count && id) {
          ow_icon_prewarm_ext(id, ext);
        }
        free(id);
        free(name);
      }
      if (exe) CoTaskMemFree(exe);
      if (ui) CoTaskMemFree(ui);
      IAssocHandler_Release(h);
      h = NULL;
    }
    IEnumAssocHandlers_Release(e);
  }
  if (com > 0) CoUninitialize();
}

/* (on a thread whose COM is up and stays up after it: `ow_thread`) */
static int ow_open(const char *path, const char *app) {
  int opened = 0;
  wchar_t def[MAX_PATH * 2];
  wchar_t *wpath = ow_wide(path);
  wchar_t *wapp = ow_wide(app);
  IEnumAssocHandlers *e = wpath && wapp ? ow_handlers(path, def, MAX_PATH * 2) : NULL;
  if (e) {
    IAssocHandler *h = NULL;
    ULONG got = 0;
    while (!opened && IEnumAssocHandlers_Next(e, 1, &h, &got) == S_OK && got == 1) {
      LPWSTR exe = NULL;
      if (SUCCEEDED(IAssocHandler_GetName(h, &exe)) && exe && ow_wide_key_eq(exe, wapp)) {
        IShellItem *item = NULL;
        if (SUCCEEDED(SHCreateItemFromParsingName(wpath, NULL, &IID_IShellItem, (void **)&item))) {
          IDataObject *data = NULL;
          if (SUCCEEDED(IShellItem_BindToHandler(item, NULL, &BHID_DataObject, &IID_IDataObject, (void **)&data))) {
            opened = SUCCEEDED(IAssocHandler_Invoke(h, data));
            IDataObject_Release(data);
          }
          IShellItem_Release(item);
        }
      }
      if (exe) CoTaskMemFree(exe);
      IAssocHandler_Release(h);
      h = NULL;
    }
    IEnumAssocHandlers_Release(e);
  }
  free(wpath);
  free(wapp);
  return opened;
}

#ifdef _WIN32
static char *ow_pick_folder_win(int64_t *out_len) {
  *out_len = 0;
  HRESULT hr_com = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
  if (FAILED(hr_com)) return NULL;
  char *picked = NULL;
  IFileOpenDialog *dlg = NULL;
  if (SUCCEEDED(CoCreateInstance(&CLSID_FileOpenDialog, NULL, CLSCTX_INPROC_SERVER, &IID_IFileOpenDialog, (void **)&dlg)) && dlg) {
    FILEOPENDIALOGOPTIONS opts = 0;
    if (SUCCEEDED(IFileOpenDialog_GetOptions(dlg, &opts)) &&
        SUCCEEDED(IFileOpenDialog_SetOptions(
            dlg, (opts & ~(FOS_ALLOWMULTISELECT | FOS_FILEMUSTEXIST)) | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST)) &&
        SUCCEEDED(IFileOpenDialog_Show(dlg, NULL))) {
      IShellItem *item = NULL;
      if (SUCCEEDED(IFileOpenDialog_GetResult(dlg, &item)) && item) {
        LPWSTR wpath = NULL;
        if (SUCCEEDED(IShellItem_GetDisplayName(item, SIGDN_FILESYSPATH, &wpath)) && wpath) {
          DWORD attrs = GetFileAttributesW(wpath);
          if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            picked = ow_narrow(wpath);
            if (picked) *out_len = (int64_t)strlen(picked);
          }
          CoTaskMemFree(wpath);
        }
        IShellItem_Release(item);
      }
    }
    IFileOpenDialog_Release(dlg);
  }
  CoUninitialize();
  return picked;
}
#endif

#else

static void ow_list_file(ow_out *o, const char *path) { (void)o; (void)path; }
static void ow_list_name(ow_out *o, const char *name) { (void)o; (void)name; }
static int ow_open(const char *path, const char *app) { (void)path; (void)app; return 0; }

#endif

char *comma_pick_folder_win(int64_t *out_len) {
  if (!out_len) return NULL;
#ifdef _WIN32
  return ow_pick_folder_win(out_len);
#else
  *out_len = 0;
  return NULL;
#endif
}

static char *ow_list_apps_internal(const char *name_or_path, int is_path, int prewarm, int64_t *out_len) {
  ow_out o = {NULL, 0, 0, 0};
  if (!out_len) return NULL;
  *out_len = 0;
  if (!name_or_path || !*name_or_path) return NULL;
#if defined(_WIN32) || defined(COMMA_OPEN_WITH_WIN_TEST)
  (void)is_path;
  ow_list_any(&o, name_or_path, prewarm);
#else
  (void)prewarm;
  if (is_path) {
    ow_list_file(&o, name_or_path);
  } else {
    ow_list_name(&o, name_or_path);
  }
#endif
  *out_len = (int64_t)o.len;
  return o.buf;
}

/* The applications that open a file named `name_or_path` (`is_path`: a saved file, read for what it is), as lines;
 * `*out_len` their length, -1 where the system lists none at all (no Launch Services, GIO or shell handlers here). */
char *comma_open_with_apps(const char *name_or_path, int is_path, int64_t *out_len) {
  return ow_list_apps_internal(name_or_path, is_path, 1, out_len);
}

#if !defined(__APPLE__) && !defined(_WIN32) && !defined(COMMA_OPEN_WITH_WIN_TEST)
/* (an application's icon is AppKit's on macOS and Shell/WIC's on Windows; none elsewhere) */
void *comma_open_with_icon(const char *app, int64_t *out_len) {
  (void)app;
  if (out_len) *out_len = 0;
  return NULL;
}
#endif

#if !defined(_WIN32) && !defined(COMMA_OPEN_WITH_WIN_TEST)
int64_t comma_open_with_icon_state(void) { return 0; }
int64_t comma_open_with_icon_rev(void) { return 0; }
int comma_open_with_icon_pending(void) { return 0; }
#endif

static int ow_id_eq(const char *listed, size_t listed_len, const char *app, size_t app_len) {
#if defined(_WIN32) || defined(COMMA_OPEN_WITH_WIN_TEST)
  return ow_key_eq_n(listed, listed_len, app, app_len);
#else
  return listed_len == app_len && memcmp(listed, app, app_len) == 0;
#endif
}

/* (the id of the application the listing `apps` has for the open: `app` itself while it is listed, or for "" the system's
 * default, else the first; NULL where there is none. The caller's to free) */
static char *ow_pick(const char *apps, const char *app) {
  const char *first = NULL;
  size_t first_len = 0, al = strlen(app);
  for (const char *line = apps; line && *line;) {
    const char *end = strchr(line, '\n');
    const char *tab = strchr(line, '\t');
    if (!end || !tab || tab >= end) break;
    size_t n = (size_t)(tab - line);
    int hit = al ? ow_id_eq(line, n, app, al) : end[-1] == '1';
    if (hit || (!al && !first)) {
      first = line;
      first_len = n;
    }
    if (hit) break;
    line = end + 1;
  }
  if (!first) return NULL;
  char *id = (char *)malloc(first_len + 1);
  if (!id) return NULL;
  memcpy(id, first, first_len);
  id[first_len] = 0;
  return id;
}

/* Whether the system still lists application `app` for the saved file at `path`. */
int comma_open_with_listed(const char *path, const char *app) {
  if (!path || !*path || !app || !*app) return 0;
  int64_t n = 0;
  char *apps = ow_list_apps_internal(path, 1, 0, &n);
  char *id = ow_pick(apps, app);
  free(apps);
  free(id);
  return id != NULL;
}

/* The answers no one took yet, oldest first, and the opens' threads under way. */
typedef struct ow_answer {
  int id;
  int answer;
  struct ow_answer *next;
} ow_answer;

static ow_answer *ow_answers = NULL;

#if defined(_WIN32) || defined(COMMA_OPEN_WITH_WIN_TEST)
static SRWLOCK ow_lock = SRWLOCK_INIT;
static void ow_enter(void) { AcquireSRWLockExclusive(&ow_lock); }
static void ow_leave(void) { ReleaseSRWLockExclusive(&ow_lock); }
#else
static pthread_mutex_t ow_lock = PTHREAD_MUTEX_INITIALIZER;
static void ow_enter(void) { pthread_mutex_lock(&ow_lock); }
static void ow_leave(void) { pthread_mutex_unlock(&ow_lock); }
#endif

/* Open `id` answered, from whatever thread the system answers on. */
void comma_open_with_told(int id, int answer) {
  ow_answer *a = (ow_answer *)malloc(sizeof(*a));
  if (!a) return; /* (as one that never answered) */
  a->id = id;
  a->answer = answer;
  a->next = NULL;
  ow_enter();
  ow_answer **at = &ow_answers;
  while (*at) at = &(*at)->next;
  *at = a;
  ow_leave();
}

/* The next answer (OW_*), its open's number in `*id`; 0 where there is none yet. */
int comma_open_with_answer(int32_t *id) {
  if (!id) return 0;
  ow_enter();
  ow_answer *a = ow_answers;
  if (a) ow_answers = a->next;
  ow_leave();
  if (!a) return 0;
  int answer = a->answer;
  *id = a->id;
  free(a);
  return answer;
}

/* The saved file at `path` handed to application `app` (an id its listing gave) while the system still lists `app` for
 * it, or for "" to the system's default for it: 1 once it is under way, its answer to come under `id`; 0 where it could
 * not be started, no answer to come. It never waits for the system. */
#if defined(__APPLE__) && !defined(COMMA_OPEN_WITH_WIN_TEST)
int comma_open_with_start_mac(int id, const char *path, const char *app);

int comma_open_with_start(int id, const char *path, const char *app) {
  return path && *path && app ? comma_open_with_start_mac(id, path, app) : 0;
}
#else
typedef struct {
  int id;
  char *path;
  char *app;
} ow_job;

static int ow_threads = 0;

static void ow_job_free(ow_job *j) {
  if (!j) return;
  free(j->path);
  free(j->app);
  free(j);
}

static int ow_run(const ow_job *j) {
  int64_t n = 0;
  char *apps = ow_list_apps_internal(j->path, 1, 0, &n);
  char *id = ow_pick(apps, j->app);
  free(apps);
  if (!id) return *j->app ? OW_REFUSED : OW_NONE_LISTED;
  int opened = ow_open(j->path, id);
  free(id);
  return opened ? OW_TAKEN : OW_REFUSED;
}

static void ow_thread_over(ow_job *j) {
  ow_job_free(j);
  ow_enter();
  ow_threads--;
  ow_leave();
}

#if defined(_WIN32) || defined(COMMA_OPEN_WITH_WIN_TEST)
/* (how long the thread that opened a file takes its messages after: a handler run through DDE or a shell extension's own
 * apartment is handed the file by them, and is cut off where the thread ends first) */
#define OW_PUMP_MS 5000

static void ow_pump(void) {
  ULONGLONG until = GetTickCount64() + OW_PUMP_MS;
  for (;;) {
    MSG m;
    while (PeekMessageW(&m, NULL, 0, 0, PM_REMOVE)) {
      TranslateMessage(&m);
      DispatchMessageW(&m);
    }
    ULONGLONG now = GetTickCount64();
    if (now >= until) return;
    if (MsgWaitForMultipleObjectsEx(0, NULL, (DWORD)(until - now), QS_ALLINPUT, MWMO_INPUTAVAILABLE) == WAIT_FAILED) return;
  }
}

static DWORD WINAPI ow_thread(LPVOID arg) {
  ow_job *j = (ow_job *)arg;
  int com = ow_com_begin();
  int answer = com > 0 ? ow_run(j) : OW_REFUSED;
  comma_open_with_told(j->id, answer);
  if (answer == OW_TAKEN) ow_pump();
  if (com > 0) CoUninitialize();
  ow_thread_over(j);
  return 0;
}

static int ow_spawn(ow_job *j) {
  HANDLE t = CreateThread(NULL, 0, ow_thread, j, 0, NULL);
  if (!t) return 0;
  CloseHandle(t);
  return 1;
}
#else
static void *ow_thread(void *arg) {
  ow_job *j = (ow_job *)arg;
  comma_open_with_told(j->id, ow_run(j));
  ow_thread_over(j);
  return NULL;
}

static int ow_spawn(ow_job *j) {
  pthread_attr_t at;
  pthread_t t;
  if (pthread_attr_init(&at) != 0) return 0;
  int ok = pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED) == 0 && pthread_create(&t, &at, ow_thread, j) == 0;
  pthread_attr_destroy(&at);
  return ok;
}
#endif

int comma_open_with_start(int id, const char *path, const char *app) {
  if (!path || !*path || !app) return 0;
  ow_job *j = (ow_job *)calloc(1, sizeof(*j));
  if (!j) return 0;
  j->id = id;
  size_t pn = strlen(path) + 1, an = strlen(app) + 1;
  j->path = (char *)malloc(pn);
  j->app = (char *)malloc(an);
  if (!j->path || !j->app) {
    ow_job_free(j);
    return 0;
  }
  memcpy(j->path, path, pn);
  memcpy(j->app, app, an);
  ow_enter();
  int room = ow_threads < COMMA_OPEN_WITH_THREADS;
  if (room) ow_threads++;
  ow_leave();
  if (!room) {
    ow_job_free(j);
    return 0;
  }
  if (ow_spawn(j)) return 1;
  ow_thread_over(j);
  return 0;
}
#endif
