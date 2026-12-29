// Test-only fail-closed shell host stubs for Windows `[link.test.windows]` unit tests.
// Never linked into production binaries; resolves the 5 `sf_*` externals referenced by `station_host.c`
// when Windows COFF `lld-link` links `host_shim` and `sql_db` unit test executables without a Rust shell.

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

typedef void (*sf_complete)(
    void *ctx,
    uint64_t id,
    const uint8_t *json,
    size_t json_len,
    const uint8_t *error,
    size_t error_len,
    const uint8_t *bytes,
    size_t bytes_len,
    uint8_t has_bytes);

void *sf_shell_start(const char *data_dir, sf_complete complete, void *ctx) {
    (void)data_dir;
    (void)complete;
    (void)ctx;
    return NULL;
}

void sf_shell_stop(void *shell) {
    (void)shell;
}

void sf_shell_call(
    const void *shell,
    uint64_t id,
    const char *op,
    const uint8_t *json,
    size_t json_len,
    const uint8_t *bytes,
    size_t bytes_len,
    uint8_t has_bytes) {
    (void)shell;
    (void)id;
    (void)op;
    (void)json;
    (void)json_len;
    (void)bytes;
    (void)bytes_len;
    (void)has_bytes;
}

uint8_t *sf_shell_call_sync(
    const void *shell,
    const char *op,
    const uint8_t *json,
    size_t json_len,
    size_t *out_len) {
    (void)shell;
    (void)op;
    (void)json;
    (void)json_len;
    if (out_len != NULL) {
        *out_len = 0;
    }
    return NULL;
}

void sf_free(uint8_t *ptr, size_t len) {
    (void)len;
    free(ptr);
}
