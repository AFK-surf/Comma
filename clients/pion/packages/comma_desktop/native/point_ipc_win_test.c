/* Host mock tests (with ASan/UBSan on POSIX) and real Windows W-API smoke
 * harness for comma_desktop/native/point_ipc.c. */

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "point_app_name_win.h"
#include "point_cua_overlay_win.h"

static void test_cua_cursor_overlay(void) {
    const char *self = "C:\\Comma\\Comma.exe";
    const char *owner = "C:\\Comma\\resources\\native\\win32\\x64\\native\\windows\\cua-driver.exe";
    const char *cls = "Cua.AgentCursorOverlay";
    const unsigned long style = 0x94000000UL, ex = 0x080800A0UL;
    assert(pt_is_trusted_cua_cursor_overlay_utf8(cls, style, ex, self, owner));
    assert(pt_is_bundled_cua_driver_path_utf8(self, "c:/COMMA/resources\\native/win32/X64/CUA-DRIVER.EXE"));
    assert(pt_is_bundled_cua_driver_path_utf8(self, "\\\\?\\C:\\Comma\\resources\\native\\win32\\arm64\\cua-driver.exe"));
    assert(pt_is_bundled_cua_driver_path_utf8("\\\\?\\C:\\Comma\\Comma.exe",
        "C:/Comma/resources/native/win32/ARM64/native/windows/cua-driver.exe"));
    assert(pt_is_bundled_cua_driver_path_utf8("\\\\?\\UNC\\host\\apps\\Comma\\Comma.exe",
        "\\\\HOST\\apps\\Comma\\resources\\native\\win32\\x64\\cua-driver.exe"));
    assert(pt_is_bundled_cua_driver_path_utf8("C:/\xe6\xb8\xaf/Comma.1/Comma.exe",
        "C:/\xe6\xb8\xaf/comma.1/resources/native/win32/x64/cua-driver.exe"));

    const char *other_paths[] = {
        NULL, "", "C:\\Temp\\cua-driver.exe",
        "C:\\CommaBeta\\resources\\native\\win32\\x64\\cua-driver.exe",
        "C:\\Comma\\resources\\native\\win32\\x86\\cua-driver.exe",
        "C:\\Comma\\resources\\native\\win32\\x64\\cua-driver.exe.bak",
        "C:\\Comma\\resources\\native\\win32\\x64\\..\\x64\\cua-driver.exe",
        "C:\\Comma\\.\\resources\\native\\win32\\x64\\cua-driver.exe",
    };
    for (size_t i = 0; i < sizeof(other_paths) / sizeof(other_paths[0]); ++i) {
        assert(!pt_is_trusted_cua_cursor_overlay_utf8(cls, style, ex, self, other_paths[i]));
    }
    assert(!pt_is_bundled_cua_driver_path_utf8(NULL, owner));
    assert(!pt_is_bundled_cua_driver_path_utf8("", owner));
    assert(!pt_is_bundled_cua_driver_path_utf8("Comma.exe", owner));
    assert(!pt_is_bundled_cua_driver_path_utf8("Comma/Comma.exe",
        "Comma/resources/native/win32/x64/cua-driver.exe"));
    assert(!pt_is_bundled_cua_driver_path_utf8("C:\\Comma\\..\\Comma.exe",
        "C:\\Comma\\..\\resources\\native\\win32\\x64\\cua-driver.exe"));
    assert(!pt_is_bundled_cua_driver_path_utf8("C:\\Comma\\.", owner));
    assert(!pt_is_bundled_cua_driver_path_utf8("C:\\Comma\\", owner));

    char long_path[PT_CUA_EXE_BYTES + 64];
    memset(long_path, 'a', sizeof(long_path));
    memcpy(long_path, "C:\\Comma\\", sizeof("C:\\Comma\\") - 1);
    long_path[sizeof(long_path) - 1] = '\0';
    assert(!pt_is_bundled_cua_driver_path_utf8(long_path, owner));
    assert(!pt_is_bundled_cua_driver_path_utf8(self, long_path));

    assert(!pt_is_trusted_cua_cursor_overlay_utf8(NULL, style, ex, self, owner));
    assert(!pt_is_trusted_cua_cursor_overlay_utf8("cua.AgentCursorOverlay", style, ex, self, owner));
    assert(!pt_is_trusted_cua_cursor_overlay_utf8("Cua.AgentCursorOverlay.default", style, ex, self, owner));
    const unsigned long required[] = {
        PT_WS_EX_LAYERED, PT_WS_EX_TRANSPARENT, PT_WS_EX_NOACTIVATE, PT_WS_EX_TOOLWINDOW
    };
    for (size_t i = 0; i < sizeof(required) / sizeof(required[0]); ++i) {
        assert(!pt_is_trusted_cua_cursor_overlay_utf8(cls, style, ex & ~required[i], self, owner));
    }
    assert(!pt_is_trusted_cua_cursor_overlay_utf8(cls, style | PT_WS_CAPTION, ex, self, owner));
    assert(!pt_is_trusted_cua_cursor_overlay_utf8(cls, style | PT_WS_THICKFRAME, ex, self, owner));
    assert(!pt_is_trusted_cua_cursor_overlay_utf8(cls, style & ~PT_WS_POPUP, ex, self, owner));
    puts("PASS Point to Ask Cua.AgentCursorOverlay bundled paths, class and window styles");
}

