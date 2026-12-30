package surf.comma.android.dynamicui

import org.json.JSONArray
import org.json.JSONObject
import java.net.URI
import kotlin.math.floor

/**
 * CIR v1 (Compact Instruction Representation v1) wire contract, static validator,
 * and safe paint/URL/key/SVG guards. Parity with `clients/packages/chat-contract/src/dynamic-ui/cir.ts`.
 */
object CirContract {
    const val FORMAT = "cir/1"
    const val VERSION = 6
    const val MAX_FUEL = 4096
    const val MAX_NODES = 500
    const val MAX_DEPTH = 20
    const val MAX_LIST_ITEMS = 256
    const val MAX_SVG_SHAPES = 64
    const val MAX_STATE_KEYS = 128
    const val MAX_STATE_BYTES = 32_768
    const val MAX_CONSTS_DATA_BYTES = 131_072
    const val MAX_RENDERED_NODES = 2048
    const val MAX_EXPRS = 1024
    const val MAX_EXPR_DEPTH = 24
    const val MAX_HANDLERS = 256
    const val MAX_HANDLER_OPS = 32
    const val MAX_CONSTS = 1024
    const val MAX_CONCAT_CHARS = 16_384

    private val FORBIDDEN_KEYS = setOf("__proto__", "constructor", "prototype")
    private val STATE_KEY_RE = Regex("^[a-zA-Z_][a-zA-Z0-9_.]{0,63}$")
    private val HEX_COLOR_RE = Regex("^#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$")
    private val SVG_PATH_RE = Regex("^[MmLlHhVvCcSsQqTtAaZz0-9eE+\\-.,\\s]{1,4000}$")
    private val SVG_POINTS_RE = Regex("^[0-9eE+\\-.,\\s]{1,4000}$")
    private val SVG_DASHARRAY_RE = Regex("^[0-9.,\\s]{1,64}$")
    private val SVG_TRANSFORM_RE = Regex(
        "^(?:\\s*(?:translate|scale|rotate)\\(\\s*-?\\d+(?:\\.\\d+)?(?:\\s*[,\\s]\\s*-?\\d+(?:\\.\\d+)?){0,2}\\s*\\)\\s*){1,4}$"
    )
    private val SAFE_MEDIA_PATH_RE =
        Regex("^/(?:v1/comma/cas/ui|cas|blobs|media)/[a-zA-Z0-9._\\-/]{1,512}$")
    private val SAFE_CAS_REF_RE = Regex("^cas:[a-zA-Z0-9._\\-/]{4,256}$")

    val SEMANTIC_PAINTS = setOf(
        "none", "neutral", "muted", "brand", "info", "success", "warning", "error",
        "fg", "fg-primary", "fg-secondary", "fg-muted", "fg-tertiary",
        "bg", "bg-primary", "bg-secondary", "accent",
    )

    val VALID_NODE_KINDS = setOf(
        "Surface", "Inset", "Stack", "Row", "Grid", "Divider", "Match",
        "Text", "Metric", "Badge", "Progress", "Gauge", "Kv", "Table",
        "List", "Item", "Chart", "RangeBar", "Clock", "Svg", "Media",
        "LinkCard", "Diff", "Tabs", "Tab", "Collapse",
        "Slider", "Stepper", "Segmented", "Toggle", "Input", "Button",
    )

    private val VALID_CLOCKS = setOf("none", "1m", "1s")
    private val VALID_FILL_RULES = setOf("nonzero", "evenodd")
    private val VALID_LINECAPS = setOf("butt", "round", "square")
    private val VALID_LINEJOINS = setOf("miter", "round", "bevel")

    fun isForbiddenKey(key: String): Boolean = key in FORBIDDEN_KEYS

    fun isValidStateKey(key: Any?): Boolean =
        key is String && key !in FORBIDDEN_KEYS && STATE_KEY_RE.matches(key)

