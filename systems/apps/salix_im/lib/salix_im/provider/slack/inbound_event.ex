defmodule SalixIM.Provider.Slack.InboundEvent do
  @moduledoc """
  Stateless normalization for verified inbound Slack Events API payloads.

  Slack ingress evaluates event shape, authorship, own-connect echo, thread
  coordinates, and content eligibility across both `ProviderHTTP` and
  `TriageCallbackRouter`. Keeping those predicates here prevents the two
  boundaries from drifting on message subtypes (such as `file_share` or
  `thread_broadcast`) and gives callback diagnostics a consistent, bounded,
  non-PII description of every event.

  This module intentionally preserves the distinction between two authorship
  predicates used at different boundaries:

    * `bot_authored?/1` checks `bot_id` or `bot_profile`, matching
      `TriageCallbackRouter` and `IdentityContract` (a bare `app_id` alone does
      not prove bot authorship for Triage routing).
    * `app_authored?/1` checks `bot_id` or `app_id`, matching `ProviderHTTP`'s
      conservative command-authority withholding and `SourceMessageId.app/3`
      deduplication contract.
  """

  alias SalixIM.Provider.Slack.{Addressee, TableBlocks}

  @human_body_subtypes ["", "thread_broadcast"]
  @human_file_subtypes ["", "file_share", "thread_broadcast"]
  @agent_body_subtypes ["", "bot_message", "thread_broadcast", "file_share"]
  @enqueueable_message_subtypes ["", "bot_message", "thread_broadcast"]
  @known_diagnostic_subtypes MapSet.new([
                               "bot_message",
                               "channel_archive",
                               "channel_join",
                               "channel_leave",
                               "channel_name",
                               "channel_purpose",
                               "channel_topic",
                               "channel_unarchive",
                               "ekm_access_denied",
                               "file_comment",
                               "file_mention",
                               "file_share",
                               "group_archive",
                               "group_join",
                               "group_leave",
                               "group_name",
                               "group_purpose",
                               "group_topic",
                               "group_unarchive",
                               "me_message",
                               "message_changed",
                               "message_deleted",
                               "message_replied",
                               "pinned_item",
                               "reminder_add",
                               "thread_broadcast",
                               "tombstone",
                               "unpinned_item"
                             ])

  @type ignore_reason ::
          :app_address_mismatch
          | :before_materialization_cutoff
          | :channel_auto_join_disabled
          | :connect_disabled
          | :directed_elsewhere
          | :empty_message
          | :inadmissible_message
          | :invalid_task_card_metadata_route
          | :misdirected_app_mention
          | :non_router_inbound_agent
          | :not_human_command
          | :not_relevant
          | :own_bot_message
          | :task_card_echo
          | :thread_left
          | :triage_ambient_observation
          | :unsupported_event

  @doc "Trimmed Slack event type (for example `\"message\"` or `\"app_mention\"`)."
  @spec type(term()) :: String.t()
  def type(event) when is_map(event), do: trim(event["type"])
  def type(_event), do: ""

  @doc """
  Trimmed Slack event subtype (`\"\"` when absent/blank, or `:invalid` when
  present as a non-string JSON value so malformed payloads never match the
  plain-message allowlist).
  """
  @spec subtype(term()) :: String.t() | :invalid
  def subtype(%{"subtype" => nil}), do: ""
  def subtype(%{"subtype" => sub}) when is_binary(sub), do: String.trim(sub)
  def subtype(%{"subtype" => _non_string}), do: :invalid
  def subtype(event) when is_map(event), do: ""
  def subtype(_event), do: ""

  @doc "Trimmed message text."
  @spec text(term()) :: String.t()
  def text(event) when is_map(event), do: trim(event["text"])
  def text(_event), do: ""

  @doc "True when the event carries non-blank message text."
  @spec has_text?(term()) :: boolean()
  def has_text?(event), do: text(event) != ""

  @doc "True when the event carries at least one structured Slack file map."
  @spec has_files?(term()) :: boolean()
  def has_files?(event) when is_map(event) do
    event["files"] |> List.wrap() |> Enum.any?(&is_map/1)
  end

  def has_files?(_event), do: false

  @doc """
  True when `ProviderHTTP` can extract deliverable content from the event
  (text, structured files, or Slack table blocks).
  """
  @spec has_deliverable_content?(term()) :: boolean()
  def has_deliverable_content?(event) when is_map(event) do
    has_text?(event) or has_files?(event) or TableBlocks.from_message(event) != []
  end

  def has_deliverable_content?(_event), do: false

  @doc "Extracts the Slack channel ID from either string or object `channel` fields."
  @spec channel_id(term()) :: String.t()
  def channel_id(event) when is_map(event) do
    channel = event["channel"]

    first_nonblank([
      if(is_map(channel), do: channel["id"], else: channel),
      event["channel_id"]
    ])
  end

  def channel_id(_event), do: ""

  @doc "Extracts the Slack user ID from either string or `%{\"id\" => ...}` `user` fields."
  @spec user_id(term()) :: String.t()
  def user_id(%{"user" => %{"id" => id}}), do: trim(id)
  def user_id(%{"user" => user_id}), do: trim(user_id)
  def user_id(_event), do: ""

  @doc "Extracts the best-available actor ID for an agent/bot-authored event."
  @spec agent_actor_id(term()) :: String.t()
  def agent_actor_id(event) when is_map(event) do
    profile = bot_profile(event)
    first_nonblank([user_id(event), event["bot_id"], profile["id"], event["app_id"]])
  end

  def agent_actor_id(_event), do: ""

  @doc """
  Extracts the parent `thread_ts`, falling back to `root.thread_ts` or `root.ts`
  for `thread_broadcast` callbacks when top-level `thread_ts` is absent.
  """
  @spec thread_ts(term()) :: String.t()
  def thread_ts(event) when is_map(event) do
    case trim(event["thread_ts"]) do
      "" ->
        if subtype(event) == "thread_broadcast" and is_map(event["root"]) do
          first_nonblank([event["root"]["thread_ts"], event["root"]["ts"]])
        else
          ""
        end

      ts ->
        ts
    end
  end

  def thread_ts(_event), do: ""

  @doc "True when the event is a reply inside a parent thread (not the thread root itself)."
  @spec thread_reply?(term()) :: boolean()
  def thread_reply?(event) when is_map(event) do
    parent_ts = thread_ts(event)
    parent_ts != "" and parent_ts != trim(event["ts"])
  end

  def thread_reply?(_event), do: false

  @doc "True when the event is a `message` callback inside a Slack `im` DM channel."
  @spec direct_message?(term()) :: boolean()
  def direct_message?(event) when is_map(event) do
    type(event) == "message" and trim(event["channel_type"]) == "im"
  end

  def direct_message?(_event), do: false

  @doc """
  True when the event carries Slack bot authorship (`bot_id` or `bot_profile`).

  Used by `TriageCallbackRouter` to separate human and peer-agent lanes.
  """
  @spec bot_authored?(term()) :: boolean()
  def bot_authored?(event) when is_map(event) do
    trim(event["bot_id"]) != "" or is_map(event["bot_profile"])
  end

  def bot_authored?(_event), do: false

  @doc """
  True when the event carries `bot_id` or `app_id`.

  Used by `ProviderHTTP` to withhold control-command authority and assign
  app-scoped source message IDs.
  """
  @spec app_authored?(term()) :: boolean()
  def app_authored?(event) when is_map(event) do
    trim(event["bot_id"]) != "" or trim(event["app_id"]) != ""
  end

  def app_authored?(_event), do: false

  @doc """
  True when the event was authored by this Slack connect itself under
  `ProviderHTTP`'s delivery rules.

  When `event["user"]` is present, `bot_user_id` is authoritative. Otherwise,
  `bot_id` and `app_id` are checked, failing closed for bot-id-only callbacks on
  legacy connects that have not yet persisted `bot_id` or `app_id`.
  """
  @spec from_own_connect?(term(), term()) :: boolean()
  def from_own_connect?(connect, event) when is_map(connect) and is_map(event) do
    bot_user_id = trim(connect["bot_user_id"])
    event_user_id = user_id(event)

    if event_user_id != "" do
      bot_user_id != "" and event_user_id == bot_user_id
    else
      connect_app_id = trim(connect["app_id"])
      connect_bot_id = trim(connect["bot_id"])
      event_app_id = first_nonblank([event["app_id"], bot_profile(event)["app_id"]])
      event_bot_id = trim(event["bot_id"])

      cond do
        connect_bot_id != "" and event_bot_id != "" ->
          event_bot_id == connect_bot_id

        connect_app_id != "" and event_app_id != "" ->
          event_app_id == connect_app_id

        # A legacy connect without bot_id cannot safely distinguish a bot-id-only
        # self event from another app. Fail closed until the explicit backfill
        # resolves and persists the connected bot identity.
        event_bot_id != "" ->
          true

        true ->
          false
      end
    end
  end

  def from_own_connect?(_connect, _event), do: false

  @doc """
  Conservative self-echo check for `TriageCallbackRouter` peer-agent
  continuations.

  Matches if `user` equals `connect["bot_user_id"]` (including failing closed
  when both are blank), or if `bot_id` or `app_id` matches the connect.
  Keeping this separate from `from_own_connect?/2` preserves the existing
  Triage provisioned wakeup surface without expanding it.
  """
  @spec from_own_triage_connect?(term(), term()) :: boolean()
  def from_own_triage_connect?(connect, event) when is_map(connect) and is_map(event) do
    user_id(event) == trim(connect["bot_user_id"]) or
      (trim(event["bot_id"]) != "" and trim(event["bot_id"]) == trim(connect["bot_id"])) or
      (trim(event["app_id"]) != "" and trim(event["app_id"]) == trim(connect["app_id"]))
  end

  def from_own_triage_connect?(_connect, _event), do: false

  @doc """
  True for a human-authored Slack message admissible at the Triage callback
  router boundary: plain/broadcast text or plain/file_share/broadcast files.
  """
  @spec admissible_human_message?(term()) :: boolean()
  def admissible_human_message?(event) when is_map(event) do
    sub = subtype(event)

    user_id(event) != "" and
      ((sub in @human_body_subtypes and has_text?(event)) or
         (sub in @human_file_subtypes and has_files?(event)))
  end

  def admissible_human_message?(_event), do: false

  @doc """
  True for a peer-app/bot-authored Slack message admissible at the Triage
  callback router continuation boundary.
  """
  @spec admissible_agent_message?(term()) :: boolean()
  def admissible_agent_message?(event) when is_map(event) do
    subtype(event) in @agent_body_subtypes and agent_actor_id(event) != "" and
      (has_text?(event) or has_files?(event))
  end

  def admissible_agent_message?(_event), do: false

  @doc """
  True for a `message` event eligible to enter `ProviderHTTP`'s delivery gate
  (empty/`bot_message`/`thread_broadcast` subtypes, or any message carrying
  structured files).
  """
  @spec enqueueable_message?(term()) :: boolean()
  def enqueueable_message?(event) when is_map(event) do
    type(event) == "message" and
      (subtype(event) in @enqueueable_message_subtypes or has_files?(event))
  end

  def enqueueable_message?(_event), do: false

  @doc """
  Closed-set reason for a callback that fell through to observation-only on a
  Triage-provisioned connect.
  """
  @spec provisioned_ignore_reason(term(), term()) :: ignore_reason()
  def provisioned_ignore_reason(connect, event) when is_map(event) do
    event_type = type(event)
    event_subtype = subtype(event)

    cond do
      from_own_connect?(connect, event) or
          (bot_authored?(event) and from_own_triage_connect?(connect, event)) ->
        :own_bot_message

      event_type not in ["message", "app_mention"] ->
        :unsupported_event

      bot_authored?(event) ->
        cond do
          event_subtype not in @agent_body_subtypes -> :unsupported_event
          not has_text?(event) and not has_files?(event) -> :empty_message
          not admissible_agent_message?(event) -> :inadmissible_message
          true -> :triage_ambient_observation
        end

      event_type == "app_mention" and not Addressee.mentions_self?(connect, event) ->
        :misdirected_app_mention

      event_subtype not in @human_file_subtypes ->
        :unsupported_event

      not has_text?(event) and not has_files?(event) ->
        :empty_message

      not admissible_human_message?(event) ->
        :inadmissible_message

      true ->
        :triage_ambient_observation
    end
  end

  def provisioned_ignore_reason(_connect, _event), do: :unsupported_event

  @doc "Bounded non-PII author classification for Slack callback diagnostics."
  @spec author_kind(term(), term()) :: String.t()
  def author_kind(connect, event) when is_map(event) do
    cond do
      from_own_connect?(connect, event) -> "own_bot"
      bot_authored?(event) -> "bot"
      app_authored?(event) and user_id(event) != "" -> "app_user"
      app_authored?(event) -> "app"
      user_id(event) != "" -> "human"
      true -> "unknown"
    end
  end

  def author_kind(_connect, _event), do: "unknown"

  @doc """
  Bounded, low-cardinality, non-PII event shape fields attached to Slack
  callback diagnostics.

  Unknown, non-string, or untrusted `subtype` values are collapsed to `\"other\"`
  so raw unauthenticated callback input cannot enter Operations evidence or
  crash diagnostic construction.
  """
  @spec diagnostic_fields(term(), term()) :: %{
          event_subtype: String.t(),
          author_kind: String.t(),
          has_text: boolean(),
          has_files: boolean(),
          is_thread_reply: boolean()
        }
  def diagnostic_fields(connect, event) when is_map(event) do
    %{
      event_subtype: diagnostic_subtype(event),
      author_kind: author_kind(connect, event),
      has_text: has_text?(event),
      has_files: has_files?(event),
      is_thread_reply: thread_reply?(event)
    }
  end

  def diagnostic_fields(_connect, _event) do
    %{
      event_subtype: "",
      author_kind: "unknown",
      has_text: false,
      has_files: false,
      is_thread_reply: false
    }
  end

  defp diagnostic_subtype(event) do
    case subtype(event) do
      "" -> ""
      :invalid -> "other"
      sub -> if MapSet.member?(@known_diagnostic_subtypes, sub), do: sub, else: "other"
    end
  end

  defp bot_profile(%{"bot_profile" => profile}) when is_map(profile), do: profile
  defp bot_profile(_event), do: %{}

  defp first_nonblank(values), do: Enum.find_value(values, "", &(trim(&1) != "" && trim(&1)))
  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)

  defp trim(value) when is_integer(value) or is_float(value) or is_atom(value),
    do: value |> to_string() |> String.trim()

  defp trim(_non_scalar), do: ""
end
