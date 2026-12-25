/* macOS native OS bridges (os.pion):
 * - CSPRNG random bytes (arc4random_buf)
 * - Location Services status, authorization request & coordinate read with real CLLocation.timestamp
 *   (CoreLocation via dlopen + objc runtime, strictly mutex-owned)
 * - Calendar permission status & request (EventKit via dlopen + objc runtime)
 * - SleepGuard privileged daemon status, registration, Login Items & XPC hold (ServiceManagement + XPC)
 * - Persistent NotchHost (bridge NDJSON) child process management
 *
 * Uses dlopen + typed objc_msgSend casts so pion.toml needs zero extra framework link flags and arm64 ABI is exact. */
#include <notify.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <dns_sd.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <string.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <xpc/xpc.h>

/* Cryptographically secure random bytes via macOS arc4random_buf. */
int comma_os_random_bytes(unsigned char *buf, int len) {
  if (!buf || len <= 0) return 0;
  arc4random_buf(buf, (size_t)len);
  return 1;
}

/* --- Shared ObjC runtime helpers (strictly mutex-owned) --------------------------------------------------------- */

static pthread_mutex_t comma_cl_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t comma_ek_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t comma_sm_mu = PTHREAD_MUTEX_INITIALIZER;

static void *comma_cl_handle = NULL;
static void *comma_ek_handle = NULL;
static void *comma_sm_handle = NULL;
static id comma_cl_manager = NULL;

/* Must be called with comma_cl_mu held. */
static int comma_ensure_corelocation_locked(void) {
  if (!comma_cl_handle) {
    comma_cl_handle = dlopen("/System/Library/Frameworks/CoreLocation.framework/CoreLocation", RTLD_LAZY);
  }
  return comma_cl_handle != NULL;
}

/* Must be called with comma_ek_mu held. */
static int comma_ensure_eventkit_locked(void) {
  if (!comma_ek_handle) {
    comma_ek_handle = dlopen("/System/Library/Frameworks/EventKit.framework/EventKit", RTLD_LAZY);
  }
  return comma_ek_handle != NULL;
}

/* Must be called with comma_sm_mu held. */
static int comma_ensure_servicemanagement_locked(void) {
  if (!comma_sm_handle) {
    comma_sm_handle = dlopen("/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement", RTLD_LAZY);
  }
  return comma_sm_handle != NULL;
}

/* Must be called with comma_cl_mu held. */
static id comma_get_location_manager_locked(void) {
  if (!comma_ensure_corelocation_locked()) return NULL;
  if (!comma_cl_manager) {
    Class cls = objc_getClass("CLLocationManager");
    if (!cls) return NULL;
    id alloced = ((id (*)(Class, SEL))objc_msgSend)(cls, sel_registerName("alloc"));
    if (!alloced) return NULL;
    comma_cl_manager = ((id (*)(id, SEL))objc_msgSend)(alloced, sel_registerName("init"));
  }
  return comma_cl_manager;
}

/* Must be called with comma_cl_mu held. */
static int comma_location_status_locked(void) {
  if (!comma_ensure_corelocation_locked()) return 0;
  Class cls = objc_getClass("CLLocationManager");
  if (!cls) return 0;
  BOOL enabled = ((BOOL (*)(Class, SEL))objc_msgSend)(cls, sel_registerName("locationServicesEnabled"));
  if (!enabled) return 2;
  int st = ((int (*)(Class, SEL))objc_msgSend)(cls, sel_registerName("authorizationStatus"));
  switch (st) {
    case 0: return 1; /* kCLAuthorizationStatusNotDetermined */
    case 1: return 3; /* kCLAuthorizationStatusRestricted */
    case 2: return 2; /* kCLAuthorizationStatusDenied */
    case 3:           /* kCLAuthorizationStatusAuthorizedAlways */
    case 4: return 4; /* kCLAuthorizationStatusAuthorizedWhenInUse */
    default: return 0;
  }
}

/* Must be called with comma_cl_mu held. */
static int comma_location_request_locked(void) {
  id mgr = comma_get_location_manager_locked();
  if (!mgr) return 0;
  SEL sel_when_in_use = sel_registerName("requestWhenInUseAuthorization");
  if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(mgr, sel_registerName("respondsToSelector:"), sel_when_in_use)) {
    ((void (*)(id, SEL))objc_msgSend)(mgr, sel_when_in_use);
    return 1;
  }
  SEL sel_start = sel_registerName("startUpdatingLocation");
  SEL sel_stop = sel_registerName("stopUpdatingLocation");
  ((void (*)(id, SEL))objc_msgSend)(mgr, sel_start);
  ((void (*)(id, SEL))objc_msgSend)(mgr, sel_stop);
  return 1;
}

