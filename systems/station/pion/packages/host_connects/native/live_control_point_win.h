// Shared with the Win32 stand-in tests. Keep the file policy and path spelling
// in sync with comma_desktop/native/point_ipc.c.
#ifndef LC_POINT_WIN_H
#define LC_POINT_WIN_H

// The caller reserves six additional WCHARs for the longest prefix expansion.
static void lc_point_extend_path(WCHAR *path, size_t len) {
  if (len < 248) return;
  if (path[0] == L'\\' && path[1] == L'\\' &&
      (path[2] == L'?' || path[2] == L'.') && path[3] == L'\\') return;
  int drive = ((path[0] >= L'A' && path[0] <= L'Z') || (path[0] >= L'a' && path[0] <= L'z')) &&
              path[1] == L':' && (path[2] == L'/' || path[2] == L'\\');
  int unc = (path[0] == L'/' || path[0] == L'\\') && (path[1] == L'/' || path[1] == L'\\') &&
            path[2] != L'/' && path[2] != L'\\';
  if (!drive && !unc) return;
  size_t prefix = unc ? 8 : 4;
  size_t skip = unc ? 2 : 0;
  memmove(path + prefix, path + skip, (len - skip + 1) * sizeof(WCHAR));
  memcpy(path, unc ? L"\\\\?\\UNC\\" : L"\\\\?\\", prefix * sizeof(WCHAR));
  size_t dst = prefix;
  for (size_t i = prefix; path[i]; ++i) {
    WCHAR ch = path[i] == L'/' ? L'\\' : path[i];
    if (ch == L'\\' && dst > prefix && path[dst - 1] == L'\\') continue;
    path[dst++] = ch;
  }
  path[dst] = 0;
}

static int lc_point_user_only(PACL acl, PSID user) {
  ACL_SIZE_INFORMATION info;
  if (!acl || !GetAclInformation(acl, &info, sizeof(info), AclSizeInformation)) return 0;
  int allowed = 0;
  for (DWORD i = 0; i < info.AceCount; ++i) {
    void *ptr = NULL;
    if (!GetAce(acl, i, &ptr) || !ptr) return 0;
    ACCESS_ALLOWED_ACE *ace = (ACCESS_ALLOWED_ACE *)ptr;
    if (ace->Header.AceType != ACCESS_ALLOWED_ACE_TYPE || (ace->Header.AceFlags & INHERITED_ACE) ||
        !EqualSid(&ace->SidStart, user)) return 0;
    if (ace->Header.AceFlags & INHERIT_ONLY_ACE) continue;
    DWORD m = ace->Mask;
    if ((m & GENERIC_ALL) || (m & FILE_ALL_ACCESS) == FILE_ALL_ACCESS ||
        (m & (GENERIC_READ | GENERIC_WRITE)) == (GENERIC_READ | GENERIC_WRITE) ||
        (m & (FILE_READ_DATA | FILE_WRITE_DATA)) == (FILE_READ_DATA | FILE_WRITE_DATA)) allowed = 1;
  }
  return allowed;
}

static int lc_point_process_running(int32_t pid) {
  if (pid <= 0) return 0;
  HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, (DWORD)pid);
  // An elevated desktop can deny SYNCHRONIZE. The connected pipe must still
  // have this PID before the client sends any bytes.
  if (!process) return GetLastError() == ERROR_ACCESS_DENIED;
  DWORD status = WaitForSingleObject(process, 0);
  CloseHandle(process);
  return status == WAIT_TIMEOUT;
}
#endif
