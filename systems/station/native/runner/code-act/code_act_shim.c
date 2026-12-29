/*
 * Thin C11 shim between Rust (`src/code_act.rs`) and QuickJS-NG (`qjsng/`).
 *
 * Keeping all JSValue handling in C avoids ABI/NaN-boxing differences across
 * Linux, macOS, and Windows (MSVC & MinGW). No quickjs-libc, no module loader,
 * and dynamic code generation (eval / Function / AsyncFunction /
 * GeneratorFunction / AsyncGeneratorFunction) is denied at the engine level.
 */

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "quickjs.h"

#define QCA_MAX_PENDING 16384
#define QCA_OOM_FORMAT_HEADROOM (4u * 1024u * 1024u)

typedef uint64_t (*QcaRpcFn)(void *opaque, const char *req, size_t len);
typedef void (*QcaLogFn)(void *opaque, const char *line, size_t len);
typedef uint64_t (*QcaSleepFn)(void *opaque, uint32_t ms);
typedef int (*QcaInterruptFn)(void *opaque);

typedef struct QcaHost {
    QcaRpcFn rpc;
    QcaLogFn log;
    QcaSleepFn sleep;
    QcaInterruptFn interrupt;
    void *opaque;
} QcaHost;

typedef struct QcaPending {
    uint64_t id;
    JSValue resolve_fn;
} QcaPending;

typedef struct QcaPendingList {
    QcaPending *items;
    size_t len;
    size_t cap;
} QcaPendingList;

typedef struct QcaEngine {
    JSRuntime *rt;
    JSContext *ctx;
    QcaHost host;
    size_t mem_limit;
    int interrupted;
    JSValue top_promise;
    QcaPendingList pending_rpcs;
    QcaPendingList pending_timers;
} QcaEngine;

static char *qca_dup_bytes(const char *src, size_t len) {
    char *buf = (char *)malloc(len + 1);
    if (!buf) {
        return NULL;
    }
    if (len > 0 && src) {
        memcpy(buf, src, len);
    }
    buf[len] = '\0';
    return buf;
}

static void qca_set_out(char **out_ptr, size_t *out_len, const char *src, size_t len) {
    if (!out_ptr || !out_len) {
        return;
    }
    char *copy = qca_dup_bytes(src, len);
    if (copy) {
        *out_ptr = copy;
        *out_len = len;
    } else {
        *out_ptr = NULL;
        *out_len = 0;
    }
}

static void qca_set_cstr(char **out_ptr, size_t *out_len, const char *s) {
    if (!s) {
        s = "";
    }
    qca_set_out(out_ptr, out_len, s, strlen(s));
}

static bool qca_pending_push(QcaPendingList *list, uint64_t id, JSValue resolve_fn) {
    if (list->len >= QCA_MAX_PENDING) {
        return false;
    }
    if (list->len == list->cap) {
        size_t new_cap = list->cap ? list->cap * 2 : 16;
        if (new_cap > QCA_MAX_PENDING) {
            new_cap = QCA_MAX_PENDING;
        }
        QcaPending *grown = (QcaPending *)realloc(list->items, new_cap * sizeof(QcaPending));
        if (!grown) {
            return false;
        }
        list->items = grown;
        list->cap = new_cap;
    }
    list->items[list->len].id = id;
    list->items[list->len].resolve_fn = resolve_fn;
    list->len++;
    return true;
}

static bool qca_pending_take(QcaPendingList *list, uint64_t id, JSValue *out_fn) {
    for (size_t i = 0; i < list->len; i++) {
        if (list->items[i].id == id) {
            *out_fn = list->items[i].resolve_fn;
            list->len--;
            if (i < list->len) {
                list->items[i] = list->items[list->len];
            }
            return true;
        }
    }
    return false;
}

static void qca_pending_free(JSContext *ctx, QcaPendingList *list) {
    for (size_t i = 0; i < list->len; i++) {
        JS_FreeValue(ctx, list->items[i].resolve_fn);
    }
    free(list->items);
    list->items = NULL;
    list->len = 0;
    list->cap = 0;
}