/* Permission status codes matching hostapi::PermissionStatus:
 * 0 = Unsupported/Unknown, 1 = NotDetermined, 2 = Denied, 3 = Restricted, 4 = Granted */
int comma_os_location_status(void) {
  pthread_mutex_lock(&comma_cl_mu);
  int st = comma_location_status_locked();
  pthread_mutex_unlock(&comma_cl_mu);
  return st;
}

int comma_os_location_request(void) {
  pthread_mutex_lock(&comma_cl_mu);
  int ok = comma_location_request_locked();
  pthread_mutex_unlock(&comma_cl_mu);
  return ok;
}

typedef struct {
  double latitude;
  double longitude;
} CommaCoord2D;

/* Reads the device's current coordinates AND real CLLocation.timestamp (Unix ms) on the dedicated location worker.
 * All CLLocationManager lifecycle & queries are serialized under comma_cl_mu.
 * Returns 1 on success, -1 if permission denied/restricted, 0 if unavailable/timed out. */
int comma_os_location_read(double *lat, double *lon, double *acc, long long *ts_ms, int timeout_ms, int prompt) {
  if (!lat || !lon || !acc || !ts_ms) return 0;

  pthread_mutex_lock(&comma_cl_mu);
  int st = comma_location_status_locked();
  if (st == 2 || st == 3) {
    pthread_mutex_unlock(&comma_cl_mu);
    return -1;
  }
  /* An automatic read must never ask, even if the grant changed while queued. */
  if (!prompt && st != 4) {
    pthread_mutex_unlock(&comma_cl_mu);
    return 0;
  }
  id mgr = comma_get_location_manager_locked();
  if (!mgr) {
    pthread_mutex_unlock(&comma_cl_mu);
    return 0;
  }
  if (st == 1) {
    comma_location_request_locked();
  }
  SEL sel_loc = sel_registerName("location");
  SEL sel_coord = sel_registerName("coordinate");
  SEL sel_hacc = sel_registerName("horizontalAccuracy");
  SEL sel_ts = sel_registerName("timestamp");
  SEL sel_epoch = sel_registerName("timeIntervalSince1970");
  SEL sel_start = sel_registerName("startUpdatingLocation");
  SEL sel_stop = sel_registerName("stopUpdatingLocation");

  ((void (*)(id, SEL))objc_msgSend)(mgr, sel_start);
  pthread_mutex_unlock(&comma_cl_mu);

  int elapsed = 0;
  int limit = timeout_ms > 0 ? timeout_ms : 6000;
  int result = 0;
  while (elapsed < limit) {
    pthread_mutex_lock(&comma_cl_mu);
    int cur = comma_location_status_locked();
    if (cur == 2 || cur == 3) {
      pthread_mutex_unlock(&comma_cl_mu);
      result = -1;
      break;
    }
    id loc = ((id (*)(id, SEL))objc_msgSend)(mgr, sel_loc);
    if (loc) {
      double hacc = ((double (*)(id, SEL))objc_msgSend)(loc, sel_hacc);
      if (hacc >= 0.0) {
        CommaCoord2D c = ((CommaCoord2D (*)(id, SEL))objc_msgSend)(loc, sel_coord);
        long long sample_ms = (long long)time(NULL) * 1000LL;
        id ts_obj = ((id (*)(id, SEL))objc_msgSend)(loc, sel_ts);
        if (ts_obj) {
          double secs = ((double (*)(id, SEL))objc_msgSend)(ts_obj, sel_epoch);
          if (secs > 0.0) {
            sample_ms = (long long)(secs * 1000.0);
          }
        }
        *lat = c.latitude;
        *lon = c.longitude;
        *acc = hacc;
        *ts_ms = sample_ms;
        pthread_mutex_unlock(&comma_cl_mu);
        result = 1;
        break;
      }
    }
    pthread_mutex_unlock(&comma_cl_mu);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    elapsed += 50;
  }

  pthread_mutex_lock(&comma_cl_mu);
  ((void (*)(id, SEL))objc_msgSend)(mgr, sel_stop);
  pthread_mutex_unlock(&comma_cl_mu);
  return result;
}

/* --- Calendar (EventKit) ---------------------------------------------------------------------------------------- */

int comma_os_calendar_status(void) {
  pthread_mutex_lock(&comma_ek_mu);
  if (!comma_ensure_eventkit_locked()) {
    pthread_mutex_unlock(&comma_ek_mu);
    return 0;
  }
  Class cls = objc_getClass("EKEventStore");
  if (!cls) {
    pthread_mutex_unlock(&comma_ek_mu);
    return 0;
  }
  /* EKEntityTypeEvent = 0 */
  long st = ((long (*)(Class, SEL, unsigned long))objc_msgSend)(
      cls, sel_registerName("authorizationStatusForEntityType:"), 0UL);
  pthread_mutex_unlock(&comma_ek_mu);
  switch (st) {
    case 0: return 1; /* EKAuthorizationStatusNotDetermined */
    case 1: return 3; /* EKAuthorizationStatusRestricted */
    case 2: return 2; /* EKAuthorizationStatusDenied */
    case 3: return 4; /* EKAuthorizationStatusFullAccess / Authorized */
    case 4: return 1; /* EKAuthorizationStatusWriteOnly: upgradeable via full-access prompt (Permissions.swift:130) */
    default: return 0;
  }
}

