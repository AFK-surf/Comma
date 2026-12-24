// Lightweight cross-platform machine probe for GET /host.
// Reads real kernel counters with no subprocesses and fills caller-owned buffers.
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef PSAPI_VERSION
#define PSAPI_VERSION 2
#endif
#include <windows.h>
#include <psapi.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#else
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <sys/utsname.h>
#include <unistd.h>
#if defined(__linux__)
#include <sched.h>
#endif
#ifdef __APPLE__
#include <mach/mach.h>
#include <sys/sysctl.h>
#endif
#endif

static int64_t clamp_i64(uint64_t v) {
    return v > (uint64_t)INT64_MAX ? INT64_MAX : (int64_t)v;
}

static void copy_str(char *dst, int cap, const char *src) {
    if (!dst || cap <= 0) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t n = strlen(src);
    if (n >= (size_t)cap) n = (size_t)cap - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void trim_ascii(char *s) {
    size_t len = strlen(s);
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' || s[len - 1] == '\r' || s[len - 1] == '\n')) {
        s[--len] = '\0';
    }
    size_t start = 0;
    while (s[start] == ' ' || s[start] == '\t' || s[start] == '\r' || s[start] == '\n') {
        start++;
    }
    if (start > 0) {
        memmove(s, s + start, len - start + 1);
    }
}

static void strip_dot_local(char *s) {
    size_t len = strlen(s);
    const char suffix[] = ".local";
    const size_t slen = sizeof(suffix) - 1;
    if (len >= slen && strcmp(s + len - slen, suffix) == 0) {
        s[len - slen] = '\0';
    }
}

static const char *probe_arch(void) {
#if defined(_M_X64) || defined(__x86_64__) || defined(__amd64__)
    return "x64";
#elif defined(_M_ARM64) || defined(__aarch64__) || defined(__arm64__)
    return "arm64";
#elif defined(_M_IX86) || defined(__i386__)
    return "ia32";
#elif defined(_M_ARM) || defined(__arm__)
    return "arm";
#else
    return "unknown";
#endif
}

#ifdef _WIN32
static uint64_t filetime_u64(const FILETIME *ft) {
    return ((uint64_t)ft->dwHighDateTime << 32) | (uint64_t)ft->dwLowDateTime;
}

static void utf16_to_utf8_buf(const wchar_t *src, char *dst, int cap) {
    if (!dst || cap <= 0) return;
    dst[0] = '\0';
    if (!src || !src[0]) return;
    int written = WideCharToMultiByte(CP_UTF8, 0, src, -1, dst, cap, NULL, NULL);
    if (written <= 0) {
        dst[0] = '\0';
    } else {
        dst[cap - 1] = '\0';
    }
}

static void probe_win_os(char *os_buf, int os_cap) {
    typedef LONG(WINAPI * RtlGetVersionFn)(POSVERSIONINFOW);
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    if (ntdll) {
        FARPROC proc = GetProcAddress(ntdll, "RtlGetVersion");
        if (proc) {
            RtlGetVersionFn fn = NULL;
            memcpy(&fn, &proc, sizeof(fn));
            OSVERSIONINFOW info;
            memset(&info, 0, sizeof(info));
            info.dwOSVersionInfoSize = sizeof(info);
            if (fn(&info) == 0) {
                snprintf(os_buf, (size_t)os_cap, "Windows %lu.%lu.%lu",
                         (unsigned long)info.dwMajorVersion,
                         (unsigned long)info.dwMinorVersion,
                         (unsigned long)info.dwBuildNumber);
                return;
            }
        }
    }
    copy_str(os_buf, os_cap, "Windows");
}

static void probe_win_cpu_model(char *model_buf, int model_cap) {
    HKEY key = NULL;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE,
                      L"HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0",
                      0, KEY_READ, &key) != ERROR_SUCCESS) {
        copy_str(model_buf, model_cap, "");
        return;
    }
    wchar_t wbuf[256];
    DWORD type = 0;
    DWORD bytes = (DWORD)(sizeof(wbuf) - sizeof(wchar_t));
    LONG rc = RegQueryValueExW(key, L"ProcessorNameString", NULL, &type, (LPBYTE)wbuf, &bytes);
    RegCloseKey(key);
    if (rc != ERROR_SUCCESS || (type != REG_SZ && type != REG_EXPAND_SZ)) {
        copy_str(model_buf, model_cap, "");
        return;
    }
    wbuf[bytes / sizeof(wchar_t)] = L'\0';
    utf16_to_utf8_buf(wbuf, model_buf, model_cap);
    trim_ascii(model_buf);
}

