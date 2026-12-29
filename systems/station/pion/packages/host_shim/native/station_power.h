// Included once by station_host.c. Keep native watchers independent of the Pion runtime.
int sth_power_state_step(int cur, int ev, int caps_ok, uint32_t caps, int prevent_sleep) {
    switch (ev) {
    case STH_PWR_EV_WILL_SLEEP:
        return STH_POWER_SLEEP;
    case STH_PWR_EV_INIT:
    case STH_PWR_EV_WILL_NOT_SLEEP:
    case STH_PWR_EV_HAS_POWERED_ON:
        // An awake Mac can lack Graphics at startup with no display or the screen off.
        // On wake the registry can still show the previous dark capabilities.
        return STH_POWER_FULL;
    case STH_PWR_EV_PAUSED_RECHECK:
        if (!caps_ok || (caps & STH_PM_CAP_GRAPHICS) || prevent_sleep) return STH_POWER_FULL;
        return cur;
    }
    return cur;
}

#ifdef __APPLE__
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFDictionary.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <dlfcn.h>
#include <poll.h>
#include <sys/socket.h>

#define STH_CF(X) X(CFRunLoopGetCurrent) X(CFRunLoopAddSource) X(CFRunLoopRemoveSource) \
    X(CFRunLoopRun) X(CFRunLoopStop) X(CFRunLoopObserverCreate) X(CFRunLoopAddObserver) \
    X(CFRunLoopTimerCreate) X(CFRunLoopAddTimer) X(CFRunLoopTimerInvalidate) \
    X(CFAbsoluteTimeGetCurrent) X(CFDictionaryGetValue) \
    X(CFRelease) X(CFStringCreateWithCString) X(CFNumberGetValue) X(CFGetTypeID) X(CFNumberGetTypeID)
#define STH_IO(X) X(IOServiceMatching) X(IOServiceGetMatchingService) X(IORegistryEntryCreateCFProperty) \
    X(IOObjectRelease) X(IORegisterForSystemPower) X(IODeregisterForSystemPower) X(IOServiceClose) \
    X(IOAllowPowerChange) X(IOPMCopyAssertionsStatus) X(IONotificationPortDestroy) \
    X(IONotificationPortGetRunLoopSource)
typedef struct sth_power {
#define FIELD(sym) __typeof__(&sym) sym;
    STH_CF(FIELD)
    STH_IO(FIELD)
#undef FIELD
    int sp[2], state, ready;
    pthread_t thread;
    pthread_cond_t started;
    pthread_mutex_t lock;
    CFRunLoopRef loop;
    CFRunLoopTimerRef timer;
    CFStringRef mode, key, prevent, network;
    io_service_t root;
    io_connect_t port;
    struct sth_power *next;
} sth_power;

static pthread_mutex_t sth_power_lock = PTHREAD_MUTEX_INITIALIZER;
static sth_power *sth_watches;

static int sth_power_number(sth_power *w, CFTypeRef value, int64_t *out) {
    return value && w->CFGetTypeID(value) == w->CFNumberGetTypeID() &&
           w->CFNumberGetValue(value, kCFNumberSInt64Type, out);
}

// Only assertions for a machine kept awake to serve clients. Idle and background
// assertions also occur during ordinary Power Nap maintenance.
static int sth_prevent_sleep_active(sth_power *w) {
    CFDictionaryRef status = NULL;
    if (w->IOPMCopyAssertionsStatus(&status) != 0 || !status) return 0;
    int64_t count = 0;
    int active = (sth_power_number(w, w->CFDictionaryGetValue(status, w->prevent), &count) && count > 0) ||
                 (sth_power_number(w, w->CFDictionaryGetValue(status, w->network), &count) && count > 0);
    w->CFRelease(status);
    return active;
}

static void sth_stop_recheck(sth_power *w) {
    if (!w->timer) return;
    w->CFRunLoopTimerInvalidate(w->timer);
    w->CFRelease(w->timer);
    w->timer = NULL;
}

static void sth_power_event(sth_power *w, int ev) {
    int64_t caps = 0;
    int ok = 0, prevent = 0;
    if (ev == STH_PWR_EV_PAUSED_RECHECK) {
        CFTypeRef v = w->IORegistryEntryCreateCFProperty(w->root, w->key, NULL, 0);
        ok = sth_power_number(w, v, &caps);
        if (v) w->CFRelease(v);
        if (ok && !(caps & STH_PM_CAP_GRAPHICS)) prevent = sth_prevent_sleep_active(w);
    }
    int state = sth_power_state_step(w->state, ev, ok, (uint32_t)caps, prevent);
    if (state == w->state) return;
    w->state = state;
    if (state == STH_POWER_FULL) sth_stop_recheck(w);
    ssize_t n;
    do { n = write(w->sp[1], &"FSD"[state], 1); } while (n < 0 && errno == EINTR);
    // Never strand a paused reader if the notification buffer overflows.
    if (n != 1) shutdown(w->sp[1], SHUT_WR);
}

