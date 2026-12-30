package surf.comma.android.dynamicui

import org.json.JSONArray
import java.math.BigDecimal
import java.math.MathContext
import java.math.RoundingMode
import java.time.LocalDate
import java.time.ZoneOffset
import java.util.Locale
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.round
import kotlin.math.truncate

/**
 * Step-bounded pure reactive CIR-VM (Compact Instruction Representation v1).
 * Byte-level parity with `clients/packages/chat-contract/src/dynamic-ui/cirVm.ts`.
 */
object CirVm {
    data class Env(
        val size: CirSize = CirSize.CHAT,
        val nowMs: Long = 0L,
        val state: Map<String, CirValue> = emptyMap(),
        val item: CirValue = CirValue.Null,
        val index: Int = 0,
        val eventValue: CirValue = CirValue.Null,
    )

    data class EvalResult(
        val value: CirValue,
        val fuelUsed: Int,
        val exhausted: Boolean,
    )

    data class HandlerOutcome(
        val nextState: Map<String, CirValue>,
        val stateChanged: Boolean,
        val copied: String? = null,
        val request: String? = null,
        val openUrl: String? = null,
        val expand: Boolean = false,
        val refresh: Boolean = false,
        val fuelUsed: Int = 0,
        val exhausted: Boolean = false,
    )

    private class FuelExhausted : RuntimeException()

    private val STRICT_DEC_NUM_RE = Regex("^[+-]?(?:\\d+\\.?\\d*|\\.\\d+)(?:[eE][+-]?\\d+)?$")
    private val ISO_DATE_RE = Regex(
        "^(\\d{4})-(\\d{2})-(\\d{2})(?:[T ](\\d{2}):(\\d{2})(?::(\\d{2})(?:\\.(\\d{1,9}))?)?(Z|[+-]\\d{2}:?\\d{2})?)?$"
    )
    private const val MAX_SAFE_INT = 9_007_199_254_740_991.0

    fun toNum(v: CirValue): Double = when (v) {
        is CirValue.Num -> if (v.value.isFinite()) v.value else 0.0
        is CirValue.Bool -> if (v.value) 1.0 else 0.0
        is CirValue.Str -> {
            val t = v.value.trim()
            if (t.isEmpty() || !STRICT_DEC_NUM_RE.matches(t)) 0.0
            else t.toDoubleOrNull()?.takeIf { it.isFinite() } ?: 0.0
        }
        else -> 0.0
    }

    fun toBool(v: CirValue): Boolean = when (v) {
        CirValue.Null -> false
        is CirValue.Bool -> v.value
        is CirValue.Num -> v.value.isFinite() && v.value != 0.0
        is CirValue.Str -> v.value.isNotEmpty()
        is CirValue.Arr -> v.items.isNotEmpty()
        is CirValue.Obj -> v.entries.isNotEmpty()
    }

    fun cleanNum(n: Double): Double {
        if (!n.isFinite() || n == 0.0) return 0.0
        if (floor(n) == n && abs(n) <= MAX_SAFE_INT) return n
        val c = if (abs(n) < 1e12) {
            runCatching { BigDecimal(n.toString()).round(MathContext(12, RoundingMode.HALF_UP)).toDouble() }
                .getOrDefault(n)
        } else n
        return if (!c.isFinite() || c == 0.0) 0.0 else c
    }

    private const val TWO_POW_52 = 4_503_599_627_370_496.0

    private fun jsRound(x: Double): Double {
        if (!x.isFinite() || x == 0.0) return 0.0
        if (abs(x) >= TWO_POW_52) return x
        return java.lang.Math.round(x).toDouble()
    }

    fun formatFiniteNumber(n: Double): String {
        val c = cleanNum(n)
        if (c == 0.0) return "0"
        if (floor(c) == c && abs(c) <= MAX_SAFE_INT) return c.toLong().toString()
        if (abs(c) >= 1e21) return c.toString()
        return BigDecimal.valueOf(c).stripTrailingZeros().toPlainString()
    }

    fun toStr(v: CirValue): String = when (v) {
        CirValue.Null -> ""
        is CirValue.Str -> v.value
        is CirValue.Bool -> if (v.value) "true" else "false"
        is CirValue.Num -> formatFiniteNumber(v.value)
        else -> ""
    }

