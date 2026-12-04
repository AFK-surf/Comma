// TLS on Android: the system's own TLS (javax.net.ssl.SSLEngine, Conscrypt on Android) over the socket comma_tls
// opened, through JNI. The NDK has no TLS library, so the stack is Java's: the system trust store (with the updatable
// CA set and any network security config the app declares), SNI, and the server's name checked against its
// certificate (`HTTPS` endpoint identification, and the platform's default HostnameVerifier on top on Android).
// SSLEngine is sans-IO: this file reads and writes the socket itself, so comma_tls's `Interrupt` (`shutdown(2)` on
// the descriptor) still ends a blocked read at once. Client only (no server). Same symbols as std/tls's stacks
// (tls_abi.h). The process's JavaVM comes from Invar's Android host (`invar_android_vm`).
#include "tls_abi.h"

#include <errno.h>
#include <jni.h>

// The NDK's AttachCurrentThread takes JNIEnv**, the JDK's (host tests) void**.
#ifdef __ANDROID__
#define JNI_ENV_OUT(p) (p)
#else
#define JNI_ENV_OUT(p) ((void **)(p))
#endif
#include <netdb.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

extern JavaVM *invar_android_vm(void);

static void set_err(char *buf, int32_t cap, const char *fmt, ...) {
  if (!buf || cap <= 0) return;
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, (size_t)cap, fmt, ap);
  va_end(ap);
}

/* ------------------------------------------------------------------------- */
/* JNI: the thread's env (attached once, detached when the thread ends), and */
/* the classes and methods used, looked up once.                             */
/* ------------------------------------------------------------------------- */

static pthread_key_t g_detach_key;
static pthread_once_t g_key_once = PTHREAD_ONCE_INIT;

static void detach_thread(void *p) {
  JavaVM *vm = (JavaVM *)p;
  if (vm) (*vm)->DetachCurrentThread(vm);
}

static void make_key(void) { pthread_key_create(&g_detach_key, detach_thread); }

static JNIEnv *jenv(void) {
  JavaVM *vm = invar_android_vm();
  if (!vm) return NULL;
  JNIEnv *env = NULL;
  jint rc = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
  if (rc == JNI_OK) return env;
  if (rc != JNI_EDETACHED) return NULL;
  JavaVMAttachArgs args = {JNI_VERSION_1_6, "comma tls", NULL};
  if ((*vm)->AttachCurrentThread(vm, JNI_ENV_OUT(&env), &args) != JNI_OK) return NULL;
  pthread_once(&g_key_once, make_key);
  pthread_setspecific(g_detach_key, vm);
  return env;
}

static struct {
  int ok;
  char err[160];
  jclass ctx, engine, params, result, status, hs, session, buffer, runnable, list_cls, sni, hv_cls, hv, throwable,
      object, android_build;
  jmethodID ctx_default, ctx_create_engine, ctx_provider, provider_name;
  jmethodID eng_client_mode, eng_get_params, eng_set_params, eng_begin, eng_hs, eng_wrap, eng_unwrap, eng_task,
      eng_session, eng_close_out, eng_close_in;
  jmethodID params_ident, params_server_names;
  jmethodID res_status, res_hs, res_consumed, res_produced;
  jmethodID enum_ordinal;
  jmethodID sess_protocol, sess_cipher, sess_packet, sess_app;
  jmethodID buf_position, buf_set_position, buf_set_limit, buf_clear;
  jmethodID task_run;
  jmethodID list_singleton, sni_new;
  jmethodID hv_default, hv_verify;
  jmethodID to_string;
  char version[96];
} J;

static pthread_once_t g_jni_once = PTHREAD_ONCE_INIT;

static jclass global_class(JNIEnv *env, const char *name) {
  jclass c = (*env)->FindClass(env, name);
  if (!c) {
    (*env)->ExceptionClear(env);
    return NULL;
  }
  jclass g = (jclass)(*env)->NewGlobalRef(env, c);
  (*env)->DeleteLocalRef(env, c);
  return g;
}

static int describe_exception(JNIEnv *env, char *buf, int32_t cap, const char *what) {
  if (!(*env)->ExceptionCheck(env)) return 0;
  jthrowable t = (*env)->ExceptionOccurred(env);
  (*env)->ExceptionClear(env);
  const char *msg = NULL;
  jstring s = t && J.to_string ? (jstring)(*env)->CallObjectMethod(env, t, J.to_string) : NULL;
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    s = NULL;
  }
  if (s) msg = (*env)->GetStringUTFChars(env, s, NULL);
  set_err(buf, cap, "%s: %s", what, msg ? msg : "java exception");
  if (msg) (*env)->ReleaseStringUTFChars(env, s, msg);
  if (s) (*env)->DeleteLocalRef(env, s);
  if (t) (*env)->DeleteLocalRef(env, t);
  return 1;
}

