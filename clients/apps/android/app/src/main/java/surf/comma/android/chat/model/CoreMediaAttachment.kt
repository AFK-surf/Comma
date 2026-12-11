package surf.comma.android.chat.model

/**
 * The Core-held image one timeline row shows, and where it came from.
 *
 * [origin] is the Core environment this arrived from, as `scheme://host[:port]`
 * — a plain address, never a credential and never a token digest. It is
 * persisted for two reasons that are easy to confuse:
 *
 * 1. **Deduplication scope.** [eventId] is only unique inside one Core. Pointing
 *    a debug build at a different server and meeting `req-1:4` again must not
 *    silently collide with the `req-1:4` already in the database.
 * 2. **Refusing to fetch.** A row whose origin is not the Core this build is
 *    configured for is not downloadable here, and saying so is the honest
 *    answer. The bytes are not fetched from the stored address either — see
 *    [CoreMediaRef] for why no address on the wire is ever opened.
 *
 * [eventId] is the message identity (`shared/stream-events.md#image`).
 * `media.mediaId` names bytes and is deliberately not a message key: two sends
 * of one file are two rows.
 */
data class CoreMediaAttachment(
    val origin: String,
    val eventId: String,
    val media: CoreMediaRef,
) {
    /** Opaque identity retained for older stored messages; it is not a downloadable URL. */
    val imageSource: String get() = coreMediaSource(origin, media.mediaId)
}

private const val CORE_MEDIA_PREFIX = "core-media:"

/** `core-media:<mediaId>@<origin>`; the id is 32 hex, so the first `@` splits it. */
fun coreMediaSource(origin: String, mediaId: String): String =
    "$CORE_MEDIA_PREFIX$mediaId@$origin"