/* Standard Apple global Objective-C block ABI for EventKit completion callback (works in pure C without -fblocks). */
struct CommaBlockDesc {
  unsigned long reserved;
  unsigned long size;
};

struct CommaGlobalBlock {
  void *isa;
  int flags;
  int reserved;
  void (*invoke)(void *, signed char, id);
  struct CommaBlockDesc *descriptor;
};

static void comma_ek_noop_completion(void *block, signed char granted, id err) {
  (void)block;
  (void)granted;
  (void)err;
}

static struct CommaBlockDesc comma_ek_block_desc = {0UL, sizeof(struct CommaGlobalBlock)};

int comma_os_calendar_request(void) {
  pthread_mutex_lock(&comma_ek_mu);
  if (!comma_ensure_eventkit_locked()) {
    pthread_mutex_unlock(&comma_ek_mu);
    return 0;
  }
  Class cls = objc_getClass("EKEventStore");
  if (!cls) {
    pthread_mutex_unlock(&comma_ek_mu);
    return 0;
  }
  void *global_isa = dlsym(RTLD_DEFAULT, "_NSConcreteGlobalBlock");
  if (!global_isa) {
    pthread_mutex_unlock(&comma_ek_mu);
    return 0;
  }

  static struct CommaGlobalBlock completion;
  completion.isa = global_isa;
  completion.flags = (1 << 28); /* BLOCK_IS_GLOBAL */
  completion.reserved = 0;
  completion.invoke = comma_ek_noop_completion;
  completion.descriptor = &comma_ek_block_desc;

  id alloced = ((id (*)(Class, SEL))objc_msgSend)(cls, sel_registerName("alloc"));
  if (!alloced) {
    pthread_mutex_unlock(&comma_ek_mu);
    return 0;
  }
  id store = ((id (*)(id, SEL))objc_msgSend)(alloced, sel_registerName("init"));
  if (!store) {
    pthread_mutex_unlock(&comma_ek_mu);
    return 0;
  }

  SEL sel_full = sel_registerName("requestFullAccessToEventsWithCompletion:");
  SEL sel_legacy = sel_registerName("requestAccessToEntityType:completion:");
  int ok = 0;
  if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(store, sel_registerName("respondsToSelector:"), sel_full)) {
    ((void (*)(id, SEL, void *))objc_msgSend)(store, sel_full, &completion);
    ok = 1;
  } else if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(store, sel_registerName("respondsToSelector:"), sel_legacy)) {
    ((void (*)(id, SEL, unsigned long, void *))objc_msgSend)(store, sel_legacy, 0UL, &completion);
    ok = 1;
  }
  ((void (*)(id, SEL))objc_msgSend)(store, sel_registerName("release"));
  pthread_mutex_unlock(&comma_ek_mu);
  return ok;
}

/* --- SleepGuard privileged daemon (SMAppService + XPC, matching native/macos/SleepGuard/src/sleep_guard.mm) ----- */

static dispatch_queue_t comma_sg_queue = NULL;
static xpc_connection_t comma_sg_conn = NULL;
static char comma_sg_connected_service[256] = {0};

static int comma_sg_bundle_info(char *plist_name, size_t plist_sz, char *service_name, size_t service_sz) {
  Class ns_bundle = objc_getClass("NSBundle");
  if (!ns_bundle) return 0;
  id main_bundle = ((id (*)(Class, SEL))objc_msgSend)(ns_bundle, sel_registerName("mainBundle"));
  if (!main_bundle) return 0;
  id bid_obj = ((id (*)(id, SEL))objc_msgSend)(main_bundle, sel_registerName("bundleIdentifier"));
  id bpath_obj = ((id (*)(id, SEL))objc_msgSend)(main_bundle, sel_registerName("bundlePath"));
  if (!bid_obj || !bpath_obj) return 0;
  const char *bid = ((const char *(*)(id, SEL))objc_msgSend)(bid_obj, sel_registerName("UTF8String"));
  const char *bpath = ((const char *(*)(id, SEL))objc_msgSend)(bpath_obj, sel_registerName("UTF8String"));
  if (!bid || !bid[0] || !bpath || !bpath[0]) return 0;

  char daemon_plist_path[1024];
  int n_svc = snprintf(service_name, service_sz, "%s.sleep-guard", bid);
  int n_pl = snprintf(plist_name, plist_sz, "%s.sleep-guard.plist", bid);
  int n_full = snprintf(daemon_plist_path, sizeof(daemon_plist_path), "%s/Contents/Library/LaunchDaemons/%s", bpath, plist_name);
  if (n_svc <= 0 || (size_t)n_svc >= service_sz || n_pl <= 0 || (size_t)n_pl >= plist_sz || n_full <= 0 || (size_t)n_full >= sizeof(daemon_plist_path)) {
    return 0;
  }
  struct stat st;
  if (stat(daemon_plist_path, &st) != 0) {
    /* Daemon plist is not packaged in this build: honestly report unavailable (never fake with IOPMAssertion). */
    return 0;
  }
  return 1;
}

