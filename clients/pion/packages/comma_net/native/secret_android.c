// The session file on Android, sealed with a key of the Android Keystore: the app's secret (the credential vault's one
// document) is encrypted with AES-256-GCM under `comma_session_key`, a key the Keystore makes once for the app and never
// lets out of it (hardware-backed where the phone has a TEE or StrongBox). The file is the same 0600 file in the app's
// own files as on other POSIX systems (secret_posix.c, built in here with its plain functions renamed), its bytes
//
//     "CKS1" | IV (12 bytes, the Keystore's own random) | ciphertext | GCM tag (16 bytes)
//
// written whole or not at all (temp file, fsync, rename). A file that does not open (another key, a key the Keystore no
// longer has whole, a bit changed, a truncated write) reads as damaged (-3); one that cannot be read now (the file, or a
// Keystore that does not answer) as an error (-2); neither ever as empty. A write under a key gone bad makes a new key:
// what it writes is all the key seals. A file from before the Keystore (the plain JSON document, which
// starts with `{`) is read once and sealed in its place. The Keystore is Java's: through JNI, on the process's Java VM
// from Invar's Android host (`invar_android_vm`), as std/tls's tls_android.c.
//
// Built with COMMA_SECRET_JDK_TEST (test/secret_android_jdk.c, on a desktop JDK), the key is an AES-256 key of the
// JDK's own made for the run instead: the same Cipher calls and the same file format are checked there.
#define COMMA_SECRET_PLAIN(name) plain_##name
#define COMMA_SECRET_SEALS 1
#include "secret_posix.c"

#include <jni.h>
#include <pthread.h>

// The NDK's AttachCurrentThread takes JNIEnv**, the JDK's void**.
#ifdef __ANDROID__
#define SECRET_ENV_OUT(p) (p)
#else
#define SECRET_ENV_OUT(p) ((void **)(p))
#endif

extern JavaVM *invar_android_vm(void);

#define SEAL_MAGIC "CKS1"
#define SEAL_MAGIC_LEN 4
#define SEAL_IV_LEN 12
#define SEAL_TAG_LEN 16
#define SEAL_KEY_ALIAS "comma_session_key"

static pthread_mutex_t g_seal_lock = PTHREAD_MUTEX_INITIALIZER;
static jobject g_seal_key;

static pthread_key_t g_seal_detach;
static pthread_once_t g_seal_once = PTHREAD_ONCE_INIT;

static void seal_detach(void *p) {
    JavaVM *vm = (JavaVM *)p;
    if (vm) (*vm)->DetachCurrentThread(vm);
}

static void seal_make_key(void) { pthread_key_create(&g_seal_detach, seal_detach); }

// The calling thread's JNIEnv (attached once, detached when the thread ends).
static JNIEnv *seal_env(void) {
    JavaVM *vm = invar_android_vm();
    if (!vm) return NULL;
    JNIEnv *env = NULL;
    jint rc = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
    if (rc == JNI_OK) return env;
    if (rc != JNI_EDETACHED) return NULL;
    JavaVMAttachArgs args = {JNI_VERSION_1_6, "comma secret", NULL};
    if ((*vm)->AttachCurrentThread(vm, SECRET_ENV_OUT(&env), &args) != JNI_OK) return NULL;
    pthread_once(&g_seal_once, seal_make_key);
    pthread_setspecific(g_seal_detach, vm);
    return env;
}

// Whether the last call threw (cleared: every failure here is a plain error code).
static int seal_threw(JNIEnv *env) {
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return 1;
    }
    return 0;
}

// Whether the last call threw because the key or the sealed bytes are no good (a key gone bad, a tag that fails), as
// against a Keystore that did not answer: 0 no exception, 1 another one, 2 no good. Cleared.
static int seal_no_good(JNIEnv *env) {
    static const char *const kinds[] = {
        "javax/crypto/BadPaddingException", // (AEADBadTagException is one)
        "java/security/InvalidKeyException", // (KeyPermanentlyInvalidatedException is one)
        "java/security/UnrecoverableKeyException",
    };
    jthrowable t = (*env)->ExceptionOccurred(env);
    if (!t) return 0;
    (*env)->ExceptionClear(env);
    int is = 0;
    for (size_t i = 0; i < sizeof kinds / sizeof kinds[0] && !is; i++) {
        jclass k = (*env)->FindClass(env, kinds[i]);
        if (seal_threw(env) || !k) continue;
        is = (*env)->IsInstanceOf(env, t, k) == JNI_TRUE;
        (*env)->DeleteLocalRef(env, k);
    }
    (*env)->DeleteLocalRef(env, t);
    return is ? 2 : 1;
}

