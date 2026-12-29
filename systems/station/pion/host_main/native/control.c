// The launcher passes a private byte stream per generation. Only Windows needs
// a named pipe. Network handling stays in the Pion poller.
#ifdef _WIN32
#include <windows.h>
#include <string.h>
static HANDLE control;
int station_open(const char *name) {
    const char prefix[] = "\\\\.\\pipe\\comma-station-launcher-";
    if (strncmp(name, prefix, sizeof(prefix)-1)) return 0;
    control = CreateFileA(name, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    return control != INVALID_HANDLE_VALUE;
}
int station_byte(void) {
    DWORD n;
    unsigned char b;
    if (!PeekNamedPipe(control, NULL, 0, NULL, &n, NULL)) return -1;
    if (!n) return -2;
    return ReadFile(control, &b, 1, &n, NULL) && n ? b : -1;
}
int station_send(const char *s, int len) {
    DWORD n;
    return WriteFile(control, s, len, &n, NULL) && n == (DWORD)len;
}
int station_ignore_sigpipe(void) {
    return 1;
}
#else
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <signal.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
int station_ignore_sigpipe(void) {
    signal(SIGPIPE, SIG_IGN);
    return 1;
}
int station_open(const char *name) {
    if (*name) return 0;
    for (int fd = 3; fd <= 5; fd++) {
        if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) return 0;
        if (fd == 5) break;
        struct sockaddr_storage addr;
        socklen_t len = sizeof(addr);
        if (getsockname(fd, (struct sockaddr *)&addr, &len)) return 0;
        if (addr.ss_family == AF_INET6) {
            if (!IN6_IS_ADDR_LOOPBACK(&((struct sockaddr_in6 *)&addr)->sin6_addr)) return 0;
        } else if (addr.ss_family != AF_INET ||
                   ntohl(((struct sockaddr_in *)&addr)->sin_addr.s_addr) >> 24 != 127) return 0;
    }
    signal(SIGPIPE, SIG_IGN);
    return 1;
}
int station_byte(void) {
    unsigned char b;
    ssize_t n = recv(5, &b, 1, MSG_DONTWAIT);
    if (n < 0 && (errno == EAGAIN || errno == EINTR)) return -2;
    return n == 1 ? b : -1;
}
int station_send(const char *s, int len) {
    return write(5, s, len) == len;
}
#endif