static int comma_sg_map_status(long sm_status) {
  switch (sm_status) {
    case 1: return 3; /* SMAppServiceStatusEnabled -> available */
    case 2: return 2; /* SMAppServiceStatusRequiresApproval -> requires-approval */
    case 0:           /* SMAppServiceStatusNotRegistered */
    case 3:           /* SMAppServiceStatusNotFound */
    default: return 1; /* not-registered */
  }
}

static id comma_sg_daemon_locked(const char *plist_name) {
  if (!comma_ensure_servicemanagement_locked()) return NULL;
  Class cls = objc_getClass("SMAppService");
  Class ns_str = objc_getClass("NSString");
  if (!cls || !ns_str) return NULL;
  SEL sel_daemon = sel_registerName("daemonServiceWithPlistName:");
  if (!((BOOL (*)(Class, SEL, SEL))objc_msgSend)(cls, sel_registerName("respondsToSelector:"), sel_daemon)) {
    return NULL;
  }
  id ns_plist = ((id (*)(Class, SEL, const char *))objc_msgSend)(ns_str, sel_registerName("stringWithUTF8String:"), plist_name);
  if (!ns_plist) return NULL;
  return ((id (*)(Class, SEL, id))objc_msgSend)(cls, sel_daemon, ns_plist);
}

/* Returns: 0 = unavailable, 1 = not-registered, 2 = requires-approval, 3 = available */
int comma_os_sleep_guard_status(void) {
  char plist_name[256];
  char service_name[256];
  if (!comma_sg_bundle_info(plist_name, sizeof(plist_name), service_name, sizeof(service_name))) {
    return 0;
  }
  pthread_mutex_lock(&comma_sm_mu);
  id daemon = comma_sg_daemon_locked(plist_name);
  if (!daemon) {
    pthread_mutex_unlock(&comma_sm_mu);
    return 0;
  }
  long st = ((long (*)(id, SEL))objc_msgSend)(daemon, sel_registerName("status"));
  pthread_mutex_unlock(&comma_sm_mu);
  return comma_sg_map_status(st);
}

int comma_os_sleep_guard_register(void) {
  char plist_name[256];
  char service_name[256];
  if (!comma_sg_bundle_info(plist_name, sizeof(plist_name), service_name, sizeof(service_name))) {
    return 0;
  }
  pthread_mutex_lock(&comma_sm_mu);
  id daemon = comma_sg_daemon_locked(plist_name);
  if (!daemon) {
    pthread_mutex_unlock(&comma_sm_mu);
    return 0;
  }
  id err = NULL;
  ((BOOL (*)(id, SEL, id *))objc_msgSend)(daemon, sel_registerName("registerAndReturnError:"), &err);
  long st = ((long (*)(id, SEL))objc_msgSend)(daemon, sel_registerName("status"));
  pthread_mutex_unlock(&comma_sm_mu);
  return comma_sg_map_status(st);
}

int comma_os_sleep_guard_open_login_items(void) {
  pthread_mutex_lock(&comma_sm_mu);
  if (!comma_ensure_servicemanagement_locked()) {
    pthread_mutex_unlock(&comma_sm_mu);
    return 0;
  }
  Class cls = objc_getClass("SMAppService");
  SEL sel_open = sel_registerName("openSystemSettingsLoginItems");
  int ok = 0;
  if (cls && ((BOOL (*)(Class, SEL, SEL))objc_msgSend)(cls, sel_registerName("respondsToSelector:"), sel_open)) {
    ((void (*)(Class, SEL))objc_msgSend)(cls, sel_open);
    ok = 1;
  }
  pthread_mutex_unlock(&comma_sm_mu);
  return ok;
}

/* XPC event handler block (no -fblocks required). */
struct CommaXpcEventBlock {
  void *isa;
  int flags;
  int reserved;
  void (*invoke)(void *, xpc_object_t);
  struct CommaBlockDesc *descriptor;
};

static void comma_sg_xpc_noop_handler(void *block, xpc_object_t event) {
  (void)block;
  (void)event;
}

static struct CommaBlockDesc comma_sg_xpc_block_desc = {0UL, sizeof(struct CommaXpcEventBlock)};