static int qca_interrupt_handler(JSContext *ctx, void *opaque) {
    (void)ctx;
    QcaEngine *eng = (QcaEngine *)opaque;
    if (eng && eng->host.interrupt) {
        int stop = eng->host.interrupt(eng->host.opaque);
        if (stop) {
            eng->interrupted = 1;
            return 1;
        }
    }
    return 0;
}

/*
 * Deny eval(), (0,eval)(), Function(), AsyncFunction(), GeneratorFunction(),
 * and AsyncGeneratorFunction(). Returning -1 with no pending exception makes
 * QuickJS-NG throw `EvalError: code generation from strings disallowed`.
 */
static int qca_ensure_can_compile(JSContext *ctx, const JSCompileInfo *info, void *opaque) {
    (void)ctx;
    (void)info;
    (void)opaque;
    return -1;
}

static void qca_format_val_error(
    QcaEngine *eng,
    JSValueConst exc,
    char **err_out,
    size_t *err_len,
    int *is_oom_out
) {
    if (is_oom_out) {
        *is_oom_out = 0;
    }

    JSMemoryUsage usage;
    memset(&usage, 0, sizeof(usage));
    JS_ComputeMemoryUsage(eng->rt, &usage);
    bool uncatchable = JS_IsUncatchableError(exc);

    /* Temporarily relax memory limit solely to read error strings safely after OOM. */
    if (eng->mem_limit > 0) {
        JS_SetMemoryLimit(eng->rt, eng->mem_limit + QCA_OOM_FORMAT_HEADROOM);
    }

    JSContext *ctx = eng->ctx;
    char *formatted = NULL;
    size_t formatted_len = 0;

    if (JS_IsObject(exc)) {
        JSAtom name_atom = JS_NewAtom(ctx, "name");
        JSAtom msg_atom = JS_NewAtom(ctx, "message");
        int has_name = (name_atom != JS_ATOM_NULL) ? JS_HasProperty(ctx, exc, name_atom) : 0;
        int has_msg = (msg_atom != JS_ATOM_NULL) ? JS_HasProperty(ctx, exc, msg_atom) : 0;
        if (has_name < 0 || has_msg < 0) {
            JSValue ignored = JS_GetException(ctx);
            JS_FreeValue(ctx, ignored);
            has_name = 0;
            has_msg = 0;
        }
        if (has_name > 0 && has_msg > 0) {
            JSValue name_v = JS_GetProperty(ctx, exc, name_atom);
            JSValue msg_v = JS_GetProperty(ctx, exc, msg_atom);
            if (!JS_IsException(name_v) && !JS_IsException(msg_v)) {
                size_t nlen = 0;
                size_t mlen = 0;
                const char *nstr = JS_ToCStringLen(ctx, &nlen, name_v);
                const char *mstr = JS_ToCStringLen(ctx, &mlen, msg_v);
                if (nstr && mstr) {
                    size_t total = nlen + 2 + mlen;
                    formatted = (char *)malloc(total + 1);
                    if (formatted) {
                        memcpy(formatted, nstr, nlen);
                        formatted[nlen] = ':';
                        formatted[nlen + 1] = ' ';
                        memcpy(formatted + nlen + 2, mstr, mlen);
                        formatted[total] = '\0';
                        formatted_len = total;
                    }
                } else {
                    JSValue ignored = JS_GetException(ctx);
                    JS_FreeValue(ctx, ignored);
                }
                if (nstr) {
                    JS_FreeCString(ctx, nstr);
                }
                if (mstr) {
                    JS_FreeCString(ctx, mstr);
                }
            } else {
                JSValue ignored = JS_GetException(ctx);
                JS_FreeValue(ctx, ignored);
            }
            JS_FreeValue(ctx, name_v);
            JS_FreeValue(ctx, msg_v);
        }
        if (name_atom != JS_ATOM_NULL) {
            JS_FreeAtom(ctx, name_atom);
        }
        if (msg_atom != JS_ATOM_NULL) {
            JS_FreeAtom(ctx, msg_atom);
        }
    }

    if (!formatted) {
        size_t len = 0;
        const char *str = JS_ToCStringLen(ctx, &len, exc);
        if (str) {
            formatted = qca_dup_bytes(str, len);
            formatted_len = formatted ? len : 0;
            JS_FreeCString(ctx, str);
        } else {
            JSValue ignored = JS_GetException(ctx);
            JS_FreeValue(ctx, ignored);
        }
    }

    if (eng->mem_limit > 0) {
        JS_SetMemoryLimit(eng->rt, eng->mem_limit);
    }

    /*
     * Only classify as VM OOM when QuickJS itself raised an uncatchable VM OOM
     * (`JS_ThrowOutOfMemory` -> uncatchable `InternalError: out of memory`, or
     * `JS_NULL` when allocating the error object itself failed at the heap limit).
     * Never match arbitrary catchable user/RPC error strings containing "out of memory".
     */
    bool looks_oom = false;
    if (uncatchable && formatted && strcmp(formatted, "InternalError: out of memory") == 0) {
        looks_oom = true;
    } else if (JS_IsNull(exc) && eng->mem_limit > 0 &&
               usage.malloc_size >= (int64_t)((eng->mem_limit / 10u) * 8u)) {
        looks_oom = true;
    } else if (uncatchable && !formatted && eng->mem_limit > 0 &&
               usage.malloc_size >= (int64_t)((eng->mem_limit / 10u) * 8u)) {
        looks_oom = true;
    }

    if (is_oom_out && looks_oom) {
        *is_oom_out = 1;
    }

    if (formatted) {
        if (err_out && err_len) {
            *err_out = formatted;
            *err_len = formatted_len;
        } else {
            free(formatted);
        }
    } else if (looks_oom) {
        qca_set_cstr(err_out, err_len, "InternalError: out of memory");
    } else {
        qca_set_cstr(err_out, err_len, "Code-Act script failed");
    }
}

