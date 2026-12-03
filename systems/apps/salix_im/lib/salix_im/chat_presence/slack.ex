defmodule SalixIM.ChatPresence.Slack do
  @moduledoc "Enumerates an installation's Slack channels and audits their current audiences."

  @behaviour SalixIM.ChatPresence.Adapter

  alias SalixIM.ChatPresence
  alias SalixIM.Provider.Slack.{API, AudiencePlacement}
  alias SalixIM.ProviderConnects

  @page_size 20
  @directory_pages 20
  @directory_page_size 200
  @member_limit 1_000
  @lookup_budget 100
  @request_opts [timeout_ms: 2_000]
  @pacing_key {__MODULE__, :next_request_ms}
  @request_intervals %{
    "users.list" => 3_500,
    "users.conversations" => 1_500,
    "conversations.info" => 1_500,
    "conversations.members" => 750,
    "users.info" => 750
  }
  @events ~w(member_joined_channel member_left_channel channel_id_changed)
  @gone_errors ~w(not_in_channel channel_not_found is_archived)

  @doc false
  def with_pacing(fun) do
    Process.put(@pacing_key, %{})

    try do
      fun.()
    after
      Process.delete(@pacing_key)
    end
  end

  defp pace(method) do
    if deadlines = Process.get(@pacing_key) do
      now = SystemsClock.monotonic_time(:millisecond)
      delay = max(Map.get(deadlines, method, now) - now, 0)
      if delay > 0, do: SystemsClock.sleep(delay)

      next = SystemsClock.monotonic_time(:millisecond) + Map.fetch!(@request_intervals, method)
      Process.put(@pacing_key, Map.put(deadlines, method, next))
    end
  end

  @impl true
  def prepare(connect) do
    case directory(connect, nil, MapSet.new(), %{}, @directory_pages) do
      {:ok, known} -> {:ok, %{known: known, scope_missing: false, lookups: @lookup_budget}}
      {:error, :scope_missing} -> {:ok, %{known: %{}, scope_missing: true, lookups: 0}}
      {:error, :rate_limited} = error -> error
      {:error, _} -> {:ok, %{known: %{}, scope_missing: false, lookups: @lookup_budget}}
    end
  end

  @impl true
  def fetch_page(connect, cursor) do
    with {:ok, state} <- prepare(connect),
         {:ok, rows, next, _state} <- fetch_page(connect, cursor, state) do
      {:ok, rows, next}
    end
  end

  @impl true
  def fetch_page(connect, cursor, state) do
    fields =
      [types: "public_channel,private_channel", exclude_archived: true, limit: @page_size]
      |> page_fields(connect, cursor)

    with {:ok, channels, next} <- page(connect, "users.conversations", "channels", fields),
         {:ok, rows, state} <- audit_channels(connect, channels, state) do
      {:ok, rows, next, state}
    end
  end

  defp directory(_connect, _cursor, _seen, _known, 0), do: {:error, :directory_budget_exceeded}

  defp directory(connect, cursor, seen, known, remaining) do
    fields = page_fields([limit: @directory_page_size], connect, cursor)

    with {:ok, users, next} <- page(connect, "users.list", "members", fields) do
      known =
        Enum.reduce(users, known, fn
          %{"id" => id} = user, acc when is_binary(id) and id != "" ->
            case AudiencePlacement.classify_user(connect, user) do
              :internal -> Map.put(acc, id, :internal)
              _ -> Map.delete(acc, id)
            end

          _user, acc ->
            acc
        end)

      cond do
        is_nil(next) -> {:ok, known}
        MapSet.member?(seen, next) -> {:error, :invalid_pagination}
        true -> directory(connect, next, MapSet.put(seen, next), known, remaining - 1)
      end
    end
  end

  defp audit_channels(connect, channels, state) do
    # Slack omits is_member in its self-list. An explicit false still excludes
    # an entry. The subsequent roster read checks for departures during a walk.
    Enum.reduce_while(channels, {:ok, [], state}, fn
      %{} = channel, {:ok, rows, state} ->
        if channel["is_member"] == false or
             Enum.any?(~w(is_im is_mpim is_archived), &(channel[&1] == true)) do
          {:cont, {:ok, rows, state}}
        else
          case audit_channel(connect, channel, state) do
            {:ok, row, state} -> {:cont, {:ok, [row | rows], state}}
            :gone -> {:cont, {:ok, rows, state}}
            {:error, _} = error -> {:halt, error}
          end
        end

      _channel, _ ->
        {:halt, {:error, :invalid_page}}
    end)
  end

  defp audit_channel(connect, %{"id" => id} = channel, state)
       when is_binary(id) and id != "" do
    if channel["is_ext_shared"] == true do
      {:ok, row(connect, channel, "external", "platform_flag_external"), state}
    else
      case audit_members(connect, channel, state) do
        {:ok, boundary, basis, state} -> {:ok, row(connect, channel, boundary, basis), state}
        other -> other
      end
    end
  end

  defp audit_channel(_connect, _channel, _state), do: {:error, :invalid_page}

  defp audit_members(connect, channel, state) do
    token = API.installation(connect)

    fetch = fn cursor ->
      fields = [channel: channel["id"], limit: 200]
      fields = if cursor, do: Keyword.put(fields, :cursor, cursor), else: fields
      pace("conversations.members")
      API.request_form(token, "conversations.members", fields, @request_opts)
    end

    with {:ok, ids} when ids != [] <-
           API.conversation_members_complete(token, channel["id"], @member_limit,
             fetch_page: fetch
           ) do
      cond do
        ambiguous_shared?(channel) -> {:ok, "unknown", "shared_flag_ambiguous", state}
        state.scope_missing -> {:ok, "unknown", "scope_missing", state}
        # Coverage audits Grid-shared channels. ConversationAudience
        # independently rejects shared channels for delegation and replies.
        true -> classify_members(connect, channel, ids, state)
      end
    else
      :incomplete -> {:ok, "unknown", "member_list_truncated", state}
      {:ok, []} -> {:ok, "unknown", "audit_pending", state}
      :error -> {:ok, "unknown", "read_failed", state}
    end
  rescue
    error in API.Error ->
      case error.message do
        gone when gone in @gone_errors ->
          :gone

        _ ->
          case AudiencePlacement.read_error(error) do
            :rate_limited -> {:error, :rate_limited}
            reason -> {:ok, "unknown", Atom.to_string(reason), state}
          end
      end
  end

  defp ambiguous_shared?(channel) do
    channel["is_shared"] == true and channel["is_ext_shared"] != true and
      channel["is_org_shared"] != true and
      not (is_boolean(channel["is_ext_shared"]) and is_boolean(channel["is_org_shared"]))
  end

  defp classify_members(connect, channel, ids, state) do
    Enum.reduce_while(ids, {nil, state}, fn id, {pending, state} ->
      case member_placement(connect, id, state) do
        {:external, state} -> {:halt, {:external, state}}
        {:rate_limited, state} -> {:halt, {:rate_limited, state}}
        {:internal, state} -> {:cont, {pending, state}}
        {reason, state} -> {:cont, {unknown_reason(pending, reason), state}}
      end
    end)
    |> case do
      {:rate_limited, _state} ->
        {:error, :rate_limited}

      {:external, state} ->
        {:ok, "external", "member_audit_external", state}

      {nil, state} ->
        cond do
          channel["is_ext_shared"] != false ->
            {:ok, "unknown", "audit_pending", state}

          ProviderConnects.member_scope(connect) == "external" ->
            {:ok, "unknown", "connect_policy_unverified", state}

          true ->
            {:ok, "internal", "member_audit_org_connect", state}
        end

      {reason, state} ->
        {:ok, "unknown", Atom.to_string(reason), state}
    end
  end

  defp member_placement(connect, id, state) when is_binary(id) and id != "" do
    case Map.fetch(state.known, id) do
      {:ok, placement} ->
        {placement, state}

      :error ->
        lookup_member(connect, id, state)
    end
  end

  defp member_placement(_connect, _id, state), do: {:read_failed, state}

  defp lookup_member(connect, id, state) do
    placement =
      AudiencePlacement.lookup_user(connect, id, fn connect, id ->
        cond do
          state.scope_missing ->
            :scope_missing

          state.lookups == 0 ->
            :audit_pending

          true ->
            pace("users.info")
            AudiencePlacement.read_user(connect, id, @request_opts)
        end
      end)

    state = %{
      state
      | known: Map.put(state.known, id, placement),
        scope_missing: state.scope_missing or placement == :scope_missing,
        lookups: max(state.lookups - 1, 0)
    }

    {placement, state}
  end

  defp unknown_reason(_pending, :scope_missing), do: :scope_missing
  defp unknown_reason(:scope_missing, _reason), do: :scope_missing
  defp unknown_reason(_pending, :read_failed), do: :read_failed
  defp unknown_reason(:read_failed, _reason), do: :read_failed
  defp unknown_reason(_pending, _reason), do: :audit_pending

  defp row(connect, channel, boundary, basis) do
    names_since = SystemsRuntime.get_env(:salix_im, :group_coverage_dashboard_names_since)

    {segment, scope} =
      if channel["is_ext_shared"] == true or channel["is_org_shared"] == true do
        {"shared", "global"}
      else
        {present_id(connect["enterprise_id"]) || connect["workspace_id"], "provider_tenant"}
      end

    %{
      "chat_id" => channel["id"],
      "dedupe_key" => "slack:#{segment}:#{channel["id"]}",
      "dedupe_scope" => scope,
      "name" => channel["name"],
      "dashboard_name" =>
        if(
          not is_nil(names_since) and channel["is_channel"] == true and
            channel["is_private"] == false,
          do: channel["name"]
        ),
      "observed_boundary" => boundary,
      "boundary_basis" => basis
    }
  end

  defp page(connect, method, key, fields) do
    pace(method)

    limit = Keyword.fetch!(fields, :limit)

    case API.request_form(API.installation(connect), method, fields, @request_opts) do
      %{^key => records} = body when is_list(records) and length(records) <= limit ->
        case get_in(body, ["response_metadata", "next_cursor"]) do
          nil -> {:ok, records, nil}
          cursor when is_binary(cursor) -> {:ok, records, present_id(cursor)}
          _ -> {:error, :invalid_pagination}
        end

      _ ->
        {:error, :invalid_page}
    end
  rescue
    error in API.Error -> {:error, AudiencePlacement.read_error(error)}
  end

  defp page_fields(fields, connect, cursor) do
    fields = Keyword.put(fields, :team_id, connect["workspace_id"])
    if cursor, do: Keyword.put(fields, :cursor, cursor), else: fields
  end

  defp present_id(id) when is_binary(id), do: if(String.trim(id) != "", do: id)
  defp present_id(_id), do: nil

  @doc false
  def observe_event(connect, %{"event" => %{"type" => type} = event}, timestamp)
      when type in @events and is_integer(timestamp) and timestamp > 0 do
    ChatPresence.project(fn ->
      with {:ok, scope} <- ChatPresence.cft_scope(connect) do
        apply_event(type, connect, scope, event, timestamp)
      end
    end)
  end

  def observe_event(
        connect,
        %{
          "event" => %{
            "type" => "message",
            "subtype" => "channel_convert_to_private",
            "channel" => id
          }
        },
        timestamp
      )
      when is_binary(id) and id != "" and is_integer(timestamp) and timestamp > 0 do
    chat = row(connect, %{"id" => id}, "unknown", "audit_pending")
    ChatPresence.redact_dashboard_name(connect, chat, timestamp)
  end

  def observe_event(_connect, _envelope, _timestamp), do: :ok

  defp apply_event("channel_id_changed", connect, scope, event, ts) do
    with old when is_binary(old) and old != "" <- event["old_channel_id"],
         new when is_binary(new) and new != "" and new != old <- event["new_channel_id"] do
      chat =
        case channel_info(connect, new, timeout_ms: 750, pool_retries: 0) do
          {:ok, %{"is_ext_shared" => true} = channel} ->
            row(connect, channel, "external", "platform_flag_external")

          {:ok, channel} ->
            row(connect, channel, "unknown", "audit_pending")

          _ ->
            %{}
        end

      ChatPresence.migrate_chat(scope, old, chat, ts)
    end
  end

  defp apply_event(type, connect, scope, event, ts) do
    with id when is_binary(id) and id != "" <- event["channel"],
         user when is_binary(user) and user != "" <- event["user"],
         true <- event["channel_type"] in [nil, "C", "G"] and event["is_mpim"] != true do
      case {type, user == connect["bot_user_id"]} do
        {"member_joined_channel", true} ->
          observe_join(connect, scope, id, ts)

        {"member_joined_channel", false} ->
          observe_member_join(connect, scope, id, user, ts)

        {"member_left_channel", true} ->
          ChatPresence.mark_left(scope, id, ts)

        _ ->
          :ok
      end
    end
  end

  defp observe_member_join(connect, scope, id, user, ts) do
    placement =
      AudiencePlacement.lookup_user(connect, user, fn connect, user ->
        AudiencePlacement.read_user(connect, user, timeout_ms: 750, pool_retries: 0)
      end)

    case placement do
      :internal ->
        :ok

      :external ->
        record_member_join(connect, scope, id, "external", "member_audit_external", ts)

      _ ->
        record_member_join(connect, scope, id, "unknown", "audit_pending", ts)
    end
  end

  defp record_member_join(connect, scope, id, boundary, basis, ts) do
    case ChatPresence.record_member_placement(scope, id, boundary, basis, ts) do
      :missing ->
        case channel_info(connect, id, timeout_ms: 750, pool_retries: 0) do
          {:ok, %{"is_ext_shared" => true} = channel} ->
            chat = row(connect, channel, "external", "platform_flag_external")
            ChatPresence.observe(scope, chat, ts, refresh: false)

          {:ok, channel} ->
            ChatPresence.observe(scope, row(connect, channel, boundary, basis), ts,
              refresh: false
            )

          :gone ->
            ChatPresence.mark_left(scope, id, ts)

          {:error, _} ->
            ChatPresence.request_refresh(connect, invalidate_snapshot: true)
        end

      result ->
        result
    end
  end

  defp observe_join(connect, scope, id, ts) do
    # Slack can mislabel an MPIM as a channel in a membership event.
    case channel_info(connect, id, timeout_ms: 750, pool_retries: 0) do
      {:ok, %{"is_ext_shared" => true} = channel} ->
        ChatPresence.observe(
          scope,
          row(connect, channel, "external", "platform_flag_external"),
          ts
        )

      {:ok, channel} ->
        ChatPresence.observe(scope, row(connect, channel, "unknown", "audit_pending"), ts)

      :gone ->
        :ok

      {:error, _} ->
        ChatPresence.request_refresh(connect)
    end
  end

  defp channel_info(connect, id, opts) do
    pace("conversations.info")

    case API.request_form(API.installation(connect), "conversations.info", [channel: id], opts) do
      %{"channel" => %{"id" => ^id} = channel} ->
        if channel["is_member"] == false or
             Enum.any?(~w(is_im is_mpim is_archived), &(channel[&1] == true)),
           do: :gone,
           else: {:ok, channel}

      _ ->
        {:error, :read_failed}
    end
  rescue
    error in API.Error ->
      if error.message in @gone_errors,
        do: :gone,
        else: {:error, AudiencePlacement.read_error(error)}
  end
end
