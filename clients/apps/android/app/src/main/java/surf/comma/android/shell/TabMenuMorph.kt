package surf.comma.android.shell

import surf.comma.android.ui.theme.DesignMotion
import kotlin.math.E
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * The tab bar's glass on its way to the menu and back, as the iOS app's. One spring drives the glass's height and
 * everything else is read off that height ([progress]), so what the glass shows always matches its size, and a close
 * during the opening turns the same spring round from where it is, at the speed it has. A second spring pinches the
 * glass along the bar: struck as the menu opens or closes, it draws the bar in at once and lets it out smoothly, never
 * past its full length. Lengths are in dp.
 */
internal class TabMenuMorph {
    /** The glass's height now: the bar's at rest, the menu's when open. */
    var height = 0f
        private set
    private var velocity = 0f
    private var target = 0f
    private var stiffness = 0f
    private var damping = 0f
    /** How much shorter along the bar the glass is now, as a share of the bar's length. */
    var pinch = 0f
        private set
    private var pinchVelocity = 0f
    private var pinchStiffness = 0f
    private var pinchDamping = 0f
    var running = false
        private set

    /** Puts the glass at [height] with nothing moving. */
    fun rest(height: Float) {
        this.height = height
        target = height
        velocity = 0f
        pinch = 0f
        pinchVelocity = 0f
        running = false
    }

    /** Grows to [height], the menu's. */
    fun open(height: Float) {
        // A strike on a spring at rest peaks at its velocity over (omega e): this one at PINCH_OPEN of the bar.
        val omega = strike(DesignMotion.tabMenuPinchOpen)
        pinchVelocity = PINCH_OPEN * omega * E.toFloat()
        start(height, DesignMotion.tabMenuOpen)
    }

    /** Folds back to [height], the bar's. A glass still drawn in from its opening is not struck twice as hard. */
    fun close(height: Float) {
        val omega = strike(DesignMotion.tabMenuPinchClose)
        val headroom = max(0f, 1f - pinch / PINCH_CLOSE)
        pinchVelocity = max(pinchVelocity, PINCH_CLOSE * omega * E.toFloat() * headroom)
        start(height, DesignMotion.tabMenuClose)
    }

    private fun strike(token: DesignMotion.SpringToken): Float {
        val omega = sqrt(token.stiffness)
        pinchStiffness = token.stiffness
        pinchDamping = 2f * token.dampingRatio * omega
        return omega
    }

    private fun start(to: Float, token: DesignMotion.SpringToken) {
        target = to
        stiffness = token.stiffness
        damping = 2f * token.dampingRatio * sqrt(token.stiffness)
        running = true
    }

    /** Steps both springs by [seconds]; true once both have settled, and then [running] is over. */
    fun step(seconds: Float): Boolean {
        var remaining = min(max(seconds, 0f), MAX_STEP)
        while (remaining > 0f) {
            val dt = min(STEP, remaining)
            velocity += (-stiffness * (height - target) - damping * velocity) * dt
            height += velocity * dt
            if (pinchStiffness > 0f) {
                pinchVelocity += (-pinchStiffness * pinch - pinchDamping * pinchVelocity) * dt
                pinch += pinchVelocity * dt
            }
            remaining -= dt
        }
        // Settled within a small part of a pixel: what is left is dropped in one step, which must not show.
        val heightSettled = abs(height - target) < HEIGHT_REST && abs(velocity) < HEIGHT_REST * 10f
        val pinchSettled = abs(pinch) < PINCH_REST && abs(pinchVelocity) < PINCH_REST * 10f
        if (heightSettled) {
            height = target
            velocity = 0f
        }
        if (pinchSettled) {
            pinch = 0f
            pinchVelocity = 0f
        }
        if (heightSettled && pinchSettled) running = false
        return !running
    }

    /** Goes to where it was heading at once, as with the system's animations off. */
    fun finish() {
        height = target
        velocity = 0f
        pinch = 0f
        pinchVelocity = 0f
        running = false
    }

    /** How far the glass has grown from a bar [thickness] high to a menu [menuHeight] high, 0 to 1. */
    fun progress(thickness: Float, menuHeight: Float): Float {
        val span = menuHeight - thickness
        return if (span > 0f) ((height - thickness) / span).coerceIn(0f, 1f) else 0f
    }

    /** The glass's length along the bar as a share of the bar's. */
    val majorScale: Float get() = 1f - max(pinch, 0f)

    companion object {
        /** How much shorter the glass is at the peak of its pinch, opening and closing. */
        const val PINCH_OPEN = 0.20f
        const val PINCH_CLOSE = 0.18f
        private const val STEP = 1f / 480f
        private const val MAX_STEP = 0.05f
        /** How near their ends the height, in dp, and the pinch, as a share of the bar, count as there. */
        private const val HEIGHT_REST = 0.03f
        private const val PINCH_REST = 0.0001f

        /**
         * How the two contents cross as the glass grows, by how far it has grown: the tab row leaves over the first
         * 60 % and the rows arrive from 20 %, so the glass is never empty.
         */
        fun tabsOpacity(progress: Float): Float = 1f - smoothstep(0f, 0.6f, progress)
        fun rowsOpacity(progress: Float): Float = smoothstep(0.2f, 0.9f, progress)
    }
}