int comma_os_sleep_guard_set(int disable) {
  char plist_name[256];
  char service_name[256];
  if (!comma_sg_bundle_info(plist_name, sizeof(plist_name), service_name, sizeof(service_name))) {
    return disable ? 0 : 1;
  }
  pthread_mutex_lock(&comma_sm_mu);
  if (!disable && !comma_sg_conn) {
    pthread_mutex_unlock(&comma_sm_mu);
    return 1;
  }
  if (!comma_sg_queue) {
    comma_sg_queue = dispatch_queue_create("comma.sleep-guard", DISPATCH_QUEUE_SERIAL);
  }
  if (!comma_sg_conn || strcmp(comma_sg_connected_service, service_name) != 0) {
    if (comma_sg_conn) {
      xpc_connection_cancel(comma_sg_conn);
      xpc_release(comma_sg_conn);
      comma_sg_conn = NULL;
    }
    strncpy(comma_sg_connected_service, service_name, sizeof(comma_sg_connected_service) - 1);
    comma_sg_connected_service[sizeof(comma_sg_connected_service) - 1] = 0;
    comma_sg_conn = xpc_connection_create_mach_service(service_name, comma_sg_queue, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    if (!comma_sg_conn) {
      pthread_mutex_unlock(&comma_sm_mu);
      return 0;
    }
    void *global_isa = dlsym(RTLD_DEFAULT, "_NSConcreteGlobalBlock");
    if (global_isa) {
      static struct CommaXpcEventBlock xpc_handler;
      xpc_handler.isa = global_isa;
      xpc_handler.flags = (1 << 28);
      xpc_handler.reserved = 0;
      xpc_handler.invoke = comma_sg_xpc_noop_handler;
      xpc_handler.descriptor = &comma_sg_xpc_block_desc;
      xpc_connection_set_event_handler(comma_sg_conn, (xpc_handler_t)&xpc_handler);
    }
    xpc_connection_resume(comma_sg_conn);
  }
  xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
  xpc_dictionary_set_bool(msg, "disable", disable != 0);
  xpc_object_t reply = xpc_connection_send_message_with_reply_sync(comma_sg_conn, msg);
  xpc_release(msg);
  int ok = 0;
  if (reply) {
    if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY) {
      ok = xpc_dictionary_get_bool(reply, "ok") ? 1 : 0;
    } else if (reply == XPC_ERROR_CONNECTION_INVALID) {
      xpc_connection_cancel(comma_sg_conn);
      xpc_release(comma_sg_conn);
      comma_sg_conn = NULL;
    }
    xpc_release(reply);
  }
  pthread_mutex_unlock(&comma_sm_mu);
  return ok;
}

/* --- Persistent NotchHost child process management -------------------------------------- */

static pthread_mutex_t comma_helper_mu = PTHREAD_MUTEX_INITIALIZER;
static pid_t comma_notch_pid = -1;
static int comma_notch_stdin = -1;
static int comma_notch_stdout = -1;
static char comma_notch_prog[1024] = {0};

static int64_t comma_monotonic_ms(void) {
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static int comma_json_has_kv(const char *line, const char *key, const char *val) {
  char pat1[128];
  char pat2[128];
  int n1 = snprintf(pat1, sizeof(pat1), "\"%s\":\"%s\"", key, val);
  int n2 = snprintf(pat2, sizeof(pat2), "\"%s\": \"%s\"", key, val);
  if (n1 > 0 && (size_t)n1 < sizeof(pat1) && strstr(line, pat1) != NULL) return 1;
  if (n2 > 0 && (size_t)n2 < sizeof(pat2) && strstr(line, pat2) != NULL) return 1;
  return 0;
}

static int comma_extract_json_id(const char *json_line, char *out, size_t out_cap) {
  if (!json_line || !out || out_cap < 2) return 0;
  const char *p = strstr(json_line, "\"id\"");
  if (!p) return 0;
  p += 4;
  while (*p == ' ' || *p == '\t' || *p == ':') p++;
  if (*p != '"') return 0;
  p++;
  size_t i = 0;
  while (p[i] && p[i] != '"' && i + 1 < out_cap) {
    out[i] = p[i];
    i++;
  }
  if (p[i] != '"' || i == 0) return 0;
  out[i] = '\0';
  return 1;
}

static int comma_read_stdout_until(int fd, int timeout_ms,
                                   int (*match_line)(const char *line, void *ctx),
                                   void *ctx) {
  if (fd < 0 || !match_line) return 0;
  int64_t deadline = comma_monotonic_ms() + (int64_t)timeout_ms;
  char buf[8192];
  size_t used = 0;
  for (;;) {
    int64_t now = comma_monotonic_ms();
    int rem = (now >= deadline) ? 0 : (int)(deadline - now);
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, rem);
    if (pr < 0) {
      if (errno == EINTR) continue;
      return 0;
    }
    if (pr == 0) return 0;
    if (pfd.revents & (POLLIN | POLLHUP)) {
      ssize_t n = read(fd, buf + used, sizeof(buf) - 1 - used);
      if (n < 0) {
        if (errno == EINTR) continue;
        return 0;
      }
      if (n == 0) {
        /* Leave child reaping strictly to comma_stop_child_locked (single reaping owner). */
        return 0;
      }
      used += (size_t)n;
      buf[used] = '\0';
      char *start = buf;
      char *nl = NULL;
      while ((nl = strchr(start, '\n')) != NULL) {
        *nl = '\0';
        int r = match_line(start, ctx);
        if (r > 0) return 1;
        if (r < 0) return 0;
        start = nl + 1;
      }
      size_t left = (size_t)(buf + used - start);
      if (left >= sizeof(buf) - 1) return 0;
      if (left > 0 && start != buf) memmove(buf, start, left);
      used = left;
      buf[used] = '\0';
    } else if (pfd.revents & (POLLERR | POLLNVAL)) {
      return 0;
    }
  }
}

