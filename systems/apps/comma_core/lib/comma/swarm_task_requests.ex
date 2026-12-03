defmodule Comma.SwarmTaskRequests do
  @moduledoc "The sender's requests to CFT Swarms and their explicitly published reports."

  import Ecto.Query

  alias Comma.{Repo, Workspaces}
  alias Comma.Accounts.User
  alias Comma.Ports.CftBridge
  alias Comma.SwarmTaskRequests.{Dispatch, Request}

  @recoverable_dispatch_statuses ~w(pending dispatch_uncertain)
  @in_flight_statuses ~w(pending queued running)
  @terminal_statuses ~w(completed failed cancelled)
  @cmft_open_statuses ~w(pending dispatch_uncertain queued running)
  @page_size 100
  @reconcile_batch_size 20
  @reconcile_interval_seconds 5 * 60

  def targets(user_id, workspace) do
    with :ok <- admit_new_requests(),
         {:ok, targets} <- scoped_targets(user_id, workspace) do
      {:ok, Enum.map(targets, &public_target/1)}
    end
  end

  def submit(user_id, workspace, attrs) do
    with :ok <- admit_new_requests(),
         {:ok, fields} <- input(attrs) do
      case find_by_key(user_id, workspace["id"], fields.client_request_id) do
        %Request{} = existing -> same_submission(existing, fields)
        nil -> new_request(user_id, workspace, fields)
      end
    end
  end

  defp admit_new_requests do
    if SystemsRuntime.get_env(:comma_core, :comma_to_cft_swarm_requests_enabled, false),
      do: :ok,
      else: {:error, :swarm_task_requests_disabled}
  end

  @doc """
  Whether a Swarm whose Router runs on CMFT (`full`) may take new requests
  now: `:comma_core, :cmft_swarm_task_requests_enabled`. Keep it off until
  every Comma, ingress and MCP node runs the CMFT request path (an older node
  would settle a request thread's turn as the Router's). Off,
  `cmft_swarm_requests_disabled`; Cloud and `workers_only` Swarms are not
  affected.
  """
  def admit_cmft(%{cmft: true}) do
    if SystemsRuntime.get_env(:comma_core, :cmft_swarm_task_requests_enabled, false),
      do: :ok,
      else: {:error, :cmft_swarm_requests_disabled}
  end

  def admit_cmft(_verified), do: :ok

  defp new_request(user_id, workspace, fields) do
    with {:ok, target} <- selected_target(user_id, workspace, fields),
         {:ok, %{dashboard_url: url} = verified} <-
           CftBridge.verify_swarm_task_request(target, :dispatch),
         :ok <- admit_cmft(verified) do
      target = Map.put(target, :dashboard_url, url)

      result =
        Repo.transaction(fn ->
          # Always take the account lock before the shared organization-member lock.
          # All CFT calls finish before either lock.
          _user = Repo.one!(from(u in User, where: u.id == ^user_id, lock: "FOR UPDATE"))
          lock_member_quota(target)

          with {:ok, _workspace} <- current_workspace(target) do
            case find_by_key(user_id, target.workspace_id, fields.client_request_id) do
              %Request{} = existing -> same_submission(existing, fields)
              nil -> insert_request(target)
            end
          end
          |> case do
            {:ok, request} -> request
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      announce(result)
    end
  end

  defp insert_request(attrs) do
    next = next_reconcile_at(SystemsClock.utc_now())
    request = struct!(Request, Map.delete(attrs, :org_slug))

    with :ok <- check_limit(attrs),
         {:ok, job} <- Oban.insert(Comma.Oban, Dispatch.new(%{"id" => request.id})) do
      Repo.insert(%{request | dispatch_job_id: job.id, next_reconcile_at: next})
    end
  end

  defp scoped_targets(user_id, %{"kind" => kind} = workspace) when kind in ["standard", "team"] do
    with {:ok, targets} <- CftBridge.list_personal_dispatch_targets(user_id) do
      {:ok, Enum.filter(targets, &source_allowed?(&1, workspace))}
    end
  end

  defp scoped_targets(_user_id, _workspace), do: {:error, :forbidden}

  defp source_allowed?(org, %{"kind" => "standard"}), do: "personal_link" in org.sources

  defp source_allowed?(org, %{"kind" => "team"} = workspace) do
    "team_binding" in org.sources and org.org_id == workspace["org_id"] and
      org.bft_user_id == workspace["bft_user_id"] and is_binary(workspace["binding_id"]) and
      Map.get(org, :team_workspace_id) == workspace["id"]
  end

  defp public_target(org) do
    %{
      org_id: org.org_id,
      org_name: org.org_name,
      swarms: Enum.map(org.swarms, &Map.take(&1, [:swarm_id, :name, :slug, :role]))
    }
  end

  defp selected_target(user_id, workspace, fields) do
    with {:ok, targets} <- scoped_targets(user_id, workspace),
         %{} = org <- Enum.find(targets, &(&1.org_id == fields.org_id)),
         %{} = swarm <- Enum.find(org.swarms, &(&1.swarm_id == fields.project_id)),
         group when is_binary(group) and group != "" <- workspace["default_group_id"] do
      attrs =
        Map.merge(fields, %{
          id: "srq_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(16), padding: false),
          requester_user_id: user_id,
          workspace_id: workspace["id"],
          sender_group_id: group,
          org_name: org.org_name,
          org_slug: org.org_slug,
          swarm_name: swarm.name,
          salix_group_id: swarm.salix_group_id,
          bft_user_id: org.bft_user_id,
          membership_id: org.membership_id
        })

      {:ok, Map.merge(attrs, source_snapshot(workspace, org))}
    else
      {:error, _} = error -> error
      _ -> {:error, :forbidden}
    end
  end

  defp source_snapshot(%{"kind" => "standard"}, org),
    do: %{source_kind: "personal_link", personal_link_version: org.personal_link_version}

  defp source_snapshot(%{"kind" => "team"} = workspace, _org) do
    %{
      source_kind: "team_binding",
      binding_id: workspace["binding_id"],
      binding_version: workspace["binding_version"]
    }
  end

  defp input(attrs) when is_map(attrs) do
    with {:ok, key} <- bounded_text(attrs["client_request_id"], 128),
         {:ok, title} <- bounded_text(attrs["title"], 200),
         {:ok, content} <- bounded_text(attrs["content"], 16_000),
         {:ok, org_id} <- Ecto.UUID.cast(attrs["org_id"]),
         {:ok, project_id} <- Ecto.UUID.cast(attrs["project_id"]) do
      {:ok,
       %{
         client_request_id: key,
         title: title,
         content: content,
         org_id: org_id,
         project_id: project_id
       }}
    else
      _ -> {:error, :invalid_swarm_request}
    end
  end

  defp input(_attrs), do: {:error, :invalid_swarm_request}

  defp bounded_text(value, max) when is_binary(value) and byte_size(value) <= max * 4 do
    text = String.trim(value)

    if text != "" and String.valid?(text) and String.length(text) <= max and
         not String.contains?(text, <<0>>),
       do: {:ok, text},
       else: :error
  end

  defp bounded_text(_value, _max), do: :error

  defp same_submission(request, attrs) do
    if Map.take(request, Map.keys(attrs)) == attrs,
      do: {:ok, request},
      else: {:error, :idempotency_conflict}
  end

  defp lock_member_quota(request) do
    key = "swarm_task_requests:" <> request.org_id <> ":" <> request.bft_user_id
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [key])
  end

  defp check_limit(request) do
    since = DateTime.add(SystemsClock.utc_now(), -24 * 60 * 60, :second)

    related =
      from(r in Request,
        where: r.org_id == ^request.org_id and r.bft_user_id == ^request.bft_user_id
      )

    daily = from(r in related, where: r.inserted_at >= ^since, offset: 19)
    in_flight = from(r in related, where: r.status in @in_flight_statuses, offset: 9)

    if Repo.exists?(daily) or Repo.exists?(in_flight),
      do: {:error, :rate_limited},
      else: :ok
  end

  defp find_by_key(user_id, workspace_id, key) do
    Repo.get_by(Request,
      requester_user_id: user_id,
      workspace_id: workspace_id,
      client_request_id: key
    )
  end

  @doc "Organization-scoped Personal Comma attribution for one dashboard task page."
  def personal_dashboard_origins(org_id, project_id, refs) when is_list(refs) do
    pairs = refs |> Enum.take(100) |> Map.new()

    names =
      from(r in Request,
        where:
          r.id in ^Map.keys(pairs) and r.org_id == ^org_id and r.project_id == ^project_id and
            r.source_kind == "personal_link" and not is_nil(r.task_conversation_id),
        select: {r.id, r.task_conversation_id, r.bft_user_id}
      )
      |> Repo.all()
      |> Map.new(fn {request, task, user} -> {request, {task, user}} end)

    matched =
      for {request, task} <- pairs,
          {^task, user} <- [names[request]],
          into: %{},
          do: {task, user}

    {:ok, matched}
  end

  def list(user_id, workspace_id, cursor) do
    query =
      from(r in Request,
        where: r.requester_user_id == ^user_id and r.workspace_id == ^workspace_id,
        order_by: [desc: r.inserted_at, desc: r.id],
        limit: @page_size + 1
      )

    with {:ok, query} <- before_cursor(query, user_id, workspace_id, cursor) do
      {rows, rest} = query |> Repo.all() |> Enum.split(@page_size)
      next = if rest != [], do: List.last(rows).id
      {:ok, %{data: Enum.map(rows, &public/1), next_cursor: next}}
    end
  end

  defp before_cursor(query, _user_id, _workspace_id, nil), do: {:ok, query}

  defp before_cursor(query, user_id, workspace_id, cursor) do
    with {:ok, request} <- fetch(user_id, workspace_id, cursor) do
      {:ok,
       from(r in query,
         where:
           r.inserted_at < ^request.inserted_at or
             (r.inserted_at == ^request.inserted_at and r.id < ^request.id)
       )}
    end
  end

  def fetch(user_id, workspace_id, id) do
    case Repo.get_by(Request, id: id, requester_user_id: user_id, workspace_id: workspace_id) do
      nil -> {:error, :not_found}
      request -> {:ok, request}
    end
  end

  def get(id), do: Repo.get(Request, id)

  def public(%Request{} = request) do
    %{
      id: request.id,
      title: request.title,
      content: request.content,
      status: request.status,
      report_content: request.report_content,
      reported_at: request.reported_at,
      error_reason: request.error_reason,
      created_at: DateTime.to_unix(request.inserted_at, :millisecond),
      task: nil,
      recipient: %{
        kind: "swarm",
        org_name: request.org_name,
        swarm_name: request.swarm_name,
        dashboard_url: request.dashboard_url
      }
    }
  end

  def current_workspace(request) do
    with {:ok, workspace} <-
           Workspaces.authorize_capability(
             %{"id" => request.requester_user_id},
             %{},
             request.workspace_id,
             :cft_swarm_requests
           ),
         true <- workspace["default_group_id"] == request.sender_group_id,
         true <- current_source?(request, workspace) do
      {:ok, workspace}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp current_source?(%{source_kind: "personal_link"}, workspace),
    do: workspace["kind"] == "standard"

  defp current_source?(%{source_kind: "team_binding"} = request, workspace) do
    workspace["kind"] == "team" and workspace["org_id"] == request.org_id and
      workspace["bft_user_id"] == request.bft_user_id and
      workspace["binding_id"] == request.binding_id and
      workspace["binding_version"] == request.binding_version
  end

  def dispatched(request, task_id) do
    update_dispatch_state(request, status: "queued", task_conversation_id: task_id)
  end

  def dispatch_failed(request, reason) do
    update_dispatch_state(request, status: "failed", error_reason: reason, next_reconcile_at: nil)
  end

  def dispatch_uncertain(request),
    do: update_dispatch_state(request, status: "dispatch_uncertain")

  defp update_dispatch_state(request, updates) do
    status = Keyword.fetch!(updates, :status)

    {count, _} =
      Repo.update_all(
        from(r in Request,
          where:
            r.id == ^request.id and r.status in @recoverable_dispatch_statuses and
              r.status != ^status
        ),
        set: Keyword.put(updates, :updated_at, SystemsClock.utc_now())
      )

    if count == 1, do: changed(request)
    :ok
  end

  @doc "Claim one indexed page of due reconciliation work without holding locks over RPC."
  def claim_due_reconciliation do
    now = SystemsClock.utc_now()

    Repo.transaction(fn ->
      ids =
        Repo.all(
          from(r in Request,
            where: r.next_reconcile_at <= ^now,
            order_by: [asc: r.next_reconcile_at, asc: r.id],
            limit: @reconcile_batch_size,
            lock: "FOR UPDATE SKIP LOCKED",
            select: r.id
          )
        )

      Repo.update_all(from(r in Request, where: r.id in ^ids),
        set: [next_reconcile_at: next_reconcile_at(now)]
      )

      ids
    end)
  end

  defp next_reconcile_at(now), do: DateTime.add(now, @reconcile_interval_seconds, :second)

  def finish_reconciliation(%Request{id: id, task_conversation_id: task}) do
    Repo.update_all(
      from(r in Request,
        where: r.id == ^id and r.task_conversation_id == ^task and r.status in @terminal_statuses
      ),
      set: [next_reconcile_at: nil]
    )

    :ok
  end

  def record_status(%Request{} = request, version, status) when is_integer(version) do
    {count, _} =
      Repo.update_all(
        from(r in Request,
          where:
            r.id == ^request.id and r.task_conversation_id == ^request.task_conversation_id and
              is_nil(r.reported_at) and r.status not in @terminal_statuses and
              (is_nil(r.task_status_version) or r.task_status_version < ^version)
        ),
        set: [status: status, task_status_version: version, updated_at: SystemsClock.utc_now()]
      )

    if count == 1, do: changed(request)
    :ok
  end

  def terminal?(status), do: status in @terminal_statuses

  @doc """
  Binds a pending request to its CMFT thread before anything is sent, so
  every retry and reconciliation after this point stays on CMFT (never a
  Cloud Task). `:ok` when bound to `thread_key`, `{:error, :conflict}` when
  the request is no longer pending or holds another binding.
  """
  def cmft_bind(%Request{id: id}, thread_key) when is_binary(thread_key) do
    Repo.update_all(
      from(r in Request,
        where:
          r.id == ^id and r.status == "pending" and
            (is_nil(r.task_conversation_id) or r.task_conversation_id == ^thread_key)
      ),
      set: [task_conversation_id: thread_key, updated_at: SystemsClock.utc_now()]
    )
    |> case do
      {1, _} -> :ok
      _ -> {:error, :conflict}
    end
  end

  @doc """
  A CMFT request's machine started work (`working` draft on its own request
  thread): an open request not yet running (`pending`, `dispatch_uncertain`,
  `queued`; the draft may come before the ACK) becomes `running`. Never moves
  a running or ended request.
  """
  def cmft_running(id, thread_key) when is_binary(id) and is_binary(thread_key) do
    {count, rows} =
      Repo.update_all(
        from(r in Request,
          where:
            r.id == ^id and r.task_conversation_id == ^thread_key and
              r.status in ["pending", "dispatch_uncertain", "queued"],
          select: r
        ),
        set: [status: "running", updated_at: SystemsClock.utc_now()]
      )

    if count == 1, do: changed(hd(rows))
    :ok
  end

  @doc """
  Ends an open CMFT request without a report: `"cancelled"` when its machine
  binding is gone (as a deleted Cloud Task cancels its request), or
  `"failed"` with `error_reason` (`cmft_request_timed_out`). It leaves
  reconciliation and the in-flight limit.
  """
  def cmft_settle(%Request{id: id, task_conversation_id: thread_key} = request, status, reason)
      when status in ["cancelled", "failed"] and is_binary(thread_key) do
    {count, _} =
      Repo.update_all(
        from(r in Request,
          where:
            r.id == ^id and r.task_conversation_id == ^thread_key and is_nil(r.reported_at) and
              r.status in ^@cmft_open_statuses
        ),
        set: [
          status: status,
          error_reason: reason,
          next_reconcile_at: nil,
          updated_at: SystemsClock.utc_now()
        ]
      )

    if count == 1, do: changed(request)
    :ok
  end

  @doc """
  Saves the one report of `request`, once. With `complete: thread_key` (a
  CMFT request, which has no Cloud Task status to observe) the report also
  ends the request: it must still be bound to that thread and open
  (`pending`, `dispatch_uncertain`, `queued` or `running`: a report may come
  before the ACK), and becomes `completed`.
  """
  def save_report(request, body, notice, opts \\ []) do
    complete = Keyword.get(opts, :complete)

    with {:ok, content} <- bounded_text(body, 16_000) do
      result =
        Repo.transaction(fn ->
          current = Repo.one(from(r in Request, where: r.id == ^request.id, lock: "FOR UPDATE"))

          case current do
            %Request{report_content: ^content} ->
              {current, :repeated}

            %Request{reported_at: nil} ->
              with :ok <- completable(current, complete),
                   {:ok, saved} <-
                     current
                     |> Ecto.Changeset.change(
                       [
                         report_content: content,
                         reported_at: SystemsClock.utc_now(),
                         next_reconcile_at: nil
                       ] ++ if(complete, do: [status: "completed"], else: [])
                     )
                     |> Repo.update(),
                   {:ok, _job} <- Oban.insert(Comma.Oban, notice) do
                {saved, :new}
              else
                {:error, reason} -> Repo.rollback(reason)
              end

            %Request{} ->
              Repo.rollback(:already_reported)

            nil ->
              Repo.rollback(:not_found)
          end
        end)

      case result do
        {:ok, {request, :new}} -> announce({:ok, request})
        {:ok, {request, :repeated}} -> {:ok, request}
        {:error, _} = error -> error
      end
    else
      :error -> {:error, :invalid_report}
    end
  end

  defp completable(_request, nil), do: :ok

  defp completable(%Request{task_conversation_id: thread_key, status: status}, thread_key)
       when status in @cmft_open_statuses,
       do: :ok

  defp completable(_request, _thread_key), do: {:error, :forbidden}

  def subscribe(user_id, workspace_id),
    do: Phoenix.PubSub.subscribe(pubsub(), topic(user_id, workspace_id))

  defp announce({:ok, %Request{} = request} = result) do
    changed(request)
    result
  end

  defp announce(error), do: error

  defp changed(request) do
    Phoenix.PubSub.broadcast(
      pubsub(),
      topic(request.requester_user_id, request.workspace_id),
      {:swarm_task_requests_changed, request.workspace_id}
    )
  end

  defp topic(user_id, workspace_id), do: "swarm_task_requests:" <> user_id <> ":" <> workspace_id
  defp pubsub, do: SystemsRuntime.get_env(:comma_core, :pubsub_server, CommaWeb.PubSub)
end
