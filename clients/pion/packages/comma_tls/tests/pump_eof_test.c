/* Linux: cc -ffunction-sections -Wl,--gc-sections,--wrap=send tests/pump_eof_test.c -o pump
 * Force a partial send followed by a real half-close, without a scheduling race. */
#include "../native/comma_sock.c"
#include <assert.h>

static int peer, reads;
static const char tail[] = "last TLS record";
ssize_t __real_send(int, const void *, size_t, int);
ssize_t __wrap_send(int fd, const void *p, size_t n, int flags) {
    return __real_send(fd, p, n > 3 ? 3 : n, flags);
}

int32_t pion_tls_read_ex(void *h, uint8_t *buf, int32_t cap, int32_t ms, char *err, int32_t len) {
    (void)h; (void)ms; (void)err; (void)len;
    assert(cap >= (int32_t)sizeof tail);
    assert(++reads == 1);
    memcpy(buf,tail,sizeof tail);
    assert(shutdown(peer,SHUT_WR) == 0);
    return sizeof tail;
}
int32_t pion_tls_write_ex(void *h, const uint8_t *buf, int32_t n, int32_t ms, char *err, int32_t len) {
    (void)h; (void)buf; (void)n; (void)ms; (void)err; (void)len;
    abort();
}

int main(void) {
    int pair[2];
    assert(socketpair(AF_UNIX,SOCK_STREAM,0,pair) == 0);
    peer = pair[1];
    int h = comma_tls_conn_reserve();
    assert(h > 0);
    comma_tls_conn_commit(h,&peer);
    comma_tls_pump(h,pair[0]);
    char got[sizeof tail];
    ssize_t n = recv(peer,got,sizeof got,MSG_WAITALL);
    printf("received %zd/%zu bytes after half-close\n",n,sizeof tail);
    close(pair[0]);
    close(peer);
    return n == sizeof tail && !memcmp(got,tail,sizeof tail) ? 0 : 1;
}