static void test_app_name(void) {
    char out[PT_APP_NAME_BYTES + 1];
    pt_pick_app_name(out, " ", "Harbor Notes", NULL, NULL, "other");
    assert(strcmp(out, "Harbor Notes") == 0);
    pt_pick_app_name(out, "\t\r\n", " harbor Notes\t", "Other", NULL, NULL);
    assert(strcmp(out, "harbor Notes") == 0);
    pt_pick_app_name(out, "  Harbor Notes  ", "Other", NULL, NULL, NULL);
    assert(strcmp(out, "Harbor Notes") == 0);
    pt_pick_app_name(out, " ", "\r", " \n", "Notes", "other");
    assert(strcmp(out, "Notes") == 0);
    pt_pick_app_name(out, "\t", " ", NULL, NULL, " harbornotes\r");
    assert(strcmp(out, "Harbornotes") == 0);
    pt_pick_app_name(out, " ", "\n", "\t", " ", " \r");
    assert(strcmp(out, "App") == 0);
    pt_pick_app_name(out, NULL, NULL, NULL, NULL, NULL);
    assert(strcmp(out, "App") == 0);

    char name[132];
    memset(name, 'a', 127);
    memcpy(name + 127, "\xe6\xb8\xaf!", 5);
    pt_pick_app_name(out, name, NULL, NULL, NULL, NULL);
    assert(strlen(out) == 127 && memcmp(out, name, 127) == 0);
    pt_pick_app_name(out, NULL, NULL, NULL, NULL, name + 2);
    assert(strlen(out) == 128 && memcmp(out + 125, "\xe6\xb8\xaf", 3) == 0);
    puts("PASS Point to Ask app name fallback, trimming and UTF-8 boundaries");
}

#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

extern int comma_point_private_dir(const char *path);
extern int comma_point_harden_file(const char *path);
extern int comma_point_mode(const char *path, int socket);

static size_t wlen(const WCHAR *s) {
    size_t n = 0;
    while (s[n] != 0) n++;
    return n;
}

static int append_wstr(WCHAR *dst, size_t cap, const WCHAR *a, const WCHAR *b) {
    size_t la = wlen(a);
    size_t lb = wlen(b);
    if (la + lb + 1 > cap) return 0;
    memcpy(dst, a, la * sizeof(WCHAR));
    memcpy(dst + la, b, (lb + 1) * sizeof(WCHAR));
    return 1;
}

static int wide_to_utf8(const WCHAR *ws, char *out, int out_cap) {
    int n = WideCharToMultiByte(CP_UTF8, 0, ws, -1, out, out_cap, NULL, NULL);
    return n > 0 && n <= out_cap;
}

int main(void) {
    test_app_name();
    test_cua_cursor_overlay();
    if (comma_point_private_dir(NULL) != 0) return 1;
    if (comma_point_private_dir("") != 0) return 2;
    if (comma_point_mode("\\\\.\\pipe\\comma-pta-test", 1) != -1) return 3;
    if (comma_point_harden_file("") != 0) return 4;

    WCHAR tmp[512];
    DWORD n = GetTempPathW((DWORD)(sizeof(tmp) / sizeof(tmp[0])), tmp);
    if (n == 0 || n >= (DWORD)(sizeof(tmp) / sizeof(tmp[0]))) return 5;

    char pid_ascii[32];
    int sn = snprintf(pid_ascii, sizeof(pid_ascii), "%lu", (unsigned long)GetCurrentProcessId());
    if (sn <= 0 || (size_t)sn >= sizeof(pid_ascii)) return 6;

    /* Non-ASCII/Unicode directory name: comma-point-ipc-<pid>-测试 */
    WCHAR suffix[96];
    static const WCHAR pfx[] = L"comma-point-ipc-";
    static const WCHAR uni[] = { L'-', 0x6D4B, 0x8BD5, 0 };
    size_t pos = wlen(pfx);
    memcpy(suffix, pfx, pos * sizeof(WCHAR));
    for (int i = 0; i < sn; i++) suffix[pos++] = (WCHAR)(unsigned char)pid_ascii[i];
    memcpy(suffix + pos, uni, sizeof(uni));

    WCHAR wdir[1024];
    if (!append_wstr(wdir, sizeof(wdir) / sizeof(wdir[0]), tmp, suffix)) return 7;
    char dir_utf8[2048];
    if (!wide_to_utf8(wdir, dir_utf8, (int)sizeof(dir_utf8))) return 8;

    if (comma_point_private_dir(dir_utf8) != 1) return 9;
    if (comma_point_private_dir(dir_utf8) != 1) return 10;

    WCHAR wfile[1024];
    if (!append_wstr(wfile, sizeof(wfile) / sizeof(wfile[0]), wdir, L"\\pairing.json")) {
        RemoveDirectoryW(wdir);
        return 11;
    }
    char file_utf8[2048];
    if (!wide_to_utf8(wfile, file_utf8, (int)sizeof(file_utf8))) {
        RemoveDirectoryW(wdir);
        return 12;
    }

    HANDLE hf = CreateFileW(
        wfile,
        GENERIC_WRITE,
        0,
        NULL,
        CREATE_ALWAYS,
        FILE_ATTRIBUTE_NORMAL,
        NULL);
    if (hf == INVALID_HANDLE_VALUE) {
        RemoveDirectoryW(wdir);
        return 13;
    }
    const char payload[] = "{\"ok\":true}\n";
    DWORD written = 0;
    BOOL wr = WriteFile(hf, payload, (DWORD)(sizeof(payload) - 1), &written, NULL);
    CloseHandle(hf);
    if (!wr) {
        DeleteFileW(wfile);
        RemoveDirectoryW(wdir);
        return 14;
    }

    int ok = (comma_point_harden_file(file_utf8) == 1)
        && (comma_point_mode(file_utf8, 0) == 0600)
        && (comma_point_mode(file_utf8, 1) == -1)
        && (comma_point_mode(dir_utf8, 0) == -1);
    DeleteFileW(wfile);
    RemoveDirectoryW(wdir);
    return ok ? 0 : 15;
}

