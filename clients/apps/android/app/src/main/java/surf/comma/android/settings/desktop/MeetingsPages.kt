package surf.comma.android.settings.desktop

import android.animation.ValueAnimator
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.drawable.GradientDrawable
import android.text.InputType
import android.text.SpannableString
import android.text.Spanned
import android.text.TextUtils
import android.text.format.DateUtils
import android.text.style.ForegroundColorSpan
import android.view.Gravity
import android.view.View
import android.view.animation.LinearInterpolator
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.annotation.ColorRes
import androidx.core.graphics.ColorUtils
import androidx.core.view.isVisible
import androidx.core.widget.doAfterTextChanged
import kotlinx.coroutines.launch
import surf.comma.android.R
import surf.comma.android.settings.ConfirmDialog
import surf.comma.android.settings.FieldDialog
import surf.comma.android.settings.SettingsContext
import surf.comma.android.settings.SettingsPageLayout
import surf.comma.android.settings.SettingsRow
import surf.comma.android.settings.SettingsSection
import surf.comma.android.settings.color
import surf.comma.android.settings.dp
import surf.comma.android.settings.filledButton
import surf.comma.android.people.barAction
import surf.comma.android.settings.roundRect
import surf.comma.android.settings.text
import surf.comma.android.ui.kit.ActivityIndicator
import surf.comma.android.ui.kit.CommaSheet
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography
import surf.comma.android.ui.theme.DesignTypography.Level

/** What the member reads for where the bot is. */
internal fun Context.meetingStatus(phase: MeetingPhase): String = getString(when (phase) {
    MeetingPhase.JOINING -> R.string.ds_meetings_status_joining
    MeetingPhase.WAITING_ROOM -> R.string.ds_meetings_status_waiting_room
    MeetingPhase.IN_MEETING -> R.string.ds_meetings_status_in_meeting
    MeetingPhase.LEAVING -> R.string.ds_meetings_status_leaving
    MeetingPhase.ENDED -> R.string.ds_meetings_status_ended
    MeetingPhase.FAILED -> R.string.ds_meetings_status_failed
})

@ColorRes internal fun MeetingPhase.tint(): Int = when (this) {
    MeetingPhase.JOINING -> R.color.token_bg_brand_solid
    MeetingPhase.WAITING_ROOM -> R.color.token_fg_attention
    MeetingPhase.IN_MEETING -> R.color.token_fg_success
    MeetingPhase.LEAVING, MeetingPhase.ENDED -> R.color.token_text_quaternary
    MeetingPhase.FAILED -> R.color.token_fg_error
}

/** Google Meet's mark, untinted, at [size] dp. */
internal fun Context.meetMark(size: Int): ImageView = ImageView(this).apply {
    setImageResource(R.drawable.provider_googlemeet)
    scaleType = ImageView.ScaleType.FIT_CENTER
    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
    layoutParams = LinearLayout.LayoutParams(dp(size), dp(size))
}

/**
 * Google Meet's mark on a small rounded card, [size] dp square, as the iOS app's meeting tile: the mark at 60% of
 * the tile, on the sheet's card colour with a hairline edge, so it reads as the meeting app's icon.
 */
internal fun Context.meetTile(size: Int): FrameLayout = meetingTileFrame(size).apply {
    val mark = (size * TILE_MARK).toInt()
    addView(meetMark(mark), FrameLayout.LayoutParams(dp(mark), dp(mark), Gravity.CENTER))
}

/** Shared rounded app tile frame used by meeting surfaces (`MeetingBotBar`, `MeetingBotCard`, `UpcomingMeetingCard`). */
internal fun Context.meetingTileFrame(size: Int): FrameLayout = FrameLayout(this).apply {
    background = GradientDrawable().apply {
        cornerRadius = dp(size) * TILE_RADIUS
        setColor(color(R.color.token_card_primary))
        setStroke(maxOf(1, (resources.displayMetrics.density * 0.5f).toInt()), color(R.color.token_border_primary))
    }
    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
    layoutParams = LinearLayout.LayoutParams(dp(size), dp(size))
}