static void jni_init(void) {
  JNIEnv *env = jenv();
  if (!env) {
    snprintf(J.err, sizeof J.err, "unsupported: no Java VM in this process");
    return;
  }
  if ((*env)->PushLocalFrame(env, 16) != 0) {
    (*env)->ExceptionClear(env);
    snprintf(J.err, sizeof J.err, "JNI out of memory");
    return;
  }
#define CLS(f, n)                                                         \
  if (!(J.f = global_class(env, n))) {                                    \
    snprintf(J.err, sizeof J.err, "unsupported: Java class %s missing", n); \
    goto out;                                                             \
  }
#define MID(f, c, n, s)                                                     \
  if (!(J.f = (*env)->GetMethodID(env, J.c, n, s))) {                       \
    (*env)->ExceptionClear(env);                                            \
    snprintf(J.err, sizeof J.err, "unsupported: Java method %s missing", n); \
    goto out;                                                               \
  }
#define SMID(f, c, n, s)                                                    \
  if (!(J.f = (*env)->GetStaticMethodID(env, J.c, n, s))) {                 \
    (*env)->ExceptionClear(env);                                            \
    snprintf(J.err, sizeof J.err, "unsupported: Java method %s missing", n); \
    goto out;                                                               \
  }
  CLS(object, "java/lang/Object");
  MID(to_string, object, "toString", "()Ljava/lang/String;");
  CLS(throwable, "java/lang/Throwable");
  CLS(ctx, "javax/net/ssl/SSLContext");
  CLS(engine, "javax/net/ssl/SSLEngine");
  CLS(params, "javax/net/ssl/SSLParameters");
  CLS(result, "javax/net/ssl/SSLEngineResult");
  CLS(status, "javax/net/ssl/SSLEngineResult$Status");
  CLS(hs, "javax/net/ssl/SSLEngineResult$HandshakeStatus");
  CLS(session, "javax/net/ssl/SSLSession");
  CLS(buffer, "java/nio/Buffer");
  CLS(runnable, "java/lang/Runnable");
  CLS(list_cls, "java/util/Collections");
  CLS(sni, "javax/net/ssl/SNIHostName");
  CLS(hv_cls, "javax/net/ssl/HttpsURLConnection");
  SMID(ctx_default, ctx, "getDefault", "()Ljavax/net/ssl/SSLContext;");
  MID(ctx_create_engine, ctx, "createSSLEngine", "(Ljava/lang/String;I)Ljavax/net/ssl/SSLEngine;");
  MID(ctx_provider, ctx, "getProvider", "()Ljava/security/Provider;");
  MID(eng_client_mode, engine, "setUseClientMode", "(Z)V");
  MID(eng_get_params, engine, "getSSLParameters", "()Ljavax/net/ssl/SSLParameters;");
  MID(eng_set_params, engine, "setSSLParameters", "(Ljavax/net/ssl/SSLParameters;)V");
  MID(eng_begin, engine, "beginHandshake", "()V");
  MID(eng_hs, engine, "getHandshakeStatus", "()Ljavax/net/ssl/SSLEngineResult$HandshakeStatus;");
  MID(eng_wrap, engine, "wrap", "(Ljava/nio/ByteBuffer;Ljava/nio/ByteBuffer;)Ljavax/net/ssl/SSLEngineResult;");
  MID(eng_unwrap, engine, "unwrap", "(Ljava/nio/ByteBuffer;Ljava/nio/ByteBuffer;)Ljavax/net/ssl/SSLEngineResult;");
  MID(eng_task, engine, "getDelegatedTask", "()Ljava/lang/Runnable;");
  MID(eng_session, engine, "getSession", "()Ljavax/net/ssl/SSLSession;");
  MID(eng_close_out, engine, "closeOutbound", "()V");
  MID(eng_close_in, engine, "closeInbound", "()V");
  MID(params_ident, params, "setEndpointIdentificationAlgorithm", "(Ljava/lang/String;)V");
  MID(params_server_names, params, "setServerNames", "(Ljava/util/List;)V");
  MID(res_status, result, "getStatus", "()Ljavax/net/ssl/SSLEngineResult$Status;");
  MID(res_hs, result, "getHandshakeStatus", "()Ljavax/net/ssl/SSLEngineResult$HandshakeStatus;");
  MID(res_consumed, result, "bytesConsumed", "()I");
  MID(res_produced, result, "bytesProduced", "()I");
  {
    jclass e = (*env)->FindClass(env, "java/lang/Enum");
    if (!e || !(J.enum_ordinal = (*env)->GetMethodID(env, e, "ordinal", "()I"))) {
      (*env)->ExceptionClear(env);
      snprintf(J.err, sizeof J.err, "unsupported: Enum.ordinal missing");
      goto out;
    }
  }
  MID(sess_protocol, session, "getProtocol", "()Ljava/lang/String;");
  MID(sess_cipher, session, "getCipherSuite", "()Ljava/lang/String;");
  MID(sess_packet, session, "getPacketBufferSize", "()I");
  MID(sess_app, session, "getApplicationBufferSize", "()I");
  MID(buf_position, buffer, "position", "()I");
  MID(buf_set_position, buffer, "position", "(I)Ljava/nio/Buffer;");
  MID(buf_set_limit, buffer, "limit", "(I)Ljava/nio/Buffer;");
  MID(buf_clear, buffer, "clear", "()Ljava/nio/Buffer;");
  MID(task_run, runnable, "run", "()V");
  SMID(list_singleton, list_cls, "singletonList", "(Ljava/lang/Object;)Ljava/util/List;");
  MID(sni_new, sni, "<init>", "(Ljava/lang/String;)V");
  SMID(hv_default, hv_cls, "getDefaultHostnameVerifier", "()Ljavax/net/ssl/HostnameVerifier;");
  {
    jclass v = (*env)->FindClass(env, "javax/net/ssl/HostnameVerifier");
    if (!v || !(J.hv_verify = (*env)->GetMethodID(env, v, "verify", "(Ljava/lang/String;Ljavax/net/ssl/SSLSession;)Z"))) {
      (*env)->ExceptionClear(env);
      snprintf(J.err, sizeof J.err, "unsupported: HostnameVerifier.verify missing");
      goto out;
    }
  }
  // On Android the platform's default HostnameVerifier (OkHostnameVerifier) checks the name as well; a desktop JVM
  // (tests) has no such default and relies on endpoint identification alone.
  J.android_build = global_class(env, "android/os/Build");
  {
    jobject ctx = (*env)->CallStaticObjectMethod(env, J.ctx, J.ctx_default);
    if (describe_exception(env, J.err, sizeof J.err, "SSLContext.getDefault") || !ctx) goto out;
    jobject prov = (*env)->CallObjectMethod(env, ctx, J.ctx_provider);
    jstring name = prov ? (jstring)(*env)->CallObjectMethod(env, prov, J.to_string) : NULL;
    if ((*env)->ExceptionCheck(env)) {
      (*env)->ExceptionClear(env);
      name = NULL;
    }
    const char *n = name ? (*env)->GetStringUTFChars(env, name, NULL) : NULL;
    snprintf(J.version, sizeof J.version, "Android SSLEngine (%s)", n ? n : "system");
    if (n) (*env)->ReleaseStringUTFChars(env, name, n);
  }
  J.ok = 1;
out:
  (*env)->PopLocalFrame(env, NULL);
#undef CLS
#undef MID
#undef SMID
}