#ifdef COMMA_SECRET_JDK_TEST
// The run's own AES-256 key (KeyGenerator "AES" of the JDK's provider): what the Keystore would hold.
static jobject seal_load_key(JNIEnv *env, int renew, int *no_good) {
    (void)renew; (void)no_good;
    jclass kgc = (*env)->FindClass(env, "javax/crypto/KeyGenerator");
    if (seal_threw(env) || !kgc) return NULL;
    jmethodID get = (*env)->GetStaticMethodID(env, kgc, "getInstance", "(Ljava/lang/String;)Ljavax/crypto/KeyGenerator;");
    jmethodID init = (*env)->GetMethodID(env, kgc, "init", "(I)V");
    jmethodID gen = (*env)->GetMethodID(env, kgc, "generateKey", "()Ljavax/crypto/SecretKey;");
    if (seal_threw(env) || !get || !init || !gen) return NULL;
    jobject kg = (*env)->CallStaticObjectMethod(env, kgc, get, (*env)->NewStringUTF(env, "AES"));
    if (seal_threw(env) || !kg) return NULL;
    (*env)->CallVoidMethod(env, kg, init, (jint)256);
    if (seal_threw(env)) return NULL;
    jobject key = (*env)->CallObjectMethod(env, kg, gen);
    if (seal_threw(env)) return NULL;
    return key;
}
#else
static jobjectArray seal_strings(JNIEnv *env, const char *one) {
    jclass str = (*env)->FindClass(env, "java/lang/String");
    if (seal_threw(env) || !str) return NULL;
    jstring s = (*env)->NewStringUTF(env, one);
    if (seal_threw(env) || !s) return NULL;
    jobjectArray a = (*env)->NewObjectArray(env, 1, str, s);
    if (seal_threw(env)) return NULL;
    return a;
}

