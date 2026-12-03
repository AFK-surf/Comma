package surf.comma.android.voice

import java.util.ArrayDeque
import org.junit.Assert.*
import org.junit.Test

/** The writer and the owner callbacks run only when a test says: [Harness.settle] runs both. */
class CallPlayerTest {
    private open class Track : CallPcmTrack {
        var head = 0
        var maxWrite = 240
        var written = 0
        var pauses = 0
        var released = false
        override val headPosition get() = head
        override fun play() = Unit
        /** Every sample the device took, in order, once a test asks for them. */
        var recording = false
        val samples = mutableListOf<Short>()
        override fun write(pcm: ByteArray, offset: Int, count: Int): Int {
            val accepted = minOf(count, maxWrite)
            if (accepted > 0) {
                written += accepted
                if (recording) for (at in offset until offset + accepted step 2) {
                    samples += ((pcm[at].toInt() and 0xff) or (pcm[at + 1].toInt() shl 8)).toShort()
                }
            }
            return accepted
        }
        /** What the player did to the device besides writing, in order. */
        val log = mutableListOf<String>()
        override fun pauseAndFlush() { pauses++; head = 0; written = 0; log += "flush" }
        override fun fadeOut(millis: Int) { log += "fade $millis" }
        override fun restoreVolume() { log += "restore" }
        override fun close() { released = true }
    }

    private class Harness(factory: (Harness) -> CallPcmTrack) {
        val events = mutableListOf<String>()
        /** Owner callbacks the player handed over and that have not run yet. */
        val callbacks = ArrayDeque<Runnable>()
        /** Monotonic time the player sees, in nanoseconds; it moves only when a test says. */
        var now = 0L
        val player = CallPlayer({ factory(this) }, { events += "started" }, { events += "failed" }, {},
            callbacks = { callbacks.addLast(it) }, ownThread = false, nanoTime = { now })

        fun pass(millis: Long) { now += millis * 1_000_000 }

        /** The writer goes as far as the hardware lets it, then the owner callbacks run. */
        fun settle() {
            player.pump()
            while (callbacks.isNotEmpty()) callbacks.removeFirst().run()
        }

        /** The events since the last call. */
        fun taken(): List<String> = events.toList().also { events.clear() }
    }

    private fun harness(track: Track) = Harness { track }

    @Test fun partialWritesKeepFeedingAndMarksFollowHardwareRatherThanSubmission() {
        val track = Track()
        val call = harness(track)
        call.player.audio(ByteArray(4800))
        call.player.mark("same") { call.events += "one" }
        call.player.audio(ByteArray(4800))
        call.player.mark("same") { call.events += "two" }
        call.settle()
        assertEquals(9600, track.written)
        assertEquals(emptyList<String>(), call.taken())
        track.head = 2399
        call.settle()
        assertEquals(listOf("started"), call.taken())
        track.head = 2400
        call.settle()
        assertEquals(listOf("one"), call.taken())
        track.head = 4800
        call.settle()
        assertEquals(listOf("two"), call.taken())
        call.player.close()
        call.settle()
        assertTrue(track.released)
    }

    @Test fun clearFadesTheDeviceOutThenFlushesItAndDropsOldMarksBeforeANewTimeline() {
        val track = Track()
        val call = harness(track)
        call.player.audio(ByteArray(4800)); call.player.mark("reused") { call.events += "old" }
        call.settle()
        assertEquals(4800, track.written)
        call.player.clear()
        // The device keeps playing while its volume ramps to silence; nothing is flushed or written yet.
        assertEquals(listOf("fade 10"), track.log)
        // The 10 ms ramp is over, but the mixer applies it a cycle or two later: a flush now would cut it off.
        call.pass(10)
        call.settle()
        assertEquals(listOf("fade 10"), track.log)
        call.pass(49)
        call.settle()
        assertEquals(listOf("fade 10"), track.log)
        call.pass(1)
        call.settle()
        assertEquals(listOf("fade 10", "flush", "restore"), track.log)
        assertEquals("nothing old is written again", 0, track.written)
        call.player.audio(ByteArray(960)); call.player.mark("reused") { call.events += "new" }
        call.settle()
        assertEquals("a short phrase waits for the jitter buffer", 0, track.written)
        call.pass(80)
        call.settle()
        assertEquals(CallPlayer.START_THRESHOLD_FRAMES * 2, track.written)
        track.head = 480
        call.settle()
        assertEquals(listOf("started", "new"), call.taken())
    }

