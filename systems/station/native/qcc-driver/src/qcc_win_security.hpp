#pragma once

#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif

#include <windows.h>
#include <sddl.h>
#include <wtsapi32.h>

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#ifndef WTS_SESSIONSTATE_LOCK
#define WTS_SESSIONSTATE_LOCK 0
#endif

#ifndef PIPE_REJECT_REMOTE_CLIENTS
#define PIPE_REJECT_REMOTE_CLIENTS 0x00000008
#endif

namespace comma::qcc::win {

inline std::wstring utf8_to_wide(std::string_view utf8) {
  if (utf8.empty()) return {};
  int needed = MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) return {};
  std::wstring out(static_cast<size_t>(needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), out.data(), needed);
  return out;
}

inline std::string wide_to_utf8(std::wstring_view wide) {
  if (wide.empty()) return {};
  int needed = WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
  if (needed <= 0) return {};
  std::string out(static_cast<size_t>(needed), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), out.data(), needed, nullptr, nullptr);
  return out;
}

// Holds the current process user SID, its integrity level RID, and a restricted SDDL
// security descriptor `D:P(A;;GA;;;<sid>)` so only the same user can open the Named Pipe.
class ProcessSecurity {
 public:
  ProcessSecurity() = default;
  ~ProcessSecurity() {
    if (sd_) {
      LocalFree(sd_);
      sd_ = nullptr;
    }
  }

  ProcessSecurity(const ProcessSecurity&) = delete;
  ProcessSecurity& operator=(const ProcessSecurity&) = delete;

  bool init(std::string& error_out) {
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) {
      error_out = "OpenProcessToken failed";
      return false;
    }

    // 1. Read TokenUser SID.
    DWORD user_size = 0;
    GetTokenInformation(token, TokenUser, nullptr, 0, &user_size);
    if (user_size == 0) {
      CloseHandle(token);
      error_out = "GetTokenInformation(TokenUser) size query failed";
      return false;
    }
    std::vector<uint8_t> user_buf(user_size);
    if (!GetTokenInformation(token, TokenUser, user_buf.data(), user_size, &user_size)) {
      CloseHandle(token);
      error_out = "GetTokenInformation(TokenUser) failed";
      return false;
    }
    const auto* tu = reinterpret_cast<const TOKEN_USER*>(user_buf.data());
    DWORD sid_len = GetLengthSid(tu->User.Sid);
    self_sid_.resize(sid_len);
    if (!CopySid(sid_len, self_sid_.data(), tu->User.Sid)) {
      CloseHandle(token);
      error_out = "CopySid failed";
      return false;
    }