/** Binds the platform or calendar provider artwork into a tile made by [meetingTileFrame]. */
internal fun Context.bindMeetingPlatformTile(tile: FrameLayout, size: Int, meeting: UpcomingMeeting) {
    tile.removeAllViews()
    val mark = (size * TILE_MARK).toInt()
    val image = ImageView(this).apply {
        scaleType = ImageView.ScaleType.FIT_CENTER
        importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
    }
    when {
        meeting.meetingUrl != null && meeting.meetingPlatform == "google_meet" -> {
            image.setImageResource(R.drawable.provider_googlemeet)
            image.imageTintList = null
        }
        meeting.meetingUrl != null && meeting.meetingPlatform == "lark" -> {
            image.setImageResource(R.drawable.provider_feishu)
            image.imageTintList = null
        }
        meeting.meetingUrl != null -> {
            image.setImageResource(R.drawable.ic_media_file_video)
            image.imageTintList = android.content.res.ColorStateList.valueOf(color(R.color.token_bg_brand_solid))
        }
        meeting.sourceToolkit.equals("googlecalendar", ignoreCase = true) -> {
            image.setImageResource(R.drawable.provider_googlecalendar)
            image.imageTintList = null
        }
        meeting.sourceToolkit.equals("outlook", ignoreCase = true) -> {
            image.setImageResource(R.drawable.provider_outlook)
            image.imageTintList = null
        }
        else -> {
            image.setImageResource(R.drawable.ic_media_file_video)
            image.imageTintList = android.content.res.ColorStateList.valueOf(color(R.color.token_text_secondary))
        }
    }
    tile.addView(image, FrameLayout.LayoutParams(dp(mark), dp(mark), Gravity.CENTER))
}

private const val TILE_RADIUS = 0.28f
private const val TILE_MARK = 0.6f

/**
 * A capsule button of the meeting surfaces, as the iOS app's: the secondary one on the page's colour with a
 * hairline edge, the leaving one red on a faint red, tinted rather than filled so it does not outweigh the page.
 */
internal fun Context.meetingButton(label: CharSequence, destructive: Boolean, level: Level = Level.REGULAR): TextView =
    filledButton(label, R.color.token_bg_primary, if (destructive) R.color.token_text_error_primary else R.color.token_text_secondary,
        pill = true).apply {
        DesignTypography.applyTo(this, level, if (level == Level.REGULAR) DesignFonts.medium else DesignFonts.semibold)
        maxLines = 1
        ellipsize = TextUtils.TruncateAt.END
        background = GradientDrawable().apply {
            cornerRadius = dp(999).toFloat()
            if (destructive) {
                setColor(ColorUtils.setAlphaComponent(color(R.color.token_text_error_primary), DESTRUCTIVE_FILL_ALPHA))
            } else {
                setColor(color(R.color.token_bg_primary))
                setStroke(dp(1), color(R.color.token_border_primary))
            }
        }
    }

/** The iOS app's 12% red behind its leave buttons. */
private const val DESTRUCTIVE_FILL_ALPHA = 31

/**
 * The bot's state as a dot. While it is on its way in or recording, a ring breathes out of the dot, as a live
 * recording's does; waiting to be admitted or leaving, it rests. The ring is a looping indicator, so it runs on a
 * fixed beat rather than a spring, and stops with "remove animations".
 */
