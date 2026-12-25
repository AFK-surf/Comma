#define __STDC_WANT_LIB_EXT1__ 1
// The login Keychain's generic passwords (Security.framework). The item is device-only and readable only after the
// first unlock (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly): it never syncs to other devices.
#include <CoreFoundation/CoreFoundation.h>
#include <TargetConditionals.h>
#include <Security/Security.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static CFStringRef str(const char *s) { return CFStringCreateWithCString(NULL, s, kCFStringEncodingUTF8); }

static CFMutableDictionaryRef query(const char *service, const char *account) {
    CFMutableDictionaryRef q = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFStringRef s = str(service), a = str(account);
    CFDictionarySetValue(q, kSecClass, kSecClassGenericPassword);
    CFDictionarySetValue(q, kSecAttrService, s);
    CFDictionarySetValue(q, kSecAttrAccount, a);
    CFRelease(s);
    CFRelease(a);
    return q;
}

int32_t comma_keychain_set(const char *service, const char *account, const char *data) {
    CFDataRef d = CFDataCreate(NULL, (const UInt8 *)data, (CFIndex)strlen(data));
    CFMutableDictionaryRef q = query(service, account);
    CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(attrs, kSecValueData, d);
    OSStatus st = SecItemUpdate(q, attrs);
    if (st == errSecItemNotFound) {
        CFDictionarySetValue(q, kSecValueData, d);
        CFDictionarySetValue(q, kSecAttrAccessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly);
        st = SecItemAdd(q, NULL);
    }
    CFRelease(attrs);
    CFRelease(q);
    CFRelease(d);
    return (int32_t)st;
}

// The secret (malloc'ed) and its length; -1 when there is none, -2 (and *status in the low bits lost) on failure.
void *comma_keychain_get(const char *service, const char *account, int64_t *out_len) {
    *out_len = -2;
    CFMutableDictionaryRef q = query(service, account);
    CFDictionarySetValue(q, kSecReturnData, kCFBooleanTrue);
    CFDictionarySetValue(q, kSecMatchLimit, kSecMatchLimitOne);
    CFTypeRef out = NULL;
    OSStatus st = SecItemCopyMatching(q, &out);
    CFRelease(q);
    if (st == errSecItemNotFound) { *out_len = -1; return NULL; }
    if (st != errSecSuccess || !out) return NULL;
    CFIndex n = CFDataGetLength((CFDataRef)out);
    void *buf = malloc((size_t)(n > 0 ? n : 1));
    if (buf && n > 0) memcpy(buf, CFDataGetBytePtr((CFDataRef)out), (size_t)n);
    CFRelease(out);
    if (buf) *out_len = (int64_t)n;
    return buf;
}

int32_t comma_keychain_delete(const char *service, const char *account) {
    CFMutableDictionaryRef q = query(service, account);
    OSStatus st = SecItemDelete(q);
    CFRelease(q);
    return (int32_t)st;
}

// One generic password read as this app itself, for an item another app may own (a browser's "<name> Safe Storage"):
// the item's bytes (malloc'ed, *out_len their length; give them back with `comma_keychain_free`) and its OSStatus in
// *out_status, as Electron's KeychainPassword addon reads it (clients/apps/electron/native/macos/KeychainPassword/src/
// keychain_password.mm). Same query as there: generic password, service, account, one match, its data; no interaction
// flag, so when the item is another app's macOS asks the person first, naming this app, and the call waits for the
// answer (run it off the UI thread). macOS only: on iOS it answers errSecUnimplemented (-4) and reads nothing.
void *comma_keychain_read(const char *service, const char *account, int64_t *out_len, int32_t *out_status) {
    *out_len = -1;
#if TARGET_OS_IPHONE
    (void)service; (void)account;
    *out_status = -4;
    return NULL;
#else
    CFMutableDictionaryRef q = query(service, account);
    CFDictionarySetValue(q, kSecReturnData, kCFBooleanTrue);
    CFDictionarySetValue(q, kSecMatchLimit, kSecMatchLimitOne);
    CFTypeRef out = NULL;
    OSStatus st = SecItemCopyMatching(q, &out);
    CFRelease(q);
    *out_status = (int32_t)st;
    if (st != errSecSuccess || !out) {
        if (out) CFRelease(out);
        return NULL;
    }
    CFIndex n = CFDataGetLength((CFDataRef)out);
    void *buf = malloc((size_t)(n > 0 ? n : 1));
    if (buf && n > 0) memcpy(buf, CFDataGetBytePtr((CFDataRef)out), (size_t)n);
    CFRelease(out);
    if (buf) *out_len = (int64_t)n;
    return buf;
#endif
}

// Gives back what `comma_keychain_read` returned: its n bytes overwritten first (memset_s, which the compiler keeps),
// then freed. (The CFData the Security framework made is its own: released, not overwritten.)
void comma_keychain_free(void *p, int64_t n) {
    if (!p) return;
    if (n > 0) memset_s(p, (rsize_t)n, 0, (rsize_t)n);
    free(p);
}

// ---- the system's run of a proxy script (PAC) ----
#if TARGET_OS_IPHONE
// The phone app goes direct: none.
void *comma_pac_proxies(const char *target, const char *script, int32_t timeout_ms, int64_t *out_len) {
    (void)target; (void)script; (void)timeout_ms;
    *out_len = -1;
    return NULL;
}
#else
#include <CFNetwork/CFNetwork.h>
#include <stdio.h>

typedef struct {
    CFArrayRef proxies;
    int done;
} pac_run;

