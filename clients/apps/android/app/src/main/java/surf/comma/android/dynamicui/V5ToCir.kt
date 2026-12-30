package surf.comma.android.dynamicui

import org.json.JSONArray
import org.json.JSONObject

/**
 * Pure lossless adapter converting legacy v4/v5 `DeclarativeUiPayload` JSON
 * into validated `CIR v1` (`CirPayload`), enabling a single native rendering pipeline.
 * Parity with `clients/packages/chat-contract/src/dynamic-ui/v5ToCir.ts`.
 */
object V5ToCir {
    private val V5_STATE_KEY_RE = Regex("^[a-zA-Z_][a-zA-Z0-9_.]{0,63}$")
    private val SIZE_WHEN_RE = Regex("^\\\$size\\s*(!=|=)([\\s\\S]*)$")

    /** Normalizes any native UI payload (CIR v1 or legacy v4/v5 view tree) into validated [CirPayload], or null. */
    fun normalize(raw: Any?): CirPayload? {
        if (raw !is JSONObject) return null
        if (CirContract.isCirHeader(raw)) {
            return when (val res = CirContract.validateAndParse(raw)) {
                is CirContract.ValidationResult.Ok -> res.payload
                is CirContract.ValidationResult.Invalid -> null
            }
        }
        if (isLegacyDeclarative(raw)) {
            val cirJson = convertToJson(raw) ?: return null
            return when (val res = CirContract.validateAndParse(cirJson)) {
                is CirContract.ValidationResult.Ok -> res.payload
                is CirContract.ValidationResult.Invalid -> null
            }
        }
        return null
    }

    fun isLegacyDeclarative(raw: Any?): Boolean {
        if (raw !is JSONObject) return false
        val version = (raw.opt("version") as? Number)?.toInt() ?: return false
        if (version != 4 && version != 5) return false
        val view = raw.optJSONObject("view") ?: return false
        return view.opt("type") is String
    }

    private fun safeKey(key: String): String? {
        if (!V5_STATE_KEY_RE.matches(key) || key == "__proto__") return null
        if (CirContract.isForbiddenKey(key)) return "v5_safe_$key"
        return if (CirContract.isValidStateKey(key)) key else null
    }

    private class Builder(val stateKeys: List<String>) {
        val consts = JSONArray()
        val exprs = JSONArray()
        val handlers = JSONArray()
        val nodes = JSONArray()

        fun addConst(v: Any?): Int {
            consts.put(v ?: JSONObject.NULL)
            return consts.length() - 1
        }

        fun addExpr(e: Any?): Int {
            exprs.put(e ?: JSONObject.NULL)
            return exprs.length() - 1
        }

        fun addHandler(h: JSONArray): Int {
            handlers.put(h)
            return handlers.length() - 1
        }

        fun addNode(n: JSONObject): Int {
            nodes.put(n)
            return nodes.length() - 1
        }
    }

    private fun arr(vararg items: Any?): JSONArray = JSONArray().apply {
        items.forEach { put(it ?: JSONObject.NULL) }
    }