    fun formatNum(v: CirValue, decimals: CirValue? = null): String {
        val n = cleanNum(toNum(v))
        if (decimals != null && decimals !is CirValue.Null) {
            val d = truncate(toNum(decimals)).toInt().coerceIn(0, 6)
            val factor = 10.0.pow(d)
            val rounded = if (abs(n) >= TWO_POW_52) n else jsRound(n * factor) / factor
            val clean = if (rounded == 0.0) 0.0 else rounded
            return String.format(Locale.US, "%.${d}f", clean)
        }
        return formatFiniteNumber(n)
    }

    fun formatRelTime(target: CirValue, nowMs: Long): String {
        val targetMs: Long = when (target) {
            is CirValue.Num -> if (target.value.isFinite()) target.value.toLong() else return ""
            is CirValue.Str -> parseIsoMs(target.value) ?: return ""
            else -> return ""
        }
        val diffSec = (nowMs - targetMs) / 1000L
        if (diffSec >= 0L) {
            if (diffSec < 60L) return "just now"
            if (diffSec < 3600L) return "${diffSec / 60L}m ago"
            if (diffSec < 86400L) return "${diffSec / 3600L}h ago"
            return "${diffSec / 86400L}d ago"
        }
        val aheadSec = -diffSec
        if (aheadSec < 60L) return "in <1m"
        if (aheadSec < 3600L) return "in ${aheadSec / 60L}m"
        if (aheadSec < 86400L) return "in ${aheadSec / 3600L}h"
        return "in ${aheadSec / 86400L}d"
    }

    private fun parseIsoMs(raw: String): Long? {
        val m = ISO_DATE_RE.matchEntire(raw.trim()) ?: return null
        val year = m.groupValues[1].toIntOrNull() ?: return null
        val month = m.groupValues[2].toIntOrNull() ?: return null
        val day = m.groupValues[3].toIntOrNull() ?: return null
        val date = runCatching { LocalDate.of(year, month, day) }.getOrNull() ?: return null
        val hour = m.groupValues[4].ifEmpty { "0" }.toIntOrNull() ?: return null
        val minute = m.groupValues[5].ifEmpty { "0" }.toIntOrNull() ?: return null
        val second = m.groupValues[6].ifEmpty { "0" }.toIntOrNull() ?: return null
        if (hour !in 0..23 || minute !in 0..59 || second !in 0..59) return null
        val fracStr = m.groupValues[7]
        val millis = if (fracStr.isNotEmpty()) fracStr.take(3).padEnd(3, '0').toIntOrNull() ?: 0 else 0
        var tzOffsetMin = 0
        val tz = m.groupValues[8]
        if (tz.isNotEmpty() && tz != "Z") {
            val sign = if (tz[0] == '-') -1 else 1
            val digits = tz.substring(1).replace(":", "")
            val tzh = digits.substring(0, 2).toIntOrNull() ?: return null
            val tzm = digits.substring(2, 4).toIntOrNull() ?: return null
            if (tzh > 23 || tzm > 59) return null
            tzOffsetMin = sign * (tzh * 60 + tzm)
        }
        val epochSec = date.atTime(hour, minute, second).toEpochSecond(ZoneOffset.UTC)
        return epochSec * 1000L + millis - tzOffsetMin * 60_000L
    }

    private fun safeGet(target: CirValue, key: CirValue): CirValue = when (target) {
        is CirValue.Arr -> {
            val rawNum = when (key) {
                is CirValue.Num -> key.value
                else -> toNum(key)
            }
            if (!rawNum.isFinite() || floor(rawNum) != rawNum || rawNum < 0.0 || rawNum >= target.items.size.toDouble()) {
                CirValue.Null
            } else {
                target.items[rawNum.toInt()]
            }
        }
        is CirValue.Obj -> {
            val k = toStr(key)
            if (k.isEmpty() || CirContract.isForbiddenKey(k)) CirValue.Null
            else target.entries[k] ?: CirValue.Null
        }
        else -> CirValue.Null
    }

    fun deepEqual(a: CirValue, b: CirValue, depth: Int = 0): Boolean {
        if (a === b) return true
        if (depth > 16) return false
        return when {
            a is CirValue.Null && b is CirValue.Null -> true
            a is CirValue.Bool && b is CirValue.Bool -> a.value == b.value
            a is CirValue.Num && b is CirValue.Num -> a.value == b.value
            a is CirValue.Str && b is CirValue.Str -> a.value == b.value
            a is CirValue.Arr && b is CirValue.Arr ->
                a.items.size == b.items.size && a.items.indices.all { deepEqual(a.items[it], b.items[it], depth + 1) }
            a is CirValue.Obj && b is CirValue.Obj ->
                a.entries.size == b.entries.size && a.entries.all { (k, v) ->
                    val other = b.entries[k] ?: return false
                    deepEqual(v, other, depth + 1)
                }
            else -> false
        }
    }

