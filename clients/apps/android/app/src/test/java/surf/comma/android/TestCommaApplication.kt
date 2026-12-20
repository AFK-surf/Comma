package surf.comma.android

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.Dispatchers
import surf.comma.android.auth.AuthGraph
import surf.comma.android.auth.MemorySessions
import surf.comma.android.auth.TestAuthRepository
import surf.comma.android.scroll.widget.AsyncDifferConfig
import surf.comma.android.ui.Background
import java.util.concurrent.Executors
import kotlin.coroutines.CoroutineContext

/**
 * The application every Robolectric test runs in (`robolectric.properties`). The work the app hands to background
 * threads finishes before the call that started it returns: file work in place, as in every unit test, and layout on
 * a worker the caller waits for, since layout refuses the main thread. So the main looper alone decides when a screen
 * changes: a test advances it and never waits in real time. The client core is a signed-out test core: Hermes does
 * not run here, and a real one would never answer.
 *
 * The test's clock goes on from where the last test in this process left it ([RenderClock]).
 */
class TestCommaApplication : CommaApplication() {
    override fun onCreate() {
        RenderClock.resume()
        AsyncDifferConfig.Builder.setDefaultBackgroundThreadExecutor { it.run() }
        Background.compute = OffMainInPlace
        AuthGraph.install(TestAuthRepository(MemorySessions(), io = Dispatchers.Unconfined),
            CoroutineScope(SupervisorJob() + Dispatchers.Unconfined))
        super.onCreate()
    }

    override fun onTerminate() {
        RenderClock.pause()
        super.onTerminate()
    }
}

/**
 * Keeps the frame clock moving forward from one test to the next in this process. Robolectric starts each test's
 * clock again near zero, but the hardware renderer is one per process and keeps the newest frame time it drew. A
 * later test's frames, timed before that, are taken as already drawn and skipped: its screenshots show only its first
 * frame. So each test starts where the one before ended.
 */
internal object RenderClock {
    private var last = 0L

    fun pause() {
        last = maxOf(last, android.os.SystemClock.uptimeMillis())
    }

    fun resume() {
        val now = android.os.SystemClock.uptimeMillis()
        if (now < last) org.robolectric.shadows.ShadowSystemClock.advanceBy(java.time.Duration.ofMillis(last - now + FRAME_GAP_MS))
    }

    /** Past the frame drawn last, by more than one frame. */
    private const val FRAME_GAP_MS = 100L
}

/**
 * Runs each piece of work on one worker thread and waits for it: off the main thread, as the app requires of layout
 * work, yet done before the code that started it goes on.
 */
private object OffMainInPlace : CoroutineDispatcher() {
    @Volatile private var thread: Thread? = null
    private val worker = Executors.newSingleThreadExecutor { task ->
        Thread(task, "test-background").apply { isDaemon = true }.also { thread = it }
    }

    override fun dispatch(context: CoroutineContext, block: Runnable) {
        // Work started from this work runs in place: waiting for it would wait for itself.
        if (Thread.currentThread() === thread) block.run() else worker.submit(block).get()
    }
}
