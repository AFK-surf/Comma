defmodule Comma.RouterNotifications.MessagePosition do
  @moduledoc false
  use Ecto.Schema
  @primary_key false
  schema "comma_router_notification_messages" do
    field(:workspace_id, :string, primary_key: true)
    field(:seq, :integer, primary_key: true)
    field(:message_id, :string)
    field(:ordinal, :integer)
    field(:thread_root_message_id, :string)
  end
end

defmodule Comma.RouterNotifications do
  @moduledoc "The Workspace owner's Router read position and bounded unread projection."
  import Ecto.Query
  alias Comma.{Accounts, Conversations, Repo, Workspaces}
  alias Comma.Data.Workspace
  alias Comma.RouterNotifications.MessagePosition
  @page 100
  @max_preview 140

  def snapshot(user, session, group_id) do
    with :ok <- unrestricted(session),
         {:ok, workspace} <- Workspaces.authorize_group(user, session, group_id) do
      reconcile(workspace)
    end
  end

  def delivery_snapshot(user, session, group_id) do
    with :ok <- unrestricted(session),
         {:ok, workspace} <- Workspaces.authorize_group(user, session, group_id),
         {:ok, committed} <- reconcile_state(workspace) do
      {:ok, Map.put(public(committed), "latest_preview", committed["latest_preview"])}
    end
  end

  # Each call reads at most one page of new canonical Messages. A queued
  # continuation owns larger backlogs, independent of phone/target cardinality.
  # The projection worker passes continue?: false and snoozes itself instead,
  # so one backlog page never has a second job racing on commit_page.
  def reconcile(workspace, opts \\ []) do
    with {:ok, committed} <- reconcile_state(workspace, opts) do
      {:ok, public(committed)}
    end
  end

  defp reconcile_state(workspace, opts \\ []) do
    started = SystemsClock.monotonic_time()
    result = do_reconcile(workspace, Keyword.get(opts, :continue?, true))

    CommaProduct.Telemetry.emit_operation(
      :router_notification_projection,
      if(match?({:ok, _}, result), do: :ok, else: :error),
      SystemsClock.monotonic_time() - started
    )

    result
  end

  defp do_reconcile(workspace, continue?) do
    with {:ok, workspace} <- current_scope(workspace),
         %Workspace{} = stored <- Repo.get(Workspace, workspace["id"]),
         {:ok, state} <- read_page(workspace, stored.router_notification_state || %{}),
         {:ok, committed} <-
           commit_changes(workspace, stored.router_notification_state || %{}, state) do
      if committed["pending"] do
        if continue?, do: enqueue(workspace["id"])
        {:error, :router_notifications_pending}
      else
        {:ok, committed}
      end
    else
      nil ->
        {:error, :not_found}

      {:error, :projection_changed} ->
        if continue?, do: enqueue(workspace["id"])
        {:error, :router_notifications_pending}

      error ->
        error
    end
  end

  @doc "The last committed public position, without a canonical read or row lock."
  def stored(workspace_id) do
    Repo.one(
      from(w in Workspace, where: w.id == ^workspace_id, select: w.router_notification_state)
    )
    |> Kernel.||(%{})
    |> public()
  end

  @doc "The owner's last committed Router read sequence number, or `nil` before any read state exists."
  def read_seq(workspace_id) when is_binary(workspace_id) do
    case Repo.one(
           from(w in Workspace, where: w.id == ^workspace_id, select: w.router_notification_state)
         ) do
      %{"read_seq" => seq} when is_integer(seq) and seq >= 0 -> seq
      _ -> nil
    end
  end

  def read_seq(_workspace_id), do: nil

  def read(user, session, group_id, message_id, opts \\ [])

  def read(user, session, group_id, message_id, opts) when is_binary(message_id) do
    with {:ok, scope} <- parse_read_scope(Keyword.get(opts, :scope)),
         :ok <- unrestricted(session),
         {:ok, workspace} <- Workspaces.authorize_group(user, session, group_id),
         {:ok, snapshot} <- reconcile(workspace),
         id when is_binary(id) <- snapshot["conversation_id"],
         {:ok, messages} <- Conversations.message_context(user, session, group_id, id, message_id),
         %{"seq" => seq} when is_integer(seq) and seq > 0 <-
           Enum.find(messages, &(&1["message_id"] == message_id)),
         {:ok, current_user, session} <- Accounts.resolve_session_id(session["id"]),
         true <- current_user["id"] == user["id"],
         :ok <- unrestricted(session),
         {:ok, workspace} <- Workspaces.authorize_group(user, session, group_id),
         {:ok, result} <- commit_read(workspace, id, seq, scope) do
      Comma.Notifications.enqueue_router(group_id)
      {:ok, result}
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  def read(_, _, _, _, _), do: {:error, {:bad_request, "message_id is required"}}

  defp parse_read_scope(value) when value in [nil, "", "all"], do: {:ok, "all"}
  defp parse_read_scope("main"), do: {:ok, "main"}
  defp parse_read_scope(_), do: {:error, {:bad_request, "scope must be main or all"}}

  def enqueue(workspace_id) do
    Comma.Notifications.insert_wakeup(Comma.Workers.RouterNotificationProjection, %{
      "workspace_id" => workspace_id
    })
  end

  defp current_scope(workspace) do
    with {:ok, current} <-
           Workspaces.authorize_group_owner(
             workspace["id"],
             workspace["default_group_id"],
             workspace["owner_user_id"]
           ),
         {:ok, resolved} <- Comma.Salix.Client.impl().resolve_workspace_scope(current) do
      {:ok, resolved}
    end
  end

  defp read_page(workspace, state) do
    id = workspace["router_conversation_id"]

    cond do
      not is_binary(id) and is_binary(state["conversation_id"]) ->
        {:error, :router_notification_scope_changed}

      not is_binary(id) ->
        {:ok,
         %{
           state: Map.merge(initial(nil, 0), Map.take(state, ["threads_read_all_seq"])),
           messages: []
         }}

      state["conversation_id"] not in [nil, id] ->
        {:error, :router_notification_scope_changed}

      true ->
        read_router_page(workspace, id, state)
    end
  end

  defp read_router_page(workspace, id, state) do
    client = Comma.Salix.Client.impl()

    with {:ok, tail} <- client.list_group_conversation_message_page(workspace, id, limit: 1) do
      tail_seq = get_in(tail, ["bounds", "tail_seq"]) || 0
      head_seq = get_in(tail, ["bounds", "head_seq"]) || 1

      cond do
        not Map.has_key?(state, "observed_seq") ->
          {:ok,
           %{
             state: Map.merge(initial(id, tail_seq), Map.take(state, ["threads_read_all_seq"])),
             messages: []
           }}

        (state["observed_seq"] || 0) >= tail_seq ->
          {:ok, %{state: Map.put(state, "conversation_id", id), messages: []}}

        (state["observed_seq"] || 0) > 0 and state["observed_seq"] < head_seq - 1 ->
          {:error, :router_notification_history_gap}

        true ->
          position =
            if (state["observed_seq"] || 0) < head_seq,
              do: [around: head_seq],
              else: [after: state["observed_seq"]]

          with {:ok, page} <-
                 client.list_group_conversation_message_page(
                   workspace,
                   id,
                   position ++ [limit: @page]
                 ) do
            messages = page["messages"] || []

            covered =
              get_in(page, ["covered", "last_seq"]) ||
                Enum.reduce(messages, state["observed_seq"] || 0, &max(&1["seq"] || 0, &2))

            current_tail = max(tail_seq, get_in(page, ["bounds", "tail_seq"]) || tail_seq)

            if covered <= (state["observed_seq"] || 0) or covered < head_seq do
              {:error, :router_notification_history_gap}
            else
              next =
                Map.put(state, "conversation_id", id)
                |> Map.put("observed_seq", covered)
                |> Map.put("pending", covered < current_tail)

              {:ok,
               %{state: next, messages: Enum.filter(messages, &router_reply?(&1, workspace))}}
            end
          end
      end
    end
  end

  defp initial(id, seq),
    do: %{
      "conversation_id" => id,
      "observed_seq" => seq,
      "read_seq" => seq,
      "total_count" => 0,
      "read_count" => 0,
      "latest_seq" => 0,
      "latest_message_id" => nil,
      "latest_thread_root_message_id" => nil,
      "latest_thread_root_seq" => 0,
      "latest_preview" => nil,
      "pending" => false
    }

  # These are committed public Router replies. Tool/draft/hidden input cannot
  # create a notification. The canonical provider.message receipt is also a
  # visible Router reply: its writer permits only the Group Router's sends,
  # and the Conversation owner deduplicates receipt retries before append.
  def router_reply?(message, workspace) do
    is_integer(message["seq"]) and message["seq"] > 0 and is_binary(message["message_id"]) and
      message["visibility"] not in ["hidden", "private"] and
      not is_map(message["agent_input"]) and router_content?(message, workspace)
  end

  defp router_content?(%{"actor_type" => "agent"} = message, workspace),
    do:
      message["agent_id"] == workspace["router_agent_id"] and visible_content?(message["content"])

  defp router_content?(
         %{
           "actor_type" => "system",
           "kind" => "app_event",
           "metadata" => %{"event_type" => "provider.message"},
           "platform_message" => %{"role" => "assistant", "content" => content}
         },
         _workspace
       ),
       do: visible_content?(content)

  defp router_content?(_, _), do: false

  defp visible_content?(text) when is_binary(text), do: String.trim(text) != ""

  defp visible_content?(blocks) when is_list(blocks) do
    Enum.any?(blocks, fn
      %{"type" => "text", "text" => text} when is_binary(text) -> String.trim(text) != ""
      %{"type" => type} when type in ~w(image file audio video dynamic_ui task) -> true
      _ -> false
    end)
  end

  defp visible_content?(_), do: false

  defp message_preview(
         %{"actor_type" => "agent", "metadata" => %{"proactive_pool" => "code"}} = message
       ) do
    message
    |> SalixIM.ConversationMessage.verification_code_safe_preview()
    |> preview_line()
  end

  defp message_preview(%{"actor_type" => "agent", "content" => content}),
    do: content_preview(content)

  defp message_preview(%{"platform_message" => %{"content" => content}}),
    do: content_preview(content)

  defp message_preview(_), do: nil

  defp content_preview(text) when is_binary(text), do: preview_line(text)

  defp content_preview(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => "text", "verification_code" => vc} = block when is_map(vc) ->
        [SalixIM.ConversationMessage.verification_code_safe_preview(block)]

      %{"type" => "text", "text" => text} when is_binary(text) ->
        case String.trim(text) do
          "" -> []
          trimmed -> [trimmed]
        end

      _ ->
        []
    end)
    |> Enum.join(" ")
    |> preview_line()
  end

  defp content_preview(_), do: nil

  # One line, at most 140 characters, an ellipsis ending one cut short.
  defp preview_line(text) do
    case text |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" ->
        nil

      clean ->
        if String.length(clean) <= @max_preview,
          do: clean,
          else:
            String.slice(clean, 0, @max_preview - 1)
            |> String.trim_trailing()
            |> Kernel.<>("…")
    end
  end

  # An unchanged position needs no Workspace row lock: callers include every
  # push, registration and badge read, which would otherwise contend per device.
  defp commit_changes(_workspace, expected, %{state: expected, messages: []}), do: {:ok, expected}
  defp commit_changes(workspace, expected, page), do: commit_page(workspace, expected, page)

  defp commit_page(workspace, expected, %{state: next, messages: messages}) do
    Repo.transaction(fn ->
      row = locked_workspace(workspace)
      if row.router_notification_state != expected, do: Repo.rollback(:projection_changed)

      salix_id = next["conversation_id"]
      baseline_seq = Comma.RouterThreads.baseline_from_state(expected)

      thread_root_ids =
        messages
        |> Enum.map(&thread_root_id/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      thread_states =
        if thread_root_ids != [] and is_binary(salix_id) do
          Repo.all(
            from(s in Comma.RouterThreads.ThreadState,
              where:
                s.user_id == ^row.owner_user_id and
                  s.workspace_id == ^row.id and
                  s.conversation_id == ^salix_id and
                  s.root_message_id in ^thread_root_ids,
              select: {s.root_message_id, s.muted, s.read_seq}
            )
          )
          |> Map.new(fn {root_id, muted, read_seq} ->
            {root_id, %{muted: muted == true, read_seq: read_seq || 0}}
          end)
        else
          %{}
        end

      {next, positions} =
        Enum.reduce(messages, {next, []}, fn message, {state, entries} ->
          root_id = thread_root_id(message)

          skip? =
            if is_binary(root_id) do
              tstate = Map.get(thread_states, root_id, %{muted: false, read_seq: 0})
              tstate.muted == true or message["seq"] <= max(baseline_seq, tstate.read_seq)
            else
              false
            end

          if skip? do
            {state, entries}
          else
            ordinal = state["total_count"] + 1

            state =
              state
              |> Map.put("total_count", ordinal)
              |> Map.put("latest_seq", message["seq"])
              |> Map.put("latest_message_id", message["message_id"])
              |> Map.put("latest_thread_root_message_id", root_id)
              |> Map.put("latest_thread_root_seq", message["seq"])
              |> Map.put("latest_preview", message_preview(message))

            {state,
             [
               %{
                 workspace_id: row.id,
                 seq: message["seq"],
                 message_id: message["message_id"],
                 ordinal: ordinal,
                 thread_root_message_id: root_id
               }
               | entries
             ]}
          end
        end)

      if positions != [], do: Repo.insert_all(MessagePosition, positions)

      Repo.update_all(from(w in Workspace, where: w.id == ^row.id),
        set: [router_notification_state: next]
      )

      next
    end)
  end

  @doc false
  def lock_workspace_for_update(workspace) when is_map(workspace) do
    locked_workspace(workspace)
  end

  def clear_thread_unread(workspace, salix_id, root_message_id, seq_or_all)
      when is_map(workspace) and is_binary(salix_id) and is_binary(root_message_id) and
             (seq_or_all == :all or (is_integer(seq_or_all) and seq_or_all >= 0)) do
    Repo.transaction(fn ->
      row = locked_workspace(workspace)
      clear_thread_unread_in_tx(row, salix_id, root_message_id, seq_or_all)
    end)
  end

  @doc false
  def clear_thread_unread_in_tx(%Workspace{} = row, salix_id, root_message_id, seq_or_all)
      when is_binary(salix_id) and is_binary(root_message_id) and
             (seq_or_all == :all or (is_integer(seq_or_all) and seq_or_all >= 0)) do
    state = row.router_notification_state || %{}

    if state["conversation_id"] == salix_id do
      query =
        case seq_or_all do
          :all ->
            from(p in MessagePosition,
              where:
                p.workspace_id == ^row.id and
                  p.thread_root_message_id == ^root_message_id
            )

          seq ->
            from(p in MessagePosition,
              where:
                p.workspace_id == ^row.id and
                  p.thread_root_message_id == ^root_message_id and
                  p.seq <= ^seq
            )
        end

      {deleted, _} = Repo.delete_all(query)

      if deleted > 0 do
        next_state = reconcile_positions_after_delete(row.id, state, deleted)

        Repo.update_all(from(w in Workspace, where: w.id == ^row.id),
          set: [router_notification_state: next_state]
        )

        :changed
      else
        :unchanged
      end
    else
      :unchanged
    end
  end

  def clear_all_thread_unread(workspace, salix_id, tail_seq)
      when is_map(workspace) and is_binary(salix_id) and is_integer(tail_seq) and tail_seq >= 0 do
    Repo.transaction(fn ->
      row = locked_workspace(workspace)
      state = row.router_notification_state || %{}

      case clear_all_thread_unread_in_tx(row.id, state, salix_id, tail_seq) do
        {:changed, next_state} ->
          Repo.update_all(from(w in Workspace, where: w.id == ^row.id),
            set: [router_notification_state: next_state]
          )

          :changed

        {:unchanged, _state} ->
          :unchanged
      end
    end)
  end

  @doc false
  def clear_all_thread_unread_in_tx(workspace_id, state, salix_id, tail_seq)
      when is_binary(workspace_id) and is_map(state) and is_binary(salix_id) and
             is_integer(tail_seq) and tail_seq >= 0 do
    if state["conversation_id"] == salix_id do
      {deleted, _} =
        Repo.delete_all(
          from(p in MessagePosition,
            where:
              p.workspace_id == ^workspace_id and
                not is_nil(p.thread_root_message_id) and
                p.seq <= ^tail_seq
          )
        )

      if deleted > 0 do
        {:changed, reconcile_positions_after_delete(workspace_id, state, deleted)}
      else
        {:unchanged, state}
      end
    else
      {:unchanged, state}
    end
  end

  defp reconcile_positions_after_delete(workspace_id, state, deleted)
       when is_binary(workspace_id) and is_map(state) and is_integer(deleted) and deleted > 0 do
    total_count = state["total_count"] || 0

    newest =
      Repo.one(
        from(p in MessagePosition,
          where: p.workspace_id == ^workspace_id,
          order_by: [desc: p.seq],
          limit: 1
        )
      )

    case newest do
      nil ->
        state
        |> Map.put("read_count", total_count)
        |> Map.put("latest_seq", 0)
        |> Map.put("latest_message_id", nil)
        |> Map.put("latest_thread_root_message_id", nil)
        |> Map.put("latest_thread_root_seq", 0)
        |> Map.put("latest_preview", nil)

      %MessagePosition{} = pos ->
        read_count = min(max(total_count - 1, 0), (state["read_count"] || 0) + deleted)
        next = Map.put(state, "read_count", read_count)

        if pos.seq == state["latest_seq"] do
          next
        else
          next
          |> Map.put("latest_seq", pos.seq)
          |> Map.put("latest_message_id", pos.message_id)
          |> Map.put("latest_thread_root_message_id", pos.thread_root_message_id)
          |> Map.put("latest_thread_root_seq", pos.seq)
          |> Map.put("latest_preview", nil)
        end
    end
  end

  defp commit_read(workspace, id, seq, scope) do
    Repo.transaction(fn ->
      row = locked_workspace(workspace)
      state = row.router_notification_state

      cond do
        state["conversation_id"] != id ->
          Repo.rollback(:not_found)

        seq > state["observed_seq"] ->
          Repo.rollback(:router_notifications_pending)

        scope == "main" and seq <= (state["read_seq"] || 0) ->
          public(state)

        true ->
          {deleted, _} =
            case scope do
              "main" ->
                Repo.delete_all(
                  from(p in MessagePosition,
                    where:
                      p.workspace_id == ^row.id and
                        p.seq <= ^seq and
                        is_nil(p.thread_root_message_id)
                  )
                )

              "all" ->
                Repo.delete_all(
                  from(p in MessagePosition,
                    where: p.workspace_id == ^row.id and p.seq <= ^seq
                  )
                )
            end

          reconciled =
            if deleted > 0,
              do: reconcile_positions_after_delete(row.id, state, deleted),
              else: state

          # On scope="main", preserve the pre-existing threads baseline before
          # advancing main-chat read_seq so unread threads are never silently cleared.
          next_state =
            case scope do
              "main" ->
                if Map.has_key?(reconciled, "threads_read_all_seq"),
                  do: reconciled,
                  else: Map.put(reconciled, "threads_read_all_seq", state["read_seq"] || 0)

              "all" ->
                Map.put(
                  reconciled,
                  "threads_read_all_seq",
                  max(Comma.RouterThreads.baseline_from_state(state), seq)
                )
            end
            |> Map.put("read_seq", max(state["read_seq"] || 0, seq))

          if next_state != state do
            Repo.update_all(from(w in Workspace, where: w.id == ^row.id),
              set: [router_notification_state: next_state]
            )
          end

          public(next_state)
      end
    end)
  end

  defp locked_workspace(workspace) do
    case Repo.one(
           from(w in Workspace,
             where:
               w.id == ^workspace["id"] and
                 w.owner_user_id == ^workspace["owner_user_id"] and
                 w.salix_group_id == ^workspace["default_group_id"] and w.status == "active",
             lock: "FOR UPDATE"
           )
         ) do
      nil -> Repo.rollback(:not_found)
      row -> row
    end
  end

  defp public(state) do
    latest_id = state["latest_message_id"]
    latest_seq = state["latest_seq"] || 0
    latest_thread_root_seq = state["latest_thread_root_seq"]

    base = %{
      "conversation_id" => state["conversation_id"],
      "unread_count" => max((state["total_count"] || 0) - (state["read_count"] || 0), 0),
      "latest_message_id" => latest_id,
      "latest_seq" => latest_seq
    }

    case state["latest_thread_root_message_id"] do
      root_id
      when is_binary(root_id) and root_id != "" and root_id != latest_id and
             latest_thread_root_seq == latest_seq ->
        Map.put(base, "latest_thread_root_message_id", root_id)

      _ ->
        base
    end
  end

  defp thread_root_id(message) when is_map(message) do
    message_id = message["message_id"]

    case message["thread_root_message_id"] do
      root_id when is_binary(root_id) and root_id != "" and root_id != message_id ->
        root_id

      _ ->
        nil
    end
  end

  defp thread_root_id(_), do: nil

  defp unrestricted(%{"restricted" => false, "session_source" => "user_login"}), do: :ok
  defp unrestricted(_), do: {:error, :forbidden}
end

defmodule Comma.Workers.RouterNotificationProjection do
  @moduledoc "One canonical Router page per job turn, with no Message content in arguments."
  use Oban.Worker,
    queue: :comma_notifications,
    max_attempts: 3,
    unique: [
      period: 60,
      fields: [:args],
      states: :incomplete
    ]

  @impl true
  def perform(%Oban.Job{args: %{"workspace_id" => id}}) do
    with {:ok, workspace} <- Comma.Workspaces.get(id),
         {:ok, _} <- Comma.RouterNotifications.reconcile(workspace, continue?: false) do
      Comma.Notifications.enqueue_router(workspace["default_group_id"])
      :ok
    else
      {:error, :router_notifications_pending} -> {:snooze, 1}
      {:error, :not_found} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
