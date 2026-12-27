package surf.comma.android.dynamicui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.Shader
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.math.ceil

/**
 * The hidden runtime behind [DynamicUiPictures]: a WebView under the activity's own views, which cover it. Nothing the
 * widget says while it is drawn has an effect: only its height, and that it settled or failed, are read.
 */
internal class DynamicUiWebPainter : DynamicUiPainter {
    private var activity: ComponentActivity? = null
    private var host: DynamicUiWebHost? = null
    private var heightDp = 0.0
    private var settled = CompletableDeferred<Boolean>()
    private var painted = CompletableDeferred<Boolean>()
    private val handler = Handler(Looper.getMainLooper())
    private val release = Runnable { discard() }

    override suspend fun draw(activity: ComponentActivity, model: DynamicUiModel, key: DynamicUiPictureKey): DynamicUiPicture? {
        handler.removeCallbacks(release)
        if (this.activity !== activity || host?.alive == false) discard()
        val density = activity.resources.displayMetrics.density
        val limit = (DynamicUiPictures.MAX_HEIGHT_DP * density).toInt()
        heightDp = 0.0
        settled = CompletableDeferred()
        painted = CompletableDeferred()
        val runtime = host ?: runCatching { DynamicUiWebHost(activity, ::receive) }.getOrNull() ?: return null
        host = runtime
        this.activity = activity
        val web = runtime.webView
        if (web.parent == null) {
            web.isFocusable = false
            web.isVerticalScrollBarEnabled = false
            web.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            activity.findViewById<ViewGroup>(android.R.id.content).addView(web, 0, FrameLayout.LayoutParams(key.widthPx, limit))
        } else {
            web.layoutParams = web.layoutParams.apply { width = key.widthPx; height = limit }
        }
        // The page is laid out at the card's width before it loads.
        web.measure(View.MeasureSpec.makeMeasureSpec(key.widthPx, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(limit, View.MeasureSpec.EXACTLY))
        web.layout(0, 0, key.widthPx, limit)
        runtime.start(DynamicUiLook.initialization(activity, model, key.dark).put("picture", true))
        val drawn = withTimeoutOrNull(DRAW_MS) { settled.await() && painted(web).await() } == true
        if (!drawn || heightDp <= 0) {
            discard()
            return null
        }
        val whole = ceil(heightDp * density).toInt()
        val bitmap = try {
            Bitmap.createBitmap(key.widthPx, whole.coerceAtMost(limit), Bitmap.Config.ARGB_8888)
        } catch (_: OutOfMemoryError) {
            discard()
            return null
        }
        bitmap.density = activity.resources.displayMetrics.densityDpi
        val canvas = Canvas(bitmap)
        web.draw(canvas)
        if (whole > limit) fade(canvas, FADE_DP * density)
        runtime.end()
        bitmap.prepareToDraw()
        return DynamicUiPicture(bitmap)
    }

    /** Lets the WebView go once no card has needed it for a while. */
    override fun rest() {
        handler.removeCallbacks(release)
        handler.postDelayed(release, REST_MS)
    }

    /** The page is going away: the drawing under way in it ends, and nothing holds the page. */
    override fun leave(activity: ComponentActivity) {
        if (this.activity === activity) discard()
    }

    /** Done once what the page holds now is what the WebView draws, or the WebView is gone. */
    private fun painted(web: WebView): CompletableDeferred<Boolean> = painted.also { done ->
        web.postVisualStateCallback(0, object : WebView.VisualStateCallback() {
            override fun onComplete(requestId: Long) {
                done.complete(true)
            }
        })
    }

    private fun receive(frame: DynamicUiFrame) {
        when (frame) {
            is DynamicUiFrame.Failed -> discard()
            is DynamicUiFrame.Event -> when (val event = frame.event) {
                is DynamicUiEvent.Height -> heightDp = event.value
                DynamicUiEvent.Settled -> settled.complete(true)
                is DynamicUiEvent.Error -> settled.complete(false)
                else -> Unit
            }
            DynamicUiFrame.Connected, DynamicUiFrame.Started -> Unit
        }
    }

    private fun discard() {
        handler.removeCallbacks(release)
        settled.complete(false)
        painted.complete(false)
        host?.let { (it.webView.parent as? ViewGroup)?.removeView(it.webView) }
        host?.stop()
        host = null
        activity = null
    }

    /** A card longer than its picture fades at the cut, so it does not read as finished. */
    private fun fade(canvas: Canvas, heightPx: Float) {
        val bottom = canvas.height.toFloat()
        canvas.drawRect(0f, bottom - heightPx, canvas.width.toFloat(), bottom, Paint().apply {
            shader = LinearGradient(0f, bottom - heightPx, 0f, bottom, Color.TRANSPARENT, Color.BLACK, Shader.TileMode.CLAMP)
            xfermode = PorterDuffXfermode(PorterDuff.Mode.DST_OUT)
        })
    }

    private companion object {
        const val FADE_DP = 96
        const val DRAW_MS = 15_000L
        const val REST_MS = 20_000L
    }
}