    private fun compileWhen(b: Builder, whenStr: String?): Int? {
        val trimmed = whenStr?.trim() ?: return null
        if (trimmed.isEmpty() || trimmed.length > 80) return null
        val sizeMatch = SIZE_WHEN_RE.matchEntire(trimmed)
        if (sizeMatch != null) {
            val list = sizeMatch.groupValues[2].split("|").mapNotNull { raw ->
                val t = raw.trim()
                if (t.isEmpty()) null else if (t == "regular") "small" else t
            }
            val matched: Any = when (list.size) {
                0 -> false
                1 -> arr("eq", arr("env", "size"), list[0])
                else -> JSONArray().apply {
                    put("or")
                    list.forEach { put(arr("eq", arr("env", "size"), it)) }
                }
            }
            return b.addExpr(if (sizeMatch.groupValues[1] == "!=") arr("not", matched) else matched)
        }
        val neqIdx = trimmed.indexOf("!=")
        if (neqIdx > 0) {
            val key = safeKey(trimmed.substring(0, neqIdx).trim()) ?: return b.addExpr(false)
            val expected = trimmed.substring(neqIdx + 2).trim()
            return b.addExpr(arr("neq", arr("concat", arr("state", key)), expected))
        }
        val eqIdx = trimmed.indexOf("=")
        if (eqIdx > 0) {
            val key = safeKey(trimmed.substring(0, eqIdx).trim()) ?: return b.addExpr(false)
            val expected = trimmed.substring(eqIdx + 1).trim()
            return b.addExpr(arr("eq", arr("concat", arr("state", key)), expected))
        }
        if (trimmed.startsWith("!")) {
            val key = safeKey(trimmed.substring(1).trim()) ?: return b.addExpr(false)
            return b.addExpr(arr("or", arr("not", arr("state", key)), arr("eq", arr("trim", arr("concat", arr("state", key))), "")))
        }
        val key = safeKey(trimmed) ?: return b.addExpr(false)
        return b.addExpr(arr("and", arr("state", key), arr("neq", arr("trim", arr("concat", arr("state", key))), "")))
    }

    private fun parseArith(source: String): Any? {
        val s = source.trim()
        if (s.isEmpty() || s.length > 128) return null
        data class Tok(val k: Char, val v: Any)
        val tokens = ArrayList<Tok>()
        var i = 0
        while (i < s.length) {
            val ch = s[i]
            if (ch.isWhitespace()) { i++; continue }
            if (ch in "+-*/(),") { tokens.add(Tok('o', ch.toString())); i++; continue }
            if (ch in '0'..'9' || ch == '.') {
                var j = i
                var dots = 0
                while (j < s.length && (s[j] in '0'..'9' || (s[j] == '.' && dots++ == 0))) j++
                val raw = s.substring(i, j)
                val num = raw.toDoubleOrNull()
                if (raw == "." || num == null || !num.isFinite()) return null
                tokens.add(Tok('n', num))
                i = j
                continue
            }
            if (ch in 'a'..'z' || ch in 'A'..'Z' || ch == '_') {
                var j = i
                while (j < s.length && (s[j].isLetterOrDigit() || s[j] == '_' || s[j] == '.')) j++
                tokens.add(Tok('i', s.substring(i, j)))
                i = j
                continue
            }
            return null
        }
        if (tokens.isEmpty()) return null
        var pos = 0

        fun parseAdd(d: Int): Any {
            if (d > 12) error("depth")
            fun parseUnary(u: Int): Any {
                if (u > 12) error("depth")
                val cur = tokens.getOrNull(pos) ?: error("eof")
                if (cur.k == 'o' && cur.v == "-") { pos++; return arr("neg", parseUnary(u + 1)) }
                if (cur.k == 'o' && cur.v == "+") { pos++; return parseUnary(u + 1) }
                pos++
                return when (cur.k) {
                    'n' -> cur.v
                    'o' -> {
                        if (cur.v != "(") error("tok")
                        val inner = parseAdd(u + 1)
                        if (tokens.getOrNull(pos++)?.v != ")") error(")")
                        inner
                    }
                    'i' -> {
                        val name = cur.v as String
                        if (tokens.getOrNull(pos)?.k == 'o' && tokens[pos].v == "(") {
                            pos++
                            val args = ArrayList<Any>()
                            if (tokens.getOrNull(pos)?.v != ")") {
                                while (true) {
                                    if (args.size >= 2) error("args")
                                    args.add(parseAdd(u + 1))
                                    if (tokens.getOrNull(pos)?.v == ",") { pos++; continue }
                                    break
                                }
                            }
                            if (tokens.getOrNull(pos++)?.v != ")") error(")")
                            if (name !in setOf("round", "floor", "ceil", "abs", "min", "max")) error("fn")
                            JSONArray().apply { put(name); args.forEach { put(it) } }
                        } else {
                            val sk = safeKey(name) ?: error("key")
                            arr("state", sk)
                        }
                    }
                    else -> error("tok")
                }
            }

            fun parseMul(m: Int): Any {
                if (m > 12) error("depth")
                var left = parseUnary(m + 1)
                while (tokens.getOrNull(pos)?.k == 'o' && (tokens[pos].v == "*" || tokens[pos].v == "/")) {
                    val op = tokens[pos++].v
                    val right = parseUnary(m + 1)
                    left = arr(if (op == "*") "mul" else "div", left, right)
                }
                return left
            }

            var left = parseMul(d + 1)
            while (tokens.getOrNull(pos)?.k == 'o' && (tokens[pos].v == "+" || tokens[pos].v == "-")) {
                val op = tokens[pos++].v
                val right = parseMul(d + 1)
                left = arr(if (op == "+") "add" else "sub", left, right)
            }
            return left
        }

        return runCatching {
            val ast = parseAdd(0)
            if (pos == tokens.size) ast else null
        }.getOrNull()
    }

