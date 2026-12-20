package surf.comma.android.conversation

import android.content.Context
import surf.comma.android.auth.AuthGraph
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import surf.comma.android.auth.AuthRepository
import surf.comma.android.settings.SettingsGraph

/** Builds the main chat's [ChatView]. The caller owns its lifetime and calls [ChatView.start]. */
object ConversationGraph {
    fun create(context: Context, auth: AuthRepository): ChatView {
        val local = SettingsGraph.local(context).state
        // The Router Chat folds its thread replies behind their roots unless the member chose to see them inline; with
        // its threads off (the Debug flag) it always shows every reply in place.
        val threadReplies = ThreadRepliesSetting({ showsAllReplies(local.value) },
            local.map(::showsAllReplies).distinctUntilChanged())
        return ChatView(AuthConversationSessions(auth), AuthGraph.core(context), threadReplies = threadReplies)
    }

    /** Whether the Router Chat reads every reply in place (`all`) rather than folded behind thread bars (`main`). */
    fun showsAllReplies(settings: surf.comma.android.settings.LocalSettingsState): Boolean =
        !settings.routerThreads || settings.showThreadRepliesInMain
}