static void qca_take_pending_exception(
    QcaEngine *eng,
    char **err_out,
    size_t *err_len,
    int *is_oom_out
) {
    JSValue exc = JS_GetException(eng->ctx);
    qca_format_val_error(eng, exc, err_out, err_len, is_oom_out);
    JS_FreeValue(eng->ctx, exc);
}

static JSValue qca_bridge_rpc(
    JSContext *ctx,
    JSValueConst this_val,
    int argc,
    JSValueConst *argv
) {
    (void)this_val;
    QcaEngine *eng = (QcaEngine *)JS_GetContextOpaque(ctx);
    if (!eng || !eng->host.rpc) {
        return JS_ThrowInternalError(ctx, "rpc bridge unavailable");
    }
    if (argc < 1) {
        return JS_ThrowTypeError(ctx, "rpcBridge requires a JSON string");
    }
    size_t len = 0;
    const char *req = JS_ToCStringLen(ctx, &len, argv[0]);
    if (!req) {
        return JS_EXCEPTION;
    }

    JSValue resolving_funcs[2];
    JSValue promise = JS_NewPromiseCapability(ctx, resolving_funcs);
    if (JS_IsException(promise)) {
        JS_FreeCString(ctx, req);
        return JS_EXCEPTION;
    }

    uint64_t id = eng->host.rpc(eng->host.opaque, req, len);
    JS_FreeCString(ctx, req);
    JS_FreeValue(ctx, resolving_funcs[1]);

    if (id == 0) {
        JS_FreeValue(ctx, resolving_funcs[0]);
        JS_FreeValue(ctx, promise);
        return JS_ThrowInternalError(ctx, "failed to dispatch Code-Act RPC");
    }

    if (!qca_pending_push(&eng->pending_rpcs, id, resolving_funcs[0])) {
        JS_FreeValue(ctx, resolving_funcs[0]);
        JS_FreeValue(ctx, promise);
        return JS_ThrowRangeError(ctx, "too many concurrent Code-Act RPC calls");
    }
    return promise;
}