static JNIEnv *ready(char *err_buf, int32_t err_cap) {
  pthread_once(&g_jni_once, jni_init);
  if (!J.ok) {
    set_err(err_buf, err_cap, "%s", J.err[0] ? J.err : "unsupported: no Java TLS");
    return NULL;
  }
  JNIEnv *env = jenv();
  if (!env) set_err(err_buf, err_cap, "unsupported: cannot attach this thread to the Java VM");
  return env;
}

const char *pion_tls_version(void) {
  pthread_once(&g_jni_once, jni_init);
  return J.ok ? J.version : "none (Android: no Java VM)";
}

/* ------------------------------------------------------------------------- */
/* A connection: the engine and three direct buffers over C memory.          */
/* ------------------------------------------------------------------------- */

typedef struct {
  uint8_t *mem;
  int32_t cap;
  int32_t len;  // bytes held: [0, len) (net_in: received, not yet unwrapped; app_in: [off, len) not yet read)
  int32_t off;
  jobject buf;  // global ref to a direct ByteBuffer over mem
} JBuf;

typedef struct {
  int fd;
  int eof;
  jobject engine;
  JBuf net_in, net_out, app_in;
  pthread_mutex_t rd, wr;
  char host[256];
  char protocol[32];
  char cipher[96];
} AConn;

enum { HS_NOT = 0, HS_FINISHED = 1, HS_TASK = 2, HS_WRAP = 3, HS_UNWRAP = 4, HS_UNWRAP_AGAIN = 5 };
enum { ST_UNDERFLOW = 0, ST_OVERFLOW = 1, ST_OK = 2, ST_CLOSED = 3 };

