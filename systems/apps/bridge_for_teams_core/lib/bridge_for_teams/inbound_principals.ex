defmodule BridgeForTeams.InboundPrincipals do
  @moduledoc """
  CFT's side of an Agent Swarm's inbound whitelist (`inbound_whitelist` and
  `lead_principals` on the Salix Group record, read by
  `SalixIM.LarkSuiteInboundGate`).

  BFT is the authority for who leads a Swarm and who owns an Organization
  (`OrgMembership`, `ProjectMembership`). Salix holds only their projection
  onto the Group's Feishu and Lark connects, as provider user keys
  (`provider_user|<connect_id>|<open_id>`):

    * `lead_principals`: the Swarm's explicit leads
      (`Memberships.explicit_project_admin_ids/1`, never the org-derived role
      of `Memberships.project_role/2`) who are still members of the
      Organization (of a `"cxo"` Swarm, only those who are owners now), on
      every Feishu and Lark connect of the Group.
    * For a `"cxo"` Swarm, `inbound_whitelist` is
      `%{"restricted" => true, "members" => <the Organization owners>}`.
    * For a `"standard"` Swarm, `strict_governance`: the organization's strict
      Swarm governance switch (`BridgeForTeams.SwarmGovernance`), and
      `lead_user_ids`: the CFT user ids of its explicit leads who are still
      org members. They are sent while the switch is on, and once more
      (`false`) to a Group that still holds `true`; a Group that never had
      them gets nothing new. They are written before any directory is asked,
      so a directory that does not answer never holds them back.

  A membership write that changes one of them enqueues a
  `"sync_inbound_principals"` outbox row in its own transaction
  (`enqueue/1`, `enqueue_org_cxo/1`, `enqueue_led_by/2`), and so do connecting,
  resyncing or enabling a Feishu or Lark app (`BridgeForTeams.ProjectIMConnects`)
  and turning a Swarm's whitelist on (`BridgeForTeams.MemoryWriters`), and
  turning the Organization's strict Swarm governance on or off
  (`BridgeForTeams.SwarmGovernance`).
  `BridgeForTeams.Salix.Reconciler` applies a row with `sync/1`, which reads
  the current memberships when it runs and builds the lists again from
  nothing: a row that runs late, twice or out of order still writes the
  current lists, and a person who lost the role is gone after one run. After
  it writes, it reads the memberships again; if they changed while it ran (a
  concurrent run may have written a newer answer first), the row is retried,
  so the last write always comes from the latest memberships. A project keeps
  at most two pending rows (`enqueue/1`).

  An email becomes an open_id through the Data policy person search
  (`Client.data_policy_people/4`, Feishu and Lark `batch_get_id`); only a
  well-formed address is asked, so nothing reaches the name search. Each
  connect is resolved on its own. An email that names nobody on a connect is
  left out with a warning. A connect whose directory does not answer for an
  email gets only the keys resolved now, never the ones it had: a person who
  lost the role is gone at once, and one not read this time is added on the
  retry; the row is retried with a backoff (5 s, doubling up to 5 min) until
  every connect answered. A connect list or connect record that cannot be
  read, or a Salix call that fails, writes nothing and is retried.

  Each run also writes its outcome as `inbound_sync` on the Group, for the
  Data policy page: each department rule's count and status (`ok`, `failed`,
  `truncated`), the emails no directory named, and whether the 500 bound cut
  the leads or owners. A run with the same outcome writes nothing.

  `authorize_sender/2` is the rule for work a CFT member sends to a Swarm from
  Comma (Team Workspace messages and Task Requests): while the Swarm's
  whitelist is on, only an Organization owner or a holder of an explicit grant
  on the Swarm (`Memberships.project_grant/2`) may send.
  """

  require Logger

  import Ecto.Query

  alias BridgeForTeams.{Memberships, Outbox, Repo}
  alias BridgeForTeams.Salix.Client

  alias BridgeForTeams.Schema.{
    Organization,
    OrgMembership,
    Project,
    ProjectMembership,
    ReconcileOutbox,
    User
  }

  @op "sync_inbound_principals"
  @lark_suite ~w(feishu lark)

  # `Salix.Control.Groups` refuses more.
  @max_keys 500
  @max_department_keys 2_000
  @default_department_refresh_ms 15 * 60_000

  @doc "The outbox op `sync/1` applies."
  @spec op() :: String.t()
  def op, do: @op

  @doc """
  Enqueues one sync of the Project's lists. Call it inside the transaction of
  the write that changes them. A Project that already has two pending rows
  gets no third; instead one of them is made due now, its retry count and
  backoff reset. A running row whose count was reset does not settle, so it
  runs again and sees this write.
  """
  @spec enqueue(Ecto.UUID.t()) :: :ok | {:error, term()}
  def enqueue(project_id) when is_binary(project_id) do
    pending =
      from(r in ReconcileOutbox,
        where:
          r.status == "pending" and r.op == @op and r.aggregate == "project" and
            r.aggregate_id == ^project_id,
        select: count(r.id)
      )
      |> Repo.one()

    if pending >= 2 do
      due_now(project_id)
    else
      case Outbox.enqueue("project", project_id, @op, %{"project_id" => project_id}) do
        {:ok, _row} -> :ok
        {:error, _reason} = error -> error
      end
    end
  end

  # The write that found two pending rows makes one of them due now: neither
  # waits out a backoff for a change it has not seen. A row that is running
  # settles only while its `attempts` and `"gen"` are unchanged, so a reset
  # one runs again.
  defp due_now(project_id) do
    row =
      from(r in ReconcileOutbox,
        where:
          r.status == "pending" and r.op == @op and r.aggregate == "project" and
            r.aggregate_id == ^project_id,
        order_by: [desc: r.created_at, desc: r.id],
        limit: 1,
        lock: "FOR UPDATE SKIP LOCKED"
      )
      |> Repo.one()

    case row do
      # `"gen"` advances even when `attempts` is already 0: a run of the row
      # that is under way then does not settle (`Salix.Reconciler`).
      %ReconcileOutbox{} ->
        payload = row.payload || %{}
        gen = if is_integer(payload["gen"]), do: payload["gen"], else: 0

        payload =
          payload
          |> Map.delete("last_tried_at_ms")
          |> Map.delete("not_before_ms")
          |> Map.put("gen", gen + 1)

        row
        |> ReconcileOutbox.changeset(%{attempts: 0, payload: payload})
        |> Repo.update()
        |> case do
          {:ok, _row} -> :ok
          {:error, _reason} = error -> error
        end

      nil ->
        :ok
    end
  end

  @doc """
  Enqueues a sync of the Organization's active `"cxo"` Project, if it has one:
  for a write that changes who owns the Organization.
  """
  @spec enqueue_org_cxo(Ecto.UUID.t()) :: :ok | {:error, term()}
  def enqueue_org_cxo(org_id) when is_binary(org_id) do
    from(p in Project,
      where: p.org_id == ^org_id and p.kind == "cxo" and is_nil(p.archived_at),
      select: p.id
    )
    |> Repo.all()
    |> enqueue_all()
  end

  @doc """
  Enqueues a sync of each Project of the Organization on which the user holds
  an explicit `"admin"` grant: for a write that removes the user from the
  Organization or adds them back, since only a member's grant leads.
  """
  @spec enqueue_led_by(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok | {:error, term()}
  def enqueue_led_by(org_id, user_id) do
    from(p in Project,
      join: m in ProjectMembership,
      on: m.project_id == p.id,
      where:
        p.org_id == ^org_id and is_nil(p.archived_at) and p.kind != "privacy" and
          m.user_id == ^user_id and m.role == "admin",
      select: p.id
    )
    |> Repo.all()
    |> enqueue_all()
  end

  defp enqueue_all(project_ids) do
    Enum.reduce_while(project_ids, :ok, fn project_id, :ok ->
      case enqueue(project_id) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  Builds the Project's `lead_principals`, and a `"cxo"` Project's
  `inbound_whitelist`, from the current memberships and writes them to its
  Group. `{:ok, _}` when written, unchanged, or when there is nothing to sync
  (the Project is gone, archived, `"privacy"`, or has no Group yet);
  `{:error, {:transient, reason}}` when Salix or a directory could not be read
  or written, for the reconciler to retry.
  """
  @spec sync(term()) :: {:ok, term()} | {:error, {:transient, term()}}
  def sync(project_id) do
    case target(project_id) do
      {:ok, project, tenant_id} -> sync_group(project, tenant_id)
      :skip -> {:ok, :nothing_to_sync}
    end
  end

  defp target(project_id) when is_binary(project_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(project_id),
         %Project{archived_at: nil, kind: kind} = project when kind in ["standard", "cxo"] <-
           Repo.get(Project, uuid),
         true <- present?(project.salix_group_id),
         %Organization{salix_tenant_id: tenant_id} when is_binary(tenant_id) <-
           Repo.get(Organization, project.org_id),
         true <- present?(tenant_id) do
      {:ok, project, tenant_id}
    else
      _ -> :skip
    end
  end

  defp target(_project_id), do: :skip

  defp sync_group(%Project{} = project, tenant_id) do
    group_id = project.salix_group_id
    inputs = inputs(project)

    with {:ok, overview} <- Client.call_optional(:memory_writers_overview, [tenant_id, group_id]),
         inputs = with_strict(inputs, project, overview),
         {:ok, overview} <- write_governance(project, tenant_id, overview, inputs),
         connects = lark_suite_connects(overview),
         {:ok, lead_keys, lead_failed, lead_stats} <-
           keys(tenant_id, group_id, connects, inputs.leads),
         {:ok, attrs, failed} <-
           attrs(project, tenant_id, group_id, connects, overview, inputs, {
             lead_keys,
             lead_failed,
             lead_stats
           }),
         :ok <- verify_department_rules_current(project, tenant_id, group_id, overview, attrs),
         {:ok, outcome} <-
           if(unchanged?(overview, attrs),
             do: {:ok, :unchanged},
             else: write(project, tenant_id, attrs)
           ) do
      cond do
        # A concurrent run may have written a newer answer before this one:
        # run again from the memberships as they are now.
        with_strict(inputs(project), project, overview) != inputs ->
          {:error, {:transient, :memberships_changed}}

        failed != [] ->
          {:error, {:transient, {:connects_unread, Enum.uniq(failed)}}}

        project.kind == "standard" and department_rules(overview) != [] ->
          {:ok, {:reschedule, department_refresh_interval_ms()}}

        true ->
          {:ok, outcome}
      end
    else
      {:error, :not_found} -> group_missing(group_id)
      {:error, {:transient, _reason}} = transient -> transient
      {:error, reason} -> {:error, {:transient, reason}}
    end
  end

  defp attrs(
         %Project{kind: "cxo"},
         tenant_id,
         group_id,
         connects,
         _overview,
         inputs,
         {leads, failed, lead_stats}
       ) do
    with {:ok, owner_keys, owner_failed, owner_stats} <-
           keys(tenant_id, group_id, connects, inputs.owners) do
      {:ok,
       %{
         "lead_principals" => leads,
         "inbound_whitelist" => %{"restricted" => true, "members" => owner_keys},
         "inbound_sync" => inbound_sync([lead_stats, owner_stats], [])
       }, failed ++ owner_failed}
    end
  end

  defp attrs(_project, tenant_id, group_id, connects, overview, inputs, {leads, failed, stats}) do
    rules = department_rules(overview)
    existing_dept_keys = List.wrap(overview["department_principals"]) |> Enum.filter(&is_binary/1)

    {dept_attrs, dept_failed, dept_status} =
      resolve_department_principals(tenant_id, group_id, connects, rules, existing_dept_keys)

    attrs =
      %{"lead_principals" => leads, "inbound_sync" => inbound_sync([stats], dept_status)}
      |> Map.merge(dept_attrs)
      |> put_strict(inputs)

    {:ok, attrs, failed ++ dept_failed}
  end

  # What the Data policy page shows of this run (`inbound_sync` on the
  # Group): each department rule's count and status, and how many leads or
  # owners no directory named or the 500 bound cut.
  defp inbound_sync(stats, departments) do
    %{
      "synced_at" => SystemsClock.system_time(:millisecond),
      "unresolved" => stats |> Enum.map(& &1.unresolved) |> Enum.sum(),
      "truncated" => Enum.any?(stats, & &1.truncated),
      "departments" => departments
    }
  end

  defp department_rules(overview) do
    case get_in(overview, ["inbound_whitelist", "departments"]) do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _other -> []
    end
  end

  # Re-reads the Group's department rules before writing `department_principals`
  # so a slower concurrent sync never overwrites a newer rule change.
  defp verify_department_rules_current(
         %Project{kind: "standard"},
         tenant_id,
         group_id,
         overview,
         attrs
       ) do
    if Map.has_key?(attrs, "department_principals") do
      expected = department_rules(overview)

      case Client.call_optional(:memory_writers_overview, [tenant_id, group_id]) do
        {:ok, latest} ->
          if department_rules(latest) == expected,
            do: :ok,
            else: {:error, {:transient, :department_rules_changed}}

        {:error, reason} ->
          {:error, {:transient, reason}}
      end
    else
      :ok
    end
  end

  defp verify_department_rules_current(_project, _tenant_id, _group_id, _overview, _attrs),
    do: :ok

  defp department_refresh_interval_ms do
    :bridge_for_teams_core
    |> SystemsRuntime.get_env(__MODULE__, [])
    |> Keyword.get(:department_refresh_interval_ms, @default_department_refresh_ms)
  end

  # Expands configured Feishu/Lark department rules into `department_principals`,
  # one directory read per rule, so each rule has its own count and status.
  # If a rule's directory read fails transiently, its connect's previous
  # `department_principals` entries are preserved (never wiped out) while the
  # outbox row retries.
  defp resolve_department_principals(_tenant_id, _group_id, _connects, [], []),
    do: {%{}, [], []}

  defp resolve_department_principals(_tenant_id, _group_id, _connects, [], _existing),
    do: {%{"department_principals" => []}, [], []}

  defp resolve_department_principals(tenant_id, group_id, connects, rules, existing) do
    active = MapSet.new(connects)
    existing_by_connect = group_keys_by_connect(existing)

    results =
      Enum.map(rules, fn rule ->
        if MapSet.member?(active, rule["connect_id"]),
          do: {rule, department_keys(tenant_id, group_id, rule)},
          else: {rule, {:error, :connect_not_found}}
      end)

    # A connect with a rule that failed keeps what it had.
    preserved =
      for {%{"connect_id" => connect_id}, {:error, reason}} <- results,
          MapSet.member?(active, connect_id),
          uniq: true,
          do: {connect_id, reason}

    failed =
      for {connect_id, reason} <- preserved,
          reason != :not_implemented,
          uniq: true,
          do: connect_id

    keys =
      Enum.flat_map(results, fn
        {_rule, {:ok, keys}} -> keys
        _failed -> []
      end) ++
        Enum.flat_map(preserved, fn {connect_id, _reason} ->
          Map.get(existing_by_connect, connect_id, [])
        end)

    all = keys |> Enum.uniq() |> Enum.sort()
    kept = Enum.take(all, @max_department_keys)
    cut = MapSet.new(Enum.drop(all, @max_department_keys))

    if MapSet.size(cut) > 0,
      do:
        Logger.warning("inbound_principals_department_truncated",
          count: length(all),
          max: @max_department_keys
        )

    status =
      Enum.map(results, fn {rule, result} ->
        %{"connect_id" => rule["connect_id"], "department_id" => rule["department_id"]}
        |> Map.merge(department_status(result, cut))
      end)

    {%{"department_principals" => kept}, failed, status}
  end

  defp department_keys(tenant_id, group_id, rule) do
    connect_id = rule["connect_id"]

    case Client.call_optional(:data_policy_department_members, [
           tenant_id,
           group_id,
           connect_id,
           [rule]
         ]) do
      {:ok, open_ids} when is_list(open_ids) ->
        keys =
          for open_id <- open_ids,
              is_binary(open_id) and open_id != "" and not String.contains?(open_id, "|"),
              uniq: true,
              do: "provider_user|#{connect_id}|#{open_id}"

        {:ok, keys}

      {:error, :not_implemented} = error ->
        error

      {:error, reason} = error ->
        Logger.warning("inbound_principals_department_sync_failed",
          connect_id: connect_id,
          reason: inspect(reason)
        )

        error
    end
  end

  defp department_status({:ok, keys}, cut) do
    status = if Enum.any?(keys, &MapSet.member?(cut, &1)), do: "truncated", else: "ok"
    %{"count" => length(keys), "status" => status, "reason" => ""}
  end

  defp department_status({:error, reason}, _cut),
    do: %{"count" => 0, "status" => "failed", "reason" => reason_text(reason)}

  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(reason) when is_binary(reason), do: String.slice(reason, 0, 50)
  defp reason_text({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(_reason), do: "unavailable"

  defp group_keys_by_connect(keys) do
    Enum.group_by(keys, fn key ->
      case String.split(key, "|", parts: 3) do
        ["provider_user", connect_id, _open_id] -> connect_id
        _other -> nil
      end
    end)
  end

  defp put_strict(attrs, %{strict: strict, lead_user_ids: ids}),
    do: Map.merge(attrs, %{"strict_governance" => strict, "lead_user_ids" => ids})

  defp put_strict(attrs, _inputs), do: attrs

  # The switch and the leads' user ids need no directory: they are written
  # first, on their own, when they changed.
  defp write_governance(project, tenant_id, overview, inputs) do
    attrs = put_strict(%{}, inputs)

    cond do
      attrs == %{} or unchanged?(overview, attrs) ->
        {:ok, overview}

      true ->
        with {:ok, _outcome} <- write(project, tenant_id, attrs),
             do: {:ok, Map.merge(overview, attrs)}
    end
  end

  # The memberships a run builds from. A `"cxo"` Swarm exists only for its
  # owners, so its leads are its explicit leads who are owners now.
  defp inputs(%Project{kind: "cxo"} = project) do
    owners = owner_emails(project.org_id)
    %{leads: Enum.filter(lead_emails(project), &(&1 in owners)), owners: owners}
  end

  defp inputs(%Project{} = project), do: %{leads: lead_emails(project), owners: []}

  # A `"standard"` Swarm's run also sends the organization's governance
  # switch: always while it is on, and `false` only to a Group that holds
  # `true` (`with_strict/2`), so a Group that never had it is left as it was.
  defp with_strict(inputs, %Project{kind: "standard", org_id: org_id} = project, overview) do
    strict = BridgeForTeams.SwarmGovernance.strict?(org_id)

    if strict or overview["strict_governance"] == true,
      do: Map.merge(inputs, %{strict: strict, lead_user_ids: lead_user_ids(project)}),
      else: inputs
  end

  defp with_strict(inputs, _project, _overview), do: inputs

  defp unchanged?(overview, attrs) do
    Enum.all?(attrs, fn
      {"lead_principals", keys} ->
        Enum.sort(overview["lead_principals"] || []) == keys

      {"department_principals", keys} ->
        Enum.sort(overview["department_principals"] || []) == keys

      {"lead_user_ids", ids} ->
        Enum.sort(overview["lead_user_ids"] || []) == ids

      # When it ran is not a change: a run that found the same outcome
      # writes nothing.
      {"inbound_sync", sync} ->
        Map.delete(overview["inbound_sync"] || %{}, "synced_at") ==
          Map.delete(sync, "synced_at")

      {"strict_governance", strict} ->
        overview["strict_governance"] == true == strict

      {"inbound_whitelist", %{"members" => keys}} ->
        Enum.sort(get_in(overview, ["inbound_whitelist", "members"]) || []) == keys and
          get_in(overview, ["inbound_whitelist", "restricted"]) == true
    end)
  end

  defp write(project, tenant_id, attrs) do
    case Client.call_optional(:update_group, [project.salix_group_id, tenant_id, attrs]) do
      {:ok, _group} -> {:ok, :synced}
      :ok -> {:ok, :synced}
      {:error, :not_found} -> {:error, :not_found}
      {:error, reason} -> {:error, {:transient, reason}}
    end
  end

  # The Group is made by the Project's `create_group` row; until that runs
  # there is nothing to write to, and the row waits for it. A Group that is
  # gone for good has nothing to sync.
  defp group_missing(group_id) do
    if group_create_pending?(group_id),
      do: {:error, {:transient, :group_create_pending}},
      else: {:ok, :group_missing}
  end

  defp group_create_pending?(group_id) do
    from(r in ReconcileOutbox,
      where:
        r.status == "pending" and r.op == "create_group" and
          fragment("?->'attrs'->>'group_id' = ?", r.payload, ^group_id)
    )
    |> Repo.exists?()
  end

  defp lark_suite_connects(overview) do
    for %{"connect_id" => connect_id, "provider" => provider} <- overview["connects"] || [],
        provider in @lark_suite,
        present?(connect_id),
        not String.contains?(connect_id, "|"),
        do: connect_id
  end

  # Explicit leads who are still active members of the Organization: a
  # former member's leftover grant leads nothing.
  defp lead_user_ids(%Project{} = project) do
    from(u in User,
      join: om in OrgMembership,
      on: om.user_id == u.id and om.org_id == ^project.org_id,
      where: u.id in ^Memberships.explicit_project_admin_ids(project.id) and u.status == "active",
      select: u.id
    )
    |> Repo.all()
    |> Enum.sort()
    |> Enum.take(@max_keys)
  end

  defp lead_emails(%Project{} = project) do
    from(u in User,
      join: om in OrgMembership,
      on: om.user_id == u.id and om.org_id == ^project.org_id,
      where: u.id in ^Memberships.explicit_project_admin_ids(project.id) and u.status == "active",
      select: u.email
    )
    |> Repo.all()
    |> clean_emails()
  end

  defp owner_emails(org_id) do
    from(u in User,
      join: om in OrgMembership,
      on: om.user_id == u.id,
      where: om.org_id == ^org_id and om.role == "owner" and u.status == "active",
      select: u.email
    )
    |> Repo.all()
    |> clean_emails()
  end

  # Only a well-formed address is asked: anything else would reach the
  # directory's name search, which matches by substring.
  @email ~r/\A[^@\s|,;]+@[^@\s|,;]+\.[^@\s|,;]+\z/

  defp clean_emails(emails) do
    emails
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.filter(fn email ->
      if Regex.match?(@email, email) do
        true
      else
        if email != "", do: Logger.warning("bft_inbound_principal_email_malformed")
        false
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Each email on each connect, as provider user keys, sorted, and the
  # connects whose directory did not answer for every email. Such a connect
  # gets only the keys resolved now, never the ones it had: a person who lost
  # the role is gone at once, and a person not read this time comes back on
  # the retry. A connect record or a Salix call that failed is no directory
  # answer: the whole run fails and writes nothing.
  # `stats` counts the emails no connect's directory named (each connect
  # apart) and says whether the 500 bound cut the list.
  defp keys(tenant_id, group_id, connects, emails) do
    connects
    |> Enum.reduce_while({:ok, [], [], 0}, fn connect_id, {:ok, keys, failed, unresolved} ->
      case connect_keys(tenant_id, group_id, connect_id, emails) do
        {:ok, resolved, missing} ->
          {:cont, {:ok, resolved ++ keys, failed, unresolved + missing}}

        {:partial, resolved, missing} ->
          {:cont, {:ok, resolved ++ keys, [connect_id | failed], unresolved + missing}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, keys, failed, unresolved} ->
        {kept, truncated} = keys |> Enum.uniq() |> Enum.sort() |> bounded()
        {:ok, kept, Enum.reverse(failed), %{unresolved: unresolved, truncated: truncated}}

      error ->
        error
    end
  end

  defp connect_keys(tenant_id, group_id, connect_id, emails) do
    Enum.reduce_while(emails, {:ok, [], 0}, fn email, {status, acc, missing} ->
      case Client.call_optional(:data_policy_people, [tenant_id, group_id, connect_id, email]) do
        {:ok, people} when is_list(people) ->
          case open_ids(people) do
            [] ->
              Logger.warning("bft_inbound_principal_unresolved",
                group_id: group_id,
                connect_id: connect_id
              )

              {:cont, {status, acc, missing + 1}}

            open_ids ->
              {:cont,
               {status, Enum.map(open_ids, &"provider_user|#{connect_id}|#{&1}") ++ acc, missing}}
          end

        # The connect is gone or disabled: it admits nobody, so it needs no
        # key. A record that could not be read is an error, not this.
        {:error, :connect_not_found} ->
          {:halt, {:ok, [], 0}}

        {:error, :invalid_query} ->
          Logger.warning("bft_inbound_principal_unresolved",
            group_id: group_id,
            connect_id: connect_id
          )

          {:cont, {status, acc, missing + 1}}

        # The directory did not answer for this email (a failed read or a
        # walk that stopped): the others still count.
        {:error, :directory_incomplete} ->
          {:cont, {:partial, acc, missing}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp open_ids(people) do
    for %{"id" => "ou_" <> _ = open_id} <- people,
        not String.contains?(open_id, "|"),
        do: open_id
  end

  defp bounded(keys) when length(keys) > @max_keys do
    Logger.warning("bft_inbound_principals_truncated", count: length(keys), max: @max_keys)
    {Enum.take(keys, @max_keys), true}
  end

  defp bounded(keys), do: {keys, false}

  @doc """
  Whether `user_id` may send work to the Swarm from Comma (Team Workspace
  messages, Task Requests). Without the Swarm's inbound whitelist the caller's
  access check decides alone (`:ok`). With it (always for a `"cxo"` Swarm),
  only an Organization owner or a holder of an explicit grant on the Swarm may
  send; anyone else, an org admin included, gets
  `{:error, :inbound_whitelist_denied}`. A `"standard"` Swarm's Group that
  cannot be read is `{:error, :bft_subsystem_unavailable}`: the caller fails
  closed and may retry.
  """
  @spec authorize_sender(Project.t(), Ecto.UUID.t()) ::
          :ok | {:error, :inbound_whitelist_denied | :bft_subsystem_unavailable}
  def authorize_sender(%Project{} = project, user_id) do
    case restricted?(project) do
      false ->
        :ok

      true ->
        if Memberships.org_role(project.org_id, user_id) == {:ok, "owner"} or
             match?({:ok, _role}, Memberships.project_grant(project.id, user_id)),
           do: :ok,
           else: {:error, :inbound_whitelist_denied}

      :unknown ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  # A `"cxo"` Swarm is always restricted; no Group read can change that.
  defp restricted?(%Project{kind: "cxo"}), do: true

  defp restricted?(%Project{salix_group_id: group_id}) do
    if present?(group_id) do
      case Client.call_optional(:get_group, [group_id]) do
        {:ok, %{"project_kind" => "cxo"}} -> true
        {:ok, %{"inbound_whitelist" => %{"restricted" => true}}} -> true
        {:ok, %{}} -> false
        # A Group not made yet has no whitelist.
        {:error, :not_found} -> false
        _unreadable -> :unknown
      end
    else
      false
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
