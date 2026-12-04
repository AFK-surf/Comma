// secret_android.c on a desktop JDK: the same JNI calls (Cipher "AES/GCM/NoPadding", the IV the provider makes, the
// tag checked on open) with the run's own AES-256 key in place of the Android Keystore's, over real files. Built and run
// by secret_android_jdk.sh (CI: the phone's native C step); exits 0 when every check held.
#define COMMA_SECRET_JDK_TEST 1
#include "../secret_android.c"

#include <stdio.h>

static JavaVM *g_vm;

JavaVM *invar_android_vm(void) {
    if (g_vm) return g_vm;
    JavaVMInitArgs args;
    JavaVMOption opts[1];
    opts[0].optionString = (char *)"-Xrs";
    args.version = JNI_VERSION_1_8;
    args.nOptions = 1;
    args.options = opts;
    args.ignoreUnrecognized = JNI_TRUE;
    JNIEnv *env = NULL;
    if (JNI_CreateJavaVM(&g_vm, (void **)&env, &args) != JNI_OK) g_vm = NULL;
    return g_vm;
}

static int failures;

static void check(int ok, const char *what) {
    if (!ok) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    } else {
        printf("ok   %s\n", what);
    }
}

static int contains(const unsigned char *hay, int64_t n, const char *needle) {
    size_t k = strlen(needle);
    for (int64_t i = 0; i + (int64_t)k <= n; i++)
        if (memcmp(hay + i, needle, k) == 0) return 1;
    return 0;
}

int main(int argc, char **argv) {
    const char *dir = argc > 1 ? argv[1] : "/tmp";
    char path[4096];
    snprintf(path, sizeof path, "%s/comma_secret_jdk_%ld.secret", dir, (long)getpid());
    const char *doc = "{\"bearer\":\"plain-bearer-7f3a\"}";
    int64_t n = 0;

    unlink(path);
    void *none = comma_secret_file_read(path, &n);
    check(none == NULL && n == -1, "absent reads as not there");

    check(comma_secret_file_write(path, doc) == 0, "written");
    check(comma_secret_file_mode(path) == 0600, "0600");
    unsigned char *raw = comma_secret_raw_read(path, &n);
    check(raw != NULL && n == (int64_t)(SEAL_MAGIC_LEN + SEAL_IV_LEN + strlen(doc) + SEAL_TAG_LEN), "magic | IV | ciphertext | tag on disk");
    check(raw != NULL && memcmp(raw, SEAL_MAGIC, SEAL_MAGIC_LEN) == 0, "the magic first");
    check(raw != NULL && !contains(raw, n, "plain-bearer-7f3a"), "no plaintext on disk");

    char *back = comma_secret_file_read(path, &n);
    check(back != NULL && n == (int64_t)strlen(doc) && memcmp(back, doc, (size_t)n) == 0, "read back");
    free(back);

    // A second write: a new IV, so not the same bytes.
    check(comma_secret_file_write(path, doc) == 0, "written again");
    unsigned char *raw2 = comma_secret_raw_read(path, &n);
    check(raw && raw2 && memcmp(raw + SEAL_MAGIC_LEN, raw2 + SEAL_MAGIC_LEN, SEAL_IV_LEN) != 0, "a new IV each write");

    // One byte of the ciphertext changed: the tag fails, an error (never empty).
    raw2[SEAL_MAGIC_LEN + SEAL_IV_LEN] ^= 0x01;
    check(secret_write_bytes(path, raw2, (size_t)n) == 0, "tampered");
    void *bad = comma_secret_file_read(path, &n);
    check(bad == NULL && n == -2, "a changed byte reads as an error");
    free(raw);
    free(raw2);

    // Damage that is no document: an error.
    check(comma_secret_raw_write(path, "not a keystore blob") == 0, "damaged");
    bad = comma_secret_file_read(path, &n);
    check(bad == NULL && n == -2, "damage reads as an error");

    // A plain document from before the Keystore: read, then sealed in its place.
    check(comma_secret_raw_write(path, doc) == 0, "legacy plain file");
    back = comma_secret_file_read(path, &n);
    check(back != NULL && n == (int64_t)strlen(doc) && memcmp(back, doc, (size_t)n) == 0, "legacy file read");
    free(back);
    raw = comma_secret_raw_read(path, &n);
    check(raw != NULL && memcmp(raw, SEAL_MAGIC, SEAL_MAGIC_LEN) == 0 && !contains(raw, n, "plain-bearer-7f3a"), "legacy file sealed in place");
    free(raw);
    back = comma_secret_file_read(path, &n);
    check(back != NULL && n == (int64_t)strlen(doc) && memcmp(back, doc, (size_t)n) == 0, "sealed legacy file reads back");
    free(back);

    check(comma_secret_sealed() == 2, "says it seals with the Keystore");
    check(comma_secret_unlink(path) == 0 && comma_secret_file_read(path, &n) == NULL && n == -1, "deleted");
    printf("%s\n", failures == 0 ? "all checks held" : "some checks failed");
    return failures == 0 ? 0 : 1;
}
