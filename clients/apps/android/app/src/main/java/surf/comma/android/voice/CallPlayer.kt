package surf.comma.android.voice

import android.media.AudioFormat
import android.media.AudioTrack
import android.media.VolumeShaper
import android.os.Process
import java.util.ArrayDeque
import java.util.concurrent.Executor
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.locks.LockSupport

/** Minimal hardware boundary so queueing, interruption and hardware-clock tests run on the JVM. */
internal interface CallPcmTrack : AutoCloseable {
    val headPosition: Int
    val underruns: Int get() = 0
    fun play()
    fun write(pcm: ByteArray, offset: Int, count: Int): Int
    fun pauseAndFlush()
    /** Starts ramping the output's volume linearly to silence over [millis]; returns at once. */
    fun fadeOut(millis: Int) = Unit
    /** Full volume again, after a fade-out and its flush. */
    fun restoreVolume() = Unit
}

data class CallPlaybackProgress(
    val epoch: Long, val queued: Long, val written: Long, val played: Long, val underruns: Int,
    /** Speech the jitter buffer found cut (see [PlaybackJitter]), and its current target. */
    val starved: Int = 0, val targetMillis: Int = 0,
)

/**
 * When the agent's audio may start playing, and how much must wait first: an adaptive jitter buffer.
 *
 * Audio waits until [targetFrames] are queued (80 ms at first), or until the oldest queued frame has waited that long:
 * a stream that arrives in uneven pieces then plays without gaps. When playback runs dry and audio arrives again
 * within [UNDERRUN_WINDOW_NANOS], the speech was cut rather than paused: the target grows by 40 ms, up to 240 ms, and
 * shrinks by 40 ms again after 10 s without such a cut. Times are monotonic nanoseconds.
 */
internal class PlaybackJitter(now: Long) {
    var targetFrames = MIN_FRAMES
        private set
    var underruns = 0
        private set
    private var dryAt: Long? = null
    private var stableSince = now

    val targetMillis: Int get() = targetFrames * 1000 / SAMPLE_RATE

    /** New audio arrived; if playback ran dry a moment ago, that was an underrun. */
    fun arrived(now: Long) {
        val dry = dryAt ?: return
        dryAt = null
        if (now - dry < UNDERRUN_WINDOW_NANOS) {
            underruns++
            targetFrames = minOf(targetFrames + STEP_FRAMES, MAX_FRAMES)
            stableSince = now
        }
    }

    fun ranDry(now: Long) { dryAt = now }
    fun reset() { dryAt = null }

    /** Whether queued audio may start playing: enough of it, or it has waited the target. */
    fun open(pendingFrames: Long, waitingSince: Long?, now: Long): Boolean {
        decay(now)
        if (pendingFrames <= 0) return false
        if (pendingFrames >= targetFrames) return true
        return waitingSince != null && now - waitingSince >= targetFrames * 1_000_000_000L / SAMPLE_RATE
    }

    private fun decay(now: Long) {
        if (targetFrames > MIN_FRAMES && now - stableSince >= STABLE_NANOS) {
            targetFrames -= STEP_FRAMES
            stableSince = now
        }
    }

    companion object {
        const val SAMPLE_RATE = 24_000
        const val MIN_FRAMES = 1_920
        const val STEP_FRAMES = 960
        const val MAX_FRAMES = 5_760
        const val UNDERRUN_WINDOW_NANOS = 300_000_000L
        const val STABLE_NANOS = 10_000_000_000L
    }
}

/**
 * One continuously fed AudioTrack behind a [PlaybackJitter]. Only nonblocking writes run under the queue monitor;
 * creation, release and owner callbacks never run under it. Mute/routing do not touch this queue.
 *
 * Playback fades in over 5 ms whenever it starts. [clear] (barge-in) ramps the device's volume to silence over 10 ms
 * while it keeps playing, and flushes it 60 ms later, once the mixer has applied the ramp: what was playing fades out
 * instead of being cut.
 *
 * The writer runs on its own thread and owner callbacks on [callbacks]; with nothing queued, nothing playing and no
 * fade running it parks until [audio], [mark], [clear] or [close] wakes it. With [ownThread] false
 * nothing runs by itself: a test runs the writer with [pump], so the order of events is its own.
 */