static int jbuf_init(JNIEnv *env, JBuf *b, int32_t cap) {
  uint8_t *m = (uint8_t *)malloc((size_t)cap);
  if (!m) return -1;
  jobject local = (*env)->NewDirectByteBuffer(env, m, cap);
  if (!local) {
    (*env)->ExceptionClear(env);
    free(m);
    return -1;
  }
  jobject g = (*env)->NewGlobalRef(env, local);
  (*env)->DeleteLocalRef(env, local);
  if (b->buf) (*env)->DeleteGlobalRef(env, b->buf);
  if (b->mem && b->len > b->off) memcpy(m, b->mem + b->off, (size_t)(b->len - b->off));
  int32_t held = b->len - b->off;
  free(b->mem);
  b->mem = m;
  b->cap = cap;
  b->len = held > 0 ? held : 0;
  b->off = 0;
  b->buf = g;
  return 0;
}

static void jbuf_free(JNIEnv *env, JBuf *b) {
  if (b->buf && env) (*env)->DeleteGlobalRef(env, b->buf);
  free(b->mem);
  memset(b, 0, sizeof *b);
}

// Sets the Java buffer to [pos, lim).
static void jbuf_window(JNIEnv *env, jobject buf, int32_t pos, int32_t lim) {
  (*env)->DeleteLocalRef(env, (*env)->CallObjectMethod(env, buf, J.buf_clear));
  (*env)->DeleteLocalRef(env, (*env)->CallObjectMethod(env, buf, J.buf_set_limit, lim));
  (*env)->DeleteLocalRef(env, (*env)->CallObjectMethod(env, buf, J.buf_set_position, pos));
}

static int ordinal(JNIEnv *env, jobject e) {
  if (!e) return -1;
  int o = (*env)->CallIntMethod(env, e, J.enum_ordinal);
  (*env)->DeleteLocalRef(env, e);
  return o;
}

static int engine_hs(JNIEnv *env, AConn *c) {
  return ordinal(env, (*env)->CallObjectMethod(env, c->engine, J.eng_hs));
}

static void run_tasks(JNIEnv *env, AConn *c) {
  for (;;) {
    jobject t = (*env)->CallObjectMethod(env, c->engine, J.eng_task);
    if (!t || (*env)->ExceptionCheck(env)) break;
    (*env)->CallVoidMethod(env, t, J.task_run);
    (*env)->DeleteLocalRef(env, t);
    if ((*env)->ExceptionCheck(env)) break;
  }
}

static int send_all(int fd, const uint8_t *p, int32_t n) {
  while (n > 0) {
    ssize_t w = send(fd, p, (size_t)n, MSG_NOSIGNAL);
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) return -1;
    p += w;
    n -= (int32_t)w;
  }
  return 0;
}

// Reads more of the socket into net_in (growing it when full); 1 read, 0 end of stream, -1 error.
static int recv_more(JNIEnv *env, AConn *c) {
  JBuf *b = &c->net_in;
  if (b->len == b->cap && jbuf_init(env, b, b->cap * 2) != 0) return -1;
  for (;;) {
    ssize_t r = recv(c->fd, b->mem + b->len, (size_t)(b->cap - b->len), 0);
    if (r < 0 && errno == EINTR) continue;
    if (r < 0) return -1;
    if (r == 0) return 0;
    b->len += (int32_t)r;
    return 1;
  }
}

typedef struct {
  int status, hs, consumed, produced;
} Res;

static int read_result(JNIEnv *env, jobject r, Res *out) {
  if (!r) return -1;
  out->status = ordinal(env, (*env)->CallObjectMethod(env, r, J.res_status));
  out->hs = ordinal(env, (*env)->CallObjectMethod(env, r, J.res_hs));
  out->consumed = (*env)->CallIntMethod(env, r, J.res_consumed);
  out->produced = (*env)->CallIntMethod(env, r, J.res_produced);
  (*env)->DeleteLocalRef(env, r);
  return (*env)->ExceptionCheck(env) ? -1 : 0;
}

