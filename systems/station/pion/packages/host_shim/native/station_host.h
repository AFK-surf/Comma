#ifndef PION_STATION_HOST_H
#define PION_STATION_HOST_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum { STH_POWER_FULL, STH_POWER_SLEEP, STH_POWER_DARK };
enum { STH_PM_CAP_GRAPHICS = 2u };
enum { STH_PWR_EV_INIT, STH_PWR_EV_WILL_SLEEP, STH_PWR_EV_WILL_NOT_SLEEP,
       STH_PWR_EV_HAS_POWERED_ON, STH_PWR_EV_PAUSED_RECHECK };
int sth_power_state_step(int cur, int ev, int caps_ok, uint32_t caps, int prevent_sleep);
int sth_power_watch_open(void);
int sth_power_watch_read(int fd);
void sth_power_watch_close(int fd);
int sth_power_watch_run_stdio(void);

// Event kinds returned by `sth_wait` in frame byte 0:
// Frame layout: [kind:1][id:8 little-endian][payload...]
#define STH_EV_STDIN_DATA 1u
#define STH_EV_STDIN_EOF  2u
#define STH_EV_SHELL_DONE 3u
#define STH_EV_SYS        4u

// Backpressure bounds (matching station/mb/src/host/host.c).
#define STH_STDIN_MOST    (16u * 1024u * 1024u)
#define STH_SYS_DATA_MOST (2u * 1024u * 1024u)

// Start host runtime: optionally start Rust shell (`shell_dir` non-empty) and/or stdin reader thread.
// Rolls back a newly started shell if stdin thread creation fails. Returns 1 on success, 0 on failure.
int32_t sth_start(const char *shell_dir, int32_t start_stdin);

// Stop owned Rust shell (waiting for in-flight calls, dropping only STH_EV_SHELL_DONE events,
// preserving queued STH_EV_STDIN_DATA / STH_EV_STDIN_EOF / STH_EV_SYS events, and waking any
// blocked `sth_wait(-1)` on an empty queue so it returns NULL).
void sth_stop(void);

// Returns 1 if a shell handle is active, 0 otherwise.
int32_t sth_shell_active(void);

// Dequeue next event, waiting at most `ms` milliseconds (<0 blocks until event or `sth_stop`, 0 polls).
// Returns malloc'd buffer `[kind:1][id:8 le][payload...]` and writes byte length to `*out_len`,
// or returns NULL when no event arrived in time or `sth_stop` woke an empty-queue wait.
// Caller frees with `sth_free`.
void *sth_wait(int64_t ms, int64_t *out_len);
// Shell completions whose id is in [lo, hi] go to a lane of their own, waited on by `sth_wait_side` (frames as
// `sth_wait`'s); lo > hi closes it, what it held moved to the main queue.
void sth_set_side_range(int64_t lo, int64_t hi);
void *sth_wait_side(int64_t ms, int64_t *out_len);

// Push a control system event (unbounded) or bounded data system event (blocks at STH_SYS_DATA_MOST).
void sth_push_sys(uint64_t id, const uint8_t *data, size_t len);
void sth_push_sys_bounded(uint64_t id, const uint8_t *data, size_t len);

// Deterministic synchronization hooks for unit/concurrency tests (zero sleeps; bounded deadline).
void sth_set_stdin_limit_for_test(size_t limit_bytes);
size_t sth_stdin_queued_peak_for_test(void);
int32_t sth_wait_for_stdin_blocked_for_test(int64_t timeout_ms);
int32_t sth_wait_for_queue_waiter_for_test(int64_t timeout_ms);
void sth_push_stdin_chunk(const uint8_t *data, size_t len);
void sth_push_stdin_eof(void);

// Write all `len` bytes to stdout or stderr (handles EINTR and short writes). Returns 1 on success, 0 on error.
int32_t sth_write_stdout(const uint8_t *data, int64_t len);
int32_t sth_write_stderr(const uint8_t *data, int64_t len);

// Async & sync calls into Rust `libstillfail_shell.a`.
// The host reserves [2^61, 2^62) for sth_shell_call_wait.
void sth_shell_call(
    int64_t id,
    const char *op,
    const uint8_t *json,
    int64_t json_len,
    const uint8_t *bytes,
    int64_t bytes_len,
    int32_t has_bytes);
// In the sessions host a worker must never take the actor's events. Its
// own completion uses the same frame as sth_wait, or NULL on shutdown.
int32_t sth_shared_queue(void);
void *sth_shell_call_wait(
    const char *op,
    const uint8_t *json,
    int64_t json_len,
    const uint8_t *bytes,
    int64_t bytes_len,
    int32_t has_bytes,
    int64_t *out_len);
void *sth_shell_sync(
    const char *op,
    const uint8_t *json,
    int64_t json_len,
    int64_t *out_len);

// Direct binary slice read of a regular file (bypasses Rust shell hex-over-JSON IPC).
// Reads up to `length` bytes starting at byte offset `from` (or to EOF when `length < 0`).
// On success: returns malloc'd buffer (non-NULL even when 0 bytes read) and sets `*out_len >= 0`.
// On open failure (missing file / permission denied): sets `*out_len = -1` and returns NULL.
// On non-regular file, invalid args (`from < 0`), size > 256 MiB, or I/O error: sets `*out_len = -2`
// and returns NULL so the caller can fall back to `fs.bytes` for identical error reporting.
// Caller frees non-NULL return with `sth_free`.
void *sth_read_file_slice(
    const char *path,
    int64_t from,
    int64_t length,
    int64_t *out_len);

// SHA-256 of `len` bytes at `data` as 64 lowercase hex characters into `out_hex` (65 bytes with NUL):
// CommonCrypto on Apple platforms, a portable FIPS 180-4 implementation elsewhere.
void sth_sha256_hex(const uint8_t *data, int64_t len, char *out_hex);

// Process & runtime utilities.
void *sth_args(int64_t *out_len);
void sth_exit_now(int32_t code);
int32_t sth_pid(void);
void sth_exit(int32_t code);
int64_t sth_now_ms(void);
/// When the host had the event this thread took last from `sth_wait` / `sth_wait_side` (`sth_now_ms`; -1: none yet).
int64_t sth_last_event_at_ms(void);
/// Says `at` again as the last taken: an event a wait held and the loop takes later (builders_core `HeldEvents`).
void sth_restore_event_at_ms(int64_t at);
/// Stamps events by `clock` rather than `sth_now_ms` (NULL: back to it). Tests only.
void sth_set_event_clock_for_test(int64_t (*clock)(void));
int64_t sth_wall_ms(void);
int64_t sth_rss_bytes(void);
int32_t sth_open_fd_count(void);
int32_t sth_open_thread_count(void);
void *sth_build_info(int64_t *out_len);
void sth_disable_thp(void);
void sth_malloc_trim(void);
/// The C heap as glibc's `mallinfo2` (2.33 on) counts it, all arenas: bytes its arenas span (`arena`, brk and the
/// threads' heaps), in use (`uordblks`), free in them (`fordblks`) and held in mmap'd chunks (`hblkhd`). 1 where the
/// running C library answers; 0, every count 0, elsewhere (macOS, Windows, musl, an older glibc).
int32_t sth_malloc_stats(int64_t *out_arena, int64_t *out_uordblks, int64_t *out_fordblks, int64_t *out_hblkhd);
void sth_free(void *ptr);

#ifdef __cplusplus
}
#endif

#endif // PION_STATION_HOST_H
