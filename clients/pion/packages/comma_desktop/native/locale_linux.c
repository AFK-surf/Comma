/* Linux native OS bridges (os.pion):
 * - Preferred languages: none beyond env (LANGUAGE, LC_ALL, LC_MESSAGES, LANG), which os.pion reads itself.
 * - CSPRNG random bytes via /dev/urandom.
 * - Location & Calendar OS permissions: not gated by a unified OS prompt on Linux; report 0 (Unsupported) honestly. */
#include <fcntl.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

char *comma_os_languages(long long *len) {
  char *out = (char *)malloc(1);
  if (!out) {
    *len = -1;
    return NULL;
  }
  out[0] = 0;
  *len = 0;
  return out;
}

void comma_os_free(void *p) { free(p); }

int comma_os_random_bytes(unsigned char *buf, int len) {
  if (!buf || len <= 0) return 0;
  int fd = open("/dev/urandom", O_RDONLY);
  if (fd < 0) return 0;
  int off = 0;
  while (off < len) {
    ssize_t n = read(fd, buf + off, (size_t)(len - off));
    if (n <= 0) {
      close(fd);
      return 0;
    }
    off += (int)n;
  }
  close(fd);
  return 1;
}

int comma_os_location_status(void) { return 0; }
int comma_os_location_request(void) { return 0; }
int comma_os_location_read(double *lat, double *lon, double *acc, long long *ts_ms, int timeout_ms, int prompt) {
  (void)lat;
  (void)lon;
  (void)acc;
  (void)ts_ms;
  (void)timeout_ms;
  (void)prompt;
  return 0;
}
int comma_os_calendar_status(void) { return 0; }
int comma_os_calendar_request(void) { return 0; }
int comma_os_sleep_guard_status(void) { return 0; }
int comma_os_sleep_guard_register(void) { return 0; }
int comma_os_sleep_guard_open_login_items(void) { return 0; }
int comma_os_sleep_guard_set(int disable) { return disable ? 0 : 1; }
int comma_os_notch_send_bridge(const char *prog, const char *json_line) {
  (void)prog;
  (void)json_line;
  return 0;
}
int comma_os_notch_stop(void) { return 1; }

/* The local network receiver's listener (nearby_io.pion `lan_serve`, lan-platform.ts `server.listen(0)`): every
 * interface, IPv6 and IPv4 on one socket (IPV6_V6ONLY off), a free port, non-blocking; -1 where IPv6 is off, and the
 * caller listens on IPv4 alone. */
int comma_os_listen_any(int *port_out) {
  /* close-on-exec from the start: a helper spawned later must not keep the port open after the receiver stops */
  int fd = socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
  if (fd < 0) return -1;
  int off = 0, one = 1;
  if (setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off)) != 0) {
    close(fd);
    return -1;
  }
  (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
  struct sockaddr_in6 a;
  memset(&a, 0, sizeof(a));
  a.sin6_family = AF_INET6;
  a.sin6_addr = in6addr_any;
  a.sin6_port = 0;
  socklen_t len = sizeof(a);
  if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0 || listen(fd, 16) != 0 ||
      getsockname(fd, (struct sockaddr *)&a, &len) != 0) {
    close(fd);
    return -1;
  }
  if (port_out) *port_out = (int)ntohs(a.sin6_port);
  return fd;
}