static int comma_match_notch_ack(const char *line, void *ctx) {
  const char *want_id = (const char *)ctx;
  if (!want_id || !want_id[0]) return -1;
  if (!comma_json_has_kv(line, "id", want_id)) return 0;
  if (comma_json_has_kv(line, "type", "error")) return -1;
  return 1;
}

static void comma_stop_child_locked(pid_t *pid_slot, int *in_fd_slot, int *out_fd_slot) {
  if (*in_fd_slot >= 0) {
    close(*in_fd_slot);
    *in_fd_slot = -1;
  }
  if (out_fd_slot && *out_fd_slot >= 0) {
    close(*out_fd_slot);
    *out_fd_slot = -1;
  }
  if (*pid_slot > 0) {
    int status = 0;
    pid_t wr = waitpid(*pid_slot, &status, WNOHANG);
    if (wr > 0 || (wr < 0 && errno == ECHILD)) {
      *pid_slot = -1;
      return;
    }
    kill(*pid_slot, SIGTERM);
    for (int i = 0; i < 20; i++) {
      wr = waitpid(*pid_slot, &status, WNOHANG);
      if (wr > 0 || (wr < 0 && errno == ECHILD)) {
        *pid_slot = -1;
        return;
      }
      usleep(10000);
    }
    wr = waitpid(*pid_slot, &status, WNOHANG);
    if (wr > 0 || (wr < 0 && errno == ECHILD)) {
      *pid_slot = -1;
      return;
    }
    kill(*pid_slot, SIGKILL);
    (void)waitpid(*pid_slot, &status, 0);
    *pid_slot = -1;
  }
}

static void comma_close_pipe(int fds[2]) {
  if (fds[0] >= 0) close(fds[0]);
  if (fds[1] >= 0) close(fds[1]);
  fds[0] = -1;
  fds[1] = -1;
}

/* A pipe whose both ends are close-on-exec (macOS has no pipe2), or 0 with nothing left open. */
static int comma_pipe_cloexec(int fds[2]) {
  if (pipe(fds) != 0) {
    fds[0] = -1;
    fds[1] = -1;
    return 0;
  }
  if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) != 0 || fcntl(fds[1], F_SETFD, FD_CLOEXEC) != 0) {
    comma_close_pipe(fds);
    return 0;
  }
  return 1;
}

static int comma_spawn_with_pipes_locked(const char *prog, char *const argv[], pid_t *pid_slot, int *in_fd_slot, int *out_fd_slot) {
  /* Close-on-exec on every end, or no child at all: the persistent child's pipes are not inherited by any program
   * started later (the synch daemon outlives Comma), so the child sees EOF when Comma ends. dup2 below clears the flag
   * on the child's own stdin and stdout only. */
  int in_fds[2] = {-1, -1};
  int out_fds[2] = {-1, -1};
  if (!comma_pipe_cloexec(in_fds)) return 0;
  if (out_fd_slot && !comma_pipe_cloexec(out_fds)) {
    comma_close_pipe(in_fds);
    return 0;
  }
  pid_t pid = fork();
  if (pid < 0) {
    comma_close_pipe(in_fds);
    comma_close_pipe(out_fds);
    return 0;
  }
  if (pid == 0) {
    dup2(in_fds[0], STDIN_FILENO);
    close(in_fds[0]);
    close(in_fds[1]);
    if (out_fd_slot) {
      dup2(out_fds[1], STDOUT_FILENO);
      close(out_fds[0]);
      close(out_fds[1]);
    }
    execv(prog, argv);
    _exit(127);
  }
  close(in_fds[0]);
#ifdef F_SETNOSIGPIPE
  (void)fcntl(in_fds[1], F_SETNOSIGPIPE, 1);
#endif
  *pid_slot = pid;
  *in_fd_slot = in_fds[1];
  if (out_fd_slot) {
    close(out_fds[1]);
    *out_fd_slot = out_fds[0];
  }
  return 1;
}

