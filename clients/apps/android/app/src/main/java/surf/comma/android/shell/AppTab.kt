package surf.comma.android.shell

import androidx.annotation.DrawableRes
import androidx.annotation.IdRes
import androidx.annotation.StringRes
import surf.comma.android.R

/**
 * The app's tabs, in tab-bar order, as the iOS app's. Home, Inbox and People have a slot of their own; the others
 * are rows of the bar's menu, which grows out of its last slot, and that slot shows the one last chosen.
 */
enum class AppTab(
    @StringRes val title: Int,
    @DrawableRes val icon: Int,
    /** The glyph while the tab is selected; the outline again where the set has no filled one. */
    @DrawableRes val selectedIcon: Int,
    @IdRes val id: Int,
    /** A row of the bar's menu, not a slot of its own. */
    val inMenu: Boolean = false,
) {
    HOME(R.string.shell_tab_home, R.drawable.ic_tab_home, R.drawable.ic_tab_home_fill, R.id.tab_home),
    INBOX(R.string.shell_tab_inbox, R.drawable.ic_tab_inbox, R.drawable.ic_tab_inbox_fill, R.id.tab_inbox),
    PEOPLE(R.string.shell_tab_people, R.drawable.ic_tab_people_group, R.drawable.ic_tab_people_group_fill, R.id.tab_people),
    APPS(R.string.shell_tab_apps, R.drawable.ic_tab_apps, R.drawable.ic_tab_apps, R.id.tab_apps, inMenu = true),
    DRIVE(R.string.ds_drive, R.drawable.ic_settings_file, R.drawable.ic_settings_file, R.id.tab_drive, inMenu = true),
    PLUGINS(R.string.ds_plugins, R.drawable.ic_routine_puzzle, R.drawable.ic_routine_puzzle, R.id.tab_plugins, inMenu = true),
    SETTINGS(R.string.shell_tab_settings, R.drawable.ic_tab_people, R.drawable.ic_tab_people, R.id.tab_settings, inMenu = true);

    /** The bar shows the member's avatar for this tab in place of its glyph. */
    val showsAvatar: Boolean get() = this == SETTINGS

    companion object {
        /** The tabs with a slot of their own, in order. */
        val primary: List<AppTab> = entries.filterNot { it.inMenu }
        /** The menu's rows, top to bottom. */
        val menu: List<AppTab> = entries.filter { it.inMenu }
    }
}
