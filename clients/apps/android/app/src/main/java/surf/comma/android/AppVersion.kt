package surf.comma.android

import android.content.Context
import android.content.pm.PackageManager

/**
 * The installed package's version. The build sets it in the manifest only, so a new
 * staging or Play version code does not change the compiled classes.
 */
data class AppVersion(val name: String, val code: Long) {
    companion object {
        fun of(context: Context): AppVersion {
            val info = context.packageManager.getPackageInfo(context.packageName, PackageManager.PackageInfoFlags.of(0))
            return AppVersion(info.versionName.orEmpty(), info.longVersionCode)
        }
    }
}