    private fun compileTemplate(b: Builder, tpl: String, allowStateDump: Boolean = false): Any {
        if ('{' !in tpl && '}' !in tpl) return tpl
        val parts = ArrayList<Any>()
        val buf = StringBuilder()
        var i = 0
        fun flush() {
            if (buf.isNotEmpty()) { parts.add(buf.toString()); buf.clear() }
        }
        while (i < tpl.length) {
            val ch = tpl[i]
            if (ch == '{' && i + 1 < tpl.length && tpl[i + 1] == '{') { buf.append('{'); i += 2; continue }
            if (ch == '}' && i + 1 < tpl.length && tpl[i + 1] == '}') { buf.append('}'); i += 2; continue }
            if (ch == '{') {
                val end = tpl.indexOf('}', i + 1)
                if (end > i + 1) {
                    val inner = tpl.substring(i + 1, end).trim()
                    if (allowStateDump && inner == "\$state") {
                        flush()
                        if (b.stateKeys.isNotEmpty()) {
                            val concat = JSONArray().apply { put("concat") }
                            for (sk in b.stateKeys) {
                                concat.put(arr("if", arr("hasState", sk), arr("concat", "$sk: ", arr("coalesce", arr("state", sk), ""), "\n"), ""))
                            }
                            parts.add(arr("trim", concat))
                        } else parts.add("")
                        i = end + 1
                        continue
                    }
                    val sk = safeKey(inner)
                    if (sk != null) {
                        flush()
                        parts.add(arr("if", arr("hasState", sk), arr("coalesce", arr("state", sk), ""), 0))
                        i = end + 1
                        continue
                    }
                    val arith = parseArith(inner)
                    if (arith != null) {
                        flush()
                        parts.add(arith)
                        i = end + 1
                        continue
                    }
                }
            }
            buf.append(ch)
            i++
        }
        flush()
        if (parts.isEmpty()) return ""
        if (parts.size == 1 && parts[0] is String) return parts[0]
        val concat = JSONArray().apply { put("concat"); parts.forEach { put(it) } }
        return JSONObject().put("\$expr", b.addExpr(concat))
    }

    private fun compileNumeric(b: Builder, v: Any?): Any = when (v) {
        is Number -> if (v.toDouble().isFinite()) v else 0
        is String -> {
            val t = v.trim()
            val unwrapped = if (t.startsWith("{") && t.endsWith("}")) t.substring(1, t.length - 1).trim() else t
            val ast = parseArith(unwrapped)
            if (ast == null) 0 else JSONObject().put("\$expr", b.addExpr(ast))
        }
        else -> 0
    }

