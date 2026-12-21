// One writer (desktop UI), interrupted or observed by a crashing thread.
// Publish complete rows only. Never wait for the writer inside a handler.
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif
#include <stdint.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <dbghelp.h>

typedef volatile LONG DiagWord;
typedef volatile unsigned char DiagByte;
static unsigned diag_load(DiagWord *word) {
    return (unsigned)InterlockedCompareExchange(word, 0, 0);
}
static unsigned diag_exchange(DiagWord *word, unsigned value) {
    return (unsigned)InterlockedExchange(word, (LONG)value);
}
#define diag_store(word, value) ((void)diag_exchange((word), (value)))
#else
#include <stdatomic.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>

_Static_assert(ATOMIC_CHAR_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2,
               "fatal signal paths require lock-free atomics");
typedef atomic_uint DiagWord;
typedef atomic_uchar DiagByte;
#define diag_load atomic_load
#define diag_store atomic_store
#define diag_exchange atomic_exchange
#endif

static DiagByte rows[32][64];
static DiagWord count, active, handling, writing;
static char version[64], commit[64], channel[64];

static void clean(char out[64], const char *s) {
    unsigned n = 0;
    while (s && *s && n < 63) {
        unsigned char c = *s++;
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '_' || c == '.' ||
            c == ':' || c == '/' || c == '-') out[n++] = c;
    }
    out[n] = 0;
}

void comma_crash_breadcrumb(const char *tag) {
    if (!diag_load(&active)) return;
    char text[64];
    clean(text, tag);
    if (!text[0]) return;
    unsigned n = diag_load(&count);
    DiagByte *row = rows[n % 32];
    diag_store(&writing, 1);
    for (unsigned i = 1; ; ++i) {
        row[i] = (unsigned char)text[i];
        if (!text[i]) break;
    }
    row[0] = (unsigned char)text[0];
#ifdef _WIN32
    MemoryBarrier();
#endif
    diag_store(&count, n + 1);
    diag_store(&writing, 0);
}

// Fixed-size summary, also used by the non-fatal test snapshot.
typedef struct { char data[4096]; unsigned len; } Buffer;
static void put(Buffer *b, char c) {
    if (b->len < sizeof b->data - 1) b->data[b->len++] = c;
}
static void add(Buffer *b, const char *s) {
    while (*s) put(b, *s++);
}
static void number(Buffer *b, uint64_t value, unsigned base) {
    char digits[20];
    unsigned n = 0;
    do {
        digits[n++] = "0123456789abcdef"[value % base];
        value /= base;
    } while (value);
    while (n) put(b, digits[--n]);
}
static void stem(Buffer *b, uint64_t epoch, unsigned pid) {
    add(b, "/crash-"); number(b, epoch, 10); put(b, '-'); number(b, pid, 10);
}
static void header(Buffer *b, uint64_t epoch, unsigned pid) {
    add(b, "epoch="); number(b, epoch, 10);
    add(b, "\npid="); number(b, pid, 10);
    add(b, "\nversion="); add(b, version);
    add(b, "\ncommit="); add(b, commit);
    add(b, "\nchannel="); add(b, channel);
}
static void trail(Buffer *b) {
    add(b, "\nbreadcrumbs:\n");
    unsigned end = diag_load(&count);
    for (unsigned i = end > 32 ? end - 32 : 0; i < end; ++i) {
        DiagByte *row = rows[i % 32];
        unsigned start = b->len;
        for (unsigned j = 0; j < 63; ++j) {
            char c = (char)row[j];
            if (!c) break;
            put(b, c);
        }
        // The interrupted writer may be replacing the oldest row.
        if (i % 32 == end % 32 && (diag_load(&writing) || diag_load(&count) != end)) {
            b->len = start;
            continue;
        }
        if (diag_load(&count) != end) { b->len = start; break; }
        if (b->len != start) put(b, '\n');
    }
    b->data[b->len] = 0;
}
int comma_crash_snapshot(char *out, int cap) {
    if (!out || !diag_load(&active)) return 0;
    Buffer b;
    b.len = 0;
    header(&b, 0, 0);
    trail(&b);
    if (cap <= (int)b.len) return 0;
    memcpy(out, b.data, b.len + 1);
    return (int)b.len;
}

#ifndef _WIN32
static char directory[1024];
static const int fatal[] = { SIGSEGV, SIGABRT, SIGBUS, SIGFPE, SIGILL };
static struct sigaction previous[5];

