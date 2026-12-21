// Scratch directory helper for comma_store (zero SQLite dependency).
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

#ifdef __ANDROID__
#include <jni.h>
extern JavaVM *invar_android_vm(void) __attribute__((weak));

static char *java_tmpdir(void) {
    JavaVM *vm = invar_android_vm ? invar_android_vm() : NULL;
    if (!vm) return NULL;
    JNIEnv *env = NULL;
    int attached = 0;
    jint rc = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
    if (rc == JNI_EDETACHED) {
        if ((*vm)->AttachCurrentThread(vm, &env, NULL) != JNI_OK) return NULL;
        attached = 1;
    } else if (rc != JNI_OK) {
        return NULL;
    }
    char *out = NULL;
    if ((*env)->PushLocalFrame(env, 8) == 0) {
        jclass sys = (*env)->FindClass(env, "java/lang/System");
        jmethodID get = sys ? (*env)->GetStaticMethodID(env, sys, "getProperty", "(Ljava/lang/String;)Ljava/lang/String;") : NULL;
        jstring v = get ? (jstring)(*env)->CallStaticObjectMethod(env, sys, get, (*env)->NewStringUTF(env, "java.io.tmpdir")) : NULL;
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); v = NULL; }
        const char *s = v ? (*env)->GetStringUTFChars(env, v, NULL) : NULL;
        if (s && *s) out = strdup(s);
        if (s) (*env)->ReleaseStringUTFChars(env, v, s);
        (*env)->PopLocalFrame(env, NULL);
    } else {
        (*env)->ExceptionClear(env);
    }
    if (attached) (*vm)->DetachCurrentThread(vm);
    return out;
}
#endif

void comma_kv_free(void *p) { free(p); }

void *comma_kv_temp_dir(int64_t *out_len) {
    char *out = NULL;
#ifdef _WIN32
    wchar_t w[MAX_PATH + 1];
    DWORD n = GetTempPathW(MAX_PATH + 1, w);
    if (n > 0 && n <= MAX_PATH) {
        int m = WideCharToMultiByte(CP_UTF8, 0, w, (int)n, NULL, 0, NULL, NULL);
        out = m > 0 ? malloc((size_t)m + 1) : NULL;
        if (out) { WideCharToMultiByte(CP_UTF8, 0, w, (int)n, out, m, NULL, NULL); out[m] = 0; }
    }
#elif defined(__ANDROID__)
    out = java_tmpdir();
    if (!out) {
        const char *t = getenv("TMPDIR");
        if (!t || !*t) t = "/data/local/tmp";
        out = strdup(t);
    }
#else
    const char *t = getenv("TMPDIR");
    if (!t || !*t) t = "/tmp";
    out = malloc(strlen(t) + 1);
    if (out) strcpy(out, t);
#endif
    if (!out) { *out_len = -1; return NULL; }
    size_t len = strlen(out);
    for (size_t i = 0; i < len; i++) if (out[i] == '\\') out[i] = '/';
    while (len > 1 && out[len - 1] == '/') out[--len] = 0;
    *out_len = (int64_t)len;
    return out;
}