#else

#include <stddef.h>
#include <stdint.h>
#include <wchar.h>

#define POINT_IPC_WIN_TEST 1

typedef int BOOL;
typedef unsigned short WORD;
typedef unsigned int DWORD;
typedef unsigned char BYTE;
typedef void *LPVOID;
typedef void *HANDLE;
typedef void *PSID;
typedef void *PSECURITY_DESCRIPTOR;
typedef wchar_t WCHAR;
typedef WCHAR *LPWSTR;
typedef const WCHAR *LPCWSTR;
typedef WORD SECURITY_DESCRIPTOR_CONTROL;
typedef DWORD SECURITY_INFORMATION;

#define TRUE 1
#define FALSE 0
#define INVALID_HANDLE_VALUE ((HANDLE)(intptr_t)-1)

#define CP_UTF8 65001
#define MB_ERR_INVALID_CHARS 0x00000008

#define ERROR_SUCCESS 0U
#define ERROR_ACCESS_DENIED 5U
#define ERROR_FILE_NOT_FOUND 2U
#define ERROR_ALREADY_EXISTS 183U

#define TOKEN_QUERY 0x0008U
#define TokenUser 1

#define SDDL_REVISION_1 1U
#define SE_FILE_OBJECT 1U
#define OWNER_SECURITY_INFORMATION 0x00000001U
#define DACL_SECURITY_INFORMATION 0x00000004U
#define PROTECTED_DACL_SECURITY_INFORMATION 0x80000000U

#define SE_DACL_PRESENT 0x0004U
#define SE_DACL_DEFAULTED 0x0008U
#define SE_DACL_PROTECTED 0x1000U

#define READ_CONTROL 0x00020000U
#define WRITE_DAC 0x00040000U
#define FILE_READ_ATTRIBUTES 0x0080U
#define FILE_SHARE_READ 0x00000001U
#define FILE_SHARE_WRITE 0x00000002U
#define FILE_SHARE_DELETE 0x00000004U
#define OPEN_EXISTING 3U
#define FILE_FLAG_BACKUP_SEMANTICS 0x02000000U
#define FILE_FLAG_OPEN_REPARSE_POINT 0x00200000U

#define FILE_ATTRIBUTE_DIRECTORY 0x00000010U
#define FILE_ATTRIBUTE_REPARSE_POINT 0x00000400U
#define FILE_TYPE_DISK 0x0001U
#define FILE_TYPE_PIPE 0x0003U

#define GENERIC_ALL 0x10000000U
#define GENERIC_WRITE 0x40000000U
#define GENERIC_READ 0x80000000U
#define FILE_ALL_ACCESS 0x001F01FFU
#define FILE_READ_DATA 0x0001U
#define FILE_WRITE_DATA 0x0002U

#define ACCESS_ALLOWED_ACE_TYPE 0x00U
#define ACCESS_DENIED_ACE_TYPE 0x01U
#define ACCESS_ALLOWED_OBJECT_ACE_TYPE 0x05U
#define INHERIT_ONLY_ACE 0x08U
#define INHERITED_ACE 0x10U

#define AclSizeInformation 2
#define WinBuiltinAdministratorsSid 26

typedef struct {
    DWORD id;
} MockSid;

typedef struct {
    BYTE AceType;
    BYTE AceFlags;
    WORD AceSize;
} ACE_HEADER;

typedef struct {
    ACE_HEADER Header;
    DWORD Mask;
    DWORD SidStart; /* stores MockSid.id in mock */
} ACCESS_ALLOWED_ACE;

#define MOCK_MAX_ACES 8

typedef struct {
    DWORD AceCount;
    ACCESS_ALLOWED_ACE Aces[MOCK_MAX_ACES];
} MockAcl;
typedef MockAcl *PACL;

typedef struct {
    DWORD AceCount;
    DWORD AclBytesInUse;
    DWORD AclBytesFree;
} ACL_SIZE_INFORMATION;

typedef struct {
    SECURITY_DESCRIPTOR_CONTROL Control;
    BOOL HasDacl;
    MockAcl Dacl;
    int FromSddl;
    int InheritDir;
} MockSd;

typedef struct {
    PSID Sid;
    DWORD Attributes;
} SID_AND_ATTRIBUTES;

typedef struct {
    SID_AND_ATTRIBUTES User;
} TOKEN_USER, *PTOKEN_USER;

typedef struct {
    DWORD nLength;
    LPVOID lpSecurityDescriptor;
    BOOL bInheritHandle;
} SECURITY_ATTRIBUTES;