    @Test fun aDeviceThatCannotFadeIsFlushedAtOnceAndTheCallGoesOn() {
        val track = object : Track() {
            override fun fadeOut(millis: Int) = throw IllegalStateException("no volume shaper")
        }
        val call = harness(track)
        call.player.audio(ByteArray(4800))
        call.settle()
        call.player.clear()
        assertEquals(listOf("flush"), track.log)
        call.player.audio(ByteArray(4800))
        call.settle()
        assertEquals("the next reply plays", 4800, track.written)
        assertEquals(emptyList<String>(), call.taken())
    }

    @Test fun aCallbackThatHasNotReturnedDoesNotHoldUpTheWriterOrClear() {
        val track = Track()
        val call = harness(track)
        call.player.mark("empty") { call.events += "empty" }
        call.player.pump()
        // The callback is handed over and has not run; the writer goes on without it.
        assertEquals(1, call.callbacks.size)
        call.player.audio(ByteArray(4800))
        call.player.pump()
        assertEquals(4800, track.written)
        call.player.clear()
        assertEquals(listOf("fade 10"), track.log)
    }

    @Test fun clearDoesNotWaitForHardwareCreationAndCannotResurrectOldAudio() {
        val track = Track()
        // The owner clears while the device is being made.
        val call = Harness { it.player.clear(); track }
        call.player.audio(ByteArray(4800)); call.player.mark("old") { call.events += "old" }
        call.settle()
        assertEquals(0, track.written)
        call.player.audio(ByteArray(960)); call.player.mark("new") { call.events += "new" }
        call.pass(80)
        call.settle()
        // The short phrase waited out the 80 ms target; silence after it lets the device start.
        assertEquals(CallPlayer.START_THRESHOLD_FRAMES * 2, track.written)
        track.head = 480
        call.settle()
        assertEquals(listOf("started", "new"), call.taken())
    }

    @Test fun aFullDeviceBufferDoesNotAdvanceMarksAndQueueIsBounded() {
        val track = Track().apply { maxWrite = 0 }
        val call = harness(track)
        repeat(50) { call.player.audio(ByteArray(9600)) }
        call.player.mark("unplayed") { call.events += "unplayed" }
        assertThrows(IllegalStateException::class.java) { call.player.audio(ByteArray(960)) }
        call.settle()
        assertEquals(emptyList<String>(), call.taken())
        call.player.clear()
    }

    @Test fun audioDelayedByADownlinkStallIsPlayedInOrderAndMarksStillWaitForHardware() {
        val track = Track().apply { maxWrite = 960 }
        val call = harness(track)
        call.player.audio(ByteArray(4800)); call.player.mark("pace:1") { call.events += "pace:1" }
        call.settle()
        assertEquals(4800, track.written)
        track.head = 2400
        call.settle()
        assertEquals(listOf("started", "pace:1"), call.taken())
        // Starved, then 3.6 s arrives at once: 36 pieces of 100 ms with a mark after each 6.
        repeat(6) { batch ->
            repeat(6) { call.player.audio(ByteArray(4800)) }
            call.player.mark("pace:${batch + 2}") { call.events += "pace:${batch + 2}" }
        }
        call.settle()
        assertEquals(emptyList<String>(), call.taken())
        repeat(6) { batch ->
            val end = 2400 + (batch + 1) * 6 * 2400
            assertTrue(track.written >= end * 2)
            track.head = end - 1
            call.settle()
            assertEquals(emptyList<String>(), call.taken())
            track.head = end
            call.settle()
            assertEquals(listOf("pace:${batch + 2}"), call.taken())
        }
    }

    @Test fun deviceFailureIsReportedOnceAndResourcesAreReleased() {
        val track = Track().apply { maxWrite = -6 }
        val call = harness(track)
        call.player.audio(ByteArray(3840))
        call.settle()
        call.settle()
        assertEquals(listOf("failed"), call.taken())
        assertTrue(track.released)
        assertThrows(IllegalStateException::class.java) { call.player.audio(ByteArray(960)) }
    }

    @Test fun sixtyFiveSecondsOfFramesAndMarksDoNotAccumulateDriftOrPause() {
        val track = Track().apply { maxWrite = 960 }
        val call = harness(track)
        // Each 100 ms arrives while the device still plays the one before it, as a real-time stream does.
        repeat(650) { index ->
            call.player.audio(ByteArray(4800))
            call.player.mark("reused") { call.events += "$index" }
            call.settle()
            assertEquals((index + 1) * 4800, track.written)
            track.head = index * 2400
            call.settle()
            if (index > 0) assertEquals("${index - 1}", call.taken().last())
        }
        track.head = 650 * 2400
        call.settle()
        assertEquals("649", call.taken().last())
        assertEquals(24_000 * 65 * 2, track.written)
        assertEquals(0, track.pauses)
        assertEquals(0, call.player.metrics().underruns)
    }

