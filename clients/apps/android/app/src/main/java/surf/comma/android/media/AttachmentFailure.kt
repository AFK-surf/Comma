package surf.comma.android.media

import android.content.Context
import surf.comma.android.R

/** Keep picker text, but resolve a Core reason with the resources of the view that displays it. */
sealed interface AttachmentFailure {
    data class Picker(val text: String) : AttachmentFailure
    data class Core(val code: String, val limit: Long? = null) : AttachmentFailure

    fun message(context: Context): String = when (this) {
        is Picker -> text
        is Core -> when (code) {
            "timeout" -> context.getString(R.string.composer_upload_timeout)
            "network" -> context.getString(R.string.composer_upload_network)
            "station_size" -> context.getString(R.string.composer_upload_station_size)
            "too_many" -> context.getString(R.string.composer_upload_too_many)
            "unsupported" -> context.getString(R.string.composer_upload_unsupported)
            "server_unsupported" -> context.getString(R.string.composer_upload_server_unsupported)
            "bad_response" -> context.getString(R.string.composer_upload_bad_response)
            "admission" -> context.getString(R.string.composer_upload_admission)
            "too_large" -> if (limit != null && limit > 0) {
                val mib = 1024L * 1024
                val size = when {
                    limit % mib == 0L -> (limit / mib).toString()
                    limit % 1_000_000L == 0L -> (limit / 1_000_000L).toString()
                    else -> (limit / 1_000_000.0).toString()
                }
                context.getString(R.string.composer_upload_too_large, size)
            } else context.getString(R.string.composer_uploads_failed)
            else -> context.getString(R.string.composer_uploads_failed)
        }
    }
}
