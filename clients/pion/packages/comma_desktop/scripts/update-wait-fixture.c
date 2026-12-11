// update-wait-check.ps1's stand-in for a program of the install folder (the old Comma.exe, a helper, another
// program): each start adds its process id as a line to `<its own path>.starts`, then it lives as many seconds as its
// first argument says (none, as the installer opens it: ten minutes). What follows says what else it does:
//   <file>         holds the file open for reading, sharing it only for reading (it cannot be written, it can still be
//                  run), and lets it go only by ending
//   --guard        lets other processes only read its image and wait for it, never end it (it ends by its own time)
//   --debug <pid>  debugs that process, so that when it is ended it is not gone until this has waited its seconds
//                  (when it is told the process is ending, it writes `<its own path>.exit`)
// Once one of these is in effect it writes `<its own path>.held`; it cannot, it ends with exit 3.
#include <windows.h>
#include <sddl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#pragma comment(lib, "advapi32.lib")

static wchar_t self[MAX_PATH * 2 + 8];
static DWORD self_n;

static void mark(const wchar_t *ext) {
  wchar_t path[MAX_PATH * 2 + 8];
  if (!self_n || self_n >= MAX_PATH * 2) return;
  wcscpy(path, self);
  wcscat(path, ext);
  HANDLE m = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, 0, NULL);
  if (m != INVALID_HANDLE_VALUE) CloseHandle(m);
}

// (a debugger of `pid` until it exits; its exit held back `hold_ms`)
static int debug(DWORD pid, DWORD hold_ms) {
  if (!DebugActiveProcess(pid)) return 3;
  DebugSetProcessKillOnExit(FALSE);
  mark(L".held");
  int first = 1;
  for (;;) {
    DEBUG_EVENT e;
    if (!WaitForDebugEvent(&e, INFINITE)) return 3;
    DWORD how = DBG_CONTINUE;
    switch (e.dwDebugEventCode) {
      case CREATE_PROCESS_DEBUG_EVENT:
        if (e.u.CreateProcessInfo.hFile) CloseHandle(e.u.CreateProcessInfo.hFile);
        break;
      case LOAD_DLL_DEBUG_EVENT:
        if (e.u.LoadDll.hFile) CloseHandle(e.u.LoadDll.hFile);
        break;
      case EXCEPTION_DEBUG_EVENT:
        // (the break-in of the attach is passed over; any other exception is the program's own)
        if (!(first && e.u.Exception.ExceptionRecord.ExceptionCode == EXCEPTION_BREAKPOINT)) how = DBG_EXCEPTION_NOT_HANDLED;
        first = 0;
        break;
      case EXIT_PROCESS_DEBUG_EVENT:
        mark(L".exit");
        Sleep(hold_ms);
        ContinueDebugEvent(e.dwProcessId, e.dwThreadId, DBG_CONTINUE);
        return 0;
    }
    ContinueDebugEvent(e.dwProcessId, e.dwThreadId, how);
  }
}

int main(int argc, char **argv) {
  self_n = GetModuleFileNameW(NULL, self, MAX_PATH * 2);
  if (self_n && self_n < MAX_PATH * 2) {
    wchar_t path[MAX_PATH * 2 + 8];
    wcscpy(path, self);
    wcscat(path, L".starts");
    HANDLE f = CreateFileW(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS, 0, NULL);
    if (f != INVALID_HANDLE_VALUE) {
      char line[32];
      int k = snprintf(line, sizeof line, "%lu\n", (unsigned long)GetCurrentProcessId());
      DWORD w = 0;
      WriteFile(f, line, (DWORD)k, &w, NULL);
      CloseHandle(f);
    }
  }
  int s = argc > 1 ? atoi(argv[1]) : 600;
  if (argc > 3 && !strcmp(argv[2], "--debug")) return debug((DWORD)strtoul(argv[3], NULL, 10), (DWORD)s * 1000);
  if (argc > 2 && !strcmp(argv[2], "--guard")) {
    // (Everyone: SYNCHRONIZE | READ_CONTROL | PROCESS_QUERY_LIMITED_INFORMATION; no PROCESS_TERMINATE)
    PSECURITY_DESCRIPTOR sd = NULL;
    BOOL present = FALSE, defaulted = FALSE;
    PACL dacl = NULL;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:(A;;0x121000;;;WD)", SDDL_REVISION_1, &sd, NULL) ||
        !GetSecurityDescriptorDacl(sd, &present, &dacl, &defaulted) || !SetKernelObjectSecurity(GetCurrentProcess(), DACL_SECURITY_INFORMATION, sd))
      return 3;
    LocalFree(sd);
    mark(L".held");
  } else if (argc > 2) {
    HANDLE h = CreateFileA(argv[2], GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) return 3;
    mark(L".held");
  }
  Sleep((DWORD)s * 1000);
  return 0;
}
