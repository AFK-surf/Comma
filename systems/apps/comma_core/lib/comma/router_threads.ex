defmodule Comma.RouterThreads.ThreadState do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "comma_router_thread_states" do
    field(:user_id, :string, primary_key: true)
    field(:workspace_id, :string, primary_key: true)
    field(:conversation_id, :string, primary_key: true)
    field(:root_message_id, :string, primary_key: true)
    field(:read_seq, :integer, default: 0)
    field(:muted, :boolean, default: false)
    field(:marked_unread, :boolean, default: false)
    field(:updated_at, :utc_datetime_usec)
  end
end

defmodule Comma.RouterThreads do
  @moduledoc """
  Per-user Router chat thread listing, thread message pagination, read/unread
  watermarks, and mute state.

  Thread summaries live in `salix_conversation_threads` (`SalixIM`), while
  per-user read/mute state lives in `comma_router_thread_states` and the
  workspace-level baseline watermark (`threads_read_all_seq`) lives in
  `comma_workspaces.router_notification_state`.
  """

  import Ecto.Query

  alias Comma.{Conversations, Repo, RouterNotifications}
  alias Comma.Data.Workspace
  alias Comma.RouterThreads.ThreadState

  @fallback_home_providers ~w(telegram wechat imessage slack feishu signal discord lark)

  @doc """
  Returns the workspace's baseline `threads_read_all_seq`.

  When `threads_read_all_seq` has never been initialized, defaults to
  `max(read_seq || 0, 0)` so existing historical threads start read on rollout.
  """
  def baseline_read_seq(workspace_id) when is_binary(workspace_id) do
    state =
      Repo.one(
        from(w in Workspace, where: w.id == ^workspace_id, select: w.router_notification_state)
      ) || %{}

    baseline_from_state(state)
  end

  def baseline_read_seq(_), do: 0

  @doc false
  def baseline_from_state(state) when is_map(state) do
    case state["threads_read_all_seq"] do
      seq when is_integer(seq) and seq >= 0 ->
        seq

      _ ->
        case state["read_seq"] do
          seq when is_integer(seq) and seq >= 0 -> seq
          _ -> 0
        end
    end
  end

  def baseline_from_state(_), do: 0

  @doc """
  Batch-attaches `thread_summary` (with per-user `unread`, `muted`, `read_seq`)
  onto root messages of a `user_chat` message list in at most 1 Salix query + 1 Comma query,
  and marks non-root replies of muted threads with `"thread_muted" => true` (including
  off-window replies whose root is not in `messages`).
  """
  def attach_thread_summaries(user_id, workspace, conversation_id, messages)
      when is_binary(user_id) and is_map(workspace) and is_binary(conversation_id) and
             is_list(messages) do
    client = Comma.Salix.Client.impl()

    root_ids =
      messages
      |> Enum.filter(&root_message?/1)
      |> Enum.map(& &1["message_id"])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    reply_root_ids =
      messages
      |> Enum.reject(&root_message?/1)
      |> Enum.map(& &1["thread_root_message_id"])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    summaries =
      if root_ids != [] and
           callback_exported?(client, :get_group_conversation_thread_summaries, 3) do
        case client.get_group_conversation_thread_summaries(workspace, conversation_id, root_ids) do
          {:ok, map} when is_map(map) -> map
          _ -> %{}
        end
      else
        %{}
      end

    state_keys = Enum.uniq(Map.keys(summaries) ++ reply_root_ids)

    if state_keys == [] do
      messages
    else
      baseline_seq = if map_size(summaries) > 0, do: baseline_read_seq(workspace["id"]), else: 0
      states = load_states_by_roots(user_id, workspace["id"], conversation_id, state_keys)

      Enum.map(messages, fn msg ->
        if root_message?(msg) do
          case Map.get(summaries, msg["message_id"]) do
            nil ->
              msg

            summary ->
              enriched =
                summary
                |> Map.delete("root_preview")
                |> enrich_summary(Map.get(states, msg["message_id"]), baseline_seq)

              Map.put(msg, "thread_summary", enriched)
          end
        else
          case Map.get(states, msg["thread_root_message_id"]) do
            %ThreadState{muted: true} -> Map.put(msg, "thread_muted", true)
            _ -> msg
          end
        end
      end)
    end
  end

  def attach_thread_summaries(_user_id, _workspace, _conversation_id, messages), do: messages

  @doc """
  Returns `true` if `user_id` has muted the thread identified by `root_message_id`.
  """
  def thread_muted?(user_id, workspace_id, conversation_id, root_message_id)
      when is_binary(user_id) and is_binary(workspace_id) and is_binary(conversation_id) and
             is_binary(root_message_id) and root_message_id != "" do
    Repo.exists?(
      from(s in ThreadState,
        where:
          s.user_id == ^user_id and
            s.workspace_id == ^workspace_id and
            s.conversation_id == ^conversation_id and
            s.root_message_id == ^root_message_id and
            s.muted == true
      )
    )
  end

  def thread_muted?(_user_id, _workspace_id, _conversation_id, _root_message_id), do: false

  @doc """
  Enriches a single thread summary (if `reply_count > 0`) for a live SSE `message` event.
  """
  def live_thread_summary(user_id, workspace, conversation_id, root_message_id)
      when is_binary(user_id) and is_map(workspace) and is_binary(conversation_id) and
             is_binary(root_message_id) do
    client = Comma.Salix.Client.impl()

    if callback_exported?(client, :get_group_conversation_thread_summaries, 3) do
      case client.get_group_conversation_thread_summaries(workspace, conversation_id, [
             root_message_id
           ]) do
        {:ok, %{^root_message_id => summary}} ->
          baseline_seq = baseline_read_seq(workspace["id"])

          states =
            load_states_by_roots(user_id, workspace["id"], conversation_id, [root_message_id])

          summary
          |> Map.delete("root_preview")
          |> enrich_summary(Map.get(states, root_message_id), baseline_seq)

        _ ->
          nil
      end
    else
      nil
    end
  end

  def live_thread_summary(_user_id, _workspace, _conversation_id, _root_message_id), do: nil

  @doc """
  Computes the user's current `unread_thread_count` (capped at 1,000) using a
  bounded active-state read + single indexed SQL count.
  """
  def unread_thread_count(user_id, workspace, conversation_id)
      when is_binary(user_id) and is_map(workspace) and is_binary(conversation_id) do
    client = Comma.Salix.Client.impl()

    if callback_exported?(client, :count_group_conversation_unread_threads, 6) do
      baseline_seq = baseline_read_seq(workspace["id"])
      states = load_active_states(user_id, workspace["id"], conversation_id, baseline_seq)
      compute_unread_count(client, workspace, conversation_id, baseline_seq, states)
    else
      0
    end
  end

  def unread_thread_count(_user_id, _workspace, _conversation_id), do: 0

  @doc """
  `GET /v1/comma/groups/:group_id/conversations/:conversation_id/threads`
  """
  def list_threads(user, session, group_id, conversation_id, opts \\ []) do
    with {:ok, workspace, binding} <-
           Conversations.authorize_conversation_read(user, session, group_id, conversation_id),
         :ok <- require_user_chat_binding(binding),
         {:ok, limit} <- parse_limit(opts[:limit]),
         {:ok, unread_only} <- parse_bool(opts[:unread_only], false, "unread_only"),
         {:ok, include_muted} <- parse_bool(opts[:include_muted], true, "include_muted"),
         {:ok, platform} <- parse_platform(opts[:platform]) do
      client = Comma.Salix.Client.impl()
      salix_id = salix_conversation_id(binding)

      if callback_exported?(client, :list_group_conversation_threads, 3) do
        baseline_seq = baseline_read_seq(workspace["id"])
        states = load_active_states(user["id"], workspace["id"], salix_id, baseline_seq)

        %{
          muted_ids: muted_ids,
          marked_unread_ids: marked_unread_ids,
          read_overrides: read_overrides
        } =
          partition_active_states(states, baseline_seq)

        exclude_root_ids = if unread_only or not include_muted, do: muted_ids, else: []

        unread_filter =
          if unread_only do
            {read_ids, read_seqs} = Enum.unzip(read_overrides)

            %{
              baseline_seq: baseline_seq,
              marked_unread_ids: marked_unread_ids,
              read_override_ids: read_ids,
              read_override_seqs: read_seqs
            }
          else
            nil
          end

        fetch_opts = [
          limit: limit,
          cursor: opts[:cursor],
          platform: platform,
          exclude_root_ids: exclude_root_ids,
          unread_filter: unread_filter
        ]

        with {:ok, page} <-
               client.list_group_conversation_threads(workspace, salix_id, fetch_opts) do
          enriched =
            Enum.map(page["data"] || [], fn item ->
              enrich_summary(item, Map.get(states, item["root_message_id"]), baseline_seq)
            end)

          unread_count =
            if page["threads_indexed"] == true do
              compute_unread_count(client, workspace, salix_id, baseline_seq, states)
            else
              0
            end

          {:ok,
           %{
             "data" => enriched,
             "next_cursor" => page["next_cursor"],
             "has_more" => page["has_more"],
             "unread_thread_count" => unread_count,
             "threads_read_all_seq" => baseline_seq,
             "threads_indexed" => page["threads_indexed"] == true
           }}
        end
      else
        {:error, :salix_conversation_read_not_supported}
      end
    end
  end

  @doc """
  `GET /v1/comma/groups/:group_id/conversations/:conversation_id/threads/:root_message_id/messages`
  """
  def thread_messages(user, session, group_id, conversation_id, root_message_id, opts \\ []) do
    with {:ok, workspace, binding} <-
           Conversations.authorize_conversation_read(user, session, group_id, conversation_id),
         :ok <- require_user_chat_binding(binding) do
      client = Comma.Salix.Client.impl()
      salix_id = salix_conversation_id(binding)

      if callback_exported?(client, :get_group_conversation_thread_messages, 4) do
        page_opts = Keyword.put(opts, :reply_previews, true)

        with {:ok, page} <-
               client.get_group_conversation_thread_messages(
                 workspace,
                 salix_id,
                 root_message_id,
                 page_opts
               ) do
          baseline_seq = baseline_read_seq(workspace["id"])
          states = load_states_by_roots(user["id"], workspace["id"], salix_id, [root_message_id])

          summary =
            case page["thread_summary"] do
              %{} = raw -> enrich_summary(raw, Map.get(states, root_message_id), baseline_seq)
              _ -> nil
            end

          {:ok,
           %{
             "root" => page["root"],
             "thread_summary" => summary,
             "data" => page["messages"],
             "covered" => sequence_span(page["covered"]),
             "has_older" => page["has_older"],
             "has_newer" => page["has_newer"]
           }
           |> then(fn map ->
             case Map.get(page, "question_answers") do
               [_ | _] = deciders -> Map.put(map, "question_answers", deciders)
               _ -> map
             end
           end)}
        end
      else
        {:error, :salix_conversation_read_not_supported}
      end
    end
  end

  @doc """
  `POST /v1/comma/groups/:group_id/conversations/:conversation_id/threads/:root_message_id/read`
  """
  def mark_read(user, session, group_id, conversation_id, root_message_id, params)
      when is_map(params) do
    with :ok <- unrestricted(session),
         :ok <- validate_root_message_id(root_message_id),
         {:ok, mode} <- parse_read_mutation(params),
         {:ok, workspace, binding} <-
           Conversations.authorize_conversation_read(user, session, group_id, conversation_id),
         :ok <- require_user_chat_binding(binding),
         salix_id = salix_conversation_id(binding),
         client = Comma.Salix.Client.impl(),
         {:ok, %{summary: summary, max_seq: max_seq}} <-
           verify_thread_or_root_exists(client, workspace, salix_id, root_message_id) do
      now = DateTime.from_unix!(SystemsClock.system_time(:microsecond), :microsecond)

      with {:ok, {state, notif_status}} <-
             Repo.transaction(fn ->
               row = RouterNotifications.lock_workspace_for_update(workspace)

               case mode do
                 {:read_seq, seq} ->
                   clamped_seq = min(seq, max_seq)

                   updated =
                     upsert_read_seq!(
                       user["id"],
                       workspace["id"],
                       salix_id,
                       root_message_id,
                       clamped_seq,
                       now
                     )

                   status =
                     if user["id"] == workspace["owner_user_id"] do
                       RouterNotifications.clear_thread_unread_in_tx(
                         row,
                         salix_id,
                         root_message_id,
                         clamped_seq
                       )
                     else
                       :unchanged
                     end

                   {updated, status}

                 :mark_unread ->
                   updated =
                     upsert_marked_unread!(
                       user["id"],
                       workspace["id"],
                       salix_id,
                       root_message_id,
                       now
                     )

                   {updated, :unchanged}
               end
             end) do
        if notif_status == :changed, do: Comma.Notifications.enqueue_router(group_id)

        baseline_seq = baseline_read_seq(workspace["id"])
        active_states = load_active_states(user["id"], workspace["id"], salix_id, baseline_seq)

        unread_count =
          compute_unread_count(client, workspace, salix_id, baseline_seq, active_states)

        unread =
          if is_map(summary) do
            thread_unread?(summary["last_reply_seq"] || 0, state, baseline_seq)
          else
            not state.muted and state.marked_unread
          end

        {:ok,
         %{
           "root_message_id" => root_message_id,
           "read_seq" => state.read_seq,
           "unread" => unread,
           "muted" => state.muted,
           "unread_thread_count" => unread_count
         }}
      end
    end
  end

  def mark_read(_, _, _, _, _, _), do: {:error, {:bad_request, "invalid request body"}}

  @doc """
  `PUT /v1/comma/groups/:group_id/conversations/:conversation_id/threads/:root_message_id/mute`
  """
  def set_muted(user, session, group_id, conversation_id, root_message_id, params)
      when is_map(params) do
    with :ok <- unrestricted(session),
         :ok <- validate_root_message_id(root_message_id),
         {:ok, muted} <- parse_required_bool(params["muted"], "muted"),
         {:ok, workspace, binding} <-
           Conversations.authorize_conversation_read(user, session, group_id, conversation_id),
         :ok <- require_user_chat_binding(binding),
         salix_id = salix_conversation_id(binding),
         client = Comma.Salix.Client.impl(),
         {:ok, %{summary: summary}} <-
           verify_thread_or_root_exists(client, workspace, salix_id, root_message_id) do
      now = DateTime.from_unix!(SystemsClock.system_time(:microsecond), :microsecond)

      with {:ok, {state, notif_status}} <-
             Repo.transaction(fn ->
               row = RouterNotifications.lock_workspace_for_update(workspace)

               updated =
                 upsert_muted!(
                   user["id"],
                   workspace["id"],
                   salix_id,
                   root_message_id,
                   muted,
                   now
                 )

               status =
                 if muted and user["id"] == workspace["owner_user_id"] do
                   RouterNotifications.clear_thread_unread_in_tx(
                     row,
                     salix_id,
                     root_message_id,
                     :all
                   )
                 else
                   :unchanged
                 end

               {updated, status}
             end) do
        if notif_status == :changed, do: Comma.Notifications.enqueue_router(group_id)

        baseline_seq = baseline_read_seq(workspace["id"])
        active_states = load_active_states(user["id"], workspace["id"], salix_id, baseline_seq)

        unread_count =
          compute_unread_count(client, workspace, salix_id, baseline_seq, active_states)

        unread =
          if is_map(summary) do
            thread_unread?(summary["last_reply_seq"] || 0, state, baseline_seq)
          else
            not state.muted and state.marked_unread
          end

        {:ok,
         %{
           "root_message_id" => root_message_id,
           "read_seq" => state.read_seq,
           "unread" => unread,
           "muted" => state.muted,
           "unread_thread_count" => unread_count
         }}
      end
    end
  end

  def set_muted(_, _, _, _, _, _), do: {:error, {:bad_request, "invalid request body"}}

  @doc """
  `POST /v1/comma/groups/:group_id/conversations/:conversation_id/threads/read-all`
  """
  def mark_all_read(user, session, group_id, conversation_id, params \\ %{}) do
    with :ok <- unrestricted(session),
         {:ok, requested_seq} <- parse_optional_non_neg_int(params["up_to_seq"], "up_to_seq"),
         {:ok, workspace, binding} <-
           Conversations.authorize_conversation_read(user, session, group_id, conversation_id),
         :ok <- require_user_chat_binding(binding),
         client = Comma.Salix.Client.impl(),
         salix_id = salix_conversation_id(binding),
         {:ok, conv} <- client.get_group_conversation(workspace, salix_id) do
      tail_seq = conv["message_tail_seq"] || conv["message_count"] || 0

      up_to_seq = if is_integer(requested_seq), do: min(requested_seq, tail_seq), else: tail_seq
      now = DateTime.from_unix!(SystemsClock.system_time(:microsecond), :microsecond)

      case Repo.transaction(fn ->
             row = RouterNotifications.lock_workspace_for_update(workspace)

             state = row.router_notification_state || %{}
             next_baseline = max(baseline_from_state(state), up_to_seq)
             next_state = Map.put(state, "threads_read_all_seq", next_baseline)

             # Physically compact superseded non-muted rows so state stays bounded.
             Repo.query!(
               """
               DELETE FROM comma_router_thread_states
               WHERE user_id = $1 AND workspace_id = $2 AND conversation_id = $3
                 AND NOT muted AND read_seq <= $4
               """,
               [user["id"], workspace["id"], salix_id, next_baseline]
             )

             Repo.query!(
               """
               UPDATE comma_router_thread_states
               SET marked_unread = false, updated_at = $4
               WHERE user_id = $1 AND workspace_id = $2 AND conversation_id = $3
                 AND marked_unread = true
               """,
               [user["id"], workspace["id"], salix_id, now]
             )

             {notif_status, next_state} =
               if user["id"] == workspace["owner_user_id"] do
                 RouterNotifications.clear_all_thread_unread_in_tx(
                   row.id,
                   next_state,
                   salix_id,
                   next_baseline
                 )
               else
                 {:unchanged, next_state}
               end

             Repo.update_all(from(w in Workspace, where: w.id == ^row.id),
               set: [router_notification_state: next_state]
             )

             {next_baseline, notif_status}
           end) do
        {:ok, {next_baseline, notif_status}} ->
          if notif_status == :changed, do: Comma.Notifications.enqueue_router(group_id)

          active_states = load_active_states(user["id"], workspace["id"], salix_id, next_baseline)

          unread_count =
            compute_unread_count(client, workspace, salix_id, next_baseline, active_states)

          {:ok,
           %{
             "threads_read_all_seq" => next_baseline,
             "unread_thread_count" => unread_count
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp compute_unread_count(client, workspace, conversation_id, baseline_seq, states) do
    if callback_exported?(client, :count_group_conversation_unread_threads, 6) do
      %{
        muted_ids: muted_ids,
        marked_unread_ids: marked_unread_ids,
        read_overrides: read_overrides
      } =
        partition_active_states(states, baseline_seq)

      case client.count_group_conversation_unread_threads(
             workspace,
             conversation_id,
             baseline_seq,
             muted_ids,
             marked_unread_ids,
             read_overrides
           ) do
        {:ok, count} when is_integer(count) -> count
        _ -> 0
      end
    else
      0
    end
  end

  defp partition_active_states(states, baseline_seq) do
    Enum.reduce(
      states,
      %{muted_ids: [], marked_unread_ids: [], read_overrides: []},
      fn {root_id, s}, acc ->
        acc = if s.muted == true, do: %{acc | muted_ids: [root_id | acc.muted_ids]}, else: acc

        acc =
          if s.marked_unread == true and s.muted != true,
            do: %{acc | marked_unread_ids: [root_id | acc.marked_unread_ids]},
            else: acc

        if s.muted != true and is_integer(s.read_seq) and s.read_seq > baseline_seq do
          %{acc | read_overrides: [{root_id, s.read_seq} | acc.read_overrides]}
        else
          acc
        end
      end
    )
  end

  defp verify_thread_or_root_exists(client, workspace, salix_id, root_message_id) do
    case fetch_single_summary(client, workspace, salix_id, root_message_id) do
      %{} = summary ->
        max_seq = max(summary["last_reply_seq"] || 0, summary["root_seq"] || 0)
        {:ok, %{summary: summary, max_seq: max_seq}}

      nil ->
        case Comma.Salix.Client.get_group_conversation_message(
               workspace,
               salix_id,
               root_message_id
             ) do
          {:ok, %{"seq" => seq} = msg} when is_integer(seq) and seq > 0 ->
            if root_message?(msg) and Conversations.visible_user_chat_message?(msg) do
              {:ok, %{summary: nil, max_seq: seq}}
            else
              {:error, :not_found}
            end

          _ ->
            {:error, :not_found}
        end
    end
  end

  defp enrich_summary(summary, state, baseline_seq) do
    read_seq = max((state && state.read_seq) || 0, baseline_seq)
    muted = (state && state.muted) == true
    unread = thread_unread?(summary["last_reply_seq"] || 0, state, baseline_seq)

    summary
    |> Map.delete("_latest_task_conversation_id")
    |> Map.put("unread", unread)
    |> Map.put("muted", muted)
    |> Map.put("read_seq", read_seq)
  end

  defp thread_unread?(last_reply_seq, state, baseline_seq) do
    muted = (state && state.muted) == true
    marked_unread = (state && state.marked_unread) == true
    read_seq = (state && state.read_seq) || 0

    not muted and (marked_unread or last_reply_seq > max(read_seq, baseline_seq))
  end

  defp fetch_single_summary(client, workspace, salix_id, root_message_id) do
    if callback_exported?(client, :get_group_conversation_thread_summaries, 3) do
      case client.get_group_conversation_thread_summaries(workspace, salix_id, [root_message_id]) do
        {:ok, %{^root_message_id => summary}} -> summary
        _ -> nil
      end
    else
      nil
    end
  end

  defp load_states_by_roots(user_id, workspace_id, conversation_id, root_ids) do
    Repo.all(
      from(s in ThreadState,
        where:
          s.user_id == ^user_id and
            s.workspace_id == ^workspace_id and
            s.conversation_id == ^conversation_id and
            s.root_message_id in ^root_ids
      )
    )
    |> Map.new(&{&1.root_message_id, &1})
  end

  defp load_active_states(user_id, workspace_id, conversation_id, baseline_seq) do
    Repo.all(
      from(s in ThreadState,
        where:
          s.user_id == ^user_id and
            s.workspace_id == ^workspace_id and
            s.conversation_id == ^conversation_id and
            (s.muted == true or s.marked_unread == true or s.read_seq > ^baseline_seq)
      )
    )
    |> Map.new(&{&1.root_message_id, &1})
  end

  defp upsert_read_seq!(user_id, workspace_id, conversation_id, root_message_id, seq, now) do
    %{rows: [[read_seq, muted, marked_unread]]} =
      Repo.query!(
        """
        INSERT INTO comma_router_thread_states
          (user_id, workspace_id, conversation_id, root_message_id, read_seq, muted, marked_unread, updated_at)
        VALUES ($1, $2, $3, $4, $5, false, false, $6)
        ON CONFLICT (user_id, workspace_id, conversation_id, root_message_id) DO UPDATE
        SET read_seq = GREATEST(comma_router_thread_states.read_seq, EXCLUDED.read_seq),
            marked_unread = false,
            updated_at = EXCLUDED.updated_at
        RETURNING read_seq, muted, marked_unread
        """,
        [user_id, workspace_id, conversation_id, root_message_id, seq, now]
      )

    %ThreadState{
      user_id: user_id,
      workspace_id: workspace_id,
      conversation_id: conversation_id,
      root_message_id: root_message_id,
      read_seq: read_seq,
      muted: muted,
      marked_unread: marked_unread,
      updated_at: now
    }
  end

  defp upsert_marked_unread!(user_id, workspace_id, conversation_id, root_message_id, now) do
    %{rows: [[read_seq, muted, marked_unread]]} =
      Repo.query!(
        """
        INSERT INTO comma_router_thread_states
          (user_id, workspace_id, conversation_id, root_message_id, read_seq, muted, marked_unread, updated_at)
        VALUES ($1, $2, $3, $4, 0, false, true, $5)
        ON CONFLICT (user_id, workspace_id, conversation_id, root_message_id) DO UPDATE
        SET muted = false,
            marked_unread = true,
            updated_at = EXCLUDED.updated_at
        RETURNING read_seq, muted, marked_unread
        """,
        [user_id, workspace_id, conversation_id, root_message_id, now]
      )

    %ThreadState{
      user_id: user_id,
      workspace_id: workspace_id,
      conversation_id: conversation_id,
      root_message_id: root_message_id,
      read_seq: read_seq,
      muted: muted,
      marked_unread: marked_unread,
      updated_at: now
    }
  end

  defp upsert_muted!(user_id, workspace_id, conversation_id, root_message_id, muted, now) do
    %{rows: [[read_seq, next_muted, marked_unread]]} =
      Repo.query!(
        """
        INSERT INTO comma_router_thread_states
          (user_id, workspace_id, conversation_id, root_message_id, read_seq, muted, marked_unread, updated_at)
        VALUES ($1, $2, $3, $4, 0, $5, false, $6)
        ON CONFLICT (user_id, workspace_id, conversation_id, root_message_id) DO UPDATE
        SET muted = EXCLUDED.muted,
            updated_at = EXCLUDED.updated_at
        RETURNING read_seq, muted, marked_unread
        """,
        [user_id, workspace_id, conversation_id, root_message_id, muted, now]
      )

    %ThreadState{
      user_id: user_id,
      workspace_id: workspace_id,
      conversation_id: conversation_id,
      root_message_id: root_message_id,
      read_seq: read_seq,
      muted: next_muted,
      marked_unread: marked_unread,
      updated_at: now
    }
  end

  defp unrestricted(%{"restricted" => false, "session_source" => "user_login"}), do: :ok
  defp unrestricted(_), do: {:error, :forbidden}

  defp root_message?(msg) when is_map(msg) do
    root_id = msg["thread_root_message_id"]
    is_nil(root_id) or root_id == msg["message_id"]
  end

  defp root_message?(_), do: false

  defp require_user_chat_binding(%{"kind" => "user_chat"}), do: :ok

  defp require_user_chat_binding(_),
    do: {:error, {:bad_request, "unsupported_for_kind"}}

  defp salix_conversation_id(binding) do
    get_in(binding, ["internal", "salix_conversation_id"]) || binding["id"]
  end

  defp sequence_span(nil), do: nil
  defp sequence_span(span), do: %{"first" => span["first_seq"], "last" => span["last_seq"]}

  defp validate_root_message_id(id) when is_binary(id) and id != "" do
    if SalixStore.Ids.valid_message_id?(id),
      do: :ok,
      else: {:error, {:bad_request, "invalid root_message_id"}}
  end

  defp validate_root_message_id(_), do: {:error, {:bad_request, "root_message_id is required"}}

  defp parse_read_mutation(%{"unread" => true}), do: {:ok, :mark_unread}

  defp parse_read_mutation(%{"read_seq" => seq}) when is_integer(seq) and seq >= 0,
    do: {:ok, {:read_seq, seq}}

  defp parse_read_mutation(_),
    do: {:error, {:bad_request, "read_seq (non-negative integer) or unread: true is required"}}

  defp parse_required_bool(value, _name) when is_boolean(value), do: {:ok, value}
  defp parse_required_bool(_, name), do: {:error, {:bad_request, "#{name} must be a boolean"}}

  defp parse_optional_non_neg_int(nil, _name), do: {:ok, nil}

  defp parse_optional_non_neg_int(value, _name) when is_integer(value) and value >= 0,
    do: {:ok, value}

  defp parse_optional_non_neg_int(_, name),
    do: {:error, {:bad_request, "#{name} must be a non-negative integer"}}

  defp parse_limit(value) when value in [nil, ""], do: {:ok, 50}
  defp parse_limit(value) when is_integer(value) and value > 0, do: {:ok, min(value, 200)}

  defp parse_limit(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n > 0 -> {:ok, min(n, 200)}
      _ -> {:error, {:bad_request, "limit must be a positive integer"}}
    end
  end

  defp parse_limit(_), do: {:error, {:bad_request, "limit must be a positive integer"}}

  defp parse_bool(value, default, _name) when value in [nil, ""], do: {:ok, default}
  defp parse_bool(true, _default, _name), do: {:ok, true}
  defp parse_bool(false, _default, _name), do: {:ok, false}
  defp parse_bool("true", _default, _name), do: {:ok, true}
  defp parse_bool("false", _default, _name), do: {:ok, false}

  defp parse_bool(_, _default, name),
    do: {:error, {:bad_request, "#{name} must be true or false"}}

  defp parse_platform(value) when value in [nil, ""], do: {:ok, nil}

  defp parse_platform(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    if normalized == "comma" or normalized in home_providers() do
      {:ok, normalized}
    else
      {:error, {:bad_request, "unsupported platform filter"}}
    end
  end

  defp parse_platform(_), do: {:error, {:bad_request, "unsupported platform filter"}}

  defp home_providers do
    registry = Module.concat([SalixIM, Provider, OperationRegistry])

    if Code.ensure_loaded?(registry) and function_exported?(registry, :home_providers, 0) do
      apply(registry, :home_providers, [])
    else
      @fallback_home_providers
    end
  end

  defp callback_exported?(module, function, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, function, arity)
  end
end
