package surf.comma.android.ui

/**
 * The time lists measure ages and days against. The device's clock; a test sets a fixed one, so what a screen says
 * about time never depends on when it runs.
 */
object WallClock {
    @Volatile var now: () -> Long = System::currentTimeMillis
}
