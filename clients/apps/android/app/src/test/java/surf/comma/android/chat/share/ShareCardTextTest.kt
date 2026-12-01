package surf.comma.android.chat.share

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What a share card takes of a selection and of the text around it. */
class ShareCardTextTest {
    /**
     * A selection inside a paragraph runs into the words beside it; one that ends its block stands apart from the
     * next.
     */
    @Test fun aSelectionKeepsHowItMeetsTheTextAroundIt() {
        val text = "OpenAI or Anthropic may have solved it.\n\nTerence Tao: ideally they would work together.\n\n• one\n• two"
        fun select(part: String) = ShareCardText.selection(text, text.indexOf(part), text.indexOf(part) + part.length)!!

        val inline = select("ropic may")
        assertEquals("ropic may", inline.selectedText)
        assertEquals("OpenAI or Anth", inline.beforeContext)
        assertEquals(ShareJoin.INLINE, inline.beforeJoin)
        assertEquals(ShareJoin.INLINE_SPACE, inline.afterJoin)
        assertEquals("have solved it.\n\nTerence Tao: ideally they would work together.\n\n• one\n• two", inline.afterContext)

        val block = select("have solved it.\n\nTerence Tao:")
        assertEquals("have solved it.\n\nTerence Tao:", block.selectedText)
        assertEquals(ShareJoin.INLINE_SPACE, block.beforeJoin)

        val whole = select("OpenAI or Anthropic may have solved it.")
        assertEquals(ShareJoin.PARAGRAPH, whole.beforeJoin)
        assertEquals(ShareJoin.PARAGRAPH, whole.afterJoin)

        assertNull(ShareCardText.selection("a  b", 1, 3))
    }

    /** The card shows about two lines of context on each side, cut at the selection's edge and never inside a word. */
    @Test fun contextIsBoundedAndCutCleanly() {
        val card = ShareCardText.plan(SelectionShare(
            selectedText = "ropic 可能已经在内部做出了他们手里的题，却没有公开。\n\n陶哲轩：理想情况下，科技公司应该在让机器自动生成证明之前，就和数学界合作。",
            beforeContext = "这是一段较长的前文背景，用来测试前文上下文会被干净地截取到约两行以内，同时保留紧贴选中起点的部分。OpenAI 或 Anth",
            afterContext = "完全不同。公司是在解数学题，可它们主要想做的是训练自己的模型，这与学界公开验证的激励机制存在根本冲突。",
            beforeJoin = ShareJoin.INLINE, afterJoin = ShareJoin.INLINE))
        assertTrue(card.beforeContext.endsWith("OpenAI 或 Anth"))
        assertTrue(ShareCardText.measureUnits(card.beforeContext) <= ShareCardText.CONTEXT_MAX_UNITS + 1)
        assertTrue(card.afterContext.startsWith("完全不同。"))
        assertTrue(ShareCardText.measureUnits(card.afterContext) <= ShareCardText.CONTEXT_MAX_UNITS)
        assertEquals(ShareJoin.INLINE, card.beforeJoin)

        val source = "International typographic design emphasizes grid discipline and asymmetrical clarity across editorial publications."
        val before = ShareCardText.trimBefore(source, 20.0)
        assertTrue(source.contains(" $before"))
        assertTrue(before.endsWith("publications."))
        val after = ShareCardText.trimAfter("Furthermore, disciplined whitespace anchors visual hierarchy across every responsive viewport.", 20.0)
        assertTrue(after.startsWith("Furthermore"))
        assertFalse(after.endsWith("anch"))
    }

    /** One card holds 600 visible characters; spaces and line breaks do not count. */
    @Test fun oneCardHoldsSixHundredVisibleCharacters() {
        val atLimit = "字".repeat(ShareCardText.MAX_CHARS)
        assertFalse(ShareCardText.exceedsLimit("$atLimit   \n\n  "))
        assertTrue(ShareCardText.exceedsLimit(atLimit + "字"))
    }
}
