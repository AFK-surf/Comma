package surf.comma.android.chat.live

import surf.comma.android.conversation.replyOf
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.model.MessageStatus
import surf.comma.android.chat.model.TimelineBlockKinds
import surf.comma.android.chat.render.MarkdownStyle
import surf.comma.android.chat.render.MarkdownTree
import surf.comma.android.chat.render.MessageActionLabels
import surf.comma.android.chat.render.MessageContent
import surf.comma.android.chat.render.messageActionsFor
import surf.comma.android.conversation.ConversationState
import surf.comma.android.conversation.display
import surf.comma.android.conversation.MessagePart
import surf.comma.android.conversation.ParticipantStatus
import surf.comma.android.conversation.PendingMessage
import surf.comma.android.conversation.PendingStatus
import surf.comma.android.conversation.ReplyDraft
import surf.comma.android.conversation.TimelineEntry
import surf.comma.android.tasks.TaskStatusBucket
import surf.comma.android.tasks.TaskSummary
import surf.comma.android.tasks.ui.KnownTasks

// Invented test data only.
class LiveTimelineTest {
    private fun block(type: String, configure: JSONObject.() -> Unit = {}) = JSONObject().put("type", type).apply(configure)
    private fun text(value: String) = block("text") { put("text", value) }

    private fun canonical(seq: Long, actor: String, vararg content: JSONObject, requestId: String? = null,
                          configure: JSONObject.() -> Unit = {}): TimelineEntry? {
        val json = JSONObject().put("message_id", "msg_$seq").put("seq", seq).put("actor_type", actor)
            .put("content", JSONArray(content.toList())).put("created_at", 1_700_000_000_000L + seq)
            .apply { requestId?.let { put("client_request_id", it) }; if (actor == "agent") put("agent_id", "agt_1") }
            .apply(configure)
        val display = display(json) ?: return null
        return TimelineEntry.Message(display.clientRequestId?.let { "r:$it" } ?: "m:${display.messageId}", display)
    }

    private fun pending(id: String, text: String, status: PendingStatus) =
        TimelineEntry.Pending("r:$id", PendingMessage(id, text, emptyList(), null, 5, status))

    private fun draft(text: String, ended: Boolean = false, draftId: String = "d1") = ReplyDraft("resp-1",
        listOf("msg_1"), draftId, 3, text, ended).let { TimelineEntry.Draft(it.key, it) }

    private fun state(vararg entries: TimelineEntry?, participant: ParticipantStatus? = null, awaiting: Boolean = false) =
        ConversationState(conversationId = "cnv_1", timeline = entries.filterNotNull(), participant = participant,
            reply = replyOf(participant, awaiting, entries.filterNotNull()))

    @Test fun `messages map to rows with roles, turns and design text`() {
        val rows = mapConversation(state(
            canonical(1, "user", text("hello"), requestId = "req-1"),
            canonical(2, "agent", text("**hi** there")),
        )).rows
        assertEquals(listOf(ChatRole.USER, ChatRole.AGENT), rows.map { it.role })
        assertEquals(listOf("hello", "hi there"), rows.map { it.text }) // A row says its words: the core parsed the Markdown.
        assertEquals(rows[0].turnId, rows[1].turnId)
        assertEquals(rowId("r:req-1#p0"), rows[0].id)
        assertEquals(rowId("m:msg_2#p0"), rows[1].id)
    }

    @Test fun `pending keeps its row id when it becomes the canonical message`() {
        // A send on its way also brings the typing bubble after it.
        val sending = mapConversation(state(pending("req-9", "hi", PendingStatus.SENDING))).rows.first()
        val confirmed = mapConversation(state(canonical(1, "user", text("hi"), requestId = "req-9"))).rows.single()
        assertEquals(sending.id, confirmed.id)
        assertEquals(MessageStatus.PENDING, sending.status)
        assertEquals(MessageStatus.COMPLETED, confirmed.status)
        assertEquals(sending.turnId, confirmed.turnId)
    }

    private val question get() = canonical(1, "user", text("q"), requestId = "req-1")
    private val active = ParticipantStatus("ptp_1", "active", "is searching the web", null, null, null)

    private fun assertTypingBubbleOnly(rows: List<surf.comma.android.chat.model.ChatMessage>) {
        val bubble = rows.single { it.cardKind == TimelineBlockKinds.LIVE_STATUS }
        assertEquals(rows.last(), bubble)
        assertEquals(ChatRole.AGENT, bubble.role)
        assertEquals("the waiting row carries no status text", "", bubble.text)
        assertNull(bubble.cardPayload)
    }

    @Test fun `a streamed draft is never shown, across reconnects or once it ends`() {
        val first = mapConversation(state(question, draft("Hel")))
        val reconnected = mapConversation(state(question, draft("Hello", draftId = "d2")))
        val ended = mapConversation(state(question, draft("Hello", ended = true)))
        listOf(first, reconnected, ended).forEach { timeline ->
            assertTrue(timeline.rows.none { it.text.startsWith("Hel") })
            assertTrue(timeline.rows.none { it.status == MessageStatus.STREAMING })
        }
        assertTypingBubbleOnly(first.rows.drop(1))
        assertEquals("the same bubble across a reconnect", first.rows, reconnected.rows)
        assertEquals("an ended draft on its own shows nothing", listOf("q"), ended.rows.map { it.text })
    }

    @Test fun `every waiting state shows the typing bubble and no status text`() {
        // Sent, no reply yet.
        assertTypingBubbleOnly(mapConversation(state(pending("req-2", "q", PendingStatus.SENDING), awaiting = true)).rows)
        // The agent is active, whatever it reports doing.
        assertTypingBubbleOnly(mapConversation(state(question, participant = active)).rows)
        assertTypingBubbleOnly(mapConversation(state(question, participant = active.copy(status = "is working"))).rows)
        // A draft has started without text.
        assertTypingBubbleOnly(mapConversation(state(question, draft(""))).rows)
        assertTypingBubbleOnly(mapConversation(state(question, draft("  \n"), participant = active)).rows)
    }

