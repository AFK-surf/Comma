defmodule SalixIM.LarkSuiteInboundGate do
  @moduledoc """
  The one admission seam of every verified Feishu and Lark callback.

  `SalixIM.ProviderHTTP` (Feishu request URL and long connection) and
  `SalixIM.LarkInbound` (Lark request URL and long connection, and so
  `SalixIM.LarkSocket.CatchUp`) ask `admit/3` after an event is verified and
  before anything else reads it: before the message mirror
  (`SalixIM.FeishuMessageMirror`, `SalixIM.LarkMessageRecord`), group triage,
  Router delivery, card answers, the bot menu, meeting invitations and the
  welcome on joining a chat (`SalixIM.LarkChatJoin`). The mirror backfill
  (`SalixIM.Provider.LarkSuite.BackfillRunner` and each provider's
  `Backfill.run_pass/2`) asks `admit_connect/1` before it reads history.

  The answer is decided from the connect, the event's category and its actor.
  The rule, by the Group's `project_kind` (`Salix.Control.Groups`, projected
  once from the CFT Project's immutable `kind`) and its `inbound_whitelist`:

    * `"privacy"` answers `{:privacy, category}` for a message, the bot added
      to a chat, and the bot leaving one (removed, or the chat disbanded): the caller hands the
      event to `SalixIM.PrivacyCftRouter` and to nothing else: no mirror, no
      message record, no triage, no Router. It admits nothing else.
    * A Group without the inbound whitelist (no `project_kind` or
      `"standard"`, `inbound_whitelist.restricted` not `true`, and
      `inbound_whitelist.deny_external` not `true`) admits every event as
      before.
    * When `inbound_whitelist.deny_external` is `true`, any actor event from
      outside the connect's tenant is `{:deny, :external_sender}` before the
      whitelist runs: nothing is mirrored, triaged, delivered or turned into a
      whitelist join request. Events whose Feishu/Lark schema carries the
      actor's tenant key (`im.message.receive_v1` / any envelope with a
      message, `card.action.trigger`, `im.chat.member.bot.added_v1`) fail
      closed when the tenant key is missing or differs from the app's tenant
      key (`header.tenant_key`, falling back to `connect.tenant_key`). Events
      without an actor-level tenant field in the platform schema
      (`application.bot.menu_v6`, `vc.bot.meeting_invited_v1`) still fail
      closed when `header.tenant_key` disagrees with `connect.tenant_key` or an
      actor-level tenant key is present and disagrees.
    * A `"cxo"` Group, whatever its record holds, and a Group whose
      `inbound_whitelist.restricted` is `true`, admit an event that names no
      actor (a recall, the bot leaving a chat, a meeting that ended). An
      event of a person (a message, a card press, a bot menu tap, a meeting
      invitation, the bot added to a chat) is admitted when the person's
      `provider_user|<connect_id>|<open_id>` key is in
      `inbound_whitelist.members`, or, for a Group that is not `"cxo"`, in
      `lead_principals` (the Swarm's explicit leads, so they cannot lock
      themselves out). Any envelope that carries a message counts as a
      message, whatever its event type, and a message without a person's
      open_id counts as one of somebody outside the list. Anyone else's
      message outside a private chat is
      `{:observe_only, :not_in_inbound_whitelist}`: the caller keeps it in
      the message mirror only; it goes to no group triage and never reaches
      the Router. The bot added to a chat by anyone else is `observe_only`
      too: its presence there is recorded, with no welcome. Anyone else's
      private message, card press, menu tap or meeting invitation is
      `{:deny, :not_in_inbound_whitelist}`: nothing of it is kept.

  Under the CFT organization's strict Swarm governance (a `"standard"` Group
  with `strict_governance: true`, `SalixIM.SwarmGovernance`), before the
  whitelist: the bot added to a chat is admitted whoever added it, so that
  `SalixIM.LarkChatJoin` decides it (a lead's gets the welcome; anyone else's
  blocks the chat and tells the leads), and every other event of a chat a
  non-lead brought the bot into (a message of any chat type, a card press)
  is `{:deny, :chat_not_authorized}`, whoever acts: nothing of it is mirrored,
  triaged or delivered. The bot leaving the chat or the chat disbanded pass.

  A URL verification challenge is answered by each provider before it asks:
  it carries no content, so the app can still be set up.

  A denied event is answered like any ignored one (HTTP 200, or an answered
  event on the long connection), so the platform does not send it again.
  Its metadata, and that of an observed-only event, is kept for the Data
  policy page (`SalixIM.LarkSuiteInboundBlocks`), never what it said.
  """

  alias SalixIM.GroupDirectory

  @restricted_kinds ~w(privacy cxo)
  @known_kinds ["standard" | @restricted_kinds]

  # Categories whose event is a person's act: the inbound whitelist decides
  # them. A meeting invitation is one too (`actor_required?/1`).
  @actor_categories [:message, :card_action, :bot_menu, :chat_join, :reaction]

  @typedoc "What one verified callback is about."
  @type category ::
          :message
          | :card_action
          | :bot_menu
          | :meeting
          | :chat_join
          | :chat_presence
          | :reaction
          | :other

  @typedoc "The event the rule decides on."
  @type event :: %{
          provider: String.t(),
          category: category(),
          event_type: String.t(),
          actor_open_id: String.t(),
          header_tenant_key: String.t(),
          actor_tenant_key: String.t(),
          actor_tenant_required?: boolean(),
          chat_type: String.t(),
          chat_id: String.t(),
          message?: boolean()
        }

  @type decision ::
          :allow
          | {:privacy, category()}
          | {:observe_only, :not_in_inbound_whitelist}
          | {:deny, atom()}
          | {:error, term()}

  @doc """
  Decides one verified callback of `connect` (`provider` is `"feishu"` or
  `"lark"`). `{:error, reason}` means the Group could not be read; the caller
  fails the callback so the platform sends it again. `{:observe_only, _}` is
  only ever the answer for a message outside a private chat or a chat join.
  """
  @spec admit(String.t(), map(), map()) :: decision()
  def admit(provider, connect, envelope)
      when provider in ["feishu", "lark"] and is_map(connect) and is_map(envelope) do
    event = event(provider, envelope)
    decision = decide(connect, event)
    # What was refused or only observed is kept as metadata for the Data
    # policy page (`SalixIM.LarkSuiteInboundBlocks`); it never changes the
    # answer.
    SalixIM.LarkSuiteInboundBlocks.record(
      connect,
      event,
      external_actor?(connect, event),
      decision
    )

    decision
  end

  @doc """
  Whether the actor of a verified callback is from outside the connect's
  tenant, by the rule `inbound_whitelist.deny_external` applies: an event
  whose schema carries the actor's tenant key is external when the key is
  missing or differs from the app's tenant key.
  """
  @spec external?(String.t(), map(), map()) :: boolean()
  def external?(provider, connect, envelope)
      when provider in ["feishu", "lark"] and is_map(connect) and is_map(envelope),
      do: external_actor?(connect, event(provider, envelope))

  @doc """
  Decides whether the history of `connect` may be read and kept: the mirror
  backfill asks it before it reads a connect's history. A `"privacy"` or
  `"cxo"` Group's is refused, and so is an unknown kind's. A `"standard"`
  Group's is read whatever its inbound whitelist says, as a group message of
  anyone is kept in the mirror (`{:observe_only, _}`).
  """
  @spec admit_connect(map()) :: decision()
  def admit_connect(connect) when is_map(connect) do
    case group(connect) do
      {:ok, group} ->
        case group_kind(group) do
          "standard" -> :allow
          kind when kind in @restricted_kinds -> {:deny, :restricted_project}
          _unknown -> {:deny, :unknown_project_kind}
        end

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Decides whether the history of `connect` may be read and kept, and whether
  external-tenant items must be excluded when `inbound_whitelist.deny_external`
  is `true`.
  """
  @spec backfill_policy(map()) ::
          {:ok, %{deny_external: boolean()}} | {:deny, atom()} | {:error, term()}
  def backfill_policy(connect) when is_map(connect) do
    case group(connect) do
      {:ok, group} ->
        case group_kind(group) do
          "standard" -> {:ok, %{deny_external: deny_external?(group)}}
          kind when kind in @restricted_kinds -> {:deny, :restricted_project}
          _unknown -> {:deny, :unknown_project_kind}
        end

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Whether one `/im/v1/messages` history item may be written to the message
  mirror under `policy` (from `backfill_policy/1`). When `deny_external` is
  `true`, fails closed unless both the connect's installation `tenant_key` and
  `item.sender.tenant_key` are non-empty and match.
  """
  @spec admit_history_item?(map(), %{deny_external: boolean()}, map()) :: boolean()
  def admit_history_item?(_connect, %{deny_external: false}, _item), do: true

  def admit_history_item?(connect, %{deny_external: true}, item)
      when is_map(connect) and is_map(item) do
    app_tenant = text(connect["tenant_key"])
    sender_tenant = text(at(item, ["sender", "tenant_key"]))
    app_tenant != "" and sender_tenant != "" and sender_tenant == app_tenant
  end

  def admit_history_item?(_connect, _policy, _item), do: false

  @doc """
  When an external actor adds the bot to a chat under `deny_external: true` and
  the Group also has `strict_governance: true`, silently blocks the chat under
  `SalixIM.SwarmGovernance` without recording chat presence, posting a welcome,
  or notifying leads.
  """
  @spec block_external_chat_join_if_strict(map(), map()) :: :ok
  def block_external_chat_join_if_strict(connect, envelope)
      when is_map(connect) and is_map(envelope) do
    if text(at(envelope, ["header", "event_type"])) == SalixIM.LarkChatJoin.event_type() do
      chat_id = chat_id(envelope)
      actor = text(at(envelope, ["event", "operator_id", "open_id"]))

      with true <- chat_id != "",
           {:ok, group} <- group(connect),
           "standard" <- group_kind(group),
           true <- SalixAgent.SwarmGovernance.strict?(group) do
        _ = SalixIM.SwarmGovernance.block(connect, chat_id, actor)
        :ok
      else
        _ -> :ok
      end
    else
      :ok
    end
  end

  def block_external_chat_join_if_strict(_connect, _envelope), do: :ok

  @doc "The category, type and actor of a verified callback."
  @spec event(String.t(), map()) :: event()
  def event(provider, envelope) when is_map(envelope) do
    event_type = text(at(envelope, ["header", "event_type"]))

    message? = is_map(at(envelope, ["event", "message"]))

    category = category(event_type)

    %{
      provider: provider,
      category: category,
      event_type: event_type,
      actor_open_id: actor_open_id(envelope, event_type, message?),
      header_tenant_key: text(at(envelope, ["header", "tenant_key"])),
      actor_tenant_key: actor_tenant_key(envelope, event_type, message?),
      actor_tenant_required?: actor_tenant_required?(category, message?),
      chat_type: text(at(envelope, ["event", "message", "chat_type"])),
      chat_id: chat_id(envelope),
      message?: message?
    }
  end

  defp decide(connect, event) do
    case group(connect) do
      {:ok, group} -> decide_group(connect, group, event)
      {:error, :not_found} -> {:deny, :group_not_found}
      {:error, _reason} = error -> error
    end
  end

  defp decide_group(connect, group, event) do
    case group_kind(group) do
      "privacy" ->
        if event.category in [:message, :chat_presence, :chat_join],
          do: {:privacy, event.category},
          else: {:deny, :restricted_project}

      kind when kind in @known_kinds ->
        with :pass <- decide_external(connect, group, event),
             :pass <- decide_operator_internal_only(connect, group, event),
             :pass <- decide_governance(connect, group, kind, event) do
          decide_whitelist(connect, group, kind, event)
        end

      _unknown ->
        {:deny, :unknown_project_kind}
    end
  end

  defp decide_governance(connect, group, "standard", event) do
    cond do
      not SalixAgent.SwarmGovernance.strict?(group) ->
        :pass

      event.category == :chat_join ->
        :allow

      event.category == :chat_presence ->
        :pass

      # A private chat is never one the bot was brought into.
      event.chat_type == "p2p" ->
        :pass

      true ->
        case SalixIM.SwarmGovernance.blocked?(connect, event.chat_id) do
          true -> {:deny, :chat_not_authorized}
          false -> :pass
          {:error, _reason} = error -> error
        end
    end
  end

  defp decide_governance(_connect, _group, _kind, _event), do: :pass

  # The chat an event happens in: a message's, a card's, or the chat event's
  # own. `""` for none (a bot menu tap, a meeting).
  defp chat_id(envelope) do
    [
      ["event", "message", "chat_id"],
      ["event", "context", "open_chat_id"],
      ["event", "chat_id"]
    ]
    |> Enum.map(&text(at(envelope, &1)))
    |> Enum.find("", &(&1 != ""))
  end

  defp decide_external(connect, group, event) do
    cond do
      not deny_external?(group) ->
        :pass

      not actor_required?(event) ->
        :pass

      external_actor?(connect, event) ->
        {:deny, :external_sender}

      true ->
        :pass
    end
  end

  # An AI colleague (`operator`) Group only participates in proven internal
  # chats. Check both the signed actor tenant and the live conversation
  # audience before mirror, triage, Router, bound Task threads, or welcome.
  defp decide_operator_internal_only(connect, group, event) do
    cond do
      not SalixIM.OperatorAudience.operator_group_record?(group) ->
        :pass

      event.category == :chat_presence ->
        :pass

      actor_required?(event) and external_actor?(connect, event) ->
        {:deny, :external_chat}

      event.chat_id != "" ->
        case SalixIM.OperatorAudience.classify_conversation(connect, event.chat_id) do
          :internal_only -> :pass
          :external -> {:deny, :external_chat}
          :unknown -> {:deny, :audience_unknown}
        end

      event.actor_open_id != "" ->
        case SalixIM.OperatorAudience.classify_conversation(connect, "@" <> event.actor_open_id) do
          :internal_only -> :pass
          :external -> {:deny, :external_chat}
          :unknown -> {:deny, :audience_unknown}
        end

      true ->
        {:deny, :audience_unknown}
    end
  end

  defp external_actor?(connect, event) do
    connect_tenant = text(connect["tenant_key"])

    app_tenant =
      if event.header_tenant_key != "", do: event.header_tenant_key, else: connect_tenant

    cond do
      connect_tenant != "" and event.header_tenant_key != "" and
          event.header_tenant_key != connect_tenant ->
        true

      event.actor_tenant_required? ->
        app_tenant == "" or event.actor_tenant_key == "" or event.actor_tenant_key != app_tenant

      event.actor_tenant_key != "" ->
        app_tenant == "" or event.actor_tenant_key != app_tenant

      true ->
        false
    end
  end

  defp decide_whitelist(connect, group, kind, event) do
    cond do
      not whitelist_restricted?(group) ->
        :allow

      not actor_required?(event) ->
        :allow

      listed?(connect, group, kind, event.actor_open_id) ->
        :allow

      group_message?(event) or event.category == :chat_join ->
        {:observe_only, :not_in_inbound_whitelist}

      true ->
        {:deny, :not_in_inbound_whitelist}
    end
  end

  @doc """
  The rest of `{:observe_only, _}` after the caller kept the event in its
  message mirror: the bot added to a chat by a person outside the list is
  recorded as the bot's presence there (`SalixIM.ChatPresence.LarkSuite`),
  with no welcome and nothing for the Router. A group message needs nothing
  more: it goes to no group triage, which can answer in the chat or hand the
  batch to the Router; triage reads the mirror for context. Always `:ok`.
  """
  @spec observe_only(String.t(), map(), map()) :: :ok
  def observe_only(provider, connect, envelope)
      when provider in ["feishu", "lark"] and is_map(connect) and is_map(envelope) do
    if category(text(at(envelope, ["header", "event_type"]))) == :chat_join,
      do: SalixIM.ChatPresence.LarkSuite.observe_event(connect, envelope)

    :ok
  end

  # A group message is any envelope that carries a message outside a private
  # chat (a topic group included), whatever its event type says: a callback
  # that the provider routes by shape must not pass as some other event.
  defp group_message?(%{message?: true, chat_type: chat_type}),
    do: chat_type not in ["", "p2p"]

  defp group_message?(_event), do: false

  @doc """
  Whether the Group's inbound whitelist denies actors from external tenants.
  """
  @spec deny_external?(map()) :: boolean()
  def deny_external?(group) when is_map(group),
    do: match?(%{"deny_external" => true}, group["inbound_whitelist"])

  def deny_external?(_group), do: false

  @doc """
  Whether the Group's inbound whitelist is on: always for a `"cxo"` Group,
  even when its record lacks the field, and otherwise when
  `inbound_whitelist.restricted` is `true`.
  """
  @spec whitelist_restricted?(map()) :: boolean()
  def whitelist_restricted?(group) when is_map(group) do
    group_kind(group) == "cxo" or
      match?(%{"restricted" => true}, group["inbound_whitelist"])
  end

  defp actor_required?(%{message?: true}), do: true
  defp actor_required?(%{category: category}) when category in @actor_categories, do: true
  defp actor_required?(%{event_type: "vc.bot.meeting_invited_v1"}), do: true
  defp actor_required?(_event), do: false

  defp listed?(_connect, _group, _kind, ""), do: false

  defp listed?(connect, group, kind, open_id) do
    case SalixAgent.Principal.encode({:provider_user, text(connect["connect_id"]), open_id}) do
      {:ok, key} -> key in whitelist_keys(group, kind)
      :error -> false
    end
  end

  # A `"cxo"` Group admits only the Organization owners the server wrote into
  # `members`; any other Group also admits members expanded from selected
  # Feishu/Lark departments (`department_principals`) and its leads.
  defp whitelist_keys(group, "cxo"), do: keys(get_in(group, ["inbound_whitelist", "members"]))

  defp whitelist_keys(group, _kind) do
    keys(get_in(group, ["inbound_whitelist", "members"])) ++
      keys(group["department_principals"]) ++
      keys(group["lead_principals"])
  end

  defp keys(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp keys(_other), do: []

  @doc """
  Whether `connect` belongs to a `privacy` Group. A Group that cannot be read
  counts as one: callers use the answer to keep nothing.
  """
  @spec privacy_connect?(map()) :: boolean()
  def privacy_connect?(connect) when is_map(connect) do
    case connect_kind(connect) do
      {:ok, "privacy"} -> true
      {:ok, _kind} -> false
      {:error, _reason} -> true
    end
  end

  @doc "The `project_kind` of the connect's Group (`nil` for none), or `{:error, reason}`."
  @spec connect_kind(map()) :: {:ok, String.t() | nil} | {:error, term()}
  def connect_kind(connect) when is_map(connect) do
    with {:ok, group} <- group(connect), do: {:ok, group["project_kind"]}
  end

  defp group_kind(group) do
    case group["project_kind"] do
      nil -> "standard"
      kind -> kind
    end
  end

  # The connect's Group. A missing or unreadable Group record never falls back
  # to ordinary Swarm behavior: fail closed so restricted or operator Groups
  # cannot slip through.
  defp group(connect) do
    GroupDirectory.get_group(text(connect["group_id"]))
  end

  @doc "The Group `project_kind` values other than `\"standard\"`."
  @spec restricted_kinds() :: [String.t()]
  def restricted_kinds, do: @restricted_kinds

  @doc "Every `project_kind` value a Group may hold."
  @spec known_kinds() :: [String.t()]
  def known_kinds, do: @known_kinds

  defp category(event_type) do
    cond do
      event_type == "im.message.receive_v1" -> :message
      event_type == "card.action.trigger" -> :card_action
      event_type == SalixIM.LarkBotMenu.event_type() -> :bot_menu
      String.starts_with?(event_type, "vc.bot.") -> :meeting
      event_type == SalixIM.LarkChatJoin.event_type() -> :chat_join
      event_type in SalixIM.ChatPresence.LarkSuite.leave_events() -> :chat_presence
      event_type == "im.message.reaction.created_v1" -> :reaction
      true -> :other
    end
  end

  # An envelope that carries a message is the sender's act, whatever its type.
  defp actor_open_id(envelope, event_type, true)
       when event_type not in ["card.action.trigger", "vc.bot.meeting_invited_v1"],
       do: text(at(envelope, ["event", "sender", "sender_id", "open_id"]))

  defp actor_open_id(envelope, event_type, _message?), do: actor_open_id(envelope, event_type)

  defp actor_open_id(envelope, "im.message.receive_v1"),
    do: text(at(envelope, ["event", "sender", "sender_id", "open_id"]))

  defp actor_open_id(envelope, "card.action.trigger"),
    do: text(at(envelope, ["event", "operator", "open_id"]))

  defp actor_open_id(envelope, "vc.bot.meeting_invited_v1"),
    do: SalixIM.Provider.Lark.MeetingBot.open_id(at(envelope, ["event", "inviter"]))

  defp actor_open_id(envelope, event_type) do
    cond do
      event_type == SalixIM.LarkBotMenu.event_type() ->
        SalixIM.LarkBotMenu.operator_open_id(envelope)

      event_type == SalixIM.LarkChatJoin.event_type() ->
        text(at(envelope, ["event", "operator_id", "open_id"]))

      event_type == "im.message.reaction.created_v1" ->
        text(at(envelope, ["event", "user_id", "open_id"]))

      true ->
        ""
    end
  end

  defp actor_tenant_required?(_category, true), do: true

  defp actor_tenant_required?(category, _message?),
    do: category in [:message, :card_action, :chat_join]

  # Same precedence as `actor_open_id/3`: any envelope carrying a message is
  # the sender's act, whatever its event_type says.
  defp actor_tenant_key(envelope, event_type, true)
       when event_type not in ["card.action.trigger", "vc.bot.meeting_invited_v1"],
       do: text(at(envelope, ["event", "sender", "tenant_key"]))

  defp actor_tenant_key(envelope, event_type, _message?),
    do: actor_tenant_key(envelope, event_type)

  defp actor_tenant_key(envelope, "im.message.receive_v1"),
    do: text(at(envelope, ["event", "sender", "tenant_key"]))

  defp actor_tenant_key(envelope, "card.action.trigger"),
    do: text(at(envelope, ["event", "operator", "tenant_key"]))

  defp actor_tenant_key(envelope, "vc.bot.meeting_invited_v1"),
    do: text(at(envelope, ["event", "inviter", "tenant_key"]))

  defp actor_tenant_key(envelope, event_type) do
    cond do
      event_type == SalixIM.LarkBotMenu.event_type() ->
        text(at(envelope, ["event", "operator", "tenant_key"]))

      event_type == SalixIM.LarkChatJoin.event_type() ->
        text(at(envelope, ["event", "operator_tenant_key"]))

      event_type == "im.message.reaction.created_v1" ->
        first_non_empty([
          text(at(envelope, ["event", "user_id", "tenant_key"])),
          text(at(envelope, ["event", "tenant_key"]))
        ])

      true ->
        ""
    end
  end

  defp first_non_empty(list), do: Enum.find(list, "", &(&1 != ""))

  defp at(value, []), do: value
  defp at(%{} = map, [key | rest]), do: at(Map.get(map, key), rest)
  defp at(_value, _path), do: nil

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
