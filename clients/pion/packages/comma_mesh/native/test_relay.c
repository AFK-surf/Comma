/* A loopback TCP listener for relay tests. Keep native socket types on this side of the FFI. */
#include <stdint.h>
#include <string.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
typedef SOCKET socket_t;
typedef int socklen_arg;
#define BAD_SOCKET INVALID_SOCKET
#define close_socket closesocket
#else
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
typedef int socket_t;
typedef socklen_t socklen_arg;
#define BAD_SOCKET (-1)
#define close_socket close
#endif

int64_t comma_mesh_test_listen(int32_t backlog, uint8_t *port) {
  socket_t s = socket(AF_INET, SOCK_STREAM, 0);
  if (s == BAD_SOCKET) return -1;
  struct sockaddr_in address;
  memset(&address, 0, sizeof(address));
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  socklen_arg n = sizeof(address);
  if (bind(s, (struct sockaddr *)&address, n) != 0 ||
      (backlog > 0 && listen(s, backlog) != 0) ||
      getsockname(s, (struct sockaddr *)&address, &n) != 0) {
    close_socket(s);
    return -1;
  }
  uint16_t p = ntohs(address.sin_port);
  port[0] = (uint8_t)p;
  port[1] = (uint8_t)(p >> 8);
  if (backlog == 0) {
    close_socket(s);
    return -1;
  }
  return (int64_t)s;
}

int64_t comma_mesh_test_accept(int64_t listener) {
  socket_t s = accept((socket_t)listener, NULL, NULL);
#ifdef SO_NOSIGPIPE
  if (s != BAD_SOCKET) {
    int one = 1;
    (void)setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  }
#endif
  return s == BAD_SOCKET ? -1 : (int64_t)s;
}

int32_t comma_mesh_test_read(int64_t s, char *dst, int32_t len) {
  return (int32_t)recv((socket_t)s, dst, len, 0);
}

int32_t comma_mesh_test_write(int64_t s, const char *src, int32_t len) {
#ifdef MSG_NOSIGNAL
  int flags = MSG_NOSIGNAL;
#else
  int flags = 0;
#endif
  int32_t sent = 0;
  while (sent < len) {
    int32_t n = (int32_t)send((socket_t)s, src + sent, len - sent, flags);
    if (n <= 0) return n;
    sent += n;
  }
  return sent;
}

void comma_mesh_test_close(int64_t s) {
  if (s >= 0) close_socket((socket_t)s);
}
