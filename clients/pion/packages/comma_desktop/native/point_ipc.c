/* The fallback socket directory can live under a shared temporary directory.
 * Never follow a symlink, junction, or reparse point, or chmod/re-ACL somebody
 * else's directory or pairing file. */
#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <aclapi.h>
#include <sddl.h>
#include <stdlib.h>
#include <string.h>
#elif defined(POINT_IPC_WIN_TEST)
/* Win32 types, constants, and mock hooks provided by point_ipc_win_test.c. */
#include <stdlib.h>
#include <string.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#if defined(_WIN32) || defined(POINT_IPC_WIN_TEST)

/* CreateDirectoryW has a 248-character limit without the \\?\ extended prefix. */
#define POINT_WIN_EXTENDED_THRESHOLD 248

static size_t point_win_wlen(const WCHAR *s) {
    size_t n = 0;
    while (s[n] != 0) n++;
    return n;
}

static int point_win_is_sep(WCHAR c) {
    return c == (WCHAR)'\\' || c == (WCHAR)'/';
}

static int point_win_is_alpha(WCHAR c) {
    return (c >= (WCHAR)'A' && c <= (WCHAR)'Z') || (c >= (WCHAR)'a' && c <= (WCHAR)'z');
}

static WCHAR *point_win_extend_long_path(WCHAR *raw, size_t raw_len) {
    if (raw_len < POINT_WIN_EXTENDED_THRESHOLD) return raw;
    if (raw_len >= 4
        && raw[0] == (WCHAR)'\\'
        && raw[1] == (WCHAR)'\\'
        && (raw[2] == (WCHAR)'?' || raw[2] == (WCHAR)'.')
        && raw[3] == (WCHAR)'\\') {
        return raw;
    }

    int is_drive = raw_len >= 3
        && point_win_is_alpha(raw[0])
        && raw[1] == (WCHAR)':'
        && point_win_is_sep(raw[2]);
    int is_unc = raw_len >= 3
        && point_win_is_sep(raw[0])
        && point_win_is_sep(raw[1])
        && !point_win_is_sep(raw[2]);
    if (!is_drive && !is_unc) return raw;

    static const WCHAR drive_pfx[] = L"\\\\?\\";
    static const WCHAR unc_pfx[] = L"\\\\?\\UNC\\";
    const WCHAR *pfx = is_unc ? unc_pfx : drive_pfx;
    size_t pfx_len = is_unc ? 8 : 4;
    size_t src_start = is_unc ? 2 : 0;
    size_t body_len = raw_len - src_start;

    WCHAR *ext = (WCHAR *)malloc((pfx_len + body_len + 1) * sizeof(WCHAR));
    if (!ext) {
        free(raw);
        return NULL;
    }
    memcpy(ext, pfx, pfx_len * sizeof(WCHAR));
    size_t dst = pfx_len;
    for (size_t i = src_start; i < raw_len; i++) {
        WCHAR ch = raw[i] == (WCHAR)'/' ? (WCHAR)'\\' : raw[i];
        if (ch == (WCHAR)'\\' && dst > pfx_len && ext[dst - 1] == (WCHAR)'\\') {
            continue;
        }
        ext[dst++] = ch;
    }
    ext[dst] = 0;
    free(raw);
    return ext;
}

static WCHAR *point_win_utf8_to_wide(const char *utf8) {
    if (!utf8 || !utf8[0]) return NULL;
    int need = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, NULL, 0);
    if (need <= 1) return NULL;
    WCHAR *out = (WCHAR *)malloc((size_t)need * sizeof(WCHAR));
    if (!out) return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, out, need) != need) {
        free(out);
        return NULL;
    }
    return point_win_extend_long_path(out, (size_t)(need - 1));
}

static int point_win_current_user(PTOKEN_USER *out_user) {
    if (!out_user) return 0;
    *out_user = NULL;
    HANDLE tok = NULL;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &tok)) return 0;
    DWORD need = 0;
    (void)GetTokenInformation(tok, TokenUser, NULL, 0, &need);
    if (need < (DWORD)sizeof(TOKEN_USER)) {
        CloseHandle(tok);
        return 0;
    }
    PTOKEN_USER tu = (PTOKEN_USER)malloc((size_t)need);
    if (!tu) {
        CloseHandle(tok);
        return 0;
    }
    int ok = GetTokenInformation(tok, TokenUser, tu, need, &need) != 0 && tu->User.Sid != NULL;
    CloseHandle(tok);
    if (!ok) {
        free(tu);
        return 0;
    }
    *out_user = tu;
    return 1;
}