    @Test fun `the typing bubble keeps one row id across the waiting states`() {
        val awaiting = mapConversation(state(question, awaiting = true)).rows.last()
        val working = mapConversation(state(question, participant = active)).rows.last()
        val drafting = mapConversation(state(question, draft(""), participant = active)).rows.last()
        assertEquals(awaiting, working)
        assertEquals(awaiting, drafting)
    }

    @Test fun `the typing bubble stays while the draft streams, and leaves when the message lands or the agent stops`() {
        val streaming = mapConversation(state(question, draft("Answer"), participant = active, awaiting = true)).rows
        assertTypingBubbleOnly(streaming.drop(1))
        assertTrue(streaming.none { it.text == "Answer" })
        val landed = mapConversation(state(question, canonical(2, "agent", text("Answer")),
            participant = active.copy(state = "stopped"))).rows
        assertTrue(landed.none { it.cardKind == TimelineBlockKinds.LIVE_STATUS })
        assertEquals("Answer", landed.last().text)
        val stopped = mapConversation(state(question, participant = active.copy(state = "stopped"))).rows
        assertTrue(stopped.none { it.cardKind == TimelineBlockKinds.LIVE_STATUS })
        val ended = mapConversation(state(question, draft("", ended = true))).rows
        assertTrue(ended.none { it.cardKind == TimelineBlockKinds.LIVE_STATUS })
    }

    @Test fun `an agent its own loop woke shows no typing bubble under a finished reply`() {
        // The participant frame the server sends when the agent's loop, not a message, wakes it.
        val woke = active.copy(status = "is thinking...", loopWake = true)
        val replied = state(question, canonical(2, "agent", text("done")), participant = woke)
        val rows = mapConversation(replied).rows
        assertTrue("no typing bubble", rows.none { it.cardKind == TimelineBlockKinds.LIVE_STATUS })
        assertEquals("the finished reply ends the list", "done", rows.last().text)
        // Without the loop wake the agent is working on a message, and the bubble stays.
        assertTypingBubbleOnly(mapConversation(state(question, participant = woke.copy(loopWake = false))).rows)
    }

    @Test fun `failed send keeps its row and maps back to its original request id`() {
        val sending = mapConversation(state(pending("req-fail", "hello", PendingStatus.SENDING)))
        val timeline = mapConversation(state(pending("req-fail", "hello", PendingStatus.FAILED)))
        val row = timeline.rows.single()
        assertEquals(sending.rows.first().id, row.id)
        assertEquals(MessageStatus.FAILED, row.status)
        assertEquals("req-fail", timeline.retryTargets[row.id])
        // No buttons: the failure mark and note beside the bubble open the options.
        assertTrue(messageActionsFor(row, MessageActionLabels()).isEmpty())
        assertTrue(sending.retryTargets.isEmpty())
    }

    @Test fun `a participant error becomes one reply error card with its issue`() {
        val error = ParticipantStatus("ptp_1", "error", "failed", "Model quota exceeded\nstack trace line", null, null)
        val rows = mapConversation(state(canonical(1, "user", text("q"), requestId = "req-1"), participant = error)).rows
        val card = rows.last()
        assertEquals(TimelineBlockKinds.REPLY_ERROR, card.cardKind)
        assertEquals("回复出错了", card.text)
        assertEquals("Model quota exceeded", card.cardPayload)
        assertFalse(card.retryable)
        assertTrue(rows.none { it.cardKind == TimelineBlockKinds.LIVE_STATUS })
        val withoutIssue = mapConversation(state(canonical(1, "user", text("q"), requestId = "req-1"),
            participant = error.copy(issue = null))).rows.last()
        assertEquals("请稍后再试。", withoutIssue.cardPayload)
        assertTrue(messageActionsFor(card, MessageActionLabels()).isEmpty())
    }

    @Test fun `a system message is a status line, not an agent bubble`() {
        val rows = mapConversation(state(canonical(6, "system", text("Workspace is ready")))).rows
        assertEquals(listOf("Workspace is ready"), rows.map { it.text })
        assertEquals(ChatRole.SYSTEM, rows.single().role)
    }

    @Test fun `task references, attachments and interactive content become their own rows in order`() {
        val entry = canonical(2, "agent",
            text("Created "),
            block("conversation_ref") { put("presentation", "inline"); put("kind", "agent_task"); put("conversation_id", "cnv_task") },
            text(" for you."),
            block("dynamic_ui") { put("summary", "A chart of sales") },
            block("image") { put("file_name", "chart.png"); put("width", 800); put("height", 400) },
            block("file") { put("path", "/files/report.pdf") },
        )
        val labels = LiveLabels(task = "Untitled fixture task")
        val rows = mapConversation(state(entry), labels).rows
        assertEquals(listOf(null, LiveRowKinds.INTERACTIVE_SUMMARY, LiveRowKinds.ATTACHMENT,
            LiveRowKinds.ATTACHMENT), rows.map { it.cardKind })
        assertEquals("Created ${labels.task} for you.", rows[0].text)
        assertEquals("A chart of sales", rows[1].text)
        val image = LiveRowKinds.decodeAttachment(rows[2].cardPayload)
        assertFalse(image.image) // No source: an unavailable file card, even with image dimensions.
        assertEquals(800, image.widthPx)
        assertEquals(400, image.heightPx)
        val file = LiveRowKinds.decodeAttachment(rows[3].cardPayload)
        assertFalse(file.image)
        assertEquals("report.pdf", file.name)
        assertEquals(rows.size, rows.map { it.id }.toSet().size)
    }

    @Test fun `inline tasks keep surrounding text and exact title links in both mapping paths`() {
        val title = "Review files"
        val chip = block("conversation_ref") {
            put("presentation", "inline"); put("kind", "agent_task")
            put("conversation_id", "cnv_a"); put("title", title)
        }
        for ((before, after) in listOf("稍后告诉你结果。（处理中：" to "）", "见 " to "。")) {
            val entry = canonical(2, "agent", text(before), chip, text(after)) as TimelineEntry.Message
            for (message in listOf(entry.message, entry.message.copy(markdown = null))) {
                val row = mapConversation(state(entry.copy(message = message))).rows.single()
                assertNull(row.cardKind)
                assertEquals(before + title + after, row.text)
                val block = surf.comma.android.chat.render.MarkdownTree.blocks(JSONArray(row.markdown)).single()
                    as surf.comma.android.chat.render.MessageContent.Paragraph
                val link = block.text.spans.single { it.href != null }
                assertEquals(surf.comma.android.chat.render.MarkdownStyle.LINK, link.style)
                assertEquals("comma:task/cnv_a", link.href)
                assertEquals(title, block.text.text.substring(link.start, link.end))
                assertEquals(row.text, entryText(state(entry.copy(message = message)), entry.key))
            }
        }
    }

