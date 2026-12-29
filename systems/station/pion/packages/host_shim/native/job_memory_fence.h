// How much memory one job may commit on Windows (a job object's JobMemoryLimit), where no OOM killer picks the biggest
// process: when commit runs out, whichever process is asking then fails, the station as likely as the runaway. The
// same rule as the Node station's runner (station/native/runner/src/job_memory.rs), byte for byte: the machine keeps
// max(4 GiB, a quarter) of its memory from any one job, which gets the rest but at least 1 GiB (on a machine of 2 GiB
// or less, half of it, at least 512 MiB). STILLFAIL_JOB_MEMORY_LIMIT_BYTES, as the job's own environment has it, sets
// it instead: 0 turns the fence off; any other number of bytes is kept at most the machine's memory less 1 GiB (or the
// default, where that is more); what is not a number is ignored.
//
// Header only, for the Pion station's process groups (station-main's station_sys.c) and terminals (station-host's
// connects_sys.c); its rule is tested in host_shim_test.c.
#ifndef STILLFAIL_JOB_MEMORY_FENCE_H
#define STILLFAIL_JOB_MEMORY_FENCE_H

#include <stddef.h>
#include <stdint.h>
#include <wchar.h>

#define SF_JOB_MEMORY_ENV "STILLFAIL_JOB_MEMORY_LIMIT_BYTES"
/// Room for the variable's value: a longer one is no number.
#define SF_JOB_MEMORY_ENV_CAP 64

static inline uint64_t sf_job_memory_default(uint64_t total) {
  const uint64_t mib = (uint64_t)1 << 20, gib = (uint64_t)1 << 30;
  if (total <= 2 * gib) return total / 2 > 512 * mib ? total / 2 : 512 * mib;
  uint64_t reserve = total / 4 > 4 * gib ? total / 4 : 4 * gib;
  uint64_t rest = total > reserve ? total - reserve : 0;
  return rest > gib ? rest : gib;
}

static inline int sf_job_memory_space(char c) { return c == ' ' || (c >= '\t' && c <= '\r'); }

// The fence for a machine of `total` bytes of physical memory, `env` the variable's value (NULL when not set): 0 for no
// fence (turned off, or the machine's memory unknown). A number is what Rust's u64 parse takes: digits, an optional
// leading '+', within 64 bits, around it only white space.
static inline uint64_t sf_job_memory_limit(uint64_t total, const char *env) {
  if (total == 0) return 0;
  if (env) {
    while (sf_job_memory_space(*env)) env++;
    const char *end = env;
    while (*end) end++;
    while (end > env && sf_job_memory_space(end[-1])) end--;
    const char *p = env;
    if (p < end && *p == '+') p++;
    int ok = p < end, digits = 0;
    uint64_t asked = 0;
    for (; ok && p < end; p++) {
      if (*p < '0' || *p > '9' || asked > (UINT64_MAX - (uint64_t)(*p - '0')) / 10) { ok = 0; break; }
      asked = asked * 10 + (uint64_t)(*p - '0');
      digits++;
    }
    if (ok && digits > 0) {
      if (asked == 0) return 0;
      uint64_t most = total > ((uint64_t)1 << 30) ? total - ((uint64_t)1 << 30) : 0;
      if (most < sf_job_memory_default(total)) most = sf_job_memory_default(total);
      return asked < most ? asked : most;
    }
  }
  return sf_job_memory_default(total);
}

// The variable's value in a Windows environment block (`NAME=value\0…\0\0`, its names matched as Windows does, without
// case) put in `out` (SF_JOB_MEMORY_ENV_CAP), as ASCII: anything else, or one too long, is no number. NULL where the
// block has none.
static inline const char *sf_job_memory_env_in(const wchar_t *block, char *out) {
  static const char name[] = SF_JOB_MEMORY_ENV;
  const size_t n = sizeof(name) - 1;
  for (const wchar_t *p = block; p && *p; p += wcslen(p) + 1) {
    size_t i = 0;
    for (; i < n; i++) {
      wchar_t c = p[i] >= L'a' && p[i] <= L'z' ? p[i] - (L'a' - L'A') : p[i];
      if (c != (wchar_t)name[i]) break;
    }
    if (i < n || p[n] != L'=') continue;
    const wchar_t *value = p + n + 1;
    size_t len = wcslen(value);
    if (len >= SF_JOB_MEMORY_ENV_CAP) return "?";
    for (size_t j = 0; j <= len; j++) out[j] = value[j] < 128 ? (char)value[j] : '?';
    return out;
  }
  return NULL;
}

#ifdef _WIN32
#include <stdio.h>
#include <windows.h>

// The variable as a process started with `env_block` has it (CreateProcessW's: that block whole), or, where it is
// NULL (the child inherits), as this process has it (read wide: the C runtime's getenv is the code page's). `out` holds
// SF_JOB_MEMORY_ENV_CAP.
static inline const char *sf_job_memory_env_of(const wchar_t *env_block, char *out) {
  if (env_block) return sf_job_memory_env_in(env_block, out);
  wchar_t wide[SF_JOB_MEMORY_ENV_CAP];
  DWORD n = GetEnvironmentVariableW(L"" SF_JOB_MEMORY_ENV, wide, SF_JOB_MEMORY_ENV_CAP);
  if (n == 0) return NULL;
  if (n >= SF_JOB_MEMORY_ENV_CAP) return "?";
  for (DWORD i = 0; i <= n; i++) out[i] = wide[i] < 128 ? (char)wide[i] : '?';
  return out;
}

// Sets `job`'s limits to `flags` and the fence, on what the machine has and `env` (the variable's value as the job's
// processes have it, sf_job_memory_env_of; NULL when they have none). Where the fence is refused (an older system, a
// job holding this one that will not have it) it is said on stderr and the job keeps `flags` alone: a job is never kept
// from starting for its fence. FALSE only when `flags` themselves cannot be set.
static inline BOOL sf_job_memory_fence(HANDLE job, DWORD flags, const char *env) {
  MEMORYSTATUSEX status = { .dwLength = sizeof(status) };
  uint64_t total = GlobalMemoryStatusEx(&status) ? (uint64_t)status.ullTotalPhys : 0;
  uint64_t fence = sf_job_memory_limit(total, env);
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits;
  if (fence) {
    ZeroMemory(&limits, sizeof(limits));
    limits.BasicLimitInformation.LimitFlags = flags | JOB_OBJECT_LIMIT_JOB_MEMORY;
    limits.JobMemoryLimit = (SIZE_T)(fence > (uint64_t)(SIZE_T)-1 ? (SIZE_T)-1 : fence);
    if (SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits))) return TRUE;
    fprintf(stderr, "stillfail-station-pion: the job's memory is not limited (error %lu); it runs without the limit\n",
            (unsigned long)GetLastError());
  }
  if (!flags) return TRUE;
  ZeroMemory(&limits, sizeof(limits));
  limits.BasicLimitInformation.LimitFlags = flags;
  return SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits));
}
#endif

#endif
