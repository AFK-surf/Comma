defmodule SalixIM.SlackActivity do
  @moduledoc """
  Bounded, strictly read-only check for persisted real Slack human interaction
  activity in a Salix group.

  Checks persisted Slack interaction evidence in order:

    1. `CasRecord.get(Keys.ctl_im_slack_router_status_window(connect_id))` —
       only counts as `seen: true` when the record contains a positive inbound
       timestamp (`last_inbound_at > 0`).
    2. Bounded page read of the group's fixed Router `user_chat` conversation,
       matching `metadata["provider"] == "slack"` (or `client_metadata`) while
       excluding automatic admin/onboarding/system events
       (`member_joined_channel`, `channel_created`, `onboarding_report`, etc.)
       and requiring real interactive Slack event types (`message`,
       `app_mention`, `slash_command`, `interactive`, etc.) or human sender
       identity.
    3. If Router `user_chat` is truncated (`has_older` or `has_newer`) without
       a hit, returns `status: "unknown", seen: false`.
    4. If Router `user_chat` has no hit and is not truncated, checks whether
       `ctl_im_slack_thread_bindings` or `ctl_im_slack_thread_route_owners` has
       records; because manual task bindings can populate those prefixes before
       any human Slack message, their presence alone returns `status: "unknown",
       seen: false` (never `seen: true` / `ready: true`).
  """

  alias SalixIM.{ConversationIds, Conversations, GroupDirectory}
  alias SalixStore.{CasRecord, Crypto, Keys, S3}

  @default_router_message_limit 100

  @excluded_event_types MapSet.new(~w(
    member_joined_channel
    channel_created
    onboarding_report
    channel_archive
    channel_unarchive
    channel_deleted
    channel_rename
    member_left_channel
    app_uninstalled
    tokens_revoked
    reaction_removed
  ))

  @interaction_event_types MapSet.new(~w(
    message
    app_mention
    slash_command
    interactive
    block_actions
    view_submission
    shortcut
    message_action
  ))

  @spec status(String.t(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def status(group_id, connect_id \\ nil, opts \\ []) when is_binary(group_id) do
    limit = Keyword.get(opts, :router_message_limit, @default_router_message_limit)

    case check_router_status_window(connect_id) do
      {:seen, source} ->
        {:ok, %{"status" => "known", "seen" => true, "source" => source}}

      {:error, _reason} = err ->
        err

      :none ->
        check_router_and_thread_evidence(group_id, limit)
    end
  end

  defp check_router_status_window(connect_id) when is_binary(connect_id) and connect_id != "" do
    case CasRecord.get(Keys.ctl_im_slack_router_status_window(connect_id)) do
      {:ok, record} ->
        if has_inbound_timestamp?(record) do
          {:seen, "router_status_window"}
        else
          :none
        end

      {:error, :not_found} ->
        :none

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_router_status_window(_), do: :none

  defp has_inbound_timestamp?(record) when is_map(record) do
    positive_int?(record["last_inbound_at"]) or
      (is_list(record["targets"]) and
         Enum.any?(record["targets"], fn target ->
           is_map(target) and positive_int?(target["last_inbound_at"])
         end))
  end

  defp positive_int?(v) when is_integer(v) and v > 0, do: true
  defp positive_int?(_), do: false

  defp check_router_and_thread_evidence(group_id, limit) do
    case check_router_user_chat(group_id, limit) do
      {:ok, %{"status" => "known", "seen" => true}} = hit ->
        hit

      {:ok, %{"status" => "unknown"}} = truncated ->
        truncated

      {:ok, %{"status" => "known", "seen" => false}} ->
        check_unproven_thread_records(group_id)

      {:error, _reason} = err ->
        err
    end
  end

  defp check_unproven_thread_records(group_id) do
    with :none <-
           check_prefix_exists(
             Keys.ctl_im_slack_thread_bindings_prefix(group_id),
             "thread_bindings_only"
           ),
         :none <- check_prefix_exists(route_owners_prefix(group_id), "thread_route_owners_only") do
      {:ok, %{"status" => "known", "seen" => false, "source" => "none"}}
    else
      {:present, source} ->
        {:ok, %{"status" => "unknown", "seen" => false, "source" => source}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_prefix_exists(prefix, source) do
    case S3.list(prefix, max_keys: 1) do
      {:ok, %{objects: [_ | _]}} -> {:present, source}
      {:ok, %{objects: []}} -> :none
      {:error, reason} -> {:error, reason}
    end
  end

  defp route_owners_prefix(group_id) do
    "ctl/im_slack_thread_route_owners/#{Crypto.hex(group_id)}/"
  end

  defp check_router_user_chat(group_id, limit) do
    with {:ok, group} <- GroupDirectory.get_group(group_id),
         {:ok, conversation_id} <- ConversationIds.group_router(group),
         {:ok, page} <-
           Conversations.list_group_conversation_message_page(group_id, conversation_id,
             limit: limit
           ) do
      messages = Map.get(page, "messages", [])
      has_older = Map.get(page, "has_older") == true
      has_newer = Map.get(page, "has_newer") == true

      cond do
        Enum.any?(messages, &slack_interaction_message?/1) ->
          {:ok, %{"status" => "known", "seen" => true, "source" => "router_user_chat"}}

        has_older or has_newer ->
          {:ok,
           %{"status" => "unknown", "seen" => false, "source" => "router_user_chat_truncated"}}

        true ->
          {:ok, %{"status" => "known", "seen" => false, "source" => "none"}}
      end
    else
      {:error, :not_found} ->
        {:ok, %{"status" => "known", "seen" => false, "source" => "none"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp slack_interaction_message?(msg) when is_map(msg) do
    not non_human_authored?(msg) and
      (slack_interaction_metadata?(msg["metadata"]) or
         slack_interaction_metadata?(msg["client_metadata"]))
  end

  defp slack_interaction_message?(_), do: false

  defp non_human_authored?(msg) when is_map(msg) do
    candidates = [
      msg,
      msg["metadata"],
      msg["client_metadata"],
      msg["payload"],
      msg["agent_input"],
      is_map(msg["payload"]) && msg["payload"]["metadata"],
      is_map(msg["agent_input"]) && msg["agent_input"]["metadata"]
    ]

    Enum.any?(candidates, fn
      map when is_map(map) ->
        map["app_authored"] == true or
          map[:app_authored] == true or
          map["bot_authored"] == true or
          map[:bot_authored] == true or
          normalize_str(map["trusted_origin"] || map[:trusted_origin]) == "provider_system" or
          normalize_str(map["source_actor_type"] || map[:source_actor_type]) == "provider_system"

      _ ->
        false
    end)
  end

  defp slack_interaction_metadata?(meta) when is_map(meta) do
    provider = normalize_str(meta["provider"] || meta[:provider])
    event_type = normalize_str(meta["event_type"] || meta[:event_type])
    actor_type = normalize_str(meta["source_actor_type"] || meta[:source_actor_type])
    check_kind = normalize_str(meta["check_kind"] || meta[:check_kind])

    user_id =
      normalize_str(meta["user_id"] || meta[:user_id] || meta["sender_id"] || meta[:sender_id])

    provider == "slack" and
      actor_type != "provider_system" and
      check_kind == nil and
      not MapSet.member?(@excluded_event_types, event_type) and
      (MapSet.member?(@interaction_event_types, event_type) or
         (is_nil(event_type) and not is_nil(user_id)))
  end

  defp slack_interaction_metadata?(_), do: false

  defp normalize_str(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  defp normalize_str(_), do: nil
end