    @Test fun `a standalone task keeps its card and trailing punctuation in both mapping paths`() {
        val chip = block("conversation_ref") {
            put("presentation", "inline"); put("kind", "agent_task"); put("conversation_id", "cnv_a")
        }
        val entry = canonical(2, "agent", chip, text("。")) as TimelineEntry.Message
        for (message in listOf(entry.message, entry.message.copy(markdown = null))) {
            val row = mapConversation(state(entry.copy(message = message))).rows.single()
            assertEquals(LiveRowKinds.TASK_REF, row.cardKind)
            assertEquals("。", LiveRowKinds.decodeTask(row.cardPayload).suffix)
        }
        assertEquals(3, attachedPunctuationLength("?!) and more"))
        assertEquals(0, attachedPunctuationLength("word."))
    }

    /** A task chip as the server sends one inside a reply's text, without a title unless [configure] gives it one. */
    private fun inlineChip(configure: JSONObject.() -> Unit = {}) = block("conversation_ref") {
        put("presentation", "inline"); put("kind", "agent_task"); put("conversation_id", "cnv_a"); configure()
    }

    /** Each link in [row]'s text: where it goes, and the words it shows. */
    private fun links(row: surf.comma.android.chat.model.ChatMessage): List<Pair<String?, String>> =
        MarkdownTree.blocks(JSONArray(row.markdown)).flatMap { block ->
            val text = when (block) {
                is MessageContent.Paragraph -> block.text
                is MessageContent.ListItem -> block.text
                is MessageContent.Heading -> block.text
                else -> return@flatMap emptyList()
            }
            text.spans.filter { it.style == MarkdownStyle.LINK }.map { it.href to text.text.substring(it.start, it.end) }
        }

    private val shipped = TaskSummary("cnv_a", "Ship the report", TaskStatusBucket.IN_PROGRESS)

    @Test fun `a task in running text is titled by the task directory, then by its chip, then as a task`() {
        val directory = KnownTasks(summaries = mapOf("cnv_a" to shipped))
        val untitled = canonical(2, "agent", text("见 "), inlineChip(), text("。")) as TimelineEntry.Message
        val titled = canonical(2, "agent", text("见 "), inlineChip { put("title", "Review files") }, text("。")) as TimelineEntry.Message
        for ((entry, known, title) in listOf(
            Triple(untitled, directory, "Ship the report"),
            Triple(untitled, KnownTasks(), LiveLabels().task),
            Triple(titled, KnownTasks(), "Review files"),
            Triple(titled, directory, "Ship the report"),
            Triple(titled, KnownTasks(summaries = mapOf("cnv_a" to shipped.copy(title = " "))), "Review files"),
        )) for (message in listOf(entry.message, entry.message.copy(markdown = null))) {
            val row = mapConversation(state(entry.copy(message = message)), tasks = known).rows.single()
            assertNull(row.cardKind)
            assertEquals("见 $title。", row.text)
            assertEquals(listOf("comma:task/cnv_a" to title), links(row))
        }
    }

    @Test fun `a task in running text that cannot be opened is plain words, as its card would say`() {
        val entry = canonical(2, "agent", text("见 "), inlineChip(), text("。")) as TimelineEntry.Message
        fun chipped(change: (MessagePart.TaskChip) -> MessagePart.TaskChip) =
            entry.message.copy(parts = entry.message.parts.map { if (it is MessagePart.TaskChip) change(it) else it })
        for ((message, known) in listOf(
            // Withdrawn, or not an Agent task.
            chipped { it.copy(conversationId = null, unavailable = true) } to KnownTasks(),
            chipped { it.copy(conversationId = null) } to KnownTasks(),
            chipped { it.copy(conversationId = "") } to KnownTasks(),
            // The server answered and has no such task.
            entry.message to KnownTasks(confirmed = setOf("cnv_a")),
        )) for (shown in listOf(message, message.copy(markdown = null))) {
            val row = mapConversation(state(entry.copy(message = shown)), tasks = known).rows.single()
            assertNull(row.cardKind)
            assertEquals("见 ${LiveLabels().taskUnavailable}。", row.text)
            assertEquals(emptyList<Pair<String?, String>>(), links(row))
        }
    }

    @Test fun `a task in a list item or a heading is a link in its text`() {
        val known = KnownTasks(summaries = mapOf("cnv_a" to shipped))
        val listed = mapConversation(state(canonical(2, "agent", text("- 已创建 "), inlineChip())), tasks = known).rows.single()
        assertEquals("已创建 Ship the report", (MarkdownTree.blocks(JSONArray(listed.markdown)).single() as MessageContent.ListItem).text.text)
        assertEquals(listOf("comma:task/cnv_a" to "Ship the report"), links(listed))

        val heading = mapConversation(state(canonical(2, "agent", text("## "), inlineChip(), text(" 进度")))).rows.single()
        assertEquals("${LiveLabels().task} 进度", (MarkdownTree.blocks(JSONArray(heading.markdown)).single() as MessageContent.Heading).text.text)
        assertEquals(listOf("comma:task/cnv_a" to LiveLabels().task), links(heading))

        val missing = mapConversation(state(canonical(2, "agent", text("- 已创建 "), inlineChip())),
            tasks = KnownTasks(confirmed = setOf("cnv_a"))).rows.single()
        assertEquals("已创建 ${LiveLabels().taskUnavailable}", missing.text)
        assertEquals(emptyList<Pair<String?, String>>(), links(missing))
    }