static int point_win_owner_sd(PSID sid, int inherit_dir, PSECURITY_DESCRIPTOR *out_sd, PACL *out_dacl) {
    if (!sid || !out_sd || !out_dacl) return 0;
    *out_sd = NULL;
    *out_dacl = NULL;
    LPWSTR sid_str = NULL;
    if (!ConvertSidToStringSidW(sid, &sid_str) || !sid_str) return 0;

    static const WCHAR dir_prefix[] = L"D:P(A;OICI;GA;;;";
    static const WCHAR file_prefix[] = L"D:P(A;;GA;;;";
    const WCHAR *prefix = inherit_dir ? dir_prefix : file_prefix;
    size_t p_len = point_win_wlen(prefix);
    size_t s_len = point_win_wlen(sid_str);
    WCHAR *sddl = (WCHAR *)malloc((2 + s_len + p_len + s_len + 2) * sizeof(WCHAR));
    if (!sddl) {
        LocalFree(sid_str);
        return 0;
    }
    sddl[0] = (WCHAR)'O';
    sddl[1] = (WCHAR)':';
    memcpy(sddl + 2, sid_str, s_len * sizeof(WCHAR));
    memcpy(sddl + 2 + s_len, prefix, p_len * sizeof(WCHAR));
    memcpy(sddl + 2 + s_len + p_len, sid_str, s_len * sizeof(WCHAR));
    sddl[2 + s_len + p_len + s_len] = (WCHAR)')';
    sddl[2 + s_len + p_len + s_len + 1] = 0;
    LocalFree(sid_str);

    PSECURITY_DESCRIPTOR sd = NULL;
    BOOL ok = ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, SDDL_REVISION_1, &sd, NULL);
    free(sddl);
    if (!ok || !sd) return 0;

    BOOL present = FALSE;
    BOOL defaulted = FALSE;
    PACL dacl = NULL;
    if (!GetSecurityDescriptorDacl(sd, &present, &dacl, &defaulted) || !present || defaulted || !dacl) {
        LocalFree(sd);
        return 0;
    }
    *out_sd = sd;
    *out_dacl = dacl;
    return 1;
}

static int point_win_sd_is_owner_only(PSECURITY_DESCRIPTOR sd, PACL dacl, PSID self_sid) {
    if (!sd || !dacl || !self_sid) return 0;

    SECURITY_DESCRIPTOR_CONTROL control = 0;
    DWORD revision = 0;
    if (!GetSecurityDescriptorControl(sd, &control, &revision)) return 0;
    if ((control & SE_DACL_PRESENT) == 0) return 0;
    if ((control & SE_DACL_PROTECTED) == 0) return 0;
    if ((control & SE_DACL_DEFAULTED) != 0) return 0;

    ACL_SIZE_INFORMATION acl_info;
    memset(&acl_info, 0, sizeof(acl_info));
    if (!GetAclInformation(dacl, &acl_info, (DWORD)sizeof(acl_info), AclSizeInformation)) return 0;
    if (acl_info.AceCount == 0) return 0;

    int owner_allowed = 0;
    for (DWORD i = 0; i < acl_info.AceCount; i++) {
        LPVOID ace_ptr = NULL;
        if (!GetAce(dacl, i, &ace_ptr) || !ace_ptr) return 0;
        const ACE_HEADER *hdr = (const ACE_HEADER *)ace_ptr;
        if ((hdr->AceFlags & INHERITED_ACE) != 0) return 0;
        if (hdr->AceType != ACCESS_ALLOWED_ACE_TYPE) return 0;
        const ACCESS_ALLOWED_ACE *ace = (const ACCESS_ALLOWED_ACE *)ace_ptr;
        PSID ace_sid = (PSID)&ace->SidStart;
        if (!EqualSid(ace_sid, self_sid)) return 0;
        if ((hdr->AceFlags & INHERIT_ONLY_ACE) == 0) {
            DWORD m = ace->Mask;
            int has_rw = ((m & GENERIC_ALL) == GENERIC_ALL)
                || ((m & FILE_ALL_ACCESS) == FILE_ALL_ACCESS)
                || ((m & (GENERIC_READ | GENERIC_WRITE)) == (GENERIC_READ | GENERIC_WRITE))
                || ((m & (FILE_READ_DATA | FILE_WRITE_DATA)) == (FILE_READ_DATA | FILE_WRITE_DATA));
            if (has_rw) owner_allowed = 1;
        }
    }
    return owner_allowed;
}