typedef struct {
    DWORD dwFileAttributes;
} BY_HANDLE_FILE_INFORMATION;

typedef struct {
    int exists;
    DWORD attrs;
    DWORD file_type;
    MockSid owner;
    MockSid create_dir_owner;
    SECURITY_DESCRIPTOR_CONTROL sd_control;
    int has_dacl;
    MockAcl dacl;
    int create_dir_calls;
    int create_dir_saw_protected_owner_sd;
    int set_sec_calls;
    int fail_open_token;
    int fail_create_dir_err;
    int fail_set_sec;
    int fail_get_sec;
    int force_reopen_loose_after_set;
    DWORD last_error;
    int open_handles;
    int live_local_allocs;
    DWORD last_create_file_flags;
    DWORD last_create_file_access;
    char last_path_utf8[1024];
} MockState;

static MockState g;
static MockSid g_self_sid = { 1001U };
static MockSid g_admin_sid = { 544U };
static MockSid g_other_sid = { 2002U };
static MockSid g_everyone_sid = { 3003U };
static int g_tok_dummy = 1;
static int g_file_dummy = 2;

static void mock_reset(void) {
    memset(&g, 0, sizeof(g));
    g.file_type = FILE_TYPE_DISK;
    g.owner = g_self_sid;
    g.create_dir_owner = g_self_sid;
    g.sd_control = SE_DACL_PRESENT | SE_DACL_PROTECTED;
    g.has_dacl = 1;
    g.dacl.AceCount = 1;
    g.dacl.Aces[0].Header.AceType = ACCESS_ALLOWED_ACE_TYPE;
    g.dacl.Aces[0].Header.AceFlags = 0;
    g.dacl.Aces[0].Mask = FILE_ALL_ACCESS;
    g.dacl.Aces[0].SidStart = g_self_sid.id;
}

static void *mock_local_alloc(size_t n) {
    void *p = calloc(1, n);
    assert(p != NULL);
    g.live_local_allocs++;
    return p;
}

static HANDLE LocalFree(LPVOID p) {
    if (p) {
        assert(g.live_local_allocs > 0);
        g.live_local_allocs--;
        free(p);
    }
    return NULL;
}

static HANDLE GetCurrentProcess(void) {
    return (HANDLE)&g;
}

static DWORD GetLastError(void) {
    return g.last_error;
}

static int MultiByteToWideChar(DWORD cp, DWORD flags, const char *src, int src_len, WCHAR *dst, int dst_len) {
    assert(cp == CP_UTF8);
    assert(src_len == -1);
    if (!src) return 0;
    size_t len = strlen(src);
    if ((flags & MB_ERR_INVALID_CHARS) != 0) {
        for (size_t i = 0; i < len; i++) {
            unsigned char c = (unsigned char)src[i];
            if (c == 0xFF || c == 0xFE || c == 0xC0 || c == 0xC1) return 0;
            if (c >= 0x80) {
                if ((c & 0xE0) == 0xC0) {
                    if (i + 1 >= len || ((unsigned char)src[i + 1] & 0xC0) != 0x80) return 0;
                    i += 1;
                } else if ((c & 0xF0) == 0xE0) {
                    if (i + 2 >= len || ((unsigned char)src[i + 1] & 0xC0) != 0x80 || ((unsigned char)src[i + 2] & 0xC0) != 0x80) return 0;
                    i += 2;
                } else {
                    return 0;
                }
            }
        }
    }
    int need = (int)len + 1;
    if (dst == NULL || dst_len == 0) return need;
    if (dst_len < need) return 0;
    for (size_t i = 0; i <= len; i++) {
        dst[i] = (WCHAR)(unsigned char)src[i];
    }
    return need;
}

static BOOL OpenProcessToken(HANDLE proc, DWORD access, HANDLE *out_tok) {
    (void)proc;
    assert(access == TOKEN_QUERY);
    if (g.fail_open_token) return FALSE;
    g.open_handles++;
    *out_tok = (HANDLE)&g_tok_dummy;
    return TRUE;
}

static BOOL GetTokenInformation(HANDLE tok, int cls, LPVOID buf, DWORD len, DWORD *ret_len) {
    assert(tok == (HANDLE)&g_tok_dummy);
    assert(cls == TokenUser);
    DWORD need = (DWORD)(sizeof(TOKEN_USER) + sizeof(MockSid));
    *ret_len = need;
    if (!buf || len < need) return FALSE;
    PTOKEN_USER tu = (PTOKEN_USER)buf;
    MockSid *sid = (MockSid *)(tu + 1);
    *sid = g_self_sid;
    tu->User.Sid = sid;
    tu->User.Attributes = 0;
    return TRUE;
}

static BOOL CloseHandle(HANDLE h) {
    assert(h != NULL && h != INVALID_HANDLE_VALUE);
    assert(g.open_handles > 0);
    g.open_handles--;
    return TRUE;
}

static BOOL EqualSid(PSID a, PSID b) {
    if (!a || !b) return FALSE;
    const MockSid *sa = (const MockSid *)a;
    const MockSid *sb = (const MockSid *)b;
    return sa->id == sb->id ? TRUE : FALSE;
}

static BOOL IsWellKnownSid(PSID sid, int well_known_type) {
    if (!sid) return FALSE;
    const MockSid *s = (const MockSid *)sid;
    return (well_known_type == WinBuiltinAdministratorsSid && s->id == g_admin_sid.id) ? TRUE : FALSE;
}