    @Test fun `text without a parsed tree breaks into paragraphs at blank lines, without blank space at the break`() {
        for (written in listOf("a\n\n\nb", "a \n\n b")) {
            val row = mapConversation(state(canonical(1, "user", text(written), requestId = "req-1"))).rows.single()
            val tree = JSONArray(row.markdown)
            assertEquals(listOf(listOf("a"), listOf("b")), (0 until tree.length()).map { at ->
                val paragraph = tree.getJSONArray(at)
                assertEquals("p", paragraph.getString(0))
                paragraph.getJSONArray(1).let { words -> (0 until words.length()).map(words::getString) }
            })
            assertEquals("a\n\nb", row.text)
        }
    }

    @Test fun `a task payload without a suffix still decodes`() {
        val legacy = listOf("cnv_a", "Title", "done", "0").joinToString("\u001F")
        val task = LiveRowKinds.decodeTask(legacy)
        assertEquals("cnv_a", task.conversationId)
        assertEquals("", task.suffix)
    }

    @Test fun `structured attachments route to images videos and files and preserve original block identities`() {
        val ref = JSONObject().put("kind", "blob").put("uuid", "a".repeat(32)).put("hash", "b".repeat(64)).put("size", 200)
        val entry = canonical(4, "agent", text("Here"),
            block("image") { put("file_name", "photo.png"); put("mime_type", "image/png"); put("blob_ref", ref); put("width", 800); put("height", 400) },
            block("file") { put("file_name", "clip.webm"); put("mime_type", "video/webm"); put("blob_ref", ref) },
            block("file") { put("file_name", "page.svg"); put("mime_type", "image/svg+xml"); put("blob_ref", ref) },
            block("image") { put("file_name", "mismatch.jpg"); put("mime_type", "image/png"); put("blob_ref", ref) },
            block("file") { put("file_name", "big.mp4"); put("blob_ref", ref); put("size", 10000001) },
            block("file") { put("file_name", "workspace.pdf"); put("path", "/reports/workspace.pdf") },
        )
        val rows = mapConversation(state(entry)).rows.drop(1)
        assertEquals(listOf("IMAGE", "VIDEO", "FILE", "FILE", "VIDEO", "FILE"), rows.map { it.attachment!!.display.name })
        val image = rows[0].attachment!!
        assertEquals(surf.comma.android.media.ImageDimensions(800, 400), image.dimensions)
        assertEquals(1, image.gallery.size)
        assertEquals(0, image.galleryIndex)
        assertEquals(rowId("m:msg_4#a1"), rows[0].id)
        assertEquals(rowId("m:msg_4#a2"), rows[1].id)
        val imageSource = image.file.source as surf.comma.android.media.MediaSource.MessageAttachment
        assertEquals(1, imageSource.index)
        assertEquals("a".repeat(32), imageSource.ref?.uuid)
        assertNull(rows.last().attachment!!.file.source)
    }

    @Test fun `non-downloadable blob attachment falls back to AgentResource`() {
        val attachment = surf.comma.android.conversation.MessageAttachment(
            blockType = "image",
            blockIndex = -1,
            fileName = "mirrored.png",
            title = null,
            mimeType = "image/png",
            size = 200,
            workspacePath = null,
            widthPx = 100,
            heightPx = 100,
            blobRef = surf.comma.android.conversation.BlobRef("a".repeat(32), "b".repeat(64), 200),
            agentId = "agt_router",
            downloadable = false,
        )
        val routed = attachment.toChatAttachment("cnv_home", "msg_1", "image")
        assertTrue(routed.file.source is surf.comma.android.media.MediaSource.AgentResource)
    }

    @Test fun `collaborative task timeline propagates host groupId onto attachment and workspace file sources`() {
        val ref = JSONObject().put("kind", "blob").put("uuid", "a".repeat(32)).put("hash", "b".repeat(64)).put("size", 200)
        val path = "/task/cnv_1/uploads/abcdefghijklmnopqrstuv-shot.png"
        val confirmedFile = surf.comma.android.conversation.WorkspaceFile("shot.png", path, "image/png", 200, 120, 60)
        val confirmedMsg = canonical(9, "agent", text("Here"),
            block("file") { put("file_name", "agent-shot.png"); put("mime_type", "image/png"); put("blob_ref", ref) },
        ) as TimelineEntry.Message
        val confirmedWithFile = TimelineEntry.Message(
            confirmedMsg.key,
            confirmedMsg.message.copy(workspaceFiles = listOf(confirmedFile)),
        )
        val pendingWithFile = TimelineEntry.Pending(
            "p:req-1",
            PendingMessage(
                clientRequestId = "req-1",
                text = "uploading",
                workspaceFiles = listOf(confirmedFile),
                replyToMessageId = null,
                createdAt = 100L,
                status = PendingStatus.SENDING,
            ),
        )
        val rows = mapConversation(state(confirmedWithFile, pendingWithFile).copy(groupId = "grp_host_b")).rows
        val confirmedRow = rows.single { it.status == MessageStatus.COMPLETED && it.attachments.isNotEmpty() }
        val imageSource = confirmedRow.attachments.single { it.file.fileName == "agent-shot.png" }
            .file.source as surf.comma.android.media.MediaSource.MessageAttachment
        val confirmedUploadSource = confirmedRow.attachments.single { it.file.fileName == "shot.png" }
            .file.source as surf.comma.android.media.MediaSource.UploadedFile
        val pendingUploadSource = rows.single { it.status == MessageStatus.PENDING && it.attachment != null }
            .attachment!!.file.source as surf.comma.android.media.MediaSource.UploadedFile
        assertEquals("grp_host_b", imageSource.groupId)
        assertEquals("grp_host_b", confirmedUploadSource.groupId)
        assertEquals(confirmedUploadSource, pendingUploadSource)
    }

