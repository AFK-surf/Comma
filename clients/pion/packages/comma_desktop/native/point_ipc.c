/* The fallback socket directory can live under a shared temporary directory.
 * Never follow a symlink or chmod somebody else's directory. */
#ifndef _WIN32
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif
int comma_point_private_dir(const char *path) {
#ifdef _WIN32
    (void)path;
    return 0;
#else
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
int comma_point_mode(const char *path, int socket) {
#ifdef _WIN32
    (void)path; (void)socket;
    return -1;
#else
    struct stat st;
    if (lstat(path, &st) || st.st_uid != getuid()) return -1;
    if (socket ? !S_ISSOCK(st.st_mode) : !S_ISREG(st.st_mode)) return -1;
    return st.st_mode & 0777;
#endif
}