// Wraps `src` (len bytes, may be NULL/0 for handshake or close messages) and sends what it makes. Returns the bytes
// of src consumed, or -1.
static int32_t wrap_send(JNIEnv *env, AConn *c, const uint8_t *src, int32_t len, Res *res, char *err, int32_t cap) {
  static uint8_t empty_mem[1];
  jobject in = (*env)->NewDirectByteBuffer(env, src && len > 0 ? (void *)src : (void *)empty_mem, src && len > 0 ? len : 0);
  if (!in) {
    describe_exception(env, err, cap, "wrap");
    return -1;
  }
  for (;;) {
    jbuf_window(env, c->net_out.buf, 0, c->net_out.cap);
    jobject r = (*env)->CallObjectMethod(env, c->engine, J.eng_wrap, in, c->net_out.buf);
    if (describe_exception(env, err, cap, "TLS") || read_result(env, r, res) != 0) {
      (*env)->DeleteLocalRef(env, in);
      if (err && !err[0]) set_err(err, cap, "TLS write failed");
      return -1;
    }
    if (res->status == ST_OVERFLOW) {
      jobject s = (*env)->CallObjectMethod(env, c->engine, J.eng_session);
      int32_t want = s ? (*env)->CallIntMethod(env, s, J.sess_packet) : 0;
      if (s) (*env)->DeleteLocalRef(env, s);
      if (want <= c->net_out.cap) want = c->net_out.cap * 2;
      if (jbuf_init(env, &c->net_out, want) != 0) break;
      continue;
    }
    break;
  }
  (*env)->DeleteLocalRef(env, in);
  if (res->produced > 0 && send_all(c->fd, c->net_out.mem, res->produced) != 0) {
    set_err(err, cap, "TLS write: the connection broke (%s)", strerror(errno));
    return -1;
  }
  if (res->status == ST_CLOSED && res->produced == 0 && len > 0) {
    set_err(err, cap, "TLS write: the connection is closed");
    return -1;
  }
  return res->consumed;
}

// One unwrap of what net_in holds into app_in (app_in must be empty). Returns the result; -1 on an exception.
static int unwrap_once(JNIEnv *env, AConn *c, Res *res, char *err, int32_t cap) {
  for (;;) {
    jbuf_window(env, c->net_in.buf, 0, c->net_in.len);
    jbuf_window(env, c->app_in.buf, 0, c->app_in.cap);
    jobject r = (*env)->CallObjectMethod(env, c->engine, J.eng_unwrap, c->net_in.buf, c->app_in.buf);
    if (describe_exception(env, err, cap, "TLS") || read_result(env, r, res) != 0) {
      if (err && !err[0]) set_err(err, cap, "TLS read failed");
      return -1;
    }
    if (res->status == ST_OVERFLOW) {
      jobject s = (*env)->CallObjectMethod(env, c->engine, J.eng_session);
      int32_t want = s ? (*env)->CallIntMethod(env, s, J.sess_app) : 0;
      if (s) (*env)->DeleteLocalRef(env, s);
      if (want <= c->app_in.cap) want = c->app_in.cap * 2;
      c->app_in.len = c->app_in.off = 0;
      if (jbuf_init(env, &c->app_in, want) != 0) return -1;
      continue;
    }
    break;
  }
  if (res->consumed > 0) {
    memmove(c->net_in.mem, c->net_in.mem + res->consumed, (size_t)(c->net_in.len - res->consumed));
    c->net_in.len -= res->consumed;
  }
  c->app_in.off = 0;
  c->app_in.len = res->produced;
  return 0;
}

static void conn_free(JNIEnv *env, AConn *c) {
  if (!c) return;
  if (env) {
    jbuf_free(env, &c->net_in);
    jbuf_free(env, &c->net_out);
    jbuf_free(env, &c->app_in);
    if (c->engine) (*env)->DeleteGlobalRef(env, c->engine);
  }
  pthread_mutex_destroy(&c->rd);
  pthread_mutex_destroy(&c->wr);
  free(c);
}

static int is_ip_literal(const char *h) {
  if (strchr(h, ':')) return 1;
  for (const char *p = h; *p; p++)
    if (!((*p >= '0' && *p <= '9') || *p == '.')) return 0;
  return 1;
}

static void session_strings(JNIEnv *env, AConn *c) {
  jobject s = (*env)->CallObjectMethod(env, c->engine, J.eng_session);
  if (!s) return;
  jstring p = (jstring)(*env)->CallObjectMethod(env, s, J.sess_protocol);
  jstring k = (jstring)(*env)->CallObjectMethod(env, s, J.sess_cipher);
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    return;
  }
  const char *ps = p ? (*env)->GetStringUTFChars(env, p, NULL) : NULL;
  const char *ks = k ? (*env)->GetStringUTFChars(env, k, NULL) : NULL;
  snprintf(c->protocol, sizeof c->protocol, "%s", ps ? ps : "");
  snprintf(c->cipher, sizeof c->cipher, "%s", ks ? ks : "");
  if (ps) (*env)->ReleaseStringUTFChars(env, p, ps);
  if (ks) (*env)->ReleaseStringUTFChars(env, k, ks);
}