/* Ensures persistent NotchHost child is running, writes an NDJSON `bridge` request line to its stdin,
 * and waits up to 2s via poll(2) on its stdout pipe for a matching non-error ack line with the same `id`.
 * On exec failure, early exit, EOF, error response, or timeout, cleans up the child and returns 0. */
int comma_os_notch_send_bridge(const char *prog, const char *json_line) {
  if (!prog || !prog[0] || !json_line || !json_line[0]) return 0;
  char msg_id[64];
  if (!comma_extract_json_id(json_line, msg_id, sizeof(msg_id))) return 0;
  pthread_mutex_lock(&comma_helper_mu);
  int alive = 0;
  if (comma_notch_pid > 0 && comma_notch_stdin >= 0 && comma_notch_stdout >= 0 && strcmp(comma_notch_prog, prog) == 0) {
    int st = 0;
    if (waitpid(comma_notch_pid, &st, WNOHANG) == 0) {
      alive = 1;
    } else {
      comma_notch_pid = -1;
      close(comma_notch_stdin);
      comma_notch_stdin = -1;
      close(comma_notch_stdout);
      comma_notch_stdout = -1;
    }
  }
  if (!alive) {
    comma_stop_child_locked(&comma_notch_pid, &comma_notch_stdin, &comma_notch_stdout);
    char *argv[] = {(char *)prog, NULL};
    if (!comma_spawn_with_pipes_locked(prog, argv, &comma_notch_pid, &comma_notch_stdin, &comma_notch_stdout)) {
      comma_notch_prog[0] = 0;
      pthread_mutex_unlock(&comma_helper_mu);
      return 0;
    }
    strncpy(comma_notch_prog, prog, sizeof(comma_notch_prog) - 1);
    comma_notch_prog[sizeof(comma_notch_prog) - 1] = 0;
  }
  size_t len = strlen(json_line);
  size_t off = 0;
  int ok = 1;
  while (off < len) {
    ssize_t n = write(comma_notch_stdin, json_line + off, len - off);
    if (n <= 0) {
      if (n < 0 && errno == EINTR) continue;
      ok = 0;
      break;
    }
    off += (size_t)n;
  }
  if (ok) {
    ok = comma_read_stdout_until(comma_notch_stdout, 2000, comma_match_notch_ack, msg_id);
  }
  if (!ok) {
    comma_stop_child_locked(&comma_notch_pid, &comma_notch_stdin, &comma_notch_stdout);
    comma_notch_prog[0] = 0;
  }
  pthread_mutex_unlock(&comma_helper_mu);
  return ok;
}

int comma_os_notch_stop(void) {
  pthread_mutex_lock(&comma_helper_mu);
  comma_stop_child_locked(&comma_notch_pid, &comma_notch_stdin, &comma_notch_stdout);
  comma_notch_prog[0] = 0;
  pthread_mutex_unlock(&comma_helper_mu);
  return 1;
}

/* The local network receiver's listener (nearby_io.pion `lan_serve`, lan-platform.ts `server.listen(0)`): every
 * interface, IPv6 and IPv4 on one socket (IPV6_V6ONLY off), a free port, non-blocking; -1 where IPv6 is off, and the
 * caller listens on IPv4 alone. */