static void probe_win_disk(const char *data_dir, int64_t *total_out, int64_t *free_out) {
    *total_out = 0;
    *free_out = 0;
    if (!data_dir || !data_dir[0]) return;
    int wlen = MultiByteToWideChar(CP_UTF8, 0, data_dir, -1, NULL, 0);
    if (wlen <= 0) return;
    wchar_t *wpath = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
    if (!wpath) return;
    if (MultiByteToWideChar(CP_UTF8, 0, data_dir, -1, wpath, wlen) > 0) {
        ULARGE_INTEGER avail, total;
        avail.QuadPart = 0;
        total.QuadPart = 0;
        if (GetDiskFreeSpaceExW(wpath, &avail, &total, NULL)) {
            *total_out = clamp_i64(total.QuadPart);
            *free_out = clamp_i64(avail.QuadPart);
        }
    }
    free(wpath);
}

static int64_t probe_win_epoch_ms(void) {
    FILETIME now_ft;
    GetSystemTimeAsFileTime(&now_ft);
    uint64_t ms100 = filetime_u64(&now_ft) / 10000ULL;
    const uint64_t epoch_diff_ms = 11644473600000ULL;
    return ms100 >= epoch_diff_ms ? clamp_i64(ms100 - epoch_diff_ms) : 0;
}

static int probe_win_cpu_ticks(int64_t *busy_out, int64_t *total_out) {
    FILETIME idle_ft, kernel_ft, user_ft;
    if (!GetSystemTimes(&idle_ft, &kernel_ft, &user_ft)) return 0;
    uint64_t idle = filetime_u64(&idle_ft);
    uint64_t kernel = filetime_u64(&kernel_ft);
    uint64_t user = filetime_u64(&user_ft);
    uint64_t busy = (kernel >= idle ? kernel - idle : 0) + user;
    uint64_t total = kernel + user;
    *busy_out = clamp_i64(busy);
    *total_out = clamp_i64(total);
    return 1;
}

/* Lightweight CPU-only tick probe: never queries disk, memory, or registry. */
int station_cpu_ticks_probe(int64_t *ints_out) {
    if (!ints_out) return 0;
    memset(ints_out, 0, 4 * sizeof(int64_t));
    ints_out[0] = probe_win_epoch_ms();
    if (probe_win_cpu_ticks(&ints_out[2], &ints_out[3])) {
        ints_out[1] = 1;
    }
    return 1;
}

int station_host_probe(
    const char *data_dir,
    int64_t *ints_out,
    char *hostname_buf, int hostname_cap,
    char *os_buf, int os_cap,
    char *arch_buf, int arch_cap,
    char *model_buf, int model_cap
) {
    if (!ints_out) return 0;
    memset(ints_out, 0, 13 * sizeof(int64_t));

    wchar_t whost[256];
    DWORD hlen = (DWORD)(sizeof(whost) / sizeof(whost[0]));
    if (GetComputerNameExW(ComputerNameDnsHostname, whost, &hlen) ||
        (hlen = (DWORD)(sizeof(whost) / sizeof(whost[0])), GetComputerNameW(whost, &hlen))) {
        utf16_to_utf8_buf(whost, hostname_buf, hostname_cap);
        strip_dot_local(hostname_buf);
    } else {
        copy_str(hostname_buf, hostname_cap, "");
    }

    probe_win_os(os_buf, os_cap);
    copy_str(arch_buf, arch_cap, probe_arch());
    probe_win_cpu_model(model_buf, model_cap);

    SYSTEM_INFO si;
    GetSystemInfo(&si);
    int64_t cpus = si.dwNumberOfProcessors > 0 ? (int64_t)si.dwNumberOfProcessors : 1;
    ints_out[0] = cpus;
    ints_out[1] = 0; /* load average is 0 on Windows */
    ints_out[2] = clamp_i64(GetTickCount64() / 1000ULL);

    MEMORYSTATUSEX ms;
    memset(&ms, 0, sizeof(ms));
    ms.dwLength = sizeof(ms);
    if (GlobalMemoryStatusEx(&ms)) {
        uint64_t used = ms.ullTotalPhys >= ms.ullAvailPhys ? ms.ullTotalPhys - ms.ullAvailPhys : 0;
        ints_out[3] = clamp_i64(ms.ullTotalPhys);
        ints_out[4] = clamp_i64(used);
    }
    ints_out[5] = -1; /* swapUsedBytes: null on Windows */

    probe_win_disk(data_dir, &ints_out[6], &ints_out[7]);

    PROCESS_MEMORY_COUNTERS pmc;
    memset(&pmc, 0, sizeof(pmc));
    pmc.cb = sizeof(pmc);
    if (K32GetProcessMemoryInfo(GetCurrentProcess(), &pmc, sizeof(pmc))) {
        ints_out[8] = clamp_i64((uint64_t)pmc.WorkingSetSize);
    }

    ints_out[9] = probe_win_epoch_ms();
    if (probe_win_cpu_ticks(&ints_out[11], &ints_out[12])) {
        ints_out[10] = 1;
    }
    return 1;
}
#else
static uint64_t parse_u64_prefix(const char *s) {
    while (*s == ' ' || *s == '\t') s++;
    uint64_t v = 0;
    while (*s >= '0' && *s <= '9') {
        uint64_t d = (uint64_t)(*s - '0');
        if (v > (UINT64_MAX - d) / 10ULL) return UINT64_MAX;
        v = v * 10ULL + d;
        s++;
    }
    return v;
}