    @Test fun `multiple images in one message group into one row with non-image attachments below`() {
        val ref = JSONObject().put("kind", "blob").put("uuid", "a".repeat(32)).put("hash", "b".repeat(64)).put("size", 200)
        val entry = canonical(5, "agent", text("Here"),
            block("image") { put("file_name", "img1.png"); put("mime_type", "image/png"); put("blob_ref", ref); put("width", 800); put("height", 600) },
            block("file") { put("file_name", "spec.pdf"); put("mime_type", "application/pdf"); put("blob_ref", ref) },
            block("image") { put("file_name", "img2.png"); put("mime_type", "image/png"); put("blob_ref", ref); put("width", 600); put("height", 800) },
            block("image") { put("file_name", "img3.png"); put("mime_type", "image/png"); put("blob_ref", ref); put("width", 900); put("height", 900) },
        )
        val rows = mapConversation(state(entry)).rows
        assertEquals(3, rows.size) // text + 1 image group row + 1 file row below
        assertEquals("Here", rows[0].text)
        assertEquals(LiveRowKinds.ATTACHMENT, rows[1].cardKind)
        assertEquals(3, rows[1].attachments.size)
        assertEquals(listOf("img1.png", "img2.png", "img3.png"), rows[1].attachments.map { it.file.displayName })
        assertEquals(listOf(0, 1, 2), rows[1].attachments.map { it.galleryIndex })
        assertEquals(LiveRowKinds.ATTACHMENT, rows[2].cardKind)
        assertEquals("spec.pdf", rows[2].attachment!!.file.displayName)
        assertTrue(rows[2].attachments.isEmpty())
    }

    @Test fun `interactive content without a summary says it is unavailable`() {
        val rows = mapConversation(state(canonical(2, "agent", block("dynamic_ui") { put("ui_ref", "u1") }))).rows
        assertEquals("交互内容暂不可用", rows.single().text)
    }

    @Test fun `every message row knows the entry it came from, with that entry's whole text`() {
        val chip = block("conversation_ref") {
            put("presentation", "inline"); put("kind", "agent_task"); put("conversation_id", "cnv_a"); put("title", "Plan")
        }
        val st = state(
            canonical(1, "user", text("hello"), requestId = "req-1"),
            canonical(2, "agent", text("Made "), chip, text(" for you.")),
            pending("req-3", "  later  ", PendingStatus.SENDING),
        )
        val timeline = mapConversation(st)
        val entries = timeline.rows.map { timeline.rowEntries[it.id] }
        // The typing bubble after the send on its way comes from no entry.
        assertEquals(listOf("r:req-1", "m:msg_2", "r:req-3", null), entries)
        assertEquals("Made Plan for you.", entryText(st, "m:msg_2"))
        assertEquals("later", entryText(st, "r:req-3"))
        assertNull(entryText(st, "m:missing"))
    }

    @Test fun `assistant reply quotes its target when another thread intervenes or target is off-page`() {
        val ref = JSONObject().put("kind", "blob").put("uuid", "a".repeat(32)).put("hash", "b".repeat(64)).put("size", 200)
        val st = state(
            canonical(1, "user", text("Generate\n  two   light-mode screenshots"), requestId = "req-1"),
            canonical(2, "agent", text("First answer"), configure = {
                put("reply_to_message_id", "msg_1"); put("thread_root_message_id", "msg_1")
            }),
            canonical(3, "user", text("Does the private extension need review?"), requestId = "req-2"),
            canonical(4, "agent", text("Second answer"), configure = {
                put("reply_to_message_id", "msg_3"); put("thread_root_message_id", "msg_3")
            }),
            canonical(5, "agent", text("Here"),
                block("image") { put("file_name", "shot.png"); put("mime_type", "image/png"); put("blob_ref", ref); put("width", 800); put("height", 600) },
                configure = { put("reply_to_message_id", "msg_1"); put("thread_root_message_id", "msg_1") }),
            canonical(6, "agent", text("Later answer"), configure = {
                put("reply_to_message_id", "msg_1"); put("thread_root_message_id", "msg_1")
            }),
            canonical(7, "agent", text("Old answer"), configure = {
                put("reply_to_message_id", "msg_old"); put("thread_root_message_id", "msg_old")
            }),
        )
        val timeline = mapConversation(st)
        val byText = timeline.rows.filter { it.text.isNotEmpty() }.associateBy { it.text }
        // Uninterrupted replies immediately following their prompt show no preview.
        assertNull(byText["First answer"]!!.replyPreviewText)
        assertNull(byText["Second answer"]!!.replyPreviewText)
        // Interrupted reply resuming msg_1 quotes msg_1 collapsed to one line and points at its entry key.
        val resumed = byText["Here"]!!
        assertEquals("Generate two light-mode screenshots", resumed.replyPreviewText)
        assertEquals("r:req-1", resumed.replyPreviewTargetKey)
        assertEquals("msg_1", resumed.replyPreviewTargetMessageId)
        // Only the first row of a multi-row reply carries the preview; its attachment row does not.
        val imageRow = timeline.rows.single { it.cardKind == LiveRowKinds.ATTACHMENT }
        assertNull(imageRow.replyPreviewText)
        // A second consecutive bubble in the same thread does not repeat the preview.
        assertNull(byText["Later answer"]!!.replyPreviewText)
        // Off-page target falls back to the load-earlier label and preserves target message id.
        val offPage = byText["Old answer"]!!
        assertEquals("加载更早的消息", offPage.replyPreviewText)
        assertNull(offPage.replyPreviewTargetKey)
        assertEquals("msg_old", offPage.replyPreviewTargetMessageId)
        assertEquals("r:req-1", timeline.messageEntries["msg_1"])
    }

    @Test fun `reply preview collapses whitespace, caps at 180 chars, and labels attachment-only targets`() {
        val long = "word \n\t ".repeat(60)
        assertEquals(180, collapseReplyQuote(long).length)
        assertEquals("one two three", collapseReplyQuote("  one\n\ntwo   three  "))

        val ref = JSONObject().put("kind", "blob").put("uuid", "a".repeat(32)).put("hash", "b".repeat(64)).put("size", 200)
        val st = state(
            canonical(1, "user", block("file") { put("file_name", "spec.pdf"); put("mime_type", "application/pdf"); put("blob_ref", ref) }),
            canonical(2, "agent", text("Hello")),
            canonical(3, "agent", text("Answer"), configure = {
                put("reply_to_message_id", "msg_1"); put("thread_root_message_id", "msg_1")
            }),
        )
        val rows = mapConversation(st).rows
        val reviewed = rows.single { it.text == "Answer" }
        assertEquals("附件", reviewed.replyPreviewText)
        assertEquals("m:msg_1", reviewed.replyPreviewTargetKey)
    }