int comma_os_listen_any(int *port_out) {
  int fd = socket(AF_INET6, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  int off = 0, one = 1;
  /* close-on-exec: a helper spawned later must not keep the port open after the receiver stops */
  int fl = fcntl(fd, F_GETFL, 0);
  if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 || setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off)) != 0 ||
      fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) != 0) {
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

/* --- In-process Bonjour advertisement (DNSServiceRegister, mDNSResponder IPC) ----------------------------------- */

static pthread_mutex_t comma_bonjour_mu = PTHREAD_MUTEX_INITIALIZER;
static DNSServiceRef comma_bonjour_ref = NULL;

/* Registers a Bonjour service in-process (replaces `/usr/bin/dns-sd -R` child).
 * Sets FD_CLOEXEC on the mDNSResponder IPC socket so long-lived children (e.g. synch) cannot inherit it and keep the
 * advertisement alive after Comma exits or is killed. Returns 1 on success, 0 on error. */
int comma_os_bonjour_start(const char *name, const char *regtype, int port, const char *lan_id, const char *airdrop) {
  if (!name || !name[0] || !regtype || !regtype[0] || port <= 0 || port > 65535) return 0;

  pthread_mutex_lock(&comma_bonjour_mu);
  if (comma_bonjour_ref) {
    DNSServiceRefDeallocate(comma_bonjour_ref);
    comma_bonjour_ref = NULL;
  }

  TXTRecordRef txt;
  TXTRecordCreate(&txt, 0, NULL);
  DNSServiceErrorType txt_err = TXTRecordSetValue(&txt, "v", 1, "1");
  if (txt_err == kDNSServiceErr_NoError && lan_id && lan_id[0]) {
    size_t id_len = strlen(lan_id);
    if (id_len <= 255) {
      txt_err = TXTRecordSetValue(&txt, "id", (uint8_t)id_len, lan_id);
    } else {
      txt_err = kDNSServiceErr_BadParam;
    }
  }
  if (txt_err == kDNSServiceErr_NoError && airdrop && airdrop[0]) {
    size_t ad_len = strlen(airdrop);
    if (ad_len <= 255) {
      txt_err = TXTRecordSetValue(&txt, "airdrop", (uint8_t)ad_len, airdrop);
    } else {
      txt_err = kDNSServiceErr_BadParam;
    }
  }
  if (txt_err != kDNSServiceErr_NoError) {
    TXTRecordDeallocate(&txt);
    pthread_mutex_unlock(&comma_bonjour_mu);
    return 0;
  }

  DNSServiceRef ref = NULL;
  DNSServiceErrorType err = DNSServiceRegister(
      &ref,
      0,
      kDNSServiceInterfaceIndexAny,
      name,
      regtype,
      "local.",
      NULL,
      htons((uint16_t)port),
      TXTRecordGetLength(&txt),
      TXTRecordGetBytesPtr(&txt),
      NULL,
      NULL);
  TXTRecordDeallocate(&txt);
  if (err != kDNSServiceErr_NoError || !ref) {
    if (ref) DNSServiceRefDeallocate(ref);
    pthread_mutex_unlock(&comma_bonjour_mu);
    return 0;
  }

  int fd = DNSServiceRefSockFD(ref);
  if (fd >= 0) {
    int fl = fcntl(fd, F_GETFD);
    if (fl >= 0) {
      (void)fcntl(fd, F_SETFD, fl | FD_CLOEXEC);
    } else {
      (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
  }

  comma_bonjour_ref = ref;
  pthread_mutex_unlock(&comma_bonjour_mu);
  return 1;
}

int comma_os_bonjour_stop(void) {
  pthread_mutex_lock(&comma_bonjour_mu);
  if (comma_bonjour_ref) {
    DNSServiceRefDeallocate(comma_bonjour_ref);
    comma_bonjour_ref = NULL;
  }
  pthread_mutex_unlock(&comma_bonjour_mu);
  return 1;
}

/* Returns UTC offset in seconds (east of UTC is positive) for an IANA timezone at `instant_ms` (Unix ms).
 * Returns 1 on success and writes `*out_sec`, or 0 if invalid/unknown. */
int comma_os_tz_offset_sec(const char *tz, int64_t instant_ms, int *out_sec) {
  if (!tz || !tz[0] || !out_sec) return 0;
  if (strcmp(tz, "UTC") == 0 || strcmp(tz, "Etc/UTC") == 0 || strcmp(tz, "Etc/GMT") == 0) {
    *out_sec = 0;
    return 1;
  }
  size_t len = 0;
  int prev_slash = 1;
  for (const unsigned char *p = (const unsigned char *)tz; *p; p++) {
    unsigned char c = *p;
    if (++len > 128) return 0;
    if (c == '/') {
      if (prev_slash) return 0;
      prev_slash = 1;
    } else if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
               c == '_' || c == '+' || c == '-' || c == '.') {
      prev_slash = 0;
    } else {
      return 0;
    }
  }
  if (prev_slash) return 0;
  if (strstr(tz, "..") != NULL) return 0;

  CFStringRef cf_name = CFStringCreateWithCString(kCFAllocatorDefault, tz, kCFStringEncodingUTF8);
  if (!cf_name) return 0;
  CFTimeZoneRef cf_tz = CFTimeZoneCreateWithName(kCFAllocatorDefault, cf_name, false);
  CFRelease(cf_name);
  if (!cf_tz) return 0;

  CFAbsoluteTime at = (double)instant_ms / 1000.0 - kCFAbsoluteTimeIntervalSince1970;
  *out_sec = (int)CFTimeZoneGetSecondsFromGMT(cf_tz, at);
  CFRelease(cf_tz);
  return 1;
}

// A child forked while another thread first uses the system's notification library (getpwuid, AppKit's start) is killed
// before it runs its program: libSystem finds that library half set up in the child. Pion's std/proc forks, so it is set
// up here, before main and any other thread. To go once std/proc no longer forks unprepared on macOS.
__attribute__((constructor)) static void comma_ready_to_fork(void) { (void)notify_is_valid_token(0); }