// `comma_session_key` of the AndroidKeyStore, made (AES, 256 bits, GCM, no padding, to encrypt and decrypt) the first
// time, or anew (`renew`: the old one removed). *no_good: there is one, and it is gone bad.
static jobject seal_load_key(JNIEnv *env, int renew, int *no_good) {
    jclass ksc = (*env)->FindClass(env, "java/security/KeyStore");
    if (seal_threw(env) || !ksc) return NULL;
    jmethodID ks_get = (*env)->GetStaticMethodID(env, ksc, "getInstance", "(Ljava/lang/String;)Ljava/security/KeyStore;");
    jmethodID ks_load = (*env)->GetMethodID(env, ksc, "load", "(Ljava/security/KeyStore$LoadStoreParameter;)V");
    jmethodID ks_key = (*env)->GetMethodID(env, ksc, "getKey", "(Ljava/lang/String;[C)Ljava/security/Key;");
    jmethodID ks_drop = (*env)->GetMethodID(env, ksc, "deleteEntry", "(Ljava/lang/String;)V");
    if (seal_threw(env) || !ks_get || !ks_load || !ks_key || !ks_drop) return NULL;
    jstring provider = (*env)->NewStringUTF(env, "AndroidKeyStore");
    jstring alias = (*env)->NewStringUTF(env, SEAL_KEY_ALIAS);
    if (seal_threw(env) || !provider || !alias) return NULL;
    jobject ks = (*env)->CallStaticObjectMethod(env, ksc, ks_get, provider);
    if (seal_threw(env) || !ks) return NULL;
    (*env)->CallVoidMethod(env, ks, ks_load, (jobject)NULL);
    if (seal_threw(env)) return NULL;
    jobject key = NULL;
    if (renew) {
        (*env)->CallVoidMethod(env, ks, ks_drop, alias);
        if (seal_threw(env)) return NULL;
    } else {
        key = (*env)->CallObjectMethod(env, ks, ks_key, alias, (jobject)NULL);
        int threw = seal_no_good(env);
        if (threw) {
            if (threw == 2) *no_good = 1;
            return NULL;
        }
        if (key) return key;
    }

    jclass kgc = (*env)->FindClass(env, "javax/crypto/KeyGenerator");
    jclass bc = (*env)->FindClass(env, "android/security/keystore/KeyGenParameterSpec$Builder");
    if (seal_threw(env) || !kgc || !bc) return NULL;
    jmethodID kg_get = (*env)->GetStaticMethodID(env, kgc, "getInstance", "(Ljava/lang/String;Ljava/lang/String;)Ljavax/crypto/KeyGenerator;");
    jmethodID kg_init = (*env)->GetMethodID(env, kgc, "init", "(Ljava/security/spec/AlgorithmParameterSpec;)V");
    jmethodID kg_gen = (*env)->GetMethodID(env, kgc, "generateKey", "()Ljavax/crypto/SecretKey;");
    jmethodID b_new = (*env)->GetMethodID(env, bc, "<init>", "(Ljava/lang/String;I)V");
    jmethodID b_modes = (*env)->GetMethodID(env, bc, "setBlockModes", "([Ljava/lang/String;)Landroid/security/keystore/KeyGenParameterSpec$Builder;");
    jmethodID b_pads = (*env)->GetMethodID(env, bc, "setEncryptionPaddings", "([Ljava/lang/String;)Landroid/security/keystore/KeyGenParameterSpec$Builder;");
    jmethodID b_size = (*env)->GetMethodID(env, bc, "setKeySize", "(I)Landroid/security/keystore/KeyGenParameterSpec$Builder;");
    jmethodID b_build = (*env)->GetMethodID(env, bc, "build", "()Landroid/security/keystore/KeyGenParameterSpec;");
    if (seal_threw(env) || !kg_get || !kg_init || !kg_gen || !b_new || !b_modes || !b_pads || !b_size || !b_build) return NULL;
    jstring aes = (*env)->NewStringUTF(env, "AES");
    if (seal_threw(env) || !aes) return NULL;
    jobject kg = (*env)->CallStaticObjectMethod(env, kgc, kg_get, aes, provider);
    if (seal_threw(env) || !kg) return NULL;
    // (KeyProperties.PURPOSE_ENCRYPT | PURPOSE_DECRYPT)
    jobject b = (*env)->NewObject(env, bc, b_new, alias, (jint)3);
    if (seal_threw(env) || !b) return NULL;
    jobjectArray gcm = seal_strings(env, "GCM");
    jobjectArray none = seal_strings(env, "NoPadding");
    if (!gcm || !none) return NULL;
    (*env)->CallObjectMethod(env, b, b_modes, gcm);
    if (seal_threw(env)) return NULL;
    (*env)->CallObjectMethod(env, b, b_pads, none);
    if (seal_threw(env)) return NULL;
    (*env)->CallObjectMethod(env, b, b_size, (jint)256);
    if (seal_threw(env)) return NULL;
    jobject spec = (*env)->CallObjectMethod(env, b, b_build);
    if (seal_threw(env) || !spec) return NULL;
    (*env)->CallVoidMethod(env, kg, kg_init, spec);
    if (seal_threw(env)) return NULL;
    key = (*env)->CallObjectMethod(env, kg, kg_gen);
    if (seal_threw(env)) return NULL;
    return key;
}
#endif

// The key, loaded (or made) once and kept as a global reference; `renew`: a new one in its place. Called with the lock
// held.
static jobject seal_key(JNIEnv *env, int renew, int *no_good) {
    if (renew && g_seal_key) {
        (*env)->DeleteGlobalRef(env, g_seal_key);
        g_seal_key = NULL;
    }
    if (g_seal_key) return g_seal_key;
    if ((*env)->PushLocalFrame(env, 32) != 0) {
        seal_threw(env);
        return NULL;
    }
    jobject k = seal_load_key(env, renew, no_good);
    if (k) g_seal_key = (*env)->NewGlobalRef(env, k);
    (*env)->PopLocalFrame(env, NULL);
    return g_seal_key;
}

enum seal_what { SEAL_OPEN, SEAL_CLOSE, SEAL_CLOSE_RENEWED };