static int point_win_verify_handle_security(HANDLE h, PSID self_sid, int *out_owner_only) {
    if (out_owner_only) *out_owner_only = 0;
    PSID owner_sid = NULL;
    PACL dacl = NULL;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (GetSecurityInfo(
            h,
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &owner_sid,
            NULL,
            &dacl,
            NULL,
            &sd) != ERROR_SUCCESS) {
        return 0;
    }
    /* Under elevated UAC tokens, newly created objects default to
     * BUILTIN\Administrators as owner. Accept either the current user or
     * BUILTIN\Administrators as owner, while still requiring the protected
     * DACL to grant access exclusively to the current user SID. */
    int owned = (owner_sid != NULL
        && (EqualSid(owner_sid, self_sid) != 0
            || IsWellKnownSid(owner_sid, WinBuiltinAdministratorsSid) != 0));
    int owner_only = owned && point_win_sd_is_owner_only(sd, dacl, self_sid);
    if (sd) LocalFree(sd);
    if (out_owner_only) *out_owner_only = owner_only;
    return owned;
}

static int point_win_enforce_owner_dacl(HANDLE h, PSID self_sid, PACL desired_dacl) {
    int owner_only = 0;
    if (!point_win_verify_handle_security(h, self_sid, &owner_only)) return 0;
    if (owner_only) return 1;
    if (SetSecurityInfo(
            h,
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            NULL,
            NULL,
            desired_dacl,
            NULL) != ERROR_SUCCESS) {
        return 0;
    }
    owner_only = 0;
    if (!point_win_verify_handle_security(h, self_sid, &owner_only)) return 0;
    return owner_only;
}

#endif

int comma_point_private_dir(const char *path) {
#if defined(_WIN32) || defined(POINT_IPC_WIN_TEST)
    WCHAR *wpath = point_win_utf8_to_wide(path);
    if (!wpath) return 0;

    PTOKEN_USER self_user = NULL;
    PSECURITY_DESCRIPTOR desired_sd = NULL;
    PACL desired_dacl = NULL;
    HANDLE h = INVALID_HANDLE_VALUE;
    int ok = 0;

    if (!point_win_current_user(&self_user)) goto cleanup;
    if (!point_win_owner_sd(self_user->User.Sid, 1, &desired_sd, &desired_dacl)) goto cleanup;

    SECURITY_ATTRIBUTES sa;
    sa.nLength = (DWORD)sizeof(sa);
    sa.lpSecurityDescriptor = desired_sd;
    sa.bInheritHandle = FALSE;

    if (!CreateDirectoryW(wpath, &sa) && GetLastError() != ERROR_ALREADY_EXISTS) {
        goto cleanup;
    }

    h = CreateFileW(
        wpath,
        READ_CONTROL | WRITE_DAC | FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
        NULL);
    if (h == INVALID_HANDLE_VALUE) goto cleanup;

    BY_HANDLE_FILE_INFORMATION info;
    memset(&info, 0, sizeof(info));
    if (!GetFileInformationByHandle(h, &info)) goto cleanup;
    if ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) goto cleanup;
    if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) goto cleanup;

    ok = point_win_enforce_owner_dacl(h, self_user->User.Sid, desired_dacl);

cleanup:
    if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
    if (desired_sd) LocalFree(desired_sd);
    free(self_user);
    free(wpath);
    return ok;
#else
    if (!path || !path[0]) return 0;
    struct stat st;
    if (mkdir(path, 0700) && errno != EEXIST) return 0;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return 0;
    int ok = !fstat(fd, &st) && S_ISDIR(st.st_mode) && st.st_uid == getuid()
        && ((st.st_mode & 0777) == 0700 || !fchmod(fd, 0700));
    close(fd);
    return ok;
#endif
}