    fun isSafeHttpsUrl(raw: Any?): Boolean {
        if (raw !is String || raw.isEmpty() || raw.length > 2048) return false
        if (raw.any { it.isISOControl() || it.isWhitespace() }) return false
        return runCatching {
            val uri = URI(raw)
            uri.scheme.equals("https", ignoreCase = true) &&
                uri.rawUserInfo == null &&
                !uri.host.isNullOrEmpty()
        }.getOrDefault(false)
    }

    fun isSafePaint(paint: Any?): Boolean {
        if (paint !is String || paint.isEmpty() || paint.length > 32) return false
        val lower = paint.lowercase()
        if ("url(" in lower || "script" in lower || "expression" in lower) return false
        return paint in SEMANTIC_PAINTS || HEX_COLOR_RE.matches(paint)
    }

    fun isSafeMediaSrc(src: Any?): Boolean {
        if (src !is String || src.isEmpty() || src.length > 2048) return false
        if (src.startsWith("https://")) return isSafeHttpsUrl(src)
        if (".." in src || '%' in src || '\\' in src) return false
        if (SAFE_MEDIA_PATH_RE.matches(src)) return true
        if (src.startsWith("cas:")) return SAFE_CAS_REF_RE.matches(src)
        return false
    }

    fun isSignedCasMediaPath(src: String?): Boolean =
        src != null && isSafeMediaSrc(src) && src.startsWith("/v1/comma/cas/ui/")

    /** Resolves a `cas:<id>` ref to a `/v1/comma/cas/ui/<id>` path, or returns a valid `/v1/comma/cas/ui/...` path as-is. */
    fun toCasUiPath(src: String?): String? {
        if (src == null || !isSafeMediaSrc(src)) return null
        return when {
            src.startsWith("/v1/comma/cas/ui/") -> src
            src.startsWith("cas:") -> {
                val rest = src.removePrefix("cas:").trimStart('/')
                if (rest.isEmpty() || ".." in rest || '%' in rest || '\\' in rest) null
                else "/v1/comma/cas/ui/$rest"
            }
            else -> null
        }
    }

    fun parseViewBox(raw: Any?): FloatArray? {
        if (raw !is String) return null
        val parts = raw.trim().split(Regex("[\\s,]+")).filter { it.isNotEmpty() }
        if (parts.size != 4) return null
        val nums = FloatArray(4)
        for (i in 0 until 4) {
            val v = parts[i].toFloatOrNull() ?: return null
            if (!v.isFinite()) return null
            nums[i] = v
        }
        if (nums[2] <= 0f || nums[3] <= 0f || nums[2] > 4096f || nums[3] > 4096f) return null
        return nums
    }

    fun isStateWithinBudget(state: Map<String, CirValue>): Boolean {
        if (state.size > MAX_STATE_KEYS) return false
        val encoded = CirJson.encodeValue(CirValue.Obj(state)).toString()
        return encoded.toByteArray(Charsets.UTF_8).size <= MAX_STATE_BYTES
    }

    private fun isFiniteNumber(v: Any?): Boolean =
        v is Number && v.toDouble().isFinite()