internal class MeetingStatusDot(context: Context) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val ring = Paint(Paint.ANTI_ALIAS_FLAG)
    private var beat: ValueAnimator? = null
    private var phase = MeetingPhase.JOINING
    private var pulse = 0f

    init { importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO }

    fun show(next: MeetingPhase) {
        phase = next
        val color = context.color(next.tint())
        paint.color = color
        ring.color = color
        syncBeat()
        invalidate()
    }

    private val pulsing get() = phase == MeetingPhase.JOINING || phase == MeetingPhase.IN_MEETING

    private fun syncBeat() {
        // Only while it can be seen: a dot on a hidden tab or a page under another keeps no frames going.
        val run = pulsing && isAttachedToWindow && shown && ValueAnimator.areAnimatorsEnabled()
        if (run && beat == null) {
            beat = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = BEAT_MS
                repeatCount = ValueAnimator.INFINITE
                interpolator = LinearInterpolator()
                addUpdateListener { pulse = it.animatedValue as Float; invalidate() }
                start()
            }
        } else if (!run && beat != null) {
            beat?.cancel()
            beat = null
            pulse = 0f
        }
    }

    private var shown = false

    override fun onVisibilityAggregated(isVisible: Boolean) {
        super.onVisibilityAggregated(isVisible)
        shown = isVisible
        syncBeat()
    }

    override fun onAttachedToWindow() { super.onAttachedToWindow(); syncBeat() }
    override fun onDetachedFromWindow() { super.onDetachedFromWindow(); syncBeat() }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) =
        setMeasuredDimension(context.dp(SIZE_DP), context.dp(SIZE_DP))

    override fun onDraw(canvas: Canvas) {
        val cx = width / 2f
        val cy = height / 2f
        val dot = context.dp(DOT_DP).toFloat() / 2f
        if (beat != null) {
            // The ring grows from the dot to the box's edge and fades as it goes.
            val eased = 1f - (1f - pulse) * (1f - pulse)
            ring.alpha = ((1f - pulse) * RING_ALPHA * 255).toInt()
            canvas.drawCircle(cx, cy, dot + (minOf(cx, cy) - dot) * eased, ring)
        }
        canvas.drawCircle(cx, cy, dot, paint)
    }

    companion object {
        const val SIZE_DP = 16
        const val DOT_DP = 8
        const val BEAT_MS = 1600L
        const val RING_ALPHA = 0.35f
    }
}

/**
 * The top of Settings › Meetings: the bot's meeting while it has one (its name, where the bot is, the Task it writes
 * and a way to have it leave); otherwise what the bot does and the way to invite it.
 */
