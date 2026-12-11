// The drill's stand-in for a Drive daemon command that never answers (windows-drill.ps1, scenario slowwin): given as
// COMMA_HELPER_SYNCH, the takeover's `synch daemon stop` waits on it to its limit. It sleeps ten minutes, whatever it is
// asked.
#include <windows.h>
int main(void) {
  Sleep(600000);
  return 0;
}
