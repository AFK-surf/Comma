// secret_android.c on a desktop JDK: the same JNI calls (Cipher "AES/GCM/NoPadding", the IV the provider makes, the
// tag checked on open) with the run's own AES-256 key in place of the Android Keystore's, over real files. Built and run
// by secret_android_jdk.sh (CI: the phone's native C step); exits 0 when every check held.
#define COMMA_SECRET_JDK_TEST 1
#include "../secret_android.c"

#include <stdio.h>

static JavaVM *g_vm;
// (a Keystore that does not answer: no Java VM to ask it through)
static int g_away;

JavaVM *invar_android_vm(void) {
    if (g_away) return NULL;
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

// A key gone bad in the run's place: AES refuses its five bytes (InvalidKeyException).
static void spoil_key(void) {
    JNIEnv *env = seal_env();
    jclass k = (*env)->FindClass(env, "javax/crypto/spec/SecretKeySpec");
    jmethodID make = (*env)->GetMethodID(env, k, "<init>", "([BLjava/lang/String;)V");
    jobject bad = (*env)->NewObject(env, k, make, (*env)->NewByteArray(env, 5), (*env)->NewStringUTF(env, "AES"));
    (*env)->DeleteGlobalRef(env, g_seal_key);
    g_seal_key = (*env)->NewGlobalRef(env, bad);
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

    // One byte of the ciphertext changed: the tag fails, damaged (never empty).
    raw2[SEAL_MAGIC_LEN + SEAL_IV_LEN] ^= 0x01;
    check(secret_write_bytes(path, raw2, (size_t)n) == 0, "tampered");
    void *bad = comma_secret_file_read(path, &n);
    check(bad == NULL && n == -3, "a changed byte reads as damaged");
    free(raw);
    free(raw2);

    // Damage that is no document, and a file cut short.
    check(comma_secret_raw_write(path, "not a keystore blob") == 0, "damaged");
    bad = comma_secret_file_read(path, &n);
    check(bad == NULL && n == -3, "damage reads as damaged");
    check(comma_secret_raw_write(path, "CKS1short") == 0, "cut short");
    bad = comma_secret_file_read(path, &n);
    check(bad == NULL && n == -3, "a file cut short reads as damaged");

    // What cannot be read now is no damage: the Keystore does not answer, or the file does not read.
    check(comma_secret_file_write(path, doc) == 0, "written once more");
    g_away = 1;
    bad = comma_secret_file_read(path, &n);
    check(bad == NULL && n == -2, "no answer from the Keystore reads as an error");
    check(comma_secret_file_write(path, "{}") == -6, "nor is anything written");
    g_away = 0;
    back = comma_secret_file_read(path, &n);
    check(back != NULL && n == (int64_t)strlen(doc) && memcmp(back, doc, (size_t)n) == 0, "and it opens once it answers");
    free(back);
    check(chmod(path, 0644) == 0, "a file others can read");
    bad = comma_secret_file_read(path, &n);
    check(bad == NULL && n == -2, "a file refused unread reads as an error");
    check(chmod(path, 0600) == 0, "its mode back");

    // The key gone bad: what it sealed reads as damaged, and a write makes a new key.
    spoil_key();
    bad = comma_secret_file_read(path, &n);
    check(bad == NULL && n == -3, "a key gone bad reads as damaged");
    check(comma_secret_file_write(path, doc) == 0, "written under a new key");
    back = comma_secret_file_read(path, &n);
    check(back != NULL && n == (int64_t)strlen(doc) && memcmp(back, doc, (size_t)n) == 0, "and read back");
    free(back);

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
