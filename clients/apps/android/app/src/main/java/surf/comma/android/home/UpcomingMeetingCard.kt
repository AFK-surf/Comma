package surf.comma.android.home

import android.content.Context
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Color
import android.net.Uri
import android.text.TextUtils
import android.transition.AutoTransition
import android.transition.TransitionManager
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.animation.PathInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.isVisible
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import surf.comma.android.R
import surf.comma.android.auth.AuthGraph
import surf.comma.android.auth.AuthState
import surf.comma.android.conversation.AuthConversationSessions
import surf.comma.android.scroll.widget.LinearLayoutManager
import surf.comma.android.scroll.widget.PageSnap
import surf.comma.android.scroll.widget.RecyclerView
import surf.comma.android.settings.desktop.JoinOutcome
import surf.comma.android.settings.desktop.MeetingPhase
import surf.comma.android.settings.desktop.MeetingStatusDot
import surf.comma.android.settings.desktop.PersonalMeeting
import surf.comma.android.settings.desktop.PersonalMeetingsModel
import surf.comma.android.settings.desktop.UpcomingMeeting
import surf.comma.android.settings.desktop.UpcomingMeetingsModel
import surf.comma.android.settings.desktop.WorkspaceScope
import surf.comma.android.settings.desktop.bindMeetingPlatformTile
import surf.comma.android.settings.desktop.meetingButton
import surf.comma.android.settings.desktop.meetingStatus
import surf.comma.android.settings.desktop.meetingTileFrame
import surf.comma.android.settings.filledButton
import surf.comma.android.ui.kit.ActivityIndicator
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.dpf
import surf.comma.android.ui.kit.label
import surf.comma.android.ui.kit.rounded
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignMotion
import surf.comma.android.ui.theme.DesignTypography.Level
import surf.comma.android.workspace.WorkspaceStore

/**
 * Mobile-native upcoming calendar meeting strip on Home:
 * - Single compact card with `PlatformCard`'s 20dp hairline surface, a single thumb-friendly
 *   horizontal action row (`Join` + `Comma Bot`), and a recessed active-bot well with an inline
 *   `Join` shortcut.
 * - Uses `:scroll` horizontal `RecyclerView` + `PageSnap` with a quiet capsule dot indicator
 *   when multiple meetings are due, matching `Platforms.kt` natively.
 */
internal class UpcomingMeetingCard(context: Context) : LinearLayout(context) {
    private val adapter = MeetingPagerAdapter()
    private val layoutManager = LinearLayoutManager(context, LinearLayoutManager.HORIZONTAL, false)
    private val pager = RecyclerView(context).apply {
        this.layoutManager = this@UpcomingMeetingCard.layoutManager
        this.adapter = this@UpcomingMeetingCard.adapter
        overScrollMode = View.OVER_SCROLL_NEVER
        isNestedScrollingEnabled = false
    }
    private val pageDots = LinearLayout(context).apply {
        orientation = HORIZONTAL
        gravity = Gravity.CENTER
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
    }
    private var activePage = 0
    private var totalPages = 0
    private val pageSnap = PageSnap(
        pager,
        DesignMotion.springSpatial.stiffness,
        DesignMotion.springSpatial.dampingRatio,
    ) { target ->
        if (target in 0 until totalPages && target != activePage) {
            activePage = target
            renderDots()
        }
    }

    init {
        id = R.id.home_upcoming_meeting_card
        orientation = VERTICAL
        clipChildren = false
        clipToPadding = false
        addView(pager, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
        addView(pageDots, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
            topMargin = context.dp(8)
        })
    }