int comma_point_harden_file(const char *path) {
#if defined(_WIN32) || defined(POINT_IPC_WIN_TEST)
    WCHAR *wpath = point_win_utf8_to_wide(path);
    if (!wpath) return 0;

    PTOKEN_USER self_user = NULL;
    PSECURITY_DESCRIPTOR desired_sd = NULL;
    PACL desired_dacl = NULL;
    HANDLE h = INVALID_HANDLE_VALUE;
    int ok = 0;

    if (!point_win_current_user(&self_user)) goto cleanup;
    if (!point_win_owner_sd(self_user->User.Sid, 0, &desired_sd, &desired_dacl)) goto cleanup;

    h = CreateFileW(
        wpath,
        READ_CONTROL | WRITE_DAC | FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_OPEN_REPARSE_POINT,
        NULL);
    if (h == INVALID_HANDLE_VALUE) goto cleanup;
    if (GetFileType(h) != FILE_TYPE_DISK) goto cleanup;

    BY_HANDLE_FILE_INFORMATION info;
    memset(&info, 0, sizeof(info));
    if (!GetFileInformationByHandle(h, &info)) goto cleanup;
    if ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) goto cleanup;
    if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) goto cleanup;

    ok = point_win_enforce_owner_dacl(h, self_user->User.Sid, desired_dacl);

cleanup:
    if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
    if (desired_sd) LocalFree(desired_sd);
    free(self_user);
    free(wpath);
    return ok;
#else
    if (!path || !path[0]) return 0;
    struct stat st;
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return 0;
    int ok = !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == getuid()
        && ((st.st_mode & 0777) == 0600 || !fchmod(fd, 0600));
    close(fd);
    return ok;
#endif
}

int comma_point_mode(const char *path, int socket) {
#if defined(_WIN32) || defined(POINT_IPC_WIN_TEST)
    if (socket != 0) return -1;
    WCHAR *wpath = point_win_utf8_to_wide(path);
    if (!wpath) return -1;

    PTOKEN_USER self_user = NULL;
    HANDLE h = INVALID_HANDLE_VALUE;
    int mode = -1;

    if (!point_win_current_user(&self_user)) goto cleanup;

    h = CreateFileW(
        wpath,
        READ_CONTROL | FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_OPEN_REPARSE_POINT,
        NULL);
    if (h == INVALID_HANDLE_VALUE) goto cleanup;
    if (GetFileType(h) != FILE_TYPE_DISK) goto cleanup;

    BY_HANDLE_FILE_INFORMATION info;
    memset(&info, 0, sizeof(info));
    if (!GetFileInformationByHandle(h, &info)) goto cleanup;
    if ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) goto cleanup;
    if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) goto cleanup;

    int owner_only = 0;
    if (point_win_verify_handle_security(h, self_user->User.Sid, &owner_only) && owner_only) {
        mode = 0600;
    }

cleanup:
    if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
    free(self_user);
    free(wpath);
    return mode;
#else
    if (!path || !path[0]) return -1;
    struct stat st;
    if (lstat(path, &st) || st.st_uid != getuid()) return -1;
    if (socket ? !S_ISSOCK(st.st_mode) : !S_ISREG(st.st_mode)) return -1;
    return st.st_mode & 0777;
#endif
}

#if !defined(_WIN32) && !defined(POINT_IPC_WIN_TEST)
// Only the Windows bridge advertises physical coordinates. Other platforms
// reject them during parsing and never interpret screen pixels as logical points.
double comma_point_window_scale(int wid) {
    (void)wid; return 0;
}
double comma_point_display_physical(double x, double y, double *out) {
    (void)x; (void)y; (void)out; return 0;
}
double comma_point_physical_to_dip(double x, double y, double *dx, double *dy) {
    (void)x; (void)y; (void)dx; (void)dy; return 0;
}
char *comma_point_read_physical(int gen, double x, double y, int mode, int pid, unsigned int wid,
                                double bx, double by, double bw, double bh, long long *len) {
    (void)gen; (void)x; (void)y; (void)mode; (void)pid; (void)wid;
    (void)bx; (void)by; (void)bw; (void)bh;
    *len = 0; return NULL;
}
char *comma_point_read_region_physical(int gen, unsigned int expected, double x, double y,
                                       double w, double h, long long *len) {
    (void)gen; (void)expected; (void)x; (void)y; (void)w; (void)h;
    *len = 0; return NULL;
}
#endif