    @Test fun aShortPhraseWaitsForTheJitterBufferAndEnoughAudioStartsAtOnce() {
        val track = Track()
        val call = harness(track)
        call.player.audio(ByteArray(1920))
        call.settle()
        assertEquals("40 ms of 80 waits", 0, track.written)
        call.pass(79)
        call.settle()
        assertEquals(0, track.written)
        call.player.audio(ByteArray(1920))
        call.settle()
        assertEquals("80 ms queued plays without waiting longer", 3840, track.written)
    }

    @Test fun playbackFadesInSoTheFirstSampleIsNotAStep() {
        val track = Track().apply { recording = true }
        val call = harness(track)
        call.player.audio(pcm(2400) { 10_000 })
        call.settle()
        val fade = track.samples.take(CallPlayer.FADE_IN_FRAMES)
        assertTrue("starts near silence: ${fade.first()}", fade.first() < 200)
        assertTrue("rises steadily", fade.zipWithNext().all { (a, b) -> b >= a })
        assertEquals(10_000.toShort(), track.samples[CallPlayer.FADE_IN_FRAMES])
        assertEquals(10_000.toShort(), track.samples.last())
    }

    @Test fun audioArrivingDuringABargeInFadeWaitsForTheFlushAndStartsWithAFadeIn() {
        val track = Track().apply { recording = true }
        val call = harness(track)
        call.player.audio(pcm(4800) { 12_000 })
        call.settle()
        track.head = 2400
        call.settle()
        call.player.clear()
        call.player.audio(pcm(2400) { 12_000 })
        call.settle()
        assertEquals("the next reply never plays under the fading one", 4800 * 2, track.written)
        val start = track.samples.size
        call.pass(CallPlayer.CLEAR_FLUSH_MILLIS.toLong())
        call.settle()
        assertEquals(listOf("fade 10", "flush", "restore"), track.log)
        // 100 ms is more than the jitter buffer's 80 ms: it starts at once, fading in from silence.
        val next = track.samples.drop(start)
        assertEquals(2400, next.size)
        assertTrue(next.first() < 200)
    }

    @Test fun anIdleWriterSleepsUntilWokenInsteadOfPolling() {
        val track = Track()
        val call = harness(track)
        call.settle()
        assertTrue("nothing to do before the first audio", call.player.idle)
        call.player.audio(ByteArray(3840))
        call.settle()
        assertFalse("the device still has audio to play", call.player.idle)
        track.head = 1920
        call.settle()
        assertTrue("everything played", call.player.idle)
        call.player.mark("late") { call.events += "late" }
        call.settle()
        assertEquals(listOf("started", "late"), call.taken())
        assertTrue(call.player.idle)
    }

    @Test fun speechCutByAnUnderrunRaisesTheBufferBy40MillisecondsUpTo240ThenItSettlesBack() {
        val track = Track().apply { maxWrite = 100_000 }
        val call = harness(track)
        fun phrase() {
            call.player.audio(ByteArray(3840))
            call.settle()
        }
        phrase()
        assertEquals(80, call.player.metrics().bufferMillis)
        repeat(6) { round ->
            // The device plays everything, and the rest of the phrase arrives 100 ms later: a cut.
            track.head = track.written / 2
            call.settle()
            call.pass(100)
            call.player.audio(ByteArray(3840))
            call.pass(240)
            call.settle()
            assertEquals(round + 1, call.player.metrics().underruns)
        }
        assertEquals("capped at 240 ms", 240, call.player.metrics().bufferMillis)
        // A pause between turns is no cut.
        track.head = track.written / 2
        call.settle()
        call.pass(2_000)
        call.player.audio(ByteArray(3840))
        call.pass(240)
        call.settle()
        assertEquals(6, call.player.metrics().underruns)
        // Ten seconds without a cut take 40 ms back, one step at a time.
        track.head = track.written / 2
        call.settle()
        call.pass(10_000)
        call.player.audio(ByteArray(960))
        call.settle()
        assertEquals(200, call.player.metrics().bufferMillis)
    }

    private fun pcm(frames: Int, sample: (Int) -> Int): ByteArray = ByteArray(frames * 2).also { bytes ->
        for (index in 0 until frames) {
            val value = sample(index)
            bytes[index * 2] = value.toByte()
            bytes[index * 2 + 1] = (value shr 8).toByte()
        }
    }
}