    fun show(
        meetings: List<UpcomingMeeting>,
        nowMs: Long,
        botSupported: Boolean,
        sendingOccurrenceKey: String?,
        activeBotFor: (UpcomingMeeting) -> PersonalMeeting?,
        isBotLeaving: (PersonalMeeting) -> Boolean,
        onJoin: (UpcomingMeeting) -> Unit,
        onDismiss: (UpcomingMeeting) -> Unit,
        onSendBot: (UpcomingMeeting) -> Unit,
        onLeaveBot: (PersonalMeeting) -> Unit,
        onOpenBotTask: (PersonalMeeting) -> Unit,
    ) {
        if (meetings.isEmpty()) return
        totalPages = meetings.size
        if (activePage >= totalPages) activePage = (totalPages - 1).coerceAtLeast(0)
        adapter.bind(
            MeetingPagerState(
                meetings = meetings,
                nowMs = nowMs,
                botSupported = botSupported,
                sendingOccurrenceKey = sendingOccurrenceKey,
                activeBotFor = activeBotFor,
                isBotLeaving = isBotLeaving,
                onJoin = onJoin,
                onDismiss = onDismiss,
                onSendBot = onSendBot,
                onLeaveBot = onLeaveBot,
                onOpenBotTask = onOpenBotTask,
            )
        )
        pageDots.isVisible = totalPages > 1
        pageSnap.show(activePage)
        renderDots()
    }

    private fun renderDots() {
        if (totalPages <= 1) return
        pageDots.removeAllViews()
        for (i in 0 until totalPages) {
            val selected = i == activePage
            val dot = View(context).apply {
                background = rounded(
                    context.getColor(if (selected) R.color.token_text_secondary else R.color.token_border_primary),
                    context.dpf(999f),
                )
            }
            pageDots.addView(dot, LayoutParams(context.dp(if (selected) 14 else 5), context.dp(5)).apply {
                if (i > 0) marginStart = context.dp(5)
            })
        }
    }

    private data class MeetingPagerState(
        val meetings: List<UpcomingMeeting>,
        val nowMs: Long,
        val botSupported: Boolean,
        val sendingOccurrenceKey: String?,
        val activeBotFor: (UpcomingMeeting) -> PersonalMeeting?,
        val isBotLeaving: (PersonalMeeting) -> Boolean,
        val onJoin: (UpcomingMeeting) -> Unit,
        val onDismiss: (UpcomingMeeting) -> Unit,
        val onSendBot: (UpcomingMeeting) -> Unit,
        val onLeaveBot: (PersonalMeeting) -> Unit,
        val onOpenBotTask: (PersonalMeeting) -> Unit,
    )

    private class MeetingPagerAdapter : RecyclerView.Adapter<MeetingCardHolder>() {
        private var state: MeetingPagerState? = null

        fun bind(next: MeetingPagerState) {
            state = next
            notifyDataSetChanged()
        }

        override fun getItemCount(): Int = state?.meetings?.size ?: 0

