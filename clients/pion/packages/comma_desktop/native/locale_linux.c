/* The system's preferred languages on Linux (os.pion `system_languages`): none of the system's own beyond the
 * environment (LANGUAGE, LC_ALL, LC_MESSAGES, LANG), which os.pion reads itself. */
#include <stdlib.h>

char *comma_os_languages(long long *len) {
  char *out = (char *)malloc(1);
  if (!out) {
    *len = -1;
    return NULL;
  }
  out[0] = 0;
  *len = 0;
  return out;
}

void comma_os_free(void *p) { free(p); }
