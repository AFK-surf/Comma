defmodule BridgeForTeams.ProjectCreationRequests do
  @moduledoc """
  Requests for a new `"standard"` Agent Swarm under the Organization's strict
  Swarm governance (`BridgeForTeams.SwarmGovernance`), and an owner's
  decision on them (`project_creation_requests`).

  While the switch is on, only an org `owner` creates a Swarm directly
  (`Projects.create_project/3` refuses anyone else with
  `:swarm_creation_approval_required`). Any active org member asks instead
  (`submit/4`), naming the Swarm and its one lead (themselves unless they
  name another active member). A member keeps at most 5 pending requests in
  an Organization, and an Organization at most 20.

  Only an active owner of the active Organization lists every request,
  approves or rejects one. A requester lists and reads their own requests
  and cancels one while it is pending. Anyone else gets `:not_found` for a
  request (`:forbidden` for a decision), audited as denied.

  `approve/4` runs in one transaction. Under the organization row lock
  (`FOR UPDATE`, as Project creation and the switch take it), it locks the
  approver's and the lead's memberships (`FOR SHARE`) and the request
  (`FOR UPDATE`), and checks that the approver is an owner now, the request
  is pending and the lead is an active member now. It then creates the
  `"standard"` Project with the lead as its only explicit lead (the approver
  gets no grant), its inbound whitelist on and its memory writes locked
  (`Projects.create_approved_project/4`), and marks the request approved with
  the Project's id. Two approvals of one request, or an approval after a
  rejection or cancellation, create one Project at most: the second sees a
  request that is no longer pending.

  Audit rows name the request and the people, never its name, reason or
  note, which only the owner and the requester read.
  """

  import Ecto.Query

  alias BridgeForTeams.{Observability, Projects, Repo, SwarmGovernance}

  alias BridgeForTeams.Schema.{
    Organization,
    OrgMembership,
    ProjectCreationRequest,
    User
  }

  @max_pending_per_member 5
  @max_pending_per_org 20
  @page_limit 50

  @type actor_opts :: keyword()

  @doc "The most pending requests one member may have in an Organization."
  @spec max_pending_per_member() :: pos_integer()
  def max_pending_per_member, do: @max_pending_per_member

  @doc "The most pending requests an Organization may have."
  @spec max_pending_per_org() :: pos_integer()
  def max_pending_per_org, do: @max_pending_per_org

  @doc """
  Ask for a new `"standard"` Swarm as `user_id`, with `"name"`, an optional
  `"reason"` and an optional `"lead_user_id"` (the requester when absent).
  Errors: `:forbidden` (not an active member of the active Organization),
  `:swarm_governance_off` (nothing to ask: members create directly),
  `:invalid_lead` (the lead is not a user id of an active member), `:too_many_pending`,
  `:org_pending_full`, or an invalid changeset.
  """
  @spec submit(Organization.t(), Ecto.UUID.t(), map(), actor_opts()) ::
          {:ok, ProjectCreationRequest.t()} | {:error, term()}
  def submit(%Organization{} = org, user_id, params, opts \\ []) when is_map(params) do
    case requested_lead(params["lead_user_id"], user_id) do
      {:ok, lead_user_id} -> submit_locked(org, user_id, lead_user_id, params, opts)
      {:error, _reason} = error -> error
    end
  end

  # An absent or blank `lead_user_id` names the requester; any other value
  # that is not a string names nobody.
  defp requested_lead(nil, user_id), do: {:ok, user_id}

  defp requested_lead(value, user_id) when is_binary(value),
    do: {:ok, blank_to_nil(value) || user_id}

  defp requested_lead(_value, _user_id), do: {:error, :invalid_lead}

  defp submit_locked(org, user_id, lead_user_id, params, opts) do
    result =
      Repo.transaction(fn ->
        with :ok <- lock_active_org(org.id),
             :ok <- active_member(org.id, user_id, nil) |> or_error(:forbidden),
             true <- SwarmGovernance.strict?(org.id) || {:error, :swarm_governance_off},
             :ok <- active_member(org.id, lead_user_id, "FOR SHARE") |> or_error(:invalid_lead),
             :ok <- pending_room(org.id, user_id),
             {:ok, request} <-
               ProjectCreationRequest.submit_changeset(%{
                 org_id: org.id,
                 requester_user_id: user_id,
                 requested_lead_user_id: lead_user_id,
                 requested_name: params["name"],
                 reason: params["reason"]
               })
               |> Repo.insert(),
             {:ok, _audit} <- audit(org, request, "submitted", user_id, opts) do
          request
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    deny_audit(result, org, user_id, "submitted", nil, opts)
  end

  @doc """
  One page of requests, newest first: every request of the Organization for
  an active owner, else only `user_id`'s own. `:status` filters by status,
  `:after` takes a previous page's `next_cursor`, `:limit` is at most
  #{@page_limit}. A caller who is not an active member gets `:forbidden`.
  """
  @spec list(Organization.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, %{entries: [ProjectCreationRequest.t()], next_cursor: String.t() | nil}}
          | {:error, :forbidden}
  def list(%Organization{} = org, user_id, opts \\ []) do
    if active_member(org.id, user_id, nil) == :ok do
      limit = opts |> Keyword.get(:limit, @page_limit) |> min(@page_limit) |> max(1)

      rows =
        from(r in ProjectCreationRequest, where: r.org_id == ^org.id)
        |> scope_to_viewer(org.id, user_id)
        |> filter_status(opts[:status])
        |> after_cursor(opts[:after])
        |> order_by([r], desc: r.created_at, desc: r.id)
        |> limit(^(limit + 1))
        |> preload([:requester_user, :requested_lead_user, :decided_by_user])
        |> Repo.all()

      entries = Enum.take(rows, limit)

      next_cursor =
        if length(rows) > limit do
          last = List.last(entries)
          encode_cursor(last)
        end

      {:ok, %{entries: entries, next_cursor: next_cursor}}
    else
      {:error, :forbidden}
    end
  end

  @doc """
  One request, for an active owner or its requester; `:not_found` (audited as
  denied for a member) otherwise.
  """
  @spec fetch(Organization.t(), Ecto.UUID.t(), term(), actor_opts()) ::
          {:ok, ProjectCreationRequest.t()} | {:error, :not_found}
  def fetch(%Organization{} = org, user_id, id, opts \\ []) do
    with {:ok, uuid} <- cast_id(id),
         %ProjectCreationRequest{} = request <-
           Repo.get_by(ProjectCreationRequest, id: uuid, org_id: org.id),
         true <- request.requester_user_id == user_id or live_owner?(org.id, user_id, nil) do
      {:ok, Repo.preload(request, [:requester_user, :requested_lead_user, :decided_by_user])}
    else
      _ ->
        deny_audit({:error, :not_found}, org, user_id, "viewed", id, opts)
    end
  end

  @doc """
  The requester cancels their pending request. Errors: `:not_found` (not
  theirs or not in the Organization), `:request_not_pending`.
  """
  @spec cancel(Organization.t(), Ecto.UUID.t(), term(), actor_opts()) ::
          {:ok, ProjectCreationRequest.t()} | {:error, term()}
  def cancel(%Organization{} = org, user_id, id, opts \\ []) do
    result =
      Repo.transaction(fn ->
        # The organization row first, as `approve/4` and `reject/4` take it:
        # the audit row's foreign key would otherwise wait on it while they
        # wait on the request (a deadlock).
        with :ok <- lock_active_org(org.id),
             {:ok, request} <- lock_request(org.id, id),
             true <- request.requester_user_id == user_id || {:error, :not_found},
             :ok <- pending(request),
             {:ok, request} <-
               request
               |> ProjectCreationRequest.decide_changeset(%{
                 status: "cancelled",
                 decided_by_user_id: user_id,
                 decided_at: SystemsClock.timestamp(:utc_datetime_usec)
               })
               |> Repo.update(),
             {:ok, _audit} <- audit(org, request, "cancelled", user_id, opts) do
          request
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    deny_audit(result, org, user_id, "cancelled", id, opts)
  end

  @doc """
  An active owner approves a pending request: in one transaction the
  `"standard"` Project is created with the request's name and lead, and the
  request becomes `"approved"` with `created_project_id`. Errors:
  `:forbidden` (not an active owner now), `:swarm_governance_off` (the switch
  was turned off after the request: reject or cancel it instead),
  `:not_found`, `:request_not_pending`, `:lead_not_member` (the lead left or was deactivated: no Project is made),
  `:org_not_found`, or what Project creation refuses (a changeset, for
  example).
  """
  @spec approve(Organization.t(), Ecto.UUID.t(), term(), actor_opts()) ::
          {:ok,
           %{request: ProjectCreationRequest.t(), project: BridgeForTeams.Schema.Project.t()}}
          | {:error, term()}
  def approve(%Organization{} = org, user_id, id, opts \\ []) do
    result =
      Repo.transaction(fn ->
        with :ok <- lock_active_org(org.id),
             true <- live_owner?(org.id, user_id, "FOR SHARE") || {:error, :forbidden},
             true <- SwarmGovernance.strict?(org.id) || {:error, :swarm_governance_off},
             {:ok, request} <- lock_request(org.id, id),
             :ok <- pending(request),
             :ok <-
               active_member(org.id, request.requested_lead_user_id, "FOR SHARE")
               |> or_error(:lead_not_member) do
          approve_locked(org, request, user_id, opts)
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    deny_audit(result, org, user_id, "approved", id, opts)
  end

  # After a failed Project create the transaction is already rolled back: no
  # query runs before the rollback.
  defp approve_locked(org, request, user_id, opts) do
    project_opts = [
      approved_by: user_id,
      slug_suffix: request.id |> String.replace("-", "") |> String.slice(0, 8),
      actor_user_id: user_id,
      actor_label: Keyword.get(opts, :actor_label),
      request_id: Keyword.get(opts, :request_id)
    ]

    case Projects.create_approved_project(
           org.id,
           request.requested_name,
           request.requested_lead_user_id,
           Enum.reject(project_opts, fn {_key, value} -> is_nil(value) end)
         ) do
      {:ok, project} ->
        with {:ok, request} <-
               request
               |> ProjectCreationRequest.decide_changeset(%{
                 status: "approved",
                 decided_by_user_id: user_id,
                 decided_at: SystemsClock.timestamp(:utc_datetime_usec),
                 decision_note: Keyword.get(opts, :note),
                 created_project_id: project.id
               })
               |> Repo.update(),
             {:ok, _audit} <-
               audit(org, request, "approved", user_id, opts, %{
                 "created_project_id" => project.id
               }) do
          %{request: request, project: project}
        else
          {:error, reason} -> Repo.rollback(reason)
        end

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  @doc """
  An active owner rejects a pending request, with an optional note
  (`opts[:note]`). Errors as `approve/4`, without the lead's check.
  """
  @spec reject(Organization.t(), Ecto.UUID.t(), term(), actor_opts()) ::
          {:ok, ProjectCreationRequest.t()} | {:error, term()}
  def reject(%Organization{} = org, user_id, id, opts \\ []) do
    result =
      Repo.transaction(fn ->
        with :ok <- lock_active_org(org.id),
             true <- live_owner?(org.id, user_id, "FOR SHARE") || {:error, :forbidden},
             {:ok, request} <- lock_request(org.id, id),
             :ok <- pending(request),
             {:ok, request} <-
               request
               |> ProjectCreationRequest.decide_changeset(%{
                 status: "rejected",
                 decided_by_user_id: user_id,
                 decided_at: SystemsClock.timestamp(:utc_datetime_usec),
                 decision_note: Keyword.get(opts, :note)
               })
               |> Repo.update(),
             {:ok, _audit} <- audit(org, request, "rejected", user_id, opts) do
          request
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    deny_audit(result, org, user_id, "rejected", id, opts)
  end

  # ---- internal ----

  defp lock_active_org(org_id) do
    from(o in Organization,
      where: o.id == ^org_id and o.status == "active",
      select: o.id,
      lock: "FOR UPDATE"
    )
    |> Repo.one()
    |> case do
      nil -> {:error, :org_not_found}
      _id -> :ok
    end
  end

  # An org membership of an active user in an active Organization; `lock`
  # holds the membership row for the rest of the transaction.
  defp active_member(org_id, user_id, lock) do
    with {:ok, user_id} <- cast_id(user_id) do
      from(m in OrgMembership,
        join: o in Organization,
        on: o.id == m.org_id,
        join: u in User,
        on: u.id == m.user_id,
        where:
          m.org_id == ^org_id and m.user_id == ^user_id and o.status == "active" and
            u.status == "active",
        select: m.role
      )
      |> maybe_lock(lock)
      |> Repo.one()
      |> case do
        nil -> :error
        _role -> :ok
      end
    end
  end

  defp live_owner?(org_id, user_id, lock) do
    case cast_id(user_id) do
      {:ok, user_id} ->
        from(m in OrgMembership,
          join: o in Organization,
          on: o.id == m.org_id,
          join: u in User,
          on: u.id == m.user_id,
          where:
            m.org_id == ^org_id and m.user_id == ^user_id and m.role == "owner" and
              o.status == "active" and u.status == "active",
          select: m.id
        )
        |> maybe_lock(lock)
        |> Repo.one()
        |> is_binary()

      :error ->
        false
    end
  end

  # Only the membership row (the query's first binding) is locked.
  defp maybe_lock(query, nil), do: query
  defp maybe_lock(query, "FOR SHARE"), do: lock(query, "FOR SHARE OF o0")

  defp or_error(:ok, _reason), do: :ok
  defp or_error(_other, reason), do: {:error, reason}

  defp pending_room(org_id, user_id) do
    counts =
      from(r in ProjectCreationRequest,
        where: r.org_id == ^org_id and r.status == "pending",
        select: {count(r.id), filter(count(r.id), r.requester_user_id == ^user_id)}
      )
      |> Repo.one()

    case counts do
      {_org, mine} when mine >= @max_pending_per_member -> {:error, :too_many_pending}
      {org, _mine} when org >= @max_pending_per_org -> {:error, :org_pending_full}
      _ -> :ok
    end
  end

  defp lock_request(org_id, id) do
    with {:ok, uuid} <- cast_id(id),
         %ProjectCreationRequest{} = request <-
           from(r in ProjectCreationRequest,
             where: r.id == ^uuid and r.org_id == ^org_id,
             lock: "FOR UPDATE"
           )
           |> Repo.one() do
      {:ok, request}
    else
      _ -> {:error, :not_found}
    end
  end

  defp pending(%ProjectCreationRequest{status: "pending"}), do: :ok
  defp pending(_request), do: {:error, :request_not_pending}

  defp scope_to_viewer(query, org_id, user_id) do
    if live_owner?(org_id, user_id, nil),
      do: query,
      else: where(query, [r], r.requester_user_id == ^user_id)
  end

  defp filter_status(query, status) when is_binary(status) do
    if status in ProjectCreationRequest.statuses(),
      do: where(query, [r], r.status == ^status),
      else: query
  end

  defp filter_status(query, _status), do: query

  defp encode_cursor(%ProjectCreationRequest{created_at: at, id: id}),
    do: Base.url_encode64(Jason.encode!([DateTime.to_iso8601(at), id]), padding: false)

  defp after_cursor(query, cursor) when is_binary(cursor) do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, [at, id]} when is_binary(at) <- Jason.decode(json),
         {:ok, at, _offset} <- DateTime.from_iso8601(at),
         {:ok, id} <- Ecto.UUID.cast(id) do
      where(query, [r], r.created_at < ^at or (r.created_at == ^at and r.id < ^id))
    else
      _ -> query
    end
  end

  defp after_cursor(query, _cursor), do: query

  defp cast_id(id) when is_binary(id), do: Ecto.UUID.cast(id)
  defp cast_id(_id), do: :error

  defp blank_to_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp audit(org, request, verb, user_id, opts, extra \\ %{}) do
    Observability.record_audit(%{
      org_id: org.id,
      actor_type: "user",
      actor_user_id: user_id,
      actor_label: Keyword.get(opts, :actor_label),
      action: "project_creation_request." <> verb,
      resource_type: "project_creation_request",
      resource_id: request.id,
      resource_label: "Agent Swarm creation request",
      result: "ok",
      request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
      metadata:
        Map.merge(
          %{
            "status" => request.status,
            "requester_user_id" => request.requester_user_id,
            "requested_lead_user_id" => request.requested_lead_user_id
          },
          extra
        )
    })
  end

  # An attempt refused for want of a right (a decision by someone who is not
  # an owner, a request that is not the caller's) is audited after the
  # rollback.
  @denied ~w(forbidden not_found)a

  defp deny_audit({:error, reason} = result, org, user_id, verb, id, opts)
       when reason in @denied do
    _ =
      Observability.record_write_attempt(%{
        org_id: org.id,
        actor_user_id: user_id,
        actor_label: Keyword.get(opts, :actor_label),
        action: "project_creation_request." <> verb,
        resource_type: "project_creation_request",
        resource_id: with({:ok, uuid} <- cast_id(id), do: uuid, else: (_ -> nil)),
        resource_label: "Agent Swarm creation request",
        result: "denied",
        reason: reason,
        request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
        surface: "project_creation_requests",
        metadata: %{}
      })

    result
  end

  defp deny_audit(result, _org, _user_id, _verb, _id, _opts), do: result
end