static JSValue qca_bridge_log(
    JSContext *ctx,
    JSValueConst this_val,
    int argc,
    JSValueConst *argv
) {
    (void)this_val;
    QcaEngine *eng = (QcaEngine *)JS_GetContextOpaque(ctx);
    if (!eng || !eng->host.log || argc < 1) {
        return JS_UNDEFINED;
    }
    size_t len = 0;
    const char *line = JS_ToCStringLen(ctx, &len, argv[0]);
    if (!line) {
        return JS_EXCEPTION;
    }
    eng->host.log(eng->host.opaque, line, len);
    JS_FreeCString(ctx, line);
    return JS_UNDEFINED;
}

static JSValue qca_bridge_sleep(
    JSContext *ctx,
    JSValueConst this_val,
    int argc,
    JSValueConst *argv
) {
    (void)this_val;
    QcaEngine *eng = (QcaEngine *)JS_GetContextOpaque(ctx);
    if (!eng || !eng->host.sleep) {
        return JS_ThrowInternalError(ctx, "sleep bridge unavailable");
    }

    double raw_ms = 0.0;
    if (argc >= 1 && !JS_IsUndefined(argv[0])) {
        if (JS_ToFloat64(ctx, &raw_ms, argv[0]) < 0) {
            return JS_EXCEPTION;
        }
    }
    /* Match Node CHILD_BOOTSTRAP: Math.max(0, Math.min(5000, Number(ms) || 0)). */
    uint32_t clamped = 0;
    if (!isnan(raw_ms) && raw_ms > 0.0) {
        if (raw_ms >= 5000.0) {
            clamped = 5000u;
        } else {
            clamped = (uint32_t)raw_ms;
        }
    }

    JSValue resolving_funcs[2];
    JSValue promise = JS_NewPromiseCapability(ctx, resolving_funcs);
    if (JS_IsException(promise)) {
        return JS_EXCEPTION;
    }

    uint64_t id = eng->host.sleep(eng->host.opaque, clamped);
    JS_FreeValue(ctx, resolving_funcs[1]);
    if (id == 0) {
        JS_FreeValue(ctx, resolving_funcs[0]);
        JS_FreeValue(ctx, promise);
        return JS_ThrowInternalError(ctx, "failed to schedule Code-Act sleep");
    }

    if (!qca_pending_push(&eng->pending_timers, id, resolving_funcs[0])) {
        JS_FreeValue(ctx, resolving_funcs[0]);
        JS_FreeValue(ctx, promise);
        return JS_ThrowRangeError(ctx, "too many concurrent Code-Act timers");
    }
    return promise;
}

QcaEngine *qca_create(size_t mem_limit, size_t stack_limit, const QcaHost *host) {
    if (!host) {
        return NULL;
    }
    QcaEngine *eng = (QcaEngine *)calloc(1, sizeof(QcaEngine));
    if (!eng) {
        return NULL;
    }
    eng->host = *host;
    eng->mem_limit = mem_limit;
    eng->top_promise = JS_UNDEFINED;

    eng->rt = JS_NewRuntime();
    if (!eng->rt) {
        free(eng);
        return NULL;
    }
    JS_SetMemoryLimit(eng->rt, mem_limit);
    JS_SetMaxStackSize(eng->rt, stack_limit);
    JS_SetCanBlock(eng->rt, false);
    JS_SetInterruptHandler(eng->rt, qca_interrupt_handler, eng);

    JSDynamicCodeHooks hooks;
    memset(&hooks, 0, sizeof(hooks));
    hooks.ensure_can_compile = qca_ensure_can_compile;
    JS_SetDynamicCodeHooks(eng->rt, &hooks, NULL);

    eng->ctx = JS_NewContext(eng->rt);
    if (!eng->ctx) {
        JS_FreeRuntime(eng->rt);
        free(eng);
        return NULL;
    }
    JS_SetContextOpaque(eng->ctx, eng);
    return eng;
}

void qca_destroy(QcaEngine *eng) {
    if (!eng) {
        return;
    }
    if (eng->ctx) {
        qca_pending_free(eng->ctx, &eng->pending_rpcs);
        qca_pending_free(eng->ctx, &eng->pending_timers);
        JS_FreeValue(eng->ctx, eng->top_promise);
        JS_FreeContext(eng->ctx);
    }
    if (eng->rt) {
        JS_FreeRuntime(eng->rt);
    }
    free(eng);
}