static int handshake(JNIEnv *env, AConn *c, char *err, int32_t cap) {
  (*env)->CallVoidMethod(env, c->engine, J.eng_begin);
  if (describe_exception(env, err, cap, "TLS handshake")) return -1;
  for (int guard = 0; guard < 100000; guard++) {
    int hs = engine_hs(env, c);
    if (describe_exception(env, err, cap, "TLS handshake")) return -1;
    Res res;
    switch (hs) {
      case HS_NOT:
      case HS_FINISHED:
        return 0;
      case HS_TASK:
        run_tasks(env, c);
        if (describe_exception(env, err, cap, "TLS handshake")) return -1;
        break;
      case HS_WRAP:
        if (wrap_send(env, c, NULL, 0, &res, err, cap) < 0) return -1;
        if (res.status == ST_CLOSED) {
          set_err(err, cap, "TLS handshake: the engine closed");
          return -1;
        }
        break;
      case HS_UNWRAP:
      case HS_UNWRAP_AGAIN: {
        if (c->net_in.len == 0 && hs == HS_UNWRAP) {
          int r = recv_more(env, c);
          if (r <= 0) {
            set_err(err, cap, "TLS handshake: the server closed the connection");
            return -1;
          }
        }
        // Application data in the server's first flight stays in app_in for the first read.
        int32_t held = c->app_in.len - c->app_in.off;
        if (held > 0) return 0;
        if (unwrap_once(env, c, &res, err, cap) != 0) return -1;
        if (res.status == ST_UNDERFLOW) {
          int r = recv_more(env, c);
          if (r <= 0) {
            set_err(err, cap, "TLS handshake: the server closed the connection");
            return -1;
          }
        } else if (res.status == ST_CLOSED) {
          set_err(err, cap, "TLS handshake: the server closed the session");
          return -1;
        }
        break;
      }
      default:
        set_err(err, cap, "TLS handshake: unknown engine state %d", hs);
        return -1;
    }
  }
  set_err(err, cap, "TLS handshake did not finish");
  return -1;
}