    @Test fun `off-window reply uses server replyPreview excerpt and strips markdown framing`() {
        assertEquals(
            "Check docs and foo_bar_baz now",
            collapseReplyQuote("# **Check** [docs](https://example.com) and `foo_bar_baz` *now*"),
        )
        assertEquals("Quoted line", collapseReplyQuote("> Quoted line"))

        val st = state(
            canonical(1, "agent", text("First answer"), configure = {
                put("reply_to_message_id", "msg_old_1")
                put("thread_root_message_id", "msg_old_1")
                put(
                    "reply_preview",
                    JSONObject()
                        .put("message_id", "msg_old_1")
                        .put("role", "user")
                        .put("actor_type", "user")
                        .put("text", "帮我生成两张 App 浅色模式对比截图"),
                )
            }),
            canonical(2, "agent", text("Second answer"), configure = {
                put("reply_to_message_id", "msg_old_2")
                put("thread_root_message_id", "msg_old_2")
                put(
                    "reply_preview",
                    JSONObject()
                        .put("message_id", "msg_old_2")
                        .put("role", "user")
                        .put("actor_type", "user")
                        .put("text", "")
                        .put("attachment_name", "spec.pdf"),
                )
            }),
            canonical(3, "agent", text("Later answer"), configure = {
                put("reply_to_message_id", "msg_old_3")
                put("thread_root_message_id", "msg_old_3")
                put(
                    "reply_preview",
                    JSONObject()
                        .put("message_id", "msg_old_3")
                        .put("role", "user")
                        .put("actor_type", "user")
                        .put("text", ""),
                )
            }),
            canonical(4, "agent", text("Old answer"), configure = {
                put("reply_to_message_id", "msg_old_4")
                put("thread_root_message_id", "msg_old_4")
                put(
                    "reply_preview",
                    JSONObject()
                        .put("message_id", "msg_other")
                        .put("role", "user")
                        .put("actor_type", "user")
                        .put("text", "Should ignore"),
                )
            }),
        )
        val byText = mapConversation(st).rows.filter { it.text.isNotEmpty() }.associateBy { it.text }
        assertEquals("帮我生成两张 App 浅色模式对比截图", byText["First answer"]!!.replyPreviewText)
        assertNull(byText["First answer"]!!.replyPreviewTargetKey)
        assertEquals("msg_old_1", byText["First answer"]!!.replyPreviewTargetMessageId)
        assertEquals("spec.pdf", byText["Second answer"]!!.replyPreviewText)
        assertEquals("附件", byText["Later answer"]!!.replyPreviewText)
        assertEquals("加载更早的消息", byText["Old answer"]!!.replyPreviewText)
    }

    @Test fun `more than two agent_task refs collapse into a single task list row`() {
        val twoRefs = canonical(1, "agent", text("First answer"),
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t1"); put("title", "One") },
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t2"); put("title", "Two") },
        )
        val fourRefs = canonical(2, "agent", text("Second answer"),
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t1"); put("title", "One") },
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t2"); put("title", "Two") },
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t3"); put("title", "Three") },
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t4"); put("title", "Four") },
        )
        val rows = mapConversation(state(twoRefs, fourRefs)).rows
        assertEquals(
            listOf(null, LiveRowKinds.TASK_REF, LiveRowKinds.TASK_REF, null, LiveRowKinds.TASK_LIST),
            rows.map { it.cardKind },
        )
        val listed = LiveRowKinds.decodeTaskList(rows.last().cardPayload)
        assertEquals(listOf("t1", "t2", "t3", "t4"), listed.map { it.conversationId })
    }

    @Test fun `three or more inline tasks promote to a list row and strip bare inline task bullets`() {
        val inlineBullets = JSONArray()
            .put(JSONArray().put("p").put(JSONArray().put("Here are the recent tasks:")))
            .put(JSONArray().put("list").put(JSONArray()
                .put(JSONArray().put("li").put(JSONArray()
                    .put(JSONArray().put("comma-inline").put(JSONObject().put("key", "element-1")))))
                .put(JSONArray().put("li").put(JSONArray()
                    .put(JSONArray().put("comma-inline").put(JSONObject().put("key", "element-3")))))
                .put(JSONArray().put("li").put(JSONArray()
                    .put(JSONArray().put("comma-inline").put(JSONObject().put("key", "element-5")))))))
            .toString()
        val base = (canonical(10, "agent", text("First answer")) as TimelineEntry.Message).message
        val earlier = base.copy(
            messageId = "msg_earlier_pair",
            parts = listOf(
                MessagePart.TaskChip("t1", "One", "active", null, false),
                MessagePart.TaskChip("t2", "Two", "completed", null, false),
            ),
            markdown = null,
        )
        val msg = base.copy(
            messageId = "msg_inline_list",
            parts = listOf(
                MessagePart.Text("Here are the recent tasks:\n- "),
                MessagePart.TaskChip("t1", "One", "active", null, false),
                MessagePart.Text("\n- "),
                MessagePart.TaskChip("t2", "Two", "completed", null, false),
                MessagePart.Text("\n- "),
                MessagePart.TaskChip("t3", "Three", "ready_for_review", null, false),
            ),
            markdown = inlineBullets,
        )
        val rows = mapConversation(state(
            TimelineEntry.Message("m:msg_earlier_pair", earlier),
            TimelineEntry.Message("m:msg_inline_list", msg),
        )).rows
        val listRow = rows.last()
        assertEquals(LiveRowKinds.TASK_LIST, listRow.cardKind)
        val textRow = rows[rows.lastIndex - 1]
        val blocks = MarkdownTree.blocks(JSONArray(textRow.markdown))
        assertEquals(1, blocks.size)
        assertEquals("Here are the recent tasks:", (blocks[0] as MessageContent.Paragraph).text.text)
        assertEquals(listOf("t1", "t2", "t3"), LiveRowKinds.decodeTaskList(listRow.cardPayload).map { it.conversationId })
    }