static size_t read_proc_file(const char *path, char *buf, size_t cap) {
    if (cap == 0) return 0;
    FILE *fp = fopen(path, "r");
    if (!fp) {
        buf[0] = '\0';
        return 0;
    }
    size_t total = 0;
    while (total + 1 < cap) {
        size_t n = fread(buf + total, 1, cap - 1 - total, fp);
        if (n == 0) break;
        total += n;
    }
    fclose(fp);
    buf[total] = '\0';
    return total;
}

#ifndef __APPLE__
static uint64_t proc_kv_kb(const char *text, const char *key) {
    size_t klen = strlen(key);
    const char *p = text;
    while (*p) {
        const char *eol = strchr(p, '\n');
        size_t llen = eol ? (size_t)(eol - p) : strlen(p);
        if (llen > klen && strncmp(p, key, klen) == 0 && p[klen] == ':') {
            return parse_u64_prefix(p + klen + 1);
        }
        if (!eol) break;
        p = eol + 1;
    }
    return 0;
}

static void probe_linux_cpu_model(char *model_buf, int model_cap) {
    copy_str(model_buf, model_cap, "");
    FILE *fp = fopen("/proc/cpuinfo", "r");
    if (!fp) return;
    char line[512];
    while (fgets(line, sizeof(line), fp)) {
        if (strncmp(line, "model name", 10) == 0) {
            char *colon = strchr(line + 10, ':');
            if (colon) {
                copy_str(model_buf, model_cap, colon + 1);
                trim_ascii(model_buf);
                break;
            }
        }
    }
    fclose(fp);
}

static int probe_linux_cpu_ticks(int64_t *busy_out, int64_t *total_out) {
    char buf[1024];
    if (!read_proc_file("/proc/stat", buf, sizeof(buf))) return 0;
    const char *line = buf;
    if (strncmp(line, "cpu ", 4) != 0) return 0;
    const char *p = line + 4;
    uint64_t vals[8];
    int count = 0;
    while (count < 8 && *p && *p != '\n') {
        while (*p == ' ' || *p == '\t') p++;
        if (*p < '0' || *p > '9') break;
        uint64_t v = 0;
        while (*p >= '0' && *p <= '9') {
            uint64_t d = (uint64_t)(*p - '0');
            if (v <= (UINT64_MAX - d) / 10ULL) v = v * 10ULL + d;
            p++;
        }
        vals[count++] = v;
    }
    if (count < 4) return 0;
    uint64_t total = 0;
    for (int i = 0; i < count; i++) total += vals[i];
    uint64_t idle = vals[3] + (count >= 5 ? vals[4] : 0);
    uint64_t busy = total >= idle ? total - idle : 0;
    *busy_out = clamp_i64(busy);
    *total_out = clamp_i64(total);
    return 1;
}
#endif

static int64_t now_epoch_ms(void) {
    struct timeval tv;
    if (gettimeofday(&tv, NULL) != 0) return 0;
    return (int64_t)tv.tv_sec * 1000LL + (int64_t)(tv.tv_usec / 1000);
}