void *pion_tls_wrap_fd(int32_t fd, const char *host, int32_t verify_cert, char *err_buf, int32_t err_cap) {
  if (err_buf && err_cap > 0) err_buf[0] = 0;
  if (!verify_cert) {
    set_err(err_buf, err_cap, "unsupported: Android TLS always verifies the server");
    return NULL;
  }
  JNIEnv *env = ready(err_buf, err_cap);
  if (!env) return NULL;
  if ((*env)->PushLocalFrame(env, 64) != 0) {
    (*env)->ExceptionClear(env);
    set_err(err_buf, err_cap, "JNI out of memory");
    return NULL;
  }
  AConn *c = (AConn *)calloc(1, sizeof(AConn));
  if (!c) {
    (*env)->PopLocalFrame(env, NULL);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  c->fd = fd;
  pthread_mutex_init(&c->rd, NULL);
  pthread_mutex_init(&c->wr, NULL);
  snprintf(c->host, sizeof c->host, "%s", host ? host : "");

  jobject ctx = (*env)->CallStaticObjectMethod(env, J.ctx, J.ctx_default);
  if (describe_exception(env, err_buf, err_cap, "SSLContext") || !ctx) goto fail;
  jstring jhost = (*env)->NewStringUTF(env, c->host);
  jobject eng = (*env)->CallObjectMethod(env, ctx, J.ctx_create_engine, jhost, (jint)443);
  if (describe_exception(env, err_buf, err_cap, "SSLEngine") || !eng) goto fail;
  c->engine = (*env)->NewGlobalRef(env, eng);
  (*env)->CallVoidMethod(env, eng, J.eng_client_mode, JNI_TRUE);
  jobject params = (*env)->CallObjectMethod(env, eng, J.eng_get_params);
  if (describe_exception(env, err_buf, err_cap, "SSLParameters") || !params) goto fail;
  (*env)->CallVoidMethod(env, params, J.params_ident, (*env)->NewStringUTF(env, "HTTPS"));
  if (describe_exception(env, err_buf, err_cap, "SSLParameters")) goto fail;
  if (c->host[0] && !is_ip_literal(c->host)) {
    jobject name = (*env)->NewObject(env, J.sni, J.sni_new, jhost);
    if (!describe_exception(env, err_buf, err_cap, "SNI") && name) {
      jobject list = (*env)->CallStaticObjectMethod(env, J.list_cls, J.list_singleton, name);
      if (list) (*env)->CallVoidMethod(env, params, J.params_server_names, list);
    }
    if (describe_exception(env, err_buf, err_cap, "SNI")) goto fail;
  }
  (*env)->CallVoidMethod(env, eng, J.eng_set_params, params);
  if (describe_exception(env, err_buf, err_cap, "SSLParameters")) goto fail;

  jobject sess = (*env)->CallObjectMethod(env, eng, J.eng_session);
  int32_t packet = sess ? (*env)->CallIntMethod(env, sess, J.sess_packet) : 0;
  int32_t app = sess ? (*env)->CallIntMethod(env, sess, J.sess_app) : 0;
  if (describe_exception(env, err_buf, err_cap, "SSLSession")) goto fail;
  if (packet < 18 * 1024) packet = 18 * 1024;
  if (app < 17 * 1024) app = 17 * 1024;
  if (jbuf_init(env, &c->net_in, packet * 2) != 0 || jbuf_init(env, &c->net_out, packet) != 0 ||
      jbuf_init(env, &c->app_in, app) != 0) {
    set_err(err_buf, err_cap, "out of memory");
    goto fail;
  }
  if (handshake(env, c, err_buf, err_cap) != 0) goto fail;
  if (J.android_build) {
    jobject hv = (*env)->CallStaticObjectMethod(env, J.hv_cls, J.hv_default);
    jobject s2 = (*env)->CallObjectMethod(env, eng, J.eng_session);
    jboolean ok = hv && s2 ? (*env)->CallBooleanMethod(env, hv, J.hv_verify, jhost, s2) : JNI_FALSE;
    if (describe_exception(env, err_buf, err_cap, "hostname check")) goto fail;
    if (!ok) {
      set_err(err_buf, err_cap, "TLS: the server's certificate does not name %s", c->host);
      goto fail;
    }
  }
  session_strings(env, c);
  (*env)->PopLocalFrame(env, NULL);
  return c;

fail:
  if (err_buf && err_cap > 0 && !err_buf[0]) set_err(err_buf, err_cap, "TLS handshake failed");
  (*env)->ExceptionClear(env);
  (*env)->PopLocalFrame(env, NULL);
  conn_free(env, c);  // fd stays the caller's (tls_abi: not taken on failure)
  return NULL;
}

void *pion_tls_connect(const char *host, int32_t port, int32_t verify_cert, int32_t *out_fd, char *err_buf,
                       int32_t err_cap) {
  if (out_fd) *out_fd = -1;
  char ps[16];
  snprintf(ps, sizeof ps, "%d", (int)port);
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof hints);
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  if (getaddrinfo(host, ps, &hints, &res) != 0 || !res) {
    set_err(err_buf, err_cap, "cannot resolve %s", host);
    return NULL;
  }
  int fd = -1;
  for (struct addrinfo *a = res; a; a = a->ai_next) {
    fd = socket(a->ai_family, a->ai_socktype | SOCK_CLOEXEC, a->ai_protocol);
    if (fd < 0) continue;
    if (connect(fd, a->ai_addr, a->ai_addrlen) == 0) break;
    close(fd);
    fd = -1;
  }
  freeaddrinfo(res);
  if (fd < 0) {
    set_err(err_buf, err_cap, "cannot connect to %s:%d", host, (int)port);
    return NULL;
  }
  void *h = pion_tls_wrap_fd(fd, host, verify_cert, err_buf, err_cap);
  if (!h) {
    close(fd);
    return NULL;
  }
  if (out_fd) *out_fd = fd;
  return h;
}

static int32_t copy_str(const char *s, char *buf, int32_t cap) {
  if (!buf || cap <= 0) return 0;
  snprintf(buf, (size_t)cap, "%s", s ? s : "");
  return (int32_t)strlen(buf);
}

int32_t pion_tls_protocol(void *h, char *buf, int32_t cap) { return copy_str(h ? ((AConn *)h)->protocol : "", buf, cap); }
int32_t pion_tls_cipher(void *h, char *buf, int32_t cap) { return copy_str(h ? ((AConn *)h)->cipher : "", buf, cap); }
int32_t pion_tls_peer_sni(void *h, char *buf, int32_t cap) { return copy_str(h ? ((AConn *)h)->host : "", buf, cap); }