int qca_setup(
    QcaEngine *eng,
    const char *setup_src,
    size_t setup_len,
    const char *mode,
    size_t mode_len,
    const char *help,
    size_t help_len,
    char **err_out,
    size_t *err_len
) {
    JSContext *ctx = eng->ctx;

    char *setup_buf = qca_dup_bytes(setup_src, setup_len);
    if (!setup_buf) {
        qca_set_cstr(err_out, err_len, "out of memory");
        return -1;
    }
    JSValue setup_fn = JS_Eval(
        ctx,
        setup_buf,
        setup_len,
        "code-act-setup.js",
        JS_EVAL_TYPE_GLOBAL
    );
    free(setup_buf);
    if (JS_IsException(setup_fn)) {
        qca_take_pending_exception(eng, err_out, err_len, NULL);
        return -1;
    }

    JSValue args[5];
    args[0] = JS_NewStringLen(ctx, mode, mode_len);
    args[1] = JS_NewStringLen(ctx, help, help_len);
    args[2] = JS_NewCFunction(ctx, qca_bridge_rpc, "rpcBridge", 1);
    args[3] = JS_NewCFunction(ctx, qca_bridge_log, "logBridge", 1);
    args[4] = JS_NewCFunction(ctx, qca_bridge_sleep, "sleepBridge", 1);

    int rc = 0;
    for (int i = 0; i < 5; i++) {
        if (JS_IsException(args[i])) {
            qca_take_pending_exception(eng, err_out, err_len, NULL);
            rc = -1;
            break;
        }
    }

    if (rc == 0) {
        JSValue ret = JS_Call(ctx, setup_fn, JS_UNDEFINED, 5, args);
        if (JS_IsException(ret)) {
            qca_take_pending_exception(eng, err_out, err_len, NULL);
            rc = -1;
        }
        JS_FreeValue(ctx, ret);
    }

    for (int i = 0; i < 5; i++) {
        JS_FreeValue(ctx, args[i]);
    }
    JS_FreeValue(ctx, setup_fn);
    return rc;
}

int qca_start_script(
    QcaEngine *eng,
    const char *wrapped_src,
    size_t wrapped_len,
    char **err_out,
    size_t *err_len,
    int *is_oom_out,
    int *is_interrupted_out
) {
    if (is_oom_out) {
        *is_oom_out = 0;
    }
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    JSContext *ctx = eng->ctx;
    char *wrapped_buf = qca_dup_bytes(wrapped_src, wrapped_len);
    if (!wrapped_buf) {
        if (is_oom_out) {
            *is_oom_out = 1;
        }
        qca_set_cstr(err_out, err_len, "Code-Act memory limit exceeded (out of memory)");
        return -1;
    }
    JSValue bytecode = JS_Eval(
        ctx,
        wrapped_buf,
        wrapped_len,
        "code-act.js",
        JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_COMPILE_ONLY
    );
    free(wrapped_buf);
    if (JS_IsException(bytecode)) {
        qca_take_pending_exception(eng, err_out, err_len, is_oom_out);
        if (is_interrupted_out) {
            *is_interrupted_out = eng->interrupted ? 1 : 0;
        }
        return -1;
    }

    JSValue promise = JS_EvalFunction(ctx, bytecode);
    if (JS_IsException(promise)) {
        qca_take_pending_exception(eng, err_out, err_len, is_oom_out);
        if (is_interrupted_out) {
            *is_interrupted_out = eng->interrupted ? 1 : 0;
        }
        return -1;
    }

    JS_FreeValue(ctx, eng->top_promise);
    eng->top_promise = promise;
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    return 0;
}