class CallPlayer internal constructor(
    private val trackFactory: () -> CallPcmTrack,
    private val onPlaybackStarted: () -> Unit,
    private val onFailure: () -> Unit,
    private val prioritize: () -> Unit,
    // A slow WebSocket callback must never hold up feeding the audio device.
    private val callbacks: Executor = Executors.newSingleThreadExecutor { Thread(it, "call-playback-events") },
    ownThread: Boolean = true,
    private val nanoTime: () -> Long = System::nanoTime,
) : PlaybackSink, AutoCloseable {
    constructor(onPlaybackStarted: () -> Unit, onFailure: () -> Unit) : this(
        ::AndroidCallPcmTrack, onPlaybackStarted, onFailure,
        { Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO) },
    )

    private class Chunk(val bytes: ByteArray, var offset: Int = 0)
    private class Mark(val frame: Long, val callback: () -> Unit)
    private val lock = Any()
    private val chunks = ArrayDeque<Chunk>()
    private val marks = ArrayDeque<Mark>()
    private val clock = PlaybackClock()
    private var track: CallPcmTrack? = null
    private var epoch = 0L
    private var playing = false
    private var reportedStart = false
    private var closed = false
    private var failed = false
    private val jitter = PlaybackJitter(nanoTime())
    /** Audio is flowing to the device; false while the jitter buffer fills. */
    private var flowing = false
    /** When the oldest audio waiting for [flowing] arrived. */
    private var waitingSince: Long? = null
    /** Samples left to fade in. */
    private var fadeIn = 0
    /** When a barge-in's fade-out ends and the device may be flushed; null when none runs. */
    private var fadingUntil: Long? = null
    private val scratch = ByteArray(VoiceProtocol.FRAME_BYTES)
    private val writer = if (ownThread) Thread(::writeLoop, "call-pcm-writer").apply { start() } else null

    /** Sample from an observer, never log from the writer. Counts are PCM frames, not bytes. */
    fun progress(): CallPlaybackProgress = synchronized(lock) {
        CallPlaybackProgress(epoch, clock.queuedFrames, clock.writtenFrames, clock.playedFrames,
            runCatching { track?.underruns ?: 0 }.getOrDefault(0), jitter.underruns, jitter.targetMillis)
    }

    override fun metrics(): PlaybackMetrics = synchronized(lock) { PlaybackMetrics(jitter.underruns, jitter.targetMillis) }

    override fun audio(pcm: ByteArray) {
        if (pcm.isEmpty()) return
        require(VoiceProtocol.validAudio(pcm.size))
        synchronized(lock) {
            check(!closed && !failed) { "Call player unavailable" }
            check(clock.queuedFrames - clock.playedFrames + pcm.size / 2 <= MAX_PENDING_FRAMES) {
                "Call playback queue exceeded its bound"
            }
            val now = nanoTime()
            jitter.arrived(now)
            if (!flowing && waitingSince == null) waitingSince = now
            chunks.addLast(Chunk(pcm))
            clock.enqueue(pcm.size)
        }
        LockSupport.unpark(writer)
    }

    override fun mark(name: String, onPlayed: () -> Unit) {
        synchronized(lock) {
            check(!closed && !failed) { "Call player unavailable" }
            marks.addLast(Mark(clock.queuedFrames, onPlayed))
        }
        LockSupport.unpark(writer)
    }

    override fun clear() {
        synchronized(lock) {
            epoch++
            val active = track
            chunks.clear()
            marks.clear()
            clock.reset()
            reportedStart = false
            flowing = false
            waitingSince = null
            fadeIn = 0
            jitter.reset()
            // The device plays on while its volume ramps down; the writer flushes it once the mixer has applied the
            // whole ramp. stop() on a streaming track can drain pending data, so it is deliberately unused. A device
            // that cannot shape the volume is flushed at once instead.
            if (active != null && playing && !closed && fadingUntil == null &&
                runCatching { active.fadeOut(CLEAR_FADE_MILLIS) }.isSuccess
            ) {
                fadingUntil = nanoTime() + CLEAR_FLUSH_MILLIS * 1_000_000L
            } else if (fadingUntil == null) {
                playing = false
                active?.pauseAndFlush()
            }
        }
        LockSupport.unpark(writer)
    }

    override fun close() {
        synchronized(lock) {
            if (closed) return
            closed = true
            runCatching { clear() }
        }
        LockSupport.unpark(writer)
        // The writer releases its own track. Never join here from a VoiceSession callback.
    }

    /** IDLE: nothing to write, play or time; the writer sleeps until something wakes it. */
    private enum class Step { WROTE, WAIT, IDLE, STOP }

    private fun writeLoop() {
        try {
            prioritize()
        } catch (_: Exception) {
            stop(failure = true)
            return
        }
        while (true) when (advance()) {
            Step.WROTE -> Unit
            // Polling only observes hardware progress; time/tick counts never advance marks.
            // Fill all available buffer capacity before waiting, including after a delayed wake.
            Step.WAIT -> LockSupport.parkNanos(this, 5_000_000L)
            Step.IDLE -> LockSupport.park(this)
            Step.STOP -> return
        }
    }

    /** Runs the writer on the caller until it would wait for the hardware ([ownThread] false). */
    internal fun pump() {
        while (advance() == Step.WROTE) Unit
    }

    /** Whether the writer's last look found nothing to do until woken, for tests. */
    internal val idle: Boolean get() = lastStep == Step.IDLE
    @Volatile private var lastStep: Step? = null

    private fun advance(): Step {
        val step = try {
            step()
        } catch (_: Exception) {
            stop(failure = true)
            return Step.STOP
        }
        if (step == Step.STOP) stop(failure = false)
        lastStep = step
        return step
    }

    /** The writer ends: a failure is reported unless the owner closed first, and the device is released. */
    private fun stop(failure: Boolean) {
        if (failure) {
            val notify = synchronized(lock) { failed = true; !closed }
            if (notify) callbacks.execute(onFailure)
        }
        val old = synchronized(lock) { track.also { track = null } }
        runCatching { old?.pauseAndFlush() }
        runCatching { old?.close() }
        (callbacks as? ExecutorService)?.shutdown()
    }

    private fun step(): Step {
        val needTrack = synchronized(lock) {
            if (closed || failed) return Step.STOP
            track == null && chunks.isNotEmpty()
        }
        if (needTrack) {
            val created = trackFactory()
            val keep = synchronized(lock) {
                if (closed) false else { track = created; true }
            }
            if (!keep) { created.close(); return Step.STOP }
        }
        synchronized(lock) {
            if (closed) return Step.STOP
            val active = track
            val fadeEnd = fadingUntil
            if (fadeEnd != null) {
                val left = fadeEnd - nanoTime()
                if (left > 0 && active != null) return Step.WAIT
                fadingUntil = null
                playing = false
                active?.pauseAndFlush()
                active?.restoreVolume()
            }
            if (active != null) {
                clock.update(active.headPosition)
                if (!reportedStart && clock.playedFrames > 0) {
                    reportedStart = true
                    dispatch(epoch, onPlaybackStarted)
                }
            }
            while (marks.isNotEmpty() && clock.reached(marks.first.frame)) {
                dispatch(epoch, marks.removeFirst().callback)
            }
            val now = nanoTime()
            if (flowing && chunks.isEmpty() && active != null && clock.playedFrames >= clock.writtenFrames) {
                // The device played everything: wait for the jitter buffer again before the next audio.
                flowing = false
                jitter.ranDry(now)
            }
            val chunk = chunks.peekFirst()
            if (!flowing && chunk != null) {
                if (!jitter.open(clock.queuedFrames - clock.writtenFrames, waitingSince, now)) return Step.WAIT
                flowing = true
                waitingSince = null
                fadeIn = FADE_IN_FRAMES
                padToThreshold()
            }
            if (active != null && chunk != null) {
                if (!playing) { active.play(); playing = true }
                val remaining = chunk.bytes.size - chunk.offset
                val size = minOf(remaining, VoiceProtocol.FRAME_BYTES)
                val count = active.write(faded(chunk.bytes, chunk.offset, size), if (fadeIn > 0) 0 else chunk.offset, size)
                check(count in 0..size && count % 2 == 0) { "Call audio write failed" }
                if (count > 0) {
                    chunk.offset += count
                    clock.written(count)
                    fadeIn = maxOf(0, fadeIn - count / 2)
                    if (chunk.offset == chunk.bytes.size) chunks.removeFirst()
                    return Step.WROTE
                }
            }
            // Nothing queued, nothing left to play or report: only a new call to this player changes that.
            if (chunks.isEmpty() && marks.isEmpty() && (active == null || clock.playedFrames >= clock.writtenFrames)) {
                return Step.IDLE
            }
        }
        return Step.WAIT
    }

    /** The bytes to write: the chunk itself, or a faded copy while the fade-in lasts. */
    private fun faded(bytes: ByteArray, offset: Int, size: Int): ByteArray {
        if (fadeIn <= 0) return bytes
        for (index in 0 until size / 2) {
            val at = offset + index * 2
            val sample = ((bytes[at].toInt() and 0xff) or (bytes[at + 1].toInt() shl 8)).toShort().toInt()
            val done = FADE_IN_FRAMES - fadeIn + index
            val value = if (done >= FADE_IN_FRAMES) sample else sample * (done + 1) / (FADE_IN_FRAMES + 1)
            scratch[index * 2] = value.toByte()
            scratch[index * 2 + 1] = (value shr 8).toByte()
        }
        return scratch
    }

    /**
     * Less audio than the device's start threshold (a short last phrase that waited out the target) is followed by
     * silence up to it, so the device starts; the silence plays after the audio.
     */
    private fun padToThreshold() {
        val pending = clock.queuedFrames - clock.writtenFrames
        val inDevice = clock.writtenFrames - clock.playedFrames
        val missing = START_THRESHOLD_FRAMES - pending - inDevice
        if (missing > 0) {
            chunks.addLast(Chunk(ByteArray(missing.toInt() * 2)))
            clock.enqueue(missing.toInt() * 2)
        }
    }

    private fun dispatch(generation: Long, callback: () -> Unit) {
        callbacks.execute {
            val valid = synchronized(lock) { !closed && !failed && generation == epoch }
            // VoiceSession also checks callback identity if clear races with this invocation.
            if (valid) callback()
        }
    }

    internal companion object {
        /*
         * The server writes at most ~0.6 s ahead of its real-time schedule and tolerates playback
         * up to 8 s behind it, expecting audio delayed by a downlink stall to arrive in one burst
         * and still be played. This bound only caps memory; it must stay above that window.
         */
        const val MAX_PENDING_FRAMES = 24_000L * 10
        const val FADE_IN_FRAMES = 120
        const val CLEAR_FADE_MILLIS = 10
        /**
         * When a barge-in's flush follows its fade-out. The mixer starts a volume ramp only on its next cycle (20 ms
         * or more) and reaches silence a cycle later; an earlier flush cuts the ramp off. The volume stays at
         * silence after the ramp, so waiting longer only delays the flush.
         */
        const val CLEAR_FLUSH_MILLIS = 60
        /** The device starts playing once this much is written: the jitter buffer's smallest target, 80 ms. */
        const val START_THRESHOLD_FRAMES = PlaybackJitter.MIN_FRAMES
    }
}

