// The client socket under a connection: opened here (the system resolver: DNS, IPv6 and IPv4, each address in the
// order it answers) so this package holds its descriptor, and shut down from another thread to stop a blocked read at
// once (the read under way returns, whatever the peer does). The descriptor stays open; its owner closes it.
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
int32_t comma_sock_shutdown(int32_t fd) { return shutdown((SOCKET)fd, SD_BOTH) == 0 ? 0 : -1; }

static INIT_ONCE comma_wsa_once = INIT_ONCE_STATIC_INIT;
static BOOL CALLBACK comma_wsa_start(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    WSADATA d;
    return WSAStartup(MAKEWORD(2, 2), &d) == 0;
}

// A connected TCP socket to host:port, or -1 (no address answered) / -2 (the name did not resolve).
int32_t comma_sock_connect(const char *host, int32_t port) {
    if (!InitOnceExecuteOnce(&comma_wsa_once, comma_wsa_start, NULL, NULL)) return -1;
    char service[16];
    snprintf(service, sizeof service, "%d", (int)port);
    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_ADDRCONFIG;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, service, &hints, &res) != 0 || !res) return -2;
    int32_t out = -1;
    for (struct addrinfo *a = res; a; a = a->ai_next) {
        SOCKET s = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        if (connect(s, a->ai_addr, (int)a->ai_addrlen) == 0) { out = (int32_t)s; break; }
        closesocket(s);
    }
    freeaddrinfo(res);
    return out;
}
#else
#include <errno.h>
#include <netdb.h>
#include <sys/socket.h>
#include <unistd.h>
int32_t comma_sock_shutdown(int32_t fd) { return fd >= 0 && shutdown(fd, SHUT_RDWR) == 0 ? 0 : -1; }

// A connected TCP socket to host:port, or -1 (no address answered) / -2 (the name did not resolve).
int32_t comma_sock_connect(const char *host, int32_t port) {
    char service[16];
    snprintf(service, sizeof service, "%d", (int)port);
    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_ADDRCONFIG;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, service, &hints, &res) != 0 || !res) return -2;
    int32_t out = -1;
    for (struct addrinfo *a = res; a; a = a->ai_next) {
        int fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd < 0) continue;
#ifdef SO_NOSIGPIPE
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
        int rc;
        do { rc = connect(fd, a->ai_addr, a->ai_addrlen); } while (rc < 0 && errno == EINTR);
        if (rc == 0) { out = fd; break; }
        close(fd);
    }
    freeaddrinfo(res);
    return out;
}
#endif