    @Test fun `strips bare two-task inline bullet list when block refs already present both cards`() {
        val inlineBullets = JSONArray()
            .put(JSONArray().put("p").put(JSONArray().put("Created two tasks:")))
            .put(JSONArray().put("list").put(JSONArray()
                .put(JSONArray().put("li").put(JSONArray()
                    .put(JSONArray().put("comma-inline").put(JSONObject().put("key", "element-1")))))
                .put(JSONArray().put("li").put(JSONArray()
                    .put(JSONArray().put("comma-inline").put(JSONObject().put("key", "element-3")))))))
            .toString()
        val base = (canonical(20, "agent", text("First answer"),
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t1"); put("title", "One") },
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t2"); put("title", "Two") },
        ) as TimelineEntry.Message).message
        val msg = base.copy(
            parts = listOf(
                MessagePart.Text("Created two tasks:\n- "),
                MessagePart.TaskChip("t1", "One", "active", null, false),
                MessagePart.Text("\n- "),
                MessagePart.TaskChip("t2", "Two", "completed", null, false),
            ),
            markdown = inlineBullets,
        )
        val rows = mapConversation(state(TimelineEntry.Message("m:two_refs", msg))).rows
        assertEquals(listOf(null, LiveRowKinds.TASK_REF, LiveRowKinds.TASK_REF), rows.map { it.cardKind })
        val blocks = MarkdownTree.blocks(JSONArray(rows[0].markdown))
        assertEquals(1, blocks.size)
        assertEquals("Created two tasks:", (blocks[0] as MessageContent.Paragraph).text.text)
    }

    @Test fun `repeated 2-item bare inline bullet list promotes to cards and strips inline bullets`() {
        val inlineBullets = JSONArray()
            .put(JSONArray().put("p").put(JSONArray().put("Here are those two tasks again:")))
            .put(JSONArray().put("list").put(JSONArray()
                .put(JSONArray().put("li").put(JSONArray()
                    .put(JSONArray().put("comma-inline").put(JSONObject().put("key", "element-1")))))
                .put(JSONArray().put("li").put(JSONArray()
                    .put(JSONArray().put("comma-inline").put(JSONObject().put("key", "element-3")))))))
            .toString()
        val earlier = canonical(30, "agent", text("First answer"),
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t1"); put("title", "One") },
            block("conversation_ref") { put("kind", "agent_task"); put("conversation_id", "t2"); put("title", "Two") },
        ) as TimelineEntry.Message
        val repeated = earlier.message.copy(
            messageId = "msg_repeat_two",
            refs = emptyList(),
            parts = listOf(
                MessagePart.Text("Here are those two tasks again:\n- "),
                MessagePart.TaskChip("t1", "One", "active", null, false),
                MessagePart.Text("\n- "),
                MessagePart.TaskChip("t2", "Two", "completed", null, false),
            ),
            markdown = inlineBullets,
        )
        val rows = mapConversation(state(earlier, TimelineEntry.Message("m:msg_repeat_two", repeated))).rows
        // Earlier message: text + 2 cards. Repeated message: intro text + 2 promoted cards (bare bullet list stripped).
        val repeatedRows = rows.drop(3)
        assertEquals(listOf(null, LiveRowKinds.TASK_REF, LiveRowKinds.TASK_REF), repeatedRows.map { it.cardKind })
        val blocks = MarkdownTree.blocks(JSONArray(repeatedRows[0].markdown))
        assertEquals(1, blocks.size)
        assertEquals("Here are those two tasks again:", (blocks[0] as MessageContent.Paragraph).text.text)
        assertEquals(
            listOf("t1", "t2"),
            repeatedRows.drop(1).map { LiveRowKinds.decodeTask(it.cardPayload).conversationId },
        )
    }

    @Test fun `quick chat user message groups 3+ tasks while another member user message does not`() {
        val baseUser = (canonical(40, "user", text("hello"), requestId = "req-qc") as TimelineEntry.Message).message
        val threeRefs = listOf(
            surf.comma.android.conversation.ConversationRef("t1", "agent_task", "One", "active", null),
            surf.comma.android.conversation.ConversationRef("t2", "agent_task", "Two", "active", null),
            surf.comma.android.conversation.ConversationRef("t3", "agent_task", "Three", "active", null),
        )
        val quickChat = baseUser.copy(
            messageId = "msg_qc",
            createdBy = "u_self",
            messageType = "quick_chat",
            refs = threeRefs,
        )
        val otherMember = baseUser.copy(
            messageId = "msg_other",
            createdBy = "u_peer",
            messageType = null,
            refs = threeRefs,
        )
        val writers = MessageWriters(selfId = "u_self", task = true)
        val quickRows = mapConversation(state(TimelineEntry.Message("m:msg_qc", quickChat)), writers = writers).rows
        assertEquals(listOf(null, LiveRowKinds.TASK_LIST), quickRows.map { it.cardKind })
        assertEquals(listOf("t1", "t2", "t3"), LiveRowKinds.decodeTaskList(quickRows.last().cardPayload).map { it.conversationId })

        val otherRows = mapConversation(state(TimelineEntry.Message("m:msg_other", otherMember)), writers = writers).rows
        assertEquals(
            listOf(null, LiveRowKinds.TASK_REF, LiveRowKinds.TASK_REF, LiveRowKinds.TASK_REF),
            otherRows.map { it.cardKind },
        )
    }

