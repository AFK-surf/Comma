package surf.comma.android.media

import org.json.JSONObject
import java.security.MessageDigest

/** Exact wire ref. The message layer keeps the original content-array attachment index. */
data class MediaBlobRef(val uuid: String, val hash: String, val size: Long) {
    init {
        require(uuid.matches(Regex("[0-9a-f]{32}")))
        require(hash.matches(Regex("[0-9a-f]{64}")))
        require(size >= 0)
    }
    internal fun json() = JSONObject().put("kind", "blob").put("uuid", uuid).put("hash", hash).put("size", size)
}

sealed interface MediaSource {
    /** Host Group owning this media; null defaults to the signed-in session's own Group. */
    val groupId: String?

    data class AgentResource(
        val agentId: String,
        val ref: MediaBlobRef,
        override val groupId: String? = null,
    ) : MediaSource {
        init { require(agentId.isNotBlank() && (groupId == null || groupId.isNotBlank())) }
    }
    /** A message's file by its place in it; [ref], when the server names its blob, is what its download is checked against. */
    data class MessageAttachment(
        val conversationId: String,
        val messageId: String,
        val index: Int,
        val ref: MediaBlobRef?,
        override val groupId: String? = null,
    ) : MediaSource {
        init { require(conversationId.isNotBlank() && messageId.isNotBlank() && index >= 0 && (groupId == null || groupId.isNotBlank())) }
    }
    /** A file uploaded to the group, of any type: an image shows from the server's checked copy, any other plays or downloads. */
    data class UploadedFile(
        val path: String,
        override val groupId: String? = null,
    ) : MediaSource {
        init {
            require(validUploadedPath(path)) { "Not an uploaded file path" }
            require(groupId == null || groupId.isNotBlank())
        }
    }
}

private val GROUP_UPLOAD_PATH = Regex("/uploads/[A-Za-z0-9_-]{22}-[A-Za-z0-9._-]+")
private val TASK_UPLOAD_PATH = Regex("/task/[A-Za-z0-9_-]+/uploads/[A-Za-z0-9_-]+-[A-Za-z0-9._-]+")

fun validUploadedPath(path: String): Boolean = path.length <= 4096 &&
    (GROUP_UPLOAD_PATH.matches(path) || TASK_UPLOAD_PATH.matches(path)) &&
    !path.split("/").contains("..")

fun validUploadedImagePath(path: String): Boolean = validUploadedPath(path) &&
    Regex(".+\\.(png|jpe?g|gif|webp)", RegexOption.IGNORE_CASE).matches(path)

data class MediaImage(val source: MediaSource, val fileName: String?, val mimeType: String?, val dimensions: ImageDimensions? = null) {
    init { require(InlineMediaPolicy.classify(fileName, mimeType) == InlineMediaKind.IMAGE) }
    val mime: String get() = requireNotNull(InlineMediaPolicy.mime(fileName, mimeType))
}

/** Hash tuples with length prefixes, so identifiers cannot collide through separators. */
internal fun mediaDigest(vararg parts: String): String {
    val hash = MessageDigest.getInstance("SHA-256")
    parts.forEach {
        val bytes = it.toByteArray(Charsets.UTF_8)
        hash.update("${bytes.size}:".toByteArray(Charsets.UTF_8))
        hash.update(bytes)
    }
    return hash.digest().joinToString("") { "%02x".format(it) }
}

fun mediaCacheKey(session: AuthorizedSession, source: MediaSource, groupId: String? = null): String {
    val resolvedGroup = groupId?.takeIf(String::isNotBlank) ?: source.groupId ?: session.id.groupId
    val identity = when (source) {
        is MediaSource.AgentResource -> mediaDigest("blob", source.ref.hash)
        is MediaSource.MessageAttachment -> mediaDigest("attachment", source.conversationId, source.messageId, source.index.toString(), source.ref?.hash ?: "")
        is MediaSource.UploadedFile -> mediaDigest("file", source.path)
    }
    return mediaDigest(session.baseUrl.toString(), session.id.accountId, session.id.generation, resolvedGroup, identity)
}

/** Reserved for a later local-file video renderer; no player is instantiated by this module. */
interface VideoMediaHandle : AutoCloseable {
    fun setVisible(visible: Boolean)
    override fun close()
}
