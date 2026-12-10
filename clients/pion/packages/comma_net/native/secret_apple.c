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
