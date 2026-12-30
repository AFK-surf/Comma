/* Run this executable as both the desktop and its child. The child connects to the
 * ready pipe only after its launcher pipe, if any, can accept a request. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int32_t comma_proc_spawn(const char *exe, const char *argv_nul, int32_t argc, const char *env_nul,
                                int32_t envc, const char *cwd, const char *out_log);
extern int32_t comma_proc_signal(int32_t h, int32_t force);
extern int32_t comma_proc_poll(int32_t h, int32_t *out_exit_code);
extern void comma_proc_close(int32_t h);

/* Reserve exit code 1 for TerminateProcess. */
#define CHECK(expr) do { \
  if (!(expr)) { \
    fprintf(stderr, "proc_signal_win_test line %d: %s (error %lu)\n", __LINE__, #expr, (unsigned long)GetLastError()); \
    exit(2); \
  } \
} while (0)

enum { WAIT_MS = 10000 };

static HANDLE listen_pipe(const char *name, OVERLAPPED *connection) {
  HANDLE pipe = CreateNamedPipeA(name, PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
                                 PIPE_TYPE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 256, 256, 0, NULL);
  CHECK(pipe != INVALID_HANDLE_VALUE);
  connection->hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
  CHECK(connection->hEvent);
  CHECK(ConnectNamedPipe(pipe, connection) || GetLastError() == ERROR_IO_PENDING);
  return pipe;
}

static HANDLE listen_launcher(DWORD pid, OVERLAPPED *connection) {
  char name[64];
  int n = snprintf(name, sizeof(name), "\\\\.\\pipe\\comma-station-launcher-%lu", (unsigned long)pid);
  CHECK(n > 0 && (size_t)n < sizeof(name));
  return listen_pipe(name, connection);
}

static void wait_connected(HANDLE pipe, OVERLAPPED *connection) {
  DWORD unused;
  CHECK(WaitForSingleObject(connection->hEvent, WAIT_MS) == WAIT_OBJECT_0);
  CHECK(GetOverlappedResult(pipe, connection, &unused, FALSE));
  CloseHandle(connection->hEvent);
}

/* Read through the client's close. A missing connection or an I/O error must not
 * count as an empty request on a pipe owned by the wrong process. */
static void check_request(HANDLE pipe, OVERLAPPED *connection, const char *expected) {
  wait_connected(pipe, connection);
  char data[32];
  DWORD total = 0;
  OVERLAPPED read = {0};
  read.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
  CHECK(read.hEvent);
  for (;;) {
    DWORD got = 0;
    BOOL ok = ReadFile(pipe, data + total, (DWORD)sizeof(data) - total, &got, &read);
    if (!ok && GetLastError() == ERROR_IO_PENDING) {
      CHECK(WaitForSingleObject(read.hEvent, WAIT_MS) == WAIT_OBJECT_0);
      ok = GetOverlappedResult(pipe, &read, &got, FALSE);
    }
    if (!ok) {
      CHECK(GetLastError() == ERROR_BROKEN_PIPE);
      break;
    }
    CHECK(got > 0 && total + got < sizeof(data));
    total += got;
  }
  CloseHandle(read.hEvent);
  CloseHandle(pipe);
  CHECK(total == strlen(expected) && memcmp(data, expected, total) == 0);
}

static int child(const char *mode, const char *ready_name) {
  OVERLAPPED connection = {0};
  HANDLE pipe = NULL;
  if (strcmp(mode, "--launcher") == 0) pipe = listen_launcher(GetCurrentProcessId(), &connection);
  else CHECK(strcmp(mode, "--idle") == 0);
  HANDLE ready = CreateFileA(ready_name, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING,
                             SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, NULL);
  CHECK(ready != INVALID_HANDLE_VALUE);
  if (!pipe) {
    /* The parent never sends data here. If it exits early, the read ends too. */
    char byte;
    DWORD got;
    ReadFile(ready, &byte, 1, &got, NULL);
    CloseHandle(ready);
    return 3;
  }
  check_request(pipe, &connection, "{\"op\":\"stop\"}\n");
  CloseHandle(ready);
  return 0;
}

enum scenario { GRACEFUL, MISSING, WRONG_PID, FORCED };

static void run_case(const char *exe, enum scenario scenario) {
  char name[64], args[96];
  int n = snprintf(name, sizeof(name), "\\\\.\\pipe\\comma-proc-ready-%lu", (unsigned long)GetCurrentProcessId());
  CHECK(n > 0 && (size_t)n < sizeof(name));
  OVERLAPPED connection = {0};
  HANDLE ready = listen_pipe(name, &connection);
  const char *mode = scenario == GRACEFUL || scenario == FORCED ? "--launcher" : "--idle";
  n = snprintf(args, sizeof(args), "%s%c%s", mode, '\0', name);
  CHECK(n > 0 && (size_t)n < sizeof(args));
  int32_t h = comma_proc_spawn(exe, args, 2, NULL, 0, NULL, NULL);
  CHECK(h > 0);
  wait_connected(ready, &connection);
  ULONG pid = 0;
  CHECK(GetNamedPipeClientProcessId(ready, &pid) && pid != GetCurrentProcessId());
  HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, pid);
  CHECK(process);
  CHECK(comma_proc_poll(h, NULL) == 0);

  OVERLAPPED other_connection = {0};
  HANDLE other = NULL;
  if (scenario == WRONG_PID) other = listen_launcher(pid, &other_connection);
  CHECK(comma_proc_signal(h, scenario == FORCED) == 0);
  if (other) check_request(other, &other_connection, "");
  CHECK(WaitForSingleObject(process, WAIT_MS) == WAIT_OBJECT_0);
  int32_t code = -1;
  CHECK(comma_proc_poll(h, &code) == 1);
  CHECK(code == (scenario == GRACEFUL ? 0 : 1));
  CHECK(comma_proc_signal(h, 0) == 0 && comma_proc_signal(h, 1) == 0);
  comma_proc_close(h);
  CHECK(comma_proc_signal(h, 0) == -1);
  CloseHandle(process);
  CloseHandle(ready);
}

int main(int argc, char **argv) {
  if (argc == 3) return child(argv[1], argv[2]);
  CHECK(argc == 1);
  wchar_t path[MAX_PATH];
  char exe[4 * MAX_PATH];
  DWORD len = GetModuleFileNameW(NULL, path, MAX_PATH);
  CHECK(len > 0 && len < MAX_PATH);
  CHECK(WideCharToMultiByte(CP_UTF8, 0, path, -1, exe, sizeof(exe), NULL, NULL) > 0);
  run_case(exe, GRACEFUL);
  run_case(exe, MISSING);
  run_case(exe, WRONG_PID);
  run_case(exe, FORCED);
  puts("proc_signal_win_test PASS: graceful 0, missing pipe 1, wrong PID 1 (0 bytes), forced 1");
  return 0;
}