#ifdef __APPLE__
static int probe_darwin_cpu_ticks(int64_t *busy_out, int64_t *total_out) {
    mach_port_t host_port = mach_host_self();
    host_cpu_load_info_data_t cpu;
    mach_msg_type_number_t cpu_count = HOST_CPU_LOAD_INFO_COUNT;
    int ok = 0;
    if (host_statistics(host_port, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &cpu_count) == KERN_SUCCESS) {
        uint64_t user = cpu.cpu_ticks[CPU_STATE_USER];
        uint64_t sys = cpu.cpu_ticks[CPU_STATE_SYSTEM];
        uint64_t nice = cpu.cpu_ticks[CPU_STATE_NICE];
        uint64_t idle = cpu.cpu_ticks[CPU_STATE_IDLE];
        uint64_t busy = user + sys + nice;
        *busy_out = clamp_i64(busy);
        *total_out = clamp_i64(busy + idle);
        ok = 1;
    }
    mach_port_deallocate(mach_task_self(), host_port);
    return ok;
}
#endif

/* Lightweight CPU-only tick probe: never queries disk (statvfs) or memory. */
int station_cpu_ticks_probe(int64_t *ints_out) {
    if (!ints_out) return 0;
    memset(ints_out, 0, 4 * sizeof(int64_t));
    ints_out[0] = now_epoch_ms();
#ifdef __APPLE__
    if (probe_darwin_cpu_ticks(&ints_out[2], &ints_out[3])) {
        ints_out[1] = 1;
    }
#else
    if (probe_linux_cpu_ticks(&ints_out[2], &ints_out[3])) {
        ints_out[1] = 1;
    }
#endif
    return 1;
}

int station_host_probe(
    const char *data_dir,
    int64_t *ints_out,
    char *hostname_buf, int hostname_cap,
    char *os_buf, int os_cap,
    char *arch_buf, int arch_cap,
    char *model_buf, int model_cap
) {
    if (!ints_out) return 0;
    memset(ints_out, 0, 13 * sizeof(int64_t));

    if (hostname_buf && hostname_cap > 0) {
        if (gethostname(hostname_buf, (size_t)hostname_cap - 1) == 0) {
            hostname_buf[hostname_cap - 1] = '\0';
            strip_dot_local(hostname_buf);
        } else {
            hostname_buf[0] = '\0';
        }
    }
    copy_str(arch_buf, arch_cap, probe_arch());

    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
#if defined(__linux__)
    cpu_set_t set;
    CPU_ZERO(&set);
    if (sched_getaffinity(0, sizeof(set), &set) == 0) {
        int count = CPU_COUNT(&set);
        if (count >= 1) ncpu = (long)count;
    }
#endif
    int64_t cpus = ncpu >= 1 ? (int64_t)ncpu : 1;
    ints_out[0] = cpus;

    double loads[1];
    if (getloadavg(loads, 1) == 1 && loads[0] >= 0.0) {
        ints_out[1] = clamp_i64((uint64_t)llround((loads[0] / (double)cpus) * 100.0));
    } else {
        ints_out[1] = 0;
    }

    ints_out[5] = -1;
#ifdef __APPLE__
    char prod[64];
    size_t plen = sizeof(prod);
    if (sysctlbyname("kern.osproductversion", prod, &plen, NULL, 0) == 0 && prod[0]) {
        prod[sizeof(prod) - 1] = '\0';
        snprintf(os_buf, (size_t)os_cap, "macOS %s", prod);
    } else {
        struct utsname u;
        if (uname(&u) == 0) {
            snprintf(os_buf, (size_t)os_cap, "macOS (Darwin %s)", u.release);
        } else {
            copy_str(os_buf, os_cap, "macOS");
        }
    }

    size_t mlen = model_cap > 0 ? (size_t)model_cap - 1 : 0;
    if (mlen > 0 && sysctlbyname("machdep.cpu.brand_string", model_buf, &mlen, NULL, 0) == 0) {
        model_buf[model_cap - 1] = '\0';
        trim_ascii(model_buf);
    } else {
        copy_str(model_buf, model_cap, "");
    }

    struct timeval boottime;
    size_t blen = sizeof(boottime);
    int64_t now_ms = now_epoch_ms();
    if (sysctlbyname("kern.boottime", &boottime, &blen, NULL, 0) == 0 && now_ms > 0) {
        int64_t now_sec = now_ms / 1000LL;
        ints_out[2] = now_sec >= (int64_t)boottime.tv_sec ? now_sec - (int64_t)boottime.tv_sec : 0;
    }

    uint64_t total_mem = 0;
    size_t tlen = sizeof(total_mem);
    if (sysctlbyname("hw.memsize", &total_mem, &tlen, NULL, 0) == 0) {
        ints_out[3] = clamp_i64(total_mem);
    }

    mach_port_t host_port = mach_host_self();
    vm_size_t page_size = 0;
    vm_statistics64_data_t vm;
    mach_msg_type_number_t vm_count = HOST_VM_INFO64_COUNT;
    if (host_page_size(host_port, &page_size) == KERN_SUCCESS &&
        host_statistics64(host_port, HOST_VM_INFO64, (host_info64_t)&vm, &vm_count) == KERN_SUCCESS) {
        uint64_t app = vm.internal_page_count >= vm.purgeable_count ? vm.internal_page_count - vm.purgeable_count : 0;
        uint64_t used = (app + vm.wire_count + vm.compressor_page_count) * (uint64_t)page_size;
        if (total_mem > 0 && used > total_mem) used = total_mem;
        ints_out[4] = clamp_i64(used);
    }

    struct xsw_usage xsw;
    size_t xlen = sizeof(xsw);
    if (sysctlbyname("vm.swapusage", &xsw, &xlen, NULL, 0) == 0) {
        ints_out[5] = clamp_i64((uint64_t)xsw.xsu_used);
    }

    mach_port_deallocate(mach_task_self(), host_port);
    if (probe_darwin_cpu_ticks(&ints_out[11], &ints_out[12])) {
        ints_out[10] = 1;
    }
    mach_task_basic_info_data_t task;
    mach_msg_type_number_t task_count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&task, &task_count) == KERN_SUCCESS) {
        ints_out[8] = clamp_i64((uint64_t)task.resident_size);
    }
    ints_out[9] = now_ms;
