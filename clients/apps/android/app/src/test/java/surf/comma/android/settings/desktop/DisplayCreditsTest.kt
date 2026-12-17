package surf.comma.android.settings.desktop

import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Test

/** The vectors every client shares (TypeScript, Pion and iOS hold the same list). */
class DisplayCreditsTest {
    @Test
    fun rawMicroCreditsReadAsDisplayCredits() {
        val vectors = listOf(
            0L to "0", 1L to "<1", 420L to "<1", 999L to "<1", 1_000L to "1", 1_999L to "1", 59_636_846L to "59,636",
            2_000_000L to "2,000", 5_000_000L to "5,000", 20_000_000L to "20,000", 80_000_000L to "80,000",
            1_234_567_890L to "1,234,567",
        )
        for ((raw, shown) in vectors) assertEquals("$raw", shown, formatDisplayCredits(raw, Locale.US))
        assertEquals("0", formatDisplayCredits(-5_000L, Locale.US))
        assertEquals("2.000", formatDisplayCredits(2_000_000L, Locale.forLanguageTag("es-ES")))
    }
}