    private fun compareCodePoints(a: String, b: String): Int {
        var ia = 0
        var ib = 0
        while (ia < a.length && ib < b.length) {
            val ca = a.codePointAt(ia)
            val cb = b.codePointAt(ib)
            if (ca != cb) return if (ca < cb) -1 else 1
            ia += Character.charCount(ca)
            ib += Character.charCount(cb)
        }
        return when {
            ia < a.length -> 1
            ib < b.length -> -1
            else -> 0
        }
    }

    private fun compare(a: CirValue, b: CirValue): Int = when {
        a is CirValue.Null && b is CirValue.Null -> 0
        a is CirValue.Null -> -1
        b is CirValue.Null -> 1
        a is CirValue.Num && b is CirValue.Num -> a.value.compareTo(b.value)
        a is CirValue.Str && b is CirValue.Str -> compareCodePoints(a.value, b.value)
        a is CirValue.Bool && b is CirValue.Bool -> if (a.value == b.value) 0 else if (a.value) 1 else -1
        else -> compareCodePoints(toStr(a), toStr(b))
    }

    private fun isEcmaWhitespace(c: Char): Boolean = when (c) {
        '\t', '\n', '\u000B', '\u000C', '\r', ' ', '\u00A0', '\u1680',
        '\u2028', '\u2029', '\u202F', '\u205F', '\u3000', '\uFEFF' -> true
        in '\u2000'..'\u200A' -> true
        else -> false
    }

    private fun trimEcma(s: String): String {
        var start = 0
        var end = s.length
        while (start < end && isEcmaWhitespace(s[start])) start++
        while (end > start && isEcmaWhitespace(s[end - 1])) end--
        return s.substring(start, end)
    }

    private fun codePoints(s: String): IntArray = s.codePoints().toArray()

    private fun stringFromCodePoints(cps: IntArray, start: Int, end: Int): String {
        val sb = StringBuilder(end - start)
        for (i in start until end) sb.appendCodePoint(cps[i])
        return sb.toString()
    }

    private fun isSizeEnv(expr: Any?): Boolean =
        expr is JSONArray && expr.length() >= 2 && expr.opt(0) == "env" && expr.opt(1) == "size"

    private class EvalCtx(val payload: CirPayload, val env: Env, val maxFuel: Int) {
        var fuel = 0
        fun consume(cost: Int = 1) {
            fuel += cost
            if (fuel > maxFuel) throw FuelExhausted()
        }
    }