    fun isSafeSvgShape(shape: Any?, budget: IntArray = intArrayOf(0), depth: Int = 0): Boolean {
        if (depth > 6 || shape !is JSONObject) return false
        if (++budget[0] > MAX_SVG_SHAPES) return false
        val type = shape.opt("type") as? String ?: return false
        val lower = type.lowercase()
        if (lower in setOf("foreignobject", "script", "image", "use")) return false
        for (k in listOf("fill", "stroke", "darkFill", "darkStroke")) {
            if (shape.has(k) && !shape.isNull(k) && !isSafePaint(shape.opt(k))) return false
        }
        if (shape.has("fillRule") && !shape.isNull("fillRule") && shape.opt("fillRule") !in VALID_FILL_RULES) return false
        if (shape.has("strokeWidth") && !shape.isNull("strokeWidth")) {
            val sw = (shape.opt("strokeWidth") as? Number)?.toDouble() ?: return false
            if (!sw.isFinite() || sw < 0.0 || sw > 64.0) return false
        }
        if (shape.has("strokeLinecap") && !shape.isNull("strokeLinecap") && shape.opt("strokeLinecap") !in VALID_LINECAPS) return false
        if (shape.has("strokeLinejoin") && !shape.isNull("strokeLinejoin") && shape.opt("strokeLinejoin") !in VALID_LINEJOINS) return false
        if (shape.has("strokeDasharray") && !shape.isNull("strokeDasharray")) {
            val da = shape.opt("strokeDasharray") as? String ?: return false
            if (!SVG_DASHARRAY_RE.matches(da)) return false
        }
        if (shape.has("opacity") && !shape.isNull("opacity")) {
            val op = (shape.opt("opacity") as? Number)?.toDouble() ?: return false
            if (!op.isFinite() || op < 0.0 || op > 1.0) return false
        }
        fun nums(vararg keys: String): Boolean = keys.all { isFiniteNumber(shape.opt(it)) }
        return when (type) {
            "G" -> {
                if (shape.has("transform") && !shape.isNull("transform")) {
                    val tr = shape.opt("transform") as? String ?: return false
                    if (!SVG_TRANSFORM_RE.matches(tr)) return false
                }
                val children = shape.optJSONArray("children") ?: return false
                (0 until children.length()).all { isSafeSvgShape(children.opt(it), budget, depth + 1) }
            }
            "Path" -> (shape.opt("d") as? String)?.let { SVG_PATH_RE.matches(it) } == true
            "Circle" -> nums("cx", "cy", "r") && (shape.opt("r") as Number).toDouble() >= 0.0
            "Rect" -> nums("x", "y", "width", "height") &&
                (shape.opt("width") as Number).toDouble() >= 0.0 &&
                (shape.opt("height") as Number).toDouble() >= 0.0 &&
                (!shape.has("rx") || shape.isNull("rx") || isFiniteNumber(shape.opt("rx"))) &&
                (!shape.has("ry") || shape.isNull("ry") || isFiniteNumber(shape.opt("ry")))
            "Line" -> nums("x1", "y1", "x2", "y2")
            "Polyline", "Polygon" -> (shape.opt("points") as? String)?.let { SVG_POINTS_RE.matches(it) } == true
            "Text" -> nums("x", "y") && (shape.opt("text") as? String)?.let { it.length <= 200 } == true
            else -> false
        }
    }

    fun isCirHeader(json: Any?): Boolean {
        if (json !is JSONObject) return false
        return json.opt("format") == FORMAT &&
            (json.opt("version") as? Number)?.toInt() == VERSION &&
            json.opt("nodes") is JSONArray &&
            isExactInt(json.opt("root"))
    }

    private fun isExactInt(v: Any?): Boolean = when (v) {
        is Int -> true
        is Long -> v in Int.MIN_VALUE.toLong()..Int.MAX_VALUE.toLong()
        is Double -> v.isFinite() && floor(v) == v && v >= Int.MIN_VALUE.toDouble() && v <= Int.MAX_VALUE.toDouble()
        else -> false
    }

    sealed interface ValidationResult {
        data class Ok(val payload: CirPayload, val nodeCount: Int) : ValidationResult
        data class Invalid(val reason: String) : ValidationResult
    }

