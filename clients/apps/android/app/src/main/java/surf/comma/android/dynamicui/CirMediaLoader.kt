package surf.comma.android.dynamicui

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.LruCache
import android.widget.ImageView
import androidx.annotation.VisibleForTesting
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Dns
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import org.json.JSONObject
import surf.comma.android.auth.AuthGraph
import surf.comma.android.core.CoreApi
import surf.comma.android.core.CoreBytes
import surf.comma.android.ui.Background
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Authenticated media loader for CIR `<Media>`, `<Faces>`, and `<Surface icon="https://...">`.
 *
 * Security & resource invariants:
 * - Signed CAS UI paths (`/v1/comma/cas/ui/...`) and `cas:` refs are read strictly through
 *   `@comma/core`'s authenticated `files.read` (`{ source: "ui-cas-media", path }`) + [CoreBytes.read],
 *   never via `downloads.start` or unauthenticated HTTP.
 * - Public `https://` URLs passing [CirContract.isSafeHttpsUrl] use a credential-free OkHttp client
 *   with automatic redirects disabled, manual <= 3 redirect hops (each re-validated), custom [Dns]
 *   rejecting loopback/private/link-local/multicast/CGNAT/ULA addresses, and streaming 4 MiB cap.
 * - Bitmap decoding runs `inJustDecodeBounds` first, rejects dimensions > 8192 px, and computes
 *   `inSampleSize` against target pixels to prevent decompression-bomb OOMs.
 * - Results are cached in a byte-bounded [LruCache] and bound only when `target.tag == loadKey`.
 */
object CirMediaLoader {
    const val MAX_MEDIA_BYTES = 4 * 1024 * 1024
    const val MAX_IMAGE_DIM_PX = 8192
    private const val MAX_REDIRECTS = 3
    private const val CACHE_BYTES = 8 * 1024 * 1024

    fun interface Override {
        fun load(src: String, widthPx: Int, heightPx: Int): Bitmap?
    }

    @Volatile
    private var testOverride: Override? = null

    @Volatile
    private var coreOverride: CoreApi? = null

    @Volatile
    private var cacheOwner: String? = null

