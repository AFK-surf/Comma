package surf.comma.android.dynamicui

import android.graphics.Color
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import surf.comma.android.core.CoreApi
import surf.comma.android.core.CoreBytes
import surf.comma.android.core.TopicValue
import java.io.ByteArrayInputStream
import java.io.File
import java.net.InetAddress
import java.nio.ByteBuffer
import java.util.Base64

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class CirVmAndSecurityTest {
    private fun minimalCir(
        consts: JSONArray = JSONArray(),
        data: JSONObject = JSONObject(),
        state: JSONObject = JSONObject(),
        exprs: JSONArray = JSONArray(),
        handlers: JSONArray = JSONArray(),
        nodes: JSONArray = JSONArray().put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", "ok"))),
        root: Int = 0,
    ): JSONObject = JSONObject()
        .put("version", CirContract.VERSION)
        .put("format", CirContract.FORMAT)
        .put("summary", "test")
        .put("consts", consts)
        .put("data", data)
        .put("state", state)
        .put("exprs", exprs)
        .put("handlers", handlers)
        .put("nodes", nodes)
        .put("root", root)

    @Test
    fun `url allowlist permits https, signed cas ui path, and cas ref while rejecting unsafe inputs`() {
        assertTrue(CirContract.isSafeMediaSrc("https://cdn.example.com/logo.png"))
        assertTrue(CirContract.isSafeMediaSrc("/v1/comma/cas/ui/abc123/img.png"))
        assertTrue(CirContract.isSafeMediaSrc("cas:abc123_def/img.webp"))
        assertEquals("/v1/comma/cas/ui/abc123_def/img.webp", CirContract.toCasUiPath("cas:abc123_def/img.webp"))
        assertEquals("/v1/comma/cas/ui/abc123/img.png", CirContract.toCasUiPath("/v1/comma/cas/ui/abc123/img.png"))
        assertNull(CirContract.toCasUiPath("https://cdn.example.com/logo.png"))

        for (bad in listOf(
            "http://example.com/a.png",
            "javascript:alert(1)",
            "data:image/png;base64,AAAA",
            "file:///etc/passwd",
            "https://user:pass@example.com/a.png",
            "/v1/comma/cas/ui/../secret",
            "/v1/comma/cas/ui/%2e%2e/secret",
            "/v1/comma/cas/ui/a\\b",
            "cas:../evil",
            "cas:ab",
            "",
        )) {
            assertFalse("should reject $bad", CirContract.isSafeMediaSrc(bad))
        }
    }

    @Test
    fun `media loader reads CAS UI via files_read, blocks SSRF addresses, and rejects decompression bombs`() = runBlocking {
        val sample = byteArrayOf(1, 2, 3, 4)
        var capturedName: String? = null
        var capturedParams: JSONObject? = null
        val core = object : CoreApi {
            override suspend fun call(name: String, params: JSONObject): Any? {
                capturedName = name
                capturedParams = params
                return JSONObject().put("bytes", CoreBytes.json(sample))
            }
            override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> = emptyFlow()
        }
        val read = CirMediaLoader.readCasBytes(core, "/v1/comma/cas/ui/demo_asset.png")
        assertEquals("files.read", capturedName)
        assertEquals("ui-cas-media", capturedParams?.getString("source"))
        assertEquals("/v1/comma/cas/ui/demo_asset.png", capturedParams?.getString("path"))
        assertArrayEquals(sample, read)

        // SSRF private/loopback/link-local/CGNAT/ULA rejection
        for (ip in listOf(
            "127.0.0.1", "10.0.0.1", "172.16.0.1", "192.168.1.1", "169.254.169.254",
            "100.64.0.1", "0.0.0.0", "::1", "fc00::1", "fe80::1",
        )) {
            assertFalse("must block $ip", CirMediaLoader.isPublicAddress(InetAddress.getByName(ip)))
        }
        assertTrue(CirMediaLoader.isPublicAddress(InetAddress.getByName("93.184.216.34")))

        // Decompression bomb (> 8192 px PNG IHDR) must return null before pixel allocation
        val pngBomb = ByteBuffer.allocate(33).apply {
            put(byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A))
            putInt(13)
            put("IHDR".toByteArray(Charsets.US_ASCII))
            putInt(9000) // width > 8192
            putInt(9000) // height > 8192
            put(8); put(6); put(0); put(0); put(0)
            putInt(0)
        }.array()
        assertNull(CirMediaLoader.decodeBoundedBitmap(pngBomb, 320, 180))

        // Streaming byte cap rejects oversized streams without buffering unbounded bytes
        assertNull(CirMediaLoader.readBoundedStream(ByteArrayInputStream(ByteArray(1025)), 1024))
        assertNotNull(CirMediaLoader.readBoundedStream(ByteArrayInputStream(ByteArray(1024)), 1024))
    }

    @Test
    fun `static validator fails closed on cycles, depth over 8, int32 overflow, viewBox over 4096, and malformed orphans`() {
        // Cyclic node graph
        val cyclicNodes = JSONArray()
            .put(JSONObject().put("type", "Stack").put("children", JSONArray().put(1)))
            .put(JSONObject().put("type", "Stack").put("children", JSONArray().put(0)))
        assertTrue(CirContract.validateAndParse(minimalCir(nodes = cyclicNodes)) is CirContract.ValidationResult.Invalid)

        // Deep prop nesting > 8 MUST fail closed
        var deep: JSONObject = JSONObject().put("\$expr", 999)
        repeat(10) { deep = JSONObject().put("nested", deep) }
        val deepNodes = JSONArray().put(JSONObject().put("type", "Text").put("props", deep))
        assertTrue(CirContract.validateAndParse(minimalCir(nodes = deepNodes)) is CirContract.ValidationResult.Invalid)

        // Int32 overflow in root index rejected
        val bigRoot = minimalCir().put("root", 9007199254740991.0)
        assertTrue(CirContract.validateAndParse(bigRoot) is CirContract.ValidationResult.Invalid)

        // viewBox > 4096 rejected
        assertNull(CirContract.parseViewBox("0 0 5000 100"))
        assertNotNull(CirContract.parseViewBox("0 0 4096 4096"))

        // Malformed orphan node in nodes table rejected cleanly
        val orphanNodes = JSONArray()
            .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", "ok")))
            .put(JSONObject().put("type", "UnknownEvilNode"))
        assertTrue(CirContract.validateAndParse(minimalCir(nodes = orphanNodes)) is CirContract.ValidationResult.Invalid)

        // Non-integer array index returns null in CirVm
        val payload = (CirContract.validateAndParse(
            minimalCir(consts = JSONArray().put(JSONArray().put("a").put("b")))
        ) as CirContract.ValidationResult.Ok).payload
        val res = CirVm.evalExpr(payload, JSONArray().put("get").put(JSONArray().put("const").put(0)).put(1.5), CirVm.Env())
        assertEquals(CirValue.Null, res.value)
    }

    @Test
    fun `all 27 contract VIEW_ICONS resolve to native vector drawables`() {
        assertEquals(27, CirIcons.allNames.size)
        for (name in CirIcons.allNames) {
            assertNotNull("icon $name must resolve", CirIcons.drawable(name, Color.BLACK))
        }
    }

    @Test
    fun `all conformance vectors (exprVectors, handlerVectors, v5ToCirVectors) pass byte-for-byte`() {
        val candidates = listOf(
            File("../../../packages/chat-contract/src/dynamic-ui/conformance/cir-v1-vectors.json"),
            File("../../packages/chat-contract/src/dynamic-ui/conformance/cir-v1-vectors.json"),
            File("clients/packages/chat-contract/src/dynamic-ui/conformance/cir-v1-vectors.json"),
        )
        val file = candidates.firstOrNull { it.isFile }
        assertNotNull("conformance vector file should exist", file)
        val root = JSONObject(file!!.readText())
        val nowMs = root.getLong("nowMs")

        // 1) exprVectors
        val exprVectors = root.getJSONArray("exprVectors")
        assertTrue(exprVectors.length() > 50)
        for (i in 0 until exprVectors.length()) {
            val vec = exprVectors.getJSONObject(i)
            val id = vec.getString("id")
            val payloadJson = minimalCir(
                consts = vec.optJSONArray("consts") ?: JSONArray(),
                data = vec.optJSONObject("data") ?: JSONObject(),
                exprs = vec.optJSONArray("exprs") ?: JSONArray(),
            )
            val payload = (CirContract.validateAndParse(payloadJson) as CirContract.ValidationResult.Ok).payload
            val env = CirVm.Env(
                size = parseSize(vec.optString("size", "chat")),
                nowMs = vec.optLong("now", nowMs),
                state = CirJson.decodeStateMap(vec.optJSONObject("state")) ?: emptyMap(),
                item = CirJson.decodeValue(vec.opt("item")),
                index = vec.optInt("index", 0),
                eventValue = CirJson.decodeValue(vec.opt("eventValue")),
            )
            val target = if (vec.has("exprId")) vec.getInt("exprId") else vec.opt("expr")
            val maxFuel = vec.optInt("maxFuel", CirContract.MAX_FUEL)
            val res = CirVm.evalExpr(payload, target, env, maxFuel)
            if (vec.optBoolean("expectExhausted", false)) {
                assertTrue("vector $id expected exhausted", res.exhausted)
            } else {
                assertFalse("vector $id should not exhaust fuel", res.exhausted)
                val expected = CirJson.decodeValue(vec.opt("expect"))
                assertTrue("vector $id: expected $expected, got ${res.value}", CirVm.deepEqual(expected, res.value))
            }
        }

        // 2) handlerVectors
        val handlerVectors = root.getJSONArray("handlerVectors")
        assertTrue(handlerVectors.length() >= 5)
        for (i in 0 until handlerVectors.length()) {
            val vec = handlerVectors.getJSONObject(i)
            val id = vec.getString("id")
            val payloadJson = minimalCir(
                consts = vec.optJSONArray("consts") ?: JSONArray(),
                exprs = vec.optJSONArray("exprs") ?: JSONArray(),
                handlers = JSONArray().put(vec.getJSONArray("handler")),
            )
            val payload = (CirContract.validateAndParse(payloadJson) as CirContract.ValidationResult.Ok).payload
            val initState = CirJson.decodeStateMap(vec.optJSONObject("state")) ?: emptyMap()
            val out = CirVm.runHandler(payload, 0, CirVm.Env(nowMs = nowMs, state = initState))
            assertEquals("handler $id stateChanged", vec.getBoolean("expectChanged"), out.stateChanged)
            val expState = CirJson.decodeStateMap(vec.optJSONObject("expectState")) ?: emptyMap()
            assertEquals("handler $id state", expState, out.nextState)
            if (vec.has("expectCopied")) assertEquals("handler $id copied", vec.getString("expectCopied"), out.copied)
            if (vec.has("expectRequest")) assertEquals("handler $id request", vec.getString("expectRequest"), out.request)
        }

        // 3) v5ToCirVectors
        val v5Vectors = root.getJSONArray("v5ToCirVectors")
        assertTrue(v5Vectors.length() >= 1)
        for (i in 0 until v5Vectors.length()) {
            val vec = v5Vectors.getJSONObject(i)
            val cir = V5ToCir.normalize(vec.getJSONObject("v5"))
            assertNotNull("v5 vector ${vec.getString("id")} should convert", cir)
            val rootNode = cir!!.nodes[cir.root]
            assertEquals(vec.getString("expectRootType"), rootNode.type)
            val state0 = CirVm.initState(cir)
            val env = CirVm.Env(size = parseSize(vec.optString("size", "large")), nowMs = nowMs, state = state0)
            val textNode = cir.nodes.first { it.type == "Text" }
            assertEquals(vec.getBoolean("expectWhenTrue"), CirVm.toBool(CirVm.evalExpr(cir, textNode.whenExpr, env).value))
            val textExpr = textNode.props.getJSONObject("text").getInt("\$expr")
            assertEquals(vec.getString("expectTotalText"), CirVm.toStr(CirVm.evalExpr(cir, textExpr, env).value))
            val btnNode = cir.nodes.first { it.type == "Button" }
            val after = CirVm.runHandler(cir, btnNode.onPress!!, env)
            assertEquals(CirValue.Num(vec.getDouble("expectDaysAfterInc")), after.nextState["days"])
        }
    }

    @Test
    fun `legacy v5 size when-branches align with Web across all 5 sizes including negation`() {
        val v5 = JSONObject()
            .put("version", 5)
            .put("summary", "Legacy sizes")
            .put(
                "view",
                JSONObject()
                    .put("type", "surface")
                    .put("title", "Weather")
                    .put(
                        "children",
                        JSONArray()
                            .put(JSONObject().put("type", "text").put("text", "Compact").put("when", "\$size=regular"))
                            .put(JSONObject().put("type", "text").put("text", "NotRegular").put("when", "\$size!=regular"))
                            .put(JSONObject().put("type", "text").put("text", "Full").put("when", "\$size=large"))
                    )
            )
        val cir = V5ToCir.normalize(v5)!!
        val compactWhen = cir.nodes.first { it.type == "Text" && it.props.optString("text") == "Compact" }.whenExpr
        val notRegWhen = cir.nodes.first { it.type == "Text" && it.props.optString("text") == "NotRegular" }.whenExpr
        val fullWhen = cir.nodes.first { it.type == "Text" && it.props.optString("text") == "Full" }.whenExpr
        // regular aliases strictly to small (matches Web v5ToCir.ts:100)
        assertTrue(CirVm.toBool(CirVm.evalExpr(cir, compactWhen, CirVm.Env(size = CirSize.SMALL)).value))
        assertFalse(CirVm.toBool(CirVm.evalExpr(cir, compactWhen, CirVm.Env(size = CirSize.MEDIUM)).value))
        assertFalse(CirVm.toBool(CirVm.evalExpr(cir, compactWhen, CirVm.Env(size = CirSize.LARGE)).value))
        assertFalse(CirVm.toBool(CirVm.evalExpr(cir, compactWhen, CirVm.Env(size = CirSize.CHAT)).value))
        assertFalse(CirVm.toBool(CirVm.evalExpr(cir, compactWhen, CirVm.Env(size = CirSize.EXPANDED)).value))
        // != regular is false only on small, true on medium/large/chat/expanded
        assertFalse(CirVm.toBool(CirVm.evalExpr(cir, notRegWhen, CirVm.Env(size = CirSize.SMALL)).value))
        assertTrue(CirVm.toBool(CirVm.evalExpr(cir, notRegWhen, CirVm.Env(size = CirSize.MEDIUM)).value))
        assertTrue(CirVm.toBool(CirVm.evalExpr(cir, notRegWhen, CirVm.Env(size = CirSize.CHAT)).value))
        // $size=large matches strictly large
        assertTrue(CirVm.toBool(CirVm.evalExpr(cir, fullWhen, CirVm.Env(size = CirSize.LARGE)).value))
        assertFalse(CirVm.toBool(CirVm.evalExpr(cir, fullWhen, CirVm.Env(size = CirSize.CHAT)).value))
        assertFalse(CirVm.toBool(CirVm.evalExpr(cir, fullWhen, CirVm.Env(size = CirSize.EXPANDED)).value))
    }

    @Test
    fun `semantic deduplication and table pagination drop-header-first rules match contract`() {
        assertTrue(CirTheme.isRedundantStatusMark("git-merge", "done"))
        assertTrue(CirTheme.isRedundantStatusBadge("Merged", "git-merge", "done"))
        assertFalse(CirTheme.isRedundantStatusBadge("Blocked", null, "waiting"))
        assertFalse(CirTheme.isRedundantStatusBadge("Review", null, "waiting"))
        assertTrue(CirTheme.isRedundantBrandSource("github", "GitHub"))

        val rowHeights = List(6) { 40 }
        assertTrue(CirTheme.shouldHideTableHeader(CirSize.LARGE, rowHeights, headH = 26, availH = 88, paginatorH = 28))
        assertFalse(CirTheme.shouldHideTableHeader(CirSize.LARGE, rowHeights, headH = 26, availH = 200, paginatorH = 28))

        val pages = CirTheme.computeHeightPages(rowHeights, availH = 120, paginatorH = 28)
        assertEquals(3, pages.size)
        assertEquals(0..1, pages[0])
        assertEquals(2..3, pages[1])
        assertEquals(4..5, pages[2])
    }

    @Test
    fun `v5 refresh action compiles to CIR refresh op and sets outcome refresh`() {
        val v5 = JSONObject()
            .put("version", 5)
            .put("summary", "GitHub starter")
            .put(
                "view",
                JSONObject()
                    .put("type", "surface")
                    .put("title", "GitHub")
                    .put(
                        "children",
                        JSONArray().put(
                            JSONObject()
                                .put("type", "button")
                                .put("label", "Update now")
                                .put("action", JSONObject().put("refresh", true))
                        )
                    )
            )
        val cir = V5ToCir.normalize(v5)!!
        val btn = cir.nodes.first { it.type == "Button" }
        val out = CirVm.runHandler(cir, btn.onPress!!, CirVm.Env(size = CirSize.LARGE))
        assertTrue(out.refresh)
        assertFalse(out.stateChanged)
        assertEquals(null, out.request)
    }

    private fun parseSize(raw: String): CirSize = when (raw) {
        "small", "regular" -> CirSize.SMALL
        "medium" -> CirSize.MEDIUM
        "large" -> CirSize.LARGE
        "expanded" -> CirSize.EXPANDED
        else -> CirSize.CHAT
    }
}
