// The file at `from`, written whole beside `to`, renamed over it on Windows. One that is open elsewhere (a reader, a
// virus scanner) cannot be replaced for that moment: it is waited out as station_sys::write_file_atomic does, 300 ms at
// most. 0 when done, else Windows' error; `from` is left to the caller then.
#ifndef SF_REPLACE_FILE_WIN_H
#define SF_REPLACE_FILE_WIN_H
#include <windows.h>
// Waits before another try where `err` says that the file is open elsewhere: `ms`, 20 at first, then twice as long each
// time. 0 where it is another error, or was waited for long enough.
static inline int sf_wait_open(DWORD err, DWORD *ms) {
  // (one open elsewhere is refused as either of the first two, by how it was opened)
  if (*ms > 160 || (err != ERROR_ACCESS_DENIED && err != ERROR_SHARING_VIOLATION && err != ERROR_LOCK_VIOLATION)) return 0;
  Sleep(*ms);
  *ms *= 2;
  return 1;
}

static inline DWORD sf_replace_file(const wchar_t *from, const wchar_t *to) {
  for (DWORD ms = 20;;) {
    if (MoveFileExW(from, to, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) return 0;
    DWORD err = GetLastError();
    if (!sf_wait_open(err, &ms)) return err ? err : ERROR_GEN_FAILURE;
  }
}
#endif
