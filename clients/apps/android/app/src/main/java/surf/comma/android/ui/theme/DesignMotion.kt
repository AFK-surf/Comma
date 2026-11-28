package surf.comma.android.ui.theme

import android.animation.ValueAnimator
import android.view.animation.PathInterpolator
import androidx.dynamicanimation.animation.SpringForce

/** Springs for geometry; timings and curves for opacity, color and streaming text. */
object DesignMotion {
    data class SpringToken(val stiffness: Float, val dampingRatio: Float) {
        init {
            require(stiffness.isFinite() && stiffness > 0f)
            require(dampingRatio.isFinite() && dampingRatio >= 0f)
        }

        /** Forces are mutable, so each animation gets its own instance. */
        fun createForce(finalPosition: Float): SpringForce {
            require(finalPosition.isFinite())
            return SpringForce(finalPosition).setStiffness(stiffness).setDampingRatio(dampingRatio)
        }

        /**
         * How far a unit-mass spring released at rest from 0 has moved towards 1 after [seconds],
         * for motion driven by a shared clock rather than a [SpringForce]. May pass 1 when the
         * spring is underdamped; callers do not clamp it.
         */
        fun progressAt(seconds: Float): Float {
            if (seconds <= 0f) return 0f
            val omega = kotlin.math.sqrt(stiffness.toDouble())
            val zeta = dampingRatio.toDouble()
            val t = seconds.toDouble()
            val decay = kotlin.math.exp(-zeta * omega * t)
            val value = when {
                zeta < 1.0 -> {
                    val damped = omega * kotlin.math.sqrt(1 - zeta * zeta)
                    1 - decay * (kotlin.math.cos(damped * t) + zeta * omega / damped * kotlin.math.sin(damped * t))
                }
                zeta == 1.0 -> 1 - decay * (1 + omega * t)
                else -> {
                    val root = omega * kotlin.math.sqrt(zeta * zeta - 1)
                    val fast = -zeta * omega - root
                    val slow = -zeta * omega + root
                    1 - (fast * kotlin.math.exp(slow * t) - slow * kotlin.math.exp(fast * t)) / (fast - slow)
                }
            }
            return value.toFloat()
        }

        companion object {
            /** A spring given as the other clients give theirs: its response in seconds and its damping ratio. */
            fun response(seconds: Float, dampingRatio: Float): SpringToken {
                val omega = 2.0 * Math.PI / seconds
                return SpringToken((omega * omega).toFloat(), dampingRatio)
            }
        }
    }

    val springSpatial = SpringToken(275f, 0.90f)
    val springSize = SpringToken(273f, 0.96f)
    val springWidth = SpringToken(341f, 0.86f)
    val springFlight = SpringToken(204f, 0.99f)
    val springEnter = SpringToken(200f, 0.80f)
    /** The call page folding into its card at the top and back, one progress for every part. */
    val springCall = SpringToken(500f, 0.85f)
    /** The router chat coming out of its circle: one spring for every part of the shape. */
    val zoomOpen = SpringToken(357f, 1.00f)
    /** The router chat going back into its circle from a button, back or another program close. */
    val zoomClose = SpringToken(339f, 0.92f)
    /** A pull or back gesture let go short of closing: the chat goes back to its full size. */
    val zoomSpringBack = SpringToken(576f, 0.96f)
    /** A pull or back gesture let go to close: the shape's centre flies back to the circle. */
    val zoomReleaseMove = SpringToken(182f, 0.81f)
    /** A pull or back gesture let go to close: the shape's scale. */
    val zoomReleaseScale = SpringToken(210f, 0.80f)
    /** A pull or back gesture let go to close: its proportions, corners and crossfade. */
    val zoomReleaseShape = SpringToken(240f, 0.99f)
    /** The tab bar's glass growing into its menu, and folding back into the bar. */
    val tabMenuOpen = SpringToken.response(0.35f, 0.72f)
    val tabMenuClose = SpringToken.response(0.28f, 0.94f)
    /** The pinch along the bar that goes with each: struck, never driven, so it only draws in and lets out. */
    val tabMenuPinchOpen = SpringToken.response(0.50f, 1.00f)
    val tabMenuPinchClose = SpringToken.response(0.36f, 1.00f)
    /** A menu row rising into its place as the menu opens. */
    val tabMenuRow = SpringToken.response(0.38f, 0.58f)
    // Provisional values awaiting device tuning.
    val springScale = SpringToken(600f, 0.70f)
    val springRotation = SpringToken(400f, 0.80f)
    val springShake = SpringToken(910f, 0.30f)

    const val feedbackIn = 120L
    const val stateChange = 150L
    const val feedbackOut = 180L
    const val dialogEnter = 250L
    const val dialogExit = 200L
    const val menuEnter = 120L
    const val menuExit = 80L
    const val spatialMove = 200L
    const val revealItem = 100L
    const val revealStagger = 30L

    val smoothOut: PathInterpolator by lazy { PathInterpolator(0.16f, 1f, 0.3f, 1f) }
    val softInOut: PathInterpolator by lazy { PathInterpolator(0.4f, 0f, 0.2f, 1f) }
    val spatialMoveCurve: PathInterpolator by lazy { PathInterpolator(0.77f, 0f, 0.175f, 1f) }
    val drawer: PathInterpolator by lazy { PathInterpolator(0.32f, 0.72f, 0f, 1f) }

    const val pressed = 0.98f
    const val actionPressed = 0.94f

    /** At this scale or below, something coming or going is not seen (docs/DESIGN.md §6). */
    const val unseenScale = 0.5f

    /** The opacity for something coming or going at [scale]: 0 at [unseenScale] or below, 1 at full size. */
    fun seenAt(scale: Float): Float = ((scale - unseenScale) / (1f - unseenScale)).coerceIn(0f, 1f)

    /** Resolve at animation start so changes to the system animation setting take effect. */
    fun durationMillis(token: Long): Long = if (ValueAnimator.areAnimatorsEnabled()) token else 0L
    fun pressScale(action: Boolean = false): Float = when {
        !ValueAnimator.areAnimatorsEnabled() -> 1f
        action -> actionPressed
        else -> pressed
    }
}