static BOOL ConvertSidToStringSidW(PSID sid, LPWSTR *out_str) {
    assert(sid != NULL);
    const MockSid *s = (const MockSid *)sid;
    assert(s->id == g_self_sid.id);
    static const WCHAR text[] = L"S-1-5-21-1001";
    LPWSTR copy = (LPWSTR)mock_local_alloc(sizeof(text));
    memcpy(copy, text, sizeof(text));
    *out_str = copy;
    return TRUE;
}

static BOOL ConvertStringSecurityDescriptorToSecurityDescriptorW(
    LPCWSTR sddl,
    DWORD rev,
    PSECURITY_DESCRIPTOR *out_sd,
    DWORD *out_size) {
    (void)out_size;
    assert(rev == SDDL_REVISION_1);
    assert(sddl != NULL);
    int is_dir = (wcscmp(sddl, L"O:S-1-5-21-1001D:P(A;OICI;GA;;;S-1-5-21-1001)") == 0);
    int is_file = (wcscmp(sddl, L"O:S-1-5-21-1001D:P(A;;GA;;;S-1-5-21-1001)") == 0);
    assert(is_dir || is_file);
    MockSd *sd = (MockSd *)mock_local_alloc(sizeof(MockSd));
    sd->Control = SE_DACL_PRESENT | SE_DACL_PROTECTED;
    sd->HasDacl = TRUE;
    sd->FromSddl = 1;
    sd->InheritDir = is_dir;
    sd->Dacl.AceCount = 1;
    sd->Dacl.Aces[0].Header.AceType = ACCESS_ALLOWED_ACE_TYPE;
    sd->Dacl.Aces[0].Header.AceFlags = 0;
    sd->Dacl.Aces[0].Mask = GENERIC_ALL;
    sd->Dacl.Aces[0].SidStart = g_self_sid.id;
    *out_sd = sd;
    return TRUE;
}

static BOOL GetSecurityDescriptorDacl(PSECURITY_DESCRIPTOR sd_ptr, BOOL *present, PACL *dacl, BOOL *defaulted) {
    MockSd *sd = (MockSd *)sd_ptr;
    *present = (sd->Control & SE_DACL_PRESENT) ? TRUE : FALSE;
    *defaulted = (sd->Control & SE_DACL_DEFAULTED) ? TRUE : FALSE;
    *dacl = sd->HasDacl ? &sd->Dacl : NULL;
    return TRUE;
}

static BOOL GetSecurityDescriptorControl(PSECURITY_DESCRIPTOR sd_ptr, SECURITY_DESCRIPTOR_CONTROL *control, DWORD *rev) {
    MockSd *sd = (MockSd *)sd_ptr;
    *control = sd->Control;
    *rev = 1;
    return TRUE;
}

static BOOL GetAclInformation(PACL acl, LPVOID info, DWORD len, int cls) {
    assert(cls == AclSizeInformation);
    assert(len >= (DWORD)sizeof(ACL_SIZE_INFORMATION));
    ACL_SIZE_INFORMATION *out = (ACL_SIZE_INFORMATION *)info;
    out->AceCount = acl->AceCount;
    out->AclBytesInUse = acl->AceCount * (DWORD)sizeof(ACCESS_ALLOWED_ACE);
    out->AclBytesFree = 0;
    return TRUE;
}

static BOOL GetAce(PACL acl, DWORD idx, LPVOID *out_ace) {
    if (idx >= acl->AceCount) return FALSE;
    *out_ace = &acl->Aces[idx];
    return TRUE;
}

static void record_wpath(LPCWSTR wpath) {
    size_t i = 0;
    while (wpath[i] != 0 && i + 1 < sizeof(g.last_path_utf8)) {
        g.last_path_utf8[i] = (char)(wpath[i] & 0xFF);
        i++;
    }
    g.last_path_utf8[i] = '\0';
}

static BOOL CreateDirectoryW(LPCWSTR wpath, SECURITY_ATTRIBUTES *sa) {
    record_wpath(wpath);
    g.create_dir_calls++;
    assert(sa != NULL && sa->nLength == (DWORD)sizeof(SECURITY_ATTRIBUTES) && sa->lpSecurityDescriptor != NULL);
    MockSd *sd = (MockSd *)sa->lpSecurityDescriptor;
    if (sd->FromSddl && sd->InheritDir && (sd->Control & SE_DACL_PROTECTED) != 0) {
        g.create_dir_saw_protected_owner_sd = 1;
    }
    if (g.fail_create_dir_err != 0) {
        g.last_error = (DWORD)g.fail_create_dir_err;
        return FALSE;
    }
    if (g.exists) {
        g.last_error = ERROR_ALREADY_EXISTS;
        return FALSE;
    }
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_DIRECTORY;
    g.owner = g.create_dir_owner;
    g.sd_control = sd->Control;
    g.has_dacl = sd->HasDacl ? 1 : 0;
    g.dacl = sd->Dacl;
    g.last_error = ERROR_SUCCESS;
    return TRUE;
}

