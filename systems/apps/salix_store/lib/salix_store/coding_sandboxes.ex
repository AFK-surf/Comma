defmodule SalixStore.CodingSandboxes do
  @moduledoc """
  The sandbox of a coding session (a Task that runs `{kind: sandbox}`): one
  Compute Workload of kind `coding_sandbox` on the `l4es` provider.

  A member's Tasks can attach to one Environment and Workload for that
  member and Group. An isolated Task owns its own Environment and Workload.
  Each run has one Allocation. Advancing the generation fences the old
  station's connection without changing the Device or the L4ES disk name.

  The Workload stores the lifecycle of the machine. A Task attachment stores
  its invite, idle state and facts. A read by conversation projects both.
  Existing Task-owned Workloads still store these facts in their own spec.
  A retired Workspace is `retiring` until L4ES confirms deletion, then
  `retired`. Neither starts a next run.

  Writes lock the Workload row. `claim_due/2` claims rows with `FOR UPDATE
  SKIP LOCKED` and a lease, so the owner may run on every node.
  """

  import Ecto.Query

  alias __MODULE__.GitHubACL
  alias SalixStore.Compute.{Allocation, Environment, Pool, ProviderBinding, Workload}
  alias SalixStore.{Repo, TenantConfigs}

  defmodule Attachment do
    use Ecto.Schema
    @primary_key false
    schema "coding_sandbox_attachments" do
      field(:tenant_id, :string, primary_key: true)
      field(:conversation_id, :string, primary_key: true)
      field(:workload_id, :string)
      field(:spec, :map)
      field(:status, :string)
      field(:next_check_at, :string)
      field(:lost_generation, :integer)
    end
  end

  @kind "coding_sandbox"
  @shared_kind "member_coding_sandbox"
  @kinds [@kind, @shared_kind]
  @provider "l4es"
  @states ~w(starting ready stopped lost failed ended)
  # Writable Task fields in the flattened read projection. Machine fields stay on the carrier.
  @task_fields ~w(conversation_id reserved_at repo account_id requester agent_id start starts
                  invited invited_generation first_invited_generation invite_outcome pending_secondaries slot_seq_hwm slot_confirmed_seq
                  activity activity_at
                  quiet_at given_run facts task_reason reason github_acl github_wait_at detach_requested detach_attempts
                  worktree_released worktree_sandbox worktree_sandboxes cold_disk_generation
                  keepalive_until keepalive_reminded_for keepalive_authorized_by)

  def kind, do: @kind
  def kinds, do: @kinds
  defguard is_kind(kind) when kind in @kinds
  def provider, do: @provider
  def states, do: @states

  @doc "The device a coding Task's stations register as, the same for every sandbox."
  def device_id(conversation_id), do: "dev-sbx-" <> conversation_id
  def connector_id(conversation_id), do: "conn-sbx-" <> conversation_id
  def transport_id(conversation_id), do: "sbx-" <> conversation_id

  @doc "Whether `device_id` is a coding sandbox's device."
  def device?(device_id) when is_binary(device_id), do: String.starts_with?(device_id, "dev-sbx-")
  def device?(_), do: false

  @doc "The member scope of a trusted request in an active, non-collaboration Group."
  def member(%{"tenant_id" => tenant, "group_id" => group} = scope, user, account)
      when is_binary(user) and user != "" and account in [nil, ""] do
    if scope["purpose"] != "collaboration" and
         SalixStore.StationMembers.personal_sandbox_owner?(tenant, group, user),
       do: user
  end

  def member(_group, _user, _account), do: nil

  def member_key(group, member) do
    hash = :crypto.hash(:sha256, Jason.encode!([group, member]))
    "member-" <> Base.encode16(hash, case: :lower)
  end

  def shared?(%Workload{spec: spec}), do: is_binary(spec["member_user_id"])

  def task_ref(%Workload{task_id: nil, id: id}), do: id
  def task_ref(%Workload{task_id: task, id: id, spec: spec}), do: {spec["tenant_id"], task, id}

  def task_device(tenant, group, conversation, member, repo \\ nil) do
    case get_by_conversation(tenant, conversation) do
      {:ok, %{spec: %{"device_id" => device}}} ->
        device

      {:error, :not_found} ->
        case member && get_member(tenant, group, member) do
          {:ok, workload} ->
            if branch_in_use?(workload, repo),
              do: device_id(conversation),
              else: workload.spec["device_id"]

          _ ->
            device_id(if(member, do: member_key(group, member), else: conversation))
        end
    end
  end

  @doc "Reserves an attachment or isolated Workload for a Task. Existing Task Workloads win."
  def create(%{tenant_id: tenant, group_id: group, conversation_id: conversation} = attrs)
      when is_binary(tenant) and is_binary(group) and is_binary(conversation) do
    Repo.transaction(fn ->
      lock_scope(tenant, conversation)

      case get_by_conversation(tenant, conversation) do
        {:ok, workload} ->
          workload

        {:error, :not_found} ->
          now = SystemsClock.utc_now()
          task = task_spec(attrs, now)

          if member = attrs[:member_user_id] do
            key = member_key(group, member)
            lock_scope(tenant, key)

            workload =
              case environment(tenant, "member", key) do
                %Environment{} = env -> lock!(workload_of!(env).id)
                nil -> create_workload!(attrs, "member", key, %{"member_user_id" => member}, now)
              end

            if retired?(workload.spec), do: Repo.rollback(:retired)

            if branch_in_use?(workload, task["repo"]) do
              create_workload!(attrs, "task", conversation, task, now)
            else
              attach!(workload, task, now)
            end
          else
            create_workload!(attrs, "task", conversation, task, now)
          end
      end
    end)
  end

  defp attach!(workload, task, now) do
    at = DateTime.to_iso8601(now)

    attachment =
      Repo.insert!(%Attachment{
        tenant_id: workload.spec["tenant_id"],
        conversation_id: task["conversation_id"],
        workload_id: workload.id,
        spec: task,
        status: "active",
        next_check_at: at,
        lost_generation: recovery_generation(workload.spec)
      })

    if not github_capacity?(workload),
      do: Repo.rollback(:sandbox_github_acl_limit)

    write!(workload, Map.put(workload.spec, "next_check_at", at), workload.observed_state)
    project(workload, attachment)
  end

  def retired?(spec), do: spec["retiring"] == true or spec["retired"] == true

  def live_member_can_attach?(%Workload{spec: spec} = workload, repo) do
    spec["state"] in ["starting", "ready"] and not retired?(spec) and
      not branch_in_use?(workload, repo)
  end

  defp branch_in_use?(workload, %{"owner" => owner, "name" => name, "branch" => branch}) do
    repo = String.downcase("#{owner}/#{name}")
    disk = workload.spec["disk"] || ""
    standby = get_in(workload.spec, ["persist_standby_disk", "disk"])
    # A later start can restore either disk when the persistence mode changes.
    disks = if standby, do: [disk, standby], else: [disk]

    Repo.exists?(
      from(a in Attachment,
        where: a.workload_id == ^workload.id,
        where:
          a.status != "ended" or
            fragment(
              """
              CASE WHEN jsonb_typeof(?->'worktree_sandboxes') = 'array' THEN
                EXISTS (
                  SELECT 1 FROM jsonb_array_elements_text(?->'worktree_sandboxes') AS disks(disk)
                  WHERE disks.disk = ANY(?)
                )
              ELSE
                coalesce(?->>'worktree_released', 'false') != 'true'
                AND coalesce(?->>'worktree_sandbox', ?) = ANY(?)
              END
              """,
              a.spec,
              a.spec,
              type(^disks, {:array, :string}),
              a.spec,
              a.spec,
              ^disk,
              type(^disks, {:array, :string})
            ),
        where:
          fragment(
            "lower(?->'repo'->>'owner') || '/' || lower(?->'repo'->>'name') = ?",
            a.spec,
            a.spec,
            ^repo
          ),
        where: fragment("?->'repo'->>'branch' = ?", a.spec, ^branch)
      )
    )
  end

  defp branch_in_use?(_workload, _repo), do: false

  def record_worktree_disk(%{"repo" => repo, "disk" => disk} = spec)
      when is_map(repo) and is_binary(disk) do
    Map.merge(spec, %{
      "worktree_sandboxes" => Enum.uniq(unreleased_disks(spec) ++ [disk]),
      "worktree_sandbox" => disk,
      "worktree_released" => false
    })
  end

  def record_worktree_disk(spec), do: spec

  def finish_worktree(spec, release) do
    disks = unreleased_disks(spec)
    disk = spec["disk"]

    may_hold_branch? =
      is_map(spec["repo"]) and
        (disks != [] or spec["invited"] == true or spec["invite_outcome"] == "unknown")

    remaining =
      cond do
        not may_hold_branch? -> []
        release == :released -> List.delete(disks, disk)
        true -> Enum.uniq(disks ++ List.wrap(disk))
      end

    %{
      "worktree_sandboxes" => remaining,
      "worktree_released" => remaining == [],
      "worktree_sandbox" => List.last(remaining) || spec["worktree_sandbox"] || disk
    }
  end

  # S3 stored the last disk and its release result on the attachment.
  defp unreleased_disks(%{"worktree_sandboxes" => disks}) when is_list(disks), do: disks
  defp unreleased_disks(%{"worktree_released" => true}), do: []
  defp unreleased_disks(spec), do: List.wrap(spec["worktree_sandbox"])

  @doc false
  # Inside a transaction: the tenant-scoped advisory lock of `key`, held to commit.
  def lock_scope(tenant, key) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1), hashtext($2))", [
      "coding-sandbox:" <> tenant,
      key
    ])
  end

  defp task_spec(attrs, now) do
    %{
      "conversation_id" => attrs.conversation_id,
      "reserved_at" => DateTime.to_iso8601(now),
      "repo" => attrs[:repo],
      "account_id" => attrs[:account_id],
      "requester" => attrs[:requester],
      "agent_id" => attrs[:agent_id],
      "start" => attrs[:start],
      "starts" => attrs[:starts],
      "invited" => false
    }
  end

  defp create_workload!(attrs, type, key, scope_spec, now) do
    tenant = attrs.tenant_id
    group = attrs.group_id
    pool = ensure_pool!(tenant)
    env_id = new_id("env")

    insert!(Environment, %{
      id: env_id,
      tenant_id: tenant,
      owner_type: type,
      owner_id: key,
      pool_id: pool.id,
      desired_state: "ready",
      observed_state: "pending",
      generation: 1,
      revision: 1,
      retention: %{"mode" => "delete"},
      inventory_watermark: 0,
      created_at: now,
      updated_at: now
    })

    binding =
      insert!(ProviderBinding, %{
        id: new_id("binding"),
        pool_id: pool.id,
        environment_id: env_id,
        provider: @provider,
        provider_ref: attrs.workspace,
        status: "available",
        generation: 1,
        revision: 1,
        observation: %{},
        updated_at: now
      })

    allocation = insert_allocation!(env_id, binding.id, 1, now)

    insert!(Workload, %{
      id: new_id("workload"),
      environment_id: env_id,
      allocation_id: allocation.id,
      kind: if(type == "member", do: @shared_kind, else: @kind),
      owner_ref: owner_ref(type, group, scope_spec),
      spec:
        Map.merge(scope_spec, %{
          "tenant_id" => tenant,
          "group_id" => group,
          "device_id" => device_id(key),
          "connector_id" => connector_id(key),
          "transport_id" => transport_id(key),
          "workspace" => attrs.workspace,
          "size" => attrs[:size],
          "state" => "starting",
          "state_at" => DateTime.to_iso8601(now),
          "next_check_at" => DateTime.to_iso8601(now)
        }),
      capability_requirements: [],
      desired_state: "ready",
      observed_state: "pending",
      generation: 1,
      revision: 1,
      created_at: now,
      updated_at: now
    })
  end

  def owner_ref("task", group, spec),
    do: %{"kind" => "task", "group_id" => group, "conversation_id" => spec["conversation_id"]}

  def owner_ref("member", group, spec),
    do: %{"kind" => "member", "group_id" => group, "user_id" => spec["member_user_id"]}

  def owner_key("task", %{"conversation_id" => conversation}), do: conversation

  def owner_key("member", %{"group_id" => group, "member_user_id" => member})
      when is_binary(group) and is_binary(member),
      do: member_key(group, member)

  def owner_key(_type, _spec), do: nil

  @doc "The Workload of coding Task `conversation_id`, with its Task-specific spec."
  def get_by_conversation(tenant, conversation) do
    case get_by_conversations(tenant, [conversation]) do
      %{^conversation => workload} -> {:ok, workload}
      %{} -> {:error, :not_found}
    end
  end

  @doc "The sandbox state and facts of the requested Tasks, by conversation id."
  def get_by_conversations(_tenant, []), do: %{}

  def get_by_conversations(tenant, conversations) when is_list(conversations) do
    isolated =
      from(w in Workload,
        join: e in Environment,
        on: e.id == w.environment_id,
        where:
          e.tenant_id == ^tenant and e.owner_type == "task" and e.owner_id in ^conversations and
            w.kind == @kind,
        select: {e.owner_id, w}
      )
      |> Repo.all()
      |> Map.new()

    missing = conversations -- Map.keys(isolated)

    from(a in Attachment,
      join: w in Workload,
      on: w.id == a.workload_id,
      where: a.tenant_id == ^tenant and a.conversation_id in ^missing,
      select: {w, a}
    )
    |> Repo.all()
    |> Enum.reduce(isolated, fn {w, a}, found ->
      Map.put(found, a.conversation_id, project(w, a))
    end)
  end

  def get_member(tenant, group, member) when is_binary(member) do
    get_by_device(tenant, device_id(member_key(group, member)))
  end

  @doc "The machine Workload whose station registers as `device_id`."
  def get_by_device(tenant, device_id) do
    case device_id do
      "dev-sbx-member-" <> _ = device ->
        find_workload(tenant, "member", String.replace_prefix(device, "dev-sbx-", ""))

      "dev-sbx-" <> conversation ->
        find_workload(tenant, "task", conversation)

      _ ->
        {:error, :not_found}
    end
  end

  defp find_workload(tenant, type, key) do
    case environment(tenant, type, key) do
      %Environment{} = env -> {:ok, workload_of!(env)}
      nil -> {:error, :not_found}
    end
  end

  def get(id) when is_binary(id) do
    case Repo.get(Workload, id) do
      %Workload{kind: kind} = w when kind in @kinds -> {:ok, w}
      _ -> {:error, :not_found}
    end
  end

  def get({tenant, task, id}) do
    with %Attachment{workload_id: ^id} = a <-
           Repo.get_by(Attachment, tenant_id: tenant, conversation_id: task),
         {:ok, w} <- get(id) do
      {:ok, project(w, a)}
    else
      _ -> {:error, :not_found}
    end
  end

  defp project(w, a) do
    spec =
      w.spec
      |> Map.merge(a.spec)
      |> Map.put("attachment_status", a.status)
      |> Map.put("next_check_at", a.next_check_at)
      |> Map.put("lost_generation", a.lost_generation)
      |> then(fn spec ->
        case a.status do
          "ended" -> Map.put(spec, "state", "ended")
          "failed" -> Map.merge(spec, %{"state" => "failed", "reason" => spec["task_reason"]})
          _ -> spec
        end
      end)

    %{w | task_id: a.conversation_id, spec: spec}
  end

  @doc "The Workload's current generation and its Environment."
  def environment_of(%Workload{environment_id: id}), do: Repo.get(Environment, id)

  @doc """
  Changes the Workload under its row lock. `fun` gets the locked Workload
  and answers `{:ok, spec}` (the new spec), `{:ok, spec, observed_state}` or
  `{:error, reason}`, which leaves it unchanged.
  """
  def update(id, fun) when is_binary(id) and is_function(fun, 1) do
    Repo.transaction(fn ->
      workload = lock!(id)

      case fun.(workload) do
        {:ok, spec} -> write!(workload, spec, observed(spec, workload))
        {:ok, spec, observed} -> write!(workload, spec, observed)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  def update({tenant, task, id}, fun) when is_function(fun, 1) do
    Repo.transaction(fn ->
      w = lock!(id)

      a =
        Repo.get_by(Attachment, tenant_id: tenant, conversation_id: task, workload_id: id) ||
          Repo.rollback(:not_found)

      # A task write sees the task reason, even when the carrier also has one.
      task = project(w, a)
      task = %{task | spec: Map.put(task.spec, "reason", a.spec["reason"])}

      case fun.(task) do
        {:ok, spec} ->
          task_spec =
            spec
            |> Map.take(@task_fields)
            |> Map.reject(fn {key, value} -> key == "reason" and is_nil(value) end)

          changes = [
            spec: task_spec,
            status: spec["attachment_status"],
            next_check_at: spec["next_check_at"],
            lost_generation: spec["lost_generation"]
          ]

          updated = a |> Ecto.Changeset.change(changes) |> Repo.update!()

          changed_acl? = GitHubACL.fragment(a.spec) != GitHubACL.fragment(updated.spec)

          if updated.status == "active" and (a.status != "active" or changed_acl?) and
               not github_capacity?(w) do
            Repo.rollback(:sandbox_github_acl_limit)
          end

          if a.status != updated.status or a.next_check_at != updated.next_check_at or
               changed_acl? do
            now = DateTime.to_iso8601(SystemsClock.utc_now())
            write!(w, Map.put(w.spec, "next_check_at", now), w.observed_state)
          end

          project(w, updated)

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  def due_tasks(%Workload{id: id} = w, limit, statuses \\ ["active", "ending", "reopening"]) do
    now = DateTime.to_iso8601(SystemsClock.utc_now())

    from(a in Attachment,
      where: a.workload_id == ^id and a.status in ^statuses and a.next_check_at <= ^now,
      order_by: [asc: a.next_check_at, asc: a.conversation_id],
      limit: ^limit
    )
    |> Repo.all()
    |> Enum.map(&project(w, &1))
  end

  def next_task_check(%Workload{id: id, spec: spec}) do
    generation = spec["workspace_fence_generation"] || 0

    from(a in Attachment,
      where:
        a.workload_id == ^id and
          (a.status in ["ending", "reopening"] or
             (a.status == "active" and a.lost_generation >= ^generation)),
      select: min(a.next_check_at)
    )
    |> Repo.one()
  end

  def demanding_tasks?(%Workload{id: id, spec: spec}) do
    failure_generation = get_in(spec, ["lost_run", "generation"]) || 0

    Repo.exists?(
      from(a in Attachment,
        where: a.workload_id == ^id,
        where:
          a.status == "ending" or
            (a.status == "active" and a.lost_generation >= ^failure_generation)
      )
    )
  end

  def next_shared_check(id, generation, at) do
    __MODULE__.update(id, fn w ->
      if w.generation == generation do
        # Queued metering (`pending_meters`) keeps the machine due until delivered.
        metering =
          if w.spec["pending_meters"] not in [nil, []],
            do: SystemsClock.utc_now() |> DateTime.add(30, :second) |> DateTime.to_iso8601()

        at =
          Enum.min(Enum.reject([at, next_task_check(w), metering], &is_nil/1), fn -> nil end)

        {:ok, Map.put(w.spec, "next_check_at", at)}
      else
        {:error, :stale_generation}
      end
    end)
  end

  @doc "Tasks still attached to the machine, including those waiting in review."
  def attached_tasks(%Workload{id: id} = w) do
    from(a in Attachment,
      where: a.workload_id == ^id and a.status in ["active", "idle", "reopening"]
    )
    |> Repo.all()
    |> Enum.map(&project(w, &1))
  end

  def task_github_grant(%Workload{id: id, spec: spec}) do
    failure_generation = get_in(spec, ["lost_run", "generation"]) || 0

    from(a in Attachment,
      where:
        a.workload_id == ^id and a.status == "active" and
          a.lost_generation >= ^failure_generation,
      where:
        fragment(
          "jsonb_typeof(?->'repo') = 'object' OR jsonb_typeof(?->'github_acl') = 'object'",
          a.spec,
          a.spec
        ),
      select: a.spec
    )
    |> Repo.all()
    |> Enum.map(&GitHubACL.fragment/1)
    |> GitHubACL.merge()
  end

  defp github_capacity?(workload), do: GitHubACL.within_limits?(task_github_grant(workload))

  def mark_tasks_due(%Workload{id: id}) do
    at = DateTime.to_iso8601(SystemsClock.utc_now())

    from(a in Attachment, where: a.workload_id == ^id and a.status == "active")
    |> Repo.update_all(set: [next_check_at: at])
  end

  def lost_tasks(%Workload{id: id} = w, generation, limit) do
    now = DateTime.to_iso8601(SystemsClock.utc_now())

    from(a in Attachment,
      where:
        a.workload_id == ^id and a.status == "active" and a.lost_generation < ^generation and
          a.next_check_at <= ^now,
      order_by: [asc: a.next_check_at, asc: a.conversation_id],
      limit: ^limit
    )
    |> Repo.all()
    |> Enum.map(&project(w, &1))
  end

  @doc "Whether an active Task of the Workload is still to be told of run `generation`'s end."
  def lost_untold?(%Workload{id: id}, generation) do
    from(a in Attachment,
      where: a.workload_id == ^id and a.status == "active" and a.lost_generation < ^generation
    )
    |> Repo.exists?()
  end

  # A Workspace fence preserves attachments, but an old attachment's demand
  # cannot restart the member's sandbox until the Task gets new work.
  def recovery_generation(spec) do
    max(spec["workspace_fence_generation"] || 0, get_in(spec, ["lost_run", "generation"]) || 0)
  end

  def recovery_demand?(%Workload{id: id}, generation) do
    Repo.exists?(
      from(a in Attachment,
        where: a.workload_id == ^id and a.status == "active" and a.lost_generation >= ^generation
      )
    )
  end

  @doc """
  The unexpired keepalive leases of the member sandbox's active Tasks at
  `now_ms`: `{count, [%{conversation_id, until}]}`, the latest `limit` first.
  Two indexed reads of the Workload's attachments.
  """
  def keepalive_leases(%Workload{id: id}, now_ms, limit \\ 200) when is_integer(now_ms) do
    held = held_leases(id, now_ms)

    leases =
      from(a in held,
        select: %{
          conversation_id: a.conversation_id,
          until: fragment("(?->>'keepalive_until')::bigint", a.spec)
        },
        order_by: [desc: fragment("(?->>'keepalive_until')::bigint", a.spec)],
        limit: ^limit
      )
      |> Repo.all()

    {Repo.aggregate(held, :count), leases}
  end

  # A Task holds a lease while attached: active, reopening, or ending until
  # its detach clears the lease.
  defp held_leases(id, now_ms) do
    from(a in Attachment,
      where: a.workload_id == ^id and a.status in ["active", "reopening", "ending"],
      where: fragment("jsonb_typeof(?->'keepalive_until') = 'number'", a.spec),
      where: fragment("(?->>'keepalive_until')::bigint > ?", a.spec, ^now_ms)
    )
  end

  @doc """
  Releases every keepalive lease on the Workload's attachments under the
  Workload's row lock, and makes its active Tasks due, so their idle checks
  apply the usual limits at once. With `generation`, only while the Workload
  still runs that generation. Answers how many unexpired leases of attached
  Tasks it released.
  """
  def release_keepalives(%Workload{id: id}, now_ms, generation \\ nil)
      when is_integer(now_ms) do
    Repo.transaction(fn ->
      live = lock!(id)

      # A release decided for one run leaves a later run's leases alone.
      if is_nil(generation) or live.generation == generation do
        count = Repo.aggregate(held_leases(id, now_ms), :count)
        drop_keepalives!(id)
        count
      else
        0
      end
    end)
  end

  @doc false
  # Inside a transaction that holds the Workload's row lock: a run that ended
  # (lost, failed) took its background processes with it.
  def drop_keepalives!(id) do
    at = DateTime.to_iso8601(SystemsClock.utc_now())

    from(a in Attachment,
      where: a.workload_id == ^id,
      where: fragment("? \\? 'keepalive_until'", a.spec),
      update: [
        set: [
          spec:
            fragment(
              "? - 'keepalive_until' - 'keepalive_reminded_for' - 'keepalive_authorized_by'",
              a.spec
            ),
          next_check_at:
            fragment("CASE WHEN ? = 'active' THEN ? ELSE ? END", a.status, ^at, a.next_check_at)
        ]
      ]
    )
    |> Repo.update_all([])
  end

  # --- Always-on seats of an organization (keepalive quota)
  #
  # The seats of quota tenant `K` (an organization's canonical tenant) are the
  # tenant config `always_on_sandboxes` of `K`: `%{"limit", "revision"}`. No
  # row is 0 seats. A Workload is in a seat while it runs (`starting`,
  # `ready`), carries `keepalive_quota_tenant: K` and holds an unexpired
  # lease: an isolated Workload in its own spec (`keepalive_until`), a member
  # Workload on an attachment still attached (`active`, `reopening`,
  # `ending`). A member Workload of tenant `K` leased before the marker
  # existed holds one too, until its lease ends; a renewal marks it. A grant
  # and a limit change take the
  # advisory lock `(K, "always-on")` first, in one SalixStore transaction; what
  # gives a seat back (a release, an expiry, a stop) takes only the Workload's
  # row lock.

  @always_on_config "always_on_sandboxes"
  @always_on_max 1000
  @command_receipt "admin_sandbox_cmd:"
  @always_on_lock "always-on"

  def always_on_max, do: @always_on_max

  @doc """
  The always-on seats of quota tenant `quota_tenant`:
  `%{"limit" => n, "revision" => r}`. No row, or one this code cannot read,
  is `limit` 0.
  """
  def always_on_limit(quota_tenant) when is_binary(quota_tenant) do
    case TenantConfigs.get(quota_tenant, @always_on_config) do
      {:ok, %{"value" => value}} -> always_on_value(value)
      {:error, :not_found} -> %{"limit" => 0, "revision" => 0}
    end
  end

  defp always_on_value(value) do
    revision =
      case value["revision"] do
        r when is_integer(r) and r >= 0 -> r
        _ -> 0
      end

    limit =
      case value["limit"] do
        n when is_integer(n) and n >= 0 and n <= @always_on_max -> n
        _ -> 0
      end

    %{"limit" => limit, "revision" => revision}
  end

  @doc """
  Sets the always-on seats of `quota_tenant` to `limit` (0..#{@always_on_max})
  under the seats' lock, and advances the revision by one. With
  `expected_revision:` the write applies only at that revision, else
  `{:error, {:revision_conflict, current}}`. Answers `{:ok, %{"limit",
  "revision", "previous_limit"}}`, `previous_limit` read under the lock. A
  lower limit stops no sandbox: grants and renewals are refused until the
  seats in use fall within it.

  `command_id:` makes it a Comma Admin command's write: the first answer is
  kept as the command's receipt in the same transaction
  (`command_receipt/2`), and the same `command_id` answers that receipt
  again and writes nothing, whatever `expected_revision` says and whatever
  changed since. A command whose answer was lost after this commit converges
  on retry, and never undoes a later write.
  """
  def put_always_on_limit(quota_tenant, limit, opts \\ [])

  def put_always_on_limit(quota_tenant, limit, opts)
      when is_binary(quota_tenant) and is_integer(limit) and limit >= 0 and
             limit <= @always_on_max do
    command_id = Keyword.get(opts, :command_id)

    Repo.transaction(fn ->
      lock_scope(quota_tenant, @always_on_lock)

      case command_receipt(quota_tenant, command_id) do
        %{} = answer ->
          answer

        nil ->
          current = always_on_limit(quota_tenant)
          expected = Keyword.get(opts, :expected_revision)

          if not is_nil(expected) and expected != current["revision"],
            do: Repo.rollback({:revision_conflict, current})

          next = %{"limit" => limit, "revision" => current["revision"] + 1}

          {:ok, _} =
            TenantConfigs.put(%{
              "tenant_id" => quota_tenant,
              "name" => @always_on_config,
              "value" => next,
              "updated_at" => SystemsClock.system_time(:second)
            })

          answer = Map.put(next, "previous_limit", current["limit"])
          :ok = put_command_receipt(quota_tenant, command_id, answer)
          answer
      end
    end)
  end

  def put_always_on_limit(_quota_tenant, _limit, _opts), do: {:error, :invalid_limit}

  @doc """
  The receipt of Comma Admin command `command_id` on `tenant`: the answer its
  first write kept (`put_command_receipt/3`), or nil. Read it in the write's
  transaction, under a lock that orders the command's writes.
  """
  def command_receipt(_tenant, nil), do: nil

  def command_receipt(tenant, command_id) when is_binary(tenant) and is_binary(command_id) do
    case TenantConfigs.get(tenant, @command_receipt <> command_id) do
      {:ok, %{"value" => %{} = answer}} -> answer
      _ -> nil
    end
  end

  @doc """
  Keeps `answer` as the receipt of Comma Admin command `command_id` on
  `tenant`, in the caller's transaction with the write it answers. No
  command id keeps nothing.
  """
  def put_command_receipt(_tenant, nil, _answer), do: :ok

  def put_command_receipt(tenant, command_id, %{} = answer)
      when is_binary(tenant) and is_binary(command_id) do
    {:ok, _} =
      TenantConfigs.put(%{
        "tenant_id" => tenant,
        "name" => @command_receipt <> command_id,
        "value" => answer,
        "updated_at" => SystemsClock.system_time(:second)
      })

    :ok
  end

  @doc """
  In a transaction: Workload `id` of a managed sandbox under its row lock,
  or nil when there is none. Unlike `update/2` it never rolls back, so a
  caller can decide in the same transaction.
  """
  def lock_workload(id) when is_binary(id) do
    Repo.one(from(w in Workload, where: w.id == ^id and w.kind in @kinds, lock: "FOR UPDATE"))
  end

  @doc """
  Grants a keepalive lease that takes a seat of `quota_tenant`, in one
  transaction: the seats' lock, the limit read under it, the seats the
  tenant's other Workloads hold at the database's time, then the Workload's
  row lock. The grant applies only when those seats plus this Workload fit
  the limit (`{:error, {:keepalive_limit_reached, limit}}` otherwise), the
  Workload still runs (`{:error, :sandbox_not_running}`) and no idle stop
  has claimed it (`{:error, :sandbox_unavailable}`, `claim_idle_stop/2`).
  The Workload is marked `keepalive_quota_tenant` and `fun` writes the lease
  through `update/2` on `ref`. Answers what `update/2` answers.
  """
  def grant_keepalive(quota_tenant, ref, fun)
      when is_binary(quota_tenant) and is_function(fun, 1) do
    id = ref_id(ref)

    Repo.transaction(fn ->
      lock_scope(quota_tenant, @always_on_lock)
      %{"limit" => limit} = always_on_limit(quota_tenant)
      now = db_now_ms()
      others = count_seats(quota_tenant, now, id)

      if others + 1 > limit,
        do: Repo.rollback({:keepalive_limit_reached, limit})

      workload = lock!(id)

      if workload.spec["state"] not in ["starting", "ready"],
        do: Repo.rollback(:sandbox_not_running)

      if idle_stop_claimed?(workload.spec),
        do: Repo.rollback(:sandbox_unavailable)

      if workload.spec["keepalive_quota_tenant"] != quota_tenant do
        write!(
          workload,
          Map.put(workload.spec, "keepalive_quota_tenant", quota_tenant),
          workload.observed_state
        )
      end

      case __MODULE__.update(ref, fun) do
        {:ok, saved} -> saved
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp ref_id({_tenant, _task, id}), do: id
  defp ref_id(id) when is_binary(id), do: id

  @doc """
  Claims the isolated Workload `id` of `generation` for an idle stop, under
  its row lock: unless `held?.(spec)` (a lease granted since the idle check
  read it), the spec gets `stopping_for_idle`, and a grant is refused for
  the rest of this run: the check finishes the stop
  (`SalixWeb.CodingSandboxes.check/1`), and the end of the run or the next
  generation clears it. Answers `{:ok, workload}`,
  `{:error, :lease_held}` or `{:error, :stale_generation}`.
  """
  def claim_idle_stop(id, generation, held?) when is_function(held?, 1) do
    __MODULE__.update(id, fn w ->
      cond do
        w.generation != generation ->
          {:error, :stale_generation}

        held?.(w.spec) ->
          {:error, :lease_held}

        true ->
          {:ok, Map.put(w.spec, "stopping_for_idle", true)}
      end
    end)
  end

  defp idle_stop_claimed?(spec), do: spec["stopping_for_idle"] == true

  @doc """
  Whether Workload `workload` counts against the seats of `quota_tenant`:
  it is marked with it, or it is a member Workload of that tenant leased
  before the marker existed.
  """
  def seat_of?(%Workload{spec: spec} = workload, quota_tenant) do
    case spec["keepalive_quota_tenant"] do
      ^quota_tenant -> true
      nil -> shared?(workload) and spec["tenant_id"] == quota_tenant
      _other -> false
    end
  end

  @doc """
  The always-on seats of `quota_tenant` now: how many Workloads hold a seat
  (`occupied`) and the first `max` of them (`workloads`), latest lease
  first, read in one statement and so one snapshot, each with
  `workload_id`, `kind`, `group_id`, `state`, `keepalive_until` (ms),
  `started_at` (ms, nil while starting) and `task_count` (the Tasks holding
  a lease on it); and its `limit` and `revision`, read apart
  (`always_on_limit/1`). A grant checks the limit again under the seats'
  lock (`grant_keepalive/3`).
  """
  def always_on_usage(quota_tenant, max \\ @always_on_max)
      when is_binary(quota_tenant) and is_integer(max) and max > 0 do
    now = db_now_ms()
    [marked, legacy] = Enum.map(seat_queries(quota_tenant, now, nil), &seat_row(&1, now))

    # One statement: the rows and their count read the same snapshot.
    rows =
      from(r in subquery(union_all(marked, ^legacy)),
        select: %{row: r, occupied: over(count(r.workload_id))},
        order_by: [desc_nulls_last: r.keepalive_until, asc: r.workload_id],
        limit: ^max
      )
      |> Repo.all()

    Map.merge(always_on_limit(quota_tenant), %{
      "occupied" =>
        case rows do
          [%{occupied: occupied} | _] -> occupied
          [] -> 0
        end,
      "workloads" =>
        Enum.map(rows, fn %{row: row} ->
          row
          |> Map.delete(:ready_at)
          |> Map.put(:started_at, if(is_integer(row.ready_at), do: row.ready_at))
        end)
    })
  end

  defp seat_row(query, now) do
    from(w in query,
      select: %{
        workload_id: w.id,
        kind: w.kind,
        group_id: fragment("?->>'group_id'", w.spec),
        state: fragment("?->>'state'", w.spec),
        ready_at: fragment("?->'ready_at'", w.spec),
        keepalive_until:
          fragment(
            """
            CASE WHEN ? = 'coding_sandbox'
              THEN CASE WHEN jsonb_typeof(?->'keepalive_until') = 'number'
                THEN (?->>'keepalive_until')::bigint END
              ELSE (SELECT max(CASE WHEN jsonb_typeof(a.spec->'keepalive_until') = 'number'
                       THEN (a.spec->>'keepalive_until')::bigint END)
                    FROM coding_sandbox_attachments AS a
                    WHERE a.workload_id = ? AND a.status IN ('active', 'reopening', 'ending'))
            END
            """,
            w.kind,
            w.spec,
            w.spec,
            w.id
          ),
        task_count:
          fragment(
            """
            CASE WHEN ? = 'coding_sandbox' THEN 1
              ELSE (SELECT count(*) FROM coding_sandbox_attachments AS a
                    WHERE a.workload_id = ? AND a.status IN ('active', 'reopening', 'ending')
                      AND CASE WHEN jsonb_typeof(a.spec->'keepalive_until') = 'number'
                        THEN (a.spec->>'keepalive_until')::bigint > ? ELSE false END)
            END
            """,
            w.kind,
            w.id,
            ^now
          )
      }
    )
  end

  @doc "Whether member Workload `workload` has a Task holding an unexpired lease at `now_ms`."
  def keepalive_held?(%Workload{id: id}, now_ms) when is_integer(now_ms),
    do: Repo.exists?(held_leases(id, now_ms))

  # The database's time, in the epoch milliseconds leases are written in.
  defp db_now_ms do
    %{rows: [[ms]]} =
      Repo.query!("SELECT (EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::bigint", [])

    ms
  end

  defp count_seats(quota_tenant, now, except) do
    quota_tenant
    |> seat_queries(now, except)
    |> Enum.map(&Repo.aggregate(&1, :count))
    |> Enum.sum()
  end

  # The Workloads of `quota_tenant` that run and hold a lease at `now`, but
  # `except`: those marked with it, through the partial index on
  # `keepalive_quota_tenant`, and the tenant's member Workloads leased before
  # the marker existed, through its Environments. The two never overlap.
  defp seat_queries(quota_tenant, now, except) do
    marked =
      from(w in Workload,
        where: w.kind in @kinds,
        where: fragment("? \\? 'keepalive_quota_tenant'", w.spec),
        where: fragment("?->>'keepalive_quota_tenant' = ?", w.spec, ^quota_tenant),
        where: fragment("?->>'state' IN ('starting', 'ready')", w.spec),
        where:
          (w.kind == @kind and
             fragment(
               "CASE WHEN jsonb_typeof(?->'keepalive_until') = 'number' THEN (?->>'keepalive_until')::bigint > ? ELSE false END",
               w.spec,
               w.spec,
               ^now
             )) or
            (w.kind == @shared_kind and
               fragment(
                 """
                 EXISTS (
                   SELECT 1 FROM coding_sandbox_attachments AS a
                   WHERE a.workload_id = ? AND a.status IN ('active', 'reopening', 'ending')
                     AND CASE WHEN jsonb_typeof(a.spec->'keepalive_until') = 'number'
                       THEN (a.spec->>'keepalive_until')::bigint > ? ELSE false END
                 )
                 """,
                 w.id,
                 ^now
               ))
      )

    legacy =
      from(w in Workload,
        join: e in Environment,
        on: e.id == w.environment_id,
        where: e.tenant_id == ^quota_tenant and e.owner_type == "member",
        where: w.kind == @shared_kind,
        where: fragment("NOT (? \\? 'keepalive_quota_tenant')", w.spec),
        where: fragment("?->>'state' IN ('starting', 'ready')", w.spec),
        where:
          fragment(
            """
            EXISTS (
              SELECT 1 FROM coding_sandbox_attachments AS a
              WHERE a.workload_id = ? AND a.status IN ('active', 'reopening', 'ending')
                AND CASE WHEN jsonb_typeof(a.spec->'keepalive_until') = 'number'
                  THEN (a.spec->>'keepalive_until')::bigint > ? ELSE false END
            )
            """,
            w.id,
            ^now
          )
      )

    for query <- [marked, legacy] do
      if except, do: from(w in query, where: w.id != ^except), else: query
    end
  end

  @doc """
  Replaces the Workload's sandbox: advances the Environment's generation,
  releases the current Allocation and moves the Workload to a new one, in
  state `starting`, with the spec changes `changes`. The old sandbox's
  connect credential stops working at once.
  """
  def advance(id, changes \\ %{}, expected_generation \\ nil)
      when is_binary(id) and is_map(changes) do
    Repo.transaction(fn ->
      workload = lock!(id)

      if is_integer(expected_generation) and workload.generation != expected_generation,
        do: Repo.rollback(:stale_generation)

      if workload.spec["state"] not in ~w(stopped lost failed ended) or
           List.wrap(workload.spec["leftover"]) != [],
         do: Repo.rollback(:carrier_not_stopped)

      if retired?(workload.spec),
        do: Repo.rollback(:retired)

      next_generation!(workload, changes)
    end)
  end

  @doc """
  Replaces a Workload's run that never started, still `starting`, with the
  next generation, in one transaction, as `advance/2` does: the old
  Allocation is released, so its connect credential stops working, and the
  Workload moves to a new one. `fun` gets the locked Workload and answers
  `{:ok, changes}` for its spec, or `{:error, reason}`, which leaves it
  unchanged.
  """
  def advance_starting(id, fun) when is_binary(id) and is_function(fun, 1) do
    Repo.transaction(fn ->
      workload = lock!(id)

      if workload.spec["state"] != "starting" or List.wrap(workload.spec["leftover"]) != [],
        do: Repo.rollback(:not_starting)

      if retired?(workload.spec),
        do: Repo.rollback(:retired)

      case fun.(workload) do
        {:ok, changes} -> next_generation!(workload, changes)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp next_generation!(workload, changes) do
    env =
      Repo.one!(
        from(e in Environment, where: e.id == ^workload.environment_id, lock: "FOR UPDATE")
      )

    old = Repo.get!(Allocation, workload.allocation_id)
    now = SystemsClock.utc_now()
    generation = env.generation + 1

    {1, _} =
      Repo.update_all(from(e in Environment, where: e.id == ^env.id),
        set: [generation: generation, updated_at: now],
        inc: [revision: 1]
      )

    {1, _} =
      Repo.update_all(from(a in Allocation, where: a.id == ^old.id),
        set: [status: "released", updated_at: now],
        inc: [revision: 1]
      )

    allocation = insert_allocation!(env.id, old.provider_binding_id, generation, now)

    spec =
      workload.spec
      |> Map.merge(changes)
      |> Map.merge(%{
        "state" => "starting",
        "state_at" => DateTime.to_iso8601(now),
        "sandbox" => nil,
        "idle" => nil,
        "reason" => nil,
        "stopping_for_idle" => nil
      })

    {1, _} =
      Repo.update_all(from(w in Workload, where: w.id == ^workload.id),
        set: [
          allocation_id: allocation.id,
          generation: generation,
          spec: spec,
          desired_state: "ready",
          observed_state: "pending",
          updated_at: now
        ],
        inc: [revision: 1]
      )

    Repo.get!(Workload, workload.id)
  end

  @doc """
  Ends the Workload's run without starting another, under its row lock.
  `fun` gets the locked Workload and answers `{:ok, spec}`, in a state that
  does not run, or `{:error, reason}`, which leaves it unchanged. A run whose
  Allocation is still held is fenced: the Environment's and the Workload's
  generation advance and the Allocation is released, so the run's connect
  credential stops working at once (`advance/2` instead starts the next
  run). A run fenced before keeps its generation. Answers
  `{:ok, %{before: locked, after: written}}`.
  """
  def fence(id, fun) when is_binary(id) and is_function(fun, 1) do
    Repo.transaction(fn ->
      workload = lock!(id)

      spec =
        case fun.(workload) do
          {:ok, %{"state" => state} = spec} when state in ~w(stopped lost failed ended) -> spec
          {:ok, _spec} -> Repo.rollback(:still_running)
          {:error, reason} -> Repo.rollback(reason)
        end

      now = SystemsClock.utc_now()

      # Workload, Environment, Allocation: the order `advance/2` locks them in.
      env =
        Repo.one!(
          from(e in Environment, where: e.id == ^workload.environment_id, lock: "FOR UPDATE")
        )

      allocation =
        Repo.one!(
          from(a in Allocation, where: a.id == ^workload.allocation_id, lock: "FOR UPDATE")
        )

      generation =
        if allocation.status == "released" do
          workload.generation
        else
          {1, _} =
            Repo.update_all(from(e in Environment, where: e.id == ^env.id),
              set: [generation: env.generation + 1, updated_at: now],
              inc: [revision: 1]
            )

          {1, _} =
            Repo.update_all(from(a in Allocation, where: a.id == ^allocation.id),
              set: [status: "released", updated_at: now],
              inc: [revision: 1]
            )

          env.generation + 1
        end

      {1, _} =
        Repo.update_all(from(w in Workload, where: w.id == ^workload.id),
          set: [
            generation: generation,
            spec: spec,
            desired_state: "stopped",
            observed_state: observed_state(spec["state"]),
            updated_at: now
          ],
          inc: [revision: 1]
        )

      %{before: workload, after: Repo.get!(Workload, workload.id)}
    end)
  end

  @doc """
  Up to `limit` Workloads of Group `group` (tenant `tenant`) after id
  `cursor`, in id order, read through the tenant's Task and member Environments.
  `need`: `:unfenced`, those whose run still holds its Allocation;
  `:unretired`, those not yet retired (`retired`).
  """
  def page_by_group(tenant, group, need, cursor, limit)
      when need in [:unfenced, :unretired] and is_integer(limit) and limit > 0 do
    from(w in Workload,
      join: e in Environment,
      on: e.id == w.environment_id,
      join: a in Allocation,
      on: a.id == w.allocation_id,
      where:
        e.tenant_id == ^tenant and w.kind in @kinds and
          fragment("?->>'group_id' = ?", w.spec, ^group),
      order_by: [asc: w.id],
      limit: ^limit
    )
    |> needing(need)
    |> after_id(cursor)
    |> Repo.all()
  end

  defp needing(query, :unfenced), do: from([_w, _e, a] in query, where: a.status != "released")

  defp needing(query, :unretired),
    do: from(w in query, where: fragment("?->>'retired' IS NULL", w.spec))

  @doc "Whether the Group has any isolated or member coding Workload."
  def any_in_group?(tenant, group) do
    from(w in Workload,
      join: e in Environment,
      on: e.id == w.environment_id,
      where:
        e.tenant_id == ^tenant and w.kind in @kinds and
          fragment("?->>'group_id' = ?", w.spec, ^group)
    )
    |> Repo.exists?()
  end

  @doc """
  Claims at most `limit` Workloads whose `next_check_at` has passed: moves
  their next check `lease_ms` later, so no other node takes them meanwhile,
  and answers them. The caller then checks each and writes with `update/2`.
  """
  def claim_due(limit, lease_ms) when is_integer(limit) and limit > 0 do
    now = SystemsClock.utc_now()
    lease = now |> DateTime.add(lease_ms, :millisecond) |> DateTime.to_iso8601()
    now_iso = DateTime.to_iso8601(now)

    Repo.transaction(fn ->
      from(w in Workload,
        where:
          w.kind in @kinds and
            fragment("?->>'next_check_at' <= ?", w.spec, ^now_iso) and
            fragment("coalesce(?->>'check_claim_until', '') <= ?", w.spec, ^now_iso),
        order_by: [asc: fragment("?->>'next_check_at'", w.spec)],
        limit: ^limit,
        lock: "FOR UPDATE SKIP LOCKED"
      )
      |> Repo.all()
      |> Enum.map(fn workload ->
        spec = Map.put(workload.spec, "next_check_at", lease)

        spec =
          if shared?(workload),
            do:
              Map.merge(spec, %{"check_claim_until" => lease, "check_claim" => new_id("check")}),
            else: spec

        write!(workload, spec, workload.observed_state)
      end)
    end)
  end

  def renew_check(%Workload{} = claimed, lease_ms) do
    Repo.transaction(fn ->
      live = lock!(claimed.id)
      now = SystemsClock.utc_now()
      expires = live.spec["check_claim_until"]

      if live.spec["check_claim"] != claimed.spec["check_claim"] or
           expires <= DateTime.to_iso8601(now) do
        Repo.rollback(:stale_check)
      end

      # Leave at least three quarters of the lease for the next remote
      # operation, without rewriting the row on every attachment.
      renew_at = now |> DateTime.add(div(lease_ms * 3, 4), :millisecond) |> DateTime.to_iso8601()

      if expires < renew_at do
        until = now |> DateTime.add(lease_ms, :millisecond) |> DateTime.to_iso8601()
        write!(live, Map.put(live.spec, "check_claim_until", until), live.observed_state)
      else
        live
      end
    end)
  end

  def release_check(%Workload{} = claimed),
    do: change_check(claimed, &{:ok, Map.drop(&1, ["check_claim_until", "check_claim"])})

  defp change_check(claimed, fun) do
    __MODULE__.update(claimed.id, fn w ->
      if w.spec["check_claim"] == claimed.spec["check_claim"],
        do: fun.(w.spec),
        else: {:error, :stale_check}
    end)
  end

  @doc """
  Marks the `lost` Workload `id` of `generation` as owing the Task its
  notice, due for a check now. Nothing else of the Workload changes.
  `{:error, :not_lost}` or `{:error, :stale_generation}` changes nothing.
  """
  def mark_lost_notice(id, generation) when is_binary(id) and is_integer(generation) do
    Repo.transaction(fn ->
      workload = lock!(id)

      cond do
        workload.generation != generation -> Repo.rollback(:stale_generation)
        workload.spec["state"] != "lost" -> Repo.rollback(:not_lost)
        true -> mark_lost!(workload, DateTime.to_iso8601(SystemsClock.utc_now()))
      end

      id
    end)
  end

  @doc """
  Marks up to `limit` `lost` Workloads after id `cursor` as owing the Task
  their notice, due for a check now. Nothing else of a Workload changes.
  Answers the ids marked, in id order.
  """
  def mark_lost_notices(cursor, limit) when is_integer(limit) and limit > 0 do
    now_iso = DateTime.to_iso8601(SystemsClock.utc_now())

    Repo.transaction(fn ->
      from(w in Workload,
        where:
          w.kind == @kind and fragment("?->>'state' = 'lost'", w.spec) and
            fragment("?->>'lost_notice' IS NULL", w.spec),
        order_by: [asc: w.id],
        limit: ^limit,
        lock: "FOR UPDATE"
      )
      |> after_id(cursor)
      |> Repo.all()
      |> Enum.map(fn workload ->
        mark_lost!(workload, now_iso)
        workload.id
      end)
    end)
  end

  defp mark_lost!(workload, now_iso) do
    spec = Map.merge(workload.spec, %{"lost_notice" => true, "next_check_at" => now_iso})
    write!(workload, spec, workload.observed_state)
  end

  defp after_id(query, nil), do: query
  defp after_id(query, cursor), do: from(w in query, where: w.id > ^cursor)

  @doc "How many of the Group's coding Tasks have a sandbox now (not stopped or ended)."
  def live_count(tenant, group) do
    from(w in Workload,
      join: e in Environment,
      on: e.id == w.environment_id,
      where:
        e.tenant_id == ^tenant and w.kind in @kinds and
          fragment("?->>'group_id' = ?", w.spec, ^group) and
          fragment("?->>'state' IN ('starting', 'ready')", w.spec),
      select: count(w.id)
    )
    |> Repo.one()
  end

  @doc """
  How many sandbox Workloads stand in each state, and when the oldest
  `starting` one entered it: `{:ok, [%{state, count, oldest_ms}]}`, one row
  per state that has a Workload (`oldest_ms` for `starting` only, else nil).
  """
  def fleet do
    rows =
      from(w in Workload,
        where: w.kind in @kinds,
        group_by: fragment("?->>'state'", w.spec),
        select: %{
          state: fragment("?->>'state'", w.spec),
          count: count(w.id),
          oldest_ms:
            min(
              fragment(
                "CASE WHEN ?->>'state' = 'starting' THEN (EXTRACT(EPOCH FROM (?->>'state_at')::timestamptz) * 1000)::bigint END",
                w.spec,
                w.spec
              )
            )
        }
      )
      |> Repo.all()

    {:ok, rows}
  rescue
    exception -> {:error, exception}
  end

  @doc "The sandbox state as Compute's observed state."
  def observed_state("starting"), do: "pending"
  def observed_state("ready"), do: "ready"
  def observed_state("failed"), do: "failed"
  def observed_state(_), do: "stopped"

  defp observed(spec, workload) do
    case spec["state"] do
      state when state in @states -> observed_state(state)
      _ -> workload.observed_state
    end
  end

  defp write!(workload, spec, observed) do
    desired = if spec["state"] in ~w(stopped lost failed ended), do: "stopped", else: "ready"

    {1, _} =
      Repo.update_all(from(w in Workload, where: w.id == ^workload.id),
        set: [
          spec: spec,
          observed_state: observed,
          desired_state: desired,
          updated_at: SystemsClock.utc_now()
        ],
        inc: [revision: 1]
      )

    Repo.get!(Workload, workload.id)
  end

  defp lock!(id) do
    case Repo.one(
           from(w in Workload, where: w.id == ^id and w.kind in @kinds, lock: "FOR UPDATE")
         ) do
      %Workload{} = w -> w
      nil -> Repo.rollback(:not_found)
    end
  end

  defp environment(tenant, type, key) do
    Repo.one(
      from(e in Environment,
        where: e.tenant_id == ^tenant and e.owner_type == ^type and e.owner_id == ^key
      )
    )
  end

  defp workload_of!(%Environment{id: id}) do
    Repo.one!(from(w in Workload, where: w.environment_id == ^id and w.kind in @kinds))
  end

  # One Pool per tenant for its coding sandboxes, made on first use.
  defp ensure_pool!(tenant) do
    id = "pool_coding_" <> tenant

    case Repo.get(Pool, id) do
      %Pool{} = pool ->
        pool

      nil ->
        now = SystemsClock.utc_now()

        Repo.insert_all(
          Pool,
          [
            %{
              id: id,
              tenant_id: tenant,
              name: "Coding sandboxes",
              region: "auto",
              provider_policy: %{"providers" => [@provider]},
              capabilities: [],
              capacity: %{},
              quota: %{},
              status: "active",
              revision: 1,
              created_at: now,
              updated_at: now
            }
          ],
          on_conflict: :nothing,
          conflict_target: [:id]
        )

        Repo.get!(Pool, id)
    end
  end

  defp insert_allocation!(env_id, binding_id, generation, now) do
    insert!(Allocation, %{
      id: new_id("allocation"),
      environment_id: env_id,
      provider_binding_id: binding_id,
      status: "allocating",
      operation_outcome: "pending",
      generation: generation,
      provider_observation: %{},
      revision: 1,
      created_at: now,
      updated_at: now
    })
  end

  defp insert!(schema, row) do
    {1, _} = Repo.insert_all(schema, [row])
    Repo.get!(schema, row.id)
  end

  defp new_id(prefix), do: prefix <> "_" <> SystemsRuntime.Proc.uuid()
end