    private fun evalNode(
        ctx: EvalCtx,
        expr: Any?,
        item: CirValue,
        index: Int,
        depth: Int,
        activeRefs: HashSet<Int>,
    ): CirValue {
        ctx.consume(1)
        if (depth > CirContract.MAX_EXPR_DEPTH) return CirValue.Null
        when (expr) {
            null, org.json.JSONObject.NULL -> return CirValue.Null
            is CirValue -> return expr
            is Boolean -> return CirValue.Bool(expr)
            is String -> return CirValue.Str(expr)
            is Number -> {
                val d = expr.toDouble()
                return CirValue.Num(if (d.isFinite()) d else 0.0)
            }
            !is JSONArray -> return CirValue.Null
        }
        if (expr.length() == 0) return CirValue.Null
        val op = expr.opt(0) as? String ?: return CirValue.Null

        fun ev(arg: Any?): CirValue = evalNode(ctx, arg, item, index, depth + 1, activeRefs)

        fun evalByRefOrInline(refOrExpr: Any?, subItem: CirValue, subIndex: Int): CirValue {
            if (refOrExpr is Number) {
                val id = refOrExpr.toInt()
                if (id < 0 || id >= ctx.payload.exprs.size || id in activeRefs) return CirValue.Null
                activeRefs.add(id)
                return try {
                    evalNode(ctx, ctx.payload.exprs[id], subItem, subIndex, depth + 1, activeRefs)
                } finally {
                    activeRefs.remove(id)
                }
            }
            return evalNode(ctx, refOrExpr, subItem, subIndex, depth + 1, activeRefs)
        }

        return when (op) {
            "const" -> {
                val idx = (expr.opt(1) as? Number)?.toInt() ?: return CirValue.Null
                ctx.payload.consts.getOrNull(idx) ?: CirValue.Null
            }
            "ref" -> {
                val idx = (expr.opt(1) as? Number)?.toInt() ?: return CirValue.Null
                evalByRefOrInline(idx, item, index)
            }
            "state" -> {
                val key = expr.opt(1) as? String ?: return CirValue.Null
                if (!CirContract.isValidStateKey(key)) return CirValue.Null
                ctx.env.state[key] ?: CirValue.Null
            }
            "hasState" -> {
                val key = expr.opt(1) as? String ?: return CirValue.Bool(false)
                CirValue.Bool(CirContract.isValidStateKey(key) && key in ctx.env.state)
            }
            "data" -> {
                var cur: CirValue = CirValue.Obj(ctx.payload.data)
                for (i in 1 until expr.length()) {
                    val seg = expr.opt(i)
                    val keyVal = when (seg) {
                        is JSONArray -> ev(seg)
                        is String -> CirValue.Str(seg)
                        is Number -> CirValue.Num(seg.toDouble())
                        else -> CirValue.Null
                    }
                    if (keyVal is CirValue.Str && CirContract.isForbiddenKey(keyVal.value)) return CirValue.Null
                    cur = safeGet(cur, keyVal)
                    if (cur is CirValue.Null) return CirValue.Null
                }
                cur
            }
            "env" -> when (expr.opt(1)) {
                "size" -> CirValue.Str(ctx.env.size.wire)
                "now" -> CirValue.Num(ctx.env.nowMs.toDouble())
                "event" -> ctx.env.eventValue
                else -> CirValue.Null
            }
            "item" -> item
            "index" -> CirValue.Num(index.toDouble())

            "plus" -> {
                val a = ev(expr.opt(1))
                val b = ev(expr.opt(2))
                if (a is CirValue.Str || b is CirValue.Str) {
                    val ca = codePoints(toStr(a))
                    val cb = codePoints(toStr(b))
                    val total = ca.size + cb.size
                    ctx.consume(max(1, ceil(total / 256.0).toInt()))
                    if (total > CirContract.MAX_CONCAT_CHARS) {
                        val sb = StringBuilder()
                        var count = 0
                        for (cp in ca) {
                            if (count >= CirContract.MAX_CONCAT_CHARS) break
                            sb.appendCodePoint(cp); count++
                        }
                        for (cp in cb) {
                            if (count >= CirContract.MAX_CONCAT_CHARS) break
                            sb.appendCodePoint(cp); count++
                        }
                        CirValue.Str(sb.toString())
                    } else {
                        CirValue.Str(toStr(a) + toStr(b))
                    }
                } else {
                    CirValue.Num(cleanNum(toNum(a) + toNum(b)))
                }
            }
            "orVal" -> {
                val a = ev(expr.opt(1))
                if (toBool(a)) a else ev(expr.opt(2))
            }
            "andVal" -> {
                val a = ev(expr.opt(1))
                if (toBool(a)) ev(expr.opt(2)) else a
            }
            "add" -> {
                var acc = toNum(ev(expr.opt(1)))
                for (i in 2 until expr.length()) acc = cleanNum(acc + toNum(ev(expr.opt(i))))
                CirValue.Num(cleanNum(acc))
            }
            "sub" -> CirValue.Num(cleanNum(toNum(ev(expr.opt(1))) - toNum(ev(expr.opt(2)))))
            "mul" -> {
                var acc = toNum(ev(expr.opt(1)))
                for (i in 2 until expr.length()) acc = cleanNum(acc * toNum(ev(expr.opt(i))))
                CirValue.Num(cleanNum(acc))
            }
            "div" -> {
                val a = toNum(ev(expr.opt(1)))
                val b = toNum(ev(expr.opt(2)))
                CirValue.Num(if (b == 0.0) 0.0 else cleanNum(a / b))
            }
            "mod" -> {
                val a = toNum(ev(expr.opt(1)))
                val b = toNum(ev(expr.opt(2)))
                CirValue.Num(if (b == 0.0) 0.0 else cleanNum(a % b))
            }
            "neg" -> CirValue.Num(cleanNum(-toNum(ev(expr.opt(1)))))
            "abs" -> CirValue.Num(cleanNum(abs(toNum(ev(expr.opt(1))))))
            "floor" -> CirValue.Num(cleanNum(floor(toNum(ev(expr.opt(1))))))
            "ceil" -> CirValue.Num(cleanNum(ceil(toNum(ev(expr.opt(1))))))
            "round" -> {
                val a = toNum(ev(expr.opt(1)))
                if (expr.length() >= 3) {
                    val d = truncate(toNum(ev(expr.opt(2)))).toInt().coerceIn(0, 6)
                    val f = 10.0.pow(d)
                    CirValue.Num(cleanNum(if (abs(a) >= TWO_POW_52) a else jsRound(a * f) / f))
                } else {
                    CirValue.Num(cleanNum(jsRound(a)))
                }
            }

            "eq", "neq" -> {
                val rawA = ev(expr.opt(1))
                val rawB = ev(expr.opt(2))
                val na = if (isSizeEnv(expr.opt(2)) && rawA is CirValue.Str && rawA.value == "regular") CirValue.Str("small") else rawA
                val nb = if (isSizeEnv(expr.opt(1)) && rawB is CirValue.Str && rawB.value == "regular") CirValue.Str("small") else rawB
                val eq = deepEqual(na, nb)
                CirValue.Bool(if (op == "eq") eq else !eq)
            }
            "lt" -> CirValue.Bool(compare(ev(expr.opt(1)), ev(expr.opt(2))) < 0)
            "lte" -> CirValue.Bool(compare(ev(expr.opt(1)), ev(expr.opt(2))) <= 0)
            "gt" -> CirValue.Bool(compare(ev(expr.opt(1)), ev(expr.opt(2))) > 0)
            "gte" -> CirValue.Bool(compare(ev(expr.opt(1)), ev(expr.opt(2))) >= 0)
            "not" -> CirValue.Bool(!toBool(ev(expr.opt(1))))
            "and" -> {
                var last: CirValue = CirValue.Bool(true)
                for (i in 1 until expr.length()) {
                    last = ev(expr.opt(i))
                    if (!toBool(last)) return CirValue.Bool(false)
                }
                CirValue.Bool(toBool(last))
            }
            "or" -> {
                for (i in 1 until expr.length()) {
                    if (toBool(ev(expr.opt(i)))) return CirValue.Bool(true)
                }
                CirValue.Bool(false)
            }
            "if" -> if (toBool(ev(expr.opt(1)))) ev(expr.opt(2)) else ev(expr.opt(3))
            "coalesce" -> {
                for (i in 1 until expr.length()) {
                    val v = ev(expr.opt(i))
                    if (v !is CirValue.Null) return v
                }
                CirValue.Null
            }

            "concat" -> {
                val sb = StringBuilder()
                var count = 0
                for (i in 1 until expr.length()) {
                    val piece = toStr(ev(expr.opt(i)))
                    if (piece.isNotEmpty()) {
                        val cps = codePoints(piece)
                        ctx.consume(max(1, ceil(cps.size / 256.0).toInt()))
                        val rem = CirContract.MAX_CONCAT_CHARS - count
                        if (cps.size >= rem) {
                            for (ci in 0 until rem) sb.appendCodePoint(cps[ci])
                            return CirValue.Str(sb.toString())
                        }
                        sb.append(piece)
                        count += cps.size
                    }
                }
                CirValue.Str(sb.toString())
            }
            "lower" -> CirValue.Str(toStr(ev(expr.opt(1))).lowercase(Locale.ROOT))
            "upper" -> CirValue.Str(toStr(ev(expr.opt(1))).uppercase(Locale.ROOT))
            "trim" -> CirValue.Str(trimEcma(toStr(ev(expr.opt(1)))))
            "includes" -> {
                val hay = ev(expr.opt(1))
                val needle = ev(expr.opt(2))
                if (hay is CirValue.Arr) {
                    val lim = min(hay.items.size, CirContract.MAX_LIST_ITEMS)
                    for (i in 0 until lim) {
                        ctx.consume(1)
                        if (deepEqual(hay.items[i], needle)) return CirValue.Bool(true)
                    }
                    CirValue.Bool(false)
                } else {
                    CirValue.Bool(toStr(hay).contains(toStr(needle)))
                }
            }
            "len" -> when (val target = ev(expr.opt(1))) {
                is CirValue.Str -> CirValue.Num(target.value.codePointCount(0, target.value.length).toDouble())
                is CirValue.Arr -> CirValue.Num(target.items.size.toDouble())
                is CirValue.Obj -> CirValue.Num(target.entries.size.toDouble())
                else -> CirValue.Num(0.0)
            }
            "relTime" -> CirValue.Str(formatRelTime(ev(expr.opt(1)), ctx.env.nowMs))
            "fmtNum" -> CirValue.Str(formatNum(ev(expr.opt(1)), if (expr.length() >= 3) ev(expr.opt(2)) else null))
            "slice" -> {
                val target = ev(expr.opt(1))
                val startRaw = truncate(toNum(ev(expr.opt(2)))).toInt()
                val endVal = if (expr.length() >= 4) ev(expr.opt(3)) else CirValue.Null
                val endRaw = if (endVal is CirValue.Null) null else truncate(toNum(endVal)).toInt()
                when (target) {
                    is CirValue.Str -> {
                        val cps = codePoints(target.value)
                        val s = (if (startRaw < 0) cps.size + startRaw else startRaw).coerceIn(0, cps.size)
                        val e = (if (endRaw == null) cps.size else if (endRaw < 0) cps.size + endRaw else endRaw).coerceIn(0, cps.size)
                        CirValue.Str(if (e <= s) "" else stringFromCodePoints(cps, s, e))
                    }
                    is CirValue.Arr -> {
                        val size = target.items.size
                        val s = (if (startRaw < 0) size + startRaw else startRaw).coerceIn(0, size)
                        val e = (if (endRaw == null) size else if (endRaw < 0) size + endRaw else endRaw).coerceIn(0, size)
                        if (e <= s) CirValue.Arr(emptyList())
                        else CirValue.Arr(target.items.subList(s, e).take(CirContract.MAX_LIST_ITEMS))
                    }
                    else -> CirValue.Str("")
                }
            }

            "get" -> safeGet(ev(expr.opt(1)), ev(expr.opt(2)))
            "count" -> when (val target = ev(expr.opt(1))) {
                is CirValue.Arr -> CirValue.Num(min(target.items.size, CirContract.MAX_LIST_ITEMS).toDouble())
                is CirValue.Str -> CirValue.Num(target.value.codePointCount(0, target.value.length).toDouble())
                else -> CirValue.Num(0.0)
            }
            "sum" -> {
                val target = ev(expr.opt(1)) as? CirValue.Arr ?: return CirValue.Num(0.0)
                val lim = min(target.items.size, CirContract.MAX_LIST_ITEMS)
                var total = 0.0
                for (i in 0 until lim) {
                    ctx.consume(1)
                    total = cleanNum(total + toNum(target.items[i]))
                }
                CirValue.Num(total)
            }
            "min" -> {
                if (expr.length() >= 3) {
                    val a = toNum(ev(expr.opt(1)))
                    val b = toNum(ev(expr.opt(2)))
                    CirValue.Num(min(a, b))
                } else {
                    val target = ev(expr.opt(1)) as? CirValue.Arr
                    if (target == null || target.items.isEmpty()) return CirValue.Null
                    val lim = min(target.items.size, CirContract.MAX_LIST_ITEMS)
                    var best = toNum(target.items[0])
                    for (i in 1 until lim) {
                        ctx.consume(1)
                        val cur = toNum(target.items[i])
                        if (cur < best) best = cur
                    }
                    CirValue.Num(best)
                }
            }
            "max" -> {
                if (expr.length() >= 3) {
                    val a = toNum(ev(expr.opt(1)))
                    val b = toNum(ev(expr.opt(2)))
                    CirValue.Num(max(a, b))
                } else {
                    val target = ev(expr.opt(1)) as? CirValue.Arr
                    if (target == null || target.items.isEmpty()) return CirValue.Null
                    val lim = min(target.items.size, CirContract.MAX_LIST_ITEMS)
                    var best = toNum(target.items[0])
                    for (i in 1 until lim) {
                        ctx.consume(1)
                        val cur = toNum(target.items[i])
                        if (cur > best) best = cur
                    }
                    CirValue.Num(best)
                }
            }
            "filter" -> {
                val list = ev(expr.opt(1)) as? CirValue.Arr ?: return CirValue.Arr(emptyList())
                val pred = expr.opt(2)
                val lim = min(list.items.size, CirContract.MAX_LIST_ITEMS)
                val out = ArrayList<CirValue>()
                for (i in 0 until lim) {
                    ctx.consume(1)
                    val el = list.items[i]
                    if (toBool(evalByRefOrInline(pred, el, i))) out.add(el)
                }
                CirValue.Arr(out)
            }
            "map" -> {
                val list = ev(expr.opt(1)) as? CirValue.Arr ?: return CirValue.Arr(emptyList())
                val mapper = expr.opt(2)
                val lim = min(list.items.size, CirContract.MAX_LIST_ITEMS)
                val out = ArrayList<CirValue>(lim)
                for (i in 0 until lim) {
                    ctx.consume(1)
                    out.add(evalByRefOrInline(mapper, list.items[i], i))
                }
                CirValue.Arr(out)
            }
            "sortBy" -> {
                val list = ev(expr.opt(1)) as? CirValue.Arr ?: return CirValue.Arr(emptyList())
                val keyExpr = expr.opt(2)
                val desc = if (expr.length() >= 4) toStr(ev(expr.opt(3))) == "desc" else false
                val lim = min(list.items.size, CirContract.MAX_LIST_ITEMS)
                data class Keyed(val el: CirValue, val key: CirValue, val idx: Int)
                val keyed = ArrayList<Keyed>(lim)
                for (i in 0 until lim) {
                    ctx.consume(1)
                    val el = list.items[i]
                    keyed.add(Keyed(el, evalByRefOrInline(keyExpr, el, i), i))
                }
                keyed.sortWith { a, b ->
                    val cmp = compare(a.key, b.key)
                    if (cmp != 0) if (desc) -cmp else cmp else a.idx - b.idx
                }
                CirValue.Arr(keyed.map { it.el })
            }
            else -> CirValue.Null
        }
    }

