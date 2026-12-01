package surf.comma.android.chat.share

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.graphics.Bitmap
import android.view.Gravity
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import surf.comma.android.R
import surf.comma.android.media.GallerySaver
import surf.comma.android.media.file.MediaFileProvider
import surf.comma.android.scroll.widget.ScrollContainer
import surf.comma.android.ui.Background
import surf.comma.android.ui.kit.CapsuleButton
import surf.comma.android.ui.kit.CommaSheet
import surf.comma.android.ui.kit.CommaSheet.Detent
import surf.comma.android.ui.kit.clipRounded
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.dpf
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * The share card of a selection, with the two things to do with it: save it to the gallery, or hand it to the system
 * share sheet. Neither asks the member for a permission: the picture is added to the shared Pictures collection
 * through MediaStore, which an app may do with its own items, and the share sheet's target reads one file through a
 * read grant on its URI ([MediaFileProvider]).
 */
internal class ShareImageSheet(
    activity: ComponentActivity,
    private val card: ShareCardImage,
    private val fileName: String,
    private val gallery: GallerySaver = GallerySaver(activity.contentResolver),
) : CommaSheet(activity, activity.getString(R.string.share_image_title), Detent.LARGE) {
    private val save = CapsuleButton(activity, activity.getString(R.string.media_viewer_save)).apply { id = R.id.share_image_save }
    private val share = CapsuleButton(activity, activity.getString(R.string.share_image_share), primary = true).apply {
        id = R.id.share_image_share
    }
    private var png: ByteArray? = null

    init {
        val preview = ImageView(activity).apply {
            id = R.id.share_image_preview
            setImageBitmap(card.bitmap)
            adjustViewBounds = true
            maxWidth = activity.dp(ShareCardRenderer.PAGE_WIDTH.toInt())
            contentDescription = activity.getString(R.string.share_image_preview)
            // The card is a sheet of paper on the sheet's surface: its rounded outline casts the shadow.
            clipRounded(activity.dpf(12f))
            elevation = activity.dpf(6f)
        }
        val page = FrameLayout(activity).apply {
            setPadding(activity.dp(24), activity.dp(12), activity.dp(24), activity.dp(24))
            clipToPadding = false
            addView(preview, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER_HORIZONTAL))
        }
        val scroll = ScrollContainer(activity).apply { addView(page) }
        val actions = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(activity.dp(16), activity.dp(12), activity.dp(16), activity.dp(12))
            addView(save, LinearLayout.LayoutParams(0, activity.dp(44), 1f).apply { marginEnd = activity.dp(12) })
            addView(share, LinearLayout.LayoutParams(0, activity.dp(44), 1f))
        }
        setContent(LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            addView(scroll, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
            addView(actions, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        })
        save.setOnClickListener { saveToGallery() }
        share.setOnClickListener { shareOut() }
    }

    /** The picture's PNG, encoded once off the main thread. */
    private suspend fun encoded(): ByteArray = png ?: withContext(Background.files) {
        ByteArrayOutputStream().also { card.bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
    }.also { png = it }

    private fun saveToGallery() {
        save.isEnabled = false
        activity.lifecycleScope.launch {
            val saved = try {
                val bytes = encoded()
                gallery.saveImage(fileName, "image/png") { ByteArrayInputStream(bytes) }
                true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                false
            } finally {
                save.isEnabled = true
            }
            Toast.makeText(activity, if (saved) R.string.media_viewer_saved else R.string.share_image_save_failed, Toast.LENGTH_SHORT).show()
        }
    }

    private fun shareOut() {
        share.isEnabled = false
        activity.lifecycleScope.launch {
            val uri = try {
                val bytes = encoded()
                withContext(Background.files) {
                    val file = File(directory(activity).apply { mkdirs() }, fileName)
                    file.writeBytes(bytes)
                    MediaFileProvider.uri(activity, file)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                null
            } finally {
                share.isEnabled = true
            }
            if (uri == null) {
                Toast.makeText(activity, R.string.share_image_share_failed, Toast.LENGTH_SHORT).show()
                return@launch
            }
            // The clip carries the read grant to the share sheet's preview as well as to the app chosen.
            val send = Intent(Intent.ACTION_SEND).setType("image/png").putExtra(Intent.EXTRA_STREAM, uri)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            send.clipData = ClipData.newRawUri(null, uri)
            try {
                activity.startActivity(Intent.createChooser(send, null))
            } catch (_: ActivityNotFoundException) {
                Toast.makeText(activity, R.string.media_file_no_app, Toast.LENGTH_SHORT).show()
            }
        }
    }

    companion object {
        /** Where the picture handed to the share sheet is kept: the cache, which the system may clear. */
        fun directory(context: Context) = File(context.cacheDir, "share-image")

        /**
         * Opens the share card of [share] over [context]'s page; false when its selection is too long for one card,
         * which a notice says.
         */
        fun open(context: Context, share: SelectionShare, title: String): Boolean {
            if (ShareCardText.exceedsLimit(share.selectedText)) {
                Toast.makeText(context, context.getString(R.string.share_image_too_long, ShareCardText.MAX_CHARS), Toast.LENGTH_SHORT).show()
                return false
            }
            val activity = context.hostActivity() as? ComponentActivity ?: return false
            val date = java.util.Calendar.getInstance()
            val card = ShareCardRenderer.render(activity, ShareCardText.plan(share), title, date)
            val name = "comma-share-${ShareCardRenderer.dateLabel(date).replace(".", "")}.png"
            ShareImageSheet(activity, card, name).show()
            return true
        }

        private fun Context.hostActivity(): Activity? {
            var current: Context? = this
            while (current is ContextWrapper) {
                if (current is Activity) return current
                current = current.baseContext
            }
            return null
        }
    }
}
