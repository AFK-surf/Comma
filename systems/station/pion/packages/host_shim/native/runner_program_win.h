// Which program a Windows process runs, as told by the station (runner_proc.c) and by the runner itself (pion/runner,
// runner_win.c) before either takes a pid for a runner that runs. Windows gives a pid out again, at times at once: when
// its process began does not tell it from the runner then. One rule for both, or the station starts a runner that
// refuses to run. Every release's runner is a file whose name starts with `stillfail-runner`.
#ifndef STILLFAIL_RUNNER_PROGRAM_WIN_H
#define STILLFAIL_RUNNER_PROGRAM_WIN_H

#include <stdlib.h>
#include <wchar.h>
#include <windows.h>
#include <tlhelp32.h>

static inline int sf_runner_name(const wchar_t *path) {
    const wchar_t *name = wcsrchr(path, L'\\');
    return !_wcsnicmp(name ? name + 1 : path, L"stillfail-runner", 16);
}

// Whether `pid` runs a runner's program, by its name in the system's list, which takes no right to it. -1: not known.
static inline int sf_runner_named(DWORD pid) {
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    PROCESSENTRY32W e = {.dwSize = sizeof e};
    if (snap == INVALID_HANDLE_VALUE) return -1;
    BOOL more = Process32FirstW(snap, &e);
    int is = more ? 0 : -1;
    for (; more && !is; more = Process32NextW(snap, &e))
        is = e.th32ProcessID == pid && sf_runner_name(e.szExeFile);
    CloseHandle(snap);
    return is;
}

// Whether the process of `h` runs a runner's program, by its file. -1: it cannot be read. A path may take 64 KB, which is
// not put on the stack: the threads that ask are many, and a station's ask again and again.
static inline int sf_runner_of(HANDLE h) {
    DWORD n = 32768;
    WCHAR *path = malloc(n * sizeof *path);
    int is = path && QueryFullProcessImageNameW(h, 0, path, &n) ? sf_runner_name(path) : -1;
    free(path);
    return is;
}

// Whether the process of `h` is known to run another program than a runner's. 0 where its program cannot be read: it is
// judged by when it began then, for one taken for over while it lives would have a second agent started beside its own.
static inline int sf_other_program(HANDLE h) { return sf_runner_of(h) == 0; }

#endif