    fun evalExpr(payload: CirPayload, exprOrId: Any?, env: Env, maxFuel: Int = CirContract.MAX_FUEL): EvalResult {
        val ctx = EvalCtx(payload, env, maxFuel)
        val activeRefs = HashSet<Int>()
        return try {
            val target: Any? = if (exprOrId is Number) {
                val id = exprOrId.toInt()
                if (id < 0 || id >= payload.exprs.size) return EvalResult(CirValue.Null, 1, false)
                activeRefs.add(id)
                payload.exprs[id]
            } else exprOrId
            val value = evalNode(ctx, target, env.item, env.index, 0, activeRefs)
            EvalResult(value, ctx.fuel, false)
        } catch (_: FuelExhausted) {
            EvalResult(CirValue.Null, ctx.fuel, true)
        } catch (_: Throwable) {
            EvalResult(CirValue.Null, ctx.fuel, false)
        }
    }

    fun runHandler(payload: CirPayload, handlerIdx: Int, env: Env, maxFuel: Int = CirContract.MAX_FUEL): HandlerOutcome {
        if (handlerIdx < 0 || handlerIdx >= payload.handlers.size) {
            return HandlerOutcome(env.state, stateChanged = false)
        }
        val ops = payload.handlers[handlerIdx]
        var curState = LinkedHashMap(env.state)
        var stateChanged = false
        var copied: String? = null
        var request: String? = null
        var openUrl: String? = null
        var expand = false
        var refresh = false
        var fuelUsed = 0

        fun abort() = HandlerOutcome(env.state, stateChanged = false, fuelUsed = fuelUsed, exhausted = true)

        for (op in ops) {
            val name = op.opt(0) as? String ?: continue
            if (maxFuel - fuelUsed <= 0) return abort()
            val stepEnv = env.copy(state = curState)
            fun evalArg(arg: Any?): EvalResult {
                val rem = maxFuel - fuelUsed
                if (rem <= 0) return EvalResult(CirValue.Null, 0, true)
                val res = evalExpr(payload, arg, stepEnv, rem)
                fuelUsed += res.fuelUsed
                return res
            }
            when (name) {
                "set" -> {
                    val key = op.opt(1) as? String ?: continue
                    if (!CirContract.isValidStateKey(key)) continue
                    val res = evalArg(op.opt(2))
                    if (res.exhausted) return abort()
                    val prev = curState[key]
                    if (prev == null || !deepEqual(prev, res.value)) {
                        val candidate = LinkedHashMap(curState).apply { put(key, res.value) }
                        if (!CirContract.isStateWithinBudget(candidate)) return abort()
                        curState = candidate
                        stateChanged = true
                    }
                }
                "toggle" -> {
                    val key = op.opt(1) as? String ?: continue
                    if (!CirContract.isValidStateKey(key)) continue
                    fuelUsed += 1
                    if (fuelUsed > maxFuel) return abort()
                    val prev = curState[key] ?: CirValue.Bool(false)
                    val candidate = LinkedHashMap(curState).apply { put(key, CirValue.Bool(!toBool(prev))) }
                    if (!CirContract.isStateWithinBudget(candidate)) return abort()
                    curState = candidate
                    stateChanged = true
                }
                "inc" -> {
                    val key = op.opt(1) as? String ?: continue
                    if (!CirContract.isValidStateKey(key)) continue
                    val deltaRes = evalArg(op.opt(2))
                    if (deltaRes.exhausted) return abort()
                    val cur = toNum(curState[key] ?: CirValue.Num(0.0))
                    var nextVal = cleanNum(cur + toNum(deltaRes.value))
                    if (op.length() > 3 && !op.isNull(3)) {
                        val minRes = evalArg(op.opt(3))
                        if (minRes.exhausted) return abort()
                        if (minRes.value !is CirValue.Null) nextVal = max(toNum(minRes.value), nextVal)
                    }
                    if (op.length() > 4 && !op.isNull(4)) {
                        val maxRes = evalArg(op.opt(4))
                        if (maxRes.exhausted) return abort()
                        if (maxRes.value !is CirValue.Null) nextVal = min(toNum(maxRes.value), nextVal)
                    }
                    nextVal = cleanNum(nextVal)
                    val boxed = CirValue.Num(nextVal)
                    if (curState[key] != boxed) {
                        val candidate = LinkedHashMap(curState).apply { put(key, boxed) }
                        if (!CirContract.isStateWithinBudget(candidate)) return abort()
                        curState = candidate
                        stateChanged = true
                    }
                }
                "copy" -> {
                    val res = evalArg(op.opt(1))
                    if (res.exhausted) return abort()
                    val cps = codePoints(toStr(res.value))
                    val text = stringFromCodePoints(cps, 0, min(cps.size, 4000))
                    if (text.isNotEmpty()) copied = text
                }
                "request" -> {
                    val res = evalArg(op.opt(1))
                    if (res.exhausted) return abort()
                    val cps = codePoints(toStr(res.value).trim())
                    val text = stringFromCodePoints(cps, 0, min(cps.size, 4000))
                    if (text.isNotEmpty()) request = text
                }
                "openUrl" -> {
                    val res = evalArg(op.opt(1))
                    if (res.exhausted) return abort()
                    val url = toStr(res.value)
                    if (CirContract.isSafeHttpsUrl(url)) openUrl = url
                }
                "expand" -> {
                    fuelUsed += 1
                    if (fuelUsed > maxFuel) return abort()
                    expand = true
                }
                "refresh" -> {
                    fuelUsed += 1
                    if (fuelUsed > maxFuel) return abort()
                    refresh = true
                }
            }
        }
        return HandlerOutcome(
            nextState = if (stateChanged) curState else env.state,
            stateChanged = stateChanged,
            copied = copied,
            request = request,
            openUrl = openUrl,
            expand = expand,
            refresh = refresh,
            fuelUsed = fuelUsed,
            exhausted = false,
        )
    }