static void pac_answered(void *client, CFArrayRef proxies, CFErrorRef error) {
    pac_run *run = (pac_run *)client;
    if (proxies && !error) run->proxies = (CFArrayRef)CFRetain(proxies);
    run->done = 1;
    CFRunLoopStop(CFRunLoopGetCurrent());
}

static CFURLRef url_of(const char *s) {
    return CFURLCreateWithBytes(NULL, (const UInt8 *)s, (CFIndex)strlen(s), kCFStringEncodingUTF8, NULL);
}

// The address of the script this network names (WPAD), as CFNetwork finds it; else the one WPAD gives by DNS.
static CFURLRef pac_detected(CFURLRef target) {
    CFURLRef found = NULL;
    const void *k[] = { kCFNetworkProxiesProxyAutoDiscoveryEnable };
    int one = 1;
    CFNumberRef on = CFNumberCreate(NULL, kCFNumberIntType, &one);
    const void *v[] = { on };
    CFDictionaryRef settings = CFDictionaryCreate(NULL, k, v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFArrayRef list = CFNetworkCopyProxiesForURL(target, settings);
    for (CFIndex i = 0; list && !found && i < CFArrayGetCount(list); i++) {
        CFDictionaryRef p = (CFDictionaryRef)CFArrayGetValueAtIndex(list, i);
        CFTypeRef type = CFDictionaryGetValue(p, kCFProxyTypeKey);
        CFTypeRef url = CFDictionaryGetValue(p, kCFProxyAutoConfigurationURLKey);
        if (type && CFEqual(type, kCFProxyTypeAutoConfigurationURL) && url && CFGetTypeID(url) == CFURLGetTypeID()) found = (CFURLRef)CFRetain(url);
    }
    if (list) CFRelease(list);
    CFRelease(settings);
    CFRelease(on);
    return found ? found : url_of("http://wpad/wpad.dat");
}

// CFNetwork's answer as a proxy script writes it ("PROXY a:8080;SOCKS5 b:1080;DIRECT"), malloc'ed. Its HTTPS proxy is
// the one HTTPS tunnels through with CONNECT, not one spoken to over TLS.
static char *pac_text(CFArrayRef list, int64_t *out_len) {
    CFIndex count = CFArrayGetCount(list);
    size_t cap = 1 + (size_t)count * 1100, at = 0;
    char *out = (char *)malloc(cap);
    if (!out) return NULL;
    out[0] = 0;
    for (CFIndex i = 0; i < count; i++) {
        CFDictionaryRef p = (CFDictionaryRef)CFArrayGetValueAtIndex(list, i);
        CFTypeRef type = CFDictionaryGetValue(p, kCFProxyTypeKey);
        if (!type) continue;
        if (CFEqual(type, kCFProxyTypeNone)) {
            at += (size_t)snprintf(out + at, cap - at, "DIRECT;");
            continue;
        }
        const char *kind = CFEqual(type, kCFProxyTypeSOCKS) ? "SOCKS5" : (CFEqual(type, kCFProxyTypeHTTP) || CFEqual(type, kCFProxyTypeHTTPS)) ? "PROXY" : NULL;
        CFTypeRef host = CFDictionaryGetValue(p, kCFProxyHostNameKey);
        CFTypeRef port = CFDictionaryGetValue(p, kCFProxyPortNumberKey);
        char name[1024];
        if (!kind || !host || CFGetTypeID(host) != CFStringGetTypeID() || !CFStringGetCString((CFStringRef)host, name, sizeof name, kCFStringEncodingUTF8)) continue;
        int n = 0;
        if (port && CFGetTypeID(port) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)port, kCFNumberIntType, &n);
        int bare6 = strchr(name, ':') != NULL && name[0] != '[';
        at += (size_t)snprintf(out + at, cap - at, "%s %s%s%s", kind, bare6 ? "[" : "", name, bare6 ? "]" : "");
        at += (size_t)(n > 0 ? snprintf(out + at, cap - at, ":%d;", n) : snprintf(out + at, cap - at, ";"));
    }
    *out_len = (int64_t)at;
    return out;
}

// Runs the proxy script at `script` ("" for the one the network names) for `target` on this thread's run loop, in a
// mode of its own, within `timeout_ms`: its answer, or *out_len -1 when it cannot be had.
void *comma_pac_proxies(const char *target, const char *script, int32_t timeout_ms, int64_t *out_len) {
    *out_len = -1;
    if (timeout_ms <= 0) return NULL;
    CFAbsoluteTime until = CFAbsoluteTimeGetCurrent() + timeout_ms / 1000.0;
    CFURLRef url = url_of(target);
    CFURLRef at = url ? (script[0] ? url_of(script) : pac_detected(url)) : NULL;
    char *out = NULL;
    if (at) {
        pac_run run = { NULL, 0 };
        CFStreamClientContext context = { 0, &run, NULL, NULL, NULL };
        CFRunLoopSourceRef source = CFNetworkExecuteProxyAutoConfigurationURL(at, url, pac_answered, &context);
        if (source) {
            CFStringRef mode = CFSTR("surf.comma.pac");
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, mode);
            while (!run.done) {
                double left = until - CFAbsoluteTimeGetCurrent();
                if (left <= 0 || CFRunLoopRunInMode(mode, left, true) == kCFRunLoopRunFinished) break;
            }
            // (no answer comes once it is invalid: `run` may go)
            CFRunLoopSourceInvalidate(source);
            CFRelease(source);
        }
        if (run.proxies) {
            out = pac_text(run.proxies, out_len);
            CFRelease(run.proxies);
        }
        CFRelease(at);
    }
    if (url) CFRelease(url);
    return out;
}
#endif