internal class MeetingBotCard(context: Context) : LinearLayout(context) {
    private val mark = context.meetTile(TILE_DP)
    private val title = context.text(Level.REGULAR, R.color.token_text_primary, DesignFonts.semibold).apply {
        maxLines = 2
        ellipsize = TextUtils.TruncateAt.END
    }
    private val dot = MeetingStatusDot(context)
    private val status = context.text(Level.SMALL, R.color.token_text_secondary).apply {
        maxLines = 1
        ellipsize = TextUtils.TruncateAt.END
    }
    private val statusLine = LinearLayout(context).apply {
        orientation = HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        addView(dot, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply { marginStart = -context.dp(4); marginEnd = context.dp(2) })
        addView(status, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f))
    }
    private val description = context.text(Level.SMALL, R.color.token_text_tertiary)
    val viewTask: TextView = context.meetingButton(context.getString(R.string.ds_meetings_view_task), destructive = false).apply {
        id = R.id.meetings_view_task
    }
    val leave: TextView = context.meetingButton(context.getString(R.string.ds_meetings_leave), destructive = true).apply {
        id = R.id.meetings_leave
    }
    val invite: TextView = context.filledButton(context.getString(R.string.ds_meetings_join_title), R.color.token_bg_brand_solid, null,
        pill = true).apply { id = R.id.meetings_invite }
    private val actions = LinearLayout(context).apply {
        orientation = HORIZONTAL
        addView(viewTask, LayoutParams(0, context.dp(BUTTON_DP), 1f))
        addView(leave, LayoutParams(0, context.dp(BUTTON_DP), 1f).apply { marginStart = context.dp(8) })
    }

    init {
        id = R.id.meetings_card
        orientation = VERTICAL
        val radius = context.dp(24).toFloat()
        background = roundRect(context.color(R.color.token_bg_tertiary), radius)
        setPadding(context.dp(16), context.dp(16), context.dp(16), context.dp(16))
        addView(LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(mark)
            addView(LinearLayout(context).apply {
                orientation = VERTICAL
                addView(title)
                addView(statusLine, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = context.dp(4) })
            }, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f).apply { marginStart = context.dp(12) })
        })
        addView(description, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = context.dp(12) })
        addView(actions, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = context.dp(14) })
        addView(invite, LayoutParams(LayoutParams.MATCH_PARENT, context.dp(BUTTON_DP)).apply { topMargin = context.dp(14) })
    }

    /** [meeting] null: the bot is free. [leaving]: the ask to leave is on its way. */
    fun show(meeting: PersonalMeeting?, botName: String?, leaving: Boolean, canInvite: Boolean, enabled: Boolean) {
        if (meeting == null) {
            title.text = context.getString(R.string.ds_meetings_bot)
            statusLine.isVisible = botName != null
            dot.isVisible = false
            status.text = botName
            description.isVisible = true
            description.text = context.getString(R.string.ds_meetings_bot_description)
            actions.isVisible = false
        } else {
            val phase = if (leaving) MeetingPhase.LEAVING else meeting.phase
            title.text = meeting.name ?: context.getString(R.string.ds_meetings_untitled)
            statusLine.isVisible = true
            dot.isVisible = true
            dot.show(phase)
            status.text = context.meetingStatus(phase)
            description.isVisible = false
            actions.isVisible = true
            viewTask.isVisible = meeting.conversationId != null
            val canLeave = phase != MeetingPhase.LEAVING
            leave.isEnabled = canLeave
            leave.alpha = if (canLeave) 1f else DISABLED_ALPHA
            (leave.layoutParams as LayoutParams).marginStart = if (viewTask.isVisible) context.dp(8) else 0
        }
        val invitable = meeting == null && canInvite
        invite.isVisible = meeting == null
        invite.isEnabled = invitable && enabled
        invite.alpha = if (invite.isEnabled) 1f else DISABLED_ALPHA
    }

    private companion object {
        const val TILE_DP = 40
        const val BUTTON_DP = 44
        const val DISABLED_ALPHA = 0.4f
    }
}

/**
 * Settings › Meetings, for a personal Workspace: the bot's current meeting (or the way to invite it), the bot's own
 * settings, then its recent meetings, each opening its Meeting Task. Team and guest Workspaces have no bot; the page
 * says so and asks the server nothing.
 */
internal class MeetingsSettingsPage(ctx: SettingsContext) : WorkspacePage(ctx, R.string.ds_meetings, KEY) {
    private val model = scope?.let(::PersonalMeetingsModel)
    private val card = MeetingBotCard(activity)
    private val unsupported = activity.noteRow(activity.getString(R.string.ds_meetings_unsupported)).apply {
        background = roundRect(activity.color(R.color.token_bg_tertiary), activity.dp(24).toFloat())
    }
    // As the iOS app groups them: each row one line of title and value, what the group does said once under it.
    private val botSection = SettingsSection(activity, activity.getString(R.string.ds_meetings_settings_bot))
        .footer(activity.getString(R.string.ds_meetings_bot_footer))
    private val calendarSection = SettingsSection(activity, activity.getString(R.string.ds_meetings_calendar))
        .footer(activity.getString(R.string.ds_meetings_autojoin_description))
    private val recordingSection = SettingsSection(activity, activity.getString(R.string.ds_meetings_recording))
        .footer(activity.getString(R.string.ds_meetings_recording_footer))
    private val recentSection = SettingsSection(activity, activity.getString(R.string.ds_meetings_recent))
    private val name = SettingsRow(activity, null, activity.getString(R.string.ds_meetings_name)).apply { id = R.id.meetings_bot_name }
    private val language = SettingsRow(activity, null, activity.getString(R.string.ds_meetings_language)).apply { id = R.id.meetings_language }
    private val autojoin = SettingsRow(activity, null, activity.getString(R.string.ds_meetings_autojoin)).apply { id = R.id.meetings_autojoin }
    private val retainAudio = SwitchRow(activity, activity.getString(R.string.ds_meetings_retain_audio)) { on -> change("retainAudio", on) }
    private val preferLocal = SwitchRow(activity, activity.getString(R.string.ds_meetings_prefer_local)) { on ->
        change("preferLocalWhenDesktopActive", on)
    }
    private val settingsFailed = activity.noteRow(activity.getString(R.string.ds_meetings_load_failed), R.color.token_text_error_primary)
    private var sheet: PersonalMeetingJoinSheet? = null
    /** Each recent meeting's row, kept across renders. */
    private val recentRows = mutableMapOf<String, SettingsRow>()