    private val bitmapCache = object : LruCache<String, Bitmap>(CACHE_BYTES) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount.coerceAtLeast(1)
    }

    @VisibleForTesting
    fun installOverride(override: Override?) {
        testOverride = override
        bitmapCache.evictAll()
    }

    @VisibleForTesting
    fun installCoreOverride(core: CoreApi?) {
        coreOverride = core
        bitmapCache.evictAll()
    }

    fun clearAccountCache(activeAccountId: String?) {
        synchronized(bitmapCache) {
            if (cacheOwner != activeAccountId) {
                bitmapCache.evictAll()
                cacheOwner = activeAccountId
            }
        }
    }

    private val safeDns = object : Dns {
        override fun lookup(hostname: String): List<InetAddress> {
            val resolved = Dns.SYSTEM.lookup(hostname)
            val safe = resolved.filter(::isPublicAddress)
            if (safe.isEmpty()) throw UnknownHostException("Blocked non-public address for $hostname")
            return safe
        }
    }

    private val publicHttp by lazy {
        OkHttpClient.Builder()
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .followRedirects(false)
            .followSslRedirects(false)
            .dns(safeDns)
            .build()
    }

    fun bind(
        context: Context,
        scope: CoroutineScope,
        target: ImageView,
        src: String,
        widthPx: Int,
        heightPx: Int,
        accountId: String? = null,
        onLoaded: (() -> Unit)? = null,
    ): Job? {
        if (!CirContract.isSafeMediaSrc(src)) return null
        val reqW = widthPx.coerceIn(32, 1440)
        val reqH = heightPx.coerceIn(32, 1440)
        val loadKey = "${accountId.orEmpty()}|$src|${reqW}x$reqH"
        target.tag = loadKey

        val override = testOverride
        if (override != null) {
            val bmp = override.load(src, reqW, reqH)
            if (bmp != null && target.tag == loadKey) {
                target.setImageBitmap(bmp)
                onLoaded?.invoke()
            }
            return null
        }

        synchronized(bitmapCache) { bitmapCache.get(loadKey) }?.let { cached ->
            if (target.tag == loadKey) {
                target.setImageBitmap(cached)
                onLoaded?.invoke()
            }
            return null
        }

        return scope.launch(Dispatchers.Main.immediate) {
            val bmp = loadBitmap(context, src, reqW, reqH) ?: return@launch
            synchronized(bitmapCache) { bitmapCache.put(loadKey, bmp) }
            if (target.tag == loadKey) {
                target.setImageBitmap(bmp)
                onLoaded?.invoke()
            }
        }
    }

    internal suspend fun loadBitmap(context: Context, src: String, widthPx: Int, heightPx: Int): Bitmap? {
        val casPath = CirContract.toCasUiPath(src)
        if (casPath != null) {
            val core = coreOverride ?: AuthGraph.core(context) ?: return null
            val bytes = readCasBytes(core, casPath) ?: return null
            return withContext(Dispatchers.Default) { decodeBoundedBitmap(bytes, widthPx, heightPx) }
        }
        if (src.startsWith("https://") && CirContract.isSafeHttpsUrl(src)) {
            val bytes = fetchPublicHttpsBytes(src) ?: return null
            return withContext(Dispatchers.Default) { decodeBoundedBitmap(bytes, widthPx, heightPx) }
        }
        return null
    }

    internal suspend fun readCasBytes(core: CoreApi, casPath: String): ByteArray? = runCatching {
        val params = JSONObject().put("source", "ui-cas-media").put("path", casPath)
        val answer = core.call("files.read", params) as? JSONObject ?: return null
        val bytes = CoreBytes.read(answer.opt("bytes")) ?: return null
        if (bytes.isEmpty() || bytes.size > MAX_MEDIA_BYTES) null else bytes
    }.getOrElse { err ->
        if (err is CancellationException) throw err
        null
    }

    internal sealed class FetchOutcome {
        class Redirect(val location: String) : FetchOutcome()
        class Bytes(val data: ByteArray) : FetchOutcome()
        object Failed : FetchOutcome()
    }

    internal suspend fun fetchPublicHttpsBytes(initialUrl: String): ByteArray? = withContext(Background.files) {
        var currentUrl = initialUrl
        for (hop in 0..MAX_REDIRECTS) {
            if (!CirContract.isSafeHttpsUrl(currentUrl)) return@withContext null
            val parsed = currentUrl.toHttpUrlOrNull() ?: return@withContext null
            val req = Request.Builder().url(parsed).get().build()
            val call = publicHttp.newCall(req)
            when (val outcome = awaitCallAndReadBody(call, MAX_MEDIA_BYTES)) {
                is FetchOutcome.Redirect -> {
                    if (hop == MAX_REDIRECTS) return@withContext null
                    currentUrl = parsed.resolve(outcome.location)?.toString() ?: return@withContext null
                }
                is FetchOutcome.Bytes -> return@withContext outcome.data
                FetchOutcome.Failed -> return@withContext null
            }
        }
        null
    }

    /** Keeps [invokeOnCancellation] armed through BOTH response headers AND body stream reading. */
    internal suspend fun awaitCallAndReadBody(call: Call, maxBytes: Int): FetchOutcome =
        suspendCancellableCoroutine { cont ->
            val activeResponse = java.util.concurrent.atomic.AtomicReference<Response?>(null)
            cont.invokeOnCancellation {
                call.cancel()
                runCatching { activeResponse.getAndSet(null)?.close() }
            }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (cont.isActive) cont.resume(FetchOutcome.Failed) {}
                }

                override fun onResponse(call: Call, response: Response) {
                    activeResponse.set(response)
                    if (!cont.isActive) {
                        activeResponse.getAndSet(null)?.close()
                        return
                    }
                    try {
                        val result = response.use { resp ->
                            if (resp.code in setOf(301, 302, 303, 307, 308)) {
                                val loc = resp.header("Location")
                                if (loc != null) FetchOutcome.Redirect(loc) else FetchOutcome.Failed
                            } else if (!resp.isSuccessful) {
                                FetchOutcome.Failed
                            } else {
                                val contentLength = resp.body?.contentLength() ?: -1L
                                if (contentLength > maxBytes) {
                                    FetchOutcome.Failed
                                } else {
                                    val stream = resp.body?.byteStream()
                                    val bytes = if (stream != null) readBoundedStream(stream, maxBytes) else null
                                    if (bytes != null) FetchOutcome.Bytes(bytes) else FetchOutcome.Failed
                                }
                            }
                        }
                        if (cont.isActive) cont.resume(result) {}
                    } catch (_: IOException) {
                        if (cont.isActive) cont.resume(FetchOutcome.Failed) {}
                    } finally {
                        activeResponse.set(null)
                    }
                }
            })
        }

    internal fun readBoundedStream(stream: java.io.InputStream, maxBytes: Int): ByteArray? {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        var total = 0
        while (true) {
            val read = stream.read(buf)
            if (read <= 0) break
            total += read
            if (total > maxBytes) return null
            out.write(buf, 0, read)
        }
        return out.toByteArray().takeIf { it.isNotEmpty() }
    }

    /** Decodes image bytes after checking header bounds (rejects > 8192 px) and downsampling to target size. */
    internal fun decodeBoundedBitmap(bytes: ByteArray, targetW: Int, targetH: Int): Bitmap? {
        if (bytes.isEmpty() || bytes.size > MAX_MEDIA_BYTES) return null
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        try {
            // inJustDecodeBounds = true returns null even on success; only catch decode exceptions.
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        } catch (_: Throwable) {
            return null
        }
        val w = bounds.outWidth
        val h = bounds.outHeight
        if (w !in 1..MAX_IMAGE_DIM_PX || h !in 1..MAX_IMAGE_DIM_PX) return null
        var sample = 1
        val reqW = targetW.coerceAtLeast(32)
        val reqH = targetH.coerceAtLeast(32)
        while ((w / (sample * 2)) >= reqW && (h / (sample * 2)) >= reqH) {
            sample *= 2
        }
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        return runCatching { BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts) }.getOrNull()
    }

    /** Rejects loopback, private, link-local, site-local, multicast, unspecified, CGNAT, and IPv6 ULA addresses. */
    internal fun isPublicAddress(addr: InetAddress): Boolean {
        if (addr.isAnyLocalAddress || addr.isLoopbackAddress || addr.isLinkLocalAddress ||
            addr.isSiteLocalAddress || addr.isMulticastAddress
        ) return false
        val raw = addr.address
        if (addr is Inet4Address && raw.size == 4) {
            val b0 = raw[0].toInt() and 0xFF
            val b1 = raw[1].toInt() and 0xFF
            if (b0 == 0 || b0 == 10 || b0 == 127) return false
            if (b0 == 100 && b1 in 64..127) return false // CGNAT 100.64.0.0/10
            if (b0 == 169 && b1 == 254) return false // Link-local
            if (b0 == 172 && b1 in 16..31) return false // RFC1918
            if (b0 == 192 && b1 == 168) return false // RFC1918
            if (b0 == 198 && (b1 == 18 || b1 == 19)) return false // Benchmark
            if (b0 >= 224) return false // Multicast / reserved
        }
        if (addr is Inet6Address && raw.size == 16) {
            val b0 = raw[0].toInt() and 0xFF
            if ((b0 and 0xFE) == 0xFC) return false // ULA fc00::/7
            // IPv4-mapped IPv6 ::ffff:a.b.c.d
            val isV4Mapped = (0..9).all { raw[it] == 0.toByte() } && raw[10] == 0xFF.toByte() && raw[11] == 0xFF.toByte()
            if (isV4Mapped) {
                val v4 = InetAddress.getByAddress(raw.copyOfRange(12, 16))
                return isPublicAddress(v4)
            }
        }
        return true
    }
}