    fun validateAndParse(raw: Any?): ValidationResult {
        if (raw !is JSONObject || !isCirHeader(raw)) {
            return ValidationResult.Invalid("Invalid CIR v1 payload header")
        }
        val summary = raw.opt("summary") as? String
            ?: return ValidationResult.Invalid("CIR payload missing summary")
        val clock = if (raw.has("clock") && !raw.isNull("clock")) {
            (raw.opt("clock") as? String)?.takeIf { it in VALID_CLOCKS }
                ?: return ValidationResult.Invalid("Invalid CIR clock mode")
        } else "none"

        val constsJson = raw.optJSONArray("consts")
            ?: return ValidationResult.Invalid("CIR consts table invalid or exceeds budget")
        if (constsJson.length() > MAX_CONSTS) {
            return ValidationResult.Invalid("CIR consts table invalid or exceeds budget")
        }
        val exprsJson = raw.optJSONArray("exprs")
            ?: return ValidationResult.Invalid("CIR exprs table invalid or exceeds budget")
        if (exprsJson.length() > MAX_EXPRS) {
            return ValidationResult.Invalid("CIR exprs table invalid or exceeds budget")
        }
        val handlersJson = raw.optJSONArray("handlers")
            ?: return ValidationResult.Invalid("CIR handlers table invalid or exceeds budget")
        if (handlersJson.length() > MAX_HANDLERS) {
            return ValidationResult.Invalid("CIR handlers table invalid or exceeds budget")
        }
        val nodesJson = raw.optJSONArray("nodes")
            ?: return ValidationResult.Invalid("CIR nodes table empty or exceeds budget")
        if (nodesJson.length() == 0 || nodesJson.length() > MAX_NODES) {
            return ValidationResult.Invalid("CIR nodes table empty or exceeds budget")
        }
        val root = (raw.opt("root") as Number).toInt()
        if (root < 0 || root >= nodesJson.length()) {
            return ValidationResult.Invalid("CIR root index out of bounds")
        }
        val dataJson = raw.optJSONObject("data")
            ?: return ValidationResult.Invalid("CIR data must be an object")
        val stateJson = raw.optJSONObject("state")
            ?: return ValidationResult.Invalid("CIR state must be an object")

        val stateKeys = stateJson.keys().asSequence().toList()
        if (stateKeys.size > MAX_STATE_KEYS) {
            return ValidationResult.Invalid("CIR state exceeds key budget")
        }
        for (k in stateKeys) {
            if (!isValidStateKey(k)) {
                return ValidationResult.Invalid("Invalid CIR state key: $k")
            }
        }
        if (stateJson.toString().toByteArray(Charsets.UTF_8).size > MAX_STATE_BYTES) {
            return ValidationResult.Invalid("CIR state exceeds 32 KiB byte budget")
        }
        val cdBytes = constsJson.toString().toByteArray(Charsets.UTF_8).size +
            dataJson.toString().toByteArray(Charsets.UTF_8).size
        if (cdBytes > MAX_CONSTS_DATA_BYTES) {
            return ValidationResult.Invalid("CIR consts/data exceeds byte budget")
        }

        val exprCount = exprsJson.length()

        fun checkExprAcyclic(expr: Any?, currentIdx: Int, depth: Int): String? {
            if (depth > MAX_EXPR_DEPTH) return "CIR expression exceeds depth budget"
            if (expr !is JSONArray) return null
            if (expr.length() == 0 || expr.opt(0) !is String) {
                return "CIR expression op must be a string"
            }
            val op = expr.getString(0)
            if (op == "ref") {
                val target = expr.opt(1)
                if (!isExactInt(target)) return "CIR ref index out of bounds"
                val idx = (target as Number).toInt()
                if (idx < 0 || idx >= exprCount) return "CIR ref index out of bounds"
                if (currentIdx >= 0 && idx >= currentIdx) {
                    return "CIR cyclic or forward expression reference"
                }
                return null
            }
            if (op == "state" || op == "hasState" || op == "data") {
                for (i in 1 until expr.length()) {
                    val seg = expr.opt(i)
                    if (seg is String && isForbiddenKey(seg)) return "CIR forbidden key access"
                }
            }
            for (i in 1 until expr.length()) {
                val arg = expr.opt(i)
                if (arg is JSONArray) {
                    val err = checkExprAcyclic(arg, currentIdx, depth + 1)
                    if (err != null) return err
                } else if ((op == "filter" || op == "map" || op == "sortBy") && i == 2 && arg is Number) {
                    if (!isExactInt(arg)) return "CIR collection callback expr ref invalid or cyclic"
                    val idx = arg.toInt()
                    if (idx < 0 || idx >= exprCount || (currentIdx >= 0 && idx >= currentIdx)) {
                        return "CIR collection callback expr ref invalid or cyclic"
                    }
                }
            }
            return null
        }

        for (i in 0 until exprCount) {
            val err = checkExprAcyclic(exprsJson.opt(i), i, 0)
            if (err != null) return ValidationResult.Invalid(err)
        }

        fun checkExprRef(ref: Any?): String? {
            if (ref is Number) {
                if (!isExactInt(ref)) return "CIR expr ref out of bounds"
                val idx = ref.toInt()
                if (idx < 0 || idx >= exprCount) return "CIR expr ref out of bounds"
                return null
            }
            if (ref is JSONArray) return checkExprAcyclic(ref, -1, 0)
            return null
        }

        for (hi in 0 until handlersJson.length()) {
            val h = handlersJson.opt(hi) as? JSONArray
                ?: return ValidationResult.Invalid("CIR handler invalid or exceeds op budget")
            if (h.length() > MAX_HANDLER_OPS) {
                return ValidationResult.Invalid("CIR handler invalid or exceeds op budget")
            }
            for (oi in 0 until h.length()) {
                val op = h.opt(oi) as? JSONArray
                    ?: return ValidationResult.Invalid("CIR handler op invalid")
                val name = op.opt(0) as? String
                    ?: return ValidationResult.Invalid("CIR handler op invalid")
                if ((name == "set" || name == "toggle" || name == "inc") && !isValidStateKey(op.opt(1))) {
                    return ValidationResult.Invalid("CIR handler targets invalid state key")
                }
                val exprStart = if (name == "set" || name == "inc") 2 else 1
                for (ai in exprStart until op.length()) {
                    val err = checkExprRef(op.opt(ai))
                    if (err != null) return ValidationResult.Invalid(err)
                }
            }
        }

        fun checkPropExprs(value: Any?, depth: Int): String? {
            if (depth > 8) return "CIR prop expression exceeds depth budget"
            if (value == null || value === JSONObject.NULL) return null
            if (value is JSONArray) {
                for (i in 0 until value.length()) {
                    val err = checkPropExprs(value.opt(i), depth + 1)
                    if (err != null) return err
                }
                return null
            }
            if (value is JSONObject) {
                if (value.has("\$expr")) return checkExprRef(value.opt("\$expr"))
                val it = value.keys()
                while (it.hasNext()) {
                    val err = checkPropExprs(value.opt(it.next()), depth + 1)
                    if (err != null) return err
                }
            }
            return null
        }

        var visitedCount = 0
        val inStack = HashSet<Int>()

        fun walkNode(idx: Int, depth: Int, inEach: Boolean): String? {
            if (depth > MAX_DEPTH) return "CIR tree exceeds depth budget"
            if (idx < 0 || idx >= nodesJson.length()) return "CIR node index out of bounds"
            if (idx in inStack) return "CIR node graph contains a cycle"
            if (++visitedCount > MAX_NODES) return "CIR tree exceeds node budget"
            val node = nodesJson.opt(idx) as? JSONObject ?: return "CIR invalid node type"
            val type = node.opt("type") as? String ?: return "CIR invalid node type"
            if (type !in VALID_NODE_KINDS) return "CIR invalid node type"
            if (node.has("when") && !node.isNull("when")) {
                val err = checkExprRef(node.opt("when"))
                if (err != null) return err
            }
            val props = node.optJSONObject("props")
            if (props != null) {
                if (props.has("bind") && !props.isNull("bind") && !isValidStateKey(props.opt("bind"))) {
                    return "CIR node bind targets invalid state key"
                }
                val propErr = checkPropExprs(props, 0)
                if (propErr != null) return propErr
                if (type == "Media" && props.has("src") && !props.isNull("src")) {
                    if (!isSafeMediaSrc(props.opt("src"))) {
                        return "CIR Media.src must be a static safe media URL or cas: ref"
                    }
                }
                val people = props.optJSONArray("people")
                if (people != null) {
                    for (pi in 0 until people.length()) {
                        val person = people.opt(pi)
                        if (person is JSONObject && person.has("src") && !person.isNull("src")) {
                            if (!isSafeMediaSrc(person.opt("src"))) {
                                return "CIR people[].src must be a static safe media URL or cas: ref"
                            }
                        }
                    }
                }
                if (type == "LinkCard") {
                    if (props.has("favicon") && !props.isNull("favicon") && !isSafeHttpsUrl(props.opt("favicon"))) {
                        return "CIR LinkCard.favicon must be a static safe https URL"
                    }
                    if (props.has("ogImage") && !props.isNull("ogImage") && !isSafeHttpsUrl(props.opt("ogImage"))) {
                        return "CIR LinkCard.ogImage must be a static safe https URL"
                    }
                }
                if (type == "Diff" && (props.has("beforeNode") || props.has("afterNode") ||
                        node.has("beforeNode") || node.has("afterNode"))
                ) {
                    return "CIR Diff must use children [before, after] instead of beforeNode/afterNode"
                }
                if (type == "Svg") {
                    if (props.has("viewBox") && !props.isNull("viewBox") && parseViewBox(props.opt("viewBox")) == null) {
                        return "CIR Svg invalid viewBox"
                    }
                    val shapes = props.optJSONArray("shapes")
                    if (shapes != null) {
                        val budget = intArrayOf(0)
                        for (si in 0 until shapes.length()) {
                            if (!isSafeSvgShape(shapes.opt(si), budget, 0)) {
                                return "CIR Svg contains unsafe shape or exceeds 64 shapes"
                            }
                        }
                    }
                }
            }
            inStack.add(idx)
            val children = node.optJSONArray("children")
            if (children != null) {
                for (ci in 0 until children.length()) {
                    val childIdx = children.opt(ci)
                    if (!isExactInt(childIdx)) return "CIR node index out of bounds"
                    val err = walkNode((childIdx as Number).toInt(), depth + 1, inEach)
                    if (err != null) return err
                }
            }
            val eachObj = node.optJSONObject("each")
            if (eachObj != null) {
                if (inEach) return "CIR nested each is forbidden"
                val listErr = checkExprRef(eachObj.opt("listExpr"))
                if (listErr != null) return listErr
                val tpl = eachObj.opt("templateNode")
                if (!isExactInt(tpl)) return "CIR node index out of bounds"
                val err = walkNode((tpl as Number).toInt(), depth + 1, true)
                if (err != null) return err
            }
            val cases = node.optJSONObject("cases")
            if (cases != null) {
                val it = cases.keys()
                while (it.hasNext()) {
                    val target = cases.opt(it.next())
                    when (target) {
                        is Number -> {
                            if (!isExactInt(target)) return "CIR node index out of bounds"
                            val err = walkNode(target.toInt(), depth + 1, inEach)
                            if (err != null) return err
                        }
                        is JSONArray -> {
                            for (ti in 0 until target.length()) {
                                val el = target.opt(ti)
                                if (!isExactInt(el)) return "CIR node index out of bounds"
                                val err = walkNode((el as Number).toInt(), depth + 1, inEach)
                                if (err != null) return err
                            }
                        }
                    }
                }
            }
            inStack.remove(idx)
            return null
        }

        // Validate every entry in payload.nodes structurally (including orphan nodes) so parseValidated never throws.
        for (ni in 0 until nodesJson.length()) {
            val n = nodesJson.opt(ni) as? JSONObject ?: return ValidationResult.Invalid("CIR invalid node type")
            val t = n.opt("type") as? String ?: return ValidationResult.Invalid("CIR invalid node type")
            if (t !in VALID_NODE_KINDS) return ValidationResult.Invalid("CIR invalid node type")
            n.optJSONArray("children")?.let { arr ->
                for (ci in 0 until arr.length()) {
                    if (!isExactInt(arr.opt(ci))) return ValidationResult.Invalid("CIR node index out of bounds")
                }
            }
            n.optJSONObject("each")?.let { e ->
                if (!isExactInt(e.opt("templateNode"))) return ValidationResult.Invalid("CIR node index out of bounds")
            }
            n.optJSONObject("cases")?.let { c ->
                val it = c.keys()
                while (it.hasNext()) {
                    when (val v = c.opt(it.next())) {
                        is Number -> if (!isExactInt(v)) return ValidationResult.Invalid("CIR node index out of bounds")
                        is JSONArray -> for (ti in 0 until v.length()) {
                            if (!isExactInt(v.opt(ti))) return ValidationResult.Invalid("CIR node index out of bounds")
                        }
                    }
                }
            }
        }

        val treeErr = walkNode(root, 0, false)
        if (treeErr != null) return ValidationResult.Invalid(treeErr)

        val payload = parseValidated(raw, summary, clock, constsJson, dataJson, stateJson, exprsJson, handlersJson, nodesJson, root)
        return ValidationResult.Ok(payload, visitedCount)
    }