    @Test fun `mini app build task shows building placeholder and upgrades in place to launch card`() {
        val base = (canonical(41, "agent", text("**hi** there")) as TimelineEntry.Message).message
        val msg = base.copy(
            messageId = "msg_ma",
            refs = listOf(surf.comma.android.conversation.ConversationRef("t_app", "agent_task", "Build Sketchpad", "active", null)),
        )
        val building = TaskSummary(
            id = "t_app",
            title = "Build Sketchpad",
            bucket = TaskStatusBucket.IN_PROGRESS,
            progress = "Packaging bundle",
            miniApp = surf.comma.android.tasks.TaskMiniApp("app_1", "Sketchpad", 0),
        )
        val buildingRows = mapConversation(
            state(TimelineEntry.Message("m:msg_ma", msg)),
            tasks = KnownTasks(summaries = mapOf("t_app" to building)),
        ).rows
        assertEquals(listOf(null, LiveRowKinds.TASK_REF, LiveRowKinds.MINI_APP_BUILDING), buildingRows.map { it.cardKind })
        val buildingJson = JSONObject(buildingRows.last().cardPayload.orEmpty())
        assertEquals("Sketchpad", buildingJson.optString("name"))
        assertEquals("Packaging bundle", buildingJson.optString("status"))

        val deployed = building.copy(
            bucket = TaskStatusBucket.NEEDS_REVIEW,
            miniApp = surf.comma.android.tasks.TaskMiniApp("app_1", "Sketchpad", 1),
        )
        val deployedRows = mapConversation(
            state(TimelineEntry.Message("m:msg_ma", msg)),
            tasks = KnownTasks(summaries = mapOf("t_app" to deployed)),
        ).rows
        assertEquals(listOf(null, LiveRowKinds.TASK_REF, LiveRowKinds.MINI_APP), deployedRows.map { it.cardKind })
        val deployedJson = JSONObject(deployedRows.last().cardPayload.orEmpty())
        assertEquals("app_1", deployedJson.optString("appId"))
        assertEquals(1, deployedJson.optInt("appVersion"))

        val withExplicitCard = msg.copy(
            parts = msg.parts + MessagePart.MiniApp(
                surf.comma.android.miniapps.MiniAppCardValue("app_1", 1, "Sketchpad", "Draw freely", "t_app"),
            ),
        )
        val dedupedRows = mapConversation(
            state(TimelineEntry.Message("m:msg_ma", withExplicitCard)),
            tasks = KnownTasks(summaries = mapOf("t_app" to deployed)),
        ).rows
        assertEquals(listOf(null, LiveRowKinds.TASK_REF, LiveRowKinds.MINI_APP), dedupedRows.map { it.cardKind })
    }

    @Test fun `image generation task shows unified bottom placeholder through handoff and clears on image delivery`() {
        val base = (canonical(42, "agent", text("**hi** there")) as TimelineEntry.Message).message
        val msg = base.copy(
            messageId = "msg_img_gen",
            refs = listOf(surf.comma.android.conversation.ConversationRef("t_img", "agent_task", "Generate a cat image", "active", null)),
        )
        val generating = TaskSummary(
            id = "t_img",
            title = "Generate a cat image",
            bucket = TaskStatusBucket.IN_PROGRESS,
            imageGeneration = true,
        )
        val activeRows = mapConversation(
            state(TimelineEntry.Message("m:msg_img_gen", msg)),
            tasks = KnownTasks(summaries = mapOf("t_img" to generating)),
        ).rows
        assertEquals(listOf(null, LiveRowKinds.TASK_REF, LiveRowKinds.IMAGE_GENERATING), activeRows.map { it.cardKind })
        val payload = JSONObject(activeRows.last().cardPayload.orEmpty())
        assertEquals("t_img", payload.optString("taskId"))

        // Handoff window: Task transitions to NEEDS_REVIEW while Router is pending reply -> placeholder stays alive.
        val handoffState = state(TimelineEntry.Message("m:msg_img_gen", msg)).copy(
            reply = surf.comma.android.conversation.ReplyState(coming = true),
        )
        val handoffRows = mapConversation(
            handoffState,
            tasks = KnownTasks(summaries = mapOf("t_img" to generating.copy(bucket = TaskStatusBucket.NEEDS_REVIEW))),
        ).rows
        assertEquals(LiveRowKinds.IMAGE_GENERATING, handoffRows.last().cardKind)

        // New assistant message with image attachment arrives -> placeholder clears immediately.
        val delivered = base.copy(
            messageId = "msg_img_done",
            attachments = listOf(
                surf.comma.android.conversation.MessageAttachment(
                    blockType = "image",
                    blockIndex = 0,
                    fileName = "cat.png",
                    title = null,
                    mimeType = "image/png",
                    size = 1024L,
                    workspacePath = null,
                    widthPx = 512,
                    heightPx = 384,
                    blobRef = null,
                    agentId = null,
                    downloadable = true,
                ),
            ),
        )
        val deliveredRows = mapConversation(
            state(TimelineEntry.Message("m:msg_img_gen", msg), TimelineEntry.Message("m:msg_img_done", delivered)),
            tasks = KnownTasks(summaries = mapOf("t_img" to generating)),
        ).rows
        assertEquals(false, deliveredRows.any { it.cardKind == LiveRowKinds.IMAGE_GENERATING })

        // Ordinary user message with a task ref never emits IMAGE_GENERATING.
        val userBase = (canonical(43, "user", text("check task")) as TimelineEntry.Message).message
        val userWithRef = userBase.copy(
            messageId = "msg_user_ref",
            refs = listOf(surf.comma.android.conversation.ConversationRef("t_img", "agent_task", "Generate a cat image", "active", null)),
        )
        val userRows = mapConversation(
            state(TimelineEntry.Message("m:msg_user_ref", userWithRef)),
            tasks = KnownTasks(summaries = mapOf("t_img" to generating)),
        ).rows
        assertEquals(false, userRows.any { it.cardKind == LiveRowKinds.IMAGE_GENERATING })

        // Subsequent plain-text user turn stops backward scan so prior-turn NEEDS_REVIEW never resurrects a skeleton.
        val nextUser = (canonical(44, "user", text("what meetings today?")) as TimelineEntry.Message)
        val nextTurnState = ConversationState(
            conversationId = "cnv_1",
            timeline = listOf(TimelineEntry.Message("m:msg_img_gen", msg), nextUser),
            reply = surf.comma.android.conversation.ReplyState(coming = true),
        )
        val nextTurnRows = mapConversation(
            nextTurnState,
            tasks = KnownTasks(summaries = mapOf("t_img" to generating.copy(bucket = TaskStatusBucket.NEEDS_REVIEW))),
        ).rows
        assertEquals(false, nextTurnRows.any { it.cardKind == LiveRowKinds.IMAGE_GENERATING })

        val doneRows = mapConversation(
            state(TimelineEntry.Message("m:msg_img_gen", msg)),
            tasks = KnownTasks(summaries = mapOf("t_img" to generating.copy(bucket = TaskStatusBucket.DONE))),
        ).rows
        assertEquals(listOf(null, LiveRowKinds.TASK_REF), doneRows.map { it.cardKind })
    }
}
