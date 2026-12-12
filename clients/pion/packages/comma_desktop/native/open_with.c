/* The system's applications that open a file, and a file handed to one of them (open_with.pion; the Electron client's
 * FileApplications addon, native/macos/FileApplications/src/file_applications.mm):
 * - macOS: Launch Services' handlers for the name's content type (`LSCopyAllRoleHandlersForContentType`, the default
 *   `LSCopyDefaultRoleHandlerForContentType`) or for a saved file (`LSCopyApplicationURLsForURL`), opened with
 *   `LSOpenFromURLSpec`.
 * - Linux: GIO's applications for the guessed content type (`g_app_info_get_all_for_type`, the default
 *   `g_app_info_get_default_for_type`: the desktop entries and mimeapps.list), opened with `g_app_info_launch_uris`;
 *   libgio is loaded at run time (dlopen), as GTK has it in the process already.
 * - Windows: the shell's recommended handlers for the extension (`SHAssocEnumHandlers`, the default by
 *   `AssocQueryStringW`), opened with `IAssocHandler::Invoke` on the file's data object.
 * Each lists at most COMMA_OPEN_WITH_MAX applications as lines `id\tname\tdefault(0|1)\n`; an application is chosen by
 * the id it was listed with (its bundle path, desktop entry id or executable) and opens a saved file only while the
 * system still lists it for that file: never another application in its place, never a path searched for or run. */

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define COMMA_OPEN_WITH_MAX 32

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

/* (one application's line; tabs and line breaks in a name or id would cut it, so such an application is left out) */
static void ow_app(ow_out *o, const char *id, const char *name, int is_default) {
  if (!id || !*id || !name || !*name || o->count >= COMMA_OPEN_WITH_MAX) return;
  if (strpbrk(id, "\t\r\n") || strpbrk(name, "\t\r\n")) return;
  ow_put(o, id, strlen(id));
  ow_put(o, "\t", 1);
  ow_put(o, name, strlen(name));
  ow_put(o, is_default ? "\t1\n" : "\t0\n", 3);
  o->count++;
}

static const char *ow_extension(const char *name) {
  const char *dot = strrchr(name, '.');
  const char *slash = strrchr(name, '/');
  if (!dot || dot[1] == 0 || (slash && slash > dot)) return NULL;
  return dot + 1;
}

void comma_open_with_free(void *p) { free(p); }

#if defined(__APPLE__)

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

static int ow_open(const char *path, const char *app) {
  CFURLRef file = ow_path_url(path);
  CFURLRef app_url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)app, (CFIndex)strlen(app), true);
  int opened = 0;
  if (file && app_url) {
    CFArrayRef items = CFArrayCreate(NULL, (const void **)&file, 1, &kCFTypeArrayCallBacks);
    if (items) {
      LSLaunchURLSpec spec = {app_url, items, NULL, kLSLaunchDefaults, NULL};
      opened = LSOpenFromURLSpec(&spec, NULL) == noErr;
      CFRelease(items);
    }
  }
  if (file) CFRelease(file);
  if (app_url) CFRelease(app_url);
  return opened;
}

#pragma clang diagnostic pop

#elif defined(__linux__)

#include <dlfcn.h>

typedef struct ow_glist {
  void *data;
  struct ow_glist *next;
  struct ow_glist *prev;
} ow_glist;

static struct {
  int tried;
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

static int ow_gio(void) {
  if (gio.tried) return gio.ok;
  gio.tried = 1;
  void *h = dlopen("libgio-2.0.so.0", RTLD_NOW | RTLD_GLOBAL);
  if (!h) return 0;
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

#elif defined(_WIN32)

#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <objbase.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <shobjidl.h>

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

/* (COM on this thread for the call, let go of after it where it was this call that started it) */
static int ow_com_begin(void) {
  HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
  return hr == S_OK || hr == S_FALSE;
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

static void ow_list_any(ow_out *o, const char *name_or_path) {
  int com = ow_com_begin();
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
        ow_app(o, id, name, def[0] && lstrcmpiW(def, exe) == 0);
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
  if (com) CoUninitialize();
}

static void ow_list_file(ow_out *o, const char *path) { ow_list_any(o, path); }
static void ow_list_name(ow_out *o, const char *name) { ow_list_any(o, name); }

static int ow_open(const char *path, const char *app) {
  int com = ow_com_begin();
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
      if (SUCCEEDED(IAssocHandler_GetName(h, &exe)) && exe && lstrcmpiW(exe, wapp) == 0) {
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
  if (com) CoUninitialize();
  return opened;
}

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

/* The applications that open a file named `name_or_path` (`is_path`: a saved file, read for what it is), as lines;
 * `*out_len` their length, -1 where the system lists none at all (no Launch Services, GIO or shell handlers here). */
char *comma_open_with_apps(const char *name_or_path, int is_path, int64_t *out_len) {
  ow_out o = {NULL, 0, 0, 0};
  *out_len = 0;
  if (!name_or_path || !*name_or_path) return NULL;
  if (is_path) {
    ow_list_file(&o, name_or_path);
  } else {
    ow_list_name(&o, name_or_path);
  }
  *out_len = (int64_t)o.len;
  return o.buf;
}

/* The saved file `path` handed to application `app` (an id its listing gave) while the system still lists `app` for
 * it; 1 once the system took it, 0 otherwise. */
int comma_open_with_open(const char *path, const char *app) {
  if (!path || !*path || !app || !*app) return 0;
  int64_t n = 0;
  char *apps = comma_open_with_apps(path, 1, &n);
  int listed = 0;
  size_t al = strlen(app);
  for (char *line = apps; line && *line && !listed;) {
    char *tab = strchr(line, '\t');
    char *end = strchr(line, '\n');
    if (!tab || !end) break;
    listed = (size_t)(tab - line) == al && memcmp(line, app, al) == 0;
    line = end + 1;
  }
  free(apps);
  return listed && ow_open(path, app);
}
