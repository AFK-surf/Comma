defmodule BridgeForTeams.OnboardingStatus do
  @moduledoc """
  Zero-new-table, strictly read-only projection of the 7 CFT Slack onboarding
  milestones for an organization.

  Every milestone is derived exclusively from existing Postgres rows and bounded
  Salix control-plane state. This module never performs writes, never drains the
  reconcile outbox, never records diagnostic events, and never calls external
  third-party APIs (Slack or Composio) per row.
  """
  import Ecto.Query

  alias BridgeForTeams.{
    Billing,
    GroupCoverage,
    Memberships,
    ProjectIMConnects,
    ProjectOAuthConnections,
    Repo,
    Salix.Client,
    TaskSupervisor
  }

  alias BridgeForTeams.Schema.{
    Agent,
    CliSessionOrgGrant,
    Organization,
    OrgMembership,
    Project,
    ProjectDeviceProjection,
    ProjectMembership,
    User
  }

  @default_limit 25
  @max_limit 50
  @default_budget_ms 5_000
  @max_concurrency 5

  @doc "Default absolute deadline budget in milliseconds for onboarding status projections."
  @spec default_budget_ms() :: pos_integer()
  def default_budget_ms, do: @default_budget_ms

  # Canonical Slack bot OAuth scopes (mirrors `SalixIM.SlackScopes.bot/0`).
  @required_slack_bot_scopes ~w(
    app_mentions:read
    canvases:read
    canvases:write
    channels:history
    channels:join
    channels:manage
    channels:read
    chat:write
    emoji:read
    files:read
    files:write
    groups:history
    groups:read
    groups:write
    im:history
    im:read
    im:write
    mpim:history
    mpim:read
    metadata.message:read
    pins:read
    pins:write
    reactions:read
    reactions:write
    users:read
    users:read.email
    users.profile:read
  )

  @doc "Return the canonical required Slack bot OAuth scopes."
  @spec required_slack_bot_scopes() :: [String.t()]
  def required_slack_bot_scopes do
    if Code.ensure_loaded?(SalixIM.SlackScopes) and
         function_exported?(SalixIM.SlackScopes, :bot, 0) do
      apply(SalixIM.SlackScopes, :bot, [])
    else
      @required_slack_bot_scopes
    end
  end

  @doc """
  The default active `"standard"` Agent Swarm visible to `user_id` in `org_id`
  (oldest first). Shared by `/onboarding/team` and non-operator CLI status so
  both surfaces apply identical visibility and selection rules.
  """
  @spec default_standard_project(Ecto.UUID.t(), Ecto.UUID.t(), integer() | nil) ::
          Project.t() | nil
  def default_standard_project(org_id, user_id, deadline_ms \\ nil) do
    case sql_timeout_opts(deadline_ms) do
      :expired ->
        nil

      opts ->
        Memberships.visible_projects_query(org_id, user_id)
        |> where([project: p], p.status == "active" and p.kind == "standard")
        |> order_by([project: p], asc: p.created_at, asc: p.id)
        |> limit(1)
        |> Repo.one(opts)
    end
  end

  @doc """
  The oldest active `"standard"` Agent Swarm in `org_id` (operator view).
  """
  @spec primary_standard_project(Ecto.UUID.t()) :: Project.t() | nil
  def primary_standard_project(org_id) do
    Repo.one(
      from(p in Project,
        where:
          p.org_id == ^org_id and
            is_nil(p.archived_at) and
            p.status == "active" and
            p.kind == "standard",
        order_by: [asc: p.created_at, asc: p.id],
        limit: 1
      )
    )
  end

  @doc """
  Project the 7 onboarding milestones for a single `org`.

  Options:
    * `:project` - optional pre-resolved primary standard `Project` (pass `:none`
      or `nil` explicitly when already resolved to avoid re-querying).
    * `:actor_user` - optional `%User{}` for non-operator visibility filtering.
    * `:include_billing_amounts` - whether to expose `current_credits` (default
      `true` for operators/admins, `false` for regular org members).
    * `:budget_ms` - optional total timeout budget in milliseconds for remote
      Salix reads (defaults to #{@default_budget_ms} ms).
  """
  @spec project_org(Organization.t(), keyword()) :: map()
  def project_org(%Organization{} = org, opts \\ []) do
    {projection, _slack_info} = project_org_with_slack(org, opts)
    projection
  end

  @doc """
  Project the 7 onboarding milestones for a single `org` and also return the
  resolved Slack connect summary from the single read-only connects fetch so
  callers like `/onboarding/team` do not query Salix twice.
  """
  @spec project_org_with_slack(Organization.t(), keyword()) :: {map(), map()}
  def project_org_with_slack(%Organization{} = org, opts \\ []) do
    deadline_ms = resolve_deadline_ms(opts)
    include_amounts? = Keyword.get(opts, :include_billing_amounts, true)
    actor_user = Keyword.get(opts, :actor_user)

    project_lookup =
      if Keyword.has_key?(opts, :project) do
        {:ok, Keyword.get(opts, :project)}
      else
        resolve_project(org.id, actor_user, deadline_ms)
      end

    project =
      case project_lookup do
        {:ok, %Project{} = proj} -> proj
        _ -> nil
      end

    billing_summaries = safe_batch_billing_summaries([org], deadline_ms)
    billing = billing_milestone(org, billing_summaries, include_amounts?)

    router_ready? =
      if project do
        safe_sql_exists?(
          from(a in Agent,
            where:
              a.project_id == ^project.id and
                a.role == "router" and
                not is_nil(a.salix_agent_id) and
                a.salix_agent_id != ""
          ),
          deadline_ms
        )
      else
        false
      end

    monoid_bound? = not is_nil(project) and present?(project.cmft_workspace_device_id)

    monoid_connected? =
      if project do
        safe_sql_exists?(
          from(d in ProjectDeviceProjection,
            where: d.project_id == ^project.id and d.status == "connected"
          ),
          deadline_ms
        )
      else
        false
      end

    remote =
      case project_lookup do
        :unknown -> unknown_remote_facts()
        {:ok, proj} -> read_remote_facts(org, proj, deadline_ms)
      end

    {projection, slack_info} =
      build_projection(
        org,
        project_lookup,
        billing,
        router_ready?,
        monoid_connected?,
        monoid_bound?,
        remote
      )

    {projection, Map.put(slack_info, :remaining_budget_ms, max(deadline_ms - now_ms(), 0))}
  end

  @doc """
  Project onboarding status for a bounded list of organizations (at most
  #{@max_limit}), batching local Postgres queries and bounding remote Salix
  reads with concurrency and a shared total deadline.
  """
  @spec project_orgs([Organization.t()], keyword()) :: [map()]
  def project_orgs(orgs, opts \\ []) when is_list(orgs) do
    include_amounts? = Keyword.get(opts, :include_billing_amounts, true)
    pairs = Enum.map(orgs, &{&1, include_amounts?})
    project_org_pairs(pairs, opts)
  end

  @doc """
  Project onboarding status for a bounded list of `{org, org_role}` pairs for a
  non-operator `user`, enforcing per-org project visibility and admin-only
  billing amount redaction.
  """
  @spec project_orgs_for_user([{Organization.t(), String.t()}], User.t(), keyword()) :: [map()]
  def project_orgs_for_user(org_role_pairs, %User{} = user, opts \\ [])
      when is_list(org_role_pairs) do
    pairs =
      Enum.map(org_role_pairs, fn {org, role} ->
        {org, role in ["owner", "admin"]}
      end)

    project_org_pairs(pairs, Keyword.put(opts, :actor_user, user))
  end

  @doc "Return the bounded active orgs newest first for operator ledger queries."
  @spec list_recent_orgs(keyword()) :: [Organization.t()]
  def list_recent_orgs(opts \\ []) do
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit))

    Repo.all(
      from(o in Organization,
        where: o.status == "active",
        order_by: [desc: o.created_at, desc: o.id],
        limit: ^limit
      )
    )
  end

  @doc """
  Return a bounded list of `{org, org_role}` pairs for a non-operator CLI
  session, joining active CLI org grants with live org memberships directly in
  SQL with `LIMIT`.
  """
  @spec list_cli_session_member_orgs(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) ::
          [{Organization.t(), String.t()}]
  def list_cli_session_member_orgs(session_id, user_id, opts \\ [])
      when is_binary(session_id) and is_binary(user_id) do
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit))

    from(o in Organization,
      as: :org,
      join: m in OrgMembership,
      on: m.org_id == o.id and m.user_id == ^user_id,
      where:
        exists(
          from(g in CliSessionOrgGrant,
            where:
              g.org_id == parent_as(:org).id and
                g.auth_session_id == ^session_id and
                is_nil(g.revoked_at)
          )
        ),
      order_by: [asc: o.name, asc: o.slug, asc: o.id],
      limit: ^limit,
      select: {o, m.role}
    )
    |> Repo.all()
  end

  @doc "Clamp a requested page limit into 1..#{@max_limit}."
  @spec clamp_limit(term()) :: pos_integer()
  def clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)
  def clamp_limit(_), do: @default_limit

  # ---- Batch projection ----

  defp project_org_pairs([], _opts), do: []

  defp project_org_pairs(org_amount_pairs, opts) do
    deadline_ms = resolve_deadline_ms(opts)
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit))
    actor_user = Keyword.get(opts, :actor_user)

    items = Enum.take(org_amount_pairs, limit)
    orgs = Enum.map(items, &elem(&1, 0))
    org_ids = Enum.map(orgs, & &1.id)

    projects_lookup = batch_primary_standard_projects(org_ids, actor_user, deadline_ms)

    project_ids =
      case projects_lookup do
        {:ok, map} -> map |> Map.values() |> Enum.map(& &1.id)
        :unknown -> []
      end

    router_ready_ids = batch_router_ready_project_ids(project_ids, deadline_ms)
    connected_device_ids = batch_connected_device_project_ids(project_ids, deadline_ms)
    billing_summaries = safe_batch_billing_summaries(orgs, deadline_ms)

    local_items =
      Enum.map(items, fn {org, include_amounts?} ->
        project_lookup =
          case projects_lookup do
            {:ok, map} -> {:ok, Map.get(map, org.id)}
            :unknown -> :unknown
          end

        project =
          case project_lookup do
            {:ok, %Project{} = proj} -> proj
            _ -> nil
          end

        billing = billing_milestone(org, billing_summaries, include_amounts?)
        router_ready? = not is_nil(project) and MapSet.member?(router_ready_ids, project.id)
        monoid_bound? = not is_nil(project) and present?(project.cmft_workspace_device_id)

        monoid_connected? =
          not is_nil(project) and MapSet.member?(connected_device_ids, project.id)

        %{
          org: org,
          project: project,
          project_lookup: project_lookup,
          billing: billing,
          router_ready?: router_ready?,
          monoid_connected?: monoid_connected?,
          monoid_bound?: monoid_bound?
        }
      end)

    remote_results =
      local_items
      |> Enum.chunk_every(@max_concurrency)
      |> Enum.flat_map(fn chunk ->
        if now_ms() >= deadline_ms do
          Enum.map(chunk, fn _ -> unknown_remote_facts() end)
        else
          tasks =
            Enum.map(chunk, fn %{org: org, project_lookup: project_lookup} ->
              SystemsRuntime.TaskSupervisor.async_nolink(TaskSupervisor, fn ->
                case project_lookup do
                  :unknown -> unknown_remote_facts()
                  {:ok, proj} -> read_remote_facts(org, proj, deadline_ms)
                end
              end)
            end)

          Enum.map(tasks, fn task ->
            remaining = max(deadline_ms - now_ms(), 0)

            case SystemsRuntime.Task.yield(task, remaining) ||
                   SystemsRuntime.Task.shutdown(task, :brutal_kill) do
              {:ok, remote} -> remote
              _ -> unknown_remote_facts()
            end
          end)
        end
      end)

    Enum.zip(local_items, remote_results)
    |> Enum.map(fn {local, remote} ->
      {projection, _slack_info} =
        build_projection(
          local.org,
          local.project_lookup,
          local.billing,
          local.router_ready?,
          local.monoid_connected?,
          local.monoid_bound?,
          remote
        )

      projection
    end)
  end

  defp resolve_deadline_ms(opts) do
    case Keyword.get(opts, :deadline_ms) do
      deadline when is_integer(deadline) ->
        deadline

      _ ->
        budget_ms = Keyword.get(opts, :budget_ms, @default_budget_ms)
        now_ms() + max(budget_ms, 0)
    end
  end

  defp resolve_project(org_id, %User{id: user_id}, deadline_ms) do
    case sql_timeout_opts(deadline_ms) do
      :expired ->
        :unknown

      opts ->
        {:ok,
         Memberships.visible_projects_query(org_id, user_id)
         |> where([project: p], p.status == "active" and p.kind == "standard")
         |> order_by([project: p], asc: p.created_at, asc: p.id)
         |> limit(1)
         |> Repo.one(opts)}
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp resolve_project(org_id, _nil, deadline_ms) do
    case sql_timeout_opts(deadline_ms) do
      :expired ->
        :unknown

      opts ->
        {:ok,
         Repo.one(
           from(p in Project,
             where:
               p.org_id == ^org_id and
                 is_nil(p.archived_at) and
                 p.status == "active" and
                 p.kind == "standard",
             order_by: [asc: p.created_at, asc: p.id],
             limit: 1
           ),
           opts
         )}
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp batch_primary_standard_projects([], _actor_user, _deadline_ms), do: {:ok, %{}}

  defp batch_primary_standard_projects(org_ids, nil, deadline_ms) do
    case sql_timeout_opts(deadline_ms) do
      :expired ->
        :unknown

      opts ->
        {:ok,
         from(p in Project,
           where:
             p.org_id in ^org_ids and
               is_nil(p.archived_at) and
               p.status == "active" and
               p.kind == "standard",
           distinct: p.org_id,
           order_by: [asc: p.org_id, asc: p.created_at, asc: p.id]
         )
         |> Repo.all(opts)
         |> Map.new(&{&1.org_id, &1})}
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp batch_primary_standard_projects(org_ids, %User{id: user_id}, deadline_ms) do
    case sql_timeout_opts(deadline_ms) do
      :expired ->
        :unknown

      opts ->
        {:ok,
         from(p in Project,
           as: :project,
           where:
             p.org_id in ^org_ids and
               is_nil(p.archived_at) and
               p.status == "active" and
               p.kind == "standard",
           where:
             exists(
               from(m in OrgMembership,
                 join: o in Organization,
                 on: o.id == m.org_id,
                 where:
                   m.org_id == parent_as(:project).org_id and
                     m.user_id == ^user_id and
                     (m.role == "owner" or (m.role == "admin" and not o.strict_swarm_governance))
               )
             ) or
               exists(
                 from(pm in ProjectMembership,
                   where: pm.project_id == parent_as(:project).id and pm.user_id == ^user_id
                 )
               ),
           distinct: p.org_id,
           order_by: [asc: p.org_id, asc: p.created_at, asc: p.id]
         )
         |> Repo.all(opts)
         |> Map.new(&{&1.org_id, &1})}
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp batch_router_ready_project_ids([], _deadline_ms), do: MapSet.new()

  defp batch_router_ready_project_ids(project_ids, deadline_ms) do
    case sql_timeout_opts(deadline_ms) do
      :expired ->
        MapSet.new()

      opts ->
        from(a in Agent,
          where:
            a.project_id in ^project_ids and
              a.role == "router" and
              not is_nil(a.salix_agent_id) and
              a.salix_agent_id != "",
          distinct: true,
          select: a.project_id
        )
        |> Repo.all(opts)
        |> MapSet.new()
    end
  rescue
    _ -> MapSet.new()
  catch
    _, _ -> MapSet.new()
  end

  defp batch_connected_device_project_ids([], _deadline_ms), do: MapSet.new()

  defp batch_connected_device_project_ids(project_ids, deadline_ms) do
    case sql_timeout_opts(deadline_ms) do
      :expired ->
        MapSet.new()

      opts ->
        from(d in ProjectDeviceProjection,
          where: d.project_id in ^project_ids and d.status == "connected",
          distinct: true,
          select: d.project_id
        )
        |> Repo.all(opts)
        |> MapSet.new()
    end
  rescue
    _ -> MapSet.new()
  catch
    _, _ -> MapSet.new()
  end

  defp safe_sql_exists?(query, deadline_ms) do
    case sql_timeout_opts(deadline_ms) do
      :expired -> false
      opts -> Repo.exists?(query, opts)
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp sql_timeout_opts(deadline_ms) when is_integer(deadline_ms) do
    remaining = deadline_ms - now_ms()
    if remaining <= 0, do: :expired, else: [timeout: remaining]
  end

  defp sql_timeout_opts(_), do: []

  # ---- Remote Salix reads (zero Repo queries, zero writes, deadline-bounded) ----

  defp read_remote_facts(_org, nil, _deadline_ms) do
    %{
      group_not_ready?: false,
      connects: {:ok, []},
      coverage_connections: {:ok, %{}},
      oauth: {:ok, []},
      slack_activity: {:ok, %{"status" => "known", "seen" => false}}
    }
  end

  defp read_remote_facts(%Organization{} = org, %Project{} = project, deadline_ms) do
    if not present?(project.salix_group_id) do
      %{
        group_not_ready?: false,
        connects: {:ok, []},
        coverage_connections: {:ok, %{}},
        oauth: {:ok, []},
        slack_activity: {:ok, %{"status" => "known", "seen" => false}}
      }
    else
      connects_result =
        bounded_call(deadline_ms, fn ->
          ProjectIMConnects.list_project_connects_read_only_for_project(project, "slack")
        end)

      if connects_result == {:error, :group_not_ready} do
        %{
          group_not_ready?: true,
          connects: {:error, :group_not_ready},
          coverage_connections: {:error, :group_not_ready},
          oauth: {:error, :group_not_ready},
          slack_activity: {:error, :group_not_ready}
        }
      else
        primary_slack =
          case connects_result do
            {:ok, connects} when is_list(connects) ->
              connects
              |> Enum.filter(&(is_map(&1) and is_nil(&1["disabled_at"])))
              |> pick_primary_slack_connect()

            _ ->
              nil
          end

        primary_connect_id = primary_slack && text(primary_slack["connect_id"])

        coverage_result =
          if primary_slack && slack_oauth_fully_installed?(primary_slack) do
            bounded_call(deadline_ms, fn ->
              case GroupCoverage.connections(org, project) do
                map when is_map(map) -> {:ok, map}
                _ -> {:error, :unavailable}
              end
            end)
          else
            {:ok, %{}}
          end

        oauth_result =
          bounded_call(deadline_ms, fn ->
            ProjectOAuthConnections.list_connections_read_only(project)
          end)

        slack_activity_result =
          bounded_call(deadline_ms, fn ->
            remaining = max(deadline_ms - now_ms(), 1)

            Client.call_optional(:slack_activity_status, [
              project.salix_group_id,
              primary_connect_id,
              [timeout: remaining]
            ])
          end)

        %{
          group_not_ready?: false,
          connects: connects_result,
          coverage_connections: coverage_result,
          oauth: oauth_result,
          slack_activity: slack_activity_result
        }
      end
    end
  end

  defp unknown_remote_facts do
    %{
      group_not_ready?: false,
      connects: {:error, :timeout},
      coverage_connections: {:error, :timeout},
      oauth: {:error, :timeout},
      slack_activity: {:error, :timeout}
    }
  end

  defp bounded_call(nil, fun) do
    safe_call(fun)
  end

  defp bounded_call(deadline_ms, fun) when is_integer(deadline_ms) do
    remaining = deadline_ms - now_ms()

    if remaining <= 0 do
      {:error, :timeout}
    else
      task = SystemsRuntime.TaskSupervisor.async(TaskSupervisor, fn -> safe_call(fun) end)

      case SystemsRuntime.Task.yield(task, remaining) ||
             SystemsRuntime.Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _ -> {:error, :timeout}
      end
    end
  end

  defp safe_call(fun) do
    fun.()
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  # ---- Assemble projection ----

  defp build_projection(
         org,
         project_lookup,
         billing,
         router_ready?,
         monoid_connected?,
         monoid_bound?,
         remote
       ) do
    project =
      case project_lookup do
        {:ok, %Project{} = proj} -> proj
        _ -> nil
      end

    swarm = swarm_milestone(project_lookup, router_ready?, remote.connects)
    {slack_configured, slack_installed, slack_info} = slack_milestones(project, remote.connects)

    bot_joined =
      bot_joined_milestone(
        project,
        slack_info.primary_slack,
        slack_installed,
        remote.coverage_connections
      )

    tool_or_monoid =
      tool_or_monoid_milestone(project, monoid_connected?, monoid_bound?, remote.oauth)

    first_activity =
      first_activity_milestone(project, slack_installed, remote.slack_activity)

    milestones = %{
      "org_and_billing_ready" => stringify_keys(billing),
      "default_swarm_ready" => stringify_keys(swarm),
      "slack_app_configured" => stringify_keys(slack_configured),
      "slack_oauth_installed" => stringify_keys(slack_installed),
      "bot_joined_channel" => stringify_keys(bot_joined),
      "tool_or_monoid_connected" => stringify_keys(tool_or_monoid),
      "first_activity_seen" => stringify_keys(first_activity)
    }

    {blocked_stage, waiting_on, next_action} =
      summarize([
        {"org_and_billing_ready", milestone_state(billing)},
        {"default_swarm_ready", milestone_state(swarm)},
        {"slack_app_configured", milestone_state(slack_configured)},
        {"slack_oauth_installed", milestone_state(slack_installed)},
        {"bot_joined_channel", milestone_state(bot_joined)},
        {"first_activity_seen", milestone_state(first_activity)}
      ])

    projection = %{
      "org" => %{
        "id" => org.id,
        "slug" => org.slug,
        "name" => org.name,
        "status" => org.status
      },
      "project" =>
        project &&
          %{
            "id" => project.id,
            "name" => project.name,
            "slug" => project.slug
          },
      "milestones" => milestones,
      "blocked_stage" => blocked_stage,
      "waiting_on" => waiting_on,
      "next_action" => next_action
    }

    {projection, slack_info}
  end

  # ---- 1. org_and_billing_ready ----

  defp billing_milestone(%Organization{} = org, billing_summaries, include_amounts?) do
    org_active? = org.status == "active"

    base =
      case billing_summaries do
        {:ok, summaries_map} when is_map(summaries_map) ->
          case Map.get(summaries_map, org.id) do
            summary when is_map(summary) ->
              mode = summary[:entitlement_mode] || "none"
              credits = summary[:current_credits] || 0
              billing_ready? = mode == "unlimited_metered" or credits > 0

              %{
                ready: org_active? and billing_ready?,
                status: "known",
                org_status: org.status,
                entitlement_mode: mode,
                current_credits: credits
              }

            _ ->
              %{
                ready: false,
                status: "unknown",
                org_status: org.status,
                entitlement_mode: "unknown",
                current_credits: nil
              }
          end

        :unavailable ->
          %{
            ready: false,
            status: "unknown",
            org_status: org.status,
            entitlement_mode: "unknown",
            current_credits: nil
          }
      end

    if include_amounts? do
      base
    else
      Map.delete(base, :current_credits)
    end
  end

  defp safe_batch_billing_summaries(orgs, deadline_ms) do
    case Billing.batch_org_billing_summaries(orgs, deadline_ms: deadline_ms) do
      {:ok, summaries} when is_map(summaries) -> {:ok, summaries}
      _ -> :unavailable
    end
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  # ---- 2. default_swarm_ready ----

  defp swarm_milestone(:unknown, _router_ready?, _connects_result) do
    %{
      ready: false,
      status: "unknown",
      project_id: nil,
      salix_group_id: nil,
      router_ready: false,
      remote_ready: nil
    }
  end

  defp swarm_milestone({:ok, nil}, _router_ready?, _connects_result) do
    %{
      ready: false,
      status: "known",
      project_id: nil,
      salix_group_id: nil,
      router_ready: false,
      remote_ready: false
    }
  end

  defp swarm_milestone({:ok, %Project{} = project}, router_ready?, connects_result) do
    if not present?(project.salix_group_id) do
      %{
        ready: false,
        status: "known",
        project_id: project.id,
        salix_group_id: project.salix_group_id,
        router_ready: router_ready?,
        remote_ready: false
      }
    else
      case connects_result do
        {:ok, _connects} ->
          %{
            ready: router_ready?,
            status: "known",
            project_id: project.id,
            salix_group_id: project.salix_group_id,
            router_ready: router_ready?,
            remote_ready: true
          }

        {:error, :group_not_ready} ->
          %{
            ready: false,
            status: "unknown",
            project_id: project.id,
            salix_group_id: project.salix_group_id,
            router_ready: router_ready?,
            remote_ready: false
          }

        _other_error ->
          %{
            ready: false,
            status: "unknown",
            project_id: project.id,
            salix_group_id: project.salix_group_id,
            router_ready: router_ready?,
            remote_ready: nil
          }
      end
    end
  end

  # ---- 3. slack_app_configured & 4. slack_oauth_installed ----

  defp slack_milestones(nil, _connects_result) do
    configured = %{
      ready: false,
      status: "not_connected",
      connect_id: nil,
      app_id: nil
    }

    installed = %{
      ready: false,
      status: "not_connected",
      workspace_name: nil,
      missing_scopes: [],
      scope_status: "unknown"
    }

    info = %{
      status: "not_connected",
      primary_slack: nil,
      bot_name: nil,
      installed?: false,
      missing_scopes: [],
      scope_status: "unknown"
    }

    {configured, installed, info}
  end

  defp slack_milestones(%Project{}, {:ok, connects}) when is_list(connects) do
    active_connects = Enum.filter(connects, &(is_map(&1) and is_nil(&1["disabled_at"])))

    case pick_primary_slack_connect(active_connects) do
      nil ->
        configured = %{
          ready: false,
          status: "not_connected",
          connect_id: nil,
          app_id: nil
        }

        installed = %{
          ready: false,
          status: "not_connected",
          workspace_name: nil,
          missing_scopes: [],
          scope_status: "unknown"
        }

        info = %{
          status: "not_connected",
          primary_slack: nil,
          bot_name: nil,
          installed?: false,
          missing_scopes: [],
          scope_status: "unknown"
        }

        {configured, installed, info}

      connect ->
        oauth_completed? = slack_oauth_completed?(connect)
        {scope_status, missing_scopes} = evaluate_slack_scopes(connect)
        fully_installed? = oauth_completed? and scope_status == "known" and missing_scopes == []

        configured_status =
          cond do
            fully_installed? -> "installed"
            oauth_completed? and scope_status == "unknown" -> "unknown"
            true -> "pending_install"
          end

        installed_status =
          cond do
            fully_installed? -> "known"
            oauth_completed? and scope_status == "unknown" -> "unknown"
            true -> "known"
          end

        configured = %{
          ready: true,
          status: configured_status,
          connect_id: text(connect["connect_id"]),
          app_id: text(connect["app_id"])
        }

        installed = %{
          ready: fully_installed?,
          status: installed_status,
          workspace_name:
            text(connect["workspace_name"]) ||
              text(connect["workspace_id"]) ||
              text(connect["app_name"]),
          missing_scopes: missing_scopes,
          scope_status: scope_status
        }

        info = %{
          status: configured_status,
          primary_slack: connect,
          bot_name: text(connect["app_name"]) || text(connect["bot_username"]),
          installed?: fully_installed?,
          missing_scopes: missing_scopes,
          scope_status: scope_status
        }

        {configured, installed, info}
    end
  end

  defp slack_milestones(%Project{}, _error) do
    configured = %{
      ready: false,
      status: "unknown",
      connect_id: nil,
      app_id: nil
    }

    installed = %{
      ready: false,
      status: "unknown",
      workspace_name: nil,
      missing_scopes: [],
      scope_status: "unknown"
    }

    info = %{
      status: "unknown",
      primary_slack: nil,
      bot_name: nil,
      installed?: false,
      missing_scopes: [],
      scope_status: "unknown"
    }

    {configured, installed, info}
  end

  defp pick_primary_slack_connect([]), do: nil

  defp pick_primary_slack_connect(connects) do
    Enum.find(connects, &slack_oauth_fully_installed?/1) ||
      Enum.find(connects, &slack_oauth_completed?/1) ||
      hd(connects)
  end

  defp slack_oauth_completed?(connect) when is_map(connect) do
    is_nil(connect["disabled_at"]) and (connect["oauth_completed_at"] || 0) > 0
  end

  defp slack_oauth_completed?(_), do: false

  defp slack_oauth_fully_installed?(connect) do
    if slack_oauth_completed?(connect) do
      case evaluate_slack_scopes(connect) do
        {"known", []} -> true
        _ -> false
      end
    else
      false
    end
  end

  defp evaluate_slack_scopes(connect) when is_map(connect) do
    case connect["oauth_bot_scopes"] do
      %{"status" => status, "scopes" => granted}
      when status in ["known", "ok"] and is_list(granted) ->
        granted_set = MapSet.new(granted)

        missing =
          required_slack_bot_scopes()
          |> Enum.reject(&MapSet.member?(granted_set, &1))
          |> Enum.sort()

        {"known", missing}

      _ ->
        {"unknown", []}
    end
  end

  defp evaluate_slack_scopes(_), do: {"unknown", []}

  # ---- 5. bot_joined_channel ----

  defp bot_joined_milestone(nil, _connect, _installed, _coverage) do
    %{ready: false, status: "known", channel_count: 0}
  end

  defp bot_joined_milestone(_project, _connect, %{status: "unknown"}, _coverage) do
    %{ready: false, status: "unknown", channel_count: nil}
  end

  defp bot_joined_milestone(_project, nil, _installed, _coverage) do
    %{ready: false, status: "known", channel_count: 0}
  end

  defp bot_joined_milestone(_project, _connect, %{ready: false}, _coverage) do
    %{ready: false, status: "known", channel_count: 0}
  end

  defp bot_joined_milestone(_project, connect, %{ready: true}, {:ok, connections})
       when is_map(connections) do
    connect_id = text(connect["connect_id"])

    case connect_id && Map.get(connections, connect_id) do
      nil ->
        %{ready: false, status: "known", channel_count: 0}

      entry when is_map(entry) ->
        provider = map_field(entry, :provider)
        count = map_field(entry, :count)
        state = map_field(entry, :state)

        cond do
          provider != "slack" ->
            %{ready: false, status: "known", channel_count: 0}

          state in ["pending", "failed", "unavailable", "unknown"] or not is_integer(count) ->
            %{ready: false, status: "unknown", channel_count: nil}

          true ->
            %{ready: count > 0, status: "known", channel_count: count}
        end

      _ ->
        %{ready: false, status: "unknown", channel_count: nil}
    end
  end

  defp bot_joined_milestone(_project, _connect, %{ready: true}, _error) do
    %{ready: false, status: "unknown", channel_count: nil}
  end

  # ---- 6. tool_or_monoid_connected (optional enhancement) ----

  defp tool_or_monoid_milestone(nil, _monoid_connected?, _monoid_bound?, _oauth_result) do
    %{
      ready: false,
      status: "known",
      optional: true,
      oauth_connected: false,
      composio_connected: nil,
      monoid_connected: false,
      monoid_bound: false
    }
  end

  defp tool_or_monoid_milestone(%Project{}, monoid_connected?, monoid_bound?, oauth_result) do
    # Composio external REST is intentionally not polled in onboarding projection.
    case oauth_result do
      {:ok, list} when is_list(list) ->
        oauth? =
          Enum.any?(list, fn conn ->
            is_map(conn) and
              Map.get(conn, "enabled", true) != false and
              (conn["status"] || "active") in ~w(active connected ok)
          end)

        %{
          ready: oauth? or monoid_connected?,
          status: "known",
          optional: true,
          oauth_connected: oauth?,
          composio_connected: nil,
          monoid_connected: monoid_connected?,
          monoid_bound: monoid_bound?
        }

      _error ->
        %{
          ready: monoid_connected?,
          status: if(monoid_connected?, do: "known", else: "unknown"),
          optional: true,
          oauth_connected: false,
          composio_connected: nil,
          monoid_connected: monoid_connected?,
          monoid_bound: monoid_bound?
        }
    end
  end

  # ---- 7. first_activity_seen ----

  defp first_activity_milestone(nil, _installed, _slack_activity_result) do
    %{
      ready: false,
      status: "known",
      slack_activity_seen: false
    }
  end

  defp first_activity_milestone(%Project{}, installed, {:ok, activity}) when is_map(activity) do
    status = map_field(activity, :status)
    seen = map_field(activity, :seen) == true

    cond do
      status == "known" and seen ->
        %{
          ready: true,
          status: "known",
          slack_activity_seen: true
        }

      status == "unknown" or installed[:status] == "unknown" ->
        %{
          ready: false,
          status: "unknown",
          slack_activity_seen: nil
        }

      status == "known" ->
        %{
          ready: false,
          status: "known",
          slack_activity_seen: false
        }

      true ->
        %{
          ready: false,
          status: "unknown",
          slack_activity_seen: nil
        }
    end
  end

  defp first_activity_milestone(%Project{}, _installed, _error) do
    %{
      ready: false,
      status: "unknown",
      slack_activity_seen: nil
    }
  end

  # ---- Summary ----

  defp milestone_state(%{status: "unknown"}), do: :unknown
  defp milestone_state(%{ready: true}), do: :ready
  defp milestone_state(_), do: :not_ready

  defp summarize(stages) do
    case Enum.find(stages, fn {_name, state} -> state != :ready end) do
      nil ->
        {nil, "ready", "ready"}

      {stage, :unknown} ->
        {stage, "unknown", "retry_status_check"}

      {"org_and_billing_ready", :not_ready} ->
        {"org_and_billing_ready", "fde", "provision_billing"}

      {"default_swarm_ready", :not_ready} ->
        {"default_swarm_ready", "customer", "send_onboarding_link"}

      {"slack_app_configured", :not_ready} ->
        {"slack_app_configured", "customer", "complete_slack_setup"}

      {"slack_oauth_installed", :not_ready} ->
        {"slack_oauth_installed", "customer", "complete_slack_setup"}

      {"bot_joined_channel", :not_ready} ->
        {"bot_joined_channel", "customer", "join_channels"}

      {"first_activity_seen", :not_ready} ->
        {"first_activity_seen", "customer", "open_org"}
    end
  end

  defp map_field(map, atom_key) when is_map(map) do
    case Map.fetch(map, atom_key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(atom_key))
    end
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_), do: nil

  defp present?(value), do: not is_nil(text(value))

  defp now_ms, do: SystemsClock.monotonic_time(:millisecond)
end