    private fun matchesSlotType(v: CirValue, slotType: String): Boolean = when {
        v is CirValue.Null || slotType == "any" -> true
        slotType == "string" -> v is CirValue.Str
        slotType == "number" -> v is CirValue.Num && v.value.isFinite()
        slotType == "boolean" -> v is CirValue.Bool
        slotType == "array" -> v is CirValue.Arr
        slotType == "object" -> v is CirValue.Obj
        else -> false
    }

    fun initState(payload: CirPayload, savedState: Map<String, CirValue>? = null): Map<String, CirValue> {
        val out = LinkedHashMap<String, CirValue>()
        var count = 0
        for ((key, slot) in payload.state) {
            if (count >= CirContract.MAX_STATE_KEYS || !CirContract.isValidStateKey(key)) continue
            if (slot.hasInit && slot.init != null) out[key] = slot.init
            count++
        }
        if (savedState != null) {
            for ((key, value) in savedState) {
                if (!CirContract.isValidStateKey(key)) continue
                val slot = payload.state[key] ?: continue
                if (!slot.persist) continue
                if (matchesSlotType(value, slot.type)) out[key] = value
            }
        }
        return out
    }

    fun persistableState(payload: CirPayload, state: Map<String, CirValue>): Map<String, CirValue> {
        val out = LinkedHashMap<String, CirValue>()
        for ((key, value) in state) {
            if (!CirContract.isValidStateKey(key)) continue
            val slot = payload.state[key]
            if (slot != null && !slot.persist) continue
            out[key] = value
        }
        return out
    }
}