    private fun parseValidated(
        raw: JSONObject,
        summary: String,
        clock: String,
        constsJson: JSONArray,
        dataJson: JSONObject,
        stateJson: JSONObject,
        exprsJson: JSONArray,
        handlersJson: JSONArray,
        nodesJson: JSONArray,
        root: Int,
    ): CirPayload {
        val consts = List(constsJson.length()) { CirJson.decodeValue(constsJson.opt(it)) }
        val data = LinkedHashMap<String, CirValue>().apply {
            val it = dataJson.keys()
            while (it.hasNext()) {
                val k = it.next()
                if (!isForbiddenKey(k)) put(k, CirJson.decodeValue(dataJson.opt(k)))
            }
        }
        val state = LinkedHashMap<String, CirStateSlot>().apply {
            val it = stateJson.keys()
            while (it.hasNext()) {
                val k = it.next()
                val slotObj = stateJson.optJSONObject(k)
                val slotType = slotObj?.optString("type").takeUnless { it.isNullOrEmpty() } ?: "any"
                val hasInit = slotObj?.has("init") == true
                val initVal = if (hasInit) CirJson.decodeValue(slotObj?.opt("init")) else null
                val persist = if (slotObj?.has("persist") == true) slotObj.optBoolean("persist", true) else true
                put(k, CirStateSlot(slotType, hasInit, initVal, persist))
            }
        }
        val exprs = List(exprsJson.length()) { exprsJson.opt(it) }
        val handlers = List(handlersJson.length()) { hi ->
            val h = handlersJson.getJSONArray(hi)
            List(h.length()) { oi -> h.getJSONArray(oi) }
        }
        val nodes = List(nodesJson.length()) { ni ->
            val n = nodesJson.getJSONObject(ni)
            val children = n.optJSONArray("children")?.let { arr -> List(arr.length()) { arr.getInt(it) } } ?: emptyList()
            val each = n.optJSONObject("each")?.let { e -> CirEach(e.opt("listExpr"), e.getInt("templateNode")) }
            val cases = n.optJSONObject("cases")?.let { c ->
                LinkedHashMap<String, List<Int>>().apply {
                    val it = c.keys()
                    while (it.hasNext()) {
                        val k = it.next()
                        when (val v = c.opt(k)) {
                            is Number -> put(k, listOf(v.toInt()))
                            is JSONArray -> put(k, List(v.length()) { v.getInt(it) })
                        }
                    }
                }
            }
            CirNode(
                type = n.getString("type"),
                whenExpr = if (n.has("when") && !n.isNull("when")) n.opt("when") else null,
                children = children,
                each = each,
                props = n.optJSONObject("props") ?: JSONObject(),
                onPress = if (n.has("onPress") && !n.isNull("onPress")) (n.opt("onPress") as? Number)?.toInt() else null,
                onChange = if (n.has("onChange") && !n.isNull("onChange")) (n.opt("onChange") as? Number)?.toInt() else null,
                cases = cases,
            )
        }
        return CirPayload(
            summary = summary,
            title = raw.opt("title") as? String,
            icon = raw.opt("icon") as? String,
            source = raw.opt("source") as? String,
            observedAt = raw.opt("observedAt") as? String,
            streaming = raw.optBoolean("streaming", false),
            clock = clock,
            consts = consts,
            data = data,
            state = state,
            exprs = exprs,
            handlers = handlers,
            nodes = nodes,
            root = root,
            previousUiRef = raw.opt("previous_ui_ref") as? String,
        )
    }
}