    private fun compileAction(b: Builder, action: JSONObject): Int {
        val ops = JSONArray()
        when {
            action.optJSONObject("set") != null -> {
                val setObj = action.getJSONObject("set")
                val it = setObj.keys()
                while (it.hasNext()) {
                    val k = it.next()
                    val sk = safeKey(k) ?: continue
                    ops.put(arr("set", sk, b.addExpr(arr("const", b.addConst(setObj.opt(k))))))
                }
            }
            action.opt("toggle") is String -> {
                safeKey(action.getString("toggle"))?.let { ops.put(arr("toggle", it)) }
            }
            action.opt("inc") is String -> {
                val sk = safeKey(action.getString("inc"))
                if (sk != null) {
                    val by = (action.opt("by") as? Number) ?: 1
                    val byExpr = b.addExpr(arr("const", b.addConst(by)))
                    val minVal = action.opt("min") as? Number
                    val maxVal = action.opt("max") as? Number
                    when {
                        maxVal != null -> ops.put(arr("inc", sk, byExpr,
                            minVal?.let { b.addExpr(arr("const", b.addConst(it))) } ?: JSONObject.NULL,
                            b.addExpr(arr("const", b.addConst(maxVal)))))
                        minVal != null -> ops.put(arr("inc", sk, byExpr, b.addExpr(arr("const", b.addConst(minVal)))))
                        else -> ops.put(arr("inc", sk, byExpr))
                    }
                }
            }
            action.opt("request") is String -> {
                val compiled = compileTemplate(b, action.getString("request"), allowStateDump = true)
                val exprId = if (compiled is String) b.addExpr(arr("const", b.addConst(compiled)))
                else (compiled as JSONObject).getInt("\$expr")
                ops.put(arr("request", exprId))
            }
            action.opt("openUrl") is String -> {
                ops.put(arr("openUrl", b.addExpr(arr("const", b.addConst(action.getString("openUrl"))))))
            }
            action.optBoolean("expand", false) -> ops.put(arr("expand"))
            action.optBoolean("refresh", false) -> ops.put(arr("refresh"))
        }
        return b.addHandler(ops)
    }

    private fun convertSvgShape(shape: JSONObject): JSONObject {
        val tone = shape.optString("tone").ifEmpty { "neutral" }
        val filled = shape.optBoolean("fill", false)
        val out = JSONObject()
            .put("fill", if (filled) tone else "none")
            .put("stroke", if (filled) "none" else tone)
            .put("tone", tone)
        if (shape.has("strokeWidth") && !shape.isNull("strokeWidth")) out.put("strokeWidth", shape.opt("strokeWidth"))
        if (shape.optBoolean("dash", false)) out.put("strokeDasharray", "4 3")
        if (shape.has("opacity") && !shape.isNull("opacity")) out.put("opacity", shape.opt("opacity"))
        when (shape.optString("type")) {
            "path" -> out.put("type", "Path").put("d", shape.optString("d"))
            "circle" -> out.put("type", "Circle").put("cx", shape.opt("cx")).put("cy", shape.opt("cy")).put("r", shape.opt("r"))
            "line" -> out.put("type", "Line").put("x1", shape.opt("x1")).put("y1", shape.opt("y1")).put("x2", shape.opt("x2")).put("y2", shape.opt("y2"))
            "rect" -> {
                out.put("type", "Rect").put("x", shape.opt("x")).put("y", shape.opt("y"))
                    .put("width", shape.opt("width")).put("height", shape.opt("height"))
                if (shape.has("rx") && !shape.isNull("rx")) out.put("rx", shape.opt("rx"))
            }
            "polyline" -> out.put("type", "Polyline").put("points", shape.optString("points"))
            "polygon" -> out.put("type", "Polygon").put("points", shape.optString("points"))
            "text" -> {
                out.put("type", "Text").put("x", shape.opt("x")).put("y", shape.opt("y")).put("text", shape.optString("text"))
                if (shape.has("anchor") && !shape.isNull("anchor")) out.put("anchor", shape.opt("anchor"))
                if (shape.has("size") && !shape.isNull("size")) out.put("size", shape.opt("size"))
            }
        }
        return out
    }

