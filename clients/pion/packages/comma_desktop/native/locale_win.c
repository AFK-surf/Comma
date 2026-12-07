/* The system's preferred languages on Windows (os.pion `system_languages`): the user's UI languages, first first
 * (`GetUserPreferredUILanguages`), then the user's locale (`GetUserDefaultLocaleName`), as tags (`zh-CN`), one a line. */
#include <windows.h>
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