enum class CirSize(val wire: String) {
    SMALL("small"),
    MEDIUM("medium"),
    LARGE("large"),
    EXPANDED("expanded"),
    CHAT("chat");

    val isTile: Boolean get() = this == SMALL || this == MEDIUM || this == LARGE
}

sealed interface CirValue {
    data object Null : CirValue
    data class Bool(val value: Boolean) : CirValue
    data class Num(val value: Double) : CirValue
    data class Str(val value: String) : CirValue
    data class Arr(val items: List<CirValue>) : CirValue
    data class Obj(val entries: Map<String, CirValue>) : CirValue
}

data class CirStateSlot(
    val type: String,
    val hasInit: Boolean,
    val init: CirValue?,
    val persist: Boolean = true,
)

data class CirEach(
    val listExpr: Any?,
    val templateNode: Int,
)

data class CirNode(
    val type: String,
    val whenExpr: Any? = null,
    val children: List<Int> = emptyList(),
    val each: CirEach? = null,
    val props: JSONObject = JSONObject(),
    val onPress: Int? = null,
    val onChange: Int? = null,
    val cases: Map<String, List<Int>>? = null,
)

data class CirPayload(
    val summary: String,
    val title: String? = null,
    val icon: String? = null,
    val source: String? = null,
    val observedAt: String? = null,
    val streaming: Boolean = false,
    val clock: String = "none",
    val consts: List<CirValue>,
    val data: Map<String, CirValue>,
    val state: Map<String, CirStateSlot>,
    val exprs: List<Any?>,
    val handlers: List<List<JSONArray>>,
    val nodes: List<CirNode>,
    val root: Int,
    val previousUiRef: String? = null,
)