    private fun compileNode(b: Builder, node: JSONObject): Int {
        val whenId = compileWhen(b, node.opt("when") as? String)
        fun makeNode(type: String, props: JSONObject = JSONObject(), children: JSONArray? = null, onPress: Int? = null): Int {
            val out = JSONObject().put("type", type)
            if (whenId != null) out.put("when", whenId)
            if (props.length() > 0) out.put("props", props)
            if (children != null) out.put("children", children)
            if (onPress != null) out.put("onPress", onPress)
            return b.addNode(out)
        }
        fun mapChildren(arr: JSONArray?): JSONArray {
            val out = JSONArray()
            if (arr != null) for (i in 0 until arr.length()) {
                (arr.opt(i) as? JSONObject)?.let { out.put(compileNode(b, it)) }
            }
            return out
        }
        fun putTpl(props: JSONObject, key: String, src: JSONObject = node) {
            val s = src.opt(key) as? String ?: return
            props.put(key, compileTemplate(b, s))
        }
        fun putRaw(props: JSONObject, key: String, src: JSONObject = node) {
            if (src.has(key) && !src.isNull(key)) props.put(key, src.opt(key))
        }
        fun mapPeople(arr: JSONArray?): JSONArray? {
            arr ?: return null
            return JSONArray().apply {
                for (i in 0 until arr.length()) {
                    when (val p = arr.opt(i)) {
                        is String -> put(compileTemplate(b, p))
                        is JSONObject -> put(JSONObject().apply {
                            put("name", compileTemplate(b, p.optString("name")))
                            if (p.has("src") && !p.isNull("src")) put("src", p.opt("src"))
                        })
                    }
                }
            }
        }

        return when (node.optString("type")) {
            "surface" -> {
                val p = JSONObject()
                for (k in listOf("title", "subtitle", "meta", "badge", "source")) putTpl(p, k)
                for (k in listOf("status", "tone", "observedAt", "icon", "density")) putRaw(p, k)
                mapPeople(node.optJSONArray("people"))?.let { p.put("people", it) }
                makeNode("Surface", p, mapChildren(node.optJSONArray("children")))
            }
            "inset" -> makeNode("Inset", JSONObject().apply { putRaw(this, "gap") }, mapChildren(node.optJSONArray("children")))
            "stack" -> makeNode("Stack", JSONObject().apply { putRaw(this, "gap"); putRaw(this, "align") }, mapChildren(node.optJSONArray("children")))
            "row" -> makeNode("Row", JSONObject().apply {
                putRaw(this, "gap"); putRaw(this, "align"); putRaw(this, "justify"); putRaw(this, "wrap")
            }, mapChildren(node.optJSONArray("children")))
            "grid" -> makeNode("Grid", JSONObject().apply { putRaw(this, "cols"); putRaw(this, "gap") }, mapChildren(node.optJSONArray("children")))
            "divider" -> makeNode("Divider")
            "text" -> {
                val p = JSONObject()
                putTpl(p, "text")
                for (k in listOf("role", "tone", "muted", "bold", "lines")) putRaw(p, k)
                node.optJSONArray("emphasis")?.let { em ->
                    p.put("emphasis", JSONArray().apply {
                        for (i in 0 until em.length()) (em.opt(i) as? String)?.let { put(compileTemplate(b, it)) }
                    })
                }
                makeNode("Text", p)
            }
            "metric" -> {
                val p = JSONObject()
                putTpl(p, "label"); putTpl(p, "unit"); putTpl(p, "caption")
                val v = node.opt("value")
                p.put("value", if (v is String) compileTemplate(b, v) else v)
                node.optJSONObject("delta")?.let { d ->
                    p.put("delta", JSONObject(d.toString()).put("value", compileTemplate(b, d.optString("value"))))
                }
                makeNode("Metric", p)
            }
            "badge" -> makeNode("Badge", JSONObject().apply {
                putTpl(this, "label"); putRaw(this, "status"); putRaw(this, "tone")
            })
            "progress" -> {
                val p = JSONObject()
                putTpl(p, "label"); putTpl(p, "valueText")
                if (node.has("value") && !node.isNull("value")) p.put("value", compileNumeric(b, node.opt("value")))
                for (k in listOf("max", "tone", "steps")) putRaw(p, k)
                node.optJSONArray("segments")?.let { segs ->
                    p.put("segments", JSONArray().apply {
                        for (i in 0 until segs.length()) {
                            val seg = segs.optJSONObject(i) ?: continue
                            put(JSONObject(seg.toString()).apply {
                                put("label", compileTemplate(b, seg.optString("label")))
                                if (seg.opt("valueText") is String) put("valueText", compileTemplate(b, seg.getString("valueText")))
                            })
                        }
                    })
                }
                makeNode("Progress", p)
            }
            "gauge" -> {
                val p = JSONObject().put("value", compileNumeric(b, node.opt("value")))
                putTpl(p, "valueText"); putTpl(p, "label")
                for (k in listOf("min", "max", "style", "tone")) putRaw(p, k)
                node.optJSONArray("ends")?.let { ends ->
                    p.put("ends", JSONArray().apply {
                        for (i in 0 until ends.length()) (ends.opt(i) as? String)?.let { put(compileTemplate(b, it)) }
                    })
                }
                makeNode("Gauge", p)
            }
            "kv" -> {
                val items = JSONArray()
                node.optJSONArray("items")?.let { src ->
                    for (i in 0 until src.length()) {
                        val it = src.optJSONObject(i) ?: continue
                        val out = JSONObject(it.toString())
                        out.put("label", compileTemplate(b, it.optString("label")))
                        val v = it.opt("value")
                        out.put("value", if (v is String) compileTemplate(b, v) else v)
                        if (it.opt("badge") is String) out.put("badge", compileTemplate(b, it.getString("badge")))
                        items.put(out)
                    }
                }
                makeNode("Kv", JSONObject().put("items", items))
            }
            "table" -> {
                val cols = JSONArray()
                node.optJSONArray("columns")?.let { c ->
                    for (i in 0 until c.length()) cols.put(compileTemplate(b, c.optString(i)))
                }
                val rows = JSONArray()
                node.optJSONArray("rows")?.let { rs ->
                    for (ri in 0 until rs.length()) {
                        val r = rs.optJSONArray(ri) ?: continue
                        val outRow = JSONArray()
                        for (ci in 0 until r.length()) {
                            when (val cell = r.opt(ci)) {
                                is String -> outRow.put(compileTemplate(b, cell))
                                is JSONObject -> outRow.put(JSONObject(cell.toString()).apply {
                                    put("text", compileTemplate(b, cell.optString("text")))
                                    if (cell.opt("badge") is String) put("badge", compileTemplate(b, cell.getString("badge")))
                                })
                                else -> outRow.put(cell)
                            }
                        }
                        rows.put(outRow)
                    }
                }
                makeNode("Table", JSONObject().put("columns", cols).put("rows", rows).apply { putRaw(this, "align") })
            }
            "list" -> {
                val items = JSONArray()
                node.optJSONArray("items")?.let { src ->
                    for (i in 0 until src.length()) {
                        val it = src.optJSONObject(i) ?: continue
                        val out = JSONObject()
                        compileWhen(b, it.opt("when") as? String)?.let { out.put("when", it) }
                        for (k in listOf("title", "subtitle", "lead", "meta", "badge")) putTpl(out, k, it)
                        for (k in listOf("icon", "status", "tone", "at")) putRaw(out, k, it)
                        mapPeople(it.optJSONArray("people"))?.let { out.put("people", it) }
                        it.optJSONObject("action")?.let { out.put("onPress", compileAction(b, it)) }
                        items.put(out)
                    }
                }
                makeNode("List", JSONObject().put("items", items).apply { putRaw(this, "marker") })
            }
            "chart" -> {
                val p = JSONObject()
                putTpl(p, "title"); putTpl(p, "unit")
                for (k in listOf("chart", "labels", "values", "from", "max", "highlight", "tone", "series")) putRaw(p, k)
                makeNode("Chart", p)
            }
            "range_bar" -> {
                val p = JSONObject()
                putTpl(p, "label")
                for (k in listOf("min", "max", "ticks")) putRaw(p, k)
                val ranges = JSONArray()
                node.optJSONArray("ranges")?.let { src ->
                    for (i in 0 until src.length()) {
                        val r = src.optJSONObject(i) ?: continue
                        ranges.put(JSONObject(r.toString()).apply {
                            if (r.opt("label") is String) put("label", compileTemplate(b, r.getString("label")))
                        })
                    }
                }
                p.put("ranges", ranges)
                makeNode("RangeBar", p)
            }
            "tabs" -> {
                val p = JSONObject()
                putRaw(p, "id"); putRaw(p, "active")
                (node.opt("bind") as? String)?.let(::safeKey)?.let { p.put("bind", it) }
                val tabChildren = JSONArray()
                node.optJSONArray("items")?.let { src ->
                    for (i in 0 until src.length()) {
                        val t = src.optJSONObject(i) ?: continue
                        val tp = JSONObject().put("id", t.optString("id")).put("label", compileTemplate(b, t.optString("label")))
                        if (t.opt("badge") is String) tp.put("badge", compileTemplate(b, t.getString("badge")))
                        tabChildren.put(b.addNode(JSONObject().put("type", "Tab").put("props", tp)
                            .put("children", mapChildren(t.optJSONArray("body")))))
                    }
                }
                makeNode("Tabs", p, tabChildren)
            }
            "collapse" -> {
                val p = JSONObject()
                putTpl(p, "title"); putTpl(p, "subtitle"); putRaw(p, "open")
                (node.opt("bind") as? String)?.let(::safeKey)?.let { p.put("bind", it) }
                makeNode("Collapse", p, mapChildren(node.optJSONArray("body")))
            }
            "toggle" -> makeNode("Toggle", JSONObject().apply {
                val bk = (node.opt("bind") as? String)?.let { safeKey(it) ?: it }
                if (bk != null) put("bind", bk)
                putTpl(this, "label"); putTpl(this, "note"); putRaw(this, "style")
            })
            "slider" -> makeNode("Slider", JSONObject().apply {
                val bk = (node.opt("bind") as? String)?.let { safeKey(it) ?: it }
                if (bk != null) put("bind", bk)
                putTpl(this, "label"); putTpl(this, "unit"); putRaw(this, "min"); putRaw(this, "max"); putRaw(this, "step")
            })
            "stepper" -> makeNode("Stepper", JSONObject().apply {
                val bk = (node.opt("bind") as? String)?.let { safeKey(it) ?: it }
                if (bk != null) put("bind", bk)
                putTpl(this, "label"); putTpl(this, "unit"); putRaw(this, "min"); putRaw(this, "max"); putRaw(this, "step")
            })
            "segmented" -> {
                val opts = JSONArray()
                node.optJSONArray("options")?.let { src ->
                    for (i in 0 until src.length()) {
                        val o = src.optJSONObject(i) ?: continue
                        opts.put(JSONObject().put("value", o.optString("value")).put("label", compileTemplate(b, o.optString("label"))))
                    }
                }
                makeNode("Segmented", JSONObject().apply {
                    val bk = (node.opt("bind") as? String)?.let { safeKey(it) ?: it }
                    if (bk != null) put("bind", bk)
                    putTpl(this, "label")
                    put("options", opts)
                })
            }
            "diff" -> makeNode("Diff", JSONObject().put("mode", "text").apply {
                putTpl(this, "title"); putRaw(this, "segments")
            })
            "svg" -> {
                val shapes = JSONArray()
                node.optJSONArray("shapes")?.let { src ->
                    val budget = intArrayOf(0)
                    for (i in 0 until minOf(src.length(), CirContract.MAX_SVG_SHAPES)) {
                        val sh = src.optJSONObject(i) ?: continue
                        val converted = convertSvgShape(sh)
                        if (CirContract.isSafeSvgShape(converted, budget, 0)) shapes.put(converted)
                    }
                }
                makeNode("Svg", JSONObject().apply {
                    putRaw(this, "viewBox"); putRaw(this, "ariaLabel"); put("shapes", shapes)
                })
            }
            "button" -> {
                val p = JSONObject()
                putTpl(p, "label"); putRaw(p, "variant")
                val action = node.optJSONObject("action")?.let { compileAction(b, it) }
                makeNode("Button", p, onPress = action)
            }
            "link" -> makeNode("LinkCard", JSONObject().apply {
                put("title", compileTemplate(b, node.optString("label")))
                putRaw(this, "href")
                put("compact", true)
                putTpl(this, "detail")
            })
            else -> makeNode("Text", JSONObject().put("text", ""))
        }
    }

