#ifndef COMMA_POINT_CUA_OVERLAY_WIN_H
#define COMMA_POINT_CUA_OVERLAY_WIN_H

#include <string.h>

#define PT_CUA_CURSOR_CLASS "Cua.AgentCursorOverlay"
#define PT_WS_POPUP           0x80000000UL
#define PT_WS_CAPTION         0x00C00000UL
#define PT_WS_THICKFRAME      0x00040000UL
#define PT_WS_EX_LAYERED      0x00080000UL
#define PT_WS_EX_TRANSPARENT  0x00000020UL
#define PT_WS_EX_NOACTIVATE   0x08000000UL
#define PT_WS_EX_TOOLWINDOW   0x00000080UL

static inline int pt_is_cua_cursor_style(unsigned long style, unsigned long ex_style) {
  const unsigned long required = PT_WS_EX_LAYERED | PT_WS_EX_TRANSPARENT |
                                 PT_WS_EX_NOACTIVATE | PT_WS_EX_TOOLWINDOW;
  return (ex_style & required) == required && (style & PT_WS_POPUP) != 0 &&
         (style & (PT_WS_CAPTION | PT_WS_THICKFRAME)) == 0;
}

/* The host reads at most 2 * MAX_PATH UTF-16 units, each at most three UTF-8 bytes. */
enum { PT_CUA_EXE_BYTES = 2 * 260 * 3 };

/* Compare absolute drive or UNC paths without resolving relative components or
 * truncating a long path into a match. Fold ASCII only, independent of locale. */
static inline const char *pt_cua_normalize_exe(const char *src, char out[PT_CUA_EXE_BYTES]) {
  if (!src || !*src) return NULL;
  size_t n = 0;
  for (; src[n]; ++n) {
    if (n == PT_CUA_EXE_BYTES - 1) return NULL;
    char c = src[n];
    if (c >= 'A' && c <= 'Z') c = (char)(c + ('a' - 'A'));
    out[n] = c == '/' ? '\\' : c;
  }
  out[n] = '\0';

  const char *path = out;
  if (strncmp(path, "\\\\?\\unc\\", 8) == 0) {
    memmove(out + 2, out + 8, n + 1 - 8); /* Keep the two leading separators. */
  } else if (strncmp(path, "\\\\?\\", 4) == 0) {
    path += 4;
    if (*path == '\\') return NULL; /* Extended UNC paths must use the UNC prefix. */
  }
  int unc = path[0] == '\\' && path[1] == '\\';
  if (!unc && !(path[0] >= 'a' && path[0] <= 'z' && path[1] == ':' && path[2] == '\\')) return NULL;
  const char *part = path + (unc ? 2 : 3);
  int dirs = 0;
  for (;;) {
    const char *end = part + strcspn(part, "\\:");
    size_t len = (size_t)(end - part);
    if (!len || *end == ':' || (len == 1 && part[0] == '.') ||
        (len == 2 && part[0] == '.' && part[1] == '.')) return NULL;
    if (!*end) break;
    ++dirs;
    part = end + 1;
  }
  return unc && dirs < 2 ? NULL : path; /* UNC needs both a server and a share. */
}

static inline int pt_is_bundled_cua_driver_path_utf8(const char *self_exe, const char *owner_exe) {
  char self_buf[PT_CUA_EXE_BYTES], owner_buf[PT_CUA_EXE_BYTES];
  const char *self = pt_cua_normalize_exe(self_exe, self_buf);
  const char *owner = pt_cua_normalize_exe(owner_exe, owner_buf);
  if (!self || !owner) return 0;
  size_t dir_len = (size_t)(strrchr(self, '\\') + 1 - self);
  if (strncmp(self, owner, dir_len) != 0) return 0;
  /* Own and inherited layouts from package-win.ps1 and check-package-bundle.sh. */
  const char *relative = owner + dir_len;
  return strcmp(relative, "resources\\native\\win32\\x64\\cua-driver.exe") == 0 ||
         strcmp(relative, "resources\\native\\win32\\x64\\native\\windows\\cua-driver.exe") == 0 ||
         strcmp(relative, "resources\\native\\win32\\arm64\\cua-driver.exe") == 0 ||
         strcmp(relative, "resources\\native\\win32\\arm64\\native\\windows\\cua-driver.exe") == 0;
}

static inline int pt_is_trusted_cua_cursor_overlay_utf8(const char *class_name,
                                                        unsigned long style, unsigned long ex_style,
                                                        const char *self_exe, const char *owner_exe) {
  return class_name && strcmp(class_name, PT_CUA_CURSOR_CLASS) == 0 &&
         pt_is_cua_cursor_style(style, ex_style) &&
         pt_is_bundled_cua_driver_path_utf8(self_exe, owner_exe);
}

#endif
