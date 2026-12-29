/*
 * Symbol namespace prefix for vendored QuickJS-NG (`code-act/qjsng/`).
 *
 * `comma-runner` statically links both Micro QuickJS (`lan-script/`, required
 * for byte-identical firmware parity on `--lan-script`) and QuickJS-NG
 * (`code-act/qjsng/`, for `--code-act`). Both engines share Fabrice Bellard's
 * QuickJS heritage and export a small set of identically named C symbols.
 *
 * Force-including this header for the `code_act_qjsng` compilation unit keeps
 * both upstream source trees unmodified while preventing linker collisions on
 * Linux, macOS, and Windows (MSVC and MinGW).
 */
#ifndef COMMA_CODE_ACT_QJSNG_PREFIX_H
#define COMMA_CODE_ACT_QJSNG_PREFIX_H

/* QuickJS public API symbols shared with Micro QuickJS */
#define JS_Call qca_qjs_JS_Call
#define JS_Eval qca_qjs_JS_Eval
#define JS_FreeContext qca_qjs_JS_FreeContext
#define JS_GetClassID qca_qjs_JS_GetClassID
#define JS_GetContextOpaque qca_qjs_JS_GetContextOpaque
#define JS_GetException qca_qjs_JS_GetException
#define JS_GetGlobalObject qca_qjs_JS_GetGlobalObject
#define JS_GetOpaque qca_qjs_JS_GetOpaque
#define JS_GetPropertyStr qca_qjs_JS_GetPropertyStr
#define JS_GetPropertyUint32 qca_qjs_JS_GetPropertyUint32
#define JS_HasException qca_qjs_JS_HasException
#define JS_IsArray qca_qjs_JS_IsArray
#define JS_IsError qca_qjs_JS_IsError
#define JS_IsFunction qca_qjs_JS_IsFunction
#define JS_IsNumber qca_qjs_JS_IsNumber
#define JS_IsString qca_qjs_JS_IsString
#define JS_NewArray qca_qjs_JS_NewArray
#define JS_NewContext qca_qjs_JS_NewContext
#define JS_NewDate qca_qjs_JS_NewDate
#define JS_NewFloat64 qca_qjs_JS_NewFloat64
#define JS_NewInt32 qca_qjs_JS_NewInt32
#define JS_NewInt64 qca_qjs_JS_NewInt64
#define JS_NewObject qca_qjs_JS_NewObject
#define JS_NewString qca_qjs_JS_NewString
#define JS_NewStringLen qca_qjs_JS_NewStringLen
#define JS_NewUint32 qca_qjs_JS_NewUint32
#define JS_SetContextOpaque qca_qjs_JS_SetContextOpaque
#define JS_SetInterruptHandler qca_qjs_JS_SetInterruptHandler
#define JS_SetOpaque qca_qjs_JS_SetOpaque
#define JS_SetPropertyStr qca_qjs_JS_SetPropertyStr
#define JS_SetPropertyUint32 qca_qjs_JS_SetPropertyUint32
#define JS_Throw qca_qjs_JS_Throw
#define JS_ThrowError qca_qjs_JS_ThrowError
#define JS_ThrowOutOfMemory qca_qjs_JS_ThrowOutOfMemory
#define JS_ToCString qca_qjs_JS_ToCString
#define JS_ToCStringLen qca_qjs_JS_ToCStringLen
#define JS_ToInt32 qca_qjs_JS_ToInt32
#define JS_ToNumber qca_qjs_JS_ToNumber
#define JS_ToString qca_qjs_JS_ToString
#define JS_ToUint32 qca_qjs_JS_ToUint32

/* Number formatting & parsing helpers shared in dtoa.c / cutils.h */
#define i32toa qca_qjs_i32toa
#define i64toa qca_qjs_i64toa
#define i64toa_radix qca_qjs_i64toa_radix
#define u32toa qca_qjs_u32toa
#define u64toa qca_qjs_u64toa
#define u64toa_radix qca_qjs_u64toa_radix
#define js_atod qca_qjs_js_atod
#define js_dtoa qca_qjs_js_dtoa
#define js_dtoa_max_len qca_qjs_js_dtoa_max_len

/* Utility string/UTF-8 helpers that may be exported out-of-line */
#define pstrcpy qca_qjs_pstrcpy
#define pstrcat qca_qjs_pstrcat
#define strstart qca_qjs_strstart
#define has_suffix qca_qjs_has_suffix
#define __unicode_from_utf8 qca_qjs___unicode_from_utf8
#define __unicode_to_utf8 qca_qjs___unicode_to_utf8

#endif /* COMMA_CODE_ACT_QJSNG_PREFIX_H */