    private fun collectKeys(node: JSONObject, out: LinkedHashSet<String>) {
        (node.opt("bind") as? String)?.let(::safeKey)?.let(out::add)
        node.optJSONObject("action")?.let { action ->
            action.optJSONObject("set")?.keys()?.forEachRemaining { safeKey(it)?.let(out::add) }
            (action.opt("toggle") as? String)?.let(::safeKey)?.let(out::add)
            (action.opt("inc") as? String)?.let(::safeKey)?.let(out::add)
        }
        for (arrKey in listOf("children", "body")) {
            node.optJSONArray(arrKey)?.let { arr ->
                for (i in 0 until arr.length()) (arr.opt(i) as? JSONObject)?.let { collectKeys(it, out) }
            }
        }
        if (node.optString("type") == "tabs") {
            node.optJSONArray("items")?.let { items ->
                for (i in 0 until items.length()) {
                    val body = items.optJSONObject(i)?.optJSONArray("body") ?: continue
                    for (j in 0 until body.length()) (body.opt(j) as? JSONObject)?.let { collectKeys(it, out) }
                }
            }
        }
        if (node.optString("type") == "list") {
            node.optJSONArray("items")?.let { items ->
                for (i in 0 until items.length()) {
                    items.optJSONObject(i)?.optJSONObject("action")?.let { action ->
                        action.optJSONObject("set")?.keys()?.forEachRemaining { safeKey(it)?.let(out::add) }
                        (action.opt("toggle") as? String)?.let(::safeKey)?.let(out::add)
                        (action.opt("inc") as? String)?.let(::safeKey)?.let(out::add)
                    }
                }
            }
        }
    }

