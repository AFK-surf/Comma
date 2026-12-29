// Link only into package tests. Forked children share the parent's scratch tree.
#if defined(__linux__) || defined(__APPLE__)
#define _GNU_SOURCE
#define _DARWIN_C_SOURCE
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static char guard_dir[PATH_MAX];
static pid_t guard_pid;

static void remove_tree_at(int parent, const char *name, unsigned depth) {
    struct stat st;
    if (depth > 128 || fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW)) return;
    if (!S_ISDIR(st.st_mode)) {
        unlinkat(parent, name, 0);
        return;
    }
    fchmodat(parent, name, 0700, AT_SYMLINK_NOFOLLOW);
    int fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return;
    DIR *dir = fdopendir(fd);
    if (!dir) {
        close(fd);
        return;
    }
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        remove_tree_at(fd, entry->d_name, depth + 1);
    }
    closedir(dir);
    unlinkat(parent, name, AT_REMOVEDIR);
}

static void sf_pion_test_tmpdir_cleanup(void) {
    if (!guard_dir[0] || getpid() != guard_pid) return;
    if (guard_dir[0] == '/' && strlen(guard_dir) > 8 && strstr(guard_dir, "/sfpt-") &&
        strcmp(guard_dir, "/") && strcmp(guard_dir, "/tmp") &&
        strcmp(guard_dir, "/private/tmp") && strcmp(guard_dir, "/var/tmp"))
        remove_tree_at(AT_FDCWD, guard_dir, 0);
    guard_dir[0] = '\0';
}

__attribute__((constructor, used))
static void sf_pion_test_tmpdir_init(void) {
    const char *marker = "STILLFAIL_PION_TEST_TMP_GUARD";
    if (getenv(marker) && *getenv(marker)) return;
    const char *base = getenv("TMPDIR");
    if (!base || !*base) base = getenv("TMP");
    if (!base || !*base) base = getenv("TEMP");
    // Leave space for nested Unix sockets on macOS.
    if (!base || !*base || !strncmp(base, "/var/folders/", 13) ||
        !strncmp(base, "/private/var/folders/", 21)) base = "/tmp";
    char resolved[PATH_MAX];
    if (!realpath(base, resolved) && !realpath("/tmp", resolved)) strcpy(resolved, "/tmp");
    size_t n = strlen(resolved);
    while (n && resolved[n - 1] == '/') resolved[--n] = '\0';
    if (!n) strcpy(resolved, "/tmp");
    if (snprintf(guard_dir, sizeof guard_dir, "%s/sfpt-XXXXXX", resolved) >= (int)sizeof guard_dir ||
        !mkdtemp(guard_dir)) {
        perror("test tmpdir");
        exit(EXIT_FAILURE);
    }
    guard_pid = getpid();
    if (atexit(sf_pion_test_tmpdir_cleanup) || setenv("TMPDIR", guard_dir, 1) ||
        setenv("TMP", guard_dir, 1) || setenv("TEMP", guard_dir, 1) ||
        setenv(marker, guard_dir, 1)) {
        sf_pion_test_tmpdir_cleanup();
        exit(EXIT_FAILURE);
    }
}
#endif