int qca_execute_pending_job(
    QcaEngine *eng,
    char **err_out,
    size_t *err_len,
    int *is_oom_out,
    int *is_interrupted_out
) {
    if (is_oom_out) {
        *is_oom_out = 0;
    }
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    JSContext *ctx1 = NULL;
    int ret = JS_ExecutePendingJob(eng->rt, &ctx1);
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    if (ret < 0) {
        if (ctx1) {
            JSValue exc = JS_GetException(ctx1);
            qca_format_val_error(eng, exc, err_out, err_len, is_oom_out);
            JS_FreeValue(ctx1, exc);
        } else {
            qca_set_cstr(err_out, err_len, "Code-Act microtask execution failed");
        }
        return -1;
    }
    return ret;
}

int qca_top_promise_state(QcaEngine *eng) {
    if (!JS_IsPromise(eng->top_promise)) {
        return -1;
    }
    switch (JS_PromiseState(eng->ctx, eng->top_promise)) {
        case JS_PROMISE_PENDING:
            return 0;
        case JS_PROMISE_FULFILLED:
            return 1;
        case JS_PROMISE_REJECTED:
            return 2;
        default:
            return -1;
    }
}

int qca_take_result(
    QcaEngine *eng,
    char **json_out,
    size_t *json_len,
    char **err_out,
    size_t *err_len,
    int *is_oom_out,
    int *is_interrupted_out
) {
    if (is_oom_out) {
        *is_oom_out = 0;
    }
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }

    JSContext *ctx = eng->ctx;
    JSValue res = JS_PromiseResult(ctx, eng->top_promise);
    JSValue result_val = JS_IsUndefined(res) ? JS_NULL : res;

    /*
     * Serialize through a null-prototype `{ type: "done", ok: true, result }`
     * envelope using QuickJS's native JS_JSONStringify (immune to
     * globalThis.JSON.stringify and Object.prototype tampering).
     * This matches Node CHILD_BOOTSTRAP finishChild({ type: "done", ok: true, result }),
     * ensuring custom result.toJSON(key) receives key === "result", non-cyclic shared
     * references preserve data, and cycles/BigInt/throwing toJSON() fail identically.
     */
    JSValue envelope = JS_NewObjectProto(ctx, JS_NULL);
    if (JS_IsException(envelope)) {
        JS_FreeValue(ctx, res);
        qca_take_pending_exception(eng, err_out, err_len, is_oom_out);
        if (is_interrupted_out) {
            *is_interrupted_out = eng->interrupted ? 1 : 0;
        }
        return -1;
    }

    JSValue type_val = JS_NewStringLen(ctx, "done", 4);
    if (JS_IsException(type_val) ||
        JS_DefinePropertyValueStr(ctx, envelope, "type", type_val, JS_PROP_C_W_E) < 0 ||
        JS_DefinePropertyValueStr(ctx, envelope, "ok", JS_TRUE, JS_PROP_C_W_E) < 0) {
        JS_FreeValue(ctx, envelope);
        JS_FreeValue(ctx, res);
        qca_take_pending_exception(eng, err_out, err_len, is_oom_out);
        if (is_interrupted_out) {
            *is_interrupted_out = eng->interrupted ? 1 : 0;
        }
        return -1;
    }
    /* Transfers ownership of result_val (either res or JS_NULL) into envelope. */
    if (JS_DefinePropertyValueStr(ctx, envelope, "result", result_val, JS_PROP_C_W_E) < 0) {
        JS_FreeValue(ctx, envelope);
        qca_take_pending_exception(eng, err_out, err_len, is_oom_out);
        if (is_interrupted_out) {
            *is_interrupted_out = eng->interrupted ? 1 : 0;
        }
        return -1;
    }

    JSValue serialized = JS_JSONStringify(ctx, envelope, JS_UNDEFINED, JS_UNDEFINED);
    JS_FreeValue(ctx, envelope);
    if (JS_IsException(serialized)) {
        char *raw_err = NULL;
        size_t raw_err_len = 0;
        int oom = 0;
        qca_take_pending_exception(eng, &raw_err, &raw_err_len, &oom);
        int interrupted = eng->interrupted ? 1 : 0;
        if (is_interrupted_out) {
            *is_interrupted_out = interrupted;
        }
        if (oom || interrupted) {
            if (is_oom_out) {
                *is_oom_out = oom;
            }
            if (err_out && err_len) {
                *err_out = raw_err;
                *err_len = raw_err_len;
            } else {
                free(raw_err);
            }
            return -1;
        }
        free(raw_err);
        qca_set_cstr(err_out, err_len, "Code-Act result is not JSON-serializable");
        return -1;
    }
    if (JS_IsUndefined(serialized)) {
        JS_FreeValue(ctx, serialized);
        qca_set_cstr(err_out, err_len, "Code-Act result is not JSON-serializable");
        return -1;
    }

    size_t len = 0;
    const char *str = JS_ToCStringLen(ctx, &len, serialized);
    if (!str) {
        JS_FreeValue(ctx, serialized);
        qca_take_pending_exception(eng, err_out, err_len, is_oom_out);
        if (is_interrupted_out) {
            *is_interrupted_out = eng->interrupted ? 1 : 0;
        }
        return -1;
    }
    qca_set_out(json_out, json_len, str, len);
    JS_FreeCString(ctx, str);
    JS_FreeValue(ctx, serialized);
    if (!*json_out) {
        qca_set_cstr(err_out, err_len, "Code-Act memory limit exceeded (out of memory)");
        if (is_oom_out) {
            *is_oom_out = 1;
        }
        return -1;
    }
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    return 0;
}

