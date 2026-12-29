#ifndef PION_STATION_SYS_H
#define PION_STATION_SYS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

//   return immediately even when `sth_push_sys_bounded` is saturated (zero deadlock).
// - Each independent reader thread (e.g. Windows proc stdout and stderr each have
//   their own reader) that was already parked inside `sth_push_sys_bounded` may
//   surface at most one in-flight data frame for that closed `event_id` (in addition
//   to frames queued before `close`); callers must ignore frames for closed `event_id`s.
// - Shutdown completion condition: the sole consumer loops draining `sth_wait` until
//   both `sts_active_workers() == 0` and `sth_wait(0) == NULL`.
// - Child processes meant to stop with the station should be terminated via
//   `sts_proc_kill_handle` before `sts_proc_close`; background children intentionally
//   left alive after `close` keep only a silent reaper (no events after `closing == 1`)
//   which is excluded from `sts_active_workers()`.
// ---------------------------------------------------------------------------

// fs.watch events (pushed via sth_push_sys):
//   STS_EV_FS_CHANGE: [1][change_kind:1 (0=error, 1=rename, 2=change, 3=overflow)][name_utf8...]
//   STS_EV_FS_CLOSED: [2]
#define STS_EV_FS_CHANGE 1u
#define STS_EV_FS_CLOSED 2u
#define STS_FS_ERROR     0u
#define STS_FS_RENAME    1u
#define STS_FS_CHANGE    2u
#define STS_FS_OVERFLOW  3u

// Child process events:
//   STS_EV_PROC_STDOUT:     [10][bytes...]                          (bounded)
//   STS_EV_PROC_STDERR:     [11][bytes...]                          (bounded)
//   STS_EV_PROC_STDOUT_EOF: [12]                                    (control)
//   STS_EV_PROC_STDERR_EOF: [13]                                    (control)
//   STS_EV_PROC_EXIT:       [14][code:i32 le][sig:i32 le][sig_name] (control)
#define STS_EV_PROC_STDOUT     10u
#define STS_EV_PROC_STDERR     11u
#define STS_EV_PROC_STDOUT_EOF 12u
#define STS_EV_PROC_STDERR_EOF 13u
#define STS_EV_PROC_EXIT       14u

// Launcher control channel events (pushed via sth_push_sys):
//   STS_EV_CTRL_LINE: [20][line_utf8_without_lf...]
//   STS_EV_CTRL_EOF:  [21]
#define STS_EV_CTRL_LINE 20u
#define STS_EV_CTRL_EOF  21u

// Process signal events (pushed via sth_push_sys):
//   STS_EV_SIGNAL: [30][sig_num:i32 le][sig_name_utf8...]
#define STS_EV_SIGNAL 30u

// Spawn flags for `sts_proc_spawn`.
#define STS_PROC_NEW_PGID        (1u << 0)
#define STS_PROC_STRIP_MALLOC_SE (1u << 1)
#define STS_PROC_PIPE_STDIN      (1u << 2)
#define STS_PROC_PIPE_STDOUT     (1u << 3)
#define STS_PROC_PIPE_STDERR     (1u << 4)
#define STS_PROC_EXPLICIT_ENV    (1u << 5)

// Portable signal numbers for `sts_proc_kill` / `sts_proc_kill_handle`.
#define STS_SIG_PROBE 0
#define STS_SIG_HUP   1
#define STS_SIG_INT   2
#define STS_SIG_KILL  9
#define STS_SIG_TERM  15
#define STS_SIG_USR1  101
#define STS_SIG_USR2  102
#define STS_SIG_STOP  103
#define STS_SIG_CONT  104

// 1. Non-recursive directory or single-file fs.watch (Linux inotify, macOS FSEvents, Windows RDCW).
int64_t sts_fs_watch_open(uint64_t event_id, const char *path);
int32_t sts_fs_watch_close(int64_t handle);

// 2. Async child process manager.
int64_t sts_proc_spawn(
    uint64_t event_id,
    const char *program,
    const uint8_t *args_nul,
    int64_t args_len,
    const uint8_t *env_nul,
    int64_t env_len,
    const char *cwd,
    uint32_t flags,
    int64_t *out_pid,
    char *err_buf,
    int64_t err_cap);
int32_t sts_proc_write_stdin(int64_t handle, const uint8_t *data, int64_t len);
int32_t sts_proc_close_stdin(int64_t handle);
int32_t sts_proc_kill_handle(int64_t handle, int32_t sig, int32_t group);
int32_t sts_proc_close(int64_t handle);
int32_t sts_proc_kill(int32_t pid, int32_t sig, int32_t group);
int64_t sts_proc_start_time_ms(int32_t pid);
int64_t sts_proc_start_ticks(int32_t pid);
int32_t sts_proc_ppid(void);
void *sts_boot_id(int64_t *out_len);

// 3. Launcher control channel (Unix control fd > 4 e.g. fd 5, Windows named pipe).
// Rejects reserved fds 0..4 (stdio 0..2 and launcher listening fds 3..4).
int64_t sts_ctrl_open_fd(uint64_t event_id, int32_t fd);
int64_t sts_ctrl_open_pipe(uint64_t event_id, const char *pipe_name);
int32_t sts_ctrl_write(int64_t handle, const uint8_t *data, int64_t len);
int32_t sts_ctrl_close(int64_t handle);

