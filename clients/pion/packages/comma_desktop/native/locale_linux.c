/* Linux native OS bridges (os.pion):
 * - CSPRNG random bytes via /dev/urandom.
 * - Location & Calendar OS permissions: not gated by a unified OS prompt on Linux; report 0 (Unsupported) honestly. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>
#include <stdlib.h>
#include <unistd.h>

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

int comma_os_bonjour_start(const char *name, const char *regtype, int port, const char *lan_id, const char *airdrop) {
  (void)name;
  (void)regtype;
  (void)port;
  (void)lan_id;
  (void)airdrop;
  return 0;
}

int comma_os_bonjour_stop(void) { return 1; }

/* --- Thread-safe RFC 8536 TZif v2/v3 parser (never mutates global TZ) ------------------------------------------- */

static uint32_t tz_read_be32(const uint8_t *p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static int64_t tz_read_be64s(const uint8_t *p) {
  uint64_t v = ((uint64_t)p[0] << 56) | ((uint64_t)p[1] << 48) | ((uint64_t)p[2] << 40) | ((uint64_t)p[3] << 32) |
               ((uint64_t)p[4] << 24) | ((uint64_t)p[5] << 16) | ((uint64_t)p[6] << 8) | (uint64_t)p[7];
  return (int64_t)v;
}

static int tz_floor_div_i64(int64_t a, int64_t b, int64_t *q) {
  if (b == 0) return 0;
  int64_t d = a / b;
  int64_t r = a % b;
  if (r != 0 && (r < 0) != (b < 0)) d -= 1;
  *q = d;
  return 1;
}

static int tz_is_leap(int64_t y) {
  return (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0);
}

/* Howard Hinnant's days_from_civil: days since 1970-01-01. */
static int64_t tz_days_from_civil(int64_t y, unsigned m, unsigned d) {
  y -= (m <= 2) ? 1 : 0;
  int64_t era = (y >= 0 ? y : y - 399) / 400;
  unsigned yoe = (unsigned)(y - era * 400);
  unsigned doy = (153 * (m + (m > 2 ? (unsigned)-3 : 9)) + 2) / 5 + d - 1;
  unsigned doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
  return era * 146097 + (int64_t)doe - 719468;
}

static int64_t tz_year_from_days(int64_t z) {
  z += 719468;
  int64_t era = (z >= 0 ? z : z - 146096) / 146097;
  unsigned doe = (unsigned)(z - era * 146097);
  unsigned yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
  int64_t y = (int64_t)yoe + era * 400;
  unsigned doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
  unsigned mp = (5 * doy + 2) / 153;
  unsigned m = mp + (mp < 10 ? 3 : (unsigned)-9);
  return y + (m <= 2 ? 1 : 0);
}

static int tz_valid_iana_name(const char *tz) {
  if (!tz || !tz[0]) return 0;
  size_t len = 0;
  const char *comp_start = tz;
  for (const unsigned char *p = (const unsigned char *)tz; *p; p++) {
    unsigned char c = *p;
    if (++len > 128) return 0;
    if (c == '/') {
      size_t clen = (size_t)((const char *)p - comp_start);
      if (clen == 0) return 0;
      if (clen == 1 && comp_start[0] == '.') return 0;
      if (clen == 2 && comp_start[0] == '.' && comp_start[1] == '.') return 0;
      comp_start = (const char *)p + 1;
    } else if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
               c == '_' || c == '+' || c == '-' || c == '.') {
      continue;
    } else {
      return 0;
    }
  }
  size_t last_len = (size_t)((tz + len) - comp_start);
  if (last_len == 0) return 0;
  if (last_len == 1 && comp_start[0] == '.') return 0;
  if (last_len == 2 && comp_start[0] == '.' && comp_start[1] == '.') return 0;
  return 1;
}

static int tz_parse_uint(const char **pp, int max_digits, int *out) {
  const char *p = *pp;
  int val = 0;
  int digits = 0;
  while (*p >= '0' && *p <= '9' && digits < max_digits) {
    val = val * 10 + (*p - '0');
    p++;
    digits++;
  }
  if (digits == 0) return 0;
  *pp = p;
  *out = val;
  return 1;
}