// AES/GCM/NoPadding over `in` with the key: sealing (`out` is magic | IV | ciphertext | tag; SEAL_CLOSE_RENEWED under a
// new key) or opening (`in` is that). The result is malloc'ed; NULL on any failure, *no_good when it is the key's or the
// bytes' own: the same again will fail the same.
static unsigned char *seal_run(enum seal_what what, const unsigned char *in, size_t n, size_t *out_n, int *no_good) {
    int sealing = what != SEAL_OPEN;
    *out_n = 0;
    *no_good = 0;
    if (!sealing && (n < SEAL_MAGIC_LEN + SEAL_IV_LEN + SEAL_TAG_LEN || memcmp(in, SEAL_MAGIC, SEAL_MAGIC_LEN) != 0)) {
        *no_good = 1;
        return NULL;
    }
    if (n > 0x7fffffff) return NULL;
    JNIEnv *env = seal_env();
    if (!env) return NULL;
    unsigned char *out = NULL;
    pthread_mutex_lock(&g_seal_lock);
    jobject key = seal_key(env, what == SEAL_CLOSE_RENEWED, no_good);
    int threw = 0;
    if (!key || (*env)->PushLocalFrame(env, 32) != 0) {
        seal_threw(env);
        pthread_mutex_unlock(&g_seal_lock);
        return NULL;
    }
    jclass cc = (*env)->FindClass(env, "javax/crypto/Cipher");
    if (seal_threw(env) || !cc) goto done;
    jmethodID c_get = (*env)->GetStaticMethodID(env, cc, "getInstance", "(Ljava/lang/String;)Ljavax/crypto/Cipher;");
    jmethodID c_final = (*env)->GetMethodID(env, cc, "doFinal", "([B)[B");
    if (seal_threw(env) || !c_get || !c_final) goto done;
    jstring mode = (*env)->NewStringUTF(env, "AES/GCM/NoPadding");
    if (seal_threw(env) || !mode) goto done;
    jobject c = (*env)->CallStaticObjectMethod(env, cc, c_get, mode);
    if (seal_threw(env) || !c) goto done;
    if (sealing) {
        jmethodID c_init = (*env)->GetMethodID(env, cc, "init", "(ILjava/security/Key;)V");
        jmethodID c_iv = (*env)->GetMethodID(env, cc, "getIV", "()[B");
        if (seal_threw(env) || !c_init || !c_iv) goto done;
        // (Cipher.ENCRYPT_MODE: the Keystore makes the IV itself, a new one each time)
        (*env)->CallVoidMethod(env, c, c_init, (jint)1, key);
        if ((threw = seal_no_good(env))) goto done;
        jbyteArray iv = (jbyteArray)(*env)->CallObjectMethod(env, c, c_iv);
        if (seal_threw(env) || !iv || (*env)->GetArrayLength(env, iv) != SEAL_IV_LEN) goto done;
        jbyteArray plain = (*env)->NewByteArray(env, (jsize)n);
        if (seal_threw(env) || !plain) goto done;
        (*env)->SetByteArrayRegion(env, plain, 0, (jsize)n, (const jbyte *)in);
        jbyteArray ct = (jbyteArray)(*env)->CallObjectMethod(env, c, c_final, plain);
        if (seal_threw(env) || !ct) goto done;
        jsize ct_n = (*env)->GetArrayLength(env, ct);
        if (ct_n < SEAL_TAG_LEN) goto done;
        size_t total = SEAL_MAGIC_LEN + SEAL_IV_LEN + (size_t)ct_n;
        out = malloc(total);
        if (!out) goto done;
        memcpy(out, SEAL_MAGIC, SEAL_MAGIC_LEN);
        (*env)->GetByteArrayRegion(env, iv, 0, SEAL_IV_LEN, (jbyte *)(out + SEAL_MAGIC_LEN));
        (*env)->GetByteArrayRegion(env, ct, 0, ct_n, (jbyte *)(out + SEAL_MAGIC_LEN + SEAL_IV_LEN));
        if (seal_threw(env)) { free(out); out = NULL; goto done; }
        *out_n = total;
    } else {
        jclass gc = (*env)->FindClass(env, "javax/crypto/spec/GCMParameterSpec");
        if (seal_threw(env) || !gc) goto done;
        jmethodID g_new = (*env)->GetMethodID(env, gc, "<init>", "(I[B)V");
        jmethodID c_init = (*env)->GetMethodID(env, cc, "init", "(ILjava/security/Key;Ljava/security/spec/AlgorithmParameterSpec;)V");
        if (seal_threw(env) || !g_new || !c_init) goto done;
        jbyteArray iv = (*env)->NewByteArray(env, SEAL_IV_LEN);
        if (seal_threw(env) || !iv) goto done;
        (*env)->SetByteArrayRegion(env, iv, 0, SEAL_IV_LEN, (const jbyte *)(in + SEAL_MAGIC_LEN));
        jobject spec = (*env)->NewObject(env, gc, g_new, (jint)(SEAL_TAG_LEN * 8), iv);
        if (seal_threw(env) || !spec) goto done;
        // (Cipher.DECRYPT_MODE)
        (*env)->CallVoidMethod(env, c, c_init, (jint)2, key, spec);
        if ((threw = seal_no_good(env))) goto done;
        size_t body = n - SEAL_MAGIC_LEN - SEAL_IV_LEN;
        jbyteArray ct = (*env)->NewByteArray(env, (jsize)body);
        if (seal_threw(env) || !ct) goto done;
        (*env)->SetByteArrayRegion(env, ct, 0, (jsize)body, (const jbyte *)(in + SEAL_MAGIC_LEN + SEAL_IV_LEN));
        // (a wrong key or a changed byte fails the tag: AEADBadTagException)
        jbyteArray plain = (jbyteArray)(*env)->CallObjectMethod(env, c, c_final, ct);
        if ((threw = seal_no_good(env)) || !plain) goto done;
        jsize p_n = (*env)->GetArrayLength(env, plain);
        out = malloc((size_t)p_n + 1);
        if (!out) goto done;
        (*env)->GetByteArrayRegion(env, plain, 0, p_n, (jbyte *)out);
        if (seal_threw(env)) { free(out); out = NULL; goto done; }
        out[p_n] = 0;
        *out_n = (size_t)p_n;
    }
done:
    if (threw == 2) *no_good = 1;
    (*env)->PopLocalFrame(env, NULL);
    pthread_mutex_unlock(&g_seal_lock);
    return out;
}