    init {
        retainAudio.row.id = R.id.meetings_retain_audio
        preferLocal.row.id = R.id.meetings_prefer_local
        layout.section(card, top = 0)
        layout.section(unsupported, top = 0)
        layout.section(botSection)
        layout.section(calendarSection)
        layout.section(recordingSection)
        layout.section(recentSection)
        card.invite.setOnClickListener { openJoin() }
        name.value(null, chevron = true).onClick { rename() }
        model?.feed?.follow()
        start { model?.refresh() }
    }

    override fun onClose() { sheet?.dismiss() }

    override fun render() {
        super.render()
        val model = model ?: return
        loading.isVisible = !model.feed.loaded
        val supported = model.supported
        unsupported.isVisible = supported == false
        card.isVisible = supported == true
        listOf(botSection, calendarSection, recordingSection, recentSection).forEach { it.isVisible = supported == true }
        if (supported != true) return
        val settings = model.settings
        val active = model.active
        card.show(active, settings?.effectiveBotName, active?.meetingId in model.leaving, model.canInvite, enabled = scope?.current == true)
        if (active != null) {
            card.viewTask.setOnClickListener { active.conversationId?.let(ctx::openTask) }
            card.leave.setOnClickListener { confirmLeave(model, active) }
        }
        renderSettings(model, settings)
        renderRecent(model)
        sheet?.render()
    }

    private fun renderSettings(model: PersonalMeetingsModel, settings: PersonalMeetingSettings?) {
        val enabled = settings != null && scope?.busy != true
        name.value(settings?.effectiveBotName, chevron = true)
        name.isEnabled = enabled
        val languages = PersonalMeetingSettings.CAPTION_LANGUAGES.map { it to languageLabel(it) }
        language.choices(languages, settings?.captionLanguage ?: "auto") { change("captionLanguage", it) }
        language.isEnabled = enabled
        autojoin.choices(PersonalMeetingSettings.AUTOJOIN_MODES.map { it to autojoinLabel(it) }, settings?.calendarAutojoinMode ?: "off") {
            change("calendarAutojoinMode", it)
        }
        autojoin.isEnabled = enabled
        retainAudio.set(settings?.retainAudio ?: true, enabled)
        preferLocal.set(settings?.preferLocalWhenDesktopActive ?: true, enabled)
        settingsFailed.isVisible = model.settingsError
        settingsFailed.setOnClickListener { launch { model.refresh() } }
        botSection.fill(listOfNotNull(settingsFailed.takeIf { model.settingsError }, name, language))
        calendarSection.fill(listOf(autojoin))
        recordingSection.fill(listOf(retainAudio.row, preferLocal.row))
    }

    private fun renderRecent(model: PersonalMeetingsModel) {
        val rows = model.recent.take(RECENT_LIMIT).map(::meetingRow).toMutableList<View>()
        if (model.meetingsError) rows.add(0, activity.noteRow(activity.getString(R.string.ds_meetings_list_failed), R.color.token_text_error_primary).apply {
            setOnClickListener { launch { model.refresh() } }
        })
        if (rows.isEmpty()) rows += activity.noteRow(activity.getString(R.string.ds_meetings_none))
        recentSection.fill(rows)
    }