int qca_take_rejection(
    QcaEngine *eng,
    char **err_out,
    size_t *err_len,
    int *is_oom_out,
    int *is_interrupted_out
) {
    if (is_oom_out) {
        *is_oom_out = 0;
    }
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    JSContext *ctx = eng->ctx;
    JSValue reason = JS_PromiseResult(ctx, eng->top_promise);
    qca_format_val_error(eng, reason, err_out, err_len, is_oom_out);
    JS_FreeValue(ctx, reason);
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    return 0;
}

int qca_resolve_rpc(
    QcaEngine *eng,
    uint64_t id,
    const char *json,
    size_t len,
    char **err_out,
    size_t *err_len,
    int *is_oom_out,
    int *is_interrupted_out
) {
    if (is_oom_out) {
        *is_oom_out = 0;
    }
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    JSValue resolve_fn = JS_UNDEFINED;
    if (!qca_pending_take(&eng->pending_rpcs, id, &resolve_fn)) {
        return 0;
    }
    JSContext *ctx = eng->ctx;
    JSValue arg = JS_NewStringLen(ctx, json, len);
    if (JS_IsException(arg)) {
        JS_FreeValue(ctx, resolve_fn);
        qca_take_pending_exception(eng, err_out, err_len, is_oom_out);
        if (is_interrupted_out) {
            *is_interrupted_out = eng->interrupted ? 1 : 0;
        }
        return -1;
    }
    JSValue ret = JS_Call(ctx, resolve_fn, JS_UNDEFINED, 1, &arg);
    JS_FreeValue(ctx, arg);
    JS_FreeValue(ctx, resolve_fn);
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    if (JS_IsException(ret)) {
        qca_take_pending_exception(eng, err_out, err_len, is_oom_out);
        return -1;
    }
    JS_FreeValue(ctx, ret);
    return 1;
}

int qca_resolve_timer(
    QcaEngine *eng,
    uint64_t id,
    char **err_out,
    size_t *err_len,
    int *is_oom_out,
    int *is_interrupted_out
) {
    if (is_oom_out) {
        *is_oom_out = 0;
    }
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    JSValue resolve_fn = JS_UNDEFINED;
    if (!qca_pending_take(&eng->pending_timers, id, &resolve_fn)) {
        return 0;
    }
    JSContext *ctx = eng->ctx;
    JSValue ret = JS_Call(ctx, resolve_fn, JS_UNDEFINED, 0, NULL);
    JS_FreeValue(ctx, resolve_fn);
    if (is_interrupted_out) {
        *is_interrupted_out = eng->interrupted ? 1 : 0;
    }
    if (JS_IsException(ret)) {
        qca_take_pending_exception(eng, err_out, err_len, is_oom_out);
        return -1;
    }
    JS_FreeValue(ctx, ret);
    return 1;
}

void qca_free_buf(char *ptr) {
    free(ptr);
}