object CirJson {
    fun decodeValue(raw: Any?): CirValue = when (raw) {
        null, JSONObject.NULL -> CirValue.Null
        is CirValue -> raw
        is Boolean -> CirValue.Bool(raw)
        is Number -> {
            val d = raw.toDouble()
            CirValue.Num(if (d.isFinite()) (if (d == 0.0) 0.0 else d) else 0.0)
        }
        is String -> CirValue.Str(raw)
        is JSONArray -> CirValue.Arr(List(raw.length()) { decodeValue(raw.opt(it)) })
        is JSONObject -> {
            val map = LinkedHashMap<String, CirValue>(raw.length())
            val it = raw.keys()
            while (it.hasNext()) {
                val k = it.next()
                if (!CirContract.isForbiddenKey(k)) {
                    map[k] = decodeValue(raw.opt(k))
                }
            }
            CirValue.Obj(map)
        }
        else -> CirValue.Null
    }

    fun encodeValue(v: CirValue): Any = when (v) {
        CirValue.Null -> JSONObject.NULL
        is CirValue.Bool -> v.value
        is CirValue.Num -> {
            val d = v.value
            if (!d.isFinite() || d == 0.0) 0
            else if (floor(d) == d && d >= Long.MIN_VALUE.toDouble() && d <= Long.MAX_VALUE.toDouble()) d.toLong()
            else d
        }
        is CirValue.Str -> v.value
        is CirValue.Arr -> JSONArray().apply { v.items.forEach { put(encodeValue(it)) } }
        is CirValue.Obj -> JSONObject().apply { v.entries.forEach { (k, value) -> put(k, encodeValue(value)) } }
    }

    fun decodeStateMap(raw: Any?): Map<String, CirValue>? {
        val obj = raw as? JSONObject ?: return null
        val out = LinkedHashMap<String, CirValue>()
        val it = obj.keys()
        while (it.hasNext()) {
            val k = it.next()
            if (CirContract.isValidStateKey(k)) out[k] = decodeValue(obj.opt(k))
        }
        return out
    }
}