// The secret sealed and written whole (0 written; -6 the Keystore could not seal it), under a new key when the one there
// is gone bad.
static int32_t seal_write(const char *path, const unsigned char *data, size_t n) {
    size_t sealed_n = 0;
    int no_good = 0;
    unsigned char *sealed = seal_run(SEAL_CLOSE, data, n, &sealed_n, &no_good);
    if (!sealed && no_good) sealed = seal_run(SEAL_CLOSE_RENEWED, data, n, &sealed_n, &no_good);
    if (!sealed) return -6;
    int32_t rc = secret_write_bytes(path, sealed, sealed_n);
    free(sealed);
    return rc;
}

int32_t comma_secret_file_write(const char *path, const char *data) {
    return seal_write(path, (const unsigned char *)data, strlen(data));
}

// The secret (malloc'ed) and its length; length -1 when the file is not there, -2 when it cannot be read now (the
// file, or the Keystore), -3 when its bytes do not open (damaged, or their key gone) and never will.
void *comma_secret_file_read(const char *path, int64_t *out_len) {
    int64_t n = 0;
    unsigned char *raw = plain_comma_secret_file_read(path, &n);
    if (!raw) {
        *out_len = n;
        return NULL;
    }
    if (n >= SEAL_MAGIC_LEN && memcmp(raw, SEAL_MAGIC, SEAL_MAGIC_LEN) == 0) {
        size_t open_n = 0;
        int no_good = 0;
        unsigned char *plain = seal_run(SEAL_OPEN, raw, (size_t)n, &open_n, &no_good);
        free(raw);
        if (!plain) {
            *out_len = no_good ? -3 : -2;
            return NULL;
        }
        *out_len = (int64_t)open_n;
        return plain;
    }
    // (a plain document from before the Keystore: read once, sealed in its place; anything else is damage)
    if (n > 0 && raw[0] == '{') {
        (void)seal_write(path, raw, (size_t)n);
        *out_len = n;
        return raw;
    }
    free(raw);
    *out_len = -3;
    return NULL;
}

// The file's bytes as they are on disk (sealed), for checks; and bytes put there as they are (a damaged file).
void *comma_secret_raw_read(const char *path, int64_t *out_len) { return plain_comma_secret_file_read(path, out_len); }
int32_t comma_secret_raw_write(const char *path, const char *data) { return plain_comma_secret_file_write(path, data); }

// Sealed with a key of the Android Keystore (1 is Windows DPAPI).
int32_t comma_secret_sealed(void) { return 2; }
