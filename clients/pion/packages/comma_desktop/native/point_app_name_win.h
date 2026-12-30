#ifndef COMMA_POINT_APP_NAME_WIN_H
#define COMMA_POINT_APP_NAME_WIN_H

#include <string.h>

enum { PT_APP_NAME_BYTES = 128 };

static size_t pt_utf8_truncate_len(const char *s, size_t len, size_t cap) {
  if (!s || len == 0 || cap == 0) return 0;
  if (len <= cap) return len;
  size_t k = cap;
  while (k > 0 && (((unsigned char)s[k]) & 0xC0) == 0x80) --k;
  return k;
}

// Match Pion String.trim() in ScreenContext::validate, independent of the C locale.
static const char pt_name_ws[] = " \t\r\n";

static const char *pt_app_name_start(const char *s) {
  if (!s) return NULL;
  s += strspn(s, pt_name_ws);
  return *s ? s : NULL;
}

static void pt_pick_app_name(char out[PT_APP_NAME_BYTES + 1], const char *description,
                             const char *product, const char *en_description,
                             const char *en_product, const char *stem) {
  const char *s = pt_app_name_start(description);
  if (!s) s = pt_app_name_start(product);
  if (!s) s = pt_app_name_start(en_description);
  if (!s) s = pt_app_name_start(en_product);
  int use_stem = !s;
  if (!s) s = pt_app_name_start(stem);
  if (!s) s = "App";
  size_t n = pt_utf8_truncate_len(s, strlen(s), PT_APP_NAME_BYTES);
  while (n && strchr(pt_name_ws, s[n - 1])) --n;
  memcpy(out, s, n);
  out[n] = '\0';
  if (use_stem && out[0] >= 'a' && out[0] <= 'z') out[0] -= 'a' - 'A';
}

#endif