static void report_signal(int sig) {
    if (diag_load(&active) && !diag_exchange(&handling, 1)) {
        time_t now = time(NULL);
        uint64_t epoch = now > 0 ? (uint64_t)now : 0;
        pid_t p = getpid();
        unsigned pid = p > 0 ? (unsigned)p : 0;
        static Buffer b;
        b.len = 0;
        add(&b, directory);
        stem(&b, epoch, pid);
        add(&b, ".txt");
        b.data[b.len] = 0;
        int fd = open(b.data, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        if (fd >= 0) {
            b.len = 0;
            header(&b, epoch, pid);
            add(&b, "\nsignal="); number(&b, sig, 10);
            trail(&b);
            unsigned off = 0;
            while (off < b.len) {
                ssize_t n = write(fd, b.data + off, b.len - off);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) break;
                off += (unsigned)n;
            }
            close(fd);
        }
    }
    // Some systems exempt SIGILL from SA_RESETHAND.
    signal(sig, SIG_DFL);
    raise(sig);
    _exit(128 + sig);
}
static int prepare(const char *dir) {
    if (strlen(dir) + 48 >= sizeof directory || access(dir, W_OK | X_OK)) return 0;
    strcpy(directory, dir);
    struct sigaction sa = {0};
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESETHAND | SA_NODEFER;
    sa.sa_handler = report_signal;
    for (int i = 0; i < 5; ++i) {
        if (sigaction(fatal[i], &sa, &previous[i])) {
            while (i > 0) { --i; sigaction(fatal[i], &previous[i], NULL); }
            return 0;
        }
    }
    return 1;
}
static void restore(void) {
    for (int i = 0; i < 5; ++i) sigaction(fatal[i], &previous[i], NULL);
}
#else
static WCHAR path[MAX_PATH], module_path[MAX_PATH];
static int prefix;
static LPTOP_LEVEL_EXCEPTION_FILTER previous;
typedef BOOL (WINAPI *DumpFn)(HANDLE, DWORD, HANDLE, MINIDUMP_TYPE,
    PMINIDUMP_EXCEPTION_INFORMATION, PMINIDUMP_USER_STREAM_INFORMATION,
    PMINIDUMP_CALLBACK_INFORMATION);

static HANDLE create_report(unsigned end, const WCHAR *suffix) {
    lstrcpyW(path + end, suffix);
    return CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
}
static LONG WINAPI report_exception(EXCEPTION_POINTERS *ep) {
    if (!diag_load(&active) || !ep || !ep->ExceptionRecord || diag_exchange(&handling, 1))
        return EXCEPTION_CONTINUE_SEARCH;
    FILETIME ft;
    GetSystemTimeAsFileTime(&ft);
    uint64_t ticks_s = (((uint64_t)ft.dwHighDateTime << 32) | ft.dwLowDateTime) / 10000000ULL;
    uint64_t epoch = ticks_s >= 11644473600ULL ? ticks_s - 11644473600ULL : 0;
    DWORD pid = GetCurrentProcessId(), tid = GetCurrentThreadId();
    static Buffer b;
    b.len = 0;
    stem(&b, epoch, pid);
    unsigned end = prefix;
    for (unsigned i = 0; i < b.len; ++i) path[end++] = i ? b.data[i] : L'\\';
    HANDLE f = create_report(end, L".txt");
    if (f != INVALID_HANDLE_VALUE) {
        b.len = 0;
        header(&b, epoch, pid);
        add(&b, "\nthread="); number(&b, tid, 10);
        add(&b, "\nexception=0x"); number(&b, ep->ExceptionRecord->ExceptionCode, 16);
        void *pc = ep->ExceptionRecord->ExceptionAddress;
        add(&b, "\naddress=0x"); number(&b, (uintptr_t)pc, 16);
        HMODULE mod;
        add(&b, "\nmodule=");
        if (GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                               GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCWSTR)pc, &mod)) {
            DWORD len = GetModuleFileNameW(mod, module_path, MAX_PATH);
            if (len && len < MAX_PATH) {
                DWORD start = len;
                while (start && module_path[start-1] != L'\\' && module_path[start-1] != L'/') --start;
                int rem = (int)(sizeof(b.data) - 1 - b.len);
                int conv = WideCharToMultiByte(CP_UTF8, 0, module_path + start, (int)(len - start),
                                               b.data + b.len, rem, NULL, NULL);
                if (conv > 0 && conv <= rem) b.len += (unsigned)conv;
                else add(&b, "unknown");
            } else add(&b, "unknown");
            add(&b, "\nrva=0x"); number(&b, (uintptr_t)pc - (uintptr_t)mod, 16);
        } else add(&b, "unknown\nrva=unknown");
        trail(&b);
        DWORD written;
        WriteFile(f, b.data, b.len, &written, NULL);
        CloseHandle(f);
    }
    HMODULE lib = LoadLibraryExW(L"dbghelp.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    DumpFn dump = lib ? (DumpFn)GetProcAddress(lib, "MiniDumpWriteDump") : NULL;
    if (dump) {
        f = create_report(end, L".dmp");
        if (f != INVALID_HANDLE_VALUE) {
            MINIDUMP_EXCEPTION_INFORMATION info = {tid, ep, FALSE};
            BOOL ok = dump(GetCurrentProcess(), pid, f, MiniDumpNormal, &info, NULL, NULL);
            CloseHandle(f);
            if (!ok) DeleteFileW(path);
        }
    }
    return EXCEPTION_CONTINUE_SEARCH;
}
static int prepare(const char *dir) {
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, dir, -1, path, MAX_PATH - 48);
    if (!n) return 0;
    HANDLE h = CreateFileW(path, FILE_ADD_FILE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    CloseHandle(h);
    prefix = n - 1;
    previous = SetUnhandledExceptionFilter(report_exception);
    return 1;
}
static void restore(void) { SetUnhandledExceptionFilter(previous); }
#endif

int comma_crash_install(const char *dir, const char *v, const char *rev, const char *ch) {
    if (!dir || !*dir || diag_load(&active)) return 0;
    clean(version, v);
    clean(commit, rev);
    clean(channel, ch);
    diag_store(&count, 0);
    diag_store(&handling, 0);
    diag_store(&writing, 0);
    if (!prepare(dir)) return 0;
    diag_store(&active, 1);
    return 1;
}
void comma_crash_uninstall(void) {
    if (diag_exchange(&active, 0)) restore();
}