static void sth_recheck(CFRunLoopTimerRef timer, void *ctx) {
    sth_power *w = ctx;
    if (timer == w->timer) sth_power_event(w, STH_PWR_EV_PAUSED_RECHECK);
}

static void sth_start_recheck(sth_power *w) {
    if (w->timer || w->state == STH_POWER_FULL) return;
    CFRunLoopTimerContext info = { .info = w };
    w->timer = w->CFRunLoopTimerCreate(NULL, w->CFAbsoluteTimeGetCurrent() + 5.0,
                                       5.0, 0, 0, sth_recheck, &info);
    if (w->timer) w->CFRunLoopAddTimer(w->loop, w->timer, w->mode);
    else shutdown(w->sp[1], SHUT_WR); // The reader resumes service on EOF.
}

static void sth_system_power(void *ctx, io_service_t service, natural_t msg, void *arg) {
    (void)service;
    sth_power *w = ctx;
    if (msg == kIOMessageCanSystemSleep || msg == kIOMessageSystemWillSleep) {
        // Only the nonblocking notification precedes the sleep acknowledgement.
        if (msg == kIOMessageSystemWillSleep) sth_power_event(w, STH_PWR_EV_WILL_SLEEP);
        w->IOAllowPowerChange(w->port, (long)arg);
        if (msg == kIOMessageSystemWillSleep) sth_start_recheck(w);
    } else if (msg == kIOMessageSystemWillNotSleep) {
        sth_power_event(w, STH_PWR_EV_WILL_NOT_SLEEP);
    } else if (msg == kIOMessageSystemHasPoweredOn) {
        sth_power_event(w, STH_PWR_EV_HAS_POWERED_ON);
    }
}

// Signal only inside the running loop so even immediate close cannot lose a stop.
static void sth_entered(CFRunLoopObserverRef obs, CFRunLoopActivity activity, void *ctx) {
    (void)obs;
    (void)activity;
    sth_power *w = ctx;
    pthread_mutex_lock(&w->lock);
    w->ready = 1;
    pthread_cond_signal(&w->started);
    pthread_mutex_unlock(&w->lock);
}

static void *sth_power_loop(void *ctx) {
    sth_power *w = ctx;
    IONotificationPortRef sys = NULL;
    io_object_t notifier = 0;
    CFRunLoopObserverRef observer = NULL;
    void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_LAZY);
    void *io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!cf || !io) goto done;
#define CF_LOAD(sym) if (!(w->sym = dlsym(cf, #sym))) goto done;
#define IO_LOAD(sym) if (!(w->sym = dlsym(io, #sym))) goto done;
    STH_CF(CF_LOAD)
    STH_IO(IO_LOAD)
#undef CF_LOAD
#undef IO_LOAD
    CFStringRef *mode = dlsym(cf, "kCFRunLoopDefaultMode");
    if (!mode || !*mode) goto done;
    w->loop = w->CFRunLoopGetCurrent();
    w->mode = *mode;
    w->prevent = w->CFStringCreateWithCString(NULL, "PreventSystemSleep", kCFStringEncodingUTF8);
    w->network = w->CFStringCreateWithCString(NULL, "NetworkClientActive", kCFStringEncodingUTF8);
    w->key = w->CFStringCreateWithCString(NULL, "System Capabilities", kCFStringEncodingUTF8);
    CFMutableDictionaryRef match = w->IOServiceMatching("IOPMrootDomain");
    if (!match) goto done;
    w->root = w->IOServiceGetMatchingService(0, match);
    if (!w->loop || !w->prevent || !w->network || !w->key || !w->root) goto done;
    w->port = w->IORegisterForSystemPower(w, &sys, sth_system_power, &notifier);
    if (!w->port || !sys) goto done;
    CFRunLoopSourceRef source = w->IONotificationPortGetRunLoopSource(sys);
    CFRunLoopObserverContext info = { .info = w };
    observer = w->CFRunLoopObserverCreate(NULL, kCFRunLoopEntry, 0, 0, sth_entered, &info);
    if (!source || !observer) goto done;
    w->CFRunLoopAddSource(w->loop, source, w->mode);
    w->CFRunLoopAddObserver(w->loop, observer, w->mode);
    sth_power_event(w, STH_PWR_EV_INIT);
    w->CFRunLoopRun();
    w->CFRunLoopRemoveSource(w->loop, source, w->mode);
