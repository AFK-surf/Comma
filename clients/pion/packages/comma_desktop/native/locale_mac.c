/* The system's preferred languages on macOS (os.pion `system_languages`): System Settings › Language & Region's list,
 * first first, as BCP 47 tags (`zh-Hans-CN`), one a line. What a Finder launch has no LANG for. */
#include <CoreFoundation/CoreFoundation.h>
#include <stdlib.h>
#include <string.h>

char *comma_os_languages(long long *len) {
  size_t cap = 1024, used = 0;
  char *out = (char *)malloc(cap);
  if (!out) {
    *len = -1;
    return NULL;
  }
  out[0] = 0;
  CFArrayRef langs = CFLocaleCopyPreferredLanguages();
  if (langs) {
    CFIndex n = CFArrayGetCount(langs);
    for (CFIndex i = 0; i < n; i++) {
      CFStringRef s = (CFStringRef)CFArrayGetValueAtIndex(langs, i);
      char buf[64];
      if (!s || !CFStringGetCString(s, buf, sizeof(buf), kCFStringEncodingUTF8)) continue;
      size_t bl = strlen(buf);
      if (used + bl + 2 >= cap) break;
      if (used > 0) out[used++] = '\n';
      memcpy(out + used, buf, bl);
      used += bl;
      out[used] = 0;
    }
    CFRelease(langs);
  }
  *len = (long long)used;
  return out;
}

void comma_os_free(void *p) { free(p); }