private class AndroidCallPcmTrack : CallPcmTrack {
    private val track: AudioTrack
    init {
        val minimum = AudioTrack.getMinBufferSize(24_000, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        check(minimum > 0) { "Call PCM output is unsupported" }
        val created = AudioTrack.Builder()
            .setAudioAttributes(callAudioAttributes())
            .setAudioFormat(AudioFormat.Builder().setSampleRate(24_000)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            // Room for the jitter buffer's largest target (240 ms) and a margin; queued audio, not this, sets latency.
            .setBufferSizeInBytes(maxOf(minimum, 24_000 * 2 * 320 / 1_000))
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        try {
            check(created.state == AudioTrack.STATE_INITIALIZED) { "Could not initialize call output" }
            // The jitter buffer holds audio back until it can play smoothly; the device starts at its smallest target.
            created.setStartThresholdInFrames(CallPlayer.START_THRESHOLD_FRAMES)
            track = created
        } catch (failure: Exception) { created.release(); throw failure }
    }

    override val headPosition: Int get() = track.playbackHeadPosition
    override val underruns: Int get() = track.underrunCount
    override fun play() = track.play()
    override fun write(pcm: ByteArray, offset: Int, count: Int): Int =
        track.write(pcm, offset, count, AudioTrack.WRITE_NON_BLOCKING)
    override fun pauseAndFlush() { track.pause(); track.flush() }
    private var shaper: VolumeShaper? = null
    override fun fadeOut(millis: Int) {
        restoreVolume()
        shaper = track.createVolumeShaper(VolumeShaper.Configuration.Builder()
            .setDuration(millis.toLong())
            .setCurve(floatArrayOf(0f, 1f), floatArrayOf(1f, 0f))
            .setInterpolatorType(VolumeShaper.Configuration.INTERPOLATOR_TYPE_LINEAR)
            .build()).apply { apply(VolumeShaper.Operation.PLAY) }
    }
    override fun restoreVolume() { shaper?.close(); shaper = null }
    override fun close() { shaper?.close(); track.release() }
}