static HANDLE CreateFileW(
    LPCWSTR wpath,
    DWORD access,
    DWORD share,
    SECURITY_ATTRIBUTES *sa,
    DWORD disp,
    DWORD flags,
    HANDLE tmpl) {
    (void)share;
    (void)sa;
    (void)tmpl;
    record_wpath(wpath);
    assert(disp == OPEN_EXISTING);
    assert((flags & FILE_FLAG_OPEN_REPARSE_POINT) != 0);
    g.last_create_file_flags = flags;
    g.last_create_file_access = access;
    if (!g.exists) {
        g.last_error = ERROR_FILE_NOT_FOUND;
        return INVALID_HANDLE_VALUE;
    }
    g.open_handles++;
    return (HANDLE)&g_file_dummy;
}

static DWORD GetFileType(HANDLE h) {
    assert(h == (HANDLE)&g_file_dummy);
    return g.file_type;
}

static BOOL GetFileInformationByHandle(HANDLE h, BY_HANDLE_FILE_INFORMATION *info) {
    assert(h == (HANDLE)&g_file_dummy);
    info->dwFileAttributes = g.attrs;
    return TRUE;
}

static DWORD GetSecurityInfo(
    HANDLE h,
    DWORD obj_type,
    SECURITY_INFORMATION sec_info,
    PSID *owner,
    PSID *group,
    PACL *dacl,
    PACL *sacl,
    PSECURITY_DESCRIPTOR *out_sd) {
    (void)group;
    (void)sacl;
    assert(h == (HANDLE)&g_file_dummy);
    assert(obj_type == SE_FILE_OBJECT);
    assert((sec_info & (OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION))
           == (OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION));
    if (g.fail_get_sec) return ERROR_ACCESS_DENIED;
    MockSd *sd = (MockSd *)mock_local_alloc(sizeof(MockSd));
    sd->Control = g.sd_control;
    sd->HasDacl = g.has_dacl ? TRUE : FALSE;
    sd->Dacl = g.dacl;
    *out_sd = sd;
    if (owner) *owner = &g.owner;
    if (dacl) *dacl = sd->HasDacl ? &sd->Dacl : NULL;
    return ERROR_SUCCESS;
}

static DWORD SetSecurityInfo(
    HANDLE h,
    DWORD obj_type,
    SECURITY_INFORMATION sec_info,
    PSID owner,
    PSID group,
    PACL dacl,
    PACL sacl) {
    (void)owner;
    (void)group;
    (void)sacl;
    assert(h == (HANDLE)&g_file_dummy);
    assert(obj_type == SE_FILE_OBJECT);
    assert((sec_info & (DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION))
           == (DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION));
    assert(dacl != NULL);
    g.set_sec_calls++;
    if (g.fail_set_sec) return ERROR_ACCESS_DENIED;
    if (!g.force_reopen_loose_after_set) {
        g.sd_control = SE_DACL_PRESENT | SE_DACL_PROTECTED;
        g.has_dacl = 1;
        g.dacl = *dacl;
    }
    return ERROR_SUCCESS;
}

#include "point_ipc.c"

static void assert_no_leaks(void) {
    assert(g.open_handles == 0);
    assert(g.live_local_allocs == 0);
}

static void add_ace(BYTE type, BYTE flags, DWORD mask, MockSid sid) {
    DWORD i = g.dacl.AceCount++;
    assert(i < MOCK_MAX_ACES);
    g.dacl.Aces[i].Header.AceType = type;
    g.dacl.Aces[i].Header.AceFlags = flags;
    g.dacl.Aces[i].Mask = mask;
    g.dacl.Aces[i].SidStart = sid.id;
}

