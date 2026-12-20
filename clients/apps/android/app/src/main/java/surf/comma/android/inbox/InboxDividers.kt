package surf.comma.android.inbox

import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import android.view.View
import android.view.ViewGroup
import surf.comma.android.R
import surf.comma.android.scroll.widget.RecyclerView
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.dpf

/**
 * A hairline between two Inbox rows of one day, from the words' column to the rows' far edge, mirrored right to left.
 * None before a day's first row, after its last or around anything that is no row, so no line doubles or hangs loose;
 * none beside an unread row either, whose own ground already sets it apart.
 * [rowTypes] are the view types of the list's rows.
 */
internal class InboxDividers(private val rowTypes: Set<Int>) : RecyclerView.ItemDecoration() {
    private val paint = Paint()
    private val rect = RectF()

    /** Where the lines fall in [parent] now. */
    fun lines(parent: RecyclerView): List<RectF> {
        val adapter = parent.adapter ?: return emptyList()
        val context = parent.context
        val thickness = maxOf(1f, context.dpf(0.5f))
        val words = context.dp(InboxItemView.TEXT_START_DP)
        val end = context.dp(InboxItemView.INSET_DP + InboxItemView.END_DP)
        val rtl = parent.layoutDirection == View.LAYOUT_DIRECTION_RTL
        val left = parent.paddingLeft + if (rtl) end else words
        val right = parent.width - parent.paddingRight - if (rtl) words else end
        val out = ArrayList<RectF>()
        for (index in 0 until parent.childCount) {
            val child = parent.getChildAt(index)
            val position = parent.getChildAdapterPosition(child)
            if (position == RecyclerView.NO_POSITION || position + 1 >= adapter.itemCount) continue
            if (adapter.getItemViewType(position) !in rowTypes || adapter.getItemViewType(position + 1) !in rowTypes) continue
            val next = parent.findViewHolderForAdapterPosition(position + 1)?.itemView
            if (child.showsUnread() != false || next?.showsUnread() != false) continue
            // Halfway through the room between this row and the next.
            val gap = (child.layoutParams as? RecyclerView.LayoutParams)?.bottomMargin ?: 0
            val y = child.bottom + gap + child.translationY
            out += RectF(left.toFloat(), y - thickness / 2f, right.toFloat(), y + thickness / 2f)
        }
        return out
    }

    override fun onDraw(c: Canvas, parent: RecyclerView, state: RecyclerView.State) {
        paint.color = parent.context.getColor(R.color.token_border_secondary)
        for (line in lines(parent)) {
            rect.set(line)
            c.drawRect(rect, paint)
        }
    }
}

/** Whether the Inbox row in this list child shows as unread; null when it holds none. */
private fun View.showsUnread(): Boolean? = when (this) {
    is InboxItemView -> item?.unread ?: false
    is ViewGroup -> (0 until childCount).firstNotNullOfOrNull { getChildAt(it).showsUnread() }
    else -> null
}
