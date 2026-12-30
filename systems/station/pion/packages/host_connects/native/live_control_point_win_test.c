// Run with the Windows SDK or a POSIX C compiler.
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

typedef wchar_t WCHAR;
typedef uint32_t DWORD;
typedef DWORD *PSID;
typedef void *HANDLE;
typedef struct { unsigned AceType, AceFlags; } ACE_HEADER;
typedef struct { ACE_HEADER Header; DWORD Mask, SidStart; } ACCESS_ALLOWED_ACE;
typedef struct { DWORD AceCount; } ACL_SIZE_INFORMATION;
typedef struct { DWORD count; ACCESS_ALLOWED_ACE entries[3]; } ACL, *PACL;
// Match the unsigned SDK mask even when the MSVC ABI gives enums type int.
#define GENERIC_READ 0x80000000u
enum {
  AclSizeInformation = 2, ACCESS_ALLOWED_ACE_TYPE = 0, INHERITED_ACE = 16, INHERIT_ONLY_ACE = 8,
  GENERIC_ALL = 0x10000000, GENERIC_WRITE = 0x40000000,
  FILE_ALL_ACCESS = 0x1f01ff, FILE_READ_DATA = 1, FILE_WRITE_DATA = 2,
  SYNCHRONIZE = 0x100000, FALSE = 0, ERROR_ACCESS_DENIED = 5, WAIT_TIMEOUT = 258
};

static int GetAclInformation(PACL acl, ACL_SIZE_INFORMATION *info, DWORD len, int kind) {
  assert(len == sizeof(*info) && kind == AclSizeInformation);
  info->AceCount = acl->count;
  return 1;
}
static int GetAce(PACL acl, DWORD i, void **ace) {
  if (i >= 3) return 0;
  *ace = &acl->entries[i];
  return 1;
}
static int EqualSid(PSID a, PSID b) { return *a == *b; }
static DWORD error, wait_status;
static HANDLE OpenProcess(DWORD mask, int inherit, DWORD pid) {
  assert(mask == SYNCHRONIZE && !inherit && pid == 42);
  return error ? NULL : &wait_status;
}
static DWORD GetLastError(void) { return error; }
static DWORD WaitForSingleObject(HANDLE process, DWORD ms) {
  assert(process == &wait_status && !ms);
  return wait_status;
}
static void CloseHandle(HANDLE process) { assert(process == &wait_status); }

#include "live_control_point_win.h"

static void check_path(const WCHAR *from, size_t len, const WCHAR *expected) {
  WCHAR path[512];
  memcpy(path, from, wcslen(from) * sizeof(*path));
  wmemset(path + wcslen(from), L'x', len - wcslen(from));
  path[len] = 0;
  lc_point_extend_path(path, len);
  assert(wcsncmp(path, expected, wcslen(expected)) == 0);
  assert(wcslen(path) == len - wcslen(from) + wcslen(expected));
  assert(path[wcslen(path) - 1] == L'x');
}

int main(void) {
  check_path(L"C:/a/", 247, L"C:/a/");
  check_path(L"C:/a//", 248, L"\\\\?\\C:\\a\\");
  check_path(L"//host/share/", 300, L"\\\\?\\UNC\\host\\share\\");
  check_path(L"\\\\host\\share\\", 300, L"\\\\?\\UNC\\host\\share\\");
  check_path(L"\\\\?\\C:\\", 300, L"\\\\?\\C:\\");
  check_path(L"\\\\.\\C:\\", 300, L"\\\\.\\C:\\");
  check_path(L"relative/", 300, L"relative/");

  DWORD user = 7;
  ACL acl = { 2, { {{0, 0}, GENERIC_READ, 7}, {{0, 0}, FILE_ALL_ACCESS, 7}, {{0, 0}, GENERIC_ALL, 7} } };
  assert(lc_point_user_only(&acl, &user));
  acl.count = 3;
  acl.entries[2].SidStart = 8;
  assert(!lc_point_user_only(&acl, &user));
  acl.entries[2].SidStart = 7;
  acl.entries[2].Header.AceFlags = INHERITED_ACE;
  assert(!lc_point_user_only(&acl, &user));
  acl.entries[2].Header.AceFlags = INHERIT_ONLY_ACE;
  assert(lc_point_user_only(&acl, &user));
  acl.entries[1].Mask = FILE_READ_DATA;
  assert(!lc_point_user_only(&acl, &user));
  acl.entries[1].Mask = FILE_READ_DATA | FILE_WRITE_DATA;
  assert(lc_point_user_only(&acl, &user));
  acl.entries[2].Header.AceType = 1;
  assert(!lc_point_user_only(&acl, &user));
  acl.count = 0;
  assert(!lc_point_user_only(&acl, &user));

  assert(!lc_point_process_running(0));
  assert(!lc_point_process_running(42));
  wait_status = WAIT_TIMEOUT;
  assert(lc_point_process_running(42));
  error = ERROR_ACCESS_DENIED;
  assert(lc_point_process_running(42));
  error = 87; // ERROR_INVALID_PARAMETER
  assert(!lc_point_process_running(42));
  puts("PASS Point to Ask Windows paths, owner ACEs and process liveness");
  return 0;
}
