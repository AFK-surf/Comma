/* Native macOS test of the system audio grant's read (`comma_audio_system_access`, audio_mac.c) with TCC's answer
 * injected, so the machine's own grant does not matter: each `TCCAccessPreflight` answer maps to its
 * COMMA_SYSTEM_ACCESS_* value, the service asked is kTCCServiceAudioCapture, and `COMMA_AUDIO_NONE` /
 * `COMMA_SYSTEM_AUDIO_NONE` leave it unknown without asking.
 *
 * Build & run on macOS:
 *   cc -std=gnu11 -Wall -Wextra -Werror audio_mac_access_test.c -framework AudioToolbox -framework CoreAudio \
 *     -framework CoreFoundation -lobjc -o <dir>/audio_mac_access_test
 *   <dir>/audio_mac_access_test
 */
#include "audio_mac.c"

#include <stdio.h>

static int g_failed;
static int g_answer;
static int g_asked;
static int g_service_ok;

static int fake_preflight(CFStringRef service, CFDictionaryRef options) {
  g_asked++;
  g_service_ok = service && CFStringCompare(service, CFSTR("kTCCServiceAudioCapture"), 0) == kCFCompareEqualTo && !options;
  return g_answer;
}

static void check(int cond, const char *what) {
  printf("%s %s\n", cond ? "ok  " : "FAIL", what);
  if (!cond) g_failed++;
}

int main(void) {
  unsetenv("COMMA_AUDIO_NONE");
  unsetenv("COMMA_SYSTEM_AUDIO_NONE");
  comma_tcc_preflight_override = fake_preflight;
  g_answer = 0;
  check(comma_audio_system_access() == COMMA_SYSTEM_ACCESS_GRANTED, "0 is granted");
  check(g_service_ok, "kTCCServiceAudioCapture asked, no options");
  g_answer = 1;
  check(comma_audio_system_access() == COMMA_SYSTEM_ACCESS_DENIED, "1 is denied");
  g_answer = 2;
  check(comma_audio_system_access() == COMMA_SYSTEM_ACCESS_UNDECIDED, "2 is undecided");
  g_answer = 3;
  check(comma_audio_system_access() == COMMA_SYSTEM_ACCESS_UNKNOWN, "any other answer is unknown");
  g_answer = -1;
  check(comma_audio_system_access() == COMMA_SYSTEM_ACCESS_UNKNOWN, "a failed query is unknown");

  int asked = g_asked;
  g_answer = 1;
  setenv("COMMA_SYSTEM_AUDIO_NONE", "1", 1);
  check(comma_audio_system_access() == COMMA_SYSTEM_ACCESS_UNKNOWN, "COMMA_SYSTEM_AUDIO_NONE: unknown");
  unsetenv("COMMA_SYSTEM_AUDIO_NONE");
  setenv("COMMA_AUDIO_NONE", "1", 1);
  check(comma_audio_system_access() == COMMA_SYSTEM_ACCESS_UNKNOWN, "COMMA_AUDIO_NONE: unknown");
  unsetenv("COMMA_AUDIO_NONE");
  check(g_asked == asked, "TCC not asked while audio is turned off");

  /* The real read in this bare binary (no bundle id): unknown, whatever the machine granted. */
  comma_tcc_preflight_override = NULL;
  check(comma_audio_system_access() == COMMA_SYSTEM_ACCESS_UNKNOWN, "a process without a bundle id: unknown");

  printf(g_failed ? "%d FAILED\n" : "all passed\n", g_failed);
  return g_failed ? 1 : 0;
}