int main(void) {
    test_app_name();
    test_cua_cursor_overlay();
    /* 1. Invalid inputs rejected cleanly without leaks. */
    mock_reset();
    assert(comma_point_private_dir(NULL) == 0);
    assert(comma_point_private_dir("") == 0);
    assert(comma_point_private_dir("C:\\bad\xFF" "path") == 0);
    assert(comma_point_harden_file(NULL) == 0);
    assert(comma_point_harden_file("") == 0);
    assert(comma_point_harden_file("C:\\bad\xFE" "file") == 0);
    assert(comma_point_mode(NULL, 0) == -1);
    assert(comma_point_mode("", 0) == -1);
    assert(comma_point_mode("C:\\bad\xFF" "file", 0) == -1);
    assert_no_leaks();

    /* 2. Create new private directory with protected owner-only DACL. */
    mock_reset();
    assert(comma_point_private_dir("C:\\Users\\lin\\AppData\\Roaming\\Comma\\computer-use") == 1);
    assert(g.create_dir_calls == 1);
    assert(g.create_dir_saw_protected_owner_sd == 1);
    assert((g.last_create_file_flags & (FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT))
           == (FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT));
    assert(g.set_sec_calls == 0);
    assert_no_leaks();

    /* 3. Existing owner directory with loose Everyone ACE gets tightened on handle. */
    mock_reset();
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_DIRECTORY;
    g.sd_control = SE_DACL_PRESENT;
    add_ace(ACCESS_ALLOWED_ACE_TYPE, 0, GENERIC_READ, g_everyone_sid);
    assert(comma_point_private_dir("C:\\Users\\lin\\computer-use") == 1);
    assert(g.set_sec_calls == 1);
    assert((g.sd_control & SE_DACL_PROTECTED) != 0);
    assert(g.dacl.AceCount == 1 && g.dacl.Aces[0].SidStart == g_self_sid.id);
    assert_no_leaks();

    /* 4. Directory reparse point / junction is rejected without touching ACL. */
    mock_reset();
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT;
    assert(comma_point_private_dir("C:\\Users\\lin\\junction") == 0);
    assert(g.set_sec_calls == 0);
    assert_no_leaks();

    /* 5. Existing regular file at directory path is rejected. */
    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    assert(comma_point_private_dir("C:\\Users\\lin\\regular-file") == 0);
    assert(g.set_sec_calls == 0);
    assert_no_leaks();

    /* 6. Directory owned by another user is rejected without touching ACL. */
    mock_reset();
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_DIRECTORY;
    g.owner = g_other_sid;
    assert(comma_point_private_dir("C:\\Users\\other\\computer-use") == 0);
    assert(g.set_sec_calls == 0);
    assert_no_leaks();

    /* 7. CreateDirectoryW access-denied failure fails closed. */
    mock_reset();
    g.fail_create_dir_err = (int)ERROR_ACCESS_DENIED;
    assert(comma_point_private_dir("C:\\") == 0);
    assert_no_leaks();

    /* 8. SetSecurityInfo failure or unverified post-state fails closed. */
    mock_reset();
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_DIRECTORY;
    g.sd_control = SE_DACL_PRESENT;
    g.fail_set_sec = 1;
    assert(comma_point_private_dir("C:\\Users\\lin\\computer-use") == 0);
    assert_no_leaks();

    mock_reset();
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_DIRECTORY;
    g.sd_control = SE_DACL_PRESENT;
    g.force_reopen_loose_after_set = 1;
    assert(comma_point_private_dir("C:\\Users\\lin\\computer-use") == 0);
    assert_no_leaks();

    /* 9. comma_point_harden_file tightens loose owner regular file and rejects bad targets. */
    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.sd_control = SE_DACL_PRESENT;
    add_ace(ACCESS_ALLOWED_ACE_TYPE, INHERITED_ACE, FILE_READ_DATA, g_everyone_sid);
    assert(comma_point_harden_file("C:\\Users\\lin\\computer-use\\point-to-ask-bridge.json") == 1);
    assert(g.set_sec_calls == 1);
    assert(comma_point_mode("C:\\Users\\lin\\computer-use\\point-to-ask-bridge.json", 0) == 0600);
    assert_no_leaks();

    mock_reset();
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_REPARSE_POINT;
    assert(comma_point_harden_file("C:\\Users\\lin\\symlink.json") == 0);
    assert(g.set_sec_calls == 0);
    assert_no_leaks();

    mock_reset();
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_DIRECTORY;
    assert(comma_point_harden_file("C:\\Users\\lin\\dir") == 0);
    assert_no_leaks();

    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.owner = g_other_sid;
    assert(comma_point_harden_file("C:\\Users\\other\\pairing.json") == 0);
    assert(g.set_sec_calls == 0);
    assert_no_leaks();

    /* 10. comma_point_mode rejects socket==1 on Windows (named pipes are validated by comma_tls). */
    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    assert(comma_point_mode("\\\\.\\pipe\\comma-pta-abc", 1) == -1);
    assert_no_leaks();

    /* 11. comma_point_mode accepts owner-only protected disk file with FILE_ALL_ACCESS or RW mask. */
    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == 0600);
    g.dacl.Aces[0].Mask = FILE_READ_DATA | FILE_WRITE_DATA;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == 0600);
    assert_no_leaks();

    /* 12. comma_point_mode rejects reparse point, directory, pipe/non-disk, foreign owner. */
    mock_reset();
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_REPARSE_POINT;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    g.attrs = FILE_ATTRIBUTE_DIRECTORY;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    g.attrs = 0;
    g.file_type = FILE_TYPE_PIPE;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    g.file_type = FILE_TYPE_DISK;
    g.owner = g_other_sid;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    assert_no_leaks();

    /* 13. comma_point_mode rejects NULL DACL, unprotected DACL, defaulted DACL, empty DACL. */
    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.has_dacl = 0;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    g.has_dacl = 1;
    g.sd_control = SE_DACL_PRESENT;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    g.sd_control = SE_DACL_PRESENT | SE_DACL_PROTECTED | SE_DACL_DEFAULTED;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    g.sd_control = SE_DACL_PRESENT | SE_DACL_PROTECTED;
    g.dacl.AceCount = 0;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    assert_no_leaks();

    /* 14. comma_point_mode rejects Everyone/other SID, inherited ACE, deny ACE, object ACE, inherit-only ACE. */
    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    add_ace(ACCESS_ALLOWED_ACE_TYPE, 0, FILE_READ_DATA, g_everyone_sid);
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);

    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.dacl.Aces[0].Header.AceFlags = INHERITED_ACE;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);

    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    add_ace(ACCESS_DENIED_ACE_TYPE, 0, FILE_READ_DATA, g_other_sid);
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);

    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    add_ace(ACCESS_ALLOWED_OBJECT_ACE_TYPE, 0, FILE_ALL_ACCESS, g_self_sid);
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);

    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.dacl.Aces[0].Header.AceFlags = INHERIT_ONLY_ACE;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);

    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.dacl.Aces[0].Mask = FILE_READ_DATA;
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    assert_no_leaks();

    /* 15. Token query failure fails closed. */
    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.fail_open_token = 1;
    assert(comma_point_private_dir("C:\\Users\\lin\\computer-use") == 0);
    assert(comma_point_harden_file("C:\\Users\\lin\\pairing.json") == 0);
    assert(comma_point_mode("C:\\Users\\lin\\pairing.json", 0) == -1);
    assert_no_leaks();

    /* 16. Extended-length \\?\ and \\?\UNC\ prefixes applied for >=248-char absolute paths, never double-prefixed. */
    mock_reset();
    char long_drive[512];
    strcpy(long_drive, "C:/Users/lin/");
    for (int i = 0; i < 20; i++) strcat(long_drive, "nested_segment/");
    strcat(long_drive, "computer-use");
    assert(strlen(long_drive) >= 260);
    assert(comma_point_private_dir(long_drive) == 1);
    assert(strncmp(g.last_path_utf8, "\\\\?\\C:\\Users\\lin\\", 17) == 0);
    assert(strchr(g.last_path_utf8, '/') == NULL);
    assert_no_leaks();

    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    char long_unc[512];
    strcpy(long_unc, "\\\\fileserver\\share\\");
    for (int i = 0; i < 20; i++) strcat(long_unc, "nested_segment/");
    strcat(long_unc, "point-to-ask-bridge.json");
    assert(strlen(long_unc) >= 260);
    assert(comma_point_mode(long_unc, 0) == 0600);
    assert(strncmp(g.last_path_utf8, "\\\\?\\UNC\\fileserver\\share\\", 25) == 0);
    assert(strchr(g.last_path_utf8, '/') == NULL);
    assert_no_leaks();

    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    char already_ext[512];
    strcpy(already_ext, "\\\\?\\C:\\Users\\lin\\");
    for (int i = 0; i < 20; i++) strcat(already_ext, "nested_segment\\");
    strcat(already_ext, "point-to-ask-bridge.json");
    assert(comma_point_mode(already_ext, 0) == 0600);
    assert(strncmp(g.last_path_utf8, "\\\\?\\C:\\", 7) == 0);
    assert(strncmp(g.last_path_utf8, "\\\\?\\\\\\?\\", 8) != 0);
    assert_no_leaks();

    /* 17. Elevated UAC owner semantics (BUILTIN\Administrators owner):
     * (a) BUILTIN\Administrators owner + protected current-user-only DACL -> PASS;
     * (b) BUILTIN\Administrators owner + non-current-user-only DACL -> FAIL;
     * (c) Other non-admin user owner + protected current-user-only DACL -> FAIL. */
    /* (a) New directory created under elevated token (owner defaults to Administrators) with protected self-only DACL passes. */
    mock_reset();
    g.create_dir_owner = g_admin_sid;
    assert(comma_point_private_dir("C:\\Users\\runneradmin\\AppData\\Roaming\\Comma\\computer-use") == 1);
    assert(g.create_dir_calls == 1);
    assert(g.create_dir_saw_protected_owner_sd == 1);
    assert(g.set_sec_calls == 0);
    assert_no_leaks();

    /* (a) Existing file owned by BUILTIN\Administrators with protected self-only DACL passes harden + mode 0600. */
    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.owner = g_admin_sid;
    assert(comma_point_harden_file("C:\\Users\\runneradmin\\pairing.json") == 1);
    assert(g.set_sec_calls == 0);
    assert(comma_point_mode("C:\\Users\\runneradmin\\pairing.json", 0) == 0600);
    assert_no_leaks();

    /* (b) BUILTIN\Administrators owner with non-current-user-only DACL fails mode check and fails closed if re-ACL cannot tighten. */
    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.owner = g_admin_sid;
    add_ace(ACCESS_ALLOWED_ACE_TYPE, 0, FILE_ALL_ACCESS, g_admin_sid);
    assert(comma_point_mode("C:\\Users\\runneradmin\\pairing.json", 0) == -1);
    g.fail_set_sec = 1;
    assert(comma_point_harden_file("C:\\Users\\runneradmin\\pairing.json") == 0);
    assert_no_leaks();

    mock_reset();
    g.exists = 1;
    g.attrs = 0;
    g.owner = g_admin_sid;
    add_ace(ACCESS_ALLOWED_ACE_TYPE, 0, FILE_READ_DATA, g_everyone_sid);
    assert(comma_point_mode("C:\\Users\\runneradmin\\pairing.json", 0) == -1);
    g.dacl.AceCount = 1;
    g.sd_control = SE_DACL_PRESENT; /* unprotected DACL */
    assert(comma_point_mode("C:\\Users\\runneradmin\\pairing.json", 0) == -1);
    assert_no_leaks();

    /* (c) Other non-admin user SID as owner fails closed even when DACL is protected current-user-only. */
    mock_reset();
    g.exists = 1;
    g.attrs = FILE_ATTRIBUTE_DIRECTORY;
    g.owner = g_other_sid;
    assert(comma_point_private_dir("C:\\Users\\other\\computer-use") == 0);
    assert(g.set_sec_calls == 0);
    g.attrs = 0;
    assert(comma_point_harden_file("C:\\Users\\other\\pairing.json") == 0);
    assert(g.set_sec_calls == 0);
    assert(comma_point_mode("C:\\Users\\other\\pairing.json", 0) == -1);
    assert_no_leaks();

    puts("point_ipc_win_test: all 17 suites passed");
    return 0;
}

#endif