// 4. Process signals (SIGTERM, SIGINT, SIGUSR1, SIGUSR2, SIGHUP on Unix; SetConsoleCtrlHandler on Windows).
int32_t sts_signal_watch(uint64_t event_id);
int32_t sts_signal_unwatch(void);

// Create a symbolic link or Windows directory junction with classified error code.
// kind: 0 = file symlink, 1 = dir symlink, 2 = directory junction (Windows mount point; POSIX falls back to symlink).
// Returns: 0 on success, -2 ENOENT, -3 EACCES, -7 EEXIST, -9 link refused (Windows ERROR_PRIVILEGE_NOT_HELD only), -1 other.
int32_t sts_symlink_err(const char *target, const char *link_path, int32_t kind);

// 6. Process resource usage (JSON array aligned with `pids`; elements are object or null).
void *sts_process_usage(const int32_t *pids, int32_t count, int64_t *out_len);

// 7. Machine / OS info (RSS, open_fds, open_threads, now_ms, wall_ms, pid live in host_shim).
int32_t sts_os_kind(void);   // 0=darwin, 1=linux, 2=win32, 3=other
int32_t sts_arch_kind(void); // 0=arm64, 1=x64, 2=other
void *sts_hostname(int64_t *out_len);
void *sts_homedir(int64_t *out_len);
void *sts_tmpdir(int64_t *out_len);
void *sts_env_all(int64_t *out_len);
void *sts_env_get(const char *name, int64_t *out_len);
int32_t sts_is_executable(const char *path);
void *sts_disk_of(const char *path, int64_t *out_len);
// os.cpus()/totalmem()/freemem()/loadavg()/uptime() as JSON, and `parallelism` (sts_available_parallelism).
void *sts_machine_stats(int64_t *out_len);
// CPUs this process may run on (Node `os.availableParallelism()`): Linux affinity mask, else online CPUs; >= 1.
int32_t sts_available_parallelism(void);
void *sts_psi_pressure(int64_t *out_len);

// Active I/O event-publisher worker count (excludes silent child reapers; 0 when all I/O workers have exited).
int32_t sts_active_workers(void);

// Deterministic test helpers:
// - `sts_wait_detached_for_test`: wait until both I/O workers and child reapers have exited (1=done, 0=timeout).
// - `sts_bounded_push_inflight_for_test`: count of reader threads currently inside `sth_push_sys_bounded`.
int32_t sts_wait_detached_for_test(int64_t timeout_ms);
int32_t sts_bounded_push_inflight_for_test(void);

// Pure user-space literal IP / `localhost` resolution for `device:` tunnel dialing
// (0 syscalls, 0 FDs, never blocks):
// Returns:
//   1  literal IP / `localhost` allowed (`out_ip` holds canonical literal IP),
//  -2  if `reject_loopback_or_unspec != 0` and literal/localhost is loopback/unspecified
//      (127.0.0.0/8, 0.0.0.0, ::1, ::, ::ffff:127.0.0.0/104, ::ffff:0.0.0.0, decimal/hex/octal IPv4),
//   0  non-literal hostname requiring async DNS,
//  -1  invalid input or buffer too small.
int32_t sts_resolve_host_for_tunnel(
    const char *host,
    int32_t reject_loopback_or_unspec,
    char *out_ip,
    size_t out_cap);


// Replace the current process in-place:
// - POSIX: `execv(program, argv)` preserving PID, PGID, signal mask, and inherited FDs (e.g. launcher 3/4/5).
// - Windows: `CreateProcessW` with `bInheritHandles=TRUE` inside a `KILL_ON_JOB_CLOSE | SILENT_BREAKAWAY_OK`
//   Job Object, waiting for exit and returning the child's exit code.
// Returns 127 on failure (never returns on successful POSIX `execv`).
int32_t sts_exec_replace(const char *program, const uint8_t *argv_nul, int64_t argv_len);


// Private staging only. The caller must sync the batch before publishing.
int32_t sts_stage_clone(const char *src, const char *dst);
int32_t sts_sync_dir(const char *path, int32_t batch);
int32_t sts_rename_excl(const char *src, const char *dst);
int32_t sts_entry_info(const char *path, int64_t *info);

// Build a safe `cmd.exe /d /v:off /s /c "..."` command line for launching a Windows `.cmd`/`.bat`
// script without BatBadBut (`"`/`\r`/`\n`) injection or `%VAR%` expansion. Returns a heap-allocated
// UTF-8 string (free via `sts_free`), or NULL on unsafe input / OOM (populating `err_buf`).
char *sts_win_build_batch_cmdline(
    const char *program,
    const uint8_t *args_nul,
    int64_t args_len,
    char *err_buf,
    int64_t err_cap);

// Unlink a derived short runner Unix socket inside a verified private per-user directory
// (`lstat(short_dir)` is non-symlink dir owned by `geteuid()` with mode `0700`, and
// `lstat(sock_path)` is `S_IFSOCK`). Returns 1 if unlinked, 0 otherwise (always 0 on Windows).
int32_t sts_unlink_private_short_socket(const char *short_dir, const char *sock_path);

// Free any buffer returned by `sts_*`.
void sts_free(void *ptr);

#ifdef __cplusplus
}
#endif

#endif // PION_STATION_SYS_H