    // 2. Convert SID to SDDL `D:P(A;;GA;;;<sid>)`.
    LPWSTR sid_str = nullptr;
    if (!ConvertSidToStringSidW(tu->User.Sid, &sid_str) || !sid_str) {
      CloseHandle(token);
      error_out = "ConvertSidToStringSidW failed";
      return false;
    }
    std::wstring sddl = L"D:P(A;;GA;;;";
    sddl += sid_str;
    sddl += L")";
    LocalFree(sid_str);

    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.c_str(), SDDL_REVISION_1, &sd_, nullptr)) {
      CloseHandle(token);
      error_out = "ConvertStringSecurityDescriptorToSecurityDescriptorW failed";
      return false;
    }

    sa_.nLength = sizeof(SECURITY_ATTRIBUTES);
    sa_.lpSecurityDescriptor = sd_;
    sa_.bInheritHandle = FALSE;

    // 3. Read current process TokenIntegrityLevel RID (default Medium if unavailable).
    self_integrity_rid_ = query_token_integrity_rid(token).value_or(SECURITY_MANDATORY_MEDIUM_RID);
    CloseHandle(token);
    return true;
  }

  SECURITY_ATTRIBUTES* security_attributes() { return &sa_; }
  DWORD self_integrity_rid() const { return self_integrity_rid_; }

  // Verifies that the connected Named Pipe client belongs to the exact same user SID.
  bool verify_pipe_client_sid(HANDLE pipe) const {
    ULONG client_pid = 0;
    if (!GetNamedPipeClientProcessId(pipe, &client_pid) || client_pid == 0) {
      return false;
    }
    HANDLE proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, client_pid);
    if (!proc) return false;

    HANDLE token = nullptr;
    if (!OpenProcessToken(proc, TOKEN_QUERY, &token)) {
      CloseHandle(proc);
      return false;
    }

    DWORD size = 0;
    GetTokenInformation(token, TokenUser, nullptr, 0, &size);
    bool match = false;
    if (size > 0) {
      std::vector<uint8_t> buf(size);
      if (GetTokenInformation(token, TokenUser, buf.data(), size, &size)) {
        const auto* tu = reinterpret_cast<const TOKEN_USER*>(buf.data());
        match = (EqualSid(tu->User.Sid, const_cast<uint8_t*>(self_sid_.data())) != 0);
      }
    }
    CloseHandle(token);
    CloseHandle(proc);
    return match;
  }

  // UIPI / Integrity Level guard: fail-closed if target window process has higher integrity
  // than the current daemon process or denies PROCESS_QUERY_LIMITED_INFORMATION.
  bool is_uipi_blocked_for_hwnd(HWND hwnd) const {
    if (!hwnd || !IsWindow(hwnd)) return false;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid == 0) return true;
    if (pid == GetCurrentProcessId()) return false;

    HANDLE proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!proc) {
      // ERROR_ACCESS_DENIED (elevated/protected process) -> fail-closed.
      return true;
    }

    HANDLE token = nullptr;
    if (!OpenProcessToken(proc, TOKEN_QUERY, &token)) {
      CloseHandle(proc);
      return true;
    }
    auto target_rid = query_token_integrity_rid(token);
    CloseHandle(token);
    CloseHandle(proc);
    if (!target_rid) return true;
    return *target_rid > self_integrity_rid_;
  }

  // Checks both active input desktop name (must be "Default") and WTS session lock state.
  static bool is_screen_locked_or_secure_desktop() {
    HDESK desk = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
    if (!desk) {
      // On Winlogon / UAC secure desktop, OpenInputDesktop fails with ERROR_ACCESS_DENIED.
      return true;
    }
    wchar_t name[256] = {};
    DWORD needed = 0;
    bool is_default = false;
    if (GetUserObjectInformationW(desk, UOI_NAME, name, sizeof(name), &needed)) {
      is_default = (_wcsicmp(name, L"Default") == 0);
    }
    CloseDesktop(desk);
    if (!is_default) return true;

    LPWSTR buf = nullptr;
    DWORD bytes = 0;
    if (WTSQuerySessionInformationW(
            WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION, WTSSessionInfoEx, &buf, &bytes) &&
        buf && bytes >= sizeof(WTSINFOEXW)) {
      const auto* info = reinterpret_cast<const WTSINFOEXW*>(buf);
      bool locked = (info->Level == 1 &&
                     info->Data.WTSInfoExLevel1.SessionFlags == WTS_SESSIONSTATE_LOCK);
      WTSFreeMemory(buf);
      if (locked) return true;
    } else if (buf) {
      WTSFreeMemory(buf);
    }
    return false;
  }

 private:
  static std::optional<DWORD> query_token_integrity_rid(HANDLE token) {
    DWORD size = 0;
    GetTokenInformation(token, TokenIntegrityLevel, nullptr, 0, &size);
    if (size == 0) return std::nullopt;
    std::vector<uint8_t> buf(size);
    if (!GetTokenInformation(token, TokenIntegrityLevel, buf.data(), size, &size)) {
      return std::nullopt;
    }
    const auto* tml = reinterpret_cast<const TOKEN_MANDATORY_LABEL*>(buf.data());
    if (!tml->Label.Sid || !IsValidSid(tml->Label.Sid)) return std::nullopt;
    PUCHAR count_ptr = GetSidSubAuthorityCount(tml->Label.Sid);
    if (!count_ptr || *count_ptr == 0) return std::nullopt;
    return *GetSidSubAuthority(tml->Label.Sid, static_cast<DWORD>(*count_ptr - 1));
  }

  PSECURITY_DESCRIPTOR sd_ = nullptr;
  SECURITY_ATTRIBUTES sa_{};
  std::vector<uint8_t> self_sid_;
  DWORD self_integrity_rid_ = SECURITY_MANDATORY_MEDIUM_RID;
};

}  // namespace comma::qcc::win

#endif  // _WIN32