#else
    struct utsname u;
    if (uname(&u) == 0) {
        snprintf(os_buf, (size_t)os_cap, "%s %s", u.sysname, u.release);
    } else {
        copy_str(os_buf, os_cap, "Linux");
    }

    probe_linux_cpu_model(model_buf, model_cap);

    char uptime_buf[128];
    if (read_proc_file("/proc/uptime", uptime_buf, sizeof(uptime_buf))) {
        char *end = NULL;
        double secs = strtod(uptime_buf, &end);
        if (end != uptime_buf && secs >= 0.0) {
            ints_out[2] = clamp_i64((uint64_t)llround(secs));
        }
    }

    char meminfo[8192];
    if (read_proc_file("/proc/meminfo", meminfo, sizeof(meminfo))) {
        uint64_t mem_total = proc_kv_kb(meminfo, "MemTotal") * 1024ULL;
        uint64_t mem_avail = proc_kv_kb(meminfo, "MemAvailable") * 1024ULL;
        uint64_t swap_total = proc_kv_kb(meminfo, "SwapTotal") * 1024ULL;
        uint64_t swap_free = proc_kv_kb(meminfo, "SwapFree") * 1024ULL;
        ints_out[3] = clamp_i64(mem_total);
        ints_out[4] = clamp_i64(mem_total >= mem_avail ? mem_total - mem_avail : 0);
        ints_out[5] = clamp_i64(swap_total >= swap_free ? swap_total - swap_free : 0);
    }

    char status_buf[4096];
    if (read_proc_file("/proc/self/status", status_buf, sizeof(status_buf))) {
        ints_out[8] = clamp_i64(proc_kv_kb(status_buf, "VmRSS") * 1024ULL);
    }

    ints_out[9] = now_epoch_ms();
    if (probe_linux_cpu_ticks(&ints_out[11], &ints_out[12])) {
        ints_out[10] = 1;
    }
#endif

    if (data_dir && data_dir[0]) {
        struct statvfs st;
        if (statvfs(data_dir, &st) == 0) {
            uint64_t unit = st.f_frsize > 0 ? (uint64_t)st.f_frsize : (uint64_t)st.f_bsize;
            ints_out[6] = clamp_i64((uint64_t)st.f_blocks * unit);
            ints_out[7] = clamp_i64((uint64_t)st.f_bavail * unit);
        }
    }
    return 1;
}
#endif