    fun convertToJson(raw: JSONObject): JSONObject? {
        val view = raw.optJSONObject("view") ?: return null
        val stateJson = JSONObject()
        val allKeys = LinkedHashSet<String>()
        raw.optJSONObject("state")?.let { st ->
            val it = st.keys()
            while (it.hasNext()) {
                val k = it.next()
                val sk = safeKey(k) ?: continue
                allKeys.add(sk)
                stateJson.put(sk, JSONObject().put("type", "any").put("init", st.opt(k)).put("persist", true))
            }
        }
        collectKeys(view, allKeys)
        for (sk in allKeys) {
            if (!stateJson.has(sk)) stateJson.put(sk, JSONObject().put("type", "any").put("persist", true))
        }
        val b = Builder(allKeys.toList())
        val root = compileNode(b, view)
        return JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", raw.optString("summary", ""))
            .put("streaming", false)
            .put("clock", "none")
            .put("consts", b.consts)
            .put("data", JSONObject())
            .put("state", stateJson)
            .put("exprs", b.exprs)
            .put("handlers", b.handlers)
            .put("nodes", b.nodes)
            .put("root", root)
            .apply {
                val prev = raw.opt("previous_ui_ref") as? String
                if (!prev.isNullOrEmpty()) put("previous_ui_ref", prev)
            }
    }
}