done:
    sth_stop_recheck(w);
    pthread_mutex_lock(&w->lock);
    w->loop = NULL;
    if (!w->ready) w->ready = -1;
    pthread_cond_signal(&w->started);
    pthread_mutex_unlock(&w->lock);
    shutdown(w->sp[1], SHUT_WR);
    if (observer) w->CFRelease(observer);
    if (notifier) w->IODeregisterForSystemPower(&notifier);
    if (w->port) w->IOServiceClose(w->port);
    if (sys) w->IONotificationPortDestroy(sys);
    if (w->root) w->IOObjectRelease(w->root);
    if (w->key) w->CFRelease(w->key);
    if (w->prevent) w->CFRelease(w->prevent);
    if (w->network) w->CFRelease(w->network);
    if (io) dlclose(io);
    if (cf) dlclose(cf);
    return NULL;
}
#undef STH_CF
#undef STH_IO

static void sth_power_free(sth_power *w) {
    close(w->sp[0]);
    close(w->sp[1]);
    pthread_cond_destroy(&w->started);
    pthread_mutex_destroy(&w->lock);
    free(w);
}

int sth_power_watch_open(void) {
    const char *ignore = getenv("STILLFAIL_IGNORE_DARK_WAKE");
    if (ignore && strcmp(ignore, "1") == 0) return -1;
    sth_power *w = calloc(1, sizeof(*w));
    if (!w) return -1;
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, w->sp)) { free(w); return -1; }
    if (pthread_mutex_init(&w->lock, NULL)) goto sockets;
    if (pthread_cond_init(&w->started, NULL)) {
        pthread_mutex_destroy(&w->lock);
        goto sockets;
    }
    w->state = -1;
    int one = 1;
    for (int i = 0; i < 2; ++i) {
        int fd = w->sp[i];
        if (fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETFL, O_NONBLOCK) ||
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one))) goto fail;
    }
    if (pthread_create(&w->thread, NULL, sth_power_loop, w)) goto fail;
    pthread_mutex_lock(&w->lock);
    while (!w->ready) pthread_cond_wait(&w->started, &w->lock);
    pthread_mutex_unlock(&w->lock);
    if (w->ready < 0) { pthread_join(w->thread, NULL); goto fail; }
    pthread_mutex_lock(&sth_power_lock);
    w->next = sth_watches;
    sth_watches = w;
    pthread_mutex_unlock(&sth_power_lock);
    return w->sp[0];
fail:
    sth_power_free(w);
    return -1;
sockets:
    close(w->sp[0]);
    close(w->sp[1]);
    free(w);
    return -1;
}

void sth_power_watch_close(int fd) {
    pthread_mutex_lock(&sth_power_lock);
    sth_power **link = &sth_watches;
    while (*link && (*link)->sp[0] != fd) link = &(*link)->next;
    sth_power *w = *link;
    if (w) *link = w->next;
    pthread_mutex_unlock(&sth_power_lock);
    if (!w) return;
    pthread_mutex_lock(&w->lock);
    if (w->loop) w->CFRunLoopStop(w->loop);
    pthread_mutex_unlock(&w->lock);
    pthread_join(w->thread, NULL);
    sth_power_free(w);
}

int sth_power_watch_read(int fd) {
    char buf[64];
    int state = -1;
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return state;
        if (n <= 0) return -2;
        state = buf[n - 1] == 'D' ? STH_POWER_DARK :
                buf[n - 1] == 'S' ? STH_POWER_SLEEP : STH_POWER_FULL;
    }
}
#else
int sth_power_watch_open(void) { return -1; }
int sth_power_watch_read(int fd) { (void)fd; return -2; }
void sth_power_watch_close(int fd) { (void)fd; }
#endif

int sth_power_watch_run_stdio(void) {
    int fd = sth_power_watch_open();
    if (fd < 0) {
        puts("{\"state\":\"full\",\"supported\":false}");
        fflush(stdout);
        return 0;
    }
#ifdef __APPLE__
    struct pollfd fds[] = {{fd, POLLIN, 0}, {STDIN_FILENO, POLLIN, 0}};
    for (;;) {
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (fds[0].revents) {
            int state = sth_power_watch_read(fd);
            if (state == -2) break;
            if (state >= 0 && (printf("{\"state\":\"%s\"}\n",
                state == STH_POWER_DARK ? "dark" : state == STH_POWER_SLEEP ? "sleep" : "full") < 0 ||
                fflush(stdout))) break;
        }
        if (fds[1].revents) {
            char buf[64];
            if ((fds[1].revents & ~POLLIN) || read(STDIN_FILENO, buf, sizeof(buf)) <= 0) break;
        }
    }
#endif
    sth_power_watch_close(fd);
    return 0;
}