static int tz_parse_name(const char **pp) {
  const char *p = *pp;
  if (*p == '<') {
    p++;
    const char *s = p;
    while (*p && *p != '>') p++;
    if (*p != '>' || p - s < 3) return 0;
    *pp = p + 1;
    return 1;
  }
  const char *s = p;
  while ((*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z')) p++;
  if (p - s < 3) return 0;
  *pp = p;
  return 1;
}

/* Parses POSIX offset `[+-]HH[:MM[:SS]]` and returns seconds west-positive (caller negates for UTC offset). */
static int tz_parse_offset(const char **pp, int *out_sec) {
  const char *p = *pp;
  int sign = 1;
  if (*p == '+') { sign = 1; p++; }
  else if (*p == '-') { sign = -1; p++; }
  int hh = 0, mm = 0, ss = 0;
  if (!tz_parse_uint(&p, 3, &hh) || hh > 167) return 0;
  if (*p == ':') {
    p++;
    if (!tz_parse_uint(&p, 2, &mm) || mm > 59) return 0;
    if (*p == ':') {
      p++;
      if (!tz_parse_uint(&p, 2, &ss) || ss > 59) return 0;
    }
  }
  *pp = p;
  *out_sec = sign * (hh * 3600 + mm * 60 + ss);
  return 1;
}

typedef struct {
  int kind; /* 0 = M, 1 = J, 2 = day (0-based) */
  int m;
  int w;
  int d;
  int day;
  int time_sec;
} PosixRule;

static int tz_parse_rule(const char **pp, PosixRule *r) {
  const char *p = *pp;
  memset(r, 0, sizeof(*r));
  r->time_sec = 7200; /* 02:00:00 default */
  if (*p == 'M') {
    p++;
    r->kind = 0;
    if (!tz_parse_uint(&p, 2, &r->m) || r->m < 1 || r->m > 12) return 0;
    if (*p != '.') return 0;
    p++;
    if (!tz_parse_uint(&p, 1, &r->w) || r->w < 1 || r->w > 5) return 0;
    if (*p != '.') return 0;
    p++;
    if (!tz_parse_uint(&p, 1, &r->d) || r->d > 6) return 0;
  } else if (*p == 'J') {
    p++;
    r->kind = 1;
    if (!tz_parse_uint(&p, 3, &r->day) || r->day < 1 || r->day > 365) return 0;
  } else {
    r->kind = 2;
    if (!tz_parse_uint(&p, 3, &r->day) || r->day > 365) return 0;
  }
  if (*p == '/') {
    p++;
    int tsec = 0;
    if (!tz_parse_offset(&p, &tsec)) return 0;
    r->time_sec = tsec;
  }
  *pp = p;
  return 1;
}

static int64_t tz_rule_to_local_sec(int64_t year, const PosixRule *r) {
  static const int mdays[12] = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};
  int64_t days = 0;
  if (r->kind == 0) {
    int dim = mdays[r->m - 1] + ((r->m == 2 && tz_is_leap(year)) ? 1 : 0);
    int64_t first = tz_days_from_civil(year, (unsigned)r->m, 1);
    int first_dow = (int)((first + 4) % 7);
    if (first_dow < 0) first_dow += 7;
    int delta = (r->d - first_dow + 7) % 7;
    int dom = 1 + delta + (r->w - 1) * 7;
    while (dom > dim) dom -= 7;
    days = first + (dom - 1);
  } else if (r->kind == 1) {
    int64_t jan1 = tz_days_from_civil(year, 1, 1);
    int d = r->day - 1;
    if (tz_is_leap(year) && r->day >= 60) d += 1;
    days = jan1 + d;
  } else {
    days = tz_days_from_civil(year, 1, 1) + r->day;
  }
  return days * 86400LL + (int64_t)r->time_sec;
}

static int tz_eval_posix(const char *tz_str, int64_t instant_sec, int *out_sec) {
  const char *p = tz_str;
  if (!tz_parse_name(&p)) return 0;
  int std_west = 0;
  if (!tz_parse_offset(&p, &std_west)) return 0;
  int std_utoff = -std_west;
  if (*p == '\0') {
    *out_sec = std_utoff;
    return 1;
  }
  if (!tz_parse_name(&p)) return 0;
  int dst_utoff = std_utoff + 3600;
  if (*p != ',' && *p != '\0') {
    int dst_west = 0;
    if (!tz_parse_offset(&p, &dst_west)) return 0;
    dst_utoff = -dst_west;
  }
  if (*p != ',') {
    return 0;
  }
  p++;
  PosixRule start_r, end_r;
  if (!tz_parse_rule(&p, &start_r) || *p != ',') return 0;
  p++;
  if (!tz_parse_rule(&p, &end_r) || *p != '\0') return 0;

  int64_t days = 0;
  tz_floor_div_i64(instant_sec, 86400LL, &days);
  int64_t base_year = tz_year_from_days(days);

  /* Build the 6 transitions for years [base_year - 1, base_year + 1] and pick the latest <= instant_sec. */
  int64_t ts[6];
  int offs[6];
  int n = 0;
  for (int64_t y = base_year - 1; y <= base_year + 1; y++) {
    ts[n] = tz_rule_to_local_sec(y, &start_r) - (int64_t)std_utoff;
    offs[n] = dst_utoff;
    n++;
    ts[n] = tz_rule_to_local_sec(y, &end_r) - (int64_t)dst_utoff;
    offs[n] = std_utoff;
    n++;
  }
  /* Insertion sort by transition time (n = 6). */
  for (int i = 1; i < n; i++) {
    int64_t kt = ts[i];
    int ko = offs[i];
    int j = i - 1;
    while (j >= 0 && ts[j] > kt) {
      ts[j + 1] = ts[j];
      offs[j + 1] = offs[j];
      j--;
    }
    ts[j + 1] = kt;
    offs[j + 1] = ko;
  }
  int result = offs[n - 1]; /* if instant_sec precedes all, wrap from final rule */
  for (int i = 0; i < n; i++) {
    if (ts[i] <= instant_sec) {
      result = offs[i];
    } else {
      break;
    }
  }
  *out_sec = result;
  return 1;
}

static int tz_lookup_buf(const uint8_t *buf, size_t len, int64_t instant_sec, int *out_sec) {
  if (len < 44 || memcmp(buf, "TZif", 4) != 0) return 0;
  uint8_t ver = buf[4];
  if (ver != '2' && ver != '3' && ver != '4') return 0;

  size_t v1_isut = tz_read_be32(buf + 20);
  size_t v1_isstd = tz_read_be32(buf + 24);
  size_t v1_leap = tz_read_be32(buf + 28);
  size_t v1_time = tz_read_be32(buf + 32);
  size_t v1_type = tz_read_be32(buf + 36);
  size_t v1_char = tz_read_be32(buf + 40);

  size_t v1_data = v1_time * 4 + v1_time + v1_type * 6 + v1_char + v1_leap * 8 + v1_isstd + v1_isut;
  if (44 + v1_data + 44 > len) return 0;

  const uint8_t *h2 = buf + 44 + v1_data;
  if (memcmp(h2, "TZif", 4) != 0) return 0;

  size_t isut = tz_read_be32(h2 + 20);
  size_t isstd = tz_read_be32(h2 + 24);
  size_t leap = tz_read_be32(h2 + 28);
  size_t timecnt = tz_read_be32(h2 + 32);
  size_t typecnt = tz_read_be32(h2 + 36);
  size_t charcnt = tz_read_be32(h2 + 40);

  if (typecnt == 0) return 0;
  size_t data_off = (size_t)((h2 + 44) - buf);
  size_t data_sz = timecnt * 8 + timecnt + typecnt * 6 + charcnt + leap * 12 + isstd + isut;
  if (data_off + data_sz > len) return 0;

  const uint8_t *trans_p = buf + data_off;
  const uint8_t *idxs_p = trans_p + timecnt * 8;
  const uint8_t *ttinfo_p = idxs_p + timecnt;
  size_t footer_off = data_off + data_sz;

  if (timecnt == 0 || instant_sec < tz_read_be64s(trans_p)) {
    /* Before first transition or no transitions: check footer first if timecnt == 0. */
    if (timecnt == 0 && footer_off + 2 < len && buf[footer_off] == '\n') {
      size_t fstart = footer_off + 1;
      size_t fend = fstart;
      while (fend < len && buf[fend] != '\n') fend++;
      if (fend < len && fend > fstart && fend - fstart < 128) {
        char fstr[128];
        memcpy(fstr, buf + fstart, fend - fstart);
        fstr[fend - fstart] = '\0';
        if (tz_eval_posix(fstr, instant_sec, out_sec)) return 1;
      }
    }
    /* RFC 8536 §3.2: before first transition (or no transitions without footer), use ttinfo[0]. */
    *out_sec = (int)(int32_t)tz_read_be32(ttinfo_p);
    return 1;
  }

  int64_t last_trans = tz_read_be64s(trans_p + (timecnt - 1) * 8);
  if (instant_sec >= last_trans) {
    if (footer_off + 2 < len && buf[footer_off] == '\n') {
      size_t fstart = footer_off + 1;
      size_t fend = fstart;
      while (fend < len && buf[fend] != '\n') fend++;
      if (fend < len && fend > fstart && fend - fstart < 128) {
        char fstr[128];
        memcpy(fstr, buf + fstart, fend - fstart);
        fstr[fend - fstart] = '\0';
        if (tz_eval_posix(fstr, instant_sec, out_sec)) return 1;
      }
    }
    uint8_t tidx = idxs_p[timecnt - 1];
    if (tidx >= typecnt) return 0;
    *out_sec = (int)(int32_t)tz_read_be32(ttinfo_p + (size_t)tidx * 6);
    return 1;
  }

  /* Binary search for largest i with trans[i] <= instant_sec. */
  size_t lo = 0, hi = timecnt - 1;
  while (lo < hi) {
    size_t mid = lo + (hi - lo + 1) / 2;
    if (tz_read_be64s(trans_p + mid * 8) <= instant_sec) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  uint8_t tidx = idxs_p[lo];
  if (tidx >= typecnt) return 0;
  *out_sec = (int)(int32_t)tz_read_be32(ttinfo_p + (size_t)tidx * 6);
  return 1;
}

static int tz_open_ci(const char *tz) {
  char cur[256] = "/usr/share/zoneinfo";
  const char *p = tz;
  while (*p) {
    const char *slash = strchr(p, '/');
    size_t clen = slash ? (size_t)(slash - p) : strlen(p);
    if (clen == 0 || clen > 128) return -1;
    DIR *dir = opendir(cur);
    if (!dir) return -1;
    char matched[256];
    int found = 0;
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
      if (strlen(ent->d_name) == clen && strncasecmp(ent->d_name, p, clen) == 0) {
        snprintf(matched, sizeof(matched), "%s", ent->d_name);
        found = 1;
        break;
      }
    }
    closedir(dir);
    if (!found) return -1;
    size_t cur_len = strlen(cur);
    int w = snprintf(cur + cur_len, sizeof(cur) - cur_len, "/%s", matched);
    if (w <= 0 || (size_t)w >= sizeof(cur) - cur_len) return -1;
    if (!slash) break;
    p = slash + 1;
  }
  return open(cur, O_RDONLY | O_CLOEXEC);
}

int comma_os_tz_offset_sec(const char *tz, int64_t instant_ms, int *out_sec) {
  if (!tz || !tz[0] || !out_sec) return 0;
  if (strcmp(tz, "UTC") == 0 || strcmp(tz, "Etc/UTC") == 0 || strcmp(tz, "Etc/GMT") == 0) {
    *out_sec = 0;
    return 1;
  }
  if (!tz_valid_iana_name(tz)) return 0;

  char path[256];
  int n = snprintf(path, sizeof(path), "/usr/share/zoneinfo/%s", tz);
  if (n <= 0 || (size_t)n >= sizeof(path)) return 0;

  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0 && errno == ENOENT) {
    fd = tz_open_ci(tz);
  }
  if (fd < 0) return 0;

  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 44 || st.st_size > 262144) {
    close(fd);
    return 0;
  }

  size_t fsz = (size_t)st.st_size;
  uint8_t *buf = (uint8_t *)malloc(fsz);
  if (!buf) {
    close(fd);
    return 0;
  }

  size_t got = 0;
  while (got < fsz) {
    ssize_t r = read(fd, buf + got, fsz - got);
    if (r <= 0) {
      free(buf);
      close(fd);
      return 0;
    }
    got += (size_t)r;
  }
  close(fd);

  int64_t instant_sec = 0;
  tz_floor_div_i64(instant_ms, 1000LL, &instant_sec);
  int ok = tz_lookup_buf(buf, fsz, instant_sec, out_sec);
  free(buf);
  return ok;
}