        override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): MeetingCardHolder {
            val card = MeetingItemCard(parent.context)
            val page = FrameLayout(parent.context).apply {
                layoutParams = RecyclerView.LayoutParams(
                    RecyclerView.LayoutParams.MATCH_PARENT,
                    RecyclerView.LayoutParams.WRAP_CONTENT,
                )
                setPadding(parent.context.dp(EDGE_MARGIN_DP), 0, parent.context.dp(EDGE_MARGIN_DP), 0)
                addView(card, FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                ))
            }
            return MeetingCardHolder(page, card)
        }

        override fun onBindViewHolder(holder: MeetingCardHolder, position: Int) {
            val s = state ?: return
            holder.card.bind(s.meetings[position], s)
        }
    }

    private class MeetingCardHolder(page: View, val card: MeetingItemCard) : RecyclerView.ViewHolder(page)

    private class MeetingItemCard(context: Context) : LinearLayout(context) {
        private val hairlinePx = maxOf(1, (context.resources.displayMetrics.density * 0.5f).toInt())
        private val drawerInterpolator = PathInterpolator(0.32f, 0.72f, 0f, 1f)
        private var lastHasActiveBot: Boolean? = null

        private val platformTile = context.meetingTileFrame(TILE_DP)
        private val titleView = context.label(Level.REGULAR, R.color.token_text_primary, DesignFonts.semibold).apply {
            ellipsize = TextUtils.TruncateAt.END
            maxLines = 1
        }
        private val urgencyDot = View(context).apply {
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        private val metaView = context.label(Level.SMALL, R.color.token_text_secondary).apply {
            ellipsize = TextUtils.TruncateAt.END
            maxLines = 1
            fontFeatureSettings = "tnum"
        }
        private val dismissBtn = FrameLayout(context).apply {
            id = R.id.home_upcoming_meeting_dismiss
            contentDescription = context.getString(R.string.ds_upcoming_meeting_dismiss)
            addView(ImageView(context).apply {
                setImageResource(R.drawable.ic_action_cross_small)
                imageTintList = ColorStateList.valueOf(context.getColor(R.color.token_text_quaternary))
                importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            }, FrameLayout.LayoutParams(context.dp(15), context.dp(15), Gravity.CENTER))
            tactile(0.92f)
        }

        private val idleActionRow = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        private val joinBtn: TextView = context.filledButton("", R.color.token_bg_brand_solid, null, pill = true).apply {
            id = R.id.home_upcoming_meeting_join
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(context.dp(14), 0, context.dp(14), 0)
        }
        private val sendBotMark = ImageView(context).apply {
            setImageResource(R.drawable.ic_cue_mark)
            imageTintList = ColorStateList.valueOf(context.getColor(R.color.token_text_primary))
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        private val sendBotSpinner = ActivityIndicator(context).apply {
            color = context.getColor(R.color.token_text_secondary)
            isVisible = false
        }
        private val sendBotLabel = context.label(Level.SMALL, R.color.token_text_primary, DesignFonts.medium).apply {
            ellipsize = TextUtils.TruncateAt.END
            maxLines = 1
        }
        private val sendBotBtn = LinearLayout(context).apply {
            id = R.id.home_upcoming_meeting_send_bot
            orientation = HORIZONTAL
            gravity = Gravity.CENTER
            background = rounded(
                context.getColor(R.color.token_bg_primary),
                context.dpf(999f),
                context.getColor(R.color.token_border_primary),
                context.dp(1),
            )
            setPadding(context.dp(14), 0, context.dp(14), 0)
            isClickable = true
            isFocusable = true
            tactile(0.97f)
            addView(sendBotMark, LayoutParams(context.dp(15), context.dp(15)).apply { marginEnd = context.dp(6) })
            addView(sendBotSpinner, LayoutParams(context.dp(14), context.dp(14)).apply { marginEnd = context.dp(6) })
            addView(sendBotLabel, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
        }

        private val activeBotSection = LinearLayout(context).apply {
            orientation = VERTICAL
            background = rounded(
                context.getColor(R.color.token_bg_secondary),
                context.dpf(SESSION_RADIUS_DP),
                context.getColor(R.color.token_border_primary),
                hairlinePx,
            )
            setPadding(context.dp(12), context.dp(10), context.dp(12), context.dp(10))
        }
        private val botDot = MeetingStatusDot(context)
        private val botStatusLabel = context.label(Level.SMALL, R.color.token_text_secondary, DesignFonts.medium).apply {
            ellipsize = TextUtils.TruncateAt.END
            maxLines = 1
        }
        private val inlineJoinChip = context.label(Level.SMALL, R.color.token_bg_brand_solid, DesignFonts.medium).apply {
            text = context.getString(R.string.ds_upcoming_meeting_join_short)
            background = rounded(
                context.getColor(R.color.token_card_primary),
                context.dpf(999f),
                context.getColor(R.color.token_border_primary),
                hairlinePx,
            )
            setPadding(context.dp(10), context.dp(4), context.dp(10), context.dp(4))
            val arrow = context.getDrawable(R.drawable.ic_arrow_up_right)?.mutate()?.apply {
                setTint(context.getColor(R.color.token_bg_brand_solid))
                setBounds(0, 0, context.dp(12), context.dp(12))
            }
            setCompoundDrawablesRelative(null, null, arrow, null)
            compoundDrawablePadding = context.dp(3)
            isClickable = true
            isFocusable = true
            tactile(0.96f)
        }
        private val botViewTaskBtn: TextView = context.meetingButton(
            context.getString(R.string.ds_meetings_view_task),
            destructive = false,
            Level.SMALL,
        ).apply {
            id = R.id.home_upcoming_meeting_view_task
            setPadding(context.dp(12), 0, context.dp(12), 0)
            val arrow = context.getDrawable(R.drawable.ic_arrow_up_right)?.mutate()?.apply {
                setTint(context.getColor(R.color.token_text_secondary))
                setBounds(0, 0, context.dp(14), context.dp(14))
            }
            setCompoundDrawablesRelative(arrow, null, null, null)
            compoundDrawablePadding = context.dp(4)
        }
        private val botLeaveBtn: TextView = context.meetingButton(
            context.getString(R.string.ds_meetings_leave_short),
            destructive = true,
            Level.SMALL,
        ).apply {
            id = R.id.home_upcoming_meeting_leave_bot
            setPadding(context.dp(12), 0, context.dp(12), 0)
            contentDescription = context.getString(R.string.ds_meetings_leave)
        }

        init {
            orientation = VERTICAL
            background = rounded(
                context.getColor(R.color.token_card_primary),
                context.dpf(RADIUS_DP),
                context.getColor(R.color.token_border_primary),
                context.dp(1),
            )
            setPadding(context.dp(14), context.dp(13), context.dp(14), context.dp(13))
            clipToOutline = true

            val headerRow = LinearLayout(context).apply {
                orientation = HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                addView(platformTile)
                val copy = LinearLayout(context).apply {
                    orientation = VERTICAL
                    addView(titleView)
                    addView(LinearLayout(context).apply {
                        orientation = HORIZONTAL
                        gravity = Gravity.CENTER_VERTICAL
                        addView(urgencyDot, LayoutParams(context.dp(6), context.dp(6)).apply { marginEnd = context.dp(6) })
                        addView(metaView, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f))
                    }, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
                        topMargin = context.dp(2)
                    })
                }
                addView(copy, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f).apply {
                    marginStart = context.dp(11)
                    marginEnd = context.dp(8)
                })
                addView(dismissBtn, LayoutParams(context.dp(32), context.dp(32)))
            }
            addView(headerRow, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))

            idleActionRow.addView(joinBtn, LayoutParams(0, context.dp(ACTION_HEIGHT_DP), 1f))
            idleActionRow.addView(sendBotBtn, LayoutParams(LayoutParams.WRAP_CONTENT, context.dp(ACTION_HEIGHT_DP)).apply {
                marginStart = context.dp(8)
            })
            addView(idleActionRow, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
                topMargin = context.dp(11)
            })

            val botHeader = LinearLayout(context).apply {
                orientation = HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                addView(botDot, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
                    marginStart = -context.dp(4)
                    marginEnd = context.dp(2)
                })
                addView(botStatusLabel, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f).apply {
                    marginEnd = context.dp(8)
                })
                addView(inlineJoinChip, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
            }
            val botActions = LinearLayout(context).apply {
                orientation = HORIZONTAL
                addView(botViewTaskBtn, LayoutParams(0, context.dp(BOT_ACTION_DP), 1f))
                addView(botLeaveBtn, LayoutParams(0, context.dp(BOT_ACTION_DP), 1f).apply { marginStart = context.dp(8) })
            }
            activeBotSection.addView(botHeader, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
            activeBotSection.addView(botActions, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
                topMargin = context.dp(10)
            })
            addView(activeBotSection, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
                topMargin = context.dp(11)
            })
        }

        fun bind(meeting: UpcomingMeeting, s: MeetingPagerState) {
            val showBot = s.botSupported && meeting.botEligible && meeting.meetingUrl != null
            val matchedBot = if (showBot) s.activeBotFor(meeting) else null
            val hasActiveBot = matchedBot != null

            if (isAttachedToWindow && lastHasActiveBot != null && lastHasActiveBot != hasActiveBot) {
                TransitionManager.beginDelayedTransition(
                    this,
                    AutoTransition().apply {
                        duration = TRANSITION_MS
                        interpolator = drawerInterpolator
                    },
                )
            }
            lastHasActiveBot = hasActiveBot

            context.bindMeetingPlatformTile(platformTile, TILE_DP, meeting)
            titleView.text = meeting.title
            metaView.text = meeting.metaLine(context, s.nowMs)
            bindUrgencyDot(meeting, s.nowMs, suppressed = hasActiveBot)
            dismissBtn.setOnClickListener { s.onDismiss(meeting) }

            val targetUrl = meeting.joinTargetUrl
            if (matchedBot != null) {
                idleActionRow.isVisible = false
                activeBotSection.isVisible = true
                val leaving = s.isBotLeaving(matchedBot) || matchedBot.phase == MeetingPhase.LEAVING
                val phase = if (leaving) MeetingPhase.LEAVING else matchedBot.phase
                botDot.show(phase)
                botStatusLabel.text = context.meetingStatus(phase)
                inlineJoinChip.isVisible = targetUrl != null
                inlineJoinChip.contentDescription = meeting.joinLabel(context)
                inlineJoinChip.setOnClickListener(if (targetUrl != null) View.OnClickListener { s.onJoin(meeting) } else null)
                val hasTask = matchedBot.conversationId != null
                botViewTaskBtn.isVisible = hasTask
                botViewTaskBtn.setOnClickListener(if (hasTask) View.OnClickListener { s.onOpenBotTask(matchedBot) } else null)
                (botLeaveBtn.layoutParams as LayoutParams).marginStart = if (hasTask) context.dp(8) else 0
                botLeaveBtn.isEnabled = !leaving
                botLeaveBtn.alpha = if (leaving) 0.4f else 1f
                botLeaveBtn.setOnClickListener { s.onLeaveBot(matchedBot) }
            } else {
                activeBotSection.isVisible = false
                idleActionRow.isVisible = targetUrl != null || showBot
                joinBtn.isVisible = targetUrl != null
                if (targetUrl != null) {
                    joinBtn.text = meeting.joinLabel(context)
                    joinBtn.background = rounded(
                        context.getColor(R.color.token_bg_brand_solid),
                        context.dpf(999f),
                    )
                    joinBtn.setTextColor(Color.WHITE)
                    joinBtn.setOnClickListener { s.onJoin(meeting) }
                }
                sendBotBtn.isVisible = showBot
                if (showBot) {
                    (sendBotBtn.layoutParams as LayoutParams).marginStart = if (targetUrl != null) context.dp(8) else 0
                    val sending = s.sendingOccurrenceKey == meeting.occurrenceKey
                    sendBotBtn.isEnabled = !sending
                    sendBotBtn.alpha = if (sending) 0.6f else 1f
                    sendBotMark.isVisible = !sending
                    sendBotSpinner.isVisible = sending
                    sendBotLabel.text = context.getString(
                        if (sending) R.string.ds_upcoming_meeting_sending_short
                        else R.string.ds_upcoming_meeting_bot_short,
                    )
                    sendBotBtn.contentDescription = context.getString(R.string.ds_upcoming_meeting_send_bot)
                    sendBotBtn.setOnClickListener { s.onSendBot(meeting) }
                }
            }
        }

        private fun bindUrgencyDot(meeting: UpcomingMeeting, nowMs: Long, suppressed: Boolean) {
            if (suppressed) {
                urgencyDot.isVisible = false
                return
            }
            val start = meeting.startMs
            val diff = if (start != null) start - nowMs else 0L
            val colorRes = when {
                diff <= 0L -> R.color.token_fg_success
                diff <= SOON_THRESHOLD_MS -> R.color.token_fg_attention
                else -> null
            }
            urgencyDot.isVisible = colorRes != null
            if (colorRes != null) {
                urgencyDot.background = rounded(context.getColor(colorRes), context.dpf(999f))
            }
        }
    }

    private companion object {
        const val TILE_DP = 38
        const val RADIUS_DP = 20f
        const val SESSION_RADIUS_DP = 14f
        const val EDGE_MARGIN_DP = 16
        const val ACTION_HEIGHT_DP = 40
        const val BOT_ACTION_DP = 36
        const val TRANSITION_MS = 220L
        const val SOON_THRESHOLD_MS = 5 * 60_000L
    }
}