int32_t pion_tls_write(void *h, const uint8_t *data, int32_t len, char *err_buf, int32_t err_cap) {
  AConn *c = (AConn *)h;
  if (err_buf && err_cap > 0) err_buf[0] = 0;
  if (!c) {
    set_err(err_buf, err_cap, "TLS write: no connection");
    return -1;
  }
  JNIEnv *env = ready(err_buf, err_cap);
  if (!env) return -1;
  if ((*env)->PushLocalFrame(env, 32) != 0) {
    (*env)->ExceptionClear(env);
    set_err(err_buf, err_cap, "JNI out of memory");
    return -1;
  }
  pthread_mutex_lock(&c->wr);
  int32_t done = 0;
  while (done < len) {
    Res res;
    int32_t n = wrap_send(env, c, data + done, len - done, &res, err_buf, err_cap);
    if (n < 0) {
      done = -1;
      break;
    }
    if (n == 0 && res.status != ST_OK) {
      set_err(err_buf, err_cap, "TLS write: the connection is closed");
      done = -1;
      break;
    }
    done += n;
  }
  pthread_mutex_unlock(&c->wr);
  (*env)->ExceptionClear(env);
  (*env)->PopLocalFrame(env, NULL);
  return done;
}

// Up to max_bytes of the server's data; 0 at the end of the stream, -1 on an error.
int32_t pion_tls_read(void *h, uint8_t *buf, int32_t max_bytes) {
  AConn *c = (AConn *)h;
  if (!c || max_bytes <= 0) return -1;
  JNIEnv *env = ready(NULL, 0);
  if (!env) return -1;
  if ((*env)->PushLocalFrame(env, 32) != 0) {
    (*env)->ExceptionClear(env);
    return -1;
  }
  pthread_mutex_lock(&c->rd);
  int32_t out = -1;
  char err[8];
  for (int guard = 0; guard < 1000000; guard++) {
    int32_t held = c->app_in.len - c->app_in.off;
    if (held > 0) {
      int32_t n = held < max_bytes ? held : max_bytes;
      memcpy(buf, c->app_in.mem + c->app_in.off, (size_t)n);
      c->app_in.off += n;
      out = n;
      break;
    }
    if (c->eof) {
      out = 0;
      break;
    }
    if (c->net_in.len == 0) {
      int r = recv_more(env, c);
      if (r <= 0) {
        c->eof = 1;
        out = r == 0 ? 0 : -1;
        break;
      }
    }
    Res res;
    if (unwrap_once(env, c, &res, err, sizeof err) != 0) break;
    if (res.status == ST_CLOSED) {
      c->eof = 1;
      out = 0;
      break;
    }
    if (res.hs == HS_TASK) run_tasks(env, c);
    if (engine_hs(env, c) == HS_WRAP) {
      // A post-handshake answer (a KeyUpdate's): sent under the write lock.
      Res wr;
      pthread_mutex_lock(&c->wr);
      int32_t w = wrap_send(env, c, NULL, 0, &wr, err, sizeof err);
      pthread_mutex_unlock(&c->wr);
      if (w < 0) break;
    }
    if (res.status == ST_UNDERFLOW || (res.consumed == 0 && res.produced == 0)) {
      int r = recv_more(env, c);
      if (r <= 0) {
        c->eof = 1;
        out = r == 0 ? 0 : -1;
        break;
      }
    }
  }
  pthread_mutex_unlock(&c->rd);
  (*env)->ExceptionClear(env);
  (*env)->PopLocalFrame(env, NULL);
  return out;
}

void pion_tls_close(void *h) {
  AConn *c = (AConn *)h;
  if (!c) return;
  JNIEnv *env = ready(NULL, 0);
  if (env && (*env)->PushLocalFrame(env, 16) == 0) {
    char err[8];
    Res res;
    pthread_mutex_lock(&c->wr);
    (*env)->CallVoidMethod(env, c->engine, J.eng_close_out);
    if (!(*env)->ExceptionCheck(env)) (void)wrap_send(env, c, NULL, 0, &res, err, sizeof err);  // close_notify
    pthread_mutex_unlock(&c->wr);
    (*env)->ExceptionClear(env);
    (*env)->PopLocalFrame(env, NULL);
  }
  if (c->fd >= 0) close(c->fd);
  conn_free(env, c);
}

void *pion_tls_listen(const char *host, int32_t port, const char *cert_pem, const char *key_pem, int32_t *out_fd,
                      int32_t *out_port, char *err_buf, int32_t err_cap) {
  (void)host; (void)port; (void)cert_pem; (void)key_pem;
  if (out_fd) *out_fd = -1;
  if (out_port) *out_port = 0;
  set_err(err_buf, err_cap, "unsupported: no TLS server on Android");
  return NULL;
}

void *pion_tls_accept(void *lh, int32_t *out_fd, char *sni_buf, int32_t sni_cap, char *err_buf, int32_t err_cap) {
  (void)lh; (void)sni_buf; (void)sni_cap;
  if (out_fd) *out_fd = -1;
  set_err(err_buf, err_cap, "unsupported: no TLS server on Android");
  return NULL;
}

void pion_tls_listener_close(void *lh) { (void)lh; }
