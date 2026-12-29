package surf.comma.android.settings.desktop

import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Test
import surf.comma.android.R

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

    @Test
    fun grantTitleResMapsAllPurchaseSourcesAndOtherSources() {
        val purchaseSources = listOf(
            "stripe_checkout",
            "apple_purchase",
            "google_purchase",
            "top_up",
            "internal_top_up",
            "redeem_one_time",
            "credit_pack",
            "purchase",
        )
        for (source in purchaseSources) {
            assertEquals(source, R.string.ds_usage_grant_pack, grantTitleRes(source))
        }
        assertEquals(R.string.ds_usage_grant_subscription, grantTitleRes("subscription_cycle"))
        assertEquals(R.string.ds_usage_grant_subscription, grantTitleRes("redeem_subscription_cycle"))
        assertEquals(R.string.ds_usage_grant_welcome, grantTitleRes("comma_signup"))
        assertEquals(R.string.ds_usage_grant_other, grantTitleRes(null))
        assertEquals(R.string.ds_usage_grant_other, grantTitleRes(""))
        assertEquals(R.string.ds_usage_grant_other, grantTitleRes("manual_adjustment"))
    }
}