/**
 * Home's follow of upcoming calendar meetings from bound calendar plugins.
 */
internal class HomeUpcomingMeetings(
    private val activity: androidx.activity.ComponentActivity,
    private val store: WorkspaceStore,
    private val changed: () -> Unit,
) {
    private val sessions = AuthConversationSessions(store.auth)
    private var model: UpcomingMeetingsModel? = null
    var nowMs: Long = System.currentTimeMillis()
        private set

    val dueMeetings: List<UpcomingMeeting> get() = model?.dueMeetings(nowMs).orEmpty()
    val sendingOccurrenceKey: String? get() = model?.sendingOccurrenceKey

    suspend fun follow() {
        sessions.scopes.collectLatest { session ->
            val workspace = (store.auth.state.value as? AuthState.Connected)?.selection?.workspace
            val core = AuthGraph.core(activity)
            if (session == null || session.workspaceId.isEmpty() || core == null || workspace == null || workspace.kind == "guest") {
                drop()
                return@collectLatest
            }
            kotlinx.coroutines.coroutineScope {
                val scope = WorkspaceScope(core, sessions, session, this)
                val next = UpcomingMeetingsModel(scope)
                model = next
                nowMs = System.currentTimeMillis()
                val unlisten = scope.onChange {
                    nowMs = System.currentTimeMillis()
                    changed()
                }
                next.feed.follow()
                val ticker = launch {
                    while (true) {
                        delay(15_000L)
                        if (next.meetings.isNotEmpty()) {
                            nowMs = System.currentTimeMillis()
                            changed()
                        }
                    }
                }
                try {
                    awaitCancellation()
                } finally {
                    ticker.cancel()
                    unlisten()
                    scope.close()
                    if (model === next) drop()
                }
            }
        }
    }

    private fun drop() {
        if (model == null) return
        model = null
        changed()
    }

    fun openMeeting(meeting: UpcomingMeeting) {
        val url = meeting.joinTargetUrl ?: return
        try {
            activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
        } catch (_: Exception) {
            store.showToast(activity.getString(R.string.ds_upcoming_meeting_open_failed), error = true)
        }
    }

    fun dismiss(meeting: UpcomingMeeting) {
        val current = model ?: return
        current.scope.work.launch { current.dismiss(meeting.occurrenceKey) }
    }

    fun sendBot(meeting: UpcomingMeeting, botModel: PersonalMeetingsModel?) {
        val current = model ?: return
        val bots = botModel ?: return
        current.scope.work.launch {
            when (current.sendBot(meeting, bots)) {
                is JoinOutcome.Joined -> {
                    val botName = bots.settings?.effectiveBotName ?: "Comma"
                    store.showToast(activity.getString(R.string.ds_upcoming_meeting_bot_joined_toast, botName))
                }
                JoinOutcome.Limit -> store.showToast(activity.getString(R.string.ds_meetings_join_limit), error = true)
                JoinOutcome.Failed -> store.showToast(activity.getString(R.string.ds_meetings_join_failed), error = true)
                JoinOutcome.NotSent -> Unit
            }
        }
    }
}