    private fun meetingRow(meeting: PersonalMeeting): SettingsRow {
        val row = recentRows.getOrPut(meeting.meetingId) {
            SettingsRow(activity, R.drawable.provider_googlemeet, "").apply { icon.imageTintList = null }
        }
        row.title.text = meeting.name ?: activity.getString(R.string.ds_meetings_untitled)
        row.title.maxLines = 1
        row.detail(meetingDetail(meeting))
        row.value(null, chevron = meeting.conversationId != null)
        row.onClick(meeting.conversationId?.let { id -> { _: SettingsRow -> ctx.openTask(id) } })
        return row
    }

    /** When it was, as the iOS app's rows say it; a meeting the bot could not join says so after it, in red. */
    private fun meetingDetail(meeting: PersonalMeeting): CharSequence? {
        val time = meetingTime(meeting)
        if (meeting.phase != MeetingPhase.FAILED) return time
        val failed = SpannableString(activity.meetingStatus(meeting.phase)).apply {
            setSpan(ForegroundColorSpan(activity.color(R.color.token_text_error_primary)), 0, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
        return if (time == null) failed else TextUtils.concat(time, DETAIL_SEPARATOR, failed)
    }

    private fun meetingTime(meeting: PersonalMeeting): String? {
        val millis = (meeting.startedAt ?: meeting.endedAt)?.let { runCatching { java.time.Instant.parse(it).toEpochMilli() }.getOrNull() }
            ?: return null
        return DateUtils.formatDateTime(activity, millis, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME or DateUtils.FORMAT_ABBREV_MONTH)
    }

    private fun change(field: String, value: Any) {
        val model = model ?: return
        launch { model.update(json(field to value)) }
    }

    private fun rename() {
        val model = model ?: return
        val settings = model.settings ?: return
        FieldDialog(activity, activity.getString(R.string.ds_meetings_name), settings.effectiveBotName, settings.botName.orEmpty(),
            activity.getString(R.string.settings_save), InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_WORDS,
            PersonalMeetingsModel.MAX_BOT_NAME, onSave = { launch { model.rename(it) } },
            description = activity.getString(R.string.ds_meetings_name_dialog_description), keyboard = true, refused = { false }).show()
    }

    private fun confirmLeave(model: PersonalMeetingsModel, meeting: PersonalMeeting) {
        ConfirmDialog(activity, activity.getString(R.string.ds_meetings_leave_title), activity.getString(R.string.ds_meetings_leave_message),
            activity.getString(R.string.ds_meetings_leave_confirm), destructive = true) {
            launch {
                if (!model.leave(meeting.meetingId) && model.scope.current) {
                    ctx.toast(activity.getString(R.string.ds_meetings_leave_failed), failure = true)
                }
            }
        }.show()
    }

    private fun openJoin() {
        val model = model ?: return
        sheet?.dismiss()
        sheet = PersonalMeetingJoinSheet(activity, model, onJoined = { meeting ->
            ctx.toast(activity.getString(R.string.ds_meetings_joined, meeting.botName ?: model.settings?.effectiveBotName ?: "Comma"), failure = false)
        }) { sheet = null }.also { it.show() }
    }

    private fun languageLabel(id: String): String =
        if (id == "auto") activity.getString(R.string.ds_meetings_language_auto) else CAPTION_LANGUAGE_NAMES[id] ?: id

    private fun autojoinLabel(mode: String): String = activity.getString(when (mode) {
        "selected" -> R.string.ds_meetings_autojoin_selected
        "organized_by_me" -> R.string.ds_meetings_autojoin_host
        "external_only" -> R.string.ds_meetings_autojoin_external
        "all_non_solo" -> R.string.ds_meetings_autojoin_all
        else -> R.string.ds_meetings_autojoin_off
    })

    companion object {
        const val KEY = "meetings"
        const val RECENT_LIMIT = 10
        private const val DETAIL_SEPARATOR = " · "

        /** Each caption language in its own name, as the desktop's menu lists them. */
        val CAPTION_LANGUAGE_NAMES = mapOf(
            "en-US" to "English (US)", "en-GB" to "English (UK)", "cmn-Hans-CN" to "简体中文", "cmn-Hant-TW" to "繁體中文",
            "ja-JP" to "日本語", "ko-KR" to "한국어", "fr-FR" to "Français", "de-DE" to "Deutsch", "es-ES" to "Español (España)",
            "es-MX" to "Español (México)", "ru-RU" to "Русский",
        )
    }
}

/**
 * Invites the cloud bot into a Google Meet call: the link (or its code), checked as it is typed, an optional title,
 * and the invitation. A link on the clipboard is offered with Paste; the clipboard is read only when Paste is
 * pressed, so the system says nothing about the app reading it on open.
 */
internal class PersonalMeetingJoinSheet(
    activity: androidx.activity.ComponentActivity,
    private val model: PersonalMeetingsModel,
    private val onJoined: (PersonalMeeting) -> Unit,
    private val closed: () -> Unit,
) : CommaSheet(activity, activity.getString(R.string.ds_meetings_join_title), Detent.MEDIUM) {
    private val layout = SettingsPageLayout(activity, "", showBack = false) {}.apply {
        bar.isVisible = false
        setBackgroundColor(activity.getColor(R.color.token_card_primary))
    }
    private val intro = activity.text(Level.SMALL, R.color.token_text_secondary)
    /** Who joins and where the notes go, beside the meeting's tile, as the iOS sheet opens. */
    private val lead = LinearLayout(activity).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        setPadding(activity.dp(4), 0, activity.dp(4), 0)
        addView(activity.meetTile(HEADER_TILE_DP))
        addView(intro, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply { marginStart = activity.dp(12) })
    }
    // The example is a link's shape, not words, so it reads the same in every language.
    private val link: EditText = input(LINK_EXAMPLE, InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI).apply {
        id = R.id.meetings_join_link
        imeOptions = EditorInfo.IME_ACTION_NEXT or EditorInfo.IME_FLAG_NO_EXTRACT_UI
    }
    private val paste = activity.inlineButton(activity.getString(R.string.ds_meetings_paste)) { pasteLink() }.apply { id = R.id.meetings_join_paste }
    private val title: EditText = input(activity.getString(R.string.ds_meetings_title_placeholder), InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES).apply {
        id = R.id.meetings_join_title
        imeOptions = EditorInfo.IME_ACTION_DONE or EditorInfo.IME_FLAG_NO_EXTRACT_UI
        filters = arrayOf(android.text.InputFilter.LengthFilter(PersonalMeetingsModel.MAX_TITLE))
        setOnEditorActionListener { _, action, _ -> if (action == EditorInfo.IME_ACTION_DONE) { join(); true } else false }
    }
    /** The link, with what it will join, or what is wrong with it, under it. */
    private val linkSection = SettingsSection(activity, activity.getString(R.string.ds_meetings_link_header))
    private val titleSection = SettingsSection(activity, activity.getString(R.string.ds_meetings_title_hint))
    /** The invitation, at the header's trailing edge as the app's other sheets put theirs; a spinner while it goes. */
    private val button = activity.barAction(activity.getString(R.string.ds_meetings_join)) { join() }.apply {
        id = R.id.meetings_join
        setTextColor(activity.color(R.color.token_bg_brand_solid))
    }
    private val spinner = ActivityIndicator(activity).apply {
        color = activity.color(R.color.token_text_secondary)
        isVisible = false
    }
    private var failure: Int? = null

    init {
        linkSection.add(LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, 0, activity.dp(6), 0)
            addView(link, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            addView(paste)
        })
        titleSection.add(title)
        layout.section(lead, top = 0)
        layout.section(linkSection)
        layout.section(titleSection)
        trailing.addView(FrameLayout(activity).apply {
            addView(button, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT))
            addView(spinner, FrameLayout.LayoutParams(activity.dp(20), activity.dp(20), Gravity.CENTER))
        })
        link.doAfterTextChanged { failure = null; render() }
        setContent(layout)
        render()
    }

    private fun input(hint: CharSequence, type: Int) = EditText(activity).apply {
        DesignTypography.applyTo(this, Level.REGULAR)
        setTextColor(activity.color(R.color.token_text_primary))
        setHintTextColor(activity.color(R.color.token_text_placeholder))
        this.hint = hint
        inputType = type
        isSingleLine = true
        background = null
        minHeight = activity.dp(50)
        // The rows' own inset, so the typed text starts where a row's title does.
        setPadding(activity.dp(14), activity.dp(12), activity.dp(14), activity.dp(12))
    }

    override fun onRemoved() {
        activity.getSystemService(InputMethodManager::class.java).hideSoftInputFromWindow(link.windowToken, 0)
        closed()
    }

    private val normalized: String? get() = GoogleMeet.normalize(link.text.toString())

    fun render() {
        intro.text = activity.getString(R.string.ds_meetings_join_description, model.settings?.effectiveBotName ?: "Comma")
        val typed = link.text.toString().isNotBlank()
        val url = normalized
        val joining = model.joining
        when {
            failure != null -> linkSection.footer(activity.getString(failure!!), R.color.token_text_error_primary)
            url != null -> linkSection.footer(activity.getString(R.string.ds_meetings_link_ready, GoogleMeet.shown(url)))
            typed -> linkSection.footer(activity.getString(R.string.ds_meetings_link_invalid), R.color.token_text_error_primary)
            else -> linkSection.footer(activity.getString(R.string.ds_meetings_link_footer))
        }
        paste.isVisible = !typed && clipboardHasText()
        val ready = url != null && !joining && model.canInvite && model.scope.current
        button.isEnabled = ready
        button.alpha = if (joining) 0f else if (ready) 1f else 0.4f
        spinner.isVisible = joining
        link.isEnabled = !joining
        title.isEnabled = !joining
    }

    private fun clipboardHasText(): Boolean = runCatching {
        activity.getSystemService(ClipboardManager::class.java).primaryClipDescription?.let {
            it.hasMimeType(ClipDescription.MIMETYPE_TEXT_PLAIN) || it.hasMimeType(ClipDescription.MIMETYPE_TEXT_URILIST)
        } == true
    }.getOrDefault(false)

    private fun pasteLink() {
        val clip = runCatching { activity.getSystemService(ClipboardManager::class.java).primaryClip }.getOrNull() ?: return
        val text = (0 until clip.itemCount).joinToString("\n") { clip.getItemAt(it).coerceToText(activity)?.toString().orEmpty() }
        val found = GoogleMeet.find(text) ?: text.trim().lineSequence().firstOrNull().orEmpty()
        link.setText(found)
        link.setSelection(link.text.length)
    }

    private fun join() {
        val url = normalized ?: return
        if (model.joining) return
        failure = null
        activity.getSystemService(InputMethodManager::class.java).hideSoftInputFromWindow(link.windowToken, 0)
        model.scope.work.launch {
            when (val outcome = model.join(url, title.text.toString())) {
                is JoinOutcome.Joined -> { onJoined(outcome.meeting); dismiss() }
                JoinOutcome.Limit -> failure = R.string.ds_meetings_join_limit
                JoinOutcome.Failed -> failure = R.string.ds_meetings_join_failed
                JoinOutcome.NotSent -> Unit
            }
            render()
        }
    }

    private companion object {
        const val HEADER_TILE_DP = 48
        const val LINK_EXAMPLE = "meet.google.com/abc-defg-hij"
    }
}
