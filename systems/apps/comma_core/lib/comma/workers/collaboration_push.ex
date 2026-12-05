defmodule Comma.Workers.CollaborationPush do
  @moduledoc """
  Sends APNs device alerts for incoming Task Requests (`Comma.TaskRequests`) and
  Collaborative Task invitations (`Comma.Collaborations`).

  Jobs carry only the record kind and id; live state, recipient ownership, and
  Auth Session validity are rechecked at delivery time.
  """
  use Oban.Worker,
    queue: :comma_notifications,
    max_attempts: 3,
    unique: [period: :infinity, fields: [:worker, :args]]

  import Ecto.Query

  require Logger

  alias Comma.{Accounts, Notifications, Repo}
  alias Comma.Data.{TaskCollaborator, TaskRequest, Workspace}
  alias Comma.Notifications.APNs

  @concurrency 8
  @max_title_chars 80
  @max_body_chars 140

  @doc "Queues an APNs push for a newly created pending Task Request."
  def enqueue_task_request(request_id) when is_binary(request_id) and request_id != "" do
    if APNs.configured?() do
      insert(%{"kind" => "task_request", "id" => request_id})
    else
      :ok
    end
  end

  def enqueue_task_request(_), do: :ok

  @doc "Queues APNs pushes for newly created Collaborative Task seat invitations."
  def enqueue_collaboration_invites(ids) when is_list(ids) do
    if APNs.configured?() do
      Enum.each(ids, fn
        id when is_binary(id) and id != "" ->
          insert(%{"kind" => "collaboration_invite", "id" => id})

        _ ->
          :ok
      end)
    else
      :ok
    end
  end

  def enqueue_collaboration_invites(_), do: :ok

  @doc """
  Queues APNs pushes for seats a host's add invited at `invite` (its time): a
  person invited again is pushed again.
  """
  def enqueue_collaboration_invites(ids, invite) when is_list(ids) and is_binary(invite) do
    if APNs.configured?() do
      for id <- ids, is_binary(id) and id != "" do
        insert(%{"kind" => "collaboration_invite", "id" => id, "invite" => invite})
      end
    end

    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"kind" => "task_request", "id" => id}}) do
    if APNs.configured?() do
      deliver_task_request(id)
    else
      {:cancel, :push_unavailable}
    end
  end

  def perform(%Oban.Job{args: %{"kind" => "collaboration_invite", "id" => id}}) do
    if APNs.configured?() do
      deliver_collaboration_invite(id)
    else
      {:cancel, :push_unavailable}
    end
  end

  def perform(_job), do: :ok

  defp deliver_task_request(id) do
    now = SystemsClock.utc_now()

    with %TaskRequest{status: "pending"} = request <- Repo.get(TaskRequest, id),
         true <- not expired?(request.expires_at, now),
         %Workspace{status: "active"} = workspace <- Repo.get(Workspace, request.workspace_id) do
      targets =
        Notifications.user_device_targets([workspace.owner_user_id])
        |> Enum.map(&elem(&1, 1))
        |> Enum.uniq_by(& &1.id)

      if targets != [] do
        sender_name = display_name(request.sender_user_id)
        deliver_all(targets, &task_request_payload(&1, request, workspace, sender_name))
      end

      :ok
    else
      _ -> :ok
    end
  end

  defp deliver_collaboration_invite(id) do
    with %TaskCollaborator{status: "invited", user_id: user_id} = row <-
           Repo.get(TaskCollaborator, id),
         true <- is_binary(user_id) and user_id != "",
         %Workspace{status: "active"} = host_workspace <- Repo.get(Workspace, row.workspace_id),
         {:ok, invitee_workspace} <- recipient_workspace(user_id, host_workspace) do
      targets =
        Notifications.user_device_targets([user_id])
        |> Enum.map(&elem(&1, 1))
        |> Enum.uniq_by(& &1.id)

      if targets != [] do
        host_name = display_name(row.host_user_id)
        deliver_all(targets, &collaboration_invite_payload(&1, row, host_name, invitee_workspace))
      end

      :ok
    else
      _ -> :ok
    end
  end

  defp recipient_workspace(user_id, %Workspace{kind: "team", org_id: org_id})
       when is_binary(org_id) do
    case Repo.one(
           from(w in Workspace,
             where:
               w.owner_user_id == ^user_id and w.kind == "team" and w.org_id == ^org_id and
                 w.status == "active",
             order_by: [asc: w.inserted_at, asc: w.id],
             limit: 1
           )
         ) do
      %Workspace{} = ws -> {:ok, ws}
      nil -> :skip
    end
  end

  defp recipient_workspace(user_id, _personal_host_workspace) do
    ws =
      Repo.one(
        from(w in Workspace,
          where:
            w.owner_user_id == ^user_id and w.kind == "standard" and w.status == "active",
          order_by: [asc: w.inserted_at, asc: w.id],
          limit: 1
        )
      )

    {:ok, ws}
  end

  defp deliver_all(targets, build_payload) do
    targets
    |> SystemsClock.async_stream(
      fn target -> Notifications.deliver_user_notice(target, build_payload.(target)) end,
      max_concurrency: @concurrency,
      timeout: 10_000,
      on_timeout: :kill_task,
      ordered: false
    )
    |> Stream.run()
  end

  defp task_request_payload(target, request, workspace, sender_name) do
    %{
      "aps" => %{
        "alert" => %{
          "title" => "Comma",
          "body" => task_request_body(sender_name, request.title, target.locale)
        },
        "sound" => "default",
        "thread-id" => "task_request:" <> request.workspace_id
      },
      # Opaque routing correlation only; clients must still recheck authority.
      "type" => "task_request",
      "session_id" => target.auth_session_id,
      "workspace_id" => request.workspace_id,
      "group_id" => workspace.salix_group_id,
      "request_id" => request.id
    }
  end

  defp collaboration_invite_payload(target, row, host_name, invitee_workspace) do
    %{
      "aps" => %{
        "alert" => %{
          "title" => "Comma",
          "body" => collaboration_invite_body(host_name, row.title, target.locale)
        },
        "sound" => "default",
        "thread-id" => "collaboration:" <> row.conversation_id
      },
      # Opaque routing correlation only; clients must still recheck authority.
      "type" => "collaboration_invite",
      "session_id" => target.auth_session_id,
      "workspace_id" => (invitee_workspace && invitee_workspace.id) || target.workspace_id,
      "group_id" =>
        (invitee_workspace && invitee_workspace.salix_group_id) || target.group_id,
      "collaboration_id" => row.id
    }
  end

  defp task_request_body(sender_name, title, "zh-Hans") do
    req_title = clamp(title, @max_title_chars)

    case {sender_name, req_title} do
      {"", ""} -> "收到新的任务请求。"
      {"", t} -> clamp("收到新的任务请求：#{t}", @max_body_chars)
      {s, ""} -> clamp("#{s} 发来一条任务请求。", @max_body_chars)
      {s, t} -> clamp("#{s} 发来任务请求：#{t}", @max_body_chars)
    end
  end

  defp task_request_body(sender_name, title, _locale) do
    req_title = clamp(title, @max_title_chars)

    case {sender_name, req_title} do
      {"", ""} -> "You have a new task request."
      {"", t} -> clamp("New task request: #{t}", @max_body_chars)
      {s, ""} -> clamp("#{s} sent you a task request.", @max_body_chars)
      {s, t} -> clamp("#{s} sent a task request: #{t}", @max_body_chars)
    end
  end

  defp collaboration_invite_body(host_name, title, "zh-Hans") do
    task_title = clamp(title, @max_title_chars)

    case {host_name, task_title} do
      {"", ""} -> "收到新的协作任务邀请。"
      {"", t} -> clamp("收到协作任务邀请：#{t}", @max_body_chars)
      {h, ""} -> clamp("#{h} 邀请你一起协作。", @max_body_chars)
      {h, t} -> clamp("#{h} 邀请你协作：#{t}", @max_body_chars)
    end
  end

  defp collaboration_invite_body(host_name, title, _locale) do
    task_title = clamp(title, @max_title_chars)

    case {host_name, task_title} do
      {"", ""} -> "You were invited to collaborate on a task."
      {"", t} -> clamp("Invited to collaborate: #{t}", @max_body_chars)
      {h, ""} -> clamp("#{h} invited you to collaborate.", @max_body_chars)
      {h, t} -> clamp("#{h} invited you to collaborate: #{t}", @max_body_chars)
    end
  end

  defp display_name(user_id) when is_binary(user_id) and user_id != "" do
    case Accounts.get_user(user_id) do
      {:ok, user} ->
        name =
          if is_binary(user["name"]) and String.trim(user["name"]) != "",
            do: user["name"],
            else: user["email"] || ""

        clamp(name, 48)

      _ ->
        ""
    end
  end

  defp display_name(_), do: ""

  defp clamp(nil, _max), do: ""

  defp clamp(text, max) when is_binary(text) do
    text
    |> String.replace(~r/[\r\n\t]+/, " ")
    |> String.trim()
    |> String.slice(0, max)
  end

  defp expired?(nil, _now), do: false
  defp expired?(expires_at, now), do: DateTime.compare(expires_at, now) != :gt

  defp insert(args) do
    case args |> new() |> then(&Oban.insert(Comma.Oban, &1)) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("collaboration push not queued reason=#{inspect(reason)}")
        :ok
    end
  end
end
